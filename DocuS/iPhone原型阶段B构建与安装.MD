# iPhone 原型阶段 B 构建与安装

2026-10-18 更新，依据 SRC-007、SRC-008 及本人手动首轮构建。目标为用户的 iPhone 14 Pro Max / iOS 18.1，Windows 开发、普通 Apple ID、每周可接触电脑续签。长期完整 V2.0 与既有业务源码保留。本说明给出当前工程用法；总进度及实际检查轮次只在 [执行动态文档](执行动态文档.MD) 维护。

## 当前能够证明什么

已在 Windows 生成现有 Flutter 工程的 iOS 平台并恢复依赖，新增原生录音与独立本地界面源码、云构建与打包检查。[首次云构建 R001](https://github.com/shspic/RoomGuard/actions/runs/39087894981)于 2026-10-18 09:52:11 UTC+08:00 成功。真实 Xcode Release 编译、六项 Python 检查、五项纯 Swift 策略、六项 Flutter 测试及 Dart 分析通过，IPA 已下载并校验。签名、安装、麦克风及全部十二项真机功能仍待验证，XCTest 尚未运行。

GitHub 目标为 [shspic/RoomGuard](https://github.com/shspic/RoomGuard)。用户重新配置连接后，读写已实际核实，先前 404 仍作为原始失败保留，没有重复创建仓库。首轮云作业由本人手动点击，Agent 只读取状态、日志和下载产物，没有 dispatch 或重跑。当前连接没有 Billing/预算读取接口，不能由构建成功推断实际计费为零。

## 仓库访问与构建前计费核查

1. 仓库读写已解除，本轮不用再次重新配置。首次写入前仓库为空，后续提交保留已有远程对象，使用分支头校验而不是强制覆盖。
2. 用户亲自在 [Billing and licensing](https://github.com/settings/billing) 确认 Free、Actions 0/2000 分钟、存储 0/0.5GB、计费 0 美元。该事实来源为用户界面核查，没有伪称 Agent 读取了账单 API。
3. 用户确认 Actions 预算 0.00 美元、页面显示 Usage blocked，且要求保留原设置，不提高、删除或启用付费。该阻塞字样不能证明免费 macOS 可以启动，也不能只凭它断定免费额度必然不可用。官方预算文档将预算和包含额度区分，但没有解释此账户的全部运行资格；当前工具缺少相应账户/设置读取接口。
4. 2026-10-18 本人手动首轮已成功获得标准 macOS runner，说明该次作业没有被预算拦截。Agent 未改任何预算或付款设置，没有新增重跑。实际费用仍须本人在 Billing 确认；后续若提示阻止作业，记录原文后停止，不调整预算或换付费运行器。
5. 免费替代优先考察 Codemagic 个人免费 macOS M2 配额，或已有可借用 Mac。前者须先由本人确认当前账户免费资格、硬限额与不启用付费，单独授权连接新平台后只构建 unsigned；后者无需购机，但需真实可用资源。两者都不在当前自动开通。

依据为 [GitHub Actions 计费](https://docs.github.com/en/billing/concepts/product-billing/github-actions)、[预算与包含额度告警区别](https://docs.github.com/en/billing/concepts/budgets-and-alerts)、[预算设置](https://docs.github.com/en/billing/how-tos/set-up-budgets)、[修改已安装应用](https://docs.github.com/en/apps/using-github-apps/reviewing-and-modifying-installed-github-apps) 和 [Codemagic 当前定价](https://docs.codemagic.io/billing/pricing/)。Private 不是免费保证；标准 macOS 也消耗包含额度。工作流 checkbox、超时和短保留期不能替代账单硬控制，本轮不会把零美元改成正预算来解除提示。

## 工程与构建版本

- 工程仍为 `apps/mobile`，没有重复创建另一个 Flutter 项目。
- 专用入口为 `apps/mobile/lib/monitor_main.dart`。既有 `lib/main.dart` 是历史业务主控，只有一处新 SDK 提示的等价语法修正。
- Flutter 3.47.7 / Dart 3.13.5，commit `abaf9c523780a608bd46686fd5e53740a07077f8`。云端从 Flutter 官方仓库的版本标签读取，并核对完整 commit；不随 latest 更新。
- 使用 GitHub 标准 `macos-15` arm64，Xcode 16.4 路径固定。最低 iOS 15.0，目标 18.1；SDK 版本较高不代表最低系统必须升级。若 runner 移除指定 Xcode，构建明确失败后重评，不静默换版本。
- GitHub 官方 Actions 使用完整 commit 固定，checkout 凭据不保留，权限限 contents read。工作流只手动触发，没有 push、PR、定时或重试触发，没有 larger/self-hosted/付费运行器配置。
- 单次 25 分钟上限，同一工作流新作业取消旧作业，不启用依赖缓存；产物保留 1 天。超时仍会消耗已发生用量。

运行器工具依据为 [macOS 15 arm64 镜像说明](https://github.com/actions/runner-images/blob/main/images/macos/macos-15-arm64-Readme.md)，标准与较大运行器区别见 [GitHub 托管运行器](https://docs.github.com/en/actions/reference/runners/github-hosted-runners)。R001 实际日志已记录 macOS 15.7.9、Xcode 16.4、iPhoneOS SDK 18.5 与固定 Flutter 3.47.7，源码为 `765d43ab5a40693c25343465ea384b2a9a8a7bcd`。

## 运行一次云编译

仓库权限与计费事实解除后，推送经检查的产品源码、锁文件、iOS 工程及 `tools/ci`、`.github/workflows/ios-prototype.yml`。保留远程已有文件，不用强制覆盖。项目 `.gitignore` 排除 SDK、证据、数据库、录音、签名文件和构建产物；上传前仍核对实际文件清单。

2026-10-18 最初截图显示工作流、Run workflow 和零次运行，没有可见报错；当时只能证明页面可用。确认框已改为“仅尝试免费构建、保留零美元预算；如被阻止则停止，不启用付费”，不要求用户预先证明尚未执行的构建能成功。随后本人主动运行的 R001 已成功，当前安装请直接使用已保存产物，不重复点击 Run workflow。

本人决定试运行时，先保持已确认的零美元预算及阻止付费设置，确认账户包含额度仍可用；刷新页面，选择 main，勾选仅免费尝试，再点击菜单内 Run workflow 一次。当前工具没有手动 dispatch 调用，该点击由本人完成，不将截图当作 Agent 自动执行授权。将运行页 URL 回传即可读取日志，无需凭据；如出现账单/额度/预算拦截，保留错误并停止，不改预算或反复重跑。

作业按顺序执行：记录系统/Xcode/SDK、下载并核对 Flutter commit、打包拒绝用例、编译并运行纯 Swift 分段策略检查、检查 plist、严格恢复 Dart 锁文件、静态分析、界面契约测试、Release iphoneos 构建、平台检查与 IPA 包装。录音不在云端运行，Swift 策略检查也不证明 AVFoundation 运行行为。

云编译使用 `flutter build ios --release --no-codesign --target lib/monitor_main.dart`。随后检查真实 App 的 plist、最低系统和 Mach-O `IOS` 平台，拒绝 arm64 模拟器，再用 macOS ditto 形成 `Payload/Runner.app` 的 IPA。不能将仅有 arm64 或 build 成功当作真机安装证明。

成功时下载 artifact `roomguard-ios-unsigned-运行编号`，其中包含：

- `build.log`，实际完整构建/测试输出与退出码；失败也尽量保存已有日志。
- `flutter-version.json`，作业中的实际工具信息。
- `RoomGuard-unsigned.ipa`，未签名真机 Release 候选。
- `RoomGuard-unsigned.json`，实际字节数、SHA256、源码/Flutter commit、平台及未安装未录音标记。

Windows 下载解压后可以用 `Get-FileHash .\RoomGuard-unsigned.ipa -Algorithm SHA256` 与 JSON 比对。失败时没有 IPA 属正常失败结果；应先修复最早错误，不从日志文件存在推断编译通过。

## R001 已保存的真实产物

本机目录为 `D:\shspic\Project_NO4_RoomGuard\artifacts\ios\R001`，其中四个文件已完整下载。无需再次下载或重新构建。目录已被 Git 排除，不包含签名或 Apple 账号。

- IPA 为 `RoomGuard-unsigned.ipa`，6380473 字节，SHA256 为 `04e1d2c673155db1d6708e61974e476f8c1f965e00c42f57dc5b1b363de0ef78`。
- 摘要为 `RoomGuard-unsigned.json`，bundle ID 为 `com.roomguard.roomguard`，平台 IOS，最低系统 15.0。它仍明确记录未签名、未安装验证、未录音验证。
- `build.log` 保存实际构建输出，`flutter-version.json` 保存作业工具版本。完整 job 原始日志另存 `DocuN/evidence/STEP-021/cloud-ios-R001-job.log`。
- GitHub artifact 12121592410 保留到 2026-10-19 09:52:04 UTC+08:00；本机副本不受该网页保留期影响。下载摘要、IPA 内部 plist 核对及最终状态证据保存在 `DocuN/evidence/STEP-021`。

## Windows 本人签名与 iPhone 安装

1. 从 [Sideloadly 官方网站](https://sideloadly.io/) 获取 Windows 版本，按其 Windows 说明准备网页版 iTunes 和 iCloud 依赖。官网说明要求非 Microsoft Store 版本；实际安装或版本冲突由本人确认后处理。本项目没有安装或验证 Sideloadly/驱动，常见路径未找到相应程序，Store 清单读取被拒绝，不能判定整机安装状态。
2. USB 连接并解锁本人 iPhone，按设备提示信任此电脑。在 Sideloadly 选择本人设备，把 `D:\shspic\Project_NO4_RoomGuard\artifacts\ios\R001\RoomGuard-unsigned.ipa` 拖入 IPA 区域，使用普通签名安装选项。
3. 本人在本机工具输入普通 Apple ID，点击 Start，处理所需登录验证。密码、验证码、会话、证书不进入仓库、GitHub Secrets 或本会话。此步骤结果仍需实际安装日志证明。
4. 按 iOS 实际提示信任本人开发者，并在设置的隐私与安全性中开启开发者模式、重启确认。开关尚未出现时先完成配对/安装引导，不能用它替代签名。
5. 首次打开只检查安装、应用名、状态与停止入口，不会自动申请或启动录音。拔掉 USB 后关闭再独立打开一次，记录系统版本、安装/签名日志与错误原文。这才是安装门槛的设备证据。

免费 Personal Team 的 App ID、设备/应用数量和 7 天描述文件限制见 [Apple 账号说明](https://developer.apple.com/help/account/basics/about-your-developer-account)。Sideloadly 的 Windows/免费签名能力为供应商说明，并非 Apple 对该第三方工具的保证。该 IPA 尚未实际签名，免费 Apple ID 与 iOS 18.1 的完整安装链仍待本次用户设备验证。免费方案不适用于常规 TestFlight 分发。

开发者模式依据为 [Apple 官方说明](https://developer.apple.com/documentation/xcode/enabling-developer-mode-on-a-device)。它不赋予麦克风权限或永久运行权。续签前先停止录音并保留元数据；优先相同账号、相同 App 标识覆盖安装，数据保留需实际验证，不为续签先卸载应用。

## 本地音频实现与边界

`NativeAudioCoordinator` 持有 AVAudioSession、唯一 AVAudioEngine、8 个有界排队槽和串行写入队列，Flutter 使用 `roomguard/audio` 方法通道。开始必须在前台且权限已授予；系统权限通过独立按钮申请。原生收到并写入第一批帧后才进入 recording；超过 5 秒无有效帧、引擎停止或通信状态不明时不继续显示健康录音。

`SegmentedWriter` 按真实帧数精确分配五分钟片段，同一输入 tap 不中途重新启停。压缩文件为 64 kbps AAC/M4A，逻辑小时按每个采集会话的连续片段序号分组，正常完整小时为 12 个完整片。中断后的新会话独立分组，部分文件不伪称完整；容器编码延迟、时钟与真实时间缺口需实测。

`RecordingIndex` 用系统 SQLite 保存片段及事件。录音目录排除云备份，文件采用 completeUnlessOpen，目录/索引采用 completeUntilFirstUserAuthentication。这采用系统文件保护作为首轮实现候选，锁屏下创建新文件与更改保护属性未验证。它不完成原 PRD 的跨平台 AEAD、独立应用口令或全部 SEC-003。

停止会先使本轮回调失效、停止引擎并移除 tap、封存实际帧、释放写入器、停用音频会话。来电、输入路由变化、媒体服务重置、权限丢失、队列拥塞或写入异常均停止并记原因，不无条件自动恢复。异常退出的 writing 行在下次启动标记 recovery_required，不自动假修复或播放可能不完整的容器。

播放仅接受索引中有效封存的文件编号，录音期间拒绝播放，播放停止释放播放器和会话。界面提供复制诊断记录，只含最近状态、最多 200 片索引、30 条事件及时间，不包含音频。导出到本机剪贴板由用户主动点击，没有远程上传路径。

## 真实设备测试

沿用 [阶段 A 的十二项标准](iPhone原型阶段A评估与安装路线.MD)，全部保持待验证。先安装与独立启动，再主动授权，录制 20 秒、手动停止、播放；此步通过后做五分钟与一小时分组，再做锁屏 30 分钟、2 小时、断网、来电、强退、重启和存储异常。

每次记录开始/结束 UTC 与本地时间、设备/系统、源码/产物摘要、输入路由、电池/电源、可用空间、预期/实际文件数量、每片时长及首尾、缺口范围、错误和实际恢复方式。测试前后复制诊断 JSON 保存本机。强退与重启不承诺自动恢复，重开后必须本人点击开始；不为存储异常测试未经确认地占满用户手机或删除已有文件。

没有实际结果时只写待验证。云编译、打包拒绝用例、纯 Swift 策略和合成界面状态测试均不能替代真机录音。完整安全父成果的独立审计和长期 Android/Web/后端/媒体/通知工作继续保留。
