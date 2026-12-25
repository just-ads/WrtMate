import { util } from '@kit.ArkTS'
import ssh, { Connection } from 'libwrtssh.so'

// One handshake per transport. Only the trust controller may advance from
// fingerprint to authenticate; this layer never reconnects or stores trust.
export class SshTransport {
  private readonly onData: (data: string) => void
  private readonly onClosed: (shellOnly: boolean) => void
  private connection?: Connection
  private started: boolean = false
  private trustedPending: boolean = false
  private opened: boolean = false
  private decoder: util.TextDecoder = util.TextDecoder.create('utf-8')
  private fingerprint?: (value: string) => void
  private authenticated?: () => void
  private reject?: (error: Error) => void

  constructor(onData: (data: string) => void, onClosed: (shellOnly: boolean) => void) {
    this.onData = onData
    this.onClosed = onClosed
  }

  async connect(host: string, port: number): Promise<string> {
    if (this.started || !Number.isInteger(port) || port < 1 || port > 65535 ||
      !host || /[\s\x00/\\@?#]/.test(host)) {
      throw new Error('SSH 连接不可用，请检查目标地址和端口')
    }
    this.started = true
    const target = host.startsWith('[') && host.endsWith(']') ? host.slice(1, -1) : host
    return new Promise<string>((resolve, reject) => {
      this.fingerprint = resolve
      this.reject = reject
      try {
        this.connection = ssh.connect(target, port, (event: string, bytes: ArrayBuffer) => {
          this.receive(event, new Uint8Array(bytes))
        })
      } catch (_) {
        this.finish(false, '无法建立 SSH 连接')
      }
    })
  }

  async authenticate(username: string, password: string): Promise<void> {
    const connection = this.connection
    if (!connection || !this.trustedPending || !username.trim() || !password) {
      throw new Error('请检查 SSH 连接、用户名和密码')
    }
    this.trustedPending = false
    return new Promise<void>((resolve, reject) => {
      this.authenticated = resolve
      this.reject = reject
      try {
        connection.authenticate(username, password)
      } catch (_) {
        this.finish(false, 'SSH 连接已失效，请重新连接')
      }
    })
  }

  send(data: string): void {
    if (!this.opened || !this.connection || !data) return
    try {
      this.connection.send(data)
    } catch (_) {
      this.finish(false, 'SSH 输入失败')
    }
  }

  keepAlive(active: boolean): void {
    if (!this.opened || !this.connection) return
    try {
      this.connection.keepAlive(active)
    } catch (_) {
      this.finish(false, '无法设置 SSH 连接保活')
    }
  }

  close(): void {
    this.started = true
    this.finish(false, 'SSH 连接已取消', false)
  }

  private receive(event: string, bytes: Uint8Array): void {
    if (!this.connection) return
    if (event === 'fingerprint' && this.fingerprint && bytes.length === 32) {
      const value = new util.Base64Helper().encodeToStringSync(bytes).replace(/=+$/, '')
      this.trustedPending = true
      this.fingerprint(`SHA256:${value}`)
      this.fingerprint = undefined
      this.reject = undefined
    } else if (event === 'opened' && this.authenticated) {
      this.opened = true
      this.authenticated()
      this.authenticated = undefined
      this.reject = undefined
    } else if (event === 'data' && this.opened) {
      const text = this.decoder.decodeToString(bytes, { stream: true })
      if (text) this.onData(text)
    } else if (event === 'denied') {
      this.finish(false, 'SSH 认证失败，请检查用户名和密码')
    } else if (event === 'ptyFailed') {
      this.finish(false, '无法打开 SSH 伪终端或 shell')
    } else {
      this.finish(event === 'exit', 'SSH 连接失败或已断开')
    }
  }

  private finish(shellOnly: boolean, message: string, notify: boolean = true): void {
    const connection = this.connection
    const reject = this.reject
    this.connection = undefined
    this.fingerprint = undefined
    this.authenticated = undefined
    this.reject = undefined
    this.trustedPending = false
    this.opened = false
    connection?.close()
    if (reject) reject(new Error(message))
    else if (connection && notify) this.onClosed(shellOnly)
  }
}
