import { useEffect, useRef, useState, type FormEvent } from 'react';
import { AudioWorkspace } from './audio/AudioWorkspace';

type Device = {
  device_id: string; name: string; platform: string; paired: boolean;
  desired_state: string; state: string; connection: string;
  capture_session_id: string | null; last_received_at: number | null;
  actual_is_current: boolean;
  last_report: { capture: string; storage: string; media: string; microphone: string; error: string | null } | null;
};
type GuardEvent = {
  event_id: string; device_id: string; occurred_at: number; kind: string;
  false_positive: boolean; data: { confidence?: number; notification?: string };
};
type Command = { command_id: string; action: string; status: string; failure_reason: string | null };
type Session = { username: string; csrf_token: string; account_id: string };
type Danger = { device: Device; action: 'STOP_MONITORING' | 'UNBIND_DEVICE' };

const states: Record<string, string> = {
  UNKNOWN: '状态未知', DEVICE_UNREACHABLE: '设备失联', STOPPED: '已确认停止',
  MONITORING_ONLINE: '最近确认采集中', MONITORING_LOCAL: '本地采集中',
  STREAMING: '设备报告正在传输', RECONNECTING: '连接恢复中',
  PERMISSION_REQUIRED: '需处理麦克风权限', CAPTURE_INTERRUPTED: '采集被打断',
};
const commandStates: Record<string, string> = {
  SENT: '已发送，等待设备接收', RECEIVED: '设备已接收', EXECUTING: '设备正在执行',
  SUCCEEDED: '设备已回传成功', FAILED: '设备执行失败', TIMED_OUT: '等待设备结果超时',
};
const eventTypes: Record<string, string> = {
  DEVICE_UNREACHABLE: '设备连接异常', SUDDEN_LOUD: '突发高音量', IMPACT: '疑似撞击声',
  SUSPECTED_GLASS_BREAK: '疑似玻璃破碎声', CONTINUOUS_NOISE: '持续异常噪声',
};
const storageStates: Record<string, string> = {
  WRITING: '设备报告写入中', READY: '存档就绪', ERROR: '存档异常', DISABLED: '存档关闭', UNKNOWN: '未确认',
};
function when(value: number | null) {
  return value === null ? '尚未收到报告' : new Date(value * 1000).toLocaleString('zh-CN', { hour12: false });
}

export function App() {
  const [session, setSession] = useState<Session | null>(null);
  const [checking, setChecking] = useState(true);
  const [username, setUsername] = useState('');
  const [password, setPassword] = useState('');
  const [devices, setDevices] = useState<Device[]>([]);
  const [events, setEvents] = useState<GuardEvent[]>([]);
  const [tab, setTab] = useState('devices');
  const [error, setError] = useState('');
  const [notice, setNotice] = useState('');
  const [busy, setBusy] = useState(false);
  const [stale, setStale] = useState(false);
  const [pairing, setPairing] = useState<{code: string; expires_at: number} | null>(null);
  const [command, setCommand] = useState<Command | null>(null);
  const [danger, setDanger] = useState<Danger | null>(null);
  const dialog = useRef<HTMLDialogElement>(null);

  async function api(path: string, init: RequestInit = {}) {
    const response = await fetch(path, {
      ...init, credentials: 'same-origin',
      headers: { 'Content-Type': 'application/json', ...(session ? { 'X-CSRF-Token': session.csrf_token } : {}), ...init.headers },
    });
    if (response.status === 204) return null;
    const data = await response.json();
    if (!response.ok) {
      if (response.status === 401) setSession(null);
      throw new Error(typeof data.detail === 'string' ? data.detail : '请求信息无效，请检查后重试');
    }
    return data;
  }

  useEffect(() => {
    let active = true;
    fetch('/v1/auth/session', {credentials: 'same-origin'}).then(async response => {
      if (response.ok && active) setSession(await response.json());
    }).catch(() => { if (active) setError('暂时无法连接服务，请确认服务运行后重试。'); })
      .finally(() => { if (active) setChecking(false); });
    return () => { active = false; };
  }, []);

  useEffect(() => {
    if (!session) return;
    let active = true;
    async function refresh() {
      try {
        const [deviceData, eventData] = await Promise.all([api('/v1/devices'), api('/v1/events')]);
        if (active) { setDevices(deviceData.devices); setEvents(eventData.events); setStale(false); }
      } catch (issue) {
        if (active) { setStale(true); setError((issue as Error).message); }
      }
    }
    void refresh();
    const timer = window.setInterval(refresh, 5000);
    return () => { active = false; window.clearInterval(timer); };
  }, [session]);

  useEffect(() => {
    if (!session || !command || ['SUCCEEDED', 'FAILED', 'TIMED_OUT'].includes(command.status)) return;
    const timer = window.setInterval(async () => {
      try { setCommand(await api('/v1/commands/' + command.command_id)); }
      catch (issue) { setError((issue as Error).message); }
    }, 2000);
    return () => window.clearInterval(timer);
  }, [session, command?.command_id, command?.status]);

  useEffect(() => {
    if (danger) dialog.current?.showModal();
    else { dialog.current?.close(); setPassword(''); }
  }, [danger]);

  async function login(event: FormEvent) {
    event.preventDefault(); setBusy(true); setError('');
    try {
      const data = await api('/v1/auth/login', {method: 'POST', body: JSON.stringify({username, password, client: 'browser'})});
      setSession({username, csrf_token: data.csrf_token, account_id: data.account_id}); setPassword('');
    } catch (issue) { setError((issue as Error).message); }
    finally { setBusy(false); }
  }

  async function issueCommand(device: Device, action: string) {
    setBusy(true); setError('');
    try {
      setCommand(await api(`/v1/devices/${device.device_id}/commands`, {
        method: 'POST', body: JSON.stringify({action, idempotency_key: crypto.randomUUID(),
          ...(action === 'RECOVER_CAPTURE' ? {capture_session_id: device.capture_session_id} : {})}),
      }));
    } catch (issue) { setError((issue as Error).message); }
    finally { setBusy(false); }
  }

  async function dangerousAction(event: FormEvent) {
    event.preventDefault(); if (!danger) return;
    setBusy(true); setError('');
    try {
      const grant = await api('/v1/auth/confirmations', {method: 'POST', body: JSON.stringify({
        action: danger.action, device_id: danger.device.device_id, password,
      })});
      if (danger.action === 'UNBIND_DEVICE') {
        await api(`/v1/devices/${danger.device.device_id}/unbind`, {method: 'POST', body: JSON.stringify({confirmation: grant.confirmation, confirmed: true})});
        setDevices(current => current.filter(d => d.device_id !== danger.device.device_id));
        setNotice('设备业务访问已解除。');
      } else {
        setCommand(await api(`/v1/devices/${danger.device.device_id}/commands`, {method: 'POST', body: JSON.stringify({
          action: danger.action, capture_session_id: danger.device.capture_session_id,
          idempotency_key: crypto.randomUUID(), confirmation: grant.confirmation, confirmed: true,
        })}));
      }
      setDanger(null); setPassword('');
    } catch (issue) { setError((issue as Error).message); }
    finally { setBusy(false); }
  }

  if (!session) return <main className="login-layout">
    <section className="welcome"><div className="brand"><span className="brand-mark">R</span>RoomGuard</div>
      <div><p className="eyebrow">房间音频监测</p><h1>了解设备状态，<br/>掌握最近确认的信息。</h1>
        <p>录音由设备用户主动授权。音频默认保存在采集端，收听端可主动开启本机保存。</p></div>
      <span className="welcome-footer">本地授权 · 私有存档 · 真实状态</span></section>
    <section className="login-panel"><form onSubmit={login}>
      <p className="eyebrow">主控端</p><h2>登录 RoomGuard</h2><p className="muted">查看已配对设备与运行记录。</p>
      <label>账户<input name="username" autoComplete="username" value={username} onChange={e => setUsername(e.target.value)} required maxLength={80}/></label>
      <label>密码<input name="password" autoComplete="current-password" type="password" value={password} onChange={e => setPassword(e.target.value)} required maxLength={256}/></label>
      <button className="primary" disabled={busy || checking}>{busy ? '正在验证…' : checking ? '正在检查会话…' : '登录'}</button>
      {error && <p className="error" role="alert">{error}</p>}
      <p className="login-note">首次使用需在服务所在电脑创建账户。</p>
    </form><AudioWorkspace devices={[]}/></section></main>;

  return <div className="shell">
    <aside><div className="brand"><span className="brand-mark">R</span>RoomGuard</div><p className="eyebrow">主控工作台</p>
      <nav aria-label="主导航">{[['devices','设备概览'],['events','异常事件'],['pairing','配对设备']].map(([key,label]) =>
        <button key={key} className={tab === key ? 'selected' : ''} aria-current={tab === key ? 'page' : undefined} onClick={() => setTab(key)}>{label}</button>)}</nav>
      <div className="account"><span>{session.username}</span><button onClick={async () => {
        try { await api('/v1/auth/logout', {method:'POST'}); setSession(null); setDevices([]); setEvents([]); setCommand(null); }
        catch(issue) { setError((issue as Error).message); }
      }}>退出登录</button></div></aside>
    <main className="workspace"><header><div><p className="eyebrow">ROOMGUARD / 设备与状态</p><h1>{tab === 'events' ? '异常事件' : tab === 'pairing' ? '配对设备' : '设备概览'}</h1></div>
      <span className="service-tag">{stale ? '服务连接异常' : '已登录主控端'}</span></header>
      <AudioWorkspace key={session.account_id} devices={devices} csrf={session.csrf_token} owner={'account:' + session.account_id}/>
      <div aria-live="polite">{error && <div className="banner error">{error}<button onClick={() => setError('')} aria-label="关闭错误提示">×</button></div>}
        {notice && <div className="banner">{notice}<button onClick={() => setNotice('')} aria-label="关闭通知">×</button></div>}
        {command && <div className="banner">{commandStates[command.status] || command.status}{command.failure_reason ? ` · ${command.failure_reason}` : ''}</div>}</div>
      {tab === 'devices' && <><section className="intro"><h2>已配对设备 <span>{devices.length}</span></h2><p>状态依据最近设备报告。失联时不能确认手机是否仍在本地采集。</p></section>
        {stale && <p className="error">无法取得新报告，下面保留上次结果并显示未知状态。</p>}
        {!devices.length ? <section className="empty"><span className="empty-symbol">＋</span><h2>尚无已配对设备</h2><p>先配对监测手机，再在该手机上授权并启动监测。</p><button className="primary" onClick={() => setTab('pairing')}>配对设备</button></section>
          : <section className="device-grid">{devices.map(device => <article className="device-card" key={device.device_id}>
            <div className="device-top"><span className="device-icon">{device.platform === 'ios' ? 'iOS' : '安卓'}</span><div><h2>{device.name}</h2><p className="muted">{device.platform === 'ios' ? 'iPhone' : 'Android'} 监测设备</p></div></div>
            <span className={`badge ${!stale && device.actual_is_current ? 'fresh' : 'unknown'}`}>{states[stale ? 'UNKNOWN' : device.state] || '状态未知'}</span>
            <dl><div><dt>最近设备报告</dt><dd>{when(device.last_received_at)}</dd></div>
              <div><dt>本地存档</dt><dd>{device.actual_is_current && !stale ? storageStates[device.last_report?.storage || 'UNKNOWN'] : '当前状态未确认'}</dd></div>
              <div><dt>实时收听</dt><dd>在上方收听区选择音源</dd></div></dl>
            {device.last_report?.error && <p className="device-error">最近设备错误 · {device.last_report.error}</p>}
            <div className="actions"><button disabled={busy} onClick={() => issueCommand(device,'QUERY_STATUS')}>查询状态</button>
              <button disabled={busy || stale || !device.actual_is_current || !device.capture_session_id || !['CAPTURING','INTERRUPTED'].includes(device.last_report?.capture || '')}
                onClick={() => issueCommand(device,'RECOVER_CAPTURE')}>请求恢复</button></div>
            <div className="danger-actions"><button disabled={busy || stale || !device.actual_is_current || !device.capture_session_id} onClick={() => setDanger({device,action:'STOP_MONITORING'})}>停止监测</button>
              <button disabled={busy} onClick={() => setDanger({device,action:'UNBIND_DEVICE'})}>解除配对</button></div>
          </article>)}</section>}
        <section className="footnote"><h3>采集与收听独立</h3><p>使用上方收听区选择当前音源。结束本端播放不停止采集端存档，也不结束其他收听端。只有实际音频进入播放处理器后才显示正在收听。</p></section></>}
      {tab === 'pairing' && <section className="pair-panel"><p className="eyebrow">设备本地确认</p><h2>添加监测手机</h2><p>生成一次性配对材料，在已登录同一账户的手机上输入，并由设备用户确认。</p>
        <button className="primary" disabled={busy} onClick={async () => {
          setBusy(true); setError(''); try { setPairing(await api('/v1/pairings', {method:'POST'})); }
          catch(issue) { setError((issue as Error).message); } finally { setBusy(false); }
        }}>生成配对材料</button>
        {pairing && <div className="pair-code"><label>一次性配对材料<input value={pairing.code} readOnly aria-label="一次性配对材料"/></label><p>有效期至 {when(pairing.expires_at)}。仅向自己的目标手机提供此材料。</p></div>}
        <div className="footnote"><h3>配对不会启动麦克风</h3><p>手机完成配对后仍需本地授权，并由用户主动开启监测。</p></div></section>}
      {tab === 'events' && <section className="events"><p className="muted">声音分类是疑似结果，不能直接判断是否发生入侵。</p>
        {!events.length ? <div className="empty"><h2>暂无事件记录</h2><p>此处显示设备上报的声音事件与连接异常。</p></div> : events.map(event => <article key={event.event_id} className="event-row">
          <div><h3>{eventTypes[event.kind] || event.kind}</h3><p>{devices.find(d => d.device_id === event.device_id)?.name || '已配对设备'} · {when(event.occurred_at)}</p>
            {event.data.confidence !== undefined && <p>设备分类置信度 {Math.round(event.data.confidence * 100)}%</p>}</div>
          {event.kind !== 'DEVICE_UNREACHABLE' && <button onClick={async () => {
            try { await api('/v1/events/' + event.event_id, {method:'PATCH',body:JSON.stringify({false_positive:!event.false_positive})});
              setEvents(current => current.map(e => e.event_id === event.event_id ? {...e,false_positive:!e.false_positive} : e)); }
            catch(issue) { setError((issue as Error).message); }
          }}>{event.false_positive ? '已标记误报' : '标记误报'}</button>}</article>)}</section>}
    </main>
    <dialog ref={dialog} onCancel={event => { if (busy) event.preventDefault(); else setDanger(null); }}>
      <form onSubmit={dangerousAction}><p className="eyebrow">验证身份并确认</p><h2>{danger?.action === 'STOP_MONITORING' ? '停止设备监测' : '解除设备配对'}</h2>
        <p>目标设备 · {danger?.device.name}</p><p className="muted">{danger?.action === 'STOP_MONITORING' ? '这会请求停止该手机的采集与本地存档，需要等待设备回传结果。' : '这会撤销该设备的业务访问凭据。重新使用需要再次配对。'}</p>
        <label>账户密码<input type="password" autoComplete="current-password" required maxLength={256} value={password} onChange={event => setPassword(event.target.value)}/></label>
        {error && <p className="error" role="alert">{error}</p>}
        <div className="actions"><button type="button" disabled={busy} onClick={() => setDanger(null)}>取消</button><button className="destructive" disabled={busy}>{busy ? '正在验证…' : '验证并确认操作'}</button></div>
      </form></dialog>
  </div>;
}
