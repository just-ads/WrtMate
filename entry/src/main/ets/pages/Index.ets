import { common, ConfigurationConstant } from '@kit.AbilityKit'
import { BusinessError, commonEventManager } from '@kit.BasicServicesKit'
import { window } from '@kit.ArkUI'
import { connection } from '@kit.NetworkKit'
import { ICON_FONT } from '../components/AppIcon'
import { Home } from './Home'
import { Editor } from '../editor/Editor'
import { Settings } from '../settings/Settings'
import { WebPanel } from '../web/Panel'
import { authenticate, loadState, saveState } from '../data/Store'
import { readCredential, removeCredential, saveCredential } from '../data/Vault'
import { address, AppState, Credential, emptyState, newRouter, newService, RouterProfile, ServiceEndpoint,
  SettingsData, uid } from '../model/Types'
import { offline, resolveRoute, RouteState } from '../network/Route'
import { discover } from '../network/Discovery'
import { ScanSession } from '../network/ScanSession'
import { readConsent, requestConsent, revokeConsent } from '../privacy/Consent'
import { PrivacyStatus, PrivacyPolicy } from '../privacy/PrivacyViews'

@Entry
@Component
struct Index {
  @State private data: AppState = emptyState()
  @State private phase: string = 'loading'
  @State private showingPolicy: boolean = false
  private privacySubscriber?: commonEventManager.CommonEventSubscriber
  @State private route: RouteState = offline()
  @State private scanning: boolean = false
  @State private secured: boolean = false
  @State private cards: ServiceEndpoint[] = []
  @State private online: string[] = []
  @State private sheet: boolean = false
  @State private bottomInset: number = 0
  @State private editingRouter: RouterProfile = newRouter()
  @State private editingService: ServiceEndpoint = newService('', false)
  @State private selected: ServiceEndpoint = newService('', false)
  @State private backTick: number = 0
  private scan?: ScanSession
  private monitor?: connection.NetConnection
  private monitoring: boolean = false
  private generation: number = 0
  private timer: number = -1
  private writing: boolean = false
  private mainWindow?: window.Window
  private readonly onAvoidAreaChange = (event: window.AvoidAreaOptions): void => {
    if (event.type === window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR) {
      this.bottomInset = this.getUIContext().px2vp(event.area.bottomRect.height)
    }
  }

  private contextOfPage(): common.UIAbilityContext {
    return this.getUIContext().getHostContext() as common.UIAbilityContext
  }

  private toast(message: string): void {
    this.getUIContext().getPromptAction().showToast({ message })
  }

  private applyTheme(theme: string): void {
    const mode = theme === 'dark' ? ConfigurationConstant.ColorMode.COLOR_MODE_DARK :
      theme === 'light' ? ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT :
        ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET
    this.contextOfPage().getApplicationContext().setColorMode(mode)
  }

  aboutToAppear(): void {
    this.getUIContext().getFont().registerFont({ familyName: ICON_FONT, familySrc: $rawfile('fonts/tabler-outline.ttf') })
    try {
      this.mainWindow = this.contextOfPage().windowStage.getMainWindowSync()
      this.mainWindow.on('avoidAreaChange', this.onAvoidAreaChange)
      const area = this.mainWindow.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR)
      this.bottomInset = this.getUIContext().px2vp(area.bottomRect.height)
    } catch (error) {
      console.warn(`无法读取系统手势条安全区：${error}`)
    }
    this.watchConsent()
    this.checkConsent()
  }

  aboutToDisappear(): void {
    this.unwatchConsent()
    this.mainWindow?.off('avoidAreaChange', this.onAvoidAreaChange)
    this.stopAccess()
  }

  private stopAccess(): void {
    this.generation++
    clearTimeout(this.timer)
    this.scan?.cancel()
    this.scan = undefined
    if (this.monitoring) {
      this.monitor?.unregister(() => {})
      this.monitoring = false
    }
    this.monitor = undefined
  }

  private watchConsent(): void {
    // Subscribe before querying: the system dialog may finish while the page is starting.
    try {
      const subscriber = commonEventManager.createSubscriberSync({ events: ['usual.event.PRIVACY_STATE_CHANGED'] })
      commonEventManager.subscribe(subscriber, (error) => {
        if (subscriber !== this.privacySubscriber) {
          return
        }
        if (error) {
          console.warn(`无法监听隐私签署结果：${error.code}`)
          return
        }
        // An event is only a notification, never evidence of consent.
        this.checkConsent()
      })
      this.privacySubscriber = subscriber
    } catch (error) {
      console.warn(`无法订阅隐私签署事件：${(error as BusinessError).code}`)
    }
  }

  private unwatchConsent(): void {
    const subscriber = this.privacySubscriber
    if (subscriber) {
      this.privacySubscriber = undefined
      try {
        commonEventManager.unsubscribe(subscriber, (error) => {
          if (error) {
            console.warn(`无法取消隐私签署订阅：${error.code}`)
          }
        })
      } catch (error) {
        console.warn(`无法取消隐私签署订阅：${(error as BusinessError).code}`)
      }
    }
  }

  onPageShow(): void {
    if (this.phase === 'pendingConsent') {
      this.checkConsent()
    }
  }

  private checkConsent(afterWithdrawal: boolean = false): void {
    let accepted: boolean
    try {
      accepted = readConsent()
    } catch (error) {
      this.phase = (error as BusinessError).code === 1006700003 ? 'notHosted' : 'consentError'
      return
    }
    if (!accepted) {
      this.phase = afterWithdrawal ? 'offline' : 'pendingConsent'
      return
    }
    this.unwatchConsent()
    this.start()
  }

  private async chooseAgain(): Promise<void> {
    if (this.phase !== 'offline') {
      return
    }
    this.phase = 'loading'
    const token = ++this.generation
    try {
      await requestConsent(this.contextOfPage())
    } catch (_) {
      if (token === this.generation) {
        this.phase = 'offline'
        this.toast('无法打开系统隐私弹窗，请重试或重新启动应用')
      }
      return
    }
    if (token === this.generation) {
      this.checkConsent(true)
    }
  }

  private withdraw(): void {
    if (this.phase !== 'settings' && this.phase !== 'withdrawError') {
      return
    }
    this.showingPolicy = false
    this.stopAccess()
    this.data = emptyState()
    this.editingRouter = newRouter()
    this.editingService = newService('', false)
    this.selected = newService('', false)
    this.cards = []
    this.online = []
    this.scanning = false
    this.secured = false
    this.route = offline()
    try {
      revokeConsent()
      this.phase = 'offline'
    } catch (_) {
      this.phase = 'withdrawError'
    }
  }

  private async start(): Promise<void> {
    this.phase = 'loading'
    const token = ++this.generation
    try {
      const data = await loadState(this.contextOfPage())
      if (token !== this.generation) {
        return
      }
      this.data = data
      this.applyTheme(this.data.settings.theme)
    } catch (_) {
      this.phase = 'error'
      return
    }
    if (this.data.settings.biometric) {
      try {
        if (!await authenticate()) {
          this.phase = 'locked'
          return
        }
      } catch (_) {
        this.phase = 'locked'
        return
      }
    }
    if (token !== this.generation) {
      return
    }
    this.phase = 'home'
    this.scan = new ScanSession()
    const monitor = connection.createNetConnection()
    this.monitor = monitor
    monitor.on('netAvailable', () => this.networkChanged(monitor))
    monitor.on('netLost', () => this.networkChanged(monitor))
    monitor.register((error) => {
      // Registration can finish after withdrawal or even after a new consent.
      if (this.monitor !== monitor) {
        if (!error) {
          monitor.unregister(() => {})
        }
        return
      }
      this.monitoring = !error
      if (error) {
        this.toast('无法监听网络变化，请手动重测')
      }
    })
    this.refresh()
  }

  private networkChanged(monitor: connection.NetConnection): void {
    if (monitor !== this.monitor) {
      return
    }
    clearTimeout(this.timer)
    this.timer = setTimeout(() => this.refresh(), 100)
  }

  private active(): RouterProfile {
    if (!this.data.routers.length) {
      return newRouter()
    }
    const router = this.data.routers.find((r: RouterProfile) => r.id === this.data.activeId)
    if (!router) {
      throw new Error('节点索引无效')
    }
    return router
  }

  private core(): ServiceEndpoint {
    const router = this.active()
    if (!router.id) {
      return newService('', true)
    }
    const core = router.services.find((s: ServiceEndpoint) => s.source === 'core_luci')
    if (!core) {
      throw new Error('节点缺少 LuCI')
    }
    return core
  }

  private async checkCredential(core: ServiceEndpoint, token: number): Promise<void> {
    try {
      const value = await readCredential(core.id)
      if (token === this.generation) {
        this.secured = value !== undefined
      }
    } catch (_) {
      if (token === this.generation) {
        this.secured = false
        this.toast('无法读取加密凭据')
      }
    }
  }

  private async refresh(reset: boolean = false): Promise<void> {
    const scan = this.scan
    if (!scan) {
      return
    }
    const token = ++this.generation
    const router = this.active()
    const settings = this.data.settings
    if (reset || !router.id) {
      this.cards = router.services.filter((s: ServiceEndpoint) => s.source !== 'core_luci')
      this.online = []
      this.secured = false
      this.route = offline()
    }
    this.scanning = !!router.id
    if (!router.id) {
      return
    }
    this.checkCredential(this.core(), token)
    try {
      const route = await resolveRoute(router, settings, (direct: RouteState) => {
        if (token === this.generation) {
          this.route = direct
        }
      }, scan)
      if (token !== this.generation) {
        return
      }
      this.route = route
      if (this.phase === 'web' && (route.activeChannel === 'offline' || !address(this.selected, route.activeChannel))) {
        this.phase = 'home'
        this.toast(route.activeChannel === 'offline' ? '无法连接' : '服务未配置当前网络地址')
      }
      if (route.activeChannel === 'offline') {
        this.online = []
        this.cards = router.services.filter((s: ServiceEndpoint) => s.source !== 'core_luci')
        return
      }
      const found = await discover(router, settings, route.activeChannel, scan)
      if (token === this.generation) {
        this.cards = found.cards
        this.online = found.online
      }
    } catch (_) {
      if (token === this.generation) {
        this.route = offline()
        if (this.phase === 'web') {
          this.phase = 'home'
        }
        this.online = []
        this.toast('无法连接')
      }
    } finally {
      if (token === this.generation) {
        this.scanning = false
      }
    }
  }

  private async persist(routers: RouterProfile[], activeId: string, settings: SettingsData): Promise<void> {
    const scan = this.scan
    if (!scan) {
      throw new Error('隐私授权已撤回')
    }
    if (this.writing) {
      throw new Error('配置正在保存')
    }
    this.writing = true
    try {
      const next: AppState = { routers, activeId, settings }
      await saveState(this.contextOfPage(), next)
      if (scan.cancelled) {
        throw new Error('隐私授权已撤回')
      }
      this.data = next
    } finally {
      this.writing = false
    }
  }

  private async switchNode(id: string): Promise<void> {
    if (id === this.data.activeId) {
      return
    }
    try {
      await this.persist(this.data.routers, id, this.data.settings)
      this.refresh(true)
    } catch (_) {
      this.toast('切换节点失败，请重试')
    }
  }

  private edit(router: RouterProfile, service: ServiceEndpoint): void {
    this.editingRouter = router
    this.editingService = service
    this.sheet = true
  }

  private async erase(ids: string[]): Promise<void> {
    try {
      await Promise.all(ids.map((id: string) => removeCredential(id)))
    } catch (_) {
      this.toast('部分旧凭据未能删除，请在设置中清理')
    }
  }

  private async saveEditor(name: string, service: ServiceEndpoint, credential?: Credential): Promise<void> {
    const old = this.editingRouter
    const core = service.source === 'core_luci'
    const id = old.id || uid()
    const previous = this.editingService.id
    // Rotate the alias on edit: a failed topology write must never bind a new password to an old host.
    service.id = uid()
    service.routerId = id
    const services = old.services.filter((s: ServiceEndpoint) => s.id !== previous)
    services.push(service)
    services.sort((a: ServiceEndpoint, b: ServiceEndpoint) => a.sortOrder - b.sortOrder)
    const next: RouterProfile = {
      id, name, lanHost: core ? service.lanUrl : old.lanHost, wanHost: core ? service.wanUrl : old.wanHost,
      autoDiscoverEnabled: old.autoDiscoverEnabled, services
    }
    const routers = this.data.routers.map((r: RouterProfile) => r.id === id ? next : r)
    if (!old.id) {
      routers.push(next)
    }
    if (credential) {
      await saveCredential(service.id, credential)
    }
    try {
      await this.persist(routers, id, this.data.settings)
    } catch (error) {
      if (credential) {
        await this.erase([service.id])
      }
      throw new Error('节点配置保存失败')
    }
    this.sheet = false
    this.refresh(true)
    if (previous) {
      await this.erase([previous])
    }
  }

  private async deleteEditor(): Promise<void> {
    const node = this.editingRouter
    const service = this.editingService
    const removeNode = service.source === 'core_luci'
    const ids = removeNode ? node.services.map((s: ServiceEndpoint) => s.id) : [service.id]
    const routers = this.data.routers.filter((r: RouterProfile) => !removeNode || r.id !== node.id)
    if (!removeNode) {
      const updated: RouterProfile = {
        id: node.id, name: node.name, lanHost: node.lanHost, wanHost: node.wanHost,
        autoDiscoverEnabled: node.autoDiscoverEnabled,
        services: node.services.filter((s: ServiceEndpoint) => s.id !== service.id)
      }
      routers[routers.findIndex((r: RouterProfile) => r.id === node.id)] = updated
    }
    await this.persist(routers, removeNode ? (routers.length ? routers[0].id : '') : node.id, this.data.settings)
    this.sheet = false
    this.refresh(true)
    await this.erase(ids)
  }

  private async configure(value: SettingsData): Promise<void> {
    const before = this.data.settings
    try {
      await this.persist(this.data.routers, this.data.activeId, value)
      if (value.theme !== before.theme) {
        this.applyTheme(value.theme)
      }
      if (value.discovery !== before.discovery || value.lucky !== before.lucky || value.mihomo !== before.mihomo ||
        value.preferLan !== before.preferLan || value.timeout !== before.timeout) {
        this.refresh(true)
      }
    } catch (_) {
      this.toast('设置未保存，请重试')
    }
  }

  private async importNodes(nodes: RouterProfile[]): Promise<void> {
    try {
      await this.persist(this.data.routers.concat(nodes), nodes[0].id, this.data.settings)
      this.phase = 'home'
      this.refresh(true)
      this.toast(`已导入 ${nodes.length} 个节点，请重新配置凭据`)
    } catch (_) {
      this.toast('无法保存导入的节点')
    }
  }

  private openPanel(s: ServiceEndpoint): void {
    if (this.route.activeChannel === 'offline') {
      if (this.scanning) {
        this.toast('正在检测网络，请稍候')
        return
      }
      this.getUIContext().showAlertDialog({
        message: '无法连接',
        primaryButton: { value: '编辑地址', action: () => this.edit(this.active(), this.core()) },
        secondaryButton: { value: '重试探测', action: () => this.refresh() }
      })
      return
    }
    if (!address(s, this.route.activeChannel)) {
      this.toast('请先配置当前网络下的服务地址')
      this.edit(this.active(), s)
      return
    }
    this.selected = s
    this.phase = 'web'
  }

  private panelList(): ServiceEndpoint[] {
    return [this.core()].concat(this.cards).filter((s: ServiceEndpoint) => !!address(s, this.route.activeChannel))
  }

  onBackPress(): boolean {
    if (this.showingPolicy) {
      this.showingPolicy = false
    } else if (this.sheet) {
      this.sheet = false
    } else if (this.phase === 'settings') {
      this.phase = 'home'
    } else if (this.phase === 'web') {
      this.backTick++
    } else {
      return false
    }
    return true
  }

  @Builder
  editor() {
    Editor({
      bottomInset: this.bottomInset,
      router: this.editingRouter, service: this.editingService, nodeMode: this.editingService.source === 'core_luci',
      onClose: () => { this.sheet = false },
      onSave: (name: string, service: ServiceEndpoint, value: Credential | undefined) => this.saveEditor(name, service, value),
      onDelete: () => this.deleteEditor()
    })
  }

  build() {
    Stack() {
      if (this.showingPolicy) {
        PrivacyPolicy({ bottomInset: this.bottomInset,
          onClose: () => { this.showingPolicy = false }, onWithdraw: () => { this.withdraw() } })
      } else if (this.phase === 'pendingConsent' || this.phase === 'offline' || this.phase === 'consentError' ||
        this.phase === 'withdrawError' || this.phase === 'notHosted') {
        PrivacyStatus({ bottomInset: this.bottomInset, phase: this.phase, onChoose: () => { this.chooseAgain() },
          onRetry: () => { this.phase === 'withdrawError' ? this.withdraw() : this.checkConsent() } })
      } else if (this.phase === 'loading') {
        LoadingProgress().size({ width: 40, height: 40 }).color($r('app.color.brand'))
      } else if (this.phase === 'locked' || this.phase === 'error') {
        Column({ space: 18 }) {
          Image($r('app.media.app_icon')).width(72).height(72).borderRadius(22)
          Text(this.phase === 'locked' ? 'WrtMate 已锁定' : '无法读取本地配置')
            .fontSize(20).fontColor($r('app.color.ink'))
          Button(this.phase === 'locked' ? '验证身份' : '重试')
            .backgroundColor($r('app.color.action_fill')).fontColor(Color.White).onClick(() => this.checkConsent())
        }
      } else if (this.phase === 'settings') {
        Settings({ state: this.data, bottomInset: this.bottomInset, onClose: () => { this.phase = 'home' },
          onPolicy: () => { this.showingPolicy = true },
          onSettings: (value: SettingsData) => { this.configure(value) },
          onImport: (routers: RouterProfile[]) => { this.importNodes(routers) },
          onCleared: () => { this.secured = false } })
      } else if (this.phase === 'web' && this.route.activeChannel !== 'offline' &&
        address(this.selected, this.route.activeChannel)) {
        ForEach([this.selected], (s: ServiceEndpoint) => {
          WebPanel({ service: s, services: this.panelList(), channel: this.route.activeChannel,
            fullscreen: this.data.settings.fullscreen, backTick: this.backTick,
            onHome: () => { this.phase = 'home' },
            onSwitch: (id: string) => {
              const target = this.panelList().find((item: ServiceEndpoint) => item.id === id)
              if (target) {
                this.openPanel(target)
              }
            } })
        }, (s: ServiceEndpoint) => `${s.id}:${this.route.activeChannel}`)
      } else if (this.phase === 'home') {
        Home({ router: this.active(), routers: this.data.routers, core: this.core(), route: this.route,
          cards: this.cards, online: this.online, scanning: this.scanning, secured: this.secured,
          onScan: () => { if (!this.scanning) { this.refresh() } },
          onSettings: () => { this.phase = 'settings' }, onNode: (id: string) => { this.switchNode(id) },
          onAdd: () => this.edit(newRouter(), newService('', true)),
          onEdit: (s: ServiceEndpoint) => this.edit(this.active(), s), onOpen: (s: ServiceEndpoint) => this.openPanel(s) })
      }
    }.width('100%').height('100%')
    .backgroundColor(this.phase === 'web' && !this.showingPolicy ? $r('app.color.surface') : $r('app.color.canvas'))
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP])
    .bindSheet($$this.sheet, this.editor, { height: '82%', dragBar: true, showClose: false,
      backgroundColor: $r('app.color.canvas') })
  }
}
