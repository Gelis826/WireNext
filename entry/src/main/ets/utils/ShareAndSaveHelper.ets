import { common } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { photoAccessHelper } from '@kit.MediaLibraryKit';
import { pasteboard } from '@kit.BasicServicesKit';
import { uniformTypeDescriptor as utd } from '@kit.ArkData';
import { harmonyShare, systemShare } from '@kit.ShareKit';
import { util } from '@kit.ArkTS';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN: number = 0x2026;
const TAG: string = 'ShareSave';

export async function base64ToArrayBuffer(b64: string): Promise<ArrayBuffer> {
  const helper = new util.Base64Helper();
  const u8 = await helper.decode(b64);
  const copy = new Uint8Array(u8.byteLength);
  copy.set(u8);
  return copy.buffer;
}

/**
 * Reads plain-text WireGuard config from system clipboard.
 * MUST only be called inside a verified `PasteButton` onClick handler
 * with `PasteButtonOnClickResult.SUCCESS`.
 */
export async function readClipboardConfText(): Promise<string> {
  const board = pasteboard.getSystemPasteboard();
  const data = await board.getData();
  const text = (data.getPrimaryText() ?? '').trim();
  return text;
}

/**
 * Writes text (e.g., redacted diagnostic logs or GitHub URL) to clipboard.
 */
export async function writeClipboardText(text: string): Promise<void> {
  const board = pasteboard.getSystemPasteboard();
  const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
  await board.setData(data);
}

/**
 * Persists PNG bytes to the system photo album via zero-permission MediaAssetChangeRequest.
 * MUST only be called inside a verified `SaveButton` onClick handler
 * with `SaveButtonOnClickResult.SUCCESS`.
 */
export async function savePngBytesToGallery(
  context: common.UIAbilityContext,
  pngBytes: ArrayBuffer,
  baseName: string
): Promise<void> {
  const safeName = baseName.replace(/[^\w\u4e00-\u9fa5\-]/g, '_') || 'wirenext_qr';
  const tempPath = `${context.cacheDir}/${safeName}_${Date.now()}.png`;
  const file = await fs.open(tempPath, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
  try {
    await fs.write(file.fd, pngBytes, { offset: 0, length: pngBytes.byteLength });
    await fs.fsync(file.fd);
  } finally {
    await fs.close(file);
  }

  try {
    const phAccess = photoAccessHelper.getPhotoAccessHelper(context);
    const assetChangeReq = photoAccessHelper.MediaAssetChangeRequest.createImageAssetRequest(context, tempPath);
    await phAccess.applyChanges(assetChangeReq);
    hilog.info(DOMAIN, TAG, 'Saved QR PNG to gallery successfully');
  } finally {
    try {
      await fs.unlink(tempPath);
    } catch (_) {}
  }
}

/**
 * Removes leftover plaintext `.conf` temporary share files from `context.cacheDir`.
 * When `includeOcTemp` is true (cold start with no active VPN session), also
 * scrubs and deletes stale OpenConnect `oc_*.key` / `oc_*.crt` files left by crashes.
 */
export async function cleanupCachedConfFiles(context: common.Context, includeOcTemp: boolean = false): Promise<void> {
  const cacheDir = context.cacheDir;
  if (!cacheDir) {
    return;
  }
  try {
    const names = await fs.listFile(cacheDir);
    for (const name of names) {
      const lower = name.toLowerCase();
      const isConf = lower.endsWith('.conf');
      const isOcTemp = includeOcTemp && lower.startsWith('oc_') && (lower.endsWith('.key') || lower.endsWith('.crt'));
      if (isConf || isOcTemp) {
        try {
          await fs.unlink(`${cacheDir}/${name}`);
        } catch (_) {}
      }
    }
  } catch (err) {
    hilog.debug(DOMAIN, TAG, 'cleanupCachedConfFiles skipped: %{public}s', JSON.stringify(err));
  }
}

/**
 * Shares a WireGuard `.conf` payload via HarmonyOS Share Kit system panel.
 * Caller MUST obtain explicit user confirmation before invoking (contains plaintext PrivateKey/PSK).
 */
export async function shareConfViaSystemShare(
  context: common.UIAbilityContext,
  tunnelName: string,
  confText: string
): Promise<boolean> {
  const safeName = tunnelName.replace(/[^\w\u4e00-\u9fa5\-]/g, '_') || 'wirenext';
  const tempPath = `${context.cacheDir}/${safeName}_${Date.now()}.conf`;
  const bytes = util.TextEncoder.create().encodeInto(confText);
  const file = await fs.open(tempPath, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
  try {
    await fs.write(file.fd, bytes.buffer as ArrayBuffer, { offset: bytes.byteOffset, length: bytes.byteLength });
    await fs.fsync(file.fd);
  } finally {
    await fs.close(file);
  }

  let controller: systemShare.ShareController | null = null;
  const cleanupTemp = (): void => {
    fs.unlink(tempPath).catch(() => {});
  };
  const onDismiss = (): void => {
    if (controller) {
      try {
        controller.off('dismiss', onDismiss);
      } catch (_) {}
    }
    cleanupTemp();
  };

  try {
    const uri = `file://${tempPath}`;
    const sharedData = new systemShare.SharedData({
      utd: utd.UniformDataType.FILE_URI,
      uri: uri,
      title: `${safeName}.conf`,
      description: '隧道配置文件',
    });
    controller = new systemShare.ShareController(sharedData);
    controller.on('dismiss', onDismiss);
    await controller.show(context, {
      selectionMode: systemShare.SelectionMode.SINGLE,
      previewMode: systemShare.SharePreviewMode.DETAIL,
    });
    return true;
  } catch (err) {
    if (controller) {
      try {
        controller.off('dismiss', onDismiss);
      } catch (_) {}
    }
    cleanupTemp();
    hilog.warn(DOMAIN, TAG, 'systemShare unavailable: %{public}s', JSON.stringify(err));
    return false;
  }
}

let knockCallback: ((target: harmonyShare.SharableTarget) => void) | null = null;

/**
 * Registers HarmonyShare "碰一碰分享" listener while on shareable Detail/QR views.
 * Strictly capability-gated and never throws on emulators/2in1/unsupported hardware.
 */
export function registerKnockShare(
  context: common.UIAbilityContext,
  tunnelName: string,
  getConfText: () => Promise<string>
): boolean {
  unregisterKnockShare();
  try {
    if (!canIUse('SystemCapability.Collaboration.HarmonyShare')) {
      return false;
    }
    const cb = (target: harmonyShare.SharableTarget): void => {
      getConfText().then(async (confText: string) => {
        const safeName = tunnelName.replace(/[^\w\u4e00-\u9fa5\-]/g, '_') || 'wirenext';
        const tempPath = `${context.cacheDir}/${safeName}_${Date.now()}_knock.conf`;
        const bytes = util.TextEncoder.create().encodeInto(confText);
        const file = await fs.open(tempPath, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
        try {
          await fs.write(file.fd, bytes.buffer as ArrayBuffer, { offset: bytes.byteOffset, length: bytes.byteLength });
          await fs.fsync(file.fd);
        } finally {
          await fs.close(file);
        }
        try {
          const sharedData = new systemShare.SharedData({
            utd: utd.UniformDataType.FILE_URI,
            uri: `file://${tempPath}`,
            title: `${safeName}.conf`,
            description: '隧道配置文件',
          });
          target.share(sharedData);
        } catch (shareErr) {
          fs.unlink(tempPath).catch(() => {});
          throw shareErr instanceof Error ? shareErr : new Error(JSON.stringify(shareErr));
        }
      }).catch((e: Error) => {
        hilog.warn(DOMAIN, TAG, 'knockShare send failed: %{public}s', e.message);
      });
    };
    harmonyShare.on('knockShare', cb);
    knockCallback = cb;
    hilog.info(DOMAIN, TAG, 'Registered knockShare listener');
    return true;
  } catch (err) {
    hilog.debug(DOMAIN, TAG, 'knockShare unsupported on this device: %{public}s', JSON.stringify(err));
    return false;
  }
}

export function unregisterKnockShare(): void {
  if (!knockCallback) {
    return;
  }
  try {
    harmonyShare.off('knockShare', knockCallback);
    hilog.info(DOMAIN, TAG, 'Unregistered knockShare listener');
  } catch (_) {}
  knockCallback = null;
}
