# Android 与 Windows 首期运行说明

2026-10-30，依据 SRC-010 至 SRC-012。当前开发 Android 采集端/收听端及 Windows 浏览器主控，iOS 保留原工程与既有未签名 IPA，本批不修改或验证。总进度、构建轮次与实际验收只在 [执行动态文档](执行动态文档.MD) 维护。

## 已确认的使用方式

- 同一账户可配对多个 Android 采集端，收听端在界面选择当前一个音源。
- 同一音源首期最多四个收听会话，每端独立结束；结束收听不停止源端本地录音。
- 采集端只提供本机确认、状态、开始和停止，没有选择其他音源的收听控件。
- 仅录音使用自己的麦克风，不接收远端音频，断网仍可录制。
- 在线保存录音到本地为显式开关，只保存当前收到的音源。切换前先结束当前连接并封存部分文件。

所有采集均须端上主动授权与开始，保留系统麦克风指示、Android 运行通知及明确停止入口。后台服务用于在系统许可下继续工作，不实现隐蔽采集、系统图标伪装、口令唤出隐藏程序或绕过权限。普通设置口令保护可后续实现，不能取消设备所有者的停止能力。

## 不买服务器和域名的联网路线

用户已经确认采用免费 [Tailscale Personal](https://tailscale.com/pricing)，将手机与现有 Windows 电脑加入同一个私网，由电脑提供 RoomGuard 服务。所有参与的 Android 和电脑均需本人安装、登录和加入该私网；电脑必须持续开机联网。当前未替本人创建账号或启用付费，未实测跨互联网。

本人从 [Windows 下载页](https://tailscale.com/download/windows) 和 [Android 下载页](https://tailscale.com/download/android) 安装官方客户端。Android 无 Play 商店时，可在 [官方软件包页](https://pkgs.tailscale.com/stable/) 查找官方 Android 安装包。使用个人 GitHub 等个人账号登录并确认账户为 Personal，不开通付费或商业试用。账户密码和验证码只在本人设备输入。

电脑登录成功后，在 PowerShell 执行以下命令，仅为私网启用 HTTPS 入口。

```powershell
& 'C:\Program Files\Tailscale\tailscale.exe' serve --bg http://127.0.0.1:8000
```

按本人账户提示启用 MagicDNS/HTTPS。保存实际返回的 `https://电脑名.私网名.ts.net` 地址。这里使用 Serve，不启用对公网开放的 Funnel。[Serve 官方说明](https://tailscale.com/docs/features/tailscale-serve)明确该入口属于 tailnet。启用 HTTPS 会将机器域名记入公开证书透明记录，设备名请用不含个人信息的名称；应用和音频的访问仍由私网与 RoomGuard 认证限制。[HTTPS 官方说明](https://tailscale.com/docs/how-to/set-up-https-certificates)

首期音频按用户确认采用 WSS，服务器在内存转发，只有有限排队，没有服务器录音文件。HTTPS 在电脑上的 Tailscale Serve 终止，因此该电脑的 RoomGuard 进程可以处理音频明文；这条线路不冒称应用层端到端加密。长期 WebRTC 路线保留。

## 启动电脑服务

在项目根目录 `D:\shspic\Project_NO4_RoomGuard` 使用现有隔离 Python 环境；已有账户直接复用。首次没有环境或账户时按根 README 创建环境、安装锁定依赖，并由本人交互设置账户密码。

```powershell
$env:PYTHONPATH = "$PWD\services\api"
.venv\Scripts\python.exe -m roomguard.cli init-db
.venv\Scripts\python.exe -m roomguard.cli create-user --username roomguard
```

账户密码至少 12 位，不写在命令行。已存在同名账户时不要重复创建或覆盖。随后构建 Web 并启动私网服务，地址替换为本人获得的真实值。

```powershell
cd apps\web
npm ci --ignore-scripts
npm run build
cd ..\..
& tools\start_roomguard.ps1 -PrivateUrl 'https://电脑名.私网名.ts.net'
```

脚本只监听 `127.0.0.1:8000`，由 Serve 提供 HTTPS。它启用 Secure cookie 和 HTTPS 来源检查，采用单个服务进程与本机 SQLite，不把它冒称 PostgreSQL 生产部署。保留这个 PowerShell 窗口，按 Ctrl+C 停止；电脑休眠、关机或服务退出会使远程连接中断。网络中断不会通过业务逻辑主动停止 Android 健康的本机录音。

只想先在本电脑测试时，可不传 PrivateUrl，再访问 `http://127.0.0.1:8000`；该地址无法供另一网络的手机访问。浏览器存储按网址区分，正式测试请始终使用同一个私网 HTTPS 地址。

## 构建和安装 Android

沿用 `apps/mobile` Flutter 工程，专用入口为 `lib/android_main.dart`，旧主控和 iOS `monitor_main.dart` 保留。最低 Android API 26，当前构建目标 arm64，红米 K60 的安装、系统版本适配与长期采集仍须本人实测。

工具隔离在 `.cache/sdk`。JDK/Android SDK 使用本人已接受的许可；其他电脑准备工具时仍须其使用者明确接受，不通过脚本静默替他人签署。

```powershell
python tools\bootstrap_android.py --accept-sdk-licenses
& tools\build_android.ps1
```

构建脚本调用锁定 Flutter 3.47.7；Gradle 9.3.1 采用官方发行摘要，OkHttp 固定 4.12.0。下载代理仅在项目缓存配置，不记录代理密码，不降低 TLS。遇到 Java 无法下载官方 Flutter 引擎时，`bootstrap_flutter_maven.py` 从同一官方 HTTPS 源获取，并校对 GCS 传输 MD5、长度、ZIP 内容和本地 SHA256；官方未提供该工件的独立 SHA256，不能将本地摘要伪称官方摘要。

本机最终交接包为 `D:\shspic\Project_NO4_RoomGuard\artifacts\android\R002\RoomGuard-android-arm64-debug.apk`，77,742,773 字节，SHA256 为 `a71267704920186935b119e19d100d90ed3eecc734c8572a94aeb8fdbc34d23e`。对应原始构建 R005，APK v2 调试签名、包名、最低 API 26、arm64 内容及原生依赖许可已实际核对；同目录 JSON 保存摘要。R001 保留，不覆盖历史。

将这个 APK 复制到本人 Android 手机，按系统提示允许所用文件管理器安装本地 APK，再安装和启动。最低 Android 8.0，当前仅 arm64；不承诺所有版本兼容。此为本地调试签名测试版，尚未在手机安装或商店发布，也未上传私钥和 APK 到仓库。其他电脑新生成的调试签名不同，升级覆盖可能被 Android 拒绝；需要保留的录音先本人导出，不能承诺卸载后仍能恢复密钥和文件。构建原始输出仍在 `apps/mobile/build/app/outputs/flutter-apk/app-debug.apk`。

## 手机操作

仅录音不需要登录网络账户。选择仅录音，点击申请麦克风与通知权限，再点击本人主动开始录音。没有主动点击不会申请或启动麦克风；停止入口始终存在。

采集端先选择采集角色，填写私网 HTTPS 地址并登录同一账户，填写设备名称，勾选本人确认，再点击将本机配对为采集端。配对只保存加密设备凭据，不自动录音。随后主动授权、开始，观察系统指示、运行通知、实际时长及网络状态。锁屏、来电、权限撤回、系统强停和重启均须实测；不承诺系统强停或重启后自动启麦。

收听端选择收听角色，登录后选择已配对音源，可选在线保存录音到本地，再点击连接并收听。收听不需要本机麦克风权限；需要运行通知。结束本端只关闭本端播放和存档。切换音源前先停止，文件不会跨源混合。

Windows 登录相同私网地址后使用收听与本机录音区。收听不申请本机麦克风；仅录音才请求自己的麦克风。浏览器页面关闭或电脑休眠会中断本端工作，首期没有后台桌面录音守护进程。

## 文件、安全和时间缺口

首期统一 16 kHz、单声道、16-bit PCM，按实际帧数封存 300 秒，每十二个完整片段组成会话小时组。使用 Gzip 无损压缩及 AES-GCM 加密，容量随音频而变；不是原 iOS AAC/M4A 容器。WSS 网络原始 PCM 约 32 KB/s 每条流，不承诺当前跨网络延迟或流量免费。后续 WebRTC/Opus 优化仍需验证。

Android 文件放 App 私有 noBackup 目录，AES 密钥和独立索引 HMAC 密钥由 Android Keystore 持有，SQLite 保存索引与失败状态；未封存或验证失败的文件不直接播放。本地库按当前 App/设备保存，未实现多个登录账号之间的原生本机库隔离，首期请使用本人同一账户设备，不将其描述为多用户安全保险箱。

Web 使用当前浏览器 IndexedDB v4，RGWEB2 加密格式按账户库与未登录本机库区分，持久化不可导出的 CryptoKey、密文和经过认证的元数据，倒序有界展示最近 200 片。首次短块及后续约一秒音频进入增量加密日志，Web Locks 避免恢复其他活跃标签页；异常关闭后可检查并恢复已经持久化的块，标为部分录音和连续性未知。最后尚未持久化的尾帧仍可能丢失，页面关闭与重开检查不等于真实断电零损失。该隔离依赖可信浏览器 profile 和同源程序，不防御已掌控调试控制台或整个 profile 的使用者。旧实验格式音频的自动迁移尚未验证。

清除浏览器站点数据或卸载 App 会影响密钥和文件，需保留的录音请本人主动导出 WAV。WAV 导出是明文，目标由本人选择。首期没有自动空间回收、完整历史分页或长期保留管理，存储满和配额错误需要真实设备验收，不假称完整存储策略已交付。

网络丢帧、断流和停止不补静音、不补历史。在线接收保存包含网络缺口，不能替代采集端本地原始记录。服务内存队列与浏览器播放队列有上限，超限会中断并说明原因，不无限堆积或把延迟录音当实时。

## 外部设备和开源参考

Windows 可在仅录音模式枚举系统音频输入，包括系统已经识别的 USB 声卡/麦克风等；Android 可复用系统实际支持的音频路由。蓝牙耳机麦克风、USB OTG 转接和设备供电均需实测，不能只凭连接成功声称可录音。普通 BLE 传感器通常不是系统标准音频输入。

独立树莓派、小主机或网络音源可通过后续认证适配器加入。RTSP/RTMP 等可评估 [MediaMTX](https://github.com/bluenviron/mediamtx) 的协议网关，仓库标示 MIT；当前未安装或集成，需明确设备型号、开放协议、配对和访问授权后实施。

合规本地录音可参考 [Dimowner AudioRecorder](https://github.com/Dimowner/AudioRecorder) 的录音与私有目录管理，仓库标示 Apache-2.0；[Fossify Voice Recorder](https://github.com/FossifyOrg/Voice-Recorder) 标示 GPL-3.0。本轮只阅读和比较，没有复制其实现或把它们当隐蔽录音依据。当前 Android 原生录音和 WSS 代码为本项目实现，不依赖外部参考目录运行。

## 本人验收顺序

先验证 Android 安装和正常启动，再主动授权，录制 20 秒、停止、播放与导出。通过后验证五分钟、一小时十二片、断网、锁屏、来电、权限撤回、强停和重启。第一次可以先做无需登录的仅录音，再由本人安装登录 Tailscale，启动电脑服务、创建本机应用账户并配对采集端。系统权限、Tailscale 登录和实际声音只能在本人设备确认；当前未替本人完成。

外网用一台手机移动数据、另一台不同 Wi-Fi，确认 Tailscale 与实际 HTTPS 地址能连接；随后分别测试双源切换、同源双端收听、结束一端不影响另一端与源端存档、远端保存只含目标声音、本机仅录音离线持续，以及网络断开时的错误和缺口。记录设备/系统、时间、产物摘要、文件数量、真实时长、日志和失败原因。没有结果的项目保持待验证。

自动浏览器检查使用隔离测试账户、合成音源和 Chromium 测试音频输入/输出；加速帧边界检查不等于真实录制一小时。真机、实际扬声器、Tailscale 登录和跨互联网未实测时不能裁定整体可用。

本人实际结果按 [Android 与 Windows 真机验收记录](Android与Windows真机验收记录.MD) 填写，当前全部待验证；先完成安装与二十秒录音即可进入第一轮问题定位，不要求一次完成全部长稳项目。
