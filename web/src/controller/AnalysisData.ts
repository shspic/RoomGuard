import {request,time} from './api'
import {wav,type Clip} from './archive'
import type {Desk} from './media'

export const services={deepseek:'DeepSeek',openai:'OpenAI',claude:'Claude',gemini:'Gemini',glm:'GLM',kimi:'Kimi',minimax:'MiniMax'}
export const writers={local:'本机摘录',ollama:'本机 Ollama',...services}
export type Cloud=keyof typeof services
export type Writer=keyof typeof writers
export type Config={local_model:string|null,keys:{provider:Cloud,version:string,mask:string,status:'missing'|'unverified'|'failed'|'verified'}[]}
export type Span={start_ms:number,end_ms:number}
export type Preview={digest:string,events:{at:string,kind:string,confidence:number|null,false_alarm:boolean|null}[]}
export type History=Span & {id:string,kind:'self'|'phone'|'remote'|'diagnosis',source:string,paused:boolean,expires_at:string,created_at:string,hits?:number}
export type Task={status:'waiting'|'ready'|'running'|'done'|'pending'|'failed'|'deleted',reason?:string,attempts?:number,
  request_id?:string,started_at?:string,finished_at?:string}
export type Item=Task & {clip_id:string,start_ms:number,samples:number,sha256:string,lines:(Span & {text:string,polished:string})[]}
export type Period=Span & Task & {covered_ms?:number,gaps?:[number,number][],summary:string|null}
export type Job=History & {
  speech:'openai'|'local',speech_model:string,writer:Writer,writer_model:string,period_minutes:number,
  notify:boolean,watch:string[],blocked:{audio?:string,text?:string},text_revoked_at:string|null,audio_revoked_at:string|null,
  items:Item[],periods:Period[],alerts:{clip_id:string,start_ms:number,word:string,hit_at:string,notified_at:string|null}[]
}
export const kindName={self:'仅录音',phone:'手机原档',remote:'在线保存',diagnosis:'云诊断'}
export const datetime=(at:number)=>time(new Date(at).toISOString())+'.'+String(Math.floor(at)%1000).padStart(3,'0')
export const bounds=(c:Clip)=>({start_ms:Math.floor(c.start),end_ms:Math.floor(c.start)+Math.ceil(c.count/16)})
export const span=(s:Span)=>datetime(s.start_ms)+' 至 '+datetime(s.end_ms)
export const failed=(e:unknown)=>e instanceof Error&&!(e instanceof DOMException)?e.message:'操作未完成，请核对网络、账号和本机存储。'
export const jobPath=(id:string)=>'analysis/jobs/'+encodeURIComponent(id)
const bad='返回内容不完整，请刷新核对。'
export async function config(owner:string) {
  const data=await request<Config>('analysis/config',undefined,owner)
  if(!Array.isArray(data?.keys)||!data.keys.every(k=>Object.prototype.hasOwnProperty.call(services,k.provider)&&typeof k.mask==='string'
    &&typeof k.version==='string')||!(data.local_model===null||typeof data.local_model==='string'))throw Error(bad)
  return data
}
export async function getJob(owner:string,id:string){
  const job=await request<Job>(jobPath(id),undefined,owner)
  if(job?.id!==id||!Object.prototype.hasOwnProperty.call(kindName,job.kind)||!Object.prototype.hasOwnProperty.call(writers,job.writer)||!job.blocked||
    !Array.isArray(job.watch)||!Array.isArray(job.alerts)||!Array.isArray(job.periods)||
    !Array.isArray(job.items)||!job.items.every(i=>typeof i.clip_id==='string'&&Array.isArray(i.lines)))throw Error(bad)
  return job
}

export async function readClip(desk:Desk,clip:Clip) {
  const file=wav([await desk.library.read(clip)])
  const bytes=new Uint8Array(await crypto.subtle.digest('SHA-256',await file.arrayBuffer()))
  const sha256=Array.from(bytes,n=>n.toString(16).padStart(2,'0')).join('')
  return {file,item:{clip_id:clip.id,start_ms:bounds(clip).start_ms,samples:clip.count,sha256}}
}

export async function original(desk:Desk,job:Job,item:Item) {
  const clip=(await desk.library.list()).find(c=>c.id===item.clip_id&&c.source===job.source&&c.kind===job.kind)
  if(!clip||clip.state==='写入中'||bounds(clip).start_ms!==item.start_ms||clip.count!==item.samples)
    throw Error('此浏览器暂不可取原段，请在保存原段的设备核对。')
  const data=await readClip(desk,clip)
  if(data.item.sha256!==item.sha256)throw Error('片段版本已变化，请重新核对。')
  return data.file
}

// WAV 使用二进制正文。与 JSON 请求同样绑定账号，超时后只核对状态。
export async function upload(owner:string,id:string,item:Item,file:Blob,controller:AbortController) {
  const timer=window.setTimeout(()=>controller.abort(),60000)
  try{
    const path='/api/v1/'+jobPath(id)+'/audio/'+encodeURIComponent(item.clip_id)
    const result=await fetch(path,{method:'POST',body:file,signal:controller.signal,redirect:'error',
      credentials:'same-origin',cache:'no-store',headers:{'X-RoomGuard-Account':owner,'Content-Type':'audio/wav'}})
    const body=await result.json()
    if(!result.ok&&typeof body?.message==='string')throw Error(body.message)
    if(result.status!==202||body?.id!==id)throw Error(bad)
  }catch(e){
    if(e instanceof TypeError||e instanceof DOMException)throw Error('提交状态待核对，请刷新任务后再决定是否继续。')
    throw e
  }finally{clearTimeout(timer)}
}
