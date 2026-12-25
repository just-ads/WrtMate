import { PinInfo } from './ManagementTrust'

@Component
export struct ManagementSheet {
  @Prop @Watch('resetForm') nodeName: string
  @Prop @Watch('resetForm') origin: string
  @Prop @Watch('resetForm') pin: PinInfo | undefined
  @Prop busy: boolean
  @Prop errorText: string
  @Prop bottomInset: number
  onLogin: (username: string, password: string, save: boolean) => void = () => {}
  onTrust: () => void = () => {}
  onCancel: () => void = () => {}

  @State private username: string = ''
  @State private password: string = ''
  @State private save: boolean = false
  @State private reviewing: boolean = false
  @State private confirmed: boolean = false

  private resetForm(): void {
    this.username = ''
    this.password = ''
    this.save = false
    this.reviewing = false
    this.confirmed = false
  }

  private blocked(): boolean {
    return !!this.pin?.previous && !this.reviewing
  }

  private canSubmit(): boolean {
    if (this.busy) {
      return false
    }
    if (this.pin) {
      return this.blocked() || (this.confirmed && !!this.pin.origin && !!this.pin.fingerprint)
    }
    return !!this.username.trim() && !!this.password
  }

  private submit(): void {
    if (!this.canSubmit()) {
      return
    }
    if (!this.pin) {
      this.onLogin(this.username, this.password, this.save)
    } else if (this.blocked()) {
      this.confirmed = false
      this.reviewing = true
    } else {
      this.onTrust()
    }
  }

  @Builder
  private loginFields() {
    TextInput({ text: this.username, placeholder: '用户名' })
      .width('100%').height(44).borderRadius(10).fontSize(15)
      .backgroundColor($r('app.color.canvas')).fontColor($r('app.color.ink'))
      .placeholderColor($r('app.color.muted')).enableAutoFill(false)
      .onChange((value: string) => { this.username = value })
    TextInput({ text: this.password, placeholder: '密码' })
      .width('100%').height(44).borderRadius(10).fontSize(15)
      .backgroundColor($r('app.color.canvas')).fontColor($r('app.color.ink'))
      .placeholderColor($r('app.color.muted')).enableAutoFill(false)
      .type(InputType.Password).showPasswordIcon(true)
      .onChange((value: string) => { this.password = value })
    Row({ space: 8 }) {
      Checkbox().select(this.save).selectedColor($r('app.color.brand'))
        .accessibilityText('保存账号和密码')
        .onChange((value: boolean) => { this.save = value })
      Text('保存账号和密码').fontSize(14).fontColor($r('app.color.ink'))
        .onClick(() => { this.save = !this.save })
    }
  }

  @Builder
  private certificate() {
    if (this.blocked()) {
      Text('证书指纹已变化，已阻断连接。可能是重装固件、更换设备或设备身份异常。')
        .fontSize(14).fontColor($r('app.color.danger_text'))
      Text('原 SHA256 指纹').fontSize(13).fontColor($r('app.color.muted'))
      Text(this.pin?.previous ?? '').fontSize(14).fontColor($r('app.color.ink')).wordBreak(WordBreak.BREAK_ALL)
    } else {
      Text(`颁发者：${this.pin?.issuer}`).fontSize(14).fontColor($r('app.color.ink'))
      Text(`有效期：${this.pin?.validFrom} 至 ${this.pin?.validTo}`).fontSize(14).fontColor($r('app.color.ink'))
    }
    Text(this.pin?.previous ? '新 SHA256 指纹' : '证书 SHA256 指纹').fontSize(13).fontColor($r('app.color.muted'))
    Text(this.pin?.fingerprint ?? '').fontSize(14).fontColor($r('app.color.ink')).wordBreak(WordBreak.BREAK_ALL)
    if (!this.blocked()) {
      Text('请通过独立可信渠道核对目标地址和证书指纹，确认一致后再继续。')
        .fontSize(14).fontColor($r('app.color.danger_text'))
      Row({ space: 8 }) {
        Checkbox().select(this.confirmed).selectedColor($r('app.color.brand'))
          .accessibilityText('我已确认这是可信设备')
          .onChange((value: boolean) => { this.confirmed = value })
        Text('我已确认这是可信设备').layoutWeight(1).fontSize(14).fontColor($r('app.color.ink'))
          .onClick(() => { this.confirmed = !this.confirmed })
      }.width('100%')
    }
  }

  build() {
    Column({ space: 12 }) {
      Text(!this.pin ? '管理登录' : (this.blocked() ? '证书指纹变化' : '核验证书指纹'))
        .fontSize(19).fontWeight(FontWeight.Bold).fontColor($r('app.color.ink'))
      Scroll() {
        Column({ space: 12 }) {
          Text(this.nodeName).fontSize(16).fontWeight(FontWeight.Medium).fontColor($r('app.color.ink'))
          Text(this.pin ? this.pin.origin : this.origin).fontSize(14).fontColor($r('app.color.muted'))
            .wordBreak(WordBreak.BREAK_ALL)
          if (this.pin) {
            this.certificate()
          } else {
            this.loginFields()
          }
        }.alignItems(HorizontalAlign.Start).width('100%').padding(14).borderRadius(16)
          .backgroundColor($r('app.color.surface')).enabled(!this.busy)
      }.width('100%').layoutWeight(1).align(Alignment.Top).scrollBar(BarState.Auto)
      if (this.errorText) {
        Text(this.errorText).fontSize(13).textAlign(TextAlign.Center).fontColor($r('app.color.danger_text'))
      }
      Row({ space: 10 }) {
        Button(this.pin ? '取消连接' : '取消').layoutWeight(1).height(46).fontSize(15)
          .fontColor($r('app.color.ink')).backgroundColor($r('app.color.control'))
          .onClick(() => this.onCancel())
        Button(!this.pin ? '登录' : (this.blocked() ? '重新核验指纹' :
          (this.pin.previous ? '更新信任并重新连接' : '信任并继续')))
          .layoutWeight(this.pin ? 2 : 1).height(46).fontSize(15).fontColor(Color.White)
          .backgroundColor($r('app.color.action_fill')).enabled(this.canSubmit())
          .onClick(() => this.submit())
      }.width('100%')
    }.width('100%').height('100%').backgroundColor($r('app.color.canvas'))
      .padding({ left: 16, right: 16, top: 10, bottom: 10 + this.bottomInset })
  }
}
