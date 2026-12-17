-- 发起会话、当时的角色和采集会话都必须仍然有效。
CREATE TABLE device_commands (
    id uuid PRIMARY KEY, device_id uuid NOT NULL REFERENCES devices(id),
    actor bytea NOT NULL REFERENCES auth_sessions(token_hash),
    kind text NOT NULL, role_version bigint NOT NULL, session text,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(), expires_at timestamptz NOT NULL,
    state text NOT NULL DEFAULT 'sent', reason text,
    changed_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX commands_recent ON device_commands(device_id,created_at DESC);
CREATE TABLE command_receipts (
    command_id uuid REFERENCES device_commands(id), state text NOT NULL,
    at timestamptz NOT NULL DEFAULT clock_timestamp(), reason text, late boolean NOT NULL,
    PRIMARY KEY (command_id,state)
);
