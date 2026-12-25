import { PathShape } from '@kit.ArkUI'

export class TrendPoint {
  time: number
  first: number
  second: number

  constructor(time: number, first: number, second: number = -1) {
    this.time = time
    this.first = first
    this.second = second
  }
}

@Component
export struct Trend {
  @Prop points: TrendPoint[] = []
  @State private plotWidth: number = 0

  private peak(): number {
    let peak = 0
    for (const point of this.points) {
      peak = Math.max(peak, point.first, point.second)
    }
    return peak || 1
  }

  private commands(second: boolean, area: boolean = false): string {
    const data = this.points
    // Path commands use px, while the plot's layout and area callback use vp.
    const scale = this.getUIContext().vp2px(1)
    const peak = this.peak()
    const baseline = 82 * scale
    let path = ''
    let connected = false
    for (const point of data) {
      const offset = (data[data.length - 1].time - point.time) / 60000
      const x = (4 + (1 - offset) * Math.max(0, this.plotWidth - 8)) * scale
      const value = second ? point.second : point.first
      if (value < 0) {
        if (connected && area) {
          path += `V${baseline}Z`
        }
        connected = false
        continue
      }
      const y = (82 - 76 * value / peak) * scale
      // Each area starts at the baseline so a pause or counter reset leaves a true gap.
      path += connected ? `L${x} ${y}` : (area ? `M${x} ${baseline}V${y}` : `M${x} ${y}h0.1`)
      connected = true
    }
    return area && connected ? `${path}V${baseline}Z` : path
  }

  private grid(): string {
    const scale = this.getUIContext().vp2px(1)
    const width = this.plotWidth * scale
    return `M0 ${6 * scale}H${width}M0 ${31 * scale}H${width}M0 ${57 * scale}H${width}M0 ${82 * scale}H${width}`
  }

  @Builder
  private curve(second: boolean, color: Resource) {
    Path()
      .width('100%')
      .height(86)
      .commands(this.commands(second))
      .fill(Color.Transparent)
      .stroke(color)
      .strokeWidth(second ? 2 : 2.5)
      .strokeDashArray(second ? [4, 4] : [])
      .strokeLineCap(LineCapStyle.Round)
      .strokeLineJoin(LineJoinStyle.Round)
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      if (this.plotWidth > 0) {
        Path().width('100%').height(86).commands(this.grid()).fill(Color.Transparent)
          .stroke($r('app.color.wb_line')).strokeWidth(1).strokeDashArray([4, 4])
        if (this.commands(false).length > 0) {
          Column().width('100%').height(86)
            .linearGradient({ direction: GradientDirection.Bottom, colors: [['#4D2779FF', 0], ['#052779FF', 1]] })
            .clipShape(new PathShape().commands(this.commands(false, true)))
          this.curve(false, $r('app.color.wb_blue'))
        }
        if (this.commands(true).length > 0) {
          this.curve(true, $r('app.color.wb_green'))
        }
        if (this.points.length && this.points[this.points.length - 1].first >= 0) {
          Circle().width(8).height(8).fill($r('app.color.wb_blue')).stroke($r('app.color.surface')).strokeWidth(2)
            .position({ x: this.plotWidth - 8, y: 78 - 76 * this.points[this.points.length - 1].first / this.peak() })
        }
      }
    }
    .width('100%')
    .height(86)
    .margin({ top: 4, bottom: 5 })
    .onAreaChange((_: Area, area: Area) => {
      this.plotWidth = Number(area.width)
    })
  }
}
