import { bundleManager, common } from '@kit.AbilityKit'
import { webview } from '@kit.ArkWeb'
import { AppIcon, Icon } from '../components/AppIcon'
import { authenticate } from '../data/Store'
import { clearCredentials, countCredentials } from '../data/Vault'
import { management } from '../web/OpenWrtAuthManager'
import { closeSshSession } from '../ssh/Terminal'
import { AppState, RouterProfile, SettingsData } from '../model/Types'
import { pickJson, writeJson } from './JsonFile'
import { exportTopology, importTopology } from './Topology'

const DANGER = $r('app.color.danger_text')

@Component
export struct Settings {
  @Prop state: AppState
  @Prop bottomInset: number
  onClose: () => void = () => {}
  @Require onPolicy: () => void
  onSettings: (value: SettingsData) => void = () => {}
  onImport: (routers: RouterProfile[]) => void = () => {}
  onCleared: () => void = () => {}

  @State private countText: string = '正在读取凭据数量…'
  @State private busy: boolean = false
  @State private clearingWeb: boolean = false
  @State private choice: 'timeout' | 'theme' = 'timeout'
  @State private showChoices: boolean = false
  private controller: webview.WebviewController = new webview.WebviewController()
  private attachTimer: number = -1
  private version: string = bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT).versionName

  aboutToAppear(): void {
    this.refreshCount()
  }

  aboutToDisappear(): void {
    clearTimeout(this.attachTimer)
  }

  private async refreshCount(): Promise<void> {
    try {
      this.countText = `已加密存储 ${await countCredentials()} 组账号 / 密钥`
    } catch (error) {
      this.countText = '暂时无法读取凭据数量'
    }
  }

  private toast(message: string): void {
    this.getUIContext().getPromptAction().showToast({ message })
  }

  private change(edit: (next: SettingsData) => void): void {
    const current = this.state.settings
    const next: SettingsData = {
      biometric: current.biometric, discovery: current.discovery, mihomo: current.mihomo,
      lucky: current.lucky, timeout: current.timeout, preferLan: current.preferLan,
      theme: current.theme, fullscreen: current.fullscreen
    }
    edit(next)
    this.onSettings(next)
  }

  private async toggleLock(): Promise<void> {
    if (this.busy) {
      return
    }
    const enable = !this.state.settings.biometric
    this.busy = true
    try {
      if (enable && !await authenticate()) {
        this.toast('未通过验证，请确认已录入人脸或指纹后重试')
        return
      }
      this.change((next: SettingsData) => { next.biometric = enable })
    } finally {
      this.busy = false
    }
  }

  private openChoices(choice: 'timeout' | 'theme'): void {
    this.choice = choice
    this.showChoices = true
  }

  private themeName(theme: string): string {
    return theme === 'light' ? '浅色模式' : (theme === 'dark' ? '深色模式' : '跟随系统')
  }

  @Builder
  private choiceRow(label: string, selected: () => boolean, edit: (next: SettingsData) => void) {
    Button({ type: ButtonType.Normal }) {
      Row({ space: 12 }) {
        Text(label).fontSize(16).layoutWeight(1)
          .fontColor(selected() ? $r('app.color.action_text') : $r('app.color.ink'))
          .fontWeight(selected() ? FontWeight.Medium : FontWeight.Regular)
        if (selected()) {
          AppIcon(Icon.Check, 22, $r('app.color.brand'))
        }
      }.width('100%').constraintSize({ minHeight: 54 }).padding({ top: 10, bottom: 10 })
    }.width('100%').padding(0).backgroundColor(Color.Transparent)
      .accessibilityText(selected() ? `${label}，已选中` : label)
      .onClick(() => {
        this.showChoices = false
        if (!selected()) {
          this.change(edit)
        }
      })
  }

  @Builder
  private choiceSheet() {
    Column({ space: 16 }) {
      Row({ space: 12 }) {
        Column({ space: 4 }) {
          Text(this.choice === 'timeout' ? '内网探测超时阈值' : '主题外观')
            .fontSize(19).fontWeight(FontWeight.Bold).fontColor($r('app.color.ink'))
          if (this.choice === 'timeout') {
            Text('超时后尝试公网地址')
              .fontSize(13).fontColor($r('app.color.muted'))
          }
        }.alignItems(HorizontalAlign.Start).layoutWeight(1)
        Button({ type: ButtonType.Circle }) {
          AppIcon(Icon.Close, 22, $r('app.color.muted'))
        }.width(44).height(44).backgroundColor($r('app.color.control'))
          .accessibilityText('关闭').onClick(() => { this.showChoices = false })
      }.width('100%')
      Column() {
        if (this.choice === 'timeout') {
          ForEach([300, 500, 1000], (ms: number, index: number) => {
            if (index > 0) {
              this.rule()
            }
            this.choiceRow(ms === 500 ? '500 ms（默认）' : `${ms} ms`, () => this.state.settings.timeout === ms,
              (next: SettingsData) => { next.timeout = ms })
          })
        } else {
          ForEach(['system', 'light', 'dark'], (theme: string, index: number) => {
            if (index > 0) {
              this.rule()
            }
            this.choiceRow(this.themeName(theme), () => this.state.settings.theme === theme,
              (next: SettingsData) => { next.theme = theme })
          })
        }
      }.card()
    }.width('100%').padding({ left: 16, right: 16, top: 10, bottom: 10 + this.bottomInset })
  }

  private confirmClear(credentials: boolean): void {
    this.getUIContext().showAlertDialog({
      title: credentials ? '清除全部凭据？' : '清理浏览数据？',
      message: credentials ? '所有节点的账号、密码、密钥和登录脚本将永久删除，同时清理浏览数据。节点配置保留。' :
        '清理所有服务的缓存、Cookie 和网页存储，可能需要重新登录。加密凭据保留。',
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: { value: '清除', fontColor: DANGER, action: () => this.beginClear(credentials) }
    })
  }

  private async beginClear(credentials: boolean): Promise<void> {
    this.busy = true
    try {
      await management.clear()
    } catch {
      this.busy = false
      this.toast('清理管理会话失败，请解锁设备后重试')
      return
    }
    if (credentials) {
      closeSshSession()
      try {
        await clearCredentials()
      } catch (error) {
        this.busy = false
        this.toast('清除凭据失败，请解锁设备后重试')
        return
      }
      this.onCleared()
      await this.refreshCount()
    }
    this.attachTimer = setTimeout(() => {
      this.clearingWeb = false
      this.busy = false
      this.toast('浏览器初始化超时，未清理浏览数据')
    }, 8000)
    this.clearingWeb = true
  }

  private async clearWebData(): Promise<void> {
    clearTimeout(this.attachTimer)
    try {
      await webview.WebCookieManager.clearAllCookies()
      await webview.WebCookieManager.saveCookieAsync()
      webview.WebStorage.deleteAllData()
      webview.WebDataBase.deleteHttpAuthCredentials()
      this.controller.removeCache(true)
      this.toast('清理完成')
    } catch (error) {
      this.toast('浏览数据未完全清理，请重试')
    } finally {
      this.clearingWeb = false
      this.busy = false
    }
  }

  private async transfer(exporting: boolean): Promise<void> {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext
    this.busy = true
    try {
      if (exporting) {
        if (!this.state.routers.length) {
          this.toast('暂无可导出的节点')
        } else if (await writeJson(ctx, exportTopology(this.state.routers))) {
          this.toast('节点拓扑已导出，不含凭据')
        }
        return
      }
      const text = await pickJson(ctx)
      if (text === undefined) {
        return
      }
      const routers = importTopology(text)
      this.getUIContext().showAlertDialog({
        title: `追加 ${routers.length} 个节点？`,
        message: '只导入可信来源的配置。不会覆盖现有节点，也不会导入凭据、脚本或证书信任。',
        primaryButton: { value: '取消', action: () => {} },
        secondaryButton: { value: '导入', action: () => this.onImport(routers) }
      })
    } catch (error) {
      this.toast(exporting ? '导出失败，请检查文件位置与大小（最大 1 MiB）' :
        '导入失败，请检查 JSON 格式、节点地址和 LuCI 配置（最大 1 MiB）')
    } finally {
      this.busy = false
    }
  }

  private about(): void {
    this.getUIContext().showAlertDialog({
      title: `WrtMate ${this.version}`,
      message: '应用通过系统 ArkWeb 访问设备上的管理页面，不分发路由器固件。\n\nOpenWrt 构建系统：GNU GPL v2\nhttps://openwrt.org/license\n\nLuCI：Apache License 2.0\nhttps://github.com/openwrt/luci\n\n各服务及组件的许可以相应项目声明为准。',
      confirm: { value: '知道了', action: () => {} }
    })
  }

  @Styles
  private card() {
    .width('100%').padding({ left: 14, right: 14, top: 4, bottom: 4 })
    .borderRadius(18).backgroundColor($r('app.color.surface'))
  }

  @Builder
  private heading(title: string) {
    Text(title).width('100%').fontSize(13).fontWeight(FontWeight.Medium)
      .fontColor($r('app.color.muted')).margin({ left: 10, bottom: 7 })
  }

  @Builder
  private rule() {
    Divider().color($r('app.color.control')).strokeWidth(1)
  }

  @Builder
  private toggle(title: string, checked: boolean, change: (value: boolean) => void, active: boolean = true) {
    Row({ space: 10 }) {
      Text(title).fontSize(15).fontColor(active ? $r('app.color.ink') : $r('app.color.muted')).layoutWeight(1)
      Toggle({ type: ToggleType.Switch, isOn: checked }).selectedColor($r('app.color.brand'))
        .opacity(active ? 1 : 0.5).accessibilityText(title).onChange(change)
    }.width('100%').constraintSize({ minHeight: 52 }).enabled(active)
  }

  @Builder
  private action(title: string, detail: string | (() => string), run: () => void, destructive: boolean = false) {
    Row({ space: 8 }) {
      Text(title).fontSize(15).fontColor(destructive ? DANGER : $r('app.color.ink')).layoutWeight(1)
      Text(typeof detail === 'string' ? detail : detail())
        .fontSize(14).fontColor($r('app.color.action_text')).fontWeight(FontWeight.Medium)
      AppIcon(Icon.ChevronRight, 22, $r('app.color.muted'))
    }.width('100%').constraintSize({ minHeight: 50 }).onClick(run)
  }

  @Builder
  private security() {
    Column() {
      this.heading('安全与凭据')
      Column() {
        Row({ space: 10 }) {
          Column({ space: 3 }) {
            Text('生物识别启动锁').fontSize(15).fontWeight(FontWeight.Medium).fontColor($r('app.color.ink'))
          }.layoutWeight(1).alignItems(HorizontalAlign.Start)
          Toggle({ type: ToggleType.Switch, isOn: this.state.settings.biometric })
            .selectedColor($r('app.color.brand')).hitTestBehavior(HitTestMode.None).focusable(false)
        }.width('100%').constraintSize({ minHeight: 64 }).onClick(() => this.toggleLock())
        .accessibilityGroup(true).accessibilityText(this.state.settings.biometric ? '生物识别启动锁，已开启' : '生物识别启动锁，已关闭')
        this.rule()
        Row({ space: 10 }) {
          Column({ space: 3 }) {
            Text('AssetStore 硬件凭据').fontSize(15).fontWeight(FontWeight.Medium).fontColor($r('app.color.ink'))
            Text(this.countText).fontSize(12).fontColor($r('app.color.muted'))
          }.layoutWeight(1).alignItems(HorizontalAlign.Start)
          Text('清除全部').fontColor(DANGER).fontSize(14)
        }.width('100%').constraintSize({ minHeight: 64 }).onClick(() => this.confirmClear(true))
      }.card()
    }
  }

  @Builder
  private network() {
    Column() {
      this.heading('网络与自动发现')
      Column() {
        this.toggle('自动发现内置服务', this.state.settings.discovery, (value: boolean) => {
          this.change((next: SettingsData) => { next.discovery = value })
        })
        this.rule()
        this.toggle('自动探测 Mihomo (:9090)', this.state.settings.mihomo, (value: boolean) => {
          this.change((next: SettingsData) => { next.mihomo = value })
        }, this.state.settings.discovery)
        this.rule()
        this.toggle('自动探测 Lucky (:16601)', this.state.settings.lucky, (value: boolean) => {
          this.change((next: SettingsData) => { next.lucky = value })
        }, this.state.settings.discovery)
        this.rule()
        this.action('内网探测超时阈值', () => `${this.state.settings.timeout} ms`, () => this.openChoices('timeout'))
        this.rule()
        this.toggle('Wi-Fi 下优先使用内网', this.state.settings.preferLan, (value: boolean) => {
          this.change((next: SettingsData) => { next.preferLan = value })
        })
      }.card()
    }
  }

  @Builder
  private appearance() {
    Column() {
      this.heading('外观与容器')
      Column() {
        this.action('主题外观', () => this.themeName(this.state.settings.theme), () => this.openChoices('theme'))
        this.rule()
        this.toggle('默认进入纯净全屏', this.state.settings.fullscreen, (value: boolean) => {
          this.change((next: SettingsData) => { next.fullscreen = value })
        })
        this.rule()
        this.action('清理 WebView 缓存与 Cookie', '', () => this.confirmClear(false), true)
      }.card()
    }
  }

  @Builder
  private dataGroup() {
    Column() {
      this.heading('数据与关于')
      Column() {
        this.action('导出节点拓扑（不含密码）', 'JSON', () => this.transfer(true))
        this.rule()
        this.action('导入节点拓扑', 'JSON', () => this.transfer(false))
        this.rule()
        this.action('隐私政策', '查看与撤回', this.onPolicy)
        this.rule()
        this.action('版本与开源许可', this.version, () => this.about())
      }.card()
    }
  }

  build() {
    Column() {
      Row({ space: 10 }) {
        Button({ type: ButtonType.Circle }) {
          AppIcon(Icon.Back, 21, $r('app.color.ink'))
        }.width(44).height(44).backgroundColor($r('app.color.control'))
          .accessibilityText('返回').enabled(!this.busy).onClick(() => this.onClose())
        Text('设置').fontSize(19).fontWeight(FontWeight.Bold).fontColor($r('app.color.ink')).layoutWeight(1)
        if (this.busy) {
          LoadingProgress().width(24).height(24).color($r('app.color.brand'))
        }
      }.width('100%').padding({ top: 6, bottom: 12, left: 16, right: 16 })
      List({ space: 16 }) {
        ListItem() { this.security() }
        ListItem() { this.network() }
        ListItem() { this.appearance() }
        ListItem() { this.dataGroup() }
      }.layoutWeight(1).width('100%').padding({ left: 16, right: 16, bottom: 16 })
      .scrollBar(BarState.Auto).enabled(!this.busy)
      if (this.clearingWeb) {
        // API 12 requires an attached controller to clear the shared ArkWeb cache.
        Web({ src: 'about:blank', controller: this.controller }).width(1).height(1).opacity(0)
          .onControllerAttached(() => this.clearWebData())
      }
    }.width('100%').height('100%').backgroundColor($r('app.color.canvas'))
    .bindSheet($$this.showChoices, this.choiceSheet, {
      height: SheetSize.FIT_CONTENT, preferType: SheetType.BOTTOM, dragBar: true, showClose: false,
      backgroundColor: $r('app.color.canvas')
    })
  }
}
