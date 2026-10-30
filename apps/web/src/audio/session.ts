import { LocalArchive } from './archive';
export type AudioState = {mode: 'stopped' | 'stopping' | 'local' | 'remote'; status: string;
  seconds: number; saving: boolean; error: string; source: string};
export class AudioSession {
  private context?: AudioContext; private microphone?: MediaStream; private socket?: WebSocket;
  private archive?: LocalArchive; private revision = 0; private lastFrame = 0; private epoch = 0;
  private frames = 0; private sequence = -1; private timer?: number; private startingAt = 0;
  private busyStop: Promise<void> = Promise.resolve();
  state: AudioState = {mode:'stopped',status:'已停止',seconds:0,saving:false,error:'',source:''};
  constructor(private update:(state:AudioState)=>void, private saved:()=>void, private owner='local') {}
  private emit(changes:Partial<AudioState>){this.state={...this.state,...changes};this.update(this.state);}
  private async prepare(kind:'local'|'remote',source:string){
    // 在第一次等待前捕获同一代次，后续停止不能被迟到启动覆盖。
    const stopped=this.stop(),revision=this.revision;
    await stopped;
    if(revision!==this.revision)return null;
    this.frames=0;this.sequence=-1;this.lastFrame=0;this.epoch=0;this.startingAt=Date.now();
    this.emit({mode:kind,status:'正在准备音频',seconds:0,source,error:'',saving:kind==='local'});
    let context: AudioContext;
    try{
      context=new AudioContext({latencyHint:'interactive'});this.context=context;
      await context.resume();
      if(revision!==this.revision)return null;
      await context.audioWorklet.addModule('/audio-worklet.js');
      if(revision!==this.revision)return null;
    }catch(error){await this.fail((error as Error).message,revision);return null;}
    this.timer=window.setInterval(()=>{
      if(revision!==this.revision)return;
      if(this.lastFrame && Date.now()-this.lastFrame>3000)void this.fail('音频已中断，实际部分正在封存',revision);
      else if(!this.lastFrame && Date.now()-this.startingAt>15000)void this.fail('未收到实际音频，请检查权限或音源',revision);
      else this.emit({seconds:this.frames/16000});
    },500);
    return {context,revision};
  }
  async local(deviceId?:string){
    const prepared=await this.prepare('local','本机麦克风');if(!prepared)return;
    const {context,revision}=prepared;
    try{
      const stream=await navigator.mediaDevices.getUserMedia({audio:{
        ...(deviceId?{deviceId:{exact:deviceId}}:{}),channelCount:1,
        echoCancellation:false,noiseSuppression:false,autoGainControl:false},video:false});
      if(revision!==this.revision){stream.getTracks().forEach(track=>track.stop());return;}
      this.microphone=stream;this.archive=new LocalArchive('本机麦克风','local',this.saved,this.owner);
      void navigator.storage.persist();
      const capture=new AudioWorkletNode(context,'roomguard-capture'),silent=context.createGain();silent.gain.value=0;
      context.createMediaStreamSource(stream).connect(capture).connect(silent).connect(context.destination);
      stream.getAudioTracks()[0].onended=()=>{if(revision===this.revision)void this.fail('本机麦克风已停止',revision);};
      capture.port.onmessage=event=>{
        if(revision!==this.revision)return;
        try{
          if(!this.epoch)this.epoch=Date.now()-20;
          this.consume(new Uint8Array(event.data),this.epoch+this.frames/16);
        }catch(error){void this.fail((error as Error).message,revision);}
      };
    }catch(error){await this.fail('无法启动本机录音：'+(error as Error).message,revision);}
  }
  async listen(id:string,label:string,csrf:string,save:boolean){
    const prepared=await this.prepare('remote',label);if(!prepared)return;
    const {context,revision}=prepared;
    try{
      if(save){this.archive=new LocalArchive(label+' / '+id,'remote',this.saved,this.owner);void navigator.storage.persist();}
      this.emit({saving:save});
      const player=new AudioWorkletNode(context,'roomguard-playback',{numberOfInputs:0,numberOfOutputs:1,outputChannelCount:[1]});
      player.connect(context.destination);
      player.onprocessorerror=()=>{void this.fail('播放处理器失败',revision);};
      player.port.onmessage=event=>{
        if(revision!==this.revision)return;
        if(event.data.type==='overrun')void this.fail('播放排队过长，已结束本次连接',revision);
        else if(event.data.type==='played')this.emit({status:'正在收听'});
      };
      const protocol=location.protocol==='https:'?'wss:':'ws:';
      const socket=new WebSocket(protocol+'//'+location.host+'/v1/audio/listen/'+encodeURIComponent(id));
      this.socket=socket;socket.binaryType='arraybuffer';let accepted=false;
      socket.onopen=()=>{if(revision===this.revision)socket.send(JSON.stringify({type:'listen',csrf_token:csrf}));};
      socket.onmessage=event=>{
        if(revision!==this.revision)return;
        try{
          if(typeof event.data==='string'){
            const message=JSON.parse(event.data);
            if(message.type==='ended')void this.fail('远端音频结束：'+message.reason,revision);
            if(message.type==='ready'){
              if(message.device_id!==id || message.format!=='pcm_s16le_16000_mono')throw new Error('音源或格式不匹配');
              accepted=true;
            }
            return;
          }
          if(!accepted)throw new Error('尚未确认所选音源');
          const buffer=event.data as ArrayBuffer,view=new DataView(buffer);
          if(buffer.byteLength!==656 || view.getUint32(0)!==0x52473031)throw new Error('音频帧格式无效');
          const seq=view.getUint32(4);
          if(this.sequence>=0 && seq!==this.sequence+1)throw new Error('音频存在缺口，本段已结束');
          this.sequence=seq;
          const pcm=new Uint8Array(buffer.slice(16));this.consume(pcm,Number(view.getBigUint64(8)));
          const output=pcm.slice().buffer;player.port.postMessage(output,[output]);
        }catch(error){void this.fail((error as Error).message,revision);}
      };
      socket.onclose=()=>{void this.fail('音频连接已断开，实际部分正在封存',revision);};
      socket.onerror=()=>{void this.fail('音频连接失败，请检查私网或授权',revision);};
    }catch(error){await this.fail((error as Error).message,revision);}
  }
  private consume(pcm:Uint8Array<ArrayBuffer>,timestamp:number){
    this.archive?.add(pcm,timestamp);this.frames+=pcm.byteLength/2;this.lastFrame=Date.now();
    if(this.state.mode==='local' && this.state.status!=='正在录音')this.emit({status:'正在录音'});
  }
  async fail(message:string,expected=this.revision){
    if(expected!==this.revision)return;
    const stopped=this.stop('interrupted'),revision=this.revision;
    await stopped;
    if(revision===this.revision)this.emit({error:message,status:'已中断'});
  }
  async stop(reason='user_stop'){
    const revision=++this.revision;
    if(this.timer)window.clearInterval(this.timer);this.timer=undefined;
    const socket=this.socket;this.socket=undefined;
    if(socket){socket.onclose=null;socket.onerror=null;socket.close();}
    this.microphone?.getTracks().forEach(track=>{track.onended=null;track.stop();});this.microphone=undefined;
    const context=this.context,archive=this.archive;this.context=undefined;this.archive=undefined;
    this.emit({mode:'stopping',status:'已停止采集，正在封存',saving:false});
    const finish=async()=>{
      let error='';
      try{if(context && context.state!=='closed')await context.close();await archive?.stop(reason);}
      catch(issue){error='本机保存失败：'+(issue as Error).message;}
      if(revision===this.revision)this.emit({mode:'stopped',status:'已停止并封存',saving:false,...(error?{error}: {})});
    };
    this.busyStop=this.busyStop.then(finish);await this.busyStop;
  }
}
