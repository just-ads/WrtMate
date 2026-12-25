import { url } from '@kit.ArkTS'
import { rcp } from '@kit.RemoteCommunicationKit'
import { authTrace, traceCode } from './AuthTrace'

export interface LuciSession {
  name: string
  sid: string
  path: string
  csrf: string
  username: string
}

export const SESSION_EXPIRED = 'LuCI 管理会话已过期'
export const WEB_ONLY = '此固件不支持标准 LuCI 表单，请通过网页手动登录'
export const LUCI_PATH = '/cgi-bin/luci/'

export function managementUrl(origin: string, href: string): boolean {
  // Check the original spelling before URL parsing can collapse dot segments or empty userinfo.
  const parts = /^(https?:\/\/[^/?#@%]+)(\/[^?#]*)/i.exec(href)
  if (!parts || /[\\\s\x00-\x1f\x7f]/.test(href)) {
    return false
  }
  const authority = parts[1].toLowerCase()
  const defaultPort = origin.startsWith('https:') ? ':443' : ':80'
  if (authority !== origin && authority !== origin + defaultPort) {
    return false
  }
  const path = parts[2]
  if (path.includes('%') || path.includes('//') || /\/\.{1,2}(?:\/|;|$)/.test(path) ||
    (path !== LUCI_PATH.slice(0, -1) && !path.startsWith(LUCI_PATH))) {
    return false
  }
  try {
    const target = url.URL.parseURL(href)
    return target.origin === origin && !target.username && !target.password && target.pathname === path
  } catch {
    return false // Reject malformed management URLs.
  }
}

export function headerValues(headers: rcp.ResponseHeaders, name: string): string[] {
  const result: string[] = []
  for (const key of Object.keys(headers)) {
    const value = headers[key]
    if (key.toLowerCase() === name && value) {
      if (typeof value === 'string') {
        result.push(value)
      } else {
        result.push(...value)
      }
    }
  }
  return result
}

export function loginRequired(response: rcp.Response): boolean {
  return (response.statusCode === 403 || response.statusCode === 200) &&
    headerValues(response.headers, 'x-luci-login-required').some((value: string) => /^(yes|true|1)$/i.test(value.trim()))
}

export function standardForm(html: string, entry: string): boolean {
  const forms = html.match(/<form\b[^>]*>[\s\S]*?<\/form\s*>/gi)
  if (!forms) {
    return false
  }
  for (const form of forms) {
    const tag = form.slice(0, form.indexOf('>') + 1)
    const action = /\saction\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))/i.exec(tag)
    const target = action ? action[1] || action[2] || action[3] || '' : ''
    if ((!target || target === LUCI_PATH || target === entry || target === LUCI_PATH.slice(0, -1)) &&
      /\smethod\s*=\s*["']?post["']?(?:\s|>)/i.test(tag) &&
      /<input\b[^>]*\sname\s*=\s*["']?luci_username["']?(?:\s|\/?>)/i.test(form) &&
      /<input\b[^>]*\sname\s*=\s*["']?luci_password["']?(?:\s|\/?>)/i.test(form)) {
      return true
    }
  }
  return false
}

export function covers(path: string, requestPath: string): boolean {
  return path.startsWith('/') && (requestPath === path || requestPath.startsWith(path.endsWith('/') ? path : `${path}/`))
}

export function validCookie(cookie: LuciSession, secure: boolean): boolean {
  return (cookie.name === 'sysauth' || cookie.name === (secure ? 'sysauth_https' : 'sysauth_http')) &&
    /^[a-zA-Z0-9._~-]{1,256}$/.test(cookie.sid) && !/^0+$/.test(cookie.sid) && covers(cookie.path, LUCI_PATH)
}

// Never import a parent-domain cookie, nor widen a missing Path to the whole origin.
function parseCookie(raw: string, target: url.URL, username: string): LuciSession | undefined {
  const fields = raw.split(';')
  const pair = /^\s*(sysauth(?:_https?)?)=([^;]*)$/.exec(fields[0].trim())
  if (!pair) {
    return undefined
  }
  let path = target.pathname.slice(0, target.pathname.lastIndexOf('/'))
  let maxAge = ''
  let expires = ''
  const secure = target.protocol === 'https:'
  for (let i = 1; i < fields.length; i++) {
    const attribute = fields[i].trim()
    const split = attribute.indexOf('=')
    const key = (split === -1 ? attribute : attribute.slice(0, split)).trim().toLowerCase()
    const value = split === -1 ? '' : attribute.slice(split + 1).trim()
    if ((key === 'secure' && !secure) ||
      (key === 'domain' && value.toLowerCase().replace(/^\./, '') !== target.hostname.toLowerCase())) {
      return undefined
    }
    if (key === 'path') {
      path = value
    } else if (key === 'max-age') {
      maxAge = value
    } else if (key === 'expires') {
      expires = value
    }
  }
  if (maxAge ? !/^\d+$/.test(maxAge) || Number(maxAge) <= 0 : expires && !(Date.parse(expires) > Date.now())) {
    return undefined
  }
  const cookie: LuciSession = { name: pair[1], sid: pair[2], path, csrf: '', username }
  return validCookie(cookie, secure) ? cookie : undefined
}

export function responseSession(response: rcp.Response, entry: string, username: string): LuciSession | undefined {
  const status = response.statusCode
  if (status < 200 || (status >= 300 && ![301, 302, 303, 307, 308].includes(status)) || loginRequired(response)) {
    return undefined
  }
  const target = response.request.url
  if (target.origin + LUCI_PATH !== entry || target.username || target.password ||
    !covers(LUCI_PATH.slice(0, -1), target.pathname)) {
    return undefined
  }
  let found: LuciSession | undefined = undefined
  for (const header of headerValues(response.headers, 'set-cookie')) {
    // Some stacks combine Set-Cookie lines. Do not split inside an Expires date.
    for (const raw of header.split(/,(?=\s*[^\s;,=]+=)/)) {
      const cookie = parseCookie(raw, target, username)
      if (cookie) {
        if (found && (found.sid !== cookie.sid || found.name !== cookie.name || found.path !== cookie.path)) {
          return undefined
        }
        found = cookie
      }
    }
  }
  return found
}

interface Bootstrap {
  sessionid?: string
  token?: string
  username?: string
  ubuspath?: string
}

// Only the JSON argument of a single LuCI bootstrap is evidence. Never run page code
// or piece a session together from independent strings in the document.
export function parseLuciContext(html: string, cookie: LuciSession): LuciSession {
  const result: LuciSession = { name: cookie.name, sid: cookie.sid, path: cookie.path, csrf: '', username: cookie.username }
  const call = /\bnew\s+LuCI\s*\(\s*(\{[\s\S]*?\})\s*\)/g
  const match = call.exec(html)
  if (!match || call.exec(html) || !/^[\da-f]{32}$/i.test(cookie.sid) || /^0+$/.test(cookie.sid)) {
    return result
  }
  let context: Bootstrap
  try {
    context = JSON.parse(match[1]) as Bootstrap
  } catch {
    return result // Unsupported templates remain usable via the web session only.
  }
  if (context.sessionid === cookie.sid && typeof context.token === 'string' &&
    /^[a-zA-Z0-9._~-]{16,128}$/.test(context.token) && (!cookie.csrf || cookie.csrf === context.token) &&
    (context.ubuspath === undefined || context.ubuspath === '/ubus/' || context.ubuspath === '/ubus') &&
    (context.username === undefined || !cookie.username || context.username === cookie.username)) {
    result.csrf = context.token
  }
  return result
}

interface RpcError {
  code: number
}

interface RpcReply {
  jsonrpc: string
  id: number
  result?: Object[]
  error?: RpcError
}

// Only a method-level refusal or missing capability permits another read path.
export const RPC_UNSUPPORTED = '版本不支持'

export function rpcMessage(reason: string, prefix: string): string {
  return reason === RPC_UNSUPPORTED ? reason : prefix + reason
}

export function checkCommandAccess(code: number | undefined): void {
  // Command not executable / not found. Other exit codes depend on the command.
  if (code === 126 || code === 127) {
    throw new Error(RPC_UNSUPPORTED)
  }
}

// Only typed RPC failures trigger capability fallback, never the display text.
export class RpcUnavailableError extends Error {
  readonly denied: boolean

  constructor(denied: boolean) {
    super(RPC_UNSUPPORTED)
    this.denied = denied
  }
}

export function isRpcUnavailable(error: Error): boolean {
  return error instanceof RpcUnavailableError
}

export function rpcResult(response: rcp.Response, id: number): Object {
  if (loginRequired(response)) {
    authTrace(`rpc id=${id} login-required`)
    throw new Error(SESSION_EXPIRED)
  }
  if (response.statusCode === 401) {
    throw new Error('管理接口认证失败或无访问权限')
  }
  if (response.statusCode === 403 || response.statusCode === 404 || response.statusCode === 405) {
    throw new Error(RPC_UNSUPPORTED)
  }
  if (response.statusCode !== 200) {
    throw new Error('管理接口响应异常或发生跳转')
  }
  const reply = response.toJSON() as RpcReply | null
  if (!reply || reply.jsonrpc !== '2.0' || reply.id !== id) {
    throw new Error('管理接口响应格式不兼容')
  }
  const data = reply.result
  const code = data && Array.isArray(data) ? data[0] : undefined
  if (reply.error || code !== 0) {
    authTrace(`rpc id=${id} jsonError=${traceCode(reply.error?.code)} ubus=${traceCode(code)}`)
  }
  if (reply.error && data !== undefined) {
    throw new Error('管理接口响应格式不兼容')
  }
  if (reply.error?.code === -32002 || code === 6) {
    throw new RpcUnavailableError(true)
  }
  if (reply.error?.code === -32000 || reply.error?.code === -32601 || code === 3 || code === 4 || code === 8) {
    throw new RpcUnavailableError(false)
  }
  if (reply.error || !data || code !== 0) {
    throw new Error('管理接口调用失败')
  }
  authTrace(`rpc id=${id} ubus=0`)
  if (data.length === 1) {
    const empty: Record<string, Object> = {}
    return empty
  }
  if (data[1] === null || typeof data[1] !== 'object') {
    throw new Error('管理接口返回数据异常')
  }
  return data[1]
}
