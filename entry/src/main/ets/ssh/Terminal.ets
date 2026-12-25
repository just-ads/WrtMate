import { BusinessError } from '@kit.BasicServicesKit'
import { url } from '@kit.ArkTS'
import { readManagement } from '../data/Vault'
import { address, ServiceEndpoint } from '../model/Types'
import { SshConfig } from './SshConfig'
import { AppIcon, Icon } from '../components/AppIcon'
import { hasSshPassword, readSsh, readSshPassword, readSshPin, sameAccount, saveSsh, SshTarget, trustSsh,
  SshStorageError, validFingerprint } from './SshStore'
import { SshTransport } from './SshTransport'
import { TerminalBuffer } from './TerminalBuffer'
import { TerminalScreen } from './TerminalScreen'

enum Phase {
  Empty = '未配置',
  Offline = '已断开',
  Connecting = '连接中',
  First = '核验指纹',
  Changed = '主机指纹变化',
  Review = '二次核验',
  Blocked = '指纹异常',
  Authenticating = '认证中',
  Online = '已连接',
  Ended = '终端已结束',
  Interrupted = '网络中断',
  Failed = '认证失败',
  ShellFailed = '无法打开 SSH 伪终端或 shell',
  Storage = '安全存储异常'
}

function managementHost(address: string): string {
  if (!address) {
    return ''
  }
  try {
    const endpoint = url.URL.parseURL(address)
    if ((endpoint.protocol !== 'http:' && endpoint.protocol !== 'https:') || endpoint.username || endpoint.password) {
      return ''
    }
    return endpoint.hostname.toLowerCase().replace(/^\[|\]$/g, '')
  } catch (error) {
    // An invalid stored URL cannot authorize reuse or prevent independent SSH setup.
    if ((error as BusinessError).code === 10200002) {
      return ''
    }
    throw error as Error
  }
}

function emptyTarget(host: string = ''): SshTarget {
  return { host, port: 22, username: 'root' }
}

function initialTarget(core: ServiceEndpoint, channel: string): SshTarget {
  const endpoint = channel === 'offline' ? core.lanUrl || core.wanUrl : address(core, channel)
  return emptyTarget(managementHost(endpoint))
}

function matchesManagement(core: ServiceEndpoint, nodeId: string, target: SshTarget): boolean {
  return core.source === 'core_luci' && core.routerId === nodeId && !!target.host &&
    (target.host === managementHost(core.lanUrl) || target.host === managementHost(core.wanUrl))
}

interface ShellExit {
  nodeId: string
  phase: Phase
}

// Only a fully opened shell may outlive its page. Native callbacks target this
// object, never a former Terminal, and output uses the same bounded VT buffer.
class Shell {
  readonly nodeId: string
  readonly target: SshTarget
  readonly saved: boolean
  readonly transport: SshTransport
  readonly buffer: TerminalBuffer = new TerminalBuffer()
  onOutput?: () => void
  onExit?: (phase: Phase) => void

  constructor(nodeId: string, target: SshTarget, saved: boolean) {
    this.nodeId = nodeId
    this.target = { host: target.host, port: target.port, username: target.username, useLuci: target.useLuci }
    this.saved = saved
    this.transport = new SshTransport((data: string) => {
      this.buffer.write(data)
      this.onOutput?.()
    }, (shellOnly: boolean) => {
      const phase = shellOnly ? Phase.Ended : Phase.Interrupted
      if (openedShell === this) {
        openedShell = undefined
        lastExit = { nodeId: this.nodeId, phase: phase }
      }
      this.buffer.clear()
      this.onExit?.(phase)
    })
  }

  detach(): void {
    this.onOutput = undefined
    this.onExit = undefined
  }

  close(): void {
    this.detach()
    this.buffer.clear()
    this.transport.close()
    if (openedShell === this) {
      openedShell = undefined
    }
  }
}

let openedShell: Shell | undefined
let lastExit: ShellExit | undefined
let invalidatePage: (() => void) | undefined

export function closeSshSession(): void {
  // Also invalidate an in-flight fingerprint check, vault read or login.
  invalidatePage?.()
  openedShell?.close()
  lastExit = undefined
}

@Component
export struct Terminal {
  @Prop @Watch('changeNode') nodeId: string
  @Prop core: ServiceEndpoint
  @Prop channel: string
  @Prop nodeName: string
  @Prop @Watch('activate') active: boolean
  @Prop @Watch('activate') foreground: boolean
  @Prop @Watch('configure') configTick: number
  @Prop bottomInset: number = 0
  onStatus: (text: string) => void = () => {}

  @State private phase: Phase = Phase.Empty
  @State private target: SshTarget = emptyTarget()
  @State private saved: boolean = false
  @State private editing: boolean = false
  @State private disconnecting: boolean = false
  @State private saving: boolean = false
  @State private saveError: string = ''
  @State private previous: string = ''
  @State private presented: string = ''
  @State private checked: boolean = false
  @State private supplement: string = ''
  @State private output: string = ''
  private shell?: Shell
  private password: string = ''
  private updatingPin: boolean = false
  private started: boolean = false
  private epoch: number = 0
  private visibilityEpoch: number = 0
  private renderTimer: number = -1
  private invalidate: () => void = () => {
    this.reset()
    this.status(Phase.Offline)
  }

  aboutToAppear(): void {
    invalidatePage = this.invalidate
    this.activate()
  }

  aboutToDisappear(): void {
    if (invalidatePage === this.invalidate) {
      invalidatePage = undefined
    }
    if (this.shell && this.shell === openedShell) {
      this.shell.detach()
      this.shell.transport.keepAlive(false)
      this.shell = undefined
    }
    this.reset()
  }

  private changeNode(): void {
    openedShell?.close()
    lastExit = undefined
    this.reset()
    this.activate()
  }

  private reset(): void {
    this.release()
    this.started = false
    this.editing = false
    this.saving = false
    this.saveError = ''
    this.target = emptyTarget()
    this.saved = false
    this.phase = Phase.Empty
    this.forgetReview()
  }

  private activate(): void {
    const shell = openedShell
    if (!this.started && shell) {
      if (shell.nodeId !== this.nodeId) {
        shell.close()
      } else {
        // The management sheet also displays the SSH status on non-SSH tabs.
        this.started = true
        this.target = { host: shell.target.host, port: shell.target.port, username: shell.target.username,
          useLuci: shell.target.useLuci }
        this.saved = shell.saved
        this.attach(shell)
        this.status(Phase.Online)
      }
    }
    if (!this.active || !this.foreground) {
      this.visibilityEpoch++
      this.cancelRender()
      if (this.phase === Phase.Online) {
        this.shell?.transport.keepAlive(false)
      } else if (this.phase === Phase.Connecting || this.phase === Phase.First || this.phase === Phase.Authenticating) {
        this.stop(this.updatingPin ? Phase.Blocked : Phase.Offline)
      }
      return
    }
    if (!this.started) {
      this.started = true
      this.load(false)
      return
    }
    if (this.phase === Phase.Online && this.shell) {
      this.output = this.shell.buffer.text()
      this.shell.transport.keepAlive(true)
    }
  }

  private status(next: Phase): void {
    this.phase = next
    this.onStatus(next === Phase.Changed || next === Phase.Review ? Phase.Blocked : next)
  }

  private cancelRender(): void {
    if (this.renderTimer !== -1) {
      clearTimeout(this.renderTimer)
      this.renderTimer = -1
    }
  }

  private clearScreen(): void {
    this.cancelRender()
    this.shell?.buffer.clear()
    this.output = ''
  }

  private release(): void {
    // Invalidate callbacks before close(), which can itself report a closure.
    this.epoch++
    this.disconnecting = false
    this.password = ''
    this.updatingPin = false
    this.supplement = ''
    this.checked = false
    this.clearScreen()
    this.shell?.close()
    this.shell = undefined
  }

  private stop(next: Phase): void {
    this.release()
    this.status(next)
  }

  private forgetReview(): void {
    this.previous = ''
    this.presented = ''
    this.checked = false
    this.supplement = ''
  }

  private configure(): void {
    if (this.saving || this.editing) {
      return
    }
    this.saveError = ''
    if (this.phase === Phase.Online || this.phase === Phase.Blocked || this.phase === Phase.Changed ||
      this.phase === Phase.Review) {
      if (this.phase !== Phase.Online) {
        this.stop(Phase.Blocked)
      }
      this.editing = true
    } else {
      this.load(true)
    }
  }

  private async load(edit: boolean, connect: boolean = false): Promise<void> {
    this.release()
    this.forgetReview()
    const id = this.nodeId
    const run = this.epoch
    const visibility = this.visibilityEpoch
    try {
      const target = await readSsh(id)
      if (run !== this.epoch) {
        return
      }
      const saved = target && !target.useLuci ? await hasSshPassword(id, target) : false
      if (run !== this.epoch) {
        return
      }
      this.target = target ?? initialTarget(this.core, this.channel)
      this.saved = saved
      this.saveError = ''
      if (!edit && !connect && target && lastExit?.nodeId === id) {
        this.status(lastExit.phase)
        return
      }
      this.status(target ? Phase.Offline : Phase.Empty)
      if (edit || !target || !this.hasLogin()) {
        this.editing = edit || (this.active && this.foreground)
      } else if (connect && visibility === this.visibilityEpoch && this.active && this.foreground) {
        this.connect('')
      }
    } catch (error) {
      if (run === this.epoch) {
        this.stop(Phase.Storage)
      }
    }
  }

  private async save(target: SshTarget, remember: boolean, password: string, connect: boolean): Promise<void> {
    if (this.saving || !this.editing) {
      return
    }
    if (target.useLuci && !matchesManagement(this.core, this.nodeId, target)) {
      this.saveError = '使用 LuCI 登录密码时，SSH 主机须与当前节点的内网或公网主机一致'
      return
    }
    const changedHost = this.target.host !== target.host || this.target.port !== target.port
    const blocked = this.phase === Phase.Blocked && !changedHost
    if (!connect && this.phase !== Phase.Empty && sameAccount(this.target, target) &&
      this.target.useLuci === target.useLuci && this.saved === remember && !password) {
      this.editing = false
      return
    }
    this.stop(blocked ? Phase.Blocked : Phase.Offline)
    lastExit = undefined
    this.saving = true
    this.saveError = ''
    const run = this.epoch
    const visibility = this.visibilityEpoch
    try {
      await saveSsh(this.nodeId, target, remember, password)
    } catch (error) {
      if (run === this.epoch) {
        this.saving = false
        this.saveError = error instanceof SshStorageError ? error.message :
          new SshStorageError('准备 SSH 保存数据失败', error as BusinessError).message
      }
      return
    }
    if (run !== this.epoch) {
      return
    }
    this.target = target
    this.saved = remember
    this.saving = false
    this.editing = false
    if (!blocked) {
      this.forgetReview()
    }
    if (connect && visibility === this.visibilityEpoch && this.active && this.foreground) {
      if (blocked) {
        this.review()
        this.supplement = remember ? '' : password
      } else {
        this.connect(remember ? '' : password)
      }
    }
  }

  private attach(shell: Shell): void {
    this.shell = shell
    shell.onExit = (phase: Phase) => {
      if (this.shell === shell) {
        this.stop(phase)
      }
    }
    shell.onOutput = () => {
      if (!this.active || !this.foreground || this.renderTimer !== -1) {
        return
      }
      this.renderTimer = setTimeout(() => {
        this.renderTimer = -1
        if (this.shell === shell && this.active && this.foreground) {
          this.output = shell.buffer.text()
        }
      }, 40)
    }
  }

  private hasLogin(): boolean {
    return this.saved || this.target.useLuci === true
  }

  private async connect(password: string, expected: string = ''): Promise<void> {
    if (!this.active || !this.foreground || (!password && !this.hasLogin()) || !this.target.host) {
      return
    }
    const target = this.target
    const id = this.nodeId
    if (target.useLuci && !matchesManagement(this.core, id, target)) {
      this.stop(Phase.Offline)
      this.saveError = 'SSH 主机已不匹配当前节点，请检查主机或关闭「使用 LuCI 登录密码」'
      this.editing = true
      return
    }
    const old = this.previous
    this.release()
    lastExit = undefined
    this.updatingPin = !!expected
    this.password = password
    this.status(Phase.Connecting)
    const run = this.epoch
    let previous: string
    try {
      previous = await readSshPin(id, target)
    } catch (error) {
      if (run === this.epoch) {
        this.stop(Phase.Storage)
      }
      return
    }
    if (run !== this.epoch) {
      return
    }
    if (expected && old !== previous) {
      this.stop(Phase.Storage)
      return
    }
    this.previous = previous
    try {
      const shell = new Shell(id, target, this.saved)
      this.attach(shell)
      const value = await shell.transport.connect(target.host, target.port)
      if (run !== this.epoch) {
        return
      }
      if (id !== this.nodeId || !sameAccount(target, this.target) || !validFingerprint(value)) {
        this.stop(Phase.Offline)
        return
      }
      this.presented = value
      if (!previous) {
        this.status(Phase.First)
      } else if (value !== (expected || previous)) {
        // No authentication on a mismatching socket; a review always creates a fresh connection.
        this.stop(Phase.Changed)
      } else {
        this.authenticate(!!expected)
      }
    } catch (error) {
      if (run === this.epoch) {
        this.stop(Phase.Interrupted)
      }
    }
  }

  private async authenticate(updatePin: boolean): Promise<void> {
    const shell = this.shell
    if (!shell || !this.active || !this.foreground || (this.phase !== Phase.First && this.phase !== Phase.Connecting)) {
      return
    }
    const run = this.epoch
    this.status(Phase.Authenticating)
    try {
      if (updatePin) {
        await trustSsh(this.nodeId, this.target, this.previous, this.presented, () => this.epoch === run)
        if (run !== this.epoch) {
          return
        }
        this.updatingPin = false
      }
      if (shell.target.useLuci) {
        const serviceId = this.core.id
        const login = matchesManagement(this.core, shell.nodeId, shell.target) ? await readManagement(this.core) : undefined
        if (run !== this.epoch) {
          return
        }
        if (this.core.id !== serviceId || !matchesManagement(this.core, shell.nodeId, shell.target) ||
          !login?.password || login.username !== shell.target.username || login.password.includes('\x00')) {
          this.stop(Phase.Offline)
          this.saveError = '请确认节点已保存 LuCI 密码，且主机、用户名与 SSH 一致，或改用独立 SSH 密码'
          this.editing = this.active
          return
        }
        this.password = login.password
      } else if (!this.password) {
        const saved = await readSshPassword(this.nodeId, this.target)
        if (run !== this.epoch) {
          return
        }
        if (!saved) {
          this.saved = false
          this.stop(Phase.Offline)
          this.editing = this.active
          return
        }
        this.password = saved
      }
    } catch (error) {
      if (run === this.epoch) {
        this.stop(Phase.Storage)
      }
      return
    }
    try {
      const opening = shell.transport.authenticate(this.target.username, this.password)
      this.password = ''
      await opening
      if (run === this.epoch) {
        openedShell = shell
        this.forgetReview()
        this.status(Phase.Online)
        shell.transport.keepAlive(true)
      }
    } catch (error) {
      if (run === this.epoch) {
        const reason = (error as Error).message
        if (reason === Phase.ShellFailed) {
          this.stop(Phase.ShellFailed)
        } else if (reason === 'SSH 连接失败或已断开' || reason === 'SSH 连接已失效，请重新连接') {
          this.stop(Phase.Interrupted)
        } else {
          this.stop(Phase.Failed)
        }
      }
    }
  }

  private review(): void {
    if (!this.active || (this.phase !== Phase.Blocked && this.phase !== Phase.Changed)) {
      return
    }
    this.supplement = ''
    this.checked = false
    this.status(Phase.Review)
  }

  private confirmReview(): void {
    if (this.active && this.phase === Phase.Review && this.checked && (this.hasLogin() || this.supplement) &&
      !this.supplement.includes('\x00')) {
      this.connect(this.supplement, this.presented)
    }
  }

  private send(data: string): void {
    if (this.active && this.foreground && !this.editing && !this.disconnecting && this.phase === Phase.Online &&
      this.shell && data) {
      try {
        this.shell.transport.send(data)
      } catch (error) {
        this.stop(Phase.Interrupted)
      }
    }
  }

  private verifying(): boolean {
    return this.phase === Phase.First || this.phase === Phase.Changed || this.phase === Phase.Review
  }

  private closeSheet(): void {
    if (this.editing) {
      this.editing = false
    } else if (this.disconnecting) {
      this.disconnecting = false
    } else if (this.verifying()) {
      this.stop(this.phase === Phase.First ? Phase.Offline : Phase.Blocked)
    }
  }

  @Builder
  private primary(label: string, action: () => void) {
    Button(label).height(44).width('100%').fontSize(14).backgroundColor($r('app.color.wb_blue'))
      .fontColor(Color.White).onClick(action)
  }

  @Builder
  private secondary(label: string, action: () => void) {
    Button(label).height(44).width('100%').fontSize(14).backgroundColor($r('app.color.surface'))
      .border({ width: 1, color: $r('app.color.wb_line') }).fontColor($r('app.color.wb_ink')).onClick(action)
  }

  private address(): string {
    const host = this.target.host.includes(':') ? `[${this.target.host}]` : this.target.host
    return `${this.target.username}@${host}:${this.target.port}`
  }

  @Builder
  private fingerprint(title: string, value: string) {
    Column({ space: 6 }) {
      Text(title).fontSize(14).fontWeight(FontWeight.Medium).fontColor($r('app.color.wb_ink'))
      Text(value).fontFamily('monospace').fontSize(13).lineHeight(21).fontColor($r('app.color.wb_ink'))
        .wordBreak(WordBreak.BREAK_ALL)
    }.alignItems(HorizontalAlign.Start).width('100%').padding(14).backgroundColor($r('app.color.surface')).borderRadius(14)
  }

  @Builder
  private verification() {
    Text(`${this.nodeName}\n${this.address()}`).fontSize(13).lineHeight(21).fontColor($r('app.color.wb_ink'))
      .wordBreak(WordBreak.BREAK_ALL)
    if (this.phase === Phase.Changed) {
      Text('已阻止连接，未发送密码。可能是重装固件、更换设备，也可能是设备身份异常。')
        .fontSize(13).lineHeight(21).fontColor($r('app.color.wb_red')).padding(12).width('100%')
        .backgroundColor($r('app.color.wb_pink')).borderRadius(12)
      this.fingerprint('原主机公钥指纹', this.previous)
      this.fingerprint('新主机公钥指纹', this.presented)
      this.primary('重新核验指纹', () => this.review())
    } else {
      this.fingerprint(this.phase === Phase.First ? '主机公钥指纹' : '新主机公钥指纹', this.presented)
      Text('请通过路由器本地控制台或其他独立可信渠道核对完整指纹。确认前不会发送密码。')
        .fontSize(13).lineHeight(21).fontColor($r('app.color.wb_amber')).padding(12).width('100%')
        .backgroundColor($r('app.color.wb_sand')).borderRadius(12)
      if (this.phase === Phase.First) {
        this.primary('已核对，信任并连接', () => {
          if (this.active && this.phase === Phase.First) {
            this.authenticate(true)
          }
        })
      } else {
        if (!this.hasLogin()) {
          TextInput({ text: this.supplement, placeholder: '重新连接需补输 SSH 密码' })
            .height(44).type(InputType.Password).enableAutoFill(false).backgroundColor($r('app.color.surface'))
            .accessibilityText('SSH 密码').fontSize(14).fontColor($r('app.color.wb_ink'))
            .onChange((text: string) => { this.supplement = text })
        }
        Row({ space: 8 }) {
          Checkbox().select(this.checked).accessibilityText('我已确认这是可信设备')
            .onChange((value: boolean) => { this.checked = value })
          Text('我已确认这是可信设备').fontSize(13).fontColor($r('app.color.wb_ink')).layoutWeight(1)
            .onClick(() => { this.checked = !this.checked })
        }.height(44)
        Button('更新信任并重新连接').height(44).width('100%').fontSize(14).backgroundColor($r('app.color.wb_blue'))
          .fontColor(Color.White).enabled(this.checked && (this.hasLogin() || this.supplement.length > 0) &&
          !this.supplement.includes('\x00')).onClick(() => this.confirmReview())
      }
    }
    this.secondary('取消连接', () => this.closeSheet())
  }

  @Builder
  private gate() {
    Scroll() {
      Column({ space: 10 }) {
        if (this.phase === Phase.Connecting || this.phase === Phase.Authenticating) {
          LoadingProgress().width(38).height(38)
        } else {
          Stack() {
            AppIcon(this.phase === Phase.Blocked || this.verifying() ? Icon.Shield : Icon.Broken, 20,
              $r('app.color.wb_amber'))
          }.width(38).height(38).borderRadius(12).backgroundColor($r('app.color.wb_sand')).margin({ bottom: 4 })
        }
        Text(this.phase === Phase.Empty ? '配置 SSH 连接' : this.phase === Phase.Offline ? 'SSH 已断开' : this.phase)
          .fontSize(18).fontWeight(FontWeight.Medium).fontColor($r('app.color.wb_ink')).textAlign(TextAlign.Center)
        if (this.verifying() || this.phase === Phase.Connecting || this.phase === Phase.Authenticating) {
          this.description(`${this.nodeName} · ${this.address()}`)
          if (!this.verifying()) {
            this.secondary('取消连接', () => this.stop(this.updatingPin ? Phase.Blocked : Phase.Offline))
          }
        } else if (this.phase === Phase.Blocked) {
          this.description('已保留原信任记录。连接已停止，请核实设备身份后再连接。')
          this.primary('重新核验', () => this.review())
        } else if (this.phase === Phase.Empty || this.phase === Phase.Failed) {
          if (this.phase === Phase.Failed) {
            this.description('请检查用户名和密码后重试。')
          }
          this.primary('去配置', () => this.configure())
        } else {
          if (this.phase === Phase.Storage) {
            this.description('无法读取或更新 SSH 安全记录，请检查设备解锁状态和存储后重试。')
          } else if (this.phase === Phase.Ended) {
            this.description('重新打开会建立新的 SSH 连接，不影响管理会话。')
          } else if (this.phase === Phase.Interrupted) {
            this.description('请检查网络后手动重新连接。不会恢复旧 shell 或重放命令。')
          } else {
            this.description('请确认 SSH 主机可以直连后重试。断开终端不影响管理会话。')
          }
          this.primary(this.phase === Phase.Ended ? '重新打开终端' : '重新连接', () => this.load(false, true))
        }
      }.width('100%').padding({ left: 18, right: 18, top: 38, bottom: 38 })
        .backgroundColor($r('app.color.surface')).borderRadius(18)
    }.width('100%').height('100%').align(Alignment.TopStart)
  }

  @Builder
  private description(message: string) {
    Text(message).fontSize(13).lineHeight(21).fontColor($r('app.color.wb_sub')).textAlign(TextAlign.Center)
      .wordBreak(WordBreak.BREAK_ALL).margin({ bottom: 10 })
  }

  private sheetTitle(): string {
    if (this.editing) {
      return 'SSH 连接配置'
    }
    if (this.disconnecting) {
      return '断开 SSH 连接？'
    }
    return this.phase === Phase.Changed ? '主机指纹已变化' : this.phase === Phase.Review ? '重新核验指纹' : '核对主机指纹'
  }

  @Builder
  private sshSheet() {
    Scroll() {
      Column({ space: 10 }) {
        Row() {
          Text(this.sheetTitle()).fontColor($r('app.color.wb_ink')).fontWeight(FontWeight.Medium).fontSize(18)
            .layoutWeight(1)
          Button({ type: ButtonType.Circle }) {
            AppIcon(Icon.Close, 18, $r('app.color.wb_ink'))
          }.width(44).height(44).backgroundColor(Color.Transparent).accessibilityText('关闭')
            .enabled(!this.saving).onClick(() => this.closeSheet())
        }.width('100%')
        if (this.editing) {
          Text(`${this.nodeName} · 直连 SSH 主机，命令以所填账号的实际权限执行。`)
            .fontColor($r('app.color.wb_sub')).fontSize(13).lineHeight(21)
          SshConfig({ initial: this.target, saved: this.saved, connected: this.phase === Phase.Online,
            busy: this.saving, failure: this.saveError, active: this.active,
            onSave: (target: SshTarget, remember: boolean, password: string, connect: boolean) =>
              this.save(target, remember, password, connect),
            onCancel: () => this.closeSheet() })
        } else if (this.disconnecting) {
          Text('只结束 SSH 终端，不影响管理会话、监控或日志。重新连接不会恢复当前 shell 或重放命令。')
            .fontColor($r('app.color.wb_ink')).fontSize(13).lineHeight(21)
          this.secondary('确认断开', () => {
            if (this.disconnecting && this.phase === Phase.Online) {
              this.stop(Phase.Offline)
            }
          })
          this.primary('保持连接', () => this.closeSheet())
        } else if (this.verifying()) {
          this.verification()
        }
      }.width('100%').alignItems(HorizontalAlign.Start).padding({ left: 16, right: 16, bottom: this.bottomInset + 20 })
    }.width('100%').align(Alignment.TopStart)
  }

  build() {
    Column({ space: 8 }) {
      if (this.phase === Phase.Online) {
        TerminalScreen({ account: this.address(), output: this.output,
          active: this.active && this.foreground && !this.editing && !this.disconnecting,
          onSend: (data: string) => this.send(data), onClear: () => this.clearScreen(),
          onDisconnect: () => { this.disconnecting = true } }).layoutWeight(1)
        Text(`${this.nodeName} · 命令以 ${this.target.username} 的实际权限执行`)
          .fontSize(11).fontColor($r('app.color.wb_sub')).textAlign(TextAlign.Center).maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      } else {
        this.gate()
      }
    }.width('100%').height('100%').padding({ left: 14, right: 14, bottom: this.bottomInset + 8 })
    .bindSheet(this.editing || (this.active && (this.verifying() || this.disconnecting)), this.sshSheet, {
      height: SheetSize.FIT_CONTENT, preferType: SheetType.BOTTOM, dragBar: true, showClose: false,
      backgroundColor: $r('app.color.canvas'), onWillDismiss: (action: SheetDismiss) => {
        if (!this.saving) {
          this.closeSheet()
          action.dismiss()
        }
      } })
  }
}
