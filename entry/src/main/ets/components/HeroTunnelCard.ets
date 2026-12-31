import {
  formatDuration,
  formatRate,
  getStateColor,
  getStateLabel,
  getStateSoftColor,
  isBusyState,
  TunnelProfileVM,
  TunnelState,
} from '../models/TunnelModels';

@ComponentV2
export struct HeroTunnelCard {
  @Param profile: TunnelProfileVM = new TunnelProfileVM();
  @Param heroState: number = TunnelState.DISCONNECTED;
  @Param activeTunnelId: string = '';
  @Param errorMessage: string = '';
  @Param rxRateBps: number = 0;
  @Param txRateBps: number = 0;
  @Param uptimeSec: number = 0;
  @Param actionBusy: boolean = false;
  @Param powerBtnScale: number = 1.0;
  @Event onOpenDetail: (id: string) => void = () => {};
  @Event onToggle: (id: string) => void = () => {};

  build() {
    Column({ space: 18 }) {
      Row({ space: 14 }) {
        Column({ space: 8 }) {
          Row({ space: 6 }) {
            Circle()
              .width(8)
              .height(8)
              .fill(getStateColor(this.heroState))
            Text(getStateLabel(this.heroState))
              .fontSize(13)
              .fontWeight(FontWeight.Medium)
              .fontColor(getStateColor(this.heroState))
          }
          .padding({ left: 10, right: 10, top: 4, bottom: 4 })
          .borderRadius(999)
          .backgroundColor(getStateSoftColor(this.heroState))

          Row({ space: 6 }) {
            Text(this.profile.name)
              .fontSize(24)
              .fontWeight(FontWeight.Bold)
              .fontColor($r('app.color.text_primary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .constraintSize({ maxWidth: '88%' })
            SymbolGlyph($r('sys.symbol.chevron_right'))
              .fontSize(16)
              .fontColor([$r('app.color.text_tertiary')])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)

          Text(this.profile.endpoint || this.profile.addresses.join(', '))
            .fontSize(13)
            .fontColor($r('app.color.text_secondary'))
            .fontFeature("'tnum' 1")
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)
        .onClick(() => {
          this.onOpenDetail(this.profile.id);
        })

        // Primary one-tap power button
        Button() {
          if (isBusyState(this.heroState)) {
            LoadingProgress()
              .width(28)
              .height(28)
              .color($r('app.color.status_pending'))
          } else {
            SymbolGlyph($r('sys.symbol.power'))
              .fontSize(28)
              .fontColor([
                this.heroState === TunnelState.CONNECTED
                  ? $r('app.color.icon_fg_on_brand')
                  : $r('app.color.brand')
              ])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          }
        }
        .type(ButtonType.Circle)
        .width(66)
        .height(66)
        .backgroundColor(
          this.heroState === TunnelState.CONNECTED
            ? $r('app.color.brand')
            : (isBusyState(this.heroState)
                ? $r('app.color.status_pending_soft')
                : $r('app.color.brand_soft'))
        )
        .scale({ x: this.powerBtnScale, y: this.powerBtnScale })
        .accessibilityText(this.heroState === TunnelState.CONNECTED ? '断开连接' : '连接隧道')
        .hoverEffect(HoverEffect.Highlight)
        .enabled(!this.actionBusy)
        .onClick(() => { this.onToggle(this.profile.id); })
      }
      .width('100%')

      if (this.heroState === TunnelState.CONNECTED && this.activeTunnelId === this.profile.id) {
        Divider()
          .color($r('app.color.divider'))
          .strokeWidth(0.5)
        Row() {
          Column({ space: 2 }) {
            Text('下行')
              .fontSize(12)
              .fontColor($r('app.color.text_tertiary'))
            Text(formatRate(this.rxRateBps))
              .fontSize(15)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.text_primary'))
              .fontFeature("'tnum' 1")
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)

          Column({ space: 2 }) {
            Text('上行')
              .fontSize(12)
              .fontColor($r('app.color.text_tertiary'))
            Text(formatRate(this.txRateBps))
              .fontSize(15)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.text_primary'))
              .fontFeature("'tnum' 1")
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Center)

          Column({ space: 2 }) {
            Text('时长')
              .fontSize(12)
              .fontColor($r('app.color.text_tertiary'))
            Text(formatDuration(this.uptimeSec))
              .fontSize(15)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.text_primary'))
              .fontFeature("'tnum' 1")
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.End)
        }
        .width('100%')
      } else if (this.heroState === TunnelState.FAILED && this.errorMessage.length > 0) {
        Row({ space: 6 }) {
          SymbolGlyph($r('sys.symbol.exclamationmark_circle'))
            .fontSize(15)
            .fontColor([$r('app.color.status_failed')])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          Text(this.errorMessage)
            .fontSize(13)
            .fontColor($r('app.color.status_failed'))
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
        }
        .width('100%')
        .padding({ left: 12, right: 12, top: 8, bottom: 8 })
        .borderRadius(12)
        .backgroundColor($r('app.color.status_failed_soft'))
      }
    }
    .width('100%')
    .padding(20)
    .borderRadius(24)
    .backgroundColor($r('app.color.surface_card'))
  }
}
