"""可选本机推理核查。只用 Windows 离线语音合成这一句，不读取个人录音。"""

import io
import os
import shutil
import subprocess
import wave

import pytest

from app.analysis import providers


def synthetic_pcm():
    shell = shutil.which("pwsh") or shutil.which("powershell")
    if not shell:
        pytest.skip("本机缺少离线语音合成环境")
    script = r"""
    $ErrorActionPreference='Stop'
    Add-Type -AssemblyName System.Speech
    $synth=[System.Speech.Synthesis.SpeechSynthesizer]::new()
    $buffer=[System.IO.MemoryStream]::new()
    $format=[System.Speech.AudioFormat.SpeechAudioFormatInfo]::new(16000,16,1)
    $synth.SetOutputToAudioStream($buffer,$format)
    $synth.Speak('Good morning. Please help me. I need help today.')
    $synth.Dispose()
    $buffer.WriteTo([Console]::OpenStandardOutput())
    """
    return subprocess.run([shell, "-NoProfile", "-NonInteractive", "-Command", script],
                          stdout=subprocess.PIPE, timeout=30, check=True).stdout


@pytest.mark.skipif(os.name != "nt" or not os.environ.get("ROOMGUARD_WHISPER_PATH"),
                    reason="需本机 Windows 离线合成和已授权模型目录")
def test_local_synthetic_speech():
    raw = synthetic_pcm()
    data = io.BytesIO()
    with wave.open(data, "wb") as wav:
        wav.setparams((1, 2, 16000, 0, "NONE", ""))
        wav.writeframes(raw)
    model = providers.local_model()
    assert model
    segments = providers.transcribe(model, None, data.getvalue())
    lines = providers.format_lines(segments, 0, len(raw) // 32)
    assert any("help" in line["text"].lower() for line in lines)
    print("Windows 合成单声道样本数", len(raw) // 2, "本机模型版本", model,
          "转写时间范围与合成样本命中", [(x["start_ms"], x["end_ms"], "help" in x["text"].lower()) for x in lines])
