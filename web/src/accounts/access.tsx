import { useState } from 'react'
import { normalize, operator, sample, type Channel, type Method, type Preview } from './preview'
import { Icon } from '../icons'

export type Run = (action: () => void, success?: string) => void
type AccessProps = {api: Preview, run: Run, notice: React.ReactNode}
const titles = {login:'验证码登录', password:'密码登录', register:'注册账号', reset:'找回密码'}

export function Access({api, run, notice}: AccessProps) {
  const [channel, setChannel] = useState<Channel>('email')
  const [method, setMethod] = useState<Method>('login')
  const [address, setAddress] = useState('')
  const [code, setCode] = useState('')
  const [password, setPassword] = useState('')
  const [invitation, setInvitation] = useState('')
  const login = method === 'password' || method === 'login'
  function clear() {
    setCode('')
    setPassword('')
    setInvitation('')
    api.clearChallenge()
  }
  function switchTo(next: Method, target = channel) {
    run(() => {
      clear()
      if (target !== channel) setAddress('')
      setChannel(target)
      setMethod(next)
    })
  }
  function send() {
    run(() => {
      api.send(normalize(channel, address), method)
      setCode('')
    }, '已放入演示收信盒，5 分钟内有效。')
  }
  function choose(id: string) {
    run(() => {
      clear()
      setAddress(id)
      setChannel('email')
      setMethod('login')
      api.send(id, 'login')
      setCode(api.inbox())
    }, '已填入样例账号和临时登录码，点击登录即可体验。')
  }
  function submit() {
    run(() => {
      api.authenticate(normalize(channel, address), method, code, password, invitation)
      clear()
      setMethod('password')
    }, login ? '' : method === 'reset' ? '已重置，旧会话失效。请重新登录。' : '注册成功，请使用新密码登录。')
  }
  return <main className="access">
    <section className="welcome">
      <span className="rg-kicker"><Icon name="monitor" /> Windows 主控</span>
      <h1>管理你的房间设备</h1>
      <p>在手机上确认配对，再从这里核对设备的连接、采集和存档报告。</p>
      <div className="rg-path" aria-hidden="true"><Icon name="phone" size={31}/>
        <div>{[8,12,20,34,22,8,18,30,44,24,16,8,20,34,18,8].map((height,i) => <b key={i} style={{height}} />)}</div>
        <Icon name="monitor" size={32}/></div>
      <div className="examples"><h2>使用样例账号</h2>
        <p>仅在当前页面演示。刷新后重置，请勿输入真实资料。</p>
        <div className="rg-row"><button onClick={() => choose(sample)}>普通用户</button>
        <button onClick={() => choose(operator)}>管理员</button></div>
      </div>
    </section>
    <section className="access-form">
      <div className="rg-row spread"><h2>{login ? '登录' : titles[method]}</h2>
        <button className="rg-link" onClick={() => switchTo(login ? 'register' : 'login')}>{login ? '注册账号' : '返回登录'}</button>
      </div>
      <div className="rg-toggle" aria-label="账号类型">
        {(['email','phone'] as const).map(c => <button key={c} aria-pressed={channel === c} onClick={() => switchTo(method, c)}>{c === 'email' ? '邮箱' : '手机号'}</button>)}
      </div>
      <form className="rg-stack" autoComplete="off" noValidate onSubmit={e => {e.preventDefault(); submit()}}>
        <label>{channel === 'email' ? '邮箱地址' : '手机号码'}
          <input value={address} type={channel === 'email' ? 'email' : 'tel'} maxLength={254}
            onChange={e => {setAddress(e.target.value); setCode(''); api.clearChallenge(); run(() => {})}}
            placeholder={channel === 'email' ? 'name@example.com' : '大陆手机号或带国际区号'} required/>
        </label>
        {method !== 'password' && <div className="rg-code">
          <label>{method === 'login' ? '登录验证码' : method === 'reset' ? '找回专用验证码' : '注册验证码'}
            <input value={code} inputMode="numeric" autoComplete="off" maxLength={6} placeholder="6 位数字" required
              onChange={e => setCode(e.target.value.replace(/\D/g,''))}/></label>
          <button className="rg-light" type="button" onClick={send}>{api.inbox() ? '重新获取' : '获取验证码'}</button>
          {api.inbox() && <button className="rg-link" type="button" onClick={() => setCode(api.inbox())}>从演示收信盒填入</button>}
        </div>}
        {method !== 'login' && <label>{login ? '密码' : '设置新密码'}<input type="password" autoComplete="off" value={password} onChange={e => setPassword(e.target.value)} required maxLength={128} placeholder={login ? '输入密码' : '15 至 128 个字符'}/></label>}
        {method === 'register' && <label>邀请码（选填）<input value={invitation} maxLength={100} onChange={e => setInvitation(e.target.value)} placeholder="可留空"/></label>}
        {notice}
        <button className="rg-primary">{login ? '登录' : method === 'reset' ? '重置密码' : '确认注册'}</button>
      </form>
      {login && <div className="rg-row spread"><button className="rg-link" onClick={() => switchTo(method === 'login' ? 'password':'login')}>{method === 'login' ? '密码登录' : '验证码登录'}</button>
        <button className="rg-link" onClick={() => switchTo('reset')}>忘记密码</button></div>}
      <p className="rg-sub">本地预览 · 不会发送短信或邮件</p>
    </section>
  </main>
}
