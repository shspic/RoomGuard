async (page) => {
  const owner = await page.evaluate(async () => 'account:' + (await (await fetch('/v1/auth/session')).json()).account_id);
  const label = '合成崩溃恢复样本-' + Date.now();
  const crash = await page.context().newPage(); await crash.goto('http://127.0.0.1:15173');
  await crash.evaluate(async ({owner,label}) => {
    const {LocalArchive} = await import('/src/audio/archive.ts');
    window.__uncleanArchive = new LocalArchive(label,'remote',()=>{},owner);
    window.__uncleanArchive.add(new Uint8Array(640),Date.now());
    await window.__uncleanArchive.flush();
  }, {owner,label});
  const activeSkipped = await page.evaluate(async ({owner,label}) => {
    const {recoverArchives,listSegments} = await import('/src/audio/archive.ts');
    await recoverArchives(owner);return !(await listSegments(owner)).some(row=>row.source===label);
  }, {owner,label});
  if (!activeSkipped) throw new Error('误恢复另一仍在运行的标签页');
  await crash.close();
  const recovered = await page.evaluate(async ({owner,label}) => {
    const {recoverArchives,listSegments,decodeSegment} = await import('/src/audio/archive.ts');
    await recoverArchives(owner);
    const row = (await listSegments(owner)).find(row=>row.source===label);
    if(!row || row.frames!==320 || row.state!=='partial' || row.reason!=='recovered_unclean') throw new Error('未恢复实际已落盘的片段');
    if((await decodeSegment(row,owner)).byteLength!==640)throw new Error('恢复音频不一致');
    if((await listSegments('local')).some(row=>row.source===label))throw new Error('未登录本机库泄露账户录音');
    if((await listSegments('account:synthetic-other')).some(row=>row.source===label))throw new Error('跨账户查询泄露');
    let denied=false;try{await decodeSegment(row,'account:synthetic-other');}catch{denied=true;}
    if(!denied)throw new Error('跨账户解密未拒绝');
    return {frames:row.frames,state:row.state,gapEnd:row.gapEnd,reason:row.reason,cross_owner_rejected:denied};
  }, {owner,label});
  await page.getByRole('button',{name:'退出登录',exact:true}).click();
  await page.getByRole('textbox',{name:'账户',exact:true}).waitFor();
  await page.waitForTimeout(400);
  if(await page.getByText(label,{exact:true}).count())throw new Error('退出后仍展示账户录音');
  await page.getByRole('textbox',{name:'账户',exact:true}).fill('synthetic-second');
  await page.getByRole('textbox',{name:'密码',exact:true}).fill('synthetic-second-password-025');
  await page.getByRole('button',{name:'登录',exact:true}).click();
  await page.getByLabel('当前收听音源').waitFor();
  await page.waitForTimeout(400);
  if(await page.getByText(label,{exact:true}).count())throw new Error('第二账户展示了第一账户录音');
  return {synthetic:true,active_lease_skipped:activeSkipped,real_page_closed:true,recovered,
    signed_out_ui_isolated:true,second_account_ui_isolated:true,physical_microphone_used:false};
}
