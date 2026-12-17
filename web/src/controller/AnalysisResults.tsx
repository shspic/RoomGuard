import {useEffect,useRef,useState} from 'react'
import {request,time} from './api'
import {datetime,failed,getJob,jobPath,kindName,original,span,upload,writers,
  type History,type Item,type Job,type Task} from './AnalysisData'
import type {Desk} from './media'

type Props={desk:Desk,id:string,send:boolean,name:(job:History)=>string}
type Action='pause'|'resume'|'revoke_audio'|'revoke_text'|'summarize'
type Playback={url:string,at:number,offset:number}
const states={waiting:'待汇总',ready:'待提交',running:'处理中',pending:'受理待核对',done:'已完成',failed:'已暂停',deleted:'已验证删除'}
const audioEnd=(item:Item)=>item.start_ms+Math.ceil(item.samples/16)

function Progress({task}:{task:Task}){
  return <div>
    <strong>{states[task.status]}</strong>{task.reason&&' · '+task.reason}
    {!!task.attempts&&<small>领取 {task.attempts} 次 · 最近开始 {time(task.started_at)}
      {task.finished_at&&' · 返回 '+time(task.finished_at)}</small>}
    {task.status==='pending'&&<p className="rg-error">请先核对供应商的请求记录和账单，未确认前不会重发。本地关联号 {task.request_id}</p>}
  </div>
}

export function AnalysisResults({desk,id,send,name}:Props){
  const [job,setJob]=useState<Job>()
  const [note,setNote]=useState('')
  const [busy,setBusy]=useState(false)
  const [playing,setPlaying]=useState<Playback>()
  const [revision,refresh]=useState(0)
  const running=useRef(send)
  const transfer=useRef<AbortController|null>(null)
  const generation=useRef(0)
  const playVersion=useRef(0)
  const owner=desk.owner
  const path=jobPath(id)
  const stop=()=>{running.current=false;transfer.current?.abort()}
  const silence=()=>{playVersion.current++;setPlaying(undefined)}
  useEffect(()=>()=>{if(playing)URL.revokeObjectURL(playing.url)},[playing])
  useEffect(()=>()=>{playVersion.current++;stop()},[])

  // 逐段取得最新授权。网络状态不明时停止队列，刷新只读状态，须手动继续。
  useEffect(()=>{
    if(busy)return
    const token=++generation.current
    const active=()=>generation.current===token
    let timer:number
    async function update(){
      let delay=10000
      try{
        const latest=await getJob(owner,id)
        if(!active())return
        setJob(latest)
        const working=latest.items.some(i=>i.status==='running')
        if(working||latest.periods.some(p=>p.status==='running'))delay=1200
        if(latest.blocked.audio||latest.kind==='phone'||latest.items.some(i=>i.status==='failed'||i.status==='pending'))stop()
        if(!running.current||working)return
        const item=latest.items.find(i=>i.status==='ready')
        if(!item){stop();return}
        try{
          const file=await original(desk,latest,item)
          if(!active()||!running.current)return
          const check=await getJob(owner,id)
          if(!active()||!running.current)return
          if(check.blocked.audio||!check.items.some(i=>i.clip_id===item.clip_id&&i.sha256===item.sha256&&i.status==='ready')){
            stop();setJob(check);return
          }
          const controller=new AbortController()
          transfer.current=controller
          await upload(owner,id,item,file,controller)
          delay=500
        }catch(e){
          if(active()){stop();setNote(failed(e))}
        }finally{transfer.current=null}
      }catch(e){
        if(active()){stop();silence();setJob(undefined);setNote(failed(e))}
      }finally{
        if(active())timer=window.setTimeout(update,delay)
      }
    }
    void update()
    return ()=>{generation.current++;clearTimeout(timer)}
  },[owner,id,desk,busy,revision])

  async function act(action:Action|'erase',item?:Item,form?:HTMLFormElement){
    if(busy)return
    stop();setBusy(true);setNote('')
    try{
      if(action==='erase'&&item&&form){
        const password=new FormData(form).get('password')
        form.reset()
        await request(path+'/erase/'+item.clip_id,{current_password:password},owner)
        silence();setNote('已删除本段转写、相关提醒及受影响的摘要。原录音仍在产档设备。')
      }else{
        await request(path+'/action',{action},owner)
        running.current=action==='resume'
        setNote(({pause:'已暂停。',resume:'已重新核对授权，继续可处理的部分。',
          revoke_audio:'已撤销后续音频处理。',revoke_text:'已撤销后续文本处理。',
          summarize:'正在核对已完成的部分。',erase:''})[action])
      }
    }catch(e){setNote(failed(e))}
    finally{setBusy(false)}
  }
  async function play(item:Item,at:number){
    silence();setNote('')
    const version=playVersion.current
    try{
      const current=await getJob(owner,id)
      if(version!==playVersion.current)return
      const file=await original(desk,current,item)
      if(version!==playVersion.current)return
      await getJob(owner,id)
      if(version!==playVersion.current)return
      setPlaying({url:URL.createObjectURL(file),offset:(at-item.start_ms)/1000,at})
    }catch(e){if(version===playVersion.current)setNote(failed(e))}
  }
  function jump(item:Item,at:number){
    return job?.kind==='phone'?<small>在原手机回听 · {datetime(at)}</small>:
      <button type="button" className="rg-link" onClick={()=>void play(item,at)}>回听 · {datetime(at)}</button>
  }
  const diagnosis=job?.kind==='diagnosis'
  const complete=job?.items.filter(i=>i.status==='done').length??0
  const reload=()=>{setNote('');refresh(n=>n+1)}
  return <>
    <section className="rg-card rg-stack">
      <div className="rg-row spread"><h2>{job?name(job):'任务详情'}</h2>
        <button className="rg-link" disabled={busy} onClick={reload}>核对进度</button></div>
      {note&&<p className="rg-note" role="status">{note}</p>}
      {job&&<>
        <p>{kindName[job.kind]} · {span(job)}</p>
        {!diagnosis&&<div className="rg-report">
          <span>转写<strong>{complete} / {job.items.length} 段</strong></span>
          <span>周期<strong>{job.period_minutes} 分钟</strong></span>
          <span>命中<strong>{job.alerts.length} 处</strong></span>
          <span>站内提醒<strong>{job.notify?'开启':'关闭'}</strong></span>
        </div>}
        <div className="rg-stack analysis-approval">
          <strong>{job.paused?'已暂停 · ':''}授权至 {time(job.expires_at)}</strong>
          {!diagnosis&&<p>音频 · {job.speech==='local'?'本人 Windows':'OpenAI'} · {job.speech_model}
            {job.blocked.audio&&' · '+job.blocked.audio}</p>}
          <p>{diagnosis?'事件':'转写'} · {writers[job.writer]} · {job.writer_model}{job.blocked.text&&' · '+job.blocked.text}</p>
          <p className="rg-sub">暂停或撤销仅阻止后续处理，已送达的资料无法追回。撤销后须重新授权。</p>
          <div className="rg-row">
            {!diagnosis&&!job.paused&&<button disabled={busy} className="rg-light" onClick={()=>void act('pause')}>暂停分析</button>}
            {!diagnosis&&<button disabled={busy} className="rg-primary" onClick={()=>void act('resume')}>核对授权并继续</button>}
            {!diagnosis&&!!complete&&<button disabled={busy||!!job.blocked.text} className="rg-light" onClick={()=>void act('summarize')}>汇总已完成部分</button>}
            {!diagnosis&&!job.audio_revoked_at&&<button disabled={busy} className="rg-danger" onClick={()=>void act('revoke_audio')}>撤销音频授权</button>}
            {!job.text_revoked_at&&<button disabled={busy} className="rg-danger" onClick={()=>void act('revoke_text')}>撤销{diagnosis?'诊断':'文本'}授权</button>}
          </div>
          {job.kind==='phone'&&<p>本段由原手机单独授权。待提交的原声需回到原手机操作。</p>}
        </div>
        {!!job.watch.length&&<p>逐段关注 · {job.watch.join('、')}</p>}
        {playing&&<div><p>原段回听 · {datetime(playing.at)}</p>
          <audio key={playing.url} src={playing.url} autoPlay controls onLoadedMetadata={e=>{e.currentTarget.currentTime=playing.offset}}/>
          <button className="rg-link" onClick={silence}>结束回听</button></div>}
        <div aria-live="polite" className="rg-stack">{job.alerts.map((hit,index)=>{
          const item=job.items.find(i=>i.clip_id===hit.clip_id)
          return <div key={index} className="rg-error">
            <strong>疑似事件，待复核 · 命中「{hit.word}」</strong>
            <p>命中 {time(hit.hit_at)} · {hit.notified_at?'站内提醒 '+time(hit.notified_at):'未开启提醒'}</p>
            {item&&jump(item,hit.start_ms)}
          </div>
        })}</div>
      </>}
    </section>
    {job&&<section className="rg-card rg-stack">
      <h2>{diagnosis?'脱敏事件解读':'周期总结'}</h2>
      <p className="rg-sub">{diagnosis?'模型仅提供参考，实际状态请以设备报告和回执为准。':'覆盖仅计入已转写片段。缺口含未选、暂不可取及未完成区间，不能推定当时是否录音。'}</p>
      {job.periods.map(p=>{
        const first=job.items.find(i=>i.status==='done'&&audioEnd(i)>p.start_ms&&i.start_ms<p.end_ms)
        return <div className="record-row" key={p.start_ms}>
          <strong>{span(p)}</strong>
          {!diagnosis&&<div>实际覆盖 {(p.covered_ms??0)/1000} 秒
            {!!p.gaps?.length&&<details><summary>{p.gaps.length} 处缺口</summary>
              {p.gaps.map(([start_ms,end_ms])=><p key={start_ms}>{span({start_ms,end_ms})}</p>)}</details>}</div>}
          <Progress task={p}/>
          {p.summary&&<p>{p.summary}</p>}
          {first&&<div>{jump(first,Math.max(p.start_ms,first.start_ms))}</div>}
        </div>
      })}
    </section>}
    {job&&!diagnosis&&<section className="rg-card rg-stack">
      <h2>逐段转写与回听</h2>
      <p className="rg-sub">{job.speech_model==='gpt-transcribe'?'此模型只提供整段定位。':''}润色只整理间距和句末标点。听不清或有疑问时请核对原声。</p>
      {job.items.map((item,index)=><article className="record-row" key={item.clip_id}>
        <strong>第 {index+1} 段 · {item.clip_id.slice(0,8)}</strong>
        <span>{span({start_ms:item.start_ms,end_ms:audioEnd(item)})}</span>
        <Progress task={item}/>
        {!item.lines.length&&<div>{item.status==='done'&&<p>未识别到清晰语句，请回听核对。</p>}{jump(item,item.start_ms)}</div>}
        {item.lines.map((line,i)=><div key={i} className="analysis-line">
          {jump(item,line.start_ms)}
          <p>原稿 · {line.text}</p><p className="rg-sub">润色 · {line.polished}</p>
        </div>)}
        {item.status==='done'&&<details><summary>删除本段分析结果</summary>
          <form className="rg-stack" onSubmit={e=>{e.preventDefault();void act('erase',item,e.currentTarget)}}>
            <p>这将移除复用此版本的转写、相关站内提醒和关联摘要。原始录音保留。此操作无法撤销。</p>
            <label>验证当前密码<input type="password" name="password" autoComplete="current-password" maxLength={128} required/></label>
            <div><button className="rg-danger" disabled={busy}>验证并删除本段结果</button></div>
          </form>
        </details>}
      </article>)}
    </section>}
  </>
}
