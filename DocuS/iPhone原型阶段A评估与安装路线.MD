# iPhone 原型阶段 A 评估与安装路线

本文保存阶段 A 的调查与当时终点。用户已通过 SRC-007 至 SRC-009 确认路线、iPhone 14 Pro Max / iOS 18.1、私人仓库及零美元预算限制，当前已进入阶段 B；具体用法见 [阶段 B](iPhone原型阶段B构建与安装.MD)，实际总进度以执行动态文档为准。下文“当前没有工程”“等待确认”等是阶段 A 快照，不覆盖新的有效指令或证据。

2026-10-16，Direct_High / V4.0，关联 SRC-006、STEP-020。本轮仅检查环境、核实路线、形成架构与计划，止于等待用户确认。没有实现录音代码、创建远程仓库或执行云端构建。

## 推荐与判定

建议先走低成本个人测试路线，Windows 开发，GitHub 私人仓库保存源码，GitHub Actions 的 macOS/Xcode 编译 iPhone Release 版本，下载未签名安装候选件，再在 Windows 使用 Sideloadly 和普通 Apple ID 为本人 iPhone 签名、USB 安装。

这条组合路线当前判定为需要更多证据。云端可提供真正 macOS/Xcode，Apple 官方允许免费个人设备测试，Sideloadly 供应商说明支持 Windows 与免费账号，但本项目尚未实际云编译、签名、安装或录音。不得把各段文档支持拼接成整条链已验证。

阶段 B 首项只打通现有工程的最小 iOS 宿主，确认手机能安装、从主屏独立启动并在断开 USB 后再次启动。该安装探针不是录音原型交付；通过后再逐模块实现真实音频，不先堆积无法安装的录音功能。

免费签名适合本轮验证，不适合直接承诺长期无人维护。手机在出租屋而 Windows 电脑不在同一网络时，Sideloadly 自动刷新不能被当成互联网远程续签服务。若无法每周让电脑接触手机，需要重新选择付费开发者路线或调整维护方式，不以绕过签名和系统限制解决。

## 实际项目与环境

检查根目录为 `D:\shspic\Project_NO4_RoomGuard`。已读取根 AGENTS、执行账、实际目录、移动源文件、工具清单及现有 SDK。公共 AGENTS/WORK 指纹与先前锁定 V4.0 一致，复用同窗口已读正文；补读 Direct_High 03 和 06 的阶段边界。原始需求 SHA256 保持 `9508D4CBA7CA00C834597CE3C4AE523DEBAA6717F14E8E30D9A646F2453F36EE`。

- 已有 `apps/mobile` 的 pubspec、Dart 业务主控、API、状态模型、诊断桥接声明和测试源文件。没有 `ios` 或 `android` 平台工程，没有 Swift 音频实现。现有 MethodChannel 声明不等于原生诊断已实现。
- 已有 `apps/web`、`services/api`、`contracts` 及对应证据。按本轮指令保留并暂缓，不再扩展这些模块，也不要求本地录音连接服务器或先登录账户。
- 本地没有 Git 工作树，Git 版本查询实际返回 `2.53.0.windows.2`。未发现 `.github/workflows` 或根 `codemagic.yaml`。
- GitHub 连接的账户可读取，当前授权可见范围搜索 RoomGuard 无结果。这不能证明其他未授权私有仓库不存在。没有读取账单、剩余额度或 Actions 策略；没有创建仓库、提交、推送或触发作业。
- 当前连接工具没有暴露创建仓库或触发 workflow 的调用，PATH 也没有 gh。阶段 B 可通过既有 Git 与仓库写入能力准备源码和工作流；如果未补齐自动操作能力，最少人工步骤是在 GitHub 网页创建私人仓库、授权该仓库，并点击首次 Run workflow。不能声称已能替用户完成这些远程动作。
- PATH 未定位 flutter、dart、gh、xcodebuild。项目 `.cache/sdk/flutter` 中已有经官方 SHA256 核对的 Flutter 3.47.7 / Dart 3.13.5，不重复下载或自动升级。
- 本轮 Dart 版本及 pub 帮助实际成功。Flutter 通过缓存快照进行版本和 create 帮助查询，先被沙箱阻止写标准 `.flutter_tool_state`，说明原因后使用受审核调用成功。仅允许工具必要状态写入，关闭遥测，没有创建工程或编译应用。普通 flutter.bat 启动器此前失败，尚未重新完成其 bootstrap，不能把快照查询当所有构建工具已就绪。
- 开发机为 Windows。用户已明确没有 Mac 且不计划购买，有普通 Apple ID、尚未加入付费会员。本轮目标按最新指令记 iPhone 14；历史 14 Pro Max 只保留为历史事实。实际 iOS 版本、手机配对、开发者模式、Sideloadly 及苹果驱动状态尚未确认。

原始环境与源码指纹在 `DocuN/evidence/STEP-020/environment.json`，实际 Flutter 版本在同目录 `flutter-version.json`。没有读取 Apple ID 凭据，没有连接手机或开始采集。

## 核实等级

以下四类结论分开登记。

- 已通过官方文档核实。Apple Personal Team 允许本人设备测试，描述文件 7 天到期；macOS/Xcode 是 iOS 构建环境；合法音频会话可在配置后台 audio 后继续录音，但仍可被来电等中断；GitHub/Codemagic 提供 macOS 构建资源。
- 理论可行但尚未验证。当前 Flutter 版本生成的 iphoneos Release 应用，打包未签名 IPA 后由 Sideloadly 重签，能在用户当前 iOS 上安装、独立启动及后台录音。供应商支持说明是候选依据，不是 Apple 对这条第三方路线的保证。
- 当前环境实际成功。现有项目读取、工具与 Git 状态检查、Dart 基础命令、Flutter 缓存工具的版本/帮助查询、GitHub 只读连接、规则和原文指纹核对。
- 存在限制或无法完成。当前 Windows 不能本地运行 Xcode 编译；没有已连接 iPhone，不能测试安装和麦克风；没有已选私人仓库、云作业和实际签名；免费账号不能直接采用本项目所需的 App Store Connect/TestFlight 和常规付费门户自动签名工作流。阶段 A 明确不启动这些写入或采集动作。

## 免费 Apple ID 的边界

[Apple 开发者账户说明](https://developer.apple.com/help/account/basics/about-your-developer-account) 明确，未付费账号在 Xcode 中属于 Personal Team。可注册最多 10 个 App ID、3 台设备，每台最多安装 3 个此类应用；相关 App ID、设备注册和安装描述文件有 7 天期限。到期需重新配置并安装，不能理解为首次装好后永久使用。

Apple 官方描述的是 Xcode 管理 Personal Team；它没有在该文档中承诺把普通 Apple ID 放进 GitHub Actions 就能自动签名。免费路线不把账号密码、验证码、个人登录会话上传到 CI，也不假定普通账号能创建付费门户所需的 App Store Connect API 密钥。

[Sideloadly 首页](https://sideloadly.io/) 和 [供应商 FAQ](https://sideloadly.io/faq) 说明支持 Windows、普通 Apple ID、IPA 安装及 7 天续签。应用与嵌入 Flutter frameworks 的当前版本重签兼容仍需实际测试；供应商所列新系统支持不作为所有未来 iOS 的保证。

首次建议 USB 连接、本人在本地程序中输入 Apple ID 并完成双因素验证。不要把密码或验证码发到聊天、仓库或云端。工具是第三方软件，需用户认可并在本人电脑安装。只使用其签名安装功能，不启用注入、改最低系统版本、移除安全限制或 JIT 绕过功能。

供应商要求 Windows 使用其支持的苹果 iTunes/iCloud 组件；已有 Apple Devices、商店版 iTunes 或其他苹果组件时先识别现状，再按兼容说明决定，不在阶段 A 擅自卸载或替换。是否需本地 anisette 组件和具体版本，以实际安装界面及供应商当时文档为准。

自动刷新要求电脑运行且能通过同一局域网或 USB 发现手机。每次重签还需考虑 App 是否被重装或重启，不能承诺刷新期间录音无缺口。保持 Apple ID 与 Bundle ID 一致，并验证覆盖安装可保留数据；不能把供应商的覆盖安装说明当录音数据已备份。

## IPA、签名、描述文件与开发者模式

IPA 是包含 `Payload/应用.app` 的安装归档。扩展名不是安装许可，模拟器包即使是 arm64 也不是 iphoneos 真机包。

签名证明程序和嵌入代码的完整性及签名身份；描述文件规定可用 App ID、证书、设备、能力和到期时间。设备必须满足相应条件。开发者模式允许本机运行开发签名软件，不会生成证书、不代替描述文件，也不会自动授予麦克风权限。

[Apple 开发者模式说明](https://developer.apple.com/documentation/xcode/enabling-developer-mode-on-a-device) 要求按设置提示启用并重启确认，且说明菜单可能在开始设备配对后才出现。Sideloadly FAQ 也要求新系统启用开发者模式。Windows 配对后当前 iOS 是否能正常呈现并启用此选项，是第一道真机门槛；看不到菜单时保留为阻塞，不虚构隐藏开关或绕过方法。

付费应用分发的描述文件还可能要求首次联网验证；[Apple 描述文件更新说明](https://developer.apple.com/help/account/provisioning-profiles/provisioning-profile-updates) 有相关条件。因此“离线录音”验收是在合法安装和首次验证后断网测试，不把首次安装也必须完全离线当成已支持。

## 云端构建选择与费用

首选 GitHub Actions，原因是用户要求私人 GitHub 仓库，现有连接已可读取，代码、版本和构建记录可集中管理。采用标准 macOS runner，固定 runner 系列、Flutter commit 与实际 Xcode 路径并输出版本，避免悄悄跟随 latest。当前官方列表有 `macos-26` 等标准标签；最终 Xcode 组合在获准首次作业时按实际可用清单锁定，不凭网页宣称组合已编译通过。

[GitHub runner 清单](https://docs.github.com/en/actions/reference/runners/github-hosted-runners) 证明私人仓库可使用 macOS runner，runner 标签和实际镜像仍可能更新。云构建机不等于能连接出租屋的 iPhone，不能替代 USB 真机或 LLDB 调试。

[GitHub Actions 计费](https://docs.github.com/en/billing/concepts/product-billing/github-actions) 当前列 GitHub Free 每月 2000 基础额度分钟与 500 MB artifact 存储，macOS 计价高于 Linux，不能解释成 2000 个实际 macOS 免费分钟。当前账户剩余量、付款方式、预算策略未核实，不保证每次作业免费。先确认额度及禁止超额策略，手动触发一个作业，设约 20 分钟上限、产物保留 1 天，不开大 runner 或付费超额。

备选 Codemagic 个人方案。[官方定价](https://docs.codemagic.io/billing/pricing/) 列每月 500 个 macOS M2 免费构建分钟，团队不享此个人免费额，其他机器不能自动套用。该账号尚未连接，不冒称已可运行。普通免费 Apple ID 不适用于其文档中的常规自动 iOS 签名方案；仍应只做未签名构建，在本人 Windows 上签名。见 [Codemagic iOS 签名说明](https://docs.codemagic.io/partials/quickstart/code-signing-ios/)。

如果采用 Apple 官方付费分发、TestFlight 或常规 App Store Connect 自动签名，需要相应开发者会员。Apple [会员说明](https://developer.apple.com/programs/whats-included/) 当前列 99 美元每会员年，部分地区以当地货币结算。付费不等于没有到期日，也不等于允许系统强停后自动恢复录音；购买必须另行明确决定。本轮没有启用任何收费或购买会员。

## Windows 与云端的具体流程

1. 用户确认本路线和本人设备测试范围，并提供设置“通用 / 关于本机”中的 iOS 版本文字。不要提供 Apple ID 密码。选定或授权创建私人 RoomGuard 仓库，先确认 Actions 可用额度及超额停止策略。
2. 阶段 B 修复或完成现有本地 Flutter 启动器初始化，复用已校验 3.47.7 SDK。用 `flutter create --platforms=ios --no-pub --no-overwrite .` 补齐现有 `apps/mobile` 的缺失平台材料，逐项核对新增/保留文件，不覆盖已有 lib 和测试，不创建第二个 RoomGuard 工程。当前仅查过帮助，尚未执行生成。
3. 本地 Windows 编辑 Dart 与 Swift 工程文件，运行可支持的 Dart/Flutter 分析与逻辑测试。无需为本期安装 Android SDK、模拟器、Java 或完整 Android Studio。iOS 的编译、系统框架链接及原生 XCTest 在云端进行。
4. 在私人仓库只提交选定源码、项目文件、依赖锁与工作流。排除 `.cache`、`.venv`、构建产物、签名资料、录音、合成数据库和个人日志。首次推送和工作流配置归阶段 B，不在 A 偷跑。
5. macOS 作业先检查 Xcode/SDK 和 Flutter commit，完成依赖恢复与适用检查，再执行 `flutter build ios --release --no-codesign`，正式本地监测入口在 B 明确指定，不依赖已有账户主控页。使用 Release/AOT 供脱离开发机独立启动，不走 JIT 或必须附着调试器的安装方案。
6. 从 `build/ios/iphoneos/Runner.app` 形成 `Payload/Runner.app` 结构并压缩为明确命名的 unsigned IPA，保存源码 commit、SDK/Xcode 版本、目标平台、SHA256 和构建日志。核对 Mach-O 的 iphoneos 平台与 arm64，保留目录及 frameworks 完整性。缓存 SDK 的 `build_ios.dart` 明确无签名时跳过 IPA 导出，因此不能只运行 `flutter build ipa --no-codesign` 就声称已有 IPA。
7. 下载 GitHub artifact ZIP 后先解压，取其中的 unsigned IPA 并核对摘要，不把外层 ZIP 改名冒充 IPA。在用户 Windows 上由本人安装并操作 Sideloadly，连接 USB、信任电脑，用自己的普通 Apple ID 完成签名安装，按系统提示完成开发者模式与开发者信任。账号登录与验证码均留在本机。
8. 记录签名方式、到期日、iOS、安装日志和独立启动结果。先断开 USB，再从主屏二次启动。失败只修复安装链，两次有依据修正仍失败就停相关路线，保留日志并重评 Codemagic 或付费签名，不继续堆录音模块。
9. 安装通过后，按下述模块顺序实现和验收。后续每一原生修改在云端确认可编译；Dart 和无设备依赖的 Swift 逻辑用相应单元测试。不为业务无变化重复所有工具检查。

目前步骤 1 至 9 均未作为云端或真机动作执行。Windows 没有 Mac 不妨碍编写工程；本机安装 Xcode 或把模拟器包改名为 IPA 不能补齐构建与签名链。依据为 [Flutter iOS 发布说明](https://docs.flutter.dev/deployment/ios) 与现有固定 SDK 的命令实现。

## 原型架构建议

延续一个 Flutter 工程，增加本地监测专用入口；已有账户主控模块保留但不成为本期启动依赖。Flutter 负责明确的开始/停止、权限说明、状态、实际时长、小时组、文件列表及播放操作。Swift 原生协调器持有音频资源，Flutter 页面重建、退后台或桥接断开不成为采集的所有者。

建议模块为 NativeAudioCoordinator、CaptureEngine、SegmentWriter、ArchiveIndex、PlaybackService、Diagnostics 与 Flutter AudioBridge。一个 AVAudioEngine 输入 tap，PCM 复制进入有界原生写入队列，分段轮转只换写入目标，不停止引擎。回调不直接执行数据库、编码或文件操作；积压与写入失败必须产生真实错误和缺口。

采集使用官方 AVAudioSession 及麦克风权限，配置 `NSMicrophoneUsageDescription` 和 `UIBackgroundModes=audio`。仅端上明确动作开始，不隐藏麦克风隐私指示；采集以真实帧和成功写入观测确认，不拿计时器运行或按钮文字当录音事实。[Apple record 类别说明](https://developer.apple.com/documentation/avfaudio/avaudiosession/category-swift.struct/record) 明确后台 audio 的作用，也明确无法阻止所有系统中断。

优先 AVAudioEngine 是为了连续采集期间按帧轮转文件并保留未来媒体帧接入边界，代价是原生队列、格式转换和资源管理多于 AVAudioRecorder。AVAudioRecorder 更简单且是官方 API，但按文件停止再开可能产生边界缺口，将来接入单一源媒体还需重构。若 Engine 在当前环境不能稳定工作，可重评 Recorder，不能隐瞒切段缺口或增加第二个麦克风所有者。

原型建议 AAC/M4A 独立片段，以实际帧数计算 300 秒边界，SQLite 组织每个连续 60 分钟组的 12 个完整片段。首末、来电、重启或停止形成 partial 或 gap，不补静音凑数。SQLite 保存会话、片段序号、UTC 起止、单调时长、帧数、大小、封存/损坏、组号和中断范围；小时组是索引，不物理拼接一小时文件。组锚点与跨午夜行为在 B 冻结并测时钟回拨。

本地加密要求保留。首期候选为 App 私有 AAC/M4A 加 iOS Data Protection，录音文件用明确的 completeUnlessOpen 类，SQLite 及 WAL/SHM 采用可在首次解锁后后台写入的保护策略，禁止进入共享文件区或默认云备份。Apple [Data Protection 原理](https://support.apple.com/guide/security/data-protection-overview-secf6276da8a/web) 说明按文件密钥加密；[completeUnlessOpen](https://developer.apple.com/documentation/foundation/fileprotectiontype/completeunlessopen) 允许锁屏时新建文件，但已关闭的文件要解锁后才能重新打开。必须实测连续锁屏后多次切段、索引写入与异常恢复。

这与原规划的跨平台自定义 AEAD 容器是不同的实现选择，保护范围和迁移需在 B 确认后落定。系统文件保护不是跨设备独立密文、应用级密码或导出文件保护，不冒称原规划 FILE-005 和完整 SEC-003 已验收。若实际安全标准要求应用层独立 AEAD，则保留原容器路线并在原生写入边界实现，不静默改成普通无明确保护文件。

首期仅播放已封存片段，建议停止并确认采集资源释放后再播放，以降低声反馈与会话切换风险。播放操作不能暗中停止采集。AVAudioPlayer/AVFoundation 只在文件实际可读且解码成功后显示播放，不以文件名或动画代替。

系统事件由 Swift 处理，观察中断、路由变化、媒体服务重置及 App 返回前台的权限状态。根据实际部署版本使用可用的通知 API；Apple 最新 [音频中断说明](https://developer.apple.com/documentation/avfaudio/handling-audio-interruptions) 已区分较新系统生命周期通知和旧中断通知，不能拿旧代码未经核对承诺适配所有新 iOS。仅在会话仍由用户启用、权限有效、系统允许且真实帧恢复后记恢复成功。强退或重启后需要用户重新打开并主动启动，不设计不受支持的自动保活。

日志只保存运行事件、帧/写入计数、片段标识、错误与缺口，不保存音频内容、对话转写或账号秘密。仅用户明确导出诊断时带出必要元数据，录音不随日志、Git 或 CI 上传。

## 执行顺序和解除门槛

- STEP-021 安装链验证，M。前置为本路线获确认、私人仓库/免费配额可用、用户可操作 iPhone。完成标准为云端真实 iphoneos Release 编译、可核对未签名产物、本人签名、安装及两次独立启动。缺手机人工事实时保持待验证。
- STEP-022 原生采集与停止，M。前置为 STEP-021。实现原生所有权、权限拒绝/授予、真实帧与写入、停止资源释放、可播放短片段和必要中断日志。云编译、Swift 状态逻辑测试及真实短录音通过后再扩展存档。
- STEP-023 连续分段、索引与播放，L。前置为原生采集边界稳定。冻结本期加密/文件保护和逻辑小时格式，覆盖 5 分钟、1 小时、首末部分、边界帧、索引恢复、空间异常及播放。逻辑可用合成缓冲做自动化，真实音频和锁屏证据另列。
- STEP-024 iPhone 原型真机核证，M 加实际观察时长。前置为稳定构建、有效签名和已授权的本人可控测试环境。按全部十二项记录，保留中断缺口及原始日志。必要安全检查和已判必需的独立审计仍按父成果边界执行，不让小模块重复等同一门槛。

以上是待批准的近期路线，不是已开始执行。Android/iOS 双监测、Android 主控、Web、后端、WebRTC、心跳、声音 AI 和通知仍保留在完整需求；待本地 iPhone 原型真机通过再恢复相关 STEP。没有把缺后端或媒体 SDK 接入当本期本地录音前置。

## 真机验收约定

所有以下项目当前均为待验证。每轮必须记录 commit/构建号、Flutter/Xcode、iOS、机型、签名与到期、剩余存储、场景起止、预期、实际、帧数、文件清单、日志及缺口起止。未执行、无法执行与失败分别写明，不能写“应该通过”。

- IOS-01 安装与启动。真实安装、断 USB、主屏独立启动及再次启动，记录安装/签名错误；构建成功不能替代。
- IOS-02 麦克风权限。首次提示、拒绝、授予、设置中更改权限后返回均有正确状态，无权限不显示真实采集。
- IOS-03 基础录音与播放。可控声音样本实际录制并回放，核对真实时长、可解码性和停止后的资源释放；不能只看文件存在或大小。
- IOS-04 五分钟分段。默认实跑跨 300 秒边界，封存独立可播放文件，计数和相邻时间范围可核对；短测试加速时限不能替代默认 5 分钟实测。
- IOS-05 小时分组。连续完整 3600 秒有 12 个完整片段；边界部分、中断或跨日如实标注，不要求任意未对齐的 60 分钟都硬凑 12 个文件。
- IOS-06 锁屏 30 分钟。确认真实帧、多个锁屏中新建文件、完整性与缺口，不能只根据解锁后计时显示判断持续采集。
- IOS-07 锁屏 2 小时。核对实际帧、24 个完整片段的适用条件、组号、首末部分、时间戳和文件保护可用性；有中断时明确少片/部分及原因。
- IOS-08 断网 30 分钟。合法安装首次验证后进入离线，真实采集、切段和索引继续，无服务器依赖。此项不证明免费签名离线永不过期。
- IOS-09 来电与音频中断。记录被打断时刻、实际恢复许可、帧恢复和空缺；不能保证每通电话后一定自动恢复。
- IOS-10 强制退出。确认进程终止后的真实系统行为，回到 App 识别异常结束，保留可恢复片段，不伪装退出期间仍在录音。
- IOS-11 设备重启。确认需要解锁、打开应用并主动开始，生成新会话，报告上次结束未知区间，不承诺开机后台启麦。
- IOS-12 存储异常。先在原生 writer 中做受控写失败验证，真机仅使用获准 App 测试额度或安全故障注入，不填满用户手机或删除用户文件。UI 应显示写入失败、已封存文件可查且停止安全；模拟故障和真实空间耗尽证据分别标明。

额外记录签名续期与覆盖安装保留数据的结果，防止验证后第 7 天无法启动却被当成录音代码故障。免费签名不授予永久运行权，也不保证到期时正在运行的进程能继续。

## 仍需确认和当前终点

阶段 A 已形成可审阅的路线与原型计划，实际安装可行性仍待 STEP-021。请求用户确认是否采用上述免费测试路线，并提供 iOS 版本文字。GitHub 仓库可在阶段 B 选定已有私人仓库或获准创建；现有连接可见范围没有目标仓库，不能预填真实远程地址。

此暂停来自用户本次第九节“完成分析后，向我报告最推荐的路线，等待我确认”，不是公共规则额外增加的逐步审批。本轮不继续阶段 B，不再追问 Android SDK 许可或是否有 Mac。
