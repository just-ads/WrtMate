import { common } from '@kit.AbilityKit';
import { fileIo as fs, picker } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';

const MAX_BYTES = 1024 * 1024;
const CHUNK_BYTES = 64 * 1024;

export async function pickJson(ctx: common.UIAbilityContext): Promise<string | undefined> {
  const options = new picker.DocumentSelectOptions();
  options.maxSelectNumber = 1;
  options.selectMode = picker.DocumentSelectMode.FILE;
  options.fileSuffixFilters = ['.json'];
  const uris = await new picker.DocumentViewPicker(ctx).select(options);
  if (uris.length === 0) {
    return undefined;
  }

  const file = await fs.open(uris[0], fs.OpenMode.READ_ONLY);
  try {
    const bytes = new Uint8Array(MAX_BYTES);
    const chunk = new ArrayBuffer(CHUNK_BYTES);
    let total = 0;
    while (true) {
      const count = await fs.read(file.fd, chunk, { length: Math.min(CHUNK_BYTES, MAX_BYTES - total + 1) });
      if (count === 0) {
        break;
      }
      if (total + count > MAX_BYTES) {
        throw new Error('JSON file exceeds 1 MiB');
      }
      bytes.set(new Uint8Array(chunk, 0, count), total);
      total += count;
    }
    return util.TextDecoder.create('utf-8', { fatal: true }).decodeToString(bytes.subarray(0, total));
  } finally {
    await fs.close(file);
  }
}

export async function writeJson(ctx: common.UIAbilityContext, text: string): Promise<boolean> {
  const bytes = util.TextEncoder.create('utf-8').encodeInto(text);
  if (bytes.byteLength > MAX_BYTES) {
    throw new Error('JSON file exceeds 1 MiB');
  }
  const options = new picker.DocumentSaveOptions();
  options.newFileNames = ['openwrt.json'];
  options.fileSuffixChoices = ['.json'];
  const uris = await new picker.DocumentViewPicker(ctx).save(options);
  if (uris.length === 0) {
    return false;
  }

  const file = await fs.open(uris[0], fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
  try {
    let total = 0;
    while (total < bytes.byteLength) {
      const chunk = bytes.slice(total, total + CHUNK_BYTES);
      const count = await fs.write(file.fd, chunk.buffer);
      if (count <= 0) {
        throw new Error('Failed to write JSON file');
      }
      total += count;
    }
    return true;
  } finally {
    await fs.close(file);
  }
}
