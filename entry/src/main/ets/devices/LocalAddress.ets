import { connection } from '@kit.NetworkKit'
import { ManagementAccess } from '../web/OpenWrtAuthManager'

export function ipv4(text: string): number {
  const parts = text.split('.')
  if (parts.length !== 4) {
    return -1
  }
  let value = 0
  for (const part of parts) {
    const octet = Number(part)
    if (!Number.isInteger(octet) || octet < 0 || octet > 255 || String(octet) !== part) {
      return -1
    }
    value = value * 256 + octet
  }
  return value
}

export function network(ip: number, prefix: number): number {
  const size = Math.pow(2, 32 - prefix)
  return Math.floor(ip / size) * size
}

function overlaps(link: connection.LinkAddress, router: number, prefix: number): boolean {
  const ip = ipv4(link.address.address)
  const common = Math.min(prefix, link.prefixLength)
  return ip >= 0 && network(ip, common) === network(router, common)
}

function directAddress(props: connection.ConnectionProperties, gateway: string, router: number,
  prefix: number): string {
  const links = props.linkAddresses.filter((link: connection.LinkAddress) => overlaps(link, router, prefix))
  if (!props.interfaceName || links.length !== 1 || links[0].prefixLength !== prefix) {
    return ''
  }
  const address = links[0].address.address
  const ip = ipv4(address)
  const base = network(router, prefix)
  const broadcast = base + Math.pow(2, 32 - prefix) - 1
  if (ip === router || ip <= base || ip >= broadcast || router <= base || router >= broadcast) {
    return ''
  }

  let hasDefault = false
  let hasDirect = false
  for (const route of props.routes) {
    const dest = route.destination
    if (!overlaps(dest, router, prefix)) {
      continue
    }
    if (route.interface !== props.interfaceName) {
      return ''
    }
    if (dest.prefixLength === 0) {
      if (hasDefault || !route.isDefaultRoute || dest.address.address !== '0.0.0.0' ||
        !route.hasGateway || route.gateway.address !== gateway) {
        return ''
      }
      hasDefault = true
    } else {
      if (hasDirect || route.hasGateway || route.isDefaultRoute || dest.prefixLength !== prefix ||
        ipv4(dest.address.address) !== base) {
        return ''
      }
      hasDirect = true
    }
  }
  return hasDefault && hasDirect ? address : ''
}

export async function localAddress(access: ManagementAccess, gateway: string, prefix: number): Promise<string> {
  const router = ipv4(gateway)
  const origin = /^https?:\/\/([0-9.]+)(?::[0-9]+)?$/.exec(access.origin)
  if (access.channel !== 'lan' || !origin || origin[1] !== gateway || router < 0 ||
    !Number.isInteger(prefix) || prefix > 30) {
    return ''
  }
  // The entire advertised subnet must fit inside one RFC 1918 block.
  const privatePrefix = gateway.startsWith('10.') ? 8 : (gateway.startsWith('192.168.') ? 16 :
    (network(router, 12) === ipv4('172.16.0.0') ? 12 : 33))
  if (prefix < privatePrefix) {
    return ''
  }

  try {
    const current = await connection.getDefaultNet()
    if (current.netId <= 0) {
      return ''
    }
    const caps = await connection.getNetCapabilities(current)
    const types = caps.bearerTypes
    if (types.length !== 1 || (types[0] !== connection.NetBearType.BEARER_WIFI &&
      types[0] !== connection.NetBearType.BEARER_ETHERNET) ||
      !caps.networkCap?.includes(connection.NetCap.NET_CAPABILITY_NOT_VPN)) {
      return ''
    }
    let address = ''
    const nets = await connection.getAllNets()
    for (const net of nets) {
      const props = await connection.getConnectionProperties(net)
      if (net.netId === current.netId) {
        address = directAddress(props, gateway, router, prefix)
        if (!address) {
          return ''
        }
      } else {
        const other = await connection.getNetCapabilities(net)
        if (other.bearerTypes.includes(connection.NetBearType.BEARER_VPN) ||
          props.linkAddresses.some((link: connection.LinkAddress) => overlaps(link, router, prefix)) ||
          props.routes.some((route: connection.RouteInfo) => route.destination.prefixLength > 0 &&
            overlaps(route.destination, router, prefix))) {
          return ''
        }
      }
    }
    const latest = await connection.getDefaultNet()
    return latest.netId === current.netId ? address : ''
  } catch {
    // An incomplete network snapshot cannot establish a direct LAN connection.
    return ''
  }
}
