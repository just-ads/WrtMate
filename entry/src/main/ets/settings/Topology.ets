import { TOPOLOGY_FIELDS } from '../data/Store'
import { RouterProfile, ServiceEndpoint, normalizeUrl, uid } from '../model/Types'

interface Topology {
  routers: RouterProfile[]
}

export function exportTopology(routers: RouterProfile[]): string {
  const topology: Topology = { routers }
  return JSON.stringify(topology, TOPOLOGY_FIELDS, 2)
}

function label(value: string): string {
  if (typeof value !== 'string' || !value.trim() || /[\x00-\x1f\x7f\u202a-\u202e\u2066-\u2069]/.test(value)) {
    throw new Error('节点或服务名称无效')
  }
  return value.trim()
}

function address(value: string, optional: boolean = false): string {
  if (optional && (value === '' || value === undefined)) {
    return ''
  }
  if (typeof value !== 'string' || /[\x00-\x1f\x7f]/.test(value)) {
    throw new Error('地址格式无效')
  }
  return normalizeUrl(value)
}

function importEndpoint(input: ServiceEndpoint, routerId: string, order: number): ServiceEndpoint {
  if (!input || !['core_luci', 'auto_discovered', 'custom'].includes(input.source) ||
    !['none', 'luci_form', 'basic_auth', 'token_secret', 'custom_js'].includes(input.authType) ||
    !['blue', 'green', 'orange', 'purple', 'red'].includes(input.themeColor)) {
    throw new Error('服务类型、认证方式或颜色无效')
  }
  const builtin = input.source === 'core_luci' ? 'luci' : input.builtinType
  if (input.source === 'auto_discovered' && builtin !== 'mihomo' && builtin !== 'lucky') {
    throw new Error('未知内置服务')
  }
  return {
    id: uid(), routerId, name: label(input.name), source: input.source,
    builtinType: input.source === 'custom' ? '' : builtin,
    iconKey: typeof input.iconKey === 'string' && /^[a-z0-9_-]{1,64}$/i.test(input.iconKey) ? input.iconKey : 'web',
    themeColor: input.themeColor, lanUrl: address(input.lanUrl, input.source === 'core_luci'), wanUrl: address(input.wanUrl, true),
    authType: input.authType, trustSelfSignedCert: false, pinned: input.source === 'auto_discovered',
    sortOrder: Number.isSafeInteger(input.sortOrder) ? input.sortOrder : order
  }
}

function importRouter(input: RouterProfile): RouterProfile {
  if (!input || !Array.isArray(input.services)) {
    throw new Error('缺少服务列表')
  }
  const id = uid()
  const services = input.services.map((item: ServiceEndpoint, index: number) => importEndpoint(item, id, index))
  if (services.filter((item: ServiceEndpoint) => item.source === 'core_luci').length !== 1) {
    throw new Error('每个节点必须有且仅有一个 LuCI 服务')
  }
  const lanHost = address(input.lanHost, true)
  const wanHost = address(input.wanHost, true)
  const core = services.find((item: ServiceEndpoint) => item.source === 'core_luci')
  if ((!lanHost && !wanHost) || !core || core.lanUrl !== lanHost || core.wanUrl !== wanHost) {
    throw new Error('节点与 LuCI 管理地址必须一致且非空')
  }
  return {
    id, name: label(input.name), lanHost, wanHost,
    autoDiscoverEnabled: input.autoDiscoverEnabled === true, services
  }
}

export function importTopology(text: string): RouterProfile[] {
  const data = JSON.parse(text) as Topology
  if (!data || !Array.isArray(data.routers) || !data.routers.length) {
    throw new Error('文件中没有节点')
  }
  // Construct new objects instead of merging untrusted fields or identifiers.
  return data.routers.map(importRouter)
}
