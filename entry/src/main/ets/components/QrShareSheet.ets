import { image } from '@kit.ImageKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import wg from 'libwg.so';
import { base64ToArrayBuffer } from '../utils/ShareAndSaveHelper';

const DOMAIN: number = 0x2026;
const TAG: string = 'QrShareSheet';

interface EncodeQrResp {
  ok: boolean;
  pngBase64: string;
  error: string;
}

@ComponentV2
export struct QrShareSheet {
  @Param tunnelName: string = '';
  @Param confText: string = '';
  @Param is2in1: boolean = false;
  @Event onSavePng: (pngBytes: ArrayBuffer, name: string) => void = () => {};
  @Event onSavePngFile: (pngBytes: ArrayBuffer, name: string) => void = () => {};
  @Event onSystemShare: () => void = () => {};

  @Local loading: boolean = true;
  @Local errorMsg: string = '';
  @Local qrPixelMap: image.PixelMap | null = null;
  private qrPngBytes: ArrayBuffer | null = null;
  private imageSource: image.ImageSource | null = null;

  aboutToAppear(): void {
    this.generateQr();
  }

  aboutToDisappear(): void {
    this.releaseImage();
  }

  private async releaseImage(): Promise<void> {
    if (this.qrPixelMap) {
      const pm = this.qrPixelMap;
      this.qrPixelMap = null;
      try {
        await pm.release();
      } catch (_) {}
    }
    if (this.imageSource) {
      const src = this.imageSource;
      this.imageSource = null;
      try {
        await src.release();
      } catch (_) {}
    }
  }

  private async generateQr(): Promise<void> {
    this.loading = true;
    this.errorMsg = '';
    await this.releaseImage();
    try {
      const raw = await wg.encodeQrPng(this.confText, 8, 4);
      const parsed = JSON.parse(raw) as EncodeQrResp;
      if (!parsed.ok || !parsed.pngBase64) {
        this.errorMsg = parsed.error || '生成二维码失败';
        return;
      }
      const bytes = await base64ToArrayBuffer(parsed.pngBase64);
      this.qrPngBytes = bytes;
      const src = image.createImageSource(bytes);
      this.imageSource = src;
      this.qrPixelMap = await src.createPixelMap({
        desiredPixelFormat: image.PixelMapFormat.RGBA_8888,
      });
    } catch (err) {
      const msg = err instanceof Error ? err.message : JSON.stringify(err);
      hilog.warn(DOMAIN, TAG, 'QR generation failed: %{public}s', msg);
      this.errorMsg = '生成二维码失败';
    } finally {
      this.loading = false;
    }
  }

  build() {
    Column({ space: 16 }) {
      // High-contrast white QR container so scanners work reliably in dark mode too
      Column({ space: 10 }) {
        if (this.loading) {
          Column() {
            LoadingProgress()
              .width(36)
              .height(36)
              .color($r('app.color.brand'))
          }
          .width(236)
          .height(236)
          .justifyContent(FlexAlign.Center)
        } else if (this.errorMsg.length > 0) {
          Column({ space: 8 }) {
            SymbolGlyph($r('sys.symbol.exclamationmark_circle'))
              .fontSize(28)
              .fontColor([$r('app.color.status_failed')])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
            Text(this.errorMsg)
              .fontSize(13)
              .fontColor($r('app.color.status_failed'))
              .textAlign(TextAlign.Center)
          }
          .width(236)
          .height(236)
          .justifyContent(FlexAlign.Center)
        } else if (this.qrPixelMap) {
          Image(this.qrPixelMap)
            .width(236)
            .height(236)
            .objectFit(ImageFit.Contain)
            .interpolation(ImageInterpolation.None)
            .borderRadius(8)
        }
      }
      .padding(16)
      .borderRadius(20)
      .backgroundColor('#FFFFFF')

      Column({ space: 4 }) {
        Text(this.tunnelName)
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.text_primary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text('包含私钥与预共享密钥，请勿公开传播')
          .fontSize(12)
          .fontColor($r('app.color.status_failed'))
      }
      .alignItems(HorizontalAlign.Center)

      // Zero-permission SaveButton (alpha=0xFF, ancestor opacity=1.0, zero occlusion) + System Share
      Column({ space: 10 }) {
        Row({ space: 12 }) {
          Row() {
            SaveButton({
              icon: SaveIconStyle.FULL_FILLED,
              text: SaveDescription.SAVE_IMAGE,
              buttonType: ButtonType.Capsule,
            })
              .width('100%')
              .height(44)
              .fontSize(15)
              .fontColor('#FFFFFF')
              .iconColor('#FFFFFF')
              .backgroundColor($r('app.color.brand'))
              .onClick((_event: ClickEvent, result: SaveButtonOnClickResult) => {
                if (result === SaveButtonOnClickResult.SUCCESS && this.qrPngBytes && !this.loading) {
                  this.onSavePng(this.qrPngBytes, this.tunnelName);
                }
              })
          }
          .layoutWeight(1)

          Button('系统分享')
            .layoutWeight(1)
            .height(44)
            .borderRadius(22)
            .fontSize(15)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.text_primary'))
            .backgroundColor($r('app.color.surface_sheet_card'))
            .hoverEffect(HoverEffect.Highlight)
            .onClick(() => { this.onSystemShare(); })
        }
        .width('100%')

        if (this.is2in1) {
          Button('另存为 PNG 文件')
            .width('100%')
            .height(42)
            .borderRadius(21)
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.brand'))
            .backgroundColor($r('app.color.brand_soft'))
            .hoverEffect(HoverEffect.Highlight)
            .enabled(!this.loading && this.qrPngBytes !== null)
            .onClick(() => {
              if (this.qrPngBytes && !this.loading) {
                this.onSavePngFile(this.qrPngBytes, this.tunnelName);
              }
            })
        }
      }
      .width('100%')
    }
    .width('100%')
    .padding({ left: 20, right: 20, top: 8, bottom: 28 })
    .alignItems(HorizontalAlign.Center)
  }
}
