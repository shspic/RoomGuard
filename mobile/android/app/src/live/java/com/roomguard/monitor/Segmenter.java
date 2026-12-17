package com.roomguard.monitor;

import java.io.IOException;

/** 所有时长按单声道实际样本数计算。一次连续采集创建一个实例。 */
public final class Segmenter {
    public static final int RATE = 16000;
    public static final int FULL = 300 * RATE;
    public static final int GROUP = 12;

    public interface Sink {
        void open(int group, int part, long startMs) throws IOException;
        void write(short[] data, int offset, int count) throws IOException;
        void seal(int samples, boolean interrupted) throws IOException;
    }

    private final Sink sink;
    private final long startMs;
    private long fullSegments;
    private int used;
    private boolean ended;

    public Segmenter(long startMs, Sink sink) {
        this.startMs = startMs;
        this.sink = sink;
    }

    public void accept(short[] input, int count) throws IOException {
        if (ended || count < 0 || count > input.length) throw new IllegalStateException();
        int offset = 0;
        while (offset < count) {
            if (used == 0) {
                sink.open((int) (fullSegments / GROUP + 1), (int) (fullSegments % GROUP + 1),
                          startMs + fullSegments * 300000L);
            }
            int n = Math.min(count - offset, FULL - used);
            sink.write(input, offset, n);
            used += n;
            offset += n;
            if (used == FULL) {
                sink.seal(used, false);
                used = 0;
                fullSegments++;
            }
        }
    }

    public void finish(boolean interrupted) throws IOException {
        if (ended) return;
        ended = true;
        if (used != 0) sink.seal(used, interrupted);
    }
}
