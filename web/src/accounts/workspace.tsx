import { useEffect, useState } from 'react'
import { Icon } from '../icons'
import type { Run } from './access'
import type { Device, Preview } from './preview'

export type Confirm = (title: string, description: string, action: () => void, success: string) => void
type Props = {api: Preview, run: Run, confirm: Confirm}
const time = (value?: number) => value ? new Date(value).toLocaleString('zh-CN', {hour12:false}) : '暂无记录'
function connection(d: Device, now: number) {
  return !d.report ? '未知' : now - d.report >= 45000 ? '失联' : '在线'
}

export function Devices({api,run,confirm}: Props) {
  const [items,setItems] = useState(api.me!.devices)
  const [selected,setSelected] = useState(items[0]?.id)
  const [now,setNow] = useState(Date.now)
  const [guide,setGuide] = useState(false)
  useEffect(() => {
    const timer = window.setInterval(() => setNow(Date.now()),1000)
    return () => window.clearInterval(timer)
  },[])
  const current = items.find(d => d.id === selected)
  const live = current && connection(current,now) === '在线'
  function unbind(device: Device) {
    confirm('确认解绑「' + device.name + '」？','本账号将失去对这台设备的访问权限。恢复关联需持机人重新配对。解绑不删除原机录音。',() => {
      const next = api.unbind(device.id)
      setItems(next)
      setSelected(next[0]?.id)
    },'已解除设备关联。')
  }
  return <>
    <div className="rg-row spread">
      <h1>设备管理</h1><div className="rg-row">
        <button className="rg-light" onClick={() => run(() => setItems(api.devices()), '已刷新，报告时间以设备记录为准。')}>刷新列表</button>
        <button className="rg-primary" aria-expanded={guide} onClick={() => setGuide(!guide)}>{guide ? '收起说明' : '如何配对'}</button>
      </div>
    </div>
    {(guide || !items.length) && <section className="rg-card rg-stack">
      <h2>在要配对的手机上操作</h2>
      <p>登录同一账号，选择监测端或主控，填写设备名称，再在 5 分钟内由持机人确认。配对不会开启麦克风。</p>
      <p className="rg-sub">两端演示数据独立。这里仅展示当前样例账号的设备，手机演示的配对不会同步到此页。</p>
    </section>}
    {!items.length ? <h2>暂无已配对设备</h2> : <div className="rg-devices">
      <section className="rg-list rg-card">
        <h2>已配对 · {items.length}</h2>
        {items.map(d => <button key={d.id} aria-pressed={d.id === selected} onClick={() => run(() => setSelected(d.id))}>
          <Icon name="phone" size={24}/><span><strong>{d.name}</strong><small>{d.platform} · {d.role} · {connection(d,now)}</small></span>
        </button>)}
      </section>
      {current && <section className="rg-detail rg-card rg-stack">
        <div className="rg-row spread"><h2>{current.name}</h2><span className={live ? 'rg-good' : 'rg-warn'}>{connection(current,now)}</span></div>
        <div className="rg-report">
          <span><Icon name="microphone"/>当前采集<strong>{live ? '采集中' : '未知'}</strong></span>
          <span><Icon name="storage"/>当前写入<strong>{live ? '写入中' : '未知'}</strong></span>
          <span><Icon name="headset"/>主控播放<strong>未知</strong></span>
        </div>
        <h2>设备最后报告</h2>
        <dl>{[
          ['最近连接', time(current.connected)],['最后报告',time(current.report)],
          ['当时采集与存档', current.report ? '采集中 · 写入中' : '暂无记录'],
          ['最后可靠写入',time(current.write)],['最近异常',current.issue ? current.issue + ' · ' + time(current.report) : '暂无记录']
        ].map(([key,value]) => <div key={key}><dt>{key}</dt><dd>{value}</dd></div>)}</dl>
        <p className="rg-sub">{live ? '来源为模拟设备报告，45 秒无新报告后当前状态转为未知。' : current.report ? '超过 45 秒没有新报告。请在原机检查电量、网络和运行状态。' : '尚未收到设备报告。请在手机上核对角色和连接。'}</p>
        <div><button className="rg-danger" onClick={() => unbind(current)}>解除配对</button></div>
      </section>}
    </div>}
  </>
}

export function Security({api,run,confirm}: Props) {
  const [old,setOld] = useState('')
  const [next,setNext] = useState('')
  return <>
    <h1>账号安全</h1>
    <div className="rg-columns">
      <form autoComplete="off" className="rg-card rg-stack" onSubmit={e => {
        e.preventDefault()
        run(() => {api.change(old,next); setOld(''); setNext('')},'密码已更新，当前登录保留，其他会话已撤销（模拟）。')
      }}>
        <h2>修改密码</h2>
        <label>当前密码<input type="password" required value={old} maxLength={128} onChange={e => setOld(e.target.value)}/></label>
        <label>新密码<input type="password" required value={next} maxLength={128} onChange={e => setNext(e.target.value)} placeholder="15 至 128 个字符"/></label>
        <button className="rg-primary">保存新密码</button>
        <p className="rg-sub">改密后只保留当前登录。样例账号首次设置密码请先在登录页选择「忘记密码」。</p>
      </form>
      <section className="rg-stack">
        <div className="rg-card rg-stack"><h2>最近安全记录</h2>
          <dl>{api.me!.events.slice(0,6).map((entry,index) => <div key={index}><dt>{entry.kind}</dt><dd>{time(entry.time)}</dd></div>)}</dl>
        </div>
        <div className="rg-card rg-stack"><h2>会话管理</h2><p>若发现陌生登录，建议先改密，再退出全部会话。</p>
          <button className="rg-danger" onClick={() => confirm('退出全部会话？','包括当前浏览器在内的所有设备都要重新登录，已有收听和控制权限将失效。',() => api.end(),'已退出全部会话，请重新登录。')}>退出全部会话</button>
        </div>
      </section>
    </div>
  </>
}

export function Admin({api,run,confirm}: Props) {
  const [data,setData] = useState(() => api.adminData())
  const [ticket,setTicket] = useState('')
  function refresh() {setTicket(''); setData(api.adminData())}
  return <>
    <div className="rg-row spread"><h1>管理员</h1><button className="rg-light" onClick={() => run(refresh)}>刷新管理列表</button></div>
    <p>管理权限仅限普通账号状态和邀请码。个人设备与资料按账号隔离。</p>
    <section className="rg-card rg-stack">
      <h2>普通账号</h2>
      {data.accounts.map(a => <div className="rg-row spread rg-entry" key={a.id}>
        <span>{a.label} · {a.enabled ? '已启用' : '已停用'}</span>
        <button className={a.enabled ? 'rg-danger':'rg-light'} onClick={() =>
          confirm((a.enabled ? '停用' : '启用') + ' ' + a.label + '？',a.enabled ? '该账号的现有会话将失效，无法继续登录。' : '允许该账号重新登录。',() => {api.setEnabled(a.id,!a.enabled);refresh()},'账号状态已更新。')
        }>{a.enabled ? '停用账号' : '启用账号'}</button>
      </div>)}
    </section>
    <section className="rg-card rg-stack">
      <div className="rg-row spread"><h2>一次性邀请码</h2>
        <button className="rg-primary" onClick={() => run(() => {const value = api.createInvitation();refresh();setTicket(value)})}>创建邀请码</button></div>
      {ticket && <div className="rg-note">仅显示这一次，7 天内可用。<code>{ticket}</code> <button className="rg-link" onClick={() => setTicket('')}>隐藏</button></div>}
      {!data.invitations.length && <p className="rg-sub">暂无邀请码。注册时也可留空。</p>}
      {data.invitations.map(i => <div className="rg-row spread rg-entry" key={i.id}>
        <span>编号 {i.id} · {i.state} · {time(i.expires)} 到期</span>
        {i.state === '有效' && <button className="rg-danger" onClick={() => confirm('撤销邀请码 ' + i.id + '？','撤销后不能再用此码注册。',() => {api.revoke(i.id);refresh()},'已撤销邀请码。')}>撤销邀请码</button>}
      </div>)}
    </section>
  </>
}
