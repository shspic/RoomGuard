// 只把真实输入送回主线程。播放缺帧时的静音不会进入存档。
class Capture extends AudioWorkletProcessor {
  constructor() { super(); this.sum = 0; this.count = 0; this.phase = 0; this.output = new Int16Array(320); this.index = 0; }
  process(inputs) {
    const channel = inputs[0]?.[0];
    if (!channel) return true;
    for (const value of channel) {
      this.sum += value; this.count++; this.phase += 16000;
      if (this.phase >= sampleRate) {
        this.output[this.index++] = Math.round(Math.max(-1, Math.min(1, this.sum / this.count)) * 32767);
        this.sum = 0; this.count = 0; this.phase -= sampleRate;
        if (this.index === 320) {
          this.port.postMessage(this.output.buffer, [this.output.buffer]);
          this.output = new Int16Array(320); this.index = 0;
        }
      }
    }
    return true;
  }
}
class Playback extends AudioWorkletProcessor {
  constructor() {
    super(); this.queue = []; this.offset = 0; this.phase = 0; this.buffered = 0; this.played = 0; this.reported = 0;
    this.port.onmessage = event => {
      const data = new Int16Array(event.data);
      if (this.buffered + data.length > 16000) { this.port.postMessage({type: 'overrun'}); return; }
      this.queue.push(data); this.buffered += data.length;
    };
  }
  process(_inputs, outputs) {
    const output = outputs[0][0];
    for (let i = 0; i < output.length; i++) {
      const head = this.queue[0];
      output[i] = head ? head[this.offset] / 32768 : 0; this.phase += 16000;
      if (this.phase >= sampleRate) {
        this.phase -= sampleRate;
        if (head) {
          this.offset++; this.buffered--; this.played++;
          if (this.offset === head.length) { this.queue.shift(); this.offset = 0; }
        }
      }
    }
    if (this.played - this.reported >= 1600) { this.reported = this.played; this.port.postMessage({type: 'played', frames: this.played}); }
    return true;
  }
}
registerProcessor('roomguard-capture', Capture);
registerProcessor('roomguard-playback', Playback);
