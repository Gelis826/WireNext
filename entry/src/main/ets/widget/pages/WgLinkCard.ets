let cardStorage = new LocalStorage();

@Entry(cardStorage)
@Component
struct WgLinkCard {
  @LocalStorageProp('tunnelId') tunnelId: string = '';
  @LocalStorageProp('tunnelName') tunnelName: string = 'WgLink';
  @LocalStorageProp('state') state: number = 0;
  @LocalStorageProp('stateLabel') stateLabel: string = '未连接';
  @LocalStorageProp('endpoint') endpoint: string = '';
  @LocalStorageProp('address') address: string = '';
  @LocalStorageProp('rxRate') rxRate: string = '0 B/s';
  @LocalStorageProp('txRate') txRate: string = '0 B/s';
  @LocalStorageProp('dimension') dimension: string = '2*2';
  @LocalStorageProp('hasTunnel') hasTunnel: boolean = false;

  private dotColor(): string {
    if (this.state === 3) {
      return '#16A34A';
    }
    if (this.state === 1 || this.state === 2 || this.state === 4 || this.state === 5) {
      return '#D97706';
    }
    if (this.state === 6) {
      return '#E5484D';
    }
    return '#8B93A1';
  }

  private btnBg(): string {
    return this.state === 3 ? '#0A59F7' : '#EBF2FF';
  }

  private btnFg(): string {
    return this.state === 3 ? '#FFFFFF' : '#0A59F7';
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
    Column({ space: 8 }) {
      if (this.dimension === '2*4') {
        Row({ space: 12 }) {
          Column({ space: 5 }) {
            Row({ space: 6 }) {
              Circle()
                .width(8)
                .height(8)
                .fill(this.dotColor())
              Text(this.stateLabel)
                .fontSize(12)
                .fontWeight(FontWeight.Medium)
                .fontColor(this.dotColor())
            }
            Text(this.tunnelName)
              .fontSize(18)
              .fontWeight(FontWeight.Bold)
              .fontColor($r('app.color.text_primary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            Text(this.endpoint || this.address || '点击配置隧道')
              .fontSize(12)
              .fontColor($r('app.color.text_secondary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            Row({ space: 12 }) {
              Text(`↓ ${this.rxRate}`)
                .fontSize(11)
                .fontColor($r('app.color.text_secondary'))
              Text(`↑ ${this.txRate}`)
                .fontSize(11)
                .fontColor($r('app.color.text_secondary'))
            }
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)

          Button(this.state === 3 ? '断开' : '连接')
            .height(38)
            .padding({ left: 18, right: 18 })
            .borderRadius(19)
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.btnFg())
            .backgroundColor(this.btnBg())
            .onClick(() => { this.toggleTunnel(); })
        }
        .width('100%')
        .height('100%')
        .alignItems(VerticalAlign.Center)
      } else {
        Column({ space: 6 }) {
          Row({ space: 6 }) {
            Circle()
              .width(8)
              .height(8)
              .fill(this.dotColor())
            Text(this.stateLabel)
              .fontSize(11)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.dotColor())
              .layoutWeight(1)
          }
          .width('100%')

          Text(this.tunnelName)
            .fontSize(15)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.text_primary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')

          Text(`↓ ${this.rxRate}  ↑ ${this.txRate}`)
            .fontSize(10)
            .fontColor($r('app.color.text_secondary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')

          Blank()

          Button(this.state === 3 ? '断开' : '连接')
            .width('100%')
            .height(32)
            .borderRadius(16)
            .fontSize(13)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.btnFg())
            .backgroundColor(this.btnBg())
            .onClick(() => { this.toggleTunnel(); })
        }
        .width('100%')
        .height('100%')
        .alignItems(HorizontalAlign.Start)
      }
    }
    .width('100%')
    .height('100%')
    .padding(14)
    .backgroundColor($r('app.color.surface_card'))
    .onClick(() => { this.openApp(); })
  }
}
