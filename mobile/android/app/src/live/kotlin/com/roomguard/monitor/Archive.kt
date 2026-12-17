package com.roomguard.monitor

import android.content.ContentValues
import android.content.Context
import android.database.Cursor
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteOpenHelper
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import org.json.JSONObject
import java.io.File
import java.security.KeyStore
import java.security.MessageDigest
import java.util.UUID
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

object Vault {
    private const val ALIAS = "roomguard.local.v1"
    private val key: SecretKey by lazy {
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        (store.getKey(ALIAS, null) as? SecretKey) ?: KeyGenerator.getInstance(
            KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore"
        ).apply {
            init(KeyGenParameterSpec.Builder(ALIAS, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setKeySize(256).setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE).build())
        }.generateKey()
    }

    fun seal(label: String, plain: ByteArray): ByteArray {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, key)
        check(cipher.iv.size == 12)
        cipher.updateAAD(label.toByteArray())
        return cipher.iv + cipher.doFinal(plain)
    }

    fun open(label: String, bytes: ByteArray): ByteArray {
        require(bytes.size >= 28)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, bytes, 0, 12))
        cipher.updateAAD(label.toByteArray())
        return cipher.doFinal(bytes, 12, bytes.size - 12)
    }

    fun prefs(context: Context) = context.getSharedPreferences("roomguard", Context.MODE_PRIVATE)
    private fun space(args: Map<*, *>): String {
        val origin = args["origin"] as String
        require(origin.startsWith("https://"))
        val account = UUID.fromString(args["account"] as String)
        val digest = MessageDigest.getInstance("SHA-256").digest("$origin|$account".toByteArray())
        return Base64.encodeToString(digest, Base64.NO_WRAP or Base64.URL_SAFE)
    }

    fun remember(context: Context, args: Map<*, *>) {
        val label = space(args)
        val binding = args["binding"] as String
        val ciphertext = Base64.encodeToString(seal(label, binding.toByteArray()), Base64.NO_WRAP)
        check(prefs(context).edit().putString(label, ciphertext).commit())
    }

    fun forget(context: Context, args: Map<*, *>) {
        check(prefs(context).edit().remove(space(args)).commit())
    }

    fun binding(context: Context, args: Map<*, *>): String? {
        val label = space(args)
        val saved = prefs(context).getString(label, null) ?: return null
        return String(open(label, Base64.decode(saved, Base64.NO_WRAP)), Charsets.UTF_8)
    }

    fun scope(args: Map<*, *>): String = space(args) + "|" + UUID.fromString(args["device"] as String)

    fun library(owner:String,args:Map<*,*>):String=when(args["kind"]){
        null,"monitor"->owner
        "local"->"$owner/local"
        "copy"->"$owner/copy/${UUID.fromString(args["source"] as String)}"
        else->error("录音来源不明")
    }

    fun verifiedScope(context: Context, args: Map<*, *>): String {
        val binding = JSONObject(checkNotNull(binding(context, args)))
        check(binding.getString("device_id") == args["device"])
        return scope(args)
    }
}

data class Segment(
    val id: String, val scope: String, val session: String,
    val group: Int, val part: Int, val start: Long, val wrapped: ByteArray
) {
    val identity get() = "room-v1|$scope|$session|$id|$group|$part|$start"
    fun end(samples: Int) = start + samples * 1000L / Segmenter.RATE
    fun key() = SecretKeySpec(Vault.open(identity, wrapped), "AES")

    companion object {
        fun from(c: Cursor) = Segment(c.getString(0),c.getString(1),c.getString(2),
            c.getInt(3),c.getInt(4),c.getLong(5),c.getBlob(6))
    }
}

/** 文件先落盘，再发布对应索引。异常退出重开时只救回通过认证的块。 */
class Archive(private val context: Context) : SQLiteOpenHelper(context, "local-audio.db", null, 2) {
    override fun onCreate(db: SQLiteDatabase) {
        db.execSQL("""CREATE TABLE clips(
            id TEXT PRIMARY KEY, scope TEXT NOT NULL, session TEXT NOT NULL, group_no INTEGER NOT NULL,
            part INTEGER NOT NULL, start_ms INTEGER NOT NULL, wrapped BLOB NOT NULL, samples INTEGER NOT NULL DEFAULT 0,
            bytes INTEGER NOT NULL DEFAULT 0, state TEXT NOT NULL DEFAULT 'writing', priming INTEGER NOT NULL DEFAULT 0,
            UNIQUE(session,group_no,part))""")
        db.execSQL("CREATE INDEX by_time ON clips(scope,start_ms)")
    }
    override fun onUpgrade(db: SQLiteDatabase, old: Int, new: Int) {
        check(old==1 && new==2)
        db.execSQL("ALTER TABLE clips ADD COLUMN priming INTEGER NOT NULL DEFAULT 0")
    }

    fun delay(clip:Segment,samples:Int){
        check(samples in 0..8192)
        check(writableDatabase.update("clips",ContentValues().apply{put("priming",samples)},
            "id=? AND scope=?",arrayOf(clip.id,clip.scope))==1)
    }

    private fun file(s: Segment) = File(context.noBackupFilesDir, UUID.fromString(s.id).toString()+".rga")
    fun begin(scope: String, session: String, group: Int, part: Int, start: Long): Pair<Segment, ChunkFile> {
        val key = KeyGenerator.getInstance("AES").apply { init(256) }.generateKey()
        val meta = Segment(UUID.randomUUID().toString(),scope,session,group,part,start,byteArrayOf())
        val clip = meta.copy(wrapped = Vault.seal(meta.identity, key.encoded))
        writableDatabase.insertOrThrow("clips",null,ContentValues().apply {
            put("id",clip.id); put("scope",scope); put("session",session); put("start_ms",start)
            put("group_no",group); put("part",part); put("wrapped",clip.wrapped)
        })
        return clip to ChunkFile(file(clip), key, clip.identity)
    }

    fun index(clip: Segment, samples: Int, state: String = "writing") {
        val values = ContentValues().apply {
            put("samples",samples); put("bytes",file(clip).length()); put("state",state)
        }
        check(writableDatabase.update("clips",values,"id=? AND scope=?",arrayOf(clip.id,clip.scope)) == 1)
    }

    fun publish(clip: Segment, recovery: Boolean = false) {
        val result = ChunkFile.read(file(clip),clip.key(),clip.identity,recovery)
        val state = when {
            result.flag == 0 -> "recovered"
            result.flag == 2 -> "interrupted"
            result.samples == Segmenter.FULL -> "complete"
            else -> "tail"
        }
        index(clip,result.samples,state)
    }

    fun recover(scope: String) {
        val unfinished = mutableListOf<Segment>()
        readableDatabase.rawQuery("SELECT * FROM clips WHERE scope=? AND state='writing'",arrayOf(scope)).use {
            while(it.moveToNext()) unfinished.add(Segment.from(it))
        }
        for(clip in unfinished) {
            try {
                publish(clip,true)
            } catch (_: java.io.IOException) {
                damaged(clip)
            } catch (_: javax.crypto.AEADBadTagException) {
                damaged(clip)
            }
        }
    }

    private fun damaged(clip: Segment) {
        writableDatabase.update("clips",ContentValues().apply {put("state","damaged")},
            "scope=? AND id=?",arrayOf(clip.scope,clip.id))
    }

    fun list(scope: String, from: Long, until: Long): List<Map<String,Any>> {
        require(from < until)
        val result = mutableListOf<Map<String,Any>>()
        readableDatabase.rawQuery("""SELECT * FROM clips WHERE scope=? AND start_ms < CAST(? AS INTEGER)
            AND (start_ms + (samples*1000+15999)/16000 > CAST(? AS INTEGER) OR
            (samples=0 AND start_ms>=CAST(? AS INTEGER))) ORDER BY start_ms DESC, id""",
            arrayOf(scope,until.toString(),from.toString(),from.toString())).use { c ->
            while(c.moveToNext()) {
                val clip=Segment.from(c)
                val count=c.getInt(7)
                result.add(mapOf("id" to clip.id,"group" to clip.group,"part" to clip.part,
                    "session" to clip.session,"start" to clip.start,"end" to clip.end(count),
                    "samples" to count,"bytes" to c.getLong(8),"state" to c.getString(9),"priming" to c.getInt(10)))
            }
        }
        return result
    }

    fun remove(scope:String,id:String){
        val db=writableDatabase
        db.rawQuery("SELECT * FROM clips WHERE scope=? AND id=? AND state!='writing'",arrayOf(scope,id)).use { c->
            check(c.moveToFirst())
            val target=file(Segment.from(c))
            check(!target.exists() || target.delete())
            check(db.delete("clips","scope=? AND id=?",arrayOf(scope,id))==1)
        }
    }

    fun audio(scope: String,id: String): ByteArray {
        readableDatabase.rawQuery("SELECT * FROM clips WHERE scope=? AND id=?",arrayOf(scope,id)).use { c ->
            check(c.moveToFirst())
            val clip=Segment.from(c)
            val state=c.getString(9)
            check(state in setOf("complete","tail","interrupted","recovered"))
            val result=ChunkFile.read(file(clip),clip.key(),clip.identity,state=="recovered")
            check(result.samples==c.getInt(7))
            return result.audio
        }
    }
}
