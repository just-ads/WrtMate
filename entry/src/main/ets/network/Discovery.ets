import { http } from '@kit.NetworkKit'
import { address, newService, RouterProfile, ServiceEndpoint, SettingsData, withPort } from '../model/Types'
import { probe } from './Probe'
import { ScanSession } from './ScanSession'

export interface DiscoveryResult {
  cards: ServiceEndpoint[]
  online: string[]
}

function builtin(router: RouterProfile, mihomo: boolean): ServiceEndpoint {
  const service = newService(router.id, false)
  service.builtinType = mihomo ? 'mihomo' : 'lucky'
  service.id = `${router.id}_${service.builtinType}`
  service.source = 'auto_discovered'
  service.iconKey = service.builtinType
  service.name = mihomo ? 'Mihomo 面板' : 'Lucky 后台'
  service.themeColor = mihomo ? 'purple' : 'orange'
  service.authType = mihomo ? 'token_secret' : 'custom_js'
  service.sortOrder = mihomo ? 1 : 2
  const suffix = mihomo ? ':9090/ui/' : ':16601/'
  service.lanUrl = router.lanHost ? withPort(router.lanHost, suffix) : ''
  service.wanUrl = router.wanHost ? withPort(router.wanHost, suffix) : ''
  return service
}

// Only the two built-in products on the selected router. No credentials are sent.
async function identify(target: string, mihomo: boolean, session: ScanSession): Promise<boolean> {
  if (session.cancelled) {
    return false
  }
  const request = http.createHttp()
  const abort = (): void => { request.destroy() }
  session.track(abort)
  try {
    const reply = await request.request(target, {
      method: http.RequestMethod.GET, connectTimeout: 800, readTimeout: 800, usingCache: false,
      maxLimit: 512 * 1024, expectDataType: http.HttpDataType.STRING
    })
    const body = reply.result as string
    if (mihomo) {
      return [200, 401].includes(reply.responseCode) &&
        (/"version"\s*:\s*"[^"\r\n]+"/i.test(body) || /metacubexd|yacd|zashboard|mihomo/i.test(body))
    }
    return [200, 302, 401].includes(reply.responseCode) &&
      (/<title[^>]*>[^<]*lucky/i.test(body) || /\blucky\b/i.test(JSON.stringify(reply.header)))
  } catch (_) {
    // Connection refused, TLS failure, timeout or oversized response is not a positive identification.
    return false
  } finally {
    session.untrack(abort)
    if (!session.cancelled) {
      request.destroy()
    }
  }
}

async function reachable(service: ServiceEndpoint, channel: string, session: ScanSession): Promise<boolean> {
  const target = address(service, channel)
  if (!target) {
    return false
  }
  if (service.pinned || service.source === 'custom') {
    const result = await probe(target, 800, session)
    return result.kind === 'http' || (result.kind === 'certificate' && service.trustSelfSignedCert)
  }
  if (service.builtinType === 'mihomo') {
    const hits = await Promise.all([identify(target, true, session),
      identify(withPort(target, ':9090/version'), true, session)])
    return hits.includes(true)
  }
  return identify(target, false, session)
}

export async function discover(router: RouterProfile, settings: SettingsData, channel: string,
  session: ScanSession): Promise<DiscoveryResult> {
  if (session.cancelled) {
    return { cards: [], online: [] }
  }
  const list = router.services.filter((s: ServiceEndpoint) => s.source !== 'core_luci')
  if (settings.discovery && router.autoDiscoverEnabled) {
    if (settings.mihomo && !list.some((s: ServiceEndpoint) => s.builtinType === 'mihomo')) {
      list.push(builtin(router, true))
    }
    if (settings.lucky && !list.some((s: ServiceEndpoint) => s.builtinType === 'lucky')) {
      list.push(builtin(router, false))
    }
  }
  list.sort((a: ServiceEndpoint, b: ServiceEndpoint) => a.sortOrder - b.sortOrder)
  const hits = await Promise.all(list.map((service: ServiceEndpoint) => reachable(service, channel, session)))
  if (session.cancelled) {
    return { cards: [], online: [] }
  }
  const cards = list.filter((s: ServiceEndpoint, i: number) => hits[i] || s.pinned || s.source === 'custom')
  const online = list.filter((s: ServiceEndpoint, i: number) => hits[i]).map((s: ServiceEndpoint) => s.id)
  return { cards, online }
}
