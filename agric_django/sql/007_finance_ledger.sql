-- Double-entry ledger and receipts. Safe to run more than once.

CREATE TABLE IF NOT EXISTS research.finance_counters (
    counter_key VARCHAR(40) PRIMARY KEY,
    last_value INTEGER NOT NULL CHECK (last_value >= 0)
);

CREATE TABLE IF NOT EXISTS research.ledger_accounts (
    account_id SMALLSERIAL PRIMARY KEY,
    code VARCHAR(10) NOT NULL UNIQUE,
    name VARCHAR(120) NOT NULL,
    account_type VARCHAR(20) NOT NULL,
    is_active BOOLEAN NOT NULL DEFAULT TRUE,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT ck_ledger_accounts_type CHECK (
        account_type IN ('asset', 'liability', 'equity', 'income', 'expense')
    )
);

INSERT INTO research.ledger_accounts (code, name, account_type)
VALUES
    ('1000', 'Cash', 'asset'),
    ('1100', 'Bank', 'asset'),
    ('1200', 'Grants receivable', 'asset'),
    ('2000', 'Accounts payable', 'liability'),
    ('3000', 'Fund balance', 'equity'),
    ('4000', 'Grant income', 'income'),
    ('4100', 'Other income', 'income'),
    ('5000', 'Research expenses', 'expense'),
    ('5100', 'Field operations', 'expense'),
    ('5200', 'Laboratory costs', 'expense'),
    ('5300', 'Travel', 'expense'),
    ('5400', 'Personnel', 'expense')
ON CONFLICT (code) DO NOTHING;

CREATE TABLE IF NOT EXISTS research.journal_entries (
    entry_id BIGSERIAL PRIMARY KEY,
    entry_no VARCHAR(30) NOT NULL UNIQUE,
    entry_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    description VARCHAR(300) NOT NULL,
    currency VARCHAR(3) NOT NULL DEFAULT 'USD',
    project_id BIGINT REFERENCES research.projects (project_id) ON DELETE SET NULL,
    budget_id BIGINT REFERENCES research.budgets (budget_id) ON DELETE SET NULL,
    expense_id BIGINT REFERENCES research.expenses (expense_id) ON DELETE SET NULL,
    created_by BIGINT REFERENCES research.users (user_id) ON DELETE SET NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS ix_journal_entries_when
    ON research.journal_entries (entry_at DESC);

CREATE INDEX IF NOT EXISTS ix_journal_entries_project
    ON research.journal_entries (project_id);

CREATE TABLE IF NOT EXISTS research.journal_lines (
    line_id BIGSERIAL PRIMARY KEY,
    entry_id BIGINT NOT NULL REFERENCES research.journal_entries (entry_id) ON DELETE CASCADE,
    account_id SMALLINT NOT NULL REFERENCES research.ledger_accounts (account_id),
    debit NUMERIC(15, 2) NOT NULL DEFAULT 0,
    credit NUMERIC(15, 2) NOT NULL DEFAULT 0,
    CONSTRAINT ck_journal_line_amount CHECK (debit >= 0 AND credit >= 0),
    CONSTRAINT ck_journal_line_one_side CHECK (
        (debit > 0 AND credit = 0) OR (credit > 0 AND debit = 0)
    )
);

CREATE INDEX IF NOT EXISTS ix_journal_lines_entry
    ON research.journal_lines (entry_id);

CREATE INDEX IF NOT EXISTS ix_journal_lines_account
    ON research.journal_lines (account_id);

CREATE TABLE IF NOT EXISTS research.finance_receipts (
    receipt_id BIGSERIAL PRIMARY KEY,
    receipt_no VARCHAR(40) NOT NULL UNIQUE,
    issued_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    person_name VARCHAR(200) NOT NULL,
    amount NUMERIC(15, 2) NOT NULL,
    currency VARCHAR(3) NOT NULL DEFAULT 'USD',
    description VARCHAR(300) NOT NULL,
    debit_account VARCHAR(160) NOT NULL,
    credit_account VARCHAR(160) NOT NULL,
    project_id BIGINT REFERENCES research.projects (project_id) ON DELETE SET NULL,
    entry_id BIGINT REFERENCES research.journal_entries (entry_id) ON DELETE SET NULL,
    issued_by BIGINT REFERENCES research.users (user_id) ON DELETE SET NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT ck_finance_receipts_amount CHECK (amount > 0)
);

CREATE INDEX IF NOT EXISTS ix_finance_receipts_issued
    ON research.finance_receipts (issued_at DESC);
