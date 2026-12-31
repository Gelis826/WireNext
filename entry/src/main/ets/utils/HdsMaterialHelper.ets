import { hdsMaterial } from '@kit.UIDesignKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN: number = 0x2026;
const TAG: string = 'HdsMat';

let cachedSupport: boolean | null = null;

/**
 * Capability-gated check for HarmonyOS HDS immersive system materials (API 20+/26+).
 * Never throws on lower APIs, emulators, or devices lacking immersive glass support.
 */
export function supportsImmersiveMaterial(): boolean {
  if (cachedSupport !== null) {
    return cachedSupport;
  }
  try {
    if (typeof hdsMaterial?.getSystemMaterialTypes === 'function') {
      const types = hdsMaterial.getSystemMaterialTypes();
      cachedSupport = Array.isArray(types) && types.length > 0;
      hilog.info(DOMAIN, TAG, 'HDS immersive material supported=%{public}s count=%{public}d',
        String(cachedSupport), Array.isArray(types) ? types.length : 0);
      return cachedSupport;
    }
  } catch (err) {
    hilog.debug(DOMAIN, TAG, 'hdsMaterial check unavailable: %{public}s', JSON.stringify(err));
  }
  cachedSupport = false;
  return false;
}
