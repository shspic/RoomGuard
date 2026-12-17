import { useEffect, useRef, useState } from 'react'
import { RainPlayer } from './sample'

export const phones = [
  { name: '主卧备用机', model: '红米 K60', os: 'Android', joined: '19:42:08', offline: false },
  { name: '书房手机', model: 'iPhone 14 Pro Max', os: 'iOS', joined: '18:35:10', offline: false },
  { name: '客厅备用机', model: '小米 12', os: 'Android', joined: '17:18:25', offline: true },
]

export const scenes = {
  normal: '正常收听', broken: '播放中断', lost: '设备失联', full: '收听满额',
  long: '超长设备名', empty: '暂无设备',
}
export type Scene = keyof typeof scenes
type Phase = 'ready' | 'connecting' | 'playing' | 'interrupted' | 'ended' | 'error'
type Entry = { at: number, text: string, source: string }

export function clock(seconds: number) {
  return new Date(seconds * 1000).toISOString().slice(11, 19)
}

const startedAt = Date.now()
function demoNow() {
  return 20 * 3600 + 16 * 60 + 32 + Math.floor((Date.now() - startedAt) / 1000)
}

export function useListening() {
  const advance = useRef(0)
  const current = () => demoNow() + advance.current
  const [now, setNow] = useState(demoNow)
  const [index, setIndex] = useState(0)
  const [scene, setScene] = useState<Scene>('normal')
  const [phase, setPhase] = useState<Phase>('ready')
  const [duration, setDuration] = useState(0)
  const [volume, setVolume] = useState(45)
  const [muted, setMuted] = useState(false)
  const [save, setSave] = useState(false)
  const [stoppedAt, setStoppedAt] = useState<number | null>(null)
  const [lostReports, setLostReports] = useState<Record<number, number>>(() => ({
    [phones.findIndex(phone => phone.offline)]: demoNow() - 100,
  }))
  const [entries, setEntries] = useState<Entry[]>([])
  const player = useRef<RainPlayer | null>(null)
  const timeout = useRef<number | undefined>(undefined)
  const empty = scene === 'empty'
  const full = scene === 'full'
  const lost = lostReports[index] !== undefined
  const lastReport = lostReports[index] ?? now - now % 15
  const playing = phase === 'playing'
  const busy = phase === 'connecting'
  const interrupted = phase === 'interrupted' || phase === 'error'
  const saving = save && playing
  const devices = phones.map((phone, i) => ({
    ...phone,
    name: scene === 'long' && i === index
      ? '南向主卧靠窗书桌旁正在充电的备用监测手机（仅用于测试超长名称）' : phone.name,
    offline: lostReports[i] !== undefined,
  }))

  function record(text: string, source = '本端') {
    const at = current()
    setEntries(list => [{ at, text, source }, ...list].slice(0, 3))
  }

  function release() {
    window.clearTimeout(timeout.current)
    player.current?.close()
    player.current = null
  }

  function interrupt(failed = false) {
    release()
    setPhase(failed ? 'error' : 'interrupted')
    setStoppedAt(current())
    record(failed ? '浏览器未能播放样例' : '本端播放中断，手机仍在写入')
  }

  useEffect(() => {
    const timer = window.setInterval(() => {
      setNow(current())
      const audio = player.current
      if (audio && playing) {
        if (!audio.running) interrupt(true)
        else setDuration(Math.floor(audio.elapsed))
      }
    }, 250)
    return () => window.clearInterval(timer)
  }, [playing])
  useEffect(() => () => release(), [])

  function listen() {
    if (lost || full || empty || playing || busy) return
    release()
    if (scene === 'broken') setScene('normal')
    setPhase('connecting')
    setDuration(0)
    setStoppedAt(null)
    try {
      const audio = new RainPlayer()
      player.current = audio
      const deadline = Date.now() + 5000
      // 只接受当前会话的启动结果，切设备或主动取消后不再回写。
      function check() {
        if (audio !== player.current) return
        if (audio.running && audio.elapsed > 0.1) {
          setPhase('playing')
          record('已开始播放本地雨声样例')
        } else if (Date.now() >= deadline) interrupt(true)
        else timeout.current = window.setTimeout(check, 80)
      }
      timeout.current = window.setTimeout(() => interrupt(true), 5000)
      audio.play(muted ? 0 : volume).then(() => {
        if (audio !== player.current) return
        window.clearTimeout(timeout.current)
        timeout.current = window.setTimeout(check, 450)
      }).catch(() => {
        if (audio === player.current) interrupt(true)
      })
    } catch {
      interrupt(true)
    }
  }

  function end() {
    release()
    setPhase('ended')
    setStoppedAt(current())
    setSave(false)
    if (scene === 'broken') setScene('normal')
    record(busy ? '已取消连接' : '已结束本端收听，手机监测未停止')
  }

  function reset(next: Scene, selected: number) {
    release()
    setIndex(selected)
    setScene(next)
    setPhase('ready')
    setEntries([])
    setDuration(0)
    setStoppedAt(null)
    setSave(false)
    if (next === 'lost') {
      if (lostReports[selected] === undefined) setLostReports({...lostReports, [selected]: current() - 100})
      record('超过 45 秒未收到设备报告', '服务端')
      return
    }
    if (lostReports[selected] !== undefined) {
      const recovered = {...lostReports}
      delete recovered[selected]
      setLostReports(recovered)
    }
    if (next === 'broken') interrupt()
    else if (next === 'full') record('当前 4 个收听名额已用满', '服务端')
  }

  function changeScene(next: Scene) {
    if (next === 'broken' && !lost && !full && !empty) {
      setScene(next)
      interrupt()
    } else if (next === 'lost' && !lost && !empty) {
      release()
      setLostReports({...lostReports, [index]: lastReport})
      setScene('lost')
      setPhase('ready')
      setStoppedAt(playing || busy ? current() : null)
      setSave(false)
      setDuration(0)
      // 只推进演示时钟，保留手机最后一次实际展示的报告。
      advance.current += 46
      setNow(current())
      record('超过 45 秒未收到设备报告', '服务端')
    } else reset(next, phones[index].offline ? 0 : index)
  }

  function choose(i: number) {
    if (i !== index) reset(devices[i].offline ? 'lost' : 'normal', i)
  }

  function adjust(value: number) {
    player.current?.setVolume(value)
    setVolume(value)
    setMuted(false)
  }

  function toggleMute() {
    if (!volume) return adjust(45)
    player.current?.setVolume(muted ? volume : 0)
    setMuted(!muted)
  }

  function toggleSave() {
    setSave(!save)
    record(save ? '已关闭本端保存模拟' : '仅模拟在线保存，不会写入文件')
  }

  return {
    now, index, scene, phase, devices, device: devices[index], lastReport, stoppedAt,
    lost, full, empty, entries, interrupted, playing, busy, duration, save, saving, volume,
    muted: muted || !volume, adjust, toggleMute, toggleSave, choose, changeScene, listen, end,
  }
}

export type Listening = ReturnType<typeof useListening>
