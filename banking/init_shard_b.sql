
CREATE TABLE IF NOT EXISTS accounts (
    account_id VARCHAR(5) PRIMARY KEY,
    balance NUMERIC(18, 2) NOT NULL CHECK (balance >= 0),

    CONSTRAINT shard_b_account_range
        CHECK (account_id >= 'A1001' AND account_id <= 'A2000')
);

INSERT INTO accounts (account_id, balance)
SELECT
    'A' || LPAD(account_number::TEXT, 4, '0'),
    500.00
FROM generate_series(1001, 2000) AS account_number
ON CONFLICT (account_id) DO NOTHING;


CREATE TABLE IF NOT EXISTS participant_transactions (
    transaction_id VARCHAR(64) PRIMARY KEY,
    gid VARCHAR(100) NOT NULL UNIQUE,
    operation VARCHAR(6) NOT NULL,
    account_id VARCHAR(5) NOT NULL,
    amount NUMERIC(18,2) NOT NULL,
    status VARCHAR(20) NOT NULL,
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS request_results (
    request_id VARCHAR(128) PRIMARY KEY,
    fingerprint TEXT NOT NULL,
    response JSONB
);
