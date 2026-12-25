import { sameAccount, SshTarget, sshTarget } from './SshStore'

@Component
export struct SshConfig {
  @Prop initial: SshTarget
  @Prop saved: boolean
  @Prop connected: boolean
  @Prop active: boolean
  @Prop busy: boolean
  @Prop failure: string
  onSave: (target: SshTarget, remember: boolean, password: string, connect: boolean) => void = () => {}
  onCancel: () => void = () => {}
  @State private host: string = ''
  @State private port: string = '22'
  @State private username: string = 'root'
  @State private password: string = ''
  @State private remember: boolean = false
  @State private message: string = ''

  aboutToAppear(): void {
    this.host = this.initial.host
    this.port = String(this.initial.port)
    this.username = this.initial.username
    this.remember = this.saved
  }

  aboutToDisappear(): void {
    this.password = ''
  }

  private accountChanged(): void {
    this.password = ''
    this.remember = false
    this.message = ''
  }

  private submit(connect: boolean): void {
    if (this.busy) {
      return
    }
    let target: SshTarget
    try {
      target = sshTarget(this.host, this.port, this.username)
    } catch (error) {
      this.message = (error as Error).message
      return
    }
    const reusable = this.saved && this.remember && sameAccount(this.initial, target)
    if ((connect || this.remember) && !this.password && !reusable) {
      this.message = '请填写 SSH 密码'
      return
    }
    if (this.password.includes('\x00')) {
      this.message = '密码不能包含空字符'
      return
    }
    this.message = ''
    // The sheet stays open on a failed save. Only discard the draft on account change or dismissal.
    this.onSave(target, this.remember, this.password, connect)
  }

  @Builder
  private field(title: string, value: () => string, hint: string, kind: InputType, change: (text: string) => void) {
    Row({ space: 10 }) {
      Text(title).fontSize(13).fontColor($r('app.color.wb_ink'))
      TextInput({ text: value(), placeholder: hint }).type(kind).height(44).layoutWeight(1).padding(0)
        .textAlign(TextAlign.End).enableAutoFill(false).backgroundColor(Color.Transparent)
        .fontColor($r('app.color.wb_ink')).placeholderColor($r('app.color.wb_sub')).fontSize(14)
        .accessibilityText(`SSH ${title}`).onChange(change)
    }.width('100%').height(48)
    Divider().color($r('app.color.wb_line'))
  }

  build() {
    Column({ space: 10 }) {
      Column() {
        this.field('主机', () => this.host, '域名或 IP', InputType.Normal, (value: string) => {
          this.host = value
          this.accountChanged()
        })
        this.field('端口', () => this.port, '22', InputType.Number, (value: string) => {
          this.port = value
          this.accountChanged()
        })
        this.field('用户名', () => this.username, 'root', InputType.Normal, (value: string) => {
          this.username = value
          this.accountChanged()
        })
        this.field('密码', () => this.password, this.saved && this.remember && this.host === this.initial.host &&
          this.port === String(this.initial.port) && this.username === this.initial.username ?
          '已保存，留空继续使用' : '连接时必填', InputType.Password, (value: string) => {
            this.password = value
            this.message = ''
          })
        Row() {
          Text('保存密码').fontSize(13).fontColor($r('app.color.wb_ink'))
          Blank()
          Checkbox().select(this.remember).accessibilityText('保存密码').selectedColor($r('app.color.wb_blue'))
            .onChange((value: boolean) => { this.remember = value })
        }.height(48).width('100%')
      }.width('100%').padding({ left: 14, right: 14, top: 4, bottom: 4 })
        .backgroundColor($r('app.color.surface')).borderRadius(18)
      Text(this.remember ? '密码仅保存在本机 AssetStore。' : '不保留密码。保存配置后将删除此节点已存的 SSH 密码。')
        .fontColor($r('app.color.wb_sub')).fontSize(13).lineHeight(21)
      if (this.message || this.failure) {
        Text(this.message || this.failure).fontSize(13).fontColor($r('app.color.wb_red')).padding(12)
          .backgroundColor($r('app.color.wb_pink')).width('100%').borderRadius(12)
      }
      if (this.active) {
        Button(this.connected ? '保存并重新连接' : '保存并连接').width('100%').height(44).fontSize(14)
          .backgroundColor($r('app.color.wb_blue')).fontColor(Color.White).onClick(() => this.submit(true))
      }
      Button('仅保存配置').width('100%').height(44).fontSize(14).backgroundColor($r('app.color.surface'))
        .border({ width: 1, color: $r('app.color.wb_line') }).fontColor($r('app.color.wb_ink'))
        .onClick(() => this.submit(false))
    }.width('100%').alignItems(HorizontalAlign.Start).enabled(!this.busy)
  }
}
