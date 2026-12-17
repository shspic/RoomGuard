import {useEffect, useState} from 'react'
import {Icon} from '../icons'
import {installation, request, type Account} from './api'

type Mode='login'|'password'|'register'|'reset'
export function Login({onLogin,initial}:{onLogin:(account:Account)=>void, initial:string}) {
  const [mode,setMode]=useState<Mode>('password')
  const [channel,setChannel]=useState('email')
  const [address,setAddress]=useState('')
  const [code,setCode]=useState('')
  const [challenge,setChallenge]=useState('')
  const [resendAt,setResendAt]=useState(0)
  const [remaining,setRemaining]=useState(0)
  const [password,setPassword]=useState('')
  const [invitation,setInvitation]=useState('')
  const [busy,setBusy]=useState(false)
  const [note,setNote]=useState(initial)
  const login=mode==='login'||mode==='password'
  useEffect(()=>{
    if(!resendAt)return
    const timer=window.setInterval(()=>{
      const seconds=Math.max(0,Math.ceil((resendAt-Date.now())/1000))
      setRemaining(seconds)
      if(!seconds)setResendAt(0)
    },1000)
    return ()=>window.clearInterval(timer)
  },[resendAt])
  function clearChallenge(){setCode('');setChallenge('');setNote('');setResendAt(0);setRemaining(0)}
  function reset(next:Mode) {
    clearChallenge()
    setMode(next)
    setPassword('')
    setInvitation('')
  }
  async function act(send=false) {
    if(busy||(send&&remaining>0))return
    setBusy(true)
    setNote('')
    try {
      const target={channel,address:address.trim()}
      if(!target.address)throw Error('请先填写账号。')
      if(send){
        const data=await request<{challenge_id:string}>('auth/challenges',{...target,purpose:mode})
        setCode('')
        setChallenge(data.challenge_id)
        setResendAt(Date.now()+60000)
        setRemaining(60)
        setNote('请求已受理。请查看'+(channel==='email'?'邮箱及垃圾邮件':'手机短信')+'，验证码 5 分钟内有效。')
        return
      }
      if(mode!=='password'&&(!challenge||!/^[0-9]{6}$/.test(code)))throw Error('请获取并填写本次操作的 6 位验证码。')
      const proof={challenge_id:challenge,code}
      if(login){
        await request('auth/login',{...target,client:'web',device_id:installation(),...(mode==='login'?proof:{password})})
        setPassword('')
        clearChallenge()
        onLogin(await request<Account>('auth/me'))
      } else {
        if([...password].length<15)throw Error('新密码需 15 至 128 个字符。')
        if(mode==='register')await request('auth/register',{...target,...proof,password,invitation:invitation.trim()||null})
        else await request('auth/password/reset',{...target,...proof,new_password:password})
        reset('password')
        setNote(mode==='register'?'已注册，请用新密码登录。':'已重置密码，旧会话已失效，请重新登录。')
      }
    } catch(e){setNote((e as Error).message)}
    finally{setBusy(false)}
  }
  return <main className="access">
    <section className="welcome">
      <span className="rg-kicker"><Icon name="monitor"/> 私网主控</span>
      <h1>管理你的房间设备</h1>
      <p>在手机上确认配对，然后在这里核对设备连接、采集和写入报告。</p>
      <div className="rg-path" aria-hidden="true"><Icon name="phone" size={31}/>
        <div>{[8,12,20,34,22,8,18,30,44,24,16,8,20,34,18,8].map((height,i)=><b key={i} style={{height}}/>)}</div>
        <Icon name="monitor" size={32}/></div>
      <div className="examples"><h2>连接到本机服务</h2><p>{location.host}</p></div>
    </section>
    <fieldset className="access-form" disabled={busy}>
      <div className="rg-row spread"><h2>{login?'登录':mode==='register'?'注册账号':'找回密码'}</h2>
        <button className="rg-link" onClick={()=>reset(login?'register':'password')}>{login?'注册账号':'返回登录'}</button></div>
      <div className="rg-toggle">{['email','phone'].map(c=><button key={c} aria-pressed={channel===c}
        onClick={()=>{if(channel!==c){setAddress('');setChannel(c);reset(mode)}}}>{c==='email'?'邮箱':'手机号'}</button>)}</div>
      <form className="rg-stack" onSubmit={e=>{e.preventDefault();void act()}}>
        <label>{channel==='email'?'邮箱地址':'手机号码'}<input required autoComplete="username" type={channel==='email'?'email':'tel'} value={address}
          onChange={e=>{clearChallenge();setAddress(e.target.value)}} maxLength={254}/></label>
        {mode!=='password'&&<div className="rg-code">
          <label>{mode==='register'?'注册验证码':mode==='reset'?'找回专用验证码':'登录验证码'}<input autoComplete="one-time-code"
            value={code} onChange={e=>setCode(e.target.value)} inputMode="numeric" pattern="[0-9]{6}" maxLength={6} required/></label>
          <button type="button" className="rg-light" disabled={remaining>0} onClick={()=>void act(true)}>{remaining?remaining+' 秒后重发':challenge?'重新获取':'获取验证码'}</button>
        </div>}
        {mode!=='login'&&<label>{login?'密码':'设置新密码'}<input type="password" required maxLength={128}
          autoComplete={login?'current-password':'new-password'} placeholder={login?'输入密码':'15 至 128 个字符'} value={password} onChange={e=>setPassword(e.target.value)}/></label>}
        {mode==='register'&&<label>邀请码（选填）<input autoComplete="off" maxLength={100} value={invitation} onChange={e=>setInvitation(e.target.value)}/></label>}
        {note&&<div role="status" className="rg-note">{note}</div>}
        <button className="rg-primary">{busy?'请求中…':login?'登录':mode==='register'?'确认注册':'重置密码'}</button>
      </form>
      {login&&<div className="rg-row spread"><button className="rg-link" onClick={()=>reset(mode==='password'?'login':'password')}>{mode==='password'?'验证码登录':'密码登录'}</button>
        <button className="rg-link" onClick={()=>reset('reset')}>忘记密码</button></div>}
    </fieldset>
  </main>
}
