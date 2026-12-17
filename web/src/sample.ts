// 页面只生成本地雨声样例，不接触麦克风、设备接口或用户文件。
export const seconds = 12
const sampleRate = 24000
const events = [0.72, 1.28, 2.4, 2.56, 3.12, 4.81, 5.52, 5.7, 6.59, 7.28, 8.12, 9.08, 9.64, 10.3, 11.2]

function envelope(t: number) {
  return events.reduce((v, when, i) => {
    const d = (t - when) / (0.075 + (i % 4) * 0.046)
    return v + Math.exp(-d * d) * (0.11 + ((i * 19 + 5) % 8) * 0.071)
  }, 0.05 + 0.028 * (1 + Math.sin(3.14 * t)))
}

function makeSample() {
  const data = new Float32Array(sampleRate * seconds)
  let seed = 72341, slow = 0, fast = 0
  for (let i = 0; i < data.length; i++) {
    seed = (1664525 * seed + 1013904223) >>> 0
    const noise = seed / 2147483648 - 1
    slow = slow * 0.988 + noise * 0.012
    fast = fast * 0.76 + noise * 0.24
    const t = i / sampleRate
    const edge = Math.min(1, t * 35, (seconds - t) * 35)
    data[i] = (slow * 1.9 + fast * 0.58 + noise * 0.05) * envelope(t) * edge
  }
  return data
}

const rain = makeSample()

export function peaks(count: number) {
  const step = Math.floor(rain.length / count)
  return Array.from({length: count}, (_, i) => {
    let peak = 0
    for (let n = i * step; n < (i + 1) * step; n++) peak = Math.max(peak, Math.abs(rain[n]))
    return peak
  })
}

export class RainPlayer {
  private context = new AudioContext()
  private gain = this.context.createGain()
  private source = this.context.createBufferSource()
  private startAt = 0

  constructor() {
    const buffer = this.context.createBuffer(1, rain.length, sampleRate)
    buffer.copyToChannel(rain, 0)
    this.source.buffer = buffer
    this.source.loop = true
    this.source.connect(this.gain).connect(this.context.destination)
  }

  get elapsed() { return Math.max(0, this.context.currentTime - this.startAt) }
  get running() { return this.context.state === 'running' }

  async play(volume: number) {
    this.gain.gain.value = volume / 100
    await this.context.resume()
    if (!this.running) throw Error('播放未启动')
    this.startAt = this.context.currentTime
    this.source.start()
  }

  setVolume(volume: number) {
    this.gain.gain.setTargetAtTime(volume / 100, this.context.currentTime, 0.018)
  }

  close() {
    this.source.disconnect()
    this.gain.disconnect()
    void this.context.close().catch(() => {})
  }
}
