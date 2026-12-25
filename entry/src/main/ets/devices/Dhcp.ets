import { common } from '@kit.AbilityKit'
import { preferences } from '@kit.ArkData'
import { uid } from '../model/Types'
import { ManagementAccess } from '../web/OpenWrtAuthManager'
import { RPC_UNSUPPORTED } from '../web/LuciProtocol'
import { ipv4 } from './LocalAddress'
import { LanDevice, LanSnapshot, macAddress, readLan, usable } from './Neighbors'

export interface Assignment {
  ip: string
}

export interface Host extends Assignment {
  note: string
  name: string
  section: string
  macs: string[]
  extra: boolean
  signature: string
}

export interface EditState {
  lan: LanSnapshot
  hosts: Host[]
  leases: LanDevice[]
  current?: Host
  client: LanDevice
  offline: boolean
  section: string
}

interface Lease {
  ipaddr: string
  macaddr: string
  hostname?: string
  expires: number | boolean
}

interface LeaseResponse {
  dhcp_leases: Lease[]
}

interface HostResponse {
  values: Record<string, Record<string, Object>>
}

interface Permission {
  access: boolean
}

interface PermissionQuery {
  scope: string
  object: string
  function: string
}

interface LeaseQuery {
  family: number
}

interface UciParams {
  config: string
  type?: string
  name?: string
  section?: string
  values?: Record<string, string>
}

const DHCP: UciParams = { config: 'dhcp' }
const NOTE = 'wrtmate_note'
const NO_PARAMS: Record<string, Object> = {}

interface Pending {
  changes: Record<string, string[][]>
}

interface ApplyOptions {
  rollback: boolean
  timeout: number
}

const APPLY: ApplyOptions = { rollback: true, timeout: 90 }

interface Mutation {
  method: string
  params: UciParams
  delta: string[][]
}

function parseMacs(raw: Object | undefined, listing: boolean): string[] {
  if (raw === undefined) {
    return [] // DUID-only hosts can still reserve names or addresses.
  }
  const values = Array.isArray(raw) ? raw as string[] : [raw as string]
  const macs: string[] = []
  for (const item of values) {
    if (typeof item !== 'string') {
      throw new Error('无法核对 DHCP 记录中的 MAC')
    }
    for (const text of item.trim().split(/\s+/)) {
      const mac = macAddress(text)
      if (!mac) {
        // A wildcard is not an identity. Only the read-only list can skip it.
        if (listing) {
          continue
        }
        throw new Error('DHCP 中存在通配或无法识别的 MAC，无法安全修改')
      }
      macs.push(mac)
    }
  }
  return macs
}

export async function readHosts(access: ManagementAccess, adding: string = ''): Promise<Host[]> {
  return queryHosts(access, adding, false)
}

export async function listBindings(access: ManagementAccess): Promise<Host[]> {
  return queryHosts(access, '', true)
}

async function queryHosts(access: ManagementAccess, adding: string, listing: boolean): Promise<Host[]> {
  const query: UciParams = { config: 'dhcp', type: 'host' }
  // Named UCI add can replace a section of another type, so check the whole
  // package for key collisions before adding, not just the host subset.
  const reply = await access.rpc('uci', 'get', adding ? DHCP : query) as HostResponse
  if (!reply.values || typeof reply.values !== 'object' || Array.isArray(reply.values)) {
    throw new Error('无法读取 DHCP 主机配置')
  }
  const hosts: Host[] = []
  for (const section of Object.keys(reply.values)) {
    const data = reply.values[section]
    if (section === adding) {
      throw new Error('新记录标识已被占用，请在 LuCI 核对')
    }
    if (adding && data && typeof data['.type'] === 'string' && data['.type'] !== 'host') {
      continue
    }
    if (!/^\w+$/.test(section) || !data || data['.type'] !== 'host' || data['.name'] !== section ||
      (data[NOTE] !== undefined && typeof data[NOTE] !== 'string') ||
      (data['name'] !== undefined && typeof data['name'] !== 'string') ||
      (data['ip'] !== undefined && typeof data['ip'] !== 'string')) {
      throw new Error('DHCP 主机记录格式不兼容，无法核对')
    }
    const keys = Object.keys(data)
    const extra = keys.some((key: string) => !['.name', '.type', '.index', '.anonymous', 'mac', NOTE, 'name', 'ip'].includes(key))
    hosts.push({ section, macs: parseMacs(data['mac'], listing), extra, signature: JSON.stringify(data),
      note: (data[NOTE] as string) ?? '', name: (data['name'] as string) ?? '', ip: (data['ip'] as string) ?? '' })
  }
  return hosts
}

export function matchHost(hosts: Host[], mac: string): Host | undefined {
  const matches = hosts.filter((host: Host) => host.macs.includes(mac))
  if (matches.length > 1 || (matches.length === 1 && matches[0].macs.length !== 1)) {
    throw new Error('同一 MAC 匹配多条记录或与其他设备共享记录，不能单独修改')
  }
  const host = matches[0]
  if (host?.ip && ipv4(host.ip) < 0) {
    throw new Error('此记录使用特殊地址策略，请在 LuCI 中管理')
  }
  return host
}

export async function readLeases(access: ManagementAccess): Promise<LanDevice[]> {
  const query: LeaseQuery = { family: 4 }
  const result = await access.rpc('luci-rpc', 'getDHCPLeases', query) as LeaseResponse
  if (!Array.isArray(result.dhcp_leases)) {
    throw new Error('无法核对 IPv4 租约占用')
  }
  const rows: LanDevice[] = []
  for (const lease of result.dhcp_leases) {
    if (typeof lease?.expires === 'number' && lease.expires <= 0) {
      continue
    }
    if (typeof lease?.ipaddr !== 'string' || ipv4(lease.ipaddr) < 0 || typeof lease.macaddr !== 'string' ||
      !macAddress(lease.macaddr) || (lease.hostname !== undefined && typeof lease.hostname !== 'string')) {
      throw new Error('无法核对 DHCP 租约中的设备或地址')
    }
    rows.push({ mac: macAddress(lease.macaddr), ip: lease.ipaddr, name: lease.hostname ?? '' })
  }
  return rows
}

async function requirePermission(access: ManagementAccess, scope: string, object: string, method: string): Promise<void> {
  const query: PermissionQuery = { scope, object, function: method }
  const result = await access.rpc('session', 'access', query) as Permission
  if (typeof result.access !== 'boolean') {
    throw new Error('权限核对结果格式异常')
  }
  if (!result.access) {
    throw new Error(RPC_UNSUPPORTED)
  }
}

async function checkPending(access: ManagementAccess, expected: string[][]): Promise<void> {
  // apply covers the whole session. A config-filtered query would hide unrelated edits.
  const response = await access.rpc('uci', 'changes', NO_PARAMS) as Pending
  const changes = response.changes
  if (!changes || typeof changes !== 'object' || Array.isArray(changes)) {
    throw new Error('无法核对当前会话的待应用变更，请先在 LuCI 核对')
  }
  const configs = Object.keys(changes)
  if (!expected.length) {
    if (configs.length) {
      throw new Error('当前会话有待应用的变更，请先在 LuCI 核对并处理')
    }
  } else if (configs.length !== 1 || configs[0] !== 'dhcp' ||
    JSON.stringify(changes['dhcp']) !== JSON.stringify(expected)) {
    throw new Error('待应用变更与本次 DHCP 修改不一致，请先在 LuCI 核对')
  }
}

async function prepareMutation(access: ManagementAccess, method: string): Promise<void> {
  await checkPending(access, [])
  await requirePermission(access, 'uci', 'dhcp', 'write')
  await requirePermission(access, 'ubus', 'uci', method)
  await requirePermission(access, 'ubus', 'uci', 'apply')
  await requirePermission(access, 'ubus', 'uci', 'confirm')
}

// This namespace only supplies a collision-checked section name for new hosts.
async function newSection(ctx: common.UIAbilityContext, access: ManagementAccess, mac: string): Promise<string> {
  const store = await preferences.getPreferences(ctx, { name: 'dhcp_owners' })
  const key = access.service.routerId
  let token = await store.get(key, '')
  if (token === '') {
    token = uid().replace(/-/g, '')
    await store.put(key, token)
    await store.flush()
  }
  if (typeof token !== 'string' || !/^[0-9a-f]{32}$/i.test(token)) {
    throw new Error('无法生成 DHCP 记录标识')
  }
  return `wrtmate_${token}_${mac.replace(/:/g, '')}`
}

export async function prepareEdit(ctx: common.UIAbilityContext, access: ManagementAccess, client: LanDevice,
  hosts: Host[], valid: () => boolean, offline: boolean): Promise<EditState> {
  if (!client.mac || macAddress(client.mac) !== client.mac) {
    throw new Error('无法核对设备 MAC')
  }
  const current = matchHost(hosts, client.mac)
  const section = current?.section ?? await newSection(ctx, access, client.mac)
  if (!current && hosts.some((host: Host) => host.section === section)) {
    throw new Error('新记录标识已被占用，请在 LuCI 核对')
  }
  const lan = await readLan(access)
  if (!valid()) {
    throw new Error('设备编辑已取消')
  }
  const leases = await readLeases(access)
  if (!valid()) {
    throw new Error('设备编辑已取消')
  }
  const neighbor = lan.occupied.some((row: LanDevice) => row.mac === client.mac && row.ip === client.ip)
  if (!neighbor) {
    // A reservation is never proof of a current address. A binding-only row
    // must still match the saved host, and a lease-only row the exact lease.
    const sameLease = leases.some((row: LanDevice) => row.mac === client.mac && row.ip === client.ip)
    const moved = lan.occupied.concat(leases).some((row: LanDevice) =>
      (row.mac === client.mac && row.ip !== client.ip) || (row.ip === client.ip && row.mac !== client.mac))
    if (!offline || moved || (client.ip ? !sameLease || !usable(lan, client.ip) : !current)) {
      throw new Error('设备记录或当前 IP 已变化，请刷新设备列表')
    }
  }
  await prepareMutation(access, current ? 'set' : 'add')
  return { lan, hosts, leases, current, client, offline, section }
}

export function conflict(state: EditState, draft: Assignment): string {
  if (!draft.ip) {
    return ''
  }
  if (!usable(state.lan, draft.ip)) {
    return '请使用所在 LAN 的有效 IPv4，不能使用网关、网络或广播地址。'
  }
  for (const other of state.lan.occupied.concat(state.leases)) {
    if (other.mac !== state.client.mac && draft.ip === other.ip) {
      return '该 IPv4 已被其他设备占用。'
    }
  }
  for (const other of state.hosts) {
    if (other.section !== state.current?.section && draft.ip === other.ip) {
      return '该 IPv4 已为其他设备预留。'
    }
  }
  return ''
}

function mutation(state: EditState, ip: string): Mutation {
  const host = state.current
  const section = state.section
  const params: UciParams = { config: 'dhcp' }
  const values: Record<string, string> = {}
  const delta: string[][] = []
  if (!host) {
    params.type = 'host'
    params.name = section
    values['mac'] = state.client.mac
    delta.push(['set', section, 'host'], ['set', section, 'mac', state.client.mac])
  } else {
    params.section = section
  }
  values['ip'] = ip
  delta.push(['set', section, 'ip', ip])
  params.values = values
  return { method: host ? 'set' : 'add', params, delta }
}

function matchesAssignment(state: EditState, result: Host | undefined, ip: string): boolean {
  if (!result || result.section !== state.section || result.ip !== ip) {
    return false
  }
  if (!state.current) {
    return !result.name && !result.note && !result.extra
  }
  // UCI may reorder options on set. Verify all original options except the changed IP.
  const before = JSON.parse(state.current.signature) as Record<string, Object>
  const after = JSON.parse(result.signature) as Record<string, Object>
  before['ip'] = ip
  const keys = Object.keys(before)
  return keys.length === Object.keys(after).length && keys.every((key: string) =>
    JSON.stringify(before[key]) === JSON.stringify(after[key]))
}

export async function saveEdit(ctx: common.UIAbilityContext, access: ManagementAccess, state: EditState,
  draft: Assignment, valid: () => boolean): Promise<void> {
  const ip = draft.ip
  if (!ip || ip === state.current?.ip) {
    throw new Error('没有需要提交的固定 IPv4 变更')
  }
  const sameSession = access.sessionGuard()
  const latest = await prepareEdit(ctx, access, state.client, state.hosts, valid, state.offline)
  latest.hosts = await readHosts(access, state.current ? '' : state.section)
  latest.current = matchHost(latest.hosts, state.client.mac)
  if (latest.lan.gateway !== state.lan.gateway || latest.lan.prefix !== state.lan.prefix ||
    latest.lan.device !== state.lan.device || latest.section !== state.section ||
    latest.current?.signature !== state.current?.signature) {
    throw new Error('LAN 或 DHCP 配置已变化，请重新读取后核对')
  }
  const message = conflict(latest, { ip })
  if (message) {
    throw new Error(message)
  }
  const change = mutation(latest, ip)
  await applyMutation(access, change, () => valid() && sameSession(), (hosts: Host[]) =>
    matchesAssignment(latest, matchHost(hosts, latest.client.mac), ip))
}

export async function deleteBinding(access: ManagementAccess, mac: string, expected: Host | undefined,
  valid: () => boolean): Promise<void> {
  const key = macAddress(mac)
  if (!key) {
    throw new Error('无法核对设备 MAC')
  }
  const sameSession = access.sessionGuard()
  if (expected) {
    await prepareMutation(access, 'delete')
  } else {
    await checkPending(access, [])
  }
  const current = matchHost(await readHosts(access), key)
  if (!valid() || !sameSession() || current?.signature !== expected?.signature || current?.section !== expected?.section) {
    throw new Error('操作中断、会话或 DHCP 配置已变化，请重新读取后核对')
  }
  if (!current) {
    return
  }
  const section = current.section
  const params: UciParams = { config: 'dhcp', section }
  const change: Mutation = { method: 'delete', params, delta: [['remove', section]] }
  await applyMutation(access, change, () => valid() && sameSession(), (hosts: Host[]) =>
    !matchHost(hosts, key) && !hosts.some((host: Host) => host.section === section))
}

async function applyMutation(access: ManagementAccess, change: Mutation, valid: () => boolean,
  verify: (hosts: Host[]) => boolean): Promise<void> {
  await checkPending(access, [])
  if (!valid()) {
    throw new Error('设备编辑已中断或会话已变化，请重新读取配置核对。')
  }
  try {
    await access.rpc('uci', change.method, change.params)
    await checkPending(access, change.delta)
  } catch (error) {
    throw new Error(`保存失败或结果未确认，未应用。${(error as Error).message}。请重新读取配置核对。`)
  }
  if (!valid()) {
    throw new Error('已暂存但未应用，请先在 LuCI 核对待应用变更。')
  }
  let stage = '临时应用'
  try {
    await access.rpc('uci', 'apply', APPLY)
    stage = '应用后复核'
    if (!valid()) {
      throw new Error('操作中断或会话已变化')
    }
    if (!verify(await readHosts(access))) {
      throw new Error('读取结果与预期不符')
    }
    await checkPending(access, [])
    if (!valid()) {
      throw new Error('操作中断或会话已变化')
    }
    stage = '确认'
    await access.rpc('uci', 'confirm', NO_PARAMS)
  } catch (error) {
    throw new Error(`${stage}失败或结果未确认。${(error as Error).message}。若临时应用未获确认，路由器将尝试自动回滚。请等待 ${APPLY.timeout} 秒后重新读取配置核对。`)
  }
}
