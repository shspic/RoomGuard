-- 密钥本体在 Windows 当前用户的独立保护区。业务库只存随机引用和展示状态。
CREATE TABLE analysis_keys (
    account_id uuid NOT NULL REFERENCES accounts(id),
    provider text NOT NULL,
    version uuid NOT NULL UNIQUE,
    mask text NOT NULL,
    status text NOT NULL CHECK (status IN ('unverified','verified','failed','missing')),
    PRIMARY KEY (account_id, provider)
);

CREATE TABLE analysis_jobs (
    id uuid PRIMARY KEY,
    account_id uuid NOT NULL REFERENCES accounts(id),
    source uuid NOT NULL,
    kind text NOT NULL CHECK (kind IN ('self','remote','phone','diagnosis')),
    role_version bigint,
    start_ms bigint NOT NULL,
    end_ms bigint NOT NULL CHECK (end_ms > start_ms),
    period_minutes integer NOT NULL,
    watch bytea NOT NULL,
    notify boolean NOT NULL,
    speech text NOT NULL,
    speech_model text NOT NULL,
    speech_key uuid,
    writer text NOT NULL,
    writer_model text NOT NULL,
    writer_key uuid,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    expires_at timestamptz NOT NULL,
    audio_revoked_at timestamptz,
    text_revoked_at timestamptz,
    paused boolean NOT NULL DEFAULT false,
    UNIQUE (account_id,id)
);
CREATE INDEX analysis_history ON analysis_jobs(account_id, created_at DESC);

-- 指纹包含处理配置，范围不包含 Key。受理不明时换 Key 也不能重新发出同一份材料。
CREATE TABLE analysis_tasks (
    id uuid PRIMARY KEY,
    account_id uuid NOT NULL REFERENCES accounts(id),
    purpose text NOT NULL CHECK (purpose IN ('audio','text','diagnosis')),
    fingerprint text NOT NULL,
    scope text NOT NULL,
    cloud boolean NOT NULL,
    state text NOT NULL DEFAULT 'ready'
        CHECK (state IN ('ready','running','done','failed','pending','deleted')),
    reason text,
    claim uuid,
    lease_until timestamptz,
    attempts integer NOT NULL DEFAULT 0,
    started_at timestamptz,
    finished_at timestamptz,
    result bytea,
    UNIQUE (account_id,id),
    UNIQUE (account_id,purpose,fingerprint)
);
CREATE UNIQUE INDEX analysis_uncertain ON analysis_tasks(account_id,purpose,scope)
    WHERE cloud AND state IN ('running','pending');

CREATE TABLE analysis_items (
    account_id uuid NOT NULL,
    job_id uuid NOT NULL,
    clip_id uuid NOT NULL,
    start_ms bigint NOT NULL,
    samples integer NOT NULL CHECK (samples BETWEEN 1 AND 4800000),
    sha256 text NOT NULL,
    task_id uuid NOT NULL,
    PRIMARY KEY (job_id,clip_id),
    FOREIGN KEY (account_id,job_id) REFERENCES analysis_jobs(account_id,id),
    FOREIGN KEY (account_id,task_id) REFERENCES analysis_tasks(account_id,id)
);
CREATE INDEX analysis_items_by_task ON analysis_items(task_id);

CREATE TABLE analysis_periods (
    account_id uuid NOT NULL,
    job_id uuid NOT NULL,
    start_ms bigint NOT NULL,
    end_ms bigint NOT NULL,
    task_id uuid NOT NULL,
    PRIMARY KEY (job_id,start_ms),
    FOREIGN KEY (account_id,job_id) REFERENCES analysis_jobs(account_id,id),
    FOREIGN KEY (account_id,task_id) REFERENCES analysis_tasks(account_id,id)
);

-- 同一周期补齐后旧版摘要仍可能被复用，删除源片段时须能沿此关系清掉所有版本。
CREATE TABLE analysis_summary_sources (
    account_id uuid NOT NULL,
    summary_id uuid NOT NULL,
    source_id uuid NOT NULL,
    PRIMARY KEY (summary_id,source_id),
    FOREIGN KEY (account_id,summary_id) REFERENCES analysis_tasks(account_id,id),
    FOREIGN KEY (account_id,source_id) REFERENCES analysis_tasks(account_id,id)
);
CREATE INDEX analysis_summary_by_source ON analysis_summary_sources(source_id);

-- 站内提醒就是已落库的这条命中。开启提醒时同一事务写入通知时间。
CREATE TABLE analysis_hits (
    account_id uuid NOT NULL REFERENCES accounts(id),
    fingerprint text NOT NULL,
    clip_id uuid NOT NULL,
    task_id uuid NOT NULL,
    start_ms bigint NOT NULL,
    word bytea NOT NULL,
    hit_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    notified_at timestamptz,
    PRIMARY KEY (account_id,fingerprint),
    FOREIGN KEY (account_id,task_id) REFERENCES analysis_tasks(account_id,id)
);
CREATE INDEX analysis_hits_by_task ON analysis_hits(task_id);

-- 一个命中可被同一账号多次授权的任务复用，提醒按命中只写一次。
CREATE TABLE analysis_job_hits (
    account_id uuid NOT NULL,
    job_id uuid NOT NULL,
    fingerprint text NOT NULL,
    PRIMARY KEY (job_id,fingerprint),
    FOREIGN KEY (account_id,job_id) REFERENCES analysis_jobs(account_id,id),
    FOREIGN KEY (account_id,fingerprint) REFERENCES analysis_hits(account_id,fingerprint) ON DELETE CASCADE
);
