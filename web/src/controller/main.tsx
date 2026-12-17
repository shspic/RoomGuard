import {useCallback, useEffect, useRef, useState} from 'react'
import {createRoot} from 'react-dom/client'
import {Brand, Icon} from '../icons'
import {Failure,label,list,request,time,type Account,type Device,type Event,type Status,type Ticket} from './api'
import {Login} from './login'
import {Controls,Desk,Microphone,Recordings} from './media'
import {Analysis,AnalysisNotice} from './Analysis'
import {Operations,Notices} from './Operations'
import '../style.css'
import '../accounts/styles.css'
import './connected.css'

const tabs=['设备管理','录音库','账号安全','异常事件','模型与分析','管理员']
const expired=(e:unknown)=>e instanceof Failure && ['session_expired','login_required','account_changed','ambiguous_session'].includes(e.code)

function Workspace({user,leave}:{user:Account,leave:(note:string)=>void}) {
  const owner=user.account_id
  const [,render]=useState(0)
  const [desk]=useState(()=>new Desk(owner,()=>render(v=>v+1)))
  const player=desk.player
  useEffect(()=>{
    desk.prepare()
    const exit=()=>desk.dispose()
    window.addEventListener('pagehide',exit)
    return ()=>{window.removeEventListener('pagehide',exit);exit()}
  },[desk])
  const [tab,setTab]=useState(0)
  const [devices,setDevices]=useState<Device[]>([])
  const [selected,setSelected]=useState('')
  const [status,setStatus]=useState<Status>()
  const [events,setEvents]=useState<Event[]>([])
  const [accounts,setAccounts]=useState<Account[]>([])
  const [tickets,setTickets]=useState<Ticket[]>([])
  const [code,setCode]=useState('')
  const [note,setNote]=useState('')
  const [error,setError]=useState('')
  const [pending,setPending]=useState(false)
  const [checked,setChecked]=useState('')
  const [guide,setGuide]=useState(false)
  const [rev,setRev]=useState(0)
  const dialog=useRef<HTMLDialogElement>(null)
  const picker=useRef<HTMLDialogElement>(null)
  const [action,setAction]=useState<{title:string,desc:string,run:()=>Promise<string>}>()
  useEffect(()=>{if(action)dialog.current?.showModal()},[action])

  useEffect(()=>{
    let stopped=false
    let timer:number
    async function update(){
      if(pending)return
      try {
        if(tab===0||tab===3) {
          const items=await list<Device>('devices',owner)
          const id=items.find(d=>d.device_id===selected)?.device_id??items[0]?.device_id
          const detail=id ? await request<Status>('devices/'+id+'/status',undefined,owner):undefined
          if(stopped)return
          if((selected&&selected!==id)||(player.source&&(player.source.device_id!==id||detail?.role!=='monitor')))desk.change()
          setDevices(items);setStatus(detail)
          setSelected(id??'')
        } else if(tab===1||tab===4) {
          await request('auth/me',undefined,owner)
          if(stopped)return
        } else if(tab===2) {
          const feed=await request<Event[]>('auth/security-events',undefined,owner)
          if(stopped)return
          setEvents(feed)
        } else {
          const [people,invites]=await Promise.all([list<Account>('admin/accounts',owner),list<Ticket>('admin/invitations',owner)])
          if(stopped)return
          setAccounts(people.filter(a=>!a.is_admin));setTickets(invites)
        }
        setChecked(new Date().toISOString())
        setError('')
      } catch(e){
        if(stopped)return
        if(expired(e)){leave('登录已失效或账号已切换，请重新登录。');return}
        setError((e as Error).message)
        setStatus(undefined);setDevices([]);setAccounts([]);setEvents([]);setTickets([]);setCode('')
      } finally {
        if(!stopped) timer=window.setTimeout(update,10000)
      }
    }
    void update()
    return ()=>{stopped=true;clearTimeout(timer)}
  },[owner,tab,selected,rev,pending,leave])

  async function execute(run:()=>Promise<string>){
    if(pending)return
    setPending(true);setNote('')
    try{setNote(await run())}
    catch(e){if(expired(e))leave('会话已失效，请重新登录。');else setNote((e as Error).message)}
    finally{setPending(false)}
  }
  function ask(title:string,desc:string,run:()=>Promise<string>){setAction({title,desc,run})}
  const reload=()=>{setRev(v=>v+1);setNote('')}
  const choice=status?.device_id
  function selectSource(id:string){
    picker.current?.close()
    if(id===choice)return
    const change=()=>{desk.change();setSelected(id);setStatus(undefined);reload()}
    if(player.source){
      ask('切换音源？','结束本端当前收听并封存已收部分。新设备需要重新连接和开启保存。',async()=>{
        change();return '已切换音源，请手动连接。'
      })
    }else change()
  }
  const deviceButtons=devices.map(d=><button disabled={pending} key={d.device_id} aria-pressed={choice===d.device_id} onClick={()=>selectSource(d.device_id)}>
    <Icon name="phone"/><span><strong>{d.name}</strong><small>{d.platform==='ios'?'iOS':'Android'} · {d.role==='monitor'?'监测端':'主控'} · {label(d.connection)}</small></span>
  </button>)
  return <div className="rg-shell">
    <nav><div className="rg-profile"><strong>{user.address}</strong><p>{user.is_admin?'管理员':'个人账号'}</p></div>
      {tabs.slice(0,user.is_admin?6:5).map((item,i)=><button key={item} disabled={pending} aria-current={i===tab?'page':undefined}
        onClick={()=>{setTab(i);setCode('');setError('');setChecked('');setStatus(undefined);setDevices([]);setAccounts([]);setEvents([]);setTickets([]);reload()}}>
        <Icon name={i===0?'phone':i===1?'storage':i===2?'monitor':'sidebar'}/>{item}</button>)}
    </nav>
    <main className="rg-content rg-stack">
      <div className="rg-row spread"><h1>{tabs[tab]}</h1><div className="rg-row">
        {tab===0&&<button className="rg-link" onClick={()=>setGuide(!guide)}>如何配对</button>}
        {tab===0&&<button className="rg-light" onClick={()=>{setTab(1);reload()}}>仅录音</button>}
        <button className="rg-light" disabled={pending} onClick={reload}>刷新</button></div></div>
      {note&&<div role="status" className="rg-note">{note}</div>}
      <Notices owner={owner} leave={leave}/>
      {tab!==4&&<AnalysisNotice owner={owner} open={()=>{setTab(4);reload()}}/>}
      {desk.fault&&<div className="rg-error" role="alert">{desk.fault}</div>}
      {desk.mic&&tab!==1&&<div className="rg-row rg-note">{desk.mic} · 本机麦克风
        <button className="rg-danger" onClick={()=>void desk.stopMic()}>停止仅录音</button></div>}
      {player.source&&(tab!==0||!status)&&<div className="rg-row rg-note">{player.source.name} · {player.title}
        <button className="rg-danger" onClick={()=>player.stop()}>结束收听</button></div>}
      {error?<div role="alert" className="rg-error">{error} 当前状态未知。</div>:
        <p className="rg-sub">{checked?'上次核对 '+time(checked)+' · 每 10 秒刷新':'正在核对…'}</p>}
      {(tab===0||tab===3)&&<>
        {(guide||(!error&&checked&&!devices.length))&&<div className="rg-card rg-stack">
          <h2>{devices.length?'在手机上确认配对':'暂无已配对设备'}</h2>
          <p>在手机连接 {location.host} 并登录同一账号。选择角色、核对名称并确认，再刷新这里。开始采集需要在手机上另行授权和启动。</p>
        </div>}
        {!!devices.length&&<div className="rg-devices">
        <section className="rg-list rg-card wide-devices"><h2>已配对 · {devices.length}</h2>{deviceButtons}</section>
        <button className="rg-light open-picker" onClick={()=>picker.current?.showModal()}><Icon name="switch"/>选择设备 · {devices.length}<Icon name="down"/></button>
        <dialog className="rg-list" ref={picker} aria-label="选择设备">
          <div className="rg-row spread"><h2>选择设备</h2><button className="icon" aria-label="关闭设备选择" onClick={()=>picker.current?.close()}><Icon name="close"/></button></div>
          {deviceButtons}
        </dialog>
        {status&&<section className="rg-detail rg-card rg-stack">
          <div className="rg-row spread"><h2>{status.name}</h2><span className={status.connection==='online'?'rg-good':'rg-warn'}>{label(status.connection)}</span></div>
          {tab===0&&<div className="rg-report">
            <span><Icon name="microphone"/>当前采集<strong>{label(status.current.capture)}</strong></span>
            <span><Icon name="storage"/>当前写入<strong>{label(status.current.writing)}</strong></span>
            <span><Icon name="headset"/>主控播放<strong>{player.source?player.title:player.interrupted&&player.title!=='已结束收听'?'播放中断':player.processed?'已结束':'未播放'}</strong></span>
            <span><Icon name="wifi"/>本端网络<strong>{player.source?player.link:'未连接'}</strong></span>
          </div>}
          {tab===0&&status.role==='monitor'&&<Controls desk={desk} device={status}/>}
          {status.role==='monitor'&&<Operations key={status.device_id+'-'+tab} desk={desk} device={status} eventsOnly={tab===3} checked={checked}/>}
          {tab===3&&status.role!=='monitor'&&<p>选择监测端查看异常事件和处理状态。</p>}
          <h2>设备最后报告</h2>
          <dl>{[['最近连接',time(status.last_connected_at)],['服务端收到',time(status.last_report_at)],['手机观察',time(status.observed_at)],
            ['当时采集与写入',label(status.last_snapshot?.capture)+' · '+label(status.last_snapshot?.writing)],
            ['最后可靠写入',time(status.last_snapshot?.last_reliable_write_at)],
            ['传输与声音提醒',label(status.last_snapshot?.transmission)+' · '+label(status.last_snapshot?.sound_alert)],
            ['管理界面',status.last_snapshot?(status.last_snapshot.locked?'已锁定':'未锁定')+(status.last_snapshot.protected?' · 防误触开启':''):'未知'],
            ['最近异常',status.last_issue?label(status.last_issue)+' · '+time(status.last_issue_at):'暂无记录']
          ].map(([k,v])=><div key={k}><dt>{k}</dt><dd>{v}</dd></div>)}</dl>
          <p>{status.next_step}</p>
          {tab===0&&<button disabled={pending} className="rg-danger" onClick={()=>ask('解除配对？',status.name+' 将失去当前关联及旧文件回放入口，重新配对也不恢复。解绑会断开在线访问，本机录音可能继续。如要停止，请先在手机上停止或核对停止回执，再确认需要的文件已导出。',async()=>{
            const pw=dialog.current?.querySelector<HTMLInputElement>('input')?.value
            await request('devices/'+status.device_id+'/unbind',{confirm:true,...pw?{current_password:pw}:{}},owner)
            desk.change()
            setStatus(undefined);setDevices([]);setSelected('')
            return '已解除配对。'
          })}>解除配对</button>}
        </section>}</div>}
      </>}
      {tab===1&&<><Microphone desk={desk}/><Recordings desk={desk}/></>}
      {tab===2&&<div className="rg-columns">
        <form className="rg-card rg-stack" onSubmit={e=>{
          e.preventDefault()
          const form=e.currentTarget
          const input=new FormData(form)
          void execute(async()=>{
            await request('auth/password/change',Object.fromEntries(input),owner)
            form.reset()
            return '密码已更新，其他会话已撤销。'
          })
        }}>
          <h2>修改密码</h2><label>当前密码<input name="current_password" autoComplete="current-password" type="password" required maxLength={128}/></label>
          <label>新密码<input name="new_password" autoComplete="new-password" type="password" required minLength={15} maxLength={128} placeholder="15 至 128 个字符"/></label>
          <button disabled={pending} className="rg-primary">保存新密码</button>
          <p className="rg-sub">改密仅保留当前登录。</p>
        </form>
        <section className="rg-stack"><div className="rg-card rg-stack"><h2>最近安全记录</h2>
          <dl>{events.slice(0,10).map((v,i)=><div key={i}><dt>{label(v.kind)}</dt><dd>{time(v.happened_at)}</dd></div>)}</dl></div>
          <button className="rg-danger" disabled={pending} onClick={()=>ask('退出全部会话？','包括当前端在内的所有设备都需要重新登录。',async()=>{
            await request('auth/logout-all',{confirm:true},owner);leave('已退出全部会话。');return ''
          })}>退出全部会话</button>
        </section>
      </div>}
      {tab===4&&<Analysis key={rev} desk={desk}/>}
      {tab===5&&user.is_admin&&<>
        <section className="rg-card rg-stack"><h2>普通账号</h2>
          {accounts.map(a=><div key={a.account_id} className="rg-row spread rg-entry">
            <span>{a.address} · {a.account_id.slice(0,8)} · {a.enabled?'已启用':'已停用'}</span>
            <button disabled={pending} className={a.enabled?'rg-danger':'rg-light'} onClick={()=>ask(a.enabled?'停用账号？':'启用账号？',
              a.address+' · '+a.account_id.slice(0,8)+(a.enabled?' 的现有会话将失效。':' 将可以重新登录。'),async()=>{
                await request('admin/accounts/'+a.account_id,{enabled:!a.enabled},owner,'PATCH')
                return '账号状态已更新。'
              })}>{a.enabled?'停用账号':'启用账号'}</button></div>)}
        </section>
        <section className="rg-card rg-stack"><div className="rg-row spread"><h2>一次性邀请码</h2>
          <button disabled={pending} className="rg-primary" onClick={()=>void execute(async()=>{
            setCode('');setCode((await request<{code:string}>('admin/invitations',{},owner)).code)
            return '仅展示一次，请妥善保管。'
          })}>创建邀请码</button></div>
          {code&&<div className="rg-note"><code>{code}</code><button className="rg-link" onClick={()=>{setCode('');setNote('')}}>隐藏</button></div>}
          {tickets.map(t=><div className="rg-row spread rg-entry" key={t.id}>
            <span>{t.id.slice(0,8)} · {t.used_at?'已使用':t.revoked_at?'已撤销':time(t.expires_at)+' 到期'}</span>
            {!t.used_at&&!t.revoked_at&&Date.parse(t.expires_at)>Date.now()&&<button disabled={pending} className="rg-danger"
              onClick={()=>ask('撤销邀请码？','编号 '+t.id.slice(0,8)+' 将立即失效。',async()=>{
                await request('admin/invitations/'+t.id+'/revoke',{},owner);setCode('');return '已撤销邀请码。'
              })}>撤销邀请码</button>}
          </div>)}
        </section>
      </>}
    </main>
    <dialog ref={dialog} aria-labelledby="decision" onClose={()=>setAction(undefined)}>
      {action&&<div className="rg-stack"><h2 id="decision">{action.title}</h2><p>{action.desc}</p>
        {action.title==='解除配对？'&&<label>远程解绑 · 当前密码<input type="password" autoComplete="current-password" maxLength={128}/></label>}
        <div className="rg-row"><button className="rg-light" onClick={()=>dialog.current?.close()}>取消</button>
          <button className="rg-danger" disabled={pending} onClick={()=>{dialog.current?.close();void execute(action.run)}}>确认</button>
        </div></div>}
    </dialog>
  </div>
}

function App(){
  const [dark,setDark]=useState(matchMedia('(prefers-color-scheme: dark)').matches)
  const [user,setUser]=useState<Account|null>()
  const [note,setNote]=useState('')
  const leave=useCallback((message:string)=>{setUser(null);setNote(message)},[])
  useEffect(()=>{
    if(location.protocol!=='https:'){setNote('请从已配置的 HTTPS 私网入口打开主控。');return}
    request<Account>('auth/me').then(setUser).catch(e=>leave(expired(e)?'':e.message))
  },[leave])
  return <div className={'app accounts connected'+(dark?' dark':'')}>
    <header className="top"><Brand/>
      <div className="rg-row rg-control">{location.host}<button className="icon" aria-label="切换主题" onClick={()=>setDark(!dark)}><Icon name={dark?'sun':'moon'}/></button></div>
    </header>
    {user===undefined?<p className="rg-content">{note||'正在核对登录…'}</p>:user?<Workspace user={user} leave={leave}/>:<Login onLogin={setUser} initial={note}/>}
  </div>
}
createRoot(document.getElementById('root')!).render(<App/>)
