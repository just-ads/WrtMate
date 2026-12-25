import { LanDevice, LanSnapshot, usable } from './Neighbors'
import { Host } from './Dhcp'

export interface KnownDevice extends LanDevice {
  online: boolean
  missed: boolean
  reserved: string
}

function deviceFor(devices: Map<string, KnownDevice>, mac: string): KnownDevice {
  let device = devices.get(mac)
  if (!device) {
    device = { mac: mac, ip: '', name: '', online: false, missed: false, reserved: '' }
    devices.set(mac, device)
  }
  return device
}

export function mergeDevices(lan: LanSnapshot, leases: LanDevice[], hosts: Host[],
  previous: KnownDevice[]): KnownDevice[] {
  const devices = new Map<string, KnownDevice>()
  for (const neighbor of lan.online) {
    if (!neighbor.mac) continue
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
    if (!device.name && lease.name !== '*') device.name = lease.name
  }
  for (const host of hosts) {
    if (host.ip && !usable(lan, host.ip)) continue
    for (const mac of host.macs) {
      if (!mac) continue
      const device = deviceFor(devices, mac)
      device.name = host.note || host.name || device.name
      device.reserved = device.reserved || host.ip
    }
  }

  const online: KnownDevice[] = []
  const offline: KnownDevice[] = []
  for (const old of previous) {
    if (!old.mac) continue
    let current = devices.get(old.mac)
    if (old.online && !old.missed && !current?.online) {
      const source = current || old
      current = {
        mac: source.mac, ip: source.ip, name: source.name, reserved: source.reserved, online: true, missed: true
      }
    }
    if (current) {
      (current.online ? online : offline).push(current)
    }
    devices.delete(old.mac)
  }
  devices.forEach((device: KnownDevice) => {
    (device.online ? online : offline).push(device)
  })
  return online.concat(offline)
}
