import { url } from '@kit.ArkTS'
import { webview, WebNetErrorList } from '@kit.ArkWeb'
import { BusinessError } from '@kit.BasicServicesKit'
import { rcp } from '@kit.RemoteCommunicationKit'
import { authTrace, traceCode } from './AuthTrace'

export type WebFetch = (href: string, method: string, contentType: string,
  body: ArrayBuffer | undefined) => Promise<rcp.Response>

const LUCI = '/cgi-bin/luci'
const MAX_UPLOAD = 32 * 1024 * 1024

function trustedPath(origin: string, href: string): string {
  // Check the original spelling before URL parsing can collapse dot segments or empty userinfo.
  const parts = /^(https?:\/\/[^/?#@%]+)(\/[^?#]*)/i.exec(href)
  if (!parts || /[\\\s\x00-\x1f\x7f]/.test(href)) {
    return ''
  }
  const authority = parts[1].toLowerCase()
  const defaultPort = origin.startsWith('https:') ? ':443' : ':80'
  if (authority !== origin && authority !== origin + defaultPort) {
    return ''
  }
  const path = parts[2]
  if (path.includes('%') || path.includes('//') || /\/\.{1,2}(?:\/|;|$)/.test(path)) {
    return ''
  }
  try {
    const target = url.URL.parseURL(href)
    return target.origin === origin && !target.username && !target.password && target.pathname === path ? path : ''
  } catch {
    return '' // Invalid URLs never reach the transport.
  }
}

function luciPath(path: string): boolean {
  return path === LUCI || path.startsWith(`${LUCI}/`)
}

export function managementUrl(origin: string, href: string): boolean {
  return luciPath(trustedPath(origin, href))
}

export function allowedRequest(origin: string, href: string, method: string): boolean {
  const path = trustedPath(origin, href)
  const read = method === 'GET' || method === 'HEAD'
  if (luciPath(path)) {
    return read || method === 'POST'
  }
  // LuCI annotates batched POSTs with a semicolon-separated list of RPC names.
  return (read && path.startsWith('/luci-static/')) ||
    (method === 'POST' && /^\/ubus\/(?:[\w-][\w.-]*(?:;[\w-][\w.-]*)*)?$/.test(path))
}

function permitted(request: webview.WebSchemeHandlerRequest, origin: string, href: string, method: string): boolean {
  if (!allowedRequest(origin, href, method)) {
    return false
  }
  const type = request.getRequestResourceType()
  if (request.isMainFrame() || type === webview.WebResourceType.MAIN_FRAME || type === webview.WebResourceType.SUB_FRAME) {
    return managementUrl(origin, href)
  }
  const frame = request.getFrameUrl()
  if (frame && !managementUrl(origin, frame)) {
    return false
  }
  return type !== webview.WebResourceType.SERVICE_WORKER && type !== webview.WebResourceType.SHARED_WORKER &&
    type !== webview.WebResourceType.WORKER && type !== webview.WebResourceType.PREFETCH &&
    type !== webview.WebResourceType.PING && type !== webview.WebResourceType.CSP_REPORT
}

function requestType(request: webview.WebSchemeHandlerRequest): string {
  const types = request.getHeader().filter((item: webview.WebHeader) => item.headerKey.toLowerCase() === 'content-type')
  if (types.length > 1 || (types.length === 1 && /[\x00-\x1f\x7f]/.test(types[0].headerValue))) {
    throw new Error('无效的请求类型')
  }
  return types.length === 1 ? types[0].headerValue : ''
}

async function readBody(stream: webview.WebHttpBodyStream, active: () => boolean): Promise<ArrayBuffer> {
  await stream.initialize()
  const size = stream.getSize()
  if (size < 0 || size > MAX_UPLOAD) {
    throw new Error('上传大小超出限制')
  }
  const chunks: ArrayBuffer[] = []
  let length = 0
  while (active() && !stream.isEof()) {
    const chunk = await stream.read(64 * 1024)
    length += chunk.byteLength
    if (length > MAX_UPLOAD || (!chunk.byteLength && !stream.isEof())) {
      throw new Error('无法读取完整请求')
    }
    chunks.push(chunk)
  }
  if (!active() || (!stream.isChunked() && length !== size)) {
    throw new Error('请求已取消或内容不完整')
  }
  const data = new Uint8Array(length)
  let offset = 0
  for (const chunk of chunks) {
    data.set(new Uint8Array(chunk), offset)
    offset += chunk.byteLength
  }
  return data.buffer
}

function responseHeader(headers: rcp.ResponseHeaders, name: string): string {
  const values: string[] = []
  for (const key of Object.keys(headers)) {
    if (key.toLowerCase() === name) {
      const value = headers[key]
      if (value !== undefined) {
        values.push(typeof value === 'string' ? value : value.join(', '))
      }
    }
  }
  const result = values.join(', ')
  if (/[\r\n\x00]/.test(result)) {
    throw new Error('无效的响应头')
  }
  return result
}

function webResponse(origin: string, response: rcp.Response): webview.WebSchemeHandlerResponse {
  const headers = response.headers
  const type = responseHeader(headers, 'content-type') || 'application/octet-stream'
  const result = new webview.WebSchemeHandlerResponse()
  // ArkWeb treats setUrl as a redirect target, even when it equals the original request URL.
  result.setStatus(response.statusCode)
  result.setMimeType(type.split(';')[0].trim())
  const charset = /;\s*charset\s*=\s*["']?([\w.-]+)/i.exec(type)
  if (charset) {
    result.setEncoding(charset[1])
  }
  // No cookies, challenges, redirects, preloads, or wire framing from the upstream response.
  result.setHeaderByName('Content-Type', type, true)
  result.setHeaderByName('Cache-Control', 'no-store', true)
  result.setHeaderByName('Referrer-Policy', 'no-referrer', true)
  result.setHeaderByName('X-DNS-Prefetch-Control', 'off', true)
  for (const name of ['content-disposition', 'x-content-type-options', 'x-frame-options', 'permissions-policy',
    'x-luci-login-required', 'x-luci-auth-required']) {
    const value = responseHeader(headers, name)
    if (value) {
      result.setHeaderByName(name, value, true)
    }
  }
  // Keep upstream restrictions as an independent policy. LuCI loads modules using Function().
  const upstream = responseHeader(headers, 'content-security-policy')
  const policy = `default-src 'self'; connect-src ${origin}; script-src 'self' 'unsafe-inline' 'unsafe-eval'; ` +
    `style-src 'self' 'unsafe-inline'; img-src 'self' data: blob:; font-src 'self' data:; ` +
    `object-src 'none'; worker-src 'none'; base-uri 'self'; form-action 'self'; frame-ancestors 'self'`
  result.setHeaderByName('Content-Security-Policy', upstream ? `${policy}, ${upstream}` : policy, true)
  return result
}

function rejectRequest(handler: webview.WebResourceHandler, code: WebNetErrorList): void {
  try {
    handler.didFail(code)
  } catch (error) {
    // ArkWeb may already have discarded the handler during navigation.
    if ((error as BusinessError).code !== 17100021) {
      console.warn('无法结束 LuCI 网页请求')
    }
  }
}

async function serve(request: webview.WebSchemeHandlerRequest, handler: webview.WebResourceHandler, origin: string,
  send: WebFetch, active: () => boolean, failed: (message: string) => void): Promise<void> {
  let main = false
  let stage = 'request'
  let message = '无法读取 LuCI 网页请求'
  try {
    if (!active()) {
      rejectRequest(handler, WebNetErrorList.ERR_ABORTED)
      return
    }
    main = request.isMainFrame()
    if (main) {
      authTrace('bridge main start')
    }
    const href = request.getRequestUrl().split('#')[0]
    const method = request.getRequestMethod()
    if (!permitted(request, origin, href, method)) {
      if (main) {
        authTrace('bridge main blocked')
      }
      rejectRequest(handler, WebNetErrorList.ERR_BLOCKED_BY_CLIENT)
      if (main && active()) {
        failed('已阻止访问未核准的 LuCI 地址')
      }
      return
    }
    stage = 'headers'
    const contentType = requestType(request)
    stage = 'body'
    const stream = request.getHttpBodyStream()
    if (stream && method !== 'POST') {
      throw new Error('只允许 POST 携带请求体')
    }
    const body = stream ? await readBody(stream, active) : undefined
    if (!active()) {
      rejectRequest(handler, WebNetErrorList.ERR_ABORTED)
      return
    }
    message = 'LuCI 网页请求失败，未自动重试'
    stage = 'send'
    const response = await send(href, method, contentType, body)
    if (main) {
      authTrace(`bridge main http=${response.statusCode} active=${active()}`)
    }
    if (!active()) {
      rejectRequest(handler, WebNetErrorList.ERR_ABORTED)
      return
    }
    const status = response.statusCode
    stage = 'redirect'
    if ((status >= 300 && status < 400) ||
      (response.effectiveUrl && response.effectiveUrl.href !== url.URL.parseURL(href).href)) {
      message = '已阻止 LuCI 重定向，请重新打开管理页面'
      throw new Error(message)
    }
    // The transport requests identity. Never guess whether a compressed payload was decoded by RCP.
    stage = 'encoding'
    const coding = responseHeader(response.headers, 'content-encoding').trim().toLowerCase()
    if (coding && coding !== 'identity') {
      message = 'LuCI 返回了不支持的压缩内容'
      throw new Error(message)
    }
    stage = 'response'
    handler.didReceiveResponse(webResponse(origin, response))
    stage = 'data'
    if (method !== 'HEAD' && status !== 204 && status !== 205 && response.body && response.body.byteLength) {
      handler.didReceiveResponseBody(response.body)
    }
    stage = 'finish'
    handler.didFinish()
    if (main) {
      authTrace('bridge main finished')
    }
  } catch (error) {
    authTrace(`bridge failure main=${main} stage=${stage} active=${active()} code=${traceCode((error as BusinessError)?.code)}`)
    rejectRequest(handler, active() ? WebNetErrorList.ERR_FAILED : WebNetErrorList.ERR_ABORTED)
    if (main && active() && (error as BusinessError).code !== 17100021) {
      failed(message)
    }
  }
}

export function installBridge(controller: webview.WebviewController, origin: string, send: WebFetch,
  active: () => boolean, failed: (message: string) => void): void {
  const bridge = new webview.WebSchemeHandler()
  const stopped = new WeakSet<webview.WebSchemeHandlerRequest>()
  bridge.onRequestStop((request: webview.WebSchemeHandlerRequest) => {
    stopped.add(request)
  })
  bridge.onRequestStart((request, handler) => {
    serve(request, handler, origin, send, () => active() && !stopped.has(request), failed)
    return true
  })
  // Propagate registration failures: the caller must not load a page with only one scheme covered.
  controller.setWebSchemeHandler('http', bridge)
  controller.setWebSchemeHandler('https', bridge)
}
