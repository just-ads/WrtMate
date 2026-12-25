import { systemDateTime } from '@kit.BasicServicesKit'
import { readNeighbors } from '../devices/Neighbors'
import { isRpcUnavailable, rpcMessage } from '../web/LuciProtocol'
import { ManagementAccess } from '../web/OpenWrtAuthManager'

type Fields = Record<string, Object>
const EMPTY: Fields = {}
const WAIT = '等待采样'
const BASELINE = '等待差值'

export class StorageUsage {
  value: string
  percent: number
  remaining: string

  constructor(value: string = WAIT, percent: number = -1, remaining: string = '') {
    this.value = value
    this.percent = percent
    this.remaining = remaining
  }
}

export class Sample {
  updated: string = ''
  cpu: string = WAIT
  memory: string = WAIT
  memoryPercent: number = -1
  memorySize: string = WAIT
  available: string = WAIT
  loads: string[] = [WAIT, WAIT, WAIT]
  uptime: string = WAIT
  devices: string = WAIT
  temperature: string = WAIT
  systemStorage: StorageUsage = new StorageUsage()
  tempStorage: StorageUsage = new StorageUsage()
  model: string = WAIT
  architecture: string = WAIT
  firmware: string = WAIT
  kernel: string = WAIT
  device: string = WAIT
  linkTime: string = WAIT
  ipv4: string = WAIT
  ipv6: string = WAIT
  connections: string = WAIT
  limit: string = WAIT
  received: string = WAIT
  sent: string = WAIT
  down: string = WAIT
  up: string = WAIT
  // Negative rates are gaps, not zero measurements.
  downMbps: number = -1
  upMbps: number = -1
  time: number = 0
  ticks: number[] = []
  useLuciCpu: boolean = false
  link: string = ''
  seconds: number = -1
  rx: number = -1
  tx: number = -1
}

export function monotonicMs(): number {
  return systemDateTime.getUptime(systemDateTime.TimeType.STARTUP)
}

function two(n: number): string {
  return n.toString().padStart(2, '0')
}

function duration(n: number): string {
  if (n < 0) {
    return missing('缺少运行时长')
  }
  const days = Math.floor(n / 86400)
  return (days > 0 ? `${days} 天 ` : '') +
    `${two(Math.floor(n / 3600) % 24)}:${two(Math.floor(n / 60) % 60)}:${two(n % 60)}`
}

function bytes(n: number): string {
  const units = ['B', 'KiB', 'MiB', 'GiB', 'TiB', 'PiB']
  let i = 0
  while (n >= 1024 && i < units.length - 1) {
    n /= 1024
    i++
  }
  return `${Number(n.toFixed(2))} ${units[i]}`
}

function bytePair(used: number, total: number): string {
  const left = bytes(used)
  const right = bytes(total)
  const unit = right.slice(right.indexOf(' '))
  return `${left.endsWith(unit) ? left.slice(0, -unit.length) : left} / ${right}`
}

function missing(reason: string): string {
  return rpcMessage(reason, '不可用 · ')
}

function count(value: Object): number {
  return typeof value === 'number' && Number.isSafeInteger(value) && value >= 0 ? value : -1
}

function text(value: Object): string {
  return typeof value === 'string' ? value.trim() : ''
}

function entries(value: Object): Fields[] {
  if (!Array.isArray(value)) {
    return []
  }
  return (value as Fields[]).filter((entry: Fields) => !!entry && typeof entry === 'object')
}

interface Reply {
  data: Fields
  error: string
  unavailable?: boolean
}

async function read(request: Promise<Object>): Promise<Reply> {
  try {
    const data = await request as Fields
    return { data: data, error: '' }
  } catch (e) {
    return { data: EMPTY, error: (e as Error).message, unavailable: isRpcUnavailable(e as Error) }
  }
}

interface ReadPath {
  path: string
}

async function file(access: ManagementAccess, path: string): Promise<Reply> {
  const params: ReadPath = { path: path }
  return read(access.rpc('file', 'read', params))
}

async function systemInfo(access: ManagementAccess, s: Sample, summary: boolean, live: () => boolean): Promise<void> {
  const result = await read(access.rpc('system', 'info', EMPTY))
  const info = result.data
  s.uptime = result.error ? missing(result.error) : duration(count(info['uptime']))
  const load = info['load'] as number[]
  for (let i = 0; i < 3; i++) {
    const n = Array.isArray(load) ? count(load[i]) : -1
    s.loads[i] = n >= 0 ? (n / 65536).toFixed(2) : missing(result.error || '负载数据缺失')
  }
  const mem = info['memory'] as Fields
  const total = mem ? count(mem['total']) : -1
  const available = mem ? count(mem['available']) : -1
  const reason = missing(result.error || '内存数据不完整')
  s.available = available >= 0 && (total < 0 || total >= available) ? bytes(available) : reason
  if (total <= 0 || available < 0 || available > total) {
    s.memory = reason
    s.memorySize = total > 0 ? `总量 ${bytes(total)}` : ''
  } else {
    s.memoryPercent = (total - available) * 100 / total
    s.memory = `${Math.round(s.memoryPercent)}%`
    s.memorySize = bytePair(total - available, total)
  }
  if (!summary) {
    await storage(access, s, result, live)
  }
}

async function luciCpu(access: ManagementAccess, s: Sample): Promise<void> {
  const result = await read(access.rpc('luci', 'getCPUUsage', EMPTY))
  const raw = result.data['cpuusage']
  const match = /^(\d+(?:\.\d+)?)\s*%?$/.exec(text(raw))
  const percent = typeof raw === 'number' ? raw : match ? Number(match[1]) : NaN
  if (!Number.isFinite(percent) || percent < 0 || percent > 100) {
    s.cpu = missing(result.error || '固件未返回有效 CPU 使用率')
    return
  }
  s.cpu = `${percent.toFixed(1)}%`
  s.useLuciCpu = true
}

async function cpu(access: ManagementAccess, s: Sample, last: Sample | undefined, live: () => boolean): Promise<void> {
  // Keep a working RPC source for this sampling run only; resume rechecks /proc/stat.
  if (last?.useLuciCpu) {
    return luciCpu(access, s)
  }
  const params: ReadPath = { path: '/proc/stat' }
  let result: Fields
  try {
    result = await access.rpc('file', 'read', params) as Fields
  } catch (error) {
    if (isRpcUnavailable(error as Error) && live()) {
      return luciCpu(access, s)
    }
    s.cpu = missing((error as Error).message)
    return
  }
  const fields = text(result['data']).split('\n')[0].split(/\s+/)
  // guest and guest_nice are already included in user and nice.
  const ticks = fields.slice(1, 9).map((v: string) => /^\d+$/.test(v) ? count(Number(v)) : -1)
  if (fields[0] !== 'cpu' || ticks.length < 4 || ticks.some((n: number) => n < 0)) {
    s.cpu = missing('无法读取 CPU 时间')
    return
  }
  s.ticks = ticks
  s.cpu = BASELINE
  if (!last || ticks.length !== last.ticks.length) {
    return
  }
  let total = 0
  let idle = 0
  for (let i = 0; i < ticks.length; i++) {
    const delta = ticks[i] - last.ticks[i]
    if (delta < 0) {
      return
    }
    total += delta
    if (i === 3 || i === 4) {
      idle += delta
    }
  }
  if (total > 0) {
    s.cpu = `${((total - idle) * 100 / total).toFixed(1)}%`
  }
}

async function temperature(access: ManagementAccess, s: Sample): Promise<void> {
  const results = await Promise.all([file(access, '/sys/class/thermal/thermal_zone0/type'),
    file(access, '/sys/class/thermal/thermal_zone0/temp')])
  const sensor = text(results[0].data['data'])
  const raw = text(results[1].data['data'])
  const error = results[0].error || results[1].error
  if (error || !/cpu|soc|x86_pkg_temp/i.test(sensor)) {
    s.temperature = missing(error || '未识别 CPU 温度传感器')
  } else if (!/^-?\d+$/.test(raw) || Number(raw) < -50000 || Number(raw) > 200000) {
    s.temperature = missing('温度读数异常')
  } else {
    s.temperature = `${(Number(raw) / 1000).toFixed(1)} °C`
  }
}

function capacity(total: number, used: number): StorageUsage | undefined {
  if (total <= 0 || !Number.isSafeInteger(total) || used < 0 || used > total) {
    return undefined
  }
  return new StorageUsage(bytePair(used, total), used * 100 / total, bytes(total - used))
}

// procd reports root and tmp in KiB; LuCI mount sizes are already in bytes.
function systemCapacity(value: Object): StorageUsage | undefined {
  if (value === undefined) {
    return undefined
  }
  if (!value || typeof value !== 'object' || Array.isArray(value)) {
    return new StorageUsage(missing('存储数据格式异常'))
  }
  const item = value as Fields
  if (item['total'] === undefined || (item['used'] === undefined && item['free'] === undefined)) {
    return undefined
  }
  const total = count(item['total'])
  const used = item['used'] === undefined ? total - count(item['free']) : count(item['used'])
  return capacity(total * 1024, used * 1024) ?? new StorageUsage(missing('存储容量异常'))
}

function mountCapacity(mounts: Fields[], path: string): StorageUsage | undefined {
  const item = mounts.find((entry: Fields) => entry['mount'] === path)
  if (!item) {
    return undefined
  }
  const total = count(item['size'])
  return capacity(total, total - count(item['free']))
}

async function storage(access: ManagementAccess, s: Sample, info: Reply, live: () => boolean): Promise<void> {
  if (info.error && !info.unavailable) {
    s.systemStorage = new StorageUsage(missing(info.error))
    s.tempStorage = new StorageUsage(missing(info.error))
    return
  }
  const root = systemCapacity(info.data['root'])
  const tmp = systemCapacity(info.data['tmp'])
  if (root && tmp) {
    s.systemStorage = root
    s.tempStorage = tmp
    return
  }
  if (!live()) {
    return
  }
  const result = await read(access.rpc('luci', 'getMountPoints', EMPTY))
  const mounts = entries(result.data['result'])
  const error = result.error || (Array.isArray(result.data['result']) ? '' : '挂载点数据格式异常')
  s.systemStorage = root ?? mountCapacity(mounts, '/overlay') ?? mountCapacity(mounts, '/') ??
    new StorageUsage(missing(error || '未提供系统存储容量'))
  s.tempStorage = tmp ?? mountCapacity(mounts, '/tmp') ?? new StorageUsage(missing(error || '未提供临时存储容量'))
}

async function board(access: ManagementAccess, s: Sample): Promise<void> {
  const result = await read(access.rpc('system', 'board', EMPTY))
  const data = result.data
  const release = data['release'] as Fields
  const absent = missing(result.error || '固件未返回此项')
  s.model = text(data['model']) || absent
  s.architecture = text(data['system']) || (release && text(release['target'])) || absent
  s.kernel = text(data['kernel']) || absent
  s.firmware = (release && (text(release['description']) || text(release['version']))) || absent
}

async function connections(access: ManagementAccess, s: Sample): Promise<void> {
  const results = await Promise.all([file(access, '/proc/sys/net/netfilter/nf_conntrack_count'),
    file(access, '/proc/sys/net/netfilter/nf_conntrack_max')])
  const values = results.map((result: Reply) => {
    const raw = text(result.data['data'])
    return /^\d+$/.test(raw) && count(Number(raw)) >= 0 ? raw : missing(result.error || '无法读取连接跟踪')
  })
  s.connections = values[0]
  s.limit = values[1]
}

async function devices(access: ManagementAccess, s: Sample, dump: Promise<Object>, live: () => boolean): Promise<void> {
  try {
    s.devices = `${(await readNeighbors(access, dump, live)).length} 台`
  } catch (e) {
    s.devices = missing((e as Error).message)
  }
}

// netifd may expose several WANs, or separate DHCPv4 and DHCPv6 logical links.
// Prefer the lowest metric main-table IPv4 default, then an IPv6 default.
function outlet(links: Fields[]): Fields | undefined {
  for (const target of ['0.0.0.0', '::']) {
    let best: Fields | undefined = undefined
    let metric = Infinity
    let ambiguous = false
    for (const link of links) {
      if (link['up'] !== true) {
        continue
      }
      for (const route of entries(link['route'])) {
        const table = route['table']
        if (route['target'] !== target || route['mask'] !== 0 ||
          (table !== undefined && table !== 254 && table !== 'main')) {
          continue
        }
        const cost = count(route['metric'] ?? link['metric'] ?? 0)
        if (cost < 0) {
          return undefined
        }
        if (cost < metric) {
          metric = cost
          best = link
          ambiguous = false
        } else if (cost === metric && best && best['l3_device'] !== link['l3_device']) {
          ambiguous = true
        }
      }
    }
    if (best) {
      return ambiguous ? undefined : best
    }
  }
  return undefined
}

function addresses(links: Fields[], device: string, key: string): string {
  const values: string[] = []
  for (const link of links) {
    if (link['up'] === true && link['l3_device'] === device) {
      for (const entry of entries(link[key])) {
        const address = text(entry['address'])
        if (address && !values.includes(address)) {
          values.push(address)
        }
      }
    }
  }
  return values.length ? values.join('\n') : missing('接口未提供该地址')
}

interface DeviceParams {
  name: string
}

async function counters(access: ManagementAccess, device: string, live: () => boolean): Promise<Object> {
  // LuCI reads the L3 device's sysfs counters under stats, not netifd's statistics.
  try {
    const all = await access.rpc('luci-rpc', 'getNetworkDevices', EMPTY) as Fields
    const link = all[device] as Fields
    const stats = link?.['stats'] as Fields
    if (stats && (count(stats['rx_bytes']) >= 0 || count(stats['tx_bytes']) >= 0)) {
      return stats
    }
  } catch (error) {
    if (!isRpcUnavailable(error as Error)) {
      throw error as Error
    }
  }
  if (!live()) {
    return EMPTY
  }
  const params: DeviceParams = { name: device }
  const legacy = await access.rpc('network.device', 'status', params) as Fields
  const stats = legacy['statistics']
  if (!stats || typeof stats !== 'object') {
    throw new Error('缺少接口计数器')
  }
  return stats
}

async function traffic(access: ManagementAccess, s: Sample, last: Sample | undefined, summary: boolean,
  live: () => boolean, dump: Promise<Object>): Promise<void> {
  const result = await read(dump)
  const links = entries(result.data['interface'])
  const link = outlet(links)
  if (!link || !text(link['l3_device'])) {
    const reason = missing(result.error || '无法确定默认出口')
    s.device = reason
    s.linkTime = reason
    s.ipv4 = reason
    s.ipv6 = reason
    s.received = reason
    s.sent = reason
    s.down = reason
    s.up = reason
    s.time = monotonicMs()
    return
  }
  s.device = text(link['l3_device'])
  s.link = text(link['interface'])
  s.seconds = count(link['uptime'])
  s.linkTime = duration(s.seconds)
  if (!summary) {
    s.ipv4 = addresses(links, s.device, 'ipv4-address')
    s.ipv6 = addresses(links, s.device, 'ipv6-address')
  }
  if (!live()) {
    return
  }
  const reply = await read(counters(access, s.device, live))
  s.time = monotonicMs()
  s.rx = count(reply.data['rx_bytes'])
  s.tx = count(reply.data['tx_bytes'])
  const error = missing(reply.error || '缺少接口计数器')
  s.received = s.rx < 0 ? error : bytes(s.rx)
  s.sent = s.tx < 0 ? error : bytes(s.tx)
  s.down = s.rx < 0 ? error : BASELINE
  s.up = s.tx < 0 ? error : BASELINE
  if (!last || s.device !== last.device || s.link !== last.link || s.time <= last.time ||
    (s.seconds >= 0 && s.seconds < last.seconds) || (s.rx >= 0 && s.rx < last.rx) || (s.tx >= 0 && s.tx < last.tx)) {
    return
  }
  const factor = 8 / (s.time - last.time) / 1000
  if (s.rx >= 0 && last.rx >= 0) {
    s.downMbps = (s.rx - last.rx) * factor
    s.down = `${s.downMbps.toFixed(2)} Mbps`
  }
  if (s.tx >= 0 && last.tx >= 0) {
    s.upMbps = (s.tx - last.tx) * factor
    s.up = `${s.upMbps.toFixed(2)} Mbps`
  }
}

export async function readSample(access: ManagementAccess, summary: boolean, last: Sample | undefined,
  live: () => boolean): Promise<Sample> {
  const s = new Sample()
  const dump = access.rpc('network.interface', 'dump', EMPTY)
  const jobs = [traffic(access, s, last, summary, live, dump), systemInfo(access, s, summary, live),
    devices(access, s, dump, live)]
  if (!summary) {
    jobs.push(cpu(access, s, last, live), temperature(access, s), board(access, s), connections(access, s))
  }
  await Promise.all(jobs)
  const now = new Date()
  s.updated = `${two(now.getHours())}:${two(now.getMinutes())}:${two(now.getSeconds())}`
  return s
}
