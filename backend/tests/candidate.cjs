// 测试用对等端通过进程管道交接信令，浏览器主控使用实际服务入口。
const {chromium}=require('playwright-core')
const assert=require('node:assert/strict')
const fs=require('node:fs')
const path=require('node:path')
const input=require('node:readline').createInterface({input:process.stdin})[Symbol.asyncIterator]()
const read=async()=>JSON.parse((await input.next()).value)
const send=(action,data={})=>console.log(JSON.stringify({action,...data}))
const log=summary=>send('log',{summary})
let step='启动'
async function main(){
  const cfg=await read()
  const browser=await chromium.launch({channel:'chrome',headless:true,args:['--ignore-certificate-errors-spki-list='+cfg.pin]})
  try{
    const context=await browser.newContext({locale:'zh-CN',viewport:{width:1366,height:850},acceptDownloads:true})
    await context.route('**/*',route=>new URL(route.request().url()).origin===cfg.origin?route.continue():route.abort())
    const page=await context.newPage()
    const errors=[]
    page.on('pageerror',e=>errors.push(e.name))
    page.setDefaultTimeout(12000)
    await page.addInitScript(()=>{
      const Native=window.AudioContext
      window.AudioContext=class extends Native {constructor(options){super({...options,sinkId:{type:'none'}})}}
      window.inputCalls=0
      navigator.mediaDevices.getUserMedia=()=>{window.inputCalls++;throw Error()}
    })
    const click=async name=>{step=name;await page.getByRole('button',{name,exact:true}).click()}
    const show=async name=>{step='显示 '+name;await page.getByText(name,{exact:false}).first().waitFor()}
    const screenshot=async name=>{
      step='截图 '+name
      assert(await page.evaluate(()=>document.documentElement.scrollWidth<=innerWidth+1))
      await page.screenshot({path:path.join(cfg.out,name+'.png'),fullPage:true})
    }
    await page.goto(cfg.origin)
    await page.getByLabel('邮箱地址',{exact:true}).fill(cfg.address)
    await page.getByLabel('密码',{exact:true}).fill(cfg.password)
    await click('登录')
    await show('已配对 · 1')
    await page.getByRole('checkbox',{name:'在线保存录音到本地'}).check()
    await click('连接并收听')
    await show('WebRTC 协商中')
    step='生成 DataChannel 测试端'
    const sdp=await page.evaluate(async()=>{
      window.pc=new RTCPeerConnection({iceServers:[]})
      window.dc=pc.createDataChannel('roomguard',{ordered:false,maxRetransmits:0})
      window.acks=0
      dc.onmessage=()=>window.acks++
      await pc.setLocalDescription(await pc.createOffer())
      if(pc.iceGatheringState!=='complete')await new Promise(resolve=>{
        pc.onicegatheringstatechange=()=>{if(pc.iceGatheringState==='complete')resolve()}
        setTimeout(resolve,2300)
      })
      return pc.localDescription.sdp
    })
    send('offer',{sdp})
    const answer=await read()
    step='协商同机加密通道'
    await page.evaluate(sdp=>pc.setRemoteDescription({type:'answer',sdp}),answer.sdp)
    await page.waitForFunction(()=>dc.readyState==='open')
    await page.evaluate(()=>{
      let seq=0
      window.clock=setInterval(()=>{
        if(dc.readyState!=='open')return
        const bytes=new ArrayBuffer(3224),view=new DataView(bytes)
        view.setUint32(0,0x52473031)
        view.setUint32(4,++seq)
        view.setBigUint64(8,BigInt(Date.now()))
        view.setBigUint64(16,BigInt(1600*(seq-1)))
        new Int16Array(bytes,24).fill(500)
        dc.send(bytes)
      },100)
    })
    await show('实时收听中')
    await page.waitForFunction(()=>acks>=8)
    const dtls=await page.evaluate(async()=>[...(await pc.getStats()).values()].find(v=>v.type==='transport')?.dtlsState)
    assert.equal(dtls,'connected')
    log('Chrome '+browser.version()+' 同机真实 WebRTC DataChannel，DTLS connected，WSS 信令、播放处理、至少 8 帧确认，静默输出')
    await screenshot('rtc')
    await page.evaluate(()=>clearInterval(window.clock))
    await show('音频中断')
    await click('诊断')
    await click('核对证据')
    await show('本端播放器 · 中断')
    await show('手机报告 · 采集中 · 写入中')
    await show('1 段可回听')
    await show('该时段内容无法确认')
    send('rejoin');await read()
    await screenshot('diagnosis')
    await page.setViewportSize({width:390,height:844})
    await screenshot('narrow')
    await page.setViewportSize({width:1366,height:850})
    log('断流后诊断分列播放中断与手机写入，已封存片段和无证据区间分开，1366 与 390 宽无横溢')
    await click('结束收听')
    await click('控制与回执')
    await click('查询状态')
    await show('已发送 · 等待设备回执')
    await click('调取手机录音')
    page.once('dialog',dialog=>dialog.accept())
    await click('向手机申请所选时段')
    await show('核对并取回')
    send('review');await read()
    await click('核对并取回')
    await show('2 段可回听')
    const download=page.waitForEvent('download')
    await click('导出全部留存 WAV')
    const file=fs.readFileSync(await (await download).path())
    assert.equal(file.length,6444)
    assert.equal(file.readUInt32LE(40),6400)
    await screenshot('review')
    await click('结束取件')
    await show('已结束取件')
    log('命令已发送、手机取件两段共 3200 样本，导出 WAV 实读 6444 字节，200 毫秒缺口未补造')
    send('event');await read()
    await show('疑似撞击')
    await click('异常事件')
    await click('待复核 · 标记误报')
    await show('已标误报')
    await screenshot('events')
    await click('模型与分析')
    await click('模型与 API Key')
    step='核对七家供应商及选中项'
    const picker=page.locator('.analysis select')
    await picker.waitFor()
    assert.deepEqual(await picker.locator('option').allTextContents(),['DeepSeek','OpenAI','Claude','Gemini','GLM','Kimi','MiniMax'])
    await picker.selectOption('deepseek')
    assert.equal(await picker.inputValue(),'deepseek')
    await screenshot('models')
    assert.equal(await page.evaluate(()=>window.inputCalls),0)
    assert.deepEqual(errors,[])
    send('revoke');await read()
    await show('登录已失效')
    log('WSS 站内声音事件、误报、模型设置、退出全部会话后主控回到登录，零麦克风请求、零脚本异常')
  }finally{await browser.close()}
}
main().then(()=>send('done')).catch(e=>send('failed',{summary:step+' · '+e.name+' · '+(e.stack?.split('\n').find(l=>l.includes('candidate.cjs:'))?.split('candidate.cjs:')[1]||'')})).finally(()=>process.stdin.destroy())
