import { TunnelProtocol } from '../models/TunnelModels';

interface ProtoSegment {
  id: TunnelProtocol;
  shortLabel: string;
  fullLabel: string;
}

const PROTO_SEGMENTS: ProtoSegment[] = [
  { id: 'wireguard', shortLabel: 'WG', fullLabel: 'WireGuard' },
  { id: 'openvpn', shortLabel: 'OVPN', fullLabel: 'OpenVPN' },
  { id: 'easytier', shortLabel: 'ET', fullLabel: 'EasyTier' },
  { id: 'tailscale', shortLabel: 'TS', fullLabel: 'Tailscale' },
  { id: 'openconnect', shortLabel: 'OC', fullLabel: 'OpenConnect' },
];

@ComponentV2
export struct ImportSheetContent {
  @Param is2in1: boolean = false;
  @Event onPickFile: (protocol: TunnelProtocol) => void = () => {};
  @Event onPickQrImage: () => void = () => {};
  @Event onScanQr: () => void = () => {};
  @Event onPasteConfig: (protocol: TunnelProtocol) => void = () => {};
  @Event onCreateManual: () => void = () => {};
  @Event onCreateEasyTier: () => void = () => {};
  @Event onCreateTailscale: () => void = () => {};
  @Event onCreateOpenConnect: () => void = () => {};

  @Local selectedProtocol: TunnelProtocol = 'wireguard';

  @Builder
  private actionRow(
    symbol: Resource,
    iconBg: Resource,
    iconColor: Resource,
    title: string,
    subtitle: string,
    onTap: () => void
  ) {
    Row({ space: 14 }) {
      Row() {
        SymbolGlyph(symbol)
          .fontSize(20)
          .fontColor([iconColor])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
      }
      .width(42)
      .height(42)
      .borderRadius(12)
      .backgroundColor(iconBg)
      .justifyContent(FlexAlign.Center)

      Column({ space: 2 }) {
        Text(title)
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.text_primary'))
        Text(subtitle)
          .fontSize(13)
          .fontColor($r('app.color.text_secondary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      SymbolGlyph($r('sys.symbol.chevron_right'))
        .fontSize(16)
        .fontColor([$r('app.color.text_tertiary')])
        .renderingStrategy(SymbolRenderingStrategy.SINGLE)
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 14, bottom: 14 })
    .hoverEffect(HoverEffect.Highlight)
    .stateStyles({
      pressed: {
        .backgroundColor($r('app.color.surface_pressed'))
      },
      normal: {
        .backgroundColor(Color.Transparent)
      },
    })
    .onClick(onTap)
  }

  @Computed
  get activeFullLabel(): string {
    for (const seg of PROTO_SEGMENTS) {
      if (seg.id === this.selectedProtocol) {
        return seg.fullLabel;
      }
    }
    return 'WireGuard';
  }

  @Computed
  get pasteSubtitle(): string {
    if (this.selectedProtocol === 'openvpn') {
      return '一键读取剪贴板 .ovpn 内容';
    }
    if (this.selectedProtocol === 'easytier') {
      return '一键读取剪贴板 .toml 内容';
    }
    if (this.selectedProtocol === 'tailscale') {
      return '粘贴 Tailscale JSON 配置';
    }
    if (this.selectedProtocol === 'openconnect') {
      return '一键读取剪贴板 OpenConnect URL';
    }
    return '一键读取剪贴板 .conf 内容';
  }

  build() {
    Column({ space: 12 }) {
      // Compact single-row 5-protocol segmented switcher (zero wrap, zero truncation, zero nested blur)
      Row({ space: 2 }) {
        ForEach(PROTO_SEGMENTS, (seg: ProtoSegment) => {
          Text(seg.shortLabel)
            .layoutWeight(1)
            .height(34)
            .textAlign(TextAlign.Center)
            .fontSize(12.5)
            .maxLines(1)
            .fontWeight(this.selectedProtocol === seg.id ? 600 : FontWeight.Medium)
            .fontColor(
              this.selectedProtocol === seg.id
                ? $r('app.color.text_primary')
                : $r('app.color.text_secondary')
            )
            .borderRadius(9)
            .backgroundColor(
              this.selectedProtocol === seg.id
                ? $r('app.color.surface_sheet_card')
                : Color.Transparent
            )
            .hoverEffect(HoverEffect.Highlight)
            .onClick(() => { this.selectedProtocol = seg.id; })
        }, (seg: ProtoSegment) => seg.id)
      }
      .width('100%')
      .padding(3)
      .borderRadius(12)
      .backgroundColor($r('app.color.surface_subtle'))

      // Zero-permission system PasteButton bar (unoccluded, full opacity, alpha=0xFF)
      Row({ space: 12 }) {
        Row() {
          SymbolGlyph($r('sys.symbol.doc_text'))
            .fontSize(20)
            .fontColor([$r('app.color.brand')])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        }
        .width(42)
        .height(42)
        .borderRadius(12)
        .backgroundColor($r('app.color.brand_soft'))
        .justifyContent(FlexAlign.Center)

        Column({ space: 2 }) {
          Text(`粘贴 ${this.activeFullLabel} 配置`)
            .fontSize(16)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.text_primary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Text(this.pasteSubtitle)
            .fontSize(13)
            .fontColor($r('app.color.text_secondary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)

        PasteButton({
          icon: PasteIconStyle.LINES,
          text: PasteDescription.PASTE,
          buttonType: ButtonType.Capsule,
        })
          .height(36)
          .padding({ left: 14, right: 14 })
          .fontSize(13)
          .fontColor('#FFFFFF')
          .iconColor('#FFFFFF')
          .backgroundColor($r('app.color.brand'))
          .onClick((_event: ClickEvent, result: PasteButtonOnClickResult) => {
            if (result === PasteButtonOnClickResult.SUCCESS) {
              this.onPasteConfig(this.selectedProtocol);
            }
          })
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 13, bottom: 13 })
      .borderRadius(20)
      .backgroundColor($r('app.color.surface_sheet_card'))

      Column() {
        if (this.selectedProtocol === 'wireguard') {
          Column() {
            this.actionRow(
              $r('sys.symbol.doc_text'),
              $r('app.color.brand_soft'),
              $r('app.color.brand'),
              '从文件导入',
              '选择 .conf 或二维码图片',
              () => this.onPickFile('wireguard')
            )
            Divider().color($r('app.color.divider')).strokeWidth(0.5).margin({ left: 72, right: 16 })
            this.actionRow(
              $r('sys.symbol.picture'),
              $r('app.color.brand_soft'),
              $r('app.color.brand'),
              '从图片识别二维码',
              this.is2in1 ? '选择或拖入二维码图片离线识别' : '从相册选择二维码图片',
              () => this.onPickQrImage()
            )
            if (!this.is2in1) {
              Divider().color($r('app.color.divider')).strokeWidth(0.5).margin({ left: 72, right: 16 })
              this.actionRow(
                $r('sys.symbol.qrcode'),
                $r('app.color.status_connected_soft'),
                $r('app.color.status_connected'),
                '扫码导入',
                '扫描 WireGuard 二维码',
                () => this.onScanQr()
              )
            }
            Divider().color($r('app.color.divider')).strokeWidth(0.5).margin({ left: 72, right: 16 })
            this.actionRow(
              $r('sys.symbol.square_and_pencil'),
              $r('app.color.status_pending_soft'),
              $r('app.color.status_pending'),
              '手动创建',
              '填写参数或生成密钥对',
              () => this.onCreateManual()
            )
          }
          .width('100%')
          .borderRadius(20)
          .backgroundColor($r('app.color.surface_sheet_card'))
          .clip(true)
        } else if (this.selectedProtocol === 'openvpn') {
          Column() {
            this.actionRow(
              $r('sys.symbol.doc_text'),
              $r('app.color.proto_ovpn_bg'),
              $r('app.color.proto_ovpn_fg'),
              '导入 .ovpn 文件',
              '选择 .ovpn 文件（UDP / TCP）',
              () => this.onPickFile('openvpn')
            )
          }
          .width('100%')
          .borderRadius(20)
          .backgroundColor($r('app.color.surface_sheet_card'))
          .clip(true)
        } else if (this.selectedProtocol === 'easytier') {
          Column() {
            this.actionRow(
              $r('sys.symbol.square_and_pencil'),
              $r('app.color.proto_et_bg'),
              $r('app.color.proto_et_fg'),
              '创建 Mesh 组网',
              '填写网络名称、密钥与节点地址',
              () => this.onCreateEasyTier()
            )
            Divider().color($r('app.color.divider')).strokeWidth(0.5).margin({ left: 72, right: 16 })
            this.actionRow(
              $r('sys.symbol.doc_text'),
              $r('app.color.proto_et_bg'),
              $r('app.color.proto_et_fg'),
              '导入 .toml 配置',
              '从文件选择器导入 EasyTier 配置',
              () => this.onPickFile('easytier')
            )
          }
          .width('100%')
          .borderRadius(20)
          .backgroundColor($r('app.color.surface_sheet_card'))
          .clip(true)
        } else if (this.selectedProtocol === 'tailscale') {
          Column() {
            this.actionRow(
              $r('sys.symbol.square_and_pencil'),
              $r('app.color.proto_ts_bg'),
              $r('app.color.proto_ts_fg'),
              '配置 Tailscale / Headscale',
              '官方或自建 Headscale · OAuth',
              () => this.onCreateTailscale()
            )
          }
          .width('100%')
          .borderRadius(20)
          .backgroundColor($r('app.color.surface_sheet_card'))
          .clip(true)
        } else {
          Column() {
            this.actionRow(
              $r('sys.symbol.square_and_pencil'),
              $r('app.color.proto_oc_bg'),
              $r('app.color.proto_oc_fg'),
              '添加 OpenConnect 网关',
              'AnyConnect / ocserv · TOTP',
              () => this.onCreateOpenConnect()
            )
          }
          .width('100%')
          .borderRadius(20)
          .backgroundColor($r('app.color.surface_sheet_card'))
          .clip(true)
        }
      }
      .width('100%')
      .constraintSize({ minHeight: this.is2in1 ? 210 : 280 })
      .justifyContent(FlexAlign.Start)
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 4, bottom: this.is2in1 ? 14 : 28 })
  }
}
