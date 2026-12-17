package com.roomguard.monitor

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import java.nio.ByteBuffer
import java.nio.ByteOrder

fun outputTrack():AudioTrack {
    val minimum=AudioTrack.getMinBufferSize(Segmenter.RATE,AudioFormat.CHANNEL_OUT_MONO,AudioFormat.ENCODING_PCM_16BIT)
    check(minimum>0)
    return AudioTrack.Builder()
        .setAudioAttributes(AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA)
            .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build())
        .setAudioFormat(AudioFormat.Builder().setSampleRate(Segmenter.RATE)
            .setChannelMask(AudioFormat.CHANNEL_OUT_MONO).setEncoding(AudioFormat.ENCODING_PCM_16BIT).build())
        .setBufferSizeInBytes(maxOf(16000,minimum*2)).setTransferMode(AudioTrack.MODE_STREAM).build()
}

/** 只接收当前收听会话实际到达的 PCM。未开启保存不打开写入器，也不申请麦克风。 */
class RemoteAudio(private val context:Context) {
    @Volatile private var owner:String?=null
    private var source:String?=null
    @Volatile private var track:AudioTrack?=null
    private var db:Archive?=null
    private var sink:AacSink?=null
    private var segmenter:Segmenter?=null
    @Volatile var session:String?=null
        private set
    @Volatile var failed=false
        private set

    fun belongsTo(scope:String?)=scope!=null && owner==scope
    fun status(scope:String?):Map<String,Any?> = if(!belongsTo(scope))emptyMap() else mapOf("head" to runCatching {
        track?.playbackHeadPosition?.toLong()?.and(0xffffffffL)
    }.getOrNull(),"copyFailed" to failed,"listening" to session)

    fun start(scope:String,args:Map<*,*>){
        check(session==null)
        owner=scope
        source=Vault.library(scope,args+mapOf("kind" to "copy"))
        session=args["session"] as String
        failed=false
        try {
            track=outputTrack()
            track!!.play()
        } catch(e:Exception) { close();throw e }
    }

    fun frame(scope:String,args:Map<*,*>){
        check(owner==scope && session!=null && args["session"]==session)
        val pcm=args["pcm"] as ByteArray
        require(pcm.size in 2..3200 && pcm.size%2==0)
        if(args["save"]==true && !failed){
            try {
                if(args["gap"]==true)seal(true)
                if(segmenter==null){
                    val target=checkNotNull(source)
                    val storage=Archive(context)
                    db=storage
                    storage.recover(target)
                    val encoder=AacSink(storage,target)
                    sink=encoder
                    segmenter=Segmenter((args["at"] as Number).toLong(),encoder)
                }
                val samples=ShortArray(pcm.size/2)
                ByteBuffer.wrap(pcm).order(ByteOrder.LITTLE_ENDIAN).asShortBuffer().get(samples)
                segmenter!!.accept(samples,samples.size)
            } catch(_:Exception){
                failed=true
                runCatching {seal(true)}
            }
        } else if(args["save"]!=true && segmenter!=null)seal(false)
        val output=checkNotNull(track)
        check(output.write(pcm,0,pcm.size,AudioTrack.WRITE_NON_BLOCKING)==pcm.size)
    }

    fun seal(interrupted:Boolean){
        try { segmenter?.finish(interrupted) }
        catch(e:Exception){failed=true;throw e}
        finally {
            segmenter=null
            try {sink?.close()} finally {sink=null;db?.close();db=null}
        }
    }

    fun close(interrupted:Boolean=false){
        val output=track
        track=null
        runCatching {output?.pause();output?.flush()}
        output?.release()
        session=null
        owner=null
        source=null
        seal(interrupted)
    }
}
