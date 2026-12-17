// 凭据只经过匿名管道，不进入命令行、截图、控制台及断言文本。
const {chromium}=require('playwright-core')
const {createInterface}=require('node:readline')
const assert=require('node:assert/strict')
const fs=require('node:fs')
const path=require('node:path')
const input=createInterface({input:process.stdin})[Symbol.asyncIterator]()
const receive=async()=>JSON.parse((await input.next()).value)
const check=s=>console.log('check '+s)
const ask=async s=>{console.log(s);assert((await receive()).ok)}
let step='创建隔离浏览器'
async function archive(page){
  step='在独立上下文执行归档实现'
  const web=path.resolve(__dirname,'../../web')
  const lib=await require(path.join(web,'node_modules/esbuild')).build({
    entryPoints:[path.join(web,'src/controller/archive.ts')],bundle:true,format:'iife',globalName:'RGCheck',write:false})
  const script=lib.outputFiles[0].text+'\nglobalThis.RGCheck=RGCheck;void 0'
  await page.evaluate(script)
  const evidence=await page.evaluate(async()=>{
    const {Writer,Library,full,cleanupCandidates}=RGCheck
    const lib=new Library(crypto.randomUUID())
    const errors=[]
    const writer=new Writer(lib,{kind:'self',source:'synthetic',name:'边界测试'},e=>{if(e)errors.push(e)})
    const start=Date.now()-3614000
    const samples=new Int16Array(2371)
    for(let i=0;i<samples.length;i++)samples[i]=Math.round(12500*Math.sin(2*Math.PI*i/40))
    let sent=0
    while(sent<12*full+208123){
      const n=Math.min(samples.length,12*full+208123-sent)
      writer.write({samples:samples.subarray(0,n),at:start+sent/16})
      sent+=n
      if(sent%16000<n)await writer.queue
      if(errors.length)throw Error('写入失败 '+errors[0])
    }
    await writer.seal('手动停止')
    const clips=await lib.list()
    const marks=[]
    for(const c of clips){
      const restored=await lib.read(c)
      marks.push([c.group,c.part,c.start-start,restored.length,c.state])
      if(!restored.some(v=>v>10000))throw Error('decode')
    }
    const other=new Library(crypto.randomUUID())
    const keep=cleanupCandidates(clips,{days:0,limit:0},Date.now()).size
    const age=cleanupCandidates(clips,{days:1,limit:0},start+86400000+300000)
    const limit=cleanupCandidates(clips,{days:0,limit:1},Date.now())
    const retention=[keep,age.size,age.has(clips[0].id),limit.size,limit.has(clips[12].id)]
    let denied=false
    try{await other.read(clips[0])}catch{denied=true}
    const db=await lib.connect()
    const secret=await lib.secret(db)
    const last=clips[clips.length-1]
    const key=[last.owner,last.id,0]
    const tx=db.transaction('blocks','readwrite')
    const store=tx.objectStore('blocks')
    const request=store.get(key)
    request.onsuccess=()=>{
      const v=request.result
      new Uint8Array(v.cipher)[9]^=1
      store.put(v,key)
    }
    await new Promise((ok,no)=>{tx.oncomplete=ok;tx.onabort=no})
    let damaged=false
    try{await lib.read(last)}catch{damaged=true}
    return {marks,errors,denied,damaged,extractable:secret.extractable,others:(await other.list()).length,retention}
  })
  assert.deepEqual(evidence.errors,[])
  assert.equal(evidence.marks.length,13)
  for(let i=0;i<12;i++)assert.deepEqual(evidence.marks[i],[1,i+1,i*300000,4800000,'完整段'])
  assert.deepEqual(evidence.marks[12],[2,1,3600000,208123,'尾段 · 手动停止'])
  assert(evidence.denied&&evidence.damaged&&!evidence.extractable&&!evidence.others)
  assert.deepEqual(evidence.retention,[0,1,true,12,false])
  check('IndexedDB 分组、解密、不可导出密钥、跨账号和篡改拒绝 '+JSON.stringify(evidence))

  step='跨页检查写入保护与配额失败恢复'
  const owner=await page.evaluate(async()=>{
    const {Writer,Library}=RGCheck
    const lib=new Library(crypto.randomUUID())
    const origin={kind:'self',source:'synthetic',name:'配额测试'}
    const start=Date.now()-3000
    const pressure=[]
    const signal=e=>{if(e)pressure.push(e)}
    const saved=new Writer(lib,origin,signal)
    saved.write({samples:new Int16Array(80),at:start-500})
    await saved.seal('手动停止')
    const fullDisk=new Writer({owner:lib.owner,async append(c,samples){
      if(c.blocks>1)throw new DOMException('','QuotaExceededError')
      await lib.append(c,samples)
    }},origin,signal)
    fullDisk.write({samples:new Int16Array(16000).fill(12500),at:start})
    await fullDisk.queue
    window.quota={fullDisk,start,pressure}
    return lib.owner
  })
  const peer=await page.context().newPage()
  await peer.goto(page.url())
  await peer.evaluate(script)
  const active=await peer.evaluate(async owner=>{
    const lib=new RGCheck.Library(owner)
    const rows=await lib.list()
    const c=rows[1]
    const suggested=RGCheck.cleanupCandidates(rows,{days:1,limit:0},Date.now()+172800000).has(c.id)
    let blocked=false
    try{await lib.remove({...c,state:'中断段'})}catch{blocked=true}
    return [c.state,suggested,blocked,(await lib.read(c)).length]
  },owner)
  assert.deepEqual(active,['写入中',false,true,16000])
  const failure=await page.evaluate(async()=>{
    const {fullDisk,start,pressure}=window.quota
    fullDisk.write({samples:new Int16Array(16000),at:start+1000})
    await fullDisk.queue
    return {pressure,reliable:fullDisk.reliable-start}
  })
  assert(failure.pressure.length===1&&failure.pressure[0].includes('空间不足')&&failure.reliable===1000)
  await peer.reload()
  await peer.evaluate(script)
  const restored=await peer.evaluate(async owner=>{
    const lib=new RGCheck.Library(owner)
    const rows=await lib.list()
    const c=rows[1]
    const suggested=RGCheck.cleanupCandidates(rows,{days:1,limit:0},Date.now()+172800000).has(c.id)
    const data=await lib.read(c)
    let denied=false,changed=false
    try{await new RGCheck.Library(crypto.randomUUID()).remove(c)}catch{denied=true}
    try{await lib.read({...c,source:'changed'})}catch{changed=true}
    await lib.remove(c)
    const remaining=await lib.list()
    let gone=false
    try{await lib.read(c)}catch{gone=true}
    return [c.state,c.count/16,suggested,data.length,data.every(v=>v>10000),denied,changed,gone,
      remaining.length,remaining[0].id===rows[0].id,(await lib.read(remaining[0])).length]
  },owner)
  assert.deepEqual(restored,['中断段',1000,true,16000,true,true,true,true,1,true,80])
  check('跨页写入防删、模拟配额不足、重开解密、归属及认证数据核验、单段删除 '+JSON.stringify({active,failure,restored}))
  const backlog=await peer.evaluate(async()=>{
    const lib=new RGCheck.Library(crypto.randomUUID())
    const errors=[]
    const writer=new RGCheck.Writer(lib,{kind:'remote',source:'synthetic',name:'积压测试'},e=>{if(e)errors.push(e)})
    writer.write({samples:new Int16Array(17*16000),at:Date.now()-17000})
    await writer.queue
    const [clip]=await lib.list()
    return [errors.length,errors[0]?.includes('积压'),clip.state,(await lib.read(clip)).length]
  })
  assert.deepEqual(backlog,[1,true,'中断段',16*16000])
  check('在线保存队列满后排空并释放写入锁 '+JSON.stringify(backlog))
  await peer.close()
}

async function main(){
  const cfg=await receive()
  const browser=await chromium.launch({channel:'chrome',headless:true,args:[
    '--ignore-certificate-errors-spki-list='+cfg.pin,'--use-fake-device-for-media-stream',
    '--use-fake-ui-for-media-stream','--use-file-for-fake-audio-capture='+cfg.tone]})
  try{
    const context=await browser.newContext({locale:'zh-CN',viewport:{width:1366,height:850},acceptDownloads:true})
    const page=await context.newPage()
    const errors=[]
    page.on('pageerror',e=>errors.push(e.name))
    page.on('response',res=>{
      if(new URL(res.url()).pathname.endsWith('/listeners'))check('收听申请 HTTP '+res.status())
    })
    page.on('websocket',ws=>{
      let first=true
      ws.on('framereceived',event=>{
        if(typeof event.payload==='string')check('WSS 控制帧 '+JSON.parse(event.payload).type)
        else if(first){check('WSS 首个音频帧字节数 '+event.payload.length);first=false}
      })
      ws.on('socketerror',()=>check('WSS 浏览器报告连接错误'))
    })
    page.on('console',msg=>{if(msg.type()==='error'&&msg.text().includes('Content Security Policy'))errors.push('CSP')})
    await context.route('**/*',route=>{
      const url=new URL(route.request().url())
      if(url.origin===cfg.origin||url.protocol==='blob:')return route.continue()
      errors.push('非同源')
      return route.abort()
    })
    await page.addInitScript(()=>{
      window.calls=0
      window.tracks=[]
      const open=navigator.mediaDevices.getUserMedia.bind(navigator.mediaDevices)
      navigator.mediaDevices.getUserMedia=async input=>{
        window.calls++
        const stream=await open(input)
        window.tracks.push(...stream.getTracks())
        return stream
      }
    })
    page.setDefaultTimeout(8000)
    const button=name=>page.getByRole('button',{name,exact:true})
    const click=async name=>{step='点击 '+name;await button(name).click()}
    const see=async text=>{
      step='显示 '+text
      try{await page.getByText(text,{exact:false}).first().waitFor()}
      catch(e){
        const hint=await page.locator('.listen-panel strong,.rg-error,.recordings .rg-note').allTextContents()
        step+=' '+hint.join(' ').slice(0,100)+' '+errors.join(',')
        if(cfg.mode!=='archive')await ask('stats')
        throw e
      }
    }
    const wait=ms=>page.waitForTimeout(ms)
    const screen=async name=>{
      step='截图 '+name
      assert(await page.evaluate(()=>document.documentElement.scrollWidth<=innerWidth+1))
      await page.screenshot({path:path.join(cfg.out,name+'.png'),fullPage:true})
    }
    async function downloads(locator,expect){
      step='核对导出 '+expect
      const promise=page.waitForEvent('download')
      await locator.click()
      const data=fs.readFileSync(await (await promise).path())
      assert.equal(data.toString('ascii',0,4),'RIFF')
      assert.equal(data.readUInt32LE(24),16000)
      const length=data.readUInt32LE(40)/2
      assert(length>8000&&length*2+44===data.length)
      let cross=0,peak=0,last=0,first=length,final=0
      for(let i=44;i<data.length;i+=2){
        const v=data.readInt16LE(i)
        if(Math.abs(v)>200){first=Math.min(first,(i-44)/2);final=(i-44)/2}
        if(last<=0&&v>0)cross++
        peak=Math.max(peak,Math.abs(v));last=v
      }
      const hz=Math.round(cross*16000/length)
      check('导出样本 '+length+' 频率 '+hz+' Hz 峰值 '+peak+' 有效振幅范围 '+first+' 至 '+final)
      assert(peak>100&&Math.abs(hz-expect)<35)
      return length
    }
    step='加载同源入口'
    await page.goto(cfg.origin)
    check('Chrome '+browser.version()+' · 私网测试仅用回环')
    if(cfg.mode==='archive'){
      try{await archive(page)}
      catch(e){step='独立归档 '+e.message.split('\n')[0].slice(0,100);throw e}
      return
    }
    step='测量浏览器音频时钟'
    const clocks=await page.evaluate(async()=>{
      const output=[]
      for(const opt of [{},{sinkId:{type:'none'}}]){
        const ctx=new AudioContext(opt)
        const source=ctx.createBufferSource()
        source.buffer=ctx.createBuffer(1,1600,16000)
        source.connect(ctx.destination)
        source.start()
        await ctx.resume()
        await new Promise(ok=>setTimeout(ok,450))
        output.push([ctx.state,ctx.currentTime,ctx.sampleRate])
        await ctx.close()
      }
      return output
    })
    check('默认输出与静默渲染时钟 '+JSON.stringify(clocks))
    if(clocks[0][1]<.1&&clocks[1][1]>.1){
      await page.evaluate(()=>{
        const Native=window.AudioContext
        window.AudioContext=class extends Native {
          constructor(options){super({...options,sinkId:{type:'none'}})}
        }
      })
      check('无可用输出时钟，仅本轮使用 Chrome 静默渲染设备')
    }
    step='浏览器密码登录'
    await page.getByLabel('邮箱地址',{exact:true}).fill(cfg.address)
    await page.getByLabel('密码',{exact:true}).fill(cfg.password)
    await click('登录')
    await see('已配对 · 2')
    const device=label=>page.locator('.rg-list button:visible').filter({hasText:label})
    const select=async label=>{step='选择 '+label;await device(label).click();await page.locator('.rg-detail h2').filter({hasText:label}).waitFor()}
    await select('房间甲')
    const save=page.getByRole('checkbox',{name:'在线保存录音到本地'})
    assert(!await save.isChecked())
    await click('连接并收听')
    await see('实时收听中')
    await ask('quiet')
    await see('收到有效静音帧')
    await ask('normal')
    await see('单声道 16 kHz')
    await screen('listening')
    await ask('outage')
    await see('音频中断')
    // 三次退避共 7 秒，另留本机 HTTPS 和 WSS 握手时间。
    step='原授权断线后重新开始播放'
    await page.getByText('实时收听中',{exact:false}).first().waitFor({timeout:12000})
    await ask('stats')
    assert(!await save.isChecked())
    check('Dart 上行中断，原授权回连前暂时无流，主控退避后自动恢复实播，未开启保存')
    await page.setViewportSize({width:390,height:844})
    await screen('narrow')
    await click('选择设备 · 2')
    await screen('picker')
    await click('关闭设备选择')
    await page.setViewportSize({width:320,height:640})
    await screen('small')
    await page.setViewportSize({width:1366,height:850})
    await click('结束收听')
    await click('录音库')
    await see('所选时段暂无保存')
    assert.equal(await page.evaluate(()=>window.calls),0)
    check('真实播放处理、有效静音、默认关闭无副本、无主控麦克风调用')
    await click('设备管理')
    await select('房间甲')
    await save.check()
    await click('连接并收听');await see('实时收听中')
    await wait(1500)
    await ask('gap')
    await see('缺口 1')
    await wait(1300)
    await device('房间乙').click()
    await click('取消')
    await see('实时收听中')
    await device('房间乙').click()
    await click('确认')
    await see('已切换音源')
    await page.locator('.rg-detail h2').filter({hasText:'房间乙'}).waitFor()
    assert(!await save.isChecked())
    await save.check()
    await click('连接并收听')
    await see('实时收听中')
    await wait(1600)
    await ask('hold')
    await see('音频中断')
    await save.uncheck()
    await ask('normal')
    await see('实时收听中')
    await click('结束收听')
    await ask('stats')
    assert.equal(await page.evaluate(()=>window.calls),0)
    check('缺帧封存、取消保留、换源重选、超时断流已确认')
    await click('录音库')
    const rows=page.locator('.record-row')
    await rows.nth(2).waitFor()
    const a=rows.filter({hasText:'房间甲'})
    const b=rows.filter({hasText:'房间乙'})
    assert.equal(await a.count(),2)
    assert.equal(await b.count(),1)
    const n1=await downloads(a.nth(0).getByText('导出本段'),523)
    const n2=await downloads(a.nth(1).getByText('导出本段'),523)
    await downloads(b.first().getByText('导出本段'),787)
    step='选择录音音源与连续播放'
    const selectBox=page.locator('select')
    const option=await selectBox.locator('option').filter({hasText:'房间甲'}).getAttribute('value')
    await selectBox.selectOption(option)
    await click('连续回放')
    await page.waitForFunction(()=>document.querySelector('audio')?.currentTime>0)
    await see('1 处段间缺口')
    await see('无覆盖')
    const stamps=(await page.locator('.record-row .rg-warn').first().innerText()).match(/\d\d:\d\d:\d\d\.\d{3}/g)
    assert(stamps?.length===2&&stamps[0]!==stamps[1])
    const n3=await downloads(button('导出所选时段'),523)
    assert.equal(n3,n1+n2)
    await screen('archive')
    await page.setViewportSize({width:390,height:844})
    await screen('archive-narrow')
    await page.setViewportSize({width:1366,height:850})
    step='精确裁剪两段，去掉首尾非选中样本'
    const first=Number(await a.nth(0).getAttribute('data-start'))
    const second=Number(await a.nth(1).getAttribute('data-start'))
    const lo=Math.floor(first/1000)*1000+1000
    const hi=Math.ceil((second+n2/16)/1000)*1000-1000
    const dates=page.locator('input[type=datetime-local]')
    const localDate=ms=>new Date(ms-new Date(ms).getTimezoneOffset()*60000).toISOString().slice(0,19)
    await dates.nth(0).fill(localDate(lo))
    await dates.nth(1).fill(localDate(hi))
    const cropped=await downloads(button('导出所选时段'),523)
    assert.equal(cropped,n1-Math.ceil((lo-first)*16)+Math.ceil((hi-second)*16))
    check('时段首尾与缺口已按真实样本校验，裁剪后 '+cropped+' 个样本')
    await dates.nth(1).fill('')
    await dates.nth(0).fill('')
    await selectBox.selectOption('')
    check('两种音源逐段回听、连续播放及跨段导出样本总数一致')
    await context.setOffline(true)
    await click('仅录音')
    await see('仅录音中')
    await wait(2400)
    await click('停止仅录音')
    await see('麦克风已释放')
    assert(await page.evaluate(()=>window.calls===1&&window.tracks.every(t=>t.readyState==='ended')))
    await context.setOffline(false)
    const local=rows.filter({hasText:'本机麦克风'})
    await local.first().waitFor()
    await downloads(local.first().getByText('导出本段'),719)
    await screen('mic')
    check('假麦克风进入真实 AudioWorklet，页面离线录制，停止后音轨释放')
    await local.first().getByText('删除本段').click()
    const pw=page.getByLabel('验证当前密码',{exact:false})
    await pw.fill(cfg.password+'wrong')
    await click('验证并删除')
    await see('当前密码不正确')
    assert.equal(await local.count(),1)
    await pw.fill(cfg.password)
    await click('验证并删除')
    await see('已从此浏览器删除')
    await local.first().waitFor({state:'detached'})
    step='验证留存设置'
    await page.locator('details summary').click()
    await page.getByLabel('保存天数',{exact:true}).fill('7')
    await page.getByLabel('空间目标（MiB）',{exact:true}).fill('12')
    await page.getByLabel('留存设置验证密码').fill(cfg.password+'wrong')
    await click('验证并保存设置')
    await see('当前密码不正确')
    assert(await page.evaluate(()=>!Object.keys(localStorage).some(k=>k.startsWith('roomguard.retention.'))))
    await page.getByLabel('留存设置验证密码').fill(cfg.password)
    await click('验证并保存设置')
    await see('已保存本浏览器的留存设置')
    await screen('policy')
    await page.reload()
    await click('录音库')
    await rows.nth(2).waitFor()
    assert.equal(await rows.count(),3)
    assert.equal(await page.getByLabel('保存天数',{exact:true}).inputValue(),'7')
    assert.equal(await page.getByLabel('空间目标（MiB）',{exact:true}).inputValue(),'12')
    check('未验证不保存留存设置，验证后保存天数与空间目标可重新读取')
    check('错误密码拒绝，正确验证只删除该合成片段，刷新后其余三段保留')
    await click('设备管理')
    await select('房间乙')
    await click('连接并收听')
    await see('实时收听中')
    await click('账号安全')
    await click('退出全部会话')
    await click('确认')
    await see('已退出全部会话')
    assert.deepEqual(errors,[])
    check('在播退出全部，未见页面脚本错误、CSP 错误或外部页面请求')
  }finally{await browser.close()}
}
main().then(()=>console.log('done')).catch(e=>console.log('failed '+step+' '+e.name+' '+(e.stack?.split('\n').find(l=>l.includes('stream.cjs:'))?.split('stream.cjs:')[1]||''))).finally(()=>process.stdin.destroy())
