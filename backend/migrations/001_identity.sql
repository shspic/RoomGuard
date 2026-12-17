CREATE TABLE accounts (
    id uuid PRIMARY KEY,
    channel text NOT NULL CHECK (channel IN ('phone', 'email')),
    address text NOT NULL,
    password_hash text NOT NULL,
    auth_version bigint NOT NULL DEFAULT 1,
    is_admin boolean NOT NULL DEFAULT false,
    enabled boolean NOT NULL DEFAULT true,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    UNIQUE (channel, address)
);

CREATE TABLE verification_challenges (
    id uuid PRIMARY KEY,
    target_hash bytea NOT NULL,
    purpose text NOT NULL CHECK (purpose IN ('register', 'login', 'reset')),
    code_hash bytea NOT NULL,
    account_id uuid REFERENCES accounts(id),
    auth_version bigint,
    delivered boolean NOT NULL DEFAULT false,
    failed_attempts smallint NOT NULL DEFAULT 0 CHECK (failed_attempts BETWEEN 0 AND 5),
    issued_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    expires_at timestamptz NOT NULL,
    consumed_at timestamptz
);
CREATE INDEX challenges_recent ON verification_challenges (target_hash, purpose, issued_at DESC);

CREATE TABLE auth_sessions (
    token_hash bytea PRIMARY KEY,
    account_id uuid NOT NULL REFERENCES accounts(id),
    device_id uuid NOT NULL,
    client text NOT NULL CHECK (client IN ('web', 'mobile')),
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    expires_at timestamptz NOT NULL,
    revoked_at timestamptz
);
CREATE INDEX sessions_by_account ON auth_sessions (account_id, device_id);

CREATE TABLE invitations (
    id uuid PRIMARY KEY,
    code_hash bytea NOT NULL UNIQUE,
    created_by uuid NOT NULL REFERENCES accounts(id),
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    expires_at timestamptz NOT NULL,
    revoked_at timestamptz,
    used_by uuid REFERENCES accounts(id),
    used_at timestamptz,
    CHECK ((used_at IS NULL) = (used_by IS NULL))
);

CREATE TABLE auth_limits (
    bucket bytea PRIMARY KEY,
    window_start timestamptz NOT NULL DEFAULT clock_timestamp(),
    attempts integer NOT NULL CHECK (attempts > 0)
);

CREATE TABLE security_events (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    account_id uuid REFERENCES accounts(id),
    actor_id uuid REFERENCES accounts(id),
    kind text NOT NULL,
    happened_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX security_events_by_account ON security_events (account_id, happened_at DESC);
