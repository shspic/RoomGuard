# RoomGuard · iPhone 工程

交付的是 [Runner 工作区](Runner.xcworkspace/contents.xcworkspacedata) 和 Flutter 服务版入口 [lib/live_main.dart](../lib/live_main.dart)。须连同上层 `mobile` 目录、[依赖锁](../pubspec.lock) 和项目部署说明一起使用。默认的 `lib/main.dart` 是交互演示。工程未写入个人证书、开发团队或账号。

2026-12-16 在 Windows 上已检查工程引用、配置和 Swift 与 Dart 接口，见静态结果。本次服务候选 0.9.4+13 使用构建参数指定版本，pubspec 保留旧演示默认值。缺少 macOS、Xcode、签名环境和 iPhone，尚未编译、运行 XCTest 或验证安装及录音。下文是待执行步骤。

## 在 Mac 上准备和编译

1. 按 [Flutter 的 iOS 环境说明](https://docs.flutter.dev/platform-integration/ios/setup) 准备 macOS、Xcode、命令行工具、iOS SDK 与模拟器。采用本项目对照版本 Flutter 3.50.2、Dart 3.14.2，部署目标为 iOS 15.0。Xcode 须支持所连手机的实际系统版本。
2. 在项目根打开终端执行以下命令。首次解析依赖需具备包缓存或获准联网。工程使用 [Swift Package Manager](https://docs.flutter.dev/packages-and-plugins/swift-package-manager/for-app-developers)，`flutter_webrtc 1.8.0` 的 iOS `Package.swift` 固定了 WebRTC 二进制版本 150.7871.10 和校验值。依赖无法下载或校验失败时核对缓存及受信网络，保留原锁文件和校验值。

```sh
cd mobile
flutter --version
flutter doctor -v
xcodebuild -version
flutter pub get --enforce-lockfile
flutter build ios --simulator --debug --no-pub -t lib/live_main.dart --build-name=0.9.4 --build-number=13
open ios/Runner.xcworkspace
```

3. 在 Xcode 选择 `Runner` 方案和已安装的 iPhone 模拟器，执行 `Product → Test`。检查 [RunnerTests](RunnerTests/RunnerTests.swift) 四项用例，分别覆盖 μ 律与 WAV、实时帧与断开、角色与期限、音源与尾段。确认服务版打开后显示服务地址和登录入口。模拟器测试不覆盖实体麦克风、后台或签名。
4. 在 `mobile` 可另行执行 `flutter build ios --release --no-codesign --no-pub -t lib/live_main.dart --build-name=0.9.4 --build-number=13` 核对真机架构的未签名编译。该输出不能直接安装。若缺 `Generated.xcconfig`、`GeneratedPluginRegistrant` 或 `FlutterGeneratedPluginSwiftPackage`，先以上述 Flutter 命令生成本机文件，再核对方案的 `Run Prepare Flutter Framework Script` 预操作及 SwiftPM 设置。不要复制 Windows 的生成缓存到 Mac。

## 签名和安装到本人测试机

1. 在 Xcode 的账号设置登录有权限的 Apple 账号。选择工程内的 `Runner` 目标，在 `Signing & Capabilities` 选择所属开发团队和自动管理签名。核对标识 `com.roomguard.monitor` 是否归该团队可用。如需改用团队拥有的唯一标识，在本地签名副本中统一修改各配置及 `RunnerTests` 对应标识。换标识可能使旧应用数据和钥匙串不可用。保留原安装，在解绑或切换前先主动核对并导出需要的片段。
2. 用数据线连接并信任本人 iPhone，按系统提示在手机上开启开发者模式。Xcode 选择这台设备，`Product → Run` 做首次开发安装。若签名失败，检查设备、开发团队、标识和描述文件是否匹配。签名设置可对照 [Flutter iOS 工程设置](https://docs.flutter.dev/deployment/ios#review-xcode-project-settings)。无需上传、上架或使用云构建。
3. 实机锁屏及长稳检查使用 Release 安装。仍在 `mobile` 运行 `flutter devices`，再执行 `flutter run --release --no-pub -t lib/live_main.dart -d <设备标识>`，把尖括号和其中内容替换为本机查询到的设备标识。也可在 Xcode 将 Run 的 Build Configuration 设为 Release 后安装。脱离调试器从桌面重新启动，记录应用版本、系统版本和设备型号，证据中省略账号、证书和设备标识。

## 两种角色与操作边界

- 连接本人受信私网，按[部署说明](../../README.md)填入 HTTPS 服务源，无路径和账号信息。核对证书主机名、有效期、手机时间及局域网权限，保持系统证书校验。注册登录后由持机人选择角色并确认配对。切换角色先提示并停止现有任务，核对尾段，再由用户决定下一次启动。
- 监测端由持机人在前台点「开启全天监测」。授权麦克风和通知中心后，首次授权需回到本机再次确认。看到输入与可靠写入均更新后再锁屏。仅在本机另行批准本次传输后才开放实时收听。配对、重连、恢复写入和远程命令都没有开启麦克风的入口。
- 主控的「仅录音」使用自己的内置麦克风。单纯收听及开启实收副本无需麦克风。进入后台会结束本端收听和封存副本。监测端与主控均可从录音通知的「停止本机录音」停止当前会话，系统停止及撤销权限仍有效。通知可能被清除，需同时观察系统指示和应用状态。
- [LocalBridge](Runner/LocalBridge.swift) 处理系统权限、身份验证、停止和会话。来电中断先封存，只有原采集任务仍有效、系统建议恢复且权限仍在时才尝试恢复。若没有结束通知，回到应用核对中断，必要时停止后手动重开。强停、重启或撤权后不自动开麦。设计依据见 Apple 的[中断处理](https://developer.apple.com/documentation/avfaudio/handling-audio-interruptions)与[录放音类别](https://developer.apple.com/documentation/avfaudio/avaudiosession/category-swift.struct/playandrecord)。
- [AudioSession](Runner/AudioSession.swift) 管理 AVFoundation 采集、播放、声音事件和实时帧。WebRTC 只传数据包。[AppDelegate](Runner/AppDelegate.swift) 在插件注册前关闭其自动音频会话管理，避免最后一条数据连接释放时连带停用本机录音。实际效果须以真机写入和回放验证。
- [LocalArchive](Runner/LocalArchive.swift) 按安装、服务、账号及配对设备隔离。配对信息及加密密钥使用本机钥匙串，音频块以 AES-GCM 加密保存在应用私有 `Library/Application Support/RoomGuard` 的 SQLite 数据库。录音采用 16 kHz 单声道 G.711 μ 律。每 5 分钟一段，12 个整段一组，尾段按样本保留。崩溃恢复只认可已提交并可认证的块。留存建议默认不限，删除仍须逐段确认并验证机主身份，建议不会触发自动清理。
- 回放和导出按所选区间截取，不为缺口补静音。一次最多处理一小时实录，超出请分段。选择可信的本机文件夹，导出 WAV 为明文。向本人 Windows 转写或供本人浏览器取件，均经各自的额外授权按指定片段和区间读取。联网恢复不会自行发送历史文件。

## 真机补验和判据

1. 在获授权的设备上先拒绝录音，确认没有开麦。再按本机步骤授权，分别核对两种角色的声音来源、静音、停止及重开。测试取消切换、确认切换、撤权、通知停止、锁定和验证失败。检查旧会话不能继续操作，新角色不会自动开麦。
2. 将私网转发与 WebRTC 分开检查。让最后一个主控退出，核对监测端输入与可靠写入继续推进，停止后回放退出前后的声音。再测断网至少 30 分钟、来电、拔插音频设备、空间不足与恢复，核对缺口和未知时段。停止后、解绑后或失权后收到的恢复事件不得重开麦克风。
3. 按需求基线的 A02、A03、A04、A11、A12 留证。两种手机互配及到桌面浏览器的每条路径单独记录。目标包含 iPhone 14 Pro Max，记录实测系统版本，分别检查锁屏 30 分钟、2 小时和持续 8、24、48 小时。记录最后输入、最后可靠写入、片段时段、播放进度、中断与恢复结果，证据仅保留脱敏信息。
