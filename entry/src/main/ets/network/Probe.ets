import { BusinessError } from '@kit.BasicServicesKit'
import { rcp } from '@kit.RemoteCommunicationKit'
import { Credential } from '../model/Types'
import { ScanSession } from './ScanSession'

export interface ProbeResult {
  kind: 'http' | 'certificate' | 'protocol' | 'offline' | 'failed'
  ms: number
  message: string
  challenge: boolean
}

export const BASIC_REJECTED = '已连接，认证失败'
export const BASIC_FORBIDDEN = '已连接，无访问权限'

function hasBasicChallenge(headers: rcp.ResponseHeaders): boolean {
  const values = headers['www-authenticate'] ?? headers['WWW-Authenticate']
  if (!values) {
    return false
  }
  const challenges = typeof values === 'string' ? [values] : values
  return challenges.some((value: string) => {
    // Commas inside a quoted realm do not start another challenge.
    return /(?:^|,)\s*Basic(?:\s|,|$)/i.test(value.replace(/"(?:[^"\\]|\\.)*"/g, '""'))
  })
}

function httpMessage(status: number, authenticated: boolean): string {
  if (status === 401) {
    return authenticated ? BASIC_REJECTED : '已连接，需要认证'
  }
  if (status === 403) {
    return BASIC_FORBIDDEN
  }
  return status >= 400 ? `已连接，HTTP ${status}` : '已连接'
}

// A redirect already proves reachability. Never probe the destination or forward credentials.
async function request(address: string, timeout: number, basic: boolean, scan: ScanSession,
  credential?: Credential): Promise<ProbeResult> {
  if (scan.cancelled) {
    return { kind: 'failed', ms: 0, message: '已取消', challenge: false }
  }
  let receivedHeaders = false
  const config: rcp.Configuration = {
    tracing: { httpEventsHandler: { onHeaderReceive: () => { receivedHeaders = true } } },
    transfer: { autoRedirect: false, timeout: { connectMs: timeout, transferMs: basic ? 5000 : timeout } }
  }
  if (credential) {
    config.security = { serverAuthentication: {
      authenticationType: 'basic', credential: { username: credential.username, password: credential.password }
    } }
  }
  const start = Date.now()
  let session: rcp.Session | undefined = undefined
  const abort = (): void => { session?.cancel() }
  try {
    session = rcp.createSession({ requestConfiguration: config })
    scan.track(abort)
    // Some services exempt HEAD from Basic authentication.
    const response = basic ? await session.get(address, (_data: ArrayBuffer): void => {}) : await session.head(address)
    const status = response.statusCode
    return { kind: 'http', ms: Date.now() - start, message: httpMessage(status, !!credential),
      challenge: basic && !credential && status === 401 && hasBasicChallenge(response.headers) }
  } catch (error) {
    const ms = Date.now() - start
    const code = (error as BusinessError).code
    if (receivedHeaders) {
      return { kind: 'protocol', ms, message: '已连接，响应异常', challenge: false }
    }
    switch (code) {
      case 1007900060:
        return { kind: 'certificate', ms, message: '已连接，证书错误', challenge: false }
      case 1007900008: // Invalid server reply
      case 1007900016: // HTTP/2 framing error
      case 1007900018: // Partial response
      case 1007900035: // TLS handshake failure
      case 1007900052: // Empty server reply
      case 1007900991: // Invalid response
        return { kind: 'protocol', ms, message: '已连接，协议错误', challenge: false }
      case 1007900094:
        return { kind: 'protocol', ms, message: BASIC_REJECTED, challenge: false }
      case 1007900005: // Proxy or host lookup failed
      case 1007900006:
      case 1007900007: // Connection failed
      case 1007900028: // Timeout before any response
      case 1007900055: // Send/receive failure before any response
      case 1007900056:
      case 1007900986: // Cellular link unavailable
        return { kind: 'offline', ms, message: '无法连接', challenge: false }
      default:
        // A local request error is not evidence that another address should be contacted.
        return { kind: 'failed', ms, message: '无法连接', challenge: false }
    }
  } finally {
    scan.untrack(abort)
    session?.close()
  }
}

export function probe(target: string, timeout: number, scan: ScanSession): Promise<ProbeResult> {
  return request(target, timeout, false, scan)
}

export function probeBasic(address: string, scan: ScanSession, credential?: Credential): Promise<ProbeResult> {
  return request(address, 3000, true, scan, credential)
}
