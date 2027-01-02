import {
  APP_NAME,
  PRIVACY_POLICY_VERSION,
  SUPPORT_EMAIL,
} from '../constants/AppBrandConfig';
import {
  getLegalDocument,
  LegalDocumentData,
  LegalDocumentKind,
  LegalSection,
} from '../model/LegalDocuments';

/**
 * Pure ArkUI V2 first-launch Privacy Policy & User Agreement consent gate.
 * Shown before any non-essential initialization, network check, or VPN extension binding.
 * Supports viewing full Privacy Policy, User Agreement, and Open-Source Licenses inline.
 */
@ComponentV2
export struct PrivacyConsentGate {
  @Param topInsetVp: number = 0;
  @Param bottomInsetVp: number = 0;
  @Event onAccept: () => void = () => {};
  @Event onDecline: () => void = () => {};

  @Local activeDoc: string = '';

  @Computed
  get activeDocData(): LegalDocumentData {
    const kind: LegalDocumentKind =
      this.activeDoc === 'terms'
        ? 'terms'
        : this.activeDoc === 'licenses'
          ? 'licenses'
          : 'privacy';
    return getLegalDocument(kind);
  }

  build() {
    Stack({ alignContent: Alignment.Center }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor($r('app.color.page_bg'))

      Column({ space: 0 }) {
        // Header
        Row({ space: 8 }) {
          if (this.activeDoc.length > 0) {
            Button() {
              Row({ space: 2 }) {
                SymbolGlyph($r('sys.symbol.chevron_left'))
                  .fontSize(16)
                  .fontColor([$r('app.color.brand')])
                  .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                Text('返回')
                  .fontSize(14)
                  .fontWeight(FontWeight.Medium)
                  .fontColor($r('app.color.brand'))
              }
            }
            .type(ButtonType.Normal)
            .backgroundColor(Color.Transparent)
            .borderRadius(8)
            .padding({ left: 4, right: 6, top: 4, bottom: 4 })
            .hoverEffect(HoverEffect.Highlight)
            .onClick(() => {
              this.activeDoc = '';
            })
          }

          Text(this.activeDoc.length > 0 ? this.activeDocData.title : '用户协议与隐私政策')
            .fontSize(18)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.text_primary'))
            .layoutWeight(1)
            .textAlign(this.activeDoc.length > 0 ? TextAlign.Start : TextAlign.Center)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .width('100%')
        .flexShrink(0)
        .padding({ left: 20, right: 20, top: 22, bottom: 14 })

        Divider()
          .color($r('app.color.divider'))
          .strokeWidth(0.5)
          .flexShrink(0)

        // Scrollable summary or full document view
        Scroll() {
          if (this.activeDoc.length > 0) {
            Column({ space: 10 }) {
              Text(this.activeDocData.updatedAt)
                .fontSize(12)
                .fontColor($r('app.color.text_secondary'))
                .width('100%')

              ForEach(this.activeDocData.sections, (section: LegalSection) => {
                Column({ space: 5 }) {
                  Text(section.heading)
                    .fontSize(13.5)
                    .fontWeight(FontWeight.Medium)
                    .fontColor($r('app.color.text_primary'))
                    .width('100%')
                  Text(section.body)
                    .fontSize(12.5)
                    .lineHeight(19)
                    .fontColor($r('app.color.text_secondary'))
                    .width('100%')
                }
                .width('100%')
                .alignItems(HorizontalAlign.Start)
                .padding(12)
                .borderRadius(12)
                .backgroundColor($r('app.color.page_bg'))
              }, (section: LegalSection) => `${this.activeDoc}_${section.heading}`)
            }
            .width('100%')
            .alignItems(HorizontalAlign.Start)
            .padding({ left: 16, right: 16, top: 14, bottom: 20 })
          } else {
            Column({ space: 12 }) {
              Row({ space: 12 }) {
                Image($r('app.media.app_icon'))
                  .width(42)
                  .height(42)
                  .borderRadius(11)
                Column({ space: 2 }) {
                  Text(`欢迎使用 ${APP_NAME}`)
                    .fontSize(15)
                    .fontWeight(FontWeight.Medium)
                    .fontColor($r('app.color.text_primary'))
                  Text('开源协议五核 VPN 原生客户端')
                    .fontSize(12)
                    .fontColor($r('app.color.text_secondary'))
                }
                .alignItems(HorizontalAlign.Start)
              }
              .width('100%')

              Text('1. 无内置服务器与零追踪\n本应用不运营任何账号或中转服务器，不接入广告、统计或行为追踪 SDK，不收集或上传您的流量、私钥与连接日志。')
                .fontSize(13)
                .lineHeight(19.5)
                .fontColor($r('app.color.text_secondary'))
                .width('100%')

              Text('2. VPN 扩展与硬件级密钥加密\nVPN 服务仅在您主动连接并授权后启动，用于连接您自配的 WireGuard、OpenVPN、EasyTier、Tailscale/Headscale 或 OpenConnect 节点；私钥、证书、AuthKey、节点状态与凭据均经系统 HUKS AES-256-GCM 加密存储于本机。')
                .fontSize(13)
                .lineHeight(19.5)
                .fontColor($r('app.color.text_secondary'))
                .width('100%')

              Text('3. 权限最小化（零受限 ACL）\n仅声明网络、网络状态与后台保活任务权限；扫码、二维码识别、文件导入导出与剪贴板均通过系统选择器与安全控件按需触发。')
                .fontSize(13)
                .lineHeight(19.5)
                .fontColor($r('app.color.text_secondary'))
                .width('100%')

              Text() {
                Span('点击「同意并继续」即表示您已阅读并同意 ')
                  .fontColor($r('app.color.text_secondary'))
                Span('《隐私政策》')
                  .fontColor($r('app.color.brand'))
                  .fontWeight(FontWeight.Medium)
                  .decoration({ type: TextDecorationType.Underline, color: $r('app.color.brand') })
                  .onClick(() => {
                    this.activeDoc = 'privacy';
                  })
                Span(' 与 ')
                  .fontColor($r('app.color.text_secondary'))
                Span('《用户协议》')
                  .fontColor($r('app.color.brand'))
                  .fontWeight(FontWeight.Medium)
                  .decoration({ type: TextDecorationType.Underline, color: $r('app.color.brand') })
                  .onClick(() => {
                    this.activeDoc = 'terms';
                  })
                Span('，并可随时查阅 ')
                  .fontColor($r('app.color.text_secondary'))
                Span('《开源许可声明》')
                  .fontColor($r('app.color.brand'))
                  .fontWeight(FontWeight.Medium)
                  .decoration({ type: TextDecorationType.Underline, color: $r('app.color.brand') })
                  .onClick(() => {
                    this.activeDoc = 'licenses';
                  })
                Span('。')
                  .fontColor($r('app.color.text_secondary'))
              }
              .fontSize(13)
              .lineHeight(20)
              .width('100%')

              Text(`协议版本 v${PRIVACY_POLICY_VERSION} · ${SUPPORT_EMAIL}`)
                .fontSize(11.5)
                .fontColor($r('app.color.text_tertiary'))
                .width('100%')
            }
            .width('100%')
            .alignItems(HorizontalAlign.Start)
            .padding({ left: 20, right: 20, top: 16, bottom: 18 })
          }
        }
        .width('100%')
        .layoutWeight(this.activeDoc.length > 0 ? 1 : 0)
        .flexShrink(1)
        .scrollBar(BarState.Off)
        .edgeEffect(EdgeEffect.Spring)

        Divider()
          .color($r('app.color.divider'))
          .strokeWidth(0.5)
          .flexShrink(0)

        // Action Buttons
        Row({ space: 12 }) {
          Button('不同意并退出', { type: ButtonType.Capsule })
            .constraintSize({ minHeight: 44 })
            .layoutWeight(1)
            .fontSize(14.5)
            .fontColor($r('app.color.text_primary'))
            .backgroundColor($r('app.color.surface_subtle'))
            .hoverEffect(HoverEffect.Highlight)
            .onClick(() => {
              this.onDecline();
            })

          Button('同意并继续', { type: ButtonType.Capsule })
            .constraintSize({ minHeight: 44 })
            .layoutWeight(1)
            .fontSize(14.5)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.icon_fg_on_brand'))
            .backgroundColor($r('app.color.brand'))
            .hoverEffect(HoverEffect.Highlight)
            .onClick(() => {
              this.onAccept();
            })
        }
        .width('100%')
        .flexShrink(0)
        .padding({ left: 20, right: 20, top: 14, bottom: 18 })
      }
      .width('100%')
      .height(this.activeDoc.length > 0 ? '86%' : undefined)
      .constraintSize({ maxWidth: 440, maxHeight: '86%' })
      .borderRadius(24)
      .backgroundColor($r('app.color.surface_card'))
      .clip(true)
      .shadow({
        radius: 28,
        color: '#24000000',
        offsetX: 0,
        offsetY: 8,
      })
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.page_bg'))
    .padding({
      left: 20,
      right: 20,
      top: Math.max(this.topInsetVp, 16) + 12,
      bottom: Math.max(this.bottomInsetVp, 16) + 12,
    })
  }
}
