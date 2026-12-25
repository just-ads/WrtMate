import { ManagementAccess } from '../web/OpenWrtAuthManager'
import { checkCommandAccess, isRpcUnavailable, RPC_UNSUPPORTED } from '../web/LuciProtocol'

export interface LogWindow {
  lines: string[]
  follow: boolean
}

interface LogEntry {
  msg: string
  time?: number
  id?: number
}

interface LogReply {
  log?: LogEntry[]
}

interface ExecReply {
  code?: number
  stdout?: string
}

interface LogCommand {
  command: string
  params?: string[]
}

interface LogQuery {
  lines: number
  stream: boolean
  oneshot: boolean
}

// HTTP ubus cannot carry logd's file descriptor. Poll only a bounded, ordered window;
// replacing the window also handles rotation and avoids deduplicating identical messages.
export function systemWindow(reply: LogReply): LogWindow {
  if (!reply || !Array.isArray(reply.log)) {
    throw new Error('系统日志格式不兼容')
  }
  let follow = true
  const lines: string[] = []
  for (const item of reply.log.slice(-200)) {
    if (!item || typeof item.msg !== 'string') {
      throw new Error('系统日志条目无效')
    }
    if (typeof item.id !== 'number' || !Number.isSafeInteger(item.id)) {
      follow = false
    }
    const time = typeof item.time === 'number' && Number.isFinite(item.time) ?
      `${new Date(item.time).toLocaleTimeString()}  ` : ''
    lines.push(time + item.msg)
  }
  return { lines, follow }
}

export function commandWindow(reply: ExecReply, kernel: boolean): LogWindow {
  checkCommandAccess(reply?.code)
  if (typeof reply?.code === 'number' && reply.code !== 0) {
    throw new Error('日志读取命令执行失败')
  }
  if (!reply || reply.code !== 0 || typeof reply.stdout !== 'string') {
    throw new Error('日志读取结果格式异常')
  }
  const lines = reply.stdout.split(/\r?\n/).filter((line: string) => line.length > 0).slice(-200)
  // Raw snapshots without a kernel clock cannot be followed reliably.
  const follow = kernel && lines.some((line: string) => /^(?:<\w+>\s*)?\[\s*\d+(?:\.\d+)?\]/.test(line))
  return { lines, follow }
}

export async function readLogs(access: ManagementAccess, kernel: boolean, live: () => boolean = () => true): Promise<LogWindow> {
  if (kernel) {
    const command: LogCommand = { command: '/bin/dmesg', params: ['-r'] }
    const result = await access.rpc('file', 'exec', command) as ExecReply
    return commandWindow(result, true)
  }
  try {
    const query: LogQuery = { lines: 200, stream: false, oneshot: true }
    const result = await access.rpc('log', 'read', query) as LogReply
    return systemWindow(result)
  } catch (error) {
    if (!isRpcUnavailable(error as Error)) {
      throw error as Error
    }
  }
  // LuCI 24.10+ wrapper and older logread paths. Native file.exec needs its own ubus grant.
  const commands: LogCommand[] = [
    { command: '/usr/libexec/syslog-wrapper' },
    { command: '/sbin/logread', params: ['-e', '^'] },
    { command: '/usr/sbin/logread', params: ['-e', '^'] }
  ]
  for (const command of commands) {
    if (!live()) {
      throw new Error('已停止读取日志')
    }
    try {
      const result = await access.rpc('file', 'exec', command) as ExecReply
      return commandWindow(result, false)
    } catch (error) {
      if (!isRpcUnavailable(error as Error)) {
        throw error as Error
      }
    }
  }
  throw new Error(RPC_UNSUPPORTED)
}
