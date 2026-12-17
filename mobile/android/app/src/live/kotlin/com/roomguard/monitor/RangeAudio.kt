package com.roomguard.monitor

import android.media.AudioTrack
import android.media.MediaCodec
import android.media.MediaFormat
import android.os.SystemClock
import java.io.ByteArrayOutputStream
import java.io.OutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder

/** 用样本位置而非文件字节估算区间。只输出各认证片段的交集，重叠处不重播，缺口不补静音。 */
class RangeAudio(private val db:Archive, private val scope:String, args:Map<*,*>) {
    private data class Part(val id:String,val first:Int,val count:Int)
    private val parts=mutableListOf<Part>()
    private var samples=0L
    init {
        val from=(args["from"] as Number).toLong()
        val until=(args["until"] as Number).toLong()
        val id=args["id"] as? String
        require(from>=0 && until>from && until<Long.MAX_VALUE/16)
        var next=from*16L
        for(clip in db.list(scope,from,until).asReversed()){
            if(id!=null && id!=clip["id"])continue
            if(clip["state"] !in setOf("complete","tail","recovered","interrupted"))continue
            val start=(clip["start"] as Long)*16L
            val left=maxOf(next,start)
            val right=minOf(start+(clip["samples"] as Int),until*16L)
            if(right<=left)continue
            val count=(right-left).toInt()
            parts.add(Part(clip["id"] as String,(left-start).toInt()+(clip["priming"] as Int),count))
            samples+=count
            next=right
        }
        require(parts.isNotEmpty())
    }

    fun play(track:AudioTrack,live:()->Boolean){
        check(live())
        track.play()
        emit(live){pcm->
            var offset=0
            var updated=SystemClock.elapsedRealtime()
            while(offset<pcm.size){
                check(live())
                val n=track.write(pcm,offset,pcm.size-offset,AudioTrack.WRITE_NON_BLOCKING)
                check(n>=0)
                if(n==0){
                    check(SystemClock.elapsedRealtime()-updated<3000)
                    Thread.sleep(10)
                } else { updated=SystemClock.elapsedRealtime();offset+=n }
            }
        }
        val until=SystemClock.elapsedRealtime()+3000
        while(live() && (track.playbackHeadPosition.toLong() and 0xffffffffL)<samples){
            check(SystemClock.elapsedRealtime()<until)
            Thread.sleep(20)
        }
    }

    fun bytes(live:()->Boolean):ByteArray {
        require(parts.size==1 && samples<=Segmenter.FULL)
        val out=ByteArrayOutputStream((samples*2+44).toInt())
        export(out,live)
        return out.toByteArray()
    }

    fun export(out:OutputStream,live:()->Boolean){
        require(samples in 1..(0xffffffffL-36)/2)
        val size=(samples*2).toInt()
        val header=ByteBuffer.allocate(44).order(ByteOrder.LITTLE_ENDIAN)
        header.put("RIFF".toByteArray()).putInt(size+36).put("WAVEfmt ".toByteArray())
            .putInt(16).putShort(1).putShort(1).putInt(16000).putInt(32000)
            .putShort(2).putShort(16).put("data".toByteArray()).putInt(size)
        out.write(header.array())
        emit(live){out.write(it)}
        out.flush()
    }

    private fun emit(live:()->Boolean,write:(ByteArray)->Unit){
        for(part in parts){
            check(live())
            val adts=db.audio(scope,part.id)
            try { decode(adts,part,live,write) } finally {adts.fill(0)}
        }
    }

    private fun decode(adts:ByteArray,part:Part,live:()->Boolean,write:(ByteArray)->Unit){
        val type=MediaFormat.MIMETYPE_AUDIO_AAC
        val codec=MediaCodec.createDecoderByType(type)
        val format=MediaFormat.createAudioFormat(type,Segmenter.RATE,1)
        // 存档编码器固定为 AAC-LC、16 kHz、单声道。逐帧移除 ADTS 头再送解码器。
        format.setByteBuffer("csd-0",ByteBuffer.wrap(byteArrayOf(0x14,0x08)))
        try {
            codec.configure(format,null,null,0)
            codec.start()
            var pos=0
            var pts=0L
            var eos=false
            var cursor=0
            var left=part.count
            val info=MediaCodec.BufferInfo()
            var last=SystemClock.elapsedRealtime()
            while(left>0){
                check(live() && SystemClock.elapsedRealtime()-last<5000)
                val input=if(eos)-1 else codec.dequeueInputBuffer(0)
                if(input>=0){
                    if(pos==adts.size){
                        codec.queueInputBuffer(input,0,0,pts,MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                        eos=true
                    } else {
                        val n=((adts[pos+3].toInt() and 3) shl 11) or
                            ((adts[pos+4].toInt() and 255) shl 3) or ((adts[pos+5].toInt() and 224) shr 5)
                        codec.getInputBuffer(input)!!.apply{clear();put(adts,pos+7,n-7)}
                        codec.queueInputBuffer(input,0,n-7,pts,0)
                        pts+=64000
                        pos+=n
                    }
                }
                val output=codec.dequeueOutputBuffer(info,if(input<0)10000L else 0L)
                if(output==MediaCodec.INFO_OUTPUT_FORMAT_CHANGED){
                    val actual=codec.outputFormat
                    check(actual.getInteger(MediaFormat.KEY_CHANNEL_COUNT)==1 &&
                        actual.getInteger(MediaFormat.KEY_SAMPLE_RATE)==Segmenter.RATE)
                }
                if(output<0)continue
                try {
                    val available=info.size/2
                    val skip=(part.first-cursor).coerceIn(0,available)
                    val n=minOf(left,available-skip)
                    if(n>0){
                        val pcm=ByteArray(n*2)
                        val buffer=codec.getOutputBuffer(output)!!
                        buffer.position(info.offset+2*skip)
                        buffer.get(pcm)
                        try {write(pcm)} finally {pcm.fill(0)}
                        left-=n
                    }
                    cursor+=available
                    check(left==0 || (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM)==0)
                    last=SystemClock.elapsedRealtime()
                }finally {codec.releaseOutputBuffer(output,false)}
            }
        } finally {codec.release()}
    }
}
