# RoomGuard · iOS 0.10.0 (14)

这份构建说明只涉及 Flutter 正式客户端。需要已有的 RoomGuard 三端服务，正式网址应是本人核实过的 HTTPS 来源。用户在手机本机接受指派、授予系统权限并主动启动后，录音端才可采集。手机主控的「仅录音」不会发布音源。

## 构建

在 macOS 上准备 Xcode、iOS SDK、Swift Package Manager、CocoaPods 与 Flutter 3.50.2。最低系统版本 iOS 15.0。正式入口为 `mobile/lib/live_main.dart`。原生音频使用 AVFoundation，实时媒体使用 WebRTC 和 Opus。请保留 [Opus 许可](../OPUS-NOTICE.txt)。Swift Package Manager 负责已支持的依赖，Opus iOS 插件还需 CocoaPods，见 [Flutter 依赖说明](https://docs.flutter.dev/packages-and-plugins/swift-package-manager/for-app-developers)。

在工程根目录执行以下命令。RG_ORIGIN 由部署者指定，只能是服务的固定 HTTPS 来源，不带路径、账号或密钥。调试包未设置来源时仍会提示手工填写。

```sh
cd mobile
flutter pub get --enforce-lockfile
flutter analyze --no-pub lib/live_main.dart
flutter build ios --release --no-codesign --no-pub --target lib/live_main.dart --build-name=0.10.0 --build-number=14 --dart-define="ROOMGUARD_ORIGIN=${RG_ORIGIN:?请指定固定 HTTPS 来源}"
```

[构建工作流](../../.github/workflows/ios.yml) 仅允许手动触发，读取代码并生成未签名包、来源提交号及校验和。工作流需在仓库默认分支存在后才能从 GitHub Actions 页面启动。只把它放在独立分支时，该仓库没有运行按钮。详见 [GitHub 手动运行条件](https://docs.github.com/en/actions/how-tos/manage-workflow-runs/manually-run-a-workflow)。不要将个人地址、签名证书、Apple 账号、描述文件、隧道、模型或发送服务的凭据放到公开构建输入或产物中。

## 本人签名与安装

1. 在可信的 Mac 上打开 `mobile/ios/Runner.xcworkspace`，在 Xcode 中选择 Runner 和本人团队，设置唯一的 Bundle ID 并使用自动签名。已安装的版本应先导出需要保留的录音，再评估 Team 或 Bundle ID 的变化。新应用身份可能无法读取旧钥匙串及文件。
2. 连接自己的 iPhone，按系统提示信任开发设备并开启开发者模式。在 Xcode 选择真机和 Runner 后启动。核对启动版本、地址、账号和配对，再在本机验证角色互斥、权限、停止和回放。也可在同一源码与构建参数上用本人环境完成签名构建。
3. 未签名 IPA 不能直接安装。本次不包含代签、证书或账号集成。免费 Personal Team 描述文件有效期为签发后七天，提前用同一团队、标识和设备重新构建并安装，保留原应用并复核旧资料。见 [Apple 开发账号说明](https://developer.apple.com/help/account/basics/about-your-developer-account)。Windows 辅助签名安装尚未验证。

本地静态检查不能证明 Xcode 构建、真机安装、锁屏音频、续签、跨网连接或长时间运行成功。
