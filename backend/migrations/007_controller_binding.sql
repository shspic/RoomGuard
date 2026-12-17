-- Web 命令不关联手机。旧手机意图缺少发起端配对版本，不能重新取得执行许可。
ALTER TABLE device_commands
    ADD COLUMN controller_id uuid REFERENCES devices(id),
    ADD COLUMN controller_version bigint,
    ADD CONSTRAINT command_binding_complete CHECK ((controller_id IS NULL) = (controller_version IS NULL));
