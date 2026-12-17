import {Failure, request, type Device} from './api'
import {Peer} from './peer'

export const rate=16000
type Grant={ticket:string,stream:string,transport?:'rtc'|'wss'}
export type Frame={samples:Int16Array,at:number,seq:number,offset:number}
export type AudioSink={write:(frame:Frame)=>void, seal:(reason:string)=>void}

function decode(data:ArrayBuffer):Frame{
  if(data.byteLength<=24||data.byteLength>3224||data.byteLength%2) throw Error()
  const view=new DataView(data)
  if(view.getUint32(0)!==0x52473031)throw Error()
  return {samples:new Int16Array(data,24),seq:view.getUint32(4),at:Number(view.getBigUint64(8)),offset:Number(view.getBigUint64(16))}
}

// 每次结束或换源都废弃之前的请求、定时器及播放器回调。
export class LivePlayer {
  source?:Device
  title='未收听'
  link='未连接'
  received=0
  processed=0
  interrupted=0
  silence=false
  peak=0
  gaps=0
  frames=0
  private generation=0
  private context?:AudioContext
  private socket?:WebSocket
  private timer?:number
  private next=0
  private last?:Frame
  private scheduled=new Set<AudioBufferSourceNode>()
  private retry=0
  private stream=''
  private peer?:Peer
  private lastReport=0
  private state=''
  constructor(private owner:string,private update:()=>void,private sink:AudioSink){}

  private report(state:'waiting'|'playing'|'interrupted'|'ended'){
    const now=Date.now()
    if(!this.source||!this.stream||(this.state===state&&now-this.lastReport<10000))return
    this.lastReport=now
    this.state=state
    void request('devices/'+this.source.device_id+'/playback',{
      state,stream:this.stream,at:new Date(now).toISOString(),silence:this.silence,
      received_at:this.received?new Date(this.received).toISOString():null,
      processed_at:this.processed?new Date(this.processed).toISOString():null,
    },this.owner).catch(()=>{/* 无法提交时保留本端时间，播放不依赖报告接口。 */})
  }

  private release(reason:string){
    this.generation++
    this.peer?.close()
    this.peer=undefined
    window.clearTimeout(this.timer)
    this.socket?.close()
    this.socket=undefined
    this.last=undefined
    this.clearPlayback()
    this.sink.seal(reason)
  }
  private clearPlayback(){
    for(const node of this.scheduled){
      node.onended=null
      node.disconnect()
      node.stop()
    }
    this.scheduled.clear()
    this.next=0
  }
  stop(reason='已结束收听'){
    const previous=this.source
    this.report(['已结束收听','已切换音源'].includes(reason)?'ended':'interrupted')
    this.source=undefined
    this.release(reason)
    if(this.context)void this.context.close().catch(()=>{})
    this.context=undefined
    this.link='未连接'
    this.peak=0
    this.silence=false
    this.title=reason
    if(previous&&reason!=='已结束收听'&&reason!=='已切换音源')this.interrupted=Date.now()
    this.update()
  }
  reset(){
    this.stop(this.source?'已切换音源':'未收听')
    this.received=this.processed=this.interrupted=this.frames=this.gaps=0
    this.update()
  }
  start(device:Device){
    if(this.source)return
    this.source=device
    this.retry=this.received=this.processed=this.interrupted=this.frames=this.gaps=0
    this.stream=''
    this.state=''
    this.title='正在连接'
    this.link='核对授权'
    this.update()
    try{
      const ctx=this.context=new AudioContext()
      const pass=++this.generation
      void ctx.resume().then(()=>{
        if(pass===this.generation)void this.open(device,pass)
      }).catch(()=>{if(pass===this.generation)this.stop('播放器受阻，请检查浏览器声音设置')})
      this.timer=window.setTimeout(()=>{
        if(pass===this.generation&&!this.socket)this.stop('连接超时，请核对网络和播放权限')
      },15000)
    }catch{this.stop('无法打开播放器，请检查输出设备')}
  }
  private recover(device:Device){
    this.report('interrupted')
    this.release('网络中断')
    this.interrupted=Date.now()
    this.peak=0
    this.gaps++
    const delay=Math.min(30,2**this.retry++)
    const pass=this.generation
    this.title='音频中断 · 播放中断'
    this.link=delay+' 秒后重连'
    this.update()
    this.timer=window.setTimeout(()=>void this.open(device,pass),delay*1000)
  }
  private async open(device:Device,pass:number){
    try{
      const grant=await request<Grant>('devices/'+device.device_id+'/listeners',{},this.owner)
      if(pass!==this.generation)return
      if(this.stream&&grant.stream!==this.stream){this.stop('音源会话已变化，请重新连接');return}
      this.stream=grant.stream
      const rtc=grant.transport==='rtc'
      const ws=this.socket=new WebSocket('wss://'+location.host+'/ws/v1/'+(rtc?'rtc':'media'))
      ws.binaryType='arraybuffer'
      const valid=()=>this.generation===pass&&this.socket===ws
      let ready=false
      const timeout=()=>{
        window.clearTimeout(this.timer)
        this.timer=window.setTimeout(()=>{
          if(valid())this.recover(device)
        },ready&&(!rtc||this.frames)?3000:10000)
      }
      timeout()
      ws.onopen=()=>{if(valid())ws.send(grant.ticket)}
      ws.onclose=e=>{
        if(!valid())return
        if([1006,1012,1013].includes(e.code)){this.recover(device);return}
        this.stop(({4401:'授权已失效，请重新核对登录和配对',4429:'该设备已有四个主控收听',
          4409:'音源或本端收听会话已结束',4404:'手机传输已结束'} as Record<number,string>)[e.code]??'连接断开，请检查设备与网络')
      }
      ws.onmessage=e=>{
        if(!valid())return
        try{
          if(!ready){
            const info=JSON.parse(e.data)
            if(info.type!=='ready'||info.stream!==grant.stream||info.rate!==rate||info.format!=='s16le')throw Error()
            ready=true
            this.title=this.retry?'音频中断 · 已重连，等待音频':'等待音频'
            this.link=rtc?'WebRTC 协商中':'已连接 · WSS'
            if(rtc)this.peer=new Peer(ws,data=>{
              if(!valid())return
              this.link='已连接 · WebRTC'
              this.play(decode(data),valid)
              timeout()
            },()=>{if(valid())this.recover(device)})
            if(!this.retry)this.report('waiting')
            this.update()
          }else if(rtc){
            void this.peer!.signal(e.data).catch(()=>{if(valid())this.stop('WebRTC 协商失败，请检查私网')})
            return
          }else this.play(decode(e.data),valid)
          timeout()
        }catch{this.stop('音频或协议异常，已停止播放')}
      }
    }catch(e){
      if(pass!==this.generation)return
      if(this.stream&&e instanceof Failure&&['network','storage_unavailable','no_stream'].includes(e.code)){this.recover(device);return}
      this.stop(e instanceof Failure?e.message:'无法建立私网连接')
    }
  }

  private play(frame:Frame,valid:()=>boolean){
    const ctx=this.context!
    // 用相同采集时钟映射连续帧，缺失样本占有时间位置，不补写声音。
    const previous=this.last
    const gap=previous&&(frame.seq!==previous.seq+1||frame.offset!==previous.offset+previous.samples.length||
        Date.now()-this.received>650)
    if(previous){
      const fromSamples=previous.at+(frame.offset-previous.offset)*1000/rate
      if(!gap||Math.abs(frame.at-fromSamples)<650)frame.at=fromSamples
    }
    if(gap){
      this.gaps++
      this.interrupted=Date.now()
      this.report('interrupted')
      this.sink.seal('帧序或接收时间中断')
    }
    this.last=frame
    this.received=Date.now()
    this.frames++
    this.retry=0
    this.sink.write(frame)
    if(ctx.state!=='running'||this.next-ctx.currentTime>0.8){
      this.clearPlayback()
      this.peak=0
      this.title='播放中断，请检查输出设备'
      this.report('interrupted')
      this.interrupted=Date.now()
      this.update()
      return
    }
    const source=ctx.createBufferSource()
    const buffer=ctx.createBuffer(1,frame.samples.length,rate)
    const samples=buffer.getChannelData(0)
    let level=0
    for(let i=0;i<samples.length;i++){
      samples[i]=frame.samples[i]/32768
      level=Math.max(level,Math.abs(samples[i]))
    }
    source.buffer=buffer
    source.connect(ctx.destination)
    this.scheduled.add(source)
    const start=this.next>ctx.currentTime?this.next:ctx.currentTime+.06
    this.next=start+buffer.duration
    source.onended=()=>{
      this.scheduled.delete(source)
      source.disconnect()
      if(!valid()||ctx.state!=='running'||ctx.currentTime<start)return
      this.processed=Date.now()
      this.silence=level===0
      this.peak=level
      this.title='实时收听中'
      this.report('playing')
      this.update()
    }
    source.start(start)
    if(!this.processed&&!this.interrupted){this.title='已收帧 · 等待播放';this.update()}
  }
}
