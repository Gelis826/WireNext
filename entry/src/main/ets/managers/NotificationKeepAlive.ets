import { common, wantAgent, WantAgent } from '@kit.AbilityKit';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { BusinessError, commonEventManager } from '@kit.BasicServicesKit';
import { notificationManager } from '@kit.NotificationKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { TunnelState } from '../models/TunnelModels';

const DOMAIN: number = 0x2026;
const TAG: string = 'KeepAlive';
const FALLBACK_NOTIFICATION_ID: number = 9001;
const DISCONNECT_ACTION_EVENT: string = 'dev.gelis.wglink.ACTION_DISCONNECT';
const REQ_CODE_OPEN_APP: number = 1001;
const REQ_CODE_DISCONNECT: number = 1002;
const REACQUIRE_DEBOUNCE_MS: number = 15000;
const MAX_REACQUIRE_ATTEMPTS: number = 3;

export interface NotificationStatusSnapshot {
  tunnelName: string;
  state: number;
}

/**
 * Silent, single-notification background retention coordinator for HarmonyOS API 26.
 *
 * CRITICAL REAL-DEVICE FIX (verified on CMM-AL10 HarmonyOS 7.0):
 * - Huawei's LIVE_VIEW slot (`SlotType.LIVE_VIEW` + `downloadTemplate`) triggers a
 *   haptic alert on EVERY `notificationManager.publish()` call even when
 *   `isAlertOnce: true` is set.
 * - Therefore we publish STRICTLY on semantic state transitions only (connecting /
 *   connected / reconnecting / stopping), with static calm copy and ZERO periodic
 *   rate/uptime/heartbeat republishing. Live throughput stays in the home sparkline
 *   and desktop widgets where it belongs.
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
  private lastPublishedStateKey: string = '';
  private cachedOpenAgent: WantAgent | null = null;
  private cachedDisconnectAgent: WantAgent | null = null;
  private disconnectNonce: string = '';
  private disconnectSubscriber: commonEventManager.CommonEventSubscriber | null = null;
  private onDisconnectAction: (() => void) | null = null;
  private lastSnapshot: NotificationStatusSnapshot | null = null;
  private reacquireTimer: number = -1;
  private reacquireAttempts: number = 0;

  constructor(context: common.UIAbilityContext) {
    this.context = context;
  }

  setDisconnectHandler(handler: (() => void) | null): void {
    this.onDisconnectAction = handler;
  }

  isRunning(): boolean {
    return this.continuousRunning;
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

  private clearReacquireTimer(): void {
    if (this.reacquireTimer >= 0) {
      clearTimeout(this.reacquireTimer);
      this.reacquireTimer = -1;
    }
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
        this.lastPublishedStateKey = '';
        if (this.active) {
          this.scheduleReacquire();
        }
      });
      this.cancelRegistered = true;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'register continuousTaskCancel failed: %{public}s', JSON.stringify(err));
    }
  }

  private scheduleReacquire(): void {
    if (!this.active || this.reacquireTimer >= 0 || this.reacquireAttempts >= MAX_REACQUIRE_ATTEMPTS) {
      return;
    }
    this.reacquireAttempts += 1;
    this.reacquireTimer = setTimeout(() => {
      this.reacquireTimer = -1;
      this.reacquireSafe();
    }, REACQUIRE_DEBOUNCE_MS);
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

  private stateBucket(state: number): string {
    switch (state) {
      case TunnelState.PREPARING:
      case TunnelState.CONNECTING:
        return 'connecting';
      case TunnelState.RECONNECTING:
        return 'reconnecting';
      case TunnelState.STOPPING:
        return 'stopping';
      default:
        return 'connected';
    }
  }

  private formatTitle(snapshot: NotificationStatusSnapshot): string {
    const name = snapshot.tunnelName || 'WireGuard';
    const bucket = this.stateBucket(snapshot.state);
    if (bucket === 'connecting') {
      return `正在连接 ${name}`;
    }
    if (bucket === 'reconnecting') {
      return `正在重连 ${name}`;
    }
    if (bucket === 'stopping') {
      return `正在断开 ${name}`;
    }
    return `WireNext · ${name}`;
  }

  private formatBody(snapshot: NotificationStatusSnapshot): string {
    const bucket = this.stateBucket(snapshot.state);
    if (bucket === 'connecting') {
      return '正在建立加密隧道…';
    }
    if (bucket === 'reconnecting') {
      return '网络已变化，正在恢复连接…';
    }
    if (bucket === 'stopping') {
      return '正在安全关闭隧道…';
    }
    return '已保护 · 加密隧道运行中';
  }

  private formatAdditionalText(snapshot: NotificationStatusSnapshot): string {
    const bucket = this.stateBucket(snapshot.state);
    if (bucket === 'connecting') {
      return '连接中';
    }
    if (bucket === 'reconnecting') {
      return '重连中';
    }
    if (bucket === 'stopping') {
      return '断开中';
    }
    return '已保护';
  }

  async start(snapshot: NotificationStatusSnapshot): Promise<void> {
    this.active = true;
    this.reacquireAttempts = 0;
    this.clearReacquireTimer();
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
      hilog.warn(DOMAIN, TAG, 'startBackgroundRunning fallback: %{public}s', JSON.stringify(err));
    }

    await this.publishIfStateChanged(snapshot);
  }

  private async reacquireSafe(): Promise<void> {
    if (!this.active || this.continuousRunning) {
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
      if (this.lastSnapshot) {
        await this.publishIfStateChanged(this.lastSnapshot);
      }
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 're-acquire declined: %{public}s', JSON.stringify(err));
    }
  }

  async updateState(snapshot: NotificationStatusSnapshot): Promise<void> {
    if (!this.active) {
      return;
    }
    this.lastSnapshot = snapshot;
    await this.publishIfStateChanged(snapshot);
  }

  /**
   * Clears the cached semantic state key and republishes the ongoing notification once
   * (e.g. immediately after the user grants notification permission while a tunnel is active).
   */
  async forceRepublish(snapshot?: NotificationStatusSnapshot): Promise<void> {
    const target = snapshot ?? this.lastSnapshot;
    if (!target) {
      return;
    }
    this.lastPublishedStateKey = '';
    await this.start(target);
  }

  private async publishIfStateChanged(snapshot: NotificationStatusSnapshot): Promise<void> {
    const targetId = this.continuousNotifId >= 0 ? this.continuousNotifId : FALLBACK_NOTIFICATION_ID;
    const bucket = this.stateBucket(snapshot.state);
    const stateKey = `${targetId}|${snapshot.tunnelName || 'WireGuard'}|${bucket}`;
    // Strictly one publish per semantic state transition (zero periodic vibration!)
    if (stateKey === this.lastPublishedStateKey) {
      return;
    }

    const title = this.formatTitle(snapshot);
    const text = this.formatBody(snapshot);
    const additionalText = this.formatAdditionalText(snapshot);

    const openAgent = await this.getOpenAppAgent();
    const disconnectAgent = await this.getDisconnectAgent();
    const isLiveViewSlot = this.continuousRunning &&
      this.continuousNotifId >= 0 &&
      this.continuousSlotType === notificationManager.SlotType.LIVE_VIEW;

    const buildLiveViewReq = (includeButtons: boolean, useUpdateOnly: boolean): notificationManager.NotificationRequest => {
      const req: notificationManager.NotificationRequest = {
        id: this.continuousNotifId,
        wantAgent: openAgent,
        isOngoing: true,
        isUnremovable: true,
        isAlertOnce: true,
        isStopwatch: false,
        tapDismissed: false,
        updateOnly: useUpdateOnly,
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
          await notificationManager.publish(buildLiveViewReq(true, true));
          published = true;
          hilog.info(DOMAIN, TAG, 'Published silent LIVE_VIEW state=%{public}s id=%{public}d',
            bucket, this.continuousNotifId);
        } catch (firstErr) {
          const fe = firstErr as BusinessError;
          hilog.debug(DOMAIN, TAG, 'LIVE_VIEW updateOnly+btn skipped (code=%{public}d)', fe.code ?? -1);
        }
        if (!published) {
          try {
            await notificationManager.publish(buildLiveViewReq(true, false));
            published = true;
            hilog.info(DOMAIN, TAG, 'Published silent LIVE_VIEW state=%{public}s id=%{public}d (fallback updateOnly=false)',
              bucket, this.continuousNotifId);
          } catch (secondErr) {
            const se = secondErr as BusinessError;
            hilog.debug(DOMAIN, TAG, 'LIVE_VIEW btn skipped (code=%{public}d), retrying clean', se.code ?? -1);
          }
        }
        if (!published) {
          await notificationManager.publish(buildLiveViewReq(false, false));
          hilog.info(DOMAIN, TAG, 'Published silent LIVE_VIEW state=%{public}s id=%{public}d (no btn)',
            bucket, this.continuousNotifId);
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
        hilog.info(DOMAIN, TAG, 'Published fallback silent notif state=%{public}s id=%{public}d',
          bucket, targetId);
      }
      this.lastPublishedStateKey = stateKey;
    } catch (err) {
      const be = err as BusinessError;
      hilog.warn(DOMAIN, TAG, 'publish notification err (id=%{public}d slot=%{public}d code=%{public}d): %{public}s',
        targetId, this.continuousSlotType ?? -1, be.code ?? -1, be.message ?? '');
    }
  }

  async stop(): Promise<void> {
    this.active = false;
    this.reacquireAttempts = 0;
    this.clearReacquireTimer();
    this.lastSnapshot = null;
    this.lastPublishedStateKey = '';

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
