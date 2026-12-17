package com.roomguard.monitor;

/** 16 kHz 单声道的本机粗筛。20 毫秒窗，使用幅度、过零次数与持续时间，不推断声源身份。 */
public final class SoundDetector {
    public interface Event {
        void emit(String kind, long at, double confidence);
    }

    private final Event output;
    private final long[] last = new long[4];
    private int count, peak, crossings, previous, noise, high;
    private long sum, impact;
    private double floor = .025;

    public SoundDetector(Event output) {
        this.output = output;
        java.util.Arrays.fill(last, -10000L);
    }

    public void accept(short[] pcm, int size, long startMs) {
        for (int i = 0; i < size; i++) {
            int sample = pcm[i];
            sum += (long) sample * sample;
            peak = Math.max(peak, Math.abs(sample));
            if ((sample < 0) != (previous < 0)) crossings++;
            previous = sample;
            if (++count == 320) {
                classify(startMs + i / 16);
                sum = peak = crossings = count = 0;
            }
        }
    }

    private void classify(long at) {
        double rms = Math.sqrt((double) sum / count) / 32768;
        double amplitude = peak / 32768.0;
        if (rms > Math.max(.38, floor * 3.2)) emit(0, "loud", at, .55 + rms * .5);

        if (amplitude > .73 && rms > .04 && amplitude > rms * 3.5) {
            impact = at;
            high = 0;
            emit(1, "impact", at, .48 + amplitude * .43);
        }
        if (impact > 0 && at - impact <= 500 && crossings > 95 && rms > .055 && ++high >= 3) {
            emit(2, "glass", at, .58 + crossings / 1000.0);
            impact = 0;
        }
        noise = rms >= .14 ? noise + 1 : 0;
        if (noise >= 150) emit(3, "noise", at, .55 + Math.min(.36, rms));
        floor = .97 * floor + .03 * rms;
    }

    private void emit(int n, String kind, long at, double confidence) {
        if (at - last[n] < 10000) return;
        last[n] = at;
        output.emit(kind, at, Math.min(.98, confidence));
    }
}
