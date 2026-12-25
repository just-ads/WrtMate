import { rcp } from '@kit.RemoteCommunicationKit'
import { BasicPair, Credential, ServiceEndpoint } from '../model/Types'
import { readManagement, saveManagementLogin } from '../data/Vault'
import { eraseSession, loginBlocked, readSession, setLoginBlocked, StoredSession, storeSession } from '../data/SessionVault'
import { targetUrl } from './AuthEngine'
import { ManagementTrust, PinInfo } from './ManagementTrust'
import { LOGIN_REJECTED, LuciSession, LuciTransport, SESSION_EXPIRED, WEB_ONLY } from './LuciTransport'
import { loginRequired, managementUrl, validCookie } from './LuciProtocol'
import { clearLuciCookies, startLuciWeb, webLoginCookie } from './LuciWebCookie'
import { authTrace } from './AuthTrace'

export type ManagementState = 'login' | 'manual' | 'verify' | 'ready' | 'webOnly'
export interface AuthStep {
  state: ManagementState
  pin?: PinInfo
  message?: string
}

interface SessionRestore {
  trust: ManagementTrust
  client?: LuciTransport
  task?: Promise<void>
}

const CANCELLED = '当前管理请求已取消'
export const WAN_HTTP_UNCONFIRMED = '请编辑路由器，确认公网 HTTP 明文传输风险并保存后再连接。'
const INCOMPATIBLE = '无法确认 LuCI 会话兼容性，原生管理不可用'

function confirmedWanHttp(service: ServiceEndpoint): boolean {
  return service.wanUrl.startsWith('http://') && service.confirmedWanHttpUrl === service.wanUrl
}

// Only known, side-effect-free operations may ever be replayed. In particular,
// file.exec, diagnostics and UCI mutations must be reconciled by their caller.
function repeatable(object: string, method: string): boolean {
  return ['system.info', 'system.board', 'network.interface.dump', 'network.device.status',
    'network.interface.lan.status', 'network.interface.wan.status', 'network.interface.wan6.status',
    'luci.getHostHints', 'luci.getDHCPLeases', 'luci.getNetworkDevices', 'luci.getSystemBoard',
    'luci.getLocaltime', 'luci.getConntrackList', 'luci.getMountPoints', 'luci.getCPUUsage', 'uci.get', 'file.read',
    'luci-rpc.getNetworkDevices', 'luci-rpc.getHostHints', 'luci-rpc.getDHCPLeases',
    'session.access', 'log.read'].includes(`${object}.${method}`)
}

// A handle is permanently bound to one target. Retaining it across a node
// switch cannot redirect a queued RPC to the new router.
export class ManagementAccess {
  readonly origin: string
  readonly entry: string
  readonly page: string
  readonly service: ServiceEndpoint
  readonly channel: string
  private trust: ManagementTrust
  private client?: LuciTransport
  private session?: LuciSession
  private hasSavedLogin?: boolean
  private persistent: boolean = false
  private pending?: Promise<AuthStep>
  private restoring?: SessionRestore
  private renewal?: Promise<void>
  private awaitingConfirmation: boolean = false
  private generation: number = 0
  private closed: boolean = false
  private foreground: boolean = true
  private fallback: boolean = false
  private webOpen: boolean = false
  private explicitOnly: Set<string>
  private observer?: (reload: boolean, message: string) => void

  constructor(service: ServiceEndpoint, channel: string, explicitOnly: Set<string>) {
    if (service.source !== 'core_luci' || !service.id || !service.routerId || (channel !== 'lan' && channel !== 'wan')) {
      throw new Error('管理目标无效')
    }
    const target = targetUrl(service, channel)
    if (!managementUrl(target.origin, target.href)) {
      throw new Error('请检查 LuCI 管理路径')
    }
    const wanHttp = channel === 'wan' && target.protocol === 'http:'
    if (wanHttp && !confirmedWanHttp(service)) {
      throw new Error(WAN_HTTP_UNCONFIRMED)
    }
    this.service = service
    this.channel = channel
    this.origin = target.origin
    this.page = target.href
    this.entry = `${target.origin}/cgi-bin/luci/`
    this.trust = new ManagementTrust(service.routerId, this.origin, channel === 'lan', wanHttp ? this.origin : '')
    this.explicitOnly = explicitOnly
  }

  matches(service: ServiceEndpoint, channel: string): boolean {
    return !this.closed && this.service.routerId === service.routerId && this.service.id === service.id &&
      this.channel === channel && this.page === targetUrl(service, channel).href &&
      (channel !== 'wan' || !this.origin.startsWith('http://') || confirmedWanHttp(service))
  }

  connected(): boolean {
    return !this.closed && this.session !== undefined && !this.renewal
  }

  accountName(): string {
    return this.session?.username || '未登录'
  }

  credentialStatus(): string {
    return this.hasSavedLogin === undefined ? '未检查' : this.hasSavedLogin ? '已保存' : '未保存'
  }

  // A read may renew the session. Never continue a staged write in its replacement.
  sessionGuard(): () => boolean {
    const session = this.session
    const token = this.generation
    return () => this.connected() && this.foreground && this.generation === token && this.session === session
  }

  observe(callback?: (reload: boolean, message: string) => void): void {
    this.observer = callback
  }

  private check(token: number): void {
    if (this.closed || !this.foreground || token !== this.generation) {
      throw new Error(CANCELLED)
    }
  }

  private async blockLogin(): Promise<void> {
    this.explicitOnly.add(this.service.routerId)
    // Enqueue both before yielding, including when remote logout fails or the page closes.
    await Promise.all([setLoginBlocked(this.service.routerId, true), eraseSession()])
  }

  private invalidate(message: string): void {
    const blocked = this.blockLogin()
    this.reset()
    const token = this.generation
    this.observer?.(false, message)
    blocked.catch(() => {
      if (token === this.generation) {
        this.observer?.(false, '无法清理本机登录状态，请解锁后清理浏览数据')
      }
    })
  }

  private async persistSession(token: number, session: LuciSession): Promise<void> {
    this.check(token)
    await storeSession({ routerId: this.service.routerId, serviceId: this.service.id,
      channel: this.channel, page: this.page, name: session.name, sid: session.sid,
      path: session.path, username: session.username })
    this.check(token)
  }

  setForeground(value: boolean): void {
    this.foreground = value
    if (!value) {
      this.generation++
      this.cancelRestore()
      if (this.renewal) {
        this.invalidate('会话已过期，请登录')
      } else if (this.pending) {
        this.reset()
      }
    }
  }

  private reset(loggingOut: boolean = false): void {
    this.generation++
    this.closeWeb()
    this.cancelRestore()
    if (!loggingOut) {
      this.trust.cancel()
    }
    this.pending = undefined
    this.renewal = undefined
    this.awaitingConfirmation = false
    this.session = undefined
    this.persistent = false
    this.fallback = false
    this.client?.cancel()
    this.client = undefined
  }

  dispose(): void {
    this.closed = true
    this.reset()
    this.observer?.(false, '管理目标已变更')
    this.observer = undefined
  }

  cancelLogin(): void {
    if (!this.session) {
      this.reset()
    }
  }

  private status(): AuthStep {
    if (this.session?.csrf) {
      return { state: 'ready' }
    }
    return { state: 'webOnly', message: INCOMPATIBLE }
  }

  async enter(explicit: boolean = false, web: boolean = false, pin?: PinInfo): Promise<AuthStep> {
    this.cancelRestore()
    const token = this.generation
    authTrace(`enter web=${web} wan=${this.channel === 'wan'} tls=${this.origin.startsWith('https:')} ` +
      `reuse=${!!this.session} ready=${!!this.session?.csrf} renewing=${!!this.renewal}`)
    this.check(token)
    if (this.renewal) {
      await this.renewal
      this.check(token)
    }
    if (this.session) {
      return this.status()
    }
    if (!explicit && this.explicitOnly.has(this.service.routerId)) {
      return { state: 'login' }
    }
    if (this.pending) {
      return this.pending
    }
    return this.share(this.prepare(token, explicit, web, pin))
  }

  private async share(task: Promise<AuthStep>): Promise<AuthStep> {
    this.pending = task
    try {
      return await task
    } finally {
      if (this.pending === task) {
        this.pending = undefined
      }
    }
  }

  private savedCookie(saved: StoredSession, value?: Credential): LuciSession | undefined {
    if (!value?.username || !value.password || this.explicitOnly.has(this.service.routerId) ||
      saved.routerId !== this.service.routerId || saved.serviceId !== this.service.id ||
      saved.channel !== this.channel || saved.page !== this.page || saved.username !== value.username) {
      return undefined
    }
    const cookie: LuciSession = { name: saved.name, sid: saved.sid, path: saved.path,
      username: saved.username, csrf: '' }
    return validCookie(cookie, this.origin.startsWith('https:')) ? cookie : undefined
  }

  private createClient(trust: ManagementTrust): LuciTransport {
    const client = new LuciTransport(this.origin, this.entry, trust.security(), (message: string) => {
      if (this.client === client) {
        this.invalidate(message)
      }
    })
    return client
  }

  private cancelRestore(): void {
    const attempt = this.restoring
    this.restoring = undefined
    attempt?.trust.cancel()
    attempt?.client?.cancel()
  }

  // Never share an AuthStep with enter(): an interactive login takes precedence.
  async restoreSaved(active: () => boolean): Promise<void> {
    if (this.channel !== 'lan' || this.closed || !this.foreground || this.pending || this.renewal ||
      this.client || this.session || this.explicitOnly.has(this.service.routerId) || !active()) {
      return
    }
    if (this.restoring?.task) {
      return this.restoring.task
    }
    const attempt: SessionRestore = { trust: new ManagementTrust(this.service.routerId, this.origin, true) }
    this.restoring = attempt
    try {
      attempt.task = this.verifySaved(attempt, () => this.restoring === attempt && active())
      await attempt.task
    } finally {
      if (this.restoring === attempt) {
        this.cancelRestore()
      }
    }
  }

  private async verifySaved(attempt: SessionRestore, active: () => boolean): Promise<void> {
    if (await loginBlocked(this.service.routerId) || !active()) {
      return
    }
    const saved = await readSession()
    if (!saved || !active()) {
      return
    }
    const value = await readManagement(this.service)
    const cookie = this.savedCookie(saved, value)
    if (!cookie || !active()) {
      return
    }
    const pin = await attempt.trust.prepare()
    if (pin || !active()) {
      return
    }
    // Until verification succeeds, a rejected probe must not invalidate normal login.
    const client = this.createClient(attempt.trust)
    attempt.client = client
    await client.prepare(value?.lanBasic)
    if (!active()) {
      return
    }
    const verified = await client.restore(cookie)
    if (!verified || !active()) {
      return
    }
    this.restoring = undefined
    this.trust = attempt.trust
    this.client = client
    this.session = verified
    this.hasSavedLogin = true
    this.persistent = true
  }

  private async prepare(token: number, explicit: boolean, web: boolean, pin?: PinInfo): Promise<AuthStep> {
    const blocked = await loginBlocked(this.service.routerId)
    this.check(token)
    if (blocked) {
      this.explicitOnly.add(this.service.routerId)
      if (!explicit) {
        return { state: 'login' }
      }
    }
    if (pin) {
      await eraseSession()
      this.check(token)
      await this.trust.accept(pin)
    } else {
      const info = await this.trust.prepare()
      this.check(token)
      if (info) {
        return { state: 'verify', pin: info }
      }
    }
    this.check(token)
    const value = await readManagement(this.service)
    this.check(token)
    this.hasSavedLogin = !!(value?.username && value.password)
    const saved = await readSession()
    this.check(token)
    const cookie = saved && !blocked ? this.savedCookie(saved, value) : undefined
    if (saved && !cookie) {
      await eraseSession()
      this.check(token)
    }
    this.client?.cancel()
    const client = this.createClient(this.trust)
    this.client = client
    this.fallback = false
    try {
      await client.prepare(this.channel === 'lan' ? value?.lanBasic : value?.wanBasic)
      this.check(token)
      if (cookie) {
        const verified = await client.restore(cookie)
        this.check(token)
        if (verified) {
          this.session = verified
          this.persistent = true
          return this.status()
        }
        await eraseSession()
        this.check(token)
      }
      if (value?.username && value.password) {
        return await this.signIn(token, value, false, true)
      }
      if (web && this.service.authType === 'custom_js') {
        this.fallback = true
        return this.status()
      }
      return { state: 'manual' }
    } catch (error) {
      this.check(token)
      if ((error as Error).message === WEB_ONLY) {
        this.fallback = true
        return this.status()
      }
      if (!cookie) {
        this.explicitOnly.add(this.service.routerId)
      }
      if ((error as Error).message === LOGIN_REJECTED) {
        return { state: 'manual', message: LOGIN_REJECTED }
      }
      throw error as Error
    }
  }

  async login(username: string, password: string, save: boolean): Promise<AuthStep> {
    this.check(this.generation)
    if (!username.trim() || !password || !this.client || this.session) {
      throw new Error('请重新打开管理登录并输入用户名和密码')
    }
    if (this.pending) {
      return this.pending
    }
    const value: Credential = { username, password, secret: '', customLoginJs: '' }
    return this.share(this.signIn(this.generation, value, save))
  }

  private async signIn(token: number, value: Credential, save: boolean, fromVault: boolean = false): Promise<AuthStep> {
    const client = this.client
    if (!client) {
      throw new Error(CANCELLED)
    }
    let next: LuciSession
    try {
      next = await client.login(value)
    } catch (error) {
      this.check(token)
      if ((error as Error).message === WEB_ONLY) {
        this.fallback = true
        return this.status()
      }
      await this.blockLogin()
      this.check(token)
      throw error as Error
    }
    this.check(token)
    let warning = ''
    if (save && !next.csrf) {
      warning = '无法核实管理账号，未保存凭据'
    } else if (save) {
      try {
        await saveManagementLogin(this.service, value.username, value.password, () => this.check(token))
      } catch {
        warning = '已登录，但保存凭据失败'
      }
      this.check(token)
      if (!warning) {
        this.hasSavedLogin = true
      }
    }
    this.persistent = !!next.csrf && (fromVault || (save && !warning))
    try {
      if (this.persistent) {
        await this.persistSession(token, next)
      }
      if (this.explicitOnly.has(this.service.routerId)) {
        await setLoginBlocked(this.service.routerId, false)
      }
    } catch {
      this.check(token)
      warning = warning || '已登录，但未能保存会话，下次需重新登录'
    }
    this.check(token)
    this.session = next
    this.explicitOnly.delete(this.service.routerId)
    const step = this.status()
    if (warning) {
      step.message = warning + (step.message ? `；${step.message}` : '')
    }
    return step
  }

  private async renew(expired: LuciSession): Promise<void> {
    if (this.renewal) {
      return this.renewal
    }
    if (expired !== this.session) {
      if (!this.session) {
        throw new Error(CANCELLED)
      }
      return
    }
    const token = this.generation
    const task = this.replaceExpired(expired, token)
    this.renewal = task
    try {
      await task
    } finally {
      if (this.renewal === task) {
        this.renewal = undefined
      }
    }
    // Observers query connected() synchronously. Publish only after the renewal gate opens.
    this.check(token)
    this.observer?.(true, '')
  }

  private async replaceExpired(expired: LuciSession, token: number): Promise<void> {
    try {
      this.check(token)
      if (this.awaitingConfirmation) {
        throw new Error('重新登录未生效，请登录')
      }
      const value = await readManagement(this.service)
      this.check(token)
      const client = this.client
      if (!client || !value?.username || !value.password || value.username !== expired.username) {
        throw new Error('会话已过期，请手动登录')
      }
      const next = await client.login(value)
      this.check(token)
      if (this.persistent && next.csrf) {
        await this.persistSession(token, next)
      } else if (this.persistent) {
        await eraseSession()
        this.check(token)
      }
      this.session = next
      this.awaitingConfirmation = true
    } catch (error) {
      if (token === this.generation) {
        this.invalidate('会话已过期，请重新登录')
      }
      throw error as Error
    }
  }

  async rpc(object: string, method: string, params: Object): Promise<Object> {
    const token = this.generation
    if (this.renewal) {
      await this.renewal
    }
    this.check(token)
    const client = this.client
    const current = this.session
    if (!client || !current?.csrf) {
      throw new Error(current || this.fallback ? INCOMPATIBLE : '请先登录管理账号')
    }
    const read = repeatable(object, method)
    try {
      const result = await client.rpc(current, object, method, params)
      this.check(token)
      if (current !== this.session) {
        throw new Error(CANCELLED)
      }
      this.awaitingConfirmation = false
      return result
    } catch (error) {
      this.check(token)
      if ((error as Error).message !== SESSION_EXPIRED) {
        throw error as Error
      }
      await this.renew(current)
      this.check(token)
      if (!read) {
        throw new Error('会话已更新，操作未重放，请先重新读取并核对结果')
      }
      const next = this.session
      if (!next?.csrf) {
        throw new Error(INCOMPATIBLE)
      }
      try {
        const result = await client.rpc(next, object, method, params)
        this.check(token)
        if (next !== this.session) {
          throw new Error(CANCELLED)
        }
        this.awaitingConfirmation = false
        return result
      } catch (retryError) {
        if (token === this.generation && next === this.session && (retryError as Error).message === SESSION_EXPIRED) {
          this.invalidate('重新登录未生效，请登录')
        }
        throw retryError as Error
      }
    }
  }

  async readStatus(href: string): Promise<rcp.Response> {
    const token = this.generation
    this.check(token)
    const client = this.client
    const current = this.session
    if (!client || !current || this.renewal) {
      throw new Error(CANCELLED)
    }
    const response = await client.readStatus(href, current)
    this.check(token)
    if (current !== this.session) {
      throw new Error(CANCELLED)
    }
    if (loginRequired(response)) {
      await this.renew(current)
      throw new Error(CANCELLED)
    }
    return response
  }

  openWeb(): void {
    this.check(this.generation)
    if (!this.client || this.renewal || (!this.session && !this.fallback)) {
      throw new Error(CANCELLED)
    }
    this.webOpen = true
    try {
      startLuciWeb(this.origin, this.session)
    } catch {
      this.closeWeb()
      throw new Error('无法初始化 LuCI 会话 Cookie')
    }
  }

  closeWeb(): void {
    if (this.webOpen) {
      this.webOpen = false
      try {
        clearLuciCookies(this.origin)
      } catch {
        console.warn('无法清除 LuCI 隐私模式 Cookie')
      }
    }
  }

  async allowWebCertificate(event: SslErrorEvent): Promise<boolean> {
    const token = this.generation
    return this.webOpen && await this.trust.allowWebCertificate(event) && this.webOpen && token === this.generation
  }

  async webBasic(): Promise<BasicPair | undefined> {
    const token = this.generation
    this.check(token)
    if (!this.webOpen || !this.client?.hasBasicAuth()) {
      return undefined
    }
    const value = await readManagement(this.service)
    this.check(token)
    return this.channel === 'lan' ? value?.lanBasic : value?.wanBasic
  }

  async webExpired(): Promise<void> {
    if (this.webOpen && this.foreground && this.session) {
      await this.renew(this.session)
    }
  }

  async webLoaded(loginForm: boolean, active: () => boolean): Promise<void> {
    const client = this.client
    const token = this.generation
    if (!this.webOpen || !this.foreground || !client || this.renewal) {
      return
    }
    const current = this.session
    if (current && !loginForm && !this.awaitingConfirmation) {
      return
    }
    // A DOM form alone isn't proof of expiry. Recheck the fixed endpoint without
    // submitting credentials. Likewise never use a web-only cookie directly for RPC.
    const cookie = current ?? (this.fallback && !loginForm ? webLoginCookie(this.origin) : undefined)
    if (!cookie) {
      return
    }
    const verified = await client.restore(cookie)
    if (!active() || !this.webOpen || token !== this.generation || current !== this.session || this.renewal) {
      return
    }
    if (current && !verified) {
      await this.renew(current)
    } else if (current && verified) {
      this.awaitingConfirmation = false
    } else if (!current && verified) {
      this.session = verified
      this.fallback = false
      this.explicitOnly.delete(this.service.routerId)
    }
  }

  async logout(browserHandled: boolean = false): Promise<void> {
    if (this.closed) {
      return
    }
    const client = this.client
    const current = this.session
    const blocked = this.blockLogin()
    this.client = undefined
    this.reset(!browserHandled && !!client && !!current)
    const token = this.generation
    this.observer?.(false, '已退出管理登录')
    try {
      await blocked
    } catch {
      client?.cancel()
      throw new Error('未能清除已保存的会话，请解锁设备后清理浏览数据')
    }
    if (client) {
      try {
        if (current && !browserHandled) {
          await client.logout(current)
        }
      } catch {
        if (token === this.generation) {
          this.observer?.(false, '已在本地退出，服务端注销失败')
        }
        throw new Error('已在本地退出，服务端注销失败')
      } finally {
        client.cancel()
      }
    }
  }
}

class OpenWrtAuthManager {
  private current?: ManagementAccess
  private explicitOnly: Set<string> = new Set<string>()
  private foreground: boolean = true

  access(service: ServiceEndpoint, channel: string): ManagementAccess {
    if (!this.foreground) {
      throw new Error(CANCELLED)
    }
    if (!this.current?.matches(service, channel)) {
      this.release()
      this.current = new ManagementAccess(service, channel, this.explicitOnly)
    }
    return this.current
  }

  existing(service: ServiceEndpoint, channel: string): ManagementAccess | undefined {
    return this.current?.matches(service, channel) && this.current.connected() ? this.current : undefined
  }

  async restoreExisting(service: ServiceEndpoint, channel: string,
    active: () => boolean): Promise<ManagementAccess | undefined> {
    if (!this.foreground || !active() || channel !== 'lan' || service.source !== 'core_luci' ||
      (this.current && !this.current.matches(service, channel))) {
      return undefined
    }
    if (!this.current) {
      this.current = new ManagementAccess(service, channel, this.explicitOnly)
    }
    const access = this.current
    if (access.connected()) {
      return access
    }
    const valid = (): boolean => this.foreground && this.current === access && active() && access.matches(service, channel)
    await access.restoreSaved(valid)
    return valid() && access.connected() ? access : undefined
  }

  setForeground(value: boolean): void {
    this.foreground = value
    this.current?.setForeground(value)
  }

  release(): void {
    this.current?.dispose()
    this.current = undefined
  }

  clear(): Promise<void> {
    this.release()
    return eraseSession()
  }
}

export const management = new OpenWrtAuthManager()
