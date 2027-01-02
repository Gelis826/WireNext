import {
  formatDurationHms,
  formatRate,
  getStateLabel,
  isBusyState,
  isFullTunnel,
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
  @Param rttMs: number = -1;
  @Param uptimeSec: number = 0;
  @Param trafficHistory: number[] = [];
  @Param trafficVersion: number = 0;
  @Param isDarkMode: boolean = false;
  @Param actionBusy: boolean = false;
  @Param powerBtnScale: number = 1.0;
  @Event onOpenDetail: (id: string) => void = () => {};
  @Event onToggle: (id: string) => void = () => {};

  private sparkSettings: RenderingContextSettings = new RenderingContextSettings(true);
  private sparkCtx: CanvasRenderingContext2D = new CanvasRenderingContext2D(this.sparkSettings);
  private canvasReady: boolean = false;

  @Computed
  get isThisConnected(): boolean {
    return this.heroState === TunnelState.CONNECTED && this.activeTunnelId === this.profile.id;
  }

  @Computed
  get isThisBusy(): boolean {
    return isBusyState(this.heroState) && this.activeTunnelId === this.profile.id;
  }

  @Computed
  get isColoredSurface(): boolean {
    return this.isThisConnected || this.isThisBusy;
  }

  @Computed
  get statusDotColor(): ResourceColor {
    if (this.isThisConnected) {
      return '#6EE7B7';
    }
    if (this.isThisBusy) {
      return '#FCD34D';
    }
    if (this.heroState === TunnelState.FAILED && this.activeTunnelId === this.profile.id) {
      return $r('app.color.status_failed');
    }
    return $r('app.color.status_idle');
  }

  @Computed
  get statusText(): string {
    if (this.isThisConnected) {
      return `已连接 · ${formatDurationHms(this.uptimeSec)}`;
    }
    if (this.isThisBusy) {
      return getStateLabel(this.heroState);
    }
    if (this.heroState === TunnelState.FAILED && this.activeTunnelId === this.profile.id) {
      return '连接失败';
    }
    return '未连接';
  }

  @Computed
  get metaSummary(): string {
    if (this.profile.protocol === 'openvpn') {
      const ov = this.profile.ovpnSummary;
      const proto = ov?.primaryProto ? ov.primaryProto.toUpperCase() : 'UDP';
      const ep = this.profile.endpoint || '—';
      const auth = ov?.requiresAuth ? ' · 账密' : '';
      return `OpenVPN · ${ep} · ${proto}${auth}`;
    }
    if (this.profile.protocol === 'easytier') {
      const ms = this.profile.meshSummary;
      const net = ms?.networkName || 'Mesh';
      const ip = (!ms || ms.dhcp) ? 'DHCP 自动' : `${ms.virtualIpv4}/${ms.networkLength || 24}`;
      return `EasyTier · ${net} · ${ip}`;
    }
    if (this.profile.protocol === 'tailscale') {
      const ts = this.profile.tailscaleSummary;
      const label = ts?.isHeadscale ? 'Headscale' : 'Tailscale';
      const host = ts?.controlHost || 'controlplane.tailscale.com';
      const extra = ts?.exitNodeIp || ts?.exitNodeId ? ' · Exit' : (ts?.acceptRoutes ? ' · 子网' : '');
      return `${label} · ${host}${extra}`;
    }
    if (this.profile.protocol === 'openconnect') {
      const oc = this.profile.openconnectSummary;
      const ep = oc?.host ? (oc.port > 0 && oc.port !== 443 ? `${oc.host}:${oc.port}` : oc.host) : (this.profile.endpoint || '—');
      const proto = oc?.allowDtls !== false ? 'DTLS/TLS' : 'TCP';
      return `OpenConnect · ${ep} · ${proto}`;
    }
    const ip = this.profile.addresses.length > 0
      ? this.profile.addresses[0]
      : (this.profile.endpoint || '—');
    const mode = isFullTunnel(this.profile.allowedIps) ? '全局隧道' : '内网分流';
    const psk = this.profile.hasPresharedKey ? ' · PSK' : '';
    return `${ip} · ${mode}${psk}`;
  }

  @Computed
  get rttDisplay(): string {
    if (!this.isThisConnected || this.rttMs < 0) {
      return '—';
    }
    return `${Math.round(this.rttMs)} ms`;
  }

  @Monitor('trafficVersion', 'heroState', 'activeTunnelId', 'isDarkMode')
  onSparkInputChanged(): void {
    this.drawSparkline();
  }

  private drawSparkline(): void {
    if (!this.canvasReady) {
      return;
    }
    const ctx = this.sparkCtx;
    const w = ctx.width;
    const h = ctx.height;
    if (w <= 0 || h <= 0) {
      return;
    }
    ctx.clearRect(0, 0, w, h);

    let lineColor: string = 'rgba(0, 0, 0, 0.22)';
    let areaColor: string = 'rgba(0, 0, 0, 0.045)';
    if (this.isThisConnected) {
      lineColor = 'rgba(255, 255, 255, 0.65)';
      areaColor = 'rgba(255, 255, 255, 0.10)';
    } else if (this.isThisBusy) {
      lineColor = 'rgba(255, 255, 255, 0.38)';
      areaColor = 'rgba(255, 255, 255, 0.06)';
    } else if (this.isDarkMode) {
      lineColor = 'rgba(255, 255, 255, 0.22)';
      areaColor = 'rgba(255, 255, 255, 0.045)';
    }

    const baseLineY = h - 6;
    const samples = this.trafficHistory;
    let maxVal = 0;
    if (this.isThisConnected && samples.length > 1) {
      for (let i = 0; i < samples.length; i++) {
        if (samples[i] > maxVal) {
          maxVal = samples[i];
        }
      }
    }

    ctx.beginPath();
    if (!this.isThisConnected || samples.length < 2 || maxVal <= 0) {
      ctx.moveTo(0, baseLineY);
      ctx.lineTo(w, baseLineY);
      ctx.lineWidth = 1.4;
      ctx.lineCap = 'round';
      ctx.strokeStyle = lineColor;
      ctx.stroke();

      ctx.lineTo(w, h);
      ctx.lineTo(0, h);
      ctx.closePath();
      ctx.fillStyle = areaColor;
      ctx.fill();
      return;
    }

    const topPad = 4;
    const bottomPad = 4;
    const spanY = Math.max(4, h - topPad - bottomPad);
    const stepX = w / (samples.length - 1);

    const ptsX: number[] = [];
    const ptsY: number[] = [];
    for (let i = 0; i < samples.length; i++) {
      const ratio = Math.min(1, Math.max(0, samples[i] / maxVal));
      ptsX.push(i * stepX);
      ptsY.push(h - bottomPad - ratio * spanY);
    }

    // Smooth curve using midpoint quadratic Bezier segments
    ctx.moveTo(ptsX[0], ptsY[0]);
    for (let i = 1; i < ptsX.length - 1; i++) {
      const midX = (ptsX[i] + ptsX[i + 1]) * 0.5;
      const midY = (ptsY[i] + ptsY[i + 1]) * 0.5;
      ctx.quadraticCurveTo(ptsX[i], ptsY[i], midX, midY);
    }
    const lastIdx = ptsX.length - 1;
    ctx.lineTo(ptsX[lastIdx], ptsY[lastIdx]);

    ctx.lineWidth = 1.6;
    ctx.lineCap = 'round';
    ctx.lineJoin = 'round';
    ctx.strokeStyle = lineColor;
    ctx.stroke();

    ctx.lineTo(w, h);
    ctx.lineTo(0, h);
    ctx.closePath();
    ctx.fillStyle = areaColor;
    ctx.fill();
  }

  build() {
    Column() {
      // Top header: status + node title + compact metadata + circular power button
      Row({ space: 12 }) {
        Column() {
          Row({ space: 6 }) {
            Circle()
              .width(7)
              .height(7)
              .fill(this.statusDotColor)
            Text(this.statusText)
              .fontSize(12)
              .fontWeight(FontWeight.Medium)
              .fontColor(
                this.isColoredSurface
                  ? '#D1FFFFFF'
                  : (this.heroState === TunnelState.FAILED && this.activeTunnelId === this.profile.id
                      ? $r('app.color.status_failed')
                      : $r('app.color.text_secondary'))
              )
              .fontFeature("'tnum' 1")
              .maxLines(1)
          }
          .alignItems(VerticalAlign.Center)

          Row({ space: 4 }) {
            Text(this.profile.name)
              .fontSize(22)
              .fontWeight(FontWeight.Bold)
              .letterSpacing(-0.3)
              .fontColor(this.isColoredSurface ? '#FFFFFF' : $r('app.color.text_primary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .constraintSize({ maxWidth: '88%' })
            SymbolGlyph($r('sys.symbol.chevron_right'))
              .fontSize(15)
              .fontColor([this.isColoredSurface ? '#73FFFFFF' : $r('app.color.text_tertiary')])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          }
          .width('100%')
          .margin({ top: 8 })
          .alignItems(VerticalAlign.Center)

          Text(this.metaSummary)
            .fontSize(12)
            .fontColor(this.isColoredSurface ? '#B8FFFFFF' : $r('app.color.text_secondary'))
            .fontFeature("'tnum' 1")
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .margin({ top: 5 })
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)
        .borderRadius(12)
        .hoverEffect(HoverEffect.Highlight)
        .onClick(() => {
          this.onOpenDetail(this.profile.id);
        })

        // Primary circular power button (52x52vp)
        Button() {
          if (this.isThisBusy) {
            LoadingProgress()
              .width(22)
              .height(22)
              .color('#FFFFFF')
          } else {
            SymbolGlyph($r('sys.symbol.power'))
              .fontSize(22)
              .fontColor([
                this.isThisConnected
                  ? $r('app.color.hero_power_on_fg')
                  : '#FFFFFF'
              ])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          }
        }
        .type(ButtonType.Circle)
        .width(52)
        .height(52)
        .backgroundColor(
          this.isThisConnected
            ? '#FFFFFF'
            : (this.isThisBusy ? '#2EFFFFFF' : $r('app.color.brand'))
        )
        .scale({ x: this.powerBtnScale, y: this.powerBtnScale })
        .accessibilityText(this.isThisConnected ? '断开连接' : '连接隧道')
        .hoverEffect(HoverEffect.Highlight)
        .enabled(!this.actionBusy)
        .onClick(() => { this.onToggle(this.profile.id); })
      }
      .width('100%')
      .alignItems(VerticalAlign.Top)

      // Hairline divider + borderless real-time sparkline + 3-column tabular metrics
      Divider()
        .strokeWidth(0.5)
        .color(this.isColoredSurface ? '#24FFFFFF' : $r('app.color.divider'))
        .margin({ top: 14 })

      Canvas(this.sparkCtx)
        .width('100%')
        .height(28)
        .margin({ top: 12, bottom: 10 })
        .onReady(() => {
          this.canvasReady = true;
          this.drawSparkline();
        })
        .onAreaChange(() => {
          this.drawSparkline();
        })

      Row({ space: 8 }) {
        Column({ space: 2 }) {
          Text('下行')
            .fontSize(11)
            .fontColor(this.isColoredSurface ? '#ADFFFFFF' : $r('app.color.text_secondary'))
          Text(this.isThisConnected ? formatRate(this.rxRateBps) : '0 B/s')
            .fontSize(14)
            .fontWeight(600)
            .letterSpacing(-0.2)
            .fontColor(this.isColoredSurface ? '#FFFFFF' : $r('app.color.text_primary'))
            .fontFeature("'tnum' 1")
            .maxLines(1)
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)

        Column({ space: 2 }) {
          Text('上行')
            .fontSize(11)
            .fontColor(this.isColoredSurface ? '#ADFFFFFF' : $r('app.color.text_secondary'))
          Text(this.isThisConnected ? formatRate(this.txRateBps) : '0 B/s')
            .fontSize(14)
            .fontWeight(600)
            .letterSpacing(-0.2)
            .fontColor(this.isColoredSurface ? '#FFFFFF' : $r('app.color.text_primary'))
            .fontFeature("'tnum' 1")
            .maxLines(1)
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)

        Column({ space: 2 }) {
          Text('延迟')
            .fontSize(11)
            .fontColor(this.isColoredSurface ? '#ADFFFFFF' : $r('app.color.text_secondary'))
          Text(this.rttDisplay)
            .fontSize(14)
            .fontWeight(600)
            .letterSpacing(-0.2)
            .fontColor(this.isColoredSurface ? '#FFFFFF' : $r('app.color.text_primary'))
            .fontFeature("'tnum' 1")
            .maxLines(1)
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)
      }
      .width('100%')

      if (this.heroState === TunnelState.FAILED &&
        this.activeTunnelId === this.profile.id &&
        this.errorMessage.length > 0) {
        Row({ space: 6 }) {
          SymbolGlyph($r('sys.symbol.exclamationmark_circle'))
            .fontSize(14)
            .fontColor([$r('app.color.status_failed')])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          Text(this.errorMessage)
            .fontSize(12)
            .fontColor($r('app.color.status_failed'))
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
        }
        .width('100%')
        .margin({ top: 12 })
        .padding({ left: 10, right: 10, top: 7, bottom: 7 })
        .borderRadius(10)
        .backgroundColor($r('app.color.status_failed_soft'))
      }
    }
    .width('100%')
    .padding({ left: 18, right: 18, top: 18, bottom: 16 })
    .borderRadius(24)
    .backgroundColor($r('app.color.surface_card'))
    .linearGradient(
      this.isThisConnected
        ? {
            angle: 160,
            colors: [
              [$r('app.color.hero_on_start'), 0.0],
              [$r('app.color.hero_on_end'), 1.0],
            ],
          }
        : (this.isThisBusy
            ? {
                angle: 160,
                colors: [
                  [$r('app.color.hero_busy_start'), 0.0],
                  [$r('app.color.hero_busy_end'), 1.0],
                ],
              }
            : undefined)
    )
    .clip(true)
  }
}
