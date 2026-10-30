# RoomGuard 移动端

2026-10-30 当前入口为 `lib/android_main.dart`，优先 Android 与 Windows。Android 已真实构建 arm64 调试 APK，最低 API 26；手机安装、麦克风、扬声器、锁屏和跨互联网仍待验证。完整操作见 [Android 与 Windows 首期运行说明](../../DocuS/Android与Windows首期运行说明.MD)，构建入口为根目录 `tools/build_android.ps1`。不触发 Actions、不启用付费，iOS 工程和既有 IPA 冻结。

Android 原生模块位于 `android/app/src/main/kotlin/com/roomguard/roomguard`。`MainActivity` 只桥接显式授权、启停、状态和导出，`GuardAudioService` 持有麦克风或远端播放的前台服务，`AudioArchive` 管理五分钟加密存档与 SQLite 索引。界面提供仅录自身、配对采集端和远端收听角色；源端没有选择其他音源的控件。必须本人主动许可和开始，保留系统指示、运行通知及停止入口。应用重启或设备重启不自动启麦。

本轮 Dart analyze 无问题，Flutter 14 项检查通过；Kotlin/Android 已真实编译。这些不是硬件测试。Web 和服务器的独立审查没有覆盖 Android 原生安全与长稳验收，完整产品放行仍未完成。

以下为 2026-10-18 iOS 历史入口与说明，保留其待验证边界。

当前优先 iPhone 14 Pro Max / iOS 18.1 本机音频原型。2026-10-18 [首次云构建](https://github.com/shspic/RoomGuard/actions/runs/39087894981)已通过 Swift/AVFoundation 的真实 iphoneos Release 编译，未签名 IPA 已下载校验。签名、安装和真实录音仍待验证。

原型入口是 `lib/monitor_main.dart`，旧业务主控 `lib/main.dart` 保留。云构建明确选择原型入口，不以业务主控页面作为录音验收。

## 当前文件

- `lib/monitor` 为权限、开始/停止、真实帧状态、文件列表、分组、播放与诊断界面。
- `ios/Runner/Audio` 为单一原生采集所有者、帧分段、SQLite 索引及分段策略。
- `ios/Runner/AppDelegate.swift` 负责 Flutter 方法通道，音频资源由原生对象持有。
- `test/monitor_test.dart` 检查用户主动开始、停止优先、迟到结果、陈旧状态及通信断开。
- 根目录 `tools/ci/native_policy_tests.swift` 的五项分段策略检查已在 macOS 执行通过，不采集音频。`ios/RunnerTests` 的 XCTest 已准备但尚未执行。

## Windows 检查

使用项目内已校验的 Flutter 3.47.7 / Dart 3.13.5。未全局安装时，在此目录运行：

```powershell
& ..\..\tools\flutter-local.ps1 -FlutterArguments @('pub','get','--enforce-lockfile')
& ..\..\tools\flutter-local.ps1 -FlutterArguments @('analyze')
& ..\..\tools\flutter-local.ps1 -FlutterArguments @('test','test/monitor_test.dart','--reporter','expanded')
```

Windows 不能编译 Swift/AVFoundation。桌面或 Web 启动不作为录音验证，非 iOS 平台会提示没有原生音频模块。

## 云构建与本人安装

完整步骤见 [阶段 B 构建与安装](../../DocuS/iPhone原型阶段B构建与安装.MD)。工作流仅手动触发，使用标准 `macos-15`、Xcode 16.4、固定 Flutter commit，25 分钟上限，产物保留 1 天。免费额度勾选项不读取账单，也不提供费用硬停止。

产物为 `RoomGuard-unsigned.ipa` 和摘要 JSON。它未签名，不能直接安装。Windows 使用官方 Sideloadly，由本人本机输入普通 Apple ID、完成签名和 USB 安装；免费期限及续签以实际签名结果为准，账号秘密不进入源码、CI 或聊天。

首次成功产物的本机位置为 `D:\shspic\Project_NO4_RoomGuard\artifacts\ios\R001\RoomGuard-unsigned.ipa`。该目录不进入源码仓库，构建日志、摘要与签名步骤见阶段 B 说明。不必为取得同一产物重新运行 Actions。

## 录音边界

权限申请和开始是两个主动动作。收到并成功写入音频帧后才显示正在录音。录音期间不能播放文件，需用户先停止采集。停止按钮始终保留，开始响应尚未返回时也可以请求停止。

正常片段为按输入采样率计算的五分钟 AAC/M4A，十二个完整片段组成会话内的一个逻辑小时组。中断和手停不足五分钟标为 partial，失败或异常退出的未封存文件不可直接播放。应用没有自动补静音、强退自启或重启自启。

来电、输入设备变化、音频服务变化、权限丢失、队列拥塞、帧陈旧或写盘失败均停止采集，等待本人检查后手动恢复。实际锁屏行为、片段可播放性、恢复行为和资源释放全部需要 iPhone 测试。

文件存私有 Application Support，关闭备份。AAC 文件使用 iOS Data Protection 的 completeUnlessOpen，索引为 completeUntilFirstUserAuthentication。它不是独立应用密码或完整跨平台 AEAD 存档实现。锁屏时新建文件、更改保护属性和 SQLite 行为仍待真机核证。首次原型不自动删除或上传录音。

诊断按钮只复制本次状态、最近 200 条文件元数据与 30 条事件，不含音频或账号。请在真机测试前后复制保存，记录时间缺口和失败原因；更长历史与原始系统日志按实际故障补证。
