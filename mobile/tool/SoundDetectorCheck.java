package com.roomguard.monitor;

import java.util.*;

public final class SoundDetectorCheck {
    private static void sample(String name, Set<String> expected, int windows, int hz, int volume, boolean impulse) {
        Set<String> hits = new TreeSet<>();
        SoundDetector detector = new SoundDetector((kind, at, confidence) -> {
            if (!hits.add(kind) || at < 10000 || confidence <= 0 || confidence > 1) throw new AssertionError(kind);
        });
        for (int i = 0; i < windows; i++) {
            short[] window = new short[320];
            if (i == 0 && impulse) {
                for (int j = 0; j < 12; j++) window[j] = 31000;
            } else {
                for (int j = 0; j < window.length; j++)
                    window[j] = (short) (volume * Math.sin(2 * Math.PI * j * hz / 16000));
            }
            detector.accept(window, 320, 10000L + 20L * i);
        }
        if (!hits.equals(expected)) throw new AssertionError(name + hits);
        System.out.println(name + " " + hits);
    }

    public static void main(String[] args) {
        sample("silence", Set.of(), 200, 0, 0, false);
        sample("quiet-tone", Set.of(), 200, 440, 2500, false);
        sample("loud", Set.of("loud"), 5, 520, 29500, false);
        sample("impact", Set.of("impact"), 10, 0, 0, true);
        sample("glass", Set.of("impact", "glass"), 10, 4400, 7000, true);
        sample("noise", Set.of("noise"), 200, 800, 9600, false);
    }
}
