import { LanDevice, LanSnapshot, usable } from './Neighbors'
import { Host } from './Dhcp'

const OFFLINE_AFTER_MS = 60_000

export interface KnownDevice extends LanDevice {
  alias: string
  note: string
  nameFromDhcp: boolean
  online: boolean
  missed: boolean
  reserved: string
}

export function deviceDisplayName(device: KnownDevice | undefined): string {
  return device?.alias || (device?.nameFromDhcp ? device.name : device?.note || device?.name) || '未命名设备'
}

function applyDhcpName(device: KnownDevice, name: string): void {
  const hostname = name.trim()
  if (!hostname || hostname === '*') return
  device.name = hostname
  device.nameFromDhcp = true
}

export interface RemovedDevice {
  mac: string
  waitOffline: boolean
}

export interface DeviceHistory {
  rows: KnownDevice[]
  removed: RemovedDevice[]
  lastSeen: Map<string, number>
}

export function forgetDevice(history: DeviceHistory, client: KnownDevice): DeviceHistory {
  const rows = history.rows.filter((row: KnownDevice) => row.mac !== client.mac)
  const removed = history.removed.filter((row: RemovedDevice) => row.mac !== client.mac)
  removed.push({ mac: client.mac, waitOffline: client.online })
  return { rows: rows, removed: removed, lastSeen: history.lastSeen }
}

function deviceFor(devices: Map<string, KnownDevice>, mac: string): KnownDevice {
  let device = devices.get(mac)
  if (!device) {
    device = { mac: mac, ip: '', name: '', nameFromDhcp: false, alias: '', note: '', online: false, missed: false, reserved: '' }
    devices.set(mac, device)
  }
  return device
}

export function mergeDevices(lan: LanSnapshot, leases: LanDevice[], hosts: Host[],
  previous: DeviceHistory, sampledAt: number): DeviceHistory {
  const devices = new Map<string, KnownDevice>()
  const lastSeen = new Map<string, number>()
  previous.lastSeen.forEach((time: number, mac: string) => {
    if (sampledAt - time < OFFLINE_AFTER_MS) lastSeen.set(mac, time)
  })
  for (const neighbor of lan.online) {
    if (!neighbor.mac) continue
    lastSeen.set(neighbor.mac, sampledAt)
    const device = deviceFor(devices, neighbor.mac)
    device.online = true
    device.ip = device.ip || neighbor.ip
    device.name = device.name || neighbor.name
  }
  for (const neighbor of lan.occupied) {
    if (!neighbor.mac) continue
    const device = deviceFor(devices, neighbor.mac)
    device.ip = device.ip || neighbor.ip
    device.name = device.name || neighbor.name
  }
  for (const lease of leases) {
    if (!lease.mac || !usable(lan, lease.ip)) continue
    const device = deviceFor(devices, lease.mac)
    if (!device.online) device.ip = lease.ip
    if (!device.nameFromDhcp) applyDhcpName(device, lease.name)
  }
  for (const host of hosts) {
    if (host.ip && !usable(lan, host.ip)) continue
    for (const mac of host.macs) {
      if (!mac) continue
      const device = deviceFor(devices, mac)
      applyDhcpName(device, host.name)
      device.note = device.note || host.note
      device.reserved = device.reserved || host.ip
    }
  }

  const removed: RemovedDevice[] = []
  for (const item of previous.removed) {
    const current = devices.get(item.mac)
    if (current?.online && !item.waitOffline) {
      current.note = ''
      continue
    }
    // 从本机恢复的删除标记没有采样时间，从首次采样开始等待离线。
    if (item.waitOffline && !previous.lastSeen.has(item.mac)) lastSeen.set(item.mac, sampledAt)
    removed.push({ mac: item.mac, waitOffline: item.waitOffline && lastSeen.has(item.mac) })
    devices.delete(item.mac)
  }

  const online: KnownDevice[] = []
  const offline: KnownDevice[] = []
  for (const old of previous.rows) {
    const current = deviceFor(devices, old.mac)
    // 历史 IP、租约和静态绑定都不能延长在线窗口。
    current.ip = current.ip || old.ip
    current.name = current.name || old.name
    current.alias = old.alias
    current.note = old.note
    current.missed = !current.online && lastSeen.has(old.mac)
    current.online = current.online || current.missed;
    (current.online ? online : offline).push(current)
    devices.delete(old.mac)
  }
  devices.forEach((device: KnownDevice) => {
    (device.online ? online : offline).push(device)
  })
  return { rows: online.concat(offline), removed: removed, lastSeen: lastSeen }
}
