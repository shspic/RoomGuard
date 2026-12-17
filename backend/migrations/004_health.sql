-- 仅留时间与状态证据，不留原始声音。
CREATE TABLE health_reports (
    device_id uuid REFERENCES devices(id), sequence bigint NOT NULL, role_version bigint NOT NULL,
    received_at timestamptz NOT NULL, observed_at timestamptz NOT NULL, snapshot jsonb NOT NULL,
    PRIMARY KEY (device_id, sequence)
);
INSERT INTO health_reports SELECT device_id, sequence, role_version, received_at, observed_at, snapshot FROM device_status;

CREATE TABLE health_events (
    id uuid NOT NULL DEFAULT gen_random_uuid(), device_id uuid REFERENCES devices(id),
    serial bigint GENERATED ALWAYS AS IDENTITY, kind text NOT NULL, at timestamptz NOT NULL,
    seen_at timestamptz NOT NULL DEFAULT clock_timestamp(), confidence real, false_alarm boolean DEFAULT false NOT NULL,
    episode bigint, PRIMARY KEY (device_id, id), UNIQUE (device_id, kind, episode)
);
CREATE INDEX event_time ON health_events(device_id, at DESC);
CREATE INDEX event_delivery ON health_events(serial);

CREATE TABLE playback_reports (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY, device_id uuid REFERENCES devices(id),
    controller uuid NOT NULL, stream uuid NOT NULL, state text NOT NULL, at timestamptz NOT NULL,
    received_at timestamptz, processed_at timestamptz, silence boolean NOT NULL,
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX playback_recent ON playback_reports(device_id,controller,id DESC);

CREATE TABLE playback_bindings (
    stream uuid NOT NULL, device_id uuid NOT NULL REFERENCES devices(id),
    viewer bytea NOT NULL REFERENCES auth_sessions(token_hash),
    PRIMARY KEY(stream,viewer)
);
