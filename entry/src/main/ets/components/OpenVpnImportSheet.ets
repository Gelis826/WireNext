import {
  OvpnCredentialsPayload,
  OvpnSummaryMeta,
} from '../models/TunnelModels';

@ComponentV2
export struct OpenVpnImportSheet {
  @Param initialName: string = '';
  @Param ovpnText: string = '';
  @Param summary: OvpnSummaryMeta | undefined = undefined;
  @Param credentialsOnly: boolean = false;
  @Param initialUsername: string = '';
  @Param initialPassword: string = '';
  @Param initialKeyPassword: string = '';
  @Event onSaveImport: (name: string, ovpnText: string, creds: OvpnCredentialsPayload) => Promise<void> = async () => {};
  @Event onSaveCredentials: (creds: OvpnCredentialsPayload) => Promise<void> = async () => {};
  @Event onCancel: () => void = () => {};
  @Event onDirtyChange: (dirty: boolean) => void = () => {};

  @Local profileName: string = '';
  @Local username: string = '';
  @Local password: string = '';
  @Local keyPassword: string = '';
  @Local saving: boolean = false;
  @Local errorText: string = '';

  aboutToAppear(): void {
    this.profileName = this.initialName;
    this.username = this.initialUsername;
    this.password = this.initialPassword;
    this.keyPassword = this.initialKeyPassword;
  }

  @Computed
  get certStatusText(): string {
    const s = this.summary;
    if (!s) {
      return '—';
    }
    const parts: string[] = [];
    if (s.hasCa) parts.push('CA');
    if (s.hasCert) parts.push('客户端证书');
    if (s.hasKey) parts.push('私钥');
    if (s.hasTlsCrypt) parts.push('tls-crypt');
    if (s.hasTlsAuth) parts.push('tls-auth');
    if (s.hasTlsCryptV2) parts.push('tls-crypt-v2');
    return parts.length > 0 ? parts.join(' · ') : '未检测到内嵌证书';
  }

  private async submit(): Promise<void> {
    if (this.saving) {
      return;
    }
    this.errorText = '';
    if (!this.credentialsOnly && !this.profileName.trim()) {
      this.errorText = '请输入隧道名称';
      return;
    }
    const creds: OvpnCredentialsPayload = {
      username: this.username.trim(),
      password: this.password,
      privateKeyPassword: this.keyPassword,
    };
    this.saving = true;
    try {
      if (this.credentialsOnly) {
        await this.onSaveCredentials(creds);
      } else {
        await this.onSaveImport(this.profileName.trim(), this.ovpnText, creds);
      }
    } catch (err) {
      this.errorText = err instanceof Error ? err.message : '保存失败';
    } finally {
      this.saving = false;
    }
  }

  build() {
    Scroll() {
      Column({ space: 12 }) {
        if (!this.credentialsOnly && this.summary) {
          Column({ space: 0 }) {
            this.summaryRow('远程地址', `${this.summary.primaryHost}:${this.summary.primaryPort}`, false)
            this.summaryRow('传输协议', this.summary.primaryProto.toUpperCase(), false)
            this.summaryRow('证书/密钥', this.certStatusText, false)
            this.summaryRow('认证方式', this.summary.requiresAuth ? '账号密码认证' : '证书自动认证', this.summary.cipher.length === 0)
            if (this.summary.cipher.length > 0) {
              this.summaryRow('加密套件', this.summary.cipher, true)
            }
          }
          .width('100%')
          .borderRadius(18)
          .backgroundColor($r('app.color.surface_sheet_card'))

          if (this.summary.tlsMinWarning.length > 0) {
            Text(this.summary.tlsMinWarning)
              .fontSize(12.5)
              .fontColor($r('app.color.status_pending'))
              .width('100%')
              .padding({ left: 14, right: 14, top: 10, bottom: 10 })
              .borderRadius(12)
              .backgroundColor($r('app.color.status_pending_soft'))
          }
        }

        Column({ space: 10 }) {
          if (!this.credentialsOnly) {
            Column({ space: 6 }) {
              Text('配置名称')
                .fontSize(12.5)
                .fontColor($r('app.color.text_secondary'))
              TextInput({ text: this.profileName, placeholder: '例如：公司内网 OpenVPN' })
                .height(42)
                .borderRadius(12)
                .backgroundColor($r('app.color.surface_subtle'))
                .fontColor($r('app.color.text_primary'))
                .placeholderColor($r('app.color.text_tertiary'))
                .onChange((v: string) => { this.profileName = v; this.onDirtyChange(true); })
            }
            .width('100%')
            .alignItems(HorizontalAlign.Start)
          }

          if (this.credentialsOnly || this.summary?.requiresAuth) {
            Column({ space: 6 }) {
              Text('用户名')
                .fontSize(12.5)
                .fontColor($r('app.color.text_secondary'))
              TextInput({ text: this.username, placeholder: '输入账号（将经 HUKS 加密保存）' })
                .height(42)
                .borderRadius(12)
                .backgroundColor($r('app.color.surface_subtle'))
                .fontColor($r('app.color.text_primary'))
                .placeholderColor($r('app.color.text_tertiary'))
                .onChange((v: string) => { this.username = v; this.onDirtyChange(true); })
            }
            .width('100%')
            .alignItems(HorizontalAlign.Start)

            Column({ space: 6 }) {
              Text('密码')
                .fontSize(12.5)
                .fontColor($r('app.color.text_secondary'))
              TextInput({ text: this.password, placeholder: '输入密码（可选，也可稍后补充）' })
                .type(InputType.Password)
                .height(42)
                .borderRadius(12)
                .backgroundColor($r('app.color.surface_subtle'))
                .fontColor($r('app.color.text_primary'))
                .placeholderColor($r('app.color.text_tertiary'))
                .onChange((v: string) => { this.password = v; this.onDirtyChange(true); })
            }
            .width('100%')
            .alignItems(HorizontalAlign.Start)
          }

          if (this.summary?.hasKey || this.credentialsOnly) {
            Column({ space: 6 }) {
              Text('私钥口令（可选）')
                .fontSize(12.5)
                .fontColor($r('app.color.text_secondary'))
              TextInput({ text: this.keyPassword, placeholder: '若客户端私钥已加密请填写' })
                .type(InputType.Password)
                .height(42)
                .borderRadius(12)
                .backgroundColor($r('app.color.surface_subtle'))
                .fontColor($r('app.color.text_primary'))
                .placeholderColor($r('app.color.text_tertiary'))
                .onChange((v: string) => { this.keyPassword = v; this.onDirtyChange(true); })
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

          Button(this.saving ? '保存中...' : (this.credentialsOnly ? '保存凭据' : '保存并导入'))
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

  @Builder
  private summaryRow(label: string, value: string, isLast: boolean) {
    Column() {
      Row({ space: 12 }) {
        Text(label)
          .fontSize(13.5)
          .fontColor($r('app.color.text_secondary'))
          .width(80)
        Text(value)
          .fontSize(13.5)
          .fontColor($r('app.color.text_primary'))
          .layoutWeight(1)
          .textAlign(TextAlign.End)
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 12, bottom: 12 })
      if (!isLast) {
        Divider()
          .color($r('app.color.divider'))
          .strokeWidth(0.5)
          .margin({ left: 16, right: 16 })
      }
    }
  }
}
