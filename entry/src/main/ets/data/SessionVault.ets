import { util } from '@kit.ArkTS'
import { asset } from '@kit.AssetStoreKit'
import { BusinessError } from '@kit.BasicServicesKit'

export interface StoredSession {
  routerId: string
  serviceId: string
  channel: string
  page: string
  name: string
  sid: string
  path: string
  username: string
}

const SESSION_ALIAS = 'ubus_session'
let pending: Promise<void> = Promise.resolve()

function serialized<T>(operation: () => Promise<T>): Promise<T> {
  const result = pending.then(operation)
  pending = result.then(() => undefined, () => undefined)
  return result
}

function blockAlias(routerId: string): string {
  if (!routerId) {
    throw new Error('路由器标识不能为空')
  }
  return `ubus_block_${routerId}`
}

function record(alias: string): asset.AssetMap {
  const query: asset.AssetMap = new Map<asset.Tag, asset.Value>()
  const encoder = util.TextEncoder.create()
  query.set(asset.Tag.DATA_LABEL_NORMAL_1, encoder.encodeInto('wrtshell.ubus'))
  query.set(asset.Tag.ALIAS, encoder.encodeInto(alias))
  return query
}

async function find(alias: string, returnType: asset.ReturnType): Promise<asset.AssetMap | undefined> {
  const query = record(alias)
  query.set(asset.Tag.RETURN_TYPE, returnType)
  try {
    const rows = await asset.query(query)
    return rows[0]
  } catch (error) {
    if ((error as BusinessError).code === asset.ErrorCode.NOT_FOUND) {
      return undefined
    }
    throw new Error('会话资产查询失败')
  }
}

async function overwrite(alias: string, bytes: Uint8Array): Promise<void> {
  try {
    const attributes = record(alias)
    attributes.set(asset.Tag.SECRET, bytes)
    attributes.set(asset.Tag.ACCESSIBILITY, asset.Accessibility.DEVICE_UNLOCKED)
    attributes.set(asset.Tag.SYNC_TYPE, asset.SyncType.NEVER)
    attributes.set(asset.Tag.CONFLICT_RESOLUTION, asset.ConflictResolution.OVERWRITE)
    await asset.add(attributes)
  } catch (error) {
    throw new Error('会话资产写入失败')
  } finally {
    bytes.fill(0)
  }
}

async function erase(alias: string): Promise<void> {
  try {
    await asset.remove(record(alias))
  } catch (error) {
    if ((error as BusinessError).code !== asset.ErrorCode.NOT_FOUND) {
      throw new Error('会话资产删除失败')
    }
  }
}

function valid(value: StoredSession): boolean {
  return !!value && typeof value.routerId === 'string' && typeof value.serviceId === 'string' &&
    typeof value.channel === 'string' && typeof value.page === 'string' && typeof value.name === 'string' &&
    typeof value.path === 'string' && typeof value.username === 'string' && typeof value.sid === 'string' &&
    /^[0-9a-fA-F]{32}$/.test(value.sid) && !/^0{32}$/.test(value.sid)
}

function decode(bytes: asset.Value | undefined): StoredSession | undefined {
  if (!(bytes instanceof Uint8Array)) {
    return undefined
  }
  try {
    const value = JSON.parse(util.TextDecoder.create().decodeToString(bytes)) as StoredSession
    return valid(value) && Object.keys(value).length === 8 ? value : undefined
  } catch (error) {
    // Parser diagnostics may include decrypted data. The caller removes the invalid record.
    return undefined
  } finally {
    bytes.fill(0)
  }
}

export function readSession(): Promise<StoredSession | undefined> {
  return serialized<StoredSession | undefined>(async () => {
    const row = await find(SESSION_ALIAS, asset.ReturnType.ALL)
    if (!row) {
      return undefined
    }
    const value = decode(row.get(asset.Tag.SECRET))
    if (!value) {
      await erase(SESSION_ALIAS)
    }
    return value
  })
}

export function storeSession(value: StoredSession): Promise<void> {
  // Snapshot only the allowed fields before waiting for other operations.
  const snapshot: StoredSession = {
    routerId: value.routerId, serviceId: value.serviceId, channel: value.channel, page: value.page,
    name: value.name, sid: value.sid, path: value.path, username: value.username
  }
  return serialized<void>(async () => {
    if (!valid(snapshot)) {
      throw new Error('会话格式错误')
    }
    await overwrite(SESSION_ALIAS, util.TextEncoder.create().encodeInto(JSON.stringify(snapshot)))
  })
}

export function eraseSession(): Promise<void> {
  return serialized<void>(() => erase(SESSION_ALIAS))
}

export function loginBlocked(routerId: string): Promise<boolean> {
  return serialized<boolean>(async () => {
    return (await find(blockAlias(routerId), asset.ReturnType.ATTRIBUTES)) !== undefined
  })
}

export function setLoginBlocked(routerId: string, blocked: boolean): Promise<void> {
  return serialized<void>(async () => {
    const alias = blockAlias(routerId)
    if (blocked) {
      await overwrite(alias, new Uint8Array([1]))
    } else {
      await erase(alias)
    }
  })
}
