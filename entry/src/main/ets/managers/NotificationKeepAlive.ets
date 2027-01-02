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
const REACQUIRE_DEBOUNCE_MS: number = 2500;
const MAX_AUTO_REACQUIRE_ATTEMPTS: number = 1;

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
 * - Therefore we publish STRICTLY on semantic state transitions or actual recovery
 *   after cancellation/missing notification, with static calm copy and ZERO periodic
 *   rate/uptime/heartbeat republishing. Live throughput stays in the home sparkline
 *   and desktop widgets where it belongs.
 */
export class NotificationKeepAlive {
  private context: common.UIAbilityContext;
  private active: boolean = false;
  private foreground: boolean = false;
  private continuousRunning: boolean = false;
  private userCancelled: boolean = false;
  private cancelRegistered: boolean = false;
  private continuousNotifId: number = -1;
  private continuousTaskId: number = -1;
  private continuousSlotType: notificationManager.SlotType | null = null;
  private continuousSlotUnknown: boolean = false;
  private fallbackPublished: boolean = false;
  private lastPublishedStateKey: string = '';
  private cachedOpenAgent: WantAgent | null = null;
  private cachedDisconnectAgent: WantAgent | null = null;
  private disconnectNonce: string = '';
  private disconnectSubscriber: commonEventManager.CommonEventSubscriber | null = null;
  private onDisconnectAction: (() => void) | null = null;
  private onStatusChange: ((running: boolean, reason: string) => void) | null = null;
  private lastSnapshot: NotificationStatusSnapshot | null = null;
  private reacquireTimer: number = -1;
  private autoReacquireAttempts: number = 0;
  private startInFlight: Promise<void> | null = null;
  private healInFlight: Promise<boolean> | null = null;
  private cancelHandler: ((info: backgroundTaskManager.ContinuousTaskCancelInfo) => void) | null = null;

  constructor(context: common.UIAbilityContext) {
    this.context = context;
  }

  setDisconnectHandler(handler: (() => void) | null): void {
    this.onDisconnectAction = handler;
  }

  setStatusChangeHandler(handler: ((running: boolean, reason: string) => void) | null): void {
    this.onStatusChange = handler;
  }

  setForeground(fg: boolean): void {
    const becameForeground = fg && !this.foreground;
    this.foreground = fg;
    if (becameForeground) {
      this.clearReacquireTimer();
    }
  }

  isRunning(): boolean {
    return this.continuousRunning;
  }

  private emitStatus(running: boolean, reason: string = ''): void {
    if (this.onStatusChange) {
      this.onStatusChange(running, reason);
    }
  }

  private formatCancelReason(reason: number): string {
    switch (reason) {
      case backgroundTaskManager.ContinuousTaskCancelReason.USER_CANCEL:
        return 'USER_CANCEL';
      case backgroundTaskManager.ContinuousTaskCancelReason.SYSTEM_CANCEL:
        return 'SYSTEM_CANCEL';
      case backgroundTaskManager.ContinuousTaskCancelReason.USER_CANCEL_REMOVE_NOTIFICATION:
        return 'USER_CANCEL_REMOVE_NOTIFICATION';
      case backgroundTaskManager.ContinuousTaskCancelReason.SYSTEM_CANCEL_DATA_TRANSFER_LOW_SPEED:
        return 'LOW_SPEED';
      default:
        return `CODE_${reason}`;
    }
  }

  private async queryOsContinuousTask(): Promise<backgroundTaskManager.ContinuousTaskInfo | null> {
    try {
      const fn = backgroundTaskManager.getAllContinuousTasks;
      if (typeof fn !== 'function') {
        return null;
      }
      const list = await backgroundTaskManager.getAllContinuousTasks(this.context);
      if (!Array.isArray(list) || list.length === 0) {
        return null;
      }
      for (const item of list) {
        const modes = item.backgroundModes ?? [];
        if (modes.includes('dataTransfer') || item.abilityName === 'EntryAbility') {
          return item;
        }
      }
      return null;
    } catch (err) {
      hilog.debug(DOMAIN, TAG, 'getAllContinuousTasks unavailable: %{public}s', JSON.stringify(err));
      return null;
    }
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
    const subInfo: commonEventManager.CommonEventSubscribeInfo = {
      events: [DISCONNECT_ACTION_EVENT],
      publisherBundleName: this.context.applicationInfo.name,
    };
    commonEventManager.createSubscriber(subInfo).then((subscriber) => {
      if (this.disconnectSubscriber) {
        return;
      }
      this.disconnectSubscriber = subscriber;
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
    }).catch((err: Error) => {
      hilog.warn(DOMAIN, TAG, 'create disconnect subscriber failed: %{public}s', JSON.stringify(err));
      this.disconnectSubscriber = null;
    });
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
      const handler = (info: backgroundTaskManager.ContinuousTaskCancelInfo): void => {
        if (
          this.continuousTaskId >= 0 &&
          typeof info.id === 'number' &&
          info.id >= 0 &&
          info.id !== this.continuousTaskId
        ) {
          return;
        }
        const reasonLabel = this.formatCancelReason(info.reason);
        hilog.warn(DOMAIN, TAG, 'continuousTaskCancel reason=%{public}s(%{public}d) id=%{public}d',
          reasonLabel, info.reason, info.id ?? -1);
        this.continuousRunning = false;
        this.continuousNotifId = -1;
        this.continuousTaskId = -1;
        this.continuousSlotType = null;
        this.continuousSlotUnknown = false;
        this.lastPublishedStateKey = '';

        const isUserCancel =
          info.reason === backgroundTaskManager.ContinuousTaskCancelReason.USER_CANCEL ||
          info.reason === backgroundTaskManager.ContinuousTaskCancelReason.USER_CANCEL_REMOVE_NOTIFICATION;
        const isLowSpeedCancel =
          info.reason === backgroundTaskManager.ContinuousTaskCancelReason.SYSTEM_CANCEL_DATA_TRANSFER_LOW_SPEED;

        if (isUserCancel) {
          this.userCancelled = true;
          this.emitStatus(false, `长时任务已停止 (${reasonLabel})，不再自动重弹`);
          return;
        }
        if (isLowSpeedCancel) {
          // Idle WireGuard tunnels trigger LOW_SPEED repeatedly; never loop-reacquire or vibrate
          this.emitStatus(false, `长时任务已停止 (${reasonLabel})`);
          return;
        }
        this.emitStatus(false, `长时任务已停止 (${reasonLabel})`);
        if (this.active) {
          this.scheduleReacquire();
        }
      };
      this.cancelHandler = handler;
      backgroundTaskManager.on('continuousTaskCancel', handler);
      this.cancelRegistered = true;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'register continuousTaskCancel failed: %{public}s', JSON.stringify(err));
    }
  }

  private scheduleReacquire(): void {
    if (!this.active || this.userCancelled || this.reacquireTimer >= 0) {
      return;
    }
    if (this.autoReacquireAttempts >= MAX_AUTO_REACQUIRE_ATTEMPTS) {
      return;
    }
    this.autoReacquireAttempts += 1;
    this.reacquireTimer = setTimeout(() => {
      this.reacquireTimer = -1;
      this.reacquireSafe();
    }, REACQUIRE_DEBOUNCE_MS);
  }

  private adoptExistingTask(existing: backgroundTaskManager.ContinuousTaskInfo): void {
    const sameTask = this.continuousTaskId >= 0 && existing.continuousTaskId === this.continuousTaskId;
    this.continuousRunning = true;
    this.continuousTaskId = existing.continuousTaskId;
    if (existing.notificationId >= 0) {
      this.continuousNotifId = existing.notificationId;
    }
    if (!sameTask || this.continuousSlotType === null) {
      this.continuousSlotType = null;
      this.continuousSlotUnknown = true;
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
    this.continuousSlotUnknown = false;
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
    const name = snapshot.tunnelName || 'WireNext';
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
    this.userCancelled = false;
    this.autoReacquireAttempts = 0;
    this.clearReacquireTimer();
    this.lastSnapshot = snapshot;
    this.ensureDisconnectSubscriber();
    this.registerCancelListener();

    if (this.startInFlight) {
      await this.startInFlight;
      if (this.active && this.lastSnapshot) {
        await this.publishIfStateChanged(this.lastSnapshot);
      }
      return;
    }

    const run = (async (): Promise<void> => {
      try {
        const openAgent = await this.getOpenAppAgent();
        if (!this.continuousRunning) {
          const existing = await this.queryOsContinuousTask();
          if (existing) {
            this.adoptExistingTask(existing);
            this.emitStatus(true, '');
          } else {
            const res = await backgroundTaskManager.startBackgroundRunning(
              this.context,
              ['dataTransfer'],
              openAgent
            );
            if (!this.active) {
              try {
                await backgroundTaskManager.stopBackgroundRunning(this.context);
              } catch (_) {}
              return;
            }
            this.continuousRunning = true;
            this.captureContinuousNotif(res);
            this.emitStatus(true, '');
            await this.cancelFallbackIfReplaced();
          }
        }
      } catch (err) {
        hilog.warn(DOMAIN, TAG, 'startBackgroundRunning fallback: %{public}s', JSON.stringify(err));
        this.emitStatus(this.continuousRunning, '');
      }

      if (this.active && this.lastSnapshot) {
        await this.publishIfStateChanged(this.lastSnapshot);
      }
    })();

    this.startInFlight = run;
    try {
      await run;
    } finally {
      if (this.startInFlight === run) {
        this.startInFlight = null;
      }
    }
  }

  /**
   * Reconciles local flag with real OS continuous tasks and silently restores
   * the task/notification once if it was cleared while the VPN tunnel is still live.
   */
  async syncAndHeal(snapshot?: NotificationStatusSnapshot): Promise<boolean> {
    if (snapshot) {
      this.active = true;
      this.lastSnapshot = snapshot;
      this.ensureDisconnectSubscriber();
      this.registerCancelListener();
    }
    if (!this.active) {
      return false;
    }
    if (this.startInFlight) {
      await this.startInFlight;
      if (!this.active) {
        return false;
      }
    }
    if (this.healInFlight) {
      return await this.healInFlight;
    }

    const run = (async (): Promise<boolean> => {
      const existing = await this.queryOsContinuousTask();
      if (existing) {
        this.adoptExistingTask(existing);
        this.emitStatus(true, '');
        // Never republish based on getActiveNotifications() — HarmonyOS LIVE_VIEW notifications
        // may be omitted or remapped there, and republishing LIVE_VIEW triggers vibration.
        return true;
      }

      // No active continuous task reported by OS
      this.continuousRunning = false;
      this.emitStatus(false, '');
      if (!this.userCancelled) {
        await this.reacquireSafe();
      }
      return this.continuousRunning;
    })();

    this.healInFlight = run;
    try {
      return await run;
    } finally {
      if (this.healInFlight === run) {
        this.healInFlight = null;
      }
    }
  }

  private async reacquireSafe(): Promise<void> {
    if (!this.active || this.continuousRunning || this.userCancelled) {
      return;
    }
    try {
      const openAgent = await this.getOpenAppAgent();
      const res = await backgroundTaskManager.startBackgroundRunning(
        this.context,
        ['dataTransfer'],
        openAgent
      );
      if (!this.active) {
        try {
          await backgroundTaskManager.stopBackgroundRunning(this.context);
        } catch (_) {}
        return;
      }
      this.continuousRunning = true;
      this.captureContinuousNotif(res);
      this.emitStatus(true, '长时任务已恢复');
      await this.cancelFallbackIfReplaced();
      // Do NOT force-clear lastPublishedStateKey here; avoid immediate double alert after startBackgroundRunning
      if (this.lastSnapshot) {
        const targetId = this.continuousNotifId >= 0 ? this.continuousNotifId : FALLBACK_NOTIFICATION_ID;
        this.lastPublishedStateKey = `${targetId}|${this.lastSnapshot.tunnelName || 'WireNext'}|${this.stateBucket(this.lastSnapshot.state)}`;
      }
    } catch (err) {
      this.emitStatus(false, '');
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
    const useSeparateFallbackId = this.continuousSlotUnknown && this.continuousNotifId >= 0;
    const targetId = useSeparateFallbackId
      ? FALLBACK_NOTIFICATION_ID
      : (this.continuousNotifId >= 0 ? this.continuousNotifId : FALLBACK_NOTIFICATION_ID);
    const bucket = this.stateBucket(snapshot.state);
    const stateKey = `${targetId}|${snapshot.tunnelName || 'WireNext'}|${bucket}`;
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
        // Strictly updateOnly=true to update in-place without popping a new vibrating alert
        let published = false;
        try {
          await notificationManager.publish(buildLiveViewReq(true, true));
          published = true;
          hilog.info(DOMAIN, TAG, 'Updated silent LIVE_VIEW state=%{public}s id=%{public}d',
            bucket, this.continuousNotifId);
        } catch (firstErr) {
          const fe = firstErr as BusinessError;
          hilog.debug(DOMAIN, TAG, 'LIVE_VIEW updateOnly+btn skipped (code=%{public}d)', fe.code ?? -1);
        }
        if (!published) {
          try {
            await notificationManager.publish(buildLiveViewReq(false, true));
            hilog.info(DOMAIN, TAG, 'Updated silent LIVE_VIEW state=%{public}s id=%{public}d (no btn, updateOnly)',
              bucket, this.continuousNotifId);
          } catch (secondErr) {
            const se = secondErr as BusinessError;
            hilog.debug(DOMAIN, TAG, 'LIVE_VIEW updateOnly no-btn skipped (code=%{public}d)', se.code ?? -1);
          }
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
          // Force LEVEL_MIN silent slot — never forward a non-silent slot like SERVICE_INFORMATION
          notificationSlotType: notificationManager.SlotType.CONTENT_INFORMATION,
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

  private clearCancelListener(): void {
    if (this.cancelRegistered) {
      try {
        if (this.cancelHandler) {
          backgroundTaskManager.off('continuousTaskCancel', this.cancelHandler);
        } else {
          backgroundTaskManager.off('continuousTaskCancel');
        }
      } catch (_) {}
      this.cancelHandler = null;
      this.cancelRegistered = false;
    }
  }

  /**
   * Detaches event listeners owned by this UIAbility instance without stopping
   * an active continuous task that should survive UIAbility recreation.
   */
  detachListeners(): void {
    this.clearReacquireTimer();
    this.clearCancelListener();
    this.teardownDisconnectSubscriber();
    this.onDisconnectAction = null;
    this.onStatusChange = null;
  }

  async stop(): Promise<void> {
    this.active = false;
    this.userCancelled = false;
    this.autoReacquireAttempts = 0;
    this.clearReacquireTimer();
    this.lastSnapshot = null;
    this.lastPublishedStateKey = '';

    this.clearCancelListener();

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
    this.continuousSlotUnknown = false;
    this.emitStatus(false, '');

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
