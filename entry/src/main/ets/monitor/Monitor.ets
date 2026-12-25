import { AppIcon, Icon } from '../components/AppIcon'
import { foreground } from '../Foreground'
import { ManagementAccess } from '../web/OpenWrtAuthManager'
import { RPC_UNSUPPORTED, rpcMessage } from '../web/LuciProtocol'
import { readSample, Sample, StorageUsage } from './Sample'
import { Trend, TrendPoint } from './Trend'

const INTERVAL = 3000
// Summary and workbench can be different components sharing the same access.
// Skip ticks while a previous (even now hidden) view still has an RPC in flight.
const sampling = new WeakSet<ManagementAccess>()

@Component
export struct Monitor {
  access?: ManagementAccess
  @Prop @Watch('sync') active: boolean = false
  @Prop summary: boolean = false
  onDevices: () => void = () => {}
  onSampling: (hint: string) => void = () => {}

  @State private paused: boolean = false
  @State private reading: Sample = new Sample()
  @State private waiting: boolean = true
  @State private error: string = ''
  @State private rates: TrendPoint[] = []
  @State private compact: boolean = false
  @State private reveal: boolean = false
  private timer: number = -1
  private generation: number = 0
  private previous?: Sample
  private readonly visibilityChanged = (): void => this.sync()

  aboutToAppear(): void {
    foreground.subscribe(this.visibilityChanged)
    this.sync()
  }

  aboutToDisappear(): void {
    foreground.unsubscribe(this.visibilityChanged)
    this.reveal = false
    this.stop()
  }

  private stop(): void {
    this.generation++
    if (this.timer !== -1) {
      clearInterval(this.timer)
      this.timer = -1
    }
    this.previous = undefined
    if (!foreground.active || !this.active) {
      this.reveal = false
    }
    if (this.summary) {
      this.reading = new Sample()
      this.error = ''
    }
  }

  private sync(): void {
    this.stop()
    if (foreground.active && this.active && !this.paused && this.access) {
      this.waiting = true
      if (this.summary) {
        this.onSampling('正在采样')
      }
      const token = this.generation
      this.timer = setInterval(() => this.sample(token), INTERVAL)
      this.sample(token)
    }
  }

  private async sample(token: number): Promise<void> {
    const access = this.access
    const live = (): boolean => token === this.generation && this.active && !this.paused && access === this.access
    if (!access || sampling.has(access) || !live()) {
      return
    }
    sampling.add(access)
    try {
      const sample = await readSample(access, this.summary, this.previous, live)
      if (live()) {
        this.previous = sample
        this.reading = sample
        this.error = ''
        this.waiting = false
        if (this.summary) {
          this.onSampling('每 3 秒刷新')
        } else {
          const recent = this.rates.filter((p: TrendPoint) => p.time >= sample.time - 60000)
          recent.push(new TrendPoint(sample.time, sample.downMbps, sample.upMbps))
          this.rates = recent
        }
      }
    } catch (e) {
      if (live()) {
        this.error = rpcMessage((e as Error).message, '采样失败 · ')
        if (this.summary) {
          this.onSampling('收起')
        }
        this.previous = undefined
        this.reading = new Sample()
        this.rates = []
      }
    } finally {
      sampling.delete(access)
    }
  }

  private unavailable(value: string): boolean {
    return value === RPC_UNSUPPORTED || value.startsWith('不可用')
  }

  private address(value: string, mask: string): string {
    return this.reveal || this.unavailable(value) || value === '等待采样' ? value : mask
  }

  private rateSize(): number {
    return this.summary ? (this.compact ? 19 : 22) : (this.compact ? 22 : 28)
  }

  // Evaluate dynamic values inside Text so ArkUI tracks the state instead of a builder's initial string.
  @Builder
  private note(value: () => string, size: number = 12) {
    Text(value()).fontSize(size).lineHeight(size * 1.5).fontColor($r('app.color.wb_sub'))
  }

  @Builder
  private rate(down: boolean, speed: () => number, status: () => string, color: Resource, background: Resource) {
    Column() {
      Row({ space: 4 }) {
        AppIcon(down ? Icon.ArrowDown : Icon.ArrowUp, 15, color)
        Text(down ? '下行' : '上行').fontSize(this.summary ? 11 : 12).fontWeight(FontWeight.Medium).fontColor(color)
      }
      if (!this.waiting && this.unavailable(status())) {
        this.note(status)
      } else {
        Row({ space: 4 }) {
          Text(this.waiting || speed() < 0 ? '--' : speed().toFixed(1))
            .minFontSize(12).maxFontSize(this.rateSize()).maxLines(1).constraintSize({ maxWidth: '68%' })
            .fontWeight(FontWeight.Bold).letterSpacing(-1).fontColor($r('app.color.wb_ink'))
          Text('Mbps').fontSize(this.summary ? 11 : 12).fontColor($r('app.color.wb_sub')).margin({ bottom: 3 })
        }.alignItems(VerticalAlign.Bottom).width('100%').height(this.rateSize() * 1.35)
          .accessibilityText(this.waiting ? '等待采样' : (speed() < 0 ? status() : `${speed().toFixed(1)} 兆比特每秒`))
      }
    }.alignItems(HorizontalAlign.Start).layoutWeight(1)
      .padding({ top: this.summary ? (this.compact ? 8 : 9) : 0, bottom: this.summary ? (this.compact ? 8 : 9) : 0,
        left: this.summary ? (this.compact ? 8 : 12) : 0, right: this.summary ? (this.compact ? 8 : 12) : 0 })
      .backgroundColor(this.summary ? background : Color.Transparent).borderRadius(12)
  }

  @Builder
  private speeds() {
    Row({ space: this.summary ? 8 : 18 }) {
      this.rate(true, () => this.reading.downMbps, () => this.reading.down, $r('app.color.wb_link'), $r('app.color.wb_soft'))
      this.rate(false, () => this.reading.upMbps, () => this.reading.up, $r('app.color.wb_green'), $r('app.color.wb_mint'))
    }.width('100%').alignItems(VerticalAlign.Top).margin({ top: this.summary ? 0 : 8 })
  }

  @Builder
  private stat(title: string, value: () => string) {
    Column({ space: 2 }) {
      this.note(() => title)
      Text(value()).fontSize(this.unavailable(value()) ? 12 : 16).fontWeight(FontWeight.Bold)
        .fontColor($r('app.color.wb_ink')).textAlign(TextAlign.Center)
    }.layoutWeight(1)
  }

  @Builder
  private separator(height: number) {
    Divider().vertical(true).height(height).color($r('app.color.wb_line'))
  }

  @Builder
  private inlineSummary() {
    Column({ space: 12 }) {
      if (this.error) {
        Text(this.error).fontSize(12).fontColor($r('app.color.wb_red')).width('100%')
          .padding({ left: 12, right: 12 }).constraintSize({ minHeight: 44 })
          .backgroundColor($r('app.color.canvas')).borderRadius(12)
      } else {
        this.speeds()
        Row() {
          this.stat('系统负载', () => this.reading.loads[0])
          this.separator(39)
          this.stat('内存', () => this.reading.memory)
          this.separator(39)
          Row() {
            this.stat('在线设备', () => this.reading.devices)
          }.layoutWeight(1).constraintSize({ minHeight: 44 }).accessibilityGroup(true).onClick(this.onDevices)
        }.width('100%').alignItems(VerticalAlign.Top).margin({ bottom: 2 })
      }
    }.width('100%').padding({ bottom: 12 })
      .onAreaChange((_: Area, area: Area) => { this.compact = Number(area.width) < 300 })
  }

  @Builder
  private flow() {
    Column() {
      Row({ space: 6 }) {
        Text('实时流量').fontSize(15).fontWeight(FontWeight.Bold).fontColor($r('app.color.wb_ink'))
        Text(this.reading.device).fontSize(12).fontColor($r('app.color.wb_sub')).layoutWeight(1)
        Button({ type: ButtonType.Normal }) {
          Row({ space: 4 }) {
            if (this.paused) {
              AppIcon(Icon.Play, 16, $r('app.color.wb_link'))
            } else {
              AppIcon(Icon.Pause, 16, $r('app.color.wb_link'))
            }
            Text(this.paused ? '继续' : '暂停').fontSize(13).fontColor($r('app.color.wb_link'))
          }
        }.height(32).padding(0).backgroundColor(Color.Transparent)
          .responseRegion({ x: -6, y: -6, width: 58, height: 44 })
          .accessibilityText(this.paused ? '继续采样' : '暂停采样')
          .onClick(() => {
            this.paused = !this.paused
            this.sync()
          })
      }.width('100%')
      this.speeds()
      Trend({ points: this.waiting ? [] : this.rates })
        .accessibilityText(`近一分钟，蓝色实线下行，绿色虚线上行。${this.waiting ? '等待采样' :
          `下行 ${this.reading.down}，上行 ${this.reading.up}`}`)
      Row() {
        this.note(() => '60 秒前', 11)
        this.note(() => '30 秒前', 11)
        this.note(() => this.paused ? '已暂停' : '现在', 11)
      }.width('100%').justifyContent(FlexAlign.SpaceBetween)
    }.width('100%').padding({ left: 16, right: 16, bottom: 10, top: 13 })
      .backgroundColor($r('app.color.surface')).borderRadius(18)
  }

  @Builder
  private meter(percent: () => number, color: Resource, spacing: number) {
    Row() {
      Row().width(`${percent()}%`).height(6).backgroundColor(color).borderRadius(9)
    }.width('100%').height(6).backgroundColor($r('app.color.wb_chip')).borderRadius(9)
      .margin({ top: spacing, bottom: spacing }).accessibilityLevel('no')
  }

  @Builder
  private resourceCard(load: boolean) {
    Column() {
      Row({ space: 6 }) {
        AppIcon(load ? Icon.Cpu : Icon.Ram, 17, $r('app.color.wb_ink'))
        Text(load ? '系统负载' : '内存').fontSize(13).fontWeight(FontWeight.Medium).fontColor($r('app.color.wb_ink'))
      }.margin({ bottom: 5 })
      if (load) {
        Text() {
          Span(this.reading.loads[0]).fontSize(this.unavailable(this.reading.loads[0]) ? 12 : 23)
            .fontWeight(FontWeight.Bold).fontColor($r('app.color.wb_ink'))
          Span('  1 分钟').fontSize(11).fontWeight(FontWeight.Medium).fontColor($r('app.color.wb_sub'))
        }.margin({ bottom: 2 })
        this.note(() => `5 分 ${this.reading.loads[1]} · 15 分 ${this.reading.loads[2]}`, 11)
        if (this.reading.cpu !== RPC_UNSUPPORTED) {
          this.note(() => `CPU 使用率 ${this.waiting ? '等待采样' : this.reading.cpu}`, 11)
        }
        if (this.reading.temperature !== RPC_UNSUPPORTED) {
          this.note(() => `CPU 温度 ${this.reading.temperature}`, 11)
        }
      } else {
        if (this.reading.memoryPercent >= 0) {
          Text() {
            Span(Math.round(this.reading.memoryPercent).toString()).fontSize(23)
            Span(' %').fontSize(15)
          }.fontWeight(FontWeight.Bold).fontColor($r('app.color.wb_ink'))
          this.meter(() => this.reading.memoryPercent, $r('app.color.wb_green'), 7)
          this.note(() => `已用 ${this.reading.memorySize}`, 11)
        } else {
          this.note(() => this.reading.memory)
          if (this.reading.memorySize.startsWith('总量')) {
            this.note(() => this.reading.memorySize, 11)
          }
        }
        this.note(() => `可用 ${this.reading.available}`, 11)
      }
    }.alignItems(HorizontalAlign.Start).alignSelf(ItemAlign.Stretch).layoutWeight(1)
      .padding({ top: 12, bottom: 12, left: this.compact ? 12 : 14, right: this.compact ? 12 : 14 })
      .backgroundColor($r('app.color.surface')).borderRadius(18)
  }

  @Builder
  private summaryValue(title: string, value: () => string) {
    Column({ space: 3 }) {
      this.note(() => title)
      Text(value()).fontSize(this.unavailable(value()) ? 12 : 14).fontWeight(FontWeight.Bold)
        .fontColor($r('app.color.wb_ink'))
    }.layoutWeight(1).alignItems(HorizontalAlign.Start)
  }

  @Builder
  private overview() {
    this.flow()
    Row({ space: 12 }) {
      this.resourceCard(true)
      this.resourceCard(false)
    }.width('100%')
    Row() {
      this.summaryValue('运行时间', () => this.reading.uptime)
      this.separator(44)
      Row() {
        this.summaryValue('在线设备', () => this.reading.devices)
        AppIcon(Icon.ChevronRight, 17, $r('app.color.wb_link'))
      }.layoutWeight(1).constraintSize({ minHeight: 44 }).padding({ left: 12 })
        .accessibilityText(`查看在线设备，${this.reading.devices}，按 LAN 邻居估算，可能遗漏静默设备`)
        .onClick(() => {
          this.reveal = false
          this.onDevices()
        })
    }.padding({ top: 10, bottom: 10, left: 13, right: 13 }).width('100%')
      .backgroundColor($r('app.color.surface')).borderRadius(18)
    this.note(() => `${this.paused ? '已暂停' : '每 3 秒刷新'} · ${this.reading.updated ? '更新于 ' + this.reading.updated : '等待采样'}`, 11)
    if (this.error) {
      Text(this.error).fontSize(12).fontColor($r('app.color.wb_red'))
    }
  }

  @Builder
  private fact(title: string, value: () => string) {
    Row({ space: 8 }) {
      Text(title).fontSize(12).fontColor($r('app.color.wb_sub'))
      Text(value()).fontSize(13).fontWeight(FontWeight.Medium).fontColor($r('app.color.wb_ink'))
        .textAlign(TextAlign.End).wordBreak(WordBreak.BREAK_ALL).layoutWeight(1)
    }.width('100%').alignItems(VerticalAlign.Top).padding({ top: 6, bottom: 6 })
  }

  @Builder
  private storage(title: string, usage: () => StorageUsage) {
    this.fact(title, () => usage().value)
    if (usage().percent >= 0) {
      this.meter(() => usage().percent, $r('app.color.wb_blue'), 4)
      this.note(() => `剩余 ${usage().remaining}`)
    }
  }

  @Builder
  private wan() {
    this.fact('默认出口', () => this.reading.device)
    this.fact('接口在线时长', () => this.reading.linkTime)
    Row() {
      this.note(() => '接口地址')
      Blank()
      Button(this.reveal ? '隐藏地址' : '显示地址').height(34).fontSize(13).fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.wb_link')).backgroundColor(Color.Transparent).padding(0)
        .responseRegion({ x: -6, y: -5, width: 64, height: 44 })
        .onClick(() => { this.reveal = !this.reveal })
    }.width('100%')
    this.fact('IPv4', () => this.address(this.reading.ipv4, '•••.•••.•••.••'))
    this.fact('IPv6', () => this.address(this.reading.ipv6, '••••:••••:••::••'))
    this.fact('累计接收 / 发送', () => `${this.reading.received} / ${this.reading.sent}`)
    this.fact('连接跟踪', () => `${this.reading.connections} / ${this.reading.limit}`)
  }

  @Builder
  private firmware() {
    this.fact('设备型号', () => this.reading.model)
    this.fact('架构', () => this.reading.architecture)
    this.fact('固件版本', () => this.reading.firmware)
    this.fact('内核版本', () => this.reading.kernel)
  }

  @Builder
  private groupTitle(title: string, glyph: string, color: Resource, background: Resource) {
    Row({ space: 8 }) {
      Stack() {
        AppIcon(glyph, 20, color)
      }.width(30).height(30).backgroundColor(background).borderRadius(9)
      Text(title).fontSize(14).fontWeight(FontWeight.Bold).fontColor($r('app.color.wb_ink'))
    }.height(54)
  }

  @Builder
  private groups() {
    Column() {
      this.groupTitle('存储', Icon.Ram, $r('app.color.wb_link'), $r('app.color.wb_soft'))
      this.storage('系统存储', () => this.reading.systemStorage)
      this.storage('临时存储', () => this.reading.tempStorage)
      Divider().color($r('app.color.wb_line')).margin({ top: 13 })
      this.groupTitle('WAN 与连接数', Icon.Router, $r('app.color.wb_green'), $r('app.color.wb_mint'))
      this.wan()
      Divider().color($r('app.color.wb_line')).margin({ top: 13 })
      this.groupTitle('设备与固件', Icon.Shield, $r('app.color.wb_violet'), $r('app.color.wb_lilac'))
      this.firmware()
    }.width('100%').alignItems(HorizontalAlign.Start).padding({ left: 14, right: 14, bottom: 13 })
      .backgroundColor($r('app.color.surface')).borderRadius(18)
  }

  build() {
    if (this.summary) {
      this.inlineSummary()
    } else {
      Scroll() {
        Column({ space: 12 }) {
          Column({ space: 10 }) {
            this.overview()
          }.width('100%')
          this.groups()
        }.width('100%').padding({ left: this.compact ? 10 : 16, right: this.compact ? 10 : 16, bottom: 22 })
      }.width('100%').height('100%').scrollBar(BarState.Off)
        .onAreaChange((_: Area, area: Area) => { this.compact = Number(area.width) < 360 })
    }
  }
}
