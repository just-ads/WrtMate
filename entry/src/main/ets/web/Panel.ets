import { common } from '@kit.AbilityKit'
import { preferences } from '@kit.ArkData'
import { openClashDashboard, Dashboard } from './OpenClash'
import { webview, WebNetErrorList } from '@kit.ArkWeb'
import { picker } from '@kit.CoreFileKit'
import { AppIcon, Icon, serviceIcon } from '../components/AppIcon'
import { readCredential } from '../data/Vault'
import { ScanSession } from '../network/ScanSession'
import { Credential, ServiceEndpoint, themeColor } from '../model/Types'
import { BASIC_FORBIDDEN, BASIC_REJECTED } from '../network/Probe'
import { clearSiteCookies, detectLogin, narrowTables, prelogin, restrictRequests, sameOrigin,
  submitLogin, targetUrl, tokenSetup } from './AuthEngine'
import { certificateDetails } from './Certificate'

const FAILURE = '自动登录失败，请检查凭据或手动登录'
const AUTH_REQUIRED = '已连接，需要认证'
const LIMIT = 2

@Component
export struct WebPanel {
  @Prop service: ServiceEndpoint
  @Prop services: ServiceEndpoint[]
  @Prop channel: string
  @Prop fullscreen: boolean
  @Prop @Watch('back') backTick: number
  onHome: () => void = () => {}
  onSwitch: (id: string) => void = () => {}

  @State private activeChannel: string = 'wan'
  @State private clean: boolean = false
  @State private generation: number = 0
  @State private progress: number = 0
  @State private masked: boolean = false
  @State private error: string = ''
  private controller: webview.WebviewController = new webview.WebviewController()
  private origin: string = ''
  private attached: boolean = false
  private disposed: boolean = false
  private requests: ScanSession = new ScanSession()
  private firstPage: boolean = true
  private documentId: number = 0
  private attempts: number = 0
  private basicCredential?: Credential
  private dashboard?: Dashboard
  private warned: boolean = false
  private scriptAllowed: boolean | undefined = undefined
  private maskTimer: number = -1
  private checkTimer: number = -1

  aboutToAppear(): void {
    this.clean = this.fullscreen
    this.activeChannel = this.channel === 'lan' && this.service.lanUrl ? 'lan' : 'wan'
  }

  aboutToDisappear(): void {
    this.disposed = true
    this.requests.cancel()
    this.dashboard = undefined
    this.basicCredential = undefined
    clearTimeout(this.checkTimer)
    clearTimeout(this.maskTimer)
  }

  private active(key: number): boolean {
    return !this.disposed && key === this.generation
  }

  private toast(message: string): void {
    if (!this.disposed) {
      this.getUIContext().getPromptAction().showToast({ message })
    }
  }

  private back(): void {
    if (this.attached && this.controller.accessBackward()) {
      this.error = ''
      this.controller.backward()
    } else {
      this.onHome()
    }
  }

  private setLoginMask(show: boolean): void {
    clearTimeout(this.maskTimer)
    if (this.masked !== show) {
      this.getUIContext().animateTo({ duration: 160 }, () => { this.masked = show })
    }
    if (show) {
      this.maskTimer = setTimeout(() => this.setLoginMask(false), 5000)
    }
  }

  private failLogin(): void {
    this.setLoginMask(false)
    if (!this.warned) {
      this.warned = true
      this.toast(FAILURE)
    }
  }

  // Recreate the Web and history stack when changing origin. Old requests, file
  // pickers, AssetStore reads and callbacks must not affect the new session.
  private restart(channel: string, resetAuth: boolean): void {
    clearTimeout(this.checkTimer)
    this.setLoginMask(false)
    this.attached = false
    this.firstPage = true
    this.documentId++
    this.progress = 0
    this.error = ''
    this.origin = ''
    this.dashboard = undefined
    this.basicCredential = undefined
    if (resetAuth || this.service.authType === 'basic_auth') {
      this.attempts = 0
      this.warned = false
      this.scriptAllowed = undefined
    }
    this.activeChannel = channel
    this.controller = new webview.WebviewController()
    this.generation++
  }

  private async resolveDashboard(key: number): Promise<Dashboard | undefined> {
    const service = this.service
    if (this.activeChannel !== 'lan' || service.source !== 'auto_discovered' ||
      service.builtinType !== 'mihomo' || service.authType !== 'token_secret' || this.attempts !== 0) {
      return undefined
    }
    const core = this.services.find((s: ServiceEndpoint) => s.source === 'core_luci' &&
      s.routerId === service.routerId && !!s.lanUrl)
    if (!core) {
      return undefined
    }
    try {
      const luci = targetUrl(core, 'lan')
      const panel = targetUrl(service, 'lan')
      if (luci.hostname !== panel.hostname || luci.protocol !== panel.protocol || panel.port !== '9090' ||
        panel.href !== `${panel.origin}/ui/` || !/^\/cgi-bin\/luci\/?$/.test(luci.pathname) ||
        !/^(10\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.)/.test(panel.hostname) ||
        !/^\d+\.\d+\.\d+\.\d+$/.test(panel.hostname)) {
        return undefined
      }
      const manual = await readCredential(service.id)
      if (manual?.secret || !this.active(key) ||
        !/(^|;\s*)sysauth(?:_https?)?=[^;]+/.test(webview.WebCookieManager.fetchCookieSync(luci.href))) {
        return undefined
      }
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext
      const grants = await preferences.getPreferences(ctx, { name: 'openclash_grants' })
      const pair = `${luci.href}\n${panel.href}`
      const saved = await grants.get(service.id, '')
      if (!this.active(key)) {
        return undefined
      }
      if (saved !== pair) {
        const result = await this.getUIContext().getPromptAction().showDialog({
          title: '允许 OpenClash 免登？',
          message: `使用 ${luci.origin} 的 LuCI 会话读取默认面板和密钥，交给 ${panel.origin}。仅在信任此网络和设备时允许。WrtMate 只记住授权，不保存密钥。`,
          buttons: [{ text: '手动登录', color: $r('app.color.muted') },
            { text: '允许并记住', color: $r('app.color.action_text') }]
        })
        if (!this.active(key) || result.index !== 1) {
          return undefined
        }
        await grants.put(service.id, pair)
        await grants.flush()
      }
      return await openClashDashboard(luci.origin, panel.port, this.requests, () => this.active(key))
    } catch {
      // A cancelled dialog or inaccessible credentials must leave manual login available.
      return undefined
    }
  }

  private async open(key: number): Promise<void> {
    if (!this.active(key)) {
      return
    }
    try {
      const target = targetUrl(this.service, this.activeChannel)
      this.origin = target.origin
      restrictRequests(this.controller, this.origin)
      this.attached = true
      let page = target.href
      if (this.service.builtinType === 'mihomo') {
        const dashboard = await this.resolveDashboard(key)
        if (!this.active(key)) {
          return
        }
        if (dashboard) {
          this.dashboard = dashboard
          page = `${target.origin}/ui/${dashboard.name}/`
        }
      }
      if (this.service.authType === 'basic_auth') {
        // Have the first challenge ready to answer synchronously. Never add credentials to loadUrl.
        const value = await this.credential(key)
        if (!this.active(key) || this.error) {
          return
        }
        this.basicCredential = value
      }
      if (this.service.authType === 'luci_form' && this.attempts === 0 &&
        !/(^|;\s*)sysauth_https?=[^;]+/.test(webview.WebCookieManager.fetchCookieSync(target.href))) {
        const credential = await this.credential(key)
        if (this.active(key) && credential && credential.username && credential.password) {
          this.setLoginMask(true)
          try {
            page = await prelogin(target, credential, () => this.active(key), this.requests)
          } catch {
            // TLS trust is never relaxed in RCP. Let ArkWeb verify the site and
            // use the same-origin form fallback for TLS/network/cookie failures.
            page = target.href
          }
        }
      }
      if (this.active(key)) {
        this.controller.loadUrl(page)
      }
    } catch {
      if (this.active(key)) {
        this.setLoginMask(false)
        this.error = '无法安全打开此服务，请检查地址或系统 Web 组件。'
      }
    }
  }

  private async credential(key: number): Promise<Credential | undefined> {
    try {
      return await readCredential(this.service.id)
    } catch {
      if (this.active(key)) {
        if (this.service.authType === 'basic_auth') {
          this.error = '无法读取加密凭据，请解锁后重试'
        } else {
          this.toast('无法读取加密凭据，请手动登录')
        }
      }
      return undefined
    }
  }

  private intercept(key: number, request: WebResourceRequest): boolean {
    if (!this.active(key)) {
      return true
    }
    const value = request.getRequestUrl()
    if (value === 'about:blank' && this.firstPage) {
      return false
    }
    if (sameOrigin(this.origin, value)) {
      return false
    }
    if (request.isMainFrame()) {
      this.setLoginMask(false)
      this.toast('已拦截指向其他来源的跳转')
    }
    return true
  }

  private ssl(key: number, event: SslErrorEvent): void {
    if (this.active(key) && this.service.trustSelfSignedCert && !event.isFatalError &&
      event.error === SslError.Untrusted && this.origin.startsWith('https://') &&
      sameOrigin(this.origin, event.url)) {
      event.handler.handleConfirm()
      return
    }
    event.handler.handleCancel()
    if (this.active(key) && event.isMainFrame) {
      this.setLoginMask(false)
      this.error = '已连接，证书错误'
    }
  }

  private async basic(key: number, event: OnHttpAuthRequestEvent): Promise<void> {
    if (!this.active(key) || this.service.authType !== 'basic_auth' || !this.origin) {
      event.handler.cancel()
      return
    }
    const target = targetUrl(this.service, this.activeChannel)
    const host = event.host.toLowerCase()
    const page = this.controller.getUrl()
    if ((host !== target.hostname.toLowerCase() && host !== target.host.toLowerCase() &&
      !sameOrigin(this.origin, event.host)) ||
      (page && page !== 'about:blank' && !sameOrigin(this.origin, page))) {
      this.basicCredential = undefined
      this.error = '已连接，认证地址不符，已阻止发送凭据'
      event.handler.cancel()
      return
    }
    // A second challenge after confirm is a rejection, not a reason to replay the same password.
    if (this.attempts > 0) {
      this.error = BASIC_REJECTED
      event.handler.cancel()
      return
    }
    const doc = this.documentId
    const credential = this.firstPage ? this.basicCredential : await this.credential(key)
    if (!this.active(key) || this.documentId !== doc || this.attempts > 0) {
      event.handler.cancel()
      return
    }
    this.basicCredential = undefined
    if (!credential || !credential.username || !credential.password || credential.username.includes(':')) {
      if (!this.error) {
        this.error = AUTH_REQUIRED
      }
      event.handler.cancel()
      return
    }
    this.attempts++
    if (!event.handler.confirm(credential.username, credential.password)) {
      this.error = BASIC_REJECTED
    }
  }

  private networkError(code: number): string {
    switch (code) {
      case WebNetErrorList.ERR_INVALID_AUTH_CREDENTIALS: return BASIC_REJECTED
      case WebNetErrorList.ERR_MISSING_AUTH_CREDENTIALS: return AUTH_REQUIRED
      case WebNetErrorList.ERR_UNSUPPORTED_AUTH_SCHEME: return '已连接，不支持该认证方式'
      case WebNetErrorList.ERR_SSL_PROTOCOL_ERROR: return '已连接，协议错误'
      default: return '无法连接'
    }
  }

  private async approveScript(key: number): Promise<boolean> {
    if (this.scriptAllowed !== undefined) {
      return this.scriptAllowed
    }
    try {
      const result = await this.getUIContext().getPromptAction().showDialog({
        title: '允许自定义登录脚本？',
        message: `${this.origin}\n脚本可读取页面数据并执行操作。仅在确认脚本和服务可信时允许。`,
        buttons: [{ text: '不运行', color: $r('app.color.muted') },
          { text: '本次会话允许', color: $r('app.color.action_text') }]
      })
      if (this.active(key)) {
        this.scriptAllowed = result.index === 1
      }
    } catch {
      if (this.active(key)) {
        this.scriptAllowed = false
      }
    }
    return this.active(key) && this.scriptAllowed === true
  }

  private current(key: number, doc: number): boolean {
    return this.active(key) && this.documentId === doc && !this.error && this.attached &&
      sameOrigin(this.origin, this.controller.getUrl())
  }

  private async authenticate(key: number, doc: number): Promise<void> {
    const type = this.service.authType
    try {
      if (!this.current(key, doc)) {
        return
      }
      const luci = type === 'luci_form'
      if (luci || type === 'custom_js') {
        const login = await this.controller.runJavaScript(detectLogin(this.origin, luci))
        if (!this.current(key, doc)) {
          return
        }
        if (login !== 'true') {
          this.setLoginMask(false)
          return
        }
      } else if (type !== 'token_secret' || this.attempts > 0) {
        this.setLoginMask(false)
        return
      }
      if (this.attempts >= LIMIT) {
        this.failLogin()
        return
      }
      let credential = await this.credential(key)
      if (!this.current(key, doc)) {
        return
      }
      const dashboard = this.dashboard
      this.dashboard = undefined
      if (type === 'token_secret' && !credential?.secret && dashboard?.secret !== undefined &&
        this.controller.getUrl().startsWith(`${this.origin}/ui/${dashboard.name}/`)) {
        credential = { username: '', password: '', secret: dashboard.secret, customLoginJs: '' }
      } else if (!credential || (type === 'token_secret' && !credential.secret) ||
        (luci && (!credential.username || !credential.password))) {
        this.setLoginMask(false)
        return
      }
      if (type === 'custom_js') {
        if (credential.customLoginJs.trim()) {
          if (!await this.approveScript(key) || !this.current(key, doc)) {
            return
          }
        } else if (this.service.builtinType !== 'lucky' || !credential.username || !credential.password) {
          return
        }
      }
      const script = type === 'token_secret' ? tokenSetup(this.origin, credential.secret) :
        submitLogin(this.origin, luci, credential)
      this.attempts++
      this.setLoginMask(true)
      const result = await this.controller.runJavaScript(script)
      if (!this.current(key, doc)) {
        return
      }
      if (result !== 'true') {
        this.failLogin()
      } else if (!luci) {
        // A single-page app may change views without a new onPageEnd event.
        this.checkTimer = setTimeout(() => {
          if (this.current(key, doc)) {
            this.setLoginMask(false)
            if (type === 'custom_js') {
              this.authenticate(key, doc)
            }
          }
        }, 1600)
      }
    } catch {
      if (this.active(key) && this.documentId === doc) {
        this.failLogin()
      }
    }
  }

  private begin(key: number, page: string): void {
    if (!this.active(key) || !page || page === 'about:blank') {
      return
    }
    clearTimeout(this.checkTimer)
    this.documentId++
    if (!sameOrigin(this.origin, page)) {
      this.controller.stop()
      this.setLoginMask(false)
      this.error = '已阻止此服务跳转至其他来源。'
    }
  }

  private async end(key: number, page: string): Promise<void> {
    if (!this.active(key) || !sameOrigin(this.origin, page)) {
      return
    }
    this.basicCredential = undefined
    if (this.error) {
      return
    }
    const doc = this.documentId
    this.progress = 100
    if (this.firstPage) {
      this.firstPage = false
      this.controller.clearHistory()
    }
    if (this.service.builtinType === 'luci' || this.service.authType === 'luci_form') {
      try {
        await this.controller.runJavaScript(narrowTables(this.origin))
      } catch {
        if (this.active(key) && doc === this.documentId) {
          this.toast('无法应用窄屏表格适配')
        }
      }
    }
    if (this.active(key) && doc === this.documentId) {
      if (this.service.authType === 'custom_js') {
        this.checkTimer = setTimeout(() => this.authenticate(key, doc), 350)
      } else {
        this.authenticate(key, doc)
      }
    }
  }

  private async selectFiles(key: number, event: OnShowFileSelectorEvent): Promise<void> {
    const doc = this.documentId
    const mode = event.fileSelector.getMode()
    let files: string[] = []
    try {
      if (this.current(key, doc) && (mode === FileSelectorMode.FileOpenMode ||
        mode === FileSelectorMode.FileOpenMultipleMode)) {
        const context = this.getUIContext().getHostContext() as common.UIAbilityContext
        const options = new picker.DocumentSelectOptions()
        options.maxSelectNumber = mode === FileSelectorMode.FileOpenMultipleMode ? 20 : 1
        files = await new picker.DocumentViewPicker(context).select(options)
      }
    } catch {
      if (this.active(key)) {
        this.toast('未选择文件或无法访问文件')
      }
    }
    event.result.handleFileList(this.current(key, doc) ? files : [])
  }

  private reauthenticate(): void {
    try {
      clearSiteCookies(targetUrl(this.service, this.activeChannel))
      this.restart(this.activeChannel, true)
    } catch {
      this.toast('无法清除当前服务的 Cookie，请重试')
    }
  }

  private async certificate(): Promise<void> {
    const key = this.generation
    const doc = this.documentId
    const details = await certificateDetails(this.controller)
    if (this.active(key) && doc === this.documentId) {
      this.getUIContext().showAlertDialog({ title: 'SSL 证书详情', message: `${this.origin}\n\n${details}`,
        confirm: { value: '关闭', action: () => {} } })
    }
  }

  private async external(): Promise<void> {
    try {
      // Never export the current URL: a website may append session material to it.
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext
      await context.startAbility({ action: 'ohos.want.action.viewData',
        entities: ['entity.system.browsable'], uri: targetUrl(this.service, this.activeChannel).href })
    } catch {
      this.toast('无法打开系统浏览器')
    }
  }

  @Builder
  private serviceMenu() {
    Menu() {
      ForEach(this.services.filter((item: ServiceEndpoint) => item.routerId === this.service.routerId &&
        !!(item.wanUrl || item.lanUrl)), (item: ServiceEndpoint) => {
        MenuItem() {
          Row({ space: 8 }) {
            AppIcon(serviceIcon(item), 20, themeColor(item.themeColor))
            Text(item.name).fontSize(16).fontColor($r('app.color.ink')).maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis }).flexShrink(1)
            if (item.id === this.service.id) {
              AppIcon(Icon.Check, 18, $r('app.color.brand'))
            }
          }.constraintSize({ minHeight: 44 })
        }.enabled(item.id !== this.service.id).onClick(() => this.onSwitch(item.id))
          .accessibilityText(item.id === this.service.id ? `${item.name}，当前服务` : item.name)
      }, (item: ServiceEndpoint) => item.id)
    }
  }

  private moreMenu(): MenuElement[] {
    const lan = this.activeChannel === 'lan'
    return [
      { value: '进入纯净全屏', action: () => { this.clean = true } },
      { value: lan ? '切换至公网' : '切换至内网', enabled: !!(lan ? this.service.wanUrl : this.service.lanUrl),
        action: () => this.restart(lan ? 'wan' : 'lan', true) },
      { value: '清除 Cookie 并重登', action: () => { this.reauthenticate() } },
      { value: '查看 SSL 证书详情', action: () => { this.certificate() } },
      { value: '在系统浏览器中打开', action: () => { this.external() } }
    ]
  }

  @Builder
  private panelBar() {
    Row() {
      Button() {
        AppIcon(Icon.ChevronLeft, 23, $r('app.color.ink'))
      }.width(44).height(42).padding(0)
        .backgroundColor(Color.Transparent).accessibilityText('返回首页').onClick(() => this.onHome())
      Row().width(44)
      Row({ space: 6 }) {
        Row() {
          AppIcon(serviceIcon(this.service), 16, Color.White)
        }.width(20).height(20).justifyContent(FlexAlign.Center).borderRadius(6)
          .backgroundColor(themeColor(this.service.themeColor))
        Text(this.service.name).fontSize(14).fontWeight(FontWeight.Medium).fontColor($r('app.color.ink'))
          .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).flexShrink(1)
        AppIcon(Icon.ChevronDown, 15, $r('app.color.muted'))
      }.layoutWeight(1).height(32).justifyContent(FlexAlign.Center).borderRadius(16)
      .padding({ left: 10, right: 10 }).backgroundColor($r('app.color.control'))
      .accessibilityText(`切换服务，当前${this.service.name}`)
      .bindMenu(this.serviceMenu, { placement: Placement.Bottom })
      Button() {
        AppIcon(Icon.Refresh, 21, $r('app.color.ink'))
      }.width(44).height(42).padding(0).backgroundColor(Color.Transparent).accessibilityText('刷新').onClick(() => {
          if (this.error) {
            this.restart(this.activeChannel, false)
          } else if (this.attached && !this.firstPage) {
            this.controller.refresh()
          }
        })
      Button() {
        AppIcon(Icon.More, 23, $r('app.color.ink'))
      }.width(44).height(42).padding(0).backgroundColor(Color.Transparent).accessibilityText('更多操作')
        .bindMenu(this.moreMenu(), { placement: Placement.BottomRight })
    }.height(42).width('100%').backgroundColor($r('app.color.surface'))
  }

  @Builder
  private capsule() {
    Row() {
      Button() {
        Row({ space: 4 }) {
          AppIcon(Icon.Home, 18, $r('app.color.ink'))
          Text('首页').fontSize(14).fontColor($r('app.color.ink'))
        }
      }.height(44).padding({ left: 14, right: 14 }).backgroundColor(Color.Transparent)
        .accessibilityText('返回首页').onClick(() => this.onHome())
      Divider().vertical(true).height(16).color($r('app.color.muted')).opacity(0.45)
      Button() {
        Row({ space: 4 }) {
          AppIcon(Icon.Minimize, 18, $r('app.color.ink'))
          Text('退出全屏').fontSize(14).fontColor($r('app.color.ink'))
        }
      }.height(44).padding({ left: 14, right: 14 }).backgroundColor(Color.Transparent)
        .accessibilityText('退出全屏').onClick(() => { this.clean = false })
    }.borderRadius(24).backgroundColor($r('app.color.surface')).shadow({ radius: 14, color: '#24000000' })
    .margin({ right: 16, bottom: 28 })
  }

  @Builder
  private loginOverlay() {
    Column() {
      Column({ space: 10 }) {
        LoadingProgress().width(32).height(32).color($r('app.color.brand'))
        Text('正在通过 AssetStore 安全重登…').fontSize(14).fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.ink')).textAlign(TextAlign.Center)
        Text(this.service.name).fontSize(12).fontColor($r('app.color.muted')).maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }.padding(24).borderRadius(20).backgroundColor($r('app.color.surface')).constraintSize({ maxWidth: '90%' })
    }.width('100%').height('100%').justifyContent(FlexAlign.Center).backgroundColor('#26000000')
    .backdropBlur(16).hitTestBehavior(HitTestMode.Block).transition(TransitionEffect.OPACITY)
  }

  @Builder
  private browser(key: number) {
    Web({ src: '', controller: this.controller }).width('100%').height('100%')
      .javaScriptAccess(true).domStorageAccess(true).fileAccess(true).mixedMode(MixedMode.None)
      .multiWindowAccess(false).onConsole(() => true).onControllerAttached(() => { this.open(key) })
      .onOverrideUrlLoading((request) => this.intercept(key, request))
      .onLoadIntercept((event) => this.intercept(key, event.data))
      .onSslErrorEvent((event) => this.ssl(key, event))
      .onHttpAuthRequest((event) => {
        this.basic(key, event)
        return true
      })
      .onShowFileSelector((event) => {
        this.selectFiles(key, event)
        return true
      })
      .onPageBegin((event) => this.begin(key, event.url))
      .onPageEnd((event) => { this.end(key, event.url) })
      .onProgressChange((event) => {
        if (this.active(key)) {
          this.progress = event.newProgress
        }
      })
      .onHttpErrorReceive((event) => {
        if (!this.active(key) || this.service.authType !== 'basic_auth' || this.error ||
          !event.request.isMainFrame() || !sameOrigin(this.origin, event.request.getRequestUrl())) {
          return
        }
        const status = event.response.getResponseCode()
        if (status === 401) {
          this.error = this.attempts > 0 ? BASIC_REJECTED : AUTH_REQUIRED
        } else if (status === 403) {
          this.error = BASIC_FORBIDDEN
        }
      })
      .onErrorReceive((event) => {
        if (this.active(key) && event.request.isMainFrame() && !this.error &&
          sameOrigin(this.origin, event.request.getRequestUrl()) &&
          event.error.getErrorCode() !== WebNetErrorList.ERR_ABORTED) {
          this.setLoginMask(false)
          this.basicCredential = undefined
          this.error = this.networkError(event.error.getErrorCode())
        }
      })
  }

  build() {
    Column() {
      if (!this.clean) {
        this.panelBar()
      }
      Stack({ alignContent: Alignment.BottomEnd }) {
        ForEach([this.generation], (key: number) => {
          this.browser(key)
        }, (key: number) => key.toString())
        if (this.progress > 0 && this.progress < 100) {
          Row().height(2).width(`${this.progress}%`).backgroundColor($r('app.color.brand')).position({ left: 0, top: 0 })
        }
        if (this.error) {
          Column({ space: 16 }) {
            Text(this.error).fontSize(15).textAlign(TextAlign.Center).fontColor($r('app.color.ink'))
            Button('重试').backgroundColor($r('app.color.action_fill')).fontColor(Color.White)
              .onClick(() => this.restart(this.activeChannel, false))
          }.width('100%').height('100%').padding(24).justifyContent(FlexAlign.Center)
          .backgroundColor($r('app.color.canvas'))
        }
        if (this.masked) {
          this.loginOverlay()
        }
        if (this.clean) {
          this.capsule()
        }
      }.width('100%').layoutWeight(1).clip(true)
    }.width('100%').height('100%').backgroundColor($r('app.color.canvas'))
  }
}
