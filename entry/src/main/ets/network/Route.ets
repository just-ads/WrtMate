import { connection } from '@kit.NetworkKit'
import { RouterProfile, ServiceEndpoint, SettingsData } from '../model/Types'
import { probe } from './Probe'
import { ScanSession } from './ScanSession'

export interface RouteState {
  networkType: string
  activeChannel: string
  latencyMs: number
  lastCheckedAt: number
}

export function offline(): RouteState {
  return { networkType: 'none', activeChannel: 'offline', latencyMs: 0, lastCheckedAt: Date.now() }
}

async function networkType(session: ScanSession): Promise<string> {
  if (session.cancelled) {
    return 'none'
  }
  const handle = await connection.getDefaultNet()
  if (session.cancelled || handle.netId === 0) {
    return 'none'
  }
  const caps = await connection.getNetCapabilities(handle)
  return caps.bearerTypes.includes(connection.NetBearType.BEARER_CELLULAR) ? 'cellular' : 'wifi'
}

export async function resolveRoute(router: RouterProfile, settings: SettingsData,
  onDirect: (route: RouteState) => void, session: ScanSession): Promise<RouteState> {
  const network = await networkType(session)
  if (session.cancelled || network === 'none') {
    return offline()
  }
  const single = !router.lanHost || !router.wanHost
  const publicFirst = !!router.wanHost && (!router.lanHost || network === 'cellular' || !settings.preferLan)
  const first = publicFirst ? 'wan' : 'lan'
  const direct = single || network === 'cellular'
  if (direct) {
    onDirect({ networkType: network, activeChannel: first, latencyMs: -1, lastCheckedAt: Date.now() })
  }
  const core = router.services.find((s: ServiceEndpoint) => s.source === 'core_luci')
  const channels = direct ? [first] : [first, publicFirst ? 'lan' : 'wan']
  for (const channel of channels) {
    const lan = channel === 'lan'
    const result = await probe(lan ? router.lanHost : router.wanHost, lan ? settings.timeout : 1500, session)
    // This only selects a route. ArkWeb must still check the exact host before trusting a certificate.
    if (session.cancelled || result.kind === 'failed') {
      return offline()
    }
    if (result.kind === 'http' || (lan && result.kind !== 'offline') ||
      (result.kind === 'certificate' && core?.trustSelfSignedCert)) {
      return { networkType: network, activeChannel: channel, latencyMs: result.ms, lastCheckedAt: Date.now() }
    }
  }
  return offline()
}
