let cardStorage = new LocalStorage();

@Entry(cardStorage)
@Component
struct WgLinkCard {
  @LocalStorageProp('tunnelId') tunnelId: string = '';
  @LocalStorageProp('tunnelName') tunnelName: string = 'WireNext';
  @LocalStorageProp('state') state: number = 0;
  @LocalStorageProp('stateLabel') stateLabel: string = '未连接';
  @LocalStorageProp('endpoint') endpoint: string = '';
  @LocalStorageProp('address') address: string = '';
  @LocalStorageProp('rxRate') rxRate: string = '0 B/s';
  @LocalStorageProp('txRate') txRate: string = '0 B/s';
  @LocalStorageProp('dimension') dimension: string = '2*2';
  @LocalStorageProp('hasTunnel') hasTunnel: boolean = false;

  private isConnected(): boolean {
    return this.state === 3;
  }

  private isBusy(): boolean {
    return this.state === 1 || this.state === 2 || this.state === 4 || this.state === 5;
  }

  private isActiveCard(): boolean {
    return this.isConnected() || this.isBusy();
  }

  private dotColor(): string {
    if (this.isConnected()) {
      return '#34D399';
    }
    if (this.isBusy()) {
      return '#FBBF24';
    }
    if (this.state === 6) {
      return '#EF4444';
    }
    return '#8B93A1';
  }

  private statusPillBg(): ResourceColor {
    if (this.isActiveCard()) {
      return '#3D000000';
    }
    if (this.state === 6) {
      return $r('app.color.status_failed_soft');
    }
    return $r('app.color.widget_pill_idle_bg');
  }

  private statusTextColor(): ResourceColor {
    if (this.isActiveCard()) {
      return '#FFFFFF';
    }
    if (this.state === 6) {
      return $r('app.color.status_failed');
    }
    return $r('app.color.text_secondary');
  }

  private primaryTextColor(): ResourceColor {
    return this.isActiveCard() ? '#FFFFFF' : $r('app.color.text_primary');
  }

  private secondaryTextColor(): ResourceColor {
    return this.isActiveCard() ? '#D9FFFFFF' : $r('app.color.text_secondary');
  }

  private subCardBg(): ResourceColor {
    return this.isActiveCard() ? '#29FFFFFF' : $r('app.color.widget_sub_card');
  }

  private toggleBtnBg(): ResourceColor {
    if (this.isConnected()) {
      return '#FFFFFF';
    }
    if (this.isBusy()) {
      return '#E6FFFFFF';
    }
    return $r('app.color.widget_btn_idle_bg');
  }

  private toggleBtnFg(): ResourceColor {
    if (this.isConnected()) {
      return '#9E181B';
    }
    if (this.isBusy()) {
      return '#B45309';
    }
    return $r('app.color.widget_btn_idle_fg');
  }

  private cardGradientColors(): Array<[ResourceColor, number]> {
    if (this.isConnected()) {
      return [['#A8151A', 0.0], ['#5E070B', 1.0]];
    }
    if (this.isBusy()) {
      return [['#9C540A', 0.0], ['#4D2604', 1.0]];
    }
    return [[$r('app.color.widget_idle_start'), 0.0], [$r('app.color.widget_idle_end'), 1.0]];
  }

  private subtitleText(): string {
    if (this.dimension === '2*4') {
      if (this.address && this.endpoint) {
        return `${this.address} · ${this.endpoint}`;
      }
      return this.endpoint || this.address || '点击配置隧道';
    }
    return this.address || this.endpoint || '点击配置隧道';
  }

  private openApp(): void {
    postCardAction(this, {
      action: 'router',
      abilityName: 'EntryAbility',
      params: {
        shortcutAction: 'open_home',
        tunnelId: this.tunnelId,
      },
    });
  }

  private toggleTunnel(): void {
    postCardAction(this, {
      action: 'router',
      abilityName: 'EntryAbility',
      params: {
        shortcutAction: 'toggle_default',
        tunnelId: this.tunnelId,
      },
    });
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      // Decorative ambient glow orb (pure vector shape, zero blur cost, Form-Kit safe)
      Circle()
        .width(this.dimension === '2*4' ? 190 : 128)
        .height(this.dimension === '2*4' ? 190 : 128)
        .fill(this.isActiveCard() ? '#22FFFFFF' : $r('app.color.widget_glow_idle'))
        .position({ x: this.dimension === '2*4' ? -56 : -42, y: this.dimension === '2*4' ? -84 : -54 })

      if (this.dimension === '2*4') {
        // ── 2x4 Card: Hero Row + Dual Rate Micro-Cards ──
        Column({ space: 10 }) {
          Row({ space: 10 }) {
            Column({ space: 5 }) {
              Row({ space: 6 }) {
                Image($r('app.media.app_icon'))
                  .width(22)
                  .height(22)
                  .borderRadius(6)
                  .objectFit(ImageFit.Cover)

                Row({ space: 4 }) {
                  Circle()
                    .width(6)
                    .height(6)
                    .fill(this.dotColor())
                  Text(this.stateLabel)
                    .fontSize(10)
                    .fontWeight(FontWeight.Medium)
                    .fontColor(this.statusTextColor())
                }
                .padding({ left: 7, right: 7, top: 3, bottom: 3 })
                .borderRadius(999)
                .backgroundColor(this.statusPillBg())
              }

              Text(this.tunnelName)
                .fontSize(17)
                .fontWeight(FontWeight.Bold)
                .fontColor(this.primaryTextColor())
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .width('100%')

              Text(this.subtitleText())
                .fontSize(11)
                .fontColor(this.secondaryTextColor())
                .fontFeature("'tnum' 1")
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .width('100%')
            }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Start)

            Button() {
              Row({ space: 5 }) {
                SymbolGlyph($r('sys.symbol.power'))
                  .fontSize(16)
                  .fontColor([this.toggleBtnFg()])
                  .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                Text(this.isConnected() ? '断开' : (this.isBusy() ? '重连' : '连接'))
                  .fontSize(13)
                  .fontWeight(FontWeight.Bold)
                  .fontColor(this.toggleBtnFg())
              }
            }
            .height(40)
            .padding({ left: 15, right: 15 })
            .borderRadius(20)
            .backgroundColor(this.toggleBtnBg())
            .onClick(() => { this.toggleTunnel(); })
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)

          // Dual live rate micro-cards
          Row({ space: 8 }) {
            Column({ space: 2 }) {
              Text('↓ 下行速率')
                .fontSize(10)
                .fontColor(this.secondaryTextColor())
              Text(this.rxRate)
                .fontSize(14)
                .fontWeight(FontWeight.Bold)
                .fontColor(this.primaryTextColor())
                .fontFeature("'tnum' 1")
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Start)
            .padding({ left: 11, right: 11, top: 7, bottom: 7 })
            .borderRadius(12)
            .backgroundColor(this.subCardBg())

            Column({ space: 2 }) {
              Text('↑ 上行速率')
                .fontSize(10)
                .fontColor(this.secondaryTextColor())
              Text(this.txRate)
                .fontSize(14)
                .fontWeight(FontWeight.Bold)
                .fontColor(this.primaryTextColor())
                .fontFeature("'tnum' 1")
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Start)
            .padding({ left: 11, right: 11, top: 7, bottom: 7 })
            .borderRadius(12)
            .backgroundColor(this.subCardBg())
          }
          .width('100%')
        }
        .width('100%')
        .height('100%')
        .padding(14)
        .justifyContent(FlexAlign.SpaceBetween)
      } else {
        // ── 2x2 Card: Badge + Power Circle / Name + IP / Rate Capsule ──
        Column({ space: 4 }) {
          Row({ space: 6 }) {
            Image($r('app.media.app_icon'))
              .width(24)
              .height(24)
              .borderRadius(6)
              .objectFit(ImageFit.Cover)

            Row({ space: 4 }) {
              Circle()
                .width(6)
                .height(6)
                .fill(this.dotColor())
              Text(this.stateLabel)
                .fontSize(10)
                .fontWeight(FontWeight.Medium)
                .fontColor(this.statusTextColor())
                .maxLines(1)
            }
            .padding({ left: 6, right: 6, top: 3, bottom: 3 })
            .borderRadius(999)
            .backgroundColor(this.statusPillBg())

            Blank()

            Button() {
              SymbolGlyph($r('sys.symbol.power'))
                .fontSize(15)
                .fontColor([this.toggleBtnFg()])
                .renderingStrategy(SymbolRenderingStrategy.SINGLE)
            }
            .type(ButtonType.Circle)
            .width(32)
            .height(32)
            .backgroundColor(this.toggleBtnBg())
            .onClick(() => { this.toggleTunnel(); })
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)

          Blank()

          Column({ space: 2 }) {
            Text(this.tunnelName)
              .fontSize(15)
              .fontWeight(FontWeight.Bold)
              .fontColor(this.primaryTextColor())
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .width('100%')

            Text(this.subtitleText())
              .fontSize(10)
              .fontColor(this.secondaryTextColor())
              .fontFeature("'tnum' 1")
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .width('100%')
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)

          Row({ space: 4 }) {
            Text(`↓ ${this.rxRate}`)
              .fontSize(10)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.primaryTextColor())
              .fontFeature("'tnum' 1")
              .maxLines(1)
              .layoutWeight(1)
            Text('·')
              .fontSize(10)
              .fontColor(this.secondaryTextColor())
            Text(`↑ ${this.txRate}`)
              .fontSize(10)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.primaryTextColor())
              .fontFeature("'tnum' 1")
              .maxLines(1)
              .layoutWeight(1)
              .textAlign(TextAlign.End)
          }
          .width('100%')
          .padding({ left: 8, right: 8, top: 6, bottom: 6 })
          .margin({ top: 4 })
          .borderRadius(10)
          .backgroundColor(this.subCardBg())
        }
        .width('100%')
        .height('100%')
        .padding(12)
        .alignItems(HorizontalAlign.Start)
      }
    }
    .width('100%')
    .height('100%')
    .clip(true)
    .linearGradient({
      direction: GradientDirection.RightBottom,
      colors: this.cardGradientColors(),
    })
    .border({
      width: this.isActiveCard() ? 0 : 1,
      color: this.isActiveCard() ? Color.Transparent : $r('app.color.widget_idle_border'),
    })
    .onClick(() => { this.openApp(); })
  }
}
