-- 安装标识只在账号内关联。待确认、已配对、已撤销共用同一条生命周期记录。
CREATE TABLE devices (
    id uuid PRIMARY KEY,
    account_id uuid NOT NULL REFERENCES accounts(id),
    installation_id uuid NOT NULL,
    name text NOT NULL CHECK (char_length(btrim(name)) BETWEEN 1 AND 64),
    platform text NOT NULL CHECK (platform IN ('android', 'ios')),
    role text NOT NULL CHECK (role IN ('monitor', 'controller')),
    pairing_id uuid NOT NULL UNIQUE,
    session_hash bytea REFERENCES auth_sessions(token_hash),
    proof_hash bytea,
    expires_at timestamptz NOT NULL,
    paired_at timestamptz,
    revoked_at timestamptz,
    device_key_hash bytea,
    CHECK (
        (paired_at IS NULL AND revoked_at IS NULL AND session_hash IS NOT NULL
         AND proof_hash IS NOT NULL AND device_key_hash IS NULL)
        OR
        (paired_at IS NOT NULL AND session_hash IS NULL AND proof_hash IS NULL
         AND ((revoked_at IS NULL) = (device_key_hash IS NOT NULL)))
    )
);

CREATE UNIQUE INDEX devices_one_binding ON devices (account_id, installation_id)
    WHERE revoked_at IS NULL;
CREATE INDEX devices_owned ON devices (account_id, id)
    WHERE paired_at IS NOT NULL AND revoked_at IS NULL;

-- 仅保留最新快照，不将手机报告解释为播放器或文件回放证据。
CREATE TABLE device_status (
    device_id uuid PRIMARY KEY REFERENCES devices(id),
    sequence bigint NOT NULL CHECK (sequence > 0),
    connected_at timestamptz NOT NULL,
    received_at timestamptz NOT NULL,
    observed_at timestamptz NOT NULL,
    snapshot jsonb NOT NULL,
    last_issue text,
    last_issue_at timestamptz,
    CHECK ((last_issue IS NULL) = (last_issue_at IS NULL))
);
