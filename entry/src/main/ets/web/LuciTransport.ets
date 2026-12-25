import { url, util } from '@kit.ArkTS'
import { BusinessError } from '@kit.BasicServicesKit'
import { rcp } from '@kit.RemoteCommunicationKit'
import { BasicPair, Credential } from '../model/Types'
import { authTrace, traceCode } from './AuthTrace'
import { covers, headerValues, loginRequired, LUCI_PATH, LuciSession, managementUrl, parseLuciContext, responseSession,
  rpcResult, standardForm, validCookie, WEB_ONLY } from './LuciProtocol'

export { LuciSession, parseLuciContext, responseSession, SESSION_EXPIRED, WEB_ONLY } from './LuciProtocol'

interface RpcRequest {
  jsonrpc: string
  id: number
  method: string
  params: Object[]
}

function basicChallenge(response: rcp.Response): boolean {
  return response.statusCode === 401 && headerValues(response.headers, 'www-authenticate').some((value: string) => {
    const challenges = value.replace(/"(?:[^"\\]|\\.)*"/g, '""')
    return /(?:^|,)\s*Basic(?:\s|,|$)/i.test(challenges)
  })
}

function basicHeader(pair: BasicPair): string {
  if (!pair.username || !pair.password || /[:\x00-\x1f\x7f]/.test(pair.username) || /[\x00-\x1f\x7f]/.test(pair.password)) {
    throw new Error('当前通道的反代认证信息无效')
  }
  const bytes = util.TextEncoder.create().encodeInto(`${pair.username}:${pair.password}`)
  return `Basic ${new util.Base64Helper().encodeToStringSync(bytes)}`
}

function formBody(credential: Credential): string {
  if (!credential.username.trim() || !credential.password) {
    throw new Error('请输入 LuCI 用户名和密码')
  }
  try {
    return `luci_username=${encodeURIComponent(credential.username)}&luci_password=${encodeURIComponent(credential.password)}`
  } catch {
    throw new Error('LuCI 账号或密码格式无效')
  }
}

export const LOGIN_REJECTED = 'LuCI 登录失败，请检查用户名和密码'

export class LuciTransport {
  private readonly invalidated: (message: string) => void
  private readonly origin: string
  private readonly entry: string
  private readonly security: rcp.SecurityConfiguration
  private readonly active: Set<rcp.Session> = new Set<rcp.Session>()
  private cancelled: boolean = false
  private ready: boolean = false
  private form: boolean = false
  private authorization: string = ''
  private sequence: number = 0

  constructor(origin: string, entry: string, security: rcp.SecurityConfiguration, invalidated: (message: string) => void) {
    if (entry !== origin + LUCI_PATH || !managementUrl(origin, entry) || security.serverAuthentication) {
      throw new Error('管理目标或认证配置无效')
    }
    this.origin = origin
    this.entry = entry
    this.security = security
    this.invalidated = invalidated
  }

  hasBasicAuth(): boolean {
    return !this.cancelled && this.ready && this.authorization.length > 0
  }

  cancel(): void {
    this.cancelled = true
    this.ready = false
    this.authorization = ''
    this.active.forEach((request: rcp.Session) => request.cancel())
  }

  private statusUrl(href: string): boolean {
    return href === `${this.entry}istore/system/status/` || href === `${this.entry}admin/services/openclash/status` ||
      href === `${this.entry}admin/services/openclash/dashboard_type`
  }

  async readStatus(href: string, session: LuciSession): Promise<rcp.Response> {
    this.checkReady()
    if (!this.statusUrl(href)) {
      throw new Error('状态查询超出核准范围')
    }
    return this.send(href, 'GET', '', undefined, session)
  }

  // One RCP session per exchange: no cookie repository, HTTP authentication handler,
  // redirects, or repeat submission. The security policy applies to every connection.
  private async send(href: string, method: string, contentType: string = '', body?: string,
    cookie?: LuciSession, authorization: string = this.authorization): Promise<rcp.Response> {
    const luci = (href === this.entry && (method === 'GET' || method === 'POST')) ||
      (method === 'GET' && (href === `${this.entry}admin/logout` || this.statusUrl(href)))
    const rpc = href === `${this.origin}/ubus/` && method === 'POST'
    if (this.cancelled || (!luci && !rpc) || /[\x00-\x1f\x7f]/.test(contentType)) {
      throw new Error('管理请求已取消或超出核准范围')
    }
    const headers: rcp.RequestHeaders = { 'cache-control': 'no-store', 'accept-encoding': 'identity' }
    if (authorization) {
      headers.authorization = authorization
    }
    if (contentType) {
      headers['content-type'] = contentType
    }
    if (cookie && luci) {
      if (!validCookie(cookie, this.origin.startsWith('https:'))) {
        throw new Error('LuCI 会话作用域不匹配')
      }
      if (covers(cookie.path, url.URL.parseURL(href).pathname)) {
        headers.cookie = `${cookie.name}=${cookie.sid}`
      }
    }
    let request: rcp.Session | undefined = undefined
    try {
      request = rcp.createSession({ requestConfiguration: {
        security: this.security,
        transfer: { autoRedirect: false, timeout: { connectMs: 3500, transferMs: 15000 } }
      } })
      this.active.add(request)
      const response = await request.fetch(new rcp.Request(href, method, headers, body))
      if (luci) {
        authTrace(`luci post=${method === 'POST'} sessionSent=${!!headers.cookie} http=${response.statusCode}`)
      }
      if (this.cancelled) {
        throw new Error('管理请求已取消')
      }
      if (response.statusCode === 401 && this.ready) {
        this.invalidated('目标拒绝认证，请检查当前通道的认证配置')
        throw new Error('管理认证失败')
      }
      return response
    } catch (error) {
      authTrace(`transport failure cancelled=${this.cancelled} code=${traceCode((error as BusinessError)?.code)}`)
      if (this.cancelled) {
        throw new Error('管理请求已取消')
      }
      const code = (error as BusinessError).code
      if (code === 1007900060 || code === 1007900035) {
        this.invalidated('管理目标证书核验或安全连接失败，请重新核验')
        throw new Error('管理目标证书核验或安全连接失败')
      }
      throw new Error(code === 1007900028 ? '管理请求超时' : '管理连接失败，请检查网络和目标安全设置')
    } finally {
      if (request) {
        this.active.delete(request)
        request.close()
      }
    }
  }

  async prepare(basic?: BasicPair): Promise<void> {
    this.ready = false
    this.form = false
    this.authorization = ''
    let response = await this.send(this.entry, 'GET')
    let authorization = ''
    if (basicChallenge(response)) {
      if (!basic) {
        throw new Error('请先配置当前通道的反代 Basic Auth')
      }
      authorization = basicHeader(basic)
      response = await this.send(this.entry, 'GET', '', undefined, undefined, authorization)
    }
    const status = response.statusCode
    if (status === 401) {
      throw new Error('反代认证失败，请检查当前通道的认证信息')
    }
    if (status !== 200 && status !== 403) {
      throw new Error('LuCI 入口不可用或发生跳转')
    }
    const form = standardForm(response.toString() ?? '', this.entry)
    // Stock LuCI returns 403 for its anonymous login form; a bare 403 is not a challenge.
    if (status === 403 && !form && !loginRequired(response)) {
      throw new Error('当前通道无权访问 LuCI')
    }
    this.authorization = authorization
    this.ready = true
    this.form = form
    if (!form) {
      throw new Error(WEB_ONLY)
    }
  }

  private checkReady(): void {
    if (this.cancelled || !this.ready) {
      throw new Error('管理连接尚未通过校验或已取消')
    }
  }

  // Rebuild CSRF only from the authenticated LuCI document, never from local storage.
  async restore(cookie: LuciSession): Promise<LuciSession | undefined> {
    this.checkReady()
    const page = await this.send(this.entry, 'GET', '', undefined, cookie)
    if (loginRequired(page)) {
      return undefined
    }
    if (page.statusCode !== 200) {
      throw new Error('无法验证管理会话，请检查访问权限和管理入口')
    }
    const html = page.toString() ?? ''
    if (standardForm(html, this.entry)) {
      return undefined
    }
    const next = responseSession(page, this.entry, cookie.username)
    const verified = parseLuciContext(html, cookie)
    if (!verified.csrf || (next && (next.sid !== cookie.sid || next.name !== cookie.name || next.path !== cookie.path))) {
      throw new Error('LuCI 会话信息不匹配，未提交登录凭据')
    }
    return verified
  }

  async login(credential: Credential): Promise<LuciSession> {
    this.checkReady()
    if (!this.form) {
      throw new Error(WEB_ONLY)
    }
    const response = await this.send(this.entry, 'POST', 'application/x-www-form-urlencoded', formBody(credential))
    const html = response.statusCode === 200 || response.statusCode === 403 ? response.toString() ?? '' : ''
    if (loginRequired(response) || standardForm(html, this.entry)) {
      throw new Error(LOGIN_REJECTED)
    }
    const cookie = responseSession(response, this.entry, credential.username)
    if (!cookie || ![200, 302, 303].includes(response.statusCode)) {
      throw new Error('LuCI 登录失败，请检查账号、密码和目标认证设置')
    }
    if (/\bnew\s+LuCI\s*\(/.test(html)) {
      return parseLuciContext(html, cookie)
    }
    // A successful login often returns 302. Verify at the configured entry, never follow Location.
    const page = await this.send(this.entry, 'GET', '', undefined, cookie)
    const document = page.statusCode === 200 ? page.toString() ?? '' : ''
    if (page.statusCode !== 200 || !document.trim() || loginRequired(page) || standardForm(document, this.entry)) {
      throw new Error('LuCI 未确认管理登录，请检查账号和认证设置')
    }
    const next = responseSession(page, this.entry, credential.username)
    return parseLuciContext(document, next ?? cookie)
  }

  async rpc(session: LuciSession, object: string, method: string, params: Object): Promise<Object> {
    this.checkReady()
    if (!session.csrf || !validCookie(session, this.origin.startsWith('https:')) || !/^[\da-f]{32}$/i.test(session.sid)) {
      throw new Error('无法确认原生管理会话，请使用 LuCI 网页')
    }
    if (!/^[\w-][\w.-]*$/.test(object) || !/^[\w-]+$/.test(method) || (object === 'session' && method !== 'access') ||
      !params || typeof params !== 'object' || Array.isArray(params) || Object.keys(params).includes('ubus_rpc_session')) {
      throw new Error('不支持此管理调用或会话参数')
    }
    const id = ++this.sequence
    const call: RpcRequest = { jsonrpc: '2.0', id, method: 'call', params: [session.sid, object, method, params] }
    let body: string
    try {
      body = JSON.stringify(call)
    } catch {
      throw new Error('管理请求参数无法编码')
    }
    const response = await this.send(`${this.origin}/ubus/`, 'POST', 'application/json', body)
    authTrace(`rpc id=${id} method=${object}.${method} http=${response.statusCode}`)
    return rpcResult(response, id)
  }

  async logout(session: LuciSession): Promise<void> {
    this.checkReady()
    const authorization = this.authorization
    this.cancel()
    const logout = new LuciTransport(this.origin, this.entry, this.security, this.invalidated)
    const response = await logout.send(`${this.entry}admin/logout`, 'GET', '', undefined, session, authorization)
    const status = response.statusCode
    const cleared = headerValues(response.headers, 'set-cookie').some((line: string) => {
      const pair = line.split(';')[0].trim()
      return pair === `${session.name}=` || (pair.startsWith(`${session.name}=`) && /;\s*max-age=0(?:;|$)/i.test(line))
    })
    if (!loginRequired(response) && status !== 204 && !(status >= 200 && status < 400 && cleared)) {
      throw new Error('未能确认 LuCI 服务端注销')
    }
  }
}
