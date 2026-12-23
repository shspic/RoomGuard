import Flutter
import UIKit
import flutter_webrtc

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var local: LocalBridge?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    // WebRTC 只传数据。最后一个主控断开时，本机的采集与播放仍由 LocalBridge 管理。
    FlutterWebRTCPlugin.setAudioSessionManagementEnabled(false)
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    local = LocalBridge(messenger: engineBridge.applicationRegistrar.messenger())
  }
}
