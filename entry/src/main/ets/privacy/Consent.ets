import { common } from '@kit.AbilityKit'
import { privacyManager } from '@kit.AppGalleryKit'
import { url } from '@kit.ArkTS'
import { deviceInfo } from '@kit.BasicServicesKit'

export function readConsent(): boolean {
  const results = privacyManager.getAppPrivacyResult()
  return results.some(item => item.type === privacyManager.AppPrivacyType.PRIVACY_AGREEMENT) &&
    results.every(item => item.result === privacyManager.AppPrivacyResultType.FULL_MODE_AGREED)
}

export function policyUrl(): string {
  const info = privacyManager.getAppPrivacyMgmtInfo()
  if (info.type !== privacyManager.AppPrivacyMgmtType.FULL_MODE) {
    throw new Error('应用未启用华为完整模式隐私托管')
  }
  const link = info.privacyInfo.find(item => item.type === privacyManager.AppPrivacyLinkType.PRIVACY_STATEMENT_LINK)
  if (!link || !link.url) {
    throw new Error('华为隐私托管未配置隐私声明链接')
  }
  const value = url.URL.parseURL(link.url)
  if (value.protocol !== 'https:' || !value.hostname || value.username || value.password || value.port === '0') {
    throw new Error('隐私声明链接必须是不含凭据的有效 HTTPS 地址')
  }
  return link.url
}

export function revokeConsent(): void {
  privacyManager.disableService()
}

export async function requestConsent(context: common.UIAbilityContext): Promise<void> {
  if (deviceInfo.sdkApiVersion >= 14) {
    await privacyManager.requestAppPrivacyConsent(context)
  } else {
    throw new Error('请求隐私授权需要 HarmonyOS API 14 或更高版本')
  }
}
