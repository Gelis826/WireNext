import { AbilityConstant, Configuration, ConfigurationConstant, UIAbility, Want } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { deviceInfo } from '@kit.BasicServicesKit';
import { hiAppEvent, hilog } from '@kit.PerformanceAnalysisKit';
import wg from 'libwg.so';
import { appController } from '../managers/AppController';
import { diagLogs } from '../utils/LogBuffer';

const DOMAIN: number = 0x2026;
const TAG: string = 'EntryAbility';

export default class EntryAbility extends UIAbility {
  private mainWindow: window.Window | null = null;
  private killWatcherRegistered: boolean = false;
  private onAvoidAreaChangeCb: ((opts: window.AvoidAreaOptions) => void) | null = null;
  private onWindowSizeChangeCb: ((size: window.Size) => void) | null = null;
  private onTitleBtnRectChangeCb: ((rect: window.TitleButtonRect) => void) | null = null;
  private onWindowStatusChangeCb: ((status: window.WindowStatusType) => void) | null = null;
  private onWindowWillCloseCb: (() => Promise<boolean>) | null = null;

  onCreate(want: Want, _launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(DOMAIN, TAG, 'EntryAbility onCreate');
    diagLogs.add('I', TAG, 'EntryAbility onCreate');
    appController.init(this.context);
    appController.setPrivacyAcceptedListener(() => {
      this.registerKillWatcher();
    });

    // Follow system color mode explicitly on cold launch to minimize flash/mismatch
    try {
      this.context.getApplicationContext().setColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET);
    } catch (_) {}

    // Sync initial color mode flag
    const cm = this.context.config.colorMode;
    appController.store.isDarkMode = cm === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;

    this.captureIncomingWant(want);

    if (appController.store.privacyAccepted) {
      this.registerKillWatcher();
    }
  }

  private registerKillWatcher(): void {
    if (this.killWatcherRegistered) {
      return;
    }
    this.killWatcherRegistered = true;
    // Crash/kill watcher absorbed from tljk/FlClash-ohos
    try {
      hiAppEvent.addWatcher({
        name: 'WgLinkKillWatcher',
        appEventFilters: [{
          domain: hiAppEvent.domain.OS,
          names: [hiAppEvent.event.APP_KILLED],
        }],
        onReceive: (_domain: string, groups: Array<hiAppEvent.AppEventGroup>) => {
          for (const g of groups) {
            for (const info of g.appEventInfos) {
              const reason = info.params['reason'] as string;
              if (reason === 'JsError' || reason === 'CppCrash') {
                appController.store.lastCrashed = true;
                hilog.warn(DOMAIN, TAG, 'Previous run terminated by %{public}s', reason);
                diagLogs.add('W', TAG, `Previous run terminated by ${reason}`);
              }
            }
          }
        },
      });
    } catch (err) {
      hilog.debug(DOMAIN, TAG, 'hiAppEvent watcher skipped: %{public}s', JSON.stringify(err));
    }
  }

  onNewWant(want: Want, _launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(DOMAIN, TAG, 'EntryAbility onNewWant');
    this.captureIncomingWant(want);
  }

  private runEngineProbe(): void {
    hilog.info(DOMAIN, TAG, 'ENGINE_PROBE start');
    const targets: string[] = ['tailscale', 'openconnect'];
    for (const proto of targets) {
      wg.probeEngine(proto).then((res: string) => {
        hilog.info(DOMAIN, TAG, 'ENGINE_PROBE %{public}s => %{public}s', proto, res);
      }).catch((e: Error) => {
        hilog.error(DOMAIN, TAG, 'ENGINE_PROBE %{public}s err=%{public}s', proto, e.message);
      });
    }
    wg.parseProfile('tailscale', JSON.stringify({ controlUrl: 'https://hs.example.com:8443', acceptDns: true }))
      .then((res: string) => {
        hilog.info(DOMAIN, TAG, 'ENGINE_PROBE_PARSE ts => %{public}s', res);
      });
    wg.parseProfile('openconnect', JSON.stringify({ serverUrl: 'https://vpn.example.com:443/corp', allowDtls: true }))
      .then((res: string) => {
        hilog.info(DOMAIN, TAG, 'ENGINE_PROBE_PARSE oc => %{public}s', res);
      });
  }

  private captureIncomingWant(want: Want | undefined): void {
    if (!want) {
      return;
    }
    const params = want.parameters;
    if (params) {
      if (params['probeEngines'] === 'true') {
        this.runEngineProbe();
      }
      const actionVal = params['shortcutAction'];
      const tunnelIdVal = params['tunnelId'];
      if (typeof actionVal === 'string' && actionVal.length > 0 && actionVal !== 'open_home') {
        const tid = typeof tunnelIdVal === 'string' ? tunnelIdVal : '';
        diagLogs.add('I', TAG, `Incoming shortcut action=${actionVal}`);
        appController.queueExternalAction(actionVal, tid);
        return;
      }
    }
    const uri = want.uri;
    if (typeof uri === 'string' && uri.length > 0) {
      diagLogs.add('I', TAG, 'Incoming external file URI');
      appController.queueExternalAction('open_conf_uri', uri);
    }
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    windowStage.loadContent('pages/Index', (err) => {
      if (err.code) {
        hilog.error(DOMAIN, TAG, 'loadContent failed: %{public}s', JSON.stringify(err));
        return;
      }
      windowStage.getMainWindow().then((win: window.Window) => {
        this.mainWindow = win;
        appController.setMainWindow(win);
        this.setupImmersiveWindow(win);
        this.syncSystemBarColors(win, appController.store.isDarkMode);
        if (appController.store.privacyAccepted) {
          appController.bootstrap();
        }
      }).catch((e: Error) => {
        hilog.warn(DOMAIN, TAG, 'getMainWindow err: %{public}s', e.message);
      });
    });
  }

  private setupImmersiveWindow(win: window.Window): void {
    try {
      win.setWindowLayoutFullScreen(true);
      this.applyWindowLimits(win);
      this.updateAvoidAreas(win);
      this.updateWindowDecor(win);
      this.updateBreakpoint(win);
      this.onAvoidAreaChangeCb = () => {
        this.updateAvoidAreas(win);
      };
      this.onWindowSizeChangeCb = (size: window.Size) => {
        this.updateBreakpoint(win, size.width, size.height);
      };
      this.onTitleBtnRectChangeCb = (rect: window.TitleButtonRect) => {
        this.applyTitleButtonRect(rect);
        if (deviceInfo.deviceType === 'tablet') {
          appController.store.isFreeWindowDecorHidden =
            this.computeTabletDecorHidden(appController.store.windowStatus, rect);
        }
      };
      this.onWindowStatusChangeCb = (status: window.WindowStatusType) => {
        appController.store.windowStatus = status;
        this.updateWindowDecor(win);
        this.updateAvoidAreas(win);
        if (
          deviceInfo.deviceType === 'tablet' &&
          (status === window.WindowStatusType.FLOATING || status === window.WindowStatusType.MAXIMIZE)
        ) {
          appController.ensureTrayStarted(true);
        }
      };
      win.on('avoidAreaChange', this.onAvoidAreaChangeCb);
      win.on('windowSizeChange', this.onWindowSizeChangeCb);
      try {
        win.on('windowTitleButtonRectChange', this.onTitleBtnRectChangeCb);
      } catch (_) {}
      try {
        win.on('windowStatusChange', this.onWindowStatusChangeCb);
      } catch (_) {}
      if (deviceInfo.deviceType !== 'phone') {
        this.onWindowWillCloseCb = async (): Promise<boolean> => {
          if (!appController.shouldInterceptWindowClose()) {
            hilog.info(DOMAIN, TAG, 'windowWillClose -> allow close');
            return false;
          }
          hilog.info(DOMAIN, TAG, 'windowWillClose -> intercept & hide/minimize');
          diagLogs.add('I', TAG, 'Close intercepted: hiding window to background');
          try {
            await this.context.hideAbility();
            return true;
          } catch (err) {
            hilog.warn(DOMAIN, TAG, 'hideAbility failed, fallback to minimize: %{public}s', String(err));
            try {
              await win.minimize();
              return true;
            } catch (err2) {
              hilog.warn(DOMAIN, TAG, 'minimize fallback failed: %{public}s', String(err2));
              return false;
            }
          }
        };
        try {
          win.on('windowWillClose', this.onWindowWillCloseCb);
        } catch (err) {
          hilog.debug(DOMAIN, TAG, 'windowWillClose skipped: %{public}s', String(err));
        }
      }
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'setupImmersiveWindow warn: %{public}s', JSON.stringify(err));
    }
  }

  private applyWindowLimits(win: window.Window): void {
    try {
      const uiCtx = win.getUIContext();
      const minW = Math.round(uiCtx.vp2px(360));
      const minH = Math.round(uiCtx.vp2px(480));
      win.setWindowLimits({
        minWidth: minW,
        minHeight: minH,
      }).catch(() => {});
    } catch (_) {}
  }

  private computeTabletDecorHidden(status: number, rect?: window.TitleButtonRect): boolean {
    return (
      status === window.WindowStatusType.FLOATING ||
      status === window.WindowStatusType.MAXIMIZE ||
      (rect !== undefined && rect.width > 0)
    );
  }

  private applyTitleButtonRect(rect: window.TitleButtonRect | undefined): void {
    if (!rect || rect.width <= 0 || rect.height <= 0) {
      appController.store.titleBtnRightVp = 0;
      appController.store.titleBtnMarginRightVp = 20;
      return;
    }
    appController.store.titleBtnRightVp = Math.max(0, rect.width);
    // rect.right is typically distance from window right edge (~20vp); guard if a platform reports X coord
    appController.store.titleBtnMarginRightVp = (rect.right > 0 && rect.right < 120) ? rect.right : 20;
  }

  private updateWindowDecor(win: window.Window): void {
    try {
      const devType = deviceInfo.deviceType;
      if (devType !== '2in1' && devType !== 'tablet') {
        appController.store.decorHeightVp = 0;
        appController.store.isFreeWindowDecorHidden = false;
        this.applyTitleButtonRect(undefined);
        return;
      }
      let status: number = appController.store.windowStatus;
      try {
        status = win.getWindowStatus();
        appController.store.windowStatus = status;
      } catch (_) {}

      // Hide opaque system title bar so content blends seamlessly under floating 3-button controls
      try {
        win.setWindowDecorVisible(false);
      } catch (_) {}
      try {
        win.setWindowTitleButtonVisible(true, true, true);
      } catch (_) {}
      try {
        win.setWindowDecorHeight(56);
      } catch (_) {}

      let decorH = 0;
      try {
        decorH = win.getWindowDecorHeight();
      } catch (_) {}
      appController.store.decorHeightVp = decorH > 0 ? decorH : 0;

      let rect: window.TitleButtonRect | undefined = undefined;
      try {
        rect = win.getTitleButtonRect();
      } catch (_) {}
      this.applyTitleButtonRect(rect);

      if (devType === '2in1') {
        appController.store.isFreeWindowDecorHidden = true;
      } else {
        appController.store.isFreeWindowDecorHidden = this.computeTabletDecorHidden(status, rect);
      }

      hilog.info(
        DOMAIN,
        TAG,
        'windowDecor dev=%{public}s status=%{public}d hidden=%{public}s decorH=%{public}d btnRect=(r=%{public}d,t=%{public}d,w=%{public}d,h=%{public}d)',
        devType,
        status,
        String(appController.store.isFreeWindowDecorHidden),
        decorH,
        rect?.right ?? -1,
        rect?.top ?? -1,
        rect?.width ?? -1,
        rect?.height ?? -1
      );
    } catch (_) {
      appController.store.decorHeightVp = 0;
      appController.store.isFreeWindowDecorHidden = deviceInfo.deviceType === '2in1';
      this.applyTitleButtonRect(undefined);
    }
  }

  private updateAvoidAreas(win: window.Window): void {
    try {
      const uiCtx = win.getUIContext();
      const sysArea = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
      const navArea = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR);
      const cutArea = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_CUTOUT);
      const topPx = Math.max(sysArea.topRect.height, cutArea.topRect.height);
      const bottomPx = Math.max(navArea.bottomRect.height, sysArea.bottomRect.height, cutArea.bottomRect.height);
      const leftPx = Math.max(sysArea.leftRect.width, cutArea.leftRect.width);
      const rightPx = Math.max(sysArea.rightRect.width, cutArea.rightRect.width);
      appController.store.topInsetVp = uiCtx.px2vp(topPx);
      appController.store.bottomInsetVp = uiCtx.px2vp(bottomPx);
      appController.store.leftInsetVp = uiCtx.px2vp(leftPx);
      appController.store.rightInsetVp = uiCtx.px2vp(rightPx);
    } catch (_) {}
  }

  private updateBreakpoint(win: window.Window, widthPxArg?: number, heightPxArg?: number): void {
    try {
      const uiCtx = win.getUIContext();
      let widthPx = widthPxArg ?? 0;
      let heightPx = heightPxArg ?? 0;
      if (widthPx <= 0 || heightPx <= 0) {
        const props = win.getWindowProperties();
        widthPx = props.windowRect.width;
        heightPx = props.windowRect.height;
      }
      const widthVp = uiCtx.px2vp(widthPx);
      const heightVp = uiCtx.px2vp(heightPx);
      appController.store.windowWidthVp = widthVp;
      appController.store.windowHeightVp = heightVp;
      if (widthVp <= 320) {
        appController.store.breakPoint = 'xs';
      } else if (widthVp < 600) {
        appController.store.breakPoint = 'sm';
      } else if (widthVp < 840) {
        appController.store.breakPoint = 'md';
      } else {
        appController.store.breakPoint = 'lg';
      }
      // Require >= 720vp width + minimum height guard so 600vp splits and ultra-flat windows stay single-column
      const devType = deviceInfo.deviceType;
      const largeForm = devType === 'tablet' || devType === '2in1';
      appController.store.isWideSplit = widthVp >= 720 && (largeForm ? heightVp >= 420 : heightVp >= 500);
    } catch (_) {}
  }

  private syncSystemBarColors(win: window.Window, isDark: boolean): void {
    try {
      win.setWindowBackgroundColor(isDark ? '#000000' : '#F1F3F5');
      win.setWindowSystemBarProperties({
        statusBarContentColor: isDark ? '#FFFFFF' : '#191919',
        navigationBarContentColor: isDark ? '#FFFFFF' : '#191919',
        isStatusBarLightIcon: isDark,
      });
      const devType = deviceInfo.deviceType;
      if (devType === '2in1' || devType === 'tablet') {
        try {
          win.setDecorButtonStyle({
            colorMode: isDark
              ? ConfigurationConstant.ColorMode.COLOR_MODE_DARK
              : ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT,
          });
        } catch (_) {}
      }
    } catch (err) {
      hilog.debug(DOMAIN, TAG, 'syncSystemBarColors warn: %{public}s', JSON.stringify(err));
    }
  }

  onConfigurationUpdate(newConfig: Configuration): void {
    const isDark = newConfig.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
    appController.store.isDarkMode = isDark;
    if (this.mainWindow) {
      this.syncSystemBarColors(this.mainWindow, isDark);
    }
  }

  onForeground(): void {
    hilog.info(DOMAIN, TAG, 'EntryAbility onForeground');
    appController.onForeground();
  }

  onBackground(): void {
    hilog.info(DOMAIN, TAG, 'EntryAbility onBackground');
    appController.onBackground();
  }

  onDestroy(): void {
    hilog.info(DOMAIN, TAG, 'EntryAbility onDestroy');
    if (this.mainWindow) {
      try {
        if (this.onAvoidAreaChangeCb) {
          this.mainWindow.off('avoidAreaChange', this.onAvoidAreaChangeCb);
        }
      } catch (_) {}
      try {
        if (this.onWindowSizeChangeCb) {
          this.mainWindow.off('windowSizeChange', this.onWindowSizeChangeCb);
        }
      } catch (_) {}
      try {
        if (this.onTitleBtnRectChangeCb) {
          this.mainWindow.off('windowTitleButtonRectChange', this.onTitleBtnRectChangeCb);
        }
      } catch (_) {}
      try {
        if (this.onWindowStatusChangeCb) {
          this.mainWindow.off('windowStatusChange', this.onWindowStatusChangeCb);
        }
      } catch (_) {}
      try {
        if (this.onWindowWillCloseCb) {
          this.mainWindow.off('windowWillClose', this.onWindowWillCloseCb);
        }
      } catch (_) {}
      this.onAvoidAreaChangeCb = null;
      this.onWindowSizeChangeCb = null;
      this.onTitleBtnRectChangeCb = null;
      this.onWindowStatusChangeCb = null;
      this.onWindowWillCloseCb = null;
      this.mainWindow = null;
    }
    appController.setMainWindow(null);
    appController.setPrivacyAcceptedListener(null);
    appController.onDestroy();
  }
}
