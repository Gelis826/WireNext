import { common } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { formBindingData, formProvider } from '@kit.FormKit';
import { util } from '@kit.ArkTS';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { formatRate, getStateLabel, TunnelState } from '../models/TunnelModels';

const DOMAIN: number = 0x2026;
const TAG: string = 'FormSync';
const FORM_IDS_FILE: string = 'form_ids.json';
const WIDGET_STATE_FILE: string = 'widget_state.json';

export interface WgLinkWidgetData {
  tunnelId: string;
  tunnelName: string;
  state: number;
  stateLabel: string;
  endpoint: string;
  address: string;
  rxRate: string;
  txRate: string;
  dimension: string;
  hasTunnel: boolean;
}

interface StoredFormMeta {
  formId: string;
  dimension: string;
}

export function createEmptyWidgetData(dimension: string): WgLinkWidgetData {
  return {
    tunnelId: '',
    tunnelName: '未选择隧道',
    state: TunnelState.DISCONNECTED,
    stateLabel: '未连接',
    endpoint: '',
    address: '',
    rxRate: '0 B/s',
    txRate: '0 B/s',
    dimension: dimension,
    hasTunnel: false,
  };
}

async function atomicWrite(path: string, content: string): Promise<void> {
  const bytes = util.TextEncoder.create().encodeInto(content);
  const tmp = `${path}.tmp`;
  const file = await fs.open(tmp, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
  try {
    await fs.write(file.fd, bytes.buffer as ArrayBuffer, { offset: bytes.byteOffset, length: bytes.byteLength });
    await fs.fsync(file.fd);
  } finally {
    await fs.close(file);
  }
  await fs.rename(tmp, path);
}

async function readJsonFile(path: string): Promise<string | null> {
  try {
    const exists = await fs.access(path);
    if (!exists) {
      return null;
    }
    const st = await fs.stat(path);
    if (st.size <= 0) {
      return null;
    }
    const buf = new ArrayBuffer(st.size);
    const file = await fs.open(path, fs.OpenMode.READ_ONLY);
    try {
      await fs.read(file.fd, buf, { offset: 0, length: st.size });
    } finally {
      await fs.close(file);
    }
    return util.TextDecoder.create('utf-8').decodeToString(new Uint8Array(buf));
  } catch (_) {
    return null;
  }
}

export class FormSyncHelper {
  private static idsPath(ctx: common.Context): string {
    return `${ctx.getApplicationContext().filesDir}/${FORM_IDS_FILE}`;
  }

  private static statePath(ctx: common.Context): string {
    return `${ctx.getApplicationContext().filesDir}/${WIDGET_STATE_FILE}`;
  }

  private static async readForms(ctx: common.Context): Promise<StoredFormMeta[]> {
    const raw = await readJsonFile(FormSyncHelper.idsPath(ctx));
    if (!raw) {
      return [];
    }
    try {
      const parsed = JSON.parse(raw) as StoredFormMeta[];
      return Array.isArray(parsed) ? parsed : [];
    } catch (_) {
      return [];
    }
  }

  static async saveForm(ctx: common.Context, formId: string, dimension: string): Promise<void> {
    if (!formId) {
      return;
    }
    const list = await FormSyncHelper.readForms(ctx);
    const next = list.filter((it) => it.formId !== formId);
    next.push({ formId: formId, dimension: dimension });
    await atomicWrite(FormSyncHelper.idsPath(ctx), JSON.stringify(next));
  }

  static async removeForm(ctx: common.Context, formId: string): Promise<void> {
    const list = await FormSyncHelper.readForms(ctx);
    const next = list.filter((it) => it.formId !== formId);
    await atomicWrite(FormSyncHelper.idsPath(ctx), JSON.stringify(next));
  }

  static async getDimension(ctx: common.Context, formId: string): Promise<string> {
    const list = await FormSyncHelper.readForms(ctx);
    const found = list.find((it) => it.formId === formId);
    return found?.dimension ?? '2*2';
  }

  static async loadSnapshot(ctx: common.Context, dimension: string): Promise<WgLinkWidgetData> {
    const raw = await readJsonFile(FormSyncHelper.statePath(ctx));
    if (!raw) {
      return createEmptyWidgetData(dimension);
    }
    try {
      const data = JSON.parse(raw) as WgLinkWidgetData;
      data.dimension = dimension;
      return data;
    } catch (_) {
      return createEmptyWidgetData(dimension);
    }
  }

  static async publishState(
    ctx: common.Context,
    tunnelId: string,
    tunnelName: string,
    state: number,
    endpoint: string,
    address: string,
    rxRateBps: number,
    txRateBps: number
  ): Promise<void> {
    const payload: WgLinkWidgetData = {
      tunnelId: tunnelId,
      tunnelName: tunnelName || '未选择隧道',
      state: state,
      stateLabel: getStateLabel(state),
      endpoint: endpoint,
      address: address,
      rxRate: formatRate(rxRateBps),
      txRate: formatRate(txRateBps),
      dimension: '2*2',
      hasTunnel: tunnelId.length > 0,
    };
    try {
      await atomicWrite(FormSyncHelper.statePath(ctx), JSON.stringify(payload));
    } catch (err) {
      hilog.debug(DOMAIN, TAG, 'persist widget state skipped: %{public}s', JSON.stringify(err));
    }

    const forms = await FormSyncHelper.readForms(ctx);
    for (const item of forms) {
      const dimPayload: WgLinkWidgetData = {
        tunnelId: payload.tunnelId,
        tunnelName: payload.tunnelName,
        state: payload.state,
        stateLabel: payload.stateLabel,
        endpoint: payload.endpoint,
        address: payload.address,
        rxRate: payload.rxRate,
        txRate: payload.txRate,
        dimension: item.dimension,
        hasTunnel: payload.hasTunnel,
      };
      try {
        await formProvider.updateForm(item.formId, formBindingData.createFormBindingData(dimPayload));
      } catch (err) {
        hilog.debug(DOMAIN, TAG, 'updateForm skipped id=%{public}s err=%{public}s',
          item.formId, JSON.stringify(err));
      }
    }
  }
}
