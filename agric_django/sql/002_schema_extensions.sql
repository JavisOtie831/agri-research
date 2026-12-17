-- ARPMS schema extensions. Idempotent, schema-qualified, and transactional.
-- The existing 33 tables stay the source of truth. This script only adds columns,
-- lookup data, history tables, and triggers. It does not recreate research logic
-- that already lives in research.fn_validate_expense or research.fn_refresh_project_progress.
--
-- Status migration (safe with an empty projects table, and correct if rows appear later):
--   active    -> ongoing
--   on_hold   -> suspended
--   cancelled -> rejected

BEGIN;

CREATE OR REPLACE FUNCTION research.fn_bump_row_version()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    NEW.row_version := OLD.row_version + 1;
    RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION research.fn_record_project_status()
RETURNS trigger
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

CREATE OR REPLACE FUNCTION research.fn_record_task_history()
RETURNS trigger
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

ALTER TABLE research.researchers
    ADD COLUMN IF NOT EXISTS staff_number VARCHAR(40);

CREATE UNIQUE INDEX IF NOT EXISTS uq_researchers_staff_number
    ON research.researchers (lower(staff_number))
    WHERE staff_number IS NOT NULL;

CREATE TABLE IF NOT EXISTS research.researcher_qualifications (
    qualification_id BIGSERIAL PRIMARY KEY,
    researcher_id BIGINT NOT NULL REFERENCES research.researchers (researcher_id) ON DELETE CASCADE,
    degree_level VARCHAR(20) NOT NULL,
    field_of_study VARCHAR(200) NOT NULL,
    institution VARCHAR(200) NOT NULL,
    year_awarded SMALLINT NOT NULL,
    row_version INTEGER NOT NULL DEFAULT 1,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT ck_qualifications_degree CHECK (
        degree_level IN ('certificate', 'diploma', 'bachelor', 'master', 'doctorate', 'other')
    ),
    CONSTRAINT ck_qualifications_year CHECK (year_awarded BETWEEN 1900 AND 2100)
);

CREATE INDEX IF NOT EXISTS ix_qualifications_researcher
    ON research.researcher_qualifications (researcher_id);

CREATE TABLE IF NOT EXISTS research.research_categories (
    research_category_id SMALLSERIAL PRIMARY KEY,
    name VARCHAR(80) NOT NULL,
    description TEXT,
    row_version INTEGER NOT NULL DEFAULT 1,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT uq_research_categories_name UNIQUE (name)
);

INSERT INTO research.research_categories (name)
VALUES
    ('Crop production'),
    ('Soil science'),
    ('Climate adaptation'),
    ('Plant pathology'),
    ('Animal science'),
    ('Agricultural economics'),
    ('Post-harvest technology')
ON CONFLICT (name) DO NOTHING;

ALTER TABLE research.projects
    ADD COLUMN IF NOT EXISTS research_category_id SMALLINT;

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conname = 'fk_projects_research_category'
          AND conrelid = 'research.projects'::regclass
    ) THEN
        ALTER TABLE research.projects
            ADD CONSTRAINT fk_projects_research_category
            FOREIGN KEY (research_category_id)
            REFERENCES research.research_categories (research_category_id);
    END IF;
END $$;

CREATE INDEX IF NOT EXISTS ix_projects_research_category
    ON research.projects (research_category_id);

ALTER TABLE research.projects DROP CONSTRAINT IF EXISTS projects_status_check;
ALTER TABLE research.projects DROP CONSTRAINT IF EXISTS ck_projects_status;

UPDATE research.projects SET status = 'ongoing' WHERE status = 'active';
UPDATE research.projects SET status = 'suspended' WHERE status = 'on_hold';
UPDATE research.projects SET status = 'rejected' WHERE status = 'cancelled';

ALTER TABLE research.projects
    ADD CONSTRAINT ck_projects_status CHECK (
        status IN (
            'draft', 'submitted', 'under_review', 'returned',
            'approved', 'rejected', 'ongoing', 'completed', 'suspended'
        )
    );

CREATE TABLE IF NOT EXISTS research.project_status_history (
    project_status_history_id BIGSERIAL PRIMARY KEY,
    project_id BIGINT NOT NULL REFERENCES research.projects (project_id) ON DELETE CASCADE,
    from_status VARCHAR(20),
    to_status VARCHAR(20) NOT NULL,
    changed_by BIGINT REFERENCES research.users (user_id) ON DELETE SET NULL,
    reason TEXT,
    changed_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS ix_project_status_history_project
    ON research.project_status_history (project_id, changed_at DESC);

CREATE TABLE IF NOT EXISTS research.proposal_reviews (
    proposal_review_id BIGSERIAL PRIMARY KEY,
    project_id BIGINT NOT NULL REFERENCES research.projects (project_id) ON DELETE CASCADE,
    submission_no INTEGER NOT NULL CHECK (submission_no >= 1),
    review_stage VARCHAR(20) NOT NULL,
    reviewer_id BIGINT NOT NULL REFERENCES research.users (user_id) ON DELETE RESTRICT,
    decision VARCHAR(20) NOT NULL,
    comments TEXT,
    decided_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    row_version INTEGER NOT NULL DEFAULT 1,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT ck_proposal_reviews_stage CHECK (review_stage IN ('supervisor', 'committee')),
    CONSTRAINT ck_proposal_reviews_decision CHECK (decision IN ('recommend', 'return', 'approve', 'reject'))
);

CREATE INDEX IF NOT EXISTS ix_proposal_reviews_project
    ON research.proposal_reviews (project_id, submission_no, decided_at DESC);

ALTER TABLE research.project_members DROP CONSTRAINT IF EXISTS project_members_member_role_check;
ALTER TABLE research.project_members DROP CONSTRAINT IF EXISTS ck_project_members_role;

ALTER TABLE research.project_members
    ADD CONSTRAINT ck_project_members_role CHECK (
        member_role IN (
            'principal_investigator', 'co_investigator', 'supervisor', 'team_member',
            'field_technician', 'student', 'advisor', 'collaborator'
        )
    );

ALTER TABLE research.project_members
    ADD COLUMN IF NOT EXISTS responsibility TEXT;

ALTER TABLE research.activities
    ADD COLUMN IF NOT EXISTS priority VARCHAR(10) NOT NULL DEFAULT 'medium';

ALTER TABLE research.activities DROP CONSTRAINT IF EXISTS ck_activities_priority;
ALTER TABLE research.activities
    ADD CONSTRAINT ck_activities_priority CHECK (
        priority IN ('low', 'medium', 'high', 'urgent')
    );

CREATE INDEX IF NOT EXISTS ix_activities_priority_due
    ON research.activities (priority, end_date);

CREATE TABLE IF NOT EXISTS research.task_history (
    task_history_id BIGSERIAL PRIMARY KEY,
    activity_id BIGINT NOT NULL REFERENCES research.activities (activity_id) ON DELETE CASCADE,
    changed_by BIGINT REFERENCES research.users (user_id) ON DELETE SET NULL,
    old_status VARCHAR(15),
    new_status VARCHAR(15) NOT NULL,
    progress_percent NUMERIC(5, 2),
    note TEXT,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS ix_task_history_activity
    ON research.task_history (activity_id, created_at DESC);

CREATE TABLE IF NOT EXISTS research.project_code_counters (
    code_year INTEGER PRIMARY KEY,
    last_value INTEGER NOT NULL CHECK (last_value >= 0)
);

CREATE OR REPLACE FUNCTION research.fn_next_project_code(p_year INTEGER DEFAULT NULL)
RETURNS VARCHAR(30)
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

INSERT INTO research.roles (role_name, description)
VALUES ('supervisor', 'Supervises proposals and the team assigned to a project.')
ON CONFLICT (role_name) DO NOTHING;

-- Optimistic locking on every table that is updated in place.
DO $$
DECLARE
    t TEXT;
BEGIN
    FOREACH t IN ARRAY ARRAY[
        'users', 'roles', 'institutions', 'departments', 'researchers', 'research_areas',
        'projects', 'project_milestones', 'ethics_approvals', 'activities', 'field_sites',
        'crops', 'equipment', 'experiments', 'experiment_treatments', 'funding_sources',
        'project_funding', 'budget_categories', 'budgets', 'expenses', 'reports',
        'publication_venues', 'publications', 'documents',
        'project_members', 'project_partners',
        'researcher_qualifications', 'research_categories', 'proposal_reviews'
    ]
    LOOP
        EXECUTE format(
            'ALTER TABLE research.%I ADD COLUMN IF NOT EXISTS row_version INTEGER NOT NULL DEFAULT 1',
            t
        );
        EXECUTE format('DROP TRIGGER IF EXISTS trg_%I_row_version ON research.%I', t, t);
        EXECUTE format(
            'CREATE TRIGGER trg_%I_row_version BEFORE UPDATE ON research.%I FOR EACH ROW EXECUTE FUNCTION research.fn_bump_row_version()',
            t, t
        );
    END LOOP;
END $$;

CREATE OR REPLACE TRIGGER trg_qualifications_updated_at
    BEFORE UPDATE ON research.researcher_qualifications
    FOR EACH ROW EXECUTE FUNCTION research.fn_set_updated_at();

CREATE OR REPLACE TRIGGER trg_qualifications_audit
    AFTER INSERT OR UPDATE OR DELETE ON research.researcher_qualifications
    FOR EACH ROW EXECUTE FUNCTION research.fn_audit_trigger('qualification_id');

CREATE OR REPLACE TRIGGER trg_research_categories_updated_at
    BEFORE UPDATE ON research.research_categories
    FOR EACH ROW EXECUTE FUNCTION research.fn_set_updated_at();

CREATE OR REPLACE TRIGGER trg_research_categories_audit
    AFTER INSERT OR UPDATE OR DELETE ON research.research_categories
    FOR EACH ROW EXECUTE FUNCTION research.fn_audit_trigger('research_category_id');

CREATE OR REPLACE TRIGGER trg_proposal_reviews_updated_at
    BEFORE UPDATE ON research.proposal_reviews
    FOR EACH ROW EXECUTE FUNCTION research.fn_set_updated_at();

CREATE OR REPLACE TRIGGER trg_proposal_reviews_audit
    AFTER INSERT OR UPDATE OR DELETE ON research.proposal_reviews
    FOR EACH ROW EXECUTE FUNCTION research.fn_audit_trigger('proposal_review_id');

CREATE OR REPLACE TRIGGER trg_project_status_history_audit
    AFTER INSERT OR DELETE ON research.project_status_history
    FOR EACH ROW EXECUTE FUNCTION research.fn_audit_trigger('project_status_history_id');

CREATE OR REPLACE TRIGGER trg_task_history_audit
    AFTER INSERT OR DELETE ON research.task_history
    FOR EACH ROW EXECUTE FUNCTION research.fn_audit_trigger('task_history_id');

CREATE OR REPLACE TRIGGER trg_projects_status_history
    AFTER INSERT OR UPDATE OF status ON research.projects
    FOR EACH ROW EXECUTE FUNCTION research.fn_record_project_status();

CREATE OR REPLACE TRIGGER trg_activities_task_history
    AFTER INSERT OR UPDATE OF status, progress_percent ON research.activities
    FOR EACH ROW EXECUTE FUNCTION research.fn_record_task_history();

COMMIT;
