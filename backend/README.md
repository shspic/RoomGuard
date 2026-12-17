# RoomGuard 账号、设备与私网收听后端

适用迁移 001–007。由 [FastAPI 同源入口](app/controller.py)提供 [React 主控](../web/src/controller/main.tsx)、账号与设备、[媒体与信令](app/media.py)、[状态](app/health.py)、[控制](app/commands.py)、[单次取件](app/review.py)和[可选分析](app/analysis/__init__.py)。[手机](../README.md)用同一来源。正式入口没有测试账号或取码接口，未配置发送通道时请求验证码返回 503，已有有效账号可用密码登录。测试收信盒只在隔离进程内注入。

## 在 Windows 复核

在项目根使用 PowerShell 7、CPython 3.12、uv 和已运行的 Docker Linux 容器引擎。仓库有依赖锁文件。已准备好虚拟环境时可跳过同步。测试需要本机已有 `postgres:17` 镜像，缺少时先由有权维护环境的人准备，测试不会下载。

```powershell
Set-Location -LiteralPath .\backend
uv sync --locked --python 3.12 --no-managed-python --no-python-downloads --no-build --link-mode copy
.\.venv\Scripts\python.exe -B -X utf8 -m pytest -v -s --tb=short --maxfail=2
```

测试创建名称以 `roomguard-test-` 开头的唯一容器，回环随机端口、临时内存数据目录，无主机目录挂载。忽略宿主的业务连接配置。迁移两次，检查重复执行。测试结束关闭本轮容器与回环 HTTP 服务。遇到强制中断先用 `docker ps --filter name=roomguard-test-` 查本次启动的准确实例，仅对已核实归属本轮的容器 ID 执行 `docker stop`。

## 复核 S008 隔离联调

另需已构建的主控、Chrome、Node.js、可解析的 `playwright-core`、OpenSSL，以及按[手机环境](../mobile/README.md)准备的 Flutter SDK 和项目依赖。先在项目根运行 `& .\web\build-controller.ps1`，回到 backend 后执行下列命令。用 `NODE_PATH` 指向已装 Playwright Core 的 node_modules，设置 `FLUTTER_ROOT` 为 SDK 根，保证 dart、node、openssl 在 PATH。Git 自带的 OpenSSL 如果未找到配置，设置 `OPENSSL_CONF` 为该安装的 mingw64 下 etc/ssl/openssl.cnf。独立终端结束即释放测试变量。

```powershell
$env:ROOMGUARD_FLOW_OUT = 'repeat-' + [guid]::NewGuid().ToString('N')
$env:ROOMGUARD_WIDGET = '1'
$env:ROOMGUARD_WIDGET_ONLY = '0'
.\.venv\Scripts\python.exe -B -X utf8 -m pytest -v -s --tb=short --maxfail=2 tests/test_connected.py
```

[联调夹具](tests/test_connected.py)建立新临时库和只监听回环地址的 HTTPS 服务。浏览器和 Dart 端只为当轮信任临时公钥或证书。测试自动完成，不输出测试密码或验证码。截图放在 DocuN/evidence/S008 对应的新目录。限制外部收件人，测试中不调用真实通道。未设置 `ROOMGUARD_FLOW_OUT` 时常规 pytest 会跳过这项，不能将跳过当通过。Flutter 网络请求走真实接口，Android 通道使用测试替身。

## 复核 S010 至 S013

沿用上面的 Windows 联调环境，先按锁文件同步包含 websockets 的依赖，同步后在项目根运行 `& .\web\build-controller.ps1`。保留项目目录结构，包括 `web/src/controller/capture.js`。回到 backend，从独立 PowerShell 窗口执行以下命令。测试使用回环 HTTPS/WSS、隔离库、临时凭据与合成信号。Chrome 只连接本轮服务。自动采集使用合成 WAV 输入，不操作电脑真实麦克风。

```powershell
.\.venv\Scripts\python.exe -B -X utf8 -m pytest -v -s --tb=short --maxfail=2 tests/test_media.py tests/test_identity.py tests/test_devices.py tests/test_runtime.py tests/device_lab.py::test_lab_login
$env:ROOMGUARD_MEDIA_REGRESSION = '1'
$env:ROOMGUARD_FLOW_OUT = 'repeat-' + [guid]::NewGuid().ToString('N')
$env:ROOMGUARD_WIDGET = '1'
$env:ROOMGUARD_WIDGET_ONLY = '0'
.\.venv\Scripts\python.exe -B -X utf8 -m pytest -v -s --tb=short tests/test_connected.py
$env:ROOMGUARD_MEDIA_OUT = 'repeat-' + [guid]::NewGuid().ToString('N')
$env:ROOMGUARD_MEDIA_TEST = 'full'
.\.venv\Scripts\python.exe -B -X utf8 -m pytest -v -s --tb=short tests/test_stream.py
$env:ROOMGUARD_MEDIA_OUT = 'repeat-' + [guid]::NewGuid().ToString('N')
$env:ROOMGUARD_MEDIA_TEST = 'archive'
.\.venv\Scripts\python.exe -B -X utf8 -m pytest -v -s --tb=short tests/test_stream.py
```

[服务测试](tests/test_media.py)实测四个收听连接和第五端拒绝。[媒体联调](tests/test_stream.py)启动 [Dart 发送程序](../mobile/tool/check_publisher.dart)与 [Chrome 检查](tests/stream.cjs)。full 使用两路合成音源和浏览器模拟麦克风，截图保存在 DocuN/evidence/S013 下当次新目录。archive 加速写入 13 段并复读，模拟配额不足。未指定输出目录会跳过相应的浏览器联调。没有输出设备时仅测试脚本选用 Chrome 静默音频输出。现场听感、真机和网络切换仍需实测。

## 未接实收通道时在私网做手机测试

只对专门的测试设备和合成样本使用这一项。需要现有且已获准的私网 HTTPS 代理，入口证书受浏览器和手机信任，测试期间只转发给 Windows 本机 `127.0.0.1:8766`，限制访问范围并保留 Origin。要求同一入口支持 `/ws/v1/media`、`/ws/v1/rtc`、`/ws/v1/state` 升级、Cookie 和 Authorization 透传。代理也不要记录认证头、正文或媒体。此工具不会配置代理、开放防火墙或安装证书。不使用自动测试的临时证书或任何忽略证书错误的设置。

在 backend 的 PowerShell 交互终端运行。首次提示填 HTTPS 来源，下一步输入独立测试密码，15 至 128 个字符。

```powershell
$env:ROOMGUARD_LAB_ORIGIN = Read-Host '本次私网 HTTPS 来源，不带路径和末尾斜线'
.\.venv\Scripts\python.exe -B -X utf8 -m pytest -s --tb=short tests/device_lab.py::test_private_phone
```

[专用测试入口](tests/device_lab.py)只在当次临时 PostgreSQL 中经注册 API 和内存收信盒创建普通测试账号 `roomguard-lab@example.org`。随后启动的实例不带收信盒。Web 和手机分别用该邮箱和刚设的密码登录。先在手机停止并复核需要的测试片段，再在终端按 Ctrl+C 关闭服务，核实本轮容器停止，撤回测试代理配置。实例结束后测试账号和配对失效，手机文件仍在原加密空间，再次启动实例也无法访问原片段。不要用于实际住户监测或需要长期保留的录音。

单独运行 `tests/device_lab.py::test_lab_login` 可在进程内核对隔离注册、无收信盒服务返回 503、密码登录和普通账号权限。此次只执行了这项自动检查，未实际启动上述交互式私网实例。

## 启动单独的开发实例

另行准备有建表权限的 RoomGuard 专用空 PostgreSQL 数据库。测试容器不作常驻库。通过本机安全配置向当前进程提供以下变量。不要把实际值写入仓库、命令记录或截图。

- `ROOMGUARD_DATABASE_URL` 指向专用 PostgreSQL 的连接串。首版在 PostgreSQL 17.11 验证。
- `ROOMGUARD_AUTH_SECRET` 为独立随机 32 字节的 64 位十六进制表示，用于验证码、邀请码和限流摘要。重启复用同一份，替换会使此前生成的相应摘要失效。
- `ROOMGUARD_WEB_ORIGIN` 为可信页面的 HTTPS 来源，只含协议、主机和可选端口，末尾不带斜杠。Web 客户端须同源。正式使用在授权的 HTTPS 入口转发到回环服务，不直接向网络开放下面的开发端口。

在上面的 backend 目录中，确认目标为获准新建结构的专用库后执行。首行只在初始化或迁移时需要。不要对现有业务库运行。已有开发库升级前先备份并核对可恢复性。[002](migrations/002_devices.sql)增加设备和状态，[003](migrations/003_role_version.sql)为两表加入从 0 起的角色版本。[004](migrations/004_health.sql)增加报告与事件，[005](migrations/005_commands.sql)增加受控命令，[006](migrations/006_analysis.sql)增加凭据引用、授权任务和结果，[007](migrations/007_controller_binding.sql)绑定命令发起手机及角色版本。回退时使用旧版本及匹配的备份，不要改写已执行的迁移记录。

```powershell
.\.venv\Scripts\python.exe -B -m app.database
.\.venv\Scripts\python.exe -B -m app.controller
```

另一终端执行 `Invoke-RestMethod -Uri 'http://127.0.0.1:8765/health/ready'`，应见 `database=ready`。未配置时为 `delivery=unconfigured`。契约由 `/openapi.json` 提供。按 Ctrl+C 停止。若结构或摘要不匹配，先核对数据库目标和迁移文件，使用匹配版本及已验证的备份恢复，禁止修改已执行迁移或清空数据强行启动。

## 开启短信和邮箱验证码

正式服务使用[阿里云号码认证](https://help.aliyun.com/zh/pnvs/user-guide/sms-authentication-service)和 [Gmail SMTP](https://developers.google.com/workspace/gmail/imap/imap-smtp)。可只启用其中一种。请使用运行后端的同一个 Windows 用户，在 `backend` 目录打开交互式 PowerShell。不要把凭据放入脚本、命令参数、聊天、截图或测试环境。

**本机配置窗口**可单独运行，无需先启动数据库。用以下命令打开[配置与实收验证](verify_delivery.py)。

```powershell
.\.venv\Scripts\pythonw.exe -I -B -X utf8 .\verify_delivery.py
```

确认窗口中的 HTTPS 来源。仅做本机验证时可用默认的 `https://localhost`，正式服务要填与 `ROOMGUARD_WEB_ORIGIN` 完全相同的来源。更换来源需重新配置。在短信和邮件选项卡分别加密保存凭据。保存不会发信。填入本人收件地址并确认后，每个通道每次打开窗口最多尝试发送一次，短信可能收费。收到后仅在该窗口输入 RoomGuard 的 6 位测试码，5 分钟内核对，最多尝试 5 次。点击窗口关闭按钮即可退出。

此窗口调用与服务相同的发送程序，使用注册模板。测试码只在该窗口核对，不能用于真实注册或登录。显示「已实际收到并核对成功」才表示该通道完成实收验证。受理待核对时先联系服务方核实，不要重复发送。已在运行的后端需重启才能读取新配置。

**命令行配置**需准备上文的服务环境变量，凭据通过本机隐藏输入。

1. 短信选通已开通短信认证的阿里云账号。使用仅具备 [dypns:SendSmsVerifyCode](https://help.aliyun.com/zh/pnvs/developer-reference/api-dypnsapi-2017-05-25-sendsmsverifycode) 所需权限的 RAM AccessKey，确认赠送签名「恒创联众」、登录与注册模板 `100001`、重置密码模板 `100003` 可用。仅支持中国大陆手机号码。核对资费、额度及发送限制。
2. 邮箱使用实际 Gmail 发件邮箱和对应的 [Google 应用专用密码](https://support.google.com/accounts/answer/185833?hl=zh-Hans)，输入时可保留分组空格。无需提供邮箱登录密码。服务电脑须能直连 `smtp.gmail.com:465` 并通过 TLS 证书检查。
3. 先撤销或轮换曾在外部展示的凭据。下面前两条按需执行，每次只覆盖所选通道，以 `YES` 确认。配置、查询状态和启动服务均不发信。替换后需重启已有服务，不能并行启动第二个实例。

```powershell
.\.venv\Scripts\python.exe -B -m app.configure_delivery phone
.\.venv\Scripts\python.exe -B -m app.configure_delivery email
.\.venv\Scripts\python.exe -B -m app.configure_delivery status
.\.venv\Scripts\python.exe -B -m app.controller
```

- 在同一 Windows 用户的 `%LOCALAPPDATA%\RoomGuard\Delivery` 保存 DPAPI 密文，按 HTTPS 来源与渠道隔离，与个人模型 Key 分开。备份和导出排除此目录。换机或改用新来源需重新配置。停用时在对应配置命令末尾加 `--disable`，确认并重启。这只清空本地该项配置，供应商侧撤销需在各自后台完成。
- `status` 分项列出 `configured`（配置可读取）、`unconfigured`（未设置）、`unavailable`（本机读取失败）。`/health/ready` 的 `delivery` 汇总为 `configured`、`partial`、`unconfigured` 或 `unavailable`。配置可读取不保证供应商已接受凭据或用户已收到。未开通的通道返回 503，已有账号的密码登录仍可用。
- 在获准的私网服务登录页选择手机号或邮箱，注册、验证码登录、忘记密码分别获取 6 位码。此时可能产生费用。发往符合该用途的账号，接口只回请求标识和到期时间。每次有效 5 分钟，填写密码时须保留本次页面。注册完成后可直接用密码登录。注册后立即请求短信登录时，运营商也可能限制同一号码的发送间隔。
- 收不到时核实账号、用途、手机短信拦截及垃圾邮件。429 时等倒计时和来源限流释放。503 时先核对上述状态、服务电脑系统时间、出口、授权、签名模板或应用专用密码。受理待核对时保留页面核对编号，由服务维护者匹配日志中的随机关联号与短信 OutId 或邮件 Message-ID，先核实发送状态，当前未确认的码不能使用。服务不自动重发。
- [发送实现](app/auth/delivery.py)遵循[阿里云 ACS3 请求签名](https://help.aliyun.com/zh/sdk/product-overview/v3-request-structure-and-signature)。对外只使用固定供应商端点。不要开启 SMTP 调试或采集外部请求地址、正文、鉴权头和响应。隔离测试在前述测试环境加 OpenSSL 后执行 `.\.venv\Scripts\python.exe -B -m pytest -q tests/test_delivery.py tests/test_identity.py tests/test_runtime.py`，不会连接真实短信或邮箱。

## 私网收听排障

- 入口为单进程、回环 8765、Windows SelectorEventLoop、websockets-sansio，关闭压缩，WSS 消息上限 4096 字节。票据与四端名额在进程内维护，勿使用多 worker 或轮询到不同实例。代理要求同上。私网转发在 Windows 终止 WSS，直连模式由 WSS 传递信令。单次取件及获准分析可短时处理明文音频，服务端不设原声历史库。
- 收听按钮报手机未开放时，在原手机核对当前账号、角色、麦克风采集及「允许本次传输」。排查时先看最后报告时间。登录、重连、刷新均不能开麦。
- 能登录却连不上 WSS，核实私网证书、代理升级、来源、会话和设备时钟。满额会明确提示，结束一个主控后重新申请。改密、退出全部、解绑或切换角色后须核对原机授权。不要重复用先前票据。
- 收到有效静音帧说明仍有输入。已有接收时间但无播放处理，查 Windows 输出设备、浏览器静音和页面播放权限。接收时间也停止时查手机发送状态和网络。换流后须手动重新连接。参见[帧协议、错误及保存边界](../DocuS/架构明细/音频与状态.md)。

浏览器经可信的私网 HTTPS 入口访问根路径，手机填写同一个来源。反向代理保留 Origin，关闭请求体、凭据及查询串记录。主控仅提供根页、脚本和样式，不能双击 HTML 登录。若只运行 API，可使用 `app.main:create_app`。未获授权不得对外提供测试收信盒、临时证书或测试账号。

## 调用要点

- 账号接口前缀为 `/api/v1/auth`。先以 `channel`、`address` 和 `purpose` 请求 `POST /challenges`。渠道为 `phone` 或 `email`，用途为 `register`、`login` 或 `reset`。国内 11 位手机号规范化为 +86，其他号码使用带区号的国际格式。邮箱按规范化后的 ASCII 地址小写去重。返回 202 仅表示受理。
- 注册提交相同目标及 `challenge_id`、`code`、`password`，邀请码 `invitation` 可空。密码初值 15–128 字符。登录提供 `device_id`（安装实例 UUID）、`client` 及密码或登录码二选一。该安装标识用于登录异常信号和配对关联，本身无法证明持有手机。
- Web 使用 `client=web`、匹配的 Origin 和 Secure、HttpOnly、SameSite=Strict 的主机限定 Cookie。移动端使用 `client=mobile` 取得不透明会话令牌，后续放 Authorization 的 Bearer 凭据。不得混用。查看本端 `GET /me` 及最近 30 条 `GET /security-events`。
- 改密用 `current_password` 和 `new_password` 请求 `POST /password/change`，成功替换当前凭据并撤销旧会话。找回只接受 reset 挑战，成功需重新登录。退出全部需向 `POST /logout-all` 提交 `confirm=true`，含当前端。状态和媒体通道复核会话，旧会话关闭。
- 管理入口 `/api/v1/admin` 只能管理普通账号启停及一次性邀请码。列表按 `after` 游标和 `limit` 分页。没有默认管理员或提权 API。正式引导管理员须在部署时由有权人员另行安排，本轮只在临时库设置测试角色。
- 验证码有效期初值 5 分钟，连续 5 次错误失效。正式通道同一目标及用途间隔 60 秒。每个目标 10 分钟最多 6 次，另有来源限流。会话和邀请码初值各 7 天。安全策略均为本次开发取值，实际启用前复核。接口错误包含 `code`、`message`、`request_id`，不回显原始输入。

## 设备 API 使用顺序

以下路径相对 `/api/v1/devices`。登录请求中的 `device_id` 是安装标识。配对成功响应中的 `device_id` 是服务端为本次配对生成的标识，后续路径用后者。普通用户和管理员都只能访问自己账号的有效关系。

1. 手机从移动会话请求 `POST /pairings`，提交 `name`、`platform`（android 或 ios）、`role`（monitor 或 controller）。返回待核对信息、`pairing_id`、一次性 `proof` 和过期时间。5 分钟内有效。原会话重新申请会替换旧证明，不覆盖已有配对。
2. 持机人确认后，原手机会话请求 `POST /pairings/{pairing_id}/confirm`，提交 `confirm=true` 和 `proof`。返回 `device_id`、`paired_at` 及仅交付一次的 `device_key`。手机应安全保存设备凭据，不能把它放进 URL、日志、主控界面或备份。遗失凭据须由账号持有人明确解绑后重新配对。配对不启动麦克风。
3. 同账号主控调用 `GET /api/v1/devices`，用 `after` 和 `limit` 翻页。再调用 `GET /{device_id}/status`。首次配对尚无报告时为 `unknown`。最近一份报告在 `last_snapshot`，当前判断在 `current`。失联后两者分开展示。
4. 原手机登录后以 `device_key` 请求 `POST /{device_id}/verify` 取得当前角色、`role_version` 和 `last_sequence`。有任务时先在本机确认停止并等待封存，切换时向 `POST /{device_id}/role` 提交设备凭据、目标 `role`、原 `role_version` 和 `confirm=true`。成功后版本递增，旧快照不再作为当前角色的报告。旧版本或重复切换返回 409。
5. 监测手机向 `POST /{device_id}/reports` 提交设备凭据、当前角色版本、递增的 `sequence`、带时区的 `observed_at` 及 `snapshot`。见 [API 模型](app/devices/schemas.py)。序号跨重连及角色切换递增，旧序号返回 409，不刷新在线时间。状态上报不带音频。
6. 同账号确认后调用 `POST /{device_id}/unbind`，含 `confirm=true`。原机提供设备凭据，远程解绑须另交 `current_password`。成功返回 204。旧关系不可查询或上报，重配获得新标识和新凭据。解绑不删除本机录音，不发送开关麦命令。旧配对文件在本版失去回放入口，操作前先核对需保留的资料。

## G05 至 G09

[部署及操作](../DocuS/发布准备与操作手册.MD)说明可选 speech 依赖、DPAPI 存放处和恢复边界。[状态及回执](../DocuS/架构明细/音频与状态.md)列出路径、投递、过期与时序。[分析契约](../DocuS/架构明细/分析与授权.md)列出模型验证和按用途授权。临时库复核仍使用上述回环环境。每条命令以实际通过、失败或跳过为准。

```powershell
.\.venv\Scripts\python.exe -B -X utf8 -m pytest -v -s --tb=short tests/test_operations.py tests/test_analysis.py
$env:ROOMGUARD_CANDIDATE_OUT = 'repeat-' + [guid]::NewGuid().ToString('N')
.\.venv\Scripts\python.exe -B -X utf8 -m pytest -v -s --tb=short tests/test_candidate.py
```

配好本机模型后，另设 `ROOMGUARD_ANALYSIS_BROWSER` 为新的输出目录名，运行 `tests/test_analysis_speech.py` 及 `tests/test_analysis_browser.py`。两者使用 Windows 合成测试音，云端接收由测试替代。

## 边界

[身份契约](../DocuS/架构明细/身份与配对.md)列出当前及后续职责。测试不证明真实送达、生产配置、终端权限或跨网媒体行为。不要把当前版本暴露到公网或用于真实住户监测。
