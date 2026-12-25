import { url, util } from '@kit.ArkTS'
import { asset } from '@kit.AssetStoreKit'
import { BusinessError } from '@kit.BasicServicesKit'
import { cryptoFramework } from '@kit.CryptoArchitectureKit'

export interface SshTarget {
  host: string
  port: number
  username: string
  useLuci?: boolean
}

export function sameAccount(a: SshTarget, b: SshTarget): boolean {
  return a.host === b.host && a.port === b.port && a.username === b.username
}

function normalizeHost(input: string): string {
  const host = input.trim().toLowerCase()
  if (host.includes(':')) {
    const literal = host.startsWith('[') && host.endsWith(']') ? host.slice(1, -1) : host
    if (/^[a-f0-9:.]+$/.test(literal)) {
      try {
        const name = url.URL.parseURL(`http://[${literal}]/`).hostname
        if (name.includes(':')) {
          return name.replace(/^\[|\]$/g, '')
        }
      } catch (error) {
        throw new Error('IPv6 地址无效')
      }
    }
  } else if (/^[0-9.]+$/.test(host)) {
    const octets = host.split('.')
    if (octets.length === 4 && octets.every((s: string) => /^(0|[1-9]\d{0,2})$/.test(s) && Number(s) <= 255)) {
      return host
    }
  } else if (host.length <= 253 && host.split('.').every((s: string) =>
    /^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$/.test(s))) {
    return host
  }
  throw new Error('请填写域名或 IP，不含协议、端口和路径')
}

export function sshTarget(host: string, port: string, username: string): SshTarget {
  const name = normalizeHost(host)
  if (!/^\d{1,5}$/.test(port) || Number(port) < 1 || Number(port) > 65535) {
    throw new Error('端口范围为 1–65535')
  }
  if (!username.trim() || /[\x00-\x1f\x7f]/.test(username)) {
    throw new Error('请填写有效用户名')
  }
  return { host: name, port: Number(port), username: username.trim() }
}

let pending: Promise<void> = Promise.resolve()

function serialized<T>(operation: () => Promise<T>): Promise<T> {
  const result = pending.then(operation)
  pending = result.then(() => undefined, () => undefined)
  return result
}

function encode(value: string): Uint8Array {
  return util.TextEncoder.create().encodeInto(value)
}

function digest(value: string): Uint8Array {
  const md = cryptoFramework.createMd('SHA256')
  md.updateSync({ data: encode(value) })
  return md.digestSync().data
}

// The critical label covers all SSH records, including pins for previous targets.
function group(nodeId: string): asset.AssetMap {
  if (!nodeId) {
    throw new Error('缺少 SSH 节点')
  }
  const query: asset.AssetMap = new Map<asset.Tag, asset.Value>()
  query.set(asset.Tag.DATA_LABEL_CRITICAL_1, digest(`wrtmate.ssh:${nodeId}`))
  return query
}

function record(nodeId: string, kind: string, key: string = ''): asset.AssetMap {
  const query = group(nodeId)
  const suffix = new util.Base64Helper().encodeToStringSync(digest(JSON.stringify([nodeId, key])))
  query.set(asset.Tag.ALIAS, encode(`ssh_${kind}_${suffix}`))
  return query
}

function passwordQuery(nodeId: string, target?: SshTarget): asset.AssetMap {
  const query = target ? record(nodeId, 'password', JSON.stringify([target.host, String(target.port), target.username])) :
    group(nodeId)
  query.set(asset.Tag.DATA_LABEL_NORMAL_1, encode('wrtshell.credentials'))
  return query
}

// Only fixed operation names and numeric status codes may reach the SSH form.
export class SshStorageError extends Error {
  constructor(message: string, cause?: BusinessError) {
    const code = cause?.code
    super(typeof code === 'number' && Number.isInteger(code) ? `${message}（错误码 ${code}）` : message)
  }
}

async function find(query: asset.AssetMap, type: asset.ReturnType): Promise<asset.AssetMap[]> {
  query.set(asset.Tag.RETURN_TYPE, type)
  try {
    return await asset.query(query)
  } catch (error) {
    if ((error as BusinessError).code === asset.ErrorCode.NOT_FOUND) {
      return []
    }
    throw new SshStorageError('无法读取 SSH 安全存储', error as BusinessError)
  }
}

async function read(query: asset.AssetMap): Promise<string | undefined> {
  const rows = await find(query, asset.ReturnType.ALL)
  if (!rows.length) {
    return undefined
  }
  const bytes = rows[0].get(asset.Tag.SECRET)
  if (!(bytes instanceof Uint8Array) || !bytes.length) {
    throw new Error('SSH 记录内容缺失')
  }
  try {
    return util.TextDecoder.create().decodeToString(bytes)
  } finally {
    bytes.fill(0)
  }
}

async function write(query: asset.AssetMap, value: string, failure: string): Promise<void> {
  const bytes = encode(value)
  try {
    if (bytes.length > 1024) {
      throw new SshStorageError(`${failure}：内容超过安全存储的 1024 字节限制`)
    }
    query.set(asset.Tag.SECRET, bytes)
    query.set(asset.Tag.ACCESSIBILITY, asset.Accessibility.DEVICE_UNLOCKED)
    query.set(asset.Tag.CONFLICT_RESOLUTION, asset.ConflictResolution.OVERWRITE)
    await asset.add(query)
  } catch (error) {
    if (error instanceof SshStorageError) {
      throw error
    }
    throw new SshStorageError(failure, error as BusinessError)
  } finally {
    bytes.fill(0)
  }
}

async function erase(query: asset.AssetMap): Promise<void> {
  // AssetStore accepts critical labels for queries, but not for removal.
  const rows = await find(query, asset.ReturnType.ATTRIBUTES)
  for (const row of rows) {
    const alias = row.get(asset.Tag.ALIAS)
    if (!(alias instanceof Uint8Array) || !alias.length) {
      throw new SshStorageError('无法清除旧 SSH 记录：缺少记录别名')
    }
    const key: asset.AssetMap = new Map<asset.Tag, asset.Value>()
    key.set(asset.Tag.ALIAS, alias)
    try {
      await asset.remove(key)
    } catch (error) {
      if ((error as BusinessError).code !== asset.ErrorCode.NOT_FOUND) {
        throw new SshStorageError('无法清除旧 SSH 记录', error as BusinessError)
      }
    }
  }
}

async function load(nodeId: string): Promise<SshTarget | undefined> {
  const text = await read(record(nodeId, 'config'))
  if (text === undefined) {
    return undefined
  }
  try {
    const target = JSON.parse(text) as SshTarget
    if (typeof target.port !== 'number' || (target.useLuci !== undefined && typeof target.useLuci !== 'boolean')) {
      throw new Error('SSH 配置类型错误')
    }
    const result = sshTarget(target.host, String(target.port), target.username)
    if (target.useLuci) {
      result.useLuci = true
    }
    return result
  } catch (error) {
    throw new SshStorageError('SSH 配置格式错误')
  }
}

export async function readSsh(nodeId: string): Promise<SshTarget | undefined> {
  return serialized(() => load(nodeId))
}

export async function hasSshPassword(nodeId: string, target: SshTarget): Promise<boolean> {
  return serialized(async () => (await find(passwordQuery(nodeId, target), asset.ReturnType.ATTRIBUTES)).length > 0)
}

export async function readSshPassword(nodeId: string, target: SshTarget): Promise<string | undefined> {
  return serialized(() => read(passwordQuery(nodeId, target)))
}

export async function saveSsh(nodeId: string, target: SshTarget, remember: boolean, password: string): Promise<void> {
  return serialized(async () => {
    if (target.useLuci && (remember || password)) {
      throw new SshStorageError('使用 LuCI 登录密码时不能同时设置 SSH 密码')
    }
    const old = await load(nodeId)
    const unchanged = old !== undefined && sameAccount(old, target)
    if (remember && !password && (!unchanged ||
      !(await find(passwordQuery(nodeId, target), asset.ReturnType.ATTRIBUTES)).length)) {
      throw new SshStorageError('已保存的 SSH 密码不可用，请重新输入')
    }
    if (old && (!remember || !unchanged)) {
      await erase(passwordQuery(nodeId))
    }
    if (!unchanged || old?.useLuci !== target.useLuci) {
      await write(record(nodeId, 'config'), JSON.stringify(target), '无法写入 SSH 连接配置')
    }
    if (remember && password) {
      await write(passwordQuery(nodeId, target), password, '无法写入 SSH 密码')
    }
  })
}

function pin(nodeId: string, target: SshTarget): asset.AssetMap {
  return record(nodeId, 'hostkey', `${target.host}:${target.port}`)
}

export function validFingerprint(value: string): boolean {
  return /^SHA256:[A-Za-z0-9+/]{43}=?$/.test(value)
}

async function loadPin(nodeId: string, target: SshTarget): Promise<string> {
  const value = await read(pin(nodeId, target))
  if (value !== undefined && !validFingerprint(value)) {
    throw new Error('SSH 指纹格式错误')
  }
  return value ?? ''
}

export async function readSshPin(nodeId: string, target: SshTarget): Promise<string> {
  return serialized(() => loadPin(nodeId, target))
}

export async function trustSsh(nodeId: string, target: SshTarget, previous: string, value: string,
  current: () => boolean): Promise<void> {
  return serialized(async () => {
    if (!validFingerprint(value) || await loadPin(nodeId, target) !== previous || !current()) {
      throw new Error('SSH 指纹记录已变化')
    }
    // Do not yield between checking the live connection and committing its key.
    const attributes = pin(nodeId, target)
    attributes.set(asset.Tag.SECRET, encode(value))
    attributes.set(asset.Tag.ACCESSIBILITY, asset.Accessibility.DEVICE_UNLOCKED)
    attributes.set(asset.Tag.CONFLICT_RESOLUTION, previous ? asset.ConflictResolution.OVERWRITE :
      asset.ConflictResolution.THROW_ERROR)
    asset.addSync(attributes)
  })
}

export async function removeSsh(nodeId: string): Promise<void> {
  return serialized(() => erase(group(nodeId)))
}
