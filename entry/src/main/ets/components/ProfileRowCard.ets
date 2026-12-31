import {
  getStateColor,
  isBusyState,
  TunnelProfileVM,
  TunnelState,
} from '../models/TunnelModels';

@ComponentV2
export struct ProfileRowCard {
  @Param profile: TunnelProfileVM = new TunnelProfileVM();
  @Param isSelected: boolean = false;
  @Param activeTunnelId: string = '';
  @Param activeState: number = TunnelState.DISCONNECTED;
  @Event onSelect: (id: string) => void = () => {};
  @Event onOpenDetail: (id: string) => void = () => {};
  @Event onToggle: (id: string) => void = () => {};

  @Computed
  get isThisActive(): boolean {
    return this.activeTunnelId === this.profile.id && this.activeState !== TunnelState.DISCONNECTED;
  }

  @Computed
  get isThisConnected(): boolean {
    return this.activeTunnelId === this.profile.id && this.activeState === TunnelState.CONNECTED;
  }

  @Computed
  get isThisBusy(): boolean {
    return this.activeTunnelId === this.profile.id && isBusyState(this.activeState);
  }

  @Computed
  get dotColor(): Resource {
    if (this.isThisActive) {
      return getStateColor(this.activeState);
    }
    if (this.isSelected) {
      return $r('app.color.brand');
    }
    return $r('app.color.status_idle');
  }

  @Computed
  get cardBorderColor(): ResourceColor {
    if (!this.isSelected) {
      return Color.Transparent;
    }
    if (this.isThisActive) {
      return getStateColor(this.activeState);
    }
    return $r('app.color.brand');
  }

  build() {
    Row({ space: 10 }) {
      Circle()
        .width(10)
        .height(10)
        .fill(this.dotColor)

      Column({ space: 3 }) {
        Row({ space: 6 }) {
          Text(this.profile.name)
            .fontSize(16)
            .fontWeight(this.isSelected ? FontWeight.Bold : FontWeight.Medium)
            .fontColor($r('app.color.text_primary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          if (this.profile.hasPresharedKey) {
            Text('PSK')
              .fontSize(10)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.brand'))
              .padding({ left: 5, right: 5, top: 1, bottom: 1 })
              .borderRadius(4)
              .backgroundColor($r('app.color.brand_soft'))
          }
        }
        Text(`${this.profile.addresses.join(', ')}${this.profile.endpoint ? ' · ' + this.profile.endpoint : ''}`)
          .fontSize(12)
          .fontColor($r('app.color.text_secondary'))
          .fontFeature("'tnum' 1")
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      Row({ space: 4 }) {
        Button() {
          if (this.isThisBusy) {
            LoadingProgress()
              .width(16)
              .height(16)
              .color($r('app.color.status_pending'))
          } else {
            SymbolGlyph($r('sys.symbol.power'))
              .fontSize(16)
              .fontColor([
                this.isThisConnected
                  ? $r('app.color.icon_fg_on_brand')
                  : $r('app.color.text_secondary')
              ])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          }
        }
        .type(ButtonType.Circle)
        .width(34)
        .height(34)
        .backgroundColor(
          this.isThisConnected
            ? $r('app.color.brand')
            : (this.isThisBusy
                ? $r('app.color.status_pending_soft')
                : $r('app.color.surface_subtle'))
        )
        .accessibilityText(this.isThisConnected ? '断开连接' : '连接隧道')
        .hoverEffect(HoverEffect.Highlight)
        .onClick(() => { this.onToggle(this.profile.id); })

        Button() {
          SymbolGlyph($r('sys.symbol.chevron_right'))
            .fontSize(16)
            .fontColor([$r('app.color.text_tertiary')])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        }
        .type(ButtonType.Circle)
        .width(30)
        .height(34)
        .backgroundColor(Color.Transparent)
        .accessibilityText('隧道详情')
        .hoverEffect(HoverEffect.Highlight)
        .onClick(() => { this.onOpenDetail(this.profile.id); })
      }
    }
    .width('100%')
    .padding({ left: 16, right: 8, top: 13, bottom: 13 })
    .borderRadius(18)
    .backgroundColor($r('app.color.surface_card'))
    .border({ width: 1.5, color: this.cardBorderColor })
    .hoverEffect(HoverEffect.Highlight)
    .onClick(() => { this.onSelect(this.profile.id); })
  }
}
