package com.roomguard.monitor

import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.os.SystemClock
import java.io.ByteArrayOutputStream
import java.nio.ByteOrder
import java.util.UUID

/** 单独的存档线程使用，每段重新初始化编码器，生成可独立解码的 AAC-LC / ADTS。 */
class AacSink(private val db: Archive, private val scope: String,
              private val checkpoint: (Long) -> Unit = {}) : Segmenter.Sink, AutoCloseable {
    private val session = UUID.randomUUID().toString()
    private var codec: MediaCodec? = null
    private lateinit var clip: Segment
    private var file: ChunkFile? = null
    private val pending = ByteArrayOutputStream()
    private val info = MediaCodec.BufferInfo()
    private var submitted = 0
    private var encoded = 0
    private var durable = 0
    private var eos = false

    override fun open(group: Int, part: Int, startMs: Long) {
        submitted=0
        encoded=0
        durable=0
        eos=false
        pending.reset()
        val pair=db.begin(scope,session,group,part,startMs)
        clip=pair.first
        file=pair.second
        val format=MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_AAC,Segmenter.RATE,1)
        format.setInteger(MediaFormat.KEY_AAC_PROFILE, MediaCodecInfo.CodecProfileLevel.AACObjectLC)
        format.setInteger(MediaFormat.KEY_BIT_RATE,48000)
        val encoder=MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_AUDIO_AAC)
        codec=encoder
        encoder.configure(format,null,null,MediaCodec.CONFIGURE_FLAG_ENCODE)
        encoder.start()
    }

    private fun drain(wait: Long) {
        val encoder=checkNotNull(codec)
        val pos=encoder.dequeueOutputBuffer(info,wait)
        if(pos<0)return
        try {
            if(info.size>0 && (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG)==0) {
                val data=ByteArray(info.size)
                val output=checkNotNull(encoder.getOutputBuffer(pos))
                output.position(info.offset)
                output.get(data)
                pending.write(ChunkFile.adts(data))
                // 以编码输出时间和输入样本两者的较小值估算可靠点，不能把编码器填充算为录音。
                val end=info.presentationTimeUs * Segmenter.RATE / 1000000L
                if(end<0 && encoded==0 && durable==0 && pending.size()==data.size+7)db.delay(clip,(-end).toInt())
                encoded=maxOf(encoded,minOf(submitted.toLong(),end).toInt())
                if(encoded-durable>=Segmenter.RATE || pending.size()>=64000) flush(encoded,0)
            }
            eos=info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0
        } finally { encoder.releaseOutputBuffer(pos,false) }
    }

    private fun flush(samples: Int, flag: Int) {
        file!!.append(pending.toByteArray(),samples,flag)
        pending.reset()
        durable=samples
        if(flag==0) db.index(clip,samples)
        if(samples>0)checkpoint(clip.end(samples))
    }

    private fun input(): Int {
        val deadline=SystemClock.elapsedRealtime()+4000
        while(SystemClock.elapsedRealtime()<deadline){
            drain(0)
            val pos=codec!!.dequeueInputBuffer(10000)
            if(pos>=0)return pos
        }
        error("编码器未接收输入")
    }

    override fun write(data: ShortArray, offset: Int, count: Int) {
        var sent=0
        while(sent<count) {
            val pos=input()
            val buffer=codec!!.getInputBuffer(pos)!!.apply { clear(); order(ByteOrder.nativeOrder()) }
            val n=minOf(count-sent,buffer.remaining()/2)
            check(n>0)
            buffer.asShortBuffer().put(data,offset+sent,n)
            codec!!.queueInputBuffer(pos,0,n*2,submitted*1000000L/Segmenter.RATE,0)
            sent+=n
            submitted+=n
        }
    }

    override fun seal(samples: Int, interrupted: Boolean) {
        check(samples==submitted)
        codec!!.queueInputBuffer(input(),0,0,samples*1000000L/Segmenter.RATE,MediaCodec.BUFFER_FLAG_END_OF_STREAM)
        val deadline=SystemClock.elapsedRealtime()+5000
        while(!eos && SystemClock.elapsedRealtime()<deadline)drain(10000)
        check(eos && (durable>0 || pending.size()>0))
        flush(samples,if(interrupted)2 else 1)
        close()
        db.publish(clip)
    }

    override fun close() {
        val old=codec
        codec=null
        try { old?.release() } finally {
            file?.close()
            file=null
        }
    }
}
