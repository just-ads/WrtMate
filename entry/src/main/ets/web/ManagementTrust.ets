import { url, util } from '@kit.ArkTS'
import { asset } from '@kit.AssetStoreKit'
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit'
import { cryptoFramework } from '@kit.CryptoArchitectureKit'
import { cert } from '@kit.DeviceCertificateKit'
import { networkSecurity } from '@kit.NetworkKit'
import { rcp } from '@kit.RemoteCommunicationKit'
import { sameOrigin } from './AuthEngine'
import { LUCI_PATH } from './LuciProtocol'

export interface PinInfo {
  origin: string
  issuer: string
  validFrom: string
  validTo: string
  fingerprint: string
  previous: string
}

const revisions = new Map<string, number>()
const SELF_SIGNED_LEAF = 2305018
const RCP_PEER_CERTIFICATE_ERROR = 1007900060

function encode(value: string): Uint8Array {
  return util.TextEncoder.create().encodeInto(value)
}

function text(data: Uint8Array): string {
  return util.TextDecoder.create().decodeToString(data).replace(/\x00$/, '')
}

function digest(data: Uint8Array): Uint8Array {
  const md = cryptoFramework.createMd('SHA256')
  md.updateSync({ data })
  return md.digestSync().data
}

function fingerprint(bytes: Uint8Array): string {
  if (bytes.length !== 32) {
    throw new Error('证书指纹格式错误')
  }
  const parts: string[] = []
  for (let i = 0; i < bytes.length; i++) {
    parts.push(bytes[i].toString(16).padStart(2, '0'))
  }
  return parts.join(':').toUpperCase()
}

function group(nodeId: string): asset.AssetMap {
  if (!nodeId) {
    throw new Error('缺少管理节点')
  }
  const query: asset.AssetMap = new Map<asset.Tag, asset.Value>()
  query.set(asset.Tag.DATA_LABEL_CRITICAL_1, digest(encode(`wrtmate.management:${nodeId}`)))
  return query
}

function record(nodeId: string, key: string): asset.AssetMap {
  const query = group(nodeId)
  query.set(asset.Tag.ALIAS, digest(encode(key)))
  return query
}

async function readPin(nodeId: string, key: string): Promise<string> {
  const query = record(nodeId, key)
  query.set(asset.Tag.RETURN_TYPE, asset.ReturnType.ALL)
  try {
    const rows = await asset.query(query)
    if (!rows.length) {
      return ''
    }
    const value = rows[0].get(asset.Tag.SECRET)
    if (rows.length !== 1 || !(value instanceof Uint8Array)) {
      throw new Error('证书信任记录损坏')
    }
    return fingerprint(value)
  } catch (error) {
    if ((error as BusinessError).code === asset.ErrorCode.NOT_FOUND) {
      return ''
    }
    throw error as Error
  }
}

// A deletion invalidates both pending confirmations and previously issued callbacks.
export async function clearManagementTrust(nodeId: string): Promise<void> {
  const query = group(nodeId)
  const key = `node:${nodeId}`
  revisions.set(key, (revisions.get(key) ?? 0) + 1)
  try {
    asset.removeSync(query)
  } catch (error) {
    if ((error as BusinessError).code !== asset.ErrorCode.NOT_FOUND) {
      throw error as Error
    }
  }
}

function hostName(value: string): string {
  return value.toLowerCase().replace(/^\[|\]$/g, '')
}

// URL.hostname has already canonicalized IP literals, including IPv4 embedded in IPv6.
function addressBytes(host: string): Uint8Array | undefined {
  if (/^[0-9.]+$/.test(host)) {
    const parts = host.split('.')
    if (parts.length !== 4 || parts.some((p: string) => !p || Number(p) > 255 || String(Number(p)) !== p)) {
      throw new Error('无效的 IPv4 地址')
    }
    return new Uint8Array(parts.map((p: string) => Number(p)))
  }
  if (!host.includes(':')) {
    return undefined
  }
  const sides = host.split('::')
  const left = sides[0] ? sides[0].split(':') : []
  const right = sides[1] ? sides[1].split(':') : []
  const gap = 8 - left.length - right.length
  if (sides.length > 2 || (sides.length === 2 ? gap < 1 : gap !== 0)) {
    throw new Error('无效的 IPv6 地址')
  }
  const words = left.concat(new Array<string>(gap).fill('0'), right)
  const bytes = new Uint8Array(16)
  words.forEach((word: string, i: number) => {
    if (!/^[0-9a-f]{1,4}$/.test(word)) {
      throw new Error('无效的 IPv6 地址')
    }
    const value = parseInt(word, 16)
    bytes[2 * i] = value >> 8
    bytes[2 * i + 1] = value & 255
  })
  return bytes
}

// match() requires DER GeneralName, including the context-specific tag and length.
// Never treat a numeric dNSName, a CN or a URI as an iPAddress SAN.
function matchesSan(leaf: cert.X509Cert, host: string): boolean {
  const ip = addressBytes(host)
  if (ip) {
    const name = new Uint8Array(2 + ip.length)
    name.set([0x87, ip.length])
    name.set(ip, 2)
    return leaf.match({ matchAllSubjectAltNames: false,
      subjectAlternativeNames: [{ type: cert.GeneralNameType.GENERAL_NAME_TYPE_IP_ADDRESS, name }] })
  }
  const labels = host.split('.')
  if (host.length > 253 || labels.some((s: string) => !/^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(s))) {
    return false
  }
  const wildcard = labels.length >= 3 ? `*.${labels.slice(1).join('.')}` : ''
  return leaf.getSubjectAltNames().data.some((raw: Uint8Array) => {
    const dns = text(raw)
    if (!dns || (dns.toLowerCase() !== host && dns.toLowerCase() !== wildcard)) {
      return false
    }
    const bytes = encode(dns)
    const header = bytes.length < 128 ? [0x82, bytes.length] : [0x82, 0x81, bytes.length]
    const name = new Uint8Array(header.length + bytes.length)
    name.set(header)
    name.set(bytes, header.length)
    return leaf.match({ matchAllSubjectAltNames: false,
      subjectAlternativeNames: [{ type: cert.GeneralNameType.GENERAL_NAME_TYPE_DNS_NAME, name }] })
  })
}

function checkServerLeaf(leaf: cert.X509Cert, host: string): void {
  const now = new Date().toISOString().slice(0, 19).replace(/[-:T]/g, '') + 'Z'
  leaf.checkValidityWithDate(now)
  const extensions = leaf.getExtensionsObject()
  const oids = extensions.getOidList(cert.ExtensionOidType.EXTENSION_OID_TYPE_ALL).data.map(text)
  if (extensions.hasUnsupportedCriticalExtension() || (oids.includes('2.5.29.19') && extensions.checkCA() !== -1) ||
    (oids.includes('2.5.29.37') && !leaf.getExtKeyUsage().data.map(text).includes('1.3.6.1.5.5.7.3.1'))) {
    throw new Error('证书不是有效的服务器叶证书')
  }
  if (oids.includes('2.5.29.15')) {
    const usage = leaf.getKeyUsage().data
    if (usage[5] || (!usage[0] && !usage[2] && !usage[4])) {
      throw new Error('服务器证书密钥用途不符')
    }
  }
  if (!matchesSan(leaf, host)) {
    throw new Error('证书与管理主机不匹配')
  }
}

function selfIssued(leaf: cert.X509Cert): boolean {
  const issuer = leaf.getIssuerX500DistinguishedName().getEncoded().data
  const subject = leaf.getSubjectX500DistinguishedName().getEncoded().data
  return issuer.length > 0 && issuer.length === subject.length && issuer.every((b: number, i: number) => b === subject[i])
}

async function checkSelfSigned(leaf: cert.X509Cert, der: Uint8Array): Promise<void> {
  const oid = leaf.getSignatureAlgOid()
  const rsa = /^1\.2\.840\.113549\.1\.1\.(11|12|13)$/.test(oid)
  if (!rsa && !/^1\.2\.840\.10045\.4\.3\.[234]$/.test(oid)) {
    throw new Error('不支持此自签名证书签名算法')
  }
  const pub = leaf.getPublicKey()
  const key = cryptoFramework.createAsyKeyGenerator(rsa ? 'RSA' : 'ECC').convertKeySync(pub.getEncoded(), null).pubKey
  const size = key.getAsyKeySpec(rsa ? cryptoFramework.AsyKeySpecItem.RSA_N_BN : cryptoFramework.AsyKeySpecItem.ECC_N_BN)
  if (typeof size !== 'bigint' || size.toString(2).length < (rsa ? 2048 : 256)) {
    throw new Error('自签名证书密钥强度不足')
  }
  await leaf.verify(pub)
  const blob: networkSecurity.CertBlob = { type: networkSecurity.CertType.CERT_TYPE_DER, data: der.slice().buffer }
  let status: number
  try {
    status = await networkSecurity.certVerification(blob)
  } catch (error) {
    if ((error as BusinessError).code !== SELF_SIGNED_LEAF) {
      throw error as Error
    }
    status = SELF_SIGNED_LEAF
  }
  // Re-run validation with only this exact leaf as anchor. No other error is eligible.
  if (status !== SELF_SIGNED_LEAF || await networkSecurity.certVerification(blob, blob) !== 0) {
    throw new Error('证书未通过自签名校验')
  }
}

function displayDate(value: string): string {
  const date = value.length === 13 ? (Number(value.slice(0, 2)) >= 50 ? '19' : '20') + value : value
  return date.replace(/^(\d{4})(\d{2})(\d{2})(\d{2})(\d{2})(\d{2})Z$/, '$1-$2-$3 $4:$5:$6 UTC')
}

export class ManagementTrust {
  private readonly nodeId: string
  private readonly origin: string
  private readonly host: string
  private readonly lan: boolean
  private readonly key: string
  private readonly nodeRevision: number
  private revision: number
  private attempt: number = 0
  private approved: string | undefined = undefined
  private pending: string = ''
  private previous: string = ''
  private probing?: rcp.Session

  constructor(nodeId: string, origin: string, lan: boolean, confirmedWanHttpOrigin: string = '') {
    const target = url.URL.parseURL(origin)
    if (!nodeId || target.origin !== origin || !target.hostname || target.username || target.password ||
      target.port === '0' || (target.protocol !== 'https:' &&
      !(target.protocol === 'http:' && (lan || confirmedWanHttpOrigin === origin)))) {
      throw new Error('管理地址无效或未确认公网 HTTP 风险')
    }
    this.nodeId = nodeId
    this.origin = origin
    this.host = hostName(target.hostname)
    this.lan = lan
    this.key = `wrtmate.management:${nodeId.length}:${nodeId}:${origin}`
    this.nodeRevision = revisions.get(`node:${nodeId}`) ?? 0
    this.revision = revisions.get(this.key) ?? 0
  }

  private check(attempt: number): void {
    if (attempt !== this.attempt || this.nodeRevision !== (revisions.get(`node:${this.nodeId}`) ?? 0) ||
      this.revision !== (revisions.get(this.key) ?? 0)) {
      throw new Error('证书核验已失效，请重新连接')
    }
  }

  cancel(): void {
    this.attempt++
    this.approved = undefined
    this.pending = ''
    this.probing?.cancel()
  }

  private async probe(security: rcp.SecurityConfiguration): Promise<void> {
    const session = rcp.createSession({ requestConfiguration: {
      transfer: { autoRedirect: false, timeout: { connectMs: 5000, transferMs: 8000 } }, security
    } })
    this.probing = session
    try {
      await session.head(this.origin + LUCI_PATH)
    } finally {
      if (this.probing === session) {
        this.probing = undefined
      }
      session.close()
    }
  }

  private async inspect(context: rcp.ValidationContext): Promise<PinInfo> {
    if (hostName(context.host) !== this.host || !context.x509Certs.length ||
      context.x509Certs.length !== context.pemCerts.length) {
      throw new Error('证书连接目标或证书链异常')
    }
    const leaf = context.x509Certs[0]
    checkServerLeaf(leaf, this.host)
    const encoded = await leaf.getEncoded()
    if (encoded.encodingFormat !== cert.EncodingFormat.FORMAT_DER) {
      throw new Error('无法读取证书指纹')
    }
    if (selfIssued(leaf)) {
      if (!this.lan || context.x509Certs.length !== 1) {
        throw new Error('仅允许核验内网自签名叶证书')
      }
      await checkSelfSigned(leaf, encoded.data)
    } else if (this.previous && context.x509Certs.length === 1) {
      const blob: networkSecurity.CertBlob = {
        type: networkSecurity.CertType.CERT_TYPE_DER, data: encoded.data.slice().buffer
      }
      if (await networkSecurity.certVerification(blob) !== 0) {
        throw new Error('替换证书不受系统信任')
      }
    } else if (this.previous && deviceInfo.sdkApiVersion >= 20) {
      // A replacement chain must still be system trusted, never anchored at a peer-supplied CA.
      await cert.createX509CertChain(context.x509Certs).validate({ trustAnchors: [], trustSystemCa: true })
    } else {
      throw new Error('无法核验管理证书链')
    }
    return { origin: this.origin, issuer: text(leaf.getIssuerName().data), validFrom: displayDate(leaf.getNotBeforeTime()),
      validTo: displayDate(leaf.getNotAfterTime()), fingerprint: fingerprint(digest(encoded.data)), previous: this.previous }
  }

  private async inspectProbe(attempt: number, expected: string): Promise<PinInfo> {
    let seen: PinInfo | undefined = undefined
    let failure: Error | undefined = undefined
    const validate: rcp.ValidationCallback = async (context: rcp.ValidationContext): Promise<boolean> => {
      try {
        const info = await this.inspect(context)
        this.check(attempt)
        if ((expected && expected !== info.fingerprint) || (seen && seen.fingerprint !== info.fingerprint)) {
          throw new Error('证书指纹再次变化，请重新核验')
        }
        seen = info
        return true
      } catch (error) {
        failure = error as Error
        return false
      }
    }
    try {
      await this.probe({ remoteValidation: validate })
    } catch (error) {
      throw failure ?? (error as Error)
    }
    this.check(attempt)
    if (failure || !seen) {
      throw failure ?? new Error('未取得实际连接证书')
    }
    return seen
  }

  async prepare(): Promise<PinInfo | undefined> {
    this.cancel()
    const attempt = this.attempt
    this.check(attempt)
    if (this.origin.startsWith('http:')) {
      this.approved = ''
      return undefined
    }
    const previous = await readPin(this.nodeId, this.key)
    this.check(attempt)
    this.previous = previous
    if (!previous || !this.lan) {
      try {
        await this.probe({ remoteValidation: 'system' })
        this.check(attempt)
        if (!previous) {
          this.approved = ''
          return undefined
        }
      } catch (error) {
        if (!this.lan || (error as BusinessError).code !== RCP_PEER_CERTIFICATE_ERROR) {
          throw error as Error
        }
        this.check(attempt)
      }
    }
    const info = await this.inspectProbe(attempt, '')
    this.check(attempt)
    if (info.fingerprint === previous) {
      this.approved = previous
      return undefined
    }
    this.pending = info.fingerprint
    return info
  }

  async accept(info: PinInfo): Promise<void> {
    const expected = this.pending
    if (!expected || info.origin !== this.origin || info.previous !== this.previous || info.fingerprint !== expected) {
      throw new Error('待核验证书不匹配')
    }
    this.pending = ''
    const attempt = this.attempt
    this.check(attempt)
    await this.inspectProbe(attempt, expected)
    this.check(attempt)
    // Keep the revision check and commit in one turn, so deletion cannot race an outstanding write.
    const attributes = record(this.nodeId, this.key)
    attributes.set(asset.Tag.SECRET, new Uint8Array(expected.split(':').map((s: string) => parseInt(s, 16))))
    attributes.set(asset.Tag.ACCESSIBILITY, asset.Accessibility.DEVICE_UNLOCKED)
    attributes.set(asset.Tag.CONFLICT_RESOLUTION, this.previous ? asset.ConflictResolution.OVERWRITE :
      asset.ConflictResolution.THROW_ERROR)
    asset.addSync(attributes)
    revisions.set(this.key, ++this.revision)
    this.previous = expected
    this.approved = expected
  }

  async allowWebCertificate(event: SslErrorEvent): Promise<boolean> {
    const attempt = this.attempt
    const expected = this.approved
    try {
      this.check(attempt)
      if (!this.lan || !expected || !this.origin.startsWith('https://') || event.isFatalError !== false ||
        event.error !== SslError.Untrusted || !sameOrigin(this.origin, event.url) ||
        (event.originalUrl && !sameOrigin(this.origin, event.originalUrl)) || deviceInfo.sdkApiVersion < 20) {
        return false
      }
      // Only the certificate from this ArkWeb handshake can authorize an exception.
      const chain = event.certChainData
      if (!chain || chain.length !== 1 || !chain[0].length) {
        return false
      }
      const der = chain[0].slice()
      if (fingerprint(digest(der)) !== expected) {
        return false
      }
      const leaf = await cert.createX509Cert({ encodingFormat: cert.EncodingFormat.FORMAT_DER, data: der })
      if (!selfIssued(leaf)) {
        return false
      }
      checkServerLeaf(leaf, this.host)
      await checkSelfSigned(leaf, der)
      this.check(attempt)
      return this.approved === expected
    } catch (error) {
      // Invalid DER, failed validation and revoked approvals all require cancellation.
      return false
    }
  }

  security(): rcp.SecurityConfiguration {
    const attempt = this.attempt
    this.check(attempt)
    const expected = this.approved
    if (expected === undefined) {
      throw new Error('尚未完成管理证书核验')
    }
    if (!expected) {
      return { remoteValidation: 'system' }
    }
    const validate: rcp.ValidationCallback = async (context: rcp.ValidationContext): Promise<boolean> => {
      try {
        this.check(attempt)
        const info = await this.inspect(context)
        this.check(attempt)
        return info.fingerprint === expected
      } catch (error) {
        // RCP reports a TLS validation failure. Never release the request on callback errors.
        return false
      }
    }
    return { remoteValidation: validate }
  }
}
