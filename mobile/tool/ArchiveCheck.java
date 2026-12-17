package com.roomguard.monitor;

import java.io.*;
import java.nio.file.*;
import java.util.*;
import java.util.concurrent.CompletableFuture;
import javax.crypto.KeyGenerator;
import javax.crypto.SecretKey;

/** 主机用合成 AAC 代替 Android 编码器，直接执行应用使用的分段器、块文件与 ADTS 封装。 */
public final class ArchiveCheck {
    private static final int RATE = Segmenter.RATE;
    private static final long START = 1700000000123L;
    private static final int TAIL = RATE*13+123;
    private static void require(boolean ok) {if (!ok) throw new AssertionError();}
    private static byte[] tone(int samples) throws Exception {
        Process proc = new ProcessBuilder("ffmpeg","-v","error","-f","lavfi","-i",
                "sine=frequency=521:sample_rate=16000","-t",String.valueOf(samples/(double) RATE),
                "-ac","1","-c:a","aac","-b:a","48k","-f","adts","pipe:1").redirectError(ProcessBuilder.Redirect.INHERIT).start();
        byte[] data=proc.getInputStream().readAllBytes();
        require(proc.waitFor()==0 && data.length>0);
        return data;
    }

    private static int decode(byte[] data,int expected) throws Exception {
        Process proc = new ProcessBuilder("ffmpeg","-v","error","-xerror","-f","aac","-i","pipe:0",
                "-f","s16le","-ac","1","-ar","16000","pipe:1").redirectError(ProcessBuilder.Redirect.INHERIT).start();
        var supply=CompletableFuture.runAsync(()->{
            try(OutputStream output=proc.getOutputStream()){output.write(data);}
            catch(IOException e){throw new UncheckedIOException(e);}
        });
        byte[] pcm=proc.getInputStream().readAllBytes();
        supply.join();
        require(proc.waitFor()==0);
        // 本轮 FFmpeg 合成器有一帧预卷。分别检查解码长度和原输入区间，避免尾部低幅填充被统计为波形。
        require(pcm.length/2 >= expected+1024 && pcm.length/2 <= expected+2048);
        int changes=0;
        for(int i=1024*2+3;i<(1024+expected)*2;i+=2) if(pcm[i]>=0&&pcm[i-2]<0)changes++;
        double measured=changes*(double)RATE/expected;
        System.out.printf(Locale.ROOT,"zeroCrossings=%d hz=%.3f%n",changes,measured);
        require(Math.abs(measured-521)<3);
        return pcm.length/2;
    }

    private static void refused(File path,SecretKey key,String id,boolean partial) throws Exception {
        try {
            ChunkFile.read(path,key,id,partial);
            throw new AssertionError("应拒绝");
        } catch(java.security.GeneralSecurityException|IOException expected){ }
    }

    public static void main(String[] args) throws Exception {
        var folder=Files.createTempDirectory(Path.of(args[0]),"host-");
        System.out.println("JDK "+Runtime.version()+" / "+folder.getFileName());
        var generator=KeyGenerator.getInstance("AES");
        generator.init(256);
        byte[] complete=tone(Segmenter.FULL), shortAudio=tone(TAIL);
        var sink=new Segmenter.Sink(){
            int index,received;
            int splits;
            public void open(int group,int part,long start){
                require(start==START+index*300000L);
                require(group==index/12+1&&part==index%12+1);
                received=0;
            }
            public void write(short[] data,int offset,int count) {
                if(offset>0)splits++;
                received+=count;
            }
            public void seal(int samples,boolean gap) throws IOException{
                try{
                    require(!gap && samples==received && received==(index==12?TAIL:Segmenter.FULL));
                    String id="test/source/session/"+index;
                    File file=folder.resolve(index+".rga").toFile();
                    SecretKey key=generator.generateKey();
                    byte[] source=index==12?shortAudio:complete;
                    int frame=0,position=0;
                    var pending=new ByteArrayOutputStream();
                    try(ChunkFile writer=new ChunkFile(file,key,id)){
                        while(position<source.length){
                            int n=((source[position+3]&3)<<11)|((source[position+4]&255)<<3)|((source[position+5]&224)>>5);
                            pending.write(ChunkFile.adts(Arrays.copyOfRange(source,position+7,position+n)));
                            position+=n;
                            if(++frame%16==0){
                                writer.append(pending.toByteArray(),Math.min(samples,(frame-1)*1024),0);
                                pending.reset();
                            }
                        }
                        writer.append(pending.toByteArray(),samples,1);
                    }
                    var restored=ChunkFile.read(file,key,id,false);
                    require(restored.samples==samples && restored.flag==1);
                    require(Arrays.equals(restored.audio,source));
                    int decoded=decode(restored.audio,samples);
                    require(decoded>=samples&&decoded-samples<=2048);
                    byte[] raw=Files.readAllBytes(file.toPath());
                    require(!Arrays.equals(Arrays.copyOf(raw,32),Arrays.copyOf(source,32)));
                    if(index==12){
                        refused(file,key,id+"-other",true);
                        refused(file,generator.generateKey(),id,true);
                        var cut=folder.resolve("partial");
                        Files.write(cut,Arrays.copyOf(raw,raw.length-11));
                        refused(cut.toFile(),key,id,false);
                        var recovered=ChunkFile.read(cut.toFile(),key,id,true);
                        require(recovered.flag==0 && recovered.samples>0 && recovered.samples<samples);
                        require(decode(recovered.audio,recovered.samples)>=recovered.samples);
                        System.out.println("截断后已认证前缀 samples="+recovered.samples+"，严格读取拒绝未封存段");
                        var extra=folder.resolve("extra");
                        Files.write(extra,Arrays.copyOf(raw,raw.length+1));
                        refused(extra.toFile(),key,id,true);
                        // 跳过首块仍可能具有递增的样本计数，但序号认证必须失败。
                        int first=9+java.nio.ByteBuffer.wrap(raw).getInt();
                        var skipped=folder.resolve("skipped");
                        Files.write(skipped,Arrays.copyOfRange(raw,first,raw.length));
                        refused(skipped.toFile(),key,id,true);
                        var duplicate=folder.resolve("duplicate");
                        try(var out=Files.newOutputStream(duplicate)){
                            out.write(raw,0,first);
                            out.write(raw);
                        }
                        refused(duplicate.toFile(),key,id,true);
                        raw[31]^=1;
                        var changed=folder.resolve("tampered");
                        Files.write(changed,raw);
                        refused(changed.toFile(),key,id,true);
                    }
                    System.out.printf("group=%d part=%02d samples=%d decoded=%d encryptedBytes=%d%n",
                            index/12+1,index%12+1,samples,decoded,file.length());
                    index++;
                }catch(Exception e){throw new IOException(e);}
            }
        };
        Segmenter parts=new Segmenter(START,sink);
        short[] buffer=new short[2371];
        int left=Segmenter.FULL*12+TAIL;
        while(left>0){int n=Math.min(left,buffer.length);parts.accept(buffer,n);left-=n;}
        parts.finish(false);
        parts.finish(false);
        require(sink.index==13&&sink.splits==12);
        var interrupted=new Segmenter.Sink(){
            int cuts;
            public void open(int group,int part,long start){require(group==1&&part==1);}
            public void write(short[] data,int offset,int count){require(count==1);}
            public void seal(int samples,boolean gap){require(samples==1&&gap);cuts++;}
        };
        var edge=new Segmenter(START,interrupted);
        edge.accept(buffer,0);
        edge.accept(buffer,1);
        edge.finish(true);
        new Segmenter(START,interrupted).finish(false);
        require(interrupted.cuts==1);
        System.out.println("PASS 12 个跨块边界 / 13 段独立解码 / 归属与错误密钥拒绝 / 篡改、追加、缺块、重放拒绝 / 单样本中断与空输入");
    }
}
