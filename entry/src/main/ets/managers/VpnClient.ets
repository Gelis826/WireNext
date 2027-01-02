import { common, Want } from '@kit.AbilityKit';
import { vpnExtension } from '@kit.NetworkKit';
import { rpc } from '@kit.IPCKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { AsyncLock } from '../utils/AsyncLock';
import { RpcActionResult, VPN_RPC_DESCRIPTOR, VpnRpcCode } from '../utils/RpcProtocol';
import { createEmptyStats, PendingInteractionPayload, TunnelStatsPayload } from '../models/TunnelModels';

const DOMAIN: number = 0x2026;
const TAG: string = 'VpnClient';
const START_EXT_TIMEOUT_MS: number = 10000;

function withTimeout<T>(promise: Promise<T>, ms: number, message: string): Promise<T> {
  return new Promise<T>((resolve, reject) => {
    let done = false;
    const timer = setTimeout(() => {
      if (!done) {
        done = true;
        reject(new Error(message));
      }
    }, ms);
    promise.then((val: T) => {
      if (!done) {
        done = true;
        clearTimeout(timer);
        resolve(val);
      }
    }).catch((err: Error) => {
      if (!done) {
        done = true;
        clearTimeout(timer);
        reject(err);
      }
    });
  });
}

/**
 * Main-process RPC client for `VpnExtAbility`.
 * - Serializes connect/disconnect using AsyncLock (from FlClash-ohos).
 * - Automatically reconnects RPC when UI returns to foreground so live tunnel
 *   state/stats stay synchronized even after EntryAbility went background/recreated.
 * - Never sends PrivateKey or PresharedKey over Want or RPC (only `tunnelId`).
 */
export class VpnClient {
  private context: common.UIAbilityContext;
  private lock: AsyncLock = new AsyncLock();
  private connectionId: number = -1;
  private remote: rpc.RemoteObject | null = null;
  private onDisconnectCb: (() => void) | null = null;

  constructor(context: common.UIAbilityContext) {
    this.context = context;
  }

  setOnDisconnect(cb: (() => void) | null): void {
    this.onDisconnectCb = cb;
  }

  isBound(): boolean {
    return this.remote !== null;
  }

  private buildWant(): Want {
    return {
      bundleName: this.context.applicationInfo.name,
      abilityName: 'VpnExtAbility',
    };
  }

  async ensureConnected(startExtension: boolean): Promise<rpc.RemoteObject> {
    const release = await this.lock.acquire();
    try {
      if (this.remote !== null) {
        const alive = await this.pingInternal(this.remote);
        if (alive) {
          return this.remote;
        }
        this.remote = null;
        this.connectionId = -1;
      }

      const want = this.buildWant();
      if (startExtension) {
        hilog.info(DOMAIN, TAG, 'Calling startVpnExtensionAbility...');
        try {
          await withTimeout(
            vpnExtension.startVpnExtensionAbility(want),
            START_EXT_TIMEOUT_MS,
            '系统 VPN 授权未响应，请确认设备支持 VPN 授权弹窗'
          );
          hilog.info(DOMAIN, TAG, 'Started VpnExtAbility');
        } catch (startErr) {
          const msg = startErr instanceof Error ? startErr.message : JSON.stringify(startErr);
          hilog.warn(DOMAIN, TAG, 'startVpnExtensionAbility err: %{public}s', msg);
          throw new Error(msg);
        }
      }

      hilog.info(DOMAIN, TAG, 'Calling connectServiceExtensionAbility...');
      const remoteObj = await withTimeout(
        this.bindExtension(want),
        START_EXT_TIMEOUT_MS,
        '连接 VPN 后台服务超时'
      );
      this.remote = remoteObj;
      return remoteObj;
    } finally {
      release();
    }
  }

  private bindExtension(want: Want): Promise<rpc.RemoteObject> {
    return new Promise<rpc.RemoteObject>((resolve, reject) => {
      let settled = false;
      const options: common.ConnectOptions = {
        onConnect: (_elementName, proxy: rpc.IRemoteObject) => {
          if (!settled) {
            settled = true;
            hilog.info(DOMAIN, TAG, 'RPC connected to VpnExtAbility');
            resolve(proxy as rpc.RemoteObject);
          }
        },
        onDisconnect: () => {
          hilog.warn(DOMAIN, TAG, 'RPC disconnected from VpnExtAbility');
          this.remote = null;
          this.connectionId = -1;
          if (this.onDisconnectCb) {
            this.onDisconnectCb();
          }
        },
        onFailed: (code: number) => {
          if (!settled) {
            settled = true;
            hilog.error(DOMAIN, TAG, 'RPC connect failed code=%{public}d', code);
            if (code === 16000002) {
              reject(new Error('请在系统弹窗中允许 WireNext 创建 VPN 连接'));
            } else {
              reject(new Error(`无法连接 VPN 服务（错误码 ${code}）`));
            }
          }
        },
      };
      try {
        this.connectionId = this.context.connectServiceExtensionAbility(want, options);
      } catch (err) {
        if (!settled) {
          settled = true;
          reject(err instanceof Error ? err : new Error(JSON.stringify(err)));
        }
      }
    });
  }

  async unbindOnly(): Promise<void> {
    const release = await this.lock.acquire();
    try {
      if (this.connectionId >= 0) {
        const id = this.connectionId;
        this.connectionId = -1;
        this.remote = null;
        try {
          await this.context.disconnectServiceExtensionAbility(id);
        } catch (err) {
          hilog.warn(DOMAIN, TAG, 'disconnectServiceExtensionAbility warn: %{public}s', JSON.stringify(err));
        }
      }
    } finally {
      release();
    }
  }

  private async pingInternal(proxy: rpc.RemoteObject): Promise<boolean> {
    const data = rpc.MessageSequence.create();
    const reply = rpc.MessageSequence.create();
    const option = new rpc.MessageOption();
    option.setAsync(false);
    try {
      data.writeInterfaceToken(VPN_RPC_DESCRIPTOR);
      const res = await proxy.sendMessageRequest(VpnRpcCode.PING, data, reply, option);
      if (res.errCode !== 0) {
        return false;
      }
      return res.reply.readInt() === 1;
    } catch (_) {
      return false;
    } finally {
      data.reclaim();
      reply.reclaim();
    }
  }

  async startTunnel(tunnelId: string): Promise<RpcActionResult> {
    hilog.info(DOMAIN, TAG, 'startTunnel calling ensureConnected...');
    const proxy = await this.ensureConnected(true);
    hilog.info(DOMAIN, TAG, 'startTunnel ensureConnected ok, sending RPC');
    const data = rpc.MessageSequence.create();
    const reply = rpc.MessageSequence.create();
    const option = new rpc.MessageOption();
    option.setAsync(false);
    try {
      data.writeInterfaceToken(VPN_RPC_DESCRIPTOR);
      // Security: ONLY pass tunnelId — VpnExtAbility reads & decrypts secrets locally via HUKS
      data.writeString(tunnelId);
      const res = await proxy.sendMessageRequest(VpnRpcCode.START_TUNNEL, data, reply, option);
      if (res.errCode !== 0) {
        return { ok: false, error: `RPC 请求失败 (${res.errCode})` };
      }
      const raw = res.reply.readString();
      return JSON.parse(raw) as RpcActionResult;
    } catch (err) {
      return { ok: false, error: err instanceof Error ? err.message : JSON.stringify(err) };
    } finally {
      data.reclaim();
      reply.reclaim();
    }
  }

  async stopTunnel(): Promise<RpcActionResult> {
    let proxy: rpc.RemoteObject;
    try {
      proxy = await this.ensureConnected(false);
    } catch (_) {
      return { ok: true, error: '' };
    }
    const data = rpc.MessageSequence.create();
    const reply = rpc.MessageSequence.create();
    const option = new rpc.MessageOption();
    option.setAsync(false);
    try {
      data.writeInterfaceToken(VPN_RPC_DESCRIPTOR);
      const res = await proxy.sendMessageRequest(VpnRpcCode.STOP_TUNNEL, data, reply, option);
      if (res.errCode !== 0) {
        return { ok: false, error: `停止 RPC 失败 (${res.errCode})` };
      }
      const raw = res.reply.readString();
      return JSON.parse(raw) as RpcActionResult;
    } catch (err) {
      return { ok: false, error: err instanceof Error ? err.message : JSON.stringify(err) };
    } finally {
      data.reclaim();
      reply.reclaim();
    }
  }

  async triggerReconnect(): Promise<RpcActionResult> {
    let proxy: rpc.RemoteObject;
    try {
      proxy = await this.ensureConnected(false);
    } catch (_) {
      return { ok: false, error: 'VPN 服务未运行' };
    }
    const data = rpc.MessageSequence.create();
    const reply = rpc.MessageSequence.create();
    const option = new rpc.MessageOption();
    option.setAsync(false);
    try {
      data.writeInterfaceToken(VPN_RPC_DESCRIPTOR);
      const res = await proxy.sendMessageRequest(VpnRpcCode.TRIGGER_RECONNECT, data, reply, option);
      if (res.errCode !== 0) {
        return { ok: false, error: `重连 RPC 失败 (${res.errCode})` };
      }
      return JSON.parse(res.reply.readString()) as RpcActionResult;
    } catch (err) {
      return { ok: false, error: err instanceof Error ? err.message : JSON.stringify(err) };
    } finally {
      data.reclaim();
      reply.reclaim();
    }
  }

  async getStats(tryReconnect: boolean = false): Promise<TunnelStatsPayload | null> {
    let proxy = this.remote;
    if (proxy === null) {
      if (!tryReconnect) {
        return null;
      }
      try {
        proxy = await this.ensureConnected(false);
      } catch (_) {
        return null;
      }
    }
    const data = rpc.MessageSequence.create();
    const reply = rpc.MessageSequence.create();
    const option = new rpc.MessageOption();
    option.setAsync(false);
    try {
      data.writeInterfaceToken(VPN_RPC_DESCRIPTOR);
      const res = await proxy.sendMessageRequest(VpnRpcCode.GET_STATS, data, reply, option);
      if (res.errCode !== 0) {
        return createEmptyStats();
      }
      const raw = res.reply.readString();
      return JSON.parse(raw) as TunnelStatsPayload;
    } catch (_) {
      this.remote = null;
      return null;
    } finally {
      data.reclaim();
      reply.reclaim();
    }
  }

  async getPendingInteraction(): Promise<PendingInteractionPayload | null> {
    const proxy = this.remote;
    if (proxy === null) {
      return null;
    }
    const data = rpc.MessageSequence.create();
    const reply = rpc.MessageSequence.create();
    const option = new rpc.MessageOption();
    option.setAsync(false);
    try {
      data.writeInterfaceToken(VPN_RPC_DESCRIPTOR);
      const res = await proxy.sendMessageRequest(VpnRpcCode.GET_PENDING_INTERACTION, data, reply, option);
      if (res.errCode !== 0) {
        return null;
      }
      return JSON.parse(res.reply.readString()) as PendingInteractionPayload;
    } catch (_) {
      return null;
    } finally {
      data.reclaim();
      reply.reclaim();
    }
  }

  async submitAuthResponse(responseJson: string, sessionGen: number = 0, challengeId: number = 0): Promise<RpcActionResult> {
    let proxy: rpc.RemoteObject;
    try {
      proxy = await this.ensureConnected(false);
    } catch (_) {
      return { ok: false, error: 'VPN 服务未运行' };
    }
    const data = rpc.MessageSequence.create();
    const reply = rpc.MessageSequence.create();
    const option = new rpc.MessageOption();
    option.setAsync(false);
    try {
      data.writeInterfaceToken(VPN_RPC_DESCRIPTOR);
      data.writeString(responseJson);
      data.writeInt(sessionGen);
      data.writeInt(challengeId);
      const res = await proxy.sendMessageRequest(VpnRpcCode.SUBMIT_AUTH_RESPONSE, data, reply, option);
      if (res.errCode !== 0) {
        return { ok: false, error: `提交认证响应失败 (${res.errCode})` };
      }
      return JSON.parse(res.reply.readString()) as RpcActionResult;
    } catch (err) {
      return { ok: false, error: err instanceof Error ? err.message : JSON.stringify(err) };
    } finally {
      data.reclaim();
      reply.reclaim();
    }
  }

  async confirmServerCert(sha256: string, trust: boolean, sessionGen: number = 0, challengeId: number = 0): Promise<RpcActionResult> {
    let proxy: rpc.RemoteObject;
    try {
      proxy = await this.ensureConnected(false);
    } catch (_) {
      return { ok: false, error: 'VPN 服务未运行' };
    }
    const data = rpc.MessageSequence.create();
    const reply = rpc.MessageSequence.create();
    const option = new rpc.MessageOption();
    option.setAsync(false);
    try {
      data.writeInterfaceToken(VPN_RPC_DESCRIPTOR);
      data.writeString(sha256);
      data.writeInt(trust ? 1 : 0);
      data.writeInt(sessionGen);
      data.writeInt(challengeId);
      const res = await proxy.sendMessageRequest(VpnRpcCode.CONFIRM_SERVER_CERT, data, reply, option);
      if (res.errCode !== 0) {
        return { ok: false, error: `确认证书指纹失败 (${res.errCode})` };
      }
      return JSON.parse(res.reply.readString()) as RpcActionResult;
    } catch (err) {
      return { ok: false, error: err instanceof Error ? err.message : JSON.stringify(err) };
    } finally {
      data.reclaim();
      reply.reclaim();
    }
  }
}
