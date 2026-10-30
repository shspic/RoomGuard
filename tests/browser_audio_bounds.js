async (page) => await page.evaluate(async () => {
  const {LocalArchive,listSegments}=await import('/src/audio/archive.ts');
  const owner='synthetic-bounds-'+crypto.randomUUID();
  for(let index=0;index<225;index++){
    const archive=new LocalArchive('合成查询上限样本','test',()=>{},owner);
    archive.add(new Uint8Array(640),Date.now()+index*1000);await archive.stop('test_bounds');
  }
  const original=IDBIndex.prototype.getAll;let unboundedCalls=0;
  IDBIndex.prototype.getAll=function(...args){if(this.objectStore.name==='segments'){unboundedCalls++;throw new Error('禁止无界读取录音库');}return original.apply(this,args);};
  let rows;
  try{rows=await listSegments(owner);}finally{IDBIndex.prototype.getAll=original;}
  if(rows.length!==200 || unboundedCalls!==0 || rows.some((row,i)=>i>0 && row.startedAt>rows[i-1].startedAt))throw new Error('查询没有按时间有界返回');
  return {synthetic:true,stored:225,returned:rows.length,unboundedCalls,descending:true,physical_microphone_used:false};
})
