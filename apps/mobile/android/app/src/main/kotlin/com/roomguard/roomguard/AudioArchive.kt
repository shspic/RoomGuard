package com.roomguard.roomguard

import android.content.ContentValues
import android.content.Context
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteOpenHelper
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import java.io.*
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.security.KeyStore
import java.security.MessageDigest
import android.util.Base64
import org.json.JSONArray
import java.util.UUID
import java.util.zip.GZIPInputStream
import java.util.zip.GZIPOutputStream
import javax.crypto.Cipher
import javax.crypto.CipherOutputStream
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.Mac
import javax.crypto.spec.GCMParameterSpec

object GuardKeys {
    fun key(alias: String): SecretKey {
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        val existing = store.getKey(alias, null) as? SecretKey
        if (existing != null) return existing
        val generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
        generator.init(KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM).setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE).build())
        return generator.generateKey()
    }
    fun metadata(row: Map<String, Any?>): ByteArray {
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        val alias = "roomguard-index-authentication"
        val key = store.getKey(alias, null) as? SecretKey ?: KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_HMAC_SHA256, "AndroidKeyStore").run {
            init(KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_SIGN or KeyProperties.PURPOSE_VERIFY)
                .setDigests(KeyProperties.DIGEST_SHA256).build()); generateKey()
        }
        val fields = listOf("id", "session", "source", "mode", "started", "part", "frames", "state", "reason", "bytes")
        val message = JSONArray(fields.map { row[it] }).toString().toByteArray()
        return Mac.getInstance("HmacSHA256").run { init(key); doFinal(message) }
    }
}

class AudioIndex(context: Context) : SQLiteOpenHelper(context, "roomguard-audio.db", null, 2) {
    override fun onCreate(db: SQLiteDatabase) {
        db.execSQL("CREATE TABLE segments(id TEXT PRIMARY KEY,session TEXT,source TEXT,mode TEXT,started INTEGER,part INTEGER,frames INTEGER,state TEXT,reason TEXT,bytes INTEGER,mac TEXT)")
        db.execSQL("CREATE TABLE events(at INTEGER,reason TEXT)")
    }
    override fun onUpgrade(db: SQLiteDatabase, oldVersion: Int, newVersion: Int) {
        if (oldVersion < 2) db.execSQL("ALTER TABLE segments ADD COLUMN mac TEXT")
    }
    fun recover() {
        writableDatabase.execSQL("UPDATE segments SET state='interrupted',reason='PROCESS_ENDED' WHERE state='writing'")
    }
    fun event(reason: String) {
        val values = ContentValues().apply { put("at", System.currentTimeMillis()); put("reason", reason.take(240)) }
        writableDatabase.insertOrThrow("events", null, values)
    }
    fun rows(): List<Map<String, Any?>> {
        val result = mutableListOf<Map<String, Any?>>()
        readableDatabase.rawQuery("SELECT * FROM segments ORDER BY started DESC LIMIT 200", null).use { cursor ->
            while (cursor.moveToNext()) {
                val row = mutableMapOf<String, Any?>()
                for (i in 0 until cursor.columnCount) row[cursor.getColumnName(i)] =
                    if (cursor.getType(i) == android.database.Cursor.FIELD_TYPE_INTEGER) cursor.getLong(i) else cursor.getString(i)
                if (row["state"] in listOf("sealed", "partial")) {
                    val valid = runCatching { MessageDigest.isEqual(GuardKeys.metadata(row), Base64.decode(row["mac"] as? String ?: "", Base64.NO_WRAP)) }.getOrDefault(false)
                    if (!valid) { row["state"] = "corrupt"; row["source"] = "索引认证失败"; row["frames"] = 0L }
                }
                val frames = (row["frames"] as? Number)?.toLong() ?: 0L
                row["seconds"] = frames / 16000.0
                row["group"] = ((row["part"] as? Number)?.toInt() ?: 0) / 12 + 1
                result.add(row)
            }
        }
        return result
    }
    fun find(id: String): Map<String, Any?> = rows().firstOrNull { it["id"] == id }
        ?: throw IOException("录音不存在或不在最近索引中")
}

class AudioArchive(private val context: Context, private val index: AudioIndex,
                   private val source: String, private val mode: String) {
    private val session = UUID.randomUUID().toString()
    private val directory = File(context.noBackupFilesDir, "recordings").apply { mkdirs() }
    private var part = 0
    private var id = ""
    private var started = 0L
    private var frames = 0L
    private var stream: GZIPOutputStream? = null
    private var temporary: File? = null
    private fun aad(): ByteArray = listOf(id, session, source, mode, started.toString(), part.toString()).joinToString("|").toByteArray()

    private fun open(timestamp: Long) {
        if (directory.usableSpace < 30L * 1024 * 1024) throw IOException("本机空间不足 30 MB")
        id = UUID.randomUUID().toString(); started = timestamp; frames = 0
        val values = ContentValues().apply {
            put("id", id); put("session", session); put("source", source); put("mode", mode)
            put("started", started); put("part", part); put("frames", 0); put("state", "writing")
            put("reason", ""); put("bytes", 0)
        }
        index.writableDatabase.insertOrThrow("segments", null, values)
        val file = File(directory, id + ".part"); temporary = file
        var raw: OutputStream? = null
        try {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding").apply {
            init(Cipher.ENCRYPT_MODE, GuardKeys.key("roomguard-recordings")); updateAAD(aad())
        }
        val output = BufferedOutputStream(FileOutputStream(file), 32768)
        raw = output
        output.write("RGAC1".toByteArray()); output.write(cipher.iv)
        stream = GZIPOutputStream(CipherOutputStream(output, cipher), 32768)
        } catch (error: Exception) {
            runCatching { raw?.close() }
            val failed = ContentValues().apply { put("state", "failed"); put("reason", "OPEN_FAILED") }
            index.writableDatabase.update("segments", failed, "id=?", arrayOf(id))
            throw error
        }
    }

    fun append(pcm: ByteArray, timestamp: Long) {
        if (pcm.size % 2 != 0) throw IOException("PCM 帧未对齐")
        var offset = 0
        while (offset < pcm.size) {
            if (stream == null) open(timestamp + offset / 32)
            val count = minOf(pcm.size - offset, ((4800000L - frames) * 2).toInt())
            try {
                stream!!.write(pcm, offset, count); frames += count / 2; offset += count
                if (frames == 4800000L) seal("five_minutes")
            } catch (error: Exception) {
                val current = stream; stream = null
                runCatching { current?.close() }
                val values = ContentValues().apply { put("state", "failed"); put("reason", "WRITE_FAILED"); put("frames", frames) }
                index.writableDatabase.update("segments", values, "id=?", arrayOf(id))
                throw error
            }
        }
    }

    fun seal(reason: String) {
        val current = stream ?: return
        stream = null
        try {
            current.close()
            val complete = File(directory, id + ".rgac")
            if (!temporary!!.renameTo(complete)) throw IOException("无法封存录音文件")
            val values = ContentValues().apply {
                put("state", if (frames == 4800000L) "sealed" else "partial")
                put("reason", reason.take(240)); put("frames", frames); put("bytes", complete.length())
            }
            val fields = mutableMapOf<String, Any?>()
            values.keySet().forEach { fields[it] = values.get(it) }
            fields.putAll(mapOf("id" to id, "session" to session, "source" to source,
                "mode" to mode, "started" to started, "part" to part))
            values.put("mac", Base64.encodeToString(GuardKeys.metadata(fields), Base64.NO_WRAP))
            index.writableDatabase.update("segments", values, "id=?", arrayOf(id))
            part++
        } catch (error: Exception) {
            val values = ContentValues().apply { put("state", "failed"); put("reason", "SEAL_FAILED"); put("frames", frames) }
            index.writableDatabase.update("segments", values, "id=?", arrayOf(id))
            throw error
        } finally { temporary = null; frames = 0 }
    }

    companion object {
        fun export(context: Context, index: AudioIndex, id: String, output: OutputStream) {
            val row = index.find(id)
            if (row["state"] !in listOf("sealed", "partial")) throw IOException("文件尚未有效封存")
            val file = File(File(context.noBackupFilesDir, "recordings"), id + ".rgac")
            if (file.length() > 12000000L) throw IOException("录音容器超过允许大小")
            val data = file.readBytes()
            if (data.size < 33 || String(data.copyOfRange(0, 5)) != "RGAC1") throw IOException("录音容器无效")
            val associated = listOf(id, row["session"], row["source"], row["mode"], row["started"], row["part"]).joinToString("|").toByteArray()
            val cipher = Cipher.getInstance("AES/GCM/NoPadding").apply {
                init(Cipher.DECRYPT_MODE, GuardKeys.key("roomguard-recordings"), GCMParameterSpec(128, data.copyOfRange(5, 17)))
                updateAAD(associated)
            }
            // 先完成 GCM 验证，再解压或导出，避免播放未验证的数据。
            val compressed = cipher.doFinal(data.copyOfRange(17, data.size))
            val expected = ((row["frames"] as Number).toLong() * 2).toInt()
            if (expected !in 1..9600000) throw IOException("录音索引长度无效")
            val pcm = GZIPInputStream(ByteArrayInputStream(compressed)).use { stream ->
                val buffer = ByteArray(8192)
                val decoded = ByteArrayOutputStream()
                while (decoded.size() <= expected) {
                    val count = stream.read(buffer, 0, minOf(buffer.size, expected + 1 - decoded.size()))
                    if (count < 0) break
                    decoded.write(buffer, 0, count)
                }
                val result = decoded.toByteArray()
                if (result.size != expected) throw IOException("录音长度与索引不一致")
                result
            }
            val header = ByteBuffer.allocate(44).order(ByteOrder.LITTLE_ENDIAN)
            header.put("RIFF".toByteArray()).putInt(36 + pcm.size).put("WAVEfmt ".toByteArray())
                .putInt(16).putShort(1).putShort(1).putInt(16000).putInt(32000)
                .putShort(2).putShort(16).put("data".toByteArray()).putInt(pcm.size)
            output.write(header.array()); output.write(pcm)
        }
    }
}
