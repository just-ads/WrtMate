import { AppIcon, Icon } from '../components/AppIcon'
import { newService, ServiceEndpoint } from '../model/Types'
import { Terminal } from '../ssh/Terminal'
import { ManagementPane } from './ManagementPane'

@Component
export struct Workbench {
  @Prop core: ServiceEndpoint = newService('', true)
  @Prop nodeName: string = ''
  @Prop channel: string = 'offline'
  @Prop destination: string = 'monitor'
  @Prop foreground: boolean = false
  @Prop bottomInset: number = 0
  @Prop networkTick: number = 0
  @Prop @Watch('back') backTick: number = 0
  onHome: () => void = () => {}
  @State private tab: string = 'monitor'
  @State private accountTick: number = 0
  @State private configTick: number = 0
  @State private status: string = '未登录'
  @State private ssh: string = '未连接'
  private readonly tabs: string[] = ['monitor', 'devices', 'logs', 'ssh']
  private swipeStart?: TouchObject
  @State private preview: string = ''
  @State private previewX: number = 0
  @State private trackX: number = 0
  @State private settling: boolean = false
  private animationId: number = 0

  aboutToAppear(): void {
    this.tab = this.destination
  }

  aboutToDisappear(): void {
    this.animationId++
  }

  private back(): void {
    this.onHome()
  }

  private selectTab(id: string): void {
    this.animationId++
    this.swipeStart = undefined
    this.settling = false
    this.trackX = 0
    this.preview = ''
    this.tab = id
  }

  // Animate only the shared track. A preview never owns the active session.
  private settle(id: string): void {
    this.swipeStart = undefined
    const end = id === this.tab ? 0 : -this.previewX
    if (this.trackX === end) {
      if (id !== this.tab || this.preview !== '') {
        this.selectTab(id)
      }
      return
    }
    this.settling = true
    const token = ++this.animationId
    this.getUIContext().animateTo({ duration: 200, curve: Curve.EaseOut, onFinish: () => {
      if (token === this.animationId) {
        this.selectTab(id)
      }
    } }, () => { this.trackX = end })
  }

  // Observe unconsumed touches without competing with the panel's scroll gestures.
  private swipe(event: TouchEvent): void {
    if (this.settling) {
      return
    }
    if (event.type === TouchType.Cancel || event.source !== SourceType.TouchScreen ||
      event.touches.length > 1 || event.changedTouches.length !== 1) {
      this.settle(this.tab)
      return
    }
    const point = event.changedTouches[0]
    const width = Number(event.target.area.width)
    if (event.type === TouchType.Down) {
      const edge = 24 // Reserve both edges for system back.
      this.swipeStart = point.x >= edge && point.x <= width - edge ? point : undefined
      return
    }
    const start = this.swipeStart
    if (!start) {
      return
    }
    if (start.id !== point.id) {
      this.settle(this.tab)
      return
    }
    const dx = point.windowX - start.windowX
    const dy = Math.abs(point.windowY - start.windowY)
    const distance = Math.abs(dx)
    if (dy >= 12 && dy > distance) {
      this.settle(this.tab)
      return
    }
    if (event.type === TouchType.Move && this.trackX === 0 && (distance < 4 || distance < dy * 1.5)) {
      return
    }
    const index = this.tabs.indexOf(this.tab)
    const next = index + (dx < 0 ? 1 : -1)
    const adjacent = index >= 0 && next >= 0 && next < this.tabs.length
    if (event.type === TouchType.Up && (!adjacent || distance < 64 || distance < dy * 1.5)) {
      this.settle(this.tab)
      return
    }
    this.previewX = dx < 0 ? width : -width
    this.preview = adjacent ? this.tabs[next] : ''
    if (event.type === TouchType.Up) {
      this.settle(this.preview)
    } else {
      this.trackX = adjacent ? Math.max(-width, Math.min(width, dx)) : dx * 32 / (distance + 128)
    }
  }

  // Share the panel's animated displacement, excluding overscroll at either end.
  private tabPosition(): number {
    const current = this.tabs.indexOf(this.tab)
    return this.preview === '' ? current : current - this.trackX / Math.abs(this.previewX)
  }

  private emphasis(id: string): number {
    return Math.max(0, 1 - Math.abs(this.tabPosition() - this.tabs.indexOf(id)))
  }

  @Builder
  segment(id: string, name: string, icon: Icon) {
    Button({ type: ButtonType.Normal }) {
      Stack() {
        Row({ space: 5 }) {
          AppIcon(icon, 16, $r('app.color.wb_sub'))
          Text(name).fontSize(14).maxLines(1).fontWeight(FontWeight.Medium).fontColor($r('app.color.wb_sub'))
        }.opacity(1 - this.emphasis(id))
        Row({ space: 5 }) {
          AppIcon(icon, 16, $r('app.color.wb_link'))
          Text(name).fontSize(14).maxLines(1).fontWeight(FontWeight.Bold).fontColor($r('app.color.wb_link'))
        }.opacity(this.emphasis(id))
      }.accessibilityLevel('no-hide-descendants')
    }.height(36).layoutWeight(1).padding(0).borderRadius(20)
      .backgroundColor(Color.Transparent)
      .accessibilityText(this.tab === id ? `${name}，已选中` : name)
      .onClick(() => this.selectTab(id))
  }

  build() {
    Column() {
      Row({ space: 6 }) {
        Button({ type: ButtonType.Circle }) {
          AppIcon(Icon.ChevronLeft, 24, $r('app.color.wb_ink'))
        }.size({ width: 44, height: 44 }).backgroundColor(Color.Transparent)
          .accessibilityText('返回首页').onClick(this.onHome)
        Column({ space: 2 }) {
          Text('OpenWrt').fontSize(20).lineHeight(26).fontWeight(FontWeight.Bold).fontColor($r('app.color.wb_ink'))
          Row({ space: 5 }) {
            Circle().width(7).height(7).fill((this.tab === 'ssh' ? this.ssh === '已连接' : this.status === '已登录') ?
              $r('app.color.wb_green') : $r('app.color.wb_sub'))
            Text(this.nodeName).fontSize(12).fontColor($r('app.color.wb_sub')).flexShrink(1)
              .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
            Text(`· ${this.tab === 'ssh' ? this.ssh : this.status}`).fontSize(12).fontColor($r('app.color.wb_sub'))
              .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
          }.justifyContent(FlexAlign.Center).width('100%')
        }.layoutWeight(1)
        Button({ type: ButtonType.Circle }) {
          if (this.tab === 'ssh') {
            AppIcon(Icon.Settings, 22, $r('app.color.wb_ink'))
          } else {
            AppIcon(Icon.Shield, 22, $r('app.color.wb_ink'))
          }
        }.size({ width: 44, height: 44 }).backgroundColor(Color.Transparent)
          .accessibilityText(this.tab === 'ssh' ? 'SSH 连接配置' : '管理会话').onClick(() => {
            this.selectTab(this.tab)
            if (this.tab === 'ssh') {
              this.configTick++
            } else {
              this.accountTick++
            }
          })
      }.width('100%').constraintSize({ minHeight: 60 }).padding({ top: 2, left: 10, right: 10, bottom: 8 })
      Stack({ alignContent: Alignment.Start }) {
        Row() {}.width('25%').height(36).borderRadius(20).backgroundColor($r('app.color.surface'))
          .shadow({ radius: 5, offsetY: 1, color: '#14182135' })
          .translate({ x: `${this.tabPosition() * 100}%` }).hitTestBehavior(HitTestMode.None)
        Row() {
          this.segment(this.tabs[0], '监控', Icon.Pulse)
          this.segment(this.tabs[1], '设备', Icon.Devices)
          this.segment(this.tabs[2], '日志', Icon.Logs)
          this.segment(this.tabs[3], 'SSH', Icon.Terminal)
        }.width('100%')
      }.backgroundColor($r('app.color.wb_chip')).padding(4).borderRadius(24)
        .margin({ top: 4, left: 16, right: 16, bottom: 14 })
      Stack() {
        Stack() {
          ForEach([`${this.core.id}:${this.channel}`], (_key: string) => {
            ManagementPane({ core: this.core, channel: this.channel, nodeName: this.nodeName,
              foreground: this.foreground, tab: this.tab, preview: this.preview, previewX: this.previewX,
              sshStatus: this.ssh, onDevices: () => this.selectTab('devices'),
              accountTick: this.accountTick, networkTick: this.networkTick, bottomInset: this.bottomInset,
              onStatus: (status: string) => { this.status = status } })
          }, (key: string) => key)
          Column() {
            Terminal({ nodeId: this.core.routerId, nodeName: this.nodeName, core: this.core, channel: this.channel,
              active: this.tab === 'ssh', foreground: this.foreground,
              bottomInset: this.bottomInset, configTick: this.configTick, onStatus: (text: string) => { this.ssh = text } })
          }.width('100%').height('100%').visibility(this.tab === 'ssh' || this.preview === 'ssh' ? Visibility.Visible : Visibility.None)
            .translate({ x: this.preview === 'ssh' ? this.previewX : 0 })
        }.width('100%').height('100%').translate({ x: this.trackX })
          .hitTestBehavior(this.settling ? HitTestMode.None : HitTestMode.Default)
      }.layoutWeight(1).width('100%').clip(true)
        .onTouch((event: TouchEvent) => this.swipe(event))
    }.width('100%').height('100%')
  }
}
