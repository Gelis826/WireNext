import { common } from '@kit.AbilityKit';
import { picker, fileIo as fs } from '@kit.CoreFileKit';
import { unifiedDataChannel, uniformTypeDescriptor as utd } from '@kit.ArkData';
import { scanBarcode, scanCore } from '@kit.ScanKit';
import { util } from '@kit.ArkTS';
import { curves } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { appController, AppStore } from '../managers/AppController';
import {
  ManualTunnelDraft,
  OcAuthChallengePayload,
  OcCredentialsPayload,
  OvpnCredentialsPayload,
  OvpnSummaryMeta,
  PendingInteractionPayload,
  TunnelProfileVM,
  TunnelProtocol,
  TunnelState,
} from '../models/TunnelModels';
import { ImportSheetContent } from '../components/ImportSheet';
import { OpenVpnImportSheet } from '../components/OpenVpnImportSheet';
import { EasyTierEditorSheet } from '../components/EasyTierEditorSheet';
import { TailscaleEditorSheet } from '../components/TailscaleEditorSheet';
import { OpenConnectEditorSheet } from '../components/OpenConnectEditorSheet';
import { OpenConnectAuthSheet } from '../components/OpenConnectAuthSheet';
import { HeroTunnelCard } from '../components/HeroTunnelCard';
import { ProfileRowCard } from '../components/ProfileRowCard';
import { TunnelEditorSheet } from '../components/TunnelEditorSheet';
import { TunnelDetailSheet } from '../components/TunnelDetailSheet';
import { AboutDiagnosticsSheet } from '../components/AboutDiagnosticsSheet';
import { PrivacyConsentGate } from '../components/PrivacyConsentGate';
import {
  decodeQrFromImageUri,
  deriveQrTunnelName,
  pickQrImageUri,
} from '../utils/QrImageImporter';
import {
  readClipboardConfText,
  registerKnockShare,
  savePngBytesToGallery,
  shareConfViaSystemShare,
  unregisterKnockShare,
} from '../utils/ShareAndSaveHelper';
import { supportsImmersiveMaterial } from '../utils/HdsMaterialHelper';
import { diagLogs } from '../utils/LogBuffer';

const DOMAIN: number = 0x2026;
const TAG: string = 'IndexPage';

function emptyDraft(): ManualTunnelDraft {
  return {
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
}

@Entry
@ComponentV2
struct Index {
  private store: AppStore = appController.store;
  @Local showImportSheet: boolean = false;
  @Local showEditorSheet: boolean = false;
  @Local showOvpnSheet: boolean = false;
  @Local showEasyTierSheet: boolean = false;
  @Local showTailscaleSheet: boolean = false;
  @Local showOpenConnectSheet: boolean = false;
  @Local showOcAuthSheet: boolean = false;
  @Local showDetailSheet: boolean = false;
  @Local showAboutSheet: boolean = false;
  @Local editingId: string = '';
  @Local editorDraft: ManualTunnelDraft = emptyDraft();
  @Local editorDirty: boolean = false;
  @Local etDirty: boolean = false;
  @Local tsDirty: boolean = false;
  @Local ocDirty: boolean = false;
  @Local ocCredsOnly: boolean = false;
  @Local ocEditProfileId: string = '';
  @Local ocInitName: string = '';
  @Local ocInitServerUrl: string = '';
  @Local ocInitAuthGroup: string = '';
  @Local ocInitUsername: string = '';
  @Local ocInitAllowDtls: boolean = true;
  @Local ocHasExistingCert: boolean = false;
  @Local ocAuthChallenge: OcAuthChallengePayload = { banner: '', fields: [] };
  @Local ocAuthSubmitted: boolean = false;
  @Local ocAuthSessionGen: number = 0;
  @Local ocAuthChallengeId: number = 0;
  @Local ovpnDirty: boolean = false;
  @Local ovpnPendingName: string = '';
  @Local ovpnPendingText: string = '';
  @Local ovpnPendingSummary: OvpnSummaryMeta | undefined = undefined;
  @Local ovpnCredsOnly: boolean = false;
  @Local ovpnEditProfileId: string = '';
  @Local ovpnInitUser: string = '';
  @Local ovpnInitPass: string = '';
  @Local ovpnInitKeyPass: string = '';
  @Local detailProfileId: string = '';
  @Local qrRequestSeq: number = 0;
  @Local pendingSheetAction: string = '';
  @Local powerBtnScale: number = 1.0;
  @Local useHdsGlass: boolean = false;
  private titleDragDownX: number = 0;
  private titleDragDownY: number = 0;
  private titleDragArmed: boolean = false;
  private titleDragStarted: boolean = false;

  aboutToAppear(): void {
    this.useHdsGlass = supportsImmersiveMaterial();
    appController.setExternalActionListener(() => {
      this.processPendingExternalAction();
    });
    appController.setInteractionListener((item: PendingInteractionPayload) => {
      this.handlePendingInteraction(item);
    });
    this.processPendingExternalAction();
  }

  aboutToDisappear(): void {
    appController.setExternalActionListener(null);
    appController.setInteractionListener(null);
    unregisterKnockShare();
  }

  private handlePendingInteraction(item: PendingInteractionPayload): void {
    if (item.kind === 'auth_url' && item.authUrl) {
      const authUrl = item.authUrl;
      let hostLabel = '控制面';
      try {
        const sep = authUrl.indexOf('://');
        if (sep > 0) {
          const rest = authUrl.slice(sep + 3);
          const slash = rest.indexOf('/');
          hostLabel = slash > 0 ? rest.slice(0, slash) : rest;
        }
      } catch (_) {}
      this.getUIContext().showAlertDialog({
        title: 'Tailscale / Headscale 授权',
        message: `需要在系统浏览器中打开 ${hostLabel} 完成节点登录授权。`,
        autoCancel: true,
        alignment: DialogAlignment.Center,
        primaryButton: { value: '稍后', action: () => {} },
        secondaryButton: {
          value: '打开浏览器',
          fontColor: $r('app.color.brand'),
          action: () => {
            try {
              const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
              ctx.startAbility({
                action: 'ohos.want.action.viewData',
                uri: authUrl,
              }).catch(() => {
                this.toast('未能拉起浏览器，请检查系统默认浏览器设置');
              });
            } catch (_) {
              this.toast('未能拉起浏览器');
            }
          },
        },
      });
    } else if (item.kind === 'none') {
      if (this.showOcAuthSheet) {
        this.ocAuthSubmitted = true;
        this.showOcAuthSheet = false;
      }
      this.ocAuthSessionGen = 0;
      this.ocAuthChallengeId = 0;
    } else if (item.kind === 'cert_confirm' && item.certConfirm) {
      const cert = item.certConfirm;
      const tid = item.tunnelId;
      const sGen = item.sessionGen ?? 0;
      const cId = item.challengeId ?? cert.challengeId ?? 0;
      this.getUIContext().showAlertDialog({
        title: '确认服务端证书指纹',
        message: `网关 ${cert.host}:${cert.port} 的证书未受系统 CA 信任（${cert.reason}）。\n\nSHA-256 指纹：\n${cert.sha256}\n\n仅在确认指纹来自您自建或企业网关时点击信任。`,
        autoCancel: false,
        alignment: DialogAlignment.Center,
        primaryButton: {
          value: '拒绝并断开',
          fontColor: $r('app.color.status_failed'),
          action: () => {
            appController.confirmServerCert(tid, cert.sha256, false, sGen, cId).catch(() => {});
          },
        },
        secondaryButton: {
          value: '信任并继续',
          fontColor: $r('app.color.brand'),
          action: () => {
            appController.confirmServerCert(tid, cert.sha256, true, sGen, cId).catch(() => {});
          },
        },
      });
    } else if (item.kind === 'auth_challenge' && item.authChallenge) {
      this.ocAuthChallenge = item.authChallenge;
      this.ocAuthSessionGen = item.sessionGen ?? 0;
      this.ocAuthChallengeId = item.challengeId ?? item.authChallenge.challengeId ?? 0;
      this.ocAuthSubmitted = false;
      this.showOcAuthSheet = true;
    }
  }

  @Computed
  get isWideSplitMode(): boolean {
    return this.store.isWideSplit;
  }

  @Monitor('isWideSplitMode')
  onWideSplitChanged(): void {
    if (this.isWideSplitMode) {
      if (this.showDetailSheet) {
        this.showDetailSheet = false;
      }
      unregisterKnockShare();
    }
  }

  @Computed
  get heroProfile(): TunnelProfileVM | undefined {
    if (this.store.selectedId) {
      const sel = this.store.profiles.find((p) => p.id === this.store.selectedId);
      if (sel) {
        return sel;
      }
    }
    const activeId = this.store.telemetry.activeTunnelId;
    if (activeId) {
      const active = this.store.profiles.find((p) => p.id === activeId);
      if (active) {
        return active;
      }
    }
    return this.store.profiles.length > 0 ? this.store.profiles[0] : undefined;
  }

  @Computed
  get heroState(): number {
    const hp = this.heroProfile;
    if (!hp) {
      return TunnelState.DISCONNECTED;
    }
    if (this.store.telemetry.activeTunnelId === hp.id) {
      return this.store.telemetry.state;
    }
    return TunnelState.DISCONNECTED;
  }

  @Computed
  get detailProfile(): TunnelProfileVM | undefined {
    return this.store.profiles.find((p) => p.id === this.detailProfileId) ?? this.heroProfile;
  }

  @Computed
  get isWideSheet(): boolean {
    return this.store.breakPoint === 'md' || this.store.breakPoint === 'lg';
  }

  @Computed
  get sheetPreferType(): SheetType {
    return this.isWideSheet ? SheetType.CENTER : SheetType.BOTTOM;
  }

  @Computed
  get importSheetPreferType(): SheetType {
    return this.isWideSheet ? SheetType.POPUP : SheetType.BOTTOM;
  }

  @Computed
  get leftPaneWidthVp(): number {
    if (this.store.breakPoint === 'lg') {
      return 376;
    }
    return Math.min(340, Math.max(300, Math.round(this.store.windowWidthVp * 0.42)));
  }

  @Computed
  get rightPaneWidthVp(): number {
    return Math.max(0, this.store.windowWidthVp - this.leftPaneWidthVp - this.store.leftInsetVp - this.store.rightInsetVp - 1);
  }

  @Computed
  get fusedBarHeightVp(): number {
    if (!this.store.isFreeWindowDecorHidden) {
      return 58;
    }
    if (this.store.decorHeightVp > 0) {
      return Math.max(48, Math.min(64, this.store.decorHeightVp));
    }
    return 56;
  }

  @Computed
  get titleBtnClearanceVp(): number {
    if (!this.store.isFreeWindowDecorHidden) {
      return Math.max(20, this.store.rightInsetVp + 16);
    }
    const occupiedVp = this.store.titleBtnRightVp > 0
      ? this.store.titleBtnRightVp + this.store.titleBtnMarginRightVp
      : (this.store.is2in1 ? 132 : 0);
    const breatheVp = this.store.windowWidthVp < 420 ? 8 : 12;
    return occupiedVp > 0 ? occupiedVp + breatheVp : Math.max(20, this.store.rightInsetVp + 16);
  }

  @Computed
  get effectiveTopInsetVp(): number {
    // When fused immersive decor bar is active on 2in1 / tablet freeform, content starts at y=0
    return (this.store.isFreeWindowDecorHidden || this.store.is2in1) ? 0 : this.store.topInsetVp;
  }

  @Computed
  get singleHeaderRightInsetVp(): number {
    if (this.store.isFreeWindowDecorHidden) {
      // In dual-pane split with profiles, the 3 floating buttons sit above the RIGHT pane, not the left pane
      if (this.store.isWideSplit && this.store.profiles.length > 0) {
        return 16;
      }
      return this.titleBtnClearanceVp;
    }
    return Math.max(20, this.store.rightInsetVp + 16);
  }

  private handleTitleBarTouch(event: TouchEvent): void {
    if (!this.store.isFreeWindowDecorHidden) {
      return;
    }
    const touch = event.touches && event.touches.length > 0 ? event.touches[0] : undefined;
    if (!touch) {
      return;
    }
    if (event.type === TouchType.Down) {
      this.titleDragDownX = touch.windowX;
      this.titleDragDownY = touch.windowY;
      this.titleDragStarted = false;
      this.titleDragArmed = true;
    } else if (event.type === TouchType.Move) {
      if (this.titleDragArmed && !this.titleDragStarted) {
        const dx = touch.windowX - this.titleDragDownX;
        const dy = touch.windowY - this.titleDragDownY;
        // 6vp threshold prevents micro-jitter during double-click from starting a window drag
        if (dx * dx + dy * dy >= 36) {
          this.titleDragStarted = true;
          this.titleDragArmed = false;
          appController.startWindowMoving();
        }
      }
    } else if (event.type === TouchType.Up || event.type === TouchType.Cancel) {
      this.titleDragArmed = false;
      this.titleDragStarted = false;
    }
  }

  private toast(msg: string): void {
    try {
      this.getUIContext().getPromptAction().openToast({ message: msg, duration: 2400 });
    } catch (_) {}
  }

  private async processPendingExternalAction(): Promise<void> {
    if (this.store.loading) {
      return;
    }
    const item = appController.consumeExternalAction();
    if (!item) {
      return;
    }
    hilog.info(DOMAIN, TAG, 'Processing external action=%{public}s', item.action);
    if (item.action === 'toggle_default') {
      const targetId =
        item.payload && this.store.profiles.some((p) => p.id === item.payload)
          ? item.payload
          : (this.heroProfile?.id ?? '');
      if (targetId) {
        await this.handleToggle(targetId);
      } else {
        this.showImportSheet = true;
      }
    } else if (item.action === 'disconnect_vpn') {
      await appController.disconnectActiveFromNotification();
    } else if (item.action === 'scan_qr') {
      await this.handleScanQr();
    } else if (item.action === 'import_qr_image') {
      await this.handlePickQrImage();
    } else if (item.action === 'open_conf_uri' && item.payload) {
      await this.importFromFileUri(item.payload);
    }
  }

  private animatePowerPress(): void {
    this.getUIContext().animateTo({ curve: curves.springMotion(0.32, 0.72) }, () => {
      this.powerBtnScale = 0.92;
    });
    setTimeout(() => {
      this.getUIContext().animateTo({ curve: curves.springMotion(0.32, 0.72) }, () => {
        this.powerBtnScale = 1.0;
      });
    }, 90);
  }

  private confirmSwitchTunnel(
    activeTunnel: TunnelProfileVM,
    target: TunnelProfileVM,
    closeDetail: boolean
  ): void {
    this.getUIContext().showAlertDialog({
      title: '切换隧道',
      message: `当前已连接「${activeTunnel.name}」，是否断开并重新连接到「${target.name}」？`,
      autoCancel: true,
      alignment: DialogAlignment.Center,
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: {
        value: '断开并切换',
        fontColor: $r('app.color.brand'),
        action: async () => {
          if (closeDetail && !this.store.isWideSplit) {
            this.showDetailSheet = false;
          }
          this.detailProfileId = target.id;
          this.animatePowerPress();
          const err = await appController.switchAndConnectTunnel(target.id);
          if (err) {
            this.toast(err);
          }
        },
      },
    });
  }

  private handleSelectRow(id: string): void {
    if (this.store.actionBusy) {
      return;
    }
    if (this.store.isWideSplit) {
      // In dual-pane mode, clicking a row always previews details inline without disconnecting the live tunnel
      this.detailProfileId = id;
      this.bindKnockShareForProfile(id);
      if (!appController.getActiveLiveTunnel()) {
        appController.selectProfile(id);
      }
      return;
    }
    const activeTunnel = appController.getActiveLiveTunnel();
    const target = appController.getProfileById(id);
    if (activeTunnel && target && activeTunnel.id !== id) {
      this.confirmSwitchTunnel(activeTunnel, target, false);
      return;
    }
    appController.selectProfile(id);
    this.detailProfileId = id;
  }

  private handleOpenQrFromRow(id: string): void {
    this.detailProfileId = id;
    if (!this.store.isWideSplit) {
      this.bindKnockShareForProfile(id);
      this.showDetailSheet = true;
    }
    this.qrRequestSeq += 1;
  }

  private async handleSaveQrFile(pngBytes: ArrayBuffer, name: string): Promise<void> {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const docPicker = new picker.DocumentViewPicker(ctx);
      const safeName = name.replace(/[^\w\u4e00-\u9fa5\-]/g, '_') || 'wirenext';
      const uris = await docPicker.save({
        newFileNames: [`${safeName}_wg.png`],
      });
      if (!uris || uris.length === 0) {
        return;
      }
      const file = await fs.open(uris[0], fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      try {
        await fs.write(file.fd, pngBytes, { offset: 0, length: pngBytes.byteLength });
      } finally {
        await fs.close(file);
      }
      this.toast('二维码已另存为 PNG');
    } catch (err) {
      const msg = err instanceof Error ? err.message : '保存失败';
      hilog.warn(DOMAIN, TAG, 'save qr file failed: %{public}s', msg);
      this.toast(msg);
    }
  }

  private async handleDropImport(event: DragEvent): Promise<void> {
    try {
      const data = event.getData();
      if (!data) {
        return;
      }
      const records = data.getRecords();
      if (!records || records.length === 0) {
        return;
      }
      for (const rec of records) {
        const recType = rec.getType();
        if (recType === utd.UniformDataType.FILE_URI || recType === utd.UniformDataType.FILE || recType === utd.UniformDataType.IMAGE) {
          const fileRec = rec as unifiedDataChannel.File;
          if (fileRec.uri) {
            await this.importFromFileUri(fileRec.uri);
            return;
          }
        } else if (recType === utd.UniformDataType.PLAIN_TEXT) {
          const txtRec = rec as unifiedDataChannel.PlainText;
          const raw = (txtRec.textContent ?? '').trim();
          if (raw.includes('[Interface]') && raw.includes('[Peer]')) {
            const defaultName = `拖入隧道 ${this.store.profiles.length + 1}`;
            await appController.importConfigText(defaultName, raw);
            this.toast(`已导入「${defaultName}」`);
            return;
          }
          if (raw.includes('remote ') && (raw.includes('dev tun') || raw.includes('<ca>'))) {
            await this.stageOpenVpnImport(`拖入 OpenVPN ${this.store.profiles.length + 1}`, raw);
            return;
          }
          if (raw.includes('[network_identity]')) {
            const defaultName = `拖入 Mesh ${this.store.profiles.length + 1}`;
            await appController.importEasyTierProfile(defaultName, raw);
            this.toast(`已导入「${defaultName}」`);
            return;
          }
        }
      }
      this.toast('请拖入 .conf / .ovpn / .toml 配置或二维码图片');
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'drop import failed: %{public}s', JSON.stringify(err));
      this.toast('拖入导入失败');
    }
  }

  private handleGlobalKeyEvent(event: KeyEvent): void {
    if (event.type !== KeyType.Down) {
      return;
    }
    const key = (event.keyText ?? '').toUpperCase();
    // Esc closes topmost sheet
    if (event.keyCode === 2070 || key === 'KEYCODE_ESCAPE' || key === 'ESCAPE') {
      if (this.showImportSheet) {
        this.showImportSheet = false;
      } else if (this.showAboutSheet) {
        this.showAboutSheet = false;
      } else if (this.showOcAuthSheet) {
        this.showOcAuthSheet = false;
      } else if (this.showTailscaleSheet) {
        if (!this.tsDirty) {
          this.showTailscaleSheet = false;
        }
      } else if (this.showOpenConnectSheet) {
        if (!this.ocDirty) {
          this.showOpenConnectSheet = false;
        }
      } else if (this.showEasyTierSheet) {
        if (!this.etDirty) {
          this.showEasyTierSheet = false;
        }
      } else if (this.showOvpnSheet) {
        if (!this.ovpnDirty) {
          this.showOvpnSheet = false;
        }
      } else if (this.showEditorSheet) {
        if (!this.editorDirty) {
          this.showEditorSheet = false;
        }
      } else if (this.showDetailSheet) {
        this.showDetailSheet = false;
      }
      return;
    }
    const ctrlPressed =
      typeof event.getModifierKeyState === 'function' &&
      (event.getModifierKeyState(['Ctrl']) || event.getModifierKeyState(['Fn']));
    if (!ctrlPressed || this.showEditorSheet) {
      return;
    }
    if (key === 'KEYCODE_N' || key === 'N') {
      this.editingId = '';
      this.editorDraft = emptyDraft();
      this.editorDirty = false;
      this.showEditorSheet = true;
    } else if (key === 'KEYCODE_O' || key === 'O') {
      this.handlePickConfFile();
    } else if (key === 'KEYCODE_R' || key === 'R') {
      if (appController.getActiveLiveTunnel()) {
        appController.reconnectActive().then((err: string) => {
          this.toast(err || '已发起重连');
        }).catch(() => {});
      }
    }
  }

  private async handleToggle(id: string): Promise<void> {
    if (this.store.actionBusy) {
      return;
    }
    const activeTunnel = appController.getActiveLiveTunnel();
    const target = appController.getProfileById(id);
    if (activeTunnel && target && activeTunnel.id !== id) {
      this.confirmSwitchTunnel(activeTunnel, target, this.showDetailSheet);
      return;
    }
    this.animatePowerPress();
    const err = await appController.toggleTunnel(id);
    if (err) {
      this.toast(err);
    }
  }

  private async importFromFileUri(uri: string): Promise<void> {
    try {
      const lowerUri = uri.toLowerCase();
      if (
        lowerUri.endsWith('.png') ||
        lowerUri.endsWith('.jpg') ||
        lowerUri.endsWith('.jpeg') ||
        lowerUri.endsWith('.webp') ||
        lowerUri.endsWith('.bmp')
      ) {
        await this.importFromQrImageUri(uri);
        return;
      }
      const file = await fs.open(uri, fs.OpenMode.READ_ONLY);
      let content = '';
      try {
        const st = await fs.stat(file.fd);
        if (st.size <= 0 || st.size > 1024 * 1024) {
          throw new Error('配置文件大小无效');
        }
        const buf = new ArrayBuffer(st.size);
        await fs.read(file.fd, buf, { offset: 0, length: st.size });
        const decoder = util.TextDecoder.create('utf-8');
        content = decoder.decodeToString(new Uint8Array(buf));
      } finally {
        await fs.close(file);
      }

      const fileName = decodeURIComponent(uri.split('/').pop() ?? 'WireNext');
      const tunnelName = fileName.replace(/\.(conf|ovpn|toml|txt)$/i, '').trim() || 'WireNext';
      hilog.info(DOMAIN, TAG, 'Importing profile name=%{public}s size=%{public}d', tunnelName, content.length);
      if (lowerUri.endsWith('.ovpn') || (content.includes('remote ') && (content.includes('dev tun') || content.includes('<ca>')))) {
        await this.stageOpenVpnImport(tunnelName, content);
        return;
      }
      if (lowerUri.endsWith('.toml') || content.includes('[network_identity]')) {
        await appController.importEasyTierProfile(tunnelName, content);
        this.toast(`已导入「${tunnelName}」`);
        return;
      }
      await appController.importConfigText(tunnelName, content);
      this.toast(`已导入「${tunnelName}」`);
    } catch (err) {
      const msg = err instanceof Error ? err.message : '导入失败';
      hilog.warn(DOMAIN, TAG, 'import file failed: %{public}s', msg);
      diagLogs.add('W', TAG, `Import file failed: ${msg}`);
      this.toast(msg);
    }
  }

  private async stageOpenVpnImport(name: string, ovpnText: string): Promise<void> {
    const parsed = await appController.parseProtocolProfile('openvpn', ovpnText);
    if (!parsed.ok || !parsed.summary) {
      throw new Error(parsed.error || 'OpenVPN 配置解析失败');
    }
    this.ovpnPendingName = name;
    this.ovpnPendingText = ovpnText;
    this.ovpnPendingSummary = parsed.summary as OvpnSummaryMeta;
    this.ovpnCredsOnly = false;
    this.ovpnEditProfileId = '';
    this.ovpnInitUser = '';
    this.ovpnInitPass = '';
    this.ovpnInitKeyPass = '';
    this.ovpnDirty = false;
    if (this.showImportSheet) {
      this.pendingSheetAction = 'openOvpn';
      this.showImportSheet = false;
    } else {
      this.showOvpnSheet = true;
    }
  }

  private async openEditOvpnCredentials(id: string): Promise<void> {
    const prof = appController.getProfileById(id);
    if (!prof) {
      return;
    }
    const existing = await appController.readOpenVpnCredentials(id);
    this.ovpnPendingName = prof.name;
    this.ovpnPendingText = '';
    this.ovpnPendingSummary = prof.ovpnSummary;
    this.ovpnCredsOnly = true;
    this.ovpnEditProfileId = id;
    this.ovpnInitUser = existing?.username ?? '';
    this.ovpnInitPass = existing?.password ?? '';
    this.ovpnInitKeyPass = existing?.privateKeyPassword ?? '';
    this.ovpnDirty = false;
    if (this.store.isWideSplit && !this.showDetailSheet) {
      this.showOvpnSheet = true;
    } else {
      this.pendingSheetAction = 'openOvpn';
      this.showDetailSheet = false;
    }
  }

  private openNewEasyTierSheet(): void {
    this.etDirty = false;
    this.pendingSheetAction = 'openEasyTier';
    this.showImportSheet = false;
  }

  private openNewTailscaleSheet(): void {
    this.tsDirty = false;
    this.pendingSheetAction = 'openTailscale';
    this.showImportSheet = false;
  }

  private openNewOpenConnectSheet(): void {
    this.ocCredsOnly = false;
    this.ocEditProfileId = '';
    this.ocInitName = '';
    this.ocInitServerUrl = '';
    this.ocInitAuthGroup = '';
    this.ocInitUsername = '';
    this.ocInitAllowDtls = true;
    this.ocHasExistingCert = false;
    this.ocDirty = false;
    this.pendingSheetAction = 'openOpenConnect';
    this.showImportSheet = false;
  }

  private async openEditOcCredentials(id: string): Promise<void> {
    const prof = appController.getProfileById(id);
    if (!prof) {
      return;
    }
    const existing = await appController.readOpenConnectCredentials(id);
    this.ocCredsOnly = true;
    this.ocEditProfileId = id;
    this.ocInitName = prof.name;
    this.ocInitServerUrl = prof.openconnectSummary?.serverUrl ?? '';
    this.ocInitAuthGroup = existing?.authGroup ?? prof.openconnectSummary?.authGroup ?? '';
    this.ocInitUsername = existing?.username ?? prof.openconnectSummary?.username ?? '';
    this.ocInitAllowDtls = prof.openconnectSummary?.allowDtls ?? true;
    this.ocHasExistingCert = prof.hasPresharedKey;
    this.ocDirty = false;
    if (this.store.isWideSplit && !this.showDetailSheet) {
      this.showOpenConnectSheet = true;
    } else {
      this.pendingSheetAction = 'openOpenConnect';
      this.showDetailSheet = false;
    }
  }

  private confirmClearOcTrust(id: string): void {
    this.getUIContext().showAlertDialog({
      title: '清除已信任证书',
      message: '清除后下次连接该网关时将重新校验并提示确认 SHA-256 指纹。',
      autoCancel: true,
      alignment: DialogAlignment.Center,
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: {
        value: '清除',
        fontColor: $r('app.color.status_failed'),
        action: async () => {
          await appController.updateOpenConnectTrustedCert(id, '');
          this.toast('已清除证书信任');
        },
      },
    });
  }

  private async handlePickConfFile(protocol: TunnelProtocol = 'wireguard'): Promise<void> {
    this.showImportSheet = false;
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const docPicker = new picker.DocumentViewPicker(ctx);
      const filter = protocol === 'openvpn'
        ? ['OpenVPN 配置|.ovpn,.txt', '所有文件 (*.*)|.*']
        : (protocol === 'easytier'
          ? ['EasyTier 配置|.toml,.txt', '所有文件 (*.*)|.*']
          : ['隧道配置与二维码|.conf,.ovpn,.toml,.txt,.png,.jpg,.jpeg,.webp,.bmp', '所有文件 (*.*)|.*']);
      const uris = await docPicker.select({
        maxSelectNumber: 1,
        fileSuffixFilters: filter,
      });
      if (!uris || uris.length === 0) {
        return;
      }
      await this.importFromFileUri(uris[0]);
    } catch (err) {
      const msg = err instanceof Error ? err.message : '导入失败';
      hilog.warn(DOMAIN, TAG, 'pick file failed: %{public}s', msg);
      this.toast(msg);
    }
  }

  private async handlePasteConfig(protocol: TunnelProtocol = 'wireguard'): Promise<void> {
    this.showImportSheet = false;
    try {
      const text = await readClipboardConfText();
      if (!text) {
        this.toast('剪贴板为空');
        return;
      }
      if (protocol === 'openvpn') {
        await this.stageOpenVpnImport(`OpenVPN ${this.store.profiles.length + 1}`, text);
        return;
      }
      if (protocol === 'easytier') {
        const defaultName = `EasyTier ${this.store.profiles.length + 1}`;
        await appController.importEasyTierProfile(defaultName, text);
        this.toast(`已导入「${defaultName}」`);
        return;
      }
      if (protocol === 'tailscale') {
        const defaultName = `Tailscale ${this.store.profiles.length + 1}`;
        await appController.importTailscaleProfile(defaultName, text);
        this.toast(`已导入「${defaultName}」`);
        return;
      }
      if (protocol === 'openconnect') {
        const defaultName = `OpenConnect ${this.store.profiles.length + 1}`;
        const rawCfg = text.trim().startsWith('{') ? text : JSON.stringify({ serverUrl: text.trim(), allowDtls: true });
        await appController.importOpenConnectProfile(defaultName, rawCfg);
        this.toast(`已导入「${defaultName}」`);
        return;
      }
      if (!text.includes('[Interface]') || !text.includes('[Peer]')) {
        this.toast('剪贴板内容不是有效的 WireGuard 配置');
        return;
      }
      const defaultName = `剪贴板隧道 ${this.store.profiles.length + 1}`;
      await appController.importConfigText(defaultName, text);
      this.toast(`已导入「${defaultName}」`);
    } catch (err) {
      const msg = err instanceof Error ? err.message : '读取剪贴板失败';
      hilog.warn(DOMAIN, TAG, 'paste config failed: %{public}s', msg);
      this.toast(msg);
    }
  }

  private async importFromQrImageUri(uri: string): Promise<void> {
    const raw = (await decodeQrFromImageUri(uri)).trim();
    if (!raw.includes('[Interface]') || !raw.includes('[Peer]')) {
      this.toast('图片中的二维码不是有效的 WireGuard 配置');
      return;
    }
    const tunnelName = deriveQrTunnelName(uri, this.store.profiles);
    await appController.importConfigText(tunnelName, raw);
    hilog.info(DOMAIN, TAG, 'Imported QR profile name=%{public}s', tunnelName);
    this.toast(`已导入「${tunnelName}」`);
  }

  private async handlePickQrImage(): Promise<void> {
    this.showImportSheet = false;
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const uri = await pickQrImageUri(ctx);
      if (!uri) {
        return;
      }
      hilog.info(DOMAIN, TAG, 'QR image selected uri=%{public}s', uri);
      await this.importFromQrImageUri(uri);
    } catch (err) {
      const msg = err instanceof Error ? err.message : '识别图片二维码失败';
      hilog.warn(DOMAIN, TAG, 'import qr image failed: %{public}s', msg);
      this.toast(msg);
    }
  }

  private async handleScanQr(): Promise<void> {
    this.showImportSheet = false;
    try {
      const options: scanBarcode.ScanOptions = {
        scanTypes: [scanCore.ScanType.QR_CODE],
        enableMultiMode: false,
        enableAlbum: true,
      };
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const result: scanBarcode.ScanResult = await scanBarcode.startScanForResult(ctx, options);
      const raw = (result?.originalValue ?? '').trim();
      if (!raw) {
        return;
      }
      if (!raw.includes('[Interface]') || !raw.includes('[Peer]')) {
        this.toast('二维码不是有效的 WireGuard 配置');
        return;
      }
      const defaultName = `扫码隧道 ${this.store.profiles.length + 1}`;
      await appController.importConfigText(defaultName, raw);
      this.toast(`已导入「${defaultName}」`);
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'scan qr unavailable: %{public}s', JSON.stringify(err));
      this.toast('当前设备不支持扫码，请改用图片识别或粘贴配置');
    }
  }

  private openNewEditor(): void {
    this.editingId = '';
    this.editorDraft = emptyDraft();
    this.editorDirty = false;
    this.pendingSheetAction = 'openEditor';
    this.showImportSheet = false;
  }

  private async openEditFromDetail(id: string): Promise<void> {
    try {
      const draft = await appController.loadDraftForEdit(id);
      this.editingId = id;
      this.editorDraft = draft;
      this.editorDirty = false;
      if (this.store.isWideSplit && !this.showDetailSheet) {
        this.showEditorSheet = true;
      } else {
        this.pendingSheetAction = 'openEditor';
        this.showDetailSheet = false;
      }
    } catch (err) {
      this.toast(err instanceof Error ? err.message : '读取配置失败');
    }
  }

  private confirmShare(id: string): void {
    const prof = appController.getProfileById(id);
    if (!prof) {
      return;
    }
    this.getUIContext().showAlertDialog({
      title: '分享配置文件',
      message: '将通过系统分享面板发送包含明文私钥的 .conf 文件，请确认接收方安全可信。',
      autoCancel: true,
      alignment: DialogAlignment.Center,
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: {
        value: '继续分享',
        fontColor: $r('app.color.brand'),
        action: async () => {
          try {
            const confText = await appController.exportConfigText(id);
            const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
            const ok = await shareConfViaSystemShare(ctx, prof.name, confText);
            if (!ok) {
              this.toast('当前设备暂不支持系统分享面板，可改用导出 .conf');
            }
          } catch (err) {
            this.toast(err instanceof Error ? err.message : '分享失败');
          }
        },
      },
    });
  }

  private async handleSaveQrPng(pngBytes: ArrayBuffer, name: string): Promise<void> {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      await savePngBytesToGallery(ctx, pngBytes, `${name}_wg`);
      this.toast('二维码已保存到相册');
    } catch (err) {
      const msg = err instanceof Error ? err.message : '保存失败';
      hilog.warn(DOMAIN, TAG, 'save qr png failed: %{public}s', msg);
      this.toast('保存失败，当前设备可能不支持相册写入');
    }
  }

  private confirmExport(id: string): void {
    const prof = appController.getProfileById(id);
    if (!prof) {
      return;
    }
    const ext = prof.protocol === 'openvpn'
      ? '.ovpn'
      : (prof.protocol === 'easytier'
        ? '.toml'
        : (prof.protocol === 'tailscale' || prof.protocol === 'openconnect' ? '.json' : '.conf'));
    this.getUIContext().showAlertDialog({
      title: '导出配置文件',
      message: `导出的 ${ext} 文件可能包含敏感密钥或凭据，请妥善保管并避免在不安全渠道传输。`,
      autoCancel: true,
      alignment: DialogAlignment.Center,
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: {
        value: '继续导出',
        fontColor: $r('app.color.brand'),
        action: () => {
          this.performExport(id, prof.name, ext);
        },
      },
    });
  }

  private async performExport(id: string, name: string, ext: string = '.conf'): Promise<void> {
    try {
      const confText = await appController.exportConfigText(id);
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const docPicker = new picker.DocumentViewPicker(ctx);
      const safeName = name.replace(/[^\w\u4e00-\u9fa5\-]/g, '_') || 'wirenext';
      const uris = await docPicker.save({
        newFileNames: [`${safeName}${ext}`],
      });
      if (!uris || uris.length === 0) {
        return;
      }
      const file = await fs.open(uris[0], fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      try {
        const bytes = util.TextEncoder.create().encodeInto(confText);
        await fs.write(file.fd, bytes.buffer as ArrayBuffer, { offset: bytes.byteOffset, length: bytes.byteLength });
      } finally {
        await fs.close(file);
      }
      this.toast('配置已导出');
    } catch (err) {
      this.toast(err instanceof Error ? err.message : '导出失败');
    }
  }

  private confirmDelete(id: string): void {
    const prof = appController.getProfileById(id);
    if (!prof) {
      return;
    }
    this.getUIContext().showAlertDialog({
      title: '删除隧道',
      message: `确定删除「${prof.name}」吗？相关加密密钥将一并清除。`,
      autoCancel: true,
      alignment: DialogAlignment.Center,
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: {
        value: '删除',
        fontColor: $r('app.color.status_failed'),
        action: async () => {
          const deleted = await appController.deleteProfile(id);
          if (!deleted) {
            this.toast(this.store.telemetry.errorMessage || '当前正忙，请稍后重试');
            return;
          }
          if (this.detailProfileId === id) {
            this.detailProfileId = '';
          }
          this.showDetailSheet = false;
          this.toast('已删除');
        },
      },
    });
  }

  private openPendingSheet(): void {
    const next = this.pendingSheetAction;
    this.pendingSheetAction = '';
    if (next === 'openEditor') {
      this.showEditorSheet = true;
    } else if (next === 'openOvpn') {
      this.showOvpnSheet = true;
    } else if (next === 'openEasyTier') {
      this.showEasyTierSheet = true;
    } else if (next === 'openTailscale') {
      this.showTailscaleSheet = true;
    } else if (next === 'openOpenConnect') {
      this.showOpenConnectSheet = true;
    }
  }

  private bindKnockShareForProfile(id: string): void {
    const prof = appController.getProfileById(id);
    if (!prof) {
      return;
    }
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    registerKnockShare(ctx, prof.name, () => appController.exportConfigText(id));
  }

  @Builder
  private importSheetBuilder() {
    ImportSheetContent({
      is2in1: this.store.is2in1,
      onPickFile: (protocol: TunnelProtocol) => { this.handlePickConfFile(protocol); },
      onPickQrImage: () => { this.handlePickQrImage(); },
      onScanQr: () => { this.handleScanQr(); },
      onPasteConfig: (protocol: TunnelProtocol) => { this.handlePasteConfig(protocol); },
      onCreateManual: () => { this.openNewEditor(); },
      onCreateEasyTier: () => { this.openNewEasyTierSheet(); },
      onCreateTailscale: () => { this.openNewTailscaleSheet(); },
      onCreateOpenConnect: () => { this.openNewOpenConnectSheet(); },
    })
  }

  private confirmDiscardAndClose(
    dirty: boolean,
    resetDirty: () => void,
    closeFn: () => void,
    message: string
  ): void {
    if (!dirty) {
      resetDirty();
      closeFn();
      return;
    }
    this.getUIContext().showAlertDialog({
      title: '放弃未保存内容？',
      message: message,
      autoCancel: true,
      alignment: DialogAlignment.Center,
      primaryButton: { value: '继续编辑', action: () => {} },
      secondaryButton: {
        value: '放弃',
        fontColor: $r('app.color.status_failed'),
        action: () => {
          resetDirty();
          closeFn();
        },
      },
    });
  }

  @Builder
  private ovpnSheetBuilder() {
    OpenVpnImportSheet({
      initialName: this.ovpnPendingName,
      ovpnText: this.ovpnPendingText,
      summary: this.ovpnPendingSummary,
      credentialsOnly: this.ovpnCredsOnly,
      initialUsername: this.ovpnInitUser,
      initialPassword: this.ovpnInitPass,
      initialKeyPassword: this.ovpnInitKeyPass,
      onDirtyChange: (dirty: boolean) => { this.ovpnDirty = dirty; },
      onCancel: () => {
        this.confirmDiscardAndClose(
          this.ovpnDirty,
          () => { this.ovpnDirty = false; },
          () => { this.showOvpnSheet = false; },
          '关闭将丢失当前填写的认证凭据或名称修改。'
        );
      },
      onSaveImport: async (name: string, ovpnText: string, creds: OvpnCredentialsPayload): Promise<void> => {
        await appController.importOpenVpnProfile(name, ovpnText, creds);
        this.ovpnDirty = false;
        this.showOvpnSheet = false;
        this.toast(`已导入「${name}」`);
      },
      onSaveCredentials: async (creds: OvpnCredentialsPayload): Promise<void> => {
        if (this.ovpnEditProfileId) {
          await appController.updateOpenVpnCredentials(this.ovpnEditProfileId, creds);
        }
        this.ovpnDirty = false;
        this.showOvpnSheet = false;
        this.toast('已更新认证凭据');
      },
    })
  }

  @Builder
  private easyTierSheetBuilder() {
    EasyTierEditorSheet({
      onDirtyChange: (dirty: boolean) => { this.etDirty = dirty; },
      onCancel: () => {
        this.confirmDiscardAndClose(
          this.etDirty,
          () => { this.etDirty = false; },
          () => { this.showEasyTierSheet = false; },
          '关闭将丢失当前填写的组网参数。'
        );
      },
      onSave: async (name: string, configJson: string): Promise<void> => {
        await appController.importEasyTierProfile(name, configJson);
        this.etDirty = false;
        this.showEasyTierSheet = false;
        this.toast(`已创建「${name}」`);
      },
    })
  }

  @Builder
  private tailscaleSheetBuilder() {
    TailscaleEditorSheet({
      onDirtyChange: (dirty: boolean) => { this.tsDirty = dirty; },
      onCancel: () => {
        this.confirmDiscardAndClose(
          this.tsDirty,
          () => { this.tsDirty = false; },
          () => { this.showTailscaleSheet = false; },
          '关闭将丢失当前填写的 Tailscale / Headscale 参数。'
        );
      },
      onSave: async (name: string, configJson: string): Promise<void> => {
        await appController.importTailscaleProfile(name, configJson);
        this.tsDirty = false;
        this.showTailscaleSheet = false;
        this.toast(`已创建「${name}」`);
      },
    })
  }

  @Builder
  private openConnectSheetBuilder() {
    OpenConnectEditorSheet({
      credentialsOnly: this.ocCredsOnly,
      initialName: this.ocInitName,
      initialServerUrl: this.ocInitServerUrl,
      initialAuthGroup: this.ocInitAuthGroup,
      initialUsername: this.ocInitUsername,
      initialAllowDtls: this.ocInitAllowDtls,
      hasExistingCert: this.ocHasExistingCert,
      onDirtyChange: (dirty: boolean) => { this.ocDirty = dirty; },
      onCancel: () => {
        this.confirmDiscardAndClose(
          this.ocDirty,
          () => { this.ocDirty = false; },
          () => { this.showOpenConnectSheet = false; },
          '关闭将丢失当前填写的网关配置或凭据。'
        );
      },
      onSaveCreate: async (name: string, configJson: string, creds: OcCredentialsPayload): Promise<void> => {
        await appController.importOpenConnectProfile(name, configJson, creds);
        this.ocDirty = false;
        this.showOpenConnectSheet = false;
        this.toast(`已添加「${name}」`);
      },
      onSaveCredentials: async (creds: OcCredentialsPayload): Promise<void> => {
        if (this.ocEditProfileId) {
          await appController.updateOpenConnectCredentials(this.ocEditProfileId, creds);
        }
        this.ocDirty = false;
        this.showOpenConnectSheet = false;
        this.toast('已更新网关凭据');
      },
    })
  }

  @Builder
  private ocAuthSheetBuilder() {
    OpenConnectAuthSheet({
      challenge: this.ocAuthChallenge,
      onCancel: () => {
        const sGen = this.ocAuthSessionGen;
        const cId = this.ocAuthChallengeId;
        this.ocAuthSubmitted = true;
        this.showOcAuthSheet = false;
        this.ocAuthSessionGen = 0;
        this.ocAuthChallengeId = 0;
        if (sGen > 0 && cId > 0) {
          appController.submitAuthResponse(JSON.stringify({ cancel: true }), sGen, cId).catch(() => {});
        }
      },
      onSubmit: (responseJson: string) => {
        const sGen = this.ocAuthSessionGen;
        const cId = this.ocAuthChallengeId;
        this.ocAuthSubmitted = true;
        this.showOcAuthSheet = false;
        this.ocAuthSessionGen = 0;
        this.ocAuthChallengeId = 0;
        if (sGen > 0 && cId > 0) {
          appController.submitAuthResponse(responseJson, sGen, cId).catch(() => {});
        }
      },
    })
  }

  @Builder
  private editorSheetBuilder() {
    TunnelEditorSheet({
      editingId: this.editingId,
      initialDraft: this.editorDraft,
      onDirtyChange: (dirty: boolean) => { this.editorDirty = dirty; },
      onCancel: () => {
        this.confirmDiscardAndClose(
          this.editorDirty,
          () => { this.editorDirty = false; },
          () => { this.showEditorSheet = false; },
          '关闭将丢失当前填写的隧道参数。'
        );
      },
      onSave: async (id: string, draft: ManualTunnelDraft): Promise<string> => {
        try {
          await appController.saveFromDraft(id, draft);
          this.editorDirty = false;
          this.showEditorSheet = false;
          this.toast(id ? '已保存修改' : '已添加隧道');
          return '';
        } catch (err) {
          return err instanceof Error ? err.message : '保存失败';
        }
      },
    })
  }

  @Builder
  private aboutSheetBuilder() {
    AboutDiagnosticsSheet({
      telemetry: this.store.telemetry,
      keepAliveRunning: this.store.keepAliveRunning,
      notificationEnabled: this.store.notificationEnabled,
      foregroundEpoch: this.store.foregroundEpoch,
      isWideScreen: this.isWideSheet,
    })
  }

  @Builder
  private detailSheetBuilder() {
    if (this.detailProfile) {
      TunnelDetailSheet({
        profile: this.detailProfile,
        telemetry: this.store.telemetry,
        isInlinePanel: false,
        rightPaneWidthVp: 0,
        is2in1: this.store.is2in1,
        qrRequestSeq: this.qrRequestSeq,
        onToggle: (id: string) => { this.handleToggle(id); },
        onReconnect: async () => {
          const err = await appController.reconnectActive();
          if (err) {
            this.toast(err);
          } else {
            this.toast('已发起重连');
          }
        },
        onLoadConfText: async (id: string): Promise<string> => {
          try {
            return await appController.exportConfigText(id);
          } catch (err) {
            this.toast(err instanceof Error ? err.message : '读取配置失败');
            return '';
          }
        },
        onSaveQrPng: (pngBytes: ArrayBuffer, name: string) => {
          this.handleSaveQrPng(pngBytes, name);
        },
        onSaveQrFile: (pngBytes: ArrayBuffer, name: string) => {
          this.handleSaveQrFile(pngBytes, name);
        },
        onShare: (id: string) => { this.confirmShare(id); },
        onEdit: (id: string) => { this.openEditFromDetail(id); },
        onEditOvpnCreds: (id: string) => { this.openEditOvpnCredentials(id); },
        onEditOcCreds: (id: string) => { this.openEditOcCredentials(id); },
        onClearOcTrust: (id: string) => { this.confirmClearOcTrust(id); },
        onExport: (id: string) => { this.confirmExport(id); },
        onDelete: (id: string) => { this.confirmDelete(id); },
      })
    }
  }

  @Builder
  private emptyCard() {
    Column({ space: 14 }) {
      Row() {
        SymbolGlyph($r('sys.symbol.checkmark_shield'))
          .fontSize(30)
          .fontColor([$r('app.color.brand')])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
      }
      .width(64)
      .height(64)
      .borderRadius(20)
      .backgroundColor($r('app.color.brand_soft'))
      .justifyContent(FlexAlign.Center)

      Text('还没有隧道配置')
        .fontSize(18)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.text_primary'))

      Text('支持 WireGuard、OpenVPN、EasyTier、Tailscale 与 OpenConnect')
        .fontSize(14)
        .fontColor($r('app.color.text_secondary'))
        .textAlign(TextAlign.Center)

      Button('添加隧道')
        .height(44)
        .padding({ left: 28, right: 28 })
        .margin({ top: 6 })
        .borderRadius(22)
        .fontSize(15)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.icon_fg_on_brand'))
        .backgroundColor($r('app.color.brand'))
        .hoverEffect(HoverEffect.Highlight)
        .onClick(() => { this.showImportSheet = true; })
    }
    .width('100%')
    .padding({ left: 24, right: 24, top: 44, bottom: 44 })
    .borderRadius(24)
    .backgroundColor($r('app.color.surface_card'))
    .alignItems(HorizontalAlign.Center)
  }

  @Builder
  private topHeaderBar() {
    Row({ space: this.store.isFreeWindowDecorHidden && this.store.windowWidthVp < 420 ? 8 : 10 }) {
      if (this.store.isFreeWindowDecorHidden) {
        // Dedicated drag + double-click region on 2in1 / tablet freeform only (zero handlers on phone)
        Row() {
          Text('WireNext')
            .fontSize(this.store.windowWidthVp < 420 ? 22 : 26)
            .fontWeight(FontWeight.Bold)
            .letterSpacing(-0.4)
            .fontColor($r('app.color.text_primary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Blank()
        }
        .layoutWeight(1)
        .height('100%')
        .alignItems(VerticalAlign.Center)
        .onTouch((event: TouchEvent) => {
          this.handleTitleBarTouch(event);
        })
        .gesture(
          TapGesture({ count: 2 }).onAction(() => {
            appController.toggleWindowMaximize();
          })
        )
      } else {
        Text('WireNext')
          .fontSize(26)
          .fontWeight(FontWeight.Bold)
          .letterSpacing(-0.4)
          .fontColor($r('app.color.text_primary'))
          .layoutWeight(1)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }

      Button() {
        SymbolGlyph($r('sys.symbol.info_circle'))
          .fontSize(18)
          .fontColor([$r('app.color.text_primary')])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
      }
      .type(ButtonType.Circle)
      .width(34)
      .height(34)
      .backgroundColor($r('app.color.nav_btn_bg'))
      .accessibilityText('关于与诊断')
      .hoverEffect(HoverEffect.Highlight)
      .onClick(() => { this.showAboutSheet = true; })
      .bindSheet($$this.showAboutSheet, this.aboutSheetBuilder(), {
        detents: this.isWideSheet ? [SheetSize.LARGE] : [SheetSize.MEDIUM, SheetSize.LARGE],
        preferType: this.sheetPreferType,
        showClose: true,
        dragBar: !this.isWideSheet,
        scrollSizeMode: this.isWideSheet ? ScrollSizeMode.FOLLOW_DETENT : ScrollSizeMode.CONTINUOUS,
        backgroundColor: $r('app.color.surface_sheet'),
        title: { title: '关于与诊断' },
        onWillDismiss: (action: DismissSheetAction) => {
          action.dismiss();
        },
      })

      Button() {
        SymbolGlyph($r('sys.symbol.plus'))
          .fontSize(18)
          .fontColor([$r('app.color.text_primary')])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
      }
      .type(ButtonType.Circle)
      .width(34)
      .height(34)
      .backgroundColor($r('app.color.nav_btn_bg'))
      .accessibilityText('添加隧道')
      .hoverEffect(HoverEffect.Highlight)
      .onClick(() => { this.showImportSheet = true; })
      .bindSheet($$this.showImportSheet, this.importSheetBuilder(), {
        detents: [SheetSize.FIT_CONTENT],
        preferType: this.importSheetPreferType,
        showClose: !this.isWideSheet,
        dragBar: false,
        scrollSizeMode: ScrollSizeMode.FOLLOW_DETENT,
        backgroundColor: $r('app.color.surface_sheet'),
        title: { title: '添加隧道' },
        onDisappear: () => {
          this.openPendingSheet();
        },
        onWillDismiss: (action: DismissSheetAction) => {
          action.dismiss();
        },
      })
    }
    .width('100%')
    .height(this.store.isFreeWindowDecorHidden ? this.fusedBarHeightVp : this.effectiveTopInsetVp + 58)
    .alignItems(VerticalAlign.Center)
    .padding({
      left: Math.max(this.store.isFreeWindowDecorHidden ? 16 : 20, this.store.leftInsetVp + 16),
      right: this.singleHeaderRightInsetVp,
      top: this.store.isFreeWindowDecorHidden ? 0 : this.effectiveTopInsetVp + 10,
      bottom: this.store.isFreeWindowDecorHidden ? 0 : 14,
    })
    .backgroundEffect(
      this.useHdsGlass
        ? {
            radius: 24,
            saturation: 1.2,
            brightness: 1.0,
            color: this.store.isDarkMode ? '#CC000000' : '#CCF1F3F5',
          }
        : undefined
    )
  }

  @Builder
  private tunnelListView() {
    List({ space: 0 }) {
      if (this.heroProfile) {
        ListItem() {
          HeroTunnelCard({
            profile: this.heroProfile,
            heroState: this.heroState,
            activeTunnelId: this.store.telemetry.activeTunnelId,
            errorMessage: this.store.telemetry.errorMessage,
            rxRateBps: this.store.telemetry.rxRateBps,
            txRateBps: this.store.telemetry.txRateBps,
            rttMs: this.store.telemetry.rttMs,
            uptimeSec: this.store.telemetry.uptimeSec,
            trafficHistory: this.store.telemetry.trafficHistory,
            trafficVersion: this.store.telemetry.trafficVersion,
            isDarkMode: this.store.isDarkMode,
            actionBusy: this.store.actionBusy,
            powerBtnScale: this.powerBtnScale,
            onOpenDetail: (id: string) => {
              this.detailProfileId = id;
              if (!this.store.isWideSplit) {
                this.bindKnockShareForProfile(id);
                this.showDetailSheet = true;
              }
            },
            onToggle: (id: string) => {
              this.handleToggle(id);
            },
          })
        }

        ListItem() {
          Row() {
            Text('隧道配置')
              .fontSize(12.5)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.text_secondary'))
              .layoutWeight(1)
            Text(`${this.store.profiles.length}`)
              .fontSize(12.5)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.text_secondary'))
              .fontFeature("'tnum' 1")
          }
          .width('100%')
          .padding({ left: 8, right: 8, top: 20, bottom: 8 })
        }

        ListItem() {
          Column() {
            Repeat<TunnelProfileVM>(this.store.profiles)
              .each((ri: RepeatItem<TunnelProfileVM>) => {
                ProfileRowCard({
                  profile: ri.item,
                  isSelected: this.store.selectedId === ri.item.id,
                  isPreviewed: this.store.isWideSplit && this.detailProfile?.id === ri.item.id,
                  activeTunnelId: this.store.telemetry.activeTunnelId,
                  activeState: this.store.telemetry.state,
                  showTopDivider: ri.index > 0,
                  onSelect: (id: string) => {
                    this.handleSelectRow(id);
                  },
                  onOpenDetail: (id: string) => {
                    this.detailProfileId = id;
                    if (!this.store.isWideSplit) {
                      this.bindKnockShareForProfile(id);
                      this.showDetailSheet = true;
                    }
                  },
                  onToggle: (id: string) => {
                    this.handleToggle(id);
                  },
                  onShowQr: (id: string) => {
                    this.handleOpenQrFromRow(id);
                  },
                  onEdit: (id: string) => {
                    this.openEditFromDetail(id);
                  },
                  onExport: (id: string) => {
                    this.confirmExport(id);
                  },
                  onDelete: (id: string) => {
                    this.confirmDelete(id);
                  },
                })
              })
              .key((item: TunnelProfileVM) => item.id)
          }
          .width('100%')
          .borderRadius(22)
          .backgroundColor($r('app.color.surface_card'))
          .clip(true)
        }
      } else if (!this.store.loading && this.store.profiles.length === 0) {
        ListItem() {
          this.emptyCard()
        }
      }
    }
    .layoutWeight(1)
    .width('100%')
    .padding({ left: 16, right: 16, bottom: this.store.bottomInsetVp + 24 })
    .scrollBar(BarState.Off)
    .edgeEffect(EdgeEffect.Spring)
  }

  build() {
    if (!this.store.privacyAccepted) {
      PrivacyConsentGate({
        topInsetVp: this.store.isFreeWindowDecorHidden ? this.fusedBarHeightVp : this.store.topInsetVp,
        bottomInsetVp: this.store.bottomInsetVp,
        onAccept: () => {
          appController.acceptPrivacy();
        },
        onDecline: () => {
          const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
          ctx.terminateSelf().catch(() => {});
        },
      })
    } else {
      Column() {
      if (this.store.isWideSplit) {
        if (!this.store.loading && this.store.profiles.length === 0) {
          // Empty state centered across the full wide window instead of half-blank split
          Column() {
            this.topHeaderBar()
            Column() {
              Column() {
                this.emptyCard()
              }
              .width('100%')
              .constraintSize({ maxWidth: 460 })
              .padding({ left: 24, right: 24 })
            }
            .layoutWeight(1)
            .width('100%')
            .justifyContent(FlexAlign.Center)
            .alignItems(HorizontalAlign.Center)
            .padding({ bottom: this.store.bottomInsetVp + 24 })
          }
          .width('100%')
          .height('100%')
        } else {
        // Multi-device tablet / foldable unfolded / 2in1 master-detail dual-pane
        Row() {
          Column() {
            this.topHeaderBar()
            this.tunnelListView()
          }
          .width(this.leftPaneWidthVp)
          .height('100%')

          Divider()
            .vertical(true)
            .strokeWidth(0.5)
            .color($r('app.color.divider'))

          Column() {
            if (this.store.isFreeWindowDecorHidden) {
              // Fused right-pane window chrome strip: hosts tunnel title + drag/double-click + 3-button clearance
              Row() {
                Text(this.detailProfile?.name ?? '')
                  .fontSize(20)
                  .fontWeight(FontWeight.Bold)
                  .fontColor($r('app.color.text_primary'))
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .layoutWeight(1)
              }
              .width('100%')
              .height(this.fusedBarHeightVp)
              .padding({ left: 24, right: this.titleBtnClearanceVp })
              .alignItems(VerticalAlign.Center)
              .onTouch((event: TouchEvent) => {
                this.handleTitleBarTouch(event);
              })
              .gesture(
                TapGesture({ count: 2 }).onAction(() => {
                  appController.toggleWindowMaximize();
                })
              )
            }

            if (this.detailProfile) {
              Column() {
                TunnelDetailSheet({
                  profile: this.detailProfile,
                  telemetry: this.store.telemetry,
                  isInlinePanel: true,
                  hideInlineTitle: this.store.isFreeWindowDecorHidden,
                  rightPaneWidthVp: this.rightPaneWidthVp,
                  is2in1: this.store.is2in1,
                  qrRequestSeq: this.qrRequestSeq,
                  onToggle: (id: string) => { this.handleToggle(id); },
                  onReconnect: async () => {
                    const err = await appController.reconnectActive();
                    if (err) {
                      this.toast(err);
                    } else {
                      this.toast('已发起重连');
                    }
                  },
                  onLoadConfText: async (id: string): Promise<string> => {
                    try {
                      return await appController.exportConfigText(id);
                    } catch (err) {
                      this.toast(err instanceof Error ? err.message : '读取配置失败');
                      return '';
                    }
                  },
                  onSaveQrPng: (pngBytes: ArrayBuffer, name: string) => {
                    this.handleSaveQrPng(pngBytes, name);
                  },
                  onSaveQrFile: (pngBytes: ArrayBuffer, name: string) => {
                    this.handleSaveQrFile(pngBytes, name);
                  },
                  onShare: (id: string) => { this.confirmShare(id); },
                  onEdit: (id: string) => { this.openEditFromDetail(id); },
                  onEditOvpnCreds: (id: string) => { this.openEditOvpnCredentials(id); },
                  onEditOcCreds: (id: string) => { this.openEditOcCredentials(id); },
                  onClearOcTrust: (id: string) => { this.confirmClearOcTrust(id); },
                  onExport: (id: string) => { this.confirmExport(id); },
                  onDelete: (id: string) => { this.confirmDelete(id); },
                })
              }
              .layoutWeight(1)
              .width('100%')
            } else {
              Column({ space: 10 }) {
                SymbolGlyph($r('sys.symbol.checkmark_shield'))
                  .fontSize(36)
                  .fontColor([$r('app.color.text_tertiary')])
                  .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                Text('选择左侧隧道查看详情')
                  .fontSize(14)
                  .fontColor($r('app.color.text_secondary'))
              }
              .width('100%')
              .layoutWeight(1)
              .justifyContent(FlexAlign.Center)
            }
          }
          .layoutWeight(1)
          .height('100%')
          .padding({
            top: this.store.isFreeWindowDecorHidden ? 0 : this.effectiveTopInsetVp + 14,
            right: this.store.rightInsetVp,
            bottom: this.store.bottomInsetVp + 12,
          })
        }
        .width('100%')
        .height('100%')
        }
      } else {
        // Phone single-column layout (full-width frosted top bar, centered bounded list)
        Column() {
          this.topHeaderBar()
          Column() {
            this.tunnelListView()
          }
          .layoutWeight(1)
          .width('100%')
          .constraintSize({ maxWidth: 680 })
        }
        .width('100%')
        .height('100%')
        .alignItems(HorizontalAlign.Center)
        .bindSheet($$this.showDetailSheet, this.detailSheetBuilder(), {
          detents: this.isWideSheet ? [SheetSize.LARGE] : [SheetSize.MEDIUM, SheetSize.LARGE],
          preferType: this.sheetPreferType,
          showClose: true,
          dragBar: !this.isWideSheet,
          scrollSizeMode: this.isWideSheet ? ScrollSizeMode.FOLLOW_DETENT : ScrollSizeMode.CONTINUOUS,
          backgroundColor: $r('app.color.surface_sheet'),
          title: { title: this.detailProfile?.name ?? '隧道详情' },
          onDisappear: () => {
            unregisterKnockShare();
            this.openPendingSheet();
          },
          onWillDismiss: (action: DismissSheetAction) => {
            action.dismiss();
          },
        })
      }

      // Dedicated zero-size anchors: ArkUI permits only one bindSheet per node.
      Column()
        .width(0)
        .height(0)
        .hitTestBehavior(HitTestMode.None)
        .bindSheet($$this.showOvpnSheet, this.ovpnSheetBuilder(), {
          detents: [SheetSize.MEDIUM, SheetSize.LARGE],
          preferType: this.sheetPreferType,
          showClose: true,
          dragBar: !this.isWideSheet,
          scrollSizeMode: this.isWideSheet ? ScrollSizeMode.FOLLOW_DETENT : ScrollSizeMode.CONTINUOUS,
          backgroundColor: $r('app.color.surface_sheet'),
          title: { title: this.ovpnCredsOnly ? '修改认证凭据' : '导入 OpenVPN 配置' },
          keyboardAvoidMode: SheetKeyboardAvoidMode.RESIZE_ONLY,
          onWillDismiss: (action: DismissSheetAction) => {
            this.confirmDiscardAndClose(
              this.ovpnDirty,
              () => { this.ovpnDirty = false; },
              () => { action.dismiss(); },
              '关闭将丢失当前填写的认证凭据或名称修改。'
            );
          },
        })

      Column()
        .width(0)
        .height(0)
        .hitTestBehavior(HitTestMode.None)
        .bindSheet($$this.showEasyTierSheet, this.easyTierSheetBuilder(), {
          detents: [SheetSize.LARGE],
          preferType: this.sheetPreferType,
          showClose: true,
          dragBar: !this.isWideSheet,
          scrollSizeMode: this.isWideSheet ? ScrollSizeMode.FOLLOW_DETENT : ScrollSizeMode.CONTINUOUS,
          backgroundColor: $r('app.color.surface_sheet'),
          title: { title: '创建 EasyTier 组网' },
          keyboardAvoidMode: SheetKeyboardAvoidMode.RESIZE_ONLY,
          onWillDismiss: (action: DismissSheetAction) => {
            this.confirmDiscardAndClose(
              this.etDirty,
              () => { this.etDirty = false; },
              () => { action.dismiss(); },
              '关闭将丢失当前填写的组网参数。'
            );
          },
        })

      Column()
        .width(0)
        .height(0)
        .hitTestBehavior(HitTestMode.None)
        .bindSheet($$this.showEditorSheet, this.editorSheetBuilder(), {
          detents: [SheetSize.LARGE],
          preferType: this.sheetPreferType,
          showClose: true,
          dragBar: !this.isWideSheet,
          scrollSizeMode: this.isWideSheet ? ScrollSizeMode.FOLLOW_DETENT : ScrollSizeMode.CONTINUOUS,
          backgroundColor: $r('app.color.surface_sheet'),
          title: { title: this.editingId ? '编辑隧道' : '新建隧道' },
          keyboardAvoidMode: SheetKeyboardAvoidMode.RESIZE_ONLY,
          onWillDismiss: (action: DismissSheetAction) => {
            this.confirmDiscardAndClose(
              this.editorDirty,
              () => { this.editorDirty = false; },
              () => { action.dismiss(); },
              '关闭将丢失当前填写的隧道参数。'
            );
          },
        })

      Column()
        .width(0)
        .height(0)
        .hitTestBehavior(HitTestMode.None)
        .bindSheet($$this.showTailscaleSheet, this.tailscaleSheetBuilder(), {
          detents: [SheetSize.LARGE],
          preferType: this.sheetPreferType,
          showClose: true,
          dragBar: !this.isWideSheet,
          scrollSizeMode: this.isWideSheet ? ScrollSizeMode.FOLLOW_DETENT : ScrollSizeMode.CONTINUOUS,
          backgroundColor: $r('app.color.surface_sheet'),
          title: { title: '配置 Tailscale / Headscale' },
          keyboardAvoidMode: SheetKeyboardAvoidMode.RESIZE_ONLY,
          onWillDismiss: (action: DismissSheetAction) => {
            this.confirmDiscardAndClose(
              this.tsDirty,
              () => { this.tsDirty = false; },
              () => { action.dismiss(); },
              '关闭将丢失当前填写的 Tailscale / Headscale 参数。'
            );
          },
        })

      Column()
        .width(0)
        .height(0)
        .hitTestBehavior(HitTestMode.None)
        .bindSheet($$this.showOpenConnectSheet, this.openConnectSheetBuilder(), {
          detents: [SheetSize.LARGE],
          preferType: this.sheetPreferType,
          showClose: true,
          dragBar: !this.isWideSheet,
          scrollSizeMode: this.isWideSheet ? ScrollSizeMode.FOLLOW_DETENT : ScrollSizeMode.CONTINUOUS,
          backgroundColor: $r('app.color.surface_sheet'),
          title: { title: this.ocCredsOnly ? '修改网关凭据' : '添加 OpenConnect 网关' },
          keyboardAvoidMode: SheetKeyboardAvoidMode.RESIZE_ONLY,
          onWillDismiss: (action: DismissSheetAction) => {
            this.confirmDiscardAndClose(
              this.ocDirty,
              () => { this.ocDirty = false; },
              () => { action.dismiss(); },
              '关闭将丢失当前填写的网关配置或凭据。'
            );
          },
        })

      Column()
        .width(0)
        .height(0)
        .hitTestBehavior(HitTestMode.None)
        .bindSheet($$this.showOcAuthSheet, this.ocAuthSheetBuilder(), {
          detents: [SheetSize.FIT_CONTENT],
          preferType: this.sheetPreferType,
          showClose: true,
          dragBar: false,
          scrollSizeMode: ScrollSizeMode.FOLLOW_DETENT,
          backgroundColor: $r('app.color.surface_sheet'),
          title: { title: '网关安全认证' },
          keyboardAvoidMode: SheetKeyboardAvoidMode.RESIZE_ONLY,
          onDisappear: () => {
            const sGen = this.ocAuthSessionGen;
            const cId = this.ocAuthChallengeId;
            if (!this.ocAuthSubmitted && sGen > 0 && cId > 0) {
              appController.submitAuthResponse(JSON.stringify({ cancel: true }), sGen, cId).catch(() => {});
            }
            this.ocAuthSessionGen = 0;
            this.ocAuthChallengeId = 0;
          },
          onWillDismiss: (action: DismissSheetAction) => {
            action.dismiss();
          },
        })
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.page_bg'))
    .alignItems(HorizontalAlign.Center)
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
    .allowDrop([utd.UniformDataType.FILE_URI, utd.UniformDataType.IMAGE, utd.UniformDataType.PLAIN_TEXT])
    .onDrop((event: DragEvent) => {
      this.handleDropImport(event);
    })
    .onKeyEvent((event: KeyEvent) => {
      this.handleGlobalKeyEvent(event);
    })
    }
  }
}
