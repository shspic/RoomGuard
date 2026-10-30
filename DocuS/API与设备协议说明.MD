# API 与设备协议说明

版本 0.2.0，2026-10-30，保留 0.1.0 HTTP 业务基线及 `contracts/openapi.json`，新增 SRC-012 的首期私网 WSS 音频契约。WebSocket 不在 OpenAPI 中表达，实际实现为 `services/api/roomguard/audio.py`。下面旧通道继续兼容，新增边界见末尾。

## 身份与配对

账户由项目 CLI 交互创建，密码使用 Argon2id。浏览器登录设置 HttpOnly、SameSite Strict 会话 cookie，生产模式附加 Secure。浏览器修改请求必须携带受信任 Origin 与 `X-CSRF-Token`，设备凭据不能充当用户会话。

手机登录使用 `client=mobile`，返回不透明 Bearer 用户令牌。用户登录和设备凭据用途分离，数据库只保存令牌摘要。Android 首期设备凭据已用 Keystore 密钥加密保存在本机，用户会话仍在内存；不得把令牌写入明文配置或日志。其他平台的设备凭据接入不由此视为完成。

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

设备必须再核对本地许可、目标会话和期限，持久化 command_id 执行结果以防重连重复执行。Android 首期音频通道具备查询与当前会话停止处理；不据此宣布全部旧恢复命令、持久幂等及其他平台执行器已完成。服务端保存命令不能证明设备执行。

设备依次回传 `type=ack`、command_id 与 RECEIVED、EXECUTING、SUCCEEDED 或 FAILED。失败可含 failure_reason。停止成功需同一会话的实际 STOPPED 报告。终态不倒退；超时保留晚到结果但不会改写为按时成功。跨账户、会话冲突、未知动作、重复破坏性命令均拒绝。

停止与解绑先用账户密码在 `/v1/auth/confirmations` 换取 120 秒的一次性确认。确认绑定用户会话、设备、动作，同时需要明确二次确认。身份确认本身不证明手机已经停止。

## 主控与事件

`/v1/controller-channel` 接受移动用户 Bearer 会话；浏览器使用会话 cookie、受信任 Origin，首帧包含 csrf_token。通道每 2 秒发送设备快照，撤销会话或解绑后不保留访问。Web 业务界面目前采用 HTTP 轮询，不依赖此通道才能显示状态。

设备事件只含 event_id、capture_session_id、时间、疑似类型、置信度和模型版本，服务端按设备与 event_id 幂等入库。拒绝额外音频字段。用户可查询最近事件并设置误报。服务端失联事件当前是应用内历史记录，未接入实际 FCM/APNs 或微信发送。

服务端重启后旧状态标 UNKNOWN；报告超时标 UNREACHABLE，并保留最后报告及确认时间。Desired 与 Actual 独立，发出停止意图不覆盖 Actual。数据库模型及完整字段见 `services/api/roomguard/models.py`。

## 范围与兼容

长期媒体租约、WebRTC 和通知送达仍未实现；首期 WSS、Android 原生采集和本地加密容器已形成可构建内部候选，不等于真机通过。HTTP 协议版本 0.1.0 是内部开发基线；跨模块影响由主控顺序整合。契约导出用 `.venv\Scripts\python.exe tools/export_contract.py`，仅使用内存数据库，不运行业务服务。

## 首期 WSS 音频协议

源连接为 `/v1/audio/source`，握手使用设备 Bearer，不能用用户令牌替代。首次 JSON 包为 type=source、format=pcm_s16le_16000_mono 与合法 DeviceReport；要求 CAPTURING、GRANTED、当前 UUID 会话和近期真实帧字段。源端须已经由本人主动开始，握手不会启动麦克风。通道复用 report 与 ack 业务消息，必须维护报告递增序号，服务器接受开始报告不等于已收到声音。

收听连接为 `/v1/audio/listen/{device_id}`，手机使用用户 Bearer；浏览器使用安全 cookie、受信任 Origin 及首次 JSON 的 csrf_token。同账户已配对和当前有音频才可进入。每包发送前复核会话和归属；退出、解绑、源停止、会话不符均结束对应访问。首期同源最多四端，不提供跨账户共享。结束本端只移除自己的接收队列。

每个二进制包固定 656 字节。前四字节 ASCII RG01，接着 uint32 大端递增序号、uint64 大端 Unix 毫秒，之后 640 字节小端有符号 PCM16，即 16kHz 单声道的 320 帧和 20ms。首包后返回 audio_started；客户端播放还须有实际渲染回执，不把握手、接收或排队当成正在播放。源序号必须严格增加，客户端要求连续；断流、过时或缺口不补造历史录音。

每收听端队列五十包，满则 SLOW_LISTENER，仅结束该端。源五秒没有音频会结束对应流。服务器仅保留有界 RAM，不写录音文件，单 worker，不能直接增加多 worker 期待 Hub 自动共享。服务器能验证身份、协议和包，不能证明字节确由硬件麦克风产生。

ROOMGUARD_PERSONAL_HTTPS=1 要求可信 HTTPS 来源及 Secure cookie，音频通道只接受 WSS。个人运行器仅在回环监听并只信任回环代理头，由同机 Tailscale Serve 提供私网 HTTPS。长期 WebRTC、跨机共享 Hub、生产媒体租约及完整录音清理契约不在本次实现中。
