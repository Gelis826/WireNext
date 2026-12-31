import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { PRIVACY_POLICY_VERSION } from '../constants/AppBrandConfig';

const DOMAIN: number = 0x2026;
const TAG: string = 'ConsentStore';
const PREFS_NAME: string = 'wirenext_consent';
const KEY_ACCEPTED_VERSION: string = 'accepted_policy_version';
const KEY_ACCEPTED_AT: string = 'accepted_at_ms';

/**
 * Minimal pre-first-frame Preferences hydration for privacy consent gate.
 * Stores only the accepted policy version string and timestamp (zero user secrets).
 */
export class ConsentStore {
  private prefs: preferences.Preferences | null = null;

  hydrate(context: common.Context): boolean {
    try {
      this.prefs = preferences.getPreferencesSync(context.getApplicationContext(), { name: PREFS_NAME });
      const savedVersion = this.prefs.getSync(KEY_ACCEPTED_VERSION, '') as string;
      return savedVersion === PRIVACY_POLICY_VERSION;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'hydrate consent failed: %{public}s', JSON.stringify(err));
      return false;
    }
  }

  async markAccepted(context: common.Context): Promise<void> {
    try {
      if (!this.prefs) {
        this.prefs = await preferences.getPreferences(context.getApplicationContext(), { name: PREFS_NAME });
      }
      await this.prefs.put(KEY_ACCEPTED_VERSION, PRIVACY_POLICY_VERSION);
      await this.prefs.put(KEY_ACCEPTED_AT, Date.now());
      await this.prefs.flush();
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'persist consent failed: %{public}s', JSON.stringify(err));
    }
  }
}

export const consentStore: ConsentStore = new ConsentStore();
