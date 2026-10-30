type Meta = {
  format: string; owner: string; id: string; segment: string; session: string;
  source: string; mode: string; startedAt: number; index: number; group: number;
  offset: number; frames: number; seconds: number; state: string; reason: string;
  bytes: number; gapEnd: number;
};
export type Segment = Meta & {iv: ArrayBuffer; encrypted: Blob; metadataIv: ArrayBuffer; metadataTag: ArrayBuffer};
type Journal = {id: string; owner: string; session: string};
const LIMIT = 4800000;
function database(): Promise<IDBDatabase> {
  return new Promise((resolve, reject) => {
    const request = indexedDB.open('roomguard-audio', 4);
    request.onupgradeneeded = () => {
      const db = request.result;
      if (!db.objectStoreNames.contains('keys')) db.createObjectStore('keys');
      for (const name of ['segments', 'chunks', 'journals']) {
        const store = db.objectStoreNames.contains(name) ? request.transaction!.objectStore(name) : db.createObjectStore(name, {keyPath: 'id'});
        if (!store.indexNames.contains('owner')) store.createIndex('owner', 'owner');
        if (name === 'segments' && !store.indexNames.contains('startedAt')) store.createIndex('startedAt', 'startedAt');
        if (name === 'segments' && !store.indexNames.contains('ownerStarted')) store.createIndex('ownerStarted', ['owner','startedAt']);
        if (name === 'chunks' && !store.indexNames.contains('segment')) store.createIndex('segment', 'segment');
      }
    };
    request.onerror = () => reject(request.error);
    request.onsuccess = () => resolve(request.result);
  });
}
async function query<T>(store: string, action: (object: IDBObjectStore) => IDBRequest<T>): Promise<T> {
  const db = await database();
  return new Promise((resolve, reject) => {
    const tx = db.transaction(store, 'readonly'), request = action(tx.objectStore(store));
    tx.oncomplete = () => {db.close(); resolve(request.result);};
    tx.onerror = tx.onabort = () => {db.close(); reject(tx.error);};
  });
}
const keys = new Map<string, Promise<CryptoKey>>();
function encryptionKey(owner: string): Promise<CryptoKey> {
  let pending = keys.get(owner);
  if (!pending) {
    pending = (async () => {
      const generated = await crypto.subtle.generateKey({name: 'AES-GCM', length: 256}, false, ['encrypt', 'decrypt']);
      const db = await database();
      return new Promise<CryptoKey>((resolve, reject) => {
        const tx = db.transaction('keys', 'readwrite'), object = tx.objectStore('keys');
        const read = object.get('audio:' + owner); let chosen = generated;
        read.onsuccess = () => {if (read.result) chosen = read.result; else object.put(generated, 'audio:' + owner);};
        tx.oncomplete = () => {db.close(); resolve(chosen);};
        tx.onerror = tx.onabort = () => {db.close(); reject(tx.error);};
      });
    })().catch(error => {keys.delete(owner); throw error;});
    keys.set(owner, pending);
  }
  return pending;
}
function associated(s: Meta) {
  return new TextEncoder().encode(JSON.stringify([s.format,s.owner,s.id,s.segment,s.session,s.source,s.mode,
    s.startedAt,s.index,s.group,s.offset,s.frames,s.seconds,s.state,s.reason,s.bytes,s.gapEnd]));
}
function validate(meta: Meta, owner: string) {
  if (meta.format !== 'RGWEB2' || meta.owner !== owner || !Number.isInteger(meta.frames) ||
      meta.frames <= 0 || meta.frames > LIMIT || meta.seconds !== meta.frames / 16000 ||
      meta.group !== Math.floor(meta.index / 12) || !Number.isInteger(meta.index) || meta.index < 0)
    throw new Error('录音所有者或索引无效');
}
async function encode(meta: Meta, chunks: Uint8Array<ArrayBuffer>[]): Promise<Segment> {
  const compressed = await new Response(new Blob(chunks).stream().pipeThrough(new CompressionStream('gzip'))).arrayBuffer();
  const value = {...meta, bytes: compressed.byteLength + 16};
  const key = await encryptionKey(value.owner), iv = crypto.getRandomValues(new Uint8Array(12));
  const encrypted = await crypto.subtle.encrypt({name:'AES-GCM',iv,additionalData:associated(value)}, key, compressed);
  const metadataIv = crypto.getRandomValues(new Uint8Array(12));
  const metadataTag = await crypto.subtle.encrypt({name:'AES-GCM',iv:metadataIv,additionalData:associated(value)}, key, new Uint8Array(0));
  return {...value,iv:iv.buffer,encrypted:new Blob([encrypted]),metadataIv:metadataIv.buffer,metadataTag};
}
async function verifyMetadata(value: Segment, owner: string) {
  validate(value, owner);
  if (value.encrypted.size !== value.bytes) throw new Error('录音大小与索引不一致');
  await crypto.subtle.decrypt({name:'AES-GCM',iv:value.metadataIv,additionalData:associated(value)},
    await encryptionKey(owner),value.metadataTag);
}
export async function decodeSegment(value: Segment, owner = 'local'): Promise<Uint8Array<ArrayBuffer>> {
  await verifyMetadata(value, owner);
  const compressed = await crypto.subtle.decrypt({name:'AES-GCM',iv:value.iv,additionalData:associated(value)},
    await encryptionKey(owner),await value.encrypted.arrayBuffer());
  const reader = new Blob([compressed]).stream().pipeThrough(new DecompressionStream('gzip')).getReader();
  const chunks: Uint8Array<ArrayBuffer>[] = []; let size = 0;
  while (true) {
    const {done,value:chunk} = await reader.read(); if (done) break;
    size += chunk.byteLength;
    if (size > value.frames * 2 || size > LIMIT * 2) {await reader.cancel(); throw new Error('录音解压长度无效');}
    chunks.push(new Uint8Array(chunk));
  }
  if (size !== value.frames * 2) throw new Error('录音长度与索引不一致');
  const result = new Uint8Array(size); let offset = 0;
  for (const chunk of chunks) {result.set(chunk,offset);offset += chunk.byteLength;}
  return result;
}
export async function listSegments(owner = 'local'): Promise<Segment[]> {
  const db = await database();
  const recent = await new Promise<Segment[]>((resolve,reject) => {
    const rows: Segment[] = [], tx = db.transaction('segments','readonly');
    const range = IDBKeyRange.bound([owner,0],[owner,Number.MAX_SAFE_INTEGER]);
    const cursor = tx.objectStore('segments').index('ownerStarted').openCursor(range,'prev');
    cursor.onsuccess = () => {if(cursor.result && rows.length < 200){rows.push(cursor.result.value);if(rows.length < 200)cursor.result.continue();}};
    tx.oncomplete = () => {db.close();resolve(rows);};
    tx.onerror = tx.onabort = () => {db.close();reject(tx.error);};
  });
  for (const row of recent) await verifyMetadata(row,owner);
  return recent;
}
async function persistChunk(value: Segment) {
  const db = await database();
  return new Promise<void>((resolve,reject) => {
    const tx = db.transaction(['chunks','journals'],'readwrite');
    tx.objectStore('chunks').add(value);
    tx.objectStore('journals').put({id:value.segment,owner:value.owner,session:value.session});
    tx.oncomplete = () => {db.close();resolve();};
    tx.onerror = tx.onabort = () => {db.close();reject(tx.error);};
  });
}
async function commitSegment(value: Segment) {
  const db = await database();
  return new Promise<void>((resolve,reject) => {
    const tx = db.transaction(['segments','chunks','journals'],'readwrite');
    tx.objectStore('segments').add(value); tx.objectStore('journals').delete(value.id);
    const cursor = tx.objectStore('chunks').index('segment').openKeyCursor(IDBKeyRange.only(value.id));
    cursor.onsuccess = () => {if(cursor.result){tx.objectStore('chunks').delete(cursor.result.primaryKey);cursor.result.continue();}};
    tx.oncomplete = () => {db.close();resolve();};
    tx.onerror = tx.onabort = () => {db.close();reject(tx.error);};
  });
}
export async function recoverArchives(owner = 'local', retry = true) {
  const journals = await query<Journal[]>('journals',object=>object.index('owner').getAll(owner));
  let unavailable = false;
  for(const journal of journals) {
    await navigator.locks.request('roomguard-audio:'+journal.session,{ifAvailable:true},async lock=>{
      if(!lock) {unavailable = true;return;}
      const blocks = await query<Segment[]>('chunks',object=>object.index('segment').getAll(journal.id));
      blocks.sort((a,b)=>a.offset-b.offset);
      let frames = 0; const pcm: Uint8Array<ArrayBuffer>[] = [];
      for(const block of blocks) {
        if(block.owner!==owner || block.session!==journal.session || block.segment!==journal.id || block.offset!==frames)
          throw new Error('进行中录音索引不连续');
        pcm.push(await decodeSegment(block,owner)); frames += block.frames;
      }
      if(!frames) return;
      const first = blocks[0];
      const meta = {...first,id:journal.id,segment:journal.id,offset:0,frames,seconds:frames/16000,
        state:frames===LIMIT?'sealed':'partial',reason:'recovered_unclean',gapEnd:Date.now(),bytes:0};
      await commitSegment(await encode(meta,pcm));
    });
  }
  // 页面销毁后锁释放可能稍晚；只补查一次，始终不强占其他活跃标签页。
  if(unavailable && retry) {await new Promise(resolve=>setTimeout(resolve,300));await recoverArchives(owner,false);}
}
export function wav(pcm: Uint8Array<ArrayBuffer>): Blob {
  const header=new ArrayBuffer(44),view=new DataView(header);
  function label(offset:number,text:string){for(let i=0;i<text.length;i++)view.setUint8(offset+i,text.charCodeAt(i));}
  label(0,'RIFF');view.setUint32(4,pcm.byteLength+36,true);label(8,'WAVE');label(12,'fmt ');
  view.setUint32(16,16,true);view.setUint16(20,1,true);view.setUint16(22,1,true);view.setUint32(24,16000,true);
  view.setUint32(28,32000,true);view.setUint16(32,2,true);view.setUint16(34,16,true);label(36,'data');view.setUint32(40,pcm.byteLength,true);
  return new Blob([header,pcm],{type:'audio/wav'});
}
export class LocalArchive {
  private session=crypto.randomUUID(); private index=0; private meta?:Meta;
  private chunks:Uint8Array<ArrayBuffer>[]=[]; private frames=0;
  private journalChunks:Uint8Array<ArrayBuffer>[]=[]; private journalFrames=0; private durableOffset=0;
  private pending=Promise.resolve(); private jobs=0; private failure?:Error; private closed=false;
  private release!:()=>void; private ready:Promise<void>;
  constructor(readonly source:string,readonly mode:string,private onSaved:()=>void,readonly owner='local'){
    if(!navigator.locks) throw new Error('此浏览器不支持可恢复存档，请使用当前 Chrome/Edge');
    this.ready=new Promise<void>(resolve=>{
      void navigator.locks.request('roomguard-audio:'+this.session,async()=>{
        resolve();await new Promise<void>(release=>{this.release=release;});
      });
    });
  }
  private enqueue(action:()=>Promise<void>){
    if(this.jobs>=8) throw new Error('本机保存排队过长');
    this.jobs++;
    this.pending=this.pending.then(async()=>{await this.ready;if(this.failure)throw this.failure;await action();})
      .catch(error=>{this.failure=error instanceof Error?error:new Error('本机保存失败');}).finally(()=>{this.jobs--;});
  }
  add(pcm:Uint8Array<ArrayBuffer>,timestamp:number){
    if(this.closed)throw new Error('录音会话已结束');
    if(this.failure)throw this.failure;
    if(pcm.byteLength%2)throw new Error('PCM 未对齐');
    let offset=0;
    while(offset<pcm.byteLength){
      if(!this.meta){
        const id=crypto.randomUUID();
        this.meta={format:'RGWEB2',owner:this.owner,id,segment:id,session:this.session,source:this.source,mode:this.mode,
          startedAt:timestamp+offset/32,index:this.index,group:Math.floor(this.index/12),offset:0,frames:0,seconds:0,state:'writing',reason:'',bytes:0,gapEnd:0};
      }
      const take=Math.min(pcm.byteLength-offset,(LIMIT-this.frames)*2),chunk=pcm.slice(offset,offset+take);
      this.chunks.push(chunk);this.journalChunks.push(chunk);this.frames+=take/2;this.journalFrames+=take/2;offset+=take;
      if(this.journalFrames>=16000 || this.durableOffset===0)this.journal();
      if(this.frames===LIMIT)this.seal('five_minutes');
    }
  }
  private journal(){
    if(!this.meta || !this.journalFrames)return;
    const chunks=this.journalChunks,offset=this.durableOffset,frames=this.journalFrames;
    const meta={...this.meta,id:this.meta.id+':'+offset,offset,frames,seconds:frames/16000,state:'chunk',reason:'inflight'};
    this.journalChunks=[];this.journalFrames=0;this.durableOffset+=frames;
    this.enqueue(async()=>{await persistChunk(await encode(meta,chunks));});
  }
  private seal(reason:string){
    if(!this.meta || !this.frames)return;
    this.journal();
    const chunks=this.chunks,meta={...this.meta,frames:this.frames,seconds:this.frames/16000,
      state:this.frames===LIMIT?'sealed':'partial',reason};
    this.meta=undefined;this.frames=0;this.chunks=[];this.durableOffset=0;this.index++;
    this.enqueue(async()=>{await commitSegment(await encode(meta,chunks));this.onSaved();});
  }
  async flush(){await this.pending;if(this.failure)throw this.failure;}
  async stop(reason:string){
    if(this.closed){await this.flush();return;}
    this.closed=true;
    try{this.seal(reason);await this.flush();}
    finally{await this.ready;this.release();}
  }
}
