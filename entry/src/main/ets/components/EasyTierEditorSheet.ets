@ComponentV2
export struct EasyTierEditorSheet {
  @Event onSave: (name: string, configJson: string) => Promise<void> = async () => {};
  @Event onCancel: () => void = () => {};
  @Event onDirtyChange: (dirty: boolean) => void = () => {};

  @Local profileName: string = '';
  @Local networkName: string = '';
  @Local networkSecret: string = '';
  @Local peerUrlsText: string = '';
  @Local useDhcp: boolean = true;
  @Local staticIpv4: string = '';
  @Local hostname: string = '';
  @Local proxyCidrsText: string = '';
  @Local saving: boolean = false;
  @Local errorText: string = '';

  private markDirty(): void {
    this.onDirtyChange(true);
  }

  private splitLinesOrCommas(raw: string): string[] {
    return raw
      .split(/[\r\n,]+/)
      .map((s: string) => s.trim())
      .filter((s: string) => s.length > 0);
  }

  private async submit(): Promise<void> {
    if (this.saving) {
      return;
    }
    this.errorText = '';
    const name = this.profileName.trim();
    const netName = this.networkName.trim();
    if (!name) {
      this.errorText = '请输入配置名称';
      return;
    }
    if (!netName) {
      this.errorText = '请输入网络名称';
      return;
    }

    let ipOnly = '';
    let prefixLen = 24;
    if (!this.useDhcp) {
      const trimmedIp = this.staticIpv4.trim();
      if (!trimmedIp) {
        this.errorText = '请填写静态虚拟 IPv4，或开启自动 DHCP';
        return;
      }
      const parts = trimmedIp.split('/');
      ipOnly = parts[0].trim();
      if (parts.length > 1) {
        const parsed = parseInt(parts[1].trim(), 10);
        if (!isNaN(parsed) && parsed >= 1 && parsed <= 32) {
          prefixLen = parsed;
        }
      }
    }

    const payload: Record<string, Object> = {
      'networkName': netName,
      'networkSecret': this.networkSecret,
      'peerUrls': this.splitLinesOrCommas(this.peerUrlsText),
      'dhcp': this.useDhcp,
      'virtualIpv4': ipOnly,
      'networkLength': prefixLen,
      'hostname': this.hostname.trim(),
      'proxyCidrs': this.splitLinesOrCommas(this.proxyCidrsText),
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
        Column({ space: 10 }) {
          Column({ space: 6 }) {
            Text('配置名称')
              .fontSize(12.5)
              .fontColor($r('app.color.text_secondary'))
            TextInput({ text: this.profileName, placeholder: '例如：家庭 NAS 异地组网' })
              .height(42)
              .borderRadius(12)
              .backgroundColor($r('app.color.surface_subtle'))
              .fontColor($r('app.color.text_primary'))
              .placeholderColor($r('app.color.text_tertiary'))
              .onChange((v: string) => { this.profileName = v; this.markDirty(); })
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)

          Column({ space: 6 }) {
            Text('网络名称（network_name）')
              .fontSize(12.5)
              .fontColor($r('app.color.text_secondary'))
            TextInput({ text: this.networkName, placeholder: '同组设备使用相同的网络名称' })
              .height(42)
              .borderRadius(12)
              .backgroundColor($r('app.color.surface_subtle'))
              .fontColor($r('app.color.text_primary'))
              .placeholderColor($r('app.color.text_tertiary'))
              .onChange((v: string) => { this.networkName = v; this.markDirty(); })
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)

          Column({ space: 6 }) {
            Text('网络密钥（network_secret）')
              .fontSize(12.5)
              .fontColor($r('app.color.text_secondary'))
            TextInput({ text: this.networkSecret, placeholder: '可选，将经 HUKS 加密保存' })
              .type(InputType.Password)
              .height(42)
              .borderRadius(12)
              .backgroundColor($r('app.color.surface_subtle'))
              .fontColor($r('app.color.text_primary'))
              .placeholderColor($r('app.color.text_tertiary'))
              .onChange((v: string) => { this.networkSecret = v; this.markDirty(); })
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)

          Column({ space: 6 }) {
            Text('对端 / 引导节点 URL（可留空或每行一个）')
              .fontSize(12.5)
              .fontColor($r('app.color.text_secondary'))
            TextArea({ text: this.peerUrlsText, placeholder: 'tcp://example.com:11010\nudp://10.0.0.1:11010' })
              .height(74)
              .borderRadius(12)
              .backgroundColor($r('app.color.surface_subtle'))
              .fontColor($r('app.color.text_primary'))
              .placeholderColor($r('app.color.text_tertiary'))
              .onChange((v: string) => { this.peerUrlsText = v; this.markDirty(); })
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)
        }
        .width('100%')
        .padding(16)
        .borderRadius(18)
        .backgroundColor($r('app.color.surface_sheet_card'))

        Column({ space: 10 }) {
          Row() {
            Column({ space: 2 }) {
              Text('自动分配虚拟 IP（DHCP）')
                .fontSize(14.5)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('app.color.text_primary'))
              Text('关闭后可手动指定静态 IPv4/CIDR')
                .fontSize(12)
                .fontColor($r('app.color.text_secondary'))
            }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Start)

            Toggle({ type: ToggleType.Switch, isOn: this.useDhcp })
              .selectedColor($r('app.color.brand'))
              .onChange((on: boolean) => { this.useDhcp = on; this.markDirty(); })
          }
          .width('100%')

          if (!this.useDhcp) {
            TextInput({ text: this.staticIpv4, placeholder: '例如：10.144.144.2/24' })
              .height(42)
              .borderRadius(12)
              .backgroundColor($r('app.color.surface_subtle'))
              .fontColor($r('app.color.text_primary'))
              .placeholderColor($r('app.color.text_tertiary'))
              .onChange((v: string) => { this.staticIpv4 = v; this.markDirty(); })
          }

          Divider()
            .color($r('app.color.divider'))
            .strokeWidth(0.5)

          Column({ space: 6 }) {
            Text('本机主机名（可选）')
              .fontSize(12.5)
              .fontColor($r('app.color.text_secondary'))
            TextInput({ text: this.hostname, placeholder: '在 Mesh 节点列表中显示的名称' })
              .height(42)
              .borderRadius(12)
              .backgroundColor($r('app.color.surface_subtle'))
              .fontColor($r('app.color.text_primary'))
              .placeholderColor($r('app.color.text_tertiary'))
              .onChange((v: string) => { this.hostname = v; this.markDirty(); })
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)

          Column({ space: 6 }) {
            Text('共享子网 CIDR（可选，逗号或换行分隔）')
              .fontSize(12.5)
              .fontColor($r('app.color.text_secondary'))
            TextInput({ text: this.proxyCidrsText, placeholder: '例如：192.168.1.0/24' })
              .height(42)
              .borderRadius(12)
              .backgroundColor($r('app.color.surface_subtle'))
              .fontColor($r('app.color.text_primary'))
              .placeholderColor($r('app.color.text_tertiary'))
              .onChange((v: string) => { this.proxyCidrsText = v; this.markDirty(); })
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)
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
        .padding({ top: 4, bottom: 20 })
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 4 })
    }
    .width('100%')
    .scrollBar(BarState.Off)
    .nestedScroll({ scrollForward: NestedScrollMode.PARENT_FIRST, scrollBackward: NestedScrollMode.SELF_FIRST })
  }
}
