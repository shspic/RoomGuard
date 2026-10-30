package com.roomguard.roomguard

import android.Manifest
import android.app.NotificationManager
import android.content.Intent
import android.content.pm.PackageManager
import android.media.MediaPlayer
import android.os.Build
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File

class MainActivity : FlutterActivity() {
    private var resumed = false
    private var permissionResult: MethodChannel.Result? = null
    private var exportResult: MethodChannel.Result? = null
    private var exportId: String? = null
    private var player: MediaPlayer? = null
    private var playbackFile: File? = null
    override fun onResume() { super.onResume(); resumed = true }
    override fun onPause() { resumed = false; stopPlayback(); super.onPause() }
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "roomguard/android").setMethodCallHandler { call, result ->
            try {
                when (call.method) {
                    "status" -> result.success(GuardRuntime.snapshot(this))
                    "permissions" -> {
                        if (!resumed || permissionResult != null) throw IllegalStateException("请在前台操作")
                        val required = mutableListOf<String>()
                        if (call.argument<Boolean>("microphone") == true && checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED)
                            required.add(Manifest.permission.RECORD_AUDIO)
                        if (Build.VERSION.SDK_INT >= 33 && checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED)
                            required.add(Manifest.permission.POST_NOTIFICATIONS)
                        if (required.isEmpty()) result.success(GuardRuntime.snapshot(this))
                        else { permissionResult = result; requestPermissions(required.toTypedArray(), 73) }
                    }
                    "configureSource" -> {
                        if (GuardRuntime.service != null) throw IllegalStateException("请先停止音频")
                        GuardRuntime.configure(this, call.argument<String>("server")!!, call.argument<String>("token")!!, call.argument<String>("device")!!)
                        result.success(GuardRuntime.snapshot(this))
                    }
                    "start" -> {
                        if (!resumed) throw IllegalStateException("只允许本人在前台启动")
                        if (GuardRuntime.service != null) throw IllegalStateException("音频仍在运行或封存")
                        val mode = call.argument<String>("mode") ?: "LOCAL"
                        require(mode in listOf("LOCAL", "SOURCE", "REMOTE")) { "角色无效" }
                        if (mode != "REMOTE" && checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED)
                            throw SecurityException("请先授权麦克风")
                        if (!getSystemService(NotificationManager::class.java).areNotificationsEnabled())
                            throw SecurityException("请先开启通知，以保留音频状态和停止入口")
                        if (mode == "SOURCE" && GuardRuntime.configuration(this) == null) throw IllegalStateException("请先端上确认配对")
                        stopPlayback()
                        val revision = GuardRuntime.startRevision.incrementAndGet()
                        val intent = Intent(this, GuardAudioService::class.java).putExtra("mode", mode).putExtra("revision", revision)
                        if (mode == "REMOTE") {
                            val address = call.argument<String>("server")!!
                            GuardRuntime.validateServer(address)
                            intent.putExtra("server", address).putExtra("token", call.argument<String>("token"))
                                .putExtra("device", call.argument<String>("device")).putExtra("source", call.argument<String>("source"))
                                .putExtra("save", call.argument<Boolean>("save") == true)
                        } else intent.putExtra("source", if (mode == "SOURCE") "本机麦克风（已配对采集端）" else "本机麦克风")
                        startForegroundService(intent); result.success(true)
                    }
                    "stop" -> { GuardRuntime.startRevision.incrementAndGet(); GuardRuntime.service?.stop("user_stop"); stopPlayback(); result.success(true) }
                    "play" -> {
                        if (GuardRuntime.service != null) throw IllegalStateException("请先停止音频")
                        stopPlayback()
                        val file = File(cacheDir, "roomguard-playback-" + java.util.UUID.randomUUID() + ".wav")
                        try {
                            file.outputStream().use { AudioArchive.export(this, GuardRuntime.index(this), call.argument<String>("id")!!, it) }
                            playbackFile = file
                            player = MediaPlayer().apply { setDataSource(file.path); setOnCompletionListener { stopPlayback() }; prepare(); start() }
                            result.success(true)
                        } catch (error: Exception) { file.delete(); throw error }
                    }
                    "stopPlayback" -> { stopPlayback(); result.success(true) }
                    "export" -> {
                        if (exportResult != null) throw IllegalStateException("已有导出操作")
                        exportId = call.argument<String>("id"); exportResult = result
                        startActivityForResult(Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                            type = "audio/wav"; addCategory(Intent.CATEGORY_OPENABLE)
                            putExtra(Intent.EXTRA_TITLE, "RoomGuard-" + exportId + ".wav")
                        }, 74)
                    }
                    else -> result.notImplemented()
                }
            } catch (error: Exception) { result.error("AUDIO_ERROR", error.message?.take(240) ?: "音频操作失败", null) }
        }
    }
    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == 73) { permissionResult?.success(GuardRuntime.snapshot(this)); permissionResult = null }
    }
    @Deprecated("系统文件选择器返回本人授权的 URI")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != 74) return
        val pending = exportResult; exportResult = null
        val id = exportId; exportId = null
        if (resultCode != RESULT_OK || data?.data == null || id == null) { pending?.success(false); return }
        val uri = data.data!!
        Thread({
            try {
                contentResolver.openOutputStream(uri)?.use { AudioArchive.export(this, GuardRuntime.index(this), id, it) }
                    ?: throw java.io.IOException("无法打开选择的文件")
                runOnUiThread { pending?.success(true) }
            } catch (error: Exception) { runOnUiThread { pending?.error("EXPORT_FAILED", "导出失败，原件仍保留", null) } }
        }, "RoomGuardExport").start()
    }
    private fun stopPlayback() {
        runCatching { player?.stop() }; player?.release(); player = null; playbackFile?.delete(); playbackFile = null
    }
    override fun onDestroy() {
        stopPlayback()
        permissionResult?.error("ACTIVITY_ENDED", "界面已关闭", null); permissionResult = null
        exportResult?.error("ACTIVITY_ENDED", "导出界面已关闭", null); exportResult = null
        super.onDestroy()
    }
}
