import { common } from '@kit.AbilityKit';
import { fileIo as fs, picker } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { OcCredentialsPayload } from '../models/TunnelModels';

@ComponentV2
export struct OpenConnectEditorSheet {
  @Param credentialsOnly: boolean = false;
  @Param initialName: string = '';
  @Param initialServerUrl: string = '';
  @Param initialAuthGroup: string = '';
  @Param initialUsername: string = '';
  @Param initialAllowDtls: boolean = true;
  @Param hasExistingCert: boolean = false;
  @Event onSaveCreate: (name: string, configJson: string, creds: OcCredentialsPayload) => Promise<void> = async () => {};
  @Event onSaveCredentials: (creds: OcCredentialsPayload) => Promise<void> = async () => {};
  @Event onCancel: () => void = () => {};
  @Event onDirtyChange: (dirty: boolean) => void = () => {};

  @Local profileName: string = '';
  @Local serverUrl: string = '';
  @Local authGroup: string = '';
  @Local username: string = '';
  @Local rememberPassword: boolean = false;
  @Local password: string = '';
  @Local allowDtls: boolean = true;
  @Local keyPassword: string = '';
  @Local certPem: string = '';
  @Local keyPem: string = '';
  @Local certLabel: string = '';
  @Local saving: boolean = false;
  @Local errorText: string = '';

  aboutToAppear(): void {
    this.profileName = this.initialName;
    this.serverUrl = this.initialServerUrl;
    this.authGroup = this.initialAuthGroup;
    this.username = this.initialUsername;
    this.allowDtls = this.initialAllowDtls;
    if (this.hasExistingCert) {
      this.certLabel = '已保存客户端证书';
    }
  }

  private markDirty(): void {
    this.onDirtyChange(true);
  }

  private async pickClientFile(isKey: boolean): Promise<void> {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const docPicker = new picker.DocumentViewPicker(ctx);
      const uris = await docPicker.select({
        maxSelectNumber: 1,
        fileSuffixFilters: isKey
          ? ['私钥文件|.key,.pem,.txt', '所有文件 (*.*)|.*']
          : ['证书文件|.crt,.cer,.pem,.txt', '所有文件 (*.*)|.*'],
      });
      if (!uris || uris.length === 0) {
        return;
      }
      const file = await fs.open(uris[0], fs.OpenMode.READ_ONLY);
      try {
        const st = await fs.stat(file.fd);
        if (st.size <= 0 || st.size > 256 * 1024) {
          this.errorText = '证书/私钥文件大小无效';
          return;
        }
        const buf = new ArrayBuffer(st.size);
        await fs.read(file.fd, buf, { offset: 0, length: st.size });
        const text = util.TextDecoder.create('utf-8').decodeToString(new Uint8Array(buf));
        if (isKey) {
          this.keyPem = text;
        } else {
          this.certPem = text;
          const fileName = decodeURIComponent(uris[0].split('/').pop() ?? '客户端证书');
          this.certLabel = fileName;
        }
        this.errorText = '';
        this.markDirty();
      } finally {
        await fs.close(file);
      }
    } catch (err) {
      this.errorText = err instanceof Error ? err.message : '读取文件失败';
    }
  }

  private async submit(): Promise<void> {
    if (this.saving) {
      return;
    }
    this.errorText = '';
    if (!this.credentialsOnly) {
      if (!this.profileName.trim()) {
        this.errorText = '请输入隧道名称';
        return;
      }
      const rawUrl = this.serverUrl.trim();
      if (!rawUrl) {
        this.errorText = '请输入网关地址';
        return;
      }
      if (!rawUrl.startsWith('https://')) {
        this.errorText = 'OpenConnect 网关地址须以 https:// 开头';
        return;
      }
    }

    const creds: OcCredentialsPayload = {
      username: this.username.trim(),
      password: this.rememberPassword ? this.password : '',
      privateKeyPassword: this.keyPassword,
      authGroup: this.authGroup.trim(),
      clientCertPem: this.certPem || undefined,
      clientKeyPem: this.keyPem || undefined,
    };

    this.saving = true;
    try {
      if (this.credentialsOnly) {
        await this.onSaveCredentials(creds);
      } else {
        const cfg: Record<string, Object> = {
          'serverUrl': this.serverUrl.trim(),
          'authGroup': this.authGroup.trim(),
          'username': this.username.trim(),
          'allowDtls': this.allowDtls,
        };
        await this.onSaveCreate(this.profileName.trim(), JSON.stringify(cfg), creds);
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
        if (!this.credentialsOnly) {
          Column({ space: 10 }) {
            Row({ space: 8 }) {
              Text('AnyConnect / ocserv 兼容')
                .fontSize(12)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('app.color.proto_oc_fg'))
                .padding({ left: 8, right: 8, top: 3, bottom: 3 })
                .borderRadius(6)
                .backgroundColor($r('app.color.proto_oc_bg'))
              Blank()
              Text('支持多步认证与 TOTP')
                .fontSize(11.5)
                .fontColor($r('app.color.text_tertiary'))
            }
            .width('100%')

            Column({ space: 6 }) {
              Text('配置名称')
                .fontSize(12.5)
                .fontColor($r('app.color.text_secondary'))
              TextInput({ text: this.profileName, placeholder: '例如：企业远程办公网关' })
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
              Text('网关地址（含端口或路径）')
                .fontSize(12.5)
                .fontColor($r('app.color.text_secondary'))
              TextInput({ text: this.serverUrl, placeholder: 'https://vpn.example.com:443' })
                .height(42)
                .borderRadius(12)
                .backgroundColor($r('app.color.surface_subtle'))
                .fontColor($r('app.color.text_primary'))
                .placeholderColor($r('app.color.text_tertiary'))
                .onChange((v: string) => { this.serverUrl = v; this.markDirty(); })
            }
            .width('100%')
            .alignItems(HorizontalAlign.Start)

            Row() {
              Column({ space: 2 }) {
                Text('启用 DTLS 1.2 (UDP 优先)')
                  .fontSize(14)
                  .fontWeight(FontWeight.Medium)
                  .fontColor($r('app.color.text_primary'))
                Text('UDP 不可用时自动回退 HTTPS TCP')
                  .fontSize(12)
                  .fontColor($r('app.color.text_secondary'))
              }
              .layoutWeight(1)
              .alignItems(HorizontalAlign.Start)

              Toggle({ type: ToggleType.Switch, isOn: this.allowDtls })
                .selectedColor($r('app.color.brand'))
                .onChange((on: boolean) => { this.allowDtls = on; this.markDirty(); })
            }
            .width('100%')
          }
          .width('100%')
          .padding(16)
          .borderRadius(18)
          .backgroundColor($r('app.color.surface_sheet_card'))
        }

        Column({ space: 10 }) {
          Column({ space: 6 }) {
            Text('认证分组 AuthGroup（可选）')
              .fontSize(12.5)
              .fontColor($r('app.color.text_secondary'))
            TextInput({ text: this.authGroup, placeholder: '留空则在连接时按需选择' })
              .height(42)
              .borderRadius(12)
              .backgroundColor($r('app.color.surface_subtle'))
              .fontColor($r('app.color.text_primary'))
              .placeholderColor($r('app.color.text_tertiary'))
              .onChange((v: string) => { this.authGroup = v; this.markDirty(); })
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)

          Column({ space: 6 }) {
            Text('用户名（可选）')
              .fontSize(12.5)
              .fontColor($r('app.color.text_secondary'))
            TextInput({ text: this.username, placeholder: '留空则在连接时输入' })
              .height(42)
              .borderRadius(12)
              .backgroundColor($r('app.color.surface_subtle'))
              .fontColor($r('app.color.text_primary'))
              .placeholderColor($r('app.color.text_tertiary'))
              .onChange((v: string) => { this.username = v; this.markDirty(); })
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)

          Row() {
            Column({ space: 2 }) {
              Text('保存密码（HUKS 加密）')
                .fontSize(14)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('app.color.text_primary'))
              Text('关闭则每次连接时弹出安全认证窗输入')
                .fontSize(12)
                .fontColor($r('app.color.text_secondary'))
            }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Start)

            Toggle({ type: ToggleType.Switch, isOn: this.rememberPassword })
              .selectedColor($r('app.color.brand'))
              .onChange((on: boolean) => { this.rememberPassword = on; this.markDirty(); })
          }
          .width('100%')

          if (this.rememberPassword) {
            TextInput({ text: this.password, placeholder: '输入密码（将经 HUKS AES-256-GCM 加密）' })
              .type(InputType.Password)
              .height(42)
              .borderRadius(12)
              .backgroundColor($r('app.color.surface_subtle'))
              .fontColor($r('app.color.text_primary'))
              .placeholderColor($r('app.color.text_tertiary'))
              .onChange((v: string) => { this.password = v; this.markDirty(); })
          }

          Divider().color($r('app.color.divider')).strokeWidth(0.5)

          Row({ space: 8 }) {
            Column({ space: 2 }) {
              Text('客户端证书（可选）')
                .fontSize(13.5)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('app.color.text_primary'))
              Text(this.certLabel || '零权限系统文件选择器导入')
                .fontSize(12)
                .fontColor($r('app.color.text_secondary'))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Start)

            Button('选证书')
              .height(34)
              .padding({ left: 12, right: 12 })
              .fontSize(12.5)
              .fontColor($r('app.color.text_primary'))
              .backgroundColor($r('app.color.surface_subtle'))
              .borderRadius(17)
              .onClick(() => { this.pickClientFile(false); })

            Button('选私钥')
              .height(34)
              .padding({ left: 12, right: 12 })
              .fontSize(12.5)
              .fontColor($r('app.color.text_primary'))
              .backgroundColor($r('app.color.surface_subtle'))
              .borderRadius(17)
              .onClick(() => { this.pickClientFile(true); })
          }
          .width('100%')

          if (this.keyPem.length > 0 || this.certPem.length > 0) {
            TextInput({ text: this.keyPassword, placeholder: '客户端私钥口令（如未加密可留空）' })
              .type(InputType.Password)
              .height(42)
              .borderRadius(12)
              .backgroundColor($r('app.color.surface_subtle'))
              .fontColor($r('app.color.text_primary'))
              .placeholderColor($r('app.color.text_tertiary'))
              .onChange((v: string) => { this.keyPassword = v; this.markDirty(); })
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

          Button(this.saving ? '保存中...' : (this.credentialsOnly ? '保存凭据' : '保存网关'))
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
