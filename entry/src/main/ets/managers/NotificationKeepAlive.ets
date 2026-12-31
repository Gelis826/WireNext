import { common, wantAgent, WantAgent } from '@kit.AbilityKit';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { notificationManager } from '@kit.NotificationKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { formatBytes } from '../models/TunnelModels';

const DOMAIN: number = 0x2026;
const TAG: string = 'KeepAlive';
const NOTIFICATION_ID: number = 9001;

/**
 * Background retention coordinator absorbed from tljk/FlClash-ohos
 * (managers/NotificationManager.ets), strictly adapted to HarmonyOS API 26
 * zero-ACL compliance:
 * - Uses normal `ohos.permission.KEEP_BACKGROUND_RUNNING` + `DATA_TRANSFER`
 *   continuous task (deliberately omits `TASK_KEEPING` / `KEEP_BACKGROUND_RUNNING_SYSTEM`,
 *   which require system_basic ACL on non-PC devices).
 * - Pairs with an ongoing status notification carrying a WantAgent back to EntryAbility.
 * - Listens to `continuousTaskCancel` and cleanly re-acquires only while VPN stays active.
 * - Periodically refreshes notification status when tunnel stays up so DATA_TRANSFER
 *   keeps active progress and avoids idle cancellation.
 */
export class NotificationKeepAlive {
  private context: common.UIAbilityContext;
  private active: boolean = false;
  private continuousRunning: boolean = false;
  private cancelRegistered: boolean = false;
  private lastTunnelName: string = '';

  constructor(context: common.UIAbilityContext) {
    this.context = context;
  }

  isRunning(): boolean {
    return this.continuousRunning;
  }

  private async buildWantAgent(): Promise<WantAgent> {
    const info: wantAgent.WantAgentInfo = {
      wants: [{
        bundleName: this.context.applicationInfo.name,
        abilityName: 'EntryAbility',
      }],
      actionType: wantAgent.OperationType.START_ABILITY,
      requestCode: 1001,
      actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG],
    };
    return await wantAgent.getWantAgent(info);
  }

  async start(tunnelName: string): Promise<void> {
    this.active = true;
    this.lastTunnelName = tunnelName;
    try {
      const agent = await this.buildWantAgent();
      if (!this.cancelRegistered) {
        backgroundTaskManager.on('continuousTaskCancel', (info: backgroundTaskManager.ContinuousTaskCancelInfo) => {
          hilog.warn(DOMAIN, TAG, 'continuousTaskCancel reason=%{public}d', info.reason);
          this.continuousRunning = false;
          if (this.active) {
            this.reacquireSafe();
          }
        });
        this.cancelRegistered = true;
      }
      if (!this.continuousRunning) {
        await backgroundTaskManager.startBackgroundRunning(
          this.context,
          backgroundTaskManager.BackgroundMode.DATA_TRANSFER,
          agent
        );
        this.continuousRunning = true;
        hilog.info(DOMAIN, TAG, 'Started DATA_TRANSFER continuous task');
      }
      await this.publishStatusNotification(tunnelName, '隧道已连接', 0, 0);
    } catch (err) {
      // On emulator or if notification permission is disabled, do not block VPN tunnel
      hilog.warn(DOMAIN, TAG, 'startBackgroundRunning fallback: %{public}s', JSON.stringify(err));
      await this.publishStatusNotification(tunnelName, '隧道已连接', 0, 0);
    }
  }

  private async reacquireSafe(): Promise<void> {
    if (!this.active) {
      return;
    }
    try {
      const agent = await this.buildWantAgent();
      await backgroundTaskManager.startBackgroundRunning(
        this.context,
        backgroundTaskManager.BackgroundMode.DATA_TRANSFER,
        agent
      );
      this.continuousRunning = true;
      hilog.info(DOMAIN, TAG, 'Re-acquired continuous task');
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 're-acquire declined: %{public}s', JSON.stringify(err));
    }
  }

  async updateTraffic(tunnelName: string, rxBytes: number, txBytes: number): Promise<void> {
    if (!this.active) {
      return;
    }
    this.lastTunnelName = tunnelName;
    await this.publishStatusNotification(tunnelName, '已连接', rxBytes, txBytes);
  }

  private async publishStatusNotification(
    tunnelName: string,
    statusText: string,
    rxBytes: number,
    txBytes: number
  ): Promise<void> {
    try {
      const agent = await this.buildWantAgent();
      const traffic = rxBytes > 0 || txBytes > 0
        ? `↓ ${formatBytes(rxBytes)}  ↑ ${formatBytes(txBytes)}`
        : '加密通道运行中';
      const req: notificationManager.NotificationRequest = {
        id: NOTIFICATION_ID,
        wantAgent: agent,
        isOngoing: true,
        isUnremovable: true,
        notificationSlotType: notificationManager.SlotType.SERVICE_INFORMATION,
        content: {
          notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_BASIC_TEXT,
          normal: {
            title: `WireNext · ${tunnelName || 'WireGuard'}`,
            text: `${statusText} · ${traffic}`,
          },
        },
      };
      await notificationManager.publish(req);
    } catch (err) {
      hilog.debug(DOMAIN, TAG, 'publish notification skipped: %{public}s', JSON.stringify(err));
    }
  }

  async stop(): Promise<void> {
    this.active = false;
    if (this.cancelRegistered) {
      try {
        backgroundTaskManager.off('continuousTaskCancel');
      } catch (_) {}
      this.cancelRegistered = false;
    }
    if (this.continuousRunning) {
      try {
        await backgroundTaskManager.stopBackgroundRunning(this.context);
        hilog.info(DOMAIN, TAG, 'Stopped continuous task');
      } catch (err) {
        hilog.warn(DOMAIN, TAG, 'stopBackgroundRunning err: %{public}s', JSON.stringify(err));
      }
      this.continuousRunning = false;
    }
    try {
      await notificationManager.cancel(NOTIFICATION_ID);
    } catch (_) {}
  }
}
