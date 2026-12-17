# RoomGuard 手机监测端演示 0.1.0+1

本页记录已确认的历史演示。联机候选请用[项目入口](../README.md)和[操作手册](../DocuS/发布准备与操作手册.MD)，移动构建目标为 lib/live_main.dart，另见 [iOS 工程](ios/README.md)。

本版用同一份 Flutter 页面比较 M1 和 M2。所有设备名、时间、声音波形、状态、权限、回执和身份验证都是演示。不会连接账号或手机，不会录音、上传、保存文件或读取口令。不要把界面的锁屏提示当作真实后台运行保证。

## 在 Windows 上试用

1. 双击[预览监测端.cmd](预览监测端.cmd)。脚本使用本机 Python 启动回环服务，自动打开浏览器。若未自动打开，将窗口中打印的本机地址粘贴到 Chrome 或 Edge。端口每次自动分配，只在当前电脑监听。
2. 保持命令窗口打开。试用后在该窗口按 Ctrl+C 关闭服务。关闭浏览器标签页不会停止服务。刷新页面会从待配对重新开始。
3. 也可以在项目根运行 `python -I -B mobile/preview.py --no-browser`，手动打开输出的网址。请通过该入口加载 Flutter 网页。它要读取本机提供的字体和渲染资源，不能直接双击 build/web/index.html。

使用本机 Python 3.12 和 Windows 已有的 NotoSansSC-VF.ttf。预览只向本机浏览器提供这份字体，不随工程分发字体文件。缺少本地构建时按下方步骤重建。若系统没有该字体，可使用 Android 演示包。

## 从源码构建

本机使用 Flutter 3.50.2、Dart 3.14.2、JDK 17、Android SDK 36、Build Tools 36.0.0、NDK 28.2.13676358、CMake 3.22.1、Gradle 9.5.0、Android Gradle Plugin 9.3.1、Kotlin 2.4.10。需让当前进程能找到 flutter、java、Android SDK 和对应的包缓存。在配置好的 PowerShell 从项目根执行。

```powershell
Set-Location -LiteralPath mobile
flutter --no-version-check pub get --offline
dart analyze lib test
flutter --no-version-check test --no-pub --reporter expanded
flutter --no-version-check build web --release --no-pub --no-web-resources-cdn
flutter --no-version-check build apk --debug --no-pub
```

新环境缺少包缓存时将第一条 flutter 命令中的 `--offline` 改为 `--enforce-lockfile`，准备锁文件所需依赖。APK 从 Flutter 入口生成于 `build/app/outputs/flutter-apk/app-debug.apk`。直接调用 Gradle 在缺少 Flutter 版本属性时可能回退到 1.0。预览副本独立保存于 preview，重新构建不应覆盖已交付副本。调试签名随本机环境而异。
