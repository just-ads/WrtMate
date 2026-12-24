import { webview } from '@kit.ArkWeb'
import { rcp } from '@kit.RemoteCommunicationKit'
import { ScanSession } from '../network/ScanSession'

interface OpenClashStatus {
  cn_port?: string | number
  dase?: string
  default_dashboard?: string
  zashboard?: boolean
  metacubexd?: boolean
  yacd?: boolean
  dashboard?: boolean
}

export function selectDashboard(info: OpenClashStatus): string | undefined {
  const installed: string[] = []
  if (info.zashboard === true) installed.push('zashboard')
  if (info.metacubexd === true) installed.push('metacubexd')
  if (info.yacd === true) installed.push('yacd')
  if (info.dashboard === true) installed.push('dashboard')
  const preferred = typeof info.default_dashboard === 'string' ? info.default_dashboard.toLowerCase() : ''
  return installed.includes(preferred) ? preferred : installed[0]
}

async function query(origin: string, action: 'dashboard_type' | 'status', requests: ScanSession,
  active: () => boolean): Promise<OpenClashStatus | undefined> {
  try {
    if (requests.cancelled || !active()) {
      return undefined
    }
    const address = `${origin}/cgi-bin/luci/admin/services/openclash/${action}`
    const name = origin.startsWith('https:') ? 'sysauth_https' : 'sysauth_http'
    const cookies = webview.WebCookieManager.fetchCookieSync(address).split(';')
      .map((pair: string) => pair.trim())
      .filter((pair: string) => /^sysauth(?:_https?)?=[a-zA-Z0-9._~-]+$/.test(pair))
    const cookie = cookies.find((pair: string) => pair.startsWith(`${name}=`)) ??
      cookies.find((pair: string) => pair.startsWith('sysauth='))
    if (!cookie) {
      return undefined
    }
    const session = rcp.createSession({
      headers: { 'cookie': cookie },
      requestConfiguration: { transfer: { autoRedirect: false, timeout: { connectMs: 1800, transferMs: 3500 } } }
    })
    const abort = (): void => { session.cancel() }
    try {
      requests.track(abort)
      const response = await session.get(address)
      if (requests.cancelled || !active() || response.statusCode !== 200) {
        return undefined
      }
      const status = JSON.parse(response.toString() ?? '') as OpenClashStatus
      return status && typeof status === 'object' ? status : undefined
    } finally {
      requests.untrack(abort)
      session.close()
    }
  } catch {
    return undefined
  }
}

export interface Dashboard {
  name: string
  secret?: string
}

export async function openClashDashboard(origin: string, port: string, requests: ScanSession,
  active: () => boolean): Promise<Dashboard | undefined> {
  const info = await query(origin, 'dashboard_type', requests, active)
  const name = info ? selectDashboard(info) : undefined
  if (!name) {
    return undefined
  }
  if (name !== 'zashboard' && name !== 'metacubexd') {
    return { name }
  }
  const status = await query(origin, 'status', requests, active)
  if (!status || String(status.cn_port) !== port || typeof status.dase !== 'string' ||
    (typeof status.cn_port !== 'string' && typeof status.cn_port !== 'number')) {
    return { name }
  }
  return { name, secret: status.dase }
}
