import { common } from '@kit.AbilityKit'
import { deviceInfo } from '@kit.BasicServicesKit'
import { AppIcon, Icon } from '../components/AppIcon'
import { policyUrl } from './Consent'

async function openStatement(ui: UIContext): Promise<void> {
  const context = ui.getHostContext() as common.UIAbilityContext
  try {
    await context.startAbility({ action: 'ohos.want.action.viewData',
      entities: ['entity.system.browsable'], uri: policyUrl() })
  } catch (_) {
    ui.getPromptAction().showToast({ message: '无法打开托管的隐私声明，请检查应用市场和浏览器后重试' })
  }
}

// Status only. The initial consent dialog and its actions belong to AppGallery.
@Component
export struct PrivacyStatus {
  @Prop phase: string
  @Prop bottomInset: number
  @Require onRetry: () => void
  @Require onChoose: () => void

  private async exit(): Promise<void> {
    try {
      await (this.getUIContext().getHostContext() as common.UIAbilityContext).terminateSelf()
    } catch (_) {
      this.getUIContext().getPromptAction().showToast({ message: '退出失败，请重试' })
    }
  }

  @Builder
  private paragraph(content: string) {
    Text(content).fontSize(16).lineHeight(25).fontColor($r('app.color.ink')).width('100%')
  }

  build() {
    Scroll() {
      Column({ space: 18 }) {
        Image($r('app.media.app_icon')).width(64).height(64).borderRadius(18).accessibilityText('WrtMate')
        Text(this.phase === 'offline' ? 'WrtMate 离线介绍' : 'WrtMate')
          .fontSize(22).fontWeight(FontWeight.Bold).fontColor($r('app.color.ink'))
        if (this.phase === 'offline') {
          this.paragraph('WrtMate 可以集中管理路由器和服务，检测内外网连接，并在应用内打开管理页面。')
          this.paragraph('您已撤回同意。设备连接已停止，本机配置、凭据和浏览数据已保留。')
          if (deviceInfo.sdkApiVersion >= 14) {
            Button('重新选择').width('100%').height(48).fontColor(Color.White)
              .backgroundColor($r('app.color.action_fill')).onClick(this.onChoose)
          } else {
            this.paragraph('如需重新选择，请退出后再次打开应用。')
          }
          Button('在浏览器中查看隐私声明').width('100%').height(48)
            .backgroundColor($r('app.color.surface')).fontColor($r('app.color.action_text'))
            .onClick(() => { openStatement(this.getUIContext()) })
        } else {
          if (this.phase === 'withdrawError') {
            this.paragraph('已停止设备连接，但未能撤回系统授权。请重试，否则重新打开应用时可能仍保留授权。')
          } else if (this.phase === 'notHosted') {
            this.paragraph('华为应用市场尚未识别此版本的隐私托管配置，暂时无法启动。')
          } else if (this.phase === 'consentError') {
            this.paragraph('无法查询隐私授权状态。请确认华为应用市场可用后重试。')
          } else if (this.phase === 'pendingConsent') {
            this.paragraph('正在等待系统隐私授权。如已完成选择，请重新查询。')
          }
          Button(this.phase === 'withdrawError' ? '重试撤回' : '重新查询').width('100%').height(48)
            .backgroundColor($r('app.color.action_fill')).fontColor(Color.White).onClick(this.onRetry)
        }
        Button('退出应用').width('100%').height(48).backgroundColor($r('app.color.surface'))
          .fontColor($r('app.color.ink')).onClick(() => { this.exit() })
      }.width('100%').padding({ left: 20, right: 20, top: 28, bottom: 24 + this.bottomInset })
    }.width('100%').height('100%')
  }
}

@Component
export struct PrivacyPolicy {
  @Prop bottomInset: number
  @Require onClose: () => void
  @Require onWithdraw: () => void

  private confirmWithdrawal(): void {
    this.getUIContext().showAlertDialog({
      title: '撤回隐私政策同意？',
      message: '将停止连接并返回离线介绍。本机配置、凭据和浏览数据不会被删除。如需删除，请先在应用中清理。再次同意后仍需通过已开启的启动锁。',
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: { value: '撤回同意', action: this.onWithdraw }
    })
  }

  build() {
    Column() {
      Row({ space: 10 }) {
        Button({ type: ButtonType.Circle }) {
          AppIcon(Icon.Back, 21, $r('app.color.ink'))
        }.width(44).height(44).backgroundColor($r('app.color.control'))
          .accessibilityText('返回').onClick(this.onClose)
        Text('隐私政策').fontSize(19).fontWeight(FontWeight.Bold).fontColor($r('app.color.ink'))
      }.width('100%').padding({ top: 6, bottom: 12 })
      Scroll() {
        Column({ space: 16 }) {
          Button('在浏览器中查看隐私声明').width('100%').height(48)
            .backgroundColor($r('app.color.action_fill')).fontColor(Color.White)
            .onClick(() => { openStatement(this.getUIContext()) })
          Text('撤回同意将停止设备连接，不会删除本机配置、凭据和浏览数据。')
            .width('100%').fontSize(16).lineHeight(25).fontColor($r('app.color.ink'))
          Button('撤回同意').width('100%').height(48)
            .backgroundColor($r('app.color.surface')).fontColor($r('app.color.ink'))
            .onClick(() => this.confirmWithdrawal())
        }.width('100%').padding({ top: 12, bottom: 16 + this.bottomInset })
      }.layoutWeight(1).align(Alignment.Top)
    }.width('100%').height('100%').padding({ left: 16, right: 16 })
  }
}
