import { common } from '@kit.AbilityKit'
import { util } from '@kit.ArkTS'
import { BusinessError } from '@kit.BasicServicesKit'
import { fileIo as fs } from '@kit.CoreFileKit'
import { DeviceHistory } from './KnownDevices'
import { ipv4 } from './LocalAddress'
import { LanDevice, macAddress } from './Neighbors'

interface SavedDevice extends LanDevice {
  alias: string
  note: string
}

interface SavedRemoval {
  mac: string
  waitOffline: boolean
}

interface SavedHistory {
  rows: SavedDevice[]
  removed: SavedRemoval[]
}

function encode(history: DeviceHistory): string {
  const data: SavedHistory = { rows: [], removed: [] }
  for (const row of history.rows) {
    data.rows.push({ mac: row.mac, ip: row.ip, name: row.name, alias: row.alias, note: row.note })
  }
  for (const item of history.removed) {
    data.removed.push({ mac: item.mac, waitOffline: item.waitOffline })
  }
  return JSON.stringify(data)
}

function decode(text: string): DeviceHistory {
  const data = JSON.parse(text) as SavedHistory
  if (!data || !Array.isArray(data.rows) || !Array.isArray(data.removed)) {
    throw new Error('设备历史格式错误')
  }
  const history: DeviceHistory = { rows: [], removed: [], lastSeen: new Map<string, number>() }
  const seen = new Set<string>()
  for (const row of data.rows) {
    if (!row || typeof row.mac !== 'string' || !row.mac || macAddress(row.mac) !== row.mac || seen.has(row.mac) ||
      typeof row.ip !== 'string' || (row.ip !== '' && ipv4(row.ip) < 0) || typeof row.name !== 'string' ||
      typeof row.alias !== 'string' || typeof row.note !== 'string') {
      throw new Error('设备历史记录无效')
    }
    seen.add(row.mac)
    history.rows.push({ mac: row.mac, ip: row.ip, name: row.name, nameFromDhcp: false, alias: row.alias, note: row.note,
      reserved: '', online: false, missed: false })
  }
  for (const item of data.removed) {
    if (!item || typeof item.mac !== 'string' || !item.mac || macAddress(item.mac) !== item.mac ||
      seen.has(item.mac) || typeof item.waitOffline !== 'boolean') {
      throw new Error('设备删除记录无效')
    }
    seen.add(item.mac)
    history.removed.push({ mac: item.mac, waitOffline: item.waitOffline })
  }
  return history
}

export class DeviceStore {
  private path: string
  private saved: string | undefined = undefined

  constructor(ctx: common.UIAbilityContext, routerId: string) {
    if (!routerId) throw new Error('缺少路由器标识')
    this.path = `${ctx.filesDir}/devices-${encodeURIComponent(routerId)}.json`
  }

  load(): DeviceHistory {
    this.saved = undefined
    let text: string
    try {
      text = fs.readTextSync(this.path)
    } catch (error) {
      // 仅 ENOENT 表示首次使用；读取或解析失败时禁止覆盖原文件。
      if ((error as BusinessError).code !== 13900002) throw error as Error
      const empty: DeviceHistory = { rows: [], removed: [], lastSeen: new Map<string, number>() }
      this.saved = encode(empty)
      return empty
    }
    const history = decode(text)
    this.saved = text
    return history
  }

  async save(history: DeviceHistory): Promise<void> {
    if (this.saved === undefined) throw new Error('设备历史尚未成功读取')
    const text = encode(history)
    if (text === this.saved) return
    const bytes = util.TextEncoder.create('utf-8').encodeInto(text)
    const temp = this.path + '.tmp'
    const file = fs.openSync(temp, fs.OpenMode.WRITE_ONLY | fs.OpenMode.CREATE | fs.OpenMode.TRUNC)
    try {
      if (fs.writeSync(file.fd, bytes.buffer) !== bytes.byteLength) {
        throw new Error('设备历史写入不完整')
      }
    } finally {
      fs.closeSync(file)
    }
    fs.renameSync(temp, this.path)
    this.saved = text
  }
}
