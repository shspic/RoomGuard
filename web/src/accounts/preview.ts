// 仅用于离线演示。每个标签页拥有独立样例，所有输入只在内存中使用。
export type Method = 'login' | 'password' | 'register' | 'reset'
export type Channel = 'email' | 'phone'
export type Device = {
  id: string, name: string, platform: string, role: string,
  connected?: number, report?: number, write?: number, issue?: string
}
type Account = {
  id: string, label: string, isAdmin: boolean, enabled: boolean,
  devices: Device[], events: {kind: string, time: number}[]
}
type Invitation = {id: number, expires: number, state: '有效' | '已使用' | '已撤销'}
type Challenge = {id: string, method: Method, code: string, expires: number, attempts: number}

export function normalize(channel: Channel, value: string) {
  let id = value.trim().toLowerCase()
  if (channel === 'phone') {
    if (/^1[3-9][0-9]{9}$/.test(id)) id = '+86' + id
    if (!/^\+[1-9][0-9]{7,14}$/.test(id)) throw Error('请输入 11 位大陆手机号或带国际区号的号码。')
  } else if (!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(id) || id.length > 254) {
    throw Error('请检查邮箱格式，例如 room@example.com。')
  }
  return id
}
function checkPassword(password: string) {
  if ([...password].length < 15 || [...password].length > 128) throw Error('新密码需为 15 至 128 个字符。')
}
function sampleAccount(id: string, isAdmin = false): Account {
  const label = id.includes('@') ? id[0] + '•••@' + id.split('@')[1] : id.slice(0, 3) + '••••' + id.slice(-4)
  return {id, label, isAdmin, enabled: true, devices: [], events: []}
}
export const sample = 'room@example.com'
export const operator = 'admin@example.com'

export class Preview {
  private accounts = new Map<string, Account>()
  private passwords = new Map<string, string>()
  private invitations = new Map<string, Invitation>()
  private challenge?: Challenge
  private attempts = new Map<string, number[]>()
  private session?: Account
  failNext = false

  constructor() {
    const now = Date.now()
    const room = sampleAccount(sample)
    room.devices = [
      {id:'1', name:'卧室 · 红米 K60', platform:'Android', role:'监测端', connected: now - 3600000, report: now - 4000, write: now - 8000},
      {id:'2', name:'书房 · 备用机', platform:'Android', role:'监测端', connected: now - 7200000, report: now - 1440000, write: now - 1450000, issue:'传输中断'},
      {id:'3', name:'随身手机', platform:'iOS', role:'主控', connected: undefined}
    ]
    room.events.push({kind:'登录失败',time:now - 5400000})
    this.accounts.set(sample, room)
    this.accounts.set(operator, sampleAccount(operator, true))
  }

  get me() { return this.session }
  private guard() {
    if (this.failNext) {
      this.failNext = false
      throw Error('连接失败，本次未提交。请检查网络后重试。')
    }
  }
  private authorized(admin = false) {
    this.guard()
    if (!this.session?.enabled || (admin && !this.session.isAdmin)) throw Error('无权执行此操作。')
    return this.session
  }
  clearChallenge() { this.challenge = undefined }
  send(id: string, method: Method) {
    this.guard()
    const now = Date.now()
    const recent = (this.attempts.get(id) ?? []).filter(time => now - time < 600000)
    if (recent.length >= 6) throw Error('发送过于频繁，请在 10 分钟后重试。')
    this.attempts.set(id, [...recent, now])
    const code = String(crypto.getRandomValues(new Uint32Array(1))[0] % 1000000).padStart(6, '0')
    this.challenge = {id, method, code, expires: now + 300000, attempts: 0}
    // 测试收信盒单独填入，正式挑战响应没有验证码。
  }
  inbox() { return this.challenge?.code ?? '' }
  authenticate(id: string, method: Method, code: string, password: string, invitation: string) {
    this.guard()
    const account = this.accounts.get(id)
    if (method === 'register' || method === 'reset') checkPassword(password)
    if (method !== 'password') {
      const ch = this.challenge
      if (!ch || ch.id !== id || ch.method !== method || ch.expires <= Date.now() || ch.attempts >= 5)
        throw Error('验证码已失效，请重新获取本次操作的验证码。')
      if (ch.code !== code) {
        ch.attempts++
        throw Error(ch.attempts >= 5 ? '错误次数已达上限，请重新获取验证码。' : '验证码有误，请核对后重试。')
      }
    }
    if (method === 'register') {
      if (account) throw Error('无法重复注册，请登录或找回密码。')
      const invite = this.invitations.get(invitation.trim())
      if (invitation.trim() && (!invite || invite.state !== '有效' || invite.expires <= Date.now()))
        throw Error('邀请码无效或已使用，可留空后重试。')
      if (invite) invite.state = '已使用'
      this.accounts.set(id, sampleAccount(id))
      this.passwords.set(id, password)
    } else {
      if (!account?.enabled || (method === 'password' && (!password || this.passwords.get(id) !== password))) {
        account?.events.unshift({kind:'登录失败', time:Date.now()})
        throw Error('验证失败，请检查账号及登录方式，或联系管理员。')
      }
      if (method === 'reset') {
        this.passwords.set(id, password)
        this.session = undefined
      } else {
        this.session = account
        account.events.unshift({kind:'此浏览器登录', time:Date.now()})
      }
    }
    this.clearChallenge()
  }
  change(current: string, password: string) {
    const user = this.authorized()
    if (!current || current !== this.passwords.get(user.id)) throw Error('当前密码不正确。样例账号可先通过找回密码设置。')
    checkPassword(password)
    this.passwords.set(user.id, password)
    user.events.unshift({kind:'修改密码',time:Date.now()})
  }
  end(expired = false) {
    if (!expired) this.authorized()
    this.session = undefined
    this.failNext = false
    this.clearChallenge()
  }
  devices() { return [...this.authorized().devices] }
  unbind(id: string) {
    const user = this.authorized()
    if (!user.devices.some(d => d.id === id)) throw Error('设备关系已失效，请刷新。')
    user.devices = user.devices.filter(d => d.id !== id)
    user.events.unshift({kind:'解绑设备',time:Date.now()})
    return [...user.devices]
  }
  adminData() {
    this.authorized(true)
    return {
      accounts: [...this.accounts.values()].filter(a => !a.isAdmin).map(({id, label, enabled}) => ({id,label,enabled})),
      invitations: [...this.invitations.values()].map(i => ({...i, state: i.state === '有效' && i.expires <= Date.now() ? '已过期' : i.state}))
    }
  }
  setEnabled(id: string, enabled: boolean) {
    this.authorized(true)
    const user = this.accounts.get(id)
    if (!user || user.isAdmin) throw Error('找不到可管理的账号。')
    user.enabled = enabled
  }
  createInvitation() {
    this.authorized(true)
    const code = crypto.randomUUID().replace(/-/g, '').slice(0, 16)
    this.invitations.set(code, {id: this.invitations.size + 1, state:'有效', expires: Date.now() + 604800000})
    return code
  }
  revoke(id: number) {
    this.authorized(true)
    const ticket = [...this.invitations.values()].find(i => i.id === id)
    if (!ticket || ticket.state !== '有效' || ticket.expires <= Date.now()) throw Error('邀请码已失效。')
    ticket.state = '已撤销'
  }
}
