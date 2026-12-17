"""隔离运行本机模型。仅从管道读单声道 PCM，标准输出只返回时间行。"""

import json
import sys

import numpy as np
from faster_whisper import WhisperModel


def main():
    model = WhisperModel(sys.argv[1], device="cpu", compute_type="int8",
                         cpu_threads=2, num_workers=1, local_files_only=True)
    samples = np.frombuffer(sys.stdin.buffer.read(), dtype="<i2").astype(np.float32) / 32768
    segments, _ = model.transcribe(samples, beam_size=3, vad_filter=True,
                                   condition_on_previous_text=False)
    print(json.dumps([{"start": s.start, "end": s.end, "text": s.text} for s in segments]))


if __name__ == "__main__":
    main()
