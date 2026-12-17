export type Account = {account_id:string, address:string, enabled:boolean, is_admin:boolean}
export type Device = {
  device_id:string, name:string, platform:string, role:'controller'|'monitor',
  connection:'online'|'lost'|'unknown', last_report_at:string|null, last_connected_at:string|null,
  last_issue:string|null, last_issue_at:string|null
}
export type Snapshot = { capture:string, writing:string, last_reliable_write_at:string|null,
  transmission:string,sound_alert:string,locked:boolean,protected:boolean,lock_allowed:boolean,
  share_allowed:boolean,silence:boolean,input_at:string|null }
export type Status = Device & {
  current:Snapshot, last_snapshot:Snapshot|null, observed_at:string|null, next_step:string
}
export type Ticket = {id:string, expires_at:string, used_at:string|null, revoked_at:string|null}
export type Event = {kind:string, happened_at:string}

export class Failure extends Error {
  constructor(public code:string, message:string) {super(message)}
}

export async function request<T>(path:string, body?:object, owner?:string, method=body?'POST':'GET'):Promise<T> {
  const controller = new AbortController()
  const timeout = setTimeout(()=>controller.abort(),12000)
  try {
    const result = await fetch('/api/v1/'+path,{
      method, credentials:'same-origin', cache:'no-store', redirect:'error', signal:controller.signal,
      headers:{...(body && {'Content-Type':'application/json'}),...(owner && {'X-RoomGuard-Account':owner})},
      body:body ? JSON.stringify(body) : undefined
    })
    const data = result.status===204 ? undefined : await result.json()
    if(!result.ok) throw new Failure(data.code, data.message || '请求未完成，请刷新核对')
    return data
  } catch(error) {
    if(error instanceof Failure) throw error
    throw new Failure('network',body ? '提交结果待核对。请先刷新或重新登录核对结果，不要重复提交。':'无法确认当前状态，请检查连接并刷新。')
  } finally {clearTimeout(timeout)}
}

export async function list<T>(path:string,owner:string) {
  const all:T[]=[]
  let cursor:string|null=null
  do {
    const page:{items:T[],next:string|null}=await request(path+(cursor?'?after='+encodeURIComponent(cursor):''),undefined,owner)
    all.push(...page.items)
    cursor=page.next
  } while (cursor)
  return all
}

export function installation() {
  const key='roomguard.installation'
  let value=localStorage.getItem(key)
  if(!value) {value=crypto.randomUUID();localStorage.setItem(key,value)}
  return value
}
export const time=(at:string|null|undefined)=>at?new Date(at).toLocaleString('zh-CN',{hour12:false}):'暂无记录'
const labels:Record<string,string>={
  loud:'突发高音量',impact:'疑似撞击',glass:'疑似玻璃破碎',noise:'持续异常噪声',reconnected:'恢复连接',sending:'传输中',
  query:'查询状态',local_only:'仅本地存档',resume:'恢复在线传输',recover:'恢复故障',lock:'锁定管理界面',stop:'停止备用机监测',
  sent:'已发送',received:'已接收',running:'执行中',success:'成功',timeout:'超时',expired:'已过期',denied:'未授权',
  inactive:'原会话不可用',unsupported:'暂不支持',error:'执行出错',waiting:'等待音频',playing:'播放处理中',ended:'已结束',
  off:'关闭',on:'开启',active:'工作中',streaming:'传输中',reconnecting:'正在重连',idle:'空闲',ready:'就绪',
  review_requested:'申请调取录音',review_granted:'原机批准取件',review_read:'读取已批录音',review_closed:'结束取件',unbind_denied:'解绑验证未通过',stop_denied:'停止验证未通过',false_alarm:'标记误报',
  local_policy_denied:'留存设置验证失败',local_policy_verified:'留存设置验证通过',
  local_delete_denied:'删除验证失败',local_delete_verified:'删除验证通过',listen_granted:'收听授权核对',publish_granted:'在线传输授权核对',
  unknown:'未知',online:'在线',lost:'失联',capturing:'采集中',writing:'写入中',stopped:'已停止',
  interrupted:'中断',permission_required:'需本机授权',storage_full:'空间不足',failed:'写入失败',
  capture_interrupted:'采集中断',write_failed:'写入失败',transfer_interrupted:'传输中断',alert_failed:'告警异常',
  registered:'注册成功',login_succeeded:'登录成功',login_failed:'登录失败',new_device_login:'新设备登录',
  password_changed:'已改密',password_reset:'已重置密码',change_denied:'改密失败',logged_out_all:'退出全部会话',
  device_paired:'已配对',device_role_changed:'切换角色',device_unbound:'已解绑',
  account_enabled:'已启用',account_disabled:'已停用',invitation_created:'已创建邀请码',invitation_revoked:'已撤销邀请码'
}
export const label=(key?:string|null)=>key ? labels[key]??key : '未知'
