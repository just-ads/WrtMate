import { webview } from '@kit.ArkWeb'
import { LUCI_PATH, LuciSession, validCookie } from './LuciProtocol'

// All RFC 6265 paths that can cover the fixed LuCI login endpoint, shortest first.
const PATHS: string[] = ['/', '/cgi-bin', '/cgi-bin/', '/cgi-bin/luci', LUCI_PATH]

function cookies(origin: string, path: string): string[] {
  return webview.WebCookieManager.fetchCookieSync(origin + path, true).split(';')
    .map((pair: string) => pair.trim()).filter((pair: string) => /^sysauth(?:_https?)?=/.test(pair))
}

function attributes(origin: string, path: string): string {
  return `; Path=${path}; HttpOnly; SameSite=Strict${origin.startsWith('https:') ? '; Secure' : ''}`
}

export function clearLuciCookies(origin: string): void {
  // Incognito storage can be shared. Never clear the entire store or other services' cookies.
  const names = new Set<string>()
  for (const pair of cookies(origin, LUCI_PATH)) {
    names.add(pair.slice(0, pair.indexOf('=')))
  }
  for (const name of names) {
    for (const path of PATHS) {
      webview.WebCookieManager.configCookieSync(origin + LUCI_PATH,
        `${name}=; Max-Age=0${attributes(origin, path)}`, true)
    }
  }
  if (names.size && cookies(origin, LUCI_PATH).length) {
    throw new Error('无法清除旧 LuCI 会话 Cookie')
  }
}

export function startLuciWeb(origin: string, session?: LuciSession): void {
  clearLuciCookies(origin)
  if (!session) {
    return // Non-standard firmware: the user signs in on the page.
  }
  if (!validCookie(session, origin.startsWith('https:'))) {
    throw new Error('LuCI 会话 Cookie 无效')
  }
  const pair = `${session.name}=${session.sid}`
  webview.WebCookieManager.configCookieSync(origin + LUCI_PATH, pair + attributes(origin, session.path), true)
  if (!cookies(origin, LUCI_PATH).includes(pair)) {
    throw new Error('无法写入 LuCI 会话 Cookie')
  }
}

// Web-only login: ArkWeb returns name/value pairs, not Path. Do not broaden the
// observed scope or accept ambiguous cookies. Native use still requires server verification.
export function webLoginCookie(origin: string): LuciSession | undefined {
  const pairs = cookies(origin, LUCI_PATH)
  if (pairs.length !== 1) {
    return undefined
  }
  const pair = pairs[0]
  const path = PATHS.find((item: string) => cookies(origin, item).includes(pair))
  if (!path) {
    return undefined
  }
  const split = pair.indexOf('=')
  const cookie: LuciSession = { name: pair.slice(0, split), sid: pair.slice(split + 1), path, username: '', csrf: '' }
  return validCookie(cookie, origin.startsWith('https:')) ? cookie : undefined
}
