-- Let a reviewer record where the other person should correct the paper,
-- and name the account that receives the accepted or rejected status.

BEGIN;

ALTER TABLE research.paper_reviews
    ADD COLUMN IF NOT EXISTS corrections TEXT;

ALTER TABLE research.paper_reviews
    ADD COLUMN IF NOT EXISTS feedback_user_id BIGINT;

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint WHERE conname = 'fk_paper_reviews_feedback_user'
    ) THEN
        ALTER TABLE research.paper_reviews
            ADD CONSTRAINT fk_paper_reviews_feedback_user
            FOREIGN KEY (feedback_user_id) REFERENCES research.users (user_id) ON DELETE RESTRICT;
    END IF;
END $$;

CREATE INDEX IF NOT EXISTS ix_paper_reviews_feedback_user
    ON research.paper_reviews (feedback_user_id);

CREATE OR REPLACE FUNCTION research.fn_apply_paper_review()
RETURNS trigger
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

COMMIT;
