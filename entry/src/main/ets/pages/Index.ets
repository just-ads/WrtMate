import { common, ConfigurationConstant } from '@kit.AbilityKit'
import { BusinessError, commonEventManager } from '@kit.BasicServicesKit'
import { window } from '@kit.ArkUI'
import { connection } from '@kit.NetworkKit'
import { foreground } from '../Foreground'
import { ICON_FONT } from '../components/AppIcon'
import { Home } from './Home'
import { Editor } from '../editor/Editor'
import { Settings } from '../settings/Settings'
import { WebPanel } from '../web/Panel'
import { management } from '../web/OpenWrtAuthManager'
import { Workbench } from './Workbench'
import { removeSsh } from '../ssh/SshStore'
import { closeSshSession } from '../ssh/Terminal'
import { setLoginBlocked } from '../data/SessionVault'
import { clearManagementTrust } from '../web/ManagementTrust'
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
  @State private foreground: boolean = false
  @State private networkTick: number = 0
  private destination: string = 'monitor'
  private scan?: ScanSession
  private probing?: ScanSession
  private refreshPending: boolean = false
  private networkPending: boolean = false
  private manualChannel?: string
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
    foreground.subscribe(this.visibilityChanged)
    this.visibilityChanged(foreground.active)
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
    foreground.setPage(false)
    foreground.unsubscribe(this.visibilityChanged)
    this.unwatchConsent()
    this.mainWindow?.off('avoidAreaChange', this.onAvoidAreaChange)
    this.stopAccess()
  }

  private stopAccess(): void {
    management.release()
    closeSshSession()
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
    foreground.setPage(true)
  }

  onPageHide(): void {
    foreground.setPage(false)
  }

  private readonly visibilityChanged = (active: boolean): void => {
    management.setForeground(active)
    this.foreground = active
    if (!active) {
      clearTimeout(this.timer)
      if (this.scan && this.probing) {
        this.generation++
        this.probing.cancel()
        this.probing = undefined
        this.refreshPending = true
        this.scanning = false
      }
    } else if (this.phase === 'pendingConsent') {
      this.checkConsent()
    } else if (this.scan && this.refreshPending) {
      if (this.networkPending) {
        this.networkTick++
      }
      this.refresh(false, this.manualChannel)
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
    this.clearManagement()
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
    management.release()
    closeSshSession()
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
    this.networkPending = false
    const monitor = connection.createNetConnection()
    this.monitor = monitor
    monitor.on('netAvailable', () => this.networkChanged(monitor))
    monitor.on('netLost', () => this.networkChanged(monitor))
    monitor.on('netConnectionPropertiesChange', () => this.networkChanged(monitor))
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
    this.refreshPending = true
    this.manualChannel = undefined
    if (!this.foreground) {
      this.networkPending = true
      return
    }
    this.networkTick++
    const timer = setTimeout(() => {
      if (this.foreground && this.timer === timer && this.refreshPending && this.monitor === monitor) {
        this.refresh()
      }
    }, 100)
    this.timer = timer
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

  private clearManagement(): void {
    management.clear().catch(() => this.toast('未能清除本机管理会话，请解锁后清理浏览数据'))
  }

  private updateRoute(route: RouteState): void {
    if (this.route.activeChannel !== 'offline' && this.route.activeChannel !== route.activeChannel) {
      if (route.activeChannel === 'offline') {
        management.release()
      } else {
        this.clearManagement()
      }
    }
    this.route = route
  }

  private async refresh(reset: boolean = false, manual?: string): Promise<void> {
    const lifetime = this.scan
    if (!lifetime) {
      return
    }
    clearTimeout(this.timer)
    this.probing?.cancel()
    this.probing = undefined
    this.refreshPending = !this.foreground
    this.networkPending = false
    this.manualChannel = manual
    const token = ++this.generation
    const router = this.active()
    const settings = this.data.settings
    if (reset || !router.id) {
      this.cards = router.services.filter((s: ServiceEndpoint) => s.source !== 'core_luci')
      this.online = []
      this.secured = false
      this.updateRoute(offline())
    }
    this.scanning = !!router.id && this.foreground
    if (!this.scanning) {
      return
    }
    // Cancelling probes must not invalidate an in-flight configuration save.
    const scan = new ScanSession()
    const cancel = (): void => scan.cancel()
    lifetime.track(cancel)
    this.probing = scan
    this.checkCredential(this.core(), token)
    try {
      const route: RouteState = manual ? { networkType: this.route.networkType, activeChannel: manual,
        latencyMs: -1, lastCheckedAt: Date.now() } : await resolveRoute(router, settings, (direct: RouteState) => {
        if (token === this.generation) {
          this.updateRoute(direct)
        }
      }, scan)
      if (token !== this.generation) {
        return
      }
      this.updateRoute(route)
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
        this.updateRoute(offline())
        if (this.phase === 'web') {
          this.phase = 'home'
        }
        this.online = []
        this.toast('无法连接')
      }
    } finally {
      lifetime.untrack(cancel)
      if (this.probing === scan) {
        this.probing = undefined
      }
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
      if (activeId !== this.data.activeId) {
        this.clearManagement()
        closeSshSession()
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
    if (core && previous) {
      this.clearManagement()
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
    if (removeNode) {
      await setLoginBlocked(node.id, false).catch(() => this.toast('未能清理已删除节点的退出标记'))
      try {
        await removeSsh(node.id)
      } catch {
        this.toast('节点已删除，但 SSH 配置与信任清理失败')
      }
      try {
        await clearManagementTrust(node.id)
      } catch {
        this.toast('节点已删除，但证书信任记录清理失败')
      }
    }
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
    } else if (this.phase === 'web' || this.phase === 'workbench') {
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
            nodeName: this.active().name, bottomInset: this.bottomInset,
            fullscreen: this.data.settings.fullscreen, backTick: this.backTick,
            onHome: () => {
              this.phase = 'home'
              if (s.source === 'core_luci') {
                this.checkCredential(this.core(), this.generation)
              }
            },
            onSwitch: (id: string) => {
              const target = this.panelList().find((item: ServiceEndpoint) => item.id === id)
              if (target) {
                this.openPanel(target)
              }
            } })
        }, (s: ServiceEndpoint) => `${s.id}:${this.route.activeChannel}`)
      } else if (this.phase === 'workbench') {
        Workbench({ core: this.core(), nodeName: this.active().name, channel: this.route.activeChannel,
          destination: this.destination, foreground: this.foreground, bottomInset: this.bottomInset,
          networkTick: this.networkTick, backTick: this.backTick, onHome: () => {
            this.phase = 'home'
            this.checkCredential(this.core(), this.generation)
          } })
      } else if (this.phase === 'home') {
        Home({ router: this.active(), routers: this.data.routers, core: this.core(), route: this.route,
          cards: this.cards, online: this.online, scanning: this.scanning, secured: this.secured,
          foreground: this.foreground && !this.sheet, bottomInset: this.bottomInset,
          onChannel: (value: string) => { this.refresh(false, value) },
          onWorkbench: (dest: string) => { this.destination = dest; this.phase = 'workbench' },
          onCredential: () => { this.checkCredential(this.core(), this.generation) },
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
