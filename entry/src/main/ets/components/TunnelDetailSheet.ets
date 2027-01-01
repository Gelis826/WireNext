import { QrShareSheet } from './QrShareSheet';
import {
  formatBytes,
  formatDuration,
  formatHandshakeAgo,
  formatRate,
  getStateColor,
  getStateLabel,
  getStateSoftColor,
  isBusyState,
  LiveTelemetryVM,
  shortKey,
  TunnelProfileVM,
  TunnelState,
} from '../models/TunnelModels';

@ComponentV2
struct DetailMetricCell {
  @Param label: string = '';
  @Param value: string = '';

  build() {
    Column({ space: 4 }) {
      Text(this.label)
        .fontSize(12)
        .fontColor($r('app.color.text_secondary'))
      Text(this.value)
        .fontSize(17)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.text_primary'))
        .fontFeature("'tnum' 1")
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    }
    .layoutWeight(1)
    .alignItems(HorizontalAlign.Start)
    .padding(14)
    .borderRadius(16)
    .backgroundColor($r('app.color.surface_subtle'))
  }
}

@ComponentV2
struct DetailInfoRow {
  @Param label: string = '';
  @Param value: string = '';
  @Param isLast: boolean = false;

  build() {
    Column() {
      Row({ space: 12 }) {
        Text(this.label)
          .fontSize(14)
          .fontColor($r('app.color.text_secondary'))
          .width(84)
        Text(this.value || '未配置')
          .fontSize(14)
          .fontColor(this.value ? $r('app.color.text_primary') : $r('app.color.text_tertiary'))
          .fontFeature("'tnum' 1")
          .layoutWeight(1)
          .textAlign(TextAlign.End)
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 13, bottom: 13 })

      if (!this.isLast) {
        Divider()
          .color($r('app.color.divider'))
          .strokeWidth(0.5)
          .margin({ left: 16, right: 16 })
      }
    }
  }
}

@ComponentV2
export struct TunnelDetailSheet {
  @Param profile: TunnelProfileVM = new TunnelProfileVM();
  @Param telemetry: LiveTelemetryVM = new LiveTelemetryVM();
  @Param isInlinePanel: boolean = false;
  @Param hideInlineTitle: boolean = false;
  @Param rightPaneWidthVp: number = 0;
  @Param is2in1: boolean = false;
  @Param qrRequestSeq: number = 0;
  @Event onToggle: (id: string) => void = () => {};
  @Event onReconnect: () => void = () => {};
  @Event onLoadConfText: (id: string) => Promise<string> = async () => '';
  @Event onSaveQrPng: (pngBytes: ArrayBuffer, name: string) => void = () => {};
  @Event onSaveQrFile: (pngBytes: ArrayBuffer, name: string) => void = () => {};
  @Event onShare: (id: string) => void = () => {};
  @Event onEdit: (id: string) => void = () => {};
  @Event onExport: (id: string) => void = () => {};
  @Event onDelete: (id: string) => void = () => {};

  @Local showQrView: boolean = false;
  @Local qrConfText: string = '';
  private lastQrSeq: number = 0;

  @Monitor('profile.id')
  onProfileChanged(): void {
    if (this.showQrView) {
      this.showQrView = false;
      this.qrConfText = '';
    }
  }

  @Monitor('qrRequestSeq')
  onQrRequested(): void {
    if (this.qrRequestSeq > this.lastQrSeq) {
      this.lastQrSeq = this.qrRequestSeq;
      this.confirmOpenQr();
    }
  }

  private confirmOpenQr(): void {
    this.getUIContext().showAlertDialog({
      title: '查看配置二维码',
      message: '二维码包含明文私钥与预共享密钥，请确保周围无人偷窥或录屏。',
      autoCancel: true,
      alignment: DialogAlignment.Center,
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: {
        value: '继续查看',
        fontColor: $r('app.color.brand'),
        action: async () => {
          try {
            const text = await this.onLoadConfText(this.profile.id);
            if (!text) {
              return;
            }
            this.qrConfText = text;
            this.showQrView = true;
          } catch (_) {}
        },
      },
    });
  }

  @Computed
  get useThreeColMetrics(): boolean {
    return this.isInlinePanel && this.rightPaneWidthVp >= 560;
  }

  @Computed
  get useCompactButtons(): boolean {
    return this.isInlinePanel && this.rightPaneWidthVp >= 520;
  }

  @Computed
  get effectiveState(): number {
    if (this.telemetry.activeTunnelId === this.profile.id) {
      return this.telemetry.state;
    }
    return TunnelState.DISCONNECTED;
  }

  @Computed
  get isLive(): boolean {
    return this.effectiveState === TunnelState.CONNECTED;
  }

  @Computed
  get isBusy(): boolean {
    return isBusyState(this.effectiveState);
  }

  build() {
    Scroll() {
      Column({ space: 14 }) {
        if (this.showQrView) {
          Row({ space: 8 }) {
            Button() {
              Row({ space: 4 }) {
                SymbolGlyph($r('sys.symbol.chevron_left'))
                  .fontSize(16)
                  .fontColor([$r('app.color.brand')])
                  .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                Text('返回详情')
                  .fontSize(14)
                  .fontWeight(FontWeight.Medium)
                  .fontColor($r('app.color.brand'))
              }
            }
            .type(ButtonType.Normal)
            .backgroundColor(Color.Transparent)
            .padding({ left: 4, right: 8, top: 6, bottom: 6 })
            .borderRadius(10)
            .hoverEffect(HoverEffect.Highlight)
            .onClick(() => {
              this.showQrView = false;
              this.qrConfText = '';
            })

            Blank()
            Text('配置二维码')
              .fontSize(16)
              .fontWeight(FontWeight.Bold)
              .fontColor($r('app.color.text_primary'))
            Blank()
          }
          .width('100%')

          QrShareSheet({
            tunnelName: this.profile.name,
            confText: this.qrConfText,
            is2in1: this.is2in1,
            onSavePng: (pngBytes: ArrayBuffer, name: string) => {
              this.onSaveQrPng(pngBytes, name);
            },
            onSavePngFile: (pngBytes: ArrayBuffer, name: string) => {
              this.onSaveQrFile(pngBytes, name);
            },
            onSystemShare: () => {
              this.onShare(this.profile.id);
            },
          })
        } else {
        if (this.isInlinePanel && !this.hideInlineTitle) {
          Row() {
            Text(this.profile.name)
              .fontSize(22)
              .fontWeight(FontWeight.Bold)
              .fontColor($r('app.color.text_primary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)
          }
          .width('100%')
          .padding({ left: 4, right: 4, top: 4 })
        }

        // Status & primary control card
        Column({ space: 14 }) {
          Row({ space: 12 }) {
            Column({ space: 6 }) {
              Row({ space: 6 }) {
                Circle()
                  .width(8)
                  .height(8)
                  .fill(getStateColor(this.effectiveState))
                Text(getStateLabel(this.effectiveState))
                  .fontSize(13)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(getStateColor(this.effectiveState))
              }
              .padding({ left: 10, right: 10, top: 4, bottom: 4 })
              .borderRadius(999)
              .backgroundColor(getStateSoftColor(this.effectiveState))

              Text(this.profile.endpoint || '无对端地址')
                .fontSize(14)
                .fontColor($r('app.color.text_secondary'))
                .fontFeature("'tnum' 1")
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Start)

            if (this.isLive || this.effectiveState === TunnelState.RECONNECTING) {
              Button() {
                SymbolGlyph($r('sys.symbol.arrow_clockwise'))
                  .fontSize(18)
                  .fontColor([$r('app.color.text_primary')])
                  .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              }
              .type(ButtonType.Circle)
              .width(42)
              .height(42)
              .backgroundColor($r('app.color.surface_subtle'))
              .accessibilityText('重新握手')
              .hoverEffect(HoverEffect.Highlight)
              .onClick(() => this.onReconnect())
            }

            Button(this.isLive ? '断开' : (this.isBusy ? '处理中' : '连接'))
              .height(42)
              .padding({ left: 22, right: 22 })
              .borderRadius(21)
              .fontSize(15)
              .fontWeight(FontWeight.Medium)
              .fontColor(
                this.isLive
                  ? $r('app.color.status_failed')
                  : (this.isBusy ? $r('app.color.status_pending') : $r('app.color.icon_fg_on_brand'))
              )
              .backgroundColor(
                this.isLive
                  ? $r('app.color.status_failed_soft')
                  : (this.isBusy ? $r('app.color.status_pending_soft') : $r('app.color.brand'))
              )
              .enabled(!this.isBusy)
              .hoverEffect(HoverEffect.Highlight)
              .onClick(() => this.onToggle(this.profile.id))
          }
          .width('100%')

          if (this.effectiveState === TunnelState.FAILED && this.telemetry.errorMessage.length > 0) {
            Text(this.telemetry.errorMessage)
              .fontSize(13)
              .fontColor($r('app.color.status_failed'))
              .width('100%')
              .padding({ left: 12, right: 12, top: 8, bottom: 8 })
              .borderRadius(10)
              .backgroundColor($r('app.color.status_failed_soft'))
          }

          if (this.telemetry.activeTunnelId === this.profile.id) {
            if (this.useThreeColMetrics) {
              Column({ space: 10 }) {
                Row({ space: 10 }) {
                  DetailMetricCell({ label: '下行速率', value: formatRate(this.telemetry.rxRateBps) })
                  DetailMetricCell({ label: '上行速率', value: formatRate(this.telemetry.txRateBps) })
                  DetailMetricCell({ label: '连接时长', value: this.isLive ? formatDuration(this.telemetry.uptimeSec) : '--:--' })
                }
                Row({ space: 10 }) {
                  DetailMetricCell({ label: '累计接收', value: formatBytes(this.telemetry.rxBytes) })
                  DetailMetricCell({ label: '累计发送', value: formatBytes(this.telemetry.txBytes) })
                  DetailMetricCell({ label: '最新握手', value: formatHandshakeAgo(this.telemetry.lastHandshakeSec) })
                }
              }
              .width('100%')
            } else {
              Column({ space: 10 }) {
                Row({ space: 10 }) {
                  DetailMetricCell({ label: '下行速率', value: formatRate(this.telemetry.rxRateBps) })
                  DetailMetricCell({ label: '上行速率', value: formatRate(this.telemetry.txRateBps) })
                }
                Row({ space: 10 }) {
                  DetailMetricCell({ label: '累计接收', value: formatBytes(this.telemetry.rxBytes) })
                  DetailMetricCell({ label: '累计发送', value: formatBytes(this.telemetry.txBytes) })
                }
                Row({ space: 10 }) {
                  DetailMetricCell({ label: '连接时长', value: this.isLive ? formatDuration(this.telemetry.uptimeSec) : '--:--' })
                  DetailMetricCell({ label: '最新握手', value: formatHandshakeAgo(this.telemetry.lastHandshakeSec) })
                }
              }
              .width('100%')
            }
          }
        }
        .width('100%')
        .padding(16)
        .borderRadius(20)
        .backgroundColor(this.isInlinePanel ? $r('app.color.surface_card') : $r('app.color.surface_sheet_card'))

        // Safe config summary card (no secrets) — @ComponentV2 rows avoid @Builder primitive capture
        Column() {
          DetailInfoRow({ label: '虚拟 IP', value: this.profile.addresses.join(', ') })
          DetailInfoRow({ label: '允许网段', value: this.profile.allowedIps.join(', ') })
          DetailInfoRow({ label: 'DNS', value: this.profile.dns.length > 0 ? this.profile.dns.join(', ') : '未设置' })
          DetailInfoRow({ label: 'MTU', value: this.profile.mtu > 0 ? `${this.profile.mtu}` : '系统默认' })
          DetailInfoRow({ label: '预共享密钥', value: this.profile.hasPresharedKey ? '已启用' : '未启用' })
          DetailInfoRow({ label: '保活间隔', value: this.profile.persistentKeepalive > 0 ? `${this.profile.persistentKeepalive} 秒` : '已关闭' })
          if (this.telemetry.activeTunnelId === this.profile.id && this.telemetry.endpointResolved) {
            DetailInfoRow({ label: '当前对端', value: this.telemetry.endpointResolved })
          }
          if (this.telemetry.activeTunnelId === this.profile.id) {
            DetailInfoRow({ label: '数据包', value: `↓ ${this.telemetry.rxPackets}  ↑ ${this.telemetry.txPackets}` })
          }
          DetailInfoRow({ label: '本地公钥', value: shortKey(this.profile.publicKey), isLast: true })
        }
        .width('100%')
        .borderRadius(20)
        .backgroundColor(this.isInlinePanel ? $r('app.color.surface_card') : $r('app.color.surface_sheet_card'))

        // Share & QR + management actions (compact capsule bar on wide screens, stretched row on compact)
        if (this.useCompactButtons) {
          Row({ space: 10 }) {
            Button() {
              Row({ space: 6 }) {
                SymbolGlyph($r('sys.symbol.qrcode'))
                  .fontSize(16)
                  .fontColor([$r('app.color.brand')])
                  .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                Text('查看二维码')
                  .fontSize(14)
                  .fontWeight(FontWeight.Medium)
                  .fontColor($r('app.color.brand'))
              }
            }
            .height(42)
            .padding({ left: 18, right: 18 })
            .borderRadius(21)
            .backgroundColor($r('app.color.brand_soft'))
            .hoverEffect(HoverEffect.Highlight)
            .onClick(() => this.confirmOpenQr())

            Button() {
              Row({ space: 6 }) {
                SymbolGlyph($r('sys.symbol.share'))
                  .fontSize(16)
                  .fontColor([$r('app.color.text_primary')])
                  .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                Text('分享配置')
                  .fontSize(14)
                  .fontWeight(FontWeight.Medium)
                  .fontColor($r('app.color.text_primary'))
              }
            }
            .height(42)
            .padding({ left: 18, right: 18 })
            .borderRadius(21)
            .backgroundColor($r('app.color.surface_card'))
            .hoverEffect(HoverEffect.Highlight)
            .onClick(() => this.onShare(this.profile.id))

            Blank()

            Button('编辑')
              .height(42)
              .padding({ left: 18, right: 18 })
              .fontSize(14)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.text_primary'))
              .backgroundColor($r('app.color.surface_card'))
              .borderRadius(21)
              .hoverEffect(HoverEffect.Highlight)
              .onClick(() => this.onEdit(this.profile.id))

            Button('导出')
              .height(42)
              .padding({ left: 18, right: 18 })
              .fontSize(14)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.text_primary'))
              .backgroundColor($r('app.color.surface_card'))
              .borderRadius(21)
              .hoverEffect(HoverEffect.Highlight)
              .onClick(() => this.onExport(this.profile.id))

            Button('删除')
              .height(42)
              .padding({ left: 18, right: 18 })
              .fontSize(14)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.status_failed'))
              .backgroundColor($r('app.color.status_failed_soft'))
              .borderRadius(21)
              .hoverEffect(HoverEffect.Highlight)
              .onClick(() => this.onDelete(this.profile.id))
          }
          .width('100%')
          .padding({ top: 4, bottom: 28 })
        } else {
          Row({ space: 10 }) {
            Button() {
              Row({ space: 6 }) {
                SymbolGlyph($r('sys.symbol.qrcode'))
                  .fontSize(16)
                  .fontColor([$r('app.color.brand')])
                  .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                Text('查看二维码')
                  .fontSize(14)
                  .fontWeight(FontWeight.Medium)
                  .fontColor($r('app.color.brand'))
              }
            }
            .layoutWeight(1)
            .height(44)
            .borderRadius(22)
            .backgroundColor($r('app.color.brand_soft'))
            .hoverEffect(HoverEffect.Highlight)
            .onClick(() => this.confirmOpenQr())

            Button() {
              Row({ space: 6 }) {
                SymbolGlyph($r('sys.symbol.share'))
                  .fontSize(16)
                  .fontColor([$r('app.color.text_primary')])
                  .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                Text('分享配置')
                  .fontSize(14)
                  .fontWeight(FontWeight.Medium)
                  .fontColor($r('app.color.text_primary'))
              }
            }
            .layoutWeight(1)
            .height(44)
            .borderRadius(22)
            .backgroundColor(this.isInlinePanel ? $r('app.color.surface_card') : $r('app.color.surface_sheet_card'))
            .hoverEffect(HoverEffect.Highlight)
            .onClick(() => this.onShare(this.profile.id))
          }
          .width('100%')

          Row({ space: 10 }) {
            Button('编辑')
              .layoutWeight(1)
              .height(44)
              .fontSize(15)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.text_primary'))
              .backgroundColor(this.isInlinePanel ? $r('app.color.surface_card') : $r('app.color.surface_sheet_card'))
              .borderRadius(22)
              .hoverEffect(HoverEffect.Highlight)
              .onClick(() => this.onEdit(this.profile.id))

            Button('导出')
              .layoutWeight(1)
              .height(44)
              .fontSize(15)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.text_primary'))
              .backgroundColor(this.isInlinePanel ? $r('app.color.surface_card') : $r('app.color.surface_sheet_card'))
              .borderRadius(22)
              .hoverEffect(HoverEffect.Highlight)
              .onClick(() => this.onExport(this.profile.id))

            Button('删除')
              .layoutWeight(1)
              .height(44)
              .fontSize(15)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.status_failed'))
              .backgroundColor($r('app.color.status_failed_soft'))
              .borderRadius(22)
              .hoverEffect(HoverEffect.Highlight)
              .onClick(() => this.onDelete(this.profile.id))
          }
          .width('100%')
          .padding({ bottom: 28 })
        }
        }
      }
      .width('100%')
      .constraintSize(this.isInlinePanel ? { maxWidth: 720 } : undefined)
      .padding({ left: this.isInlinePanel ? 24 : 16, right: this.isInlinePanel ? 24 : 16, top: 4, bottom: 8 })
    }
    .width('100%')
    .height(this.isInlinePanel ? '100%' : undefined)
    .align(this.isInlinePanel ? Alignment.Top : Alignment.TopStart)
    .scrollBar(BarState.Off)
    .nestedScroll(
      this.isInlinePanel
        ? { scrollForward: NestedScrollMode.SELF_ONLY, scrollBackward: NestedScrollMode.SELF_ONLY }
        : { scrollForward: NestedScrollMode.PARENT_FIRST, scrollBackward: NestedScrollMode.SELF_FIRST }
    )
  }
}
