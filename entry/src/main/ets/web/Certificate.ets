import { webview } from '@kit.ArkWeb';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { cert } from '@kit.DeviceCertificateKit';

function formatTime(value: string): string {
  if (!/^(\d{12}|\d{14})Z$/.test(value)) {
    return value || '未知';
  }
  // ASN.1 UTCTime 的两位年份对应 1950 至 2049 年。
  if (value.length === 13) {
    value = (Number(value.slice(0, 2)) < 50 ? '20' : '19') + value;
  }
  return `${value.slice(0, 4)}-${value.slice(4, 6)}-${value.slice(6, 8)} ` +
    `${value.slice(8, 10)}:${value.slice(10, 12)}:${value.slice(12, 14)} UTC`;
}

async function fingerprint(leaf: cert.X509Cert): Promise<string> {
  try {
    const encoded = await leaf.getEncoded();
    if (encoded.encodingFormat !== cert.EncodingFormat.FORMAT_DER || encoded.data.length === 0) {
      return '无法获取 DER 格式证书';
    }
    const md = cryptoFramework.createMd('SHA256');
    await md.update({ data: encoded.data });
    const bytes = (await md.digest()).data;
    const hex: string[] = [];
    for (let i = 0; i < bytes.length; i++) {
      hex.push(bytes[i].toString(16).padStart(2, '0').toUpperCase());
    }
    return hex.join(':');
  } catch {
    return '暂时无法计算指纹';
  }
}

export async function certificateDetails(controller: webview.WebviewController): Promise<string> {
  try {
    const chain = await controller.getCertificate();
    if (chain.length === 0) {
      return '当前页面没有可用的证书，请确认已加载 HTTPS 页面。';
    }
    const leaf = chain[0];
    // API 12 返回以空字节结尾的 ASCII 颁发者名称。
    const name = leaf.getIssuerName().data;
    let issuer = '';
    for (let i = 0; i < name.length && name[i] !== 0; i++) {
      issuer += String.fromCharCode(name[i]);
    }
    const start = formatTime(leaf.getNotBeforeTime());
    const end = formatTime(leaf.getNotAfterTime());
    const digest = await fingerprint(leaf);
    return `颁发者：${issuer || '未知'}\n\n有效期：\n${start}\n至 ${end}\n\nSHA-256 指纹：\n${digest}`;
  } catch {
    return '无法读取当前页面的证书，请在页面加载完成后重试。';
  }
}
