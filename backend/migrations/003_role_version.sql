-- 每次切换递增。原角色的报告不会变成新角色的当前快照。
ALTER TABLE devices ADD COLUMN role_version bigint NOT NULL DEFAULT 0 CHECK (role_version >= 0);
ALTER TABLE device_status ADD COLUMN role_version bigint NOT NULL DEFAULT 0 CHECK (role_version >= 0);
