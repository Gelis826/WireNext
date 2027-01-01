import { common } from '@kit.AbilityKit';
import { connection } from '@kit.NetworkKit';
import { fileIo as fs, picker } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import wg from 'libwg.so';
import { appController } from '../managers/AppController';
import {
  formatHandshakeAgo,
  getStateLabel,
  LiveTelemetryVM,
} from '../models/TunnelModels';
import { diagLogs } from '../utils/LogBuffer';
import { writeClipboardText } from '../utils/ShareAndSaveHelper';

import {
  APP_ICP_FILING_NO,
  APP_VERSION_DISPLAY,
  DEVELOPER_NAME,
  MIIT_BEIAN_URL,
  REPO_URL,
  SUPPORT_EMAIL,
} from '../constants/AppBrandConfig';
import { LegalDocumentKind } from '../model/LegalDocuments';
import { LegalDocumentSheet } from './LegalDocumentSheet';

@ComponentV2
export struct AboutDiagnosticsSheet {
  @Param telemetry: LiveTelemetryVM = new LiveTelemetryVM();
  @Param keepAliveRunning: boolean = false;
  @Param notificationEnabled: boolean = false;
  @Param foregroundEpoch: number = 0;
  @Param isWideScreen: boolean = false;
  @Local netLabel: string = '检测中…';
  @Local kernelVer: string = '';
  @Local logText: string = '';
  @Local activeSubPage: string = '';
  @Local legalDocKind: LegalDocumentKind = 'privacy';

  aboutToAppear(): void {
    this.kernelVer = wg.getVersion();
    this.refreshDiagnostics();
  }

  @Monitor('foregroundEpoch')
  onForegroundEpochChanged(): void {
    this.refreshDiagnostics();
  }

  private toast(msg: string): void {
    try {
      this.getUIContext().getPromptAction().openToast({ message: msg, duration: 2200 });
    } catch (_) {}
  }

  private withTimeout<T>(promise: Promise<T>, ms: number): Promise<T> {
    return new Promise<T>((resolve, reject) => {
      let done = false;
      const timer = setTimeout(() => {
        if (!done) {
          done = true;
          reject(new Error('timeout'));
        }
      }, ms);
      promise.then((v: T) => {
        if (!done) {
          done = true;
          clearTimeout(timer);
          resolve(v);
        }
      }).catch((e: Error) => {
        if (!done) {
          done = true;
          clearTimeout(timer);
          reject(e);
        }
      });
    });
  }

  private refreshDiagnostics(): void {
    this.logText = diagLogs.formatText();
    this.refreshNotifStatus();
    this.refreshKeepAliveStatus();
    this.refreshNetworkStatus();
  }

  private async refreshNotifStatus(): Promise<void> {
    await appController.refreshNotificationPermission();
  }

  private async refreshKeepAliveStatus(): Promise<void> {
    await appController.refreshKeepAliveStatus();
    this.logText = diagLogs.formatText();
  }

  private async refreshNetworkStatus(): Promise<void> {
    try {
      const hasNet = await this.withTimeout(connection.hasDefaultNet(), 1500);
      if (!hasNet) {
        this.netLabel = '无活动网络';
        return;
      }
      const handle = await this.withTimeout(connection.getDefaultNet(), 1500);
      if (!handle || handle.netId === 0) {
        this.netLabel = '无活动网络';
        return;
      }
      const cap = await this.withTimeout(connection.getNetCapabilities(handle), 1500);
      const bearers = cap?.bearerTypes ?? [];
      if (bearers.includes(connection.NetBearType.BEARER_WIFI)) {
        this.netLabel = 'WLAN 已连接';
      } else if (bearers.includes(connection.NetBearType.BEARER_CELLULAR)) {
        this.netLabel = '蜂窝网络已连接';
      } else if (bearers.includes(connection.NetBearType.BEARER_ETHERNET)) {
        this.netLabel = '以太网已连接';
      } else {
        this.netLabel = `网络 ID ${handle.netId}`;
      }
    } catch (_) {
      this.netLabel = '未连接 / 离线';
    }
  }

  private async copyLogs(): Promise<void> {
    try {
      await writeClipboardText(diagLogs.formatText());
      this.toast('脱敏日志已复制');
    } catch (_) {
      this.toast('复制失败');
    }
  }

  private async exportLogs(): Promise<void> {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const docPicker = new picker.DocumentViewPicker(ctx);
      const uris = await docPicker.save({
        newFileNames: [`wirenext_diag_${Date.now()}.log`],
      });
      if (!uris || uris.length === 0) {
        return;
      }
      const content = diagLogs.formatText();
      const file = await fs.open(uris[0], fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      try {
        const bytes = util.TextEncoder.create().encodeInto(content);
        await fs.write(file.fd, bytes.buffer as ArrayBuffer, { offset: bytes.byteOffset, length: bytes.byteLength });
      } finally {
        await fs.close(file);
      }
      this.toast('诊断日志已导出');
    } catch (_) {
      this.toast('导出取消或失败');
    }
  }

  private openAppSettings(): void {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      ctx.startAbility({
        bundleName: 'com.huawei.hmos.settings',
        abilityName: 'com.huawei.hmos.settings.MainAbility',
        uri: 'application_info_entry',
        parameters: {
          pushParams: ctx.applicationInfo.name,
        },
      }).catch(() => {
        this.toast('请前往系统设置手动开启');
      });
    } catch (_) {
      this.toast('当前设备不支持直接跳转设置');
    }
  }

  private async copyRepoUrl(): Promise<void> {
    try {
      await writeClipboardText(REPO_URL);
      this.toast('已复制项目地址');
    } catch (_) {}
  }

  private async copySupportEmail(): Promise<void> {
    try {
      await writeClipboardText(SUPPORT_EMAIL);
      this.toast('已复制联系邮箱');
    } catch (_) {}
  }

  private openLegal(kind: LegalDocumentKind): void {
    this.legalDocKind = kind;
    this.activeSubPage = 'legal';
  }

  private legalTitle(): string {
    if (this.legalDocKind === 'terms') {
      return '用户协议';
    }
    if (this.legalDocKind === 'licenses') {
      return '开源许可声明';
    }
    return '隐私政策';
  }

  private openBeianWebsite(): void {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      ctx.startAbility({
        action: 'ohos.want.action.viewData',
        entities: ['entity.system.browsable'],
        uri: MIIT_BEIAN_URL,
      }).catch(() => {
        this.toast('请前往浏览器访问 beian.miit.gov.cn');
      });
    } catch (_) {
      this.toast('当前设备不支持打开浏览器');
    }
  }

  @Builder
  private legalSheetBuilder() {
    LegalDocumentSheet({
      docKind: this.legalDocKind,
    })
  }

  @Builder
  private kvRow(label: string, value: string, valueColor?: Resource, isLast: boolean = false) {
    Column() {
      Row({ space: 10 }) {
        Text(label)
          .fontSize(14)
          .fontColor($r('app.color.text_secondary'))
        Text(value)
          .fontSize(14)
          .fontWeight(FontWeight.Medium)
          .fontColor(valueColor ?? $r('app.color.text_primary'))
          .fontFeature("'tnum' 1")
          .layoutWeight(1)
          .textAlign(TextAlign.End)
          .maxLines(1)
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

  @Builder
  private guideLine(symbol: Resource, text: string, isLast: boolean = false) {
    Column() {
      Row({ space: 12 }) {
        SymbolGlyph(symbol)
          .fontSize(18)
          .fontColor([$r('app.color.brand')])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        Text(text)
          .fontSize(14)
          .fontColor($r('app.color.text_primary'))
          .layoutWeight(1)
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 11, bottom: 11 })

      if (!isLast) {
        Divider()
          .color($r('app.color.divider'))
          .strokeWidth(0.5)
          .margin({ left: 46, right: 16 })
      }
    }
  }

  @Builder
  private donateSheetBuilder() {
    Column({ space: 16 }) {
      Image($r('app.media.wechat_donate'))
        .width(248)
        .height(310)
        .objectFit(ImageFit.Contain)
        .borderRadius(16)
        .backgroundColor('#FFFFFF')

      Column({ space: 4 }) {
        Text('感谢支持 WireNext 持续维护')
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.text_primary'))
        Text('微信扫码请作者喝杯咖啡')
          .fontSize(13)
          .fontColor($r('app.color.text_secondary'))
      }
      .alignItems(HorizontalAlign.Center)
    }
    .width('100%')
    .padding({ left: 20, right: 20, top: 8, bottom: 32 })
    .alignItems(HorizontalAlign.Center)
  }

  @Builder
  private subPageHeader(title: string) {
    Row({ space: 8 }) {
      Button() {
        Row({ space: 4 }) {
          SymbolGlyph($r('sys.symbol.chevron_left'))
            .fontSize(16)
            .fontColor([$r('app.color.brand')])
            .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          Text('返回')
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.brand'))
        }
      }
      .type(ButtonType.Normal)
      .backgroundColor(Color.Transparent)
      .borderRadius(10)
      .padding({ left: 4, right: 8, top: 6, bottom: 6 })
      .hoverEffect(HoverEffect.Highlight)
      .onClick(() => { this.activeSubPage = ''; })

      Text(title)
        .fontSize(16)
        .fontWeight(FontWeight.Bold)
        .fontColor($r('app.color.text_primary'))
        .layoutWeight(1)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    }
    .width('100%')
    .padding({ left: 12, right: 16, top: 4, bottom: 6 })
  }

  build() {
    if (this.activeSubPage === 'legal') {
      Column({ space: 4 }) {
        this.subPageHeader(this.legalTitle())
        LegalDocumentSheet({
          docKind: this.legalDocKind,
        })
          .layoutWeight(1)
      }
      .width('100%')
    } else if (this.activeSubPage === 'donate') {
      Column({ space: 8 }) {
        this.subPageHeader('赞赏支持')
        this.donateSheetBuilder()
      }
      .width('100%')
    } else {
    Scroll() {
      Column({ space: 14 }) {
        // Card 1: About, Author & Donate
        Column() {
          Row({ space: 14 }) {
            Image($r('app.media.app_icon'))
              .width(54)
              .height(54)
              .borderRadius(14)
            Column({ space: 3 }) {
              Text('WireNext')
                .fontSize(19)
                .fontWeight(FontWeight.Bold)
                .fontColor($r('app.color.text_primary'))
              Text(APP_VERSION_DISPLAY)
                .fontSize(13)
                .fontColor($r('app.color.text_secondary'))
                .fontFeature("'tnum' 1")
            }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Start)
          }
          .width('100%')
          .padding({ left: 16, right: 16, top: 16, bottom: 14 })

          Divider().color($r('app.color.divider')).strokeWidth(0.5).margin({ left: 16, right: 16 })
          // Reactive rows inlined directly (avoid ArkUI V2 @Builder primitive capture)
          Row({ space: 10 }) {
            Text('隧道内核').fontSize(14).fontColor($r('app.color.text_secondary'))
            Text(this.kernelVer || 'boringtun 0.7')
              .fontSize(14).fontWeight(FontWeight.Medium).fontColor($r('app.color.text_primary'))
              .fontFeature("'tnum' 1").layoutWeight(1).textAlign(TextAlign.End)
              .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
          }.width('100%').padding({ left: 16, right: 16, top: 12, bottom: 12 })
          Divider().color($r('app.color.divider')).strokeWidth(0.5).margin({ left: 16, right: 16 })

          Row({ space: 10 }) {
            Text('开源协议').fontSize(14).fontColor($r('app.color.text_secondary'))
            Text('MIT / BSD-3-Clause')
              .fontSize(14).fontWeight(FontWeight.Medium).fontColor($r('app.color.text_primary'))
              .layoutWeight(1).textAlign(TextAlign.End)
          }.width('100%').padding({ left: 16, right: 16, top: 12, bottom: 12 })
          Divider().color($r('app.color.divider')).strokeWidth(0.5).margin({ left: 16, right: 16 })
          Row({ space: 10 }) {
            Text('作者')
              .fontSize(14)
              .fontColor($r('app.color.text_secondary'))
            Text('Gelis · github.com/Gelis826/WireNext')
              .fontSize(13)
              .fontColor($r('app.color.brand'))
              .layoutWeight(1)
              .textAlign(TextAlign.End)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .width('100%')
          .padding({ left: 16, right: 16, top: 12, bottom: 12 })
          .hoverEffect(HoverEffect.Highlight)
          .onClick(() => { this.copyRepoUrl(); })

          Divider().color($r('app.color.divider')).strokeWidth(0.5).margin({ left: 16, right: 16 })

          Row({ space: 10 }) {
            SymbolGlyph($r('sys.symbol.heart_fill'))
              .fontSize(18)
              .fontColor([$r('app.color.status_failed')])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
            Text('请作者喝杯咖啡')
              .fontSize(14)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.text_primary'))
              .layoutWeight(1)
            Text('微信赞赏')
              .fontSize(13)
              .fontColor($r('app.color.text_secondary'))
            SymbolGlyph($r('sys.symbol.chevron_right'))
              .fontSize(15)
              .fontColor([$r('app.color.text_tertiary')])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          }
          .width('100%')
          .padding({ left: 16, right: 16, top: 13, bottom: 14 })
          .hoverEffect(HoverEffect.Highlight)
          .onClick(() => { this.activeSubPage = 'donate'; })
        }
        .width('100%')
        .borderRadius(20)
        .backgroundColor($r('app.color.surface_sheet_card'))

        // Card 2: Connection Diagnostics & Redacted Logs (inlined reactive rows)
        Column({ space: 0 }) {
          Row({ space: 10 }) {
            Text('连接状态').fontSize(14).fontColor($r('app.color.text_secondary'))
            Text(getStateLabel(this.telemetry.state))
              .fontSize(14).fontWeight(FontWeight.Medium).fontColor($r('app.color.text_primary'))
              .layoutWeight(1).textAlign(TextAlign.End)
          }.width('100%').padding({ left: 16, right: 16, top: 12, bottom: 12 })
          Divider().color($r('app.color.divider')).strokeWidth(0.5).margin({ left: 16, right: 16 })

          Row({ space: 10 }) {
            Text('物理网络').fontSize(14).fontColor($r('app.color.text_secondary'))
            Text(this.netLabel)
              .fontSize(14).fontWeight(FontWeight.Medium).fontColor($r('app.color.text_primary'))
              .layoutWeight(1).textAlign(TextAlign.End)
          }.width('100%').padding({ left: 16, right: 16, top: 12, bottom: 12 })
          Divider().color($r('app.color.divider')).strokeWidth(0.5).margin({ left: 16, right: 16 })

          Row({ space: 10 }) {
            Text('最新握手').fontSize(14).fontColor($r('app.color.text_secondary'))
            Text(formatHandshakeAgo(this.telemetry.lastHandshakeSec))
              .fontSize(14).fontWeight(FontWeight.Medium).fontColor($r('app.color.text_primary'))
              .fontFeature("'tnum' 1").layoutWeight(1).textAlign(TextAlign.End)
          }.width('100%').padding({ left: 16, right: 16, top: 12, bottom: 12 })
          Divider().color($r('app.color.divider')).strokeWidth(0.5).margin({ left: 16, right: 16 })

          if (this.telemetry.errorMessage.length > 0) {
            Row({ space: 10 }) {
              Text('最近错误').fontSize(14).fontColor($r('app.color.text_secondary'))
              Text(this.telemetry.errorMessage)
                .fontSize(14).fontWeight(FontWeight.Medium).fontColor($r('app.color.status_failed'))
                .layoutWeight(1).textAlign(TextAlign.End).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
            }.width('100%').padding({ left: 16, right: 16, top: 12, bottom: 12 })
            Divider().color($r('app.color.divider')).strokeWidth(0.5).margin({ left: 16, right: 16 })
          }

          Column({ space: 8 }) {
            Row() {
              Text('脱敏运行日志')
                .fontSize(13)
                .fontColor($r('app.color.text_secondary'))
                .layoutWeight(1)
              Text('刷新')
                .fontSize(13)
                .fontColor($r('app.color.brand'))
                .borderRadius(6)
                .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                .hoverEffect(HoverEffect.Highlight)
                .onClick(() => { this.refreshDiagnostics(); })
            }
            .width('100%')

            Scroll() {
              Text(this.logText || '暂无运行日志')
                .fontSize(11)
                .lineHeight(16)
                .fontColor($r('app.color.text_secondary'))
                .fontFeature("'tnum' 1")
                .width('100%')
            }
            .height(this.isWideScreen ? 240 : 128)
            .width('100%')
            .padding(10)
            .borderRadius(12)
            .backgroundColor($r('app.color.surface_subtle'))
            .align(Alignment.TopStart)

            Row({ space: 8 }) {
              Button('复制日志')
                .layoutWeight(1)
                .height(36)
                .fontSize(13)
                .fontColor($r('app.color.text_primary'))
                .backgroundColor($r('app.color.surface_subtle'))
                .borderRadius(18)
                .hoverEffect(HoverEffect.Highlight)
                .onClick(() => { this.copyLogs(); })
              Button('导出 .log')
                .layoutWeight(1)
                .height(36)
                .fontSize(13)
                .fontColor($r('app.color.text_primary'))
                .backgroundColor($r('app.color.surface_subtle'))
                .borderRadius(18)
                .hoverEffect(HoverEffect.Highlight)
                .onClick(() => { this.exportLogs(); })
              Button('清空')
                .height(36)
                .padding({ left: 16, right: 16 })
                .fontSize(13)
                .fontColor($r('app.color.status_failed'))
                .backgroundColor($r('app.color.status_failed_soft'))
                .borderRadius(18)
                .hoverEffect(HoverEffect.Highlight)
                .onClick(() => {
                  diagLogs.clear();
                  this.logText = diagLogs.formatText();
                })
            }
            .width('100%')
          }
          .width('100%')
          .padding({ left: 16, right: 16, top: 12, bottom: 14 })
        }
        .width('100%')
        .borderRadius(20)
        .backgroundColor($r('app.color.surface_sheet_card'))

        // Card 3: Background Retention Status & Quick Jump (inlined reactive rows)
        Column() {
          Row({ space: 10 }) {
            Text('长时任务 (DATA_TRANSFER)').fontSize(14).fontColor($r('app.color.text_secondary'))
            Text(this.keepAliveRunning ? '运行中' : '未启动')
              .fontSize(14).fontWeight(FontWeight.Medium)
              .fontColor(this.keepAliveRunning ? $r('app.color.status_connected') : $r('app.color.text_secondary'))
              .layoutWeight(1).textAlign(TextAlign.End)
          }.width('100%').padding({ left: 16, right: 16, top: 12, bottom: 12 })
          Divider().color($r('app.color.divider')).strokeWidth(0.5).margin({ left: 16, right: 16 })

          Row({ space: 10 }) {
            Text('通知权限').fontSize(14).fontColor($r('app.color.text_secondary'))
            Text(this.notificationEnabled ? '已开启' : '未开启')
              .fontSize(14).fontWeight(FontWeight.Medium)
              .fontColor(this.notificationEnabled ? $r('app.color.status_connected') : $r('app.color.status_pending'))
              .layoutWeight(1).textAlign(TextAlign.End)
          }.width('100%').padding({ left: 16, right: 16, top: 12, bottom: 12 })
          Divider().color($r('app.color.divider')).strokeWidth(0.5).margin({ left: 16, right: 16 })
          Row({ space: 10 }) {
            Text('打开应用设置（保活 / 通知）')
              .fontSize(14)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.brand'))
              .layoutWeight(1)
            SymbolGlyph($r('sys.symbol.chevron_right'))
              .fontSize(15)
              .fontColor([$r('app.color.text_tertiary')])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          }
          .width('100%')
          .padding({ left: 16, right: 16, top: 13, bottom: 14 })
          .hoverEffect(HoverEffect.Highlight)
          .onClick(() => { this.openAppSettings(); })
        }
        .width('100%')
        .borderRadius(20)
        .backgroundColor($r('app.color.surface_sheet_card'))

        // Card 4: Legal, Contact & Optional MIIT ICP Filing
        Column() {
          Row({ space: 10 }) {
            Text('隐私政策')
              .fontSize(14)
              .fontColor($r('app.color.text_primary'))
              .layoutWeight(1)
            SymbolGlyph($r('sys.symbol.chevron_right'))
              .fontSize(15)
              .fontColor([$r('app.color.text_tertiary')])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          }
          .width('100%')
          .padding({ left: 16, right: 16, top: 13, bottom: 13 })
          .hoverEffect(HoverEffect.Highlight)
          .onClick(() => { this.openLegal('privacy'); })

          Divider().color($r('app.color.divider')).strokeWidth(0.5).margin({ left: 16, right: 16 })

          Row({ space: 10 }) {
            Text('用户协议')
              .fontSize(14)
              .fontColor($r('app.color.text_primary'))
              .layoutWeight(1)
            SymbolGlyph($r('sys.symbol.chevron_right'))
              .fontSize(15)
              .fontColor([$r('app.color.text_tertiary')])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          }
          .width('100%')
          .padding({ left: 16, right: 16, top: 13, bottom: 13 })
          .hoverEffect(HoverEffect.Highlight)
          .onClick(() => { this.openLegal('terms'); })

          Divider().color($r('app.color.divider')).strokeWidth(0.5).margin({ left: 16, right: 16 })

          Row({ space: 10 }) {
            Text('开源许可声明')
              .fontSize(14)
              .fontColor($r('app.color.text_primary'))
              .layoutWeight(1)
            SymbolGlyph($r('sys.symbol.chevron_right'))
              .fontSize(15)
              .fontColor([$r('app.color.text_tertiary')])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          }
          .width('100%')
          .padding({ left: 16, right: 16, top: 13, bottom: 13 })
          .hoverEffect(HoverEffect.Highlight)
          .onClick(() => { this.openLegal('licenses'); })

          Divider().color($r('app.color.divider')).strokeWidth(0.5).margin({ left: 16, right: 16 })

          Row({ space: 10 }) {
            Text('开发者联系邮箱')
              .fontSize(14)
              .fontColor($r('app.color.text_secondary'))
            Text(`${DEVELOPER_NAME} · ${SUPPORT_EMAIL}`)
              .fontSize(13)
              .fontColor($r('app.color.brand'))
              .layoutWeight(1)
              .textAlign(TextAlign.End)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .width('100%')
          .padding({ left: 16, right: 16, top: 13, bottom: 13 })
          .hoverEffect(HoverEffect.Highlight)
          .onClick(() => { this.copySupportEmail(); })

          if (APP_ICP_FILING_NO.length > 0) {
            Divider().color($r('app.color.divider')).strokeWidth(0.5).margin({ left: 16, right: 16 })
            Row({ space: 10 }) {
              Text('APP 备案号')
                .fontSize(14)
                .fontColor($r('app.color.text_secondary'))
              Text(APP_ICP_FILING_NO)
                .fontSize(13)
                .fontColor($r('app.color.brand'))
                .layoutWeight(1)
                .textAlign(TextAlign.End)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
            .width('100%')
            .padding({ left: 16, right: 16, top: 13, bottom: 13 })
            .hoverEffect(HoverEffect.Highlight)
            .onClick(() => { this.openBeianWebsite(); })
          }
        }
        .width('100%')
        .borderRadius(20)
        .backgroundColor($r('app.color.surface_sheet_card'))

        // Card 5: Minimal 3-line import guide
        Column() {
          this.guideLine($r('sys.symbol.doc_text'), '文件导入：支持直接打开、拖入或选择 .conf')
          this.guideLine($r('sys.symbol.qrcode'), '图片与扫码：相册二维码离线识别')
          this.guideLine($r('sys.symbol.share'), '剪贴板与碰一碰：零权限安全导入', true)
        }
        .width('100%')
        .borderRadius(20)
        .backgroundColor($r('app.color.surface_sheet_card'))
        .margin({ bottom: 24 })
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 4, bottom: 8 })
    }
    .width('100%')
    .align(Alignment.TopStart)
    .scrollBar(BarState.Off)
    .nestedScroll({
      scrollForward: NestedScrollMode.PARENT_FIRST,
      scrollBackward: NestedScrollMode.SELF_FIRST,
    })
    }
  }
}
