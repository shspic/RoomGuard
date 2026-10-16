# API 与设备协议说明

版本 0.1.0，2026-10-14，对应当前 `services/api` 实现与 `contracts/openapi.json`，归 STEP-009。HTTP 请求类型和校验以生成契约为准，本文补足 WebSocket、凭据、时间和未实现边界。

## 身份与配对

账户由项目 CLI 交互创建，密码使用 Argon2id。浏览器登录设置 HttpOnly、SameSite Strict 会话 cookie，生产模式附加 Secure。浏览器修改请求必须携带受信任 Origin 与 `X-CSRF-Token`，设备凭据不能充当用户会话。

手机登录使用 `client=mobile`，返回不透明 Bearer 用户令牌。用户登录和设备凭据用途分离，数据库只保存令牌摘要。手机凭据持久化和系统安全存储接入尚未完成，不得写入明文配置。

`POST /v1/pairings` 返回有效 300 秒的一次性材料。目标端以用户会话调用 `POST /v1/devices/pair`，必须传 `locally_confirmed=true`，材料只能被同一账户单次消费。返回的设备令牌只用于自身报告、命令回执与事件上传。配对不等于本地启麦授权。

## 设备通道

连接 `/v1/device-channel`，握手 Authorization 为 `Bearer <设备令牌>`，禁止把令牌放 URL。接受后 5 秒内发送首个 hello，JSON 正文最大 32768 字节。

```json
{
  "type": "hello",
  "report": {
    "boot_id": "00000000-0000-4000-8000-000000000001",
    "capture_session_id": null,
    "report_seq": 0,
    "capture": "STOPPED",
    "storage": "READY",
    "media": "IDLE",
    "microphone": "UNKNOWN",
    "network": "ONLINE",
    "frame_age_ms": null,
    "write_age_ms": null,
    "observed_at": 1791979200.0
  }
}
```

示例是协议样本，不是真实采集报告。`boot_id` 表示本次设备进程；报告序号在该进程中严格递增。退役进程不能重新覆盖当前进程，新通道替换旧通道时服务端使用通道代次拒绝旧写入。采集会话重新开始必须使用新 UUID。

服务端返回 ready、15 秒心跳建议和 45 秒失联阈值。后续发送 `type=report` 与完整 report，接受后收到 `report_accepted`。帧和写入年龄来自端内单调时钟，服务端接收时间决定新鲜度。CAPTURING 要求当前会话与 GRANTED 权限；缺少真实帧年龄时不能确认采集健康。

## 命令与回执

服务端推送 `type=command`，含 command_id、action、capture_session_id、created_at、expires_at 和状态。当前动作只有 QUERY_STATUS、QUERY_ARCHIVE、RECOVER_CAPTURE、STOP_MONITORING，不存在首次 START_CAPTURE，也不接收任意路径或音频附件。

设备必须再核对本地许可、目标会话和期限，持久化 command_id 执行结果以防重连重复执行。当前原生执行器尚未实现，服务端保存命令不能证明设备执行。

设备依次回传 `type=ack`、command_id 与 RECEIVED、EXECUTING、SUCCEEDED 或 FAILED。失败可含 failure_reason。停止成功需同一会话的实际 STOPPED 报告。终态不倒退；超时保留晚到结果但不会改写为按时成功。跨账户、会话冲突、未知动作、重复破坏性命令均拒绝。

停止与解绑先用账户密码在 `/v1/auth/confirmations` 换取 120 秒的一次性确认。确认绑定用户会话、设备、动作，同时需要明确二次确认。身份确认本身不证明手机已经停止。

## 主控与事件

`/v1/controller-channel` 接受移动用户 Bearer 会话；浏览器使用会话 cookie、受信任 Origin，首帧包含 csrf_token。通道每 2 秒发送设备快照，撤销会话或解绑后不保留访问。Web 业务界面目前采用 HTTP 轮询，不依赖此通道才能显示状态。

设备事件只含 event_id、capture_session_id、时间、疑似类型、置信度和模型版本，服务端按设备与 event_id 幂等入库。拒绝额外音频字段。用户可查询最近事件并设置误报。服务端失联事件当前是应用内历史记录，未接入实际 FCM/APNs 或微信发送。

服务端重启后旧状态标 UNKNOWN；报告超时标 UNREACHABLE，并保留最后报告及确认时间。Desired 与 Actual 独立，发出停止意图不覆盖 Actual。数据库模型及完整字段见 `services/api/roomguard/models.py`。

## 范围与兼容

当前尚无媒体租约、WebRTC、原生采集、归档容器或通知送达契约的实现。协议版本 0.1.0 是内部开发基线；跨模块影响仍由主控顺序整合。契约导出用 `.venv\Scripts\python.exe tools/export_contract.py`，仅使用内存数据库，不运行业务服务。
