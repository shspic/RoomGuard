package com.roomguard.roomguard

import android.Manifest
import android.app.*
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.media.*
import android.os.*
import android.util.Base64
import okhttp3.*
import okio.ByteString
import okio.ByteString.Companion.toByteString
import org.json.JSONObject
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.UUID
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec

object GuardRuntime {
    val startRevision = AtomicLong(0)
    @Volatile var service: GuardAudioService? = null
    @Volatile var lastError = ""
    private var database: AudioIndex? = null
    @Synchronized fun index(context: Context): AudioIndex {
        if (database == null) database = AudioIndex(context.applicationContext).also { it.recover() }
        return database!!
    }
    fun configure(context: Context, server: String, token: String, id: String) {
        validateServer(server)
        UUID.fromString(id)
        require(token.length in 32..128) { "设备凭据无效" }
        val plaintext = JSONObject().put("server", server.trimEnd('/')).put("token", token).put("id", id).toString()
        val cipher = Cipher.getInstance("AES/GCM/NoPadding").apply {
            init(Cipher.ENCRYPT_MODE, GuardKeys.key("roomguard-device"))
        }
        val data = cipher.iv + cipher.doFinal(plaintext.toByteArray())
        context.getSharedPreferences("roomguard", Context.MODE_PRIVATE).edit()
            .putString("device", Base64.encodeToString(data, Base64.NO_WRAP)).commit()
    }
    fun configuration(context: Context): JSONObject? {
        val value = context.getSharedPreferences("roomguard", Context.MODE_PRIVATE).getString("device", null) ?: return null
        return runCatching {
            val bytes = Base64.decode(value, Base64.NO_WRAP)
            val cipher = Cipher.getInstance("AES/GCM/NoPadding").apply {
                init(Cipher.DECRYPT_MODE, GuardKeys.key("roomguard-device"), GCMParameterSpec(128, bytes.copyOfRange(0, 12)))
            }
            JSONObject(String(cipher.doFinal(bytes.copyOfRange(12, bytes.size))))
        }.getOrNull()
    }
    fun validateServer(address: String) {
        val uri = java.net.URI(address)
        require(uri.userInfo == null && uri.query == null && uri.fragment == null && uri.host != null &&
            (uri.path.isNullOrEmpty() || uri.path == "/") && uri.scheme == "https") { "请使用完整 HTTPS 服务地址" }
    }
    fun snapshot(context: Context): Map<String, Any?> {
        val state = service?.snapshot()?.toMutableMap() ?: mutableMapOf<String, Any?>(
            "state" to "stopped", "mode" to "STOPPED", "seconds" to 0.0,
            "frameAgeMs" to null, "network" to "disconnected", "saving" to false)
        state["microphone"] = context.checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED
        state["notifications"] = context.getSystemService(NotificationManager::class.java).areNotificationsEnabled()
        state["paired"] = configuration(context) != null
        state["server"] = configuration(context)?.optString("server", "") ?: ""
        state["lastError"] = lastError
        state["segments"] = index(context).rows()
        return state
    }
}

class GuardAudioService : Service() {
    @Volatile private var active = false
    @Volatile private var mode = "STOPPED"
    @Volatile private var source = ""
    @Volatile private var saving = false
    @Volatile private var ready = false
    @Volatile private var network = "disconnected"
    @Volatile private var lastFrame = 0L
    @Volatile private var stopReason = "user_stop"
    @Volatile private var socket: WebSocket? = null
    private var record: AudioRecord? = null
    private var playback: AudioTrack? = null
    private var worker: Thread? = null
    private var wakeLock: PowerManager.WakeLock? = null
    private val handler = Handler(Looper.getMainLooper())
    private val frames = AtomicLong(0)
    private val packetSequence = AtomicInteger(0)
    private val reportSequence = AtomicInteger(0)
    private var boot = UUID.randomUUID().toString()
    private var captureSession = UUID.randomUUID().toString()
    private val incoming = ArrayBlockingQueue<ByteArray>(50)
    private val client = OkHttpClient.Builder().connectTimeout(10, TimeUnit.SECONDS)
        .readTimeout(0, TimeUnit.MILLISECONDS).pingInterval(15, TimeUnit.SECONDS)
        .followRedirects(false).followSslRedirects(false).build()
    private var lastReport = 0L
    private var started = 0L
    private var lastConnect = 0L
    private var attempts = 0
    private var recordingCallback: AudioManager.AudioRecordingCallback? = null
    @Volatile private var stopCommand: String? = null
    private var manager: AudioManager? = null

    override fun onBind(intent: Intent?) = null
    override fun onCreate() { super.onCreate(); GuardRuntime.service = this; GuardRuntime.index(this) }
    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == "STOP") { GuardRuntime.startRevision.incrementAndGet(); stop("user_stop"); return START_NOT_STICKY }
        if (active || intent == null) return START_NOT_STICKY
        if (intent.getLongExtra("revision", -1) != GuardRuntime.startRevision.get()) { stopSelf(); return START_NOT_STICKY }
        mode = intent.getStringExtra("mode") ?: "LOCAL"
        source = intent.getStringExtra("source") ?: "本机麦克风"
        saving = mode != "REMOTE" || intent.getBooleanExtra("save", false)
        active = true; GuardRuntime.lastError = ""; started = SystemClock.elapsedRealtime()
        val notification = getSystemService(NotificationManager::class.java)
        notification.createNotificationChannel(NotificationChannel("audio", "RoomGuard 音频运行", NotificationManager.IMPORTANCE_LOW))
        val type = if (mode == "REMOTE") ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK else ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE
        if (Build.VERSION.SDK_INT >= 29) startForeground(7, notification(), type) else startForeground(7, notification())
        wakeLock = getSystemService(PowerManager::class.java).newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "RoomGuard:Audio").apply { acquire(1800000) }
        val currentMode = mode
        worker = Thread({
            var archive: AudioArchive? = null
            try {
                if (saving) archive = AudioArchive(this, GuardRuntime.index(this), source, if (currentMode == "REMOTE") "remote" else "local")
                if (currentMode == "REMOTE") receiveAudio(intent, archive) else captureAudio(archive)
            } catch (error: Exception) {
                GuardRuntime.lastError = "音频失败：" + error.javaClass.simpleName + " " + (error.message ?: "").take(160)
                stopReason = "AUDIO_FAILED"
                runCatching { GuardRuntime.index(this).event(GuardRuntime.lastError) }
            } finally {
                active = false
                runCatching { archive?.seal(stopReason) }.onFailure { GuardRuntime.lastError = "录音封存失败" }
                runCatching { record?.stop() }; record?.release(); record = null
                runCatching { playback?.stop() }; playback?.release(); playback = null
                if (currentMode == "SOURCE") {
                    stopCommand?.let { id ->
                        socket?.send(JSONObject().put("type", "ack").put("command_id", id)
                            .put("status", if (GuardRuntime.lastError.isEmpty()) "SUCCEEDED" else "FAILED")
                            .put("report", report(false)).toString())
                    }
                    socket?.send(JSONObject().put("type", "stopped").put("report", report(false)).toString())
                }
                ready = false; socket?.close(1000, "audio ended"); socket = null
                mode = "STOPPED"
                handler.post { finishService() }
            }
        }, "RoomGuardAudio").also { it.start() }
        handler.post(tick)
        return START_NOT_STICKY
    }
    private fun notification(): Notification {
        val stop = PendingIntent.getService(this, 1, Intent(this, GuardAudioService::class.java).setAction("STOP"),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        val open = PendingIntent.getActivity(this, 2, Intent(this, MainActivity::class.java),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        return Notification.Builder(this, "audio").setSmallIcon(android.R.drawable.ic_btn_speak_now)
            .setContentTitle(if (lastFrame == 0L) "RoomGuard 正在等待音频" else if (mode == "REMOTE") "RoomGuard 正在收听" else "RoomGuard 正在录音")
            .setContentText(source + if (saving) " · 保存到本机" else "")
            .setContentIntent(open).setOngoing(true).setOnlyAlertOnce(true)
            .addAction(Notification.Action.Builder(null, "停止音频", stop).build()).build()
    }
    private val tick = object : Runnable {
        override fun run() {
            if (!active) return
            val now = SystemClock.elapsedRealtime()
            if ((lastFrame == 0L && now - started > 10000) || (lastFrame > 0 && now - lastFrame > 5000)) {
                GuardRuntime.lastError = "连续五秒未收到有效音频"; stop("AUDIO_STALE"); return
            }
            if (wakeLock?.isHeld == false) wakeLock?.acquire(1800000)
            if (mode == "SOURCE" && frames.get() > 0) {
                if (socket == null && now - lastConnect > minOf(15000L, 1000L shl minOf(attempts, 4))) connectSource()
                if (ready && now - lastReport > 10000) {
                    socket?.send(JSONObject().put("type", "report").put("report", report(true)).toString()); lastReport = now
                }
            }
            handler.postDelayed(this, 1000)
        }
    }
    @Suppress("MissingPermission")
    private fun captureAudio(archive: AudioArchive?) {
        if (checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) throw SecurityException("麦克风未授权")
        val minimum = AudioRecord.getMinBufferSize(16000, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT)
        record = AudioRecord.Builder().setAudioSource(MediaRecorder.AudioSource.MIC)
            .setAudioFormat(AudioFormat.Builder().setSampleRate(16000).setChannelMask(AudioFormat.CHANNEL_IN_MONO)
                .setEncoding(AudioFormat.ENCODING_PCM_16BIT).build()).setBufferSizeInBytes(maxOf(6400, minimum)).build()
        if (record?.state != AudioRecord.STATE_INITIALIZED) throw java.io.IOException("无法初始化麦克风")
        if (Build.VERSION.SDK_INT >= 29) {
            manager = getSystemService(AudioManager::class.java)
            recordingCallback = object : AudioManager.AudioRecordingCallback() {
                override fun onRecordingConfigChanged(configs: MutableList<AudioRecordingConfiguration>) {
                    if (configs.any { it.clientAudioSessionId == record?.audioSessionId && it.isClientSilenced }) {
                        GuardRuntime.lastError = "系统已暂停此麦克风会话"; stop("SYSTEM_INTERRUPTION")
                    }
                }
            }.also { manager!!.registerAudioRecordingCallback(it, handler) }
        }
        synchronized(this) {
            if (!active) return
            record!!.startRecording()
        }
        var previous = 0L
        while (active) {
            val pcm = ByteArray(640); var offset = 0
            while (offset < pcm.size && active) {
                val count = record!!.read(pcm, offset, pcm.size - offset, AudioRecord.READ_BLOCKING)
                if (count <= 0) throw java.io.IOException("麦克风读取失败 " + count)
                offset += count
            }
            if (!active) break
            val now = SystemClock.elapsedRealtime()
            if (previous > 0 && now - previous > 500) throw java.io.IOException("采集时间存在缺口")
            previous = now
            val timestamp = System.currentTimeMillis() - 20
            archive?.append(pcm, timestamp)
            frames.addAndGet(320); lastFrame = now
            if (frames.get() == 320L) handler.post { getSystemService(NotificationManager::class.java).notify(7, notification()) }
            val sequence = packetSequence.getAndIncrement()
            val connection = socket
            if (mode == "SOURCE" && ready && connection != null) {
                if (connection.queueSize() > 32000) {
                    ready = false; socket = null; connection.close(1001, "network backlog"); network = "reconnecting"
                } else {
                    val packet = ByteBuffer.allocate(656).order(ByteOrder.BIG_ENDIAN).put("RG01".toByteArray())
                        .putInt(sequence).putLong(timestamp).put(pcm).array()
                    connection.send(packet.toByteString())
                }
            }
        }
    }
    private fun connectSource() {
        val configuration = GuardRuntime.configuration(this) ?: return
        lastConnect = SystemClock.elapsedRealtime(); attempts++; network = "reconnecting"
        val url = configuration.getString("server") + "/v1/audio/source"
        socket = client.newWebSocket(Request.Builder().url(url).header("Authorization", "Bearer " + configuration.getString("token")).build(),
            object : WebSocketListener() {
                override fun onOpen(webSocket: WebSocket, response: Response) {
                    if (!active || mode != "SOURCE") { webSocket.close(1000, "stopped"); return }
                    webSocket.send(JSONObject().put("type", "source").put("format", "pcm_s16le_16000_mono").put("report", report(true)).toString())
                }
                override fun onMessage(webSocket: WebSocket, text: String) {
                    if (socket !== webSocket) return
                    runCatching {
                        val message = JSONObject(text)
                        when (message.optString("type")) {
                            "ready" -> { ready = true; attempts = 0; network = "online" }
                            "command" -> command(webSocket, message)
                            "ended" -> { ready = false; network = "reconnecting" }
                        }
                    }
                }
                override fun onFailure(webSocket: WebSocket, error: Throwable, response: Response?) {
                    if (socket === webSocket) { socket = null; ready = false; network = "reconnecting" }
                }
                override fun onClosed(webSocket: WebSocket, code: Int, reason: String) {
                    if (socket === webSocket) { socket = null; ready = false; network = "reconnecting" }
                }
            })
    }
    private fun report(capturing: Boolean): JSONObject = JSONObject()
        .put("boot_id", boot).put("capture_session_id", captureSession).put("report_seq", reportSequence.getAndIncrement())
        .put("capture", if (capturing) "CAPTURING" else "STOPPED").put("storage", if (GuardRuntime.lastError.isNotEmpty()) "ERROR" else if (capturing) "WRITING" else "READY")
        .put("media", if (ready && capturing) "STREAMING" else "IDLE").put("microphone", "GRANTED")
        .put("network", if (ready) "ONLINE" else "UNKNOWN").put("frame_age_ms", if (lastFrame > 0) SystemClock.elapsedRealtime() - lastFrame else JSONObject.NULL)
        .put("write_age_ms", if (lastFrame > 0) SystemClock.elapsedRealtime() - lastFrame else JSONObject.NULL)
        .put("observed_at", System.currentTimeMillis() / 1000.0).put("error", if (GuardRuntime.lastError.isEmpty()) JSONObject.NULL else GuardRuntime.lastError.take(240))

    private fun command(webSocket: WebSocket, message: JSONObject) {
        val id = message.getString("command_id")
        fun acknowledge(status: String, failed: String? = null, final: Boolean = false) {
            val ack = JSONObject().put("type", "ack").put("command_id", id).put("status", status)
            if (failed != null) ack.put("failure_reason", failed)
            if (final) ack.put("report", report(active))
            webSocket.send(ack.toString())
        }
        acknowledge("RECEIVED")
        when (message.optString("action")) {
            "QUERY_STATUS", "QUERY_ARCHIVE" -> acknowledge("SUCCEEDED", final = true)
            "STOP_MONITORING" -> {
                acknowledge("EXECUTING")
                stopCommand = id
                stop("remote_stop")
            }
            else -> acknowledge("FAILED", "REQUIRES_LOCAL_RESTART")
        }
    }
    private fun receiveAudio(intent: Intent, archive: AudioArchive?) {
        val server = intent.getStringExtra("server") ?: throw IllegalArgumentException("缺少服务地址")
        GuardRuntime.validateServer(server)
        val id = intent.getStringExtra("device") ?: throw IllegalArgumentException("缺少音源")
        UUID.fromString(id)
        val token = intent.getStringExtra("token") ?: throw IllegalArgumentException("缺少登录")
        val minimum = AudioTrack.getMinBufferSize(16000, AudioFormat.CHANNEL_OUT_MONO, AudioFormat.ENCODING_PCM_16BIT)
        playback = AudioTrack.Builder().setAudioAttributes(AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA)
            .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build())
            .setAudioFormat(AudioFormat.Builder().setSampleRate(16000).setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
                .setEncoding(AudioFormat.ENCODING_PCM_16BIT).build())
            .setBufferSizeInBytes(maxOf(6400, minimum)).setTransferMode(AudioTrack.MODE_STREAM).build()
        playback!!.play(); network = "connecting"
        socket = client.newWebSocket(Request.Builder().url(server.trimEnd('/') + "/v1/audio/listen/" + id)
            .header("Authorization", "Bearer " + token).build(), object : WebSocketListener() {
            override fun onOpen(webSocket: WebSocket, response: Response) { webSocket.send("{\"type\":\"listen\"}") }
            override fun onMessage(webSocket: WebSocket, bytes: ByteString) {
                if (!incoming.offer(bytes.toByteArray())) {
                    GuardRuntime.lastError = "收听排队过长，已结束"; stop("SLOW_LISTENER")
                }
            }
            override fun onMessage(webSocket: WebSocket, text: String) {
                runCatching { val message = JSONObject(text)
                    if (message.optString("type") == "ended") {
                        GuardRuntime.lastError = "音源已结束：" + message.optString("reason").take(160); stop("SOURCE_ENDED")
                    }
                }
            }
            override fun onFailure(webSocket: WebSocket, error: Throwable, response: Response?) {
                GuardRuntime.lastError = "收听连接失败，请检查私网、账号或音源"; stop("NETWORK_INTERRUPTED")
            }
            override fun onClosed(webSocket: WebSocket, code: Int, reason: String) { if (active) stop("NETWORK_INTERRUPTED") }
        })
        var lastSequence = -1L
        while (active) {
            val packet = incoming.poll(1, TimeUnit.SECONDS) ?: continue
            if (packet.size != 656) throw java.io.IOException("音频包长度无效")
            val view = ByteBuffer.wrap(packet).order(ByteOrder.BIG_ENDIAN)
            if (view.int != 0x52473031) throw java.io.IOException("音频格式无效")
            val sequence = view.int.toLong() and 0xffffffffL
            if (lastSequence >= 0 && sequence != lastSequence + 1) throw java.io.IOException("收到音频存在缺口")
            lastSequence = sequence
            val timestamp = view.long
            val pcm = packet.copyOfRange(16, packet.size)
            archive?.append(pcm, timestamp)
            val written = playback!!.write(pcm, 0, pcm.size, AudioTrack.WRITE_BLOCKING)
            if (written != pcm.size) throw java.io.IOException("无法播放收到的音频")
            lastFrame = SystemClock.elapsedRealtime(); frames.addAndGet(320); network = "online"
        }
    }
    @Synchronized fun stop(reason: String) {
        stopReason = reason; active = false
        runCatching { record?.stop() }
    }
    fun snapshot(): Map<String, Any?> = mapOf(
        "mode" to mode, "state" to if (!active) "stopped" else if (lastFrame == 0L) "starting" else if (SystemClock.elapsedRealtime() - lastFrame > 5000) "interrupted" else if (mode == "REMOTE") "listening" else "recording",
        "seconds" to frames.get() / 16000.0,
        "frameAgeMs" to if (lastFrame > 0) SystemClock.elapsedRealtime() - lastFrame else null,
        "network" to network, "saving" to saving, "source" to source)
    private fun finishService() {
        handler.removeCallbacks(tick)
        recordingCallback?.let { manager?.unregisterAudioRecordingCallback(it) }; recordingCallback = null
        if (wakeLock?.isHeld == true) wakeLock?.release()
        wakeLock = null
        stopForeground(STOP_FOREGROUND_REMOVE); stopSelf()
    }
    override fun onDestroy() {
        active = false; runCatching { record?.stop() }; socket?.close(1000, "service stopped")
        handler.removeCallbacks(tick)
        if (wakeLock?.isHeld == true) wakeLock?.release()
        if (GuardRuntime.service === this) GuardRuntime.service = null
        client.dispatcher.executorService.shutdown()
        super.onDestroy()
    }
}
