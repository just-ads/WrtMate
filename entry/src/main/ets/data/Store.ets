import { common } from '@kit.AbilityKit'
import { preferences } from '@kit.ArkData'
import { cryptoFramework } from '@kit.CryptoArchitectureKit'
import { userAuth } from '@kit.UserAuthenticationKit'
import { AppState, emptyState } from '../model/Types'

const STORE = 'wrtshell'
const STATE_KEY = 'state.v1'
// Never serialize extra properties attached by an editor or an imported file.
export const TOPOLOGY_FIELDS: string[] = [
  'routers', 'id', 'name', 'lanHost', 'wanHost', 'autoDiscoverEnabled', 'services',
  'routerId', 'source', 'builtinType', 'iconKey', 'themeColor', 'lanUrl', 'wanUrl',
  'authType', 'pinned', 'sortOrder'
]
const STATE_FIELDS: string[] = TOPOLOGY_FIELDS.concat([
  'activeId', 'trustSelfSignedCert', 'confirmedWanHttpUrl', 'settings', 'biometric', 'discovery', 'mihomo',
  'lucky', 'timeout', 'preferLan', 'theme', 'fullscreen'
])

export async function loadState(ctx: common.UIAbilityContext): Promise<AppState> {
  const store = await preferences.getPreferences(ctx, { name: STORE })
  if (!await store.has(STATE_KEY)) {
    return emptyState()
  }
  const raw = await store.get(STATE_KEY, '')
  if (typeof raw !== 'string') {
    throw new Error('设置存储类型异常')
  }
  const state = JSON.parse(raw) as AppState
  if (!state || !Array.isArray(state.routers) || typeof state.activeId !== 'string' ||
    !state.settings || typeof state.settings.biometric !== 'boolean') {
    throw new Error('无法读取节点或启动锁设置')
  }
  return state
}

let pending: Promise<void> = Promise.resolve()

export async function saveState(ctx: common.UIAbilityContext, state: AppState): Promise<void> {
  // Capture the snapshot before yielding. A rejected save is reported to its
  // caller but must not prevent a later user action from being persisted.
  const raw = JSON.stringify(state, STATE_FIELDS)
  const persist = async (): Promise<void> => {
    const store = await preferences.getPreferences(ctx, { name: STORE })
    await store.put(STATE_KEY, raw)
    await store.flush()
  }
  pending = pending.then(persist, persist)
  return pending
}

const LEVEL = userAuth.AuthTrustLevel.ATL2

function available(type: userAuth.UserAuthType): boolean {
  try {
    userAuth.getAvailableStatus(type, LEVEL)
    return true
  } catch (error) {
    // Devices may support or have enrolled only one of the two modalities.
    return false
  }
}

export async function authenticate(): Promise<boolean> {
  const types = [userAuth.UserAuthType.FACE, userAuth.UserAuthType.FINGERPRINT].filter(available)
  if (!types.length) {
    return false
  }
  try {
    const params: userAuth.AuthParam = {
      challenge: cryptoFramework.createRandom().generateRandomSync(32).data,
      authType: types,
      authTrustLevel: LEVEL
    }
    const instance = userAuth.getUserAuthInstance(params, { title: '验证身份' })
    return await new Promise<boolean>((resolve, reject) => {
      const callback: userAuth.IAuthCallback = {
        onResult: (result: userAuth.UserAuthResult): void => {
          try {
            instance.off('result')
            resolve(result.result === userAuth.UserAuthResultCode.SUCCESS)
          } catch (error) {
            reject(error)
          }
        }
      }
      instance.on('result', callback)
      try {
        instance.start()
      } catch (error) {
        instance.off('result')
        reject(error)
      }
    })
  } catch (error) {
    // Cancellation, failure and unavailable system services all fail closed.
    return false
  }
}
