import { AuthType, Credential, RouterProfile, ServiceEndpoint, ThemeColorKey, normalizeUrl, themeColor, uid, withPort } from '../model/Types'
import { readCredential } from '../data/Vault'
import { AppIcon, Icon } from '../components/AppIcon'
import { probe, probeBasic, ProbeResult } from '../network/Probe'
import { ScanSession } from '../network/ScanSession'

interface Template {
  title: string
  name: string
  port: string
  color: ThemeColorKey
  auth: AuthType
}

const TEMPLATES: Template[] = [
  { title: 'Docker (Portainer)', name: 'Docker Portainer', port: ':9000', color: 'blue', auth: 'custom_js' },
  { title: 'AdGuard Home', name: 'AdGuard Home', port: ':3000', color: 'green', auth: 'basic_auth' },
  { title: 'Alist 网盘', name: 'Alist 网盘', port: ':5244', color: 'orange', auth: 'token_secret' },
  { title: 'CasaOS / NAS', name: 'CasaOS 面板', port: ':81', color: 'purple', auth: 'custom_js' },
  { title: '通用反代页', name: '通用反代页', port: ':8080', color: 'red', auth: 'basic_auth' }
]
const COLORS: ThemeColorKey[] = ['blue', 'green', 'orange', 'purple', 'red']
const COLOR_NAMES: string[] = ['鸿蒙蓝', '翡翠绿', '活力橙', '星云紫', '珊瑚红']
const METHODS: AuthType[] = ['luci_form', 'basic_auth', 'token_secret', 'custom_js', 'none']
const METHOD_NAMES: string[] = ['LuCI 表单', 'Basic Auth', 'Token Secret', '自定义 JS', '无密码']

interface Addresses {
  lan: string
  wan: string
}

@Styles
function formCard() {
  .width('100%')
  .padding(14)
  .borderRadius(16)
  .backgroundColor($r('app.color.surface'))
}

@Component
export struct Editor {
  @Prop router: RouterProfile
  @Prop service: ServiceEndpoint
  @Prop nodeMode: boolean
  @Prop bottomInset: number
  onClose: () => void = () => {}
  onSave: (name: string, service: ServiceEndpoint, credential: Credential | undefined) => Promise<void> =
    async () => {}
  onDelete: () => Promise<void> = async () => {}

  @State private name: string = ''
  @State private lan: string = ''
  @State private wan: string = ''
  @State private color: ThemeColorKey = 'blue'
  @State private auth: AuthType = 'none'
  @State private useBuiltinJs: boolean = false
  @State private trust: boolean = false
  @State private username: string = ''
  @State private password: string = ''
  @State private secret: string = ''
  @State private script: string = ''
  @State private notice: string = ''
  @State private error: string = ''
  @State private busy: boolean = false
  @State private readFailed: boolean = false
  private active: boolean = false
  private requests: ScanSession = new ScanSession()

  private editing(): boolean {
    return this.nodeMode ? !!this.router.id : !!this.service.id
  }

  aboutToAppear(): void {
    this.active = true
    this.name = this.nodeMode ? this.router.name : this.service.name
    this.lan = this.service.lanUrl || (this.nodeMode ? this.router.lanHost : '')
    this.wan = this.service.wanUrl || (this.nodeMode ? this.router.wanHost : '')
    this.color = this.service.themeColor
    this.auth = this.service.authType
    this.useBuiltinJs = this.service.builtinType === 'lucky'
    this.trust = this.service.trustSelfSignedCert
    if (this.editing() && this.service.id && this.auth !== 'none') {
      this.loadCredential()
    }
  }

  aboutToDisappear(): void {
    this.active = false
    this.requests.cancel()
    this.clearCredential()
  }

  private clearCredential(): void {
    this.username = ''
    this.password = ''
    this.secret = ''
    this.script = ''
  }

  private async loadCredential(): Promise<void> {
    this.busy = true
    this.error = ''
    this.notice = '正在读取加密凭据…'
    try {
      const value = await readCredential(this.service.id)
      if (value && this.active) {
        this.username = value.username
        this.password = value.password
        this.secret = value.secret
        this.script = value.customLoginJs
        this.useBuiltinJs = this.service.builtinType === 'lucky' && !this.script.trim()
      }
      this.readFailed = false
    } catch {
      this.readFailed = true
      this.error = '无法读取原凭据，请解锁设备后重试。'
    } finally {
      this.notice = ''
      this.busy = false
    }
  }

  private applyTemplate(item: Template): void {
    this.name = item.name
    this.lan = item.port
    this.wan = ''
    this.color = item.color
    this.auth = item.auth
    this.trust = false
    this.clearCredential()
    this.resetFeedback()
  }

  private resetFeedback(): void {
    this.error = ''
    this.notice = ''
  }

  private addresses(): Addresses | undefined {
    this.resetFeedback()
    const lan = this.lan.trim()
    const wan = this.wan.trim()
    if (!lan && (!this.nodeMode || !wan)) {
      this.error = this.nodeMode ? '请填写至少一个管理地址。' : '请填写内网地址。'
      return undefined
    }
    let local: string = ''
    try {
      if (!this.nodeMode && lan.startsWith(':')) {
        local = withPort(this.router.lanHost, lan)
      } else if (lan) {
        local = normalizeUrl(this.nodeMode && !lan.includes('://') ? `http://${lan}` : lan)
      }
    } catch {
      this.error = '内网地址无效，请检查主机、协议和端口。'
      return undefined
    }
    try {
      if (!this.nodeMode && wan.startsWith(':')) {
        if (!this.router.wanHost) {
          this.error = '路由器未配置公网地址，请填写完整地址。'
          return undefined
        }
        return { lan: local, wan: withPort(this.router.wanHost, wan) }
      }
      const remote = wan && !wan.includes('://') ? `https://${wan}` : wan
      return { lan: local, wan: remote ? normalizeUrl(remote) : '' }
    } catch {
      this.error = '公网地址无效，请检查主机、协议和端口。'
      return undefined
    }
  }

  private check(address: string): Promise<ProbeResult> {
    return this.auth === 'basic_auth' ? probeBasic(address, this.requests) : probe(address, 3000, this.requests)
  }

  private confirmBasic(label: string, address: string): Promise<boolean> {
    const warning = address.toLowerCase().startsWith('http://') ? '\nHTTP 明文传输，用户名和密码可能被截获。' : ''
    return new Promise<boolean>((resolve) => {
      this.getUIContext().showAlertDialog({
        title: `${label}服务要求 Basic 认证`,
        message: `仅向以下地址发送一次用户名和密码？\n${address}${warning}`,
        primaryButton: { value: '取消', defaultFocus: true, action: () => resolve(false) },
        secondaryButton: { value: '发送一次', action: () => resolve(true) },
        cancel: () => resolve(false)
      })
    })
  }

  private async test(): Promise<void> {
    if (!this.active || this.busy) {
      return
    }
    const urls = this.addresses()
    if (!urls) {
      return
    }
    this.busy = true
    this.notice = '连接中…'
    try {
      let address = urls.lan || urls.wan
      let result = await this.check(address)
      if (this.active && result.kind === 'offline' && urls.wan && address !== urls.wan) {
        address = urls.wan
        result = await this.check(address)
      }
      const label = address === urls.lan ? '内网' : '公网'
      // Authentication is separate from reachability. Never try another host after a challenge.
      if (this.active && result.challenge && this.username.trim() && this.password) {
        const value = this.credential()
        if (value && await this.confirmBasic(label, address) && this.active) {
          result = await probeBasic(address, this.requests, value)
        }
      }
      if (this.active) {
        this.notice = result.kind === 'offline' || result.kind === 'failed' ? result.message : `${label}${result.message}`
      }
    } finally {
      this.busy = false
    }
  }

  private credential(): Credential | undefined {
    const value: Credential = { username: '', password: '', secret: '', customLoginJs: '' }
    if (this.auth === 'basic_auth' || this.auth === 'luci_form' ||
      (this.auth === 'custom_js' && this.useBuiltinJs)) {
      if (!this.username.trim() && !this.password) {
        return undefined
      }
      if (!this.username.trim() || !this.password) {
        this.error = this.auth === 'basic_auth' ? '请同时填写 Basic Auth 用户名和密码。' :
          '请同时填写用户名和密码，或全部留空以手动登录。'
        return undefined
      }
      if (this.auth === 'basic_auth' && this.username.includes(':')) {
        this.error = 'Basic Auth 用户名不能包含冒号。'
        return undefined
      }
      value.username = this.username.trim()
      value.password = this.password
    } else if (this.auth === 'token_secret' && this.secret.trim()) {
      value.secret = this.secret.trim()
    } else if (this.auth === 'custom_js') {
      if (!this.script.trim() && !this.username.trim() && !this.password) {
        return undefined
      }
      if (!this.script.trim()) {
        this.error = '请填写自动登录脚本，或将凭据和脚本全部留空。'
        return undefined
      }
      if (!!this.username.trim() !== !!this.password) {
        this.error = '请同时填写用户名和密码。'
        return undefined
      }
      value.username = this.username.trim()
      value.password = this.password
      value.customLoginJs = this.script
    } else {
      return undefined
    }
    return value
  }

  private save(): void {
    if (this.busy || this.readFailed) {
      return
    }
    const name = this.name.trim()
    if (!name) {
      this.error = this.nodeMode ? '请填写路由器名称。' : '请填写服务名称。'
      return
    }
    const urls = this.addresses()
    if (!urls) {
      return
    }
    const value = this.credential()
    if (this.error) {
      return
    }
    const draft: ServiceEndpoint = {
      id: this.service.id || uid(), routerId: this.router.id,
      name: this.nodeMode ? this.service.name : name,
      source: this.service.source, builtinType: this.service.builtinType,
      iconKey: this.service.iconKey, themeColor: this.color,
      lanUrl: urls.lan, wanUrl: urls.wan, authType: this.auth,
      trustSelfSignedCert: this.trust,
      pinned: this.service.source === 'auto_discovered' || this.service.pinned,
      sortOrder: this.service.sortOrder
    }
    const routerName = this.nodeMode ? name : this.router.name
    const changed = urls.lan !== this.service.lanUrl || urls.wan !== this.service.wanUrl
    if (this.editing() && changed && (value || this.trust)) {
      // Confirm the exact snapshot to be saved, including newly added WAN destinations.
      const targets = urls.wan ? `${urls.lan}\n${urls.wan}` : urls.lan
      this.getUIContext().showAlertDialog({
        title: '管理地址已改变',
        message: `保存后，免登凭据、脚本或证书信任设置将用于以下地址。请确认它们均由你信任的主机提供：\n${targets}`,
        primaryButton: { value: '返回检查', action: () => {} },
        secondaryButton: { value: '确认并保存', action: () => {
          this.commit(() => this.onSave(routerName, draft, value), false)
        } }
      })
      return
    }
    this.commit(() => this.onSave(routerName, draft, value), false)
  }

  private deleteLabel(): string {
    if (this.nodeMode) {
      return '删除节点'
    }
    return this.service.source === 'auto_discovered' ? '重置为默认探测' : '删除服务'
  }

  private confirmDelete(): void {
    const label = this.deleteLabel()
    const target = this.nodeMode ? this.router.name : this.service.name
    let message = `将删除「${target}」及其凭据，无法撤销。`
    if (this.nodeMode) {
      message = `将删除「${target}」及其所有服务和凭据，无法撤销。`
    } else if (this.service.source === 'auto_discovered') {
      message = `将清除「${target}」的手动配置和凭据，恢复自动探测。`
    }
    this.getUIContext().showAlertDialog({
      title: `${label}？`, message: message,
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: { value: label, fontColor: $r('app.color.danger_text'), action: () => {
        this.commit(() => this.onDelete(), true)
      } }
    })
  }

  private async commit(action: () => Promise<void>, removing: boolean): Promise<void> {
    if (!this.active || this.busy) {
      return
    }
    this.busy = true
    this.error = ''
    this.notice = removing ? '正在处理…' : '正在保存…'
    try {
      await action()
    } catch {
      this.error = `${removing ? this.deleteLabel() : '保存'}失败，请检查设备解锁状态和存储空间后重试。`
    } finally {
      this.busy = false
      this.notice = ''
    }
  }

  @Builder
  private label(text: string) {
    Text(text).fontSize(13).fontWeight(FontWeight.Medium).fontColor($r('app.color.muted'))
  }

  @Builder
  private field(read: () => string, hint: string, masked: boolean, update: (text: string) => void) {
    // Read state inside TextInput so async credential loading updates an already open sheet.
    TextInput({ text: read(), placeholder: hint })
      .width('100%').height(44).borderRadius(10).fontSize(15)
      .backgroundColor($r('app.color.canvas')).fontColor($r('app.color.ink'))
      .placeholderColor($r('app.color.muted')).enableAutoFill(false)
      .type(masked ? InputType.Password : InputType.Normal)
      .onChange((text: string) => {
        update(text)
        this.resetFeedback()
      })
  }

  @Builder
  private templates() {
    Scroll() {
      Row({ space: 8 }) {
        ForEach(TEMPLATES, (item: Template) => {
          Button(item.title).fontSize(13).height(36).fontColor($r('app.color.ink'))
            .backgroundColor($r('app.color.surface')).onClick(() => this.applyTemplate(item))
        }, (item: Template) => item.title)
      }
    }.scrollable(ScrollDirection.Horizontal).scrollBar(BarState.Off).width('100%')
  }

  @Builder
  private identityCard() {
    Column({ space: 8 }) {
      this.label(this.nodeMode ? '路由器名称 *' : '服务名称 *')
      this.field(() => this.name, this.nodeMode ? '例如：家里的 OpenWrt' : '例如：Alist 网盘', false,
        (text: string) => { this.name = text })
      if (!this.nodeMode) {
        this.label('卡片主题色')
        Row({ space: 4 }) {
          ForEach(COLORS, (key: ThemeColorKey, index: number) => {
            Button({ type: ButtonType.Circle }) {
              Row().width(28).height(28).backgroundColor(themeColor(key))
                .border({ color: $r('app.color.ink'), width: this.color === key ? 2 : 0, radius: 14 })
            }.width(40).height(40).backgroundColor(Color.Transparent)
            .accessibilityText(COLOR_NAMES[index] + (this.color === key ? '，已选中' : ''))
            .onClick(() => { this.color = key })
          }, (key: ThemeColorKey) => key)
        }
      }
    }.alignItems(HorizontalAlign.Start).formCard()
  }

  @Builder
  private addressCard() {
    Column({ space: 8 }) {
      this.label(this.nodeMode ? '内网地址' : '内网地址 *')
      this.field(() => this.lan, this.nodeMode ? 'http://192.168.1.1' : ':5244 或完整的 HTTP(S) 地址', false,
        (text: string) => { this.lan = text })
      if (this.nodeMode) {
        Text('内外网至少填写一个地址。内网默认 HTTP，公网默认 HTTPS。仅在可信网络中使用 HTTP。')
          .fontSize(12).fontColor($r('app.color.muted'))
      } else if (this.router.lanHost) {
        Text(`仅填 :端口/路径 时沿用 ${this.router.lanHost} 的协议和主机`)
          .fontSize(12).fontColor($r('app.color.muted'))
      }
      this.label('公网地址（选填）')
      this.field(() => this.wan, !this.nodeMode && this.router.wanHost ? ':5000 或完整的 HTTP(S) 地址' :
        'https://example.com', false, (text: string) => { this.wan = text })
      if (!this.nodeMode && this.router.wanHost) {
        Text(`仅填 :端口/路径 时沿用 ${this.router.wanHost} 的协议和主机`)
          .fontSize(12).fontColor($r('app.color.muted'))
      }
    }.alignItems(HorizontalAlign.Start).formCard()
  }

  @Builder
  private loginCard() {
    Column({ space: 10 }) {
      this.label(this.nodeMode ? 'LuCI 免登方式' : '免登方式')
      Flex({ wrap: FlexWrap.Wrap }) {
        ForEach(METHODS, (method: AuthType, index: number) => {
          Button(METHOD_NAMES[index]).fontSize(13).height(36).margin({ right: 6, bottom: 6 })
            .fontColor(this.auth === method ? Color.White : $r('app.color.ink'))
            .backgroundColor(this.auth === method ? $r('app.color.action_fill') : $r('app.color.control'))
            .accessibilityText(METHOD_NAMES[index] + (this.auth === method ? '，已选中' : ''))
            .onClick(() => {
              this.auth = method
              this.resetFeedback()
            })
        }, (method: AuthType) => method)
      }.width('100%')
      if (this.auth !== 'none') {
        this.label(this.auth === 'basic_auth' ? 'AssetStore 加密存储 · 打开服务时自动认证' :
          'AssetStore 加密存储 · 留空则手动登录')
      }
      if (this.auth === 'basic_auth') {
        Text('公网域名默认使用 HTTPS。使用 HTTP 时，账号和密码将以明文传输。')
          .fontSize(12).fontColor($r('app.color.muted'))
      }
      if (this.auth === 'luci_form' || this.auth === 'basic_auth' || this.auth === 'custom_js') {
        this.field(() => this.username, '用户名', false, (text: string) => { this.username = text })
        this.field(() => this.password, '密码', true, (text: string) => { this.password = text })
      } else if (this.auth === 'token_secret') {
        this.field(() => this.secret, 'Token / Secret', true, (text: string) => { this.secret = text })
      }
      if (this.auth === 'custom_js' && this.service.builtinType === 'lucky') {
        Row() {
          this.label('使用内置 JS')
          Blank()
          Toggle({ type: ToggleType.Switch, isOn: this.useBuiltinJs }).selectedColor($r('app.color.brand'))
            .accessibilityText('使用内置 JS')
            .onChange((enabled: boolean) => {
              this.useBuiltinJs = enabled
              this.resetFeedback()
            })
        }.width('100%')
      }
      if (this.auth === 'custom_js' && !this.useBuiltinJs) {
        Text('脚本可用 username 和 password 变量，请勿把密码直接写入代码。')
          .fontSize(12).fontColor($r('app.color.muted'))
        TextArea({ text: this.script, placeholder: '仅输入你信任的自动登录 JavaScript' })
          .width('100%').height(128).fontSize(14).fontFamily('monospace').borderRadius(10)
          .fontColor($r('app.color.ink')).backgroundColor($r('app.color.canvas'))
          .placeholderColor($r('app.color.muted')).enableAutoFill(false)
          .onChange((text: string) => {
            this.script = text
            this.resetFeedback()
          })
      }
      Row({ space: 8 }) {
        Text('信任此主机的自签名 SSL 证书').layoutWeight(1).fontSize(14).fontColor($r('app.color.ink'))
        Toggle({ type: ToggleType.Switch, isOn: this.trust }).selectedColor($r('app.color.brand'))
          .onChange((checked: boolean) => { this.trust = checked })
      }.width('100%')
    }.alignItems(HorizontalAlign.Start).formCard()
  }

  @Builder
  private footer() {
    Column({ space: 8 }) {
      if (this.error || this.notice) {
        Text(this.error || this.notice).fontSize(13).textAlign(TextAlign.Center)
          .fontColor(this.error ? $r('app.color.danger_text') : $r('app.color.muted'))
      }
      Row({ space: 10 }) {
        Button('测试连通性').layoutWeight(1).height(46).fontSize(15)
          .fontColor($r('app.color.ink')).backgroundColor($r('app.color.control'))
          .enabled(!this.readFailed).onClick(() => { this.test() })
        Button(this.readFailed ? '重试读取' : (this.nodeMode ? '保存节点' : '保存服务'))
          .layoutWeight(1).height(46).fontSize(15).fontColor(Color.White)
          .backgroundColor($r('app.color.action_fill')).onClick(() => {
            if (this.readFailed) {
              this.loadCredential()
            } else {
              this.save()
            }
          })
      }.width('100%')
      if (this.editing()) {
        Button(this.deleteLabel()).height(36).fontSize(14).fontColor($r('app.color.danger_text'))
          .backgroundColor(Color.Transparent).onClick(() => this.confirmDelete())
      }
    }.width('100%').padding({ left: 16, right: 16, top: 12, bottom: 10 + this.bottomInset })
    .backgroundColor($r('app.color.surface')).enabled(!this.busy)
  }

  build() {
    Column() {
      Row() {
        Text(this.nodeMode ? (this.editing() ? '编辑路由器节点' : '添加路由器节点') :
          (this.editing() ? '编辑服务' : '添加自定义 Web 服务'))
          .layoutWeight(1).fontSize(19).fontWeight(FontWeight.Bold).fontColor($r('app.color.ink'))
        Button({ type: ButtonType.Circle }) {
          AppIcon(Icon.Close, 24, $r('app.color.muted'))
        }.width(40).height(40).backgroundColor($r('app.color.control'))
          .enabled(!this.busy).accessibilityText('关闭').onClick(() => this.onClose())
      }.width('100%').padding({ left: 16, right: 16, top: 10, bottom: 12 })
      Scroll() {
        Column({ space: 12 }) {
          if (!this.nodeMode && !this.editing()) {
            this.templates()
          }
          this.identityCard()
          this.addressCard()
          this.loginCard()
        }.width('100%').padding({ left: 16, right: 16, bottom: 16 })
        .enabled(!this.busy && !this.readFailed)
      }.width('100%').layoutWeight(1).align(Alignment.Top).scrollBar(BarState.Auto)
      this.footer()
    }.width('100%').height('100%').backgroundColor($r('app.color.canvas'))
  }
}
