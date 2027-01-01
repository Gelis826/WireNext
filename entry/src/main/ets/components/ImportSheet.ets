@ComponentV2
export struct ImportSheetContent {
  @Param is2in1: boolean = false;
  @Event onPickFile: () => void = () => {};
  @Event onPickQrImage: () => void = () => {};
  @Event onScanQr: () => void = () => {};
  @Event onPasteConfig: () => void = () => {};
  @Event onCreateManual: () => void = () => {};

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

  build() {
    Column({ space: 12 }) {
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
          Text('粘贴配置')
            .fontSize(16)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.text_primary'))
          Text('一键读取剪贴板 .conf 内容')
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
              this.onPasteConfig();
            }
          })
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 13, bottom: 13 })
      .borderRadius(20)
      .backgroundColor($r('app.color.surface_sheet_card'))

      Column() {
        this.actionRow(
          $r('sys.symbol.doc_text'),
          $r('app.color.brand_soft'),
          $r('app.color.brand'),
          '从文件导入',
          '选择 .conf 或二维码图片',
          () => this.onPickFile()
        )
        Divider()
          .color($r('app.color.divider'))
          .strokeWidth(0.5)
          .margin({ left: 72, right: 16 })
        this.actionRow(
          $r('sys.symbol.picture'),
          $r('app.color.brand_soft'),
          $r('app.color.brand'),
          '从图片识别二维码',
          this.is2in1 ? '选择或拖入二维码图片离线识别' : '从相册选择二维码图片',
          () => this.onPickQrImage()
        )
        if (!this.is2in1) {
          Divider()
            .color($r('app.color.divider'))
            .strokeWidth(0.5)
            .margin({ left: 72, right: 16 })
          this.actionRow(
            $r('sys.symbol.qrcode'),
            $r('app.color.status_connected_soft'),
            $r('app.color.status_connected'),
            '扫码导入',
            '扫描 WireGuard 二维码',
            () => this.onScanQr()
          )
        }
        Divider()
          .color($r('app.color.divider'))
          .strokeWidth(0.5)
          .margin({ left: 72, right: 16 })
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
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 4, bottom: this.is2in1 ? 14 : 28 })
  }
}
