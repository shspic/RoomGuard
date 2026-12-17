import {rate,type Frame} from './player'

export const full=rate*300
export type Origin={source:string,name:string,kind:'remote'|'self'}
export type Clip=Origin & {
  id:string, owner:string, session:string, part:number, group:number, start:number,
  count:number, bytes:number, blocks:number, state:string
}
type Block={iv:Uint8Array<ArrayBuffer>,cipher:ArrayBuffer,count:number,state:string}
const dbName='RoomGuard.Audio.v1'
const lockName=(id:string)=>dbName+':'+id
// 中断仅是索引视图。磁盘上保留原状态，不依赖剩余配额补写尾块或改动认证数据。
const diskState=(c:Clip)=>c.state==='中断段'?'写入中':c.state

export type Retention={days:number,limit:number}

// 只标记待复核的已封存片段。按时间从旧到新核算释放量，删除仍逐段验证。
export function cleanupCandidates(rows:Clip[],policy:Retention,now:number){
  const suggested=new Map<string,string>()
  let total=rows.reduce((n,c)=>n+c.bytes,0)
  for(const c of rows){
    if(c.state==='写入中')continue
    const expired=policy.days>0&&c.start+c.count*1000/rate<=now-policy.days*86400000
    if(expired||(policy.limit>0&&total>policy.limit*1048576)){
      suggested.set(c.id,expired?'已到保存天数':'超过空间目标，优先清理较早片段')
      total-=c.bytes
    }
  }
  return suggested
}

function result<T>(r:IDBRequest<T>){
  return new Promise<T>((yes,no)=>{
    r.onsuccess=()=>yes(r.result)
    r.onerror=()=>no(r.error)
  })
}
function done(tx:IDBTransaction){
  return new Promise<void>((yes,no)=>{
    tx.oncomplete=()=>yes()
    tx.onabort=()=>no(tx.error??Error('本地事务中止'))
  })
}
async function open(){
  const db=indexedDB.open(dbName,1)
  db.onupgradeneeded=()=>{
    db.result.createObjectStore('keys')
    db.result.createObjectStore('clips',{keyPath:['owner','id']}).createIndex('owner','owner')
    db.result.createObjectStore('blocks')
  }
  return result(db)
}

async function identity(db:IDBDatabase,owner:string){
  const fresh=await crypto.subtle.generateKey({name:'AES-GCM',length:256},false,['encrypt','decrypt'])
  const tx=db.transaction('keys','readwrite')
  const store=tx.objectStore('keys')
  const key:CryptoKey=await result(store.get(owner))
  if(!key)store.add(fresh,owner)
  await done(tx)
  return key||fresh
}

// 16 kHz 单声道，逐样本 μ 律压缩。尾段不填充，解码后可按样本裁剪。
function compress(input:Int16Array){
  const out=new Uint8Array(input.length)
  for(let i=0;i<input.length;i++){
    const mag=Math.min(32635,Math.abs(input[i]))+132
    const exponent=24-Math.clz32(mag)
    out[i]=~((input[i]<0?128:0)|(exponent<<4)|((mag>>(exponent+3))&15))
  }
  return out
}
function expand(bytes:Uint8Array,output:Int16Array,base:number){
  for(let i=0;i<bytes.length;i++){
    const value=~bytes[i]
    const mag=(((value&15)*8+132)<<((value>>4)&7))-132
    output[base+i]=(value&128)?-mag:mag
  }
}
function binding(c:Clip,ordinal:number,count:number,state:string){
  return new TextEncoder().encode(JSON.stringify([dbName,c.owner,c.source,c.name,c.kind,c.session,
    c.id,c.group,c.part,c.start,ordinal,count,state]))
}
function blockRange(c:Clip){
  return IDBKeyRange.bound([c.owner,c.id,0],[c.owner,c.id,full])
}

export class Library {
  private db?:Promise<IDBDatabase>
  private key?:Promise<CryptoKey>
  constructor(readonly owner:string){}
  private connect(){return this.db??=open()}
  private secret(db:IDBDatabase){return this.key??=identity(db,this.owner)}
  async list(){
    const db=await this.connect()
    const rows:Clip[]=await result(db.transaction('clips').objectStore('clips').index('owner').getAll(this.owner))
    for(const c of rows){
      if(c.state!=='写入中'||!navigator.locks)continue
      await navigator.locks.request(lockName(c.id),{ifAvailable:true},async lock=>{
        if(!lock)return
        // 列表查询与取得锁之间可能刚好写入最后一块。
        const latest:Clip=await result(db.transaction('clips').objectStore('clips').get([c.owner,c.id]))
        if(latest)Object.assign(c,latest,{state:latest.state==='写入中'?'中断段':latest.state})
      })
    }
    return rows.sort((a,b)=>a.start-b.start)
  }
  async append(c:Clip,samples:Int16Array){
    if(this.owner!==c.owner)throw Error('账号已变化')
    const db=await this.connect()
    const key=await this.secret(db)
    const iv=crypto.getRandomValues(new Uint8Array(12))
    const ordinal=c.blocks-1
    const cipher=await crypto.subtle.encrypt({name:'AES-GCM',iv,
      additionalData:binding(c,ordinal,c.count,c.state)},key,compress(samples))
    const tx=db.transaction(['clips','blocks'],'readwrite',{durability:'strict'})
    tx.objectStore('blocks').add({iv,cipher,count:c.count,state:c.state},[c.owner,c.id,ordinal])
    tx.objectStore('clips').put(c)
    await done(tx)
  }
  async read(c:Clip){
    if(c.owner!==this.owner||c.count>full||c.count<1)throw Error('片段归属或时长异常')
    const db=await this.connect()
    const key=await this.secret(db)
    const blocks:Block[]=await result(db.transaction('blocks').objectStore('blocks').getAll(blockRange(c)))
    if(blocks.length!==c.blocks||blocks[blocks.length-1]?.state!==diskState(c))throw Error('片段已变化，请刷新')
    const output=new Int16Array(c.count)
    let offset=0
    for(let i=0;i<blocks.length;i++){
      const {iv,cipher,count,state}=blocks[i]
      const plain=await crypto.subtle.decrypt({name:'AES-GCM',iv,
        additionalData:binding(c,i,count,state)},key,cipher)
      if(offset+plain.byteLength!==count)throw Error('块序或长度异常')
      expand(new Uint8Array(plain),output,offset)
      offset=count
    }
    if(offset!==c.count)throw Error('未取得完整录音')
    return output
  }
  async remove(c:Clip){
    if(c.owner!==this.owner||c.state==='写入中')throw Error('不能删除此片段')
    const db=await this.connect()
    await navigator.locks.request(lockName(c.id),{ifAvailable:true},async lock=>{
      if(!lock)throw Error('片段正在使用，请刷新')
      const tx=db.transaction(['clips','blocks'],'readwrite')
      const clips=tx.objectStore('clips')
      const latest:Clip=await result(clips.get([c.owner,c.id]))
      if(!latest||latest.state!==diskState(c)||latest.session!==c.session||
          latest.blocks!==c.blocks||latest.count!==c.count)throw Error('片段已变化，请刷新')
      tx.objectStore('blocks').delete(blockRange(c))
      clips.delete([c.owner,c.id])
      await done(tx)
    })
  }
}

// 以实收样本为唯一分段依据。队列有上限，失败后不再拼接后来的音频。
export class Writer {
  private session=crypto.randomUUID()
  private clip?:Clip
  private pending=new Int16Array(rate)
  private used=0
  private index=0
  private anchor=0
  private backlog=0
  private queue=Promise.resolve()
  private release?:()=>void
  private lease?:Promise<void>
  private failed=false
  private sealed=false
  reliable=0
  constructor(private lib:Library,private origin:Origin,private signal:(error?:string)=>void){}
  // 从首块提交前一直持有到整段结束，包括两次写入之间。关页由浏览器释放。
  private lock(id:string){
    return new Promise<void>((ready,fail)=>{
      this.lease=navigator.locks.request<void>(lockName(id),()=>new Promise<void>(release=>{
        this.release=release
        ready()
      })).catch(fail)
    })
  }
  write({samples,at}:Pick<Frame,'samples'|'at'>){
    if(this.sealed||this.failed)return
    let offset=0
    while(!this.sealed&&offset<samples.length){
      if(!this.clip){
        if(this.index===0)this.anchor=at
        this.clip={...this.origin,id:crypto.randomUUID(),session:this.session,owner:this.lib.owner,
          start:this.anchor+300000*this.index,group:Math.floor(this.index/12)+1,part:this.index%12+1,
          state:'写入中',count:0,blocks:0,bytes:0}
      }
      const size=Math.min(rate-this.used,samples.length-offset)
      this.pending.set(samples.subarray(offset,offset+size),this.used)
      this.used+=size
      offset+=size
      if(this.used===rate){
        const complete=this.clip.count+rate===full
        this.flush(complete?'完整段':'写入中')
        if(complete){this.index++;this.clip=undefined}
      }
    }
  }
  private flush(state:string){
    const clip=this.clip!
    const samples=this.pending.slice(0,this.used)
    this.used=0
    clip.state=state
    clip.count+=samples.length
    clip.blocks++
    clip.bytes+=samples.length+28
    const snapshot={...clip}
    if(this.backlog>=16){this.sealed=true;this.signal('写入积压，已停止本次存档。');return}
    this.backlog++
    this.queue=this.queue.then(async()=>{
      if(this.failed)return
      if(snapshot.blocks===1)await this.lock(snapshot.id)
      await this.lib.append(snapshot,samples)
      this.reliable=snapshot.start+snapshot.count*1000/rate
      this.signal()
    }).catch((e)=>{
      this.failed=true
      this.signal(e?.name==='QuotaExceededError'?'本机空间不足，请核对已保存部分。':'加密或写入失败，请核对浏览器存储。')
    }).finally(async()=>{
      this.backlog--
      if(this.release&&(this.failed||state!=='写入中'||(this.sealed&&!this.backlog))){
        this.release()
        this.release=undefined
        await this.lease
      }
    })
  }
  seal(reason:string){
    if(!this.sealed&&this.clip&&!this.failed)this.flush('尾段 · '+reason)
    this.sealed=true
    return this.queue
  }
}

export function wav(parts:Int16Array[]){
  const length=parts.reduce((n,v)=>n+v.byteLength,0)
  const header=new DataView(new ArrayBuffer(44))
  function tag(n:number,s:string){[...s].forEach((v,i)=>header.setUint8(n+i,v.charCodeAt(0)))}
  tag(0,'RIFF');header.setUint32(4,length+36,true);tag(8,'WAVEfmt ')
  header.setUint32(16,16,true);header.setUint16(20,1,true);header.setUint16(22,1,true)
  header.setUint32(24,rate,true);header.setUint32(28,rate*2,true);header.setUint16(32,2,true)
  header.setUint16(34,16,true);tag(36,'data');header.setUint32(40,length,true)
  return new Blob([header.buffer,...parts.map(v=>v.slice().buffer)],{type:'audio/wav'})
}
