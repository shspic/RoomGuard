import { useLayoutEffect, useRef, useState } from 'react'
import { createRoot } from 'react-dom/client'
import { Brand, Icon, type SymbolName } from './icons'
import { clock, scenes, useListening, type Listening, type Scene } from './demo'
import { peaks, seconds } from './sample'
import './style.css'

type Layout = 'A' | 'B'
type Panel = 'devices' | 'details' | number
type Controls = { s: Listening }

function Header({ s, layout, change, dark, toggle }: Controls & {
  layout: Layout, change: (layout: Layout) => void, dark: boolean, toggle: () => void
}) {
  const theme = dark ? '切换浅色主题' : '切换深色主题'
  return <header className="top">
    <Brand /><span className="page-name">收听台</span>
    <div className="layouts" role="group" aria-label="布局">
      {(['A', 'B'] as const).map(value => {
        const title = value === 'A' ? '侧栏' : '并排'
        return <button key={value} aria-pressed={layout === value} aria-label={value + ' ' + title}
          onClick={() => change(value)}>
          <Icon name={value === 'A' ? 'sidebar' : 'columns'} size={17} />{value}<span>{title}</span>
        </button>
      })}
    </div>
    <div className="preview">
      <span><i />示例数据</span>
      <label className="scene">
        <select aria-label="演示场景" value={s.scene} onChange={e => s.changeScene(e.target.value as Scene)}>
          {Object.entries(scenes).map(([id, name]) => <option key={id} value={id}>{name}</option>)}
        </select>
        <Icon name="down" size={16} />
      </label>
    </div>
    <button className="icon theme" aria-label={theme} title={theme} onClick={toggle}>
      <Icon name={dark ? 'sun' : 'moon'}/>
    </button>
  </header>
}

function Presence({ offline }: { offline: boolean }) {
  return <span className={'presence' + (offline ? ' away' : '')}><i />{offline ? '失联' : '在线'}</span>
}

type Pick = { pick: (index: number) => void }

function Devices({ s, pick }: Controls & Pick) {
  return <div className="devices" role="group" aria-label="已配对设备">
    {s.devices.map((phone, i) =>
      <button className="device" key={phone.model} title={phone.name} aria-pressed={s.index === i}
        onClick={() => pick(i)}>
        <span className="phone-icon"><Icon name="phone" size={24}/></span>
        <span className="device-text"><b>{phone.name}</b><span>{phone.os}</span></span>
        <Presence offline={phone.offline}/>
      </button>
    )}
  </div>
}

function DeviceNav({ s, pick, layout }: Controls & Pick & { layout: Layout }) {
  return <nav aria-label="设备选择" className={layout === 'A' ? 'rail' : 'strip'}>
    <h2>配对设备 <span className="count">{s.devices.length}</span></h2>
    <Devices s={s} pick={pick} />
    <div className="local"><Icon name="shield" size={21}/>
      <div><b>本地预览</b><p>仅播放合成雨声，不访问麦克风</p></div>
    </div>
  </nav>
}

function Heading({ s, show }: Controls & { show: (panel: Panel) => void }) {
  return <div className="heading">
    <div className="heading-text">
      <div className="title"><h1 title={s.device.name}>{s.device.name}</h1><Presence offline={s.lost}/></div>
      <p>{s.device.model} · {s.device.os}<span>最后报告 <time>{clock(s.lastReport)}</time></span></p>
    </div>
    <div className="actions">
      <button className="outline switch" aria-label="切换设备" onClick={() => show('devices')}>
        <Icon name="switch" size={17}/><span>切换设备</span>
      </button>
      <button className="outline" aria-label="设备详情" onClick={() => show('details')}>
        <Icon name="info" size={17}/><span>设备详情</span>
      </button>
    </div>
  </div>
}

const levels = peaks(216)
const highest = Math.max(...levels)

function Waveform({ playing }: {playing: boolean}) {
  return <div className="wave" aria-hidden="true">
    <div className="signal">
      <svg width="100%" height="100%" viewBox="0 0 1080 118" preserveAspectRatio="none">
        <defs>
          <linearGradient id="spectrum">
            <stop stopColor="#51bfb8"/><stop offset=".35" stopColor="#83f8ce"/>
            <stop offset=".71" stopColor="#6af4d9"/><stop offset="1" stopColor="#50b9d0"/>
          </linearGradient>
        </defs>
        <g fill="url(#spectrum)">
          {levels.map((v, i) => {
            const height = Math.max(4, 113 * Math.pow(v / highest, .87))
            return <rect key={i} x={1 + i * 5} y={(118 - height) / 2} width="3" height={height} rx="1.5"/>
          })}
        </g>
      </svg>
      {playing && <div className="cursor" style={{animationDuration: seconds + 's'}}/>}
    </div>
    <div className="ticks">{[0, 2, 4, 6, 8, 10, 12].map(t => <time key={t}>{clock(t).slice(3)}</time>)}</div>
  </div>
}

function PlayButton({ s }: Controls) {
  if (s.lost || s.full) {
    const other = s.index === 2
    return <button className="primary" onClick={() => other ? s.choose(0) : s.changeScene('normal')}>
      <Icon name={other ? 'switch' : 'retry'} size={17}/>{other ? '切回主卧备用机' : '恢复正常示例'}
    </button>
  }
  const stopping = s.busy || s.playing
  const label = s.busy ? '取消连接' : s.playing ? '结束收听' : s.interrupted ? '重新收听' : '连接并收听'
  return <div className="play-actions">
    {s.interrupted && <button className="end" onClick={s.end}>结束收听</button>}
    <button className="primary" onClick={stopping ? s.end : s.listen}>
      <Icon name={stopping ? 'stop' : 'play'} size={18}/>{label}
    </button>
  </div>
}

function Player({ s }: Controls) {
  const unavailable = s.full || s.lost
  const status = s.lost ? '设备失联' : s.full ? '收听已满' : s.interrupted ? '播放中断' :
    s.busy ? '正在连接' : s.playing ? (s.muted ? '播放中 · 已静音' : '正在收听') :
    s.phase === 'ended' ? '已结束收听' : '准备收听'
  return <section className={'player' + (unavailable || s.interrupted ? ' warn' : '')} aria-label="收听播放器">
    <div className="player-top">
      <span className="player-state" role="status">
        <Icon name={unavailable || s.interrupted ? 'alert' : 'headset'} size={24}/>{status}
      </span>
      <span className="sample">本地雨声样例</span>
      <time aria-label="收听时长">{clock(s.duration)}</time>
    </div>
    <Waveform playing={s.playing}/>
    <div className="controls">
      <div className="volume">
        <button className="icon" onClick={s.toggleMute} aria-label={s.muted ? '取消静音' : '静音'}>
          <Icon name={s.muted ? 'mute' : 'sound'} size={22}/>
        </button>
        <input aria-label="音量" type="range" min="0" max="100" value={s.muted ? 0 : s.volume}
          style={{ backgroundSize: (s.muted ? 0 : s.volume) + '% 4px, 100% 4px' }}
          onChange={e => s.adjust(e.target.valueAsNumber)}/>
      </div>
      <button className="save" role="switch" aria-label="在线保存录音到本地（模拟）" aria-checked={s.save}
        disabled={unavailable} onClick={s.toggleSave}><span className="track" />
        {s.saving ? '正在保存' : '在线保存到本地'}<small>模拟</small>
      </button>
      <PlayButton s={s}/>
    </div>
  </section>
}

function notice(s: Listening) {
  if (s.lost) return '已超过 45 秒没有新报告。' + clock(s.lastReport) +
    ' 手机还在采集和写入，当前情况未知。请检查手机电量和网络。'
  if (s.full) return '已有 4 台主控在收听。请等一个名额空出，或选择其他设备。'
  if (s.phase === 'error') return '浏览器未能继续播放样例。请检查浏览器声音权限，再点「重新收听」。'
  if (s.interrupted) return clock(s.stoppedAt!) + ' 本端播放中断。手机在 ' + clock(s.lastReport) +
    ' 报告仍在写入。请检查本端网络后重新收听。'
  if (s.save) return '这里只演示保存开关，不会写入录音文件。' +
    (s.playing && s.muted ? '本端已静音。' : '')
  if (s.phase === 'ended') return '本端已断开，手机监测和其他主控的收听不受影响。'
  if (s.playing && s.muted) return '本端已静音。取消静音后可继续听雨声。'
  return null
}

type Signal = { icon: SymbolName, title: string, value: string, detail: string, tone?: string }

function Evidence({ s }: Controls) {
  const reported = clock(s.lastReport)
  const past = s.lost ? '上次' : '手机'
  const current = s.playing ? (s.muted ? '已静音' : '播放中') : s.busy ? '连接中' :
    s.interrupted ? '已中断' : s.stoppedAt ? '已结束' : '未播放'
  const items: Signal[] = [
    { icon: 'monitor', title: '本端播放', value: current,
      detail: '浏览器 ' + clock(s.stoppedAt ?? s.now), tone: s.interrupted ? 'caution' : s.playing && !s.muted ? 'ok' : 'idle' },
    { icon: 'microphone', title: '手机采集', value: s.lost ? '未知' : '采集中',
      detail: past + ' ' + reported },
    { icon: 'storage', title: '手机写入', value: s.lost ? '未知' : '写入中',
      detail: past + ' ' + reported },
    { icon: 'wifi', title: '设备网络', value: s.lost ? '失联' : '在线',
      detail: '服务端 ' + (s.lost ? clock(s.now) : reported) },
  ]
  return <section className="evidence">
    <h2>状态明细</h2>
    <div className="signals">
      {items.map(item => <div className={'signal-item ' + (item.tone || (s.lost ? 'caution' : 'ok'))} key={item.title}>
        <span className="signal-title"><Icon name={item.icon} size={19}/>{item.title}</span>
        <strong><i />{item.value}</strong><span className="signal-time">{item.detail}</span>
      </div>)}
    </div>
  </section>
}

function Activity({ s }: Controls) {
  const rows = [
    ...s.entries,
    {at: s.lastReport, text: s.lost ? '最后报告显示采集和写入正常' : '麦克风采集正常，录音正在写入手机', source: '监测端'},
    {at: s.lastReport - 15, text: '收到设备心跳', source: '服务端'},
  ].sort((a, b) => b.at - a.at).slice(0, 3)
  return <section className="activity">
    <h2>最近动态</h2>
    <ol>{rows.map((row, i) => <li key={i}>
      <time>{clock(row.at)}</time><span>{row.source}</span><p>{row.text}</p>
    </li>)}</ol>
  </section>
}

function Details({ s }: Controls) {
  const state = s.lost ? '超过 45 秒未收到报告' : s.interrupted ? '本端播放中断' :
    s.full ? '收听名额已满' : s.entries.find(e => e.text.includes('中断') || e.text.includes('未能'))?.text ?? '暂无异常'
  return <><dl>
    <dt>设备名称</dt><dd>{s.device.name}</dd>
    <dt>型号与平台</dt><dd>{s.device.model} · {s.device.os}</dd>
    <dt>最近连接</dt><dd>{s.device.joined}</dd>
    <dt>最后报告</dt><dd>{clock(s.lastReport)} · 采集中、写入中</dd>
    <dt>最近异常</dt><dd>{state}</dd>
  </dl><p>设备状态和时间均为模拟。写入报告只说明当时的状态，可回放范围需在录音库核对封存片段。</p></>
}

function Modal({ s, panel, pick, close }: Controls & Pick & {panel: Panel, close: () => void}) {
  const ref = useRef<HTMLDialogElement>(null)
  useLayoutEffect(() => {
    const dialog = ref.current!
    dialog.showModal()
    return () => dialog.close()
  }, [])
  const title = panel === 'devices' ? '切换设备' : panel === 'details' ? '设备详情' : '切换收听设备？'
  return <dialog ref={ref} aria-labelledby="dialog-title" onCancel={close}>
    <div className="dialog-heading"><h2 id="dialog-title">{title}</h2>
      <button className="icon" aria-label="关闭" onClick={close}><Icon name="close"/></button>
    </div>
    {panel === 'devices' ? <Devices s={s} pick={pick}/> : panel === 'details' ? <Details s={s}/> :
      <>
        <p>从「{s.device.name}」切换到「{s.devices[panel].name}」将
          {s.busy ? '取消本端连接' : s.playing || s.interrupted ? '结束本端收听' : '关闭本端保存开关'}
          {s.save && (s.busy || s.playing || s.interrupted) && '，并关闭本端保存开关'}。手机监测和其他主控不受影响。</p>
        <p>切换后需手动连接，新设备不会自动播放。</p>
        <div className="confirm">
          <button className="outline" onClick={close}>取消</button>
          <button className="primary" onClick={() => { s.choose(panel); close() }}>确认切换</button>
        </div>
      </>}
  </dialog>
}

function App() {
  const s = useListening()
  const [layout, setLayout] = useState<Layout>(() => location.hash === '#B' ? 'B' : 'A')
  const [dark, setDark] = useState(false)
  const [panel, setPanel] = useState<Panel | null>(null)

  function pick(next: number) {
    if (next !== s.index && (s.playing || s.busy || s.interrupted || s.save)) setPanel(next)
    else {
      s.choose(next)
      setPanel(null)
    }
  }
  const message = notice(s)
  return <div className={'app layout-' + layout + (dark ? ' dark' : '')}>
    <Header s={s} layout={layout} change={setLayout} dark={dark} toggle={() => setDark(!dark)}/>
    {s.empty ? <main className="empty">
      <Icon name="phone" size={46}/><h1>暂无配对设备</h1>
      <p>在监测手机上确认配对后，即可在这里选择设备。</p>
      <button className="primary" onClick={() => s.changeScene('normal')}>查看示例设备</button>
    </main> : <div className="workspace">
      <DeviceNav s={s} pick={pick} layout={layout}/>
      <main>
        <Heading s={s} show={setPanel}/>
        {message && <p role="status" className={'notice' + (s.lost || s.full || s.interrupted ? ' caution' : '')}>
          <Icon name={s.lost || s.full || s.interrupted ? 'alert' : 'info'} size={18}/>{message}
        </p>}
        <div className="grid">
          <Player s={s}/>
          <Evidence s={s}/>
          <Activity s={s}/>
        </div>
      </main>
    </div>}
    {panel !== null && <Modal key={panel} s={s} panel={panel} pick={pick} close={() => setPanel(null)}/>}
  </div>
}

createRoot(document.getElementById('root')!).render(<App/>)
