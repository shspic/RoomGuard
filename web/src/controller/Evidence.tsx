import {useEffect,useRef,useState} from 'react'
import {request,time,type Status} from './api'
import {wav,type Clip} from './archive'
import type {Desk} from './media'

export type Span={start:number,end:number}
type Row=Span & {id:string,clip?:Clip,pcm?:Int16Array}
type Exchange={id:string,start_ms:number,end_ms:number,expires_ms:number,complete:boolean,clips:{id:string,start_ms:number}[]}
const stamp=(n:number)=>time(new Date(n).toISOString())+'.'+String(Math.floor(n)%1000).padStart(3,'0')
const show=({start,end}:Span)=>stamp(start)+' 至 '+stamp(end)

export async function playable(desk:Desk,source:string,range:Span){
  const rows:Row[]=[]
  for(const c of await desk.library.list()){
    const end=c.start+c.count/16
    if(c.kind!=='remote'||c.source!==source||c.state==='写入中'||c.start>=range.end||end<=range.start)continue
    try{
      await desk.library.read(c)
      rows.push({id:c.id,clip:c,start:Math.max(range.start,c.start),end:Math.min(range.end,end)})
    }catch{continue}
  }
  return rows
}

export function Coverage({desk,device,range,items}:{desk:Desk,device:Status,range:Span,items:Row[]}){
  const [url,setUrl]=useState('')
  const [note,setNote]=useState('')
  const [busy,setBusy]=useState(false)
  const alive=useRef(true)
  useEffect(()=>()=>{alive.current=false},[])
  useEffect(()=>()=>{if(url)URL.revokeObjectURL(url)},[url])
  const gaps:Span[]=[]
  let cursor=range.start
  for(const row of items){
    if(row.start>cursor)gaps.push({start:cursor,end:row.start})
    cursor=Math.max(cursor,row.end)
  }
  if(cursor<range.end)gaps.push({start:cursor,end:range.end})

  async function render(selected:Row[],download=false){
    setUrl('');setNote('');setBusy(true)
    try{
      const samples:Int16Array[]=[]
      for(const row of selected){
        if(!alive.current)return
        if(row.pcm)samples.push(row.pcm)
        if(row.clip){
          const pcm=await desk.library.read(row.clip)
          samples.push(pcm.subarray(Math.ceil((row.start-row.clip.start)*16),Math.ceil((row.end-row.clip.start)*16)))
        }
      }
      await request('devices/'+device.device_id+'/status',undefined,desk.owner)
      if(!alive.current)return
      const src=URL.createObjectURL(wav(samples))
      if(download){
        const a=document.createElement('a')
        a.href=src;a.download='RoomGuard-'+device.device_id.slice(0,8)+'-'+Math.floor(selected[0].start)+'.wav'
        a.click();setTimeout(()=>URL.revokeObjectURL(src),30000)
        setNote('已请求下载到本机，文件未加密。')
      }else{setUrl(src);setNote(device.name+' · '+stamp(selected[0].start)+' 起，共 '+selected.length+' 段。')}
    }catch{setNote('无法核对原片段、账号或设备，请刷新后重查。')}
    finally{setBusy(false)}
  }
  return <div className="rg-stack">
    <strong>{device.name} · {items.length} 段可回听</strong>
    {!!items.length&&<div className="rg-row">
      <button className="rg-light" disabled={busy} onClick={()=>void render(items)}>连续回听</button>
      <button className="rg-light" disabled={busy} onClick={()=>void render(items,true)}>导出全部留存 WAV</button>
    </div>}
    {note&&<p role="status">{note}</p>}
    {url&&<audio controls autoPlay src={url}/>}
    <div className="rg-evidence">
      {items.map(r=><div key={r.id}><button disabled={busy} className="rg-link" onClick={()=>void render([r])}>
        回听 {show(r)} · {r.clip?'主控在线保存':'原机取回'} · {r.id.slice(0,8)}</button></div>)}
      {gaps.map(g=><p key={g.start} className="rg-warn">{show(g)} 没有可核验录音，该时段内容无法确认。</p>)}
    </div>
    <small>只拼接所选区间的实际声音，缺口不填静音。中断事件请对照设备与播放报告。</small>
  </div>
}

export function Review({desk,device,range}:{desk:Desk,device:Status,range:Span}){
  const [exchange,setExchange]=useState<Exchange>()
  const [rows,setRows]=useState<Row[]>()
  const [note,setNote]=useState('')
  const [busy,setBusy]=useState(false)
  const base='devices/'+device.device_id+'/reviews'
  const active=useRef(true)
  useEffect(()=>()=>{active.current=false},[])
  useEffect(()=>{
    if(!exchange)return
    const timeout=setTimeout(()=>{
      setExchange(undefined);setRows(undefined);setNote('申请已到期，临时取件已关闭。')
    },Math.max(0,exchange.expires_ms-Date.now()))
    return ()=>clearTimeout(timeout)
  },[exchange])
  async function go(action:'apply'|'get'|'close'){
    setBusy(true);setNote('')
    try{
      if(action==='apply'){
        if(!(range.start<range.end&&range.end-range.start<=3600000))throw Error('请填写一小时以内的有效时段。')
        if(!confirm(device.name+' · '+show(range)+'\n向手机申请上述范围的原音，经本人私网后端暂存至多五分钟，送达本浏览器。请在手机端再次核对。'))return
        setExchange(await request<Exchange>(base,{confirm:true,start_ms:range.start,end_ms:range.end},desk.owner))
      }else if(exchange){
        const path=base+'/'+exchange.id
        if(action==='close'){
          await request(path,undefined,desk.owner,'DELETE')
          setRows(undefined);setExchange(undefined);setNote('已结束取件。')
          return
        }
        const data=await request<Exchange>(path,undefined,desk.owner)
        if(!data.complete){setNote('等待手机确认完成，已暂存 '+data.clips.length+' 段。');return}
        const result:Row[]=[]
        for(const {id,start_ms:start} of data.clips.sort((a,b)=>a.start_ms-b.start_ms)){
          if(!active.current)return
          const response=await fetch('/api/v1/'+path+'/parts/'+id,{cache:'no-store',redirect:'error',credentials:'same-origin',
            headers:{'X-RoomGuard-Account':desk.owner},signal:AbortSignal.timeout(30000)})
          if(!response.ok||!response.headers.get('content-type')?.startsWith('audio/wav'))throw Error('读取失败，请核对期限与会话。')
          const pcm=new Int16Array(await response.arrayBuffer(),44)
          const end=start+pcm.length/16
          if(!pcm.length||start<data.start_ms||end>data.end_ms)throw Error('片段与申请范围不符。')
          result.push({id,start,end,pcm})
        }
        if(Date.now()<data.expires_ms&&active.current)setRows(result)
      }
    }catch(e){setNote((e as Error).message)}
    finally{setBusy(false)}
  }
  return <div className="rg-stack">
    <p>手机 → 本人私网服务 → 此浏览器内存。最长一小时，五分钟后清空暂存。本次不授权分析。</p>
    {device.connection!=='online'&&<p className="rg-warn">待设备上线。申请到期后需重新发起。</p>}
    {exchange?<><p>申请 {exchange.id.slice(0,8)} · {show({start:exchange.start_ms,end:exchange.end_ms})} · {stamp(exchange.expires_ms)} 到期</p>
      <p>请在原机打开「主控取件申请」核对编号及范围，再回到此处取回。</p>
      <div className="rg-row">{!rows&&<button className="rg-primary" disabled={busy} onClick={()=>void go('get')}>核对并取回</button>}
        <button className="rg-light" disabled={busy} onClick={()=>void go('close')}>结束取件</button></div>
      {rows&&<Coverage desk={desk} device={device} range={{start:exchange.start_ms,end:exchange.end_ms}} items={rows}/>}
    </>:<button className="rg-light" disabled={busy} onClick={()=>void go('apply')}>向手机申请所选时段</button>}
    {note&&<p role="status">{note}</p>}
  </div>
}
