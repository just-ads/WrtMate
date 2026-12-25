import { KeyCode } from '@kit.InputKit'
import { AppIcon, Icon } from '../components/AppIcon'

@Component
export struct TerminalScreen {
  @Prop account: string
  @Prop output: string
  @Prop @Watch('visibilityChanged') active: boolean
  onSend: (data: string) => void = () => {}
  onClear: () => void = () => {}
  onDisconnect: () => void = () => {}
  private scroll: Scroller = new Scroller()
  private input: TextInputController = new TextInputController()
  @State private marker: string = '\u200b'
  @State private keyWidth: number = 44

  private visibilityChanged(): void {
    if (!this.active) {
      this.input.stopEditing()
    }
  }

  private physicalKey(event: KeyEvent): boolean {
    if (event.type !== KeyType.Down) {
      return false
    }
    switch (event.keyCode) {
      case KeyCode.KEYCODE_C:
        if (!event.getModifierKeyState?.(['Ctrl'])) {
          return false
        }
        this.onSend('\x03')
        break
      case KeyCode.KEYCODE_DPAD_UP: this.onSend('\x1b[A'); break
      case KeyCode.KEYCODE_DPAD_DOWN: this.onSend('\x1b[B'); break
      case KeyCode.KEYCODE_DPAD_RIGHT: this.onSend('\x1b[C'); break
      case KeyCode.KEYCODE_DPAD_LEFT: this.onSend('\x1b[D'); break
      case KeyCode.KEYCODE_DEL: this.onSend('\x7f'); break
      case KeyCode.KEYCODE_ENTER: this.onSend('\r'); break
      case KeyCode.KEYCODE_TAB: this.onSend('\t'); break
      case KeyCode.KEYCODE_ESCAPE: this.onSend('\x1b'); break
      default: return false
    }
    return true
  }

  @Builder
  private shortcut(label: string, description: string, value: string, glyph: string = '') {
    Button({ type: ButtonType.Normal }) {
      if (glyph) {
        AppIcon(glyph, 18, $r('app.color.wb_ink'))
      } else {
        Text(label).fontSize(12).fontColor($r('app.color.wb_ink')).maxLines(1)
      }
    }.width(this.keyWidth * (value === '\x03' || value === '\r' ? 1.5 : 1)).height(44).padding(0).borderRadius(10)
      .backgroundColor($r('app.color.surface')).accessibilityText(description)
      .onClick(() => {
        if (value) {
          this.onSend(value)
        } else {
          this.onClear()
        }
      })
  }

  build() {
    Column({ space: 8 }) {
      Column() {
        Row({ space: 6 }) {
          Circle().width(7).height(7).fill('#00AE79')
          Text(this.account).fontFamily('monospace').fontSize(12).fontColor('#E2EBF6').layoutWeight(1).maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Button('断开').height(44).padding(0).width(44).fontSize(12).fontColor('#FFAFA6').backgroundColor(Color.Transparent)
            .accessibilityText('断开 SSH 连接')
            .onClick(() => this.onDisconnect())
        }.width('100%').height(46).padding({ left: 13, right: 5 }).backgroundColor('#1C293E')
        Scroll(this.scroll) {
          Text(this.output).fontFamily('monospace').fontSize(12).lineHeight(20).fontColor('#E2EBF6')
            .width('100%').wordBreak(WordBreak.BREAK_ALL)
            .onAreaChange(() => this.scroll.scrollEdge(Edge.Bottom))
        }.layoutWeight(1).align(Alignment.TopStart).width('100%').padding({ left: 14, right: 14, top: 14 })
        // A single invisible character lets a soft keyboard delete even at the start.
        // The PTY owns editing and echo; never keep a local history or display un-echoed input.
        Row({ space: 8 }) {
          AppIcon(Icon.Terminal, 18, '#66E4BB')
          TextInput({ text: this.marker, controller: this.input }).layoutWeight(1).height(44).fontSize(15)
            .fontColor('#E2EBF6').caretColor('#55E2BD').backgroundColor('#101A2C').padding(0).enableAutoFill(false)
            .accessibilityText('终端输入，按键直接发送给远端').enablePreviewText(false)
            .onFocus(() => this.input.caretPosition(1))
            .enterKeyType(EnterKeyType.Send).onKeyPreIme((event: KeyEvent) => this.physicalKey(event))
            .onWillInsert((event: InsertValue) => {
              this.onSend(event.insertValue.replace(/[\x00-\x1f\x7f]/g, ''))
              return false
            })
            .onWillDelete(() => {
              this.onSend('\x7f')
              return false
            })
            .onChange((text: string) => {
              // Candidate commits and non-system IMEs can bypass the will-insert/delete hooks.
              if (text !== this.marker) {
                this.onSend(text ? text.replace(this.marker, '').replace(/[\x00-\x1f\x7f]/g, '') : '\x7f')
                this.marker = this.marker === '\u200b' ? '\u200c' : '\u200b'
              }
            })
            .onSubmit((_type: EnterKeyType, event: SubmitEvent) => {
              event.keepEditableState()
              this.onSend('\r')
            })
        }.width('100%').padding({ left: 14, right: 14 })
          .onTouch((event: TouchEvent) => event.stopPropagation())
      }.layoutWeight(1).width('100%').backgroundColor('#101A2C').borderRadius(18).clip(true)
      Scroll() {
        Row({ space: 5 }) {
          this.shortcut('Ctrl+C', '中断', '\x03')
          this.shortcut('Tab', '补全', '\t')
          this.shortcut('', '向上', '\x1b[A', Icon.ArrowUp)
          this.shortcut('', '向下', '\x1b[B', Icon.ArrowDown)
          this.shortcut('清屏', '清除本地显示', '')
          this.shortcut('', '回车', '\r', Icon.Send)
          this.shortcut('', '向左', '\x1b[D', Icon.Back)
          this.shortcut('', '向右', '\x1b[C', Icon.ArrowRight)
          this.shortcut('退格', '退格', '\x7f')
        }
      }.scrollable(ScrollDirection.Horizontal).scrollBar(BarState.Off).width('100%')
        .onTouch((event: TouchEvent) => event.stopPropagation())
        .onAreaChange((_old: Area, area: Area) => { this.keyWidth = Math.max(40, (Number(area.width) - 25) / 7) })
    }.width('100%').height('100%')
  }
}
