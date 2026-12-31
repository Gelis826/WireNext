import {
  getStateColor,
  TunnelProfileVM,
  TunnelState,
} from '../models/TunnelModels';

@ComponentV2
export struct ProfileRowCard {
  @Param profile: TunnelProfileVM = new TunnelProfileVM();
  @Param activeTunnelId: string = '';
  @Param activeState: number = TunnelState.DISCONNECTED;
  @Event onSelect: (id: string) => void = () => {};
  @Event onToggle: (id: string) => void = () => {};

  @Computed
  get isThisActive(): boolean {
    return this.activeTunnelId === this.profile.id;
  }

  @Computed
  get isThisConnected(): boolean {
    return this.isThisActive && this.activeState === TunnelState.CONNECTED;
  }

  build() {
    Row({ space: 12 }) {
      Circle()
        .width(10)
        .height(10)
        .fill(
          this.isThisActive
            ? getStateColor(this.activeState)
            : $r('app.color.status_idle')
        )

      Column({ space: 3 }) {
        Row({ space: 6 }) {
          Text(this.profile.name)
            .fontSize(16)
            .fontWeight(FontWeight.Medium)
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
        Text(`${this.profile.endpoint || '无 Endpoint'} · ${this.profile.addresses.join(', ')}`)
          .fontSize(13)
          .fontColor($r('app.color.text_secondary'))
          .fontFeature("'tnum' 1")
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      Button() {
        SymbolGlyph($r('sys.symbol.power'))
          .fontSize(16)
          .fontColor([
            this.isThisConnected
              ? $r('app.color.icon_fg_on_brand')
              : $r('app.color.text_secondary')
          ])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
      }
      .type(ButtonType.Circle)
      .width(34)
      .height(34)
      .backgroundColor(
        this.isThisConnected
          ? $r('app.color.brand')
          : $r('app.color.surface_subtle')
      )
      .accessibilityText('切换连接')
      .onClick(() => { this.onToggle(this.profile.id); })
    }
    .width('100%')
    .padding({ left: 16, right: 14, top: 14, bottom: 14 })
    .borderRadius(18)
    .backgroundColor($r('app.color.surface_card'))
    .onClick(() => { this.onSelect(this.profile.id); })
  }
}
