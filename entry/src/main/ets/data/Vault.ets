import { util } from '@kit.ArkTS'
import { asset } from '@kit.AssetStoreKit'
import { BusinessError } from '@kit.BasicServicesKit'
import { Credential } from '../model/Types'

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

export async function readCredential(id: string): Promise<Credential | undefined> {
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
      typeof value.secret !== 'string' || typeof value.customLoginJs !== 'string') {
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

export async function saveCredential(id: string, value: Credential): Promise<void> {
  const attributes = credentialQuery(id)
  const bytes = util.TextEncoder.create().encodeInto(JSON.stringify(value))
  attributes.set(asset.Tag.SECRET, bytes)
  attributes.set(asset.Tag.ACCESSIBILITY, asset.Accessibility.DEVICE_UNLOCKED)
  attributes.set(asset.Tag.CONFLICT_RESOLUTION, asset.ConflictResolution.OVERWRITE)
  try {
    await asset.add(attributes)
  } finally {
    bytes.fill(0)
  }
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
  return erase(credentialQuery(id))
}

export async function clearCredentials(): Promise<void> {
  return erase(credentialGroup())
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
