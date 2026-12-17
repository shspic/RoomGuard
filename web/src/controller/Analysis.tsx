import {useEffect,useRef,useState} from 'react'
import {installation,list,request,time,type Device} from './api'
import type {Clip} from './archive'
import type {Desk} from './media'
import {bounds,config,failed,kindName,readClip,services,span,writers,
  type Cloud,type Config,type History,type Preview,type Writer} from './AnalysisData'
import {AnalysisResults} from './AnalysisResults'
import './Analysis.css'

const keyState={unverified:'已配置 · 待验证',verified:'验证成功',failed:'验证失败',missing:'本机保护区不可用，请重新录入'}
const panes=['开启分析','任务与回查','模型与 API Key','云诊断']
const providers=Object.keys(services) as Cloud[]
const dateField=(at:number)=>new Date(at-new Date(at).getTimezoneOffset()*60000).toISOString().slice(0,19)
const identity=(name:string,id:string)=>name+' · '+id.slice(0,8)
type View={desk:Desk,data:Config,devices:Device[],clips:Clip[],open:(id:string,send:boolean)=>void}

export function AnalysisNotice({owner,open}:{owner:string,open:()=>void}){
  const [stamp,setStamp]=useState('')
  const [seen,dismiss]=useState('')
  useEffect(()=>{
    let active=true
    let timer:number
    async function check(){
      try{
        const data=await request<{notified_at:string|null}>('analysis/notice',undefined,owner)
        if(active)setStamp(data.notified_at||'')
      }catch{if(active)setStamp('')}
      finally{if(active)timer=window.setTimeout(check,5000)}
    }
    void check()
    return ()=>{active=false;clearTimeout(timer)}
  },[owner])
  if(!stamp||seen===stamp)return null
  return <div role="status" className="rg-row rg-error">
    <span>疑似事件，待复核 · 站内提醒 {time(stamp)}</span>
    <button className="rg-link" onClick={()=>{dismiss(stamp);open()}}>到模型与分析查看任务</button>
    <button className="rg-link" onClick={()=>dismiss(stamp)}>本次忽略</button>
  </div>
}

export function Analysis({desk}:{desk:Desk}){
  const [pane,setPane]=useState(0)
  const [data,setData]=useState<Config>()
  const [devices,setDevices]=useState<Device[]>([])
  const [clips,setClips]=useState<Clip[]>([])
  const [history,setHistory]=useState<History[]>([])
  const [focus,setFocus]=useState<{id:string,send:boolean}>()
  const [error,setError]=useState('')
  const [revision,reload]=useState(0)
  const refresh=()=>reload(v=>v+1)
  useEffect(()=>{
    let active=true
    setError('')
    const fault=(e:unknown)=>{if(active)setError(failed(e))}
    config(desk.owner).then(c=>{if(active)setData(c)}).catch(fault)
    list<Device>('devices',desk.owner).then(d=>{if(active)setDevices(d)}).catch(fault)
    if(pane===1)list<History>('analysis/jobs',desk.owner).then(rows=>{if(active)setHistory(rows)}).catch(fault)
    if(pane===0)desk.library.list().then(rows=>{
      if(active)setClips(rows.filter(c=>c.state!=='写入中'&&c.owner===desk.owner&&c.count>0))
    }).catch(fault)
    return ()=>{active=false}
  },[desk,desk.revision,pane,revision])
  function open(id:string,send:boolean){setFocus({id,send});setPane(1)}
  const name=(h:History)=>identity(h.kind==='self'?'本机麦克风':devices.find(d=>d.device_id===h.source)?.name||'设备',h.source)
  return <div className="analysis rg-stack">
    <div className="rg-toggle">{panes.map((p,i)=><button key={p} aria-pressed={i===pane} onClick={()=>{
      if(pane!==i){setPane(i);setFocus(undefined)}
    }}>{p}</button>)}</div>
    {error&&<div className="rg-error" role="alert">{error} <button className="rg-link" onClick={refresh}>重新核对</button></div>}
    {!data&&!error&&<p role="status">正在核对模型与授权…</p>}
    {data&&pane===2&&<Credentials data={data} owner={desk.owner} refresh={refresh}/>}
    {data&&(pane===0||pane===3)&&<Plan key={pane} diagnosis={pane===3} {...{desk,data,devices,clips,open}}/>}
    {pane===1&&<>
      <section className="rg-card rg-stack">
        <div className="rg-row spread"><h2>任务与回查</h2><button className="rg-link" onClick={refresh}>刷新任务列表</button></div>
        {history.length?<label>选择任务<select value={focus?.id||''} onChange={e=>e.target.value?open(e.target.value,false):setFocus(undefined)}>
          <option value="">请选择</option>
          {history.map(h=><option key={h.id} value={h.id}>{h.hits?'命中 '+h.hits+' 处 · ':''}{name(h)} · {kindName[h.kind]} · {time(h.created_at)} · {h.id.slice(0,6)}</option>)}
        </select></label>:<p className="rg-sub">暂无可查任务。可从已封存录音开启分析。</p>}
      </section>
      {focus&&<AnalysisResults key={focus.id} desk={desk} name={name} {...focus}/>}
    </>}
  </div>
}

function Credentials({data,owner,refresh}:{data:Config,owner:string,refresh:()=>void}){
  const [provider,pick]=useState<Cloud>('openai')
  const [busy,setBusy]=useState(false)
  const [note,setNote]=useState('')
  const entry=data.keys.find(k=>k.provider===provider)
  async function act(mode:'save'|'verify'|'remove',form?:HTMLFormElement){
    if(busy)return
    const input=form&&new FormData(form)
    form?.reset()
    setBusy(true);setNote('')
    try{
      const path='analysis/keys/'+provider+(mode==='save'?'':'/'+mode)
      const result=await request<{status:string}>(path,{version:entry?.version,
        ...(input&&Object.fromEntries(input))},owner)
      setNote(mode==='save'?'已保存在本人 Windows，等待主动验证。':mode==='remove'?'已删除，原凭据授权已撤销。':
        result.status==='verified'?'验证成功。尚未开启任何新任务。':'验证失败，请核对凭据、网络和供应商模型列表权限。')
    }catch(e){setNote(failed(e))}
    finally{setBusy(false);refresh()}
  }
  return <section className="rg-card rg-stack">
    <h2>模型与 API Key</h2>
    <p>本机转写 · {data.local_model??'未配置，请检查 speech 依赖和本地权重'}。本机摘录和已安装的 Ollama 模型无需 Key。</p>
    <label>供应商<select disabled={busy} value={provider} onChange={e=>{pick(e.target.value as Cloud);setNote('')}}>
      {providers.map(p=><option value={p} key={p}>{services[p]}</option>)}</select></label>
    <div className="rg-row spread"><strong>{entry?entry.mask+' · '+keyState[entry.status]:'未配置'}</strong>
      {entry&&<button className="rg-light" disabled={busy||entry.status==='missing'} onClick={()=>void act('verify')}>主动验证 {services[provider]}</button>}</div>
    <p className="rg-sub">保存只写入本人 Windows 的加密保护区。主动验证会将 Key 发给所选供应商查询模型列表，不附带录音或转写。验证成功后仍须单独授权每项用途。</p>
    <form key={provider+entry?.version} className="rg-stack" autoComplete="off" onSubmit={e=>{e.preventDefault();void act('save',e.currentTarget)}}>
      <label>{entry?'新 API Key':'API Key'}<input name="secret" type="password" required minLength={10} maxLength={1024} autoComplete="off"/></label>
      {entry&&<label className="rg-row archive-toggle"><input type="checkbox" required/>确认更换并撤销依赖旧 Key 的授权</label>}
      <div><button disabled={busy} className="rg-primary">{entry?'更换 Key':'保存 Key'}</button></div>
    </form>
    {entry&&<details key={entry.version}><summary>删除 {services[provider]} Key</summary>
      <form className="rg-stack" onSubmit={e=>{e.preventDefault();void act('remove',e.currentTarget)}}>
        <label>验证当前密码并撤销相关授权<input type="password" required name="current_password" autoComplete="current-password" maxLength={128}/></label>
        <div><button className="rg-danger" disabled={busy}>验证并删除 Key</button></div>
      </form></details>}
    {(busy||note)&&<p role="status" className="rg-note">{busy?'正在处理…':note}</p>}
  </section>
}

function Plan({desk,data,devices,clips,open,diagnosis}:View & {diagnosis:boolean}){
  const [source,pick]=useState('')
  const [chosen,select]=useState<string[]>([])
  const [from,setFrom]=useState(()=>dateField(Date.now()-86400000))
  const [until,setUntil]=useState(()=>dateField(Date.now()))
  const [preview,show]=useState<Preview>()
  const [speech,setSpeech]=useState('local')
  const [writer,setWriter]=useState<Writer>(diagnosis?'openai':'local')
  const [model,setModel]=useState('')
  const [watch,setWatch]=useState('')
  const [notify,setNotify]=useState(false)
  const [period,setPeriod]=useState('15')
  const [expiry,setExpiry]=useState('30')
  const [busy,setBusy]=useState('')
  const [note,setNote]=useState('')
  const alive=useRef(true)
  useEffect(()=>{alive.current=true;return ()=>{alive.current=false}},[])
  const sources=new Map(devices.map(d=>[d.device_id,identity(d.name,d.device_id)]))
  if(!diagnosis){
    const self=installation()
    if(clips.some(c=>c.kind==='self'&&c.source===self))sources.set(self,identity('本机麦克风',self))
  }
  const available=clips.filter(c=>c.source===source)
  const selected=available.filter(c=>chosen.includes(c.id))
  const range=diagnosis?{start_ms:Date.parse(from),end_ms:Date.parse(until)}:
    selected.length?{start_ms:bounds(selected[0]).start_ms,end_ms:bounds(selected[selected.length-1]).end_ms}:null
  const valid=range&&range.start_ms<range.end_ms&&range.end_ms-range.start_ms<=86400000
  const key=(provider:string)=>data.keys.find(k=>k.provider===provider&&k.status==='verified')
  const audioKey=speech==='local'?undefined:key('openai')
  const textKey=key(writer)
  const cloud=writer!=='local'&&writer!=='ollama'
  const speechModel=speech==='local'?data.local_model:speech
  const writerModel=writer==='local'?'extract-v1':model.trim()
  const words=watch.split(/[，,、]/).map(s=>s.trim()).filter(Boolean)
  const canOpen=valid&&sources.has(source)&&(diagnosis?!!preview?.events.length:!!speechModel&&(speech==='local'||audioKey))
    &&(!cloud||textKey)&&!!writerModel
  const approval=JSON.stringify([source,range,selected.map(c=>c.id),speech,speechModel,writer,writerModel,watch,notify,
    period,expiry,audioKey?.version,textKey?.version,preview?.digest])
  async function review(){
    if(!range||!valid||!source||busy)return
    setBusy('正在读取脱敏事件…');setNote('');show(undefined)
    try{
      const value=await request<Preview>('analysis/diagnosis/preview',{source,...range},desk.owner)
      if(!Array.isArray(value?.events)||typeof value.digest!=='string')throw Error('预览不完整，请重新核对。')
      show(value)
    }catch(e){setNote(failed(e))}
    finally{setBusy('')}
  }
  async function start(form:HTMLFormElement){
    if(!canOpen||!range||busy)return
    const fields=new FormData(form)
    const owner=desk.owner
    const body={source,...range,writer,writer_model:writerModel,writer_key:textKey?.version,
      text_granted:fields.has('text'),expires_minutes:Number(expiry)}
    setBusy('正在核对授权…');setNote('')
    try{
      let receipt:{id:string}
      if(diagnosis){
        receipt=await request('analysis/diagnosis',{...body,digest:preview!.digest},owner)
      }else{
        if(selected.length>300||selected.some((c,i)=>i&&bounds(c).start_ms<bounds(selected[i-1]).end_ms))
          throw Error('每次限 300 段，请取消勾选重叠的片段。')
        if(words.length>25||words.some(w=>w.length>60))throw Error('最多 25 个关注词，每个限 60 字。')
        const items=[]
        for(const c of selected){
          if(!alive.current)return
          setBusy('正在本机核对版本 · '+(items.length+1)+' / '+selected.length)
          await request(c.kind==='self'?'auth/me':'devices/'+source+'/status',undefined,owner)
          if(!alive.current)return
          items.push((await readClip(desk,c)).item)
        }
        if(!alive.current)return
        receipt=await request('analysis/jobs',{...body,kind:selected[0].kind,items,period_minutes:Number(period),
          watch:words,notify:notify&&!!words.length,speech:speech==='local'?'local':'openai',speech_model:speechModel,
          speech_key:audioKey?.version,windows_granted:fields.has('windows'),cloud_audio_granted:fields.has('audio')},owner)
      }
      if(typeof receipt?.id!=='string')throw Error('请先到任务列表核对提交结果。')
      if(alive.current)open(receipt.id,!diagnosis)
    }catch(e){setNote(failed(e))}
    finally{setBusy('')}
  }
  return <form className="rg-card rg-stack" onSubmit={e=>{e.preventDefault();void start(e.currentTarget)}}>
    <fieldset className="rg-stack" disabled={!!busy}>
      <h2>{diagnosis?'云诊断 · 只读解读事件':'从已封存录音开启分析'}</h2>
      <p className="rg-sub">{diagnosis?'只提供最近 50 条符合条件的事件。可以直接在设备页查看报告，无需云模型。':
        '仅使用此浏览器已保存的原段。手机本地原档请在手机上另行授权。转写与摘要默认不限期保存，可逐段验证删除。'}</p>
      <label>{diagnosis?'已配对设备':'录音来源'}<select required value={source} onChange={e=>{pick(e.target.value);select([]);show(undefined);setNote('')}}>
        <option value="">{sources.size?'请选择设备':'暂无可用来源'}</option>
        {[...sources].map(([id,name])=><option key={id} value={id}>{name}</option>)}
      </select></label>
      {diagnosis?<><div className="rg-row filters">
        <label>开始<input type="datetime-local" required step={1} value={from} onChange={e=>{setFrom(e.target.value);show(undefined)}}/></label>
        <label>结束<input type="datetime-local" required step={1} value={until} onChange={e=>{setUntil(e.target.value);show(undefined)}}/></label>
        <button className="rg-light" type="button" disabled={!valid||!source} onClick={()=>void review()}>预览脱敏事件</button>
      </div>
      {preview&&<div className="analysis-list">
        {preview.events.length?preview.events.map((v,i)=><p key={i}>{time(v.at)} · {v.kind} · 置信度 {v.confidence??'未提供'} · {v.false_alarm?'已标误报':'未标误报'}</p>):'该时段没有可解读事件。'}
      </div>}</>:<>
        {source&&<div className="analysis-list">{available.length?available.map(c=><label className="rg-row archive-toggle" key={c.id}>
          <input type="checkbox" checked={chosen.includes(c.id)} onChange={e=>select(e.target.checked?[...chosen,c.id]:chosen.filter(id=>id!==c.id))}/>
          <span>{span(bounds(c))}<small>{kindName[c.kind]} · {c.state} · {c.id.slice(0,8)}</small></span></label>):'此浏览器没有该设备的已封存录音。'}</div>}
        <label>语音转写<select value={speech} onChange={e=>setSpeech(e.target.value)}>
          <option value="local">本人 Windows · {data.local_model??'本机模型未配置'}</option>
          <option value="gpt-transcribe">OpenAI · gpt-transcribe（整段定位）</option>
          <option value="whisper-1">OpenAI · whisper-1（分句时间，已弃用，预计 2027-02-26 下线）</option>
        </select></label>
        {(speech==='local'?!data.local_model:!audioKey)&&<p className="rg-error">{speech==='local'?'请在本人 Windows 配置本机权重和 speech 依赖。':'请先在「模型与 API Key」验证 OpenAI 凭据。'}</p>}
      </>}
      {range&&!valid&&<p role="alert" className="rg-error">请核对起止时间，每次跨度不超过 24 小时。</p>}
      <div className="rg-row filters">
        <label>文本模型<select value={writer} onChange={e=>{setWriter(e.target.value as Writer);setModel('')}}>
          {(diagnosis?providers:Object.keys(writers) as Writer[]).map(p=><option value={p} key={p}>{writers[p]}</option>)}</select></label>
        {writer!=='local'&&<label>模型 ID<input required pattern="[A-Za-z0-9][A-Za-z0-9._:\\-]*" maxLength={120} value={model} onChange={e=>setModel(e.target.value)}/></label>}
        {!diagnosis&&<label>总结周期（分钟）<input type="number" required min="1" max="1440" value={period} onChange={e=>setPeriod(e.target.value)}/></label>}
        <label>授权时长（分钟）<input type="number" required min="1" max="1440" value={expiry} onChange={e=>setExpiry(e.target.value)}/></label>
      </div>
      {cloud&&!textKey&&<p className="rg-error">请先在「模型与 API Key」验证 {writers[writer]} 凭据。</p>}
      {!diagnosis&&<><label>关注词（可选，用逗号分隔）<input placeholder="输入需要逐段查找的原话" value={watch} onChange={e=>setWatch(e.target.value)}/></label>
        <label className="rg-row archive-toggle"><input type="checkbox" checked={notify&&!!words.length} disabled={!words.length} onChange={e=>setNotify(e.target.checked)}/>命中后立即站内提醒，独立于声音告警</label></>}
      {canOpen&&range&&<div className="rg-stack analysis-approval" key={approval}>
        <strong>{sources.get(source)} · {diagnosis?preview!.events.length+' 条脱敏事件':selected.length+' 段录音'} · 授权 {expiry} 分钟</strong>
        <p>{span(range)}</p>
        {!diagnosis&&<label className="rg-row archive-toggle"><input required type="checkbox" name="windows"/>
          允许将上述原段经私网交给本人 Windows 后端{audioKey?'转送至下方指定云模型':'本机转写'}，用于内容分析</label>}
        {audioKey&&<label className="rg-row archive-toggle"><input required type="checkbox" name="audio"/>
          单独授权 OpenAI · {speech} · {audioKey.mask} 接收所选音频进行云转写</label>}
        {textKey&&<label className="rg-row archive-toggle"><input required type="checkbox" name="text"/>
          单独授权 {writers[writer]} · {writerModel} · {textKey.mask} {diagnosis?'仅接收预览事件进行只读诊断':'仅接收所选片段的转写进行总结'}</label>}
        <p className="rg-sub">{cloud||audioKey?'云调用可能产生费用。撤销仅阻止后续发送，无法追回已送达内容。':'全部使用本人 Windows 本机处理。'}
          {!diagnosis&&'请保持本页打开以逐段提交。'}</p>
      </div>}
      <div><button className="rg-primary" disabled={!canOpen}>{diagnosis?'授权并解读事件':'授权并开启分析'}</button></div>
    </fieldset>
    {(busy||note)&&<p className="rg-note" role="status">{busy||note}</p>}
  </form>
}
