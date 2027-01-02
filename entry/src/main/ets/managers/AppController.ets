import { common } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { deviceInfo } from '@kit.BasicServicesKit';
import { notificationManager } from '@kit.NotificationKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import wg from 'libwg.so';
import {
  LiveTelemetryVM,
  ManualTunnelDraft,
  OcCredentialsPayload,
  OvpnCredentialsPayload,
  OvpnSummaryMeta,
  ParseProfileResponse,
  PendingInteractionPayload,
  StoredProfileMeta,
  TunnelProfileVM,
  TunnelProtocol,
  TunnelState,
} from '../models/TunnelModels';
import { buildConfFromDraft, extractDraftFromConf, ProfileRepository } from '../storage/ProfileRepository';
import { VpnClient } from './VpnClient';
import { NotificationKeepAlive, NotificationStatusSnapshot } from './NotificationKeepAlive';
import { StatusBarTrayManager, TrayProfileBrief, TraySnapshot } from './StatusBarTrayManager';
import { FormSyncHelper } from '../formability/FormSyncHelper';
import { consentStore } from '../storage/ConsentStore';
import { cleanupCachedConfFiles } from '../utils/ShareAndSaveHelper';
import { diagLogs } from '../utils/LogBuffer';

const DOMAIN: number = 0x2026;
const TAG: string = 'AppCtrl';

export interface ExternalAction {
  action: string;
  payload: string;
  seq: number;
}

@ObservedV2
export class AppStore {
  @Trace profiles: TunnelProfileVM[] = [];
  @Trace selectedId: string = '';
  @Trace loading: boolean = true;
  @Trace actionBusy: boolean = false;
  @Trace isDarkMode: boolean = false;
  @Trace breakPoint: string = 'sm';
  @Trace isWideSplit: boolean = false;
  @Trace is2in1: boolean = false;
  @Trace windowWidthVp: number = 390;
  @Trace windowHeightVp: number = 844;
  @Trace topInsetVp: number = 0;
  @Trace bottomInsetVp: number = 0;
  @Trace leftInsetVp: number = 0;
  @Trace rightInsetVp: number = 0;
  @Trace decorHeightVp: number = 0;
  @Trace titleBtnRightVp: number = 0;
  @Trace titleBtnMarginRightVp: number = 20;
  @Trace isFreeWindowDecorHidden: boolean = false;
  @Trace windowStatus: number = 0;
  @Trace lastCrashed: boolean = false;
  @Trace keepAliveRunning: boolean = false;
  @Trace notificationEnabled: boolean = false;
  @Trace foregroundEpoch: number = 0;
  @Trace externalActionSeq: number = 0;
  @Trace privacyAccepted: boolean = false;
  readonly telemetry: LiveTelemetryVM = new LiveTelemetryVM();
}

export class AppController {
  readonly store: AppStore = new AppStore();
  private context: common.UIAbilityContext | null = null;
  private mainWindow: window.Window | null = null;
  private repo: ProfileRepository | null = null;
  private vpnClient: VpnClient | null = null;
  private keepAlive: NotificationKeepAlive | null = null;
  private tray: StatusBarTrayManager | null = null;
  private allowWindowClose: boolean = false;
  private pollTimer: number = -1;
  private foreground: boolean = false;
  private lastFormUpdateMs: number = 0;
  private pendingExternalAction: ExternalAction | null = null;
  private externalSeqCounter: number = 0;
  private externalActionListener: (() => void) | null = null;
  private privacyAcceptedListener: (() => void) | null = null;
  private interactionListener: ((item: PendingInteractionPayload) => void) | null = null;
  private lastInteractionKey: string = '';
  private lastLoggedErrorKey: string = '';
  private lastLoggedDiagKey: string = '';
  private emptyStatsCount: number = 0;

  setExternalActionListener(cb: (() => void) | null): void {
    this.externalActionListener = cb;
  }

  setPrivacyAcceptedListener(cb: (() => void) | null): void {
    this.privacyAcceptedListener = cb;
  }

  setInteractionListener(cb: ((item: PendingInteractionPayload) => void) | null): void {
    this.interactionListener = cb;
  }

  setMainWindow(win: window.Window | null): void {
    this.mainWindow = win;
  }

  startWindowMoving(): void {
    const win = this.mainWindow;
    if (!win) {
      return;
    }
    try {
      win.startMoving().catch(() => {});
    } catch (_) {}
  }

  toggleWindowMaximize(): void {
    const win = this.mainWindow;
    if (!win) {
      return;
    }
    try {
      let status = this.store.windowStatus;
      try {
        status = win.getWindowStatus();
        this.store.windowStatus = status;
      } catch (_) {}
      if (status === window.WindowStatusType.MAXIMIZE || status === window.WindowStatusType.FULL_SCREEN) {
        win.recover().catch(() => {});
      } else {
        win.maximize(window.MaximizePresentation.FOLLOW_APP_IMMERSIVE_SETTING).catch(() => {});
      }
    } catch (_) {}
  }

  init(context: common.UIAbilityContext): void {
    this.context = context;
    try {
      this.store.is2in1 = deviceInfo.deviceType === '2in1';
    } catch (_) {
      this.store.is2in1 = false;
    }
    this.store.privacyAccepted = consentStore.hydrate(context);
    const filesDir = context.getApplicationContext().filesDir;
    this.repo = new ProfileRepository(filesDir);
    this.repo.getRunningHint()
      .then((hasRunning: boolean) => cleanupCachedConfFiles(context, !hasRunning))
      .catch(() => cleanupCachedConfFiles(context, false))
      .catch(() => {});
    this.vpnClient = new VpnClient(context);
    this.keepAlive?.detachListeners();
    this.tray?.stop();
    this.keepAlive = new NotificationKeepAlive(context);
    this.keepAlive.setDisconnectHandler(() => {
      this.disconnectActiveFromNotification();
    });
    this.keepAlive.setStatusChangeHandler((running: boolean, reason: string) => {
      this.store.keepAliveRunning = running;
      if (reason) {
        diagLogs.add('W', TAG, reason);
      }
    });

    this.vpnClient.setOnDisconnect(() => {
      hilog.warn(DOMAIN, TAG, 'VPN RPC disconnected; will auto-reconnect on foreground');
      diagLogs.add('W', TAG, 'VPN RPC disconnected');
    });

    this.tray = new StatusBarTrayManager(context, {
      getSnapshot: (): TraySnapshot => this.buildTraySnapshot(),
      onRaiseWindow: () => {
        this.raiseMainWindow();
      },
      onToggleActive: (targetId: string) => {
        this.toggleTunnel(targetId).catch(() => {});
      },
      onReconnect: () => {
        this.reconnectActive().catch(() => {});
      },
      onSwitchTunnel: (targetId: string) => {
        if (this.getActiveLiveTunnel() && this.store.telemetry.activeTunnelId !== targetId) {
          this.switchAndConnectTunnel(targetId).catch(() => {});
        } else {
          this.selectProfile(targetId).catch(() => {});
        }
      },
      onQuitApp: () => {
        this.quitFromTray().catch(() => {});
      },
    });
  }

  private buildTraySnapshot(): TraySnapshot {
    const briefs: TrayProfileBrief[] = this.store.profiles.map((p: TunnelProfileVM): TrayProfileBrief => {
      return {
        id: p.id,
        name: p.name,
        address: p.addresses.length > 0 ? p.addresses[0] : '',
      };
    });
    return {
      state: this.store.telemetry.state,
      activeTunnelId: this.store.telemetry.activeTunnelId,
      selectedId: this.store.selectedId,
      profiles: briefs,
      rxRateBps: this.store.telemetry.rxRateBps,
      txRateBps: this.store.telemetry.txRateBps,
      uptimeSec: this.store.telemetry.uptimeSec,
    };
  }

  private syncTray(forceHover: boolean = false): void {
    this.tray?.sync(this.buildTraySnapshot(), forceHover);
  }

  shouldInterceptWindowClose(): boolean {
    if (this.allowWindowClose) {
      return false;
    }
    return this.isLiveState(this.store.telemetry.state) || this.tray?.isActive() === true;
  }

  ensureTrayStarted(forceRetry: boolean = false): void {
    if (!this.tray || this.tray.isActive() || StatusBarTrayManager.isPhoneDevice()) {
      return;
    }
    this.tray.start(forceRetry).catch(() => {});
  }

  private raiseMainWindow(): void {
    const win = this.mainWindow;
    if (win) {
      try {
        win.recover().catch(() => {});
      } catch (_) {}
      try {
        win.showWindow().catch(() => {});
      } catch (_) {}
    }
    const ctx = this.context;
    if (ctx) {
      ctx.startAbility({
        bundleName: ctx.abilityInfo.bundleName,
        abilityName: 'EntryAbility',
        moduleName: 'entry',
      }).catch(() => {});
    }
  }

  private async quitFromTray(): Promise<void> {
    this.allowWindowClose = true;
    // Remove tray icon while window is still alive to avoid error 1010710004
    this.tray?.stop();
    if (this.isLiveState(this.store.telemetry.state)) {
      try {
        await this.vpnClient?.stopTunnel();
      } catch (_) {}
      try {
        await this.repo?.setRunningHint(false);
      } catch (_) {}
      try {
        await this.keepAlive?.stop();
      } catch (_) {}
      this.store.keepAliveRunning = false;
      this.store.telemetry.resetToIdle();
    }
    // Brief settle window before terminating so StatusBarManager IPC completes cleanly
    await new Promise<void>((resolve) => {
      setTimeout(() => { resolve(); }, 120);
    });
    this.context?.terminateSelf().catch(() => {});
  }

  async acceptPrivacy(): Promise<void> {
    if (!this.context) {
      return;
    }
    await consentStore.markAccepted(this.context);
    this.store.privacyAccepted = true;
    if (this.privacyAcceptedListener) {
      this.privacyAcceptedListener();
    }
    await this.bootstrap();
    if (this.foreground) {
      this.onForeground();
    }
  }

  queueExternalAction(action: string, payload: string = ''): void {
    this.externalSeqCounter += 1;
    this.pendingExternalAction = {
      action: action,
      payload: payload,
      seq: this.externalSeqCounter,
    };
    this.store.externalActionSeq = this.externalSeqCounter;
    if (this.externalActionListener) {
      this.externalActionListener();
    }
  }

  consumeExternalAction(): ExternalAction | null {
    const item = this.pendingExternalAction;
    this.pendingExternalAction = null;
    return item;
  }

  async bootstrap(): Promise<void> {
    if (!this.repo || !this.store.privacyAccepted) {
      return;
    }
    this.store.loading = true;
    try {
      // Phase 0 smoke check: verify BoringTun Tunn create/destroy x10 on device
      wg.selftestTunn(10).then((rc: number) => {
        const ver = wg.getVersion();
        hilog.info(DOMAIN, TAG, 'wg.selftestTunn(10) rc=%{public}d ver=%{public}s', rc, ver);
        diagLogs.add('I', TAG, `Core ready (${ver}), selftest rc=${rc}`);
      }).catch((e: Error) => {
        hilog.error(DOMAIN, TAG, 'wg.selftestTunn failed: %{public}s', e.message);
        diagLogs.add('E', TAG, `Core selftest failed: ${e.message}`);
      });
      const list = await this.repo.list();
      this.store.profiles = list.map((m: StoredProfileMeta) => TunnelProfileVM.fromMeta(m));
      const savedActive = await this.repo.getActiveTunnelId();
      if (savedActive && this.store.profiles.some((p) => p.id === savedActive)) {
        this.store.selectedId = savedActive;
      } else if (this.store.profiles.length > 0) {
        this.store.selectedId = this.store.profiles[0].id;
      }
      // Only auto-bind VpnExtAbility if a tunnel was previously active (avoids premature VPN dialog on cold launch)
      const shouldReconnect = await this.repo.getRunningHint();
      if (shouldReconnect) {
        await this.syncFromExtension(true);
      }
      this.refreshNotificationPermission();
      this.pushFormSnapshot(true);
      await this.tray?.start();
    } finally {
      this.store.loading = false;
      if (this.pendingExternalAction && this.externalActionListener) {
        this.externalActionListener();
      }
    }
  }

  async refreshNotificationPermission(): Promise<boolean> {
    const prev = this.store.notificationEnabled;
    let enabled = false;
    try {
      enabled = await Promise.race<boolean>([
        notificationManager.isNotificationEnabled(),
        new Promise<boolean>((_resolve, reject) => {
          setTimeout(() => reject(new Error('timeout')), 1500);
        }),
      ]);
    } catch (_) {
      enabled = false;
    }
    this.store.notificationEnabled = enabled;
    // If permission was just granted while a tunnel is already active, force-republish keep-alive notification once
    if (!prev && enabled && this.isLiveState(this.store.telemetry.state) && this.keepAlive) {
      const prof = this.getProfileById(this.store.telemetry.activeTunnelId);
      await this.keepAlive.forceRepublish({
        tunnelName: prof?.name ?? 'WireNext',
        state: this.store.telemetry.state,
      });
      this.store.keepAliveRunning = this.keepAlive.isRunning();
      diagLogs.add('I', TAG, 'Notification permission enabled; republished keep-alive notification');
    }
    return enabled;
  }

  async refreshKeepAliveStatus(): Promise<boolean> {
    if (!this.keepAlive) {
      return false;
    }
    if (this.isLiveState(this.store.telemetry.state)) {
      const prof = this.getProfileById(this.store.telemetry.activeTunnelId);
      const running = await this.keepAlive.syncAndHeal({
        tunnelName: prof?.name ?? 'WireNext',
        state: this.store.telemetry.state,
      });
      this.store.keepAliveRunning = running;
      return running;
    }
    this.store.keepAliveRunning = this.keepAlive.isRunning();
    return this.store.keepAliveRunning;
  }

  async onForeground(): Promise<void> {
    this.foreground = true;
    this.keepAlive?.setForeground(true);
    if (!this.store.privacyAccepted) {
      return;
    }
    this.store.foregroundEpoch += 1;
    this.refreshNotificationPermission();
    const shouldReconnect = this.vpnClient?.isBound() === true || (await this.repo?.getRunningHint()) === true;
    if (shouldReconnect) {
      await this.syncFromExtension(true);
    }
    if (this.isLiveState(this.store.telemetry.state)) {
      this.refreshKeepAliveStatus().catch(() => {});
    }
    this.ensureTrayStarted(false);
    this.startForegroundPolling();
  }

  onBackground(): void {
    this.foreground = false;
    this.keepAlive?.setForeground(false);
    // Save battery & follow arkts-performance redlines: stop UI polling in background
    this.stopForegroundPolling();
  }

  onDestroy(): void {
    this.foreground = false;
    this.stopForegroundPolling();
    this.tray?.stop();
    this.keepAlive?.detachListeners();
    if (this.context) {
      cleanupCachedConfFiles(this.context).catch(() => {});
    }
    this.vpnClient?.unbindOnly();
  }

  private startForegroundPolling(): void {
    if (this.pollTimer >= 0) {
      return;
    }
    this.pollTimer = setInterval(() => {
      if (this.foreground) {
        this.syncFromExtension(false);
      }
    }, 1000);
  }

  private stopForegroundPolling(): void {
    if (this.pollTimer >= 0) {
      clearInterval(this.pollTimer);
      this.pollTimer = -1;
    }
  }

  private pushFormSnapshot(force: boolean = false): void {
    if (!this.context) {
      return;
    }
    const now = Date.now();
    if (!force && now - this.lastFormUpdateMs < 5000) {
      return;
    }
    this.lastFormUpdateMs = now;
    const targetId =
      this.store.telemetry.activeTunnelId && this.store.telemetry.state !== TunnelState.DISCONNECTED
        ? this.store.telemetry.activeTunnelId
        : this.store.selectedId;
    const prof = this.getProfileById(targetId) ?? this.store.profiles[0];
    const effectiveState =
      prof && this.store.telemetry.activeTunnelId === prof.id
        ? this.store.telemetry.state
        : TunnelState.DISCONNECTED;
    FormSyncHelper.publishState(
      this.context,
      prof?.id ?? '',
      prof?.name ?? '未选择隧道',
      effectiveState,
      prof?.endpoint ?? '',
      prof?.addresses.join(', ') ?? '',
      effectiveState === TunnelState.CONNECTED ? this.store.telemetry.rxRateBps : 0,
      effectiveState === TunnelState.CONNECTED ? this.store.telemetry.txRateBps : 0
    ).catch(() => {});
    if (force) {
      this.syncTray(false);
    }
  }

  async syncFromExtension(tryReconnect: boolean): Promise<void> {
    if (!this.vpnClient) {
      return;
    }
    if (!tryReconnect && this.store.actionBusy) {
      return;
    }
    const snap = await this.vpnClient.getStats(tryReconnect);
    if (!snap) {
      this.emptyStatsCount += 1;
      const hintActive = (await this.repo?.getRunningHint()) === true;
      const wasLive = this.isLiveState(this.store.telemetry.state);
      if (this.emptyStatsCount >= 3 && (hintActive || wasLive) && !this.vpnClient.isBound()) {
        this.emptyStatsCount = 0;
        await this.repo?.setRunningHint(false);
        this.store.telemetry.resetToIdle();
        this.keepAlive?.stop().catch(() => {});
        this.store.keepAliveRunning = false;
        this.pushFormSnapshot(true);
        this.syncTray(true);
        diagLogs.add('W', TAG, '后台隧道已由系统回收');
      }
      return;
    }
    this.emptyStatsCount = 0;
    const prevState = this.store.telemetry.state;
    this.store.telemetry.applySnapshot(snap);
    const snapLive =
      snap.state === TunnelState.PREPARING ||
      snap.state === TunnelState.CONNECTING ||
      snap.state === TunnelState.CONNECTED ||
      snap.state === TunnelState.RECONNECTING;
    if (snap.activeTunnelId && (!this.store.selectedId || (tryReconnect && snapLive))) {
      if (this.store.profiles.some((p) => p.id === snap.activeTunnelId)) {
        this.store.selectedId = snap.activeTunnelId;
      }
    }
    if (prevState !== snap.state) {
      if (snap.state === TunnelState.FAILED) {
        const errText = snap.errorMessage || snap.diagNote || '未知错误';
        diagLogs.add('E', TAG, `Tunnel failed (state ${prevState} -> 6): ${errText}`);
        this.lastLoggedErrorKey = `${snap.activeTunnelId}:${snap.state}:${errText}`;
      } else if (snap.state === TunnelState.STOPPING) {
        const detail = snap.errorMessage || snap.diagNote;
        if (detail) {
          diagLogs.add('W', TAG, `Tunnel stopping (state ${prevState} -> 5): ${detail}`);
          this.lastLoggedErrorKey = `${snap.activeTunnelId}:${snap.state}:${detail}`;
        } else {
          diagLogs.add('I', TAG, `Tunnel state ${prevState} -> ${snap.state}`);
        }
      } else if (snap.state === TunnelState.DISCONNECTED && this.isLiveState(prevState) && snap.errorMessage) {
        diagLogs.add('E', TAG, `Tunnel dropped (state ${prevState} -> 0): ${snap.errorMessage}`);
        this.lastLoggedErrorKey = `${snap.activeTunnelId}:${snap.state}:${snap.errorMessage}`;
      } else {
        diagLogs.add('I', TAG, `Tunnel state ${prevState} -> ${snap.state}`);
        if (this.isLiveState(snap.state)) {
          this.lastLoggedErrorKey = '';
        }
      }
      this.pushFormSnapshot(true);
    } else if (snap.state !== TunnelState.CONNECTED && snap.errorMessage) {
      const errKey = `${snap.activeTunnelId}:${snap.state}:${snap.errorMessage}`;
      if (errKey !== this.lastLoggedErrorKey) {
        this.lastLoggedErrorKey = errKey;
        diagLogs.add('E', TAG, `Tunnel error detail: ${snap.errorMessage}`);
      }
    } else if (snap.state === TunnelState.CONNECTED) {
      this.pushFormSnapshot(false);
    }
    if (snap.diagNote) {
      const diagKey = `${snap.activeTunnelId}:${snap.diagNote}`;
      if (diagKey !== this.lastLoggedDiagKey) {
        this.lastLoggedDiagKey = diagKey;
        const isWarn = snap.diagNote.includes('warn=') ||
          snap.diagNote.includes('tunErr=') ||
          snap.diagNote.includes('fallback') ||
          snap.diagNote.includes('rejected');
        diagLogs.add(isWarn ? 'W' : 'I', TAG, snap.diagNote);
      }
    } else if (snap.state === TunnelState.PREPARING || snap.state === TunnelState.DISCONNECTED) {
      this.lastLoggedDiagKey = '';
    }

    // Update single silent notification strictly on semantic state change (zero periodic vibration!)
    if (snapLive && this.keepAlive) {
      const running = this.keepAlive.isRunning();
      this.store.keepAliveRunning = running;
      const prof = this.getProfileById(snap.activeTunnelId);
      if (prevState !== snap.state) {
        const notifSnap: NotificationStatusSnapshot = {
          tunnelName: prof?.name ?? 'WireNext',
          state: snap.state,
        };
        this.keepAlive.updateState(notifSnap);
      }
      // Poll pending interactive auth/cert/OAuth events while session is live
      if (this.interactionListener) {
        const pending = await this.vpnClient.getPendingInteraction();
        if (pending && pending.kind !== 'none') {
          const key = `${pending.kind}:${pending.tunnelId}:${pending.sessionGen ?? 0}:${pending.challengeId ?? 0}:${pending.certConfirm?.sha256 ?? ''}`;
          if (key !== this.lastInteractionKey) {
            this.lastInteractionKey = key;
            this.interactionListener(pending);
          }
        } else if (this.lastInteractionKey !== '') {
          this.lastInteractionKey = '';
          this.interactionListener({ kind: 'none', tunnelId: '', sessionGen: 0, challengeId: 0 });
        }
      }
    } else if (
      (snap.state === TunnelState.DISCONNECTED || snap.state === TunnelState.FAILED) &&
      this.keepAlive
    ) {
      if (this.lastInteractionKey !== '' && this.interactionListener) {
        this.interactionListener({ kind: 'none', tunnelId: '', sessionGen: 0, challengeId: 0 });
      }
      this.lastInteractionKey = '';
      const transitionedFromLive = this.isLiveState(prevState);
      this.repo?.setRunningHint(false);
      this.keepAlive.stop();
      this.store.keepAliveRunning = false;
      // Cleanly release terminal/failed native handle so same-ID retry starts fresh (P1 #2).
      if (transitionedFromLive && !this.store.actionBusy && snap.activeTunnelId.length > 0) {
        this.vpnClient?.stopTunnel().catch(() => {});
      }
    }
  }

  async disconnectActiveFromNotification(): Promise<void> {
    if (this.store.actionBusy) {
      return;
    }
    const activeId = this.store.telemetry.activeTunnelId;
    if (!activeId && this.store.telemetry.state === TunnelState.DISCONNECTED) {
      await this.keepAlive?.stop();
      this.store.keepAliveRunning = false;
      return;
    }
    this.store.actionBusy = true;
    try {
      const prof = this.getProfileById(activeId);
      diagLogs.add('I', TAG, `Disconnecting tunnel "${prof?.name ?? activeId}" from notification`);
      const res = await this.vpnClient?.stopTunnel();
      if (res && !res.ok) {
        this.store.telemetry.errorMessage = res.error;
        diagLogs.add('E', TAG, `Disconnect from notification failed: ${res.error}`);
        this.pushFormSnapshot(true);
        return;
      }
      await this.repo?.setRunningHint(false);
      await this.keepAlive?.stop();
      this.store.keepAliveRunning = false;
      this.store.telemetry.resetToIdle();
      this.pushFormSnapshot(true);
    } catch (err) {
      const msg = err instanceof Error ? err.message : JSON.stringify(err);
      hilog.warn(DOMAIN, TAG, 'disconnectActiveFromNotification err: %{public}s', msg);
    } finally {
      this.store.actionBusy = false;
    }
  }

  getProfileById(id: string): TunnelProfileVM | undefined {
    return this.store.profiles.find((p) => p.id === id);
  }

  private isLiveState(state: number): boolean {
    return (
      state === TunnelState.CONNECTED ||
      state === TunnelState.CONNECTING ||
      state === TunnelState.PREPARING ||
      state === TunnelState.RECONNECTING
    );
  }

  getActiveLiveTunnel(): TunnelProfileVM | undefined {
    const activeId = this.store.telemetry.activeTunnelId;
    if (!activeId || !this.isLiveState(this.store.telemetry.state)) {
      return undefined;
    }
    return this.getProfileById(activeId);
  }

  async selectProfile(id: string): Promise<void> {
    this.store.selectedId = id;
    const isTunnelLive =
      this.store.telemetry.activeTunnelId.length > 0 &&
      this.store.telemetry.state !== TunnelState.DISCONNECTED &&
      this.store.telemetry.state !== TunnelState.FAILED;
    if (!isTunnelLive) {
      await this.repo?.setActiveTunnelId(id);
    }
    this.pushFormSnapshot(true);
  }

  private async connectLocked(id: string, prof?: TunnelProfileVM): Promise<string> {
    if (!this.vpnClient || !this.repo) {
      return '服务尚未初始化';
    }
    this.store.selectedId = id;
    hilog.info(DOMAIN, TAG, 'connectLocked connecting id=%{public}s', id);
    diagLogs.add('I', TAG, `Connecting tunnel "${prof?.name ?? id}"`);
    await this.repo.setActiveTunnelId(id, false);
    this.store.telemetry.activeTunnelId = id;
    this.store.telemetry.state = TunnelState.PREPARING;
    this.store.telemetry.errorMessage = '';
    this.pushFormSnapshot(true);

    const res = await this.vpnClient.startTunnel(id);
    hilog.info(DOMAIN, TAG, 'vpnClient.startTunnel returned ok=%{public}s err=%{public}s', String(res.ok), res.error);
    if (!res.ok) {
      this.store.telemetry.state = TunnelState.FAILED;
      this.store.telemetry.errorMessage = res.error;
      diagLogs.add('E', TAG, `Connect failed: ${res.error}`);
      this.pushFormSnapshot(true);
      return res.error;
    }
    await this.repo.setRunningHint(true);
    // Sync first so we publish only ONE initial notification using the actual tunnel state
    await this.syncFromExtension(true);
    const curState = this.store.telemetry.state;
    if (curState === TunnelState.FAILED || curState === TunnelState.DISCONNECTED) {
      const errMsg = this.store.telemetry.errorMessage || '隧道启动失败';
      this.store.telemetry.state = TunnelState.FAILED;
      this.store.telemetry.errorMessage = errMsg;
      await this.vpnClient.stopTunnel().catch(() => {});
      await this.repo.setRunningHint(false);
      await this.keepAlive?.stop();
      this.store.keepAliveRunning = false;
      diagLogs.add('E', TAG, `Connect aborted after sync: ${errMsg}`);
      this.pushFormSnapshot(true);
      return errMsg;
    }
    await this.keepAlive?.start({
      tunnelName: prof?.name ?? 'WireNext',
      state: curState,
    });
    this.store.keepAliveRunning = this.keepAlive?.isRunning() === true;
    this.pushFormSnapshot(true);
    return '';
  }

  async switchAndConnectTunnel(targetId: string): Promise<string> {
    if (!this.vpnClient || !this.repo) {
      return '服务尚未初始化';
    }
    if (this.store.actionBusy) {
      return '';
    }
    const targetProf = this.getProfileById(targetId);
    const oldId = this.store.telemetry.activeTunnelId;
    const oldProf = oldId ? this.getProfileById(oldId) : undefined;
    const shouldDisconnectOld =
      oldId.length > 0 && oldId !== targetId && this.isLiveState(this.store.telemetry.state);

    this.store.actionBusy = true;
    try {
      if (shouldDisconnectOld) {
        diagLogs.add('I', TAG, `Switching tunnel "${oldProf?.name ?? oldId}" -> "${targetProf?.name ?? targetId}"`);
        const stopRes = await this.vpnClient.stopTunnel();
        if (!stopRes.ok) {
          this.store.telemetry.errorMessage = stopRes.error;
          diagLogs.add('E', TAG, `Switch stop failed: ${stopRes.error}`);
          this.pushFormSnapshot(true);
          return stopRes.error;
        }
        await this.repo.setRunningHint(false);
        await this.keepAlive?.stop();
        this.store.keepAliveRunning = false;
        this.store.telemetry.resetToIdle();
        this.pushFormSnapshot(true);
      }
      return await this.connectLocked(targetId, targetProf);
    } catch (err) {
      const msg = err instanceof Error ? err.message : JSON.stringify(err);
      this.store.telemetry.state = TunnelState.FAILED;
      this.store.telemetry.errorMessage = msg;
      diagLogs.add('E', TAG, `Switch connect exception: ${msg}`);
      this.pushFormSnapshot(true);
      return msg;
    } finally {
      this.store.actionBusy = false;
    }
  }

  async toggleTunnel(id: string): Promise<string> {
    if (!this.vpnClient || !this.repo) {
      return '服务尚未初始化';
    }
    if (this.store.actionBusy) {
      return '';
    }
    const prof = this.getProfileById(id);
    const isThisActive =
      this.store.telemetry.activeTunnelId === id &&
      this.isLiveState(this.store.telemetry.state);
    const hasOtherActive =
      this.store.telemetry.activeTunnelId.length > 0 &&
      this.store.telemetry.activeTunnelId !== id &&
      this.isLiveState(this.store.telemetry.state);

    this.store.actionBusy = true;
    try {
      if (isThisActive) {
        diagLogs.add('I', TAG, `Disconnecting tunnel "${prof?.name ?? id}"`);
        const res = await this.vpnClient.stopTunnel();
        if (!res.ok) {
          this.store.telemetry.errorMessage = res.error;
          diagLogs.add('E', TAG, `Disconnect failed: ${res.error}`);
          this.pushFormSnapshot(true);
          return res.error;
        }
        await this.repo.setRunningHint(false);
        await this.keepAlive?.stop();
        this.store.keepAliveRunning = false;
        this.store.telemetry.resetToIdle();
        this.pushFormSnapshot(true);
        return '';
      } else {
        if (hasOtherActive) {
          const oldProf = this.getProfileById(this.store.telemetry.activeTunnelId);
          diagLogs.add('I', TAG, `Stopping previous tunnel "${oldProf?.name ?? this.store.telemetry.activeTunnelId}" before connecting "${prof?.name ?? id}"`);
          const stopRes = await this.vpnClient.stopTunnel();
          if (!stopRes.ok) {
            this.store.telemetry.errorMessage = stopRes.error;
            diagLogs.add('E', TAG, `Stop previous tunnel failed: ${stopRes.error}`);
            this.pushFormSnapshot(true);
            return stopRes.error;
          }
          await this.repo.setRunningHint(false);
          await this.keepAlive?.stop();
          this.store.keepAliveRunning = false;
          this.store.telemetry.resetToIdle();
        }
        return await this.connectLocked(id, prof);
      }
    } catch (err) {
      const msg = err instanceof Error ? err.message : JSON.stringify(err);
      this.store.telemetry.state = TunnelState.FAILED;
      this.store.telemetry.errorMessage = msg;
      diagLogs.add('E', TAG, `Connect exception: ${msg}`);
      this.pushFormSnapshot(true);
      return msg;
    } finally {
      this.store.actionBusy = false;
    }
  }

  async reconnectActive(): Promise<string> {
    if (!this.vpnClient) {
      return '服务未就绪';
    }
    diagLogs.add('I', TAG, 'Manual reconnect requested');
    const res = await this.vpnClient.triggerReconnect();
    await this.syncFromExtension(true);
    return res.ok ? '' : res.error;
  }

  async importConfigText(name: string, confText: string): Promise<TunnelProfileVM> {
    if (!this.repo) {
      throw new Error('存储尚未就绪');
    }
    const meta = await this.repo.createProfile(name, confText);
    const vm = TunnelProfileVM.fromMeta(meta);
    this.store.profiles = [vm, ...this.store.profiles];
    if (!this.store.selectedId) {
      this.store.selectedId = vm.id;
      await this.repo.setActiveTunnelId(vm.id);
    }
    diagLogs.add('I', TAG, `Imported profile "${meta.name}" (peers=${meta.peerCount}, psk=${meta.hasPresharedKey})`);
    this.pushFormSnapshot(true);
    return vm;
  }

  async parseProtocolProfile(protocol: TunnelProtocol, rawText: string): Promise<ParseProfileResponse> {
    if (!this.repo) {
      throw new Error('存储尚未就绪');
    }
    return await this.repo.parseProtocolProfile(protocol, rawText);
  }

  async importOpenVpnProfile(
    name: string,
    ovpnText: string,
    creds?: OvpnCredentialsPayload
  ): Promise<TunnelProfileVM> {
    if (!this.repo) {
      throw new Error('存储尚未就绪');
    }
    const meta = await this.repo.createOpenVpnProfile(name, ovpnText, creds);
    const vm = TunnelProfileVM.fromMeta(meta);
    this.store.profiles = [vm, ...this.store.profiles];
    if (!this.store.selectedId) {
      this.store.selectedId = vm.id;
      await this.repo.setActiveTunnelId(vm.id);
    }
    const ov = meta.ovpnSummary as OvpnSummaryMeta | undefined;
    diagLogs.add('I', TAG, `Imported OpenVPN "${meta.name}" (${ov?.primaryProto ?? 'udp'}, auth=${ov?.requiresAuth ?? false})`);
    this.pushFormSnapshot(true);
    return vm;
  }

  async readOpenVpnCredentials(id: string): Promise<OvpnCredentialsPayload | null> {
    if (!this.repo) {
      return null;
    }
    return await this.repo.readOpenVpnCredentials(id);
  }

  async updateOpenVpnCredentials(id: string, creds: OvpnCredentialsPayload): Promise<void> {
    if (!this.repo) {
      throw new Error('存储尚未就绪');
    }
    await this.repo.updateOpenVpnCredentials(id, creds);
    diagLogs.add('I', TAG, `Updated OpenVPN credentials for id=${id}`);
  }

  async importEasyTierProfile(name: string, configJsonOrToml: string): Promise<TunnelProfileVM> {
    if (!this.repo) {
      throw new Error('存储尚未就绪');
    }
    const meta = await this.repo.createEasyTierProfile(name, configJsonOrToml);
    const vm = TunnelProfileVM.fromMeta(meta);
    this.store.profiles = [vm, ...this.store.profiles];
    if (!this.store.selectedId) {
      this.store.selectedId = vm.id;
      await this.repo.setActiveTunnelId(vm.id);
    }
    diagLogs.add('I', TAG, `Imported EasyTier "${meta.name}" (peers=${meta.peerCount})`);
    this.pushFormSnapshot(true);
    return vm;
  }

  async importTailscaleProfile(name: string, configJson: string): Promise<TunnelProfileVM> {
    if (!this.repo) {
      throw new Error('存储尚未就绪');
    }
    const meta = await this.repo.createTailscaleProfile(name, configJson);
    const vm = TunnelProfileVM.fromMeta(meta);
    this.store.profiles = [vm, ...this.store.profiles];
    if (!this.store.selectedId) {
      this.store.selectedId = vm.id;
      await this.repo.setActiveTunnelId(vm.id);
    }
    diagLogs.add('I', TAG, `Imported Tailscale "${meta.name}" (headscale=${meta.tailscaleSummary?.isHeadscale ?? false})`);
    this.pushFormSnapshot(true);
    return vm;
  }

  async importOpenConnectProfile(
    name: string,
    configJson: string,
    creds?: OcCredentialsPayload
  ): Promise<TunnelProfileVM> {
    if (!this.repo) {
      throw new Error('存储尚未就绪');
    }
    const meta = await this.repo.createOpenConnectProfile(name, configJson, creds);
    const vm = TunnelProfileVM.fromMeta(meta);
    this.store.profiles = [vm, ...this.store.profiles];
    if (!this.store.selectedId) {
      this.store.selectedId = vm.id;
      await this.repo.setActiveTunnelId(vm.id);
    }
    diagLogs.add('I', TAG, `Imported OpenConnect "${meta.name}" (dtls=${meta.openconnectSummary?.allowDtls ?? true})`);
    this.pushFormSnapshot(true);
    return vm;
  }

  async readOpenConnectCredentials(id: string): Promise<OcCredentialsPayload | null> {
    if (!this.repo) {
      return null;
    }
    return await this.repo.readOpenConnectCredentials(id);
  }

  async updateOpenConnectCredentials(id: string, creds: OcCredentialsPayload): Promise<void> {
    if (!this.repo) {
      throw new Error('存储尚未就绪');
    }
    await this.repo.updateOpenConnectCredentials(id, creds);
    const prof = this.getProfileById(id);
    if (prof) {
      prof.hasPresharedKey = Boolean(creds.clientCertPem) || prof.hasPresharedKey;
      if (prof.openconnectSummary) {
        prof.openconnectSummary = {
          serverUrl: prof.openconnectSummary.serverUrl,
          host: prof.openconnectSummary.host,
          port: prof.openconnectSummary.port,
          path: prof.openconnectSummary.path,
          authGroup: creds.authGroup ?? '',
          username: creds.username ?? '',
          trustedSha256: prof.openconnectSummary.trustedSha256,
          allowDtls: prof.openconnectSummary.allowDtls,
        };
      }
    }
    diagLogs.add('I', TAG, `Updated OpenConnect credentials for id=${id}`);
  }

  async updateOpenConnectTrustedCert(id: string, sha256: string): Promise<void> {
    if (!this.repo) {
      throw new Error('存储尚未就绪');
    }
    await this.repo.updateOpenConnectTrustedCert(id, sha256);
    const prof = this.getProfileById(id);
    if (prof?.openconnectSummary) {
      prof.openconnectSummary = {
        serverUrl: prof.openconnectSummary.serverUrl,
        host: prof.openconnectSummary.host,
        port: prof.openconnectSummary.port,
        path: prof.openconnectSummary.path,
        authGroup: prof.openconnectSummary.authGroup,
        username: prof.openconnectSummary.username,
        trustedSha256: sha256,
        allowDtls: prof.openconnectSummary.allowDtls,
      };
    }
    diagLogs.add('I', TAG, sha256 ? `Pinned OpenConnect cert for id=${id}` : `Cleared OpenConnect cert pin for id=${id}`);
  }

  async submitAuthResponse(responseJson: string, sessionGen: number, challengeId: number): Promise<string> {
    this.lastInteractionKey = '';
    if (!this.vpnClient) {
      return '服务尚未就绪';
    }
    const res = await this.vpnClient.submitAuthResponse(responseJson, sessionGen, challengeId);
    return res.ok ? '' : res.error;
  }

  async confirmServerCert(
    tunnelId: string,
    sha256: string,
    trust: boolean,
    sessionGen: number,
    challengeId: number
  ): Promise<string> {
    this.lastInteractionKey = '';
    if (!this.vpnClient) {
      return '服务尚未就绪';
    }
    const res = await this.vpnClient.confirmServerCert(sha256, trust, sessionGen, challengeId);
    // Refresh in-memory UI summary ONLY after VpnExtAbility verified & persisted the pin (single-point write)
    if (res.ok && trust && sha256 && tunnelId) {
      const prof = this.getProfileById(tunnelId);
      if (prof?.openconnectSummary) {
        prof.openconnectSummary = {
          serverUrl: prof.openconnectSummary.serverUrl,
          host: prof.openconnectSummary.host,
          port: prof.openconnectSummary.port,
          path: prof.openconnectSummary.path,
          authGroup: prof.openconnectSummary.authGroup,
          username: prof.openconnectSummary.username,
          trustedSha256: sha256,
          allowDtls: prof.openconnectSummary.allowDtls,
        };
      }
    }
    return res.ok ? '' : res.error;
  }

  async saveFromDraft(editingId: string, draft: ManualTunnelDraft): Promise<TunnelProfileVM> {
    if (!this.repo) {
      throw new Error('存储尚未就绪');
    }
    const confText = buildConfFromDraft(draft);
    if (editingId) {
      const prevProf = this.getProfileById(editingId);
      if (prevProf && prevProf.protocol === 'wireguard' && prevProf.peerCount > 1) {
        throw new Error('此配置包含多个 Peer，请使用原文编辑以避免丢失其他节点');
      }
      const meta = await this.repo.updateProfile(editingId, draft.name, confText);
      const existing = this.getProfileById(editingId);
      if (existing) {
        existing.name = meta.name;
        existing.publicKey = meta.publicKey;
        existing.addresses = meta.addresses.slice();
        existing.dns = meta.dns.slice();
        existing.mtu = meta.mtu ?? 0;
        existing.allowedIps = meta.allowedIps.slice();
        existing.endpoint = meta.endpoint;
        existing.peerCount = meta.peerCount;
        existing.hasPresharedKey = meta.hasPresharedKey;
        existing.persistentKeepalive = meta.persistentKeepalive ?? 0;
        existing.updatedAt = meta.updatedAt;
        this.pushFormSnapshot(true);
        diagLogs.add('I', TAG, `Updated profile "${meta.name}"`);
        return existing;
      }
      return TunnelProfileVM.fromMeta(meta);
    } else {
      return await this.importConfigText(draft.name, confText);
    }
  }

  async loadDraftForEdit(id: string): Promise<ManualTunnelDraft> {
    if (!this.repo) {
      throw new Error('存储尚未就绪');
    }
    const prof = this.getProfileById(id);
    const confText = await this.repo.readDecryptedConfig(id);
    return extractDraftFromConf(prof?.name ?? '', confText);
  }

  async exportConfigText(id: string): Promise<string> {
    if (!this.repo) {
      throw new Error('存储尚未就绪');
    }
    return await this.repo.readDecryptedConfig(id);
  }

  async deleteProfile(id: string): Promise<boolean> {
    if (!this.repo || this.store.actionBusy) {
      return false;
    }
    this.store.actionBusy = true;
    try {
      const prof = this.getProfileById(id);
      if (this.store.telemetry.activeTunnelId === id) {
        if (
          this.store.telemetry.state !== TunnelState.DISCONNECTED &&
          this.store.telemetry.state !== TunnelState.FAILED
        ) {
          const stopRes = await this.vpnClient?.stopTunnel();
          if (stopRes && !stopRes.ok) {
            this.store.telemetry.errorMessage = stopRes.error;
            diagLogs.add('E', TAG, `Delete aborted because stop failed: ${stopRes.error}`);
            this.pushFormSnapshot(true);
            return false;
          }
          await this.repo.setRunningHint(false);
          await this.keepAlive?.stop();
          this.store.keepAliveRunning = false;
        }
        this.store.telemetry.resetToIdle();
      }
      await this.repo.deleteProfile(id);
      this.store.profiles = this.store.profiles.filter((p) => p.id !== id);
      if (this.store.selectedId === id) {
        const nextId = this.store.profiles.length > 0 ? this.store.profiles[0].id : '';
        this.store.selectedId = nextId;
        if (nextId) {
          await this.repo.setActiveTunnelId(nextId, false);
        }
      }
      diagLogs.add('I', TAG, `Deleted profile "${prof?.name ?? id}"`);
      this.pushFormSnapshot(true);
      return true;
    } finally {
      this.store.actionBusy = false;
    }
  }
}

export const appController: AppController = new AppController();
