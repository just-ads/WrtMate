import { ManagementAccess } from '../web/OpenWrtAuthManager'
import { rpcMessage } from '../web/LuciProtocol'
import { readLogs } from './LogSource'
import { AppIcon, Icon } from '../components/AppIcon'
import { foreground } from '../Foreground'

class LogRecord {
  raw: string
  time: string = ''
  level: string = ''
  process: string = ''
  message: string

  constructor(line: string) {
    this.raw = line
    let text = line
    // dmesg -r and syslog PRI encode severity in the low three bits.
    const priority = /^<(\d{1,3})>\s*/.exec(text)
    if (priority && Number(priority[1]) <= 191) {
      this.level = ['EMERG', 'ALERT', 'CRIT', 'ERROR', 'WARN', 'NOTICE', 'INFO', 'DEBUG'][Number(priority[1]) % 8]
      text = text.slice(priority[0].length)
    }
    // logread calendar prefix, logd localized clock, or kernel uptime (not wall time).
    const stamp = /^(?:((?:[A-Za-z]{3}\s+)?[A-Za-z]{3}\s+\d{1,2}\s+)|\d{4}-\d{2}-\d{2}[T ])?((?:上午|下午)?\d{1,2}:\d{2}:\d{2}(?:\.\d+)?(?:\s*[AP]M)?|\[\s*\d+(?:\.\d+)?\])\s+/i.exec(text)
    if (stamp) {
      this.time = stamp[2]
      text = text.slice(stamp[0].length)
      if (stamp[1]) {
        text = text.replace(/^\d{4}\s+/, '')
      }
    }
    const severity = /^(?:[\w-]+\.|\[)(emerg|alert|crit|err(?:or)?|warn(?:ing)?|notice|info|debug)(?:\])?\s+/i.exec(text)
    if (!this.level && severity) {
      const name = severity[1].toUpperCase()
      this.level = name === 'ERR' ? 'ERROR' : name === 'WARNING' ? 'WARN' : name
      text = text.slice(severity[0].length)
    }
    const source = /^([\w./-]+(?:\[\d+\])?):\s+/.exec(text)
    if (source) {
      this.process = source[1]
      text = text.slice(source[0].length)
    }
    this.message = text
  }

  severe(): boolean {
    return ['EMERG', 'ALERT', 'CRIT', 'ERROR'].includes(this.level)
  }
}

@Component
struct LogFeed {
  access?: ManagementAccess
  @Prop kernel: boolean = false
  onSource: (kernel: boolean) => void = () => {}
  @Prop @Watch('sync') active: boolean = false
  @State private lines: LogRecord[] = []
  @State private keyword: string = ''
  @State private paused: boolean = false
  @State private follow: boolean = true
  @State private loading: boolean = false
  @State private error: string = ''
  private timer: number = -1
  private revision: number = 0
  private list: Scroller = new Scroller()
  private disposed: boolean = false
  private scrollTimer: number = -1
  private readonly visibilityChanged = (): void => this.sync()

  aboutToAppear(): void {
    foreground.subscribe(this.visibilityChanged)
    this.sync()
  }

  aboutToDisappear(): void {
    foreground.unsubscribe(this.visibilityChanged)
    this.disposed = true
    this.revision++
    clearTimeout(this.timer)
    clearTimeout(this.scrollTimer)
  }

  private sync(): void {
    this.revision++
    clearTimeout(this.timer)
    clearTimeout(this.scrollTimer)
    if (foreground.active && this.active && !this.paused && !this.disposed && this.follow) {
      this.refresh()
    }
  }

  private async refresh(): Promise<void> {
    if (this.loading || !foreground.active || !this.active || this.disposed || !this.access) {
      return
    }
    const token = this.revision
    this.loading = true
    this.error = ''
    try {
      const result = await readLogs(this.access, this.kernel, () => token === this.revision)
      if (token === this.revision) {
        this.follow = result.follow
        this.lines = result.lines.map((line: string) => new LogRecord(line))
        this.scrollTimer = setTimeout(() => {
          if (token === this.revision && this.matches().length > 0) {
            this.list.scrollEdge(Edge.Bottom)
          }
        }, 32)
      }
    } catch (error) {
      if (token === this.revision) {
        this.error = rpcMessage((error as Error).message, '读取失败：')
      }
    } finally {
      if (!this.disposed) {
        this.loading = false
        if (token !== this.revision) {
          this.sync()
        } else if (this.active && !this.paused && this.follow && !this.error) {
          this.timer = setTimeout(() => {
            if (token === this.revision && this.active && !this.paused && this.follow && !this.disposed) {
              this.refresh()
            }
          }, 3000)
        }
      }
    }
  }

  private matches(): LogRecord[] {
    const key = this.keyword.toLowerCase()
    return this.lines.filter((line: LogRecord) => line.raw.toLowerCase().includes(key) ||
      line.level.toLowerCase().includes(key))
  }

  private toggle(): void {
    if (this.error || !this.follow) {
      this.refresh()
    } else {
      this.paused = !this.paused
      this.sync()
    }
  }

  @Builder
  source(label: string, kernel: boolean) {
    Stack({ alignContent: Alignment.Bottom }) {
      Text(label).height(32).fontSize(13).maxFontScale(1.2)
        .fontColor(this.kernel === kernel ? $r('app.color.wb_link') : $r('app.color.wb_sub'))
      if (this.kernel === kernel) {
        Row().width(20).height(3).borderRadius(4).backgroundColor($r('app.color.wb_blue'))
      }
    }.accessibilityGroup(true).accessibilityText(label).accessibilitySelected(this.kernel === kernel)
    .onClick(() => this.onSource(kernel))
  }

  @Builder
  record(item: LogRecord) {
    Column({ space: 6 }) {
      if (item.level || item.process || item.time) {
        Row({ space: 7 }) {
          if (item.level) {
            Text(item.level).fontFamily('monospace').fontSize(10).fontWeight(FontWeight.Bold)
              .padding({ left: 6, right: 6, top: 3, bottom: 3 }).borderRadius(6)
              .fontColor(item.severe() ? $r('app.color.wb_red') : item.level === 'WARN' ?
                $r('app.color.wb_amber') : $r('app.color.wb_link'))
              .backgroundColor(item.severe() ? $r('app.color.wb_pink') : item.level === 'WARN' ?
                $r('app.color.wb_sand') : $r('app.color.wb_soft'))
          }
          Text(item.process).layoutWeight(1).fontSize(12).fontFamily('monospace').fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.wb_ink')).wordBreak(WordBreak.BREAK_ALL)
          if (item.time) {
            Text(item.time).fontFamily('monospace').fontSize(11).fontColor($r('app.color.wb_sub'))
              .constraintSize({ maxWidth: '46%' }).wordBreak(WordBreak.BREAK_ALL)
          }
        }.width('100%')
      }
      if (item.message) {
        Text(item.message).width('100%').fontSize(13).lineHeight(19).fontColor($r('app.color.wb_ink'))
          .wordBreak(WordBreak.BREAK_ALL)
      }
    }.width('100%').padding({ top: 12, bottom: 12 }).accessibilityGroup(true).accessibilityText(item.raw)
  }

  build() {
    Column({ space: 12 }) {
      Row() {
        Row({ space: 14 }) {
          this.source('系统日志', false)
          this.source('内核日志', true)
        }
        Blank()
        Button({ type: ButtonType.Normal }) {
          Row({ space: 4 }) {
            AppIcon(this.error || !this.follow ? Icon.Refresh : this.paused ? Icon.Play : Icon.Pause,
              16, $r('app.color.wb_sub'))
            Text(this.error || !this.follow ? '刷新' : this.paused ? '恢复跟随' : '暂停跟随')
              .fontSize(13).maxFontScale(1.2).fontColor($r('app.color.wb_sub'))
          }
        }.height(32).padding(0).backgroundColor(Color.Transparent)
        .accessibilityText(this.error || !this.follow ? '刷新' : this.paused ? '恢复跟随' : '暂停跟随')
        .enabled(this.follow || !this.loading).onClick(() => this.toggle())
      }.width('100%')
      Row({ space: 8 }) {
        AppIcon(Icon.Search, 18, $r('app.color.wb_sub'))
        TextInput({ text: this.keyword, placeholder: '搜索关键词或进程名' }).layoutWeight(1).height(42)
          .padding(0).backgroundColor(Color.Transparent).fontColor($r('app.color.wb_ink')).fontSize(13)
          .placeholderColor($r('app.color.wb_sub')).accessibilityText('筛选日志')
          .onChange((value: string) => { this.keyword = value })
      }.width('100%').padding({ left: 14, right: 14 }).borderRadius(24).backgroundColor($r('app.color.surface'))
        .onTouch((event: TouchEvent) => event.stopPropagation())
      List({ scroller: this.list }) {
        if (this.matches().length > 0) {
          ForEach(this.matches(), (item: LogRecord) => {
            ListItem() {
              this.record(item)
            }
          }, (item: LogRecord, index: number) => `${index}:${item.raw}`)
        } else {
          ListItem() {
            Text(this.error || (this.loading ? '正在读取…' : this.lines.length === 0 ? '暂无日志' : '无匹配结果'))
              .width('100%').textAlign(TextAlign.Center).fontSize(13).fontColor($r('app.color.wb_sub'))
              .padding({ top: 36, bottom: 36 })
          }
        }
      }.layoutWeight(1).width('100%').padding({ left: 14, right: 14 }).borderRadius(18).clip(true)
      .divider({ strokeWidth: 1, color: $r('app.color.wb_line') }).backgroundColor($r('app.color.surface'))
      .accessibilityText('日志记录')
      Row({ space: 6 }) {
        if (!this.error && this.follow && !this.paused) {
          Row().width(7).height(7).borderRadius(4).backgroundColor($r('app.color.wb_green'))
        }
        Text(this.error ? (this.matches().length ? this.error : '读取失败') : !this.follow ? '不支持跟随 · 仅显示快照' :
          `${this.paused ? '已暂停' : '跟随中'} · 最多保留 200 条`).fontSize(11).fontColor($r('app.color.wb_sub'))
      }
    }.width('100%').height('100%')
  }
}

@Component
export struct Logs {
  access?: ManagementAccess
  @Prop active: boolean = false
  @State private kernel: boolean = false

  build() {
    Stack() {
      ForEach([false, true], (kernel: boolean) => {
        Column() {
          LogFeed({ access: this.access, kernel, active: this.active && this.kernel === kernel,
            onSource: (selected: boolean) => { this.kernel = selected } })
        }.visibility(this.kernel === kernel ? Visibility.Visible : Visibility.None).width('100%').height('100%')
      }, (kernel: boolean) => kernel ? 'kernel' : 'system')
    }.width('100%').height('100%').padding({ left: 16, right: 16, bottom: 10 })
  }
}
