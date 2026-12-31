import { AbilityConstant, Configuration, ConfigurationConstant, UIAbility, Want } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { deviceInfo } from '@kit.BasicServicesKit';
import { hiAppEvent, hilog } from '@kit.PerformanceAnalysisKit';
import { appController } from '../managers/AppController';
import { diagLogs } from '../utils/LogBuffer';

const DOMAIN: number = 0x2026;
const TAG: string = 'EntryAbility';

export default class EntryAbility extends UIAbility {
  private mainWindow: window.Window | null = null;
  private killWatcherRegistered: boolean = false;

  onCreate(want: Want, _launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(DOMAIN, TAG, 'EntryAbility onCreate');
    diagLogs.add('I', TAG, 'EntryAbility onCreate');
    appController.init(this.context);
    appController.setPrivacyAcceptedListener(() => {
      this.registerKillWatcher();
    });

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

  private captureIncomingWant(want: Want | undefined): void {
    if (!want) {
      return;
    }
    const params = want.parameters;
    if (params) {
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
      this.updateAvoidAreas(win);
      this.updateBreakpoint(win);
      win.on('avoidAreaChange', () => {
        this.updateAvoidAreas(win);
      });
      win.on('windowSizeChange', () => {
        this.updateBreakpoint(win);
      });
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'setupImmersiveWindow warn: %{public}s', JSON.stringify(err));
    }
  }

  private updateAvoidAreas(win: window.Window): void {
    try {
      const uiCtx = win.getUIContext();
      const sysArea = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
      const navArea = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR);
      appController.store.topInsetVp = uiCtx.px2vp(sysArea.topRect.height);
      appController.store.bottomInsetVp = uiCtx.px2vp(navArea.bottomRect.height);
    } catch (_) {}
  }

  private updateBreakpoint(win: window.Window): void {
    try {
      const props = win.getWindowProperties();
      const uiCtx = win.getUIContext();
      const widthVp = uiCtx.px2vp(props.windowRect.width);
      const heightVp = uiCtx.px2vp(props.windowRect.height);
      if (widthVp <= 320) {
        appController.store.breakPoint = 'xs';
      } else if (widthVp < 600) {
        appController.store.breakPoint = 'sm';
      } else if (widthVp < 840) {
        appController.store.breakPoint = 'md';
      } else {
        appController.store.breakPoint = 'lg';
      }
      // Guard against landscape phone trap: require tablet/2in1 OR tall enough viewport (>=500vp)
      const devType = deviceInfo.deviceType;
      const largeForm = devType === 'tablet' || devType === '2in1';
      appController.store.isWideSplit = widthVp >= 600 && (largeForm || heightVp >= 500);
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
    appController.setPrivacyAcceptedListener(null);
    appController.onDestroy();
  }
}
