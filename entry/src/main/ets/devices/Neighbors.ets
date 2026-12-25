import { checkCommandAccess, isRpcUnavailable } from '../web/LuciProtocol'
import { ManagementAccess } from '../web/OpenWrtAuthManager'
import { ipv4, network } from './LocalAddress'

export interface LanDevice {
  name: string
  ip: string
  mac: string
}

export interface LanSnapshot {
  gateway: string
  prefix: number
  device: string
  online: LanDevice[]
  occupied: LanDevice[]
}

interface LanAddress {
  address: string
  mask: number
}

type InterfaceStatus = Record<string, Object>

interface CommandResult {
  code: number
  stdout?: string
  stderr?: string
}

interface NeighborCommand {
  command: string
  params: string[]
}

interface HostHint {
  name?: string
}

export function macAddress(text: string): string {
  const mac = text.toUpperCase().replace(/-/g, ':')
  return /^[0-9A-F][02468ACE](:[0-9A-F]{2}){5}$/.test(mac) && mac !== '00:00:00:00:00:00' ? mac : ''
}

export function usable(lan: LanSnapshot, text: string): boolean {
  const ip = ipv4(text)
  const router = ipv4(lan.gateway)
  const base = network(router, lan.prefix)
  return ip !== router && ip > base && ip < base + Math.pow(2, 32 - lan.prefix) - 1
}

function parseNeighbors(lan: LanSnapshot, output: string): void {
  const seen = new Set<string>()
  for (const line of output.split('\n')) {
    const fields = line.trim().split(/\s+/)
    if (!fields[0]) {
      continue
    }
    // LuCI's permitted command returns all interfaces. Never infer LAN from the subnet alone.
    if (fields[1] !== 'dev' || !fields[2]) {
      throw new Error('无法识别 LAN 邻居表接口')
    }
    if (fields[2] !== lan.device) {
      continue
    }
    const attrs = fields.slice(3)
    if (attrs.includes('FAILED') || attrs.includes('INCOMPLETE') || attrs.includes('NOARP') || attrs.includes('NONE')) {
      continue
    }
    const link = attrs.indexOf('lladdr')
    const mac = link >= 0 && attrs[link + 1] ? macAddress(attrs[link + 1]) : ''
    const reachable = attrs.includes('REACHABLE')
    if (!mac || ipv4(fields[0]) < 0 || (!reachable && !attrs.includes('STALE') && !attrs.includes('DELAY') &&
      !attrs.includes('PROBE') && !attrs.includes('PERMANENT'))) {
      throw new Error('无法识别 LAN 邻居表格式')
    }
    if (!usable(lan, fields[0])) {
      continue
    }
    const row: LanDevice = { name: '', ip: fields[0], mac }
    // Stale entries are not proof of reachability, but avoid allocating their addresses.
    lan.occupied.push(row)
    if (reachable && !seen.has(mac)) {
      seen.add(mac)
      lan.online.push(row)
    }
  }
}

async function lanStatus(access: ManagementAccess, dump?: Promise<Object>, live?: () => boolean): Promise<InterfaceStatus> {
  const empty: Record<string, Object> = {}
  let result: Record<string, Object>
  try {
    result = await (dump ?? access.rpc('network.interface', 'dump', empty)) as Record<string, Object>
  } catch (error) {
    if (!isRpcUnavailable(error as Error) || (live && !live())) {
      throw error as Error
    }
    return await access.rpc('network.interface.lan', 'status', empty) as InterfaceStatus
  }
  const links = result['interface'] as InterfaceStatus[]
  if (!Array.isArray(links)) {
    throw new Error('无法识别网络接口列表')
  }
  const matches = links.filter((link: InterfaceStatus) => !!link && link['interface'] === 'lan')
  if (matches.length !== 1) {
    throw new Error('无法唯一确认 LAN 接口')
  }
  return matches[0]
}

export async function readLan(access: ManagementAccess, dump?: Promise<Object>, live?: () => boolean): Promise<LanSnapshot> {
  const status = await lanStatus(access, dump, live)
  if (live && !live()) {
    throw new Error('已停止读取邻居表')
  }
  const device = status['l3_device'] as string
  const addresses = status['ipv4-address'] as LanAddress[]
  if (status['up'] !== true || typeof device !== 'string' || !/^[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,14}$/.test(device) ||
    !Array.isArray(addresses) || addresses.length !== 1 || typeof addresses[0]?.address !== 'string' ||
    ipv4(addresses[0].address) < 0 || !Number.isInteger(addresses[0].mask) ||
    addresses[0].mask < 1 || addresses[0].mask > 30) {
    throw new Error('无法唯一确认 LAN 接口和 IPv4 网段')
  }
  const lan: LanSnapshot = { gateway: addresses[0].address, prefix: addresses[0].mask, device,
    online: [], occupied: [] }
  // Match luci-mod-status-routes ACL exactly; adding 'dev' would require extra permissions.
  const query: NeighborCommand = { command: '/sbin/ip', params: ['-4', 'neigh', 'show'] }
  const result = await access.rpc('file', 'exec', query) as CommandResult
  checkCommandAccess(result.code)
  if (typeof result.code !== 'number' || (result.stdout !== undefined && typeof result.stdout !== 'string')) {
    throw new Error('无法识别 LAN 邻居表格式')
  }
  if (result.code !== 0 || (result.stderr !== undefined && result.stderr !== '')) {
    throw new Error('读取 LAN 邻居状态失败')
  }
  // rpcd omits stdout for an empty table.
  parseNeighbors(lan, result.stdout ?? '')
  return lan
}

export async function readNames(access: ManagementAccess, rows: LanDevice[]): Promise<void> {
  if (!rows.length) {
    return
  }
  const empty: Record<string, Object> = {}
  const hints = await access.rpc('luci-rpc', 'getHostHints', empty) as Record<string, HostHint>
  for (const row of rows) {
    const hint = hints[row.mac] ?? hints[row.mac.toLowerCase()]
    if (typeof hint?.name === 'string' && hint.name !== '*') {
      row.name = hint.name
    }
  }
}

// Overview sampling only needs the count; avoid reverse lookups every three seconds.
export async function readNeighbors(access: ManagementAccess, dump?: Promise<Object>, live?: () => boolean): Promise<LanDevice[]> {
  return (await readLan(access, dump, live)).online
}
