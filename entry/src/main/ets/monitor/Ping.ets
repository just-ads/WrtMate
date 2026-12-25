import { ManagementAccess } from '../web/OpenWrtAuthManager'
import { checkCommandAccess } from '../web/LuciProtocol'

export function validTarget(value: string): boolean {
  if (!value || value.length > 253 || /[^A-Za-z0-9.\-]/.test(value)) {
    return false
  }
  const labels = value.split('.')
  if (/^[0-9.]+$/.test(value)) {
    return labels.length === 4 && labels.every((part: string) =>
      /^(0|[1-9][0-9]{0,2})$/.test(part) && Number(part) <= 255)
  }
  return labels.length >= 2 && /[A-Za-z]/.test(labels[labels.length - 1]) &&
    !labels.every((part: string) => /^(0x[0-9a-f]+|[0-9]+)$/i.test(part)) &&
    labels.every((part: string) => /^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$/i.test(part))
}

interface PingCommand {
  command: string
  params: string[]
}

interface PingReply {
  code?: number
  stdout?: string
}

// Only a confirmed single transmission without a reply counts as loss.
export async function ping(access: ManagementAccess, target: string): Promise<number> {
  if (!validTarget(target)) {
    throw new Error('请输入单个 IPv4 地址或域名')
  }
  const command: PingCommand = { command: '/bin/ping', params: ['-4', '-n', '-c', '1', '-W', '2', target] }
  const result = await access.rpc('file', 'exec', command) as PingReply
  checkCommandAccess(result.code)
  const output = typeof result.stdout === 'string' ? result.stdout : ''
  if (result.code === 1 && /(?:^|\n)1 packets? transmitted,\s*0 (?:packets? )?received,\s*100% packet loss/.test(output)) {
    return -1
  }
  const time = /\btime[=<]\s*(\d+(?:\.\d+)?)\s*ms\b/.exec(output)
  if (result.code === 0 && time && Number.isFinite(Number(time[1]))) {
    return Number(time[1])
  }
  throw new Error('路由器无法执行 ping、解析目标或返回有效结果')
}
