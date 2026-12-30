import { common } from '@kit.AbilityKit';
import { picker, fileIo as fs } from '@kit.CoreFileKit';
import { scanBarcode, scanCore } from '@kit.ScanKit';
import { util } from '@kit.ArkTS';
import { curves } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { appController, AppStore } from '../managers/AppController';
import {
  formatDuration,
  formatRate,
  getStateColor,
  getStateLabel,
  getStateSoftColor,
  isBusyState,
  ManualTunnelDraft,
  TunnelProfileVM,
  TunnelState,
} from '../models/TunnelModels';
import { ImportSheetContent } from '../components/ImportSheet';
import { TunnelEditorSheet } from '../components/TunnelEditorSheet';
import { TunnelDetailSheet } from '../components/TunnelDetailSheet';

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
  @Local showDetailSheet: boolean = false;
  @Local editingId: string = '';
  @Local editorDraft: ManualTunnelDraft = emptyDraft();
  @Local editorDirty: boolean = false;
  @Local detailProfileId: string = '';
  @Local pendingSheetAction: string = '';
  @Local powerBtnScale: number = 1.0;

  @Computed
  get heroProfile(): TunnelProfileVM | undefined {
    const activeId = this.store.telemetry.activeTunnelId;
    if (activeId) {
      const active = this.store.profiles.find((p) => p.id === activeId);
      if (active) {
        return active;
      }
    }
    if (this.store.selectedId) {
      const sel = this.store.profiles.find((p) => p.id === this.store.selectedId);
      if (sel) {
        return sel;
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
    return this.store.profiles.find((p) => p.id === this.detailProfileId);
  }

  @Computed
  get sheetPreferType(): SheetType {
    return this.store.breakPoint === 'md' || this.store.breakPoint === 'lg'
      ? SheetType.CENTER
      : SheetType.BOTTOM;
  }

  private toast(msg: string): void {
    try {
      this.getUIContext().getPromptAction().openToast({ message: msg, duration: 2400 });
    } catch (_) {}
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

  private async handleToggle(id: string): Promise<void> {
    this.animatePowerPress();
    const err = await appController.toggleTunnel(id);
    if (err) {
      this.toast(err);
    }
  }

  private async handlePickConfFile(): Promise<void> {
    this.showImportSheet = false;
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const docPicker = new picker.DocumentViewPicker(ctx);
      const uris = await docPicker.select({
        maxSelectNumber: 1,
        fileSuffixFilters: ['.conf', '.txt'],
      });
      if (!uris || uris.length === 0) {
        return;
      }
      const uri = uris[0];
      hilog.info(DOMAIN, TAG, 'Picker selected uri=%{public}s', uri);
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

      const fileName = decodeURIComponent(uri.split('/').pop() ?? 'WireGuard');
      const tunnelName = fileName.replace(/\.(conf|txt)$/i, '').trim() || 'WireGuard';
      hilog.info(DOMAIN, TAG, 'Importing profile name=%{public}s size=%{public}d', tunnelName, content.length);
      await appController.importConfigText(tunnelName, content);
      this.toast(`已导入「${tunnelName}」`);
    } catch (err) {
      const msg = err instanceof Error ? err.message : JSON.stringify(err);
      hilog.warn(DOMAIN, TAG, 'import file failed: %{public}s', msg);
      this.toast(err instanceof Error ? err.message : '导入失败');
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
      this.toast('当前设备不支持扫码，请改用文件导入或手动创建');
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
      this.pendingSheetAction = 'openEditor';
      this.showDetailSheet = false;
    } catch (err) {
      this.toast(err instanceof Error ? err.message : '读取配置失败');
    }
  }

  private confirmExport(id: string): void {
    const prof = appController.getProfileById(id);
    if (!prof) {
      return;
    }
    this.getUIContext().showAlertDialog({
      title: '导出配置文件',
      message: '导出的 .conf 文件包含明文私钥与预共享密钥，请妥善保管并避免在不安全渠道传输。',
      autoCancel: true,
      alignment: DialogAlignment.Center,
      primaryButton: {
        value: '取消',
        action: () => {},
      },
      secondaryButton: {
        value: '继续导出',
        fontColor: $r('app.color.brand'),
        action: () => {
          this.performExport(id, prof.name);
        },
      },
    });
  }

  private async performExport(id: string, name: string): Promise<void> {
    try {
      const confText = await appController.exportConfigText(id);
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const docPicker = new picker.DocumentViewPicker(ctx);
      const safeName = name.replace(/[^\w\u4e00-\u9fa5\-]/g, '_') || 'wglink';
      const uris = await docPicker.save({
        newFileNames: [`${safeName}.conf`],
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
      primaryButton: {
        value: '取消',
        action: () => {},
      },
      secondaryButton: {
        value: '删除',
        fontColor: $r('app.color.status_failed'),
        action: async () => {
          await appController.deleteProfile(id);
          this.showDetailSheet = false;
          this.toast('已删除');
        },
      },
    });
  }

  @Builder
  private importSheetBuilder() {
    ImportSheetContent({
      onPickFile: () => { this.handlePickConfFile(); },
      onScanQr: () => { this.handleScanQr(); },
      onCreateManual: () => { this.openNewEditor(); },
    })
  }

  @Builder
  private editorSheetBuilder() {
    TunnelEditorSheet({
      editingId: this.editingId,
      initialDraft: this.editorDraft,
      onDirtyChange: (dirty: boolean) => { this.editorDirty = dirty; },
      onCancel: () => {
        this.editorDirty = false;
        this.showEditorSheet = false;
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
  private detailSheetBuilder() {
    if (this.detailProfile) {
      TunnelDetailSheet({
        profile: this.detailProfile,
        telemetry: this.store.telemetry,
        onToggle: (id: string) => { this.handleToggle(id); },
        onReconnect: async () => {
          const err = await appController.reconnectActive();
          if (err) {
            this.toast(err);
          } else {
            this.toast('已发起重连');
          }
        },
        onEdit: (id: string) => { this.openEditFromDetail(id); },
        onExport: (id: string) => { this.confirmExport(id); },
        onDelete: (id: string) => { this.confirmDelete(id); },
      })
    }
  }

  @Builder
  private heroCard(prof: TunnelProfileVM) {
    Column({ space: 18 }) {
      Row({ space: 14 }) {
        Column({ space: 8 }) {
          Row({ space: 6 }) {
            Circle()
              .width(8)
              .height(8)
              .fill(getStateColor(this.heroState))
            Text(getStateLabel(this.heroState))
              .fontSize(13)
              .fontWeight(FontWeight.Medium)
              .fontColor(getStateColor(this.heroState))
          }
          .padding({ left: 10, right: 10, top: 4, bottom: 4 })
          .borderRadius(999)
          .backgroundColor(getStateSoftColor(this.heroState))

          Text(prof.name)
            .fontSize(24)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.text_primary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })

          Text(prof.endpoint || prof.addresses.join(', '))
            .fontSize(13)
            .fontColor($r('app.color.text_secondary'))
            .fontFeature("'tnum' 1")
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)
        .onClick(() => {
          this.detailProfileId = prof.id;
          this.showDetailSheet = true;
        })

        // Primary one-tap power button
        Button() {
          if (isBusyState(this.heroState)) {
            LoadingProgress()
              .width(28)
              .height(28)
              .color($r('app.color.status_pending'))
          } else {
            SymbolGlyph($r('sys.symbol.power'))
              .fontSize(28)
              .fontColor([
                this.heroState === TunnelState.CONNECTED
                  ? $r('app.color.icon_fg_on_brand')
                  : $r('app.color.brand')
              ])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          }
        }
        .type(ButtonType.Circle)
        .width(66)
        .height(66)
        .backgroundColor(
          this.heroState === TunnelState.CONNECTED
            ? $r('app.color.brand')
            : (isBusyState(this.heroState)
                ? $r('app.color.status_pending_soft')
                : $r('app.color.brand_soft'))
        )
        .scale({ x: this.powerBtnScale, y: this.powerBtnScale })
        .accessibilityText(this.heroState === TunnelState.CONNECTED ? '断开连接' : '连接隧道')
        .enabled(!this.store.actionBusy)
        .onClick(() => { this.handleToggle(prof.id); })
      }
      .width('100%')

      if (this.heroState === TunnelState.CONNECTED && this.store.telemetry.activeTunnelId === prof.id) {
        Divider()
          .color($r('app.color.divider'))
          .strokeWidth(0.5)
        Row() {
          Column({ space: 2 }) {
            Text('下行')
              .fontSize(12)
              .fontColor($r('app.color.text_tertiary'))
            Text(formatRate(this.store.telemetry.rxRateBps))
              .fontSize(15)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.text_primary'))
              .fontFeature("'tnum' 1")
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)

          Column({ space: 2 }) {
            Text('上行')
              .fontSize(12)
              .fontColor($r('app.color.text_tertiary'))
            Text(formatRate(this.store.telemetry.txRateBps))
              .fontSize(15)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.text_primary'))
              .fontFeature("'tnum' 1")
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Center)

          Column({ space: 2 }) {
            Text('时长')
              .fontSize(12)
              .fontColor($r('app.color.text_tertiary'))
            Text(formatDuration(this.store.telemetry.uptimeSec))
              .fontSize(15)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.text_primary'))
              .fontFeature("'tnum' 1")
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.End)
        }
        .width('100%')
      } else if (this.heroState === TunnelState.FAILED && this.store.telemetry.errorMessage.length > 0) {
        Row({ space: 6 }) {
          SymbolGlyph($r('sys.symbol.exclamationmark_circle'))
            .fontSize(15)
            .fontColor([$r('app.color.status_failed')])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          Text(this.store.telemetry.errorMessage)
            .fontSize(13)
            .fontColor($r('app.color.status_failed'))
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
        }
        .width('100%')
        .padding({ left: 12, right: 12, top: 8, bottom: 8 })
        .borderRadius(12)
        .backgroundColor($r('app.color.status_failed_soft'))
      }
    }
    .width('100%')
    .padding(20)
    .borderRadius(24)
    .backgroundColor($r('app.color.surface_card'))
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

      Text('导入 .conf 文件或扫描二维码即可连接')
        .fontSize(14)
        .fontColor($r('app.color.text_secondary'))

      Button('添加隧道')
        .height(44)
        .padding({ left: 28, right: 28 })
        .margin({ top: 6 })
        .borderRadius(22)
        .fontSize(15)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.icon_fg_on_brand'))
        .backgroundColor($r('app.color.brand'))
        .onClick(() => { this.showImportSheet = true; })
    }
    .width('100%')
    .padding({ left: 24, right: 24, top: 44, bottom: 44 })
    .borderRadius(24)
    .backgroundColor($r('app.color.surface_card'))
    .alignItems(HorizontalAlign.Center)
  }

  @Builder
  private profileRow(prof: TunnelProfileVM) {
    Row({ space: 12 }) {
      Circle()
        .width(10)
        .height(10)
        .fill(
          this.store.telemetry.activeTunnelId === prof.id
            ? getStateColor(this.store.telemetry.state)
            : $r('app.color.status_idle')
        )

      Column({ space: 3 }) {
        Row({ space: 6 }) {
          Text(prof.name)
            .fontSize(16)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.text_primary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          if (prof.hasPresharedKey) {
            Text('PSK')
              .fontSize(10)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.brand'))
              .padding({ left: 5, right: 5, top: 1, bottom: 1 })
              .borderRadius(4)
              .backgroundColor($r('app.color.brand_soft'))
          }
        }
        Text(`${prof.endpoint || '无 Endpoint'} · ${prof.addresses.join(', ')}`)
          .fontSize(13)
          .fontColor($r('app.color.text_secondary'))
          .fontFeature("'tnum' 1")
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      Button() {
        SymbolGlyph($r('sys.symbol.power'))
          .fontSize(16)
          .fontColor([
            this.store.telemetry.activeTunnelId === prof.id && this.store.telemetry.state === TunnelState.CONNECTED
              ? $r('app.color.icon_fg_on_brand')
              : $r('app.color.text_secondary')
          ])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
      }
      .type(ButtonType.Circle)
      .width(34)
      .height(34)
      .backgroundColor(
        this.store.telemetry.activeTunnelId === prof.id && this.store.telemetry.state === TunnelState.CONNECTED
          ? $r('app.color.brand')
          : $r('app.color.surface_subtle')
      )
      .accessibilityText('切换连接')
      .onClick(() => { this.handleToggle(prof.id); })
    }
    .width('100%')
    .padding({ left: 16, right: 14, top: 14, bottom: 14 })
    .borderRadius(18)
    .backgroundColor($r('app.color.surface_card'))
    .onClick(() => {
      appController.selectProfile(prof.id);
      this.detailProfileId = prof.id;
      this.showDetailSheet = true;
    })
  }

  build() {
    Column() {
      // Top header bar
      Row() {
        Text('WgLink')
          .fontSize(26)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.text_primary'))
          .layoutWeight(1)

        Button() {
          SymbolGlyph($r('sys.symbol.plus'))
            .fontSize(22)
            .fontColor([$r('app.color.text_primary')])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        }
        .type(ButtonType.Circle)
        .width(40)
        .height(40)
        .backgroundColor($r('app.color.surface_card'))
        .accessibilityText('添加隧道')
        .onClick(() => { this.showImportSheet = true; })
        .bindSheet($$this.showImportSheet, this.importSheetBuilder(), {
          detents: [SheetSize.FIT_CONTENT],
          preferType: this.sheetPreferType,
          showClose: true,
          dragBar: false,
          scrollSizeMode: ScrollSizeMode.FOLLOW_DETENT,
          backgroundColor: $r('app.color.surface_sheet'),
          title: { title: '添加隧道' },
          onDisappear: () => {
            if (this.pendingSheetAction === 'openEditor') {
              this.pendingSheetAction = '';
              this.showEditorSheet = true;
            }
          },
          onWillDismiss: (action: DismissSheetAction) => {
            action.dismiss();
          },
        })
      }
      .width('100%')
      .constraintSize({ maxWidth: 680 })
      .padding({
        left: 20,
        right: 20,
        top: this.store.topInsetVp + 10,
        bottom: 12,
      })

      // Main scrollable content
      List({ space: 14 }) {
        if (!this.store.loading && this.heroProfile) {
          ListItem() {
            this.heroCard(this.heroProfile!)
          }
          ListItem() {
            Row() {
              Text('全部隧道')
                .fontSize(13)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('app.color.text_secondary'))
                .layoutWeight(1)
              Text(`${this.store.profiles.length}`)
                .fontSize(13)
                .fontColor($r('app.color.text_tertiary'))
                .fontFeature("'tnum' 1")
            }
            .width('100%')
            .padding({ left: 6, right: 6, top: 8 })
          }
        } else if (!this.store.loading && this.store.profiles.length === 0) {
          ListItem() {
            this.emptyCard()
          }
        }

        Repeat<TunnelProfileVM>(this.store.profiles)
          .each((ri: RepeatItem<TunnelProfileVM>) => {
            ListItem() {
              this.profileRow(ri.item)
            }
          })
          .key((item: TunnelProfileVM) => item.id)
          .virtualScroll()
      }
      .layoutWeight(1)
      .width('100%')
      .constraintSize({ maxWidth: 680 })
      .padding({ left: 16, right: 16, bottom: this.store.bottomInsetVp + 24 })
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring)
      .bindSheet($$this.showDetailSheet, this.detailSheetBuilder(), {
        detents: [SheetSize.MEDIUM, SheetSize.LARGE],
        preferType: this.sheetPreferType,
        showClose: true,
        dragBar: true,
        scrollSizeMode: ScrollSizeMode.CONTINUOUS,
        backgroundColor: $r('app.color.surface_sheet'),
        title: { title: this.detailProfile?.name ?? '隧道详情' },
        onDisappear: () => {
          if (this.pendingSheetAction === 'openEditor') {
            this.pendingSheetAction = '';
            this.showEditorSheet = true;
          }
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
    .bindSheet($$this.showEditorSheet, this.editorSheetBuilder(), {
      detents: [SheetSize.LARGE],
      preferType: this.sheetPreferType,
      showClose: true,
      dragBar: true,
      scrollSizeMode: ScrollSizeMode.CONTINUOUS,
      backgroundColor: $r('app.color.surface_sheet'),
      title: { title: this.editingId ? '编辑隧道' : '新建隧道' },
      keyboardAvoidMode: SheetKeyboardAvoidMode.RESIZE_ONLY,
      onWillDismiss: (action: DismissSheetAction) => {
        if (this.editorDirty && action.reason !== DismissReason.CLOSE_BUTTON) {
          this.getUIContext().showAlertDialog({
            title: '放弃未保存修改？',
            message: '返回将丢失当前填写的隧道参数。',
            autoCancel: true,
            alignment: DialogAlignment.Center,
            primaryButton: {
              value: '继续编辑',
              action: () => {},
            },
            secondaryButton: {
              value: '放弃',
              fontColor: $r('app.color.status_failed'),
              action: () => {
                this.editorDirty = false;
                action.dismiss();
              },
            },
          });
        } else {
          this.editorDirty = false;
          action.dismiss();
        }
      },
    })
  }
}
