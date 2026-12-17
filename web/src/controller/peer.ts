// 仅接收已授权手机的二进制音频。无 STUN、TURN、浏览器麦克风或自动降级。
export class Peer {
  private pc=new RTCPeerConnection({iceServers:[]})
  private expiry?:number
  private closed=false
  private leaseAt=performance.now()
  private seen=0
  constructor(private ws:WebSocket,private consume:(data:ArrayBuffer)=>void,private fail:()=>void){
    this.pc.ondatachannel=e=>{
      const channel=e.channel
      if(channel.label!=='roomguard'){this.fail();return}
      channel.binaryType='arraybuffer'
      channel.onmessage=msg=>{
        if(this.closed||performance.now()-this.leaseAt>3500)return
        try{
          const data=msg.data
          if(!(data instanceof ArrayBuffer)||data.byteLength<26||data.byteLength>3224)throw Error()
          const b=new DataView(data)
          const seq=b.getUint32(4)
          if(seq<=this.seen||Math.abs(Number(b.getBigUint64(8))-Date.now())>10000)throw Error()
          this.consume(data)
          this.seen=seq
          channel.send(String(seq))
        }catch{this.fail()}
      }
      channel.onclose=()=>{if(!this.closed)this.fail()}
    }
    this.lease()
  }
  private lease(){
    window.clearTimeout(this.expiry)
    this.leaseAt=performance.now()
    this.expiry=window.setTimeout(()=>this.fail(),3500)
  }
  async signal(raw:string){
    if(this.closed)return
    const msg=JSON.parse(raw)
    if(msg.type==='lease'){this.lease();return}
    if(msg.type!=='offer'||this.pc.remoteDescription)throw Error()
    await this.pc.setRemoteDescription({type:'offer',sdp:msg.sdp})
    await this.pc.setLocalDescription(await this.pc.createAnswer())
    if(this.pc.iceGatheringState!=='complete')await new Promise<void>(resolve=>{
      const end=window.setTimeout(resolve,1800)
      this.pc.onicegatheringstatechange=()=>{
        if(this.pc.iceGatheringState==='complete'){clearTimeout(end);resolve()}
      }
    })
    if(!this.closed)this.ws.send(JSON.stringify({type:'answer',peer:msg.peer,sdp:this.pc.localDescription?.sdp}))
  }
  close(){
    this.closed=true
    window.clearTimeout(this.expiry)
    this.pc.close()
  }
}
