import { common } from '@kit.AbilityKit';
import { deviceInfo, emitter } from '@kit.BasicServicesKit';
import { statusBarManager } from '@kit.DeskTopExtensionKit';
import { image } from '@kit.ImageKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import {
  formatDuration,
  formatRate,
  getStateLabel,
  isBusyState,
  TunnelState,
} from '../models/TunnelModels';
import { diagLogs } from '../utils/LogBuffer';

const DOMAIN: number = 0x2026;
const TAG: string = 'StatusBarTray';
const MAX_HOVER_LEN: number = 128;
const MAX_SUBMENU_ITEMS: number = 20;
const HOVER_REFRESH_THROTTLE_MS: number = 1500;
const ICON_PX: number = 48;

export interface TrayProfileBrief {
  id: string;
  name: string;
  address: string;
}

export interface TraySnapshot {
  state: number;
  activeTunnelId: string;
  selectedId: string;
  profiles: TrayProfileBrief[];
  rxRateBps: number;
  txRateBps: number;
  uptimeSec: number;
}

export interface TrayCallbacks {
  getSnapshot: () => TraySnapshot;
  onRaiseWindow: () => void;
  onToggleActive: (targetId: string) => void;
  onReconnect: () => void;
  onSwitchTunnel: (targetId: string) => void;
  onQuitApp: () => void;
}

function truncateHover(raw: string): string {
  const clean = raw.trim();
  if (clean.length === 0) {
    return 'WireNext';
  }
  if (clean.length <= MAX_HOVER_LEN) {
    return clean;
  }
  return clean.slice(0, MAX_HOVER_LEN - 1) + '…';
}

function buildHoverText(snap: TraySnapshot): string {
  const activeProf = snap.activeTunnelId
    ? snap.profiles.find((p) => p.id === snap.activeTunnelId)
    : undefined;
  const selectedProf = snap.selectedId
    ? snap.profiles.find((p) => p.id === snap.selectedId)
    : snap.profiles[0];

  if (snap.state === TunnelState.CONNECTED && activeProf) {
    const ipPart = activeProf.address ? ` (${activeProf.address})` : '';
    const line1 = `WireNext · 已连接`;
    const line2 = `${activeProf.name}${ipPart}`;
    const line3 = `↓ ${formatRate(snap.rxRateBps)}  ↑ ${formatRate(snap.txRateBps)} · ${formatDuration(snap.uptimeSec)}`;
    return truncateHover(`${line1}\n${line2}\n${line3}`);
  }
  if (isBusyState(snap.state) && activeProf) {
    return truncateHover(`WireNext · ${getStateLabel(snap.state)}\n${activeProf.name}`);
  }
  if (snap.state === TunnelState.FAILED && activeProf) {
    return truncateHover(`WireNext · 连接失败\n${activeProf.name}`);
  }
  if (selectedProf) {
    return truncateHover(`WireNext · 未连接\n${selectedProf.name}`);
  }
  return 'WireNext · 未连接';
}

function buildMenuSignature(snap: TraySnapshot): string {
  const ids = snap.profiles.slice(0, MAX_SUBMENU_ITEMS).map((p) => `${p.id}:${p.name}`).join('|');
  const isLive = snap.state === TunnelState.CONNECTED || isBusyState(snap.state);
  return `${isLive ? 1 : 0}:${snap.state}:${snap.activeTunnelId}:${snap.selectedId}:${ids}`;
}

export class StatusBarTrayManager {
  private context: common.UIAbilityContext;
  private callbacks: TrayCallbacks;
  private registered: boolean = false;
  private initInFlight: boolean = false;
  private probeFailedOnce: boolean = false;
  private lifecycleEpoch: number = 0;
  private idleWhitePm: image.PixelMap | null = null;
  private idleBlackPm: image.PixelMap | null = null;
  private connWhitePm: image.PixelMap | null = null;
  private connBlackPm: image.PixelMap | null = null;
  private lastIconConnected: boolean = false;
  private lastHoverText: string = '';
  private lastHoverPushMs: number = 0;
  private lastMenuSig: string = '';
  private clickHandler: ((event: emitter.EventData) => void) | null = null;
  private rightMenuHandler: ((event: emitter.EventData) => void) | null = null;
  private hoverHandler: ((event: emitter.EventData) => void) | null = null;

  constructor(context: common.UIAbilityContext, callbacks: TrayCallbacks) {
    this.context = context;
    this.callbacks = callbacks;
  }

  static hasSystemCapability(): boolean {
    try {
      return canIUse('SystemCapability.PCService.StatusBarManager');
    } catch (_) {
      return false;
    }
  }

  static isPhoneDevice(): boolean {
    try {
      return deviceInfo.deviceType === 'phone';
    } catch (_) {
      return false;
    }
  }

  isActive(): boolean {
    return this.registered;
  }

  private async logCapabilityProbe(): Promise<void> {
    let devType = 'unknown';
    let apiVer = 0;
    try {
      devType = deviceInfo.deviceType;
      apiVer = deviceInfo.sdkApiVersion;
    } catch (_) {}
    const hasCap = StatusBarTrayManager.hasSystemCapability();
    let supportedNote = 'not-called';
    if (apiVer >= 26) {
      try {
        const supported = await statusBarManager.isStatusBarCapabilitySupported(this.context);
        supportedNote = String(supported);
      } catch (err) {
        supportedNote = `err:${String(err)}`;
      }
    }
    // Do NOT short-circuit on canIUse=false or isSupported=false for tablet/2in1;
    // follow dshm practice and probe addToStatusBar directly on non-phone devices.
    const msg = `Tray probe: dev=${devType} api=${apiVer} canIUse=${hasCap} isSupported=${supportedNote}`;
    hilog.info(DOMAIN, TAG, '%{public}s', msg);
    diagLogs.add('I', TAG, msg);
  }

  private async decodeIcon(mediaName: string): Promise<image.PixelMap> {
    const bytes = await this.context.resourceManager.getMediaByName(mediaName);
    const buf = bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
    let src: image.ImageSource | null = null;
    try {
      src = image.createImageSource(buf);
      return await src.createPixelMap({
        desiredSize: { width: ICON_PX, height: ICON_PX },
        desiredPixelFormat: image.PixelMapFormat.RGBA_8888,
      });
    } finally {
      if (src !== null) {
        src.release().catch(() => {});
      }
    }
  }

  private async loadAllIcons(): Promise<void> {
    if (this.idleWhitePm && this.idleBlackPm && this.connWhitePm && this.connBlackPm) {
      return;
    }
    try {
      if (!this.idleWhitePm) {
        this.idleWhitePm = await this.decodeIcon('tray_idle_white');
      }
      if (!this.idleBlackPm) {
        this.idleBlackPm = await this.decodeIcon('tray_idle_black');
      }
      if (!this.connWhitePm) {
        this.connWhitePm = await this.decodeIcon('tray_connected_white');
      }
      if (!this.connBlackPm) {
        this.connBlackPm = await this.decodeIcon('tray_connected_black');
      }
    } catch (err) {
      this.releaseAllIcons();
      throw err instanceof Error ? err : new Error(String(err));
    }
  }

  private releaseAllIcons(): void {
    const list: (image.PixelMap | null)[] = [
      this.idleWhitePm,
      this.idleBlackPm,
      this.connWhitePm,
      this.connBlackPm,
    ];
    this.idleWhitePm = null;
    this.idleBlackPm = null;
    this.connWhitePm = null;
    this.connBlackPm = null;
    for (const pm of list) {
      if (pm !== null) {
        pm.release().catch(() => {});
      }
    }
  }

  private buildMenu(snap: TraySnapshot): statusBarManager.StatusBarGroupMenu[] {
    const abilityName = 'EntryAbility';
    const moduleName = 'entry';
    const isLive = snap.state === TunnelState.CONNECTED || isBusyState(snap.state);
    const activeProf = snap.activeTunnelId
      ? snap.profiles.find((p) => p.id === snap.activeTunnelId)
      : undefined;
    const selectedProf = snap.selectedId
      ? snap.profiles.find((p) => p.id === snap.selectedId)
      : snap.profiles[0];

    const groups: statusBarManager.StatusBarGroupMenu[] = [];

    // Group 1: primary connect/disconnect + reconnect
    const primaryGroup: statusBarManager.StatusBarGroupMenu = [];
    if (isLive && activeProf) {
      primaryGroup.push({
        title: `断开 ${activeProf.name}`,
        menuAction: {
          abilityName: abilityName,
          moduleName: moduleName,
          notifyOnly: true,
          menuCode: 'toggle_active',
        },
      });
      primaryGroup.push({
        title: '重新握手',
        menuAction: {
          abilityName: abilityName,
          moduleName: moduleName,
          notifyOnly: true,
          menuCode: 'reconnect',
        },
      });
    } else if (selectedProf) {
      primaryGroup.push({
        title: `连接 ${selectedProf.name}`,
        menuAction: {
          abilityName: abilityName,
          moduleName: moduleName,
          notifyOnly: true,
          menuCode: 'toggle_active',
        },
      });
    }
    if (primaryGroup.length > 0) {
      groups.push(primaryGroup);
    }

    // Group 2: tunnel switcher submenu
    if (snap.profiles.length > 0) {
      const focusId = isLive && snap.activeTunnelId ? snap.activeTunnelId : (selectedProf?.id ?? '');
      const subItems: statusBarManager.StatusBarSubMenuItem[] = [];
      const limit = Math.min(snap.profiles.length, MAX_SUBMENU_ITEMS);
      for (let i = 0; i < limit; i++) {
        const p = snap.profiles[i];
        const isCurrent = p.id === focusId;
        const code = `switch:${p.id}`;
        const subItem: statusBarManager.StatusBarSubMenuItem = {
          subTitle: isCurrent ? `${p.name}（当前）` : p.name,
          menuAction: {
            abilityName: abilityName,
            moduleName: moduleName,
            notifyOnly: true,
            menuCode: code,
          },
        };
        if (deviceInfo.sdkApiVersion >= 24) {
          subItem.menuCode = code;
          subItem.options = { selected: isCurrent };
        }
        subItems.push(subItem);
      }
      groups.push([
        {
          title: '切换隧道',
          subMenu: subItems,
        },
      ]);
    }

    // Group 3: window & quit controls
    groups.push([
      {
        title: '打开 WireNext',
        menuAction: {
          abilityName: abilityName,
          moduleName: moduleName,
          notifyOnly: true,
          menuCode: 'open_main',
        },
      },
      {
        title: '退出 WireNext',
        menuAction: {
          abilityName: abilityName,
          moduleName: moduleName,
          notifyOnly: true,
          menuCode: 'quit_app',
        },
      },
    ]);

    return groups;
  }

  private getIconsForState(connected: boolean): statusBarManager.StatusBarIcon | null {
    if (connected) {
      if (!this.connWhitePm || !this.connBlackPm) {
        return null;
      }
      return { white: this.connWhitePm, black: this.connBlackPm };
    }
    if (!this.idleWhitePm || !this.idleBlackPm) {
      return null;
    }
    return { white: this.idleWhitePm, black: this.idleBlackPm };
  }

  private registerListeners(): void {
    this.clickHandler = () => {
      hilog.info(DOMAIN, TAG, 'statusBarIconClick -> raise main window');
      this.callbacks.onRaiseWindow();
    };
    this.rightMenuHandler = (eventData: emitter.EventData) => {
      const dataObj = eventData?.data as Record<string, Object> | undefined;
      const code = typeof dataObj?.['menuCode'] === 'string' ? (dataObj['menuCode'] as string) : '';
      hilog.info(DOMAIN, TAG, 'rightMenuClick code=%{public}s', code);
      this.handleMenuClick(code);
    };
    try {
      statusBarManager.on('statusBarIconClick', this.clickHandler);
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'on statusBarIconClick warn: %{public}s', String(err));
    }
    try {
      statusBarManager.on('rightMenuClick', this.rightMenuHandler);
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'on rightMenuClick warn: %{public}s', String(err));
    }
    if (deviceInfo.sdkApiVersion >= 26) {
      this.hoverHandler = () => {
        // Pull freshest telemetry on hover with throttle to avoid 1010710003 rate-limit
        this.pushHoverTips(this.callbacks.getSnapshot(), false);
      };
      try {
        statusBarManager.onIconHover(this.hoverHandler);
      } catch (err) {
        hilog.warn(DOMAIN, TAG, 'onIconHover warn: %{public}s', String(err));
      }
    }
  }

  private unregisterListeners(): void {
    if (this.clickHandler) {
      try {
        statusBarManager.off('statusBarIconClick', this.clickHandler);
      } catch (_) {}
      this.clickHandler = null;
    }
    if (this.rightMenuHandler) {
      try {
        statusBarManager.off('rightMenuClick', this.rightMenuHandler);
      } catch (_) {}
      this.rightMenuHandler = null;
    }
    if (this.hoverHandler && deviceInfo.sdkApiVersion >= 26) {
      try {
        statusBarManager.offIconHover(this.hoverHandler);
      } catch (_) {}
      this.hoverHandler = null;
    }
  }

  private handleMenuClick(code: string): void {
    if (!code || code === 'open_main') {
      this.callbacks.onRaiseWindow();
      return;
    }
    if (code === 'quit_app') {
      this.callbacks.onQuitApp();
      return;
    }
    if (code === 'reconnect') {
      this.callbacks.onReconnect();
      return;
    }
    if (code === 'toggle_active') {
      const snap = this.callbacks.getSnapshot();
      const targetId = snap.activeTunnelId && (snap.state === TunnelState.CONNECTED || isBusyState(snap.state))
        ? snap.activeTunnelId
        : (snap.selectedId || snap.profiles[0]?.id || '');
      if (targetId) {
        this.callbacks.onToggleActive(targetId);
      } else {
        this.callbacks.onRaiseWindow();
      }
      return;
    }
    if (code.startsWith('switch:')) {
      const targetId = code.slice('switch:'.length);
      if (targetId) {
        this.callbacks.onSwitchTunnel(targetId);
      }
    }
  }

  async start(forceRetry: boolean = false): Promise<boolean> {
    if (this.registered) {
      return true;
    }
    if (this.initInFlight) {
      return false;
    }
    if (this.probeFailedOnce && !forceRetry) {
      return false;
    }
    if (StatusBarTrayManager.isPhoneDevice()) {
      let apiVer = 0;
      try {
        apiVer = deviceInfo.sdkApiVersion;
      } catch (_) {}
      const msg = `Tray probe: dev=phone api=${apiVer} canIUse=${StatusBarTrayManager.hasSystemCapability()} skipped=phone`;
      hilog.info(DOMAIN, TAG, '%{public}s', msg);
      diagLogs.add('I', TAG, msg);
      this.probeFailedOnce = true;
      return false;
    }
    const epoch = this.lifecycleEpoch;
    this.initInFlight = true;
    try {
      await this.logCapabilityProbe();
      if (epoch !== this.lifecycleEpoch) {
        return false;
      }
      await this.loadAllIcons();
      if (epoch !== this.lifecycleEpoch) {
        this.releaseAllIcons();
        return false;
      }
      const snap = this.callbacks.getSnapshot();
      const connected = snap.state === TunnelState.CONNECTED;
      const icons = this.getIconsForState(connected);
      if (!icons) {
        this.probeFailedOnce = true;
        return false;
      }
      const hover = buildHoverText(snap);
      const menus = this.buildMenu(snap);
      const item: statusBarManager.StatusBarItem = {
        icons: icons,
        quickOperation: {
          title: 'WireNext',
          height: 1,
          abilityName: '',
          moduleName: 'entry',
        },
        statusBarGroupMenu: menus,
        hoverTips: hover,
      };
      // Pre-clean any zombie icon left by crash/overwrite install AFTER idempotency check
      try {
        statusBarManager.removeFromStatusBar(this.context);
        hilog.info(DOMAIN, TAG, 'pre-clean removeFromStatusBar done');
      } catch (cleanErr) {
        hilog.debug(DOMAIN, TAG, 'pre-clean removeFromStatusBar skipped: %{public}s', String(cleanErr));
      }
      statusBarManager.addToStatusBar(this.context, item);
      this.registered = true;
      this.probeFailedOnce = false;
      this.lastIconConnected = connected;
      this.lastHoverText = hover;
      this.lastHoverPushMs = Date.now();
      this.lastMenuSig = buildMenuSignature(snap);
      this.registerListeners();
      hilog.info(DOMAIN, TAG, 'addToStatusBar success connected=%{public}s menuGroups=%{public}d', String(connected), menus.length);
      diagLogs.add('I', TAG, `Status bar tray registered (groups=${menus.length})`);
      return true;
    } catch (err) {
      this.probeFailedOnce = true;
      hilog.warn(DOMAIN, TAG, 'addToStatusBar failed: %{public}s', String(err));
      diagLogs.add('W', TAG, `Status bar tray addToStatusBar err: ${String(err)}`);
      this.releaseAllIcons();
      return false;
    } finally {
      this.initInFlight = false;
    }
  }

  private pushHoverTips(snap: TraySnapshot, force: boolean): void {
    if (!this.registered) {
      return;
    }
    const nextHover = buildHoverText(snap);
    const now = Date.now();
    if (!force) {
      if (nextHover === this.lastHoverText) {
        return;
      }
      if (now - this.lastHoverPushMs < HOVER_REFRESH_THROTTLE_MS) {
        return;
      }
    }
    this.lastHoverText = nextHover;
    this.lastHoverPushMs = now;
    try {
      statusBarManager.updateStatusBarHoverTips(this.context, nextHover).then(() => {
        hilog.info(DOMAIN, TAG, 'updateStatusBarHoverTips ok len=%{public}d', nextHover.length);
      }).catch((err: Error) => {
        hilog.warn(DOMAIN, TAG, 'updateStatusBarHoverTips err: %{public}s', String(err));
      });
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'updateStatusBarHoverTips throw: %{public}s', String(err));
    }
  }

  sync(snap: TraySnapshot, forceHover: boolean = false): void {
    if (!this.registered) {
      return;
    }
    const connected = snap.state === TunnelState.CONNECTED;
    if (connected !== this.lastIconConnected) {
      const icons = this.getIconsForState(connected);
      if (icons) {
        try {
          statusBarManager.updateStatusBarIcon(this.context, icons);
          this.lastIconConnected = connected;
          hilog.info(DOMAIN, TAG, 'updateStatusBarIcon ok connected=%{public}s', String(connected));
        } catch (err) {
          hilog.warn(DOMAIN, TAG, 'updateStatusBarIcon err: %{public}s', String(err));
        }
      }
    }

    this.pushHoverTips(snap, forceHover);

    const menuSig = buildMenuSignature(snap);
    if (menuSig !== this.lastMenuSig) {
      this.lastMenuSig = menuSig;
      const menus = this.buildMenu(snap);
      try {
        statusBarManager.updateStatusBarMenu(this.context, menus);
        hilog.info(DOMAIN, TAG, 'updateStatusBarMenu ok groups=%{public}d', menus.length);
      } catch (err) {
        hilog.warn(DOMAIN, TAG, 'updateStatusBarMenu err: %{public}s', String(err));
      }
    }
  }

  stop(): void {
    this.lifecycleEpoch += 1;
    if (!this.registered) {
      this.unregisterListeners();
      this.releaseAllIcons();
      return;
    }
    this.unregisterListeners();
    try {
      statusBarManager.removeFromStatusBar(this.context);
      hilog.info(DOMAIN, TAG, 'removeFromStatusBar ok');
    } catch (err) {
      // Error 1010710004 occurs when no window is in foreground during teardown; safe to ignore
      hilog.warn(DOMAIN, TAG, 'removeFromStatusBar warn: %{public}s', String(err));
    } finally {
      this.registered = false;
      this.releaseAllIcons();
    }
  }
}
