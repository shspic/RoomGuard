async (page) => {
  const result = {synthetic: true, synthetic_audio_output: true, physical_microphone_used: false, physical_speaker_verified: false, internet_verified: false};
  if (await page.getByRole('textbox', {name: '账户', exact: true}).count()) {
    await page.getByRole('textbox', {name: '账户', exact: true}).fill('synthetic-audio');
    await page.getByRole('textbox', {name: '密码', exact: true}).fill('synthetic-audio-password-025');
    await page.getByRole('button', {name: '登录', exact: true}).click();
  }
  await page.getByLabel('当前收听音源').waitFor();
  const options = await page.getByLabel('当前收听音源').locator('option').evaluateAll(nodes =>
    nodes.filter(node => node.value).map(node => ({id: node.value, name: node.textContent})));
  const a = options.find(row => row.name.includes('合成音源 A'));
  const b = options.find(row => row.name.includes('合成音源 B'));
  if (!a || !b) throw new Error('缺少两个明确合成的测试音源');
  await page.getByLabel('当前收听音源').selectOption(a.id);
  await page.getByLabel('在线保存录音到本地', {exact: true}).check();
  await page.getByRole('button', {name: '连接并收听', exact: true}).click();
  await page.waitForFunction(() => document.querySelector('[role=status]')?.textContent.includes('正在收听'));
  const second = await page.context().newPage();
  await second.goto('http://127.0.0.1:15173');
  await second.getByLabel('当前收听音源').selectOption(a.id);
  await second.getByRole('button', {name: '连接并收听', exact: true}).click();
  await second.waitForFunction(() => document.querySelector('[role=status]')?.textContent.includes('正在收听'));
  await page.waitForTimeout(2200);
  result.first_listener_before_stop = await page.getByRole('status').textContent();
  if (!result.first_listener_before_stop.includes('正在收听')) throw new Error('第一端没有持续播放实际音频');
  await page.getByRole('button', {name: '停止录音 / 结束收听', exact: true}).click();
  await page.waitForFunction(() => document.querySelector('[role=status]')?.textContent.includes('已停止'));
  await second.waitForTimeout(1200);
  result.independent_listener = (await second.getByRole('status').textContent()).includes('正在收听');
  if (!result.independent_listener) throw new Error('结束一端影响了另一端');
  await page.getByLabel('当前收听音源').selectOption(b.id);
  await page.getByRole('button', {name: '连接并收听', exact: true}).click();
  await page.waitForFunction(() => document.querySelector('[role=status]')?.textContent.includes('正在收听'));
  await page.waitForTimeout(1200);
  await page.getByRole('button', {name: '停止录音 / 结束收听', exact: true}).click();
  await second.getByRole('button', {name: '停止录音 / 结束收听', exact: true}).click();
  await second.close();
  await page.getByRole('button', {name: '仅录音（本机麦克风）', exact: true}).click();
  await page.waitForFunction(() => document.querySelector('[role=status]')?.textContent.includes('正在录音'));
  await page.context().setOffline(true);
  await page.waitForTimeout(2200);
  result.local_offline = (await page.getByRole('status').textContent()).includes('正在录音');
  if (!result.local_offline) throw new Error('本机录音受网络开关影响');
  await page.getByRole('button', {name: '停止录音 / 结束收听', exact: true}).click();
  await page.context().setOffline(false);
  await page.waitForTimeout(1200);
  result.archives = await page.evaluate(async () => {
    const {listSegments, decodeSegment, wav} = await import('/src/audio/archive.ts');
    const owner = 'account:' + (await (await fetch('/v1/auth/session')).json()).account_id;
    const rows = await listSegments(owner);
    const modes = rows.map(row => ({source: row.source, mode: row.mode, frames: row.frames, state: row.state}));
    if (rows.filter(row => row.mode === 'remote').length < 2 || !rows.some(row => row.mode === 'local')) throw new Error('未分别保存两个远端和本机片段');
    for (const row of rows) {
      const bytes = await decodeSegment(row, owner);
      if (bytes.length !== row.frames * 2 || (await wav(bytes).arrayBuffer()).byteLength !== bytes.length + 44) throw new Error('解密或 WAV 长度错误');
    }
    return modes;
  });
  result.boundaries = await page.evaluate(async () => {
    const {LocalArchive, listSegments, decodeSegment} = await import('/src/audio/archive.ts');
    const label = '合成帧边界样本（加速逻辑检查，非一小时真录音）' + crypto.randomUUID();
    const archive = new LocalArchive(label, 'test', () => {});
    const pcm = new Uint8Array(9600000);
    const start = Date.now();
    for (let index = 0; index < 13; index++) {
      archive.add(pcm, start + index * 300000);
      await archive.flush();
    }
    await archive.stop('synthetic_boundary');
    const rows = (await listSegments()).filter(row => row.source === label);
    if (rows.length !== 13 || rows.some(row => row.frames !== 4800000 || row.state !== 'sealed') || rows.filter(row => row.group === 0).length !== 12 || rows.filter(row => row.group === 1).length !== 1) throw new Error('五分钟或十二片逻辑组错误');
    const sample = rows[0];
    const cipher = sample.encrypted instanceof Blob ? await sample.encrypted.arrayBuffer() : sample.encrypted.slice(0);
    new Uint8Array(cipher)[0] ^= 1;
    let tagRejected = false, metadataRejected = false;
    try { await decodeSegment({...sample, encrypted: cipher}); } catch { tagRejected = true; }
    try { await decodeSegment({...sample, source: '被改写的音源'}); } catch { metadataRejected = true; }
    try { await decodeSegment({...sample, seconds: 999, state: 'sealed', group: 999, reason: 'false_reason'}); throw new Error('元数据篡改被接受'); }
    catch (error) { if (error.message === '元数据篡改被接受') throw error; }
    if (!tagRejected || !metadataRejected) throw new Error('篡改录音或身份元数据未被拒绝');
    return {segments: rows.length, first_group: 12, second_group: 1, tagRejected, metadataRejected, elapsed_audio_is_synthetic: true};
  });
  await page.screenshot({path: 'DocuN/evidence/STEP-025/browser-audio-R004.png', fullPage: true});
  return result;
}
