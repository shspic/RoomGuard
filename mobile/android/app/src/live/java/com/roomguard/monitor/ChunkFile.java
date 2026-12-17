package com.roomguard.monitor;

import java.io.ByteArrayOutputStream;
import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.security.GeneralSecurityException;
import javax.crypto.Cipher;
import javax.crypto.SecretKey;
import javax.crypto.spec.GCMParameterSpec;

/** 每个文件独立随机密钥，禁止续写旧文件。每块绑定归属、序号、累计样本和终结标记。 */
public final class ChunkFile implements AutoCloseable {
    private static final int MAX_BLOCK = 256 * 1024;
    private static final int MAX_BYTES = 12 * 1024 * 1024;
    private final FileOutputStream stream;
    private final DataOutputStream output;
    private final SecretKey key;
    private final String identity;
    private int ordinal;
    private int samples;
    private boolean finished;

    public ChunkFile(File file, SecretKey key, String identity) throws IOException {
        if (!file.createNewFile()) throw new IOException("片段已存在");
        this.key = key;
        this.identity = identity;
        stream = new FileOutputStream(file);
        output = new DataOutputStream(stream);
    }

    private static byte[] crypt(int mode, SecretKey key, String id, int seq, int count,
                                int flag, byte[] bytes) throws GeneralSecurityException {
        Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
        byte[] iv = ByteBuffer.allocate(12).putInt(1).putLong(seq).array();
        cipher.init(mode, key, new GCMParameterSpec(128, iv));
        cipher.updateAAD(id.getBytes(StandardCharsets.UTF_8));
        cipher.updateAAD(ByteBuffer.allocate(12).putInt(seq).putInt(count).putInt(flag).array());
        return cipher.doFinal(bytes);
    }

    // flag 0 为暂存，1 为正常封存，2 为已知中断。末块可仅含封存标记。
    public void append(byte[] audio, int count, int flag) throws IOException, GeneralSecurityException {
        if (finished || count < samples || count > Segmenter.FULL || flag < 0 || flag > 2 ||
                audio.length > MAX_BLOCK || (flag == 0 && audio.length == 0))
            throw new IOException("片段状态异常");
        if (audio.length > 0) validateAdts(audio);
        byte[] encrypted = crypt(Cipher.ENCRYPT_MODE, key, identity, ordinal++, count, flag, audio);
        output.writeInt(encrypted.length);
        output.writeInt(count);
        output.writeByte(flag);
        output.write(encrypted);
        output.flush();
        stream.getFD().sync();
        samples = count;
        finished = flag != 0;
    }

    public static final class Read {
        public final byte[] audio;
        public final int samples;
        public final int flag;
        public final long validBytes;
        private Read(byte[] data, int frames, int state, long length) {
            audio = data;
            samples = frames;
            flag = state;
            validBytes = length;
        }
    }

    public static Read read(File file, SecretKey key, String identity, boolean allowPartial)
            throws IOException, GeneralSecurityException {
        int ordinal = 0, samples = 0, flag = 0;
        long good = 0;
        long length = file.length();
        if (length > MAX_BYTES) throw new IOException("片段长度异常");
        ByteArrayOutputStream audio = new ByteArrayOutputStream();
        try (DataInputStream in = new DataInputStream(new FileInputStream(file))) {
            while (good < length && flag == 0) {
                if (length-good < 9 && allowPartial) break;
                int bytes = in.readInt();
                int count = in.readInt();
                int marker = in.readUnsignedByte();
                if (bytes < 16 || bytes > MAX_BLOCK + 16 || count < samples ||
                        count > Segmenter.FULL || marker > 2) throw new IOException("片段标记损坏");
                if (bytes > length-good-9 && allowPartial) break;
                byte[] encrypted = new byte[bytes];
                in.readFully(encrypted);
                byte[] block = crypt(Cipher.DECRYPT_MODE, key, identity, ordinal++, count, marker, encrypted);
                if (block.length != 0) validateAdts(block);
                audio.write(block);
                good += 9L + bytes;
                samples = count;
                flag = marker;
            }
        }
        if (audio.size() == 0 || samples <= 0 || (flag == 0 && !allowPartial) ||
                (flag != 0 && length != good)) throw new IOException("无完整可信的可读片段");
        return new Read(audio.toByteArray(), samples, flag, good);
    }

    public static void validateAdts(byte[] data) throws IOException {
        int pos = 0;
        while (pos < data.length) {
            if (data.length-pos < 7 || (data[pos]&255) != 255 || (data[pos+1]&254) != 240 ||
                    (data[pos+2]&255) != 96 || (data[pos+3]&192) != 64)
                throw new IOException("AAC 帧格式异常");
            int size = ((data[pos+3]&3)<<11) | ((data[pos+4]&255)<<3) | ((data[pos+5]&224)>>5);
            if (size <= 7 || size > data.length-pos) throw new IOException("AAC 帧长度异常");
            pos += size;
        }
    }

    public static byte[] adts(byte[] payload) {
        int n = payload.length + 7;
        if (n > 8191) throw new IllegalArgumentException("AAC 帧过长");
        byte[] result = new byte[n];
        result[0] = (byte) 255;
        result[1] = (byte) 241;
        result[2] = 96;
        result[3] = (byte)(64 | (n >> 11));
        result[4] = (byte)(n >> 3);
        result[5] = (byte)((n << 5) | 31);
        result[6] = (byte)252;
        System.arraycopy(payload, 0, result, 7, payload.length);
        return result;
    }

    @Override public void close() throws IOException {output.close();}
}
