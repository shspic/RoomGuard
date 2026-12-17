import {useEffect,useState} from 'react'
import {Icon} from '../icons'
import {installation,request,time,type Device} from './api'
import {Library,Writer,cleanupCandidates,wav,type Clip,type Retention} from './archive'
import {LivePlayer,rate,type Frame} from './player'

const format=(n:number)=>n?time(new Date(n).toISOString()):'暂无记录'
const precise=(n:number)=>format(Math.floor(n))+'.'+String(Math.floor(n)%1000).padStart(3,'0')
const end=(clip:Clip)=>clip.start+clip.count*1000/rate
const kind=(clip:Clip)=>clip.kind==='self'?'仅录音':'在线保存'

export class Desk {
  readonly library:Library
  readonly player:LivePlayer
  saving=false
  remoteWrite=0
  localWrite=0
  fault=''
  mic=''
  micStatus=''
  revision=0
  private writer?:Writer
  private copyEpoch=0
  private local?:Writer
  private context?:AudioContext
  private prepared?:Promise<boolean>
  private input?:MediaStreamAudioSourceNode
  private disposed=false
  private track?:MediaStreamTrack
  private node?:AudioWorkletNode
  private epoch=0
  private stopped?:()=>void
  private deadline?:number
  constructor(readonly owner:string,readonly update:()=>void){
    this.library=new Library(owner)
    this.player=new LivePlayer(owner,update,{write:frame=>this.record(frame),seal:reason=>this.seal(reason)})
  }
  // 登录后只预载处理器。已打开的页面断网后仍可由用户主动申请麦克风。
  prepare(){
    if(this.prepared||this.disposed)return
    try{
      const options:AudioContextOptions & {sinkId:{type:'none'}}={sampleRate:rate,sinkId:{type:'none'}}
      const ctx=this.context=new AudioContext(options)
      void ctx.suspend().catch(()=>{})
      this.prepared=ctx.audioWorklet.addModule('/build/capture.js').then(()=>true).catch(()=>false)
    }catch{this.prepared=undefined}
  }
  private done(writer:Writer,reason:string){
    void writer.seal(reason).then(()=>{this.revision++;this.update()})
  }
  private record(frame:Frame){
    const source=this.player.source
    if(!this.saving||!source)return
    if(!this.writer){
      const token=++this.copyEpoch
      const w:Writer=new Writer(this.library,{kind:'remote',source:source.device_id,name:source.name},error=>{
        if(token!==this.copyEpoch)return
        if(error){
          this.fault='在线保存 · '+error+' 最后可靠写入 '+format(w.reliable)
          if(this.writer===w)this.setSaving(false)
        }
        if(this.writer===w||!this.writer)this.remoteWrite=w.reliable
        this.update()
      })
      this.writer=w
    }
    this.writer.write(frame)
  }
  private seal(reason:string){
    if(this.writer)this.done(this.writer,reason)
    this.writer=undefined
  }
  setSaving(value:boolean){
    if(!value)this.seal('主动关闭保存')
    else{this.copyEpoch++;this.remoteWrite=0;this.fault=''}
    this.saving=value
    this.update()
  }
  change(){
    this.copyEpoch++
    this.player.reset()
    this.setSaving(false)
    this.remoteWrite=0
  }
  async startMic(){
    if(this.mic)return
    this.mic='准备中'
    this.micStatus='只录制此电脑麦克风'
    this.localWrite=0
    const serial=++this.epoch
    this.update()
    try{
      const source=installation()
      this.prepare()
      const ctx=this.context!
      await ctx.resume()
      if(serial!==this.epoch)return
      if(!await this.prepared){
        this.prepared=undefined
        await ctx.audioWorklet.addModule('/build/capture.js')
        this.prepared=Promise.resolve(true)
      }
      if(serial!==this.epoch)return
      const stream=await navigator.mediaDevices.getUserMedia({audio:{channelCount:1,echoCancellation:false,
        noiseSuppression:false,autoGainControl:false},video:false})
      if(serial!==this.epoch){stream.getTracks().forEach(t=>t.stop());return}
      const track=this.track=stream.getAudioTracks()[0]
      const node=this.node=new AudioWorkletNode(ctx,'roomguard-input')
      const w:Writer=this.local=new Writer(this.library,{kind:'self',source,name:'本机麦克风'},error=>{
        if(this.epoch===serial){
          this.localWrite=w.reliable
          if(error){
            this.fault='仅录音 · '+error
            void this.stopMic('写入失败')
          }
          this.update()
        }
      })
      const arm=()=>{
        window.clearTimeout(this.deadline)
        this.deadline=window.setTimeout(()=>void this.stopMic('麦克风输入中断'),4000)
      }
      arm()
      node.port.onmessage=e=>{
        if(e.data==='sealed'){this.stopped?.();return}
        if(serial!==this.epoch||this.local!==w)return
        const samples=e.data as Int16Array
        w.write({samples,at:Date.now()-samples.length*1000/rate})
        if(this.mic!=='封存中'){
          this.mic='仅录音中'
          arm()
          this.update()
        }
      }
      track.onended=()=>void this.stopMic('权限或音源中断')
      track.onmute=()=>void this.stopMic('麦克风输入中断')
      this.input=ctx.createMediaStreamSource(stream)
      this.input.connect(node).connect(ctx.destination)
      this.mic='等待输入'
      this.update()
    }catch(e){
      if(serial===this.epoch)await this.stopMic(e instanceof DOMException&&e.name==='NotAllowedError'?
        '请在浏览器中允许本机麦克风':'本机麦克风或音频线程不可用')
    }
  }
  async stopMic(reason='手动停止'){
    if(!this.mic||this.mic==='封存中')return
    this.mic='封存中'
    window.clearTimeout(this.deadline)
    this.input?.disconnect()
    this.input=undefined
    this.track?.stop()
    this.track=undefined
    this.update()
    if(this.node){
      await new Promise<void>(resolve=>{
        const id=setTimeout(()=>{reason='尾部未确认';resolve()},800)
        this.stopped=()=>{clearTimeout(id);resolve()}
        this.node!.port.postMessage('stop')
      })
      this.node.disconnect()
      this.node=undefined
      this.stopped=undefined
    }
    this.epoch++
    if(this.context)void (this.disposed?this.context.close():this.context.suspend()).catch(()=>{})
    if(this.local){
      await this.local.seal(reason)
      this.localWrite=this.local.reliable
      this.local=undefined
      this.revision++
    }
    this.mic=''
    this.micStatus=reason+' · 麦克风已释放'
    this.update()
  }
  dispose(){
    this.disposed=true
    this.player.stop()
    if(!this.mic&&this.context)void this.context.close().catch(()=>{})
    void this.stopMic('离开页面')
  }
}

export function Controls({desk,device}:{desk:Desk,device:Device}){
  const p=desk.player
  return <div className="listen-panel">
    <div className="rg-row spread"><strong>{p.title}</strong>
      <span className="rg-sub">{p.frames?'已接收 '+p.frames+' 帧':'等待实时输入'}</span></div>
    <meter aria-label="当前音量" value={p.peak} max={1}/>
    <p className="rg-sub">本端收到 {format(p.received)} · 播放处理 {format(p.processed)}</p>
    {!!p.frames&&<p className="rg-sub">{p.silence?'收到有效静音帧':'单声道 16 kHz'} · 缺口 {p.gaps}</p>}
    {!!p.interrupted&&<p className="rg-warn">中断 {format(p.interrupted)}</p>}
    <label className="rg-row archive-toggle"><input type="checkbox" checked={desk.saving}
      onChange={e=>desk.setSaving(e.target.checked)}/>在线保存录音到本地</label>
    {desk.saving&&<p className="rg-sub">仅保存此浏览器实收的「{device.name}」音频 · 可靠写入 {format(desk.remoteWrite)}</p>}
    {p.source?<button className="rg-danger" onClick={()=>p.stop()}><Icon name="stop"/>结束收听</button>:
      <button className="rg-primary" onClick={()=>p.start(device)}><Icon name="headset"/>连接并收听</button>}
  </div>
}

export function Microphone({desk}:{desk:Desk}){
  return <section className="rg-card rg-stack">
    <div className="rg-row spread"><h2>本机麦克风</h2>
      {desk.mic?<button className="rg-danger" disabled={desk.mic==='封存中'} onClick={()=>void desk.stopMic()}>停止仅录音</button>:
        <button className="rg-primary" onClick={()=>void desk.startMic()}><Icon name="microphone"/>仅录音</button>}</div>
    <p className="rg-sub">只录电脑附近的声音，保存在本浏览器。请先取得录音授权。使用耳机可减少回录。</p>
    <p role="status">{desk.mic||desk.micStatus||'尚未开启'} · 可靠写入 {format(desk.localWrite)}</p>
  </section>
}

function dateField(date:Date){
  return new Date(date.getTime()-date.getTimezoneOffset()*60000).toISOString().slice(0,19)
}

function preferences(key:string):Retention{
  try{
    const value=JSON.parse(localStorage.getItem(key)||'null')
    if(value&&Number.isInteger(value.days)&&Number.isInteger(value.limit)&&value.days>=0&&value.limit>=0)
      return {days:value.days,limit:value.limit}
  }catch{ /* 站点存储不可用时不产生清理建议。 */ }
  return {days:0,limit:0}
}

export function Recordings({desk}:{desk:Desk}){
  const [rows,setRows]=useState<Clip[]>([])
  const [source,setSource]=useState('')
  const [from,setFrom]=useState(()=>dateField(new Date(Date.now()-86400000)))
  const [until,setUntil]=useState('')
  const [note,setNote]=useState('')
  const [target,setTarget]=useState<Clip>()
  const [counter,reload]=useState(0)
  const [pending,setPending]=useState(false)
  const [url,setUrl]=useState('')
  const [title,setTitle]=useState('')
  const [playingSource,setPlayingSource]=useState('')
  const [guard]=useState(()=>({epoch:0}))
  const prefKey='roomguard.retention.'+desk.owner
  const [policy,setPolicy]=useState(()=>preferences(prefKey))
  const candidates=cleanupCandidates(rows,policy,Date.now())
  const refresh=()=>reload(v=>v+1)
  const reset=()=>{guard.epoch++;setUrl('');setTarget(undefined);setPending(false);setNote('')}
  useEffect(()=>{
    let open=true
    desk.library.list().then(r=>{if(open)setRows(r)}).catch(()=>{if(open)setNote('无法读取本机索引，请核对浏览器存储权限。')})
    return ()=>{open=false}
  },[desk,desk.revision,counter])
  useEffect(()=>()=>{guard.epoch++},[guard])
  useEffect(()=>()=>{if(url)URL.revokeObjectURL(url)},[url])
  useEffect(()=>{
    if(!url)return
    let active=true
    const check=window.setInterval(()=>{
      void request(playingSource?'devices/'+playingSource+'/status':'auth/me',undefined,desk.owner)
        .catch(()=>{if(active){reset();setNote('无法核对账号或配对，回放已停止。')}})
    },5000)
    return ()=>{active=false;clearInterval(check)}
  },[desk,url,playingSource])
  const start=from?Date.parse(from):0
  const stop=until?Date.parse(until):Infinity
  const sources=new Map(rows.map(r=>[r.source,r.name+' · '+kind(r)+' · '+r.source.slice(0,6)]))
  const chosen=rows.filter(r=>(!source||r.source===source)&&end(r)>start&&r.start<stop)
  async function configure(form:HTMLFormElement){
    reset()
    const epoch=guard.epoch
    setPending(true)
    const data=new FormData(form)
    const next={days:Number(data.get('days')),limit:Number(data.get('limit'))}
    form.querySelector<HTMLInputElement>('input[type=password]')!.value=''
    try{
      const check=await request<{account_id:string}>('auth/verify-local-policy',
        {current_password:data.get('password')},desk.owner)
      if(guard.epoch!==epoch||check.account_id!==desk.owner)return
      localStorage.setItem(prefKey,JSON.stringify(next))
      setPolicy(next)
      setNote('已保存本浏览器的留存设置。核对建议后逐段验证删除。')
    }catch(e){
      if(guard.epoch===epoch)setNote(e instanceof DOMException?'无法保存，请核对站点存储权限。':(e as Error).message)
    }finally{if(guard.epoch===epoch)setPending(false)}
  }
  async function collect(clips:Clip[],download:boolean){
    reset()
    const epoch=guard.epoch
    setPending(true)
    try{
      const first=clips[0]
      if(!first||!(start<stop))throw Error('请选择有效时段。')
      const endpoint=first.kind==='remote'?'devices/'+first.source+'/status':'auth/me'
      await request(endpoint,undefined,desk.owner)
      const samples:Int16Array[]=[]
      let gaps=0,previous=0
      for(const c of clips){
        if(guard.epoch!==epoch)return
        if(c.source!==first.source)throw Error('请先选择单个音源。')
        if(previous&&c.start>previous+1)gaps++
        previous=end(c)
        const data=await desk.library.read(c)
        const a=Math.max(0,Math.ceil((start-c.start)*rate/1000))
        const b=Math.min(data.length,Math.ceil((stop-c.start)*rate/1000))
        if(b>a)samples.push(data.subarray(a,b))
      }
      if(!samples.length)throw Error('所选范围没有可用样本。')
      await request(endpoint,undefined,desk.owner)
      if(guard.epoch!==epoch)return
      const file=URL.createObjectURL(wav(samples))
      const description=first.name+' · '+samples.length+' 段 · '+gaps+' 处段间缺口 · 未填充静音'
      if(download){
        const a=document.createElement('a')
        a.download='RoomGuard-'+first.kind+'-'+first.source.slice(0,8)+'-'+Math.floor(Math.max(first.start,start))+'.wav'
        a.href=file
        a.click()
        setTimeout(()=>URL.revokeObjectURL(file),30000)
        setNote(description+' · 已请求下载到此电脑')
      }else{
        setTitle(description)
        setPlayingSource(first.kind==='remote'?first.source:'')
        setUrl(file)
      }
    }catch(e){
      if(guard.epoch===epoch)setNote(e instanceof Error&&!(e instanceof DOMException)?e.message:'认证或读取失败，请检查存储和配对。')
    }finally{if(guard.epoch===epoch)setPending(false)}
  }
  async function remove(form:HTMLFormElement){
    const clip=target
    if(!clip)return
    setPending(true)
    const epoch=guard.epoch
    try{
      const body={clip_id:clip.id,current_password:new FormData(form).get('password')}
      form.reset()
      if(clip.kind==='remote')await request('devices/'+clip.source+'/status',undefined,desk.owner)
      const check=await request<{clip_id:string,account_id:string}>('auth/verify-local-delete',body,desk.owner)
      if(guard.epoch!==epoch||check.account_id!==desk.owner||check.clip_id!==clip.id)return
      await desk.library.remove(clip)
      setTarget(undefined);refresh();setNote('已从此浏览器删除所选片段。')
    }catch(e){setNote((e as Error).message)}
    finally{setPending(false)}
  }
  return <section className="rg-stack rg-card recordings">
    <div className="rg-row spread"><h2>本机录音库</h2><button onClick={refresh} className="rg-link">刷新录音</button></div>
    <p className="rg-sub">本浏览器 · 当前网站的 IndexedDB · 加密存储。清除站点数据会丢失录音。导出为未加密 WAV，仅供本人复核。</p>
    <details>
      <summary>留存与清理 · {(rows.reduce((n,c)=>n+c.bytes,0)/1048576).toFixed(2)} MiB · {candidates.size} 段建议复核</summary>
      <form className="rg-stack" key={policy.days+'-'+policy.limit}
        onSubmit={e=>{e.preventDefault();void configure(e.currentTarget)}}>
        <p className="rg-sub">按本账号在此站点的录音计算。0 表示不限。超出目标时先标出最早的已封存片段，保留至你验证并删除。</p>
        <div className="rg-row filters">
          <label>保存天数<input name="days" type="number" required min="0" max="36500" defaultValue={policy.days}/></label>
          <label>空间目标（MiB）<input name="limit" type="number" required min="0" max="1048576" defaultValue={policy.limit}/></label>
          <label>留存设置验证密码<input name="password" required type="password" autoComplete="current-password"/></label>
        </div>
        <div className="rg-row">
          <button className="rg-light" disabled={pending}>验证并保存设置</button>
          {!!candidates.size&&<button type="button" className="rg-link" onClick={()=>{
            reset();setFrom('');setUntil('');setSource('')
          }}>显示全部日期与音源</button>}
        </div>
      </form>
    </details>
    <div className="rg-row filters">
      <label>音源<select value={source} onChange={e=>{reset();setSource(e.target.value)}}>
        <option value="">全部音源</option>{[...sources].map(([id,name])=><option key={id} value={id}>{name}</option>)}</select></label>
      <label>开始<input type="datetime-local" step="1" value={from} onChange={e=>{reset();setFrom(e.target.value)}}/></label>
      <label>结束<input type="datetime-local" step="1" value={until} onChange={e=>{reset();setUntil(e.target.value)}}/></label>
    </div>
    {start>=stop&&<p role="alert">开始时间应早于结束时间。</p>}
    <div className="rg-row">
      <button className="rg-light" disabled={!source||!chosen.length||pending||start>=stop} onClick={()=>void collect(chosen,false)}>连续回放</button>
      <button className="rg-light" disabled={!source||!chosen.length||pending||start>=stop} onClick={()=>void collect(chosen,true)}>导出所选时段</button>
      <span className="rg-sub">{source?chosen.length+' 段':'连续回放和导出时段前请选择音源'}</span>
    </div>
    {note&&<p role="status" className="rg-note">{note}</p>}
    {url&&<div className="rg-stack"><p>{title}</p><audio key={url} src={url} controls autoPlay/></div>}
    {!chosen.length&&<p className="rg-sub">所选时段暂无保存的声音。</p>}
    {chosen.map((c,i)=><div key={c.id} className="record-row" data-start={c.start}>
      {source&&i>0&&c.start>end(chosen[i-1])+1&&<p className="rg-warn">无覆盖 · {precise(end(chosen[i-1]))} 至 {precise(c.start)}</p>}
      <strong>{c.name} · {kind(c)} · {c.session.slice(0,6)} · 第 {c.group} 组 第 {c.part} 段</strong>
      <p>{precise(c.start)} 至 {precise(end(c))}</p>
      <p className="rg-sub">{(c.count/rate).toFixed(3)} 秒 · {c.bytes} 字节 · {c.state==='写入中'?'未封存 · 仅已写入部分':c.state}</p>
      {c.state==='中断段'&&<p className="rg-warn">最后可靠写入 {precise(end(c))} · 此后可能有缺口，结束时间未知。</p>}
      {candidates.has(c.id)&&<p className="rg-warn">{candidates.get(c.id)} · 删除前请复核</p>}
      <div className="rg-row">
        <button disabled={pending} className="rg-light" onClick={()=>void collect([c],false)}>回放本段</button>
        <button disabled={pending} className="rg-light" onClick={()=>void collect([c],true)}>导出本段</button>
        {c.state!=='写入中'&&<button disabled={pending} className="rg-link" onClick={()=>{reset();setTarget(c)}}>删除本段</button>}
      </div>
      {target?.id===c.id&&<form className="rg-stack" onSubmit={e=>{e.preventDefault();void remove(e.currentTarget)}}>
        <label>验证当前密码，永久删除上述本机片段<input name="password" required type="password" autoComplete="current-password"/></label>
        <div className="rg-row"><button type="button" className="rg-light" onClick={reset}>取消</button>
        <button disabled={pending} className="rg-danger">验证并删除</button></div>
      </form>}
    </div>)}
  </section>
}
