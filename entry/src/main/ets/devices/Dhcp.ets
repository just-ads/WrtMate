import { common } from '@kit.AbilityKit'
import { preferences } from '@kit.ArkData'
import { uid } from '../model/Types'
import { ManagementAccess } from '../web/OpenWrtAuthManager'
import { RPC_UNSUPPORTED } from '../web/LuciProtocol'
import { ipv4 } from './LocalAddress'
import { LanDevice, LanSnapshot, macAddress, readLan, readNames, usable } from './Neighbors'

export interface Assignment {
  note: string
  name: string
  ip: string
}

export interface Host extends Assignment {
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
  owner: string
  canDelete: boolean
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

async function allowed(access: ManagementAccess, scope: string, object: string, method: string): Promise<boolean> {
  const query: PermissionQuery = { scope, object, function: method }
  const result = await access.rpc('session', 'access', query) as Permission
  if (typeof result.access !== 'boolean') {
    throw new Error('权限核对结果格式异常')
  }
  return result.access
}

async function requirePermission(access: ManagementAccess, scope: string, object: string, method: string): Promise<void> {
  if (!await allowed(access, scope, object, method)) {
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

// Only a random namespace is kept locally. Existing named and anonymous host
// records never become ours as a consequence of editing them.
async function ownerSection(ctx: common.UIAbilityContext, access: ManagementAccess, mac: string): Promise<string> {
  const store = await preferences.getPreferences(ctx, { name: 'dhcp_owners' })
  const key = access.service.routerId
  let token = await store.get(key, '')
  if (token === '') {
    token = uid().replace(/-/g, '')
    await store.put(key, token)
    await store.flush()
  }
  if (typeof token !== 'string' || !/^[0-9a-f]{32}$/i.test(token)) {
    throw new Error('无法确认 DHCP 记录归属')
  }
  return `wrtmate_${token}_${mac.replace(/:/g, '')}`
}

export async function prepareEdit(ctx: common.UIAbilityContext, access: ManagementAccess, client: LanDevice,
  hosts: Host[], valid: () => boolean, offline: boolean): Promise<EditState> {
  const current = matchHost(hosts, client.mac)
  const owner = await ownerSection(ctx, access, client.mac)
  if (hosts.some((host: Host) => host.section === owner && host !== current)) {
    throw new Error('DHCP 记录归属已变，请在 LuCI 核对')
  }
  const lan = await readLan(access)
  if (!valid()) {
    throw new Error('设备编辑已取消')
  }
  await readNames(access, lan.occupied)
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
  await checkPending(access, [])
  await requirePermission(access, 'uci', 'dhcp', 'write')
  await requirePermission(access, 'ubus', 'uci', current ? 'set' : 'add')
  await requirePermission(access, 'ubus', 'uci', 'apply')
  await requirePermission(access, 'ubus', 'uci', 'confirm')
  const canDelete = current !== undefined && current.section === owner && !current.extra &&
    await allowed(access, 'ubus', 'uci', 'delete')
  return { lan, hosts, leases, current, client, offline, owner, canDelete }
}

function emptyAssignment(draft: Assignment): boolean {
  return !draft.note && !draft.name && !draft.ip
}

export function conflict(state: EditState, draft: Assignment): string {
  const name = draft.name.toLowerCase()
  if (state.current?.section === state.owner && !state.current.extra && emptyAssignment(draft) && !state.canDelete) {
    return RPC_UNSUPPORTED
  }
  if (Array.from(draft.note).length > 64 || /[\u0000-\u001f\u007f-\u009f\u2028\u2029]/.test(draft.note)) {
    return '设备备注限 64 个字符，不能包含换行或控制字符。'
  }
  if (draft.name && !/^[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$/.test(draft.name)) {
    return '主机名限 1–63 个英文字母、数字或短横线，首尾不能为短横线。'
  }
  if (draft.ip && !usable(state.lan, draft.ip)) {
    return '请使用所在 LAN 的有效 IPv4，不能使用网关、网络或广播地址。'
  }
  for (const other of state.lan.occupied.concat(state.leases)) {
    if (other.mac !== state.client.mac) {
      if (name && name === other.name.toLowerCase()) {
        return '该主机名已被其他设备使用。'
      }
      if (draft.ip && draft.ip === other.ip) {
        return '该 IPv4 已被其他设备占用。'
      }
    }
  }
  for (const other of state.hosts) {
    if (other.section !== state.current?.section) {
      if (name && name === other.name.toLowerCase()) {
        return '该主机名已在其他 DHCP 记录中使用。'
      }
      if (draft.ip && draft.ip === other.ip) {
        return '该 IPv4 已为其他设备预留。'
      }
    }
  }
  return ''
}

function mutation(state: EditState, draft: Assignment): Mutation {
  const host = state.current
  const section = host?.section ?? state.owner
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
    if (host.section === state.owner && !host.extra && emptyAssignment(draft)) {
      return { method: 'delete', params, delta: [['remove', section]] }
    }
  }
  // libuci treats a set to the empty string as deleting that option. Keeping
  // all fields in one RPC avoids a partial set/delete pair.
  if (draft.note !== (host?.note ?? '')) {
    values[NOTE] = draft.note
    delta.push(draft.note ? ['set', section, NOTE, draft.note] : ['remove', section, NOTE])
  }
  if (draft.name !== (host?.name ?? '')) {
    values['name'] = draft.name
    delta.push(draft.name ? ['set', section, 'name', draft.name] : ['remove', section, 'name'])
  }
  if (draft.ip !== (host?.ip ?? '')) {
    values['ip'] = draft.ip
    delta.push(draft.ip ? ['set', section, 'ip', draft.ip] : ['remove', section, 'ip'])
  }
  if (!Object.keys(values).length || (!host && emptyAssignment(draft))) {
    throw new Error('没有需要提交的变更')
  }
  params.values = values
  return { method: host ? 'set' : 'add', params, delta }
}

export async function saveEdit(ctx: common.UIAbilityContext, access: ManagementAccess, state: EditState,
  draft: Assignment, valid: () => boolean): Promise<void> {
  const sameSession = access.sessionGuard()
  const latest = await prepareEdit(ctx, access, state.client, state.hosts, valid, state.offline)
  latest.hosts = await readHosts(access, state.current ? '' : state.owner)
  latest.current = matchHost(latest.hosts, state.client.mac)
  if (latest.lan.gateway !== state.lan.gateway || latest.lan.prefix !== state.lan.prefix ||
    latest.lan.device !== state.lan.device || latest.owner !== state.owner ||
    latest.current?.signature !== state.current?.signature) {
    throw new Error('LAN 或 DHCP 配置已变化，请重新读取后核对')
  }
  const message = conflict(latest, draft)
  if (message) {
    throw new Error(message)
  }
  const change = mutation(latest, draft)
  await checkPending(access, [])
  if (!valid() || !sameSession()) {
    throw new Error('设备编辑已中断或会话已变化，请重新读取配置核对。')
  }
  try {
    await access.rpc('uci', change.method, change.params)
    await checkPending(access, change.delta)
  } catch (error) {
    throw new Error(`保存失败或结果未确认，未应用。${(error as Error).message}。请重新读取配置核对。`)
  }
  if (!valid() || !sameSession()) {
    throw new Error('已暂存但未应用，请先在 LuCI 核对待应用变更。')
  }
  let stage = '临时应用'
  try {
    await access.rpc('uci', 'apply', APPLY)
    stage = '应用后复核'
    if (!valid() || !sameSession()) {
      throw new Error('操作中断或会话已变化')
    }
    const result = matchHost(await readHosts(access), state.client.mac)
    if (change.method === 'delete' ? !!result : (!result || result.section !== (latest.current?.section ?? latest.owner) ||
      result.note !== draft.note || result.name !== draft.name || result.ip !== draft.ip)) {
      throw new Error('读取结果与预期不符')
    }
    await checkPending(access, [])
    if (!valid() || !sameSession()) {
      throw new Error('操作中断或会话已变化')
    }
    stage = '确认'
    await access.rpc('uci', 'confirm', NO_PARAMS)
  } catch (error) {
    throw new Error(`${stage}失败或结果未确认。${(error as Error).message}。若临时应用未获确认，路由器将尝试自动回滚。请等待 ${APPLY.timeout} 秒后重新读取配置核对。`)
  }
}
