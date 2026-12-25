import { newService, ServiceEndpoint } from '../model/Types'
import { AuthStep, management, ManagementAccess } from '../web/OpenWrtAuthManager'
import { ManagementSheet } from '../web/ManagementSheet'
import { PinInfo } from '../web/ManagementTrust'
import { Monitor } from '../monitor/Monitor'
import { Devices } from '../devices/Devices'
import { Logs } from './Logs'
import { AppIcon, Icon } from '../components/AppIcon'

// One owner for the native login sheet, whether the consumer is the summary or the workbench.
@Component
export struct ManagementPane {
  @Prop core: ServiceEndpoint = newService('', true)
  @Prop nodeName: string = ''
  @Prop channel: string = 'offline'
  @Prop summary: boolean = false
  @Prop sshStatus: string = '未连接'
  @Prop networkTick: number = 0
  @Prop bottomInset: number = 0
  @Prop @Watch('demand') tab: string = 'monitor'
  @Prop preview: string = ''
  @Prop previewX: number = 0
  @Prop @Watch('demand') foreground: boolean = false
  @Prop @Watch('account') accountTick: number = 0
  onDevices: () => void = () => {}
  onStatus: (status: string) => void = () => {}
  onSampling: (hint: string) => void = () => {}
  onCredential: () => void = () => {}
  @State private ready: boolean = false
  @State private busy: boolean = false
  @State private sheet: boolean = false
  @State private showAccount: boolean = false
  @State private confirmLogout: boolean = false
  @State private stateLabel: string = '未登录'
  @State private webOnly: boolean = false
  @State private visitedDevices: boolean = false
  @State private pin: PinInfo | undefined = undefined
  @State private message: string = ''
  private requested: boolean = false
  private access?: ManagementAccess
  private revision: number = 0
  private disposed: boolean = false

  aboutToAppear(): void {
    if (this.channel !== 'offline') {
      this.access = management.existing(this.core, this.channel)
      this.listen()
    }
    this.status()
    this.demand()
  }

  aboutToDisappear(): void {
    this.disposed = true
    this.revision++
    this.access?.observe()
    if (this.busy || this.sheet) {
      this.access?.cancelLogin()
    }
  }

  private listen(): void {
    this.access?.observe((reload: boolean, message: string) => {
      if (this.disposed) {
        return
      }
      if (!reload) {
        this.revision++
        this.busy = false
        this.sheet = false
        this.ready = false
        this.requested = true
        this.message = message
        this.showAccount = false
        this.webOnly = false
      }
      this.status()
    })
  }

  private status(): void {
    this.stateLabel = this.busy ? '登录中' : this.access?.connected() ? '已登录' :
      this.message.includes('退出') ? '已退出' : this.message.includes('失败') ? '登录失败' : '未登录'
    this.onStatus(this.stateLabel)
    if (this.summary && !this.ready) {
      this.onSampling(this.busy ? '正在登录' : '收起')
    }
  }

  private demand(): void {
    if (this.tab === 'devices') {
      this.visitedDevices = true
    }
    if (!this.foreground || this.tab === 'ssh') {
      this.showAccount = false
      if (this.busy || this.sheet) {
        this.cancel()
      }
    } else if (!this.requested && !this.disposed) {
      this.start(false)
    }
  }

  private account(): void {
    if (!this.foreground || this.busy || this.disposed || this.sheet || this.tab === 'ssh') {
      return
    }
    this.confirmLogout = false
    this.showAccount = true
  }

  private logout(): void {
    this.showAccount = false
    if (this.foreground && !this.disposed && this.access?.connected()) {
      this.access.logout().catch((error: Error) => {
        if (!this.disposed) {
          this.getUIContext().getPromptAction().showToast({ message: error.message })
        }
      })
    }
  }

  private start(explicit: boolean, pin?: PinInfo): void {
    if (this.busy || !this.foreground || this.disposed) {
      return
    }
    this.requested = true
    if (this.channel === 'offline') {
      this.report('当前无可用管理通道，请返回首页重测')
      return
    }
    try {
      this.access = management.access(this.core, this.channel)
      this.listen()
      this.complete(this.access.enter(explicit, false, pin))
    } catch (error) {
      this.report((error as Error).message)
    }
  }

  private report(message: string): void {
    this.message = message
    if (this.tab === 'ssh' && !this.sheet) {
      this.getUIContext().getPromptAction().showToast({ message })
    }
  }

  private cancel(): void {
    this.revision++
    this.busy = false
    this.sheet = false
    this.pin = undefined
    this.access?.cancelLogin()
    this.message = '未登录管理账号'
    this.status()
  }

  private async complete(task: Promise<AuthStep>, save: boolean = false): Promise<void> {
    const revision = ++this.revision
    this.busy = true
    this.message = ''
    this.status()
    try {
      const step = await task
      if (revision !== this.revision) {
        return
      }
      this.pin = step.pin
      this.sheet = step.state === 'verify' || step.state === 'manual'
      this.ready = step.state === 'ready'
      this.webOnly = step.state === 'webOnly'
      if (this.ready && save) {
        this.onCredential()
      }
      if (step.message && this.ready) {
        this.getUIContext().getPromptAction().showToast({ message: step.message })
      } else if (step.message) {
        this.report(step.message)
      } else if (step.state === 'login') {
        this.message = '请点击登录后继续'
      }
    } catch (error) {
      if (revision === this.revision) {
        if (this.pin) {
          this.pin = undefined
          this.sheet = false
        }
        this.report((error as Error).message)
      }
    } finally {
      if (revision === this.revision) {
        this.busy = false
        this.status()
      }
    }
  }

  @Builder
  login() {
    ManagementSheet({ nodeName: this.nodeName, origin: this.access!.origin, pin: this.pin,
      busy: this.busy, bottomInset: this.bottomInset, errorText: this.message,
      onCancel: () => this.cancel(), onTrust: () => this.start(true, this.pin),
      onLogin: (username: string, password: string, save: boolean) => {
        if (this.access && this.foreground && this.sheet && !this.busy) {
          this.complete(this.access.login(username, password, save), save)
        }
      } })
  }

  @Builder
  fact(name: string, value: string) {
    Divider().color($r('app.color.wb_line')).margin({ top: 8 })
    Row({ space: 12 }) {
      Text(name).fontSize(13).fontColor($r('app.color.wb_sub'))
      Text(value).fontSize(13).fontWeight(500).fontColor($r('app.color.wb_ink'))
        .layoutWeight(1).textAlign(TextAlign.End).wordBreak(WordBreak.BREAK_ALL)
    }.width('100%').padding({ top: 10 })
  }

  @Builder
  sessionSheet() {
    Scroll() {
      Column({ space: 12 }) {
        Row() {
          Text(this.confirmLogout ? '退出管理账号？' : '管理会话').fontWeight(700).fontSize(18)
            .fontColor($r('app.color.wb_ink')).layoutWeight(1)
          Button({ type: ButtonType.Circle }) {
            AppIcon(Icon.Close, 18, $r('app.color.wb_sub'))
          }.width(36).height(36).backgroundColor($r('app.color.wb_chip')).accessibilityText('关闭')
            .onClick(() => { this.showAccount = false })
        }.width('100%')
        if (this.confirmLogout) {
          Text('LuCI 和原生管理功能将一起退出，清除本次管理数据。不会自动重新登录，也不会断开 SSH。')
            .fontSize(14).lineHeight(22).fontColor($r('app.color.wb_sub'))
          Button('确认退出').width('100%').height(44).fontSize(15).fontColor($r('app.color.wb_red'))
            .backgroundColor($r('app.color.surface')).onClick(() => this.logout())
          Button('取消').width('100%').height(44).fontSize(15).backgroundColor($r('app.color.wb_blue'))
            .onClick(() => { this.showAccount = false })
        } else {
          Column() {
            Row({ space: 10 }) {
              Row() {
                AppIcon(Icon.Router, 21, $r('app.color.wb_link'))
              }.width(40).height(40).justifyContent(FlexAlign.Center).backgroundColor($r('app.color.wb_soft')).borderRadius(13)
              Column({ space: 3 }) {
                Text(this.nodeName).fontSize(16).fontWeight(700).fontColor($r('app.color.wb_ink'))
                Text(this.access ? `${this.channel === 'wan' ? '公网' : '内网'} · ${this.access.origin.startsWith('https:') ? 'HTTPS' : 'HTTP'}` : '无可用管理通道')
                  .fontSize(12).fontColor($r('app.color.wb_sub'))
              }.alignItems(HorizontalAlign.Start).layoutWeight(1)
            }.width('100%').margin({ bottom: 8 })
            this.fact('登录目标', this.access ? this.access.origin : '不可用')
            this.fact('LuCI 与 RPC 路径', '/cgi-bin/luci/ · /ubus/')
            this.fact('管理账号', this.access ? this.access.accountName() : '未登录')
            this.fact('管理凭据', this.access ? this.access.credentialStatus() : '未检查')
          }.padding(14).backgroundColor($r('app.color.surface')).borderRadius(18)
          Column() {
            this.fact('管理会话', this.stateLabel)
            this.fact('共用范围', 'LuCI、摘要、监控、设备、日志')
            this.fact('SSH 终端', this.sshStatus === '已连接' ? '独立连接中' : this.sshStatus)
          }.padding(14).backgroundColor($r('app.color.surface')).borderRadius(18)
          Text('返回首页保留有效登录。主动退出后不会自动重登。').fontSize(13).lineHeight(20)
            .fontColor($r('app.color.wb_sub')).width('100%')
          if (this.stateLabel === '已登录') {
            Button('退出管理账号').width('100%').height(44).fontSize(15).fontColor($r('app.color.wb_red'))
              .backgroundColor($r('app.color.surface')).onClick(() => { this.confirmLogout = true })
          } else if (this.channel !== 'offline') {
            Button('登录').width('100%').height(44).fontSize(15).backgroundColor($r('app.color.wb_blue'))
              .onClick(() => { this.showAccount = false; this.start(true) })
          }
        }
      }.width('100%').padding({ left: 16, right: 16, top: 4, bottom: this.bottomInset + 28 })
    }.width('100%').align(Alignment.Top).scrollBar(BarState.Off)
  }

  @Builder
  gate() {
    Column({ space: 12 }) {
      Row() {
        AppIcon(Icon.Shield, 24, this.webOnly ? $r('app.color.wb_amber') : $r('app.color.wb_link'))
      }.justifyContent(FlexAlign.Center).width(46).height(46).borderRadius(15)
        .backgroundColor(this.webOnly ? $r('app.color.wb_sand') : $r('app.color.wb_soft'))
      Text(this.webOnly ? 'RPC 接口不可用' : this.busy ? '正在核验管理会话' :
        this.stateLabel === '已退出' ? '已退出管理账号' : this.stateLabel)
        .fontSize(18).fontWeight(700).fontColor($r('app.color.wb_ink'))
      if (!this.busy) {
        Text(this.message === '已退出管理登录' ? '不会自动重新登录。SSH 终端使用独立认证。' : this.message)
          .fontSize(14).lineHeight(22).textAlign(TextAlign.Center).fontColor($r('app.color.wb_sub'))
        if (this.channel !== 'offline') {
          Button(this.webOnly ? '重新检查接口' : '登录').height(46).width('100%').fontSize(15)
            .backgroundColor($r('app.color.wb_blue')).onClick(() => this.start(true))
        }
      }
    }.padding(22).margin({ left: 16, right: 16 }).backgroundColor($r('app.color.surface')).borderRadius(18)
  }

  @Builder
  content() {
    if (!this.ready && !this.summary) {
      Stack() {
        if (this.tab !== 'ssh') {
          this.gate()
        }
        if (this.preview !== '' && this.preview !== 'ssh') {
          Column() { this.gate() }.width('100%').translate({ x: this.previewX })
        }
      }.width('100%')
    } else if (!this.ready) {
      Row({ space: 10 }) {
        Text(this.busy ? '正在核验管理会话…' : this.message || '等待管理登录')
          .layoutWeight(1).fontSize(13).fontColor($r('app.color.wb_sub'))
        if (!this.busy && this.channel !== 'offline') {
          Button(this.webOnly ? '重新检查接口' : '登录').height(38).fontSize(14)
            .backgroundColor($r('app.color.wb_blue')).onClick(() => this.start(true))
        }
      }.width('100%')
    } else if (this.summary) {
      Monitor({ access: this.access!, active: this.foreground, summary: true,
        onDevices: this.onDevices, onSampling: this.onSampling })
    } else {
      Stack() {
        Column() {
          Monitor({ access: this.access!, active: this.foreground && this.tab === 'monitor', onDevices: this.onDevices })
        }.width('100%').height('100%')
          .visibility(this.tab === 'monitor' || this.preview === 'monitor' ? Visibility.Visible : Visibility.None)
          .translate({ x: this.preview === 'monitor' ? this.previewX : 0 })
        if (this.visitedDevices || this.preview === 'devices') {
          Column() {
            Devices({ access: this.access!, active: this.foreground && this.tab === 'devices', nodeName: this.nodeName,
              networkTick: this.networkTick, bottomInset: this.bottomInset })
          }.width('100%').height('100%')
            .visibility(this.tab === 'devices' || this.preview === 'devices' ? Visibility.Visible : Visibility.None)
            .translate({ x: this.preview === 'devices' ? this.previewX : 0 })
        }
        Column() {
          Logs({ access: this.access!, active: this.foreground && this.tab === 'logs' })
        }.width('100%').height('100%')
          .visibility(this.tab === 'logs' || this.preview === 'logs' ? Visibility.Visible : Visibility.None)
          .translate({ x: this.preview === 'logs' ? this.previewX : 0 })
      }.width('100%').height('100%')
    }
  }

  build() {
    Column() {
      // Keep tab visibility updates from rebinding the session sheet during dismissal.
      Column() {
        Column() { this.content() }.width('100%')
          .visibility(this.tab === 'ssh' && this.preview === '' ? Visibility.None : Visibility.Visible)
      }.width('100%')
        .bindSheet($$this.showAccount, this.sessionSheet, { height: SheetSize.FIT_CONTENT, preferType: SheetType.BOTTOM,
          dragBar: true, showClose: false, backgroundColor: $r('app.color.canvas') })
    }.width('100%').height(this.summary ? 'auto' : '100%').padding({ bottom: this.summary ? 0 : this.bottomInset })
      .bindSheet($$this.sheet, this.login, { height: '75%', dragBar: true, showClose: false,
        backgroundColor: $r('app.color.canvas'), onWillDismiss: (action: SheetDismiss) => {
          this.cancel()
          action.dismiss()
        } })
  }
}
