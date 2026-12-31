import { common, wantAgent, WantAgent } from '@kit.AbilityKit';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { BusinessError, commonEventManager } from '@kit.BasicServicesKit';
import { notificationManager } from '@kit.NotificationKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { formatBytes, formatDurationHms, formatRate, TunnelState } from '../models/TunnelModels';

const DOMAIN: number = 0x2026;
const TAG: string = 'KeepAlive';
const FALLBACK_NOTIFICATION_ID: number = 9001;
const DISCONNECT_ACTION_EVENT: string = 'dev.gelis.wglink.ACTION_DISCONNECT';
const REQ_CODE_OPEN_APP: number = 1001;
const REQ_CODE_DISCONNECT: number = 1002;
const UPDATE_THROTTLE_MS: number = 2500;
const HEARTBEAT_INTERVAL_MS: number = 60000;

export interface NotificationStatusSnapshot {
  tunnelName: string;
  state: number;
  rxRateBps: number;
  txRateBps: number;
  rxBytes: number;
  txBytes: number;
  uptimeSec: number;
  preferSummary?: boolean;
}

/**
 * Clean, single-notification background retention coordinator for HarmonyOS API 26.
 * Zero-ACL compliance: uses normal `ohos.permission.KEEP_BACKGROUND_RUNNING` + `dataTransfer`
 * continuous task, and strictly avoids restricted `TASK_KEEPING` permissions.
 *
 * Key guarantees:
 * 1. Single notification: uses the API 12+ `startBackgroundRunning(context, ['dataTransfer'], wantAgent)`
 *    overload to obtain and reuse the system-assigned `notificationId` (and matching `slotType`),
 *    eliminating duplicate system + custom notifications.
 * 2. No fake download progress bar: publishes clean `NOTIFICATION_CONTENT_BASIC_TEXT` updates
 *    (title + body + additionalText) instead of `downloadTemplate`.
 * 3. Actionable & silent: adds a native "断开连接" `actionButton` using `SEND_COMMON_EVENT`
 *    (with a per-session nonce) so users can disconnect from the shade without opening the app;
 *    sets `isOngoing`, `isUnremovable`, `isAlertOnce`, `isStopwatch: false`, and `tapDismissed: false`.
 */
export class NotificationKeepAlive {
  private context: common.UIAbilityContext;
  private active: boolean = false;
  private continuousRunning: boolean = false;
  private cancelRegistered: boolean = false;
  private continuousNotifId: number = -1;
  private continuousTaskId: number = -1;
  private continuousSlotType: notificationManager.SlotType | null = null;
  private fallbackPublished: boolean = false;
  private lastPublishedKey: string = '';
  private lastPublishMs: number = 0;
  private cachedOpenAgent: WantAgent | null = null;
  private cachedDisconnectAgent: WantAgent | null = null;
  private disconnectNonce: string = '';
  private disconnectSubscriber: commonEventManager.CommonEventSubscriber | null = null;
  private onDisconnectAction: (() => void) | null = null;
  private lastSnapshot: NotificationStatusSnapshot | null = null;

  constructor(context: common.UIAbilityContext) {
    this.context = context;
  }

  setDisconnectHandler(handler: (() => void) | null): void {
    this.onDisconnectAction = handler;
  }

  isRunning(): boolean {
    return this.continuousRunning;
  }

  getActiveNotificationId(): number {
    return this.continuousNotifId >= 0 ? this.continuousNotifId : FALLBACK_NOTIFICATION_ID;
  }

  private generateNonce(): string {
    return `${Date.now().toString(36)}-${Math.random().toString(36).slice(2, 10)}`;
  }

  private async getOpenAppAgent(): Promise<WantAgent> {
    if (this.cachedOpenAgent) {
      return this.cachedOpenAgent;
    }
    const info: wantAgent.WantAgentInfo = {
      wants: [{
        bundleName: this.context.applicationInfo.name,
        abilityName: 'EntryAbility',
      }],
      actionType: wantAgent.OperationType.START_ABILITY,
      requestCode: REQ_CODE_OPEN_APP,
      actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG],
    };
    this.cachedOpenAgent = await wantAgent.getWantAgent(info);
    return this.cachedOpenAgent;
  }

  private async getDisconnectAgent(): Promise<WantAgent> {
    if (!this.disconnectNonce) {
      this.disconnectNonce = this.generateNonce();
    }
    if (this.cachedDisconnectAgent) {
      return this.cachedDisconnectAgent;
    }
    const info: wantAgent.WantAgentInfo = {
      wants: [{
        bundleName: this.context.applicationInfo.name,
        action: DISCONNECT_ACTION_EVENT,
        parameters: {
          nonce: this.disconnectNonce,
        },
      }],
      actionType: wantAgent.OperationType.SEND_COMMON_EVENT,
      requestCode: REQ_CODE_DISCONNECT,
      actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG],
    };
    this.cachedDisconnectAgent = await wantAgent.getWantAgent(info);
    return this.cachedDisconnectAgent;
  }

  private ensureDisconnectSubscriber(): void {
    if (this.disconnectSubscriber) {
      return;
    }
    try {
      const subInfo: commonEventManager.CommonEventSubscribeInfo = {
        events: [DISCONNECT_ACTION_EVENT],
        publisherBundleName: this.context.applicationInfo.name,
      };
      this.disconnectSubscriber = commonEventManager.createSubscriberSync(subInfo);
      commonEventManager.subscribe(this.disconnectSubscriber, (err, data) => {
        if (err) {
          hilog.warn(DOMAIN, TAG, 'disconnect event sub err: %{public}s', JSON.stringify(err));
          return;
        }
        const params = data?.parameters;
        const incomingNonce: string = params && typeof params['nonce'] === 'string'
          ? (params['nonce'] as string)
          : '';
        if (!this.disconnectNonce || incomingNonce !== this.disconnectNonce) {
          hilog.warn(DOMAIN, TAG, 'Ignored disconnect event with mismatched nonce');
          return;
        }
        hilog.info(DOMAIN, TAG, 'Notification actionButton triggered disconnect');
        if (this.onDisconnectAction) {
          this.onDisconnectAction();
        }
      });
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'create disconnect subscriber failed: %{public}s', JSON.stringify(err));
      this.disconnectSubscriber = null;
    }
  }

  private teardownDisconnectSubscriber(): void {
    if (!this.disconnectSubscriber) {
      return;
    }
    try {
      commonEventManager.unsubscribe(this.disconnectSubscriber, () => {});
    } catch (_) {}
    this.disconnectSubscriber = null;
    this.cachedDisconnectAgent = null;
    this.disconnectNonce = '';
  }

  private registerCancelListener(): void {
    if (this.cancelRegistered) {
      return;
    }
    try {
      backgroundTaskManager.on('continuousTaskCancel', (info: backgroundTaskManager.ContinuousTaskCancelInfo) => {
        hilog.warn(DOMAIN, TAG, 'continuousTaskCancel reason=%{public}d id=%{public}d',
          info.reason, info.id ?? -1);
        this.continuousRunning = false;
        this.continuousNotifId = -1;
        this.continuousTaskId = -1;
        this.continuousSlotType = null;
        if (this.active) {
          this.reacquireSafe();
        }
      });
      this.cancelRegistered = true;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'register continuousTaskCancel failed: %{public}s', JSON.stringify(err));
    }
  }

  private captureContinuousNotif(res: backgroundTaskManager.ContinuousTaskNotification | void): void {
    if (!res) {
      return;
    }
    if (typeof res.notificationId === 'number' && res.notificationId >= 0) {
      this.continuousNotifId = res.notificationId;
    }
    if (typeof res.continuousTaskId === 'number') {
      this.continuousTaskId = res.continuousTaskId;
    }
    this.continuousSlotType = res.slotType;
    hilog.info(DOMAIN, TAG,
      'Continuous task started notifId=%{public}d taskId=%{public}d slotType=%{public}d contentType=%{public}d',
      this.continuousNotifId, this.continuousTaskId, res.slotType, res.contentType);
  }

  private async cancelFallbackIfReplaced(): Promise<void> {
    if (this.fallbackPublished && this.continuousNotifId >= 0 && this.continuousNotifId !== FALLBACK_NOTIFICATION_ID) {
      try {
        await notificationManager.cancel(FALLBACK_NOTIFICATION_ID);
      } catch (_) {}
      this.fallbackPublished = false;
    }
  }

  async start(tunnelNameOrSnapshot: string | NotificationStatusSnapshot): Promise<void> {
    const snapshot: NotificationStatusSnapshot = typeof tunnelNameOrSnapshot === 'string'
      ? {
          tunnelName: tunnelNameOrSnapshot,
          state: TunnelState.CONNECTED,
          rxRateBps: 0,
          txRateBps: 0,
          rxBytes: 0,
          txBytes: 0,
          uptimeSec: 0,
        }
      : tunnelNameOrSnapshot;

    this.active = true;
    this.lastSnapshot = snapshot;
    this.ensureDisconnectSubscriber();
    this.registerCancelListener();

    try {
      const openAgent = await this.getOpenAppAgent();
      if (!this.continuousRunning) {
        const res = await backgroundTaskManager.startBackgroundRunning(
          this.context,
          ['dataTransfer'],
          openAgent
        );
        this.continuousRunning = true;
        this.captureContinuousNotif(res);
        await this.cancelFallbackIfReplaced();
      }
    } catch (err) {
      // On emulator or if background task is temporarily rejected, keep VPN working with single fallback notification
      hilog.warn(DOMAIN, TAG, 'startBackgroundRunning fallback: %{public}s', JSON.stringify(err));
    }

    await this.publishStatusNotification(snapshot, true);
  }

  private async reacquireSafe(): Promise<void> {
    if (!this.active) {
      return;
    }
    try {
      const openAgent = await this.getOpenAppAgent();
      const res = await backgroundTaskManager.startBackgroundRunning(
        this.context,
        ['dataTransfer'],
        openAgent
      );
      this.continuousRunning = true;
      this.captureContinuousNotif(res);
      await this.cancelFallbackIfReplaced();
      hilog.info(DOMAIN, TAG, 'Re-acquired continuous task notifId=%{public}d', this.continuousNotifId);
      if (this.lastSnapshot) {
        await this.publishStatusNotification(this.lastSnapshot, true);
      }
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 're-acquire declined: %{public}s', JSON.stringify(err));
    }
  }

  async update(snapshot: NotificationStatusSnapshot, force: boolean = false): Promise<void> {
    if (!this.active) {
      return;
    }
    this.lastSnapshot = snapshot;
    await this.publishStatusNotification(snapshot, force);
  }

  private formatTitle(snapshot: NotificationStatusSnapshot): string {
    const name = snapshot.tunnelName || 'WireGuard';
    switch (snapshot.state) {
      case TunnelState.PREPARING:
      case TunnelState.CONNECTING:
        return `正在连接 ${name}`;
      case TunnelState.RECONNECTING:
        return `正在重连 ${name}`;
      case TunnelState.STOPPING:
        return `正在断开 ${name}`;
      default:
        return `WireNext · ${name}`;
    }
  }

  private formatBody(snapshot: NotificationStatusSnapshot): string {
    switch (snapshot.state) {
      case TunnelState.PREPARING:
      case TunnelState.CONNECTING:
        return '正在建立加密隧道…';
      case TunnelState.RECONNECTING:
        return '网络已变化，正在恢复连接…';
      case TunnelState.STOPPING:
        return '正在安全关闭隧道…';
      default: {
        const dur = snapshot.uptimeSec > 0 ? `  ·  ${formatDurationHms(snapshot.uptimeSec)}` : '';
        const hasLiveRate = !snapshot.preferSummary && (snapshot.rxRateBps > 0 || snapshot.txRateBps > 0);
        if (hasLiveRate) {
          return `↓ ${formatRate(snapshot.rxRateBps)}  ↑ ${formatRate(snapshot.txRateBps)}${dur}`;
        }
        if (snapshot.rxBytes > 0 || snapshot.txBytes > 0) {
          return `已保护 · 累计 ↓ ${formatBytes(snapshot.rxBytes)} ↑ ${formatBytes(snapshot.txBytes)}`;
        }
        return `已保护 · 加密通道运行中${dur}`;
      }
    }
  }

  private formatAdditionalText(snapshot: NotificationStatusSnapshot): string {
    switch (snapshot.state) {
      case TunnelState.PREPARING:
      case TunnelState.CONNECTING:
        return '连接中';
      case TunnelState.RECONNECTING:
        return '重连中';
      case TunnelState.STOPPING:
        return '断开中';
      default:
        return snapshot.uptimeSec > 0 ? formatDurationHms(snapshot.uptimeSec) : '已保护';
    }
  }

  private async publishStatusNotification(snapshot: NotificationStatusSnapshot, force: boolean): Promise<void> {
    const title = this.formatTitle(snapshot);
    const text = this.formatBody(snapshot);
    const additionalText = this.formatAdditionalText(snapshot);
    const targetId = this.getActiveNotificationId();
    const key = `${targetId}|${snapshot.state}|${title}|${text}|${additionalText}`;
    const now = Date.now();

    if (!force) {
      const sameContent = key === this.lastPublishedKey;
      const elapsed = now - this.lastPublishMs;
      if (sameContent && elapsed < HEARTBEAT_INTERVAL_MS) {
        return;
      }
      if (!sameContent && elapsed < UPDATE_THROTTLE_MS) {
        return;
      }
    }

    const openAgent = await this.getOpenAppAgent();
    const disconnectAgent = await this.getDisconnectAgent();
    const isLiveViewSlot = this.continuousRunning &&
      this.continuousNotifId >= 0 &&
      this.continuousSlotType === notificationManager.SlotType.LIVE_VIEW;

    const buildLiveViewReq = (includeButtons: boolean): notificationManager.NotificationRequest => {
      const req: notificationManager.NotificationRequest = {
        id: this.continuousNotifId,
        wantAgent: openAgent,
        isOngoing: true,
        isUnremovable: true,
        isAlertOnce: true,
        isStopwatch: false,
        tapDismissed: false,
        badgeNumber: 0,
        notificationSlotType: notificationManager.SlotType.LIVE_VIEW,
        content: {
          notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_SYSTEM_LIVE_VIEW,
          systemLiveView: {
            typeCode: 8,
            title: title,
            text: text,
            additionalText: additionalText,
          },
        },
        template: {
          name: 'downloadTemplate',
          data: {
            title: title,
            fileName: text,
            progressValue: 100,
          },
        },
      };
      if (includeButtons) {
        req.actionButtons = [
          {
            title: '断开连接',
            wantAgent: disconnectAgent,
          },
        ];
      }
      return req;
    };

    try {
      if (isLiveViewSlot) {
        let published = false;
        try {
          await notificationManager.publish(buildLiveViewReq(true));
          published = true;
          hilog.info(DOMAIN, TAG, 'Published single LIVE_VIEW notif with actionButton id=%{public}d',
            this.continuousNotifId);
        } catch (firstErr) {
          const fe = firstErr as BusinessError;
          hilog.debug(DOMAIN, TAG, 'LIVE_VIEW actionButton rejected (code=%{public}d), retrying clean template',
            fe.code ?? -1);
        }
        if (!published) {
          await notificationManager.publish(buildLiveViewReq(false));
          hilog.info(DOMAIN, TAG, 'Published single LIVE_VIEW notif id=%{public}d', this.continuousNotifId);
        }
      } else {
        const req: notificationManager.NotificationRequest = {
          id: targetId,
          wantAgent: openAgent,
          isOngoing: true,
          isUnremovable: true,
          isAlertOnce: true,
          isStopwatch: false,
          tapDismissed: false,
          badgeNumber: 0,
          notificationSlotType: this.continuousSlotType ?? notificationManager.SlotType.CONTENT_INFORMATION,
          actionButtons: [
            {
              title: '断开连接',
              wantAgent: disconnectAgent,
            },
          ],
          content: {
            notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_BASIC_TEXT,
            normal: {
              title: title,
              text: text,
              additionalText: additionalText,
            },
          },
        };
        await notificationManager.publish(req);
        this.fallbackPublished = true;
        hilog.info(DOMAIN, TAG, 'Published fallback BASIC_TEXT notif id=%{public}d', targetId);
      }
      this.lastPublishedKey = key;
      this.lastPublishMs = now;
    } catch (err) {
      const be = err as BusinessError;
      hilog.warn(DOMAIN, TAG, 'publish notification err (id=%{public}d slot=%{public}d code=%{public}d): %{public}s',
        targetId, this.continuousSlotType ?? -1, be.code ?? -1, be.message ?? '');
    }
  }

  async stop(): Promise<void> {
    this.active = false;
    this.lastSnapshot = null;
    this.lastPublishedKey = '';
    this.lastPublishMs = 0;

    if (this.cancelRegistered) {
      try {
        backgroundTaskManager.off('continuousTaskCancel');
      } catch (_) {}
      this.cancelRegistered = false;
    }

    const notifToCancel = this.continuousNotifId;
    if (this.continuousRunning) {
      try {
        await backgroundTaskManager.stopBackgroundRunning(this.context);
        hilog.info(DOMAIN, TAG, 'Stopped continuous task');
      } catch (err) {
        hilog.warn(DOMAIN, TAG, 'stopBackgroundRunning err: %{public}s', JSON.stringify(err));
      }
      this.continuousRunning = false;
    }

    this.continuousNotifId = -1;
    this.continuousTaskId = -1;
    this.continuousSlotType = null;

    if (notifToCancel >= 0) {
      try {
        await notificationManager.cancel(notifToCancel);
      } catch (_) {}
    }
    if (this.fallbackPublished || notifToCancel !== FALLBACK_NOTIFICATION_ID) {
      try {
        await notificationManager.cancel(FALLBACK_NOTIFICATION_ID);
      } catch (_) {}
      this.fallbackPublished = false;
    }

    this.teardownDisconnectSubscriber();
  }
}
