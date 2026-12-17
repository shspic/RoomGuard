import {useEffect,useRef,useState} from 'react'
import {Failure,label,request,time,type Snapshot,type Status} from './api'
import type {Desk} from './media'
import {Coverage,playable,Review,type Span} from './Evidence'

type Notice={id:string,name:string,at:string,kind:string,last_report_at:string|null,last_snapshot:Snapshot|null}
type Step={state:string,at:string,late?:boolean,reason?:string}
type Action=Step & {id:string,kind:string,created_at:string,changed_at:string,expires_at:string,receipts:Step[]}
type Event={id:string,at:string,kind:string,confidence:number|null,false_alarm:boolean}
type Report={sequence:number,received_at:string,observed_at:string,snapshot:Snapshot}
type Player=Step & {id:number,processed_at:string|null,received_at:string|null,silence:boolean}
type Activity={reports:Report[],events:Event[],commands:Action[],playback:Player[]}
type Fact={ref:string,at:string}&(
  {source:'device',capture:string,writing:string,reliable:string|null,transmission:string}|
  {source:'player'}&Player|{source:'event'}&Event|{source:'command'}&Action)
type Answer={name:string,checked_at:string,facts:Fact[],unknown:string[],next:string[]}
type Result=Answer & {range:Span,items:Awaited<ReturnType<typeof playable>>,fault:boolean}
const date=(n:number)=>new Date(n-new Date(n).getTimezoneOffset()*60000).toISOString().slice(0,19)
const state=(key:string)=>key==='failed'?'失败':label(key)
const step=(s:Step)=>state(s.state)+(s.reason?' · '+label(s.reason):'')+(s.late?' · 迟到回执':'')
const progress=(p:Player)=>state(p.state)+' · 收到 '+time(p.received_at)+' · 处理 '+time(p.processed_at)+(p.silence?' · 有效静音帧':'')
const summary=(s:Snapshot)=>label(s.capture)+' · '+label(s.writing)+' · '+label(s.transmission)+' · 提醒'+state(s.sound_alert)

export function Notices({owner,leave}:{owner:string,leave:(s:string)=>void}){
  const [items,setItems]=useState<Notice[]>([])
  const [offline,setOffline]=useState(false)
  useEffect(()=>{
    let open=true,timer=0,attempt=0,ws:WebSocket
    function connect(){
      let ready=false
      ws=new WebSocket('wss://'+location.host+'/ws/v1/state')
      ws.onmessage=e=>{
        if(!open)return
        const data=JSON.parse(e.data)
        if(data.type==='ready'){
          if(data.account_id!==owner){leave('账号已切换，请重新登录。');return}
          ready=true;attempt=0;setOffline(false)
        }else if(ready&&data.type==='event')setItems(prev=>[data,...prev.filter(i=>i.id!==data.id)].slice(0,5))
      }
      ws.onclose=async e=>{
        if(!open)return
        // 本端改密会换发 Cookie。旧连接结束时，只凭当前会话的复核结果决定是否退出。
        if(e.code===4401){
          try{await request('auth/me',undefined,owner)}
          catch(error){
            if(!open)return
            if(error instanceof Failure&&['session_expired','login_required','account_changed','ambiguous_session'].includes(error.code)){
              leave('登录已失效，请重新登录。');return
            }
          }
          if(!open)return
        }
        setOffline(true)
        timer=window.setTimeout(connect,Math.min(30000,1000*2**attempt++))
      }
    }
    connect()
    return ()=>{open=false;clearTimeout(timer);ws.close()}
  },[owner,leave])
  return <>{offline&&<p className="rg-warn">站内提醒重连中，期间记录请到异常事件核对。</p>}
    {items.map(i=><div key={i.id} className="rg-note" role="status">
      <strong>{i.name} · {label(i.kind)}</strong> · {time(i.at)}
      {i.kind==='lost'&&<p>最后报告 {time(i.last_report_at)} · {i.last_snapshot?summary(i.last_snapshot):'状态未知'}。当前采集未知，请检查手机供电、权限和网络。</p>}
      <button className="rg-link" onClick={()=>setItems(prev=>prev.filter(v=>v.id!==i.id))}>知道了</button>
    </div>)}</>
}

const panels=['诊断','控制与回执','调取手机录音','运行报告']
function describe(f:Fact){
  switch(f.source){
    case 'device':return '手机报告 · '+label(f.capture)+' · '+label(f.writing)+' · '+label(f.transmission)+' · 最后可靠写入 '+time(f.reliable)
    case 'player':return '本端播放器 · '+progress(f)
    case 'command':return '控制回执 · '+label(f.kind)+' · '+step(f)
    case 'event':return '事件记录 · '+label(f.kind)+(f.false_alarm?' · 已标误报':'')
  }
}

export function Operations({desk,device,eventsOnly,checked}:{desk:Desk,device:Status,eventsOnly:boolean,checked:string}){
  const [panel,setPanel]=useState(eventsOnly?3:-1)
  const [from,setFrom]=useState(()=>date(Date.now()-900000))
  const [until,setUntil]=useState(()=>date(Date.now()+1000))
  const custom=useRef(false)
  const range={start:Date.parse(from),end:Date.parse(until)}
  const [activity,setActivity]=useState<Activity>()
  const [answer,setAnswer]=useState<Result>()
  const [note,setNote]=useState('')
  const [error,setError]=useState('')
  const [busy,setBusy]=useState(false)
  const [revision,setRevision]=useState(0)
  const [question,setQuestion]=useState('为什么现在听不到声音？')
  const pass=useRef<HTMLInputElement>(null)
  const base='devices/'+device.device_id+'/'
  const owner=desk.owner
  useEffect(()=>{
    if(panel<0)return
    let active=true
    request<Activity>(base+'activity',undefined,owner).then(v=>{if(active){setActivity(v);setError('')}})
      .catch(e=>{if(active){setError(e.message);setActivity(undefined)}})
    return ()=>{active=false}
  },[panel,checked,revision,base,owner])

  async function run(task:()=>Promise<void>){
    if(busy)return
    setBusy(true);setNote('')
    try{await task();setRevision(v=>v+1)}
    catch(e){setNote((e as Error).message)}
    finally{setBusy(false)}
  }
  function diagnose(){
    void run(async()=>{
      setAnswer(undefined)
      if(!(range.start<range.end))throw Error('请填写有效起止时间。')
      const result=await request<Answer>(base+'diagnosis',{question,since:new Date(range.start),until:new Date(range.end)},owner)
      let fault=false
      const items=await playable(desk,device.device_id,range).catch(()=>{fault=true;return []})
      await request(base+'status',undefined,owner)
      setAnswer({...result,range,items,fault})
    })
  }
  function command(kind:string){
    const stop=kind==='stop'
    const password=pass.current?.value
    if(pass.current)pass.current.value=''
    if(stop&&!password){setNote('请先验证当前密码。');return}
    if(kind!=='query'&&!confirm(device.name+' · '+label(kind)+'？\n'+(stop?'将停止原手机监测并封存已录部分，只能在原机重新开启。':'仅在原机已允许的会话中执行，实际结果请核对回执和设备报告。')))return
    void run(async()=>{
      const c=await request<Action>(base+'commands',{kind,confirm:true,...stop?{current_password:password}:{}},owner)
      setNote(label(kind)+' · '+step(c)+' · 等待设备回执。')
    })
  }
  const events=<div className="rg-evidence">
    {activity?.events.map(e=><div key={e.id} id={'event-'+e.id} className="rg-entry">
      <strong>{label(e.kind)}</strong> · {time(e.at)}
      {e.confidence!==null&&<> · 可信度 {Math.round(e.confidence*100)}% · {e.false_alarm?'已标误报':<button className="rg-link" disabled={busy}
        onClick={()=>void run(async()=>{await request(base+'events/'+e.id+'/false-alarm',{confirm:true},owner);setNote('已标记误报。')})}>待复核 · 标记误报</button>}</>}
    </div>)}
    {activity&&!activity.events.length&&<p>暂无异常事件记录。</p>}
  </div>
  const receipts=<div className="rg-evidence">
    {activity?.commands.map(c=><div key={c.id} id={'command-'+c.id} className="rg-entry">
      <strong>{label(c.kind)} · {step(c)}</strong> · {time(c.changed_at)}
      <p>{c.id.slice(0,8)} · 发起 {time(c.created_at)} · 到期 {time(c.expires_at)}</p>
      {c.receipts.map((r,i)=><p key={i}>{time(r.at)} · {step(r)}</p>)}
    </div>)}
    {activity&&!activity.commands.length&&<p>暂无命令记录。</p>}
  </div>
  return <div className="rg-stack rg-operations">
    {!eventsOnly&&<div className="rg-row">{panels.map((p,i)=><button key={p} aria-expanded={panel===i} className={panel===i?'rg-primary':'rg-light'}
      disabled={busy} onClick={()=>{
        if((i===0||i===2)&&!custom.current&&panel!==i){
          setFrom(date(Date.now()-900000));setUntil(date(Date.now()+1000));setAnswer(undefined)
        }
        setNote('');setPanel(panel===i?-1:i)
      }}>{p}</button>)}</div>}
    {(panel===0||panel===2)&&<div className="rg-row filters">
      <label>开始时间<input type="datetime-local" step="1" disabled={busy} value={from} onChange={e=>{custom.current=true;setFrom(e.target.value);setAnswer(undefined)}}/></label>
      <label>结束时间<input type="datetime-local" step="1" disabled={busy} value={until} onChange={e=>{custom.current=true;setUntil(e.target.value);setAnswer(undefined)}}/></label>
      <button className="rg-link" disabled={busy} onClick={()=>{
        custom.current=false;setFrom(date(Date.now()-900000));setUntil(date(Date.now()+1000));setAnswer(undefined)
      }}>最近 15 分钟</button>
    </div>}
    {panel===0&&<>
      <form className="rg-stack" onSubmit={e=>{e.preventDefault();diagnose()}}>
        <label>只读诊断 · 设备与本端最新状态，所选时段事件及本浏览器存档
          <input value={question} maxLength={300} onChange={e=>setQuestion(e.target.value)} required/></label>
        <button disabled={busy} className="rg-primary">核对证据</button>
      </form>
      {answer&&<div className="rg-stack" key={answer.checked_at}>
        <strong>{answer.name} · 已确认的事实 · {time(answer.checked_at)}</strong>
        {answer.facts.map(f=><details key={f.source+f.ref}><summary>{time(f.at)} · {describe(f)}</summary>
          <p>{answer.name} · {f.source==='device'?'报告序号':'记录编号'} {f.ref}</p>
          {f.source==='device'&&<p>此为最后实际报告，能否回放请逐段核实。</p>}
          {f.source==='command'&&receipts}
          {f.source==='event'&&events}
          {f.source==='player'&&<p>最后处理时间 {time(f.processed_at)}。实际扬声器输出需在主控现场核对。</p>}
        </details>)}
        <strong>仍未知的情况</strong>
        {answer.unknown.map(s=><p key={s}>{s}</p>)}
        {answer.fault?<p>本机索引读取失败，留存范围未知。</p>:<Coverage desk={desk} device={device} range={answer.range} items={answer.items}/>}
        <strong>下一步可做什么</strong>
        {answer.next.map(s=><p key={s}>{s}</p>)}
        <p>手机上可能还有其他录音。{device.connection==='online'?'可在「调取手机录音」申请回听。':'待设备上线后在原机核对。'}</p>
      </div>}
    </>}
    {panel===1&&<>
      <p>本机已许可的会话内执行。失联期间仅保留五分钟查询请求，其他请求四十秒内有效。以手机回执为准。</p>
      <div className="rg-row">{['query','local_only','resume','recover','lock'].map(k=><button className="rg-light" key={k}
        disabled={busy||k!=='query'&&(device.connection!=='online'||k==='lock'&&!device.current.lock_allowed)}
        onClick={()=>command(k)}>{label(k)}</button>)}</div>
      <details><summary>停止备用机监测</summary>
        <label>当前账号密码<input ref={pass} type="password" autoComplete="current-password" maxLength={128}/></label>
        <button disabled={busy||device.connection!=='online'} className="rg-danger" onClick={()=>command('stop')}>验证并请求停止</button>
      </details>
      <strong>最近命令与回执</strong>{receipts}
    </>}
    {panel===2&&<Review desk={desk} device={device} range={range}/>}
    {panel===3&&<>
      <strong>异常事件 · 最近 120 条</strong>{events}
      {!eventsOnly&&<>
        <strong>设备报告 · 最近 120 条</strong>
        <div className="rg-evidence">{activity?.reports.map(r=><p key={r.sequence}>第 {r.sequence} 号 · {time(r.received_at)} 收到 · {time(r.observed_at)} 观察 · {summary(r.snapshot)} · 最后写入 {time(r.snapshot.last_reliable_write_at)}</p>)}</div>
        <strong>本主控播放 · 最近 20 条</strong>
        <div className="rg-evidence">{activity?.playback.map(p=><p key={p.id}>{time(p.at)} · {progress(p)}</p>)}</div>
      </>}
    </>}
    {panel>=0&&error&&<p role="alert">{error}</p>}
    {(busy||note)&&<p className="rg-note" role="status">{busy?'正在核对…':note}</p>}
  </div>
}
