import { url } from '@kit.ArkTS'
import { webview, WebNetErrorList } from '@kit.ArkWeb'
import { rcp } from '@kit.RemoteCommunicationKit'
import { ScanSession } from '../network/ScanSession'
import { Credential, ServiceEndpoint } from '../model/Types'

export function targetUrl(service: ServiceEndpoint, channel: string): url.URL {
  const target = url.URL.parseURL(channel === 'lan' ? service.lanUrl : service.wanUrl)
  if (!target.hostname || target.username || target.password ||
    (target.protocol !== 'https:' && target.protocol !== 'http:')) {
    throw new Error('无效的服务地址')
  }
  if ((service.builtinType === 'luci' || service.authType === 'luci_form') &&
    (!target.pathname || target.pathname === '/')) {
    target.pathname = '/cgi-bin/luci/'
  }
  return target
}

export function sameOrigin(origin: string, value: string): boolean {
  if (!origin || !/^https?:\/\//i.test(value) || /[\\\s\x00-\x1f]/.test(value)) {
    return false
  }
  try {
    const actual = url.URL.parseURL(value)
    return !actual.username && !actual.password && actual.origin === origin
  } catch {
    return false // Unsupported or malformed URLs are never navigation or credential targets.
  }
}

// The Basic challenge exposes only a host, not a trustworthy URL. Also restrict HTTP(S)
// subrequests so another port on the same router cannot initiate a challenge.
export function restrictRequests(controller: webview.WebviewController, origin: string): void {
  const guard = new webview.WebSchemeHandler()
  guard.onRequestStart((request, handler) => {
    if (sameOrigin(origin, request.getRequestUrl())) {
      return false
    }
    handler.didFail(WebNetErrorList.ERR_BLOCKED_BY_CLIENT)
    return true
  })
  controller.setWebSchemeHandler('http', guard)
  controller.setWebSchemeHandler('https', guard)
}

// NetworkKit.http cannot disable 307/308 POST replay until API 23. RCP supports
// disabling redirects on API 12 and still returns the first response's Set-Cookie.
export async function prelogin(target: url.URL, credential: Credential, active: () => boolean,
  requests: ScanSession): Promise<string> {
  if (requests.cancelled || !active()) {
    return target.href
  }
  const session = rcp.createSession({
    headers: { 'content-type': 'application/x-www-form-urlencoded' },
    requestConfiguration: { transfer: { autoRedirect: false, timeout: { connectMs: 1800, transferMs: 3500 } } }
  })
  const abort = (): void => { session.cancel() }
  requests.track(abort)
  try {
    const body = `luci_username=${encodeURIComponent(credential.username)}` +
      `&luci_password=${encodeURIComponent(credential.password)}`
    const response = await session.post(target.href, body)
    if (!active() || response.statusCode >= 400) {
      return target.href
    }
    const location = response.headers.location
    let page = target.href
    if (response.statusCode >= 300 && location) {
      const next = url.URL.parseURL(location, target).href
      if (!sameOrigin(target.origin, next)) {
        return target.href
      }
      page = next // Only a new GET is allowed, never forward the form body.
    }
    const headers = response.headers['set-cookie'] ?? response.headers['Set-Cookie']
    const cookies = typeof headers === 'string' ? [headers] : headers ?? []
    const secure = target.protocol === 'https:'
    for (const cookie of cookies) {
      const match = /^\s*(sysauth_https?)=([a-zA-Z0-9._~-]+)(?:;|$)/.exec(cookie)
      if (!match || match[1] !== (secure ? 'sysauth_https' : 'sysauth_http')) {
        continue
      }
      // Scope the session to this host; never copy Domain or extend its lifetime.
      const path = /;\s*path=(\/[^;\s]*)/i.exec(cookie)
      const scope = path ? path[1] : target.pathname
      webview.WebCookieManager.configCookieSync(target.href,
        `${match[1]}=${match[2]}; Path=${scope}; HttpOnly; SameSite=Strict${secure ? '; Secure' : ''}`)
    }
    return page
  } finally {
    requests.untrack(abort)
    session.close()
  }
}

// Expire only cookies visible at this endpoint, not the global ArkWeb cookie jar.
export function clearSiteCookies(target: url.URL): void {
  const cookies = webview.WebCookieManager.fetchCookieSync(target.href)
  const names = cookies.split(';').map((pair: string) => pair.trim().split('=')[0])
  const paths = new Set<string>(['/', target.pathname])
  for (let i = 1; i < target.pathname.length; i++) {
    if (target.pathname[i] === '/') {
      paths.add(target.pathname.slice(0, i))
      paths.add(target.pathname.slice(0, i + 1))
    }
  }
  const secure = target.protocol === 'https:' ? '; Secure' : ''
  for (const name of names) {
    if (name && !/[\s;,]/.test(name)) {
      paths.forEach((path: string) => {
        webview.WebCookieManager.configCookieSync(target.href,
          `${name}=; Max-Age=0; Path=${path}; HttpOnly${secure}`)
      })
    }
  }
}

// Recheck the live document inside every script: navigation can race runJavaScript.
function guarded(origin: string, body: string): string {
  return `(() => {
    if (window !== window.top || location.origin !== ${JSON.stringify(origin)}) return false;
    ${body}
  })()`
}

const LUCI_FORM = `
  const user = document.querySelector('input[name="luci_username"]');
  const pass = document.querySelector('input[name="luci_password"][type="password"]');
  const form = user && user.form;
  if (!form || !pass || pass.form !== form || form.method !== 'post') return false;
  const action = new URL(form.action, location.href);
  if (action.origin !== location.origin || action.username || action.password) return false;`

const PASSWORD_FIELD = `
  const pass = document.querySelector('input[type="password"]:not([disabled])');
  if (!pass || !pass.getClientRects().length || document.querySelectorAll('input[type="password"]').length !== 1)
    return false;`

export function detectLogin(origin: string, luci: boolean): string {
  return guarded(origin, (luci ? LUCI_FORM : PASSWORD_FIELD) + 'return true;')
}

export function submitLogin(origin: string, luci: boolean, credential: Credential): string {
  const args = `${JSON.stringify(credential.username)},${JSON.stringify(credential.password)}`
  if (luci) {
    // Preserve hidden fields but disallow browser replay of the password on a redirect.
    return guarded(origin, LUCI_FORM + `
      const values = new URLSearchParams(new FormData(form));
      values.set('luci_username', ${JSON.stringify(credential.username)});
      values.set('luci_password', ${JSON.stringify(credential.password)});
      fetch(action.href, {method:'POST',body:values,mode:'same-origin',credentials:'same-origin',
        redirect:'manual',cache:'no-store'}).then(() => location.replace(location.href))
        .catch(() => location.replace(location.href));
      return true;`)
  }
  if (credential.customLoginJs.trim()) {
    // Only after explicit per-session consent. Treat script source and arguments as
    // separate data so the script cannot break out of the origin/form guard.
    return guarded(origin, PASSWORD_FIELD + `
      const login = new Function('username','password',${JSON.stringify(credential.customLoginJs)});
      login(${args});
      return true;`)
  }
  // Lucky's SPA listens for native input events, rather than plain value assignment.
  return guarded(origin, PASSWORD_FIELD + `
    const form = pass.form;
    const scope = form || document;
    const user = scope.querySelector('input[autocomplete="username"],input[name="username"],input[type="text"]');
    const button = Array.from(scope.querySelectorAll('button')).find(b => /^(登录|登錄|login|signin)$/i.test(b.innerText.replace(/\\s+/g,'')));
    if (!user || !button || (form && new URL(form.action,location.href).origin !== location.origin)) return false;
    const set = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype,'value').set;
    const fill = (el,v) => { set.call(el,v); el.dispatchEvent(new Event('input',{bubbles:true})); };
    ((u,p) => {fill(user,u); fill(pass,p);})(${args});
    if (form) form.addEventListener('submit',e => e.preventDefault(),{once:true});
    button.click();
    return true;`)
}

function setupFragment(secret: string): string {
  return `
    const setup = new URL(location.href);
    const params = new URLSearchParams({hostname:location.hostname,
      port:location.port || (location.protocol === 'https:' ? '443' : '80'),
      protocol:location.protocol.slice(0,-1),secret:${JSON.stringify(secret)}});
    setup.hash = '/setup?' + params.toString();
    history.replaceState(history.state,'',setup.href);`
}

// Zashboard reads the fragment on setup component creation, MetaCubeXD on mount.
// Only the marked initial top-level document may receive this one navigation's setup.
export function dashboardSetup(origin: string, launch: string, secret: string): string {
  return guarded(origin, `
    if (location.href !== ${JSON.stringify(launch)}) return false;
    ${setupFragment(secret)}
    const clean = () => {
      if (location.href === setup.href) history.replaceState(history.state,'',location.pathname + '#/setup');
    };
    window.addEventListener('load', () => setTimeout(clean, 1000), {once:true});
    window.addEventListener('pagehide', clean, {once:true});
    return true;`)
}

export function tokenSetup(origin: string, secret: string): string {
  return guarded(origin, `
    const previous = location.href;
    ${setupFragment(secret)}
    dispatchEvent(new HashChangeEvent('hashchange',{oldURL:previous,newURL:setup.href}));
    setTimeout(() => {
      if (location.href === setup.href) history.replaceState(history.state,'',previous);
    },1000);
    return true;`)
}

export function narrowTables(origin: string): string {
  return guarded(origin, `
    if (document.head && !document.getElementById('wrt-mobile-tables')) {
      const style = document.createElement('style'); style.id='wrt-mobile-tables';
      style.textContent = '@media(max-width:600px){.cbi-section,.table-wrapper,.cbi-section-table{max-width:100%;overflow-x:auto}}';
      document.head.appendChild(style);
    }
    return true;`)
}
