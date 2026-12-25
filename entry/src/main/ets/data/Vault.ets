import { util } from '@kit.ArkTS'
import { asset } from '@kit.AssetStoreKit'
import { BusinessError } from '@kit.BasicServicesKit'
import { AuthType, BasicPair, Credential, ServiceEndpoint } from '../model/Types'

// Hold the queue through the whole read/modify/write, including migration. A
// failed operation still rejects its caller but must not poison the next one.
let pending: Promise<void> = Promise.resolve()

function serialized<T>(operation: () => Promise<T>): Promise<T> {
  const result = pending.then(operation)
  pending = result.then(() => undefined, () => undefined)
  return result
}

function validPair(pair: BasicPair, basic: boolean): boolean {
  return !!pair && typeof pair.username === 'string' && !!pair.username.trim() &&
    (!basic || !pair.username.includes(':')) && typeof pair.password === 'string' && !!pair.password
}

// A dedicated label lets us count and erase even orphaned credentials without
// retrieving secrets or touching other assets owned by this application.
function credentialGroup(): asset.AssetMap {
  const query: asset.AssetMap = new Map<asset.Tag, asset.Value>()
  query.set(asset.Tag.DATA_LABEL_NORMAL_1, util.TextEncoder.create().encodeInto('wrtshell.credentials'))
  return query
}

function credentialQuery(id: string): asset.AssetMap {
  if (!id) {
    throw new Error('服务标识不能为空')
  }
  const query = credentialGroup()
  query.set(asset.Tag.ALIAS, util.TextEncoder.create().encodeInto(`cred_${id}`))
  return query
}

async function find(query: asset.AssetMap): Promise<asset.AssetMap[]> {
  try {
    return await asset.query(query)
  } catch (error) {
    if ((error as BusinessError).code === asset.ErrorCode.NOT_FOUND) {
      return []
    }
    throw new Error(`AssetStore 查询失败：${(error as BusinessError).code}`)
  }
}

async function readRecord(id: string): Promise<Credential | undefined> {
  const query = credentialQuery(id)
  query.set(asset.Tag.RETURN_TYPE, asset.ReturnType.ALL)
  const rows = await find(query)
  if (!rows.length) {
    return undefined
  }
  const bytes = rows[0].get(asset.Tag.SECRET)
  if (!(bytes instanceof Uint8Array)) {
    throw new Error('凭据内容缺失')
  }
  try {
    const value = JSON.parse(util.TextDecoder.create().decodeToString(bytes)) as Credential
    if (!value || typeof value.username !== 'string' || typeof value.password !== 'string' ||
      typeof value.secret !== 'string' || typeof value.customLoginJs !== 'string' ||
      (value.managementVersion !== undefined && value.managementVersion !== 1) ||
      (value.lanBasic !== undefined && !validPair(value.lanBasic, true)) ||
      (value.wanBasic !== undefined && !validPair(value.wanBasic, true)) ||
      (value.scriptLogin !== undefined && !validPair(value.scriptLogin, false))) {
      throw new Error('凭据格式错误')
    }
    return value
  } catch (error) {
    // Do not propagate parser diagnostics containing the decrypted input.
    throw new Error('无法解析加密凭据')
  } finally {
    bytes.fill(0)
  }
}

export async function readCredential(id: string): Promise<Credential | undefined> {
  const value = await readRecord(id)
  if (!value || value.managementVersion === undefined) {
    return value
  }
  // The legacy Web script must never receive the saved management login.
  return { username: value.scriptLogin?.username ?? '', password: value.scriptLogin?.password ?? '',
    secret: value.secret, customLoginJs: value.customLoginJs }
}

async function writeRecord(id: string, value: Credential, mode: 'update' | 'create' | 'overwrite'): Promise<void> {
  const query = credentialQuery(id)
  const attributes: asset.AssetMap = mode === 'update' ? new Map<asset.Tag, asset.Value>() : query
  const bytes = util.TextEncoder.create().encodeInto(JSON.stringify(value))
  attributes.set(asset.Tag.SECRET, bytes)
  try {
    if (mode === 'update') {
      await asset.update(query, attributes)
    } else {
      attributes.set(asset.Tag.ACCESSIBILITY, asset.Accessibility.DEVICE_UNLOCKED)
      attributes.set(asset.Tag.CONFLICT_RESOLUTION, mode === 'create' ? asset.ConflictResolution.THROW_ERROR :
        asset.ConflictResolution.OVERWRITE)
      await asset.add(attributes)
    }
  } finally {
    bytes.fill(0)
  }
}

export async function saveCredential(id: string, value: Credential): Promise<void> {
  return serialized(() => writeRecord(id, value, 'overwrite'))
}

function normalizeManagement(value: Credential, auth: AuthType, lan: boolean, wan: boolean): void {
  if (value.managementVersion === 1) {
    return
  }
  // Only unversioned 1.0 records use authType to identify the original pair.
  // Never infer a missing channel from another channel on subsequent reads.
  if (value.lanBasic || value.wanBasic || value.scriptLogin) {
    throw new Error('节点凭据版本缺失')
  }
  if (auth === 'basic_auth') {
    if ((!lan && !wan) || !validPair(value, true)) {
      throw new Error('原反代地址或凭据不完整')
    }
    if (lan) {
      value.lanBasic = { username: value.username, password: value.password }
    }
    if (wan) {
      value.wanBasic = { username: value.username, password: value.password }
    }
  } else if (auth === 'custom_js' && (value.username || value.password)) {
    if (!validPair(value, false) || !value.customLoginJs.trim()) {
      throw new Error('原网页脚本凭据不完整')
    }
    value.scriptLogin = { username: value.username, password: value.password }
  } else if (auth !== 'luci_form' && (value.username || value.password)) {
    throw new Error('无法识别原节点凭据用途')
  }
  if (auth !== 'luci_form') {
    value.username = ''
    value.password = ''
  }
  value.managementVersion = 1
}

// Capture the persisted endpoint before joining the queue. Editor drafts must
// never supply the addresses used to split a legacy Basic account.
async function management(service: ServiceEndpoint, login?: BasicPair, beforeCommit?: () => void): Promise<Credential | undefined> {
  if (service.source !== 'core_luci') {
    throw new Error('非节点管理服务')
  }
  const id = service.id
  const auth = service.authType
  const lan = !!service.lanUrl.trim()
  const wan = !!service.wanUrl.trim()
  return serialized(async (): Promise<Credential | undefined> => {
    const value = await readRecord(id)
    beforeCommit?.()
    if (!value) {
      if (!login) {
        return undefined
      }
      const created: Credential = {
        managementVersion: 1, username: login.username, password: login.password, secret: '', customLoginJs: ''
      }
      await writeRecord(id, created, 'create')
      return created
    }
    const migrate = value.managementVersion === undefined && auth === 'basic_auth'
    normalizeManagement(value, auth, lan, wan)
    if (login) {
      value.username = login.username
      value.password = login.password
    }
    if (login || migrate) {
      // Exactly one atomic replacement: no remove/add gap or half-migrated pair.
      await writeRecord(id, value, 'update')
    }
    return value
  })
}

export async function readManagement(service: ServiceEndpoint): Promise<Credential | undefined> {
  return management(service)
}

export async function saveManagementLogin(service: ServiceEndpoint, username: string, password: string,
  beforeCommit: () => void): Promise<void> {
  if (!username.trim() || !password) {
    throw new Error('管理账号和密码不能为空')
  }
  await management(service, { username, password }, beforeCommit)
}

async function erase(query: asset.AssetMap): Promise<void> {
  try {
    await asset.remove(query)
  } catch (error) {
    if ((error as BusinessError).code !== asset.ErrorCode.NOT_FOUND) {
      throw new Error(`AssetStore 删除失败：${(error as BusinessError).code}`)
    }
  }
}

export async function removeCredential(id: string): Promise<void> {
  return serialized(() => erase(credentialQuery(id)))
}

export async function clearCredentials(): Promise<void> {
  return serialized(() => erase(credentialGroup()))
}

export async function countCredentials(): Promise<number> {
  const query = credentialGroup()
  query.set(asset.Tag.RETURN_TYPE, asset.ReturnType.ATTRIBUTES)
  const limit = 50
  query.set(asset.Tag.RETURN_LIMIT, limit)
  let count = 0
  while (true) {
    if (count > 0) {
      query.set(asset.Tag.RETURN_OFFSET, count)
    }
    const rows = await find(query)
    count += rows.length
    if (rows.length < limit) {
      return count
    }
  }
}
