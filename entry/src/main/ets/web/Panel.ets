import { common } from '@kit.AbilityKit'
import { preferences } from '@kit.ArkData'
import { openClashDashboard, Dashboard, firstDashboard, manualDashboard } from './OpenClash'
import { webview, WebNetErrorList } from '@kit.ArkWeb'
import { picker } from '@kit.CoreFileKit'
import { foreground } from '../Foreground'
import { AppIcon, Icon, serviceIcon } from '../components/AppIcon'
import { readCredential } from '../data/Vault'
import { ScanSession } from '../network/ScanSession'
import { Credential, ServiceEndpoint, themeColor, uid } from '../model/Types'
import { BASIC_FORBIDDEN, BASIC_REJECTED } from '../network/Probe'
import { clearSiteCookies, detectLogin, narrowTables, prelogin, restrictRequests, sameOrigin,
  dashboardSetup, submitLogin, targetUrl, tokenSetup } from './AuthEngine'
import { certificateDetails } from './Certificate'
import { management, ManagementAccess, AuthStep, WAN_HTTP_UNCONFIRMED } from './OpenWrtAuthManager'
import { authTrace } from './AuthTrace'
import { PinInfo } from './ManagementTrust'
import { ManagementSheet } from './ManagementSheet'
import { managementUrl } from './LuciProtocol'

const FAILURE = '自动登录失败，请检查凭据或手动登录'
const AUTH_REQUIRED = '已连接，需要认证'
const LIMIT = 2

// ArkWeb pauses JavaScript timers globally. A different controller may be the
// first one attached after returning to the foreground.
let webTimersPaused = false

function syncWebTimers(): void {
  if (webTimersPaused === !foreground.active) {
    return
  }
  try {
    if (foreground.active) {
      webview.WebviewController.resumeAllTimers()
    } else {
      webview.WebviewController.pauseAllTimers()
    }
    webTimersPaused = !foreground.active
  } catch (error) {
    console.warn(`无法切换网页定时器状态：${(error as Error).message}`)
  }
}

class PageTimer {
  private handle: number = -1
  private task?: () => void
  private delay: number = 0

  schedule(delay: number, task: () => void): void {
    this.pause()
    this.task = task
    this.delay = delay
    this.resume()
  }

  pause(): void {
    clearTimeout(this.handle)
    this.handle = -1
  }

  resume(): void {
    if (!foreground.active || !this.task || this.handle !== -1) {
      return
    }
    const handle = setTimeout(() => {
      if (foreground.active && this.handle === handle) {
        const task = this.task
        this.handle = -1
        this.task = undefined
        task?.()
      }
    }, this.delay)
    this.handle = handle
  }

  cancel(): void {
    this.pause()
    this.task = undefined
  }
}

@Component
export struct WebPanel {
  @Prop nodeName: string
  @Prop bottomInset: number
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
  @State private loginSheet: boolean = false
  @State private pin: PinInfo | undefined = undefined
  @State private busy: boolean = false
  @State private authError: string = ''
  @State private suspended: boolean = false
  @State private resolvingDashboard: boolean = false
  private access?: ManagementAccess
  private explicit: boolean = false
  private legacyScript: boolean = false
  private webLogout: boolean = false
  private proxyPending: boolean = false
  private proxyAttempted: boolean = false
  private controller: webview.WebviewController = new webview.WebviewController()
  private origin: string = ''
  private attached: boolean = false
  private disposed: boolean = false
  private requests: ScanSession = new ScanSession()
  private firstPage: boolean = true
  private documentId: number = 0
  private attempts: number = 0
  private basicCredential?: Credential
  private basicEntry: string = ''
  private dashboardPage: string = ''
  private dashboardScripts: ScriptItem[] = []
  private pendingDashboard: boolean = false
  private warned: boolean = false
  private scriptAllowed: boolean | undefined = undefined
  private maskTimer: PageTimer = new PageTimer()
  private checkTimer: PageTimer = new PageTimer()
  private pendingOpen?: number

  private readonly visibilityChanged = (active: boolean): void => {
    if (this.attached || this.pendingOpen !== undefined) {
      syncWebTimers()
    }
    if (active) {
      if (this.resolvingDashboard && this.pendingDashboard) {
        this.prepareDashboard()
      }
      this.checkTimer.resume()
      this.maskTimer.resume()
      if (this.pendingOpen !== undefined) {
        this.open(this.pendingOpen)
      }
    } else {
      this.saveCookies()
      this.checkTimer.pause()
      this.maskTimer.pause()
    }
  }

  aboutToAppear(): void {
    foreground.subscribe(this.visibilityChanged)
    this.clean = this.fullscreen
    this.activeChannel = this.channel === 'lan' && this.service.lanUrl ? 'lan' : 'wan'
    this.prepareDashboard()
  }

  aboutToDisappear(): void {
    foreground.unsubscribe(this.visibilityChanged)
    this.saveCookies()
    this.disposed = true
    this.detachManagement()
    this.requests.cancel()
    this.dashboardScripts = []
    this.basicCredential = undefined
    this.checkTimer.cancel()
    this.maskTimer.cancel()
  }

  private saveCookies(): void {
    if (this.attached && this.service.source !== 'core_luci') {
      // ArkWeb otherwise batches persistent cookies for up to 30 seconds.
      webview.WebCookieManager.saveCookieAsync().catch(() => console.warn('无法保存网页 Cookie'))
    }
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
    if (this.loginSheet) {
      this.cancelSheet()
    } else if (this.attached && this.controller.accessBackward()) {
      this.error = ''
      this.controller.backward()
    } else {
      this.onHome()
    }
  }

  private setLoginMask(show: boolean): void {
    this.maskTimer.cancel()
    if (this.masked !== show) {
      this.getUIContext().animateTo({ duration: 160 }, () => { this.masked = show })
    }
    if (show) {
      this.maskTimer.schedule(5000, () => this.setLoginMask(false))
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
    this.saveCookies()
    this.basicEntry = ''
    this.detachManagement()
    this.suspended = false
    this.pendingOpen = undefined
    this.checkTimer.cancel()
    this.setLoginMask(false)
    this.attached = false
    this.firstPage = true
    this.documentId++
    this.progress = 0
    this.error = ''
    this.origin = ''
    this.dashboardPage = ''
    this.dashboardScripts = []
    this.basicCredential = undefined
    if (resetAuth || this.service.authType === 'basic_auth') {
      this.attempts = 0
      this.warned = false
      this.scriptAllowed = undefined
    }
    this.activeChannel = channel
    this.controller = new webview.WebviewController()
    this.generation++
    this.prepareDashboard()
  }

  // ArkWeb installs document-start scripts when Web is created, before the SPA reads its route.
  private async prepareDashboard(): Promise<void> {
    if (this.service.builtinType !== 'mihomo' || this.service.authType !== 'token_secret') {
      return
    }
    this.resolvingDashboard = true
    this.pendingDashboard = !foreground.active
    if (this.pendingDashboard) {
      return
    }
    const key = this.generation
    try {
      const dashboard = await this.resolveDashboard(key)
      if (!this.active(key) || !dashboard) {
        return
      }
      const target = targetUrl(this.service, this.activeChannel)
      this.dashboardPage = `${target.origin}/ui/${dashboard.name}/`
      if (dashboard.secret !== undefined) {
        // Never place a secret in loadUrl, a navigation request or an external browser URL.
        this.dashboardPage += `#wrt-${uid()}`
        this.dashboardScripts = [{ scriptRules: [target.origin],
          script: dashboardSetup(target.origin, this.dashboardPage, dashboard.secret) }]
      }
    } catch {
      if (this.active(key)) {
        this.error = '无法初始化面板，请检查服务地址后重试'
      }
    } finally {
      if (this.active(key)) {
        this.resolvingDashboard = false
      }
    }
  }

  private async resolveDashboard(key: number): Promise<Dashboard | undefined> {
    const service = this.service
    try {
      const panel = targetUrl(service, this.activeChannel)
      const direct = /^\/ui\/(zashboard|metacubexd|yacd|dashboard)\/?$/.exec(panel.pathname)
      if (direct && !panel.search) {
        const manual = (await readCredential(service.id))?.secret ?? ''
        if (!manual && (panel.hash || !panel.pathname.endsWith('/') || direct[1] === 'yacd' || direct[1] === 'dashboard')) {
          return undefined
        }
        return manualDashboard(direct[1], manual)
      }
      if (panel.href !== `${panel.origin}/ui/` && panel.href !== `${panel.origin}/ui`) {
        return undefined
      }
      const manual = (await readCredential(service.id))?.secret ?? ''
      const active = (): boolean => this.active(key) && foreground.active
      if (!active()) {
        return undefined
      }
      const preferred = await this.preferredDashboard(active, manual)
      if (preferred || !manual || !active()) {
        return preferred
      }
      return await firstDashboard(panel.origin, this.requests, manual)
    } catch {
      // Inaccessible credentials must leave manual login available.
      return undefined
    }
  }

  private async preferredDashboard(active: () => boolean, manual: string): Promise<Dashboard | undefined> {
    const service = this.service
    try {
      if (this.activeChannel !== 'lan' || service.source !== 'auto_discovered' || this.attempts !== 0) {
        return undefined
      }
      const panel = targetUrl(service, this.activeChannel)
      const core = this.services.find((s: ServiceEndpoint) => s.source === 'core_luci' &&
        s.routerId === service.routerId && !!s.lanUrl)
      if (!core) {
        return undefined
      }
      const luci = targetUrl(core, 'lan')
      if (luci.hostname !== panel.hostname || luci.protocol !== panel.protocol || panel.port !== '9090' ||
        panel.href !== `${panel.origin}/ui/` || !/^\/cgi-bin\/luci\/?$/.test(luci.pathname) ||
        !/^(10\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.)/.test(panel.hostname) ||
        !/^\d+\.\d+\.\d+\.\d+$/.test(panel.hostname)) {
        return undefined
      }
      const access = await management.restoreExisting(core, 'lan', active)
      if (!active() || !access) {
        return undefined
      }
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext
      const grants = await preferences.getPreferences(ctx, { name: 'openclash_grants' })
      const pair = `${luci.href}\n${panel.href}`
      const saved = await grants.get(service.id, '')
      if (!active()) {
        return undefined
      }
      const metadata = `dashboard:${pair}`
      if (saved !== pair && !(manual && saved === metadata)) {
        const result = await this.getUIContext().getPromptAction().showDialog({
          title: manual ? '允许读取 OpenClash 默认面板？' : '允许 OpenClash 免登？',
          message: (manual ? `使用 ${luci.origin} 的 LuCI 会话查询默认面板，使用你填写的密钥连接 ${panel.origin}，不读取 OpenClash 密钥。` :
            `使用 ${luci.origin} 的 LuCI 会话读取默认面板和密钥，交给 ${panel.origin}。仅在信任此网络和设备时允许。`) +
            '面板可能将密钥保存在本机网页存储中，可在设置中清理浏览数据。',
          buttons: [{ text: '手动登录', color: $r('app.color.muted') },
            { text: '允许并记住', color: $r('app.color.action_text') }]
        })
        if (!active() || result.index !== 1) {
          return undefined
        }
        await grants.put(service.id, manual ? metadata : pair)
        await grants.flush()
      }
      return await openClashDashboard(luci.origin, panel.port, this.requests, active, access, manual)
    } catch {
      // A cancelled dialog or inaccessible credentials must leave manual login available.
      return undefined
    }
  }

  private detachManagement(): void {
    this.access?.observe(undefined)
    if (this.webLogout) {
      this.finishWebLogout(false)
    }
    this.access?.closeWeb()
    this.access?.cancelLogin()
    this.access = undefined
    this.loginSheet = false
    this.busy = false
    this.authError = ''
    this.pin = undefined
    this.legacyScript = false
    this.proxyPending = false
    this.proxyAttempted = false
  }

  private suspend(message: string): void {
    this.access?.closeWeb()
    this.webLogout = false
    this.pendingOpen = undefined
    this.checkTimer.cancel()
    this.setLoginMask(false)
    this.error = message
    this.loginSheet = false
    this.busy = false
    this.attached = false
    this.progress = 0
    this.suspended = true
    this.generation++
    this.controller = new webview.WebviewController()
  }

  private cancelSheet(): void {
    this.access?.cancelLogin()
    this.suspend('已取消管理登录')
  }

  private async advance(key: number, task: Promise<AuthStep>): Promise<void> {
    this.busy = true
    this.authError = ''
    try {
      const result = await task
      authTrace(`panel auth=${result.state} active=${this.active(key)}`)
      if (!this.active(key) || !this.access) {
        return
      }
      this.busy = false
      this.setLoginMask(false)
      if (result.state === 'login') {
        this.suspend('请登录后访问管理页面')
      } else if (result.state === 'manual' || result.state === 'verify') {
        this.pin = result.pin
        this.authError = result.message ?? ''
        this.loginSheet = true
      } else {
        this.loginSheet = false
        this.legacyScript = result.state === 'webOnly' && !this.access.connected() && this.service.authType === 'custom_js'
        if (result.message) {
          this.toast(result.message)
        }
        this.access.openWeb()
        this.proxyPending = true
        this.controller.loadUrl(this.access.page)
      }
    } catch (error) {
      if (this.active(key)) {
        this.busy = false
        const message = (error as Error).message
        if (this.loginSheet && !this.pin) {
          this.authError = message
        } else {
          this.suspend(message)
        }
      }
    }
  }

  private openManagement(key: number): void {
    const explicit = this.explicit
    this.explicit = false
    const access = management.access(this.service, this.activeChannel)
    authTrace('panel attach')
    this.access = access
    this.origin = access.origin
    this.attached = true
    access.observe((reload: boolean, message: string) => {
      authTrace(`panel auth event reload=${reload}`)
      if (this.disposed || this.access !== access) {
        return
      }
      if (reload) {
        this.restart(this.activeChannel, false)
      } else {
        this.suspend(message)
      }
    })
    this.setLoginMask(true)
    this.advance(key, access.enter(explicit, true))
  }

  @Builder
  private managementSheet() {
    ManagementSheet({ nodeName: this.nodeName, origin: this.origin, pin: this.pin, busy: this.busy,
      errorText: this.authError, bottomInset: this.bottomInset,
      onCancel: () => this.cancelSheet(),
      onTrust: () => {
        if (!this.busy && this.access && this.pin) {
          this.advance(this.generation, this.access.enter(true, true, this.pin))
        }
      },
      onLogin: (username: string, password: string, save: boolean) => {
        if (!this.busy && this.access && !this.pin) {
          this.advance(this.generation, this.access.login(username, password, save))
        }
      } })
  }

  private async open(key: number): Promise<void> {
    if (!this.active(key)) {
      return
    }
    syncWebTimers()
    if (!foreground.active) {
      this.pendingOpen = key
      return
    }
    this.pendingOpen = undefined
    try {
      if (this.service.source === 'core_luci') {
        this.openManagement(key)
        return
      }
      const target = targetUrl(this.service, this.activeChannel)
      this.origin = target.origin
      restrictRequests(this.controller, this.origin)
      this.attached = true
      let page = this.dashboardPage || target.href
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
        if (this.service.authType === 'basic_auth' && !/[?#]/.test(page)) {
          this.basicEntry = page
        }
        this.controller.loadUrl(page)
      }
    } catch (error) {
      if (this.active(key)) {
        this.setLoginMask(false)
        this.error = (error as Error).message === WAN_HTTP_UNCONFIRMED ? WAN_HTTP_UNCONFIRMED :
          '无法安全打开此服务，请检查地址或系统 Web 组件。'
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
    if (this.service.source === 'core_luci') {
      if (request.isMainFrame()) {
        if (value !== this.access?.page || request.isRedirect()) {
          this.proxyPending = false
        }
        this.observeLogout(value)
      }
      return false
    }
    if (value === 'about:blank' && this.firstPage) {
      return false
    }
    if (sameOrigin(this.origin, value)) {
      if (this.basicEntry && request.isMainFrame()) {
        const entryGet = this.attempts === 0 && request.getRequestMethod() === 'GET' &&
          (value === this.basicEntry || request.isRedirect()) && !/[?#]/.test(value)
        this.basicEntry = entryGet ? value : ''
      }
      return false
    }
    if (request.isMainFrame()) {
      this.setLoginMask(false)
      this.toast('已拦截指向其他来源的跳转')
    }
    return true
  }

  private async ssl(key: number, event: SslErrorEvent): Promise<void> {
    if (this.active(key) && this.access && await this.access.allowWebCertificate(event) && this.active(key)) {
      event.handler.handleConfirm()
      return
    }
    if (this.service.source !== 'core_luci' && this.active(key) && this.service.trustSelfSignedCert && !event.isFatalError &&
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

  private async proxyBasic(key: number, event: OnHttpAuthRequestEvent): Promise<void> {
    const access = this.access
    const target = targetUrl(this.service, this.activeChannel)
    const page = this.controller.getUrl()
    // ArkWeb supplies host/realm, not a trustworthy subresource URL. Only answer
    // the initial challenge after native authentication at this exact endpoint.
    const host = event.host.toLowerCase()
    if (!access || !this.proxyPending || !this.firstPage || this.proxyAttempted ||
      (host !== target.host.toLowerCase() && host !== target.hostname.toLowerCase() && !sameOrigin(this.origin, event.host)) ||
      (page && page !== 'about:blank' && page !== access.page)) {
      event.handler.cancel()
      return
    }
    this.proxyAttempted = true
    try {
      const pair = await access.webBasic()
      if (!pair || !this.active(key) || this.access !== access || !this.proxyPending || !this.firstPage || !foreground.active ||
        this.controller.getUrl() !== page) {
        event.handler.cancel()
        return
      }
      if (!event.handler.confirm(pair.username, pair.password)) {
        this.error = BASIC_REJECTED
      }
    } catch {
      event.handler.cancel()
      if (this.active(key)) {
        this.error = AUTH_REQUIRED
      }
    }
  }

  private async basic(key: number, event: OnHttpAuthRequestEvent): Promise<void> {
    if (this.active(key) && this.service.source === 'core_luci') {
      await this.proxyBasic(key, event)
      return
    }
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
    if (this.basicEntry && !this.hasEntryCookies()) {
      this.basicEntry = ''
    }
    this.attempts++
    if (!event.handler.confirm(credential.username, credential.password)) {
      this.error = BASIC_REJECTED
    }
  }

  private hasEntryCookies(): boolean {
    try {
      return webview.WebCookieManager.fetchCookieSync(this.basicEntry).length > 0
    } catch {
      console.warn('无法读取网页 Cookie，跳过认证后的首屏刷新')
      return false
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

  private canAuthenticate(key: number, doc: number): boolean {
    if (!this.current(key, doc)) {
      return false
    }
    if (!foreground.active) {
      this.checkTimer.schedule(0, () => this.authenticate(key, doc))
      return false
    }
    return true
  }

  private async authenticate(key: number, doc: number): Promise<void> {
    const type = this.service.authType
    try {
      if (!this.canAuthenticate(key, doc)) {
        return
      }
      const luci = type === 'luci_form'
      if (luci || type === 'custom_js') {
        const login = await this.controller.runJavaScript(detectLogin(this.origin, luci))
        if (!this.canAuthenticate(key, doc)) {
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
      if (type === 'token_secret' && (this.dashboardPage || (this.service.builtinType === 'mihomo' &&
        this.service.source === 'auto_discovered' && this.controller.getUrl() === `${this.origin}/ui/`))) {
        return
      }
      const credential = await this.credential(key)
      if (!this.canAuthenticate(key, doc)) {
        return
      }
      if (!credential || (type === 'token_secret' && !credential.secret) ||
        (luci && (!credential.username || !credential.password))) {
        this.setLoginMask(false)
        return
      }
      if (type === 'custom_js') {
        if (credential.customLoginJs.trim()) {
          if (!await this.approveScript(key) || !this.canAuthenticate(key, doc)) {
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
        this.checkTimer.schedule(1600, () => {
          if (this.current(key, doc)) {
            this.setLoginMask(false)
            if (type === 'custom_js') {
              this.authenticate(key, doc)
            }
          }
        })
      }
    } catch {
      if (this.active(key) && this.documentId === doc) {
        this.failLogin()
      }
    }
  }

  private observeLogout(page: string): void {
    if (this.access && managementUrl(this.origin, page) && /\/admin\/logout\/?$/.test(page.split(/[?#]/)[0])) {
      this.webLogout = true
    }
  }

  private finishWebLogout(success: boolean): void {
    this.webLogout = false
    this.access?.logout(true).catch((error: Error) => this.toast(error.message))
    if (!success) {
      this.toast('已在本地退出，服务端注销结果未确认')
    }
  }

  private begin(key: number, page: string): void {
    if (!this.active(key) || !page || page === 'about:blank') {
      return
    }
    this.checkTimer.cancel()
    this.documentId++
    if (this.service.source === 'core_luci') {
      this.observeLogout(page)
      return
    }
    if (!sameOrigin(this.origin, page)) {
      this.controller.stop()
      this.setLoginMask(false)
      this.error = '已阻止此服务跳转至其他来源。'
    }
  }

  private async end(key: number, page: string): Promise<void> {
    if (!this.active(key) || !page || page === 'about:blank') {
      return
    }
    if (this.webLogout) {
      this.finishWebLogout(true)
      return
    }
    if (!sameOrigin(this.origin, page)) {
      if (this.service.source === 'core_luci') {
        this.firstPage = false
      }
      return
    }
    this.basicCredential = undefined
    if (this.error) {
      return
    }
    this.saveCookies()
    const doc = this.documentId
    this.progress = 100
    if (this.firstPage) {
      this.firstPage = false
      this.controller.clearHistory()
      // The Basic challenge response can omit existing cookies. Revalidate only the initial GET.
      const refresh = this.attempts === 1 && this.basicEntry === page && foreground.active &&
        this.controller.getUrl() === page
      this.basicEntry = ''
      if (refresh) {
        this.controller.refresh()
        return
      }
    }
    if (this.access) {
      if (!managementUrl(this.origin, page)) {
        return
      }
      try {
        const login = await this.controller.runJavaScript(detectLogin(this.origin, true))
        if (!this.current(key, doc)) {
          return
        }
        await this.access.webLoaded(login === 'true', () => this.current(key, doc))
      } catch {
        if (this.current(key, doc)) {
          this.toast('无法核验 LuCI 网页会话')
        }
      }
      if (!this.current(key, doc)) {
        return
      }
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
    if (this.active(key) && doc === this.documentId && (this.service.source !== 'core_luci' || this.legacyScript)) {
      if (this.service.authType === 'custom_js') {
        this.checkTimer.schedule(350, () => this.authenticate(key, doc))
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
    if (this.service.source === 'core_luci') {
      if (this.access && !this.suspended) {
        this.access.logout().catch((error: Error) => this.toast(error.message))
      } else {
        this.explicit = true
        this.restart(this.activeChannel, true)
      }
      return
    }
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
      { value: this.service.source === 'core_luci' ? (this.suspended ? '登录' : '退出管理登录') : '清除 Cookie 并重登',
        action: () => { this.reauthenticate() } },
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
    Web({ src: '', controller: this.controller,
      incognitoMode: this.service.source === 'core_luci' }).width('100%').height('100%')
      .darkMode(WebDarkMode.Auto)
      .javaScriptOnDocumentStart(this.dashboardScripts)
      .javaScriptAccess(true).domStorageAccess(true).fileAccess(this.service.source !== 'core_luci').mixedMode(MixedMode.None)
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
      .onNavigationEntryCommitted((event) => {
        if (this.active(key) && this.basicEntry && event.isMainFrame && event.url !== 'about:blank' && this.attempts === 0) {
          this.basicEntry = ''
        }
        if (this.active(key) && this.proxyPending && event.isMainFrame && event.url !== 'about:blank') {
          this.proxyPending = false
        }
      })
      .onPageEnd((event) => { this.end(key, event.url) })
      .onProgressChange((event) => {
        if (this.active(key)) {
          this.progress = event.newProgress
        }
      })
      .onHttpErrorReceive((event) => {
        if (!this.active(key)) {
          return
        }
        if (this.service.source === 'core_luci') {
          const status = event.response.getResponseCode()
          if (this.webLogout && event.request.isMainFrame()) {
            this.finishWebLogout(false)
          } else if (status === 403 && managementUrl(this.origin, event.request.getRequestUrl()) &&
            event.response.getResponseHeader().some((header: Header) =>
              header.headerKey.toLowerCase() === 'x-luci-login-required' && /^(yes|true|1)$/i.test(header.headerValue.trim()))) {
            this.access?.webExpired().catch(() => {
              if (this.active(key)) {
                this.suspend('会话已过期，请重新登录')
              }
            })
          } else if (status === 401 && event.request.isMainFrame() && sameOrigin(this.origin, event.request.getRequestUrl())) {
            this.error = this.proxyAttempted ? BASIC_REJECTED : AUTH_REQUIRED
          }
          return
        }
        if (this.service.authType !== 'basic_auth' || this.error ||
          !event.request.isMainFrame() || !sameOrigin(this.origin, event.request.getRequestUrl())) {
          return
        }
        this.basicEntry = ''
        const status = event.response.getResponseCode()
        if (status === 401) {
          this.error = this.attempts > 0 ? BASIC_REJECTED : AUTH_REQUIRED
        } else if (status === 403) {
          this.error = BASIC_FORBIDDEN
        }
      })
      .onErrorReceive((event) => {
        if (this.service.source === 'core_luci' && event.request.isMainFrame()) {
          if (this.active(key) && this.webLogout && event.error.getErrorCode() !== WebNetErrorList.ERR_ABORTED) {
            this.finishWebLogout(false)
            return
          }
          authTrace(`panel main error=${event.error.getErrorCode()} active=${this.active(key)} existingError=${!!this.error}`)
        }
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
        ForEach(this.suspended || this.resolvingDashboard ? [] : [this.generation], (key: number) => {
          this.browser(key)
        }, (key: number) => key.toString())
        if (this.progress > 0 && this.progress < 100) {
          Row().height(2).width(`${this.progress}%`).backgroundColor($r('app.color.brand')).position({ left: 0, top: 0 })
        }
        if (this.error) {
          Column({ space: 16 }) {
            Text(this.error).fontSize(15).textAlign(TextAlign.Center).fontColor($r('app.color.ink'))
            Button(this.suspended ? '登录' : '重试').backgroundColor($r('app.color.action_fill')).fontColor(Color.White)
              .onClick(() => {
                this.explicit = this.suspended
                this.restart(this.activeChannel, false)
              })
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
    .bindSheet($$this.loginSheet, this.managementSheet, { height: '75%', dragBar: true, showClose: false,
      backgroundColor: $r('app.color.canvas'), onWillDismiss: (action: SheetDismiss) => {
        this.cancelSheet()
        action.dismiss()
      } })
  }
}
