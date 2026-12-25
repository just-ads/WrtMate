import { url } from '@kit.ArkTS'
import { AppIcon, Icon, serviceIcon } from '../components/AppIcon'
import { address, newRouter, newService, RouterProfile, ServiceEndpoint } from '../model/Types'
import { offline, RouteState } from '../network/Route'
import { ManagementPane } from './ManagementPane'

@Component
export struct Home {
  @Prop @Watch('nodeChanged') router: RouterProfile = newRouter()
  @Prop foreground: boolean = false
  @Prop bottomInset: number = 0
  @State private expanded: boolean = false
  @State private visible: boolean = false
  @State private samplingHint: string = '收起'
  @State private pinned: boolean = false
  private nodeId: string = ''
  private scroll: Scroller = new Scroller()
  private threshold: number = Infinity
  onChannel: (channel: string) => void = () => {}
  onWorkbench: (dest: string) => void = () => {}
  onCredential: () => void = () => {}
  @Prop routers: RouterProfile[] = []
  @Prop core: ServiceEndpoint = newService('', true)
  @Prop route: RouteState = offline()
  @Prop cards: ServiceEndpoint[] = []
  @Prop online: string[] = []
  @Prop scanning: boolean = false
  @Prop secured: boolean = false
  onScan: () => void = () => {}
  onSettings: () => void = () => {}
  onNode: (id: string) => void = () => {}
  onAdd: () => void = () => {}
  onEdit: (service: ServiceEndpoint) => void = () => {}
  onOpen: (service: ServiceEndpoint) => void = () => {}

  private status(): string {
    if (this.route.activeChannel === 'offline') {
      return this.scanning ? '正在检测网络连接…' : '无法连接'
    }
    const wan = this.route.activeChannel === 'wan'
    const host = url.URL.parseURL(wan ? this.router.wanHost : this.router.lanHost).host
    const ms = this.route.latencyMs
    return `${host}${ms < 0 ? '' : ` · ${ms} ms`}`
  }

  private counts(): string {
    const auto = this.cards.filter((s: ServiceEndpoint) => s.source === 'auto_discovered').length
    return `共 ${this.cards.length} 个 · 自动发现 ${auto}`
  }

  private detail(s: ServiceEndpoint): string {
    const value = address(s, this.route.activeChannel)
    if (!value) {
      return this.route.activeChannel === 'wan' ? '未配置公网地址' : '未配置内网地址'
    }
    const u = url.URL.parseURL(value)
    return u.host + (u.pathname === '/' ? '' : u.pathname)
  }

  aboutToAppear(): void {
    this.nodeId = this.router.id
  }

  private nodeChanged(): void {
    if (this.nodeId !== this.router.id) {
      this.nodeId = this.router.id
      this.expanded = false
      this.visible = false
      this.pinned = false
      this.scroll.scrollEdge(Edge.Top)
    }
  }

  @Builder
  channelMenu() {
    Menu() {
      MenuItem({ content: '切换至内网' }).enabled(!!this.core.lanUrl && this.route.activeChannel !== 'lan')
        .onClick(() => this.onChannel('lan'))
      MenuItem({ content: '切换至公网' }).enabled(!!this.core.wanUrl && this.route.activeChannel !== 'wan')
        .onClick(() => this.onChannel('wan'))
    }
  }

  @Builder
  nodeMenu() {
    Menu() {
      ForEach(this.routers, (node: RouterProfile) => {
        MenuItem({ content: node.name, labelInfo: node.id === this.router.id ? '当前' : '' })
          .onClick(() => this.onNode(node.id))
      }, (node: RouterProfile) => node.id)
      MenuItem({ content: '编辑当前节点' }).onClick(() => this.onEdit(this.core))
      MenuItem({ content: '添加路由器' }).onClick(() => this.onAdd())
    }
  }

  @Builder
  toolbarButton(icon: string, label: string, tap: () => void) {
    Button({ type: ButtonType.Circle }) {
      Row() {
        AppIcon(icon, 18, $r('app.color.wb_ink'))
      }.size({ width: 36, height: 36 }).borderRadius(18).justifyContent(FlexAlign.Center)
        .backgroundColor($r('app.color.surface'))
    }.size({ width: 44, height: 44 }).backgroundColor(Color.Transparent)
    .accessibilityText(label).onClick(tap)
  }

  @Builder
  bar() {
    Row({ space: 2 }) {
      if (this.router.id) {
        Column() {
          Row({ space: 4 }) {
            Text(this.router.name).fontSize(19).fontWeight(FontWeight.Bold).fontColor($r('app.color.wb_ink'))
              .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).flexShrink(1)
            AppIcon(Icon.ChevronDown, 16, $r('app.color.wb_ink'))
          }.width('100%').constraintSize({ minHeight: 31 }).bindMenu(this.nodeMenu)
            .accessibilityGroup(true).accessibilityText(`${this.router.name}，切换节点`)
          this.statusBar()
        }.layoutWeight(1)
        this.toolbarButton(Icon.Refresh, '重新探测网络和服务', this.onScan)
      } else {
        Text($r('app.string.app_name')).fontSize(22).fontWeight(FontWeight.Bold).fontColor($r('app.color.ink')).layoutWeight(1)
      }
      this.toolbarButton(Icon.Settings, '全局设置', this.onSettings)
    }.constraintSize({ minHeight: this.router.id ? 62 : 56 }).width('100%')
      .padding({ left: 2, right: 2 }).margin({ top: this.router.id ? 4 : 0, bottom: this.router.id ? 12 : 0 })
  }

  @Builder
  statusBar() {
    Stack({ alignContent: Alignment.BottomStart }) {
      Row({ space: 6 }) {
        Row({ space: 3 }) {
          Row().width(7).height(7).borderRadius(4).backgroundColor(this.route.activeChannel !== 'offline' ?
            '#00AE79' : this.scanning ? $r('app.color.wb_amber') : $r('app.color.wb_red'))
          if (this.route.activeChannel !== 'offline') {
            Text(this.route.activeChannel === 'wan' ? '公网' : '内网').fontSize(12)
              .fontWeight(FontWeight.Medium).fontColor($r('app.color.wb_green'))
          }
        }.padding({ left: 7, right: 7, top: 2, bottom: 2 }).borderRadius(12)
          .backgroundColor(this.route.activeChannel !== 'offline' ? $r('app.color.wb_mint') :
            this.scanning ? $r('app.color.wb_sand') : $r('app.color.wb_pink'))
        Text(this.status()).fontSize(12).fontWeight(FontWeight.Medium).fontColor($r('app.color.wb_sub'))
          .flexShrink(1).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        AppIcon(Icon.ChevronRight, 12, $r('app.color.wb_sub'))
      }.width('100%').constraintSize({ minHeight: 31 }).bindMenu(this.channelMenu)
        .accessibilityGroup(true).accessibilityDescription('切换 Web 通道')
      if (this.scanning) {
        Progress({ value: 35, total: 100, type: ProgressType.Linear }).width('100%')
          .style({ strokeWidth: 2, enableScanEffect: true }).color($r('app.color.brand'))
      }
    }.width('100%')
  }

  @Builder
  hero() {
    Stack({ alignContent: Alignment.TopEnd }) {
      Image($r('app.media.home_router')).width('43%').height(134).objectFit(ImageFit.Contain)
        .position({ right: 22, top: -13 }).accessibilityLevel('no').hitTestBehavior(HitTestMode.None)
      Column() {
        Text(this.core.name).fontSize(18).lineHeight(24).fontWeight(FontWeight.Bold).fontColor(Color.White)
          .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        if (this.secured) {
          Row({ space: 4 }) {
            AppIcon(Icon.Shield, 13, Color.White)
            Text('登录凭据已加密').fontSize(11).lineHeight(17).fontColor(Color.White)
          }
        }
        Row({ space: 6 }) {
          Text('进入管理后台').fontSize(12).fontWeight(FontWeight.Medium).fontColor('#094FD2')
          AppIcon(Icon.ArrowRight, 15, '#094FD2')
        }.padding({ left: 12, right: 12, top: 7, bottom: 7 }).borderRadius(24).backgroundColor(Color.White)
          .margin({ top: 10 })
      }.width('100%').padding({ top: 14, bottom: 14, left: 18, right: '43%' }).alignItems(HorizontalAlign.Start)
        .accessibilityGroup(true).onClick(() => this.onOpen(this.core))
      Button({ type: ButtonType.Circle }) {
        AppIcon(Icon.Edit, 17, Color.White)
      }.size({ width: 44, height: 44 }).backgroundColor(Color.Transparent).margin({ right: 4, top: 3 })
        .accessibilityText('编辑节点').onClick(() => this.onEdit(this.core))
    }.width('100%').borderRadius(20).clip(true)
      .linearGradient({ angle: 115, colors: [['#0649D4', 0], ['#0A61F9', 0.66], ['#388CFC', 1]] })
      .shadow({ radius: 14, color: '#240754E4', offsetY: 6 })
  }

  @Builder
  tile(glyph: string, tone: string, size: number) {
    Row() {
      AppIcon(glyph, 20, tone === 'green' ? $r('app.color.wb_green') : tone === 'orange' ? $r('app.color.wb_amber') :
        tone === 'purple' ? $r('app.color.wb_violet') : tone === 'red' ? $r('app.color.wb_red') : $r('app.color.wb_link'))
    }.width(size).height(size).borderRadius(size === 44 ? 15 : 10).justifyContent(FlexAlign.Center)
      .backgroundColor(tone === 'green' ? $r('app.color.wb_mint') : tone === 'orange' ? $r('app.color.wb_sand') :
        tone === 'purple' ? $r('app.color.wb_lilac') : tone === 'red' ? $r('app.color.wb_pink') : $r('app.color.wb_soft'))
  }

  @Builder
  shortcut(name: string, dest: string, glyph: string, tone: string) {
    Column({ space: 6 }) {
      this.tile(glyph, tone, 44)
      Text(name).fontSize(13).fontColor($r('app.color.wb_ink'))
    }.layoutWeight(1).padding({ top: 3, bottom: 3 }).justifyContent(FlexAlign.Center).accessibilityGroup(true)
      .onClick(() => this.onWorkbench(dest))
  }

  @Builder
  quick() {
    Column() {
      Row({ space: 4 }) {
        Text('OpenWrt').fontSize(16).fontWeight(FontWeight.Bold).fontColor($r('app.color.wb_ink')).layoutWeight(1)
        Text('工作台').fontSize(12).fontColor($r('app.color.wb_sub'))
        AppIcon(Icon.ChevronRight, 15, $r('app.color.wb_sub'))
      }.width('100%').constraintSize({ minHeight: 44 }).accessibilityGroup(true).onClick(() => this.onWorkbench('monitor'))
      Row({ space: 6 }) {
        this.shortcut('监控', 'monitor', Icon.Pulse, 'blue')
        this.shortcut('设备', 'devices', Icon.Devices, 'green')
        this.shortcut('日志', 'logs', Icon.Logs, 'orange')
        this.shortcut('SSH', 'ssh', Icon.Terminal, 'purple')
      }.width('100%').padding({ top: 2, bottom: 12 })
      Divider().color($r('app.color.wb_line'))
      Row({ space: 4 }) {
        AppIcon(Icon.Pulse, 17, $r('app.color.wb_link'))
        Text('实时状态').fontSize(13).fontWeight(600).fontColor($r('app.color.wb_ink')).layoutWeight(1).margin({ left: 3 })
        Text(this.expanded ? this.samplingHint : '展开查看').fontSize(12)
          .fontColor(this.expanded ? $r('app.color.wb_link') : $r('app.color.wb_sub'))
        Row() {
          AppIcon(Icon.ChevronDown, 15, this.expanded ? $r('app.color.wb_link') : $r('app.color.wb_sub'))
        }.rotate({ angle: this.expanded ? 180 : 0 })
      }.constraintSize({ minHeight: 44 }).width('100%').accessibilityGroup(true).onClick(() => {
        this.visible = false
        this.expanded = !this.expanded
      })
      if (this.expanded) {
        Column() {
          ForEach([`${this.core.id}:${this.route.activeChannel}`], (_key: string) => {
            ManagementPane({ core: this.core, channel: this.route.activeChannel, nodeName: this.router.name,
              summary: true, foreground: this.foreground && this.visible, bottomInset: this.bottomInset,
              onCredential: this.onCredential, onDevices: () => this.onWorkbench('devices'),
              onSampling: (hint: string) => { this.samplingHint = hint } })
          }, (key: string) => key)
        }.width('100%').constraintSize({ minHeight: 44 }).onVisibleAreaChange([0], (shown: boolean) => {
          this.visible = shown
        })
      }
    }.width('100%').padding({ top: 3, left: 14, right: 14, bottom: this.expanded ? 12 : 0 })
      .borderRadius(18).backgroundColor($r('app.color.surface')).margin({ top: 12, bottom: 6 })
  }

  @Builder
  card(s: ServiceEndpoint) {
    Column({ space: 8 }) {
      Row({ space: 7 }) {
        this.tile(serviceIcon(s), s.themeColor, 32)
        Text(s.name).fontSize(15).fontWeight(600).fontColor($r('app.color.wb_ink'))
          .layoutWeight(1).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
        Row().width(7).height(7).borderRadius(4).margin({ right: 3 })
          .backgroundColor(this.online.includes(s.id) ? '#00AE79' : $r('app.color.wb_sub'))
          .accessibilityText(this.online.includes(s.id) ? '在线' : '离线')
      }.width('100%')
      Row({ space: 4 }) {
        Text(this.detail(s)).fontSize(11).lineHeight(17).fontColor($r('app.color.wb_sub'))
          .layoutWeight(1).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
        Button({ type: ButtonType.Circle }) {
          AppIcon(Icon.Edit, 14, $r('app.color.wb_sub'))
        }.width(18).height(18).backgroundColor(Color.Transparent)
          .responseRegion({ x: -11, y: -11, width: 40, height: 40 })
          .accessibilityText(`编辑${s.name}`).onClick(() => this.onEdit(s))
      }.width('100%')
    }.padding(12).width('100%').borderRadius(18).backgroundColor($r('app.color.surface'))
      .accessibilityDescription(s.source === 'custom' ? '自定义' : s.pinned ? '已固定' : '自动发现')
      .onClick(() => this.onOpen(s))
  }

  @Builder
  gridHeader() {
    Row({ space: 4 }) {
      Text('Web 服务面板').fontSize(15).fontColor($r('app.color.wb_ink')).fontWeight(FontWeight.Bold)
      Text(this.counts()).fontSize(12).fontColor($r('app.color.wb_sub')).layoutWeight(1).textAlign(TextAlign.End)
        .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
      Button({ type: ButtonType.Circle }) {
        Row() {
          AppIcon(Icon.Plus, 18, $r('app.color.wb_link'))
        }.width(30).height(30).borderRadius(15).justifyContent(FlexAlign.Center).backgroundColor($r('app.color.wb_soft'))
      }.width(44).height(44).margin({ right: -6 }).backgroundColor(Color.Transparent)
        .accessibilityText('添加 Web 服务').onClick(() => this.onEdit(newService(this.router.id, false)))
    }.width('100%').constraintSize({ minHeight: 48 }).padding({ left: 2 }).backgroundColor($r('app.color.canvas'))
  }

  @Builder
  addService(floating: boolean) {
    Row({ space: 4 }) {
      AppIcon(Icon.Plus, 14, $r('app.color.wb_sub'))
      Text('添加 Web 服务').fontSize(13).fontColor($r('app.color.wb_sub'))
    }.width('100%').constraintSize({ minHeight: 44 }).justifyContent(FlexAlign.Center)
      .border({ width: 1, radius: 15, style: BorderStyle.Dashed, color: $r('app.color.wb_sub') })
      .backgroundColor(floating ? $r('app.color.surface') : Color.Transparent)
      .shadow({ radius: floating ? 18 : 0, color: floating ? '#300B1C42' : Color.Transparent, offsetY: 4 })
      .accessibilityGroup(true)
      .accessibilityText('添加 Web 服务').onClick(() => this.onEdit(newService(this.router.id, false)))
  }

  @Builder
  grid() {
    Row() { this.gridHeader() }.visibility(this.pinned ? Visibility.Hidden : Visibility.Visible)
    .onAreaChange((_old: Area, area: Area) => {
      this.threshold = Number(area.position.y)
      this.pinned = this.scroll.currentOffset().yOffset >= this.threshold
    })
    GridRow({ columns: 2, gutter: 12 }) {
      ForEach(this.cards, (s: ServiceEndpoint) => {
        GridCol() { this.card(s) }
      }, (s: ServiceEndpoint) => JSON.stringify(s))
    }.width('100%').margin({ top: 6 })
  }

  @Builder
  onboarding() {
    Column({ space: 14 }) {
      Image($r('app.media.app_icon')).width(76).height(76).borderRadius(23)
      Text('连接你的第一台路由器').fontSize(21).fontWeight(FontWeight.Bold).fontColor($r('app.color.ink'))
      Button('添加路由器').width('100%').height(46).margin({ top: 12 })
        .backgroundColor($r('app.color.action_fill')).fontColor(Color.White)
        .onClick(this.onAdd)
      Button('从设置导入节点').fontSize(14).fontColor($r('app.color.action_text')).backgroundColor(Color.Transparent)
        .onClick(this.onSettings)
    }.width('100%').padding({ top: 38, bottom: 20, left: 20, right: 20 }).borderRadius(22)
    .backgroundColor($r('app.color.surface')).margin({ top: 30 })
  }

  @Builder
  private scrollArea() {
    Stack({ alignContent: Alignment.Top }) {
      Scroll(this.scroll) {
        Column() {
          if (this.router.id) {
            this.hero()
            this.quick()
            this.grid()
            Row() { this.addService(false) }.width('100%').margin({ top: 20, bottom: 22 })
              .visibility(this.pinned ? Visibility.Hidden : Visibility.Visible)
          } else {
            this.onboarding()
          }
        }.width('100%').constraintSize({ maxWidth: 680 }).padding({ left: 16, right: 16, bottom: 24 + this.bottomInset })
      }.width('100%').height('100%').align(Alignment.Top).scrollBar(BarState.Off)
        .onDidScroll(() => { this.pinned = this.scroll.currentOffset().yOffset >= this.threshold })
      if (this.pinned && this.router.id) {
        Column() {
          Row() { this.gridHeader() }.width('100%').padding({ left: 16, right: 16 })
          Blank().hitTestBehavior(HitTestMode.None)
          Row() { this.addService(true) }.width('100%')
            .padding({ top: 18, left: 16, right: 16, bottom: 24 + this.bottomInset })
            .linearGradient({ angle: 180, colors: [[Color.Transparent, 0], [$r('app.color.canvas'), 0.38]] })
            .hitTestBehavior(HitTestMode.Transparent)
        }.width('100%').constraintSize({ maxWidth: 680 }).height('100%').hitTestBehavior(HitTestMode.Transparent)
      }
    }.width('100%').layoutWeight(1)
  }

  build() {
    Column() {
      Column() {
        this.bar()
      }.width('100%').constraintSize({ maxWidth: 680 }).padding({ left: 16, right: 16 })
      this.scrollArea()
    }.width('100%').height('100%')
  }
}
