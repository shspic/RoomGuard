package com.roomguard.monitor

import android.Manifest
import android.app.KeyguardManager
import android.app.NotificationManager
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.SystemClock
import android.provider.Settings
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.UUID
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

class LiveActivity : FlutterActivity() {
    private val io=Executors.newSingleThreadExecutor()
    private val audio=Executors.newSingleThreadExecutor()
    private val decoder=Executors.newSingleThreadExecutor()
    private val remote by lazy {RemoteAudio(applicationContext)}
    @Volatile private var playbackVersion=0L
    @Volatile private var foreground=false
    private var playerId:String?=null
    private var playbackError=false
    private var asking:MethodChannel.Result?=null
    private var signing:MethodChannel.Result?=null
    private var picking:MethodChannel.Result?=null
    private var destination:Uri?=null
    private var exportTarget:Map<*,*>?=null
    private var exportUntil=0L
    private var authorizedAt=0L
    private var authorizedScope:String?=null
    private var deletionTarget:Pair<String,String>?=null
    private val prefs by lazy { Vault.prefs(this) }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger,"com.roomguard.monitor/local")
            .setMethodCallHandler {call,result->
                try { dispatch(call,result) }
                catch(_:Exception){result.error("state","本机状态或授权已变化，请刷新后重试。",null)}
            }
    }

    private fun dispatch(call: MethodCall, result: MethodChannel.Result) {
        val args=call.arguments as? Map<*,*> ?: emptyMap<String,Any>()
        val scope=if(args["device"]==null)null else Vault.scope(args)
        if(args["remote"]==true){
            val owner=Vault.verifiedScope(this,args)
            check(call.method in setOf("options","recover","stop") && args["role"]=="monitor" &&
                Capture.active && !Capture.stopping && Capture.kind=="monitor" &&
                Capture.scope==owner && Capture.session==args["session"])
            if((args["expires"] as Number).toLong()<=System.currentTimeMillis()){
                result.error("expired","命令已过期。",null)
                return
            }
        }
        when(call.method) {
            "status" -> {
                val options=if(scope==null)emptyMap() else Health(this,scope).options()
                val protect=Capture.active && Capture.scope?.let { Health(this,it).flag("protected") }==true
                result.success(Capture.status(scope)+options+remote.status(scope)+mapOf(
                    "playing" to playerId.takeIf{scope!=null && scope==playerOwner},
                    "playbackError" to (playbackError && scope!=null && scope==playerOwner),"stopProtected" to protect))
            }
            "origin" -> result.success(prefs.getString("origin",null))
            "saveOrigin" -> {
                prefs.edit().putString("origin",call.arguments as String).apply()
                result.success(null)
            }
            "installation" -> {
                val id=prefs.getString("installation",null)?:UUID.randomUUID().toString()
                if(prefs.edit().putString("installation",id).commit())result.success(id)
                else result.error("storage","无法保存安装标识。",null)
            }
            "authenticate" -> authenticate(args,scope,result)
            "options" -> {
                val owner=Vault.verifiedScope(this,args)
                val health=Health(this,owner)
                val key=listOf("protected","locked","lockAllowed","quiet","soundAlert").single{args[it] is Boolean}
                val value=args[key] as Boolean
                if(args["remote"]==true){
                    check(Capture.active && !Capture.stopping && Capture.scope==owner &&
                        Capture.session==args["session"] && key=="locked" && value && health.flag("lockAllowed"))
                }else {
                    check(foreground)
                    if(health.flag("locked"))check(key=="locked" && !value)
                    if(health.flag("protected") || key in setOf("protected","locked","lockAllowed")){
                        consume(owner,false)
                    }
                }
                health.set(key,value)
                if(key=="locked" && value){
                    authorizedAt=0
                    destination=null
                    exportTarget=null
                    stopPlayback()
                    audio.execute {runCatching{remote.close(true)}}
                }
                result.success(null)
            }
            "retention","setRetention"->{
                val owner=Vault.verifiedScope(this,args)
                val settings=Health(this,owner)
                check(foreground && !settings.flag("locked"))
                val library=Vault.library(owner,args)
                if(call.method=="retention"){
                    result.success(mapOf("days" to prefs.getInt("$library/days",0),
                        "mib" to prefs.getInt("$library/mib",0)))
                }else{
                    if(settings.flag("protected"))consume(owner,false)
                    val days=args["days"] as Int
                    val mib=args["mib"] as Int
                    check(days in setOf(0,7,30,90) && mib in setOf(0,256,1024,4096))
                    check(prefs.edit().putInt("$library/days",days).putInt("$library/mib",mib).commit())
                    result.success(null)
                }
            }
            "start" -> startHere(args,result)
            "mediaRead" -> try {
                result.success(LiveFrames.read(Vault.scope(args),args["session"] as String))
            } catch(_:Exception) {
                result.error("ended","当前采集会话已停止。",null)
            }
            "mediaDetach" -> {
                LiveFrames.detach(args["session"] as? String)
                result.success(null)
            }
            "recover" -> {
                check(args["remote"]==true && Capture.active && Capture.scope==scope && Capture.session==args["session"] &&
                    Capture.issue==null && Capture.writeIssue!=null && !Capture.stopping)
                Capture.recovery=true
                result.success(null)
            }
            "stop" -> {
                val owner=Capture.scope
                if(args["remote"]==true)check(owner!=null && owner==scope && Capture.kind=="monitor" &&
                    Capture.active && args["session"]==Capture.session)
                else {
                    if(args["session"]!=null)check(args["session"]==Capture.session)
                    if(owner!=null && Health(this,owner).flag("protected"))consume(owner,false)
                }
                val done=Capture.done
                Capture.stopping=true
                io.execute {
                    val stopped=done.await(15,TimeUnit.SECONDS)
                    runOnUiThread {
                        if(!stopped)result.error("pending","仍在等待停止与封存。",null)
                        else if(Capture.writeIssue!=null)result.error("write","录音已停止，存档曾中断，请核对录音。",null)
                        else result.success(null)
                    }
                }
            }
            "listenStart","listenData","listenEnd","saveEnd" -> {
                val owner=checkNotNull(scope)
                audio.execute {
                    try {
                        if(call.method=="listenStart"){
                            check(foreground && owner==Vault.verifiedScope(this,args) && remote.session==null &&
                                !Health(this,owner).flag("locked") && args["role"]=="controller" &&
                                (args["role_version"] as Number).toLong()>=0 &&
                                (!Capture.active || Capture.scope==owner && Capture.kind=="local"))
                            remote.start(owner,args)
                        } else if(remote.session==args["session"]){
                            when(call.method){
                                "listenData"->{check(foreground);remote.frame(owner,args)}
                                "saveEnd"->remote.seal(args["gap"]==true)
                                else ->remote.close(args["gap"]==true)
                            }
                        } else check(call.method!="listenData")
                        result.success(null)
                    } catch(_:Exception){
                        result.error("playback","无法继续播放或封存，请核对本机音频和空间。",null)
                    }
                }
            }
            "stopPlayback" -> { stopPlayback(); result.success(null) }
            "settings" -> {
                startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS,Uri.parse("package:$packageName")))
                result.success(null)
            }
            "pickExport" -> {
                check(foreground && picking==null && !Health(this,Vault.verifiedScope(this,args)).flag("locked"))
                destination=null
                exportTarget=args
                picking=result
                try {
                    startActivityForResult(Intent(Intent.ACTION_CREATE_DOCUMENT).apply{
                        addCategory(Intent.CATEGORY_OPENABLE)
                        type="audio/wav"
                        putExtra(Intent.EXTRA_TITLE,"RoomGuard-${System.currentTimeMillis()}.wav")
                    },83)
                }catch(e:Exception){picking=null;throw e}
            }
            "play","export","readRange" -> render(call.method,args,result)
            "binding","remember","forget","clips","delete","events","eventsAck" -> {
                if(call.method=="delete"){
                    check(foreground)
                    consume(checkNotNull(scope),true,args)
                }
                io.execute {
                    try {
                        val response:Any?=when(call.method){
                            "binding" -> Vault.binding(this,args)
                            "remember" -> {Vault.remember(this,args);null}
                            "forget" -> {Vault.forget(this,args);null}
                            else -> {
                                val owner=Vault.verifiedScope(this,args)
                                when(call.method){
                                    "events"->EventQueue(this).use{it.batch(owner)}
                                    "eventsAck"->{EventQueue(this).use{it.acknowledged(owner,args["ids"] as List<*>)};null}
                                    else->{
                                        check(!Health(this,owner).flag("locked"))
                                        val library=Vault.library(owner,args)
                                        Archive(this).use {db->
                                            if(call.method=="clips"){
                                                if(!Capture.active && remote.session==null)db.recover(library)
                                                db.list(library,(args["from"] as Number).toLong(),(args["until"] as Number).toLong())
                                            }else {db.remove(library,args["id"] as String);null}
                                        }
                                    }
                                }
                            }
                        }
                        result.success(response)
                    } catch(_:Exception){
                        result.error("storage","无法验证本机凭据或读取文件，请核对配对和存储。",null)
                    }
                }
            }
            else -> result.notImplemented()
        }
    }

    private fun render(method:String,args:Map<*,*>,result:MethodChannel.Result){
        check(foreground && (method!="play" || !Capture.active && remote.session==null))
        if(method=="readRange")check(args["id"] is String)
        val uri=if(method=="export"){
            val target=destination
            destination=null
            check(exportTarget==args && SystemClock.elapsedRealtime()<exportUntil)
            exportTarget=null
            checkNotNull(target)
        }else null
        stopPlayback()
        val version=playbackVersion
        val id=args["id"] as? String ?: "range"
        if(method=="play"){playerId=id;playerOwner=Vault.scope(args)}
        decoder.execute {
            var responded=false
            try{
                val owner=Vault.verifiedScope(this,args)
                val health=Health(this,owner)
                val live={foreground && playbackVersion==version && !health.flag("locked")}
                check(live())
                Archive(this).use { db->
                    val range=RangeAudio(db,Vault.library(owner,args),args)
                    when(method){
                        "play"->{
                            val output=outputTrack()
                            try {
                                result.success(null)
                                responded=true
                                range.play(output,live)
                            }finally{output.release()}
                        }
                        "readRange"->result.success(range.bytes(live))
                        else->{
                            checkNotNull(contentResolver.openOutputStream(checkNotNull(uri),"wt")).buffered().use {
                                range.export(it,live)
                            }
                            result.success(null)
                        }
                    }
                }
            } catch(_:Exception){
                if(responded)runOnUiThread {if(version==playbackVersion)playbackError=true}
                else result.error("archive","录音读取、解码或导出中断。请核对配对、文件和目标空间。",null)
            } finally {runOnUiThread{if(version==playbackVersion)playerId=null}}
        }
    }

    @Suppress("DEPRECATION")
    private fun authenticate(args:Map<*,*>,scope:String?,result:MethodChannel.Result){
        check(foreground && signing==null)
        authorizedAt=0
        val reason=args["reason"] as String
        val keyguard=getSystemService(KeyguardManager::class.java)
        val intent=keyguard.createConfirmDeviceCredentialIntent("RoomGuard",reason)
        if(intent==null){
            result.error("lock","请先在系统设置安全锁屏口令。",null)
            return
        }
        authorizedScope=if(reason=="停止本机录音")Capture.scope else scope
        deletionTarget=if(reason=="删除录音")target(args) else null
        signing=result
        try {startActivityForResult(intent,82)}
        catch(e:Exception){signing=null;throw e}
    }

    private fun target(args:Map<*,*>)=Vault.library(Vault.verifiedScope(this,args),args) to
        UUID.fromString(args["id"] as String).toString()

    private fun consume(owner:String,delete:Boolean,args:Map<*,*>?=null){
        val at=authorizedAt
        authorizedAt=0
        check(at>0 && SystemClock.elapsedRealtime()-at<30000 && authorizedScope==owner &&
            deletionTarget==(if(delete)target(checkNotNull(args)) else null))
    }

    override fun onActivityResult(requestCode:Int,resultCode:Int,data:Intent?){
        super.onActivityResult(requestCode,resultCode,data)
        when(requestCode){
            82->{
                val ok=resultCode==RESULT_OK && signing!=null
                if(ok)authorizedAt=SystemClock.elapsedRealtime()
                signing?.success(ok)
                signing=null
            }
            83->{
                destination=if(resultCode==RESULT_OK && picking!=null && exportTarget!=null)
                    data?.data?.takeIf{it.scheme=="content"} else null
                exportUntil=SystemClock.elapsedRealtime()+60000
                picking?.success(destination!=null)
                picking=null
            }
        }
    }

    private fun startHere(args: Map<*,*>, result: MethodChannel.Result) {
        if(!foreground || Capture.active || asking!=null || playerId!=null){
            result.error("state","请在本机前台停止已有任务后再试。",null)
            return
        }
        val permissions=mutableListOf(Manifest.permission.RECORD_AUDIO)
        if(Build.VERSION.SDK_INT>=33)permissions.add(Manifest.permission.POST_NOTIFICATIONS)
        val missing=permissions.filter{ checkSelfPermission(it)!=PackageManager.PERMISSION_GRANTED }
        if(missing.isNotEmpty()){
            asking=result
            requestPermissions(missing.toTypedArray(),81)
            return
        }
        val notifications=getSystemService(NotificationManager::class.java)
        val muted=Build.VERSION.SDK_INT>=26 &&
            notifications.getNotificationChannel("roomguard.recording")?.importance==NotificationManager.IMPORTANCE_NONE
        if(!notifications.areNotificationsEnabled() || muted){
            result.error("notification","请在系统中允许显示监测通知和停止入口。",null)
            return
        }
        try {
            val owner=Vault.verifiedScope(this,args)
            check(!Health(this,owner).flag("locked"))
            val mode=args["kind"] as? String ?: "monitor"
            check(mode in setOf("local","monitor"))
            check(args["role"]==(if(mode=="local")"controller" else "monitor") &&
                (args["role_version"] as Number).toLong()>=0 &&
                (remote.session==null || mode=="local" && remote.belongsTo(owner)))
            Capture.prepare(owner,mode)
            val intent=Intent(this,RecorderService::class.java).setAction("LOCAL_START")
            try {
                if(Build.VERSION.SDK_INT>=26)startForegroundService(intent) else startService(intent)
                result.success(null)
            } catch(e:Exception){
                Capture.issue="interrupted"
                Capture.ended()
                throw e
            }
        } catch(_:Exception) {
            result.error("start","无法启动，请核对本机配对、权限与前台状态。",null)
        }
    }

    override fun onRequestPermissionsResult(requestCode:Int, permissions:Array<out String>, grantResults:IntArray) {
        super.onRequestPermissionsResult(requestCode,permissions,grantResults)
        if(requestCode==81){
            val granted=grantResults.isNotEmpty()&&grantResults.all{it==PackageManager.PERMISSION_GRANTED}
            val text=if(granted)"已授权，请在本机再次确认开始录音。" else "权限不足，未开始采集。可在系统设置重新授权。"
            asking?.error("permission",text,null)
            asking=null
        }
    }

    private var playerOwner:String?=null
    private fun stopPlayback(){
        playbackVersion++
        playerId=null
        playerOwner=null
        playbackError=false
    }

    override fun onResume(){super.onResume();foreground=true}
    override fun onPause(){
        foreground=false
        stopPlayback()
        audio.execute { runCatching { remote.close(true) } }
        super.onPause()
    }
    override fun onDestroy(){
        for(result in listOf(asking,signing,picking))result?.error("cancelled","授权已中断，请回到应用核对。",null)
        asking=null;signing=null;picking=null
        stopPlayback()
        audio.shutdown()
        decoder.shutdown()
        io.shutdown()
        super.onDestroy()
    }
}
