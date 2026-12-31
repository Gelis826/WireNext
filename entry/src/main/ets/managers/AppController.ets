import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import wg from 'libwg.so';
import {
  LiveTelemetryVM,
  ManualTunnelDraft,
  StoredProfileMeta,
  TunnelProfileVM,
  TunnelState,
} from '../models/TunnelModels';
import { buildConfFromDraft, extractDraftFromConf, ProfileRepository } from '../storage/ProfileRepository';
import { VpnClient } from './VpnClient';
import { NotificationKeepAlive } from './NotificationKeepAlive';

const DOMAIN: number = 0x2026;
const TAG: string = 'AppCtrl';

@ObservedV2
export class AppStore {
  @Trace profiles: TunnelProfileVM[] = [];
  @Trace selectedId: string = '';
  @Trace loading: boolean = true;
  @Trace actionBusy: boolean = false;
  @Trace isDarkMode: boolean = false;
  @Trace breakPoint: string = 'sm';
  @Trace topInsetVp: number = 0;
  @Trace bottomInsetVp: number = 0;
  @Trace lastCrashed: boolean = false;
  readonly telemetry: LiveTelemetryVM = new LiveTelemetryVM();
}

export class AppController {
  readonly store: AppStore = new AppStore();
  private context: common.UIAbilityContext | null = null;
  private repo: ProfileRepository | null = null;
  private vpnClient: VpnClient | null = null;
  private keepAlive: NotificationKeepAlive | null = null;
  private pollTimer: number = -1;
  private foreground: boolean = false;
  private lastNotifUpdateMs: number = 0;

  init(context: common.UIAbilityContext): void {
    this.context = context;
    const filesDir = context.getApplicationContext().filesDir;
    this.repo = new ProfileRepository(filesDir);
    this.vpnClient = new VpnClient(context);
    this.keepAlive = new NotificationKeepAlive(context);

    this.vpnClient.setOnDisconnect(() => {
      hilog.warn(DOMAIN, TAG, 'VPN RPC disconnected; will auto-reconnect on foreground');
    });
  }

  async bootstrap(): Promise<void> {
    if (!this.repo) {
      return;
    }
    this.store.loading = true;
    try {
      // Phase 0 smoke check: verify BoringTun Tunn create/destroy x10 on device
      wg.selftestTunn(10).then((rc: number) => {
        hilog.info(DOMAIN, TAG, 'wg.selftestTunn(10) rc=%{public}d ver=%{public}s', rc, wg.getVersion());
      }).catch((e: Error) => {
        hilog.error(DOMAIN, TAG, 'wg.selftestTunn failed: %{public}s', e.message);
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
    } finally {
      this.store.loading = false;
    }
  }

  async onForeground(): Promise<void> {
    this.foreground = true;
    const shouldReconnect = this.vpnClient?.isBound() === true || (await this.repo?.getRunningHint()) === true;
    if (shouldReconnect) {
      this.syncFromExtension(true);
    }
    this.startForegroundPolling();
  }

  onBackground(): void {
    this.foreground = false;
    // Save battery & follow arkts-performance redlines: stop UI polling in background
    this.stopForegroundPolling();
  }

  onDestroy(): void {
    this.foreground = false;
    this.stopForegroundPolling();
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

  async syncFromExtension(tryReconnect: boolean): Promise<void> {
    if (!this.vpnClient) {
      return;
    }
    const snap = await this.vpnClient.getStats(tryReconnect);
    if (!snap) {
      return;
    }
    this.store.telemetry.applySnapshot(snap);
    if (snap.activeTunnelId) {
      this.store.selectedId = snap.activeTunnelId;
    }

    // Keep DATA_TRANSFER continuous task notification fresh (~every 30s) when connected
    if (snap.state === TunnelState.CONNECTED && this.keepAlive) {
      const now = Date.now();
      if (now - this.lastNotifUpdateMs > 30000) {
        this.lastNotifUpdateMs = now;
        const prof = this.getProfileById(snap.activeTunnelId);
        this.keepAlive.updateTraffic(prof?.name ?? 'WireGuard', snap.rxBytes, snap.txBytes);
      }
    } else if (
      (snap.state === TunnelState.DISCONNECTED || snap.state === TunnelState.FAILED) &&
      this.keepAlive
    ) {
      this.repo?.setRunningHint(false);
      this.keepAlive.stop();
    }
  }

  getProfileById(id: string): TunnelProfileVM | undefined {
    return this.store.profiles.find((p) => p.id === id);
  }

  async selectProfile(id: string): Promise<void> {
    this.store.selectedId = id;
    await this.repo?.setActiveTunnelId(id);
  }

  async toggleTunnel(id: string): Promise<string> {
    if (!this.vpnClient || !this.repo) {
      return '服务尚未初始化';
    }
    if (this.store.actionBusy) {
      return '';
    }
    const isThisActive =
      this.store.telemetry.activeTunnelId === id &&
      (this.store.telemetry.state === TunnelState.CONNECTED ||
        this.store.telemetry.state === TunnelState.CONNECTING ||
        this.store.telemetry.state === TunnelState.PREPARING ||
        this.store.telemetry.state === TunnelState.RECONNECTING);

    this.store.actionBusy = true;
    try {
      if (isThisActive) {
        const res = await this.vpnClient.stopTunnel();
        await this.repo.setRunningHint(false);
        await this.keepAlive?.stop();
        this.store.telemetry.resetToIdle();
        return res.ok ? '' : res.error;
      } else {
        this.store.selectedId = id;
        hilog.info(DOMAIN, TAG, 'toggleTunnel connecting id=%{public}s', id);
        await this.repo.setActiveTunnelId(id, false);
        hilog.info(DOMAIN, TAG, 'setActiveTunnelId done, calling vpnClient.startTunnel');
        this.store.telemetry.activeTunnelId = id;
        this.store.telemetry.state = TunnelState.PREPARING;
        this.store.telemetry.errorMessage = '';

        const res = await this.vpnClient.startTunnel(id);
        hilog.info(DOMAIN, TAG, 'vpnClient.startTunnel returned ok=%{public}s err=%{public}s', String(res.ok), res.error);
        if (!res.ok) {
          this.store.telemetry.state = TunnelState.FAILED;
          this.store.telemetry.errorMessage = res.error;
          return res.error;
        }
        await this.repo.setRunningHint(true);
        const prof = this.getProfileById(id);
        await this.keepAlive?.start(prof?.name ?? 'WireGuard');
        this.lastNotifUpdateMs = Date.now();
        await this.syncFromExtension(true);
        return '';
      }
    } catch (err) {
      const msg = err instanceof Error ? err.message : JSON.stringify(err);
      this.store.telemetry.state = TunnelState.FAILED;
      this.store.telemetry.errorMessage = msg;
      return msg;
    } finally {
      this.store.actionBusy = false;
    }
  }

  async reconnectActive(): Promise<string> {
    if (!this.vpnClient) {
      return '服务未就绪';
    }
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
    return vm;
  }

  async saveFromDraft(editingId: string, draft: ManualTunnelDraft): Promise<TunnelProfileVM> {
    if (!this.repo) {
      throw new Error('存储尚未就绪');
    }
    const confText = buildConfFromDraft(draft);
    if (editingId) {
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

  async deleteProfile(id: string): Promise<void> {
    if (!this.repo) {
      return;
    }
    if (this.store.telemetry.activeTunnelId === id && this.store.telemetry.state !== TunnelState.DISCONNECTED) {
      await this.vpnClient?.stopTunnel();
      await this.keepAlive?.stop();
      this.store.telemetry.resetToIdle();
    }
    await this.repo.deleteProfile(id);
    this.store.profiles = this.store.profiles.filter((p) => p.id !== id);
    if (this.store.selectedId === id) {
      this.store.selectedId = this.store.profiles.length > 0 ? this.store.profiles[0].id : '';
    }
  }
}

export const appController: AppController = new AppController();
