@ComponentV2
export struct TailscaleEditorSheet {
  @Event onSave: (name: string, configJson: string) => Promise<void> = async () => {};
  @Event onCancel: () => void = () => {};
  @Event onDirtyChange: (dirty: boolean) => void = () => {};

  @Local profileName: string = '';
  @Local useHeadscale: boolean = false;
  @Local controlUrl: string = '';
  @Local authKey: string = '';
  @Local showAdvanced: boolean = false;
  @Local acceptRoutes: boolean = true;
  @Local acceptDns: boolean = true;
  @Local exitNodeIp: string = '';
  @Local hostname: string = '';
  @Local saving: boolean = false;
  @Local errorText: string = '';

  private markDirty(): void {
    this.onDirtyChange(true);
  }

  private async submit(): Promise<void> {
    if (this.saving) {
      return;
    }
    this.errorText = '';
    const name = this.profileName.trim();
    if (!name) {
      this.errorText = '请输入组网名称';
      return;
    }

    let finalControlUrl = 'https://controlplane.tailscale.com';
    if (this.useHeadscale) {
      const trimmed = this.controlUrl.trim();
      if (!trimmed) {
        this.errorText = '请输入自建 Headscale 控制面地址';
        return;
      }
      if (!trimmed.startsWith('https://') && !trimmed.startsWith('http://')) {
        this.errorText = '控制面地址须以 https:// 或 http:// 开头';
        return;
      }
      finalControlUrl = trimmed;
    }

    const payload: Record<string, Object> = {
      'controlUrl': finalControlUrl,
      'authKey': this.authKey.trim(),
      'acceptRoutes': this.acceptRoutes,
      'acceptDns': this.acceptDns,
      'exitNodeIp': this.exitNodeIp.trim(),
      'hostname': this.hostname.trim(),
    };

    this.saving = true;
    try {
      await this.onSave(name, JSON.stringify(payload));
    } catch (err) {
      this.errorText = err instanceof Error ? err.message : '保存失败';
    } finally {
      this.saving = false;
    }
  }

  build() {
    Scroll() {
      Column({ space: 12 }) {
        // Control plane selector card
        Column({ space: 12 }) {
          Row({ space: 3 }) {
            Text('官方 Tailscale')
              .layoutWeight(1)
              .height(34)
              .textAlign(TextAlign.Center)
              .fontSize(13)
              .fontWeight(!this.useHeadscale ? 600 : FontWeight.Medium)
              .fontColor(!this.useHeadscale ? $r('app.color.text_primary') : $r('app.color.text_secondary'))
              .borderRadius(9)
              .backgroundColor(!this.useHeadscale ? $r('app.color.surface_sheet_card') : Color.Transparent)
              .onClick(() => {
                this.useHeadscale = false;
                this.errorText = '';
                this.markDirty();
              })

            Text('自建 Headscale')
              .layoutWeight(1)
              .height(34)
              .textAlign(TextAlign.Center)
              .fontSize(13)
              .fontWeight(this.useHeadscale ? 600 : FontWeight.Medium)
              .fontColor(this.useHeadscale ? $r('app.color.text_primary') : $r('app.color.text_secondary'))
              .borderRadius(9)
              .backgroundColor(this.useHeadscale ? $r('app.color.surface_sheet_card') : Color.Transparent)
              .onClick(() => {
                this.useHeadscale = true;
                this.errorText = '';
                this.markDirty();
              })
          }
          .width('100%')
          .padding(3)
          .borderRadius(12)
          .backgroundColor($r('app.color.surface_subtle'))

          Column({ space: 6 }) {
            Text('配置名称')
              .fontSize(12.5)
              .fontColor($r('app.color.text_secondary'))
            TextInput({ text: this.profileName, placeholder: this.useHeadscale ? '例如：家庭 Headscale 组网' : '例如：办公 Tailnet' })
              .height(42)
              .borderRadius(12)
              .backgroundColor($r('app.color.surface_subtle'))
              .fontColor($r('app.color.text_primary'))
              .placeholderColor($r('app.color.text_tertiary'))
              .onChange((v: string) => { this.profileName = v; this.markDirty(); })
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)

          if (this.useHeadscale) {
            Column({ space: 6 }) {
              Text('控制服务器地址（Control URL）')
                .fontSize(12.5)
                .fontColor($r('app.color.text_secondary'))
              TextInput({ text: this.controlUrl, placeholder: 'https://hs.example.com' })
                .type(InputType.Normal)
                .height(42)
                .borderRadius(12)
                .backgroundColor($r('app.color.surface_subtle'))
                .fontColor($r('app.color.text_primary'))
                .placeholderColor($r('app.color.text_tertiary'))
                .onChange((v: string) => { this.controlUrl = v; this.markDirty(); })
            }
            .width('100%')
            .alignItems(HorizontalAlign.Start)
          }

          Column({ space: 6 }) {
            Text('预授权密钥 AuthKey（可选）')
              .fontSize(12.5)
              .fontColor($r('app.color.text_secondary'))
            TextInput({ text: this.authKey, placeholder: '留空则连接后浏览器授权' })
              .type(InputType.Password)
              .height(42)
              .borderRadius(12)
              .backgroundColor($r('app.color.surface_subtle'))
              .fontColor($r('app.color.text_primary'))
              .placeholderColor($r('app.color.text_tertiary'))
              .onChange((v: string) => { this.authKey = v; this.markDirty(); })
            Text('AuthKey 与机器状态将经 HUKS AES-256-GCM 加密保存在本机')
              .fontSize(11.5)
              .fontColor($r('app.color.text_tertiary'))
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)
        }
        .width('100%')
        .padding(16)
        .borderRadius(18)
        .backgroundColor($r('app.color.surface_sheet_card'))

        // Collapsible advanced options card
        Column({ space: 10 }) {
          Row() {
            Text('高级选项')
              .fontSize(14.5)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.text_primary'))
              .layoutWeight(1)
            SymbolGlyph(this.showAdvanced ? $r('sys.symbol.chevron_up') : $r('sys.symbol.chevron_down'))
              .fontSize(15)
              .fontColor([$r('app.color.text_secondary')])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          }
          .width('100%')
          .padding({ top: 2, bottom: 2 })
          .onClick(() => { this.showAdvanced = !this.showAdvanced; })

          if (this.showAdvanced) {
            Divider().color($r('app.color.divider')).strokeWidth(0.5)

            Row() {
              Column({ space: 2 }) {
                Text('接收子网路由')
                  .fontSize(14)
                  .fontWeight(FontWeight.Medium)
                  .fontColor($r('app.color.text_primary'))
                Text('自动导入其他节点通告的内网网段')
                  .fontSize(12)
                  .fontColor($r('app.color.text_secondary'))
              }
              .layoutWeight(1)
              .alignItems(HorizontalAlign.Start)

              Toggle({ type: ToggleType.Switch, isOn: this.acceptRoutes })
                .selectedColor($r('app.color.brand'))
                .onChange((on: boolean) => { this.acceptRoutes = on; this.markDirty(); })
            }
            .width('100%')

            Row() {
              Column({ space: 2 }) {
                Text('启用 MagicDNS')
                  .fontSize(14)
                  .fontWeight(FontWeight.Medium)
                  .fontColor($r('app.color.text_primary'))
                Text('通过设备主机名直接解析内网节点')
                  .fontSize(12)
                  .fontColor($r('app.color.text_secondary'))
              }
              .layoutWeight(1)
              .alignItems(HorizontalAlign.Start)

              Toggle({ type: ToggleType.Switch, isOn: this.acceptDns })
                .selectedColor($r('app.color.brand'))
                .onChange((on: boolean) => { this.acceptDns = on; this.markDirty(); })
            }
            .width('100%')

            Column({ space: 6 }) {
              Text('Exit Node 出口节点 IP（可选）')
                .fontSize(12.5)
                .fontColor($r('app.color.text_secondary'))
              TextInput({ text: this.exitNodeIp, placeholder: '例如：100.64.0.1（留空不启用）' })
                .height(42)
                .borderRadius(12)
                .backgroundColor($r('app.color.surface_subtle'))
                .fontColor($r('app.color.text_primary'))
                .placeholderColor($r('app.color.text_tertiary'))
                .onChange((v: string) => { this.exitNodeIp = v; this.markDirty(); })
            }
            .width('100%')
            .alignItems(HorizontalAlign.Start)

            Column({ space: 6 }) {
              Text('本机主机名（可选）')
                .fontSize(12.5)
                .fontColor($r('app.color.text_secondary'))
              TextInput({ text: this.hostname, placeholder: '在节点列表中显示的名称' })
                .height(42)
                .borderRadius(12)
                .backgroundColor($r('app.color.surface_subtle'))
                .fontColor($r('app.color.text_primary'))
                .placeholderColor($r('app.color.text_tertiary'))
                .onChange((v: string) => { this.hostname = v; this.markDirty(); })
            }
            .width('100%')
            .alignItems(HorizontalAlign.Start)
          }
        }
        .width('100%')
        .padding(16)
        .borderRadius(18)
        .backgroundColor($r('app.color.surface_sheet_card'))

        if (this.errorText.length > 0) {
          Text(this.errorText)
            .fontSize(12.5)
            .fontColor($r('app.color.status_failed'))
            .width('100%')
            .padding({ left: 12, right: 12, top: 8, bottom: 8 })
            .borderRadius(10)
            .backgroundColor($r('app.color.status_failed_soft'))
        }

        Row({ space: 10 }) {
          Button('取消')
            .layoutWeight(1)
            .height(44)
            .borderRadius(22)
            .fontSize(15)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.text_primary'))
            .backgroundColor($r('app.color.surface_sheet_card'))
            .onClick(() => this.onCancel())

          Button(this.saving ? '保存中...' : '创建组网')
            .layoutWeight(1.4)
            .height(44)
            .borderRadius(22)
            .fontSize(15)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.icon_fg_on_brand'))
            .backgroundColor($r('app.color.brand'))
            .enabled(!this.saving)
            .onClick(() => { this.submit(); })
        }
        .width('100%')
        .padding({ top: 4, bottom: 32 })
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 4 })
    }
    .width('100%')
    .scrollBar(BarState.Off)
    .nestedScroll({ scrollForward: NestedScrollMode.PARENT_FIRST, scrollBackward: NestedScrollMode.SELF_FIRST })
  }
}
