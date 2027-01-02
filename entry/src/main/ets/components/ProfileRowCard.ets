import {
  getProtocolBadgeLabel,
  getStateLabel,
  isBusyState,
  TunnelProfileVM,
  TunnelState,
} from '../models/TunnelModels';

@ComponentV2
export struct ProfileRowCard {
  @Param profile: TunnelProfileVM = new TunnelProfileVM();
  @Param isSelected: boolean = false;
  @Param isPreviewed: boolean = false;
  @Param activeTunnelId: string = '';
  @Param activeState: number = TunnelState.DISCONNECTED;
  @Param showTopDivider: boolean = false;
  @Event onSelect: (id: string) => void = () => {};
  @Event onOpenDetail: (id: string) => void = () => {};
  @Event onToggle: (id: string) => void = () => {};
  @Event onShowQr: (id: string) => void = () => {};
  @Event onEdit: (id: string) => void = () => {};
  @Event onExport: (id: string) => void = () => {};
  @Event onDelete: (id: string) => void = () => {};

  @Computed
  get isThisConnected(): boolean {
    return this.activeTunnelId === this.profile.id && this.activeState === TunnelState.CONNECTED;
  }

  @Computed
  get isThisBusy(): boolean {
    return this.activeTunnelId === this.profile.id && isBusyState(this.activeState);
  }

  @Computed
  get radioFillColor(): ResourceColor {
    if (this.isThisConnected) {
      return $r('app.color.status_connected');
    }
    if (this.isThisBusy) {
      return $r('app.color.status_pending');
    }
    if (this.isSelected) {
      return $r('app.color.brand');
    }
    return Color.Transparent;
  }

  @Computed
  get radioBorderColor(): ResourceColor {
    if (this.isThisConnected) {
      return $r('app.color.status_connected');
    }
    if (this.isThisBusy) {
      return $r('app.color.status_pending');
    }
    if (this.isSelected) {
      return $r('app.color.brand');
    }
    return $r('app.color.status_idle');
  }

  @Computed
  get protoBadgeFg(): Resource {
    if (this.profile.protocol === 'openvpn') {
      return $r('app.color.proto_ovpn_fg');
    }
    if (this.profile.protocol === 'easytier') {
      return $r('app.color.proto_et_fg');
    }
    if (this.profile.protocol === 'tailscale') {
      return $r('app.color.proto_ts_fg');
    }
    if (this.profile.protocol === 'openconnect') {
      return $r('app.color.proto_oc_fg');
    }
    return $r('app.color.proto_wg_fg');
  }

  @Computed
  get protoBadgeBg(): Resource {
    if (this.profile.protocol === 'openvpn') {
      return $r('app.color.proto_ovpn_bg');
    }
    if (this.profile.protocol === 'easytier') {
      return $r('app.color.proto_et_bg');
    }
    if (this.profile.protocol === 'tailscale') {
      return $r('app.color.proto_ts_bg');
    }
    if (this.profile.protocol === 'openconnect') {
      return $r('app.color.proto_oc_bg');
    }
    return $r('app.color.proto_wg_bg');
  }

  @Computed
  get subtitleText(): string {
    if (this.profile.protocol === 'openvpn') {
      const ov = this.profile.ovpnSummary;
      const proto = ov?.primaryProto ? ov.primaryProto.toUpperCase() : 'UDP';
      const ep = this.profile.endpoint || '—';
      const auth = ov?.requiresAuth ? ' · 账密' : '';
      return `${ep} · ${proto}${auth}`;
    }
    if (this.profile.protocol === 'easytier') {
      const ms = this.profile.meshSummary;
      const net = ms?.networkName || 'Mesh';
      const ip = (!ms || ms.dhcp) ? 'DHCP' : `${ms.virtualIpv4}/${ms.networkLength || 24}`;
      return `${net} · ${ip}`;
    }
    if (this.profile.protocol === 'tailscale') {
      const ts = this.profile.tailscaleSummary;
      const mode = ts?.isHeadscale ? (ts.controlHost || 'Headscale') : '官方控制面';
      const auth = ts?.hasAuthKey ? 'AuthKey' : 'OAuth';
      const extra = ts?.acceptRoutes ? ' · 子网路由' : '';
      return `${mode} · ${auth}${extra}`;
    }
    if (this.profile.protocol === 'openconnect') {
      const oc = this.profile.openconnectSummary;
      const ep = oc?.host ? (oc.port > 0 && oc.port !== 443 ? `${oc.host}:${oc.port}` : oc.host) : (this.profile.endpoint || '—');
      const proto = oc?.allowDtls !== false ? 'DTLS/TLS' : 'TCP';
      const grp = oc?.authGroup ? ` · ${oc.authGroup}` : '';
      return `${ep} · ${proto}${grp}`;
    }
    const ip = this.profile.addresses.length > 0 ? this.profile.addresses.join(', ') : '—';
    const routes = this.profile.allowedIps.length > 0 ? this.profile.allowedIps.join(', ') : '—';
    const psk = this.profile.hasPresharedKey ? ' · PSK' : '';
    return `${ip} · ${routes}${psk}`;
  }

  @Builder
  private rowContextMenu() {
    Menu() {
      MenuItem({ content: this.isThisConnected ? '断开连接' : '连接隧道' })
        .onClick(() => { this.onToggle(this.profile.id); })
      MenuItem({ content: '查看详情' })
        .onClick(() => { this.onOpenDetail(this.profile.id); })
      if (this.profile.protocol === 'wireguard') {
        MenuItem({ content: '查看二维码' })
          .onClick(() => { this.onShowQr(this.profile.id); })
        MenuItem({ content: '编辑配置' })
          .onClick(() => { this.onEdit(this.profile.id); })
      }
      MenuItem({
        content: this.profile.protocol === 'openvpn'
          ? '导出 .ovpn'
          : (this.profile.protocol === 'easytier'
            ? '导出 .toml'
            : (this.profile.protocol === 'tailscale' || this.profile.protocol === 'openconnect'
              ? '导出 .json'
              : '导出 .conf'))
      })
        .onClick(() => { this.onExport(this.profile.id); })
      MenuItem({ content: '删除' })
        .contentFontColor($r('app.color.status_failed'))
        .onClick(() => { this.onDelete(this.profile.id); })
    }
  }

  build() {
    Column() {
      if (this.showTopDivider) {
        Divider()
          .strokeWidth(0.5)
          .color($r('app.color.divider'))
          .margin({ left: 44, right: 16 })
      }

      Row() {
        Row({ space: 12 }) {
          // Native 18vp circular radio indicator
          Stack({ alignContent: Alignment.Center }) {
            Circle()
              .width(18)
              .height(18)
              .fill(this.radioFillColor)
              .stroke(this.radioBorderColor)
              .strokeWidth(1.5)

            if (this.isThisBusy) {
              LoadingProgress()
                .width(11)
                .height(11)
                .color('#FFFFFF')
            } else if (this.isThisConnected || this.isSelected) {
              Polyline({ width: 10, height: 10 })
                .points([[1.8, 5.2], [4.1, 7.5], [8.3, 2.7]])
                .fill(Color.Transparent)
                .stroke('#FFFFFF')
                .strokeWidth(1.8)
                .strokeLineCap(LineCapStyle.Round)
                .strokeLineJoin(LineJoinStyle.Round)
            }
          }
          .width(18)
          .height(18)

          Column({ space: 2 }) {
            Row({ space: 6 }) {
              Text(this.profile.name)
                .fontSize(15)
                .fontWeight(this.isSelected || this.isPreviewed ? 600 : FontWeight.Medium)
                .fontColor($r('app.color.text_primary'))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .layoutWeight(1)
              Text(getProtocolBadgeLabel(this.profile.protocol))
                .fontSize(10)
                .fontWeight(FontWeight.Medium)
                .fontColor(this.protoBadgeFg)
                .padding({ left: 5, right: 5, top: 1.5, bottom: 1.5 })
                .borderRadius(4)
                .backgroundColor(this.protoBadgeBg)
                .flexShrink(0)
            }
            .width('100%')
            .alignItems(VerticalAlign.Center)
            Text(this.subtitleText)
              .fontSize(12)
              .fontColor($r('app.color.text_secondary'))
              .fontFeature("'tnum' 1")
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)
        }
        .layoutWeight(1)
        .padding({ left: 16, right: 6, top: 13, bottom: 13 })
        .alignItems(VerticalAlign.Center)
        .stateStyles({
          normal: {
            .backgroundColor(Color.Transparent)
          },
          pressed: {
            .backgroundColor($r('app.color.surface_subtle'))
          },
        })
        .hoverEffect(HoverEffect.Highlight)
        .onClick(() => { this.onSelect(this.profile.id); })

        Row({ space: 4 }) {
          if (this.isThisConnected) {
            Text('已连接')
              .fontSize(12)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.status_connected'))
          } else if (this.isThisBusy) {
            Text(getStateLabel(this.activeState))
              .fontSize(12)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.status_pending'))
          }

          Button() {
            SymbolGlyph($r('sys.symbol.info_circle'))
              .fontSize(17)
              .fontColor([$r('app.color.text_secondary')])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          }
          .type(ButtonType.Circle)
          .width(36)
          .height(36)
          .responseRegion({ x: -2, y: -2, width: 40, height: 40 })
          .backgroundColor($r('app.color.nav_btn_bg'))
          .accessibilityText('隧道详情')
          .hoverEffect(HoverEffect.Highlight)
          .onClick(() => { this.onOpenDetail(this.profile.id); })
        }
        .padding({ left: 4, right: 12 })
        .alignItems(VerticalAlign.Center)
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)
      .backgroundColor(this.isPreviewed ? $r('app.color.brand_soft') : Color.Transparent)
      .bindContextMenu(this.rowContextMenu(), ResponseType.RightClick)
    }
    .width('100%')
  }
}
