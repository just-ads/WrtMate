import { Configuration, ConfigurationConstant, UIAbility } from '@kit.AbilityKit'
import { window } from '@kit.ArkUI'
import { resourceManager } from '@kit.LocalizationKit'
import { foreground } from '../Foreground'

export default class EntryAbility extends UIAbility {
  onForeground(): void {
    foreground.setAbility(true)
  }

  onBackground(): void {
    foreground.setAbility(false)
  }

  onWindowStageCreate(stage: window.WindowStage): void {
    this.updateStatusBar(stage, this.context.config)
    stage.loadContent('pages/Index')
  }

  onConfigurationUpdate(config: Configuration): void {
    if (this.context.windowStage) {
      this.updateStatusBar(this.context.windowStage, config)
    }
  }

  private async updateStatusBar(stage: window.WindowStage, config: Configuration): Promise<void> {
    try {
      const dark = config.colorMode === undefined || config.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET ?
        this.context.resourceManager.getConfigurationSync().colorMode === resourceManager.ColorMode.DARK :
        config.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK
      await stage.getMainWindowSync().setWindowSystemBarProperties({
        statusBarColor: '#00000000',
        statusBarContentColor: dark ? '#FFFFFF' : '#000000'
      })
    } catch (error) {
      console.warn(`无法更新状态栏配色：${error}`)
    }
  }
}
