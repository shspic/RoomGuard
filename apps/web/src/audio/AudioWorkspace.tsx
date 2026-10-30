import { useEffect, useRef, useState } from 'react';
import { decodeSegment, listSegments, recoverArchives, wav, type Segment } from './archive';
import { AudioSession, type AudioState } from './session';
type Props = {devices: {device_id: string; name: string}[]; csrf?: string; owner?: string};
export function AudioWorkspace({devices, csrf, owner = 'local'}: Props) {
  const [state, setState] = useState<AudioState>({mode: 'stopped', status: '已停止', seconds: 0, source: '', saving: false, error: ''});
  const [selected, select] = useState(''), [save, setSave] = useState(false);
  const [rows, setRows] = useState<Segment[]>([]), [error, setError] = useState(''), [url, setUrl] = useState('');
  const [inputs, setInputs] = useState<MediaDeviceInfo[]>([]), [input, setInput] = useState('');
  const audio = useRef<AudioSession | null>(null);
  async function refresh() { try { setRows(await listSegments(owner)); } catch (issue) { setError((issue as Error).message); } }
  if (!audio.current) audio.current = new AudioSession(setState, () => { void refresh(); }, owner);
  useEffect(() => { void recoverArchives(owner).then(refresh).catch(issue => setError('中断录音恢复失败：' + String(issue))); return () => { void audio.current?.stop('page_left'); }; }, []);
  useEffect(() => () => { if (url) URL.revokeObjectURL(url); }, [url]);
  const active = state.mode !== 'stopped';
  return <section className="audio-workspace">
    <h2>收听与本机录音</h2>
    <p role="status">{state.status} · {state.seconds.toFixed(1)} 秒实际音频{state.source && ' · ' + state.source}{state.saving && ' · 保存到本机'}</p>
    {(error || state.error) && <p className="error" role="alert">{error || state.error}</p>}
    <div className="actions">
      <button disabled={active} onClick={() => { setUrl(''); void audio.current!.local(input || undefined); }}>仅录音（本机麦克风）</button>
      <button onClick={() => { void audio.current!.stop(); }}>停止录音 / 结束收听</button>
      <button disabled={active} onClick={async () => {
        try { setInputs((await navigator.mediaDevices.enumerateDevices()).filter(item => item.kind === 'audioinput')); }
        catch (issue) { setError((issue as Error).message); }
      }}>刷新系统音频输入</button>
    </div>
    {inputs.length > 0 && <label>本机麦克风<select disabled={active} value={input} onChange={e => setInput(e.target.value)}>
      <option value="">系统默认输入</option>{inputs.map((item, i) => <option key={item.deviceId || i} value={item.deviceId}>{item.label || '系统输入 ' + (i + 1)}</option>)}
    </select></label>}
    {csrf && <div className="listen-controls">
      <label>当前收听音源<select value={selected} disabled={active} onChange={e => select(e.target.value)}>
        <option value="">请选择已配对设备</option>{devices.map(d => <option key={d.device_id} value={d.device_id}>{d.name}</option>)}
      </select></label>
      <label className="check"><input type="checkbox" disabled={active} checked={save} onChange={e => setSave(e.target.checked)}/>在线保存录音到本地</label>
      <button disabled={active || !selected} onClick={() => {
        setUrl(''); void audio.current!.listen(selected, devices.find(d => d.device_id === selected)?.name || selected, csrf, save);
      }}>连接并收听</button>
      <p className="muted">切换音源前先结束本次收听。每个音源首期最多四端并发，结束本端不停止源端采集。</p>
    </div>}
    <p className="muted">仅录音不接收远端声音。关闭页面或电脑休眠会中断本端录音；存档只含实际音频。每五分钟封存，十二个完整片段组成会话小时组。</p>
    <details><summary>本机录音库（{rows.length} 个片段）</summary>
      <p className="muted">录音压缩加密保存在此浏览器的本机存储。清理站点数据会丢失录音和密钥，请主动导出要保留的文件。</p>
      <button onClick={() => { void recoverArchives(owner).then(refresh).catch(issue => setError('中断恢复失败：' + String(issue))); }}>检查中断并刷新录音库</button>
      {rows.slice(0, 60).map(row => <article className="recording-row" key={row.id}>
        <div><strong>{row.source}</strong><p>{new Date(row.startedAt).toLocaleString()} · {row.seconds.toFixed(1)} 秒 · {row.state === 'sealed' ? '完整五分钟' : '部分片段'} · 组 {row.group + 1} / 片 {row.index % 12 + 1}{row.reason === 'recovered_unclean' && ' · 上次非正常退出后恢复；最后持久化至本次重开期间的连续性未验证'}</p></div>
        <button disabled={active} onClick={async () => {
          try { setUrl(URL.createObjectURL(wav(await decodeSegment(row, owner)))); }
          catch (issue) { setError('无法验证或解密录音：' + (issue as Error).message); }
        }}>播放</button>
        <button onClick={async () => {
          try {
            const object = URL.createObjectURL(wav(await decodeSegment(row, owner))), link = document.createElement('a');
            link.href = object; link.download = 'RoomGuard-' + new Date(row.startedAt).toISOString().replace(/[:.]/g, '-') + '.wav';
            link.click(); window.setTimeout(() => URL.revokeObjectURL(object), 30000);
          } catch (issue) { setError('导出失败：' + (issue as Error).message); }
        }}>导出 WAV</button>
      </article>)}
    </details>
    {url && <audio controls autoPlay src={url}/>}
  </section>;
}
