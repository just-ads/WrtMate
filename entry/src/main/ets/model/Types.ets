import { url, util } from '@kit.ArkTS'

export type AuthType = 'luci_form' | 'basic_auth' | 'token_secret' | 'custom_js' | 'none'
export type ServiceSource = 'core_luci' | 'auto_discovered' | 'custom'
export type ThemeColorKey = 'blue' | 'green' | 'orange' | 'purple' | 'red'
export type BuiltinType = 'luci' | 'mihomo' | 'lucky' | ''

export interface BasicPair {
  username: string
  password: string
}

// Never attach this object to the persisted topology, even temporarily.
// In versioned node records the top-level pair belongs exclusively to LuCI.
export interface Credential extends BasicPair {
  secret: string
  customLoginJs: string
  managementVersion?: number
  lanBasic?: BasicPair
  wanBasic?: BasicPair
  scriptLogin?: BasicPair
}

export interface ServiceEndpoint {
  id: string
  routerId: string
  name: string
  source: ServiceSource
  builtinType: BuiltinType
  iconKey: string
  themeColor: ThemeColorKey
  lanUrl: string
  wanUrl: string
  // Local consent for this exact management URL, never part of an exported topology.
  confirmedWanHttpUrl?: string
  authType: AuthType
  trustSelfSignedCert: boolean
  pinned: boolean
  sortOrder: number
}

export interface RouterProfile {
  id: string
  name: string
  lanHost: string
  wanHost: string
  autoDiscoverEnabled: boolean
  services: ServiceEndpoint[]
}

export interface SettingsData {
  biometric: boolean
  discovery: boolean
  mihomo: boolean
  lucky: boolean
  timeout: number
  preferLan: boolean
  theme: string
  fullscreen: boolean
}

export interface AppState {
  routers: RouterProfile[]
  activeId: string
  settings: SettingsData
}

export function uid(): string {
  return util.generateRandomUUID(true)
}

export function emptyState(): AppState {
  return {
    routers: [], activeId: '',
    settings: {
      biometric: false, discovery: true, mihomo: true, lucky: true,
      timeout: 500, preferLan: true, theme: 'system', fullscreen: false
    }
  }
}

export function newRouter(): RouterProfile {
  return { id: '', name: '', lanHost: '', wanHost: '', autoDiscoverEnabled: true, services: [] }
}

export function newService(routerId: string, core: boolean): ServiceEndpoint {
  return {
    id: '', routerId, name: core ? 'OpenWrt LuCI' : '', source: core ? 'core_luci' : 'custom',
    builtinType: core ? 'luci' : '', iconKey: core ? 'luci' : 'web', themeColor: 'blue',
    lanUrl: '', wanUrl: '', authType: core ? 'luci_form' : 'none', trustSelfSignedCert: false,
    pinned: false, sortOrder: core ? 0 : 3
  }
}

export function themeColor(key: ThemeColorKey): string {
  switch (key) {
    case 'blue': return '#276FF1'
    case 'green': return '#008D62'
    case 'orange': return '#D85D16'
    case 'purple': return '#8A5AE6'
    case 'red': return '#E84026'
  }
}

export function normalizeUrl(input: string): string {
  const text = input.trim()
  if (!/^https?:\/\/[^/]+/i.test(text) || /[\s\\?#@\x00-\x1f]/.test(text)) {
    throw new Error('请填写不含账号、查询参数或片段的 HTTP(S) 地址')
  }
  const value = url.URL.parseURL(text)
  if (!value.hostname || value.username || value.password || value.port === '0' ||
    (value.protocol !== 'http:' && value.protocol !== 'https:')) {
    throw new Error('主机或端口无效')
  }
  return value.href
}

export function withPort(base: string, suffix: string): string {
  const value = url.URL.parseURL(normalizeUrl(base))
  if (!/^:\d{1,5}(\/.*)?$/.test(suffix)) {
    throw new Error('请填写 :端口 或 :端口/路径')
  }
  const port = Number(suffix.slice(1).split('/')[0])
  if (port < 1 || port > 65535) {
    throw new Error('端口应为 1 到 65535')
  }
  return normalizeUrl(`${value.protocol}//${value.hostname}${suffix}`)
}

export function address(service: ServiceEndpoint, channel: string): string {
  return channel === 'wan' ? service.wanUrl : service.lanUrl
}
