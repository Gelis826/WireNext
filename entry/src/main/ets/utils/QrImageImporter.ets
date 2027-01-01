import { common } from '@kit.AbilityKit';
import { fileIo as fs, picker } from '@kit.CoreFileKit';
import { photoAccessHelper } from '@kit.MediaLibraryKit';
import { detectBarcode, scanBarcode, scanCore } from '@kit.ScanKit';
import { image } from '@kit.ImageKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import wg from 'libwg.so';
import { DecodeQrResponse, TunnelProfileVM } from '../models/TunnelModels';

const DOMAIN: number = 0x2026;
const TAG: string = 'QrImgImport';
const MAX_IMAGE_BYTES: number = 20 * 1024 * 1024;
const MAX_PIXELMAP_SIDE: number = 1600;

export async function pickQrImageUri(context: common.UIAbilityContext): Promise<string> {
  // Primary: zero-permission system PhotoViewPicker (no READ_MEDIA required)
  try {
    const photoPicker = new photoAccessHelper.PhotoViewPicker();
    const opts = new photoAccessHelper.PhotoSelectOptions();
    opts.MIMEType = photoAccessHelper.PhotoViewMIMETypes.IMAGE_TYPE;
    opts.maxSelectNumber = 1;
    const res = await photoPicker.select(opts);
    if (!res || !res.photoUris || res.photoUris.length === 0) {
      return '';
    }
    return res.photoUris[0];
  } catch (err) {
    hilog.warn(DOMAIN, TAG, 'PhotoViewPicker unavailable, falling back to DocumentViewPicker: %{public}s',
      JSON.stringify(err));
  }

  // Fallback: zero-permission DocumentViewPicker filtered to image extensions
  const docPicker = new picker.DocumentViewPicker(context);
  const docOpts: picker.DocumentSelectOptions = {
    maxSelectNumber: 1,
    fileSuffixFilters: [
      '二维码图片|.png,.jpg,.jpeg,.webp,.bmp',
      '所有文件 (*.*)|.*',
    ],
  };
  const uris = await docPicker.select(docOpts);
  if (!uris || uris.length === 0) {
    return '';
  }
  return uris[0];
}

async function readImageBytesAsync(uri: string): Promise<ArrayBuffer> {
  const file = await fs.open(uri, fs.OpenMode.READ_ONLY);
  try {
    const st = await fs.stat(file.fd);
    if (st.size <= 0 || st.size > MAX_IMAGE_BYTES) {
      throw new Error('图片大小无效（上限 20 MB）');
    }
    const buf = new ArrayBuffer(st.size);
    await fs.read(file.fd, buf, { offset: 0, length: st.size });
    return buf;
  } finally {
    await fs.close(file);
  }
}

async function tryScanKitDecode(uri: string): Promise<string> {
  try {
    const inputImage: detectBarcode.InputImage = { uri: uri };
    const options: scanBarcode.ScanOptions = {
      scanTypes: [scanCore.ScanType.QR_CODE],
      enableMultiMode: false,
    };
    const results: Array<scanBarcode.ScanResult> = await detectBarcode.decode(inputImage, options);
    if (results && results.length > 0) {
      const value = (results[0].originalValue ?? '').trim();
      if (value.length > 0) {
        hilog.info(DOMAIN, TAG, 'QR decoded via ScanKit detectBarcode (len=%{public}d)', value.length);
        return value;
      }
    }
  } catch (err) {
    hilog.info(DOMAIN, TAG, 'ScanKit detectBarcode unavailable, using offline Rust decoder: %{public}s',
      JSON.stringify(err));
  }
  return '';
}

async function tryImageKitRgbaFallback(imageBytes: ArrayBuffer): Promise<string> {
  let imageSource: image.ImageSource | null = null;
  let pixelMap: image.PixelMap | null = null;
  try {
    imageSource = image.createImageSource(imageBytes);
    const info = await imageSource.getImageInfo();
    const srcW = info.size.width;
    const srcH = info.size.height;
    if (srcW <= 0 || srcH <= 0) {
      return '';
    }
    let dstW = srcW;
    let dstH = srcH;
    const maxSide = Math.max(srcW, srcH);
    if (maxSide > MAX_PIXELMAP_SIDE) {
      const scale = MAX_PIXELMAP_SIDE / maxSide;
      dstW = Math.max(1, Math.round(srcW * scale));
      dstH = Math.max(1, Math.round(srcH * scale));
    }
    const decodingOptions: image.DecodingOptions = {
      desiredPixelFormat: image.PixelMapFormat.RGBA_8888,
      desiredSize: { width: dstW, height: dstH },
    };
    pixelMap = await imageSource.createPixelMap(decodingOptions);
    const pmInfo = await pixelMap.getImageInfo();
    const w = pmInfo.size.width;
    const h = pmInfo.size.height;
    const byteCount = pixelMap.getPixelBytesNumber();
    if (byteCount < w * h * 4) {
      return '';
    }
    const rgbaBuf = new ArrayBuffer(byteCount);
    await pixelMap.readPixelsToBuffer(rgbaBuf);
    const rawResp = await wg.decodeQrRgba(rgbaBuf, w, h);
    const parsed = JSON.parse(rawResp) as DecodeQrResponse;
    if (parsed.ok && parsed.text.trim().length > 0) {
      hilog.info(DOMAIN, TAG, 'QR decoded via ImageKit+Rust RGBA (len=%{public}d)', parsed.text.length);
      return parsed.text;
    }
    return '';
  } catch (err) {
    hilog.warn(DOMAIN, TAG, 'ImageKit RGBA fallback failed: %{public}s', JSON.stringify(err));
    return '';
  } finally {
    if (pixelMap !== null) {
      try {
        await pixelMap.release();
      } catch (_) {}
    }
    if (imageSource !== null) {
      try {
        await imageSource.release();
      } catch (_) {}
    }
  }
}

/**
 * Decodes QR content from an image URI:
 *  1) System ScanKit `detectBarcode.decode` (fast hardware-assisted path on phones)
 *  2) Offline pure-Rust PNG/JPEG decoder (`wg.decodeQrImage`, async worker thread)
 *  3) HarmonyOS ImageKit RGBA8888 -> offline Rust `wg.decodeQrRgba` (covers WebP/HEIC/etc.)
 * Never logs decoded QR content (it may contain WireGuard PrivateKey/PSK).
 */
export async function decodeQrFromImageUri(uri: string): Promise<string> {
  const fromScanKit = await tryScanKitDecode(uri);
  if (fromScanKit.length > 0) {
    return fromScanKit;
  }

  const bytes = await readImageBytesAsync(uri);
  const rawImgResp = await wg.decodeQrImage(bytes);
  const parsedImg = JSON.parse(rawImgResp) as DecodeQrResponse;
  if (parsedImg.ok && parsedImg.text.trim().length > 0) {
    hilog.info(DOMAIN, TAG, 'QR decoded via offline Rust decoder (len=%{public}d)', parsedImg.text.length);
    return parsedImg.text;
  }

  const fromRgba = await tryImageKitRgbaFallback(bytes);
  if (fromRgba.length > 0) {
    return fromRgba;
  }

  throw new Error(parsedImg.error || '未在图片中识别到有效二维码');
}

export function deriveQrTunnelName(uri: string, existingProfiles: TunnelProfileVM[]): string {
  const used = new Set<string>(existingProfiles.map((p) => p.name));
  const rawFile = decodeURIComponent(uri.split('/').pop() ?? '').trim();
  const base = rawFile.replace(/\.(png|jpe?g|webp|bmp|gif|heic)$/i, '').trim();
  const isGeneric =
    base.length === 0 ||
    /^[\d_\-]+$/.test(base) ||
    /^(img|image|photo|screenshot|uploaded_media|wg_qr|pxl|pic)[_\-\d]*$/i.test(base);

  if (!isGeneric) {
    if (!used.has(base)) {
      return base;
    }
    let idx = 2;
    while (used.has(`${base} ${idx}`)) {
      idx++;
    }
    return `${base} ${idx}`;
  }

  let n = existingProfiles.length + 1;
  while (used.has(`二维码隧道 ${n}`)) {
    n++;
  }
  return `二维码隧道 ${n}`;
}
