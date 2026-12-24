import { url } from '@kit.ArkTS'
import { AppIcon, Icon, serviceIcon } from '../components/AppIcon'
import { address, newRouter, newService, RouterProfile, ServiceEndpoint, themeColor } from '../model/Types'
import { offline, RouteState } from '../network/Route'

@Component
export struct Home {
  @Prop router: RouterProfile = newRouter()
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
    return `${wan ? '公网' : '内网'} · ${host}${ms < 0 ? '' : ` · ${ms}ms`}`
  }

  private counts(): string {
    const auto = this.cards.filter((s: ServiceEndpoint) => s.source === 'auto_discovered').length
    return `自动发现 ${auto} · 自定义 ${this.cards.length - auto}`
  }

  private detail(s: ServiceEndpoint): string {
    const value = address(s, this.route.activeChannel)
    if (!value) {
      return this.route.activeChannel === 'wan' ? '未配置公网地址' : '未配置内网地址'
    }
    const u = url.URL.parseURL(value)
    return u.host + (u.pathname === '/' ? '' : u.pathname)
  }

  private authLabel(): string {
    if (!this.secured) {
      return '手动登录'
    }
    switch (this.core.authType) {
      case 'luci_form': return 'Cookie + JS 双保险'
      case 'basic_auth': return 'Basic Auth'
      case 'token_secret': return 'Token Secret'
      case 'custom_js': return '自定义 JS'
      case 'none': return '无密码'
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
      AppIcon(icon, 21, $r('app.color.ink'))
    }.size({ width: 36, height: 36 }).backgroundColor($r('app.color.surface'))
    .accessibilityText(label).onClick(tap)
  }

  @Builder
  bar() {
    Row({ space: 10 }) {
      if (this.router.id) {
        Row({ space: 6 }) {
          Text(this.router.name).fontSize(22).fontWeight(FontWeight.Bold).fontColor($r('app.color.ink'))
            .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).flexShrink(1)
          AppIcon(Icon.ChevronDown, 14, $r('app.color.ink'))
        }.height(48).layoutWeight(1).bindMenu(this.nodeMenu)
        this.toolbarButton(Icon.Refresh, '重新探测网络和服务', this.onScan)
      } else {
        Text($r('app.string.app_name')).fontSize(22).fontWeight(FontWeight.Bold).fontColor($r('app.color.ink')).layoutWeight(1)
      }
      this.toolbarButton(Icon.Settings, '全局设置', this.onSettings)
    }.height(56).width('100%')
  }

  @Builder
  statusBar() {
    Stack({ alignContent: Alignment.BottomStart }) {
      Row({ space: 7 }) {
        Row().width(12).height(12).borderRadius(6).backgroundColor(this.route.activeChannel === 'wan' ? '#317AF7' :
          this.route.activeChannel === 'lan' ? themeColor('green') : this.scanning ? themeColor('orange') : themeColor('red'))
        Text(this.status()).fontSize(12).fontWeight(FontWeight.Medium).fontColor($r('app.color.ink'))
          .layoutWeight(1).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        if (this.secured) {
          Text('已加密').fontSize(12).fontColor($r('app.color.positive'))
        }
        Text('重测').fontSize(12).fontColor($r('app.color.action_text')).fontWeight(FontWeight.Bold)
          .height(40).padding({ left: 4 }).onClick(this.onScan)
      }.padding({ left: 13, right: 13 }).width('100%').height(40)
      if (this.scanning) {
        Progress({ value: 35, total: 100, type: ProgressType.Linear }).width('100%')
          .style({ strokeWidth: 2, enableScanEffect: true }).color($r('app.color.brand'))
      }
    }.backgroundColor($r('app.color.surface')).borderRadius(14).clip(true).margin({ top: 4, bottom: 12 })
  }

  @Builder
  editButton(s: ServiceEndpoint, main: boolean) {
    Button({ type: ButtonType.Circle }) {
      AppIcon(Icon.Edit, 20, main ? Color.White : $r('app.color.muted'))
    }.size({ width: 40, height: 40 }).backgroundColor(Color.Transparent).margin({ right: -7 })
    .accessibilityText(`编辑${s.name}`).onClick(() => this.onEdit(s))
  }

  @Builder
  hero() {
    Column() {
      Row() {
        Row() {
          AppIcon(Icon.Router, 26, Color.White)
        }.justifyContent(FlexAlign.Center).width(44).height(42).borderRadius(13).backgroundColor('#24FFFFFF')
        .accessibilityText('LuCI')
        Blank()
        this.editButton(this.core, true)
      }.width('100%')
      Text(this.core.name).fontSize(18).fontWeight(FontWeight.Bold).fontColor(Color.White).margin({ top: 10 })
      Text(this.secured ? 'AssetStore 已加密 · 自动免登就绪' : '点击右上角配置管理地址与免登凭据')
        .fontSize(12).fontColor(Color.White).margin({ top: 4 })
      Row({ space: 6 }) {
        Row({ space: 4 }) {
          Text('进入管理后台').fontSize(13).fontWeight(FontWeight.Bold).fontColor('#0A59F7')
          AppIcon(Icon.ArrowRight, 14, '#0A59F7')
        }.padding({ left: 14, right: 14, top: 8, bottom: 8 }).borderRadius(22).backgroundColor(Color.White)
        Blank()
        Text(this.authLabel()).fontColor(Color.White).fontSize(12).backgroundColor('#26000000')
          .padding({ left: 9, right: 9, top: 5, bottom: 5 }).borderRadius(18).flexShrink(1)
      }.width('100%').margin({ top: 16 })
    }.alignItems(HorizontalAlign.Start).width('100%').padding(18).borderRadius(22)
    .linearGradient({ angle: 135, colors: [[$r('app.color.hero_start'), 0], [$r('app.color.hero_end'), 1]] })
    .shadow({ radius: 17, color: '#260A59F7', offsetY: 7 }).onClick(() => this.onOpen(this.core))
  }

  @Builder
  card(s: ServiceEndpoint) {
    Column() {
      Row() {
        Row() {
          AppIcon(serviceIcon(s), 22, Color.White)
        }.width(38).height(38).justifyContent(FlexAlign.Center).borderRadius(12).backgroundColor(themeColor(s.themeColor))
        Blank()
        this.editButton(s, false)
      }.width('100%')
      Text(s.name).fontSize(15).fontWeight(600).fontColor($r('app.color.ink'))
        .margin({ top: 6 }).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
      Text(this.detail(s)).fontSize(12).fontColor($r('app.color.muted')).margin({ top: 2 })
        .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
      Blank()
      Row() {
        Text(s.source === 'custom' ? '自定义' : s.pinned ? '已固定' : '自动发现').fontSize(12)
          .fontColor(s.source === 'custom' ? $r('app.color.muted') : $r('app.color.positive'))
          .backgroundColor(s.source === 'custom' ? $r('app.color.control') : $r('app.color.pale'))
          .borderRadius(10).padding({ left: 7, right: 7, top: 2, bottom: 2 })
        Blank()
        Row().width(12).height(12).borderRadius(6).backgroundColor(this.online.includes(s.id) ? themeColor('green') : '#81858D')
          .accessibilityText(this.online.includes(s.id) ? '在线' : '离线')
      }.width('100%')
    }.alignItems(HorizontalAlign.Start).padding(14).width('100%').height(142).borderRadius(20)
    .backgroundColor($r('app.color.surface')).onClick(() => this.onOpen(s))
  }

  @Builder
  grid() {
    Row() {
      Text('Web 服务面板').fontSize(13).fontColor($r('app.color.muted')).fontWeight(FontWeight.Bold)
      Blank()
      Text(this.counts()).fontSize(12).fontColor($r('app.color.muted'))
    }.width('100%').padding({ left: 2, right: 2, top: 21, bottom: 10 })
    GridRow({ columns: 2, gutter: 12 }) {
      ForEach(this.cards, (s: ServiceEndpoint) => {
        GridCol() { this.card(s) }
      }, (s: ServiceEndpoint) => JSON.stringify(s))
      GridCol() {
        Column({ space: 5 }) {
          AppIcon(Icon.Plus, 28, $r('app.color.brand'))
          Text('添加自定义\nWeb 服务').fontSize(12).fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.action_text')).textAlign(TextAlign.Center)
        }.width('100%').height(142).justifyContent(FlexAlign.Center)
        .border({ width: 1.5, color: '#66317AF7', radius: 20, style: BorderStyle.Dashed })
        .onClick(() => this.onEdit(newService(this.router.id, false)))
      }
    }.width('100%')
  }

  @Builder
  onboarding() {
    Column({ space: 14 }) {
      Image($r('app.media.app_icon')).width(76).height(76).borderRadius(23)
      Text('连接你的第一台路由器').fontSize(21).fontWeight(FontWeight.Bold).fontColor($r('app.color.ink'))
      Text('填写 OpenWrt 管理地址，即可打开 LuCI，\n并自动发现 Mihomo 和 Lucky 面板。')
        .fontSize(14).lineHeight(22).textAlign(TextAlign.Center).fontColor($r('app.color.muted'))
      Button('添加路由器').width('100%').height(46).margin({ top: 12 })
        .backgroundColor($r('app.color.action_fill')).fontColor(Color.White)
        .onClick(this.onAdd)
      Button('从设置导入节点').fontSize(14).fontColor($r('app.color.action_text')).backgroundColor(Color.Transparent)
        .onClick(this.onSettings)
    }.width('100%').padding({ top: 38, bottom: 20, left: 20, right: 20 }).borderRadius(22)
    .backgroundColor($r('app.color.surface')).margin({ top: 30 })
  }

  build() {
    Scroll() {
      Column() {
        this.bar()
        if (this.router.id) {
          this.statusBar()
          this.hero()
          this.grid()
        } else {
          this.onboarding()
        }
      }.width('100%').constraintSize({ maxWidth: 680 }).padding({ left: 16, right: 16, bottom: 32 })
    }.width('100%').height('100%').align(Alignment.Top).scrollBar(BarState.Off)
  }
}
