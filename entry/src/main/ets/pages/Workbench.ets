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

  aboutToAppear(): void {
    this.tab = this.destination
  }

  private back(): void {
    this.onHome()
  }

  @Builder
  segment(id: string, name: string, icon: Icon) {
    Button({ type: ButtonType.Normal }) {
      Row({ space: 5 }) {
        AppIcon(icon, 16, this.tab === id ? $r('app.color.wb_link') : $r('app.color.wb_sub'))
        Text(name).fontSize(14).maxLines(1).fontWeight(this.tab === id ? FontWeight.Bold : FontWeight.Medium)
          .fontColor(this.tab === id ? $r('app.color.wb_link') : $r('app.color.wb_sub'))
      }
    }.height(36).layoutWeight(1).padding(0).borderRadius(20)
      .backgroundColor(this.tab === id ? $r('app.color.surface') : Color.Transparent)
      .shadow({ radius: 5, offsetY: 1, color: this.tab === id ? '#14182135' : Color.Transparent })
      .accessibilityText(this.tab === id ? `${name}，已选中` : name)
      .onClick(() => { this.tab = id })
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
            if (this.tab === 'ssh') {
              this.configTick++
            } else {
              this.accountTick++
            }
          })
      }.width('100%').constraintSize({ minHeight: 60 }).padding({ top: 2, left: 10, right: 10, bottom: 8 })
      Row() {
        this.segment('monitor', '监控', Icon.Pulse)
        this.segment('devices', '设备', Icon.Devices)
        this.segment('logs', '日志', Icon.Logs)
        this.segment('ssh', 'SSH', Icon.Terminal)
      }.backgroundColor($r('app.color.wb_chip')).padding(4).borderRadius(24)
        .margin({ top: 4, left: 16, right: 16, bottom: 14 })
      Stack() {
        ForEach([`${this.core.id}:${this.channel}`], (_key: string) => {
          ManagementPane({ core: this.core, channel: this.channel, nodeName: this.nodeName,
            foreground: this.foreground, tab: this.tab, sshStatus: this.ssh,
            onDevices: () => { this.tab = 'devices' },
            accountTick: this.accountTick, networkTick: this.networkTick, bottomInset: this.bottomInset,
            onStatus: (status: string) => { this.status = status } })
        }, (key: string) => key)
        Column() {
          Terminal({ nodeId: this.core.routerId, nodeName: this.nodeName, core: this.core, channel: this.channel,
            active: this.tab === 'ssh',
            foreground: this.foreground,
            bottomInset: this.bottomInset, configTick: this.configTick, onStatus: (text: string) => { this.ssh = text } })
        }.width('100%').height('100%').visibility(this.tab === 'ssh' ? Visibility.Visible : Visibility.None)
      }.layoutWeight(1).width('100%')
    }.width('100%').height('100%')
  }
}
