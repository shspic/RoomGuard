package com.roomguard.monitor

import android.Manifest
import android.app.*
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.database.sqlite.SQLiteFullException
import android.media.AudioDeviceInfo
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.AudioRouting
import android.media.MediaRecorder
import android.os.Build
import android.os.PowerManager
import android.os.SystemClock
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.UUID
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

/** 仅代表这个进程观察到的本机任务，不从登录、网络重连或系统重建启动。 */
object Capture {
    @Volatile var session: String? = null
    @Volatile var scope: String? = null
    @Volatile var active = false
    @Volatile var stopping = false
    @Volatile var input: Long? = null
    @Volatile var reliable: Long? = null
    @Volatile var issue: String? = null
    @Volatile var writeIssue: String? = null
    @Volatile var silent=false
    @Volatile var alertFailed=false
    @Volatile var kind="monitor"
    @Volatile var recovery=false
    @Volatile var began=0L
    @Volatile var done = CountDownLatch(0)

    @Synchronized fun prepare(owner: String,mode:String) {
        check(!active)
        session=UUID.randomUUID().toString()
        scope=owner
        kind=mode
        silent=false
        alertFailed=false
        recovery=false
        began=System.currentTimeMillis()
        issue=null
        writeIssue=null
        input=null
        reliable=null
        stopping=false
        done=CountDownLatch(1)
        active=true
    }

    @Synchronized fun ended(){
        active=false
        LiveFrames.detach(session)
        done.countDown()
    }

    fun status(owner: String?): Map<String,Any?> {
        if(owner==null || (owner!=scope && active)) return mapOf("active" to active,"mine" to false)
        if(owner!=scope)return mapOf("active" to false,"mine" to false,"capture" to "stopped","writing" to "stopped")
        val now=System.currentTimeMillis()
        val capture=issue ?: when {
            !active -> "stopped"
            stopping || input==null -> "unknown"
            now < (input?:0L) -> "unknown"
            now-(input?:0L)>5000 -> "interrupted"
            else -> "capturing"
        }
        val writing=writeIssue ?: when {
            !active -> "stopped"
            stopping || issue!=null -> "unknown"
            reliable==null -> if(now-began>10000)"failed" else "unknown"
            now < (reliable?:0L) -> "unknown"
            now-(reliable?:0L)>10000 -> "failed"
            else -> "writing"
        }
        return mapOf("active" to active,"mine" to true,"capture" to capture,"writing" to writing,
            "session" to session,"kind" to kind,"silent" to silent,"alertFailed" to alertFailed,
            "input" to input,"reliable" to reliable?.takeIf { it<=now },"stopping" to (active && stopping))
    }
}

/** 只接受当前采集会话的拉取，不打开麦克风，不读取磁盘。读端落后时丢旧帧。 */
object LiveFrames {
    private val queue=ArrayBlockingQueue<Pair<Long, ByteArray>>(5)
    @Volatile private var subscribed: String?=null
    private var lastPoll=0L

    @Synchronized fun read(owner: String, session: String): ByteArray? {
        check(Capture.active && !Capture.stopping && Capture.kind=="monitor" &&
            Capture.scope==owner && Capture.session==session)
        if(Capture.issue!=null)return null
        val now=SystemClock.elapsedRealtime()
        if(subscribed!=session || now-lastPoll>500)queue.clear()
        subscribed=session
        lastPoll=now
        while(true){
            val next=queue.poll()?:return null
            if(now-next.first<=500)return next.second
        }
    }

    @Synchronized fun detach(session: String?){
        if(subscribed==session){
            subscribed=null
            queue.clear()
        }
    }

    @Synchronized fun offer(data: ShortArray,count: Int,seq:Int,at:Long,offset:Long){
        val now=SystemClock.elapsedRealtime()
        if(subscribed==null || subscribed!=Capture.session || now-lastPoll>500)return
        val frame=ByteBuffer.allocate(24+count*2)
        frame.putInt(0x52473031).putInt(seq).putLong(at).putLong(offset)
        frame.order(ByteOrder.LITTLE_ENDIAN).asShortBuffer().put(data,0,count)
        if(queue.remainingCapacity()==0)queue.poll()
        queue.offer(now to frame.array())
    }
}

class RecorderService : Service() {
    private val channel="roomguard.recording"
    private val notifications by lazy { getSystemService(NotificationManager::class.java) }
    @Volatile private var worker: Thread? = null
    private var wake: PowerManager.WakeLock?=null
    override fun onBind(intent: Intent?)=null

    private fun notification(text: String): Notification {
        val flags=PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        val open=PendingIntent.getActivity(this,0,Intent(this,LiveActivity::class.java),flags)
        val stop=PendingIntent.getService(this,1,Intent(this,RecorderService::class.java).setAction("STOP"),flags)
        val builder=if(Build.VERSION.SDK_INT>=26) Notification.Builder(this,channel) else Notification.Builder(this)
        if(Build.VERSION.SDK_INT>=31) builder.setForegroundServiceBehavior(Notification.FOREGROUND_SERVICE_IMMEDIATE)
        if(Capture.scope?.let { Health(this,it).flag("quiet") }==true)builder.setSound(null).setVibrate(null)
        return builder.setSmallIcon(R.drawable.roomguard).setOngoing(true).setOnlyAlertOnce(true)
            .setVisibility(Notification.VISIBILITY_PUBLIC).setContentIntent(open)
            .setContentTitle("RoomGuard · 本机麦克风").setContentText(text)
            .addAction(Notification.Action.Builder(null,if(Capture.kind=="local")"停止录音" else "停止监测",stop).build()).build()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if(intent?.action=="STOP") {
            Capture.stopping=true
            if(worker==null){
                if(Capture.active)Capture.ended()
                stopSelf()
            }
            return START_NOT_STICKY
        }
        if(worker!=null)return START_NOT_STICKY
        val owner=Capture.scope
        if(intent?.action!="LOCAL_START" || owner==null || !Capture.active || Capture.stopping) {
            if(Capture.active)Capture.ended()
            stopSelf()
            return START_NOT_STICKY
        }
        try {
            if(Build.VERSION.SDK_INT>=26)notifications.createNotificationChannel(
                NotificationChannel(channel,"本机监测与停止",NotificationManager.IMPORTANCE_LOW))
            val notice=notification("正在启动，请在本机核对采集和写入")
            if(Build.VERSION.SDK_INT>=30)startForeground(18,notice,ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE)
            else startForeground(18,notice)
            wake=getSystemService(PowerManager::class.java)
                .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK,"RoomGuard:LocalAudio").apply { acquire() }
            worker=Thread({capture(owner)},"RoomGuard-input").also { it.start() }
        } catch(e:Exception) {
            Capture.issue=if(e is SecurityException)"permission_required" else "interrupted"
            release()
        }
        return START_NOT_STICKY
    }

    private val audio by lazy { getSystemService(AudioManager::class.java) }

    private fun monitorInput(mic: AudioRecord): Boolean {
        if(audio.isMicrophoneMute)return false
        if(Build.VERSION.SDK_INT>=29 && mic.activeRecordingConfiguration?.isClientSilenced!=false)return false
        val routes=if(Build.VERSION.SDK_INT>=36)mic.routedDevices else listOfNotNull(mic.routedDevice)
        return routes.isNotEmpty() && routes.all { it.isSource && it.type==AudioDeviceInfo.TYPE_BUILTIN_MIC }
    }

    private fun capture(owner: String) {
        var queue=ArrayBlockingQueue<ShortArray>(80)
        val end=ShortArray(0)
        val pause=ShortArray(0)
        val health=Health(this,owner)
        val archiveScope=if(Capture.kind=="monitor")owner else "$owner/local"
        var alarms:Alerts?=null
        var writer: Thread?=null
        var mic: AudioRecord?=null
        val monitor=Capture.kind=="monitor"
        val rerouted=AtomicBoolean()
        val onRoute=AudioRouting.OnRoutingChangedListener { rerouted.set(true) }
        try {
            val minimum=AudioRecord.getMinBufferSize(Segmenter.RATE,AudioFormat.CHANNEL_IN_MONO,AudioFormat.ENCODING_PCM_16BIT)
            check(minimum>0)
            mic=AudioRecord(MediaRecorder.AudioSource.MIC,Segmenter.RATE,AudioFormat.CHANNEL_IN_MONO,
                AudioFormat.ENCODING_PCM_16BIT,maxOf(minimum*2,Segmenter.RATE*2))
            check(mic.state==AudioRecord.STATE_INITIALIZED)
            if(monitor){
                val internal=audio.getDevices(AudioManager.GET_DEVICES_INPUTS)
                    .firstOrNull { it.isSource && it.type==AudioDeviceInfo.TYPE_BUILTIN_MIC }
                if(internal!=null)mic.setPreferredDevice(internal)
                mic.addOnRoutingChangedListener(onRoute,android.os.Handler(mainLooper))
            }
            mic.startRecording()
            check(mic.recordingState==AudioRecord.RECORDSTATE_RECORDING)
            health.mark(Capture.began)
            if(Capture.kind=="monitor")alarms=Alerts(this,owner,health)
            var last=SystemClock.elapsedRealtime()
            var checkedAt=last
            var seq=0
            var offset=0L
            var draining=monitor
            while(!Capture.stopping){
                if(checkSelfPermission(Manifest.permission.RECORD_AUDIO)!=PackageManager.PERMISSION_GRANTED)
                    throw SecurityException()
                val allowed=if(monitor)monitorInput(mic)
                    else Build.VERSION.SDK_INT<29 || mic.activeRecordingConfiguration?.isClientSilenced!=true
                val data=ShortArray(1600)
                val count=mic.read(data,0,data.size,AudioRecord.READ_NON_BLOCKING)
                check(count>=0 && mic.recordingState==AudioRecord.RECORDSTATE_RECORDING)
                if(Capture.stopping)break
                // 首选设备不保证实际路由。读前后均核实，丢弃切换中的整帧和恢复时积压的旧样本。
                if(!allowed || (monitor && (!monitorInput(mic) || rerouted.getAndSet(false)))){
                    draining=monitor
                    if(Capture.issue==null){
                        Capture.issue="interrupted"
                        Capture.silent=false
                        LiveFrames.detach(Capture.session)
                        if(writer!=null && !queue.offer(pause))failed("failed")
                        offset+=Segmenter.RATE
                        val text=if(monitor)"内置麦克风不可用，已暂停存档与传输，等待恢复" else "系统暂停输入，等待原会话恢复"
                        runCatching { notifications.notify(18,notification(text)) }
                    }
                    last=SystemClock.elapsedRealtime()
                    Thread.sleep(60)
                    continue
                }
                if(draining){
                    if(count>0)continue
                    draining=false
                }
                if(count==0){
                    check(SystemClock.elapsedRealtime()-last<5000)
                    Thread.sleep(75)
                    continue
                }
                last=SystemClock.elapsedRealtime()
                val now=System.currentTimeMillis()
                if(last-checkedAt>=5000){
                    health.mark(Capture.reliable ?: Capture.began)
                    checkedAt=last
                }
                if(Capture.issue=="interrupted"){
                    if(writer!=null)writer.join()
                    queue=ArrayBlockingQueue(80)
                    writer=null
                    notified=false
                    Capture.issue=null
                }
                if(Capture.recovery && writer?.isAlive!=true){
                    Capture.recovery=false
                    Capture.writeIssue=null
                    queue=ArrayBlockingQueue(80)
                    writer=null
                    notified=false
                }
                Capture.input=now
                Capture.silent=(0 until count).all { data[it].toInt()==0 }
                if(writer==null && Capture.writeIssue==null) {
                    val start=now-count*1000L/Segmenter.RATE
                    val inputs=queue
                    writer=Thread({archive(archiveScope,start,inputs,end,pause)},"RoomGuard-archive").also{it.start()}
                }
                val samples=if(count==data.size)data else data.copyOf(count)
                if(Capture.writeIssue==null && !queue.offer(samples)){
                    // 写入滞后时切断本段，避免把跨缺口的样本拼在一起。
                    failed("failed")
                }
                LiveFrames.offer(data,count,++seq,now-count*1000L/Segmenter.RATE,offset)
                alarms?.offer(now-count*1000L/Segmenter.RATE,samples)
                offset+=count
            }
        } catch(e:Exception) {
            Capture.issue=if(e is SecurityException)"permission_required" else "interrupted"
        } finally {
            Capture.stopping=true
            if(monitor)runCatching {mic?.removeOnRoutingChangedListener(onRoute)}
            runCatching {mic?.stop()}
            runCatching {mic?.release()}
            alarms?.finish()
            if(writer!=null){
                while(writer.isAlive && !queue.offer(end,100,TimeUnit.MILLISECONDS)) { /* 等待已收样本入库 */ }
                writer.join()
            }
            health.finish(Capture.issue==null && Capture.writeIssue==null)
            android.os.Handler(mainLooper).post { release() }
        }
    }

    private fun archive(owner: String, start: Long, queue: ArrayBlockingQueue<ShortArray>, end: ShortArray,pause:ShortArray) {
        try {
            Archive(this).use { db ->
                db.recover(owner)
                AacSink(db,owner){Capture.reliable=it}.use { sink ->
                    val parts=Segmenter(start,sink)
                    var paused=false
                    while(true){
                        // 队列溢出后也要及时封存缺口前的有效样本，不能一直等待用户停止。
                        val data=queue.poll(200,TimeUnit.MILLISECONDS)
                        if(data==null){
                            if(Capture.writeIssue!=null)break
                            continue
                        }
                        if(data===end)break
                        if(data===pause){paused=true;break}
                        parts.accept(data,data.size)
                        if(Capture.issue==null && Capture.writeIssue==null && Capture.reliable!=null && !notified) {
                            notified=true
                            runCatching {notifications.notify(18,notification(if(Capture.kind=="local")"仅录本机声音" else "正在监测，录音保存在本机"))}
                        }
                    }
                    parts.finish(paused || Capture.issue!=null || Capture.writeIssue!=null)
                }
            }
        } catch(e:Exception) {
            val full=e is SQLiteFullException || e.message?.contains("ENOSPC")==true || filesDir.usableSpace<1048576
            failed(if(full)"storage_full" else "failed")
        }
    }

    private var notified=false
    private fun failed(reason:String){
        Capture.writeIssue=reason
        runCatching {notifications.notify(18,notification("存档中断，请停止并检查本机剩余空间"))}
    }

    private fun release() {
        if(wake?.isHeld==true)wake?.release()
        wake=null
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf()
        Capture.ended()
    }
    override fun onDestroy() {
        Capture.stopping=true
        super.onDestroy()
    }
}
