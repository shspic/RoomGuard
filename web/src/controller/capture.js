// 独立音频线程，按实际收到的输入上送，输出保持静音以防反馈。
class Input extends AudioWorkletProcessor {
  constructor(){
    super()
    this.stopped=false
    this.block=new Int16Array(1600)
    this.used=0
    this.port.onmessage=()=>{
      this.stopped=true
      if(this.used)this.port.postMessage(this.block.slice(0,this.used))
      this.port.postMessage('sealed')
    }
  }
  process(inputs){
    if(this.stopped)return false
    const input=inputs[0][0]
    if(input)for(const v of input){
      this.block[this.used++]=Math.round(Math.min(1,Math.max(-1,v))*32767)
      if(this.used===this.block.length){
        this.port.postMessage(this.block)
        this.used=0
      }
    }
    return true
  }
}
registerProcessor('roomguard-input',Input)
