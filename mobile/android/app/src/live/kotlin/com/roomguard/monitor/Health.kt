package com.roomguard.monitor

import android.content.ContentValues
import android.content.Context
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteOpenHelper
import java.util.UUID
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.TimeUnit

/** 配置与上次意外退出的线索按安装、服务、账号和设备隔离。 */
class Health(private val context: Context, private val owner: String) {
    private val prefs=Vault.prefs(context)
    fun flag(key:String)=prefs.getBoolean("$owner/$key",false)
    fun set(key:String,value:Boolean) {
        check(prefs.edit().putBoolean("$owner/$key",value).commit())
    }
    fun mark(at:Long)=prefs.edit().putLong("$owner/task",at).apply()
    fun finish(normal:Boolean){
        if(normal)prefs.edit().remove("$owner/task").apply()
    }
    fun options():Map<String,Any?> {
        val last=prefs.getLong("$owner/task",0)
        return mapOf("quiet" to flag("quiet"),"lockAllowed" to flag("lockAllowed"),
            "locked" to flag("locked"),"protected" to flag("protected"),
            "soundAlert" to flag("soundAlert"), "unknownSince" to last.takeIf{it>0 && !Capture.active})
    }
}

/** 独立小库只保存事件元数据。服务确认后按本批编号清除待同步记录。 */
class EventQueue(context:Context):SQLiteOpenHelper(context,"unreported.db",null,1) {
    override fun onCreate(db:SQLiteDatabase){
        db.execSQL("CREATE TABLE events(owner TEXT,id TEXT PRIMARY KEY,kind TEXT,at INTEGER,confidence REAL)")
        db.execSQL("CREATE INDEX by_owner ON events(owner,at)")
    }
    override fun onUpgrade(db:SQLiteDatabase,old:Int,new:Int)=error("事件队列需要迁移")
    fun add(owner:String,kind:String,at:Long,confidence:Double) {
        writableDatabase.insertOrThrow("events",null,ContentValues().apply{
            put("owner",owner);put("id",UUID.randomUUID().toString())
            put("kind",kind);put("at",at);put("confidence",confidence)
        })
    }
    fun batch(owner:String):List<Map<String,Any>>{
        val events=mutableListOf<Map<String,Any>>()
        readableDatabase.rawQuery("SELECT id,kind,at,confidence FROM events WHERE owner=? ORDER BY at LIMIT 50",arrayOf(owner)).use {
            while(it.moveToNext())events.add(mapOf("id" to it.getString(0),"kind" to it.getString(1),
                "at" to it.getLong(2),"confidence" to it.getDouble(3)))
        }
        return events
    }
    fun acknowledged(owner:String,ids:List<*>){
        require(ids.size<=50)
        val db=writableDatabase
        db.beginTransaction()
        try {
            for(id in ids)db.delete("events","owner=? AND id=?",arrayOf(owner,id as String))
            db.setTransactionSuccessful()
        } finally { db.endTransaction() }
    }
}

/** 检测线程失效或积压时保留采集与写入，另报告警故障。 */
class Alerts(context:Context,owner:String,private val health:Health) {
    private val queue=ArrayBlockingQueue<Pair<Long,ShortArray>>(24)
    @Volatile private var closed=false
    private val worker=Thread({
        try {
            EventQueue(context).use { db ->
                val emit=SoundDetector.Event{kind,at,confidence-> db.add(owner,kind,at,confidence)}
                var detector=SoundDetector(emit)
                while(!closed || queue.isNotEmpty()){
                    val frame=queue.poll(200,TimeUnit.MILLISECONDS)
                    if(frame==null || !health.flag("soundAlert")){
                        detector=SoundDetector(emit)
                        continue
                    }
                    detector.accept(frame.second,frame.second.size,frame.first)
                }
            }
        } catch(_:Exception){Capture.alertFailed=true}
    },"RoomGuard-alerts").apply { start() }

    fun offer(at:Long,data:ShortArray){
        if(health.flag("soundAlert") && !queue.offer(at to data))Capture.alertFailed=true
    }
    fun finish(){closed=true;worker.join(1500)}
}
