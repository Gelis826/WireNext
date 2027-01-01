import wg from 'libwg.so';
import {
  DerivePubKeyResponse,
  KeyPairResponse,
  ManualTunnelDraft,
  shortKey,
} from '../models/TunnelModels';

@ComponentV2
export struct TunnelEditorSheet {
  @Param editingId: string = '';
  @Param initialDraft: ManualTunnelDraft = {
    name: '',
    privateKey: '',
    address: '',
    dns: '',
    mtu: '',
    peerPublicKey: '',
    presharedKey: '',
    allowedIps: '',
    endpoint: '',
    persistentKeepalive: '',
  };
  @Event onSave: (editingId: string, draft: ManualTunnelDraft) => Promise<string> = async () => '';
  @Event onDirtyChange: (dirty: boolean) => void = () => {};
  @Event onCancel: () => void = () => {};

  @Local name: string = '';
  @Local privateKey: string = '';
  @Local derivedPubKey: string = '';
  @Local address: string = '';
  @Local dns: string = '';
  @Local mtu: string = '';
  @Local peerPublicKey: string = '';
  @Local presharedKey: string = '';
  @Local allowedIps: string = '';
  @Local endpoint: string = '';
  @Local persistentKeepalive: string = '';
  @Local saving: boolean = false;
  @Local errorMsg: string = '';
  @Local showPrivateKey: boolean = false;
  @Local showPsk: boolean = false;

  aboutToAppear(): void {
    this.name = this.initialDraft.name;
    this.privateKey = this.initialDraft.privateKey;
    this.address = this.initialDraft.address;
    this.dns = this.initialDraft.dns;
    this.mtu = this.initialDraft.mtu;
    this.peerPublicKey = this.initialDraft.peerPublicKey;
    this.presharedKey = this.initialDraft.presharedKey;
    this.allowedIps = this.initialDraft.allowedIps;
    this.endpoint = this.initialDraft.endpoint;
    this.persistentKeepalive = this.initialDraft.persistentKeepalive;
    this.refreshDerivedPubKey();
  }

  private markDirty(): void {
    const dirty =
      this.name !== this.initialDraft.name ||
      this.privateKey !== this.initialDraft.privateKey ||
      this.address !== this.initialDraft.address ||
      this.dns !== this.initialDraft.dns ||
      this.mtu !== this.initialDraft.mtu ||
      this.peerPublicKey !== this.initialDraft.peerPublicKey ||
      this.presharedKey !== this.initialDraft.presharedKey ||
      this.allowedIps !== this.initialDraft.allowedIps ||
      this.endpoint !== this.initialDraft.endpoint ||
      this.persistentKeepalive !== this.initialDraft.persistentKeepalive;
    this.onDirtyChange(dirty);
  }

  private refreshDerivedPubKey(): void {
    const trimmed = this.privateKey.trim();
    if (trimmed.length !== 44) {
      this.derivedPubKey = '';
      return;
    }
    try {
      const res = JSON.parse(wg.derivePublicKey(trimmed)) as DerivePubKeyResponse;
      this.derivedPubKey = res.ok ? res.publicKey : '';
    } catch (_) {
      this.derivedPubKey = '';
    }
  }

  private handleGenerateKeys(): void {
    try {
      const kp = JSON.parse(wg.generateKeyPair()) as KeyPairResponse;
      this.privateKey = kp.privateKey;
      this.derivedPubKey = kp.publicKey;
      this.errorMsg = '';
      this.markDirty();
    } catch (_) {
      this.errorMsg = '密钥生成失败';
    }
  }

  private async handleSaveClick(): Promise<void> {
    if (this.saving) {
      return;
    }
    this.saving = true;
    this.errorMsg = '';
    const draft: ManualTunnelDraft = {
      name: this.name,
      privateKey: this.privateKey,
      address: this.address,
      dns: this.dns,
      mtu: this.mtu,
      peerPublicKey: this.peerPublicKey,
      presharedKey: this.presharedKey,
      allowedIps: this.allowedIps,
      endpoint: this.endpoint,
      persistentKeepalive: this.persistentKeepalive,
    };
    try {
      const err = await this.onSave(this.editingId, draft);
      if (err) {
        this.errorMsg = err;
      }
    } finally {
      this.saving = false;
    }
  }

  @Builder
  private sectionLabel(text: string) {
    Text(text)
      .fontSize(13)
      .fontWeight(FontWeight.Medium)
      .fontColor($r('app.color.text_secondary'))
      .width('100%')
      .padding({ left: 16, right: 16, top: 4, bottom: 2 })
  }

  @Builder
  private fieldRow(
    label: string,
    placeholder: string,
    value: string,
    onChange: (v: string) => void,
    inputType: InputType = InputType.Normal,
    isLast: boolean = false
  ) {
    Column() {
      Row({ space: 12 }) {
        Text(label)
          .fontSize(15)
          .fontColor($r('app.color.text_primary'))
          .width(86)
        TextInput({ text: value, placeholder: placeholder })
          .layoutWeight(1)
          .type(inputType)
          .showPasswordIcon(false)
          .fontSize(15)
          .fontColor($r('app.color.text_primary'))
          .placeholderColor($r('app.color.text_tertiary'))
          .backgroundColor(Color.Transparent)
          .padding({ left: 0, right: 0, top: 10, bottom: 10 })
          .onChange((val: string) => {
            onChange(val);
            this.markDirty();
          })
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 2, bottom: 2 })
      .alignItems(VerticalAlign.Center)

      if (!isLast) {
        Divider()
          .color($r('app.color.divider'))
          .strokeWidth(0.5)
          .margin({ left: 16, right: 16 })
      }
    }
  }

  build() {
    Column() {
      Scroll() {
        Column({ space: 14 }) {
          // Name card
          Column() {
            this.fieldRow(
              '名称',
              '例如：公司内网',
              this.name,
              (v: string) => { this.name = v; },
              InputType.Normal,
              true
            )
          }
          .width('100%')
          .borderRadius(18)
          .backgroundColor($r('app.color.surface_sheet_card'))

          // Interface section
          Column({ space: 6 }) {
            Row() {
              Text('接口')
                .fontSize(13)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('app.color.text_secondary'))
                .layoutWeight(1)
              Button('生成密钥对')
                .type(ButtonType.Normal)
                .fontSize(13)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('app.color.brand'))
                .backgroundColor(Color.Transparent)
                .borderRadius(8)
                .padding({ left: 8, right: 8, top: 2, bottom: 2 })
                .height(28)
                .hoverEffect(HoverEffect.Highlight)
                .onClick(() => this.handleGenerateKeys())
            }
            .width('100%')
            .padding({ left: 16, right: 12 })

            Column() {
              Column() {
                Row({ space: 12 }) {
                  Text('私钥')
                    .fontSize(15)
                    .fontColor($r('app.color.text_primary'))
                    .width(86)
                  TextInput({ text: this.privateKey, placeholder: 'Base64 私钥' })
                    .layoutWeight(1)
                    .type(this.showPrivateKey ? InputType.Normal : InputType.Password)
                    .showPasswordIcon(false)
                    .textAlign(TextAlign.Start)
                    .fontSize(14)
                    .fontColor($r('app.color.text_primary'))
                    .placeholderColor($r('app.color.text_tertiary'))
                    .backgroundColor(Color.Transparent)
                    .padding({ left: 0, right: 0, top: 10, bottom: 10 })
                    .onChange((val: string) => {
                      this.privateKey = val;
                      this.refreshDerivedPubKey();
                      this.markDirty();
                    })
                  Button() {
                    SymbolGlyph(this.showPrivateKey ? $r('sys.symbol.eye_slash') : $r('sys.symbol.eye'))
                      .fontSize(18)
                      .fontColor([$r('app.color.text_secondary')])
                      .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                  }
                  .type(ButtonType.Circle)
                  .width(34)
                  .height(34)
                  .backgroundColor(Color.Transparent)
                  .hoverEffect(HoverEffect.Highlight)
                  .onClick(() => { this.showPrivateKey = !this.showPrivateKey; })
                }
                .width('100%')
                .padding({ left: 16, right: 10, top: 2, bottom: 2 })

                if (this.derivedPubKey.length > 0) {
                  Row({ space: 12 }) {
                    Text('公钥')
                      .fontSize(13)
                      .fontColor($r('app.color.text_tertiary'))
                      .width(86)
                    Text(shortKey(this.derivedPubKey))
                      .fontSize(13)
                      .fontColor($r('app.color.text_secondary'))
                      .fontFeature("'tnum' 1")
                  }
                  .width('100%')
                  .padding({ left: 16, right: 16, bottom: 10 })
                }

                Divider()
                  .color($r('app.color.divider'))
                  .strokeWidth(0.5)
                  .margin({ left: 16, right: 16 })
              }

              this.fieldRow('地址', '10.9.0.3/24', this.address, (v: string) => { this.address = v; })
              this.fieldRow('DNS', '可选，如 223.5.5.5', this.dns, (v: string) => { this.dns = v; })
              this.fieldRow('MTU', '可选，576–1500', this.mtu, (v: string) => { this.mtu = v; }, InputType.Number, true)
            }
            .width('100%')
            .borderRadius(18)
            .backgroundColor($r('app.color.surface_sheet_card'))
          }
          .width('100%')

          // Peer section
          Column({ space: 6 }) {
            this.sectionLabel('对端')
            Column() {
              this.fieldRow('公钥', 'Base64 公钥', this.peerPublicKey, (v: string) => { this.peerPublicKey = v; })
              Column() {
                Row({ space: 12 }) {
                  Text('预共享密钥')
                    .fontSize(15)
                    .fontColor($r('app.color.text_primary'))
                    .width(86)
                  TextInput({ text: this.presharedKey, placeholder: '可选（PSK）' })
                    .layoutWeight(1)
                    .type(this.showPsk ? InputType.Normal : InputType.Password)
                    .showPasswordIcon(false)
                    .fontSize(14)
                    .fontColor($r('app.color.text_primary'))
                    .placeholderColor($r('app.color.text_tertiary'))
                    .backgroundColor(Color.Transparent)
                    .padding({ left: 0, right: 0, top: 10, bottom: 10 })
                    .onChange((val: string) => {
                      this.presharedKey = val;
                      this.markDirty();
                    })
                  Button() {
                    SymbolGlyph(this.showPsk ? $r('sys.symbol.eye_slash') : $r('sys.symbol.eye'))
                      .fontSize(18)
                      .fontColor([$r('app.color.text_secondary')])
                      .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                  }
                  .type(ButtonType.Circle)
                  .width(34)
                  .height(34)
                  .backgroundColor(Color.Transparent)
                  .hoverEffect(HoverEffect.Highlight)
                  .onClick(() => { this.showPsk = !this.showPsk; })
                }
                .width('100%')
                .padding({ left: 16, right: 10, top: 2, bottom: 2 })
                Divider()
                  .color($r('app.color.divider'))
                  .strokeWidth(0.5)
                  .margin({ left: 16, right: 16 })
              }
              this.fieldRow('允许 IP', '如 192.168.0.0/16', this.allowedIps, (v: string) => { this.allowedIps = v; })
              this.fieldRow('Endpoint', 'host:port', this.endpoint, (v: string) => { this.endpoint = v; })
              this.fieldRow('保活间隔', '可选，0 或留空为关闭', this.persistentKeepalive, (v: string) => { this.persistentKeepalive = v; }, InputType.Number, true)
            }
            .width('100%')
            .borderRadius(18)
            .backgroundColor($r('app.color.surface_sheet_card'))
          }
          .width('100%')

          if (this.errorMsg.length > 0) {
            Row({ space: 8 }) {
              SymbolGlyph($r('sys.symbol.exclamationmark_circle'))
                .fontSize(16)
                .fontColor([$r('app.color.status_failed')])
                .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              Text(this.errorMsg)
                .fontSize(13)
                .fontColor($r('app.color.status_failed'))
                .layoutWeight(1)
            }
            .width('100%')
            .padding({ left: 14, right: 14, top: 10, bottom: 10 })
            .borderRadius(12)
            .backgroundColor($r('app.color.status_failed_soft'))
          }

          Row({ space: 12 }) {
            Button('取消')
              .layoutWeight(1)
              .height(46)
              .fontSize(16)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.text_primary'))
              .backgroundColor($r('app.color.surface_sheet_card'))
              .borderRadius(23)
              .hoverEffect(HoverEffect.Highlight)
              .onClick(() => this.onCancel())

            Button(this.saving ? '保存中...' : '保存')
              .layoutWeight(1)
              .height(46)
              .fontSize(16)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.icon_fg_on_brand'))
              .backgroundColor($r('app.color.brand'))
              .borderRadius(23)
              .hoverEffect(HoverEffect.Highlight)
              .enabled(!this.saving)
              .onClick(() => { this.handleSaveClick(); })
          }
          .width('100%')
          .padding({ top: 6, bottom: 24 })
        }
        .width('100%')
        .constraintSize({ maxWidth: 680 })
        .padding({ left: 16, right: 16, top: 6, bottom: 12 })
      }
      .layoutWeight(1)
      .align(Alignment.TopStart)
      .scrollBar(BarState.Off)
      .nestedScroll({
        scrollForward: NestedScrollMode.PARENT_FIRST,
        scrollBackward: NestedScrollMode.SELF_FIRST,
      })
    }
    .width('100%')
    .layoutWeight(1)
  }
}
