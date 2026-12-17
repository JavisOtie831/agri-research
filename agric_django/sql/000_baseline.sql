--
-- PostgreSQL database dump
--

-- Dumped from database version 18.1
-- Dumped by pg_dump version 18.1

SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;
SET transaction_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;

--
-- Name: django_app; Type: SCHEMA; Schema: -; Owner: -
--

CREATE EXTENSION IF NOT EXISTS pg_trgm WITH SCHEMA public;

CREATE SCHEMA django_app;


--
-- Name: research; Type: SCHEMA; Schema: -; Owner: -
--

CREATE SCHEMA research;


--
-- Name: SCHEMA research; Type: COMMENT; Schema: -; Owner: -
--

COMMENT ON SCHEMA research IS 'Agricultural research project management and publications';


--
-- Name: fn_activity_before(); Type: FUNCTION; Schema: research; Owner: -
--

CREATE FUNCTION research.fn_activity_before() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    IF NEW.status = 'completed' THEN
        NEW.progress_percent := 100;
    END IF;
    RETURN NEW;
END;
$$;


--
-- Name: fn_apply_paper_review(); Type: FUNCTION; Schema: research; Owner: -
--

CREATE FUNCTION research.fn_apply_paper_review() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
    v_status TEXT;
BEGIN
    SELECT status
      INTO v_status
      FROM research.paper_submissions
     WHERE submission_id = NEW.submission_id
     FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'This submission no longer exists.';
    END IF;
    IF v_status IS DISTINCT FROM 'submitted' THEN
        RAISE EXCEPTION 'This submission is already %.', v_status;
    END IF;

    UPDATE research.paper_submissions
       SET status = NEW.decision
     WHERE submission_id = NEW.submission_id;

    RETURN NEW;
END;
$$;


--
-- Name: fn_apply_report_review(); Type: FUNCTION; Schema: research; Owner: -
--

CREATE FUNCTION research.fn_apply_report_review() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    IF NEW.decision <> 'commented' THEN
        UPDATE research.reports
           SET status = NEW.decision       -- approved | rejected | revision_requested
         WHERE report_id = NEW.report_id;
    END IF;
    RETURN NULL;
END;
$$;


--
-- Name: fn_audit_trigger(); Type: FUNCTION; Schema: research; Owner: -
--

CREATE FUNCTION research.fn_audit_trigger() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
    v_pk        TEXT := TG_ARGV[0];
    v_old       JSONB;
    v_new       JSONB;
    v_changed   JSONB;
    v_row       JSONB;
    v_record_id TEXT;
    v_user      BIGINT;
    v_ip        INET;
BEGIN
    BEGIN
        v_user := NULLIF(current_setting('app.current_user_id', true), '')::BIGINT;
    EXCEPTION WHEN others THEN
        v_user := NULL;
    END;
    BEGIN
        v_ip := NULLIF(current_setting('app.client_ip', true), '')::INET;
    EXCEPTION WHEN others THEN
        v_ip := NULL;
    END;

    IF TG_OP = 'INSERT' THEN
        v_new := to_jsonb(NEW);
        v_row := v_new;
    ELSIF TG_OP = 'UPDATE' THEN
        v_old := to_jsonb(OLD);
        v_new := to_jsonb(NEW);
        v_row := v_new;
        SELECT jsonb_object_agg(n.key, n.value)
          INTO v_changed
          FROM jsonb_each(v_new) AS n
         WHERE n.key <> 'updated_at'
           AND (v_old -> n.key) IS DISTINCT FROM n.value;
        IF v_changed IS NULL THEN
            RETURN NULL;              -- nothing meaningful changed
        END IF;
    ELSE
        v_old := to_jsonb(OLD);
        v_row := v_old;
    END IF;

    SELECT string_agg(v_row ->> k.col, '-' ORDER BY k.ord)
      INTO v_record_id
      FROM unnest(string_to_array(v_pk, ',')) WITH ORDINALITY AS k(col, ord);

    -- Never store password hashes in the audit trail
    IF v_old     ? 'password_hash' THEN v_old     := jsonb_set(v_old,     '{password_hash}', '"[REDACTED]"'); END IF;
    IF v_new     ? 'password_hash' THEN v_new     := jsonb_set(v_new,     '{password_hash}', '"[REDACTED]"'); END IF;
    IF v_changed ? 'password_hash' THEN v_changed := jsonb_set(v_changed, '{password_hash}', '"[REDACTED]"'); END IF;

    INSERT INTO research.audit_logs
        (table_name, record_id, action, old_data, new_data, changed_fields, user_id, ip_address)
    VALUES
        (TG_TABLE_NAME, v_record_id, TG_OP, v_old, v_new, v_changed, v_user, v_ip);

    RETURN NULL;
END;
$$;


--
-- Name: fn_block_audit_changes(); Type: FUNCTION; Schema: research; Owner: -
--

CREATE FUNCTION research.fn_block_audit_changes() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    RAISE EXCEPTION 'audit_logs is append-only (% is not allowed)', TG_OP;
END;
$$;


--
-- Name: fn_bump_row_version(); Type: FUNCTION; Schema: research; Owner: -
--

CREATE FUNCTION research.fn_bump_row_version() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    NEW.row_version := OLD.row_version + 1;
    RETURN NEW;
END;
$$;


--
-- Name: fn_expire_ethics_approvals(); Type: FUNCTION; Schema: research; Owner: -
--

CREATE FUNCTION research.fn_expire_ethics_approvals() RETURNS integer
    LANGUAGE plpgsql
    AS $$
DECLARE v_rows INT;
BEGIN
    UPDATE research.ethics_approvals
       SET status = 'expired'
     WHERE status = 'approved' AND expiry_date < CURRENT_DATE;
    GET DIAGNOSTICS v_rows = ROW_COUNT;
    RETURN v_rows;
END;
$$;


--
-- Name: fn_generate_deadline_notifications(integer); Type: FUNCTION; Schema: research; Owner: -
--

CREATE FUNCTION research.fn_generate_deadline_notifications(p_days_ahead integer DEFAULT 30) RETURNS integer
    LANGUAGE plpgsql
    AS $$
DECLARE
    v_total INT := 0;
    v_rows  INT;
BEGIN
    -- Ethics approvals about to expire -> notify the PI
    INSERT INTO research.notifications (user_id, title, message, notification_type, entity_type, entity_id)
    SELECT r.user_id,
           'Ethics approval expiring soon',
           format('Approval %s for project %s expires on %s.', ea.reference_no, p.project_code, ea.expiry_date),
           'ethics_expiry', 'ethics_approval', ea.ethics_approval_id
      FROM research.ethics_approvals ea
      JOIN research.projects    p ON p.project_id    = ea.project_id
      JOIN research.researchers r ON r.researcher_id = p.principal_investigator_id
     WHERE ea.status = 'approved'
       AND ea.expiry_date BETWEEN CURRENT_DATE AND CURRENT_DATE + p_days_ahead
       AND r.user_id IS NOT NULL
       AND NOT EXISTS (SELECT 1 FROM research.notifications n
                        WHERE n.user_id = r.user_id AND n.notification_type = 'ethics_expiry'
                          AND n.entity_id = ea.ethics_approval_id AND n.created_at >= CURRENT_DATE);
    GET DIAGNOSTICS v_rows = ROW_COUNT;  v_total := v_total + v_rows;

    -- Milestones due within 7 days -> notify the PI
    INSERT INTO research.notifications (user_id, title, message, notification_type, entity_type, entity_id)
    SELECT r.user_id,
           'Milestone due soon',
           format('Milestone "%s" of project %s is due on %s.', ms.title, p.project_code, ms.due_date),
           'milestone_due', 'milestone', ms.milestone_id
      FROM research.project_milestones ms
      JOIN research.projects    p ON p.project_id    = ms.project_id
      JOIN research.researchers r ON r.researcher_id = p.principal_investigator_id
     WHERE ms.status = 'pending'
       AND ms.due_date BETWEEN CURRENT_DATE AND CURRENT_DATE + 7
       AND r.user_id IS NOT NULL
       AND NOT EXISTS (SELECT 1 FROM research.notifications n
                        WHERE n.user_id = r.user_id AND n.notification_type = 'milestone_due'
                          AND n.entity_id = ms.milestone_id AND n.created_at >= CURRENT_DATE);
    GET DIAGNOSTICS v_rows = ROW_COUNT;  v_total := v_total + v_rows;

    -- Overdue activities -> notify the assignee
    INSERT INTO research.notifications (user_id, title, message, notification_type, entity_type, entity_id)
    SELECT r.user_id,
           'Activity overdue',
           format('Activity "%s" (project %s) was due on %s.', a.title, p.project_code, a.end_date),
           'activity_overdue', 'activity', a.activity_id
      FROM research.activities a
      JOIN research.projects    p ON p.project_id    = a.project_id
      JOIN research.researchers r ON r.researcher_id = a.assigned_to
     WHERE a.status IN ('not_started','in_progress','delayed')
       AND a.end_date < CURRENT_DATE
       AND r.user_id IS NOT NULL
       AND NOT EXISTS (SELECT 1 FROM research.notifications n
                        WHERE n.user_id = r.user_id AND n.notification_type = 'activity_overdue'
                          AND n.entity_id = a.activity_id AND n.created_at >= CURRENT_DATE);
    GET DIAGNOSTICS v_rows = ROW_COUNT;  v_total := v_total + v_rows;

    RETURN v_total;
END;
$$;


--
-- Name: fn_next_project_code(integer); Type: FUNCTION; Schema: research; Owner: -
--

CREATE FUNCTION research.fn_next_project_code(p_year integer DEFAULT NULL::integer) RETURNS character varying
    LANGUAGE plpgsql
    AS $$
DECLARE
    v_year INTEGER := COALESCE(p_year, EXTRACT(YEAR FROM CURRENT_DATE)::INTEGER);
    v_n INTEGER;
BEGIN
    INSERT INTO research.project_code_counters AS c (code_year, last_value)
    VALUES (v_year, 1)
    ON CONFLICT (code_year) DO UPDATE
        SET last_value = c.last_value + 1
    RETURNING last_value INTO v_n;

    RETURN 'ARP-' || v_year::TEXT || '-' || lpad(v_n::TEXT, 4, '0');
END;
$$;


--
-- Name: fn_record_project_status(); Type: FUNCTION; Schema: research; Owner: -
--

CREATE FUNCTION research.fn_record_project_status() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
    v_user BIGINT;
    v_reason TEXT;
BEGIN
    IF TG_OP = 'UPDATE' AND NEW.status IS NOT DISTINCT FROM OLD.status THEN
        RETURN NULL;
    END IF;

    BEGIN
        v_user := NULLIF(current_setting('app.current_user_id', true), '')::BIGINT;
    EXCEPTION WHEN others THEN
        v_user := NULL;
    END;
    v_reason := NULLIF(current_setting('app.status_reason', true), '');

    INSERT INTO research.project_status_history
        (project_id, from_status, to_status, changed_by, reason, changed_at)
    VALUES (
        NEW.project_id,
        CASE WHEN TG_OP = 'INSERT' THEN NULL ELSE OLD.status END,
        NEW.status,
        v_user,
        v_reason,
        now()
    );
    RETURN NULL;
END;
$$;


--
-- Name: fn_record_task_history(); Type: FUNCTION; Schema: research; Owner: -
--

CREATE FUNCTION research.fn_record_task_history() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
    v_user BIGINT;
    v_note TEXT;
BEGIN
    IF TG_OP = 'UPDATE'
       AND NEW.status IS NOT DISTINCT FROM OLD.status
       AND NEW.progress_percent IS NOT DISTINCT FROM OLD.progress_percent THEN
        RETURN NULL;
    END IF;

    BEGIN
        v_user := NULLIF(current_setting('app.current_user_id', true), '')::BIGINT;
    EXCEPTION WHEN others THEN
        v_user := NULL;
    END;
    v_note := NULLIF(current_setting('app.task_note', true), '');

    INSERT INTO research.task_history
        (activity_id, changed_by, old_status, new_status, progress_percent, note, created_at)
    VALUES (
        NEW.activity_id,
        v_user,
        CASE WHEN TG_OP = 'INSERT' THEN NULL ELSE OLD.status END,
        NEW.status,
        NEW.progress_percent,
        v_note,
        now()
    );
    RETURN NULL;
END;
$$;


--
-- Name: fn_refresh_project_progress(); Type: FUNCTION; Schema: research; Owner: -
--

CREATE FUNCTION research.fn_refresh_project_progress() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
    v_ids BIGINT[];
BEGIN
    IF TG_OP = 'INSERT' THEN
        v_ids := ARRAY[NEW.project_id];
    ELSIF TG_OP = 'DELETE' THEN
        v_ids := ARRAY[OLD.project_id];
    ELSE
        v_ids := ARRAY[OLD.project_id, NEW.project_id];
    END IF;

    UPDATE research.projects p
       SET progress_percent = COALESCE((
               SELECT ROUND(AVG(a.progress_percent), 2)
                 FROM research.activities a
                WHERE a.project_id = p.project_id
                  AND a.status <> 'cancelled'), 0)
     WHERE p.project_id = ANY (v_ids);
    RETURN NULL;
END;
$$;


--
-- Name: fn_report_before(); Type: FUNCTION; Schema: research; Owner: -
--

CREATE FUNCTION research.fn_report_before() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    IF NEW.status <> 'draft' AND NEW.submitted_at IS NULL THEN
        NEW.submitted_at := now();
    END IF;
    RETURN NEW;
END;
$$;


--
-- Name: fn_set_updated_at(); Type: FUNCTION; Schema: research; Owner: -
--

CREATE FUNCTION research.fn_set_updated_at() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    NEW.updated_at := now();
    RETURN NEW;
END;
$$;


--
-- Name: fn_validate_expense(); Type: FUNCTION; Schema: research; Owner: -
--

CREATE FUNCTION research.fn_validate_expense() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
    v_allocated NUMERIC(15,2);
    v_spent     NUMERIC(15,2);
BEGIN
    IF NEW.status IN ('approved','paid') THEN
        IF NEW.approved_at IS NULL THEN
            NEW.approved_at := now();
        END IF;

        SELECT allocated_amount INTO v_allocated
          FROM research.budgets WHERE budget_id = NEW.budget_id FOR UPDATE;

        SELECT COALESCE(SUM(amount), 0) INTO v_spent
          FROM research.expenses
         WHERE budget_id = NEW.budget_id
           AND status IN ('approved','paid')
           AND expense_id IS DISTINCT FROM NEW.expense_id;

        IF v_spent + NEW.amount > v_allocated THEN
            RAISE EXCEPTION 'Expense of % exceeds remaining budget (allocated %, already spent %)',
                NEW.amount, v_allocated, v_spent
                USING ERRCODE = 'check_violation';
        END IF;
    END IF;
    RETURN NEW;
END;
$$;


SET default_tablespace = '';

SET default_table_access_method = heap;

--
-- Name: account_access; Type: TABLE; Schema: django_app; Owner: -
--

CREATE TABLE django_app.account_access (
    account_access_id bigint NOT NULL,
    must_change_password boolean NOT NULL,
    account_id bigint NOT NULL
);


--
-- Name: account_access_account_access_id_seq; Type: SEQUENCE; Schema: django_app; Owner: -
--

ALTER TABLE django_app.account_access ALTER COLUMN account_access_id ADD GENERATED BY DEFAULT AS IDENTITY (
    SEQUENCE NAME django_app.account_access_account_access_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: auth_group; Type: TABLE; Schema: django_app; Owner: -
--

CREATE TABLE django_app.auth_group (
    id integer NOT NULL,
    name character varying(150) NOT NULL
);


--
-- Name: auth_group_id_seq; Type: SEQUENCE; Schema: django_app; Owner: -
--

ALTER TABLE django_app.auth_group ALTER COLUMN id ADD GENERATED BY DEFAULT AS IDENTITY (
    SEQUENCE NAME django_app.auth_group_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: auth_group_permissions; Type: TABLE; Schema: django_app; Owner: -
--

CREATE TABLE django_app.auth_group_permissions (
    id bigint NOT NULL,
    group_id integer NOT NULL,
    permission_id integer NOT NULL
);


--
-- Name: auth_group_permissions_id_seq; Type: SEQUENCE; Schema: django_app; Owner: -
--

ALTER TABLE django_app.auth_group_permissions ALTER COLUMN id ADD GENERATED BY DEFAULT AS IDENTITY (
    SEQUENCE NAME django_app.auth_group_permissions_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: auth_permission; Type: TABLE; Schema: django_app; Owner: -
--

CREATE TABLE django_app.auth_permission (
    id integer NOT NULL,
    name character varying(255) NOT NULL,
    content_type_id integer NOT NULL,
    codename character varying(100) NOT NULL
);


--
-- Name: auth_permission_id_seq; Type: SEQUENCE; Schema: django_app; Owner: -
--

ALTER TABLE django_app.auth_permission ALTER COLUMN id ADD GENERATED BY DEFAULT AS IDENTITY (
    SEQUENCE NAME django_app.auth_permission_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: auth_user; Type: TABLE; Schema: django_app; Owner: -
--

CREATE TABLE django_app.auth_user (
    id integer NOT NULL,
    password character varying(128) NOT NULL,
    last_login timestamp with time zone,
    is_superuser boolean NOT NULL,
    username character varying(150) NOT NULL,
    first_name character varying(150) NOT NULL,
    last_name character varying(150) NOT NULL,
    email character varying(254) NOT NULL,
    is_staff boolean NOT NULL,
    is_active boolean NOT NULL,
    date_joined timestamp with time zone NOT NULL
);


--
-- Name: auth_user_groups; Type: TABLE; Schema: django_app; Owner: -
--

CREATE TABLE django_app.auth_user_groups (
    id bigint NOT NULL,
    user_id integer NOT NULL,
    group_id integer NOT NULL
);


--
-- Name: auth_user_groups_id_seq; Type: SEQUENCE; Schema: django_app; Owner: -
--

ALTER TABLE django_app.auth_user_groups ALTER COLUMN id ADD GENERATED BY DEFAULT AS IDENTITY (
    SEQUENCE NAME django_app.auth_user_groups_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: auth_user_id_seq; Type: SEQUENCE; Schema: django_app; Owner: -
--

ALTER TABLE django_app.auth_user ALTER COLUMN id ADD GENERATED BY DEFAULT AS IDENTITY (
    SEQUENCE NAME django_app.auth_user_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: auth_user_user_permissions; Type: TABLE; Schema: django_app; Owner: -
--

CREATE TABLE django_app.auth_user_user_permissions (
    id bigint NOT NULL,
    user_id integer NOT NULL,
    permission_id integer NOT NULL
);


--
-- Name: auth_user_user_permissions_id_seq; Type: SEQUENCE; Schema: django_app; Owner: -
--

ALTER TABLE django_app.auth_user_user_permissions ALTER COLUMN id ADD GENERATED BY DEFAULT AS IDENTITY (
    SEQUENCE NAME django_app.auth_user_user_permissions_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: django_admin_log; Type: TABLE; Schema: django_app; Owner: -
--

CREATE TABLE django_app.django_admin_log (
    id integer NOT NULL,
    action_time timestamp with time zone NOT NULL,
    object_id text,
    object_repr character varying(200) NOT NULL,
    action_flag smallint NOT NULL,
    change_message text NOT NULL,
    content_type_id integer,
    user_id integer NOT NULL,
    CONSTRAINT django_admin_log_action_flag_check CHECK ((action_flag >= 0))
);


--
-- Name: django_admin_log_id_seq; Type: SEQUENCE; Schema: django_app; Owner: -
--

ALTER TABLE django_app.django_admin_log ALTER COLUMN id ADD GENERATED BY DEFAULT AS IDENTITY (
    SEQUENCE NAME django_app.django_admin_log_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: django_content_type; Type: TABLE; Schema: django_app; Owner: -
--

CREATE TABLE django_app.django_content_type (
    id integer NOT NULL,
    app_label character varying(100) NOT NULL,
    model character varying(100) NOT NULL
);


--
-- Name: django_content_type_id_seq; Type: SEQUENCE; Schema: django_app; Owner: -
--

ALTER TABLE django_app.django_content_type ALTER COLUMN id ADD GENERATED BY DEFAULT AS IDENTITY (
    SEQUENCE NAME django_app.django_content_type_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: django_migrations; Type: TABLE; Schema: django_app; Owner: -
--

CREATE TABLE django_app.django_migrations (
    id bigint NOT NULL,
    app character varying(255) NOT NULL,
    name character varying(255) NOT NULL,
    applied timestamp with time zone NOT NULL
);


--
-- Name: django_migrations_id_seq; Type: SEQUENCE; Schema: django_app; Owner: -
--

ALTER TABLE django_app.django_migrations ALTER COLUMN id ADD GENERATED BY DEFAULT AS IDENTITY (
    SEQUENCE NAME django_app.django_migrations_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: django_session; Type: TABLE; Schema: django_app; Owner: -
--

CREATE TABLE django_app.django_session (
    session_key character varying(40) NOT NULL,
    session_data text NOT NULL,
    expire_date timestamp with time zone NOT NULL
);


--
-- Name: email_otp; Type: TABLE; Schema: django_app; Owner: -
--

CREATE TABLE django_app.email_otp (
    email_otp_id bigint NOT NULL,
    purpose character varying(10) NOT NULL,
    code_hash character varying(128) NOT NULL,
    expires_at timestamp with time zone NOT NULL,
    consumed_at timestamp with time zone,
    created_at timestamp with time zone NOT NULL,
    account_id bigint NOT NULL
);


--
-- Name: email_otp_email_otp_id_seq; Type: SEQUENCE; Schema: django_app; Owner: -
--

ALTER TABLE django_app.email_otp ALTER COLUMN email_otp_id ADD GENERATED BY DEFAULT AS IDENTITY (
    SEQUENCE NAME django_app.email_otp_email_otp_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: activities; Type: TABLE; Schema: research; Owner: -
--

CREATE TABLE research.activities (
    activity_id bigint NOT NULL,
    project_id bigint NOT NULL,
    milestone_id bigint,
    title character varying(250) NOT NULL,
    description text,
    assigned_to bigint,
    start_date date,
    end_date date,
    status character varying(15) DEFAULT 'not_started'::character varying NOT NULL,
    progress_percent numeric(5,2) DEFAULT 0 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    priority character varying(10) DEFAULT 'medium'::character varying NOT NULL,
    row_version integer DEFAULT 1 NOT NULL,
    CONSTRAINT activities_progress_percent_check CHECK (((progress_percent >= (0)::numeric) AND (progress_percent <= (100)::numeric))),
    CONSTRAINT activities_status_check CHECK (((status)::text = ANY ((ARRAY['not_started'::character varying, 'in_progress'::character varying, 'completed'::character varying, 'delayed'::character varying, 'cancelled'::character varying])::text[]))),
    CONSTRAINT ck_activities_dates CHECK (((end_date IS NULL) OR (start_date IS NULL) OR (end_date >= start_date))),
    CONSTRAINT ck_activities_priority CHECK (((priority)::text = ANY ((ARRAY['low'::character varying, 'medium'::character varying, 'high'::character varying, 'urgent'::character varying])::text[])))
);


--
-- Name: activities_activity_id_seq; Type: SEQUENCE; Schema: research; Owner: -
--

ALTER TABLE research.activities ALTER COLUMN activity_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME research.activities_activity_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: audit_logs; Type: TABLE; Schema: research; Owner: -
--

CREATE TABLE research.audit_logs (
    audit_id bigint NOT NULL,
    table_name character varying(100) NOT NULL,
    record_id text,
    action character varying(10) NOT NULL,
    old_data jsonb,
    new_data jsonb,
    changed_fields jsonb,
    user_id bigint,
    ip_address inet,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT audit_logs_action_check CHECK (((action)::text = ANY ((ARRAY['INSERT'::character varying, 'UPDATE'::character varying, 'DELETE'::character varying])::text[])))
);


--
-- Name: audit_logs_audit_id_seq; Type: SEQUENCE; Schema: research; Owner: -
--

ALTER TABLE research.audit_logs ALTER COLUMN audit_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME research.audit_logs_audit_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: budget_categories; Type: TABLE; Schema: research; Owner: -
--

CREATE TABLE research.budget_categories (
    budget_category_id smallint NOT NULL,
    name character varying(100) NOT NULL,
    description text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    row_version integer DEFAULT 1 NOT NULL
);


--
-- Name: budget_categories_budget_category_id_seq; Type: SEQUENCE; Schema: research; Owner: -
--

ALTER TABLE research.budget_categories ALTER COLUMN budget_category_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME research.budget_categories_budget_category_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: budgets; Type: TABLE; Schema: research; Owner: -
--

CREATE TABLE research.budgets (
    budget_id bigint NOT NULL,
    project_id bigint NOT NULL,
    project_funding_id bigint,
    budget_category_id smallint NOT NULL,
    fiscal_year smallint NOT NULL,
    allocated_amount numeric(15,2) NOT NULL,
    currency character(3) DEFAULT 'USD'::bpchar NOT NULL,
    notes text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    row_version integer DEFAULT 1 NOT NULL,
    CONSTRAINT budgets_allocated_amount_check CHECK ((allocated_amount >= (0)::numeric)),
    CONSTRAINT budgets_fiscal_year_check CHECK (((fiscal_year >= 2000) AND (fiscal_year <= 2100)))
);


--
-- Name: budgets_budget_id_seq; Type: SEQUENCE; Schema: research; Owner: -
--

ALTER TABLE research.budgets ALTER COLUMN budget_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME research.budgets_budget_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: crops; Type: TABLE; Schema: research; Owner: -
--

CREATE TABLE research.crops (
    crop_id bigint NOT NULL,
    common_name character varying(100) NOT NULL,
    scientific_name character varying(150),
    variety character varying(100) DEFAULT ''::character varying NOT NULL,
    crop_type character varying(30),
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    row_version integer DEFAULT 1 NOT NULL,
    CONSTRAINT crops_crop_type_check CHECK (((crop_type)::text = ANY ((ARRAY['cereal'::character varying, 'legume'::character varying, 'vegetable'::character varying, 'fruit'::character varying, 'root_tuber'::character varying, 'oilseed'::character varying, 'fodder'::character varying, 'cash_crop'::character varying, 'other'::character varying])::text[])))
);


--
-- Name: crops_crop_id_seq; Type: SEQUENCE; Schema: research; Owner: -
--

ALTER TABLE research.crops ALTER COLUMN crop_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME research.crops_crop_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: dataset_versions; Type: TABLE; Schema: research; Owner: -
--

CREATE TABLE research.dataset_versions (
    dataset_version_id bigint NOT NULL,
    title character varying(200) NOT NULL,
    notes text,
    snapshot jsonb NOT NULL,
    publication_id bigint,
    frozen_at timestamp with time zone DEFAULT now() NOT NULL,
    created_by bigint
);


--
-- Name: dataset_versions_dataset_version_id_seq; Type: SEQUENCE; Schema: research; Owner: -
--

ALTER TABLE research.dataset_versions ALTER COLUMN dataset_version_id ADD GENERATED BY DEFAULT AS IDENTITY (
    SEQUENCE NAME research.dataset_versions_dataset_version_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: departments; Type: TABLE; Schema: research; Owner: -
--

CREATE TABLE research.departments (
    department_id bigint NOT NULL,
    institution_id bigint NOT NULL,
    name character varying(200) NOT NULL,
    code character varying(20),
    head_researcher_id bigint,
    is_active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    row_version integer DEFAULT 1 NOT NULL
);


--
-- Name: departments_department_id_seq; Type: SEQUENCE; Schema: research; Owner: -
--

ALTER TABLE research.departments ALTER COLUMN department_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME research.departments_department_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: documents; Type: TABLE; Schema: research; Owner: -
--

CREATE TABLE research.documents (
    document_id bigint NOT NULL,
    project_id bigint,
    experiment_id bigint,
    report_id bigint,
    expense_id bigint,
    publication_id bigint,
    document_type character varying(30) DEFAULT 'other'::character varying NOT NULL,
    file_name character varying(255) NOT NULL,
    file_path text NOT NULL,
    mime_type character varying(100),
    file_size_bytes bigint,
    checksum_sha256 character(64),
    version_no integer DEFAULT 1 NOT NULL,
    is_confidential boolean DEFAULT false NOT NULL,
    uploaded_by bigint,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    row_version integer DEFAULT 1 NOT NULL,
    CONSTRAINT ck_documents_parent CHECK ((num_nonnulls(project_id, experiment_id, report_id, expense_id, publication_id) >= 1)),
    CONSTRAINT documents_document_type_check CHECK (((document_type)::text = ANY ((ARRAY['proposal'::character varying, 'ethics_certificate'::character varying, 'dataset'::character varying, 'receipt'::character varying, 'manuscript'::character varying, 'report'::character varying, 'agreement'::character varying, 'image'::character varying, 'other'::character varying])::text[]))),
    CONSTRAINT documents_file_size_bytes_check CHECK ((file_size_bytes >= 0)),
    CONSTRAINT documents_version_no_check CHECK ((version_no > 0))
);


--
-- Name: documents_document_id_seq; Type: SEQUENCE; Schema: research; Owner: -
--

ALTER TABLE research.documents ALTER COLUMN document_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME research.documents_document_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: equipment; Type: TABLE; Schema: research; Owner: -
--

CREATE TABLE research.equipment (
    equipment_id bigint NOT NULL,
    institution_id bigint,
    name character varying(200) NOT NULL,
    category character varying(30) DEFAULT 'field'::character varying NOT NULL,
    serial_number character varying(100),
    status character varying(20) DEFAULT 'available'::character varying NOT NULL,
    purchase_date date,
    purchase_cost numeric(14,2),
    last_calibrated_on date,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    row_version integer DEFAULT 1 NOT NULL,
    CONSTRAINT equipment_category_check CHECK (((category)::text = ANY ((ARRAY['field'::character varying, 'laboratory'::character varying, 'sensor'::character varying, 'vehicle'::character varying, 'computing'::character varying, 'irrigation'::character varying, 'other'::character varying])::text[]))),
    CONSTRAINT equipment_purchase_cost_check CHECK ((purchase_cost >= (0)::numeric)),
    CONSTRAINT equipment_status_check CHECK (((status)::text = ANY ((ARRAY['available'::character varying, 'in_use'::character varying, 'maintenance'::character varying, 'retired'::character varying, 'lost'::character varying])::text[])))
);


--
-- Name: equipment_equipment_id_seq; Type: SEQUENCE; Schema: research; Owner: -
--

ALTER TABLE research.equipment ALTER COLUMN equipment_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME research.equipment_equipment_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: ethics_approvals; Type: TABLE; Schema: research; Owner: -
--

CREATE TABLE research.ethics_approvals (
    ethics_approval_id bigint NOT NULL,
    project_id bigint NOT NULL,
    approval_type character varying(30) DEFAULT 'ethics'::character varying NOT NULL,
    reference_no character varying(100) NOT NULL,
    issuing_body character varying(200),
    status character varying(15) DEFAULT 'pending'::character varying NOT NULL,
    reviewer_id bigint,
    issued_date date,
    expiry_date date,
    notes text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    row_version integer DEFAULT 1 NOT NULL,
    CONSTRAINT ck_ethics_dates CHECK (((expiry_date IS NULL) OR (issued_date IS NULL) OR (expiry_date >= issued_date))),
    CONSTRAINT ethics_approvals_approval_type_check CHECK (((approval_type)::text = ANY ((ARRAY['ethics'::character varying, 'biosafety'::character varying, 'animal_welfare'::character varying, 'environmental'::character varying, 'export_permit'::character varying])::text[]))),
    CONSTRAINT ethics_approvals_status_check CHECK (((status)::text = ANY ((ARRAY['pending'::character varying, 'approved'::character varying, 'rejected'::character varying, 'expired'::character varying, 'suspended'::character varying])::text[])))
);


--
-- Name: ethics_approvals_ethics_approval_id_seq; Type: SEQUENCE; Schema: research; Owner: -
--

ALTER TABLE research.ethics_approvals ALTER COLUMN ethics_approval_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME research.ethics_approvals_ethics_approval_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: expenses; Type: TABLE; Schema: research; Owner: -
--

CREATE TABLE research.expenses (
    expense_id bigint NOT NULL,
    budget_id bigint NOT NULL,
    description character varying(300) NOT NULL,
    vendor character varying(200),
    receipt_no character varying(100),
    amount numeric(15,2) NOT NULL,
    expense_date date DEFAULT CURRENT_DATE NOT NULL,
    status character varying(15) DEFAULT 'pending'::character varying NOT NULL,
    submitted_by bigint,
    approved_by bigint,
    approved_at timestamp with time zone,
    rejection_reason text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    row_version integer DEFAULT 1 NOT NULL,
    CONSTRAINT ck_expense_approver CHECK ((((status)::text <> ALL ((ARRAY['approved'::character varying, 'paid'::character varying])::text[])) OR (approved_by IS NOT NULL))),
    CONSTRAINT expenses_amount_check CHECK ((amount > (0)::numeric)),
    CONSTRAINT expenses_status_check CHECK (((status)::text = ANY ((ARRAY['pending'::character varying, 'approved'::character varying, 'rejected'::character varying, 'paid'::character varying, 'cancelled'::character varying])::text[])))
);


--
-- Name: expenses_expense_id_seq; Type: SEQUENCE; Schema: research; Owner: -
--

ALTER TABLE research.expenses ALTER COLUMN expense_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME research.expenses_expense_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: experiment_measurements; Type: TABLE; Schema: research; Owner: -
--

CREATE TABLE research.experiment_measurements (
    measurement_id bigint NOT NULL,
    experiment_id bigint NOT NULL,
    treatment_id bigint,
    replication_no smallint,
    plot_code character varying(30),
    parameter character varying(100) NOT NULL,
    value_numeric numeric(18,6),
    value_text text,
    unit character varying(30),
    growth_stage character varying(50),
    measured_at timestamp with time zone DEFAULT now() NOT NULL,
    recorded_by bigint,
    equipment_id bigint,
    remarks text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    parameter_id smallint,
    observation_unit_id bigint,
    qc_status character varying(20) DEFAULT 'raw'::character varying NOT NULL,
    CONSTRAINT ck_measurement_value CHECK ((num_nonnulls(value_numeric, value_text) >= 1))
);


--
-- Name: experiment_measurements_measurement_id_seq; Type: SEQUENCE; Schema: research; Owner: -
--

ALTER TABLE research.experiment_measurements ALTER COLUMN measurement_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME research.experiment_measurements_measurement_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: experiment_treatments; Type: TABLE; Schema: research; Owner: -
--

CREATE TABLE research.experiment_treatments (
    treatment_id bigint NOT NULL,
    experiment_id bigint NOT NULL,
    treatment_code character varying(30) NOT NULL,
    name character varying(200) NOT NULL,
    description text,
    factor character varying(100),
    factor_level character varying(100),
    is_control boolean DEFAULT false NOT NULL,
    replication_count smallint,
    plot_size_m2 numeric(10,2),
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    row_version integer DEFAULT 1 NOT NULL,
    CONSTRAINT experiment_treatments_plot_size_m2_check CHECK ((plot_size_m2 > (0)::numeric)),
    CONSTRAINT experiment_treatments_replication_count_check CHECK ((replication_count > 0))
);


--
-- Name: experiment_treatments_treatment_id_seq; Type: SEQUENCE; Schema: research; Owner: -
--

ALTER TABLE research.experiment_treatments ALTER COLUMN treatment_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME research.experiment_treatments_treatment_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: experiments; Type: TABLE; Schema: research; Owner: -
--

CREATE TABLE research.experiments (
    experiment_id bigint NOT NULL,
    project_id bigint NOT NULL,
    activity_id bigint,
    site_id bigint NOT NULL,
    crop_id bigint,
    lead_researcher_id bigint,
    experiment_code character varying(40) NOT NULL,
    title character varying(300) NOT NULL,
    hypothesis text,
    experimental_design character varying(40),
    season character varying(40),
    replications smallint,
    start_date date,
    end_date date,
    status character varying(15) DEFAULT 'planned'::character varying NOT NULL,
    conclusions text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    row_version integer DEFAULT 1 NOT NULL,
    custom_attributes jsonb DEFAULT '{}'::jsonb NOT NULL,
    CONSTRAINT ck_experiments_dates CHECK (((end_date IS NULL) OR (start_date IS NULL) OR (end_date >= start_date))),
    CONSTRAINT experiments_replications_check CHECK ((replications > 0)),
    CONSTRAINT experiments_status_check CHECK (((status)::text = ANY ((ARRAY['planned'::character varying, 'ongoing'::character varying, 'completed'::character varying, 'aborted'::character varying])::text[])))
);


--
-- Name: experiments_experiment_id_seq; Type: SEQUENCE; Schema: research; Owner: -
--

ALTER TABLE research.experiments ALTER COLUMN experiment_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME research.experiments_experiment_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: field_sites; Type: TABLE; Schema: research; Owner: -
--

CREATE TABLE research.field_sites (
    site_id bigint NOT NULL,
    institution_id bigint,
    name character varying(200) NOT NULL,
    site_type character varying(20) DEFAULT 'field'::character varying NOT NULL,
    country_code character(2) NOT NULL,
    region character varying(150),
    latitude numeric(9,6),
    longitude numeric(9,6),
    altitude_m numeric(7,2),
    soil_type character varying(100),
    climate_zone character varying(100),
    area_hectares numeric(10,2),
    is_active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    row_version integer DEFAULT 1 NOT NULL,
    CONSTRAINT field_sites_area_hectares_check CHECK ((area_hectares >= (0)::numeric)),
    CONSTRAINT field_sites_latitude_check CHECK (((latitude >= ('-90'::integer)::numeric) AND (latitude <= (90)::numeric))),
    CONSTRAINT field_sites_longitude_check CHECK (((longitude >= ('-180'::integer)::numeric) AND (longitude <= (180)::numeric))),
    CONSTRAINT field_sites_site_type_check CHECK (((site_type)::text = ANY ((ARRAY['field'::character varying, 'greenhouse'::character varying, 'laboratory'::character varying, 'screenhouse'::character varying, 'farm'::character varying, 'plot'::character varying])::text[])))
);


--
-- Name: field_sites_site_id_seq; Type: SEQUENCE; Schema: research; Owner: -
--

ALTER TABLE research.field_sites ALTER COLUMN site_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME research.field_sites_site_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: finance_counters; Type: TABLE; Schema: research; Owner: -
--

CREATE TABLE research.finance_counters (
    counter_key character varying(40) NOT NULL,
    last_value integer NOT NULL,
    CONSTRAINT finance_counters_last_value_check CHECK ((last_value >= 0))
);


--
-- Name: finance_receipts; Type: TABLE; Schema: research; Owner: -
--

CREATE TABLE research.finance_receipts (
    receipt_id bigint NOT NULL,
    receipt_no character varying(40) NOT NULL,
    issued_at timestamp with time zone DEFAULT now() NOT NULL,
    person_name character varying(200) NOT NULL,
    amount numeric(15,2) NOT NULL,
    currency character varying(3) DEFAULT 'USD'::character varying NOT NULL,
    description character varying(300) NOT NULL,
    debit_account character varying(160) NOT NULL,
    credit_account character varying(160) NOT NULL,
    project_id bigint,
    entry_id bigint,
    issued_by bigint,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT ck_finance_receipts_amount CHECK ((amount > (0)::numeric))
);


--
-- Name: finance_receipts_receipt_id_seq; Type: SEQUENCE; Schema: research; Owner: -
--

CREATE SEQUENCE research.finance_receipts_receipt_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: finance_receipts_receipt_id_seq; Type: SEQUENCE OWNED BY; Schema: research; Owner: -
--

ALTER SEQUENCE research.finance_receipts_receipt_id_seq OWNED BY research.finance_receipts.receipt_id;


--
-- Name: funding_sources; Type: TABLE; Schema: research; Owner: -
--

CREATE TABLE research.funding_sources (
    funding_source_id bigint NOT NULL,
    name character varying(255) NOT NULL,
    source_type character varying(30) DEFAULT 'grant_agency'::character varying NOT NULL,
    country_code character(2),
    contact_person character varying(150),
    contact_email character varying(255),
    website character varying(255),
    is_active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    row_version integer DEFAULT 1 NOT NULL,
    CONSTRAINT funding_sources_source_type_check CHECK (((source_type)::text = ANY ((ARRAY['government'::character varying, 'grant_agency'::character varying, 'foundation'::character varying, 'international_org'::character varying, 'industry'::character varying, 'university'::character varying, 'other'::character varying])::text[])))
);


--
-- Name: funding_sources_funding_source_id_seq; Type: SEQUENCE; Schema: research; Owner: -
--

ALTER TABLE research.funding_sources ALTER COLUMN funding_source_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME research.funding_sources_funding_source_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: institutions; Type: TABLE; Schema: research; Owner: -
--

CREATE TABLE research.institutions (
    institution_id bigint NOT NULL,
    name character varying(255) NOT NULL,
    institution_type character varying(30) DEFAULT 'university'::character varying NOT NULL,
    country_code character(2) NOT NULL,
    city character varying(100),
    website character varying(255),
    contact_email character varying(255),
    is_home_institution boolean DEFAULT false NOT NULL,
    is_active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    row_version integer DEFAULT 1 NOT NULL,
    CONSTRAINT institutions_institution_type_check CHECK (((institution_type)::text = ANY ((ARRAY['university'::character varying, 'research_institute'::character varying, 'ngo'::character varying, 'government'::character varying, 'private'::character varying, 'international_org'::character varying])::text[])))
);


--
-- Name: institutions_institution_id_seq; Type: SEQUENCE; Schema: research; Owner: -
--

ALTER TABLE research.institutions ALTER COLUMN institution_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME research.institutions_institution_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: journal_entries; Type: TABLE; Schema: research; Owner: -
--

CREATE TABLE research.journal_entries (
    entry_id bigint NOT NULL,
    entry_no character varying(30) NOT NULL,
    entry_at timestamp with time zone DEFAULT now() NOT NULL,
    description character varying(300) NOT NULL,
    currency character varying(3) DEFAULT 'USD'::character varying NOT NULL,
    project_id bigint,
    budget_id bigint,
    expense_id bigint,
    created_by bigint,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: journal_entries_entry_id_seq; Type: SEQUENCE; Schema: research; Owner: -
--

CREATE SEQUENCE research.journal_entries_entry_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: journal_entries_entry_id_seq; Type: SEQUENCE OWNED BY; Schema: research; Owner: -
--

ALTER SEQUENCE research.journal_entries_entry_id_seq OWNED BY research.journal_entries.entry_id;


--
-- Name: journal_lines; Type: TABLE; Schema: research; Owner: -
--

CREATE TABLE research.journal_lines (
    line_id bigint NOT NULL,
    entry_id bigint NOT NULL,
    account_id smallint NOT NULL,
    debit numeric(15,2) DEFAULT 0 NOT NULL,
    credit numeric(15,2) DEFAULT 0 NOT NULL,
    CONSTRAINT ck_journal_line_amount CHECK (((debit >= (0)::numeric) AND (credit >= (0)::numeric))),
    CONSTRAINT ck_journal_line_one_side CHECK ((((debit > (0)::numeric) AND (credit = (0)::numeric)) OR ((credit > (0)::numeric) AND (debit = (0)::numeric))))
);


--
-- Name: journal_lines_line_id_seq; Type: SEQUENCE; Schema: research; Owner: -
--

CREATE SEQUENCE research.journal_lines_line_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: journal_lines_line_id_seq; Type: SEQUENCE OWNED BY; Schema: research; Owner: -
--

ALTER SEQUENCE research.journal_lines_line_id_seq OWNED BY research.journal_lines.line_id;


--
-- Name: ledger_accounts; Type: TABLE; Schema: research; Owner: -
--

CREATE TABLE research.ledger_accounts (
    account_id smallint NOT NULL,
    code character varying(10) NOT NULL,
    name character varying(120) NOT NULL,
    account_type character varying(20) NOT NULL,
    is_active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT ck_ledger_accounts_type CHECK (((account_type)::text = ANY ((ARRAY['asset'::character varying, 'liability'::character varying, 'equity'::character varying, 'income'::character varying, 'expense'::character varying])::text[])))
);


--
-- Name: ledger_accounts_account_id_seq; Type: SEQUENCE; Schema: research; Owner: -
--

CREATE SEQUENCE research.ledger_accounts_account_id_seq
    AS smallint
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: ledger_accounts_account_id_seq; Type: SEQUENCE OWNED BY; Schema: research; Owner: -
--

ALTER SEQUENCE research.ledger_accounts_account_id_seq OWNED BY research.ledger_accounts.account_id;


--
-- Name: notifications; Type: TABLE; Schema: research; Owner: -
--

CREATE TABLE research.notifications (
    notification_id bigint NOT NULL,
    user_id bigint NOT NULL,
    title character varying(200) NOT NULL,
    message text NOT NULL,
    notification_type character varying(50) DEFAULT 'general'::character varying NOT NULL,
    entity_type character varying(50),
    entity_id bigint,
    is_read boolean DEFAULT false NOT NULL,
    read_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: notifications_notification_id_seq; Type: SEQUENCE; Schema: research; Owner: -
--

ALTER TABLE research.notifications ALTER COLUMN notification_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME research.notifications_notification_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: observation_units; Type: TABLE; Schema: research; Owner: -
--

CREATE TABLE research.observation_units (
    observation_unit_id bigint NOT NULL,
    code character varying(40) NOT NULL,
    name character varying(160) NOT NULL,
    unit_type character varying(30) NOT NULL,
    experiment_id bigint,
    treatment_id bigint,
    latitude numeric(9,6),
    longitude numeric(9,6),
    custom_attributes jsonb DEFAULT '{}'::jsonb NOT NULL,
    row_version integer DEFAULT 1 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT ck_observation_units_lat CHECK (((latitude IS NULL) OR ((latitude >= ('-90'::integer)::numeric) AND (latitude <= (90)::numeric)))),
    CONSTRAINT ck_observation_units_lon CHECK (((longitude IS NULL) OR ((longitude >= ('-180'::integer)::numeric) AND (longitude <= (180)::numeric)))),
    CONSTRAINT ck_observation_units_type CHECK (((unit_type)::text = ANY ((ARRAY['plot'::character varying, 'animal'::character varying, 'tree'::character varying, 'soil_sample'::character varying, 'household'::character varying, 'farm'::character varying, 'pond'::character varying])::text[])))
);


--
-- Name: observation_units_observation_unit_id_seq; Type: SEQUENCE; Schema: research; Owner: -
--

ALTER TABLE research.observation_units ALTER COLUMN observation_unit_id ADD GENERATED BY DEFAULT AS IDENTITY (
    SEQUENCE NAME research.observation_units_observation_unit_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: observations; Type: TABLE; Schema: research; Owner: -
--

CREATE TABLE research.observations (
    observation_id bigint NOT NULL,
    observation_unit_id bigint NOT NULL,
    parameter_id smallint NOT NULL,
    value_numeric numeric(18,6),
    value_text text,
    qc_status character varying(20) DEFAULT 'raw'::character varying NOT NULL,
    measured_on date DEFAULT CURRENT_DATE NOT NULL,
    latitude numeric(9,6),
    longitude numeric(9,6),
    source character varying(20) DEFAULT 'manual'::character varying NOT NULL,
    remarks text,
    recorded_by bigint,
    row_version integer DEFAULT 1 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT ck_observations_lat CHECK (((latitude IS NULL) OR ((latitude >= ('-90'::integer)::numeric) AND (latitude <= (90)::numeric)))),
    CONSTRAINT ck_observations_lon CHECK (((longitude IS NULL) OR ((longitude >= ('-180'::integer)::numeric) AND (longitude <= (180)::numeric)))),
    CONSTRAINT ck_observations_qc CHECK (((qc_status)::text = ANY ((ARRAY['raw'::character varying, 'validated'::character varying, 'flagged'::character varying, 'rejected'::character varying])::text[]))),
    CONSTRAINT ck_observations_source CHECK (((source)::text = ANY ((ARRAY['manual'::character varying, 'csv'::character varying, 'sensor'::character varying, 'web'::character varying])::text[]))),
    CONSTRAINT ck_observations_value CHECK (((value_numeric IS NOT NULL) OR (value_text IS NOT NULL)))
);


--
-- Name: observations_observation_id_seq; Type: SEQUENCE; Schema: research; Owner: -
--

ALTER TABLE research.observations ALTER COLUMN observation_id ADD GENERATED BY DEFAULT AS IDENTITY (
    SEQUENCE NAME research.observations_observation_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: paper_reviews; Type: TABLE; Schema: research; Owner: -
--

CREATE TABLE research.paper_reviews (
    review_id bigint NOT NULL,
    submission_id bigint NOT NULL,
    reviewer_id bigint NOT NULL,
    reviewer_role character varying(20) NOT NULL,
    decision character varying(20) NOT NULL,
    comments text NOT NULL,
    email_sent_at timestamp with time zone,
    decided_at timestamp with time zone DEFAULT now() NOT NULL,
    row_version integer DEFAULT 1 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    corrections text,
    feedback_user_id bigint,
    CONSTRAINT ck_paper_reviews_comments CHECK ((length(btrim(comments)) > 0)),
    CONSTRAINT ck_paper_reviews_decision CHECK (((decision)::text = ANY ((ARRAY['approved'::character varying, 'rejected'::character varying])::text[]))),
    CONSTRAINT ck_paper_reviews_role CHECK (((reviewer_role)::text = ANY ((ARRAY['supervisor'::character varying, 'reviewer'::character varying])::text[])))
);


--
-- Name: paper_reviews_review_id_seq; Type: SEQUENCE; Schema: research; Owner: -
--

ALTER TABLE research.paper_reviews ALTER COLUMN review_id ADD GENERATED BY DEFAULT AS IDENTITY (
    SEQUENCE NAME research.paper_reviews_review_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: paper_submissions; Type: TABLE; Schema: research; Owner: -
--

CREATE TABLE research.paper_submissions (
    submission_id bigint NOT NULL,
    title character varying(300) NOT NULL,
    summary text,
    status character varying(20) DEFAULT 'submitted'::character varying NOT NULL,
    version_no integer DEFAULT 1 NOT NULL,
    file_name character varying(255) NOT NULL,
    stored_path text NOT NULL,
    mime_type character varying(120) NOT NULL,
    file_size_bytes bigint NOT NULL,
    checksum_sha256 character(64) NOT NULL,
    client_token uuid NOT NULL,
    submitted_by bigint NOT NULL,
    policy_id smallint,
    row_version integer DEFAULT 1 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT ck_paper_submissions_size CHECK ((file_size_bytes > 0)),
    CONSTRAINT ck_paper_submissions_status CHECK (((status)::text = ANY ((ARRAY['submitted'::character varying, 'approved'::character varying, 'rejected'::character varying])::text[]))),
    CONSTRAINT ck_paper_submissions_version CHECK ((version_no >= 1))
);


--
-- Name: paper_submissions_submission_id_seq; Type: SEQUENCE; Schema: research; Owner: -
--

ALTER TABLE research.paper_submissions ALTER COLUMN submission_id ADD GENERATED BY DEFAULT AS IDENTITY (
    SEQUENCE NAME research.paper_submissions_submission_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: parameters; Type: TABLE; Schema: research; Owner: -
--

CREATE TABLE research.parameters (
    parameter_id smallint NOT NULL,
    code character varying(40) NOT NULL,
    name character varying(120) NOT NULL,
    category character varying(40) NOT NULL,
    data_type character varying(20) DEFAULT 'numeric'::character varying NOT NULL,
    unit_id smallint,
    min_value numeric(18,6),
    max_value numeric(18,6),
    description text,
    row_version integer DEFAULT 1 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT ck_parameters_range CHECK (((min_value IS NULL) OR (max_value IS NULL) OR (max_value >= min_value))),
    CONSTRAINT ck_parameters_type CHECK (((data_type)::text = ANY ((ARRAY['numeric'::character varying, 'text'::character varying, 'date'::character varying, 'boolean'::character varying])::text[])))
);


--
-- Name: parameters_parameter_id_seq; Type: SEQUENCE; Schema: research; Owner: -
--

ALTER TABLE research.parameters ALTER COLUMN parameter_id ADD GENERATED BY DEFAULT AS IDENTITY (
    SEQUENCE NAME research.parameters_parameter_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: project_code_counters; Type: TABLE; Schema: research; Owner: -
--

CREATE TABLE research.project_code_counters (
    code_year integer NOT NULL,
    last_value integer NOT NULL,
    CONSTRAINT project_code_counters_last_value_check CHECK ((last_value >= 0))
);


--
-- Name: project_funding; Type: TABLE; Schema: research; Owner: -
--

CREATE TABLE research.project_funding (
    project_funding_id bigint NOT NULL,
    project_id bigint NOT NULL,
    funding_source_id bigint NOT NULL,
    grant_number character varying(100),
    amount numeric(15,2) NOT NULL,
    currency character(3) DEFAULT 'USD'::bpchar NOT NULL,
    start_date date,
    end_date date,
    reporting_frequency character varying(15) DEFAULT 'quarterly'::character varying NOT NULL,
    status character varying(15) DEFAULT 'pending'::character varying NOT NULL,
    conditions text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    row_version integer DEFAULT 1 NOT NULL,
    CONSTRAINT ck_project_funding_dates CHECK (((end_date IS NULL) OR (start_date IS NULL) OR (end_date >= start_date))),
    CONSTRAINT project_funding_amount_check CHECK ((amount > (0)::numeric)),
    CONSTRAINT project_funding_reporting_frequency_check CHECK (((reporting_frequency)::text = ANY ((ARRAY['monthly'::character varying, 'quarterly'::character varying, 'biannual'::character varying, 'annual'::character varying, 'on_completion'::character varying])::text[]))),
    CONSTRAINT project_funding_status_check CHECK (((status)::text = ANY ((ARRAY['pending'::character varying, 'awarded'::character varying, 'active'::character varying, 'closed'::character varying, 'terminated'::character varying])::text[])))
);


--
-- Name: project_funding_project_funding_id_seq; Type: SEQUENCE; Schema: research; Owner: -
--

ALTER TABLE research.project_funding ALTER COLUMN project_funding_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME research.project_funding_project_funding_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: project_members; Type: TABLE; Schema: research; Owner: -
--

CREATE TABLE research.project_members (
    project_member_id bigint NOT NULL,
    project_id bigint NOT NULL,
    researcher_id bigint NOT NULL,
    member_role character varying(30) DEFAULT 'team_member'::character varying NOT NULL,
    time_commitment numeric(5,2),
    joined_on date DEFAULT CURRENT_DATE NOT NULL,
    left_on date,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    responsibility text,
    row_version integer DEFAULT 1 NOT NULL,
    CONSTRAINT ck_project_members_dates CHECK (((left_on IS NULL) OR (left_on >= joined_on))),
    CONSTRAINT ck_project_members_role CHECK (((member_role)::text = ANY ((ARRAY['principal_investigator'::character varying, 'co_investigator'::character varying, 'supervisor'::character varying, 'team_member'::character varying, 'field_technician'::character varying, 'student'::character varying, 'advisor'::character varying, 'collaborator'::character varying])::text[]))),
    CONSTRAINT project_members_time_commitment_check CHECK (((time_commitment >= (0)::numeric) AND (time_commitment <= (100)::numeric)))
);


--
-- Name: project_members_project_member_id_seq; Type: SEQUENCE; Schema: research; Owner: -
--

ALTER TABLE research.project_members ALTER COLUMN project_member_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME research.project_members_project_member_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: project_milestones; Type: TABLE; Schema: research; Owner: -
--

CREATE TABLE research.project_milestones (
    milestone_id bigint NOT NULL,
    project_id bigint NOT NULL,
    title character varying(200) NOT NULL,
    description text,
    due_date date NOT NULL,
    completed_on date,
    status character varying(15) DEFAULT 'pending'::character varying NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    row_version integer DEFAULT 1 NOT NULL,
    CONSTRAINT project_milestones_status_check CHECK (((status)::text = ANY ((ARRAY['pending'::character varying, 'achieved'::character varying, 'missed'::character varying, 'cancelled'::character varying])::text[])))
);


--
-- Name: project_milestones_milestone_id_seq; Type: SEQUENCE; Schema: research; Owner: -
--

ALTER TABLE research.project_milestones ALTER COLUMN milestone_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME research.project_milestones_milestone_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: project_partners; Type: TABLE; Schema: research; Owner: -
--

CREATE TABLE research.project_partners (
    project_partner_id bigint NOT NULL,
    project_id bigint NOT NULL,
    institution_id bigint NOT NULL,
    partner_role character varying(30) DEFAULT 'collaborator'::character varying NOT NULL,
    agreement_ref character varying(100),
    agreement_start date,
    agreement_end date,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    row_version integer DEFAULT 1 NOT NULL,
    CONSTRAINT ck_project_partners_dates CHECK (((agreement_end IS NULL) OR (agreement_start IS NULL) OR (agreement_end >= agreement_start))),
    CONSTRAINT project_partners_partner_role_check CHECK (((partner_role)::text = ANY ((ARRAY['lead'::character varying, 'co_lead'::character varying, 'collaborator'::character varying, 'data_provider'::character varying, 'funder_partner'::character varying, 'host_site'::character varying])::text[])))
);


--
-- Name: project_partners_project_partner_id_seq; Type: SEQUENCE; Schema: research; Owner: -
--

ALTER TABLE research.project_partners ALTER COLUMN project_partner_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME research.project_partners_project_partner_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: project_status_history; Type: TABLE; Schema: research; Owner: -
--

CREATE TABLE research.project_status_history (
    project_status_history_id bigint NOT NULL,
    project_id bigint NOT NULL,
    from_status character varying(20),
    to_status character varying(20) NOT NULL,
    changed_by bigint,
    reason text,
    changed_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: project_status_history_project_status_history_id_seq; Type: SEQUENCE; Schema: research; Owner: -
--

CREATE SEQUENCE research.project_status_history_project_status_history_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: project_status_history_project_status_history_id_seq; Type: SEQUENCE OWNED BY; Schema: research; Owner: -
--

ALTER SEQUENCE research.project_status_history_project_status_history_id_seq OWNED BY research.project_status_history.project_status_history_id;


--
-- Name: projects; Type: TABLE; Schema: research; Owner: -
--

CREATE TABLE research.projects (
    project_id bigint NOT NULL,
    project_code character varying(30) NOT NULL,
    title character varying(300) NOT NULL,
    abstract text,
    objectives text,
    status character varying(20) DEFAULT 'draft'::character varying NOT NULL,
    priority character varying(10) DEFAULT 'medium'::character varying NOT NULL,
    principal_investigator_id bigint NOT NULL,
    department_id bigint,
    research_area_id bigint,
    start_date date,
    end_date date,
    actual_end_date date,
    progress_percent numeric(5,2) DEFAULT 0 NOT NULL,
    keywords text[] DEFAULT '{}'::text[] NOT NULL,
    created_by bigint,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    research_category_id smallint,
    row_version integer DEFAULT 1 NOT NULL,
    custom_attributes jsonb DEFAULT '{}'::jsonb NOT NULL,
    CONSTRAINT ck_projects_dates CHECK (((end_date IS NULL) OR (start_date IS NULL) OR (end_date >= start_date))),
    CONSTRAINT ck_projects_status CHECK (((status)::text = ANY ((ARRAY['draft'::character varying, 'submitted'::character varying, 'under_review'::character varying, 'returned'::character varying, 'approved'::character varying, 'rejected'::character varying, 'ongoing'::character varying, 'completed'::character varying, 'suspended'::character varying])::text[]))),
    CONSTRAINT projects_priority_check CHECK (((priority)::text = ANY ((ARRAY['low'::character varying, 'medium'::character varying, 'high'::character varying, 'critical'::character varying])::text[]))),
    CONSTRAINT projects_progress_percent_check CHECK (((progress_percent >= (0)::numeric) AND (progress_percent <= (100)::numeric)))
);


--
-- Name: projects_project_id_seq; Type: SEQUENCE; Schema: research; Owner: -
--

ALTER TABLE research.projects ALTER COLUMN project_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME research.projects_project_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: proposal_reviews; Type: TABLE; Schema: research; Owner: -
--

CREATE TABLE research.proposal_reviews (
    proposal_review_id bigint NOT NULL,
    project_id bigint NOT NULL,
    submission_no integer NOT NULL,
    review_stage character varying(20) NOT NULL,
    reviewer_id bigint NOT NULL,
    decision character varying(20) NOT NULL,
    comments text,
    decided_at timestamp with time zone DEFAULT now() NOT NULL,
    row_version integer DEFAULT 1 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT ck_proposal_reviews_decision CHECK (((decision)::text = ANY ((ARRAY['recommend'::character varying, 'return'::character varying, 'approve'::character varying, 'reject'::character varying])::text[]))),
    CONSTRAINT ck_proposal_reviews_stage CHECK (((review_stage)::text = ANY ((ARRAY['supervisor'::character varying, 'committee'::character varying])::text[]))),
    CONSTRAINT proposal_reviews_submission_no_check CHECK ((submission_no >= 1))
);


--
-- Name: proposal_reviews_proposal_review_id_seq; Type: SEQUENCE; Schema: research; Owner: -
--

CREATE SEQUENCE research.proposal_reviews_proposal_review_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: proposal_reviews_proposal_review_id_seq; Type: SEQUENCE OWNED BY; Schema: research; Owner: -
--

ALTER SEQUENCE research.proposal_reviews_proposal_review_id_seq OWNED BY research.proposal_reviews.proposal_review_id;


--
-- Name: publication_authors; Type: TABLE; Schema: research; Owner: -
--

CREATE TABLE research.publication_authors (
    publication_author_id bigint NOT NULL,
    publication_id bigint NOT NULL,
    researcher_id bigint NOT NULL,
    author_order smallint NOT NULL,
    is_corresponding boolean DEFAULT false NOT NULL,
    affiliation_institution_id bigint,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT publication_authors_author_order_check CHECK ((author_order > 0))
);


--
-- Name: publication_authors_publication_author_id_seq; Type: SEQUENCE; Schema: research; Owner: -
--

ALTER TABLE research.publication_authors ALTER COLUMN publication_author_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME research.publication_authors_publication_author_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: publication_venues; Type: TABLE; Schema: research; Owner: -
--

CREATE TABLE research.publication_venues (
    venue_id bigint NOT NULL,
    name character varying(300) NOT NULL,
    venue_type character varying(20) DEFAULT 'journal'::character varying NOT NULL,
    issn character varying(9),
    publisher character varying(200),
    impact_factor numeric(6,3),
    country_code character(2),
    is_open_access boolean DEFAULT false NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    row_version integer DEFAULT 1 NOT NULL,
    CONSTRAINT publication_venues_impact_factor_check CHECK ((impact_factor >= (0)::numeric)),
    CONSTRAINT publication_venues_issn_check CHECK (((issn)::text ~ '^\d{4}-\d{3}[\dX]$'::text)),
    CONSTRAINT publication_venues_venue_type_check CHECK (((venue_type)::text = ANY ((ARRAY['journal'::character varying, 'conference'::character varying, 'book'::character varying, 'repository'::character varying, 'report_series'::character varying])::text[])))
);


--
-- Name: publication_venues_venue_id_seq; Type: SEQUENCE; Schema: research; Owner: -
--

ALTER TABLE research.publication_venues ALTER COLUMN venue_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME research.publication_venues_venue_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: publications; Type: TABLE; Schema: research; Owner: -
--

CREATE TABLE research.publications (
    publication_id bigint NOT NULL,
    project_id bigint,
    experiment_id bigint,
    venue_id bigint,
    title character varying(500) NOT NULL,
    abstract text,
    doi character varying(255),
    status character varying(20) DEFAULT 'draft'::character varying NOT NULL,
    submission_date date,
    publication_date date,
    volume character varying(20),
    issue character varying(20),
    pages character varying(30),
    citation_count integer DEFAULT 0 NOT NULL,
    is_open_access boolean DEFAULT false NOT NULL,
    keywords text[] DEFAULT '{}'::text[] NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    row_version integer DEFAULT 1 NOT NULL,
    CONSTRAINT publications_citation_count_check CHECK ((citation_count >= 0)),
    CONSTRAINT publications_status_check CHECK (((status)::text = ANY ((ARRAY['draft'::character varying, 'internal_review'::character varying, 'submitted'::character varying, 'under_review'::character varying, 'revision'::character varying, 'accepted'::character varying, 'published'::character varying, 'rejected'::character varying, 'withdrawn'::character varying])::text[])))
);


--
-- Name: publications_publication_id_seq; Type: SEQUENCE; Schema: research; Owner: -
--

ALTER TABLE research.publications ALTER COLUMN publication_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME research.publications_publication_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: report_reviews; Type: TABLE; Schema: research; Owner: -
--

CREATE TABLE research.report_reviews (
    review_id bigint NOT NULL,
    report_id bigint NOT NULL,
    reviewer_id bigint NOT NULL,
    decision character varying(20) NOT NULL,
    comments text,
    reviewed_at timestamp with time zone DEFAULT now() NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT report_reviews_decision_check CHECK (((decision)::text = ANY ((ARRAY['approved'::character varying, 'rejected'::character varying, 'revision_requested'::character varying, 'commented'::character varying])::text[])))
);


--
-- Name: report_reviews_review_id_seq; Type: SEQUENCE; Schema: research; Owner: -
--

ALTER TABLE research.report_reviews ALTER COLUMN review_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME research.report_reviews_review_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: reports; Type: TABLE; Schema: research; Owner: -
--

CREATE TABLE research.reports (
    report_id bigint NOT NULL,
    project_id bigint NOT NULL,
    project_funding_id bigint,
    report_type character varying(20) NOT NULL,
    title character varying(300) NOT NULL,
    period_start date,
    period_end date,
    summary text,
    status character varying(20) DEFAULT 'draft'::character varying NOT NULL,
    due_date date,
    submitted_by bigint,
    submitted_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    row_version integer DEFAULT 1 NOT NULL,
    CONSTRAINT ck_reports_period CHECK (((period_end IS NULL) OR (period_start IS NULL) OR (period_end >= period_start))),
    CONSTRAINT reports_report_type_check CHECK (((report_type)::text = ANY ((ARRAY['progress'::character varying, 'financial'::character varying, 'donor'::character varying, 'technical'::character varying, 'final'::character varying, 'ethics'::character varying])::text[]))),
    CONSTRAINT reports_status_check CHECK (((status)::text = ANY ((ARRAY['draft'::character varying, 'submitted'::character varying, 'under_review'::character varying, 'revision_requested'::character varying, 'approved'::character varying, 'rejected'::character varying])::text[])))
);


--
-- Name: reports_report_id_seq; Type: SEQUENCE; Schema: research; Owner: -
--

ALTER TABLE research.reports ALTER COLUMN report_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME research.reports_report_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: research_areas; Type: TABLE; Schema: research; Owner: -
--

CREATE TABLE research.research_areas (
    research_area_id bigint NOT NULL,
    name character varying(150) NOT NULL,
    description text,
    parent_area_id bigint,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    row_version integer DEFAULT 1 NOT NULL
);


--
-- Name: research_areas_research_area_id_seq; Type: SEQUENCE; Schema: research; Owner: -
--

ALTER TABLE research.research_areas ALTER COLUMN research_area_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME research.research_areas_research_area_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: research_categories; Type: TABLE; Schema: research; Owner: -
--

CREATE TABLE research.research_categories (
    research_category_id smallint NOT NULL,
    name character varying(80) NOT NULL,
    description text,
    row_version integer DEFAULT 1 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: research_categories_research_category_id_seq; Type: SEQUENCE; Schema: research; Owner: -
--

CREATE SEQUENCE research.research_categories_research_category_id_seq
    AS smallint
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: research_categories_research_category_id_seq; Type: SEQUENCE OWNED BY; Schema: research; Owner: -
--

ALTER SEQUENCE research.research_categories_research_category_id_seq OWNED BY research.research_categories.research_category_id;


--
-- Name: research_templates; Type: TABLE; Schema: research; Owner: -
--

CREATE TABLE research.research_templates (
    template_id smallint NOT NULL,
    code character varying(40) NOT NULL,
    name character varying(120) NOT NULL,
    summary text,
    definition jsonb DEFAULT '{}'::jsonb NOT NULL,
    row_version integer DEFAULT 1 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: research_templates_template_id_seq; Type: SEQUENCE; Schema: research; Owner: -
--

ALTER TABLE research.research_templates ALTER COLUMN template_id ADD GENERATED BY DEFAULT AS IDENTITY (
    SEQUENCE NAME research.research_templates_template_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: researcher_qualifications; Type: TABLE; Schema: research; Owner: -
--

CREATE TABLE research.researcher_qualifications (
    qualification_id bigint NOT NULL,
    researcher_id bigint NOT NULL,
    degree_level character varying(20) NOT NULL,
    field_of_study character varying(200) NOT NULL,
    institution character varying(200) NOT NULL,
    year_awarded smallint NOT NULL,
    row_version integer DEFAULT 1 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT ck_qualifications_degree CHECK (((degree_level)::text = ANY ((ARRAY['certificate'::character varying, 'diploma'::character varying, 'bachelor'::character varying, 'master'::character varying, 'doctorate'::character varying, 'other'::character varying])::text[]))),
    CONSTRAINT ck_qualifications_year CHECK (((year_awarded >= 1900) AND (year_awarded <= 2100)))
);


--
-- Name: researcher_qualifications_qualification_id_seq; Type: SEQUENCE; Schema: research; Owner: -
--

CREATE SEQUENCE research.researcher_qualifications_qualification_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: researcher_qualifications_qualification_id_seq; Type: SEQUENCE OWNED BY; Schema: research; Owner: -
--

ALTER SEQUENCE research.researcher_qualifications_qualification_id_seq OWNED BY research.researcher_qualifications.qualification_id;


--
-- Name: researcher_research_areas; Type: TABLE; Schema: research; Owner: -
--

CREATE TABLE research.researcher_research_areas (
    researcher_id bigint NOT NULL,
    research_area_id bigint NOT NULL,
    is_primary boolean DEFAULT false NOT NULL
);


--
-- Name: researchers; Type: TABLE; Schema: research; Owner: -
--

CREATE TABLE research.researchers (
    researcher_id bigint NOT NULL,
    user_id bigint,
    institution_id bigint NOT NULL,
    department_id bigint,
    title character varying(20),
    first_name character varying(100) NOT NULL,
    last_name character varying(100) NOT NULL,
    email character varying(255) NOT NULL,
    phone character varying(30),
    orcid character(19),
    "position" character varying(100),
    bio text,
    is_external boolean DEFAULT false NOT NULL,
    is_active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    staff_number character varying(40),
    row_version integer DEFAULT 1 NOT NULL,
    CONSTRAINT researchers_orcid_check CHECK ((orcid ~ '^\d{4}-\d{4}-\d{4}-\d{3}[\dX]$'::text))
);


--
-- Name: researchers_researcher_id_seq; Type: SEQUENCE; Schema: research; Owner: -
--

ALTER TABLE research.researchers ALTER COLUMN researcher_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME research.researchers_researcher_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: roles; Type: TABLE; Schema: research; Owner: -
--

CREATE TABLE research.roles (
    role_id smallint NOT NULL,
    role_name character varying(50) NOT NULL,
    description text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    row_version integer DEFAULT 1 NOT NULL
);


--
-- Name: roles_role_id_seq; Type: SEQUENCE; Schema: research; Owner: -
--

ALTER TABLE research.roles ALTER COLUMN role_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME research.roles_role_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: task_history; Type: TABLE; Schema: research; Owner: -
--

CREATE TABLE research.task_history (
    task_history_id bigint NOT NULL,
    activity_id bigint NOT NULL,
    changed_by bigint,
    old_status character varying(15),
    new_status character varying(15) NOT NULL,
    progress_percent numeric(5,2),
    note text,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: task_history_task_history_id_seq; Type: SEQUENCE; Schema: research; Owner: -
--

CREATE SEQUENCE research.task_history_task_history_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: task_history_task_history_id_seq; Type: SEQUENCE OWNED BY; Schema: research; Owner: -
--

ALTER SEQUENCE research.task_history_task_history_id_seq OWNED BY research.task_history.task_history_id;


--
-- Name: unit_conversions; Type: TABLE; Schema: research; Owner: -
--

CREATE TABLE research.unit_conversions (
    conversion_id smallint NOT NULL,
    from_unit_id smallint NOT NULL,
    to_unit_id smallint NOT NULL,
    factor numeric(18,8) NOT NULL,
    row_version integer DEFAULT 1 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT ck_unit_conversions_distinct CHECK ((from_unit_id <> to_unit_id)),
    CONSTRAINT ck_unit_conversions_factor CHECK ((factor > (0)::numeric))
);


--
-- Name: unit_conversions_conversion_id_seq; Type: SEQUENCE; Schema: research; Owner: -
--

ALTER TABLE research.unit_conversions ALTER COLUMN conversion_id ADD GENERATED BY DEFAULT AS IDENTITY (
    SEQUENCE NAME research.unit_conversions_conversion_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: units; Type: TABLE; Schema: research; Owner: -
--

CREATE TABLE research.units (
    unit_id smallint NOT NULL,
    code character varying(30) NOT NULL,
    name character varying(80) NOT NULL,
    dimension character varying(40) DEFAULT 'other'::character varying NOT NULL,
    row_version integer DEFAULT 1 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: units_unit_id_seq; Type: SEQUENCE; Schema: research; Owner: -
--

ALTER TABLE research.units ALTER COLUMN unit_id ADD GENERATED BY DEFAULT AS IDENTITY (
    SEQUENCE NAME research.units_unit_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: upload_policies; Type: TABLE; Schema: research; Owner: -
--

CREATE TABLE research.upload_policies (
    policy_id smallint NOT NULL,
    allowed_extensions text[] NOT NULL,
    max_size_mb integer NOT NULL,
    set_by bigint,
    is_active boolean DEFAULT true NOT NULL,
    row_version integer DEFAULT 1 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT ck_upload_policies_extensions CHECK (((cardinality(allowed_extensions) >= 1) AND (allowed_extensions <@ ARRAY['pdf'::text, 'doc'::text, 'docx'::text, 'xls'::text, 'xlsx'::text, 'csv'::text, 'txt'::text, 'png'::text, 'jpg'::text, 'jpeg'::text, 'ppt'::text, 'pptx'::text, 'zip'::text]))),
    CONSTRAINT ck_upload_policies_size CHECK (((max_size_mb >= 1) AND (max_size_mb <= 100)))
);


--
-- Name: upload_policies_policy_id_seq; Type: SEQUENCE; Schema: research; Owner: -
--

ALTER TABLE research.upload_policies ALTER COLUMN policy_id ADD GENERATED BY DEFAULT AS IDENTITY (
    SEQUENCE NAME research.upload_policies_policy_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: user_roles; Type: TABLE; Schema: research; Owner: -
--

CREATE TABLE research.user_roles (
    user_id bigint NOT NULL,
    role_id smallint NOT NULL,
    assigned_by bigint,
    assigned_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: users; Type: TABLE; Schema: research; Owner: -
--

CREATE TABLE research.users (
    user_id bigint NOT NULL,
    username character varying(50) NOT NULL,
    email character varying(255) NOT NULL,
    password_hash text NOT NULL,
    is_active boolean DEFAULT true NOT NULL,
    failed_login_attempts smallint DEFAULT 0 NOT NULL,
    locked_until timestamp with time zone,
    last_login_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    row_version integer DEFAULT 1 NOT NULL,
    CONSTRAINT ck_users_email CHECK (((email)::text ~* '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$'::text))
);


--
-- Name: users_user_id_seq; Type: SEQUENCE; Schema: research; Owner: -
--

ALTER TABLE research.users ALTER COLUMN user_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME research.users_user_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: v_project_budget_summary; Type: VIEW; Schema: research; Owner: -
--

CREATE VIEW research.v_project_budget_summary AS
 SELECT p.project_id,
    p.project_code,
    p.title,
    b.currency,
    b.allocated,
    COALESCE(e.approved, (0)::numeric) AS spent,
    COALESCE(e.pending, (0)::numeric) AS pending_expenses,
    (b.allocated - COALESCE(e.approved, (0)::numeric)) AS remaining,
        CASE
            WHEN (b.allocated > (0)::numeric) THEN round(((COALESCE(e.approved, (0)::numeric) * 100.0) / b.allocated), 2)
            ELSE (0)::numeric
        END AS utilization_percent
   FROM ((research.projects p
     JOIN ( SELECT budgets.project_id,
            budgets.currency,
            sum(budgets.allocated_amount) AS allocated
           FROM research.budgets
          GROUP BY budgets.project_id, budgets.currency) b ON ((b.project_id = p.project_id)))
     LEFT JOIN ( SELECT bd.project_id,
            bd.currency,
            sum(x.amount) FILTER (WHERE ((x.status)::text = ANY ((ARRAY['approved'::character varying, 'paid'::character varying])::text[]))) AS approved,
            sum(x.amount) FILTER (WHERE ((x.status)::text = 'pending'::text)) AS pending
           FROM (research.expenses x
             JOIN research.budgets bd ON ((bd.budget_id = x.budget_id)))
          GROUP BY bd.project_id, bd.currency) e ON (((e.project_id = b.project_id) AND (e.currency = b.currency))));


--
-- Name: v_project_dashboard; Type: VIEW; Schema: research; Owner: -
--

CREATE VIEW research.v_project_dashboard AS
 SELECT p.project_id,
    p.project_code,
    p.title,
    p.status,
    p.priority,
    (((r.first_name)::text || ' '::text) || (r.last_name)::text) AS principal_investigator,
    p.start_date,
    p.end_date,
    p.progress_percent,
        CASE
            WHEN ((p.start_date IS NULL) OR (p.end_date IS NULL) OR (p.end_date = p.start_date)) THEN NULL::numeric
            ELSE LEAST((100)::numeric, GREATEST((0)::numeric, round(((((CURRENT_DATE - p.start_date))::numeric * (100)::numeric) / ((p.end_date - p.start_date))::numeric), 2)))
        END AS time_elapsed_percent,
    ( SELECT count(*) AS count
           FROM research.project_members m
          WHERE ((m.project_id = p.project_id) AND (m.left_on IS NULL))) AS active_members,
    ( SELECT count(*) AS count
           FROM research.project_partners pp
          WHERE (pp.project_id = p.project_id)) AS partners,
    ( SELECT count(*) AS count
           FROM research.activities a
          WHERE (a.project_id = p.project_id)) AS total_activities,
    ( SELECT count(*) AS count
           FROM research.activities a
          WHERE ((a.project_id = p.project_id) AND ((a.status)::text = ANY ((ARRAY['not_started'::character varying, 'in_progress'::character varying, 'delayed'::character varying])::text[])) AND (a.end_date < CURRENT_DATE))) AS overdue_activities,
    ( SELECT count(*) AS count
           FROM research.project_milestones ms
          WHERE ((ms.project_id = p.project_id) AND ((ms.status)::text = 'pending'::text) AND (ms.due_date < CURRENT_DATE))) AS overdue_milestones,
    ( SELECT count(*) AS count
           FROM research.experiments ex
          WHERE (ex.project_id = p.project_id)) AS experiments,
    ( SELECT count(*) AS count
           FROM research.reports rp
          WHERE (rp.project_id = p.project_id)) AS reports,
    ( SELECT count(*) AS count
           FROM research.publications pb
          WHERE ((pb.project_id = p.project_id) AND ((pb.status)::text = 'published'::text))) AS published_papers
   FROM (research.projects p
     JOIN research.researchers r ON ((r.researcher_id = p.principal_investigator_id)));


--
-- Name: v_publication_summary; Type: VIEW; Schema: research; Owner: -
--

CREATE VIEW research.v_publication_summary AS
 SELECT pb.publication_id,
    pb.title,
    pb.doi,
    pb.status,
    pb.publication_date,
    pb.citation_count,
    v.name AS venue,
    v.impact_factor,
    pr.project_code,
    ( SELECT string_agg(((((r.last_name)::text || ', '::text) || "left"((r.first_name)::text, 1)) || '.'::text), '; '::text ORDER BY pa.author_order) AS string_agg
           FROM (research.publication_authors pa
             JOIN research.researchers r ON ((r.researcher_id = pa.researcher_id)))
          WHERE (pa.publication_id = pb.publication_id)) AS authors
   FROM ((research.publications pb
     LEFT JOIN research.publication_venues v ON ((v.venue_id = pb.venue_id)))
     LEFT JOIN research.projects pr ON ((pr.project_id = pb.project_id)));


--
-- Name: v_researcher_summary; Type: VIEW; Schema: research; Owner: -
--

CREATE VIEW research.v_researcher_summary AS
 SELECT r.researcher_id,
    (((r.first_name)::text || ' '::text) || (r.last_name)::text) AS researcher_name,
    i.name AS institution,
    i.country_code,
    ( SELECT count(*) AS count
           FROM research.project_members m
          WHERE ((m.researcher_id = r.researcher_id) AND (m.left_on IS NULL))) AS active_projects,
    ( SELECT count(*) AS count
           FROM (research.publication_authors pa
             JOIN research.publications pb ON ((pb.publication_id = pa.publication_id)))
          WHERE ((pa.researcher_id = r.researcher_id) AND ((pb.status)::text = 'published'::text))) AS published_papers,
    ( SELECT COALESCE(sum(pb.citation_count), (0)::bigint) AS "coalesce"
           FROM (research.publication_authors pa
             JOIN research.publications pb ON ((pb.publication_id = pa.publication_id)))
          WHERE (pa.researcher_id = r.researcher_id)) AS total_citations
   FROM (research.researchers r
     JOIN research.institutions i ON ((i.institution_id = r.institution_id)));


--
-- Name: web_extracts; Type: TABLE; Schema: research; Owner: -
--

CREATE TABLE research.web_extracts (
    extract_id bigint NOT NULL,
    source_url text NOT NULL,
    page_title character varying(300),
    summary text,
    content jsonb NOT NULL,
    retrieved_at timestamp with time zone DEFAULT now() NOT NULL,
    recorded_by bigint,
    row_version integer DEFAULT 1 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: web_extracts_extract_id_seq; Type: SEQUENCE; Schema: research; Owner: -
--

ALTER TABLE research.web_extracts ALTER COLUMN extract_id ADD GENERATED BY DEFAULT AS IDENTITY (
    SEQUENCE NAME research.web_extracts_extract_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: finance_receipts receipt_id; Type: DEFAULT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.finance_receipts ALTER COLUMN receipt_id SET DEFAULT nextval('research.finance_receipts_receipt_id_seq'::regclass);


--
-- Name: journal_entries entry_id; Type: DEFAULT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.journal_entries ALTER COLUMN entry_id SET DEFAULT nextval('research.journal_entries_entry_id_seq'::regclass);


--
-- Name: journal_lines line_id; Type: DEFAULT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.journal_lines ALTER COLUMN line_id SET DEFAULT nextval('research.journal_lines_line_id_seq'::regclass);


--
-- Name: ledger_accounts account_id; Type: DEFAULT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.ledger_accounts ALTER COLUMN account_id SET DEFAULT nextval('research.ledger_accounts_account_id_seq'::regclass);


--
-- Name: project_status_history project_status_history_id; Type: DEFAULT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.project_status_history ALTER COLUMN project_status_history_id SET DEFAULT nextval('research.project_status_history_project_status_history_id_seq'::regclass);


--
-- Name: proposal_reviews proposal_review_id; Type: DEFAULT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.proposal_reviews ALTER COLUMN proposal_review_id SET DEFAULT nextval('research.proposal_reviews_proposal_review_id_seq'::regclass);


--
-- Name: research_categories research_category_id; Type: DEFAULT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.research_categories ALTER COLUMN research_category_id SET DEFAULT nextval('research.research_categories_research_category_id_seq'::regclass);


--
-- Name: researcher_qualifications qualification_id; Type: DEFAULT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.researcher_qualifications ALTER COLUMN qualification_id SET DEFAULT nextval('research.researcher_qualifications_qualification_id_seq'::regclass);


--
-- Name: task_history task_history_id; Type: DEFAULT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.task_history ALTER COLUMN task_history_id SET DEFAULT nextval('research.task_history_task_history_id_seq'::regclass);


--
-- Name: account_access account_access_account_id_key; Type: CONSTRAINT; Schema: django_app; Owner: -
--

ALTER TABLE ONLY django_app.account_access
    ADD CONSTRAINT account_access_account_id_key UNIQUE (account_id);


--
-- Name: account_access account_access_pkey; Type: CONSTRAINT; Schema: django_app; Owner: -
--

ALTER TABLE ONLY django_app.account_access
    ADD CONSTRAINT account_access_pkey PRIMARY KEY (account_access_id);


--
-- Name: auth_group auth_group_name_key; Type: CONSTRAINT; Schema: django_app; Owner: -
--

ALTER TABLE ONLY django_app.auth_group
    ADD CONSTRAINT auth_group_name_key UNIQUE (name);


--
-- Name: auth_group_permissions auth_group_permissions_group_id_permission_id_0cd325b0_uniq; Type: CONSTRAINT; Schema: django_app; Owner: -
--

ALTER TABLE ONLY django_app.auth_group_permissions
    ADD CONSTRAINT auth_group_permissions_group_id_permission_id_0cd325b0_uniq UNIQUE (group_id, permission_id);


--
-- Name: auth_group_permissions auth_group_permissions_pkey; Type: CONSTRAINT; Schema: django_app; Owner: -
--

ALTER TABLE ONLY django_app.auth_group_permissions
    ADD CONSTRAINT auth_group_permissions_pkey PRIMARY KEY (id);


--
-- Name: auth_group auth_group_pkey; Type: CONSTRAINT; Schema: django_app; Owner: -
--

ALTER TABLE ONLY django_app.auth_group
    ADD CONSTRAINT auth_group_pkey PRIMARY KEY (id);


--
-- Name: auth_permission auth_permission_content_type_id_codename_01ab375a_uniq; Type: CONSTRAINT; Schema: django_app; Owner: -
--

ALTER TABLE ONLY django_app.auth_permission
    ADD CONSTRAINT auth_permission_content_type_id_codename_01ab375a_uniq UNIQUE (content_type_id, codename);


--
-- Name: auth_permission auth_permission_pkey; Type: CONSTRAINT; Schema: django_app; Owner: -
--

ALTER TABLE ONLY django_app.auth_permission
    ADD CONSTRAINT auth_permission_pkey PRIMARY KEY (id);


--
-- Name: auth_user_groups auth_user_groups_pkey; Type: CONSTRAINT; Schema: django_app; Owner: -
--

ALTER TABLE ONLY django_app.auth_user_groups
    ADD CONSTRAINT auth_user_groups_pkey PRIMARY KEY (id);


--
-- Name: auth_user_groups auth_user_groups_user_id_group_id_94350c0c_uniq; Type: CONSTRAINT; Schema: django_app; Owner: -
--

ALTER TABLE ONLY django_app.auth_user_groups
    ADD CONSTRAINT auth_user_groups_user_id_group_id_94350c0c_uniq UNIQUE (user_id, group_id);


--
-- Name: auth_user auth_user_pkey; Type: CONSTRAINT; Schema: django_app; Owner: -
--

ALTER TABLE ONLY django_app.auth_user
    ADD CONSTRAINT auth_user_pkey PRIMARY KEY (id);


--
-- Name: auth_user_user_permissions auth_user_user_permissions_pkey; Type: CONSTRAINT; Schema: django_app; Owner: -
--

ALTER TABLE ONLY django_app.auth_user_user_permissions
    ADD CONSTRAINT auth_user_user_permissions_pkey PRIMARY KEY (id);


--
-- Name: auth_user_user_permissions auth_user_user_permissions_user_id_permission_id_14a6b632_uniq; Type: CONSTRAINT; Schema: django_app; Owner: -
--

ALTER TABLE ONLY django_app.auth_user_user_permissions
    ADD CONSTRAINT auth_user_user_permissions_user_id_permission_id_14a6b632_uniq UNIQUE (user_id, permission_id);


--
-- Name: auth_user auth_user_username_key; Type: CONSTRAINT; Schema: django_app; Owner: -
--

ALTER TABLE ONLY django_app.auth_user
    ADD CONSTRAINT auth_user_username_key UNIQUE (username);


--
-- Name: django_admin_log django_admin_log_pkey; Type: CONSTRAINT; Schema: django_app; Owner: -
--

ALTER TABLE ONLY django_app.django_admin_log
    ADD CONSTRAINT django_admin_log_pkey PRIMARY KEY (id);


--
-- Name: django_content_type django_content_type_app_label_model_76bd3d3b_uniq; Type: CONSTRAINT; Schema: django_app; Owner: -
--

ALTER TABLE ONLY django_app.django_content_type
    ADD CONSTRAINT django_content_type_app_label_model_76bd3d3b_uniq UNIQUE (app_label, model);


--
-- Name: django_content_type django_content_type_pkey; Type: CONSTRAINT; Schema: django_app; Owner: -
--

ALTER TABLE ONLY django_app.django_content_type
    ADD CONSTRAINT django_content_type_pkey PRIMARY KEY (id);


--
-- Name: django_migrations django_migrations_pkey; Type: CONSTRAINT; Schema: django_app; Owner: -
--

ALTER TABLE ONLY django_app.django_migrations
    ADD CONSTRAINT django_migrations_pkey PRIMARY KEY (id);


--
-- Name: django_session django_session_pkey; Type: CONSTRAINT; Schema: django_app; Owner: -
--

ALTER TABLE ONLY django_app.django_session
    ADD CONSTRAINT django_session_pkey PRIMARY KEY (session_key);


--
-- Name: email_otp email_otp_pkey; Type: CONSTRAINT; Schema: django_app; Owner: -
--

ALTER TABLE ONLY django_app.email_otp
    ADD CONSTRAINT email_otp_pkey PRIMARY KEY (email_otp_id);


--
-- Name: activities activities_pkey; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.activities
    ADD CONSTRAINT activities_pkey PRIMARY KEY (activity_id);


--
-- Name: audit_logs audit_logs_pkey; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.audit_logs
    ADD CONSTRAINT audit_logs_pkey PRIMARY KEY (audit_id);


--
-- Name: budget_categories budget_categories_name_key; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.budget_categories
    ADD CONSTRAINT budget_categories_name_key UNIQUE (name);


--
-- Name: budget_categories budget_categories_pkey; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.budget_categories
    ADD CONSTRAINT budget_categories_pkey PRIMARY KEY (budget_category_id);


--
-- Name: budgets budgets_pkey; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.budgets
    ADD CONSTRAINT budgets_pkey PRIMARY KEY (budget_id);


--
-- Name: crops crops_pkey; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.crops
    ADD CONSTRAINT crops_pkey PRIMARY KEY (crop_id);


--
-- Name: dataset_versions dataset_versions_pkey; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.dataset_versions
    ADD CONSTRAINT dataset_versions_pkey PRIMARY KEY (dataset_version_id);


--
-- Name: departments departments_pkey; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.departments
    ADD CONSTRAINT departments_pkey PRIMARY KEY (department_id);


--
-- Name: documents documents_pkey; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.documents
    ADD CONSTRAINT documents_pkey PRIMARY KEY (document_id);


--
-- Name: equipment equipment_pkey; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.equipment
    ADD CONSTRAINT equipment_pkey PRIMARY KEY (equipment_id);


--
-- Name: ethics_approvals ethics_approvals_pkey; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.ethics_approvals
    ADD CONSTRAINT ethics_approvals_pkey PRIMARY KEY (ethics_approval_id);


--
-- Name: expenses expenses_pkey; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.expenses
    ADD CONSTRAINT expenses_pkey PRIMARY KEY (expense_id);


--
-- Name: experiment_measurements experiment_measurements_pkey; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.experiment_measurements
    ADD CONSTRAINT experiment_measurements_pkey PRIMARY KEY (measurement_id);


--
-- Name: experiment_treatments experiment_treatments_pkey; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.experiment_treatments
    ADD CONSTRAINT experiment_treatments_pkey PRIMARY KEY (treatment_id);


--
-- Name: experiments experiments_experiment_code_key; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.experiments
    ADD CONSTRAINT experiments_experiment_code_key UNIQUE (experiment_code);


--
-- Name: experiments experiments_pkey; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.experiments
    ADD CONSTRAINT experiments_pkey PRIMARY KEY (experiment_id);


--
-- Name: field_sites field_sites_pkey; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.field_sites
    ADD CONSTRAINT field_sites_pkey PRIMARY KEY (site_id);


--
-- Name: finance_counters finance_counters_pkey; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.finance_counters
    ADD CONSTRAINT finance_counters_pkey PRIMARY KEY (counter_key);


--
-- Name: finance_receipts finance_receipts_pkey; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.finance_receipts
    ADD CONSTRAINT finance_receipts_pkey PRIMARY KEY (receipt_id);


--
-- Name: finance_receipts finance_receipts_receipt_no_key; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.finance_receipts
    ADD CONSTRAINT finance_receipts_receipt_no_key UNIQUE (receipt_no);


--
-- Name: funding_sources funding_sources_pkey; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.funding_sources
    ADD CONSTRAINT funding_sources_pkey PRIMARY KEY (funding_source_id);


--
-- Name: institutions institutions_pkey; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.institutions
    ADD CONSTRAINT institutions_pkey PRIMARY KEY (institution_id);


--
-- Name: journal_entries journal_entries_entry_no_key; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.journal_entries
    ADD CONSTRAINT journal_entries_entry_no_key UNIQUE (entry_no);


--
-- Name: journal_entries journal_entries_pkey; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.journal_entries
    ADD CONSTRAINT journal_entries_pkey PRIMARY KEY (entry_id);


--
-- Name: journal_lines journal_lines_pkey; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.journal_lines
    ADD CONSTRAINT journal_lines_pkey PRIMARY KEY (line_id);


--
-- Name: ledger_accounts ledger_accounts_code_key; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.ledger_accounts
    ADD CONSTRAINT ledger_accounts_code_key UNIQUE (code);


--
-- Name: ledger_accounts ledger_accounts_pkey; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.ledger_accounts
    ADD CONSTRAINT ledger_accounts_pkey PRIMARY KEY (account_id);


--
-- Name: notifications notifications_pkey; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.notifications
    ADD CONSTRAINT notifications_pkey PRIMARY KEY (notification_id);


--
-- Name: observation_units observation_units_code_key; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.observation_units
    ADD CONSTRAINT observation_units_code_key UNIQUE (code);


--
-- Name: observation_units observation_units_pkey; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.observation_units
    ADD CONSTRAINT observation_units_pkey PRIMARY KEY (observation_unit_id);


--
-- Name: observations observations_pkey; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.observations
    ADD CONSTRAINT observations_pkey PRIMARY KEY (observation_id);


--
-- Name: paper_reviews paper_reviews_pkey; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.paper_reviews
    ADD CONSTRAINT paper_reviews_pkey PRIMARY KEY (review_id);


--
-- Name: paper_submissions paper_submissions_pkey; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.paper_submissions
    ADD CONSTRAINT paper_submissions_pkey PRIMARY KEY (submission_id);


--
-- Name: parameters parameters_code_key; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.parameters
    ADD CONSTRAINT parameters_code_key UNIQUE (code);


--
-- Name: parameters parameters_pkey; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.parameters
    ADD CONSTRAINT parameters_pkey PRIMARY KEY (parameter_id);


--
-- Name: project_code_counters project_code_counters_pkey; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.project_code_counters
    ADD CONSTRAINT project_code_counters_pkey PRIMARY KEY (code_year);


--
-- Name: project_funding project_funding_pkey; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.project_funding
    ADD CONSTRAINT project_funding_pkey PRIMARY KEY (project_funding_id);


--
-- Name: project_members project_members_pkey; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.project_members
    ADD CONSTRAINT project_members_pkey PRIMARY KEY (project_member_id);


--
-- Name: project_milestones project_milestones_pkey; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.project_milestones
    ADD CONSTRAINT project_milestones_pkey PRIMARY KEY (milestone_id);


--
-- Name: project_partners project_partners_pkey; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.project_partners
    ADD CONSTRAINT project_partners_pkey PRIMARY KEY (project_partner_id);


--
-- Name: project_status_history project_status_history_pkey; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.project_status_history
    ADD CONSTRAINT project_status_history_pkey PRIMARY KEY (project_status_history_id);


--
-- Name: projects projects_pkey; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.projects
    ADD CONSTRAINT projects_pkey PRIMARY KEY (project_id);


--
-- Name: projects projects_project_code_key; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.projects
    ADD CONSTRAINT projects_project_code_key UNIQUE (project_code);


--
-- Name: proposal_reviews proposal_reviews_pkey; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.proposal_reviews
    ADD CONSTRAINT proposal_reviews_pkey PRIMARY KEY (proposal_review_id);


--
-- Name: publication_authors publication_authors_pkey; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.publication_authors
    ADD CONSTRAINT publication_authors_pkey PRIMARY KEY (publication_author_id);


--
-- Name: publication_venues publication_venues_pkey; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.publication_venues
    ADD CONSTRAINT publication_venues_pkey PRIMARY KEY (venue_id);


--
-- Name: publications publications_doi_key; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.publications
    ADD CONSTRAINT publications_doi_key UNIQUE (doi);


--
-- Name: publications publications_pkey; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.publications
    ADD CONSTRAINT publications_pkey PRIMARY KEY (publication_id);


--
-- Name: report_reviews report_reviews_pkey; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.report_reviews
    ADD CONSTRAINT report_reviews_pkey PRIMARY KEY (review_id);


--
-- Name: reports reports_pkey; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.reports
    ADD CONSTRAINT reports_pkey PRIMARY KEY (report_id);


--
-- Name: research_areas research_areas_name_key; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.research_areas
    ADD CONSTRAINT research_areas_name_key UNIQUE (name);


--
-- Name: research_areas research_areas_pkey; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.research_areas
    ADD CONSTRAINT research_areas_pkey PRIMARY KEY (research_area_id);


--
-- Name: research_categories research_categories_pkey; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.research_categories
    ADD CONSTRAINT research_categories_pkey PRIMARY KEY (research_category_id);


--
-- Name: research_templates research_templates_code_key; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.research_templates
    ADD CONSTRAINT research_templates_code_key UNIQUE (code);


--
-- Name: research_templates research_templates_pkey; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.research_templates
    ADD CONSTRAINT research_templates_pkey PRIMARY KEY (template_id);


--
-- Name: researcher_qualifications researcher_qualifications_pkey; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.researcher_qualifications
    ADD CONSTRAINT researcher_qualifications_pkey PRIMARY KEY (qualification_id);


--
-- Name: researcher_research_areas researcher_research_areas_pkey; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.researcher_research_areas
    ADD CONSTRAINT researcher_research_areas_pkey PRIMARY KEY (researcher_id, research_area_id);


--
-- Name: researchers researchers_pkey; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.researchers
    ADD CONSTRAINT researchers_pkey PRIMARY KEY (researcher_id);


--
-- Name: researchers researchers_user_id_key; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.researchers
    ADD CONSTRAINT researchers_user_id_key UNIQUE (user_id);


--
-- Name: roles roles_pkey; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.roles
    ADD CONSTRAINT roles_pkey PRIMARY KEY (role_id);


--
-- Name: roles roles_role_name_key; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.roles
    ADD CONSTRAINT roles_role_name_key UNIQUE (role_name);


--
-- Name: task_history task_history_pkey; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.task_history
    ADD CONSTRAINT task_history_pkey PRIMARY KEY (task_history_id);


--
-- Name: unit_conversions unit_conversions_pkey; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.unit_conversions
    ADD CONSTRAINT unit_conversions_pkey PRIMARY KEY (conversion_id);


--
-- Name: units units_code_key; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.units
    ADD CONSTRAINT units_code_key UNIQUE (code);


--
-- Name: units units_pkey; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.units
    ADD CONSTRAINT units_pkey PRIMARY KEY (unit_id);


--
-- Name: upload_policies upload_policies_pkey; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.upload_policies
    ADD CONSTRAINT upload_policies_pkey PRIMARY KEY (policy_id);


--
-- Name: crops uq_crops; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.crops
    ADD CONSTRAINT uq_crops UNIQUE (common_name, variety);


--
-- Name: departments uq_departments_inst_name; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.departments
    ADD CONSTRAINT uq_departments_inst_name UNIQUE (institution_id, name);


--
-- Name: ethics_approvals uq_ethics_reference; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.ethics_approvals
    ADD CONSTRAINT uq_ethics_reference UNIQUE (reference_no);


--
-- Name: field_sites uq_field_sites; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.field_sites
    ADD CONSTRAINT uq_field_sites UNIQUE (name, country_code);


--
-- Name: funding_sources uq_funding_sources; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.funding_sources
    ADD CONSTRAINT uq_funding_sources UNIQUE (name);


--
-- Name: institutions uq_institutions_name_country; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.institutions
    ADD CONSTRAINT uq_institutions_name_country UNIQUE (name, country_code);


--
-- Name: observations uq_observations_reading; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.observations
    ADD CONSTRAINT uq_observations_reading UNIQUE (observation_unit_id, parameter_id, measured_on);


--
-- Name: paper_submissions uq_paper_submissions_token; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.paper_submissions
    ADD CONSTRAINT uq_paper_submissions_token UNIQUE (client_token);


--
-- Name: project_members uq_project_members; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.project_members
    ADD CONSTRAINT uq_project_members UNIQUE (project_id, researcher_id);


--
-- Name: project_partners uq_project_partners; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.project_partners
    ADD CONSTRAINT uq_project_partners UNIQUE (project_id, institution_id);


--
-- Name: publication_authors uq_pub_author_order; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.publication_authors
    ADD CONSTRAINT uq_pub_author_order UNIQUE (publication_id, author_order) DEFERRABLE INITIALLY DEFERRED;


--
-- Name: publication_authors uq_pub_author_person; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.publication_authors
    ADD CONSTRAINT uq_pub_author_person UNIQUE (publication_id, researcher_id);


--
-- Name: research_categories uq_research_categories_name; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.research_categories
    ADD CONSTRAINT uq_research_categories_name UNIQUE (name);


--
-- Name: experiment_treatments uq_treatments; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.experiment_treatments
    ADD CONSTRAINT uq_treatments UNIQUE (experiment_id, treatment_code);


--
-- Name: unit_conversions uq_unit_conversions; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.unit_conversions
    ADD CONSTRAINT uq_unit_conversions UNIQUE (from_unit_id, to_unit_id);


--
-- Name: publication_venues uq_venues; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.publication_venues
    ADD CONSTRAINT uq_venues UNIQUE (name, venue_type);


--
-- Name: user_roles user_roles_pkey; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.user_roles
    ADD CONSTRAINT user_roles_pkey PRIMARY KEY (user_id, role_id);


--
-- Name: users users_pkey; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.users
    ADD CONSTRAINT users_pkey PRIMARY KEY (user_id);


--
-- Name: web_extracts web_extracts_pkey; Type: CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.web_extracts
    ADD CONSTRAINT web_extracts_pkey PRIMARY KEY (extract_id);


--
-- Name: auth_group_name_a6ea08ec_like; Type: INDEX; Schema: django_app; Owner: -
--

CREATE INDEX auth_group_name_a6ea08ec_like ON django_app.auth_group USING btree (name varchar_pattern_ops);


--
-- Name: auth_group_permissions_group_id_b120cbf9; Type: INDEX; Schema: django_app; Owner: -
--

CREATE INDEX auth_group_permissions_group_id_b120cbf9 ON django_app.auth_group_permissions USING btree (group_id);


--
-- Name: auth_group_permissions_permission_id_84c5c92e; Type: INDEX; Schema: django_app; Owner: -
--

CREATE INDEX auth_group_permissions_permission_id_84c5c92e ON django_app.auth_group_permissions USING btree (permission_id);


--
-- Name: auth_permission_content_type_id_2f476e4b; Type: INDEX; Schema: django_app; Owner: -
--

CREATE INDEX auth_permission_content_type_id_2f476e4b ON django_app.auth_permission USING btree (content_type_id);


--
-- Name: auth_user_groups_group_id_97559544; Type: INDEX; Schema: django_app; Owner: -
--

CREATE INDEX auth_user_groups_group_id_97559544 ON django_app.auth_user_groups USING btree (group_id);


--
-- Name: auth_user_groups_user_id_6a12ed8b; Type: INDEX; Schema: django_app; Owner: -
--

CREATE INDEX auth_user_groups_user_id_6a12ed8b ON django_app.auth_user_groups USING btree (user_id);


--
-- Name: auth_user_user_permissions_permission_id_1fbb5f2c; Type: INDEX; Schema: django_app; Owner: -
--

CREATE INDEX auth_user_user_permissions_permission_id_1fbb5f2c ON django_app.auth_user_user_permissions USING btree (permission_id);


--
-- Name: auth_user_user_permissions_user_id_a95ead1b; Type: INDEX; Schema: django_app; Owner: -
--

CREATE INDEX auth_user_user_permissions_user_id_a95ead1b ON django_app.auth_user_user_permissions USING btree (user_id);


--
-- Name: auth_user_username_6821ab7c_like; Type: INDEX; Schema: django_app; Owner: -
--

CREATE INDEX auth_user_username_6821ab7c_like ON django_app.auth_user USING btree (username varchar_pattern_ops);


--
-- Name: django_admin_log_content_type_id_c4bce8eb; Type: INDEX; Schema: django_app; Owner: -
--

CREATE INDEX django_admin_log_content_type_id_c4bce8eb ON django_app.django_admin_log USING btree (content_type_id);


--
-- Name: django_admin_log_user_id_c564eba6; Type: INDEX; Schema: django_app; Owner: -
--

CREATE INDEX django_admin_log_user_id_c564eba6 ON django_app.django_admin_log USING btree (user_id);


--
-- Name: django_session_expire_date_a5c62663; Type: INDEX; Schema: django_app; Owner: -
--

CREATE INDEX django_session_expire_date_a5c62663 ON django_app.django_session USING btree (expire_date);


--
-- Name: django_session_session_key_c0390e0f_like; Type: INDEX; Schema: django_app; Owner: -
--

CREATE INDEX django_session_session_key_c0390e0f_like ON django_app.django_session USING btree (session_key varchar_pattern_ops);


--
-- Name: email_otp_account_id_2515f639; Type: INDEX; Schema: django_app; Owner: -
--

CREATE INDEX email_otp_account_id_2515f639 ON django_app.email_otp USING btree (account_id);


--
-- Name: brin_audit_created; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX brin_audit_created ON research.audit_logs USING brin (created_at);


--
-- Name: brin_measurements_measured; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX brin_measurements_measured ON research.experiment_measurements USING brin (measured_at);


--
-- Name: gin_projects_keywords; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX gin_projects_keywords ON research.projects USING gin (keywords);


--
-- Name: gin_publications_keywords; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX gin_publications_keywords ON research.publications USING gin (keywords);


--
-- Name: idx_activities_assignee; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_activities_assignee ON research.activities USING btree (assigned_to);


--
-- Name: idx_activities_milestone; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_activities_milestone ON research.activities USING btree (milestone_id);


--
-- Name: idx_activities_open_due; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_activities_open_due ON research.activities USING btree (end_date) WHERE ((status)::text = ANY ((ARRAY['not_started'::character varying, 'in_progress'::character varying, 'delayed'::character varying])::text[]));


--
-- Name: idx_activities_project_status; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_activities_project_status ON research.activities USING btree (project_id, status);


--
-- Name: idx_audit_table_record; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_audit_table_record ON research.audit_logs USING btree (table_name, record_id);


--
-- Name: idx_audit_user; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_audit_user ON research.audit_logs USING btree (user_id) WHERE (user_id IS NOT NULL);


--
-- Name: idx_budgets_category; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_budgets_category ON research.budgets USING btree (budget_category_id);


--
-- Name: idx_budgets_funding; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_budgets_funding ON research.budgets USING btree (project_funding_id);


--
-- Name: idx_budgets_project; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_budgets_project ON research.budgets USING btree (project_id);


--
-- Name: idx_departments_head; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_departments_head ON research.departments USING btree (head_researcher_id);


--
-- Name: idx_departments_inst; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_departments_inst ON research.departments USING btree (institution_id);


--
-- Name: idx_documents_expense; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_documents_expense ON research.documents USING btree (expense_id) WHERE (expense_id IS NOT NULL);


--
-- Name: idx_documents_experiment; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_documents_experiment ON research.documents USING btree (experiment_id) WHERE (experiment_id IS NOT NULL);


--
-- Name: idx_documents_project; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_documents_project ON research.documents USING btree (project_id) WHERE (project_id IS NOT NULL);


--
-- Name: idx_documents_publication; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_documents_publication ON research.documents USING btree (publication_id) WHERE (publication_id IS NOT NULL);


--
-- Name: idx_documents_report; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_documents_report ON research.documents USING btree (report_id) WHERE (report_id IS NOT NULL);


--
-- Name: idx_documents_uploader; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_documents_uploader ON research.documents USING btree (uploaded_by);


--
-- Name: idx_equipment_inst; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_equipment_inst ON research.equipment USING btree (institution_id);


--
-- Name: idx_ethics_expiry; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_ethics_expiry ON research.ethics_approvals USING btree (expiry_date) WHERE ((status)::text = 'approved'::text);


--
-- Name: idx_ethics_project; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_ethics_project ON research.ethics_approvals USING btree (project_id);


--
-- Name: idx_expenses_approver; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_expenses_approver ON research.expenses USING btree (approved_by);


--
-- Name: idx_expenses_budget_status; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_expenses_budget_status ON research.expenses USING btree (budget_id, status);


--
-- Name: idx_expenses_date; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_expenses_date ON research.expenses USING btree (expense_date);


--
-- Name: idx_expenses_pending; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_expenses_pending ON research.expenses USING btree (created_at) WHERE ((status)::text = 'pending'::text);


--
-- Name: idx_expenses_submitter; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_expenses_submitter ON research.expenses USING btree (submitted_by);


--
-- Name: idx_experiments_activity; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_experiments_activity ON research.experiments USING btree (activity_id);


--
-- Name: idx_experiments_crop; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_experiments_crop ON research.experiments USING btree (crop_id);


--
-- Name: idx_experiments_lead; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_experiments_lead ON research.experiments USING btree (lead_researcher_id);


--
-- Name: idx_experiments_project; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_experiments_project ON research.experiments USING btree (project_id);


--
-- Name: idx_experiments_site; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_experiments_site ON research.experiments USING btree (site_id);


--
-- Name: idx_experiments_status; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_experiments_status ON research.experiments USING btree (status);


--
-- Name: idx_field_sites_country; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_field_sites_country ON research.field_sites USING btree (country_code);


--
-- Name: idx_field_sites_inst; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_field_sites_inst ON research.field_sites USING btree (institution_id);


--
-- Name: idx_institutions_country; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_institutions_country ON research.institutions USING btree (country_code);


--
-- Name: idx_measurements_equipment; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_measurements_equipment ON research.experiment_measurements USING btree (equipment_id);


--
-- Name: idx_measurements_exp_param; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_measurements_exp_param ON research.experiment_measurements USING btree (experiment_id, parameter, measured_at);


--
-- Name: idx_measurements_recorder; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_measurements_recorder ON research.experiment_measurements USING btree (recorded_by);


--
-- Name: idx_measurements_treatment; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_measurements_treatment ON research.experiment_measurements USING btree (treatment_id);


--
-- Name: idx_milestones_pending; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_milestones_pending ON research.project_milestones USING btree (due_date) WHERE ((status)::text = 'pending'::text);


--
-- Name: idx_milestones_project_due; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_milestones_project_due ON research.project_milestones USING btree (project_id, due_date);


--
-- Name: idx_notifications_entity; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_notifications_entity ON research.notifications USING btree (entity_type, entity_id);


--
-- Name: idx_notifications_unread; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_notifications_unread ON research.notifications USING btree (user_id) WHERE (is_read = false);


--
-- Name: idx_notifications_user_created; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_notifications_user_created ON research.notifications USING btree (user_id, created_at DESC);


--
-- Name: idx_project_funding_project; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_project_funding_project ON research.project_funding USING btree (project_id);


--
-- Name: idx_project_funding_source; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_project_funding_source ON research.project_funding USING btree (funding_source_id);


--
-- Name: idx_project_members_res; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_project_members_res ON research.project_members USING btree (researcher_id);


--
-- Name: idx_project_partners_inst; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_project_partners_inst ON research.project_partners USING btree (institution_id);


--
-- Name: idx_projects_active; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_projects_active ON research.projects USING btree (end_date) WHERE ((status)::text = 'active'::text);


--
-- Name: idx_projects_area; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_projects_area ON research.projects USING btree (research_area_id);


--
-- Name: idx_projects_dept; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_projects_dept ON research.projects USING btree (department_id);


--
-- Name: idx_projects_pi; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_projects_pi ON research.projects USING btree (principal_investigator_id);


--
-- Name: idx_projects_status_dates; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_projects_status_dates ON research.projects USING btree (status, start_date, end_date);


--
-- Name: idx_pub_authors_inst; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_pub_authors_inst ON research.publication_authors USING btree (affiliation_institution_id);


--
-- Name: idx_pub_authors_researcher; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_pub_authors_researcher ON research.publication_authors USING btree (researcher_id);


--
-- Name: idx_publications_experiment; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_publications_experiment ON research.publications USING btree (experiment_id);


--
-- Name: idx_publications_project; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_publications_project ON research.publications USING btree (project_id);


--
-- Name: idx_publications_status_date; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_publications_status_date ON research.publications USING btree (status, publication_date DESC);


--
-- Name: idx_publications_venue; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_publications_venue ON research.publications USING btree (venue_id);


--
-- Name: idx_report_reviews_report; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_report_reviews_report ON research.report_reviews USING btree (report_id);


--
-- Name: idx_report_reviews_reviewer; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_report_reviews_reviewer ON research.report_reviews USING btree (reviewer_id);


--
-- Name: idx_reports_due_open; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_reports_due_open ON research.reports USING btree (due_date) WHERE ((status)::text = ANY ((ARRAY['draft'::character varying, 'revision_requested'::character varying])::text[]));


--
-- Name: idx_reports_funding; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_reports_funding ON research.reports USING btree (project_funding_id);


--
-- Name: idx_reports_project_type; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_reports_project_type ON research.reports USING btree (project_id, report_type);


--
-- Name: idx_reports_submitter; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_reports_submitter ON research.reports USING btree (submitted_by);


--
-- Name: idx_research_areas_parent; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_research_areas_parent ON research.research_areas USING btree (parent_area_id);


--
-- Name: idx_researchers_dept; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_researchers_dept ON research.researchers USING btree (department_id);


--
-- Name: idx_researchers_inst; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_researchers_inst ON research.researchers USING btree (institution_id);


--
-- Name: idx_researchers_name; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_researchers_name ON research.researchers USING btree (last_name, first_name);


--
-- Name: idx_rra_area; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_rra_area ON research.researcher_research_areas USING btree (research_area_id);


--
-- Name: idx_user_roles_role; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_user_roles_role ON research.user_roles USING btree (role_id);


--
-- Name: idx_venues_type; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX idx_venues_type ON research.publication_venues USING btree (venue_type);


--
-- Name: ix_activities_priority_due; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX ix_activities_priority_due ON research.activities USING btree (priority, end_date);


--
-- Name: ix_experiments_custom_attributes; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX ix_experiments_custom_attributes ON research.experiments USING gin (custom_attributes);


--
-- Name: ix_finance_receipts_issued; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX ix_finance_receipts_issued ON research.finance_receipts USING btree (issued_at DESC);


--
-- Name: ix_journal_entries_project; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX ix_journal_entries_project ON research.journal_entries USING btree (project_id);


--
-- Name: ix_journal_entries_when; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX ix_journal_entries_when ON research.journal_entries USING btree (entry_at DESC);


--
-- Name: ix_journal_lines_account; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX ix_journal_lines_account ON research.journal_lines USING btree (account_id);


--
-- Name: ix_journal_lines_entry; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX ix_journal_lines_entry ON research.journal_lines USING btree (entry_id);


--
-- Name: ix_observation_units_attributes; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX ix_observation_units_attributes ON research.observation_units USING gin (custom_attributes);


--
-- Name: ix_observations_location; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX ix_observations_location ON research.observations USING btree (latitude, longitude);


--
-- Name: ix_observations_parameter; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX ix_observations_parameter ON research.observations USING btree (parameter_id, measured_on);


--
-- Name: ix_observations_qc; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX ix_observations_qc ON research.observations USING btree (qc_status);


--
-- Name: ix_paper_reviews_feedback_user; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX ix_paper_reviews_feedback_user ON research.paper_reviews USING btree (feedback_user_id);


--
-- Name: ix_paper_reviews_reviewer; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX ix_paper_reviews_reviewer ON research.paper_reviews USING btree (reviewer_id, decided_at DESC);


--
-- Name: ix_paper_submissions_status; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX ix_paper_submissions_status ON research.paper_submissions USING btree (status, created_at DESC);


--
-- Name: ix_paper_submissions_submitter; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX ix_paper_submissions_submitter ON research.paper_submissions USING btree (submitted_by, created_at DESC);


--
-- Name: ix_project_status_history_project; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX ix_project_status_history_project ON research.project_status_history USING btree (project_id, changed_at DESC);


--
-- Name: ix_projects_custom_attributes; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX ix_projects_custom_attributes ON research.projects USING gin (custom_attributes);


--
-- Name: ix_projects_research_category; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX ix_projects_research_category ON research.projects USING btree (research_category_id);


--
-- Name: ix_proposal_reviews_project; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX ix_proposal_reviews_project ON research.proposal_reviews USING btree (project_id, submission_no, decided_at DESC);


--
-- Name: ix_qualifications_researcher; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX ix_qualifications_researcher ON research.researcher_qualifications USING btree (researcher_id);


--
-- Name: ix_task_history_activity; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX ix_task_history_activity ON research.task_history USING btree (activity_id, created_at DESC);


--
-- Name: ix_templates_definition; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX ix_templates_definition ON research.research_templates USING gin (definition);


--
-- Name: ix_web_extracts_content; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX ix_web_extracts_content ON research.web_extracts USING gin (content);


--
-- Name: ix_web_extracts_retrieved; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX ix_web_extracts_retrieved ON research.web_extracts USING btree (retrieved_at DESC);


--
-- Name: trgm_projects_title; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX trgm_projects_title ON research.projects USING gin (title public.gin_trgm_ops);


--
-- Name: trgm_publications_title; Type: INDEX; Schema: research; Owner: -
--

CREATE INDEX trgm_publications_title ON research.publications USING gin (title public.gin_trgm_ops);


--
-- Name: uq_budgets_line; Type: INDEX; Schema: research; Owner: -
--

CREATE UNIQUE INDEX uq_budgets_line ON research.budgets USING btree (project_id, budget_category_id, fiscal_year, COALESCE(project_funding_id, (0)::bigint));


--
-- Name: uq_equipment_serial; Type: INDEX; Schema: research; Owner: -
--

CREATE UNIQUE INDEX uq_equipment_serial ON research.equipment USING btree (serial_number) WHERE (serial_number IS NOT NULL);


--
-- Name: uq_institutions_home; Type: INDEX; Schema: research; Owner: -
--

CREATE UNIQUE INDEX uq_institutions_home ON research.institutions USING btree (is_home_institution) WHERE is_home_institution;


--
-- Name: uq_paper_reviews_one_decision; Type: INDEX; Schema: research; Owner: -
--

CREATE UNIQUE INDEX uq_paper_reviews_one_decision ON research.paper_reviews USING btree (submission_id);


--
-- Name: uq_project_funding_grant; Type: INDEX; Schema: research; Owner: -
--

CREATE UNIQUE INDEX uq_project_funding_grant ON research.project_funding USING btree (funding_source_id, grant_number) WHERE (grant_number IS NOT NULL);


--
-- Name: uq_pub_corresponding; Type: INDEX; Schema: research; Owner: -
--

CREATE UNIQUE INDEX uq_pub_corresponding ON research.publication_authors USING btree (publication_id) WHERE is_corresponding;


--
-- Name: uq_researchers_email; Type: INDEX; Schema: research; Owner: -
--

CREATE UNIQUE INDEX uq_researchers_email ON research.researchers USING btree (lower((email)::text));


--
-- Name: uq_researchers_orcid; Type: INDEX; Schema: research; Owner: -
--

CREATE UNIQUE INDEX uq_researchers_orcid ON research.researchers USING btree (orcid) WHERE (orcid IS NOT NULL);


--
-- Name: uq_researchers_staff_number; Type: INDEX; Schema: research; Owner: -
--

CREATE UNIQUE INDEX uq_researchers_staff_number ON research.researchers USING btree (lower((staff_number)::text)) WHERE (staff_number IS NOT NULL);


--
-- Name: uq_upload_policies_active; Type: INDEX; Schema: research; Owner: -
--

CREATE UNIQUE INDEX uq_upload_policies_active ON research.upload_policies USING btree ((true)) WHERE is_active;


--
-- Name: uq_users_email_lower; Type: INDEX; Schema: research; Owner: -
--

CREATE UNIQUE INDEX uq_users_email_lower ON research.users USING btree (lower((email)::text));


--
-- Name: uq_users_username_lower; Type: INDEX; Schema: research; Owner: -
--

CREATE UNIQUE INDEX uq_users_username_lower ON research.users USING btree (lower((username)::text));


--
-- Name: activities trg_activities_audit; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_activities_audit AFTER INSERT OR DELETE OR UPDATE ON research.activities FOR EACH ROW EXECUTE FUNCTION research.fn_audit_trigger('activity_id');


--
-- Name: activities trg_activities_before; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_activities_before BEFORE INSERT OR UPDATE ON research.activities FOR EACH ROW EXECUTE FUNCTION research.fn_activity_before();


--
-- Name: activities trg_activities_progress; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_activities_progress AFTER INSERT OR DELETE OR UPDATE OF progress_percent, status, project_id ON research.activities FOR EACH ROW EXECUTE FUNCTION research.fn_refresh_project_progress();


--
-- Name: activities trg_activities_row_version; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_activities_row_version BEFORE UPDATE ON research.activities FOR EACH ROW EXECUTE FUNCTION research.fn_bump_row_version();


--
-- Name: activities trg_activities_task_history; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_activities_task_history AFTER INSERT OR UPDATE OF status, progress_percent ON research.activities FOR EACH ROW EXECUTE FUNCTION research.fn_record_task_history();


--
-- Name: activities trg_activities_updated_at; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_activities_updated_at BEFORE UPDATE ON research.activities FOR EACH ROW EXECUTE FUNCTION research.fn_set_updated_at();


--
-- Name: audit_logs trg_audit_logs_immutable; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_audit_logs_immutable BEFORE DELETE OR UPDATE ON research.audit_logs FOR EACH ROW EXECUTE FUNCTION research.fn_block_audit_changes();


--
-- Name: budget_categories trg_budget_categories_audit; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_budget_categories_audit AFTER INSERT OR DELETE OR UPDATE ON research.budget_categories FOR EACH ROW EXECUTE FUNCTION research.fn_audit_trigger('budget_category_id');


--
-- Name: budget_categories trg_budget_categories_row_version; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_budget_categories_row_version BEFORE UPDATE ON research.budget_categories FOR EACH ROW EXECUTE FUNCTION research.fn_bump_row_version();


--
-- Name: budget_categories trg_budget_categories_updated_at; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_budget_categories_updated_at BEFORE UPDATE ON research.budget_categories FOR EACH ROW EXECUTE FUNCTION research.fn_set_updated_at();


--
-- Name: budgets trg_budgets_audit; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_budgets_audit AFTER INSERT OR DELETE OR UPDATE ON research.budgets FOR EACH ROW EXECUTE FUNCTION research.fn_audit_trigger('budget_id');


--
-- Name: budgets trg_budgets_row_version; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_budgets_row_version BEFORE UPDATE ON research.budgets FOR EACH ROW EXECUTE FUNCTION research.fn_bump_row_version();


--
-- Name: budgets trg_budgets_updated_at; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_budgets_updated_at BEFORE UPDATE ON research.budgets FOR EACH ROW EXECUTE FUNCTION research.fn_set_updated_at();


--
-- Name: crops trg_crops_audit; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_crops_audit AFTER INSERT OR DELETE OR UPDATE ON research.crops FOR EACH ROW EXECUTE FUNCTION research.fn_audit_trigger('crop_id');


--
-- Name: crops trg_crops_row_version; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_crops_row_version BEFORE UPDATE ON research.crops FOR EACH ROW EXECUTE FUNCTION research.fn_bump_row_version();


--
-- Name: crops trg_crops_updated_at; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_crops_updated_at BEFORE UPDATE ON research.crops FOR EACH ROW EXECUTE FUNCTION research.fn_set_updated_at();


--
-- Name: dataset_versions trg_dataset_versions_audit; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_dataset_versions_audit AFTER INSERT OR DELETE ON research.dataset_versions FOR EACH ROW EXECUTE FUNCTION research.fn_audit_trigger('dataset_version_id');


--
-- Name: departments trg_departments_audit; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_departments_audit AFTER INSERT OR DELETE OR UPDATE ON research.departments FOR EACH ROW EXECUTE FUNCTION research.fn_audit_trigger('department_id');


--
-- Name: departments trg_departments_row_version; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_departments_row_version BEFORE UPDATE ON research.departments FOR EACH ROW EXECUTE FUNCTION research.fn_bump_row_version();


--
-- Name: departments trg_departments_updated_at; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_departments_updated_at BEFORE UPDATE ON research.departments FOR EACH ROW EXECUTE FUNCTION research.fn_set_updated_at();


--
-- Name: documents trg_documents_audit; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_documents_audit AFTER INSERT OR DELETE OR UPDATE ON research.documents FOR EACH ROW EXECUTE FUNCTION research.fn_audit_trigger('document_id');


--
-- Name: documents trg_documents_row_version; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_documents_row_version BEFORE UPDATE ON research.documents FOR EACH ROW EXECUTE FUNCTION research.fn_bump_row_version();


--
-- Name: documents trg_documents_updated_at; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_documents_updated_at BEFORE UPDATE ON research.documents FOR EACH ROW EXECUTE FUNCTION research.fn_set_updated_at();


--
-- Name: equipment trg_equipment_audit; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_equipment_audit AFTER INSERT OR DELETE OR UPDATE ON research.equipment FOR EACH ROW EXECUTE FUNCTION research.fn_audit_trigger('equipment_id');


--
-- Name: equipment trg_equipment_row_version; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_equipment_row_version BEFORE UPDATE ON research.equipment FOR EACH ROW EXECUTE FUNCTION research.fn_bump_row_version();


--
-- Name: equipment trg_equipment_updated_at; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_equipment_updated_at BEFORE UPDATE ON research.equipment FOR EACH ROW EXECUTE FUNCTION research.fn_set_updated_at();


--
-- Name: ethics_approvals trg_ethics_approvals_audit; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_ethics_approvals_audit AFTER INSERT OR DELETE OR UPDATE ON research.ethics_approvals FOR EACH ROW EXECUTE FUNCTION research.fn_audit_trigger('ethics_approval_id');


--
-- Name: ethics_approvals trg_ethics_approvals_row_version; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_ethics_approvals_row_version BEFORE UPDATE ON research.ethics_approvals FOR EACH ROW EXECUTE FUNCTION research.fn_bump_row_version();


--
-- Name: ethics_approvals trg_ethics_approvals_updated_at; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_ethics_approvals_updated_at BEFORE UPDATE ON research.ethics_approvals FOR EACH ROW EXECUTE FUNCTION research.fn_set_updated_at();


--
-- Name: expenses trg_expenses_audit; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_expenses_audit AFTER INSERT OR DELETE OR UPDATE ON research.expenses FOR EACH ROW EXECUTE FUNCTION research.fn_audit_trigger('expense_id');


--
-- Name: expenses trg_expenses_row_version; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_expenses_row_version BEFORE UPDATE ON research.expenses FOR EACH ROW EXECUTE FUNCTION research.fn_bump_row_version();


--
-- Name: expenses trg_expenses_updated_at; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_expenses_updated_at BEFORE UPDATE ON research.expenses FOR EACH ROW EXECUTE FUNCTION research.fn_set_updated_at();


--
-- Name: expenses trg_expenses_validate; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_expenses_validate BEFORE INSERT OR UPDATE OF status, amount, budget_id ON research.expenses FOR EACH ROW EXECUTE FUNCTION research.fn_validate_expense();


--
-- Name: experiment_treatments trg_experiment_treatments_audit; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_experiment_treatments_audit AFTER INSERT OR DELETE OR UPDATE ON research.experiment_treatments FOR EACH ROW EXECUTE FUNCTION research.fn_audit_trigger('treatment_id');


--
-- Name: experiment_treatments trg_experiment_treatments_row_version; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_experiment_treatments_row_version BEFORE UPDATE ON research.experiment_treatments FOR EACH ROW EXECUTE FUNCTION research.fn_bump_row_version();


--
-- Name: experiment_treatments trg_experiment_treatments_updated_at; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_experiment_treatments_updated_at BEFORE UPDATE ON research.experiment_treatments FOR EACH ROW EXECUTE FUNCTION research.fn_set_updated_at();


--
-- Name: experiments trg_experiments_audit; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_experiments_audit AFTER INSERT OR DELETE OR UPDATE ON research.experiments FOR EACH ROW EXECUTE FUNCTION research.fn_audit_trigger('experiment_id');


--
-- Name: experiments trg_experiments_row_version; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_experiments_row_version BEFORE UPDATE ON research.experiments FOR EACH ROW EXECUTE FUNCTION research.fn_bump_row_version();


--
-- Name: experiments trg_experiments_updated_at; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_experiments_updated_at BEFORE UPDATE ON research.experiments FOR EACH ROW EXECUTE FUNCTION research.fn_set_updated_at();


--
-- Name: field_sites trg_field_sites_audit; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_field_sites_audit AFTER INSERT OR DELETE OR UPDATE ON research.field_sites FOR EACH ROW EXECUTE FUNCTION research.fn_audit_trigger('site_id');


--
-- Name: field_sites trg_field_sites_row_version; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_field_sites_row_version BEFORE UPDATE ON research.field_sites FOR EACH ROW EXECUTE FUNCTION research.fn_bump_row_version();


--
-- Name: field_sites trg_field_sites_updated_at; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_field_sites_updated_at BEFORE UPDATE ON research.field_sites FOR EACH ROW EXECUTE FUNCTION research.fn_set_updated_at();


--
-- Name: funding_sources trg_funding_sources_audit; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_funding_sources_audit AFTER INSERT OR DELETE OR UPDATE ON research.funding_sources FOR EACH ROW EXECUTE FUNCTION research.fn_audit_trigger('funding_source_id');


--
-- Name: funding_sources trg_funding_sources_row_version; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_funding_sources_row_version BEFORE UPDATE ON research.funding_sources FOR EACH ROW EXECUTE FUNCTION research.fn_bump_row_version();


--
-- Name: funding_sources trg_funding_sources_updated_at; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_funding_sources_updated_at BEFORE UPDATE ON research.funding_sources FOR EACH ROW EXECUTE FUNCTION research.fn_set_updated_at();


--
-- Name: institutions trg_institutions_audit; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_institutions_audit AFTER INSERT OR DELETE OR UPDATE ON research.institutions FOR EACH ROW EXECUTE FUNCTION research.fn_audit_trigger('institution_id');


--
-- Name: institutions trg_institutions_row_version; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_institutions_row_version BEFORE UPDATE ON research.institutions FOR EACH ROW EXECUTE FUNCTION research.fn_bump_row_version();


--
-- Name: institutions trg_institutions_updated_at; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_institutions_updated_at BEFORE UPDATE ON research.institutions FOR EACH ROW EXECUTE FUNCTION research.fn_set_updated_at();


--
-- Name: observation_units trg_observation_units_audit; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_observation_units_audit AFTER INSERT OR DELETE OR UPDATE ON research.observation_units FOR EACH ROW EXECUTE FUNCTION research.fn_audit_trigger('observation_unit_id');


--
-- Name: observation_units trg_observation_units_row_version; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_observation_units_row_version BEFORE UPDATE ON research.observation_units FOR EACH ROW EXECUTE FUNCTION research.fn_bump_row_version();


--
-- Name: observation_units trg_observation_units_updated_at; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_observation_units_updated_at BEFORE UPDATE ON research.observation_units FOR EACH ROW EXECUTE FUNCTION research.fn_set_updated_at();


--
-- Name: observations trg_observations_audit; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_observations_audit AFTER INSERT OR DELETE OR UPDATE ON research.observations FOR EACH ROW EXECUTE FUNCTION research.fn_audit_trigger('observation_id');


--
-- Name: observations trg_observations_row_version; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_observations_row_version BEFORE UPDATE ON research.observations FOR EACH ROW EXECUTE FUNCTION research.fn_bump_row_version();


--
-- Name: observations trg_observations_updated_at; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_observations_updated_at BEFORE UPDATE ON research.observations FOR EACH ROW EXECUTE FUNCTION research.fn_set_updated_at();


--
-- Name: paper_reviews trg_paper_reviews_apply; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_paper_reviews_apply BEFORE INSERT ON research.paper_reviews FOR EACH ROW EXECUTE FUNCTION research.fn_apply_paper_review();


--
-- Name: paper_reviews trg_paper_reviews_audit; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_paper_reviews_audit AFTER INSERT OR DELETE OR UPDATE ON research.paper_reviews FOR EACH ROW EXECUTE FUNCTION research.fn_audit_trigger('review_id');


--
-- Name: paper_reviews trg_paper_reviews_row_version; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_paper_reviews_row_version BEFORE UPDATE ON research.paper_reviews FOR EACH ROW EXECUTE FUNCTION research.fn_bump_row_version();


--
-- Name: paper_reviews trg_paper_reviews_updated_at; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_paper_reviews_updated_at BEFORE UPDATE ON research.paper_reviews FOR EACH ROW EXECUTE FUNCTION research.fn_set_updated_at();


--
-- Name: paper_submissions trg_paper_submissions_audit; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_paper_submissions_audit AFTER INSERT OR DELETE OR UPDATE ON research.paper_submissions FOR EACH ROW EXECUTE FUNCTION research.fn_audit_trigger('submission_id');


--
-- Name: paper_submissions trg_paper_submissions_row_version; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_paper_submissions_row_version BEFORE UPDATE ON research.paper_submissions FOR EACH ROW EXECUTE FUNCTION research.fn_bump_row_version();


--
-- Name: paper_submissions trg_paper_submissions_updated_at; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_paper_submissions_updated_at BEFORE UPDATE ON research.paper_submissions FOR EACH ROW EXECUTE FUNCTION research.fn_set_updated_at();


--
-- Name: parameters trg_parameters_audit; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_parameters_audit AFTER INSERT OR DELETE OR UPDATE ON research.parameters FOR EACH ROW EXECUTE FUNCTION research.fn_audit_trigger('parameter_id');


--
-- Name: parameters trg_parameters_row_version; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_parameters_row_version BEFORE UPDATE ON research.parameters FOR EACH ROW EXECUTE FUNCTION research.fn_bump_row_version();


--
-- Name: parameters trg_parameters_updated_at; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_parameters_updated_at BEFORE UPDATE ON research.parameters FOR EACH ROW EXECUTE FUNCTION research.fn_set_updated_at();


--
-- Name: project_funding trg_project_funding_audit; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_project_funding_audit AFTER INSERT OR DELETE OR UPDATE ON research.project_funding FOR EACH ROW EXECUTE FUNCTION research.fn_audit_trigger('project_funding_id');


--
-- Name: project_funding trg_project_funding_row_version; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_project_funding_row_version BEFORE UPDATE ON research.project_funding FOR EACH ROW EXECUTE FUNCTION research.fn_bump_row_version();


--
-- Name: project_funding trg_project_funding_updated_at; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_project_funding_updated_at BEFORE UPDATE ON research.project_funding FOR EACH ROW EXECUTE FUNCTION research.fn_set_updated_at();


--
-- Name: project_members trg_project_members_audit; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_project_members_audit AFTER INSERT OR DELETE OR UPDATE ON research.project_members FOR EACH ROW EXECUTE FUNCTION research.fn_audit_trigger('project_member_id');


--
-- Name: project_members trg_project_members_row_version; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_project_members_row_version BEFORE UPDATE ON research.project_members FOR EACH ROW EXECUTE FUNCTION research.fn_bump_row_version();


--
-- Name: project_milestones trg_project_milestones_audit; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_project_milestones_audit AFTER INSERT OR DELETE OR UPDATE ON research.project_milestones FOR EACH ROW EXECUTE FUNCTION research.fn_audit_trigger('milestone_id');


--
-- Name: project_milestones trg_project_milestones_row_version; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_project_milestones_row_version BEFORE UPDATE ON research.project_milestones FOR EACH ROW EXECUTE FUNCTION research.fn_bump_row_version();


--
-- Name: project_milestones trg_project_milestones_updated_at; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_project_milestones_updated_at BEFORE UPDATE ON research.project_milestones FOR EACH ROW EXECUTE FUNCTION research.fn_set_updated_at();


--
-- Name: project_partners trg_project_partners_audit; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_project_partners_audit AFTER INSERT OR DELETE OR UPDATE ON research.project_partners FOR EACH ROW EXECUTE FUNCTION research.fn_audit_trigger('project_partner_id');


--
-- Name: project_partners trg_project_partners_row_version; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_project_partners_row_version BEFORE UPDATE ON research.project_partners FOR EACH ROW EXECUTE FUNCTION research.fn_bump_row_version();


--
-- Name: project_status_history trg_project_status_history_audit; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_project_status_history_audit AFTER INSERT OR DELETE ON research.project_status_history FOR EACH ROW EXECUTE FUNCTION research.fn_audit_trigger('project_status_history_id');


--
-- Name: projects trg_projects_audit; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_projects_audit AFTER INSERT OR DELETE OR UPDATE ON research.projects FOR EACH ROW EXECUTE FUNCTION research.fn_audit_trigger('project_id');


--
-- Name: projects trg_projects_row_version; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_projects_row_version BEFORE UPDATE ON research.projects FOR EACH ROW EXECUTE FUNCTION research.fn_bump_row_version();


--
-- Name: projects trg_projects_status_history; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_projects_status_history AFTER INSERT OR UPDATE OF status ON research.projects FOR EACH ROW EXECUTE FUNCTION research.fn_record_project_status();


--
-- Name: projects trg_projects_updated_at; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_projects_updated_at BEFORE UPDATE ON research.projects FOR EACH ROW EXECUTE FUNCTION research.fn_set_updated_at();


--
-- Name: proposal_reviews trg_proposal_reviews_audit; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_proposal_reviews_audit AFTER INSERT OR DELETE OR UPDATE ON research.proposal_reviews FOR EACH ROW EXECUTE FUNCTION research.fn_audit_trigger('proposal_review_id');


--
-- Name: proposal_reviews trg_proposal_reviews_row_version; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_proposal_reviews_row_version BEFORE UPDATE ON research.proposal_reviews FOR EACH ROW EXECUTE FUNCTION research.fn_bump_row_version();


--
-- Name: proposal_reviews trg_proposal_reviews_updated_at; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_proposal_reviews_updated_at BEFORE UPDATE ON research.proposal_reviews FOR EACH ROW EXECUTE FUNCTION research.fn_set_updated_at();


--
-- Name: publication_authors trg_publication_authors_audit; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_publication_authors_audit AFTER INSERT OR DELETE OR UPDATE ON research.publication_authors FOR EACH ROW EXECUTE FUNCTION research.fn_audit_trigger('publication_author_id');


--
-- Name: publication_venues trg_publication_venues_audit; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_publication_venues_audit AFTER INSERT OR DELETE OR UPDATE ON research.publication_venues FOR EACH ROW EXECUTE FUNCTION research.fn_audit_trigger('venue_id');


--
-- Name: publication_venues trg_publication_venues_row_version; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_publication_venues_row_version BEFORE UPDATE ON research.publication_venues FOR EACH ROW EXECUTE FUNCTION research.fn_bump_row_version();


--
-- Name: publication_venues trg_publication_venues_updated_at; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_publication_venues_updated_at BEFORE UPDATE ON research.publication_venues FOR EACH ROW EXECUTE FUNCTION research.fn_set_updated_at();


--
-- Name: publications trg_publications_audit; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_publications_audit AFTER INSERT OR DELETE OR UPDATE ON research.publications FOR EACH ROW EXECUTE FUNCTION research.fn_audit_trigger('publication_id');


--
-- Name: publications trg_publications_row_version; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_publications_row_version BEFORE UPDATE ON research.publications FOR EACH ROW EXECUTE FUNCTION research.fn_bump_row_version();


--
-- Name: publications trg_publications_updated_at; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_publications_updated_at BEFORE UPDATE ON research.publications FOR EACH ROW EXECUTE FUNCTION research.fn_set_updated_at();


--
-- Name: researcher_qualifications trg_qualifications_audit; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_qualifications_audit AFTER INSERT OR DELETE OR UPDATE ON research.researcher_qualifications FOR EACH ROW EXECUTE FUNCTION research.fn_audit_trigger('qualification_id');


--
-- Name: researcher_qualifications trg_qualifications_updated_at; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_qualifications_updated_at BEFORE UPDATE ON research.researcher_qualifications FOR EACH ROW EXECUTE FUNCTION research.fn_set_updated_at();


--
-- Name: report_reviews trg_report_reviews_apply; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_report_reviews_apply AFTER INSERT ON research.report_reviews FOR EACH ROW EXECUTE FUNCTION research.fn_apply_report_review();


--
-- Name: report_reviews trg_report_reviews_audit; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_report_reviews_audit AFTER INSERT OR DELETE OR UPDATE ON research.report_reviews FOR EACH ROW EXECUTE FUNCTION research.fn_audit_trigger('review_id');


--
-- Name: reports trg_reports_audit; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_reports_audit AFTER INSERT OR DELETE OR UPDATE ON research.reports FOR EACH ROW EXECUTE FUNCTION research.fn_audit_trigger('report_id');


--
-- Name: reports trg_reports_before; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_reports_before BEFORE INSERT OR UPDATE OF status ON research.reports FOR EACH ROW EXECUTE FUNCTION research.fn_report_before();


--
-- Name: reports trg_reports_row_version; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_reports_row_version BEFORE UPDATE ON research.reports FOR EACH ROW EXECUTE FUNCTION research.fn_bump_row_version();


--
-- Name: reports trg_reports_updated_at; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_reports_updated_at BEFORE UPDATE ON research.reports FOR EACH ROW EXECUTE FUNCTION research.fn_set_updated_at();


--
-- Name: research_areas trg_research_areas_audit; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_research_areas_audit AFTER INSERT OR DELETE OR UPDATE ON research.research_areas FOR EACH ROW EXECUTE FUNCTION research.fn_audit_trigger('research_area_id');


--
-- Name: research_areas trg_research_areas_row_version; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_research_areas_row_version BEFORE UPDATE ON research.research_areas FOR EACH ROW EXECUTE FUNCTION research.fn_bump_row_version();


--
-- Name: research_areas trg_research_areas_updated_at; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_research_areas_updated_at BEFORE UPDATE ON research.research_areas FOR EACH ROW EXECUTE FUNCTION research.fn_set_updated_at();


--
-- Name: research_categories trg_research_categories_audit; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_research_categories_audit AFTER INSERT OR DELETE OR UPDATE ON research.research_categories FOR EACH ROW EXECUTE FUNCTION research.fn_audit_trigger('research_category_id');


--
-- Name: research_categories trg_research_categories_row_version; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_research_categories_row_version BEFORE UPDATE ON research.research_categories FOR EACH ROW EXECUTE FUNCTION research.fn_bump_row_version();


--
-- Name: research_categories trg_research_categories_updated_at; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_research_categories_updated_at BEFORE UPDATE ON research.research_categories FOR EACH ROW EXECUTE FUNCTION research.fn_set_updated_at();


--
-- Name: research_templates trg_research_templates_row_version; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_research_templates_row_version BEFORE UPDATE ON research.research_templates FOR EACH ROW EXECUTE FUNCTION research.fn_bump_row_version();


--
-- Name: research_templates trg_research_templates_updated_at; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_research_templates_updated_at BEFORE UPDATE ON research.research_templates FOR EACH ROW EXECUTE FUNCTION research.fn_set_updated_at();


--
-- Name: researcher_qualifications trg_researcher_qualifications_row_version; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_researcher_qualifications_row_version BEFORE UPDATE ON research.researcher_qualifications FOR EACH ROW EXECUTE FUNCTION research.fn_bump_row_version();


--
-- Name: researcher_research_areas trg_researcher_research_areas_audit; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_researcher_research_areas_audit AFTER INSERT OR DELETE OR UPDATE ON research.researcher_research_areas FOR EACH ROW EXECUTE FUNCTION research.fn_audit_trigger('researcher_id,research_area_id');


--
-- Name: researchers trg_researchers_audit; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_researchers_audit AFTER INSERT OR DELETE OR UPDATE ON research.researchers FOR EACH ROW EXECUTE FUNCTION research.fn_audit_trigger('researcher_id');


--
-- Name: researchers trg_researchers_row_version; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_researchers_row_version BEFORE UPDATE ON research.researchers FOR EACH ROW EXECUTE FUNCTION research.fn_bump_row_version();


--
-- Name: researchers trg_researchers_updated_at; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_researchers_updated_at BEFORE UPDATE ON research.researchers FOR EACH ROW EXECUTE FUNCTION research.fn_set_updated_at();


--
-- Name: roles trg_roles_audit; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_roles_audit AFTER INSERT OR DELETE OR UPDATE ON research.roles FOR EACH ROW EXECUTE FUNCTION research.fn_audit_trigger('role_id');


--
-- Name: roles trg_roles_row_version; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_roles_row_version BEFORE UPDATE ON research.roles FOR EACH ROW EXECUTE FUNCTION research.fn_bump_row_version();


--
-- Name: roles trg_roles_updated_at; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_roles_updated_at BEFORE UPDATE ON research.roles FOR EACH ROW EXECUTE FUNCTION research.fn_set_updated_at();


--
-- Name: task_history trg_task_history_audit; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_task_history_audit AFTER INSERT OR DELETE ON research.task_history FOR EACH ROW EXECUTE FUNCTION research.fn_audit_trigger('task_history_id');


--
-- Name: unit_conversions trg_unit_conversions_row_version; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_unit_conversions_row_version BEFORE UPDATE ON research.unit_conversions FOR EACH ROW EXECUTE FUNCTION research.fn_bump_row_version();


--
-- Name: unit_conversions trg_unit_conversions_updated_at; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_unit_conversions_updated_at BEFORE UPDATE ON research.unit_conversions FOR EACH ROW EXECUTE FUNCTION research.fn_set_updated_at();


--
-- Name: units trg_units_audit; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_units_audit AFTER INSERT OR DELETE OR UPDATE ON research.units FOR EACH ROW EXECUTE FUNCTION research.fn_audit_trigger('unit_id');


--
-- Name: units trg_units_row_version; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_units_row_version BEFORE UPDATE ON research.units FOR EACH ROW EXECUTE FUNCTION research.fn_bump_row_version();


--
-- Name: units trg_units_updated_at; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_units_updated_at BEFORE UPDATE ON research.units FOR EACH ROW EXECUTE FUNCTION research.fn_set_updated_at();


--
-- Name: upload_policies trg_upload_policies_audit; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_upload_policies_audit AFTER INSERT OR DELETE OR UPDATE ON research.upload_policies FOR EACH ROW EXECUTE FUNCTION research.fn_audit_trigger('policy_id');


--
-- Name: upload_policies trg_upload_policies_row_version; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_upload_policies_row_version BEFORE UPDATE ON research.upload_policies FOR EACH ROW EXECUTE FUNCTION research.fn_bump_row_version();


--
-- Name: upload_policies trg_upload_policies_updated_at; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_upload_policies_updated_at BEFORE UPDATE ON research.upload_policies FOR EACH ROW EXECUTE FUNCTION research.fn_set_updated_at();


--
-- Name: user_roles trg_user_roles_audit; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_user_roles_audit AFTER INSERT OR DELETE OR UPDATE ON research.user_roles FOR EACH ROW EXECUTE FUNCTION research.fn_audit_trigger('user_id,role_id');


--
-- Name: users trg_users_audit; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_users_audit AFTER INSERT OR DELETE OR UPDATE ON research.users FOR EACH ROW EXECUTE FUNCTION research.fn_audit_trigger('user_id');


--
-- Name: users trg_users_row_version; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_users_row_version BEFORE UPDATE ON research.users FOR EACH ROW EXECUTE FUNCTION research.fn_bump_row_version();


--
-- Name: users trg_users_updated_at; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_users_updated_at BEFORE UPDATE ON research.users FOR EACH ROW EXECUTE FUNCTION research.fn_set_updated_at();


--
-- Name: web_extracts trg_web_extracts_audit; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_web_extracts_audit AFTER INSERT OR DELETE OR UPDATE ON research.web_extracts FOR EACH ROW EXECUTE FUNCTION research.fn_audit_trigger('extract_id');


--
-- Name: web_extracts trg_web_extracts_row_version; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_web_extracts_row_version BEFORE UPDATE ON research.web_extracts FOR EACH ROW EXECUTE FUNCTION research.fn_bump_row_version();


--
-- Name: web_extracts trg_web_extracts_updated_at; Type: TRIGGER; Schema: research; Owner: -
--

CREATE TRIGGER trg_web_extracts_updated_at BEFORE UPDATE ON research.web_extracts FOR EACH ROW EXECUTE FUNCTION research.fn_set_updated_at();


--
-- Name: account_access account_access_account_id_5d82faab_fk_users_user_id; Type: FK CONSTRAINT; Schema: django_app; Owner: -
--

ALTER TABLE ONLY django_app.account_access
    ADD CONSTRAINT account_access_account_id_5d82faab_fk_users_user_id FOREIGN KEY (account_id) REFERENCES research.users(user_id) DEFERRABLE INITIALLY DEFERRED;


--
-- Name: auth_group_permissions auth_group_permissio_permission_id_84c5c92e_fk_auth_perm; Type: FK CONSTRAINT; Schema: django_app; Owner: -
--

ALTER TABLE ONLY django_app.auth_group_permissions
    ADD CONSTRAINT auth_group_permissio_permission_id_84c5c92e_fk_auth_perm FOREIGN KEY (permission_id) REFERENCES django_app.auth_permission(id) DEFERRABLE INITIALLY DEFERRED;


--
-- Name: auth_group_permissions auth_group_permissions_group_id_b120cbf9_fk_auth_group_id; Type: FK CONSTRAINT; Schema: django_app; Owner: -
--

ALTER TABLE ONLY django_app.auth_group_permissions
    ADD CONSTRAINT auth_group_permissions_group_id_b120cbf9_fk_auth_group_id FOREIGN KEY (group_id) REFERENCES django_app.auth_group(id) DEFERRABLE INITIALLY DEFERRED;


--
-- Name: auth_permission auth_permission_content_type_id_2f476e4b_fk_django_co; Type: FK CONSTRAINT; Schema: django_app; Owner: -
--

ALTER TABLE ONLY django_app.auth_permission
    ADD CONSTRAINT auth_permission_content_type_id_2f476e4b_fk_django_co FOREIGN KEY (content_type_id) REFERENCES django_app.django_content_type(id) DEFERRABLE INITIALLY DEFERRED;


--
-- Name: auth_user_groups auth_user_groups_group_id_97559544_fk_auth_group_id; Type: FK CONSTRAINT; Schema: django_app; Owner: -
--

ALTER TABLE ONLY django_app.auth_user_groups
    ADD CONSTRAINT auth_user_groups_group_id_97559544_fk_auth_group_id FOREIGN KEY (group_id) REFERENCES django_app.auth_group(id) DEFERRABLE INITIALLY DEFERRED;


--
-- Name: auth_user_groups auth_user_groups_user_id_6a12ed8b_fk_auth_user_id; Type: FK CONSTRAINT; Schema: django_app; Owner: -
--

ALTER TABLE ONLY django_app.auth_user_groups
    ADD CONSTRAINT auth_user_groups_user_id_6a12ed8b_fk_auth_user_id FOREIGN KEY (user_id) REFERENCES django_app.auth_user(id) DEFERRABLE INITIALLY DEFERRED;


--
-- Name: auth_user_user_permissions auth_user_user_permi_permission_id_1fbb5f2c_fk_auth_perm; Type: FK CONSTRAINT; Schema: django_app; Owner: -
--

ALTER TABLE ONLY django_app.auth_user_user_permissions
    ADD CONSTRAINT auth_user_user_permi_permission_id_1fbb5f2c_fk_auth_perm FOREIGN KEY (permission_id) REFERENCES django_app.auth_permission(id) DEFERRABLE INITIALLY DEFERRED;


--
-- Name: auth_user_user_permissions auth_user_user_permissions_user_id_a95ead1b_fk_auth_user_id; Type: FK CONSTRAINT; Schema: django_app; Owner: -
--

ALTER TABLE ONLY django_app.auth_user_user_permissions
    ADD CONSTRAINT auth_user_user_permissions_user_id_a95ead1b_fk_auth_user_id FOREIGN KEY (user_id) REFERENCES django_app.auth_user(id) DEFERRABLE INITIALLY DEFERRED;


--
-- Name: django_admin_log django_admin_log_content_type_id_c4bce8eb_fk_django_co; Type: FK CONSTRAINT; Schema: django_app; Owner: -
--

ALTER TABLE ONLY django_app.django_admin_log
    ADD CONSTRAINT django_admin_log_content_type_id_c4bce8eb_fk_django_co FOREIGN KEY (content_type_id) REFERENCES django_app.django_content_type(id) DEFERRABLE INITIALLY DEFERRED;


--
-- Name: django_admin_log django_admin_log_user_id_c564eba6_fk_auth_user_id; Type: FK CONSTRAINT; Schema: django_app; Owner: -
--

ALTER TABLE ONLY django_app.django_admin_log
    ADD CONSTRAINT django_admin_log_user_id_c564eba6_fk_auth_user_id FOREIGN KEY (user_id) REFERENCES django_app.auth_user(id) DEFERRABLE INITIALLY DEFERRED;


--
-- Name: email_otp email_otp_account_id_2515f639_fk_users_user_id; Type: FK CONSTRAINT; Schema: django_app; Owner: -
--

ALTER TABLE ONLY django_app.email_otp
    ADD CONSTRAINT email_otp_account_id_2515f639_fk_users_user_id FOREIGN KEY (account_id) REFERENCES research.users(user_id) DEFERRABLE INITIALLY DEFERRED;


--
-- Name: activities activities_assigned_to_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.activities
    ADD CONSTRAINT activities_assigned_to_fkey FOREIGN KEY (assigned_to) REFERENCES research.researchers(researcher_id) ON DELETE SET NULL;


--
-- Name: activities activities_milestone_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.activities
    ADD CONSTRAINT activities_milestone_id_fkey FOREIGN KEY (milestone_id) REFERENCES research.project_milestones(milestone_id) ON DELETE SET NULL;


--
-- Name: activities activities_project_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.activities
    ADD CONSTRAINT activities_project_id_fkey FOREIGN KEY (project_id) REFERENCES research.projects(project_id) ON DELETE CASCADE;


--
-- Name: budgets budgets_budget_category_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.budgets
    ADD CONSTRAINT budgets_budget_category_id_fkey FOREIGN KEY (budget_category_id) REFERENCES research.budget_categories(budget_category_id) ON DELETE RESTRICT;


--
-- Name: budgets budgets_project_funding_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.budgets
    ADD CONSTRAINT budgets_project_funding_id_fkey FOREIGN KEY (project_funding_id) REFERENCES research.project_funding(project_funding_id) ON DELETE SET NULL;


--
-- Name: budgets budgets_project_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.budgets
    ADD CONSTRAINT budgets_project_id_fkey FOREIGN KEY (project_id) REFERENCES research.projects(project_id) ON DELETE CASCADE;


--
-- Name: dataset_versions dataset_versions_created_by_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.dataset_versions
    ADD CONSTRAINT dataset_versions_created_by_fkey FOREIGN KEY (created_by) REFERENCES research.users(user_id) ON DELETE SET NULL;


--
-- Name: dataset_versions dataset_versions_publication_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.dataset_versions
    ADD CONSTRAINT dataset_versions_publication_id_fkey FOREIGN KEY (publication_id) REFERENCES research.publications(publication_id) ON DELETE SET NULL;


--
-- Name: departments departments_institution_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.departments
    ADD CONSTRAINT departments_institution_id_fkey FOREIGN KEY (institution_id) REFERENCES research.institutions(institution_id) ON DELETE CASCADE;


--
-- Name: documents documents_expense_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.documents
    ADD CONSTRAINT documents_expense_id_fkey FOREIGN KEY (expense_id) REFERENCES research.expenses(expense_id) ON DELETE CASCADE;


--
-- Name: documents documents_experiment_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.documents
    ADD CONSTRAINT documents_experiment_id_fkey FOREIGN KEY (experiment_id) REFERENCES research.experiments(experiment_id) ON DELETE CASCADE;


--
-- Name: documents documents_project_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.documents
    ADD CONSTRAINT documents_project_id_fkey FOREIGN KEY (project_id) REFERENCES research.projects(project_id) ON DELETE CASCADE;


--
-- Name: documents documents_publication_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.documents
    ADD CONSTRAINT documents_publication_id_fkey FOREIGN KEY (publication_id) REFERENCES research.publications(publication_id) ON DELETE CASCADE;


--
-- Name: documents documents_report_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.documents
    ADD CONSTRAINT documents_report_id_fkey FOREIGN KEY (report_id) REFERENCES research.reports(report_id) ON DELETE CASCADE;


--
-- Name: documents documents_uploaded_by_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.documents
    ADD CONSTRAINT documents_uploaded_by_fkey FOREIGN KEY (uploaded_by) REFERENCES research.users(user_id) ON DELETE SET NULL;


--
-- Name: equipment equipment_institution_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.equipment
    ADD CONSTRAINT equipment_institution_id_fkey FOREIGN KEY (institution_id) REFERENCES research.institutions(institution_id) ON DELETE SET NULL;


--
-- Name: ethics_approvals ethics_approvals_project_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.ethics_approvals
    ADD CONSTRAINT ethics_approvals_project_id_fkey FOREIGN KEY (project_id) REFERENCES research.projects(project_id) ON DELETE CASCADE;


--
-- Name: ethics_approvals ethics_approvals_reviewer_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.ethics_approvals
    ADD CONSTRAINT ethics_approvals_reviewer_id_fkey FOREIGN KEY (reviewer_id) REFERENCES research.researchers(researcher_id) ON DELETE SET NULL;


--
-- Name: expenses expenses_approved_by_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.expenses
    ADD CONSTRAINT expenses_approved_by_fkey FOREIGN KEY (approved_by) REFERENCES research.users(user_id) ON DELETE SET NULL;


--
-- Name: expenses expenses_budget_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.expenses
    ADD CONSTRAINT expenses_budget_id_fkey FOREIGN KEY (budget_id) REFERENCES research.budgets(budget_id) ON DELETE RESTRICT;


--
-- Name: expenses expenses_submitted_by_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.expenses
    ADD CONSTRAINT expenses_submitted_by_fkey FOREIGN KEY (submitted_by) REFERENCES research.researchers(researcher_id) ON DELETE SET NULL;


--
-- Name: experiment_measurements experiment_measurements_equipment_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.experiment_measurements
    ADD CONSTRAINT experiment_measurements_equipment_id_fkey FOREIGN KEY (equipment_id) REFERENCES research.equipment(equipment_id) ON DELETE SET NULL;


--
-- Name: experiment_measurements experiment_measurements_experiment_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.experiment_measurements
    ADD CONSTRAINT experiment_measurements_experiment_id_fkey FOREIGN KEY (experiment_id) REFERENCES research.experiments(experiment_id) ON DELETE CASCADE;


--
-- Name: experiment_measurements experiment_measurements_observation_unit_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.experiment_measurements
    ADD CONSTRAINT experiment_measurements_observation_unit_id_fkey FOREIGN KEY (observation_unit_id) REFERENCES research.observation_units(observation_unit_id) ON DELETE SET NULL;


--
-- Name: experiment_measurements experiment_measurements_parameter_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.experiment_measurements
    ADD CONSTRAINT experiment_measurements_parameter_id_fkey FOREIGN KEY (parameter_id) REFERENCES research.parameters(parameter_id) ON DELETE SET NULL;


--
-- Name: experiment_measurements experiment_measurements_recorded_by_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.experiment_measurements
    ADD CONSTRAINT experiment_measurements_recorded_by_fkey FOREIGN KEY (recorded_by) REFERENCES research.researchers(researcher_id) ON DELETE SET NULL;


--
-- Name: experiment_measurements experiment_measurements_treatment_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.experiment_measurements
    ADD CONSTRAINT experiment_measurements_treatment_id_fkey FOREIGN KEY (treatment_id) REFERENCES research.experiment_treatments(treatment_id) ON DELETE CASCADE;


--
-- Name: experiment_treatments experiment_treatments_experiment_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.experiment_treatments
    ADD CONSTRAINT experiment_treatments_experiment_id_fkey FOREIGN KEY (experiment_id) REFERENCES research.experiments(experiment_id) ON DELETE CASCADE;


--
-- Name: experiments experiments_activity_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.experiments
    ADD CONSTRAINT experiments_activity_id_fkey FOREIGN KEY (activity_id) REFERENCES research.activities(activity_id) ON DELETE SET NULL;


--
-- Name: experiments experiments_crop_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.experiments
    ADD CONSTRAINT experiments_crop_id_fkey FOREIGN KEY (crop_id) REFERENCES research.crops(crop_id) ON DELETE SET NULL;


--
-- Name: experiments experiments_lead_researcher_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.experiments
    ADD CONSTRAINT experiments_lead_researcher_id_fkey FOREIGN KEY (lead_researcher_id) REFERENCES research.researchers(researcher_id) ON DELETE SET NULL;


--
-- Name: experiments experiments_project_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.experiments
    ADD CONSTRAINT experiments_project_id_fkey FOREIGN KEY (project_id) REFERENCES research.projects(project_id) ON DELETE CASCADE;


--
-- Name: experiments experiments_site_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.experiments
    ADD CONSTRAINT experiments_site_id_fkey FOREIGN KEY (site_id) REFERENCES research.field_sites(site_id) ON DELETE RESTRICT;


--
-- Name: field_sites field_sites_institution_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.field_sites
    ADD CONSTRAINT field_sites_institution_id_fkey FOREIGN KEY (institution_id) REFERENCES research.institutions(institution_id) ON DELETE SET NULL;


--
-- Name: finance_receipts finance_receipts_entry_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.finance_receipts
    ADD CONSTRAINT finance_receipts_entry_id_fkey FOREIGN KEY (entry_id) REFERENCES research.journal_entries(entry_id) ON DELETE SET NULL;


--
-- Name: finance_receipts finance_receipts_issued_by_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.finance_receipts
    ADD CONSTRAINT finance_receipts_issued_by_fkey FOREIGN KEY (issued_by) REFERENCES research.users(user_id) ON DELETE SET NULL;


--
-- Name: finance_receipts finance_receipts_project_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.finance_receipts
    ADD CONSTRAINT finance_receipts_project_id_fkey FOREIGN KEY (project_id) REFERENCES research.projects(project_id) ON DELETE SET NULL;


--
-- Name: departments fk_departments_head; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.departments
    ADD CONSTRAINT fk_departments_head FOREIGN KEY (head_researcher_id) REFERENCES research.researchers(researcher_id) ON DELETE SET NULL;


--
-- Name: paper_reviews fk_paper_reviews_feedback_user; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.paper_reviews
    ADD CONSTRAINT fk_paper_reviews_feedback_user FOREIGN KEY (feedback_user_id) REFERENCES research.users(user_id) ON DELETE RESTRICT;


--
-- Name: projects fk_projects_research_category; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.projects
    ADD CONSTRAINT fk_projects_research_category FOREIGN KEY (research_category_id) REFERENCES research.research_categories(research_category_id);


--
-- Name: journal_entries journal_entries_budget_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.journal_entries
    ADD CONSTRAINT journal_entries_budget_id_fkey FOREIGN KEY (budget_id) REFERENCES research.budgets(budget_id) ON DELETE SET NULL;


--
-- Name: journal_entries journal_entries_created_by_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.journal_entries
    ADD CONSTRAINT journal_entries_created_by_fkey FOREIGN KEY (created_by) REFERENCES research.users(user_id) ON DELETE SET NULL;


--
-- Name: journal_entries journal_entries_expense_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.journal_entries
    ADD CONSTRAINT journal_entries_expense_id_fkey FOREIGN KEY (expense_id) REFERENCES research.expenses(expense_id) ON DELETE SET NULL;


--
-- Name: journal_entries journal_entries_project_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.journal_entries
    ADD CONSTRAINT journal_entries_project_id_fkey FOREIGN KEY (project_id) REFERENCES research.projects(project_id) ON DELETE SET NULL;


--
-- Name: journal_lines journal_lines_account_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.journal_lines
    ADD CONSTRAINT journal_lines_account_id_fkey FOREIGN KEY (account_id) REFERENCES research.ledger_accounts(account_id);


--
-- Name: journal_lines journal_lines_entry_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.journal_lines
    ADD CONSTRAINT journal_lines_entry_id_fkey FOREIGN KEY (entry_id) REFERENCES research.journal_entries(entry_id) ON DELETE CASCADE;


--
-- Name: notifications notifications_user_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.notifications
    ADD CONSTRAINT notifications_user_id_fkey FOREIGN KEY (user_id) REFERENCES research.users(user_id) ON DELETE CASCADE;


--
-- Name: observation_units observation_units_experiment_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.observation_units
    ADD CONSTRAINT observation_units_experiment_id_fkey FOREIGN KEY (experiment_id) REFERENCES research.experiments(experiment_id) ON DELETE SET NULL;


--
-- Name: observation_units observation_units_treatment_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.observation_units
    ADD CONSTRAINT observation_units_treatment_id_fkey FOREIGN KEY (treatment_id) REFERENCES research.experiment_treatments(treatment_id) ON DELETE SET NULL;


--
-- Name: observations observations_observation_unit_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.observations
    ADD CONSTRAINT observations_observation_unit_id_fkey FOREIGN KEY (observation_unit_id) REFERENCES research.observation_units(observation_unit_id) ON DELETE CASCADE;


--
-- Name: observations observations_parameter_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.observations
    ADD CONSTRAINT observations_parameter_id_fkey FOREIGN KEY (parameter_id) REFERENCES research.parameters(parameter_id) ON DELETE RESTRICT;


--
-- Name: observations observations_recorded_by_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.observations
    ADD CONSTRAINT observations_recorded_by_fkey FOREIGN KEY (recorded_by) REFERENCES research.users(user_id) ON DELETE SET NULL;


--
-- Name: paper_reviews paper_reviews_reviewer_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.paper_reviews
    ADD CONSTRAINT paper_reviews_reviewer_id_fkey FOREIGN KEY (reviewer_id) REFERENCES research.users(user_id) ON DELETE RESTRICT;


--
-- Name: paper_reviews paper_reviews_submission_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.paper_reviews
    ADD CONSTRAINT paper_reviews_submission_id_fkey FOREIGN KEY (submission_id) REFERENCES research.paper_submissions(submission_id) ON DELETE CASCADE;


--
-- Name: paper_submissions paper_submissions_policy_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.paper_submissions
    ADD CONSTRAINT paper_submissions_policy_id_fkey FOREIGN KEY (policy_id) REFERENCES research.upload_policies(policy_id) ON DELETE SET NULL;


--
-- Name: paper_submissions paper_submissions_submitted_by_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.paper_submissions
    ADD CONSTRAINT paper_submissions_submitted_by_fkey FOREIGN KEY (submitted_by) REFERENCES research.users(user_id) ON DELETE RESTRICT;


--
-- Name: parameters parameters_unit_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.parameters
    ADD CONSTRAINT parameters_unit_id_fkey FOREIGN KEY (unit_id) REFERENCES research.units(unit_id) ON DELETE SET NULL;


--
-- Name: project_funding project_funding_funding_source_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.project_funding
    ADD CONSTRAINT project_funding_funding_source_id_fkey FOREIGN KEY (funding_source_id) REFERENCES research.funding_sources(funding_source_id) ON DELETE RESTRICT;


--
-- Name: project_funding project_funding_project_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.project_funding
    ADD CONSTRAINT project_funding_project_id_fkey FOREIGN KEY (project_id) REFERENCES research.projects(project_id) ON DELETE CASCADE;


--
-- Name: project_members project_members_project_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.project_members
    ADD CONSTRAINT project_members_project_id_fkey FOREIGN KEY (project_id) REFERENCES research.projects(project_id) ON DELETE CASCADE;


--
-- Name: project_members project_members_researcher_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.project_members
    ADD CONSTRAINT project_members_researcher_id_fkey FOREIGN KEY (researcher_id) REFERENCES research.researchers(researcher_id) ON DELETE RESTRICT;


--
-- Name: project_milestones project_milestones_project_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.project_milestones
    ADD CONSTRAINT project_milestones_project_id_fkey FOREIGN KEY (project_id) REFERENCES research.projects(project_id) ON DELETE CASCADE;


--
-- Name: project_partners project_partners_institution_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.project_partners
    ADD CONSTRAINT project_partners_institution_id_fkey FOREIGN KEY (institution_id) REFERENCES research.institutions(institution_id) ON DELETE RESTRICT;


--
-- Name: project_partners project_partners_project_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.project_partners
    ADD CONSTRAINT project_partners_project_id_fkey FOREIGN KEY (project_id) REFERENCES research.projects(project_id) ON DELETE CASCADE;


--
-- Name: project_status_history project_status_history_changed_by_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.project_status_history
    ADD CONSTRAINT project_status_history_changed_by_fkey FOREIGN KEY (changed_by) REFERENCES research.users(user_id) ON DELETE SET NULL;


--
-- Name: project_status_history project_status_history_project_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.project_status_history
    ADD CONSTRAINT project_status_history_project_id_fkey FOREIGN KEY (project_id) REFERENCES research.projects(project_id) ON DELETE CASCADE;


--
-- Name: projects projects_created_by_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.projects
    ADD CONSTRAINT projects_created_by_fkey FOREIGN KEY (created_by) REFERENCES research.users(user_id) ON DELETE SET NULL;


--
-- Name: projects projects_department_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.projects
    ADD CONSTRAINT projects_department_id_fkey FOREIGN KEY (department_id) REFERENCES research.departments(department_id) ON DELETE SET NULL;


--
-- Name: projects projects_principal_investigator_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.projects
    ADD CONSTRAINT projects_principal_investigator_id_fkey FOREIGN KEY (principal_investigator_id) REFERENCES research.researchers(researcher_id) ON DELETE RESTRICT;


--
-- Name: projects projects_research_area_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.projects
    ADD CONSTRAINT projects_research_area_id_fkey FOREIGN KEY (research_area_id) REFERENCES research.research_areas(research_area_id) ON DELETE SET NULL;


--
-- Name: proposal_reviews proposal_reviews_project_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.proposal_reviews
    ADD CONSTRAINT proposal_reviews_project_id_fkey FOREIGN KEY (project_id) REFERENCES research.projects(project_id) ON DELETE CASCADE;


--
-- Name: proposal_reviews proposal_reviews_reviewer_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.proposal_reviews
    ADD CONSTRAINT proposal_reviews_reviewer_id_fkey FOREIGN KEY (reviewer_id) REFERENCES research.users(user_id) ON DELETE RESTRICT;


--
-- Name: publication_authors publication_authors_affiliation_institution_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.publication_authors
    ADD CONSTRAINT publication_authors_affiliation_institution_id_fkey FOREIGN KEY (affiliation_institution_id) REFERENCES research.institutions(institution_id) ON DELETE SET NULL;


--
-- Name: publication_authors publication_authors_publication_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.publication_authors
    ADD CONSTRAINT publication_authors_publication_id_fkey FOREIGN KEY (publication_id) REFERENCES research.publications(publication_id) ON DELETE CASCADE;


--
-- Name: publication_authors publication_authors_researcher_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.publication_authors
    ADD CONSTRAINT publication_authors_researcher_id_fkey FOREIGN KEY (researcher_id) REFERENCES research.researchers(researcher_id) ON DELETE RESTRICT;


--
-- Name: publications publications_experiment_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.publications
    ADD CONSTRAINT publications_experiment_id_fkey FOREIGN KEY (experiment_id) REFERENCES research.experiments(experiment_id) ON DELETE SET NULL;


--
-- Name: publications publications_project_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.publications
    ADD CONSTRAINT publications_project_id_fkey FOREIGN KEY (project_id) REFERENCES research.projects(project_id) ON DELETE SET NULL;


--
-- Name: publications publications_venue_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.publications
    ADD CONSTRAINT publications_venue_id_fkey FOREIGN KEY (venue_id) REFERENCES research.publication_venues(venue_id) ON DELETE SET NULL;


--
-- Name: report_reviews report_reviews_report_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.report_reviews
    ADD CONSTRAINT report_reviews_report_id_fkey FOREIGN KEY (report_id) REFERENCES research.reports(report_id) ON DELETE CASCADE;


--
-- Name: report_reviews report_reviews_reviewer_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.report_reviews
    ADD CONSTRAINT report_reviews_reviewer_id_fkey FOREIGN KEY (reviewer_id) REFERENCES research.researchers(researcher_id) ON DELETE RESTRICT;


--
-- Name: reports reports_project_funding_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.reports
    ADD CONSTRAINT reports_project_funding_id_fkey FOREIGN KEY (project_funding_id) REFERENCES research.project_funding(project_funding_id) ON DELETE SET NULL;


--
-- Name: reports reports_project_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.reports
    ADD CONSTRAINT reports_project_id_fkey FOREIGN KEY (project_id) REFERENCES research.projects(project_id) ON DELETE CASCADE;


--
-- Name: reports reports_submitted_by_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.reports
    ADD CONSTRAINT reports_submitted_by_fkey FOREIGN KEY (submitted_by) REFERENCES research.researchers(researcher_id) ON DELETE SET NULL;


--
-- Name: research_areas research_areas_parent_area_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.research_areas
    ADD CONSTRAINT research_areas_parent_area_id_fkey FOREIGN KEY (parent_area_id) REFERENCES research.research_areas(research_area_id) ON DELETE SET NULL;


--
-- Name: researcher_qualifications researcher_qualifications_researcher_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.researcher_qualifications
    ADD CONSTRAINT researcher_qualifications_researcher_id_fkey FOREIGN KEY (researcher_id) REFERENCES research.researchers(researcher_id) ON DELETE CASCADE;


--
-- Name: researcher_research_areas researcher_research_areas_research_area_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.researcher_research_areas
    ADD CONSTRAINT researcher_research_areas_research_area_id_fkey FOREIGN KEY (research_area_id) REFERENCES research.research_areas(research_area_id) ON DELETE CASCADE;


--
-- Name: researcher_research_areas researcher_research_areas_researcher_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.researcher_research_areas
    ADD CONSTRAINT researcher_research_areas_researcher_id_fkey FOREIGN KEY (researcher_id) REFERENCES research.researchers(researcher_id) ON DELETE CASCADE;


--
-- Name: researchers researchers_department_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.researchers
    ADD CONSTRAINT researchers_department_id_fkey FOREIGN KEY (department_id) REFERENCES research.departments(department_id) ON DELETE SET NULL;


--
-- Name: researchers researchers_institution_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.researchers
    ADD CONSTRAINT researchers_institution_id_fkey FOREIGN KEY (institution_id) REFERENCES research.institutions(institution_id) ON DELETE RESTRICT;


--
-- Name: researchers researchers_user_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.researchers
    ADD CONSTRAINT researchers_user_id_fkey FOREIGN KEY (user_id) REFERENCES research.users(user_id) ON DELETE SET NULL;


--
-- Name: task_history task_history_activity_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.task_history
    ADD CONSTRAINT task_history_activity_id_fkey FOREIGN KEY (activity_id) REFERENCES research.activities(activity_id) ON DELETE CASCADE;


--
-- Name: task_history task_history_changed_by_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.task_history
    ADD CONSTRAINT task_history_changed_by_fkey FOREIGN KEY (changed_by) REFERENCES research.users(user_id) ON DELETE SET NULL;


--
-- Name: unit_conversions unit_conversions_from_unit_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.unit_conversions
    ADD CONSTRAINT unit_conversions_from_unit_id_fkey FOREIGN KEY (from_unit_id) REFERENCES research.units(unit_id) ON DELETE CASCADE;


--
-- Name: unit_conversions unit_conversions_to_unit_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.unit_conversions
    ADD CONSTRAINT unit_conversions_to_unit_id_fkey FOREIGN KEY (to_unit_id) REFERENCES research.units(unit_id) ON DELETE CASCADE;


--
-- Name: upload_policies upload_policies_set_by_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.upload_policies
    ADD CONSTRAINT upload_policies_set_by_fkey FOREIGN KEY (set_by) REFERENCES research.users(user_id) ON DELETE SET NULL;


--
-- Name: user_roles user_roles_assigned_by_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.user_roles
    ADD CONSTRAINT user_roles_assigned_by_fkey FOREIGN KEY (assigned_by) REFERENCES research.users(user_id) ON DELETE SET NULL;


--
-- Name: user_roles user_roles_role_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.user_roles
    ADD CONSTRAINT user_roles_role_id_fkey FOREIGN KEY (role_id) REFERENCES research.roles(role_id) ON DELETE RESTRICT;


--
-- Name: user_roles user_roles_user_id_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.user_roles
    ADD CONSTRAINT user_roles_user_id_fkey FOREIGN KEY (user_id) REFERENCES research.users(user_id) ON DELETE CASCADE;


--
-- Name: web_extracts web_extracts_recorded_by_fkey; Type: FK CONSTRAINT; Schema: research; Owner: -
--

ALTER TABLE ONLY research.web_extracts
    ADD CONSTRAINT web_extracts_recorded_by_fkey FOREIGN KEY (recorded_by) REFERENCES research.users(user_id) ON DELETE SET NULL;


--
-- PostgreSQL database dump complete
--

