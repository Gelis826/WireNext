import { VpnExtensionAbility, vpnExtension, connection } from '@kit.NetworkKit';
import { Want } from '@kit.AbilityKit';
import { rpc } from '@kit.IPCKit';
import { process } from '@kit.ArkTS';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import AbilityConstant from '@ohos.app.ability.AbilityConstant';
import wg from 'libwg.so';
import { fileIo as fs } from '@kit.CoreFileKit';
import {
  BasicNativeResponse,
  ConfigSummary,
  createEmptyStats,
  normalizeProtocol,
  OcAuthChallengePayload,
  OcCertConfirmPayload,
  OcCredentialsPayload,
  OvpnCredentialsPayload,
  ParseConfigResponse,
  PendingInteractionPayload,
  PendingTunSpec,
  PrepareSessionResponse,
  PrepareTunnelResponse,
  ResolvedEndpoint,
  TunnelProtocol,
  TunnelState,
  TunnelStatsPayload,
} from '../models/TunnelModels';
import { ProfileRepository } from '../storage/ProfileRepository';
import { SecretVault } from '../storage/SecretVault';
import { AsyncLock } from '../utils/AsyncLock';
import { RpcActionResult, VPN_RPC_DESCRIPTOR, VpnRpcCode } from '../utils/RpcProtocol';

const DOMAIN: number = 0x2026;
const TAG: string = 'WgVpnExt';
const DEFAULT_MTU: number = 1420;
const NET_CHANGE_DEBOUNCE_MS: number = 1800;
const NET_WATCH_STARTUP_GRACE_MS: number = 1500;

interface ParsedNetAddr {
  ip: string;
  prefix: number;
  family: number;
}

interface PhysicalIfaceHint {
  name: string;
  mtu: number;
  addrs: string[];
  gateway?: string;
}

interface PhysicalNetHint {
  netId: number;
  iface: PhysicalIfaceHint | null;
}

interface TailscaleSessionOptions {
  physicalNetId: number;
  processProtected: boolean;
  stateJson: string;
  physicalIface?: PhysicalIfaceHint;
}

class VpnServiceStub extends rpc.RemoteObject {
  private owner: VpnExtAbility;
  private selfUid: number;

  constructor(owner: VpnExtAbility) {
    super(VPN_RPC_DESCRIPTOR);
    this.owner = owner;
    this.selfUid = process.uid;
  }

  private verifyCaller(data: rpc.MessageSequence): boolean {
    const callingUid = rpc.IPCSkeleton.getCallingUid();
    if (callingUid !== this.selfUid) {
      hilog.error(DOMAIN, TAG, 'Rejected RPC from unauthorized uid=%{public}d (expected %{public}d)',
        callingUid, this.selfUid);
      return false;
    }
    try {
      const token = data.readInterfaceToken();
      if (token !== VPN_RPC_DESCRIPTOR) {
        hilog.error(DOMAIN, TAG, 'Rejected RPC with invalid interface token');
        return false;
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  onRemoteMessageRequest(
    code: number,
    data: rpc.MessageSequence,
    reply: rpc.MessageSequence,
    _option: rpc.MessageOption
  ): boolean | Promise<boolean> {
    if (!this.verifyCaller(data)) {
      return false;
    }
    if (code === VpnRpcCode.PING) {
      reply.writeInt(1);
      return true;
    }
    if (code === VpnRpcCode.GET_STATS) {
      reply.writeString(JSON.stringify(this.owner.getStatsSnapshot()));
      return true;
    }
    if (code === VpnRpcCode.START_TUNNEL) {
      const tunnelId = data.readString();
      return this.owner.startByTunnelId(tunnelId).then((res: RpcActionResult) => {
        reply.writeString(JSON.stringify(res));
        return true;
      });
    }
    if (code === VpnRpcCode.STOP_TUNNEL) {
      return this.owner.stopActiveTunnel().then((res: RpcActionResult) => {
        reply.writeString(JSON.stringify(res));
        return true;
      });
    }
    if (code === VpnRpcCode.TRIGGER_RECONNECT) {
      return this.owner.recoverNetwork('manual').then((res: RpcActionResult) => {
        reply.writeString(JSON.stringify(res));
        return true;
      });
    }
    if (code === VpnRpcCode.GET_PENDING_INTERACTION) {
      reply.writeString(JSON.stringify(this.owner.getPendingInteraction()));
      return true;
    }
    if (code === VpnRpcCode.SUBMIT_AUTH_RESPONSE) {
      const responseJson = data.readString();
      const sessionGen = data.readInt();
      const challengeId = data.readInt();
      reply.writeString(JSON.stringify(this.owner.submitAuthResponse(responseJson, sessionGen, challengeId)));
      return true;
    }
    if (code === VpnRpcCode.CONFIRM_SERVER_CERT) {
      const sha256 = data.readString();
      const trust = data.readInt() === 1;
      const sessionGen = data.readInt();
      const challengeId = data.readInt();
      reply.writeString(JSON.stringify(this.owner.confirmServerCert(sha256, trust, sessionGen, challengeId)));
      return true;
    }
    return false;
  }
}

export default class VpnExtAbility extends VpnExtensionAbility {
  private stub: VpnServiceStub | null = null;
  private vpnConnection: vpnExtension.VpnConnection | null = null;
  private lock: AsyncLock = new AsyncLock();
  private nativeHandle: number = 0;
  private activeProtocol: TunnelProtocol = 'wireguard';
  private activeTunnelId: string = '';
  private activeSummary: ConfigSummary | null = null;
  private lastResolvedKey: string = '';
  private netConn: connection.NetConnection | null = null;
  private lastNetEventAt: number = 0;
  private watchStartedAt: number = 0;
  private netBearers: Map<number, number[]> = new Map<number, number[]>();
  private lastError: string = '';
  private lastDiagNote: string = '';
  private lastTunSummary: string = '';
  private downgradeNote: string = '';
  private lastGoodSpec: PendingTunSpec | null = null;
  private processProtected: boolean = false;
  private netDebounceTimer: number = -1;
  private pendingNetReason: string = '';
  private netLostWaiting: boolean = false;
  private selfCleanupInFlight: boolean = false;
  private currentState: number = TunnelState.DISCONNECTED;
  private recovering: boolean = false;
  private dynamicTunLock: AsyncLock = new AsyncLock();
  private hasCreatedDynamicTun: boolean = false;
  private sessionGen: number = 0;
  private tunOwnerGen: number = 0;
  private pendingInteraction: PendingInteractionPayload = { kind: 'none', tunnelId: '', sessionGen: 0, challengeId: 0 };
  private localChallengeSeq: number = 0;
  private tempCertFiles: string[] = [];
  private statePersistChains: Map<string, Promise<void>> = new Map<string, Promise<void>>();
  private lastPersistedSeq: Map<string, number> = new Map<string, number>();

  private isLiveState(state: number): boolean {
    return (
      state === TunnelState.PREPARING ||
      state === TunnelState.CONNECTING ||
      state === TunnelState.CONNECTED ||
      state === TunnelState.RECONNECTING
    );
  }

  onCreate(_want: Want): void {
    hilog.info(DOMAIN, TAG, 'VpnExtAbility created (wg=%{public}s)', wg.getVersion());
    this.vpnConnection = vpnExtension.createVpnConnection(this.context);
  }

  onConnect(_want: Want): rpc.RemoteObject {
    if (!this.stub) {
      this.stub = new VpnServiceStub(this);
    }
    hilog.info(DOMAIN, TAG, 'RPC client bound to VpnExtAbility');
    return this.stub;
  }

  onDisconnect(_want: Want): void {
    // CRITICAL: Keep tunnel alive when UI disconnects or moves to background!
    hilog.info(DOMAIN, TAG, 'RPC client unbound (tunnel stays alive: handle=%{public}d)', this.nativeHandle);
  }

  onMemoryLevel(level: AbilityConstant.MemoryLevel): void {
    hilog.warn(DOMAIN, TAG, 'onMemoryLevel=%{public}d', level);
    if (this.activeProtocol === 'tailscale') {
      try {
        wg.trimEngineMemory('tailscale');
      } catch (_) {}
    }
  }

  onDestroy(): void {
    hilog.info(DOMAIN, TAG, 'VpnExtAbility destroying');
    // Synchronously detach network watcher & clear debounce timer first.
    this.unwatchNetwork();
    this.sessionGen += 1;
    const handle = this.nativeHandle;
    const protocol = this.activeProtocol;
    if (handle > 0) {
      this.currentState = TunnelState.STOPPING;
      if (protocol === 'wireguard') {
        wg.stopTunnel(handle).catch(() => {});
      } else {
        wg.stopSession(handle).catch(() => {});
      }
      this.nativeHandle = 0;
    }
    this.stopActiveTunnel().catch(() => {});
  }

  getStatsSnapshot(): TunnelStatsPayload {
    if (this.nativeHandle <= 0) {
      const empty = createEmptyStats(this.activeTunnelId);
      empty.state = this.currentState;
      empty.errorMessage = this.lastError;
      if (this.lastDiagNote) {
        empty.diagNote = this.lastDiagNote;
      }
      return empty;
    }
    try {
      const raw = this.activeProtocol === 'wireguard'
        ? wg.getStats(this.nativeHandle)
        : wg.getSessionStats(this.nativeHandle);
      const snap = JSON.parse(raw) as TunnelStatsPayload;
      snap.activeTunnelId = this.activeTunnelId;
      this.currentState = snap.state;
      const mergedDiag = [this.downgradeNote, this.lastTunSummary, snap.diagNote ? this.sanitizeErrorForLog(snap.diagNote) : '']
        .filter((part) => part.length > 0)
        .join('; ');
      if (mergedDiag) {
        this.lastDiagNote = mergedDiag;
        snap.diagNote = mergedDiag;
      } else if (this.lastDiagNote) {
        snap.diagNote = this.lastDiagNote;
      }
      if (snap.errorMessage) {
        this.lastError = this.sanitizeErrorForLog(snap.errorMessage);
        snap.errorMessage = this.lastError;
      } else if (this.lastError && (snap.state === TunnelState.FAILED || snap.state === TunnelState.DISCONNECTED || snap.state === TunnelState.STOPPING)) {
        snap.errorMessage = this.lastError;
      }
      return snap;
    } catch (err) {
      const empty = createEmptyStats(this.activeTunnelId);
      empty.state = this.currentState;
      empty.errorMessage = err instanceof Error ? err.message : '';
      return empty;
    }
  }

  async startByTunnelId(tunnelId: string): Promise<RpcActionResult> {
    const release = await this.lock.acquire();
    try {
      if (!tunnelId || tunnelId.trim().length === 0) {
        return { ok: false, error: '未指定隧道 ID' };
      }
      if (this.nativeHandle > 0 && this.activeTunnelId === tunnelId) {
        // Refresh native state before deciding idempotent reuse (P1 #2).
        const snap = this.getStatsSnapshot();
        if (this.isLiveState(snap.state)) {
          return { ok: true, error: '' };
        }
        await this.teardownLocked(false);
      } else if (this.nativeHandle > 0) {
        await this.teardownLocked(false);
      }
      await this.bringUpLocked(tunnelId);
      return { ok: true, error: '' };
    } catch (err) {
      const msg = this.sanitizeErrorForLog(this.formatErrorMessage(err));
      hilog.error(DOMAIN, TAG, 'startByTunnelId failed: %{public}s', msg);
      this.lastError = msg;
      this.currentState = TunnelState.FAILED;
      await this.teardownLocked(true);
      return { ok: false, error: msg };
    } finally {
      release();
    }
  }

  getPendingInteraction(): PendingInteractionPayload {
    return this.pendingInteraction;
  }

  submitAuthResponse(responseJson: string, sessionGen: number, challengeId: number): RpcActionResult {
    if (this.nativeHandle <= 0 || sessionGen <= 0 || sessionGen !== this.sessionGen) {
      return { ok: false, error: '认证会话已过期或已切换' };
    }
    if (this.pendingInteraction.kind !== 'auth_challenge' ||
      challengeId <= 0 || challengeId !== (this.pendingInteraction.challengeId ?? 0)) {
      return { ok: false, error: '认证请求已失效' };
    }
    let scopedJson = responseJson;
    try {
      const obj = JSON.parse(responseJson || '{}') as Record<string, Object>;
      obj['challengeId'] = challengeId;
      scopedJson = JSON.stringify(obj);
    } catch (_) {
      return { ok: false, error: '认证响应格式无效' };
    }
    const rc = wg.submitSessionAuthResponse(this.nativeHandle, scopedJson);
    if (rc === 0) {
      this.pendingInteraction = { kind: 'none', tunnelId: '', sessionGen: this.sessionGen, challengeId: 0 };
      return { ok: true, error: '' };
    }
    return { ok: false, error: `提交认证响应失败（code=${rc}）` };
  }

  confirmServerCert(sha256: string, trust: boolean, sessionGen: number, challengeId: number): RpcActionResult {
    if (this.nativeHandle <= 0 || sessionGen <= 0 || sessionGen !== this.sessionGen) {
      return { ok: false, error: '证书确认会话已过期或已切换' };
    }
    const expectedHash = this.pendingInteraction.certConfirm?.sha256 ?? '';
    // Case-sensitive compare: Base64 pin-sha256 fingerprints are case-sensitive.
    if (this.pendingInteraction.kind !== 'cert_confirm' ||
      challengeId <= 0 || challengeId !== (this.pendingInteraction.challengeId ?? 0) ||
      !expectedHash || sha256 !== expectedHash) {
      return { ok: false, error: '证书确认已失效或指纹不匹配' };
    }
    const scoped = `${challengeId}|${expectedHash}`;
    const rc = wg.confirmSessionServerCert(this.nativeHandle, scoped, trust);
    if (rc === 0) {
      this.pendingInteraction = { kind: 'none', tunnelId: '', sessionGen: this.sessionGen, challengeId: 0 };
      if (trust && this.activeProtocol === 'openconnect' && this.activeTunnelId) {
        // Single-point persistence ONLY after native challengeId + SHA-256 verification succeeds
        const appFilesDir = this.context.getApplicationContext().filesDir;
        const repo = new ProfileRepository(appFilesDir);
        repo.updateOpenConnectTrustedCert(this.activeTunnelId, expectedHash).catch(() => {});
      }
      return { ok: true, error: '' };
    }
    return { ok: false, error: `确认证书失败（code=${rc}）` };
  }

  private formatErrorMessage(err: Object | Error | null | undefined): string {
    if (err instanceof Error) {
      const be = err as BusinessError;
      if (typeof be.code === 'number' && be.code !== 0) {
        return `code=${be.code} ${err.message}`;
      }
      return err.message;
    }
    if (err && typeof err === 'object') {
      const be = err as BusinessError;
      if (typeof be.code === 'number' || typeof be.message === 'string') {
        return `code=${be.code ?? -1} ${be.message ?? ''}`.trim();
      }
    }
    try {
      return JSON.stringify(err);
    } catch (_) {
      return String(err);
    }
  }

  private sanitizeErrorForLog(raw: string): string {
    let s = raw;
    const lower = s.toLowerCase();
    if (lower.includes('network_secret') || lower.includes('toml parse error')) {
      return '配置参数无效（详情已脱敏）';
    }
    s = s.replace(/\b(set-cookie|cookie|proxy-authorization|authorization|x-cstp-[a-z0-9-]+)\s*:[^\r\n]*/gi, '$1: [REDACTED]');
    s = s.replace(/tskey-[a-z0-9_-]+/gi, 'tskey-***');
    s = s.replace(/(nodekey|privkey|mkey|discokey):[a-z0-9+/=_-]+/gi, '$1:***');
    s = s.replace(/bearer\s+[a-z0-9._~+/=-]+/gi, 'Bearer ***');
    s = s.replace(/\b(authkey|auth_key|password|passcode|otp|cookie|webvpn|token|secret)\s*([=:])\s*[^\s;,&"'\}]+/gi, '$1$2***');
    s = s.replace(/(https?:\/\/)[^/@\s]+@/gi, '$1***@');
    return s;
  }

  async stopActiveTunnel(): Promise<RpcActionResult> {
    const release = await this.lock.acquire();
    try {
      await this.teardownLocked(false);
      return { ok: true, error: '' };
    } catch (err) {
      const msg = err instanceof Error ? err.message : JSON.stringify(err);
      hilog.warn(DOMAIN, TAG, 'stopActiveTunnel warn: %{public}s', msg);
      return { ok: false, error: msg };
    } finally {
      release();
    }
  }

  private async bringUpLocked(tunnelId: string): Promise<void> {
    this.sessionGen += 1;
    const expectedGen = this.sessionGen;
    this.currentState = TunnelState.PREPARING;
    this.lastError = '';
    this.lastDiagNote = '';
    this.lastTunSummary = '';
    this.downgradeNote = '';
    this.lastGoodSpec = null;
    this.netLostWaiting = false;
    this.activeTunnelId = tunnelId;

    const appFilesDir = this.context.getApplicationContext().filesDir;
    const repo = new ProfileRepository(appFilesDir);
    const profiles = await repo.list();
    if (expectedGen !== this.sessionGen) {
      return;
    }
    const meta = profiles.find((p) => p.id === tunnelId);
    const protocol: TunnelProtocol = normalizeProtocol(meta?.protocol);
    this.activeProtocol = protocol;

    if (protocol === 'openvpn' || protocol === 'easytier' || protocol === 'tailscale' || protocol === 'openconnect') {
      await this.bringUpDynamicLocked(tunnelId, protocol, appFilesDir, expectedGen);
      return;
    }

    await this.bringUpWireGuardLocked(tunnelId, appFilesDir);
  }

  private async tryProtectProcessNet(protocol: TunnelProtocol): Promise<boolean> {
    if (!this.vpnConnection) {
      return false;
    }
    try {
      await this.vpnConnection.protectProcessNet();
      hilog.info(DOMAIN, TAG, '%{public}s protectProcessNet succeeded', protocol);
      return true;
    } catch (err) {
      const msg = this.sanitizeErrorForLog(this.formatErrorMessage(err));
      hilog.warn(DOMAIN, TAG, '%{public}s protectProcessNet unavailable/failed: %{public}s', protocol, msg);
      return false;
    }
  }

  private getSelfBundleList(): string[] {
    const bundle = (this.context?.applicationInfo?.name ?? '').trim();
    return bundle ? [bundle] : [];
  }

  private async bringUpWireGuardLocked(tunnelId: string, appFilesDir: string): Promise<void> {
    // 1. Decrypt WireGuard .conf locally inside the same UID via HUKS
    const vault = new SecretVault(appFilesDir);
    const confText = await vault.loadDecryptedConfig(tunnelId);

    // 2. Parse and validate via Rust single-source-of-truth parser
    const parsedRaw = await wg.parseConfig(confText);
    const parsed = JSON.parse(parsedRaw) as ParseConfigResponse;
    if (!parsed.ok || !parsed.summary) {
      throw new Error(parsed.error || '配置校验失败');
    }
    const summary = parsed.summary;
    this.activeSummary = summary;

    // 3. Resolve endpoint hostnames on the physical network before creating VPN
    const resolved = await this.resolveAllEndpoints(summary);
    this.lastResolvedKey = JSON.stringify(resolved);

    if (!this.vpnConnection) {
      this.vpnConnection = vpnExtension.createVpnConnection(this.context);
    }
    this.processProtected = await this.tryProtectProcessNet('wireguard');

    // 4. Phase 1 start: prepare Rust engine + open UDP sockets (returns fds)
    const prepRaw = await wg.prepareTunnel(confText, JSON.stringify(resolved));
    const prep = JSON.parse(prepRaw) as PrepareTunnelResponse;
    if (!prep.ok || prep.handle <= 0) {
      throw new Error(prep.error || '初始化隧道引擎失败');
    }
    this.nativeHandle = prep.handle;
    hilog.info(DOMAIN, TAG, 'prepareTunnel ok handle=%{public}d udpFds=%{public}s',
      prep.handle, JSON.stringify(prep.udpFds));

    // 5. Protect every UDP socket so WireGuard packets bypass the VPN interface
    for (const fd of prep.udpFds) {
      await this.vpnConnection.protect(fd);
      hilog.info(DOMAIN, TAG, 'Protected UDP socket fd=%{public}d', fd);
    }

    // 6. Build complete VpnConfig & create TUN device
    const vpnConfig = this.buildVpnConfig(summary);
    const tunFd = await this.vpnConnection.create(vpnConfig);
    hilog.info(DOMAIN, TAG, 'TUN created fd=%{public}d mtu=%{public}d routes=%{public}d',
      tunFd, vpnConfig.mtu ?? DEFAULT_MTU, vpnConfig.routes?.length ?? 0);

    // 7. Phase 2 start: borrow tunFd and start Rust poll event loop + initial handshake
    this.currentState = TunnelState.CONNECTING;
    const startRaw = await wg.startTunnel(prep.handle, tunFd);
    const startRes = JSON.parse(startRaw) as BasicNativeResponse;
    if (!startRes.ok) {
      throw new Error(startRes.error || '启动隧道事件循环失败');
    }

    // 8. Watch physical network changes (filtering out BEARER_VPN self-events)
    this.watchNetwork();
    hilog.info(DOMAIN, TAG, 'WireGuard tunnel started cleanly');
  }

  private async extractPhysicalIfaceHint(handle: connection.NetHandle): Promise<PhysicalIfaceHint | null> {
    try {
      const props = await connection.getConnectionProperties(handle);
      const name = (props?.interfaceName ?? '').trim();
      if (!name) {
        return null;
      }
      const addrs: string[] = [];
      for (const la of props.linkAddresses ?? []) {
        const ip = (la?.address?.address ?? '').trim();
        if (!ip) {
          continue;
        }
        const isV6 = ip.includes(':');
        const maxBits = isV6 ? 128 : 32;
        const prefix = typeof la.prefixLength === 'number' && la.prefixLength >= 0 && la.prefixLength <= maxBits
          ? la.prefixLength
          : (isV6 ? 64 : 24);
        addrs.push(`${ip}/${prefix}`);
      }
      let gateway: string | undefined = undefined;
      for (const rt of props.routes ?? []) {
        if (rt?.isDefaultRoute && rt?.hasGateway && rt.gateway?.address) {
          const gw = rt.gateway.address.trim();
          if (gw && gw !== '0.0.0.0' && gw !== '::') {
            gateway = gw;
            break;
          }
        }
      }
      const mtu = props.mtu && props.mtu >= 576 && props.mtu <= 9000 ? props.mtu : 1500;
      const hint: PhysicalIfaceHint = {
        name: name,
        mtu: mtu,
        addrs: addrs,
        gateway: gateway,
      };
      return hint;
    } catch (_) {
      return null;
    }
  }

  private async queryPhysicalNetHint(): Promise<PhysicalNetHint> {
    try {
      const def = await connection.getDefaultNet();
      if (def && def.netId > 0) {
        const caps = await connection.getNetCapabilities(def);
        const bearers = caps?.bearerTypes ?? [];
        if (!this.isVpnOnly(bearers)) {
          return { netId: def.netId, iface: await this.extractPhysicalIfaceHint(def) };
        }
      }
    } catch (_) {}
    try {
      const all = await connection.getAllNets();
      for (const n of all) {
        if (!n || n.netId <= 0) {
          continue;
        }
        try {
          const caps = await connection.getNetCapabilities(n);
          const bearers = caps?.bearerTypes ?? [];
          if (!this.isVpnOnly(bearers)) {
            return { netId: n.netId, iface: await this.extractPhysicalIfaceHint(n) };
          }
        } catch (_) {}
      }
    } catch (_) {}
    return { netId: 0, iface: null };
  }

  private async bringUpDynamicLocked(
    tunnelId: string,
    protocol: TunnelProtocol,
    appFilesDir: string,
    expectedGen: number
  ): Promise<void> {
    const vault = new SecretVault(appFilesDir);
    const secretText = await vault.loadDecryptedConfig(tunnelId);
    if (expectedGen !== this.sessionGen) {
      return;
    }
    const netHint = await this.queryPhysicalNetHint();
    const physicalNetId = netHint.netId;
    if (expectedGen !== this.sessionGen) {
      return;
    }

    if (!this.vpnConnection) {
      this.vpnConnection = vpnExtension.createVpnConnection(this.context);
    }
    this.processProtected = await this.tryProtectProcessNet(protocol);

    let optionsJson: string = JSON.stringify({ physicalNetId: physicalNetId });
    if (protocol === 'openvpn') {
      const credsRaw = await vault.loadDecryptedCredentials(tunnelId);
      if (expectedGen !== this.sessionGen) {
        return;
      }
      if (credsRaw) {
        try {
          const creds = JSON.parse(credsRaw) as OvpnCredentialsPayload;
          optionsJson = JSON.stringify({
            username: creds.username ?? '',
            password: creds.password ?? '',
            privateKeyPassword: creds.privateKeyPassword ?? '',
            physicalNetId: physicalNetId,
          });
        } catch (_) {}
      }
    } else if (protocol === 'tailscale') {
      const stateJson = await vault.loadDecryptedState(tunnelId);
      if (expectedGen !== this.sessionGen) {
        return;
      }
      const tsOpts: TailscaleSessionOptions = {
        physicalNetId: physicalNetId,
        processProtected: this.processProtected,
        stateJson: stateJson ?? '',
      };
      if (netHint.iface) {
        tsOpts.physicalIface = netHint.iface;
      }
      optionsJson = JSON.stringify(tsOpts);
    } else if (protocol === 'openconnect') {
      const credsRaw = await vault.loadDecryptedCredentials(tunnelId);
      if (expectedGen !== this.sessionGen) {
        return;
      }
      if (credsRaw) {
        const creds = JSON.parse(credsRaw) as OcCredentialsPayload;
        let clientCertPath = '';
        let clientKeyPath = '';
        if (creds.clientCertPem) {
          clientCertPath = `${this.context.cacheDir}/oc_${expectedGen}.crt`;
          await this.writeTempSecretFile(clientCertPath, creds.clientCertPem);
        }
        if (creds.clientKeyPem) {
          clientKeyPath = `${this.context.cacheDir}/oc_${expectedGen}.key`;
          await this.writeTempSecretFile(clientKeyPath, creds.clientKeyPem);
        }
        optionsJson = JSON.stringify({
          username: creds.username ?? '',
          password: creds.password ?? '',
          privateKeyPassword: creds.privateKeyPassword ?? '',
          authGroup: creds.authGroup ?? '',
          clientCertPath: clientCertPath,
          clientKeyPath: clientKeyPath,
          physicalNetId: physicalNetId,
        });
      }
    }

    this.hasCreatedDynamicTun = false;

    const prepRaw = await wg.prepareSession(protocol, secretText, optionsJson);
    const prep = JSON.parse(prepRaw) as PrepareSessionResponse;
    if (!prep.ok || prep.handle <= 0) {
      throw new Error(this.sanitizeErrorForLog(prep.error || `初始化 ${protocol} 引擎失败`));
    }
    if (expectedGen !== this.sessionGen) {
      await wg.stopSession(prep.handle);
      return;
    }
    this.nativeHandle = prep.handle;

    const sessionHandle = prep.handle;
    const cbRc = wg.registerSessionEventCb(sessionHandle, (eventType: string, payloadJson: string) => {
      this.handleDynamicSessionEvent(sessionHandle, expectedGen, protocol, eventType, payloadJson);
    });
    if (cbRc !== 0) {
      await wg.stopSession(sessionHandle).catch(() => {});
      this.nativeHandle = 0;
      throw new Error(`注册 ${protocol} 会话事件回调失败（code=${cbRc}）`);
    }

    this.currentState = TunnelState.CONNECTING;
    const startRaw = await wg.startSession(sessionHandle);
    const startRes = JSON.parse(startRaw) as BasicNativeResponse;
    if (!startRes.ok) {
      throw new Error(this.sanitizeErrorForLog(startRes.error || `启动 ${protocol} 会话失败`));
    }
    if (expectedGen !== this.sessionGen) {
      return;
    }

    this.watchNetwork();
    hilog.info(DOMAIN, TAG, '%{public}s dynamic session started handle=%{public}d gen=%{public}d',
      protocol, sessionHandle, expectedGen);
  }

  private handleDynamicSessionEvent(
    sessionHandle: number,
    expectedGen: number,
    protocol: TunnelProtocol,
    eventType: string,
    payloadJson: string
  ): void {
    if (this.sessionGen !== expectedGen || this.nativeHandle !== sessionHandle) {
      return;
    }
    if (eventType === 'tun_spec_ready') {
      this.applyDynamicTunSpec(sessionHandle, expectedGen, protocol, payloadJson);
    } else if (eventType === 'tun_teardown') {
      this.destroyDynamicTunOnly(sessionHandle, expectedGen, protocol);
    } else if (eventType === 'state_changed') {
      try {
        const parsed = JSON.parse(payloadJson) as Record<string, Object>;
        const st = Number(parsed['state']);
        const backendState = String(parsed['backendState'] ?? '');
        if (!isNaN(st)) {
          this.currentState = st;
          if (st === TunnelState.CONNECTED && this.pendingInteraction.kind === 'auth_url') {
            this.pendingInteraction = { kind: 'none', tunnelId: '', sessionGen: expectedGen, challengeId: 0 };
          }
          if (st === TunnelState.STOPPING || st === TunnelState.FAILED || st === TunnelState.DISCONNECTED) {
            const note = `${protocol} backendState=${backendState || st}`;
            hilog.warn(DOMAIN, TAG, 'state_changed to %{public}d: %{public}s', st, note);
            if (!this.lastError && st === TunnelState.FAILED) {
              this.lastError = note;
            }
            if (!this.downgradeNote) {
              this.lastDiagNote = note;
            }
            // Self-clean dead TUN/routes/handle in background if native loop exited unexpectedly.
            if ((st === TunnelState.FAILED || st === TunnelState.DISCONNECTED) &&
              (this.hasCreatedDynamicTun || this.nativeHandle === sessionHandle)) {
              this.cleanupTerminalDynamicSession(sessionHandle, expectedGen, st, note);
            }
          }
        }
      } catch (_) {}
    } else if (eventType === 'state_persist') {
      if (protocol === 'tailscale' && this.activeTunnelId) {
        try {
          const parsed = JSON.parse(payloadJson) as Record<string, Object>;
          const stateJson = String(parsed['stateJson'] ?? '');
          const seq = Number(parsed['seq'] ?? 0);
          if (stateJson) {
            this.enqueueStatePersist(this.activeTunnelId, expectedGen, seq, stateJson);
          }
        } catch (_) {}
      }
    } else if (eventType === 'auth_url_ready') {
      try {
        const parsed = JSON.parse(payloadJson) as Record<string, Object>;
        const authUrl = String(parsed['url'] ?? '');
        if (authUrl) {
          this.localChallengeSeq += 1;
          this.pendingInteraction = {
            kind: 'auth_url',
            tunnelId: this.activeTunnelId,
            sessionGen: expectedGen,
            challengeId: this.localChallengeSeq,
            authUrl: authUrl,
          };
        }
      } catch (_) {}
    } else if (eventType === 'auth_challenge') {
      try {
        const challenge = JSON.parse(payloadJson) as OcAuthChallengePayload;
        const cid = Number(challenge.challengeId ?? 0) || (++this.localChallengeSeq);
        challenge.challengeId = cid;
        this.pendingInteraction = {
          kind: 'auth_challenge',
          tunnelId: this.activeTunnelId,
          sessionGen: expectedGen,
          challengeId: cid,
          authChallenge: challenge,
        };
      } catch (_) {}
    } else if (eventType === 'cert_confirm') {
      try {
        const cert = JSON.parse(payloadJson) as OcCertConfirmPayload;
        const cid = Number(cert.challengeId ?? 0) || (++this.localChallengeSeq);
        cert.challengeId = cid;
        this.pendingInteraction = {
          kind: 'cert_confirm',
          tunnelId: this.activeTunnelId,
          sessionGen: expectedGen,
          challengeId: cid,
          certConfirm: cert,
        };
      } catch (_) {}
    } else if (eventType === 'auth_failed' || eventType === 'error') {
      try {
        const parsed = JSON.parse(payloadJson) as Record<string, Object>;
        const rawMsg = String(parsed['message'] ?? '');
        if (rawMsg) {
          this.lastError = this.sanitizeErrorForLog(rawMsg);
          hilog.error(DOMAIN, TAG, '%{public}s %{public}s: %{public}s', protocol, eventType, this.lastError);
        }
      } catch (_) {}
      if (eventType === 'auth_failed') {
        this.currentState = TunnelState.FAILED;
      }
    }
  }

  private async stopFailedDynamicSession(sessionHandle: number, expectedGen: number, errMsg: string): Promise<void> {
    const release = await this.lock.acquire();
    try {
      if (this.sessionGen !== expectedGen || this.nativeHandle !== sessionHandle) {
        return;
      }
      this.lastError = this.sanitizeErrorForLog(errMsg);
      this.currentState = TunnelState.FAILED;
      await this.teardownLocked(true);
    } finally {
      release();
    }
  }

  private async destroyDynamicTunOnly(
    sessionHandle: number,
    expectedGen: number,
    protocol: TunnelProtocol
  ): Promise<void> {
    const release = await this.dynamicTunLock.acquire();
    try {
      if (this.sessionGen !== expectedGen || this.nativeHandle !== sessionHandle || !this.vpnConnection) {
        return;
      }
      if (this.hasCreatedDynamicTun && this.tunOwnerGen === expectedGen) {
        if (protocol === 'tailscale') {
          try {
            wg.provideTunFd(sessionHandle, -1);
          } catch (_) {}
        }
        try {
          await this.vpnConnection.destroy();
          hilog.info(DOMAIN, TAG, '%{public}s tun_teardown destroyed TUN', protocol);
        } catch (_) {}
        this.hasCreatedDynamicTun = false;
        this.tunOwnerGen = 0;
        this.lastGoodSpec = null;
      }
    } finally {
      release();
    }
  }

  private async cleanupTerminalDynamicSession(
    sessionHandle: number,
    expectedGen: number,
    terminalState: number,
    note: string
  ): Promise<void> {
    if (this.selfCleanupInFlight) {
      return;
    }
    this.selfCleanupInFlight = true;
    try {
      const release = await this.lock.acquire();
      try {
        if (this.sessionGen !== expectedGen || this.nativeHandle !== sessionHandle) {
          return;
        }
        hilog.warn(DOMAIN, TAG, 'Self-cleaning terminal dynamic session handle=%{public}d state=%{public}d (%{public}s)',
          sessionHandle, terminalState, note);
        const preserveFailed = terminalState === TunnelState.FAILED;
        await this.teardownLocked(preserveFailed);
      } finally {
        release();
      }
    } finally {
      this.selfCleanupInFlight = false;
    }
  }

  private async destroyStaleVpn(conn: vpnExtension.VpnConnection): Promise<void> {
    try {
      await conn.destroy();
    } catch (_) {}
    await new Promise<void>((resolve) => setTimeout(resolve, 150));
  }

  private formatVpnConfigShape(cfg: vpnExtension.VpnConfig): string {
    const v4 = cfg.addresses.filter((a) => a.address.family === 1).length;
    const v6 = cfg.addresses.filter((a) => a.address.family === 2).length;
    const routes = (cfg.routes ?? []).filter((r) => !r.isExcludedRoute).length;
    const excl = (cfg.routes ?? []).filter((r) => r.isExcludedRoute === true).length;
    const dns = (cfg.dnsAddresses ?? []).filter((d) => !d.includes(':')).length;
    const dns6 = (cfg.dnsAddresses ?? []).filter((d) => d.includes(':')).length;
    const dom = (cfg.searchDomains ?? []).length;
    const mtu = cfg.mtu ?? DEFAULT_MTU;
    return `cfg(v4=${v4},v6=${v6},routes=${routes},excl=${excl},dns=${dns},dns6=${dns6},dom=${dom},mtu=${mtu})`;
  }

  private shortErrCode(msg: string): string {
    const m = /code=(\d+)/.exec(msg);
    if (m) {
      return m[1];
    }
    const clean = msg.replace(/\s+/g, ' ').trim();
    return clean.length > 32 ? `${clean.slice(0, 32)}...` : clean;
  }

  private async applyDynamicTunSpec(
    sessionHandle: number,
    expectedGen: number,
    protocol: TunnelProtocol,
    payloadJson: string
  ): Promise<void> {
    const release = await this.dynamicTunLock.acquire();
    let createdLocal = false;
    try {
      if (this.sessionGen !== expectedGen || this.nativeHandle !== sessionHandle || !this.vpnConnection) {
        return;
      }
      const spec = JSON.parse(payloadJson) as PendingTunSpec;
      // Validate candidate spec BEFORE destroying an existing working TUN.
      const vpnConfig = this.buildVpnConfigFromSpec(spec, protocol);

      // Rebuild TUN when dynamic DHCP/routes/MagicDNS update after initial attach owned by this gen.
      // For Tailscale, detach rawFdTUN first (provideTunFd(-1)) so dup(oldTunFd) is closed
      // before HarmonyOS destroys vpn-tun; otherwise subsequent create() returns 2200003.
      if (this.hasCreatedDynamicTun && this.tunOwnerGen === expectedGen &&
        (protocol === 'easytier' || protocol === 'tailscale' || protocol === 'openvpn')) {
        if (protocol === 'tailscale') {
          try {
            wg.provideTunFd(sessionHandle, -1);
          } catch (_) {}
        }
        await this.destroyStaleVpn(this.vpnConnection);
        this.hasCreatedDynamicTun = false;
        this.tunOwnerGen = 0;
      }

      if (this.sessionGen !== expectedGen || this.nativeHandle !== sessionHandle || !this.vpnConnection) {
        return;
      }

      const localConn = this.vpnConnection;
      hilog.info(DOMAIN, TAG, '%{public}s creating dynamic TUN %{public}s v4=%{public}s v6=%{public}s',
        protocol,
        this.formatVpnConfigShape(vpnConfig),
        String(vpnConfig.isIPv4Accepted),
        String(vpnConfig.isIPv6Accepted));

      // Concise 3-tier compatibility ladder (prevents VPN status-bar icon flicker):
      // 1) full (dual-stack + valid excluded routes + DNS + searchDomains)
      // 2) no-dns (dual-stack addresses + non-excluded routes, zero DNS/domains — matches fix6)
      // 3) ipv4-only-nodns (IPv4-only without DNS/domains, when policy allows)
      interface CreateAttempt {
        label: string;
        shortLabel: string;
        spec: PendingTunSpec;
        cfg: vpnExtension.VpnConfig;
      }
      const attempts: CreateAttempt[] = [];
      const seenShapes = new Set<string>();
      const pushAttempt = (label: string, shortLabel: string, candSpec: PendingTunSpec): void => {
        try {
          const candCfg = this.buildVpnConfigFromSpec(candSpec, protocol);
          const shape = this.formatVpnConfigShape(candCfg);
          if (seenShapes.has(shape)) {
            return;
          }
          seenShapes.add(shape);
          attempts.push({ label, shortLabel, spec: candSpec, cfg: candCfg });
        } catch (_) {}
      };

      pushAttempt('full', 'full', spec);
      const nonExcludedRoutes = (spec.routes ?? []).filter((r) => !r.excluded);
      const hasExcluded = (spec.routes ?? []).some((r) => r.excluded);
      const hasDomains = (spec.searchDomains ?? []).length > 0;
      const hasAnyDns = (spec.dnsAddresses ?? []).length > 0;
      if (hasExcluded || hasAnyDns || hasDomains) {
        pushAttempt('no-dns', 'nodns', {
          sessionName: spec.sessionName,
          addresses: spec.addresses,
          routes: nonExcludedRoutes,
          dnsAddresses: [],
          searchDomains: [],
          mtu: spec.mtu,
          allowIpv4: spec.allowIpv4,
          allowIpv6: spec.allowIpv6,
        });
      }
      const hasV4Addr = spec.addresses.some((a) => !a.ipv6);
      const hasV4Default = (spec.routes ?? []).some((r) => !r.ipv6 && !r.excluded && r.prefixLength === 0);
      const hasV6Default = (spec.routes ?? []).some((r) => r.ipv6 && !r.excluded && r.prefixLength === 0);
      const forcesV6OnlyDefault = hasV6Default && !hasV4Default;
      if (vpnConfig.isIPv6Accepted && hasV4Addr && !forcesV6OnlyDefault) {
        pushAttempt('ipv4-only-nodns', 'v4nodns', {
          sessionName: spec.sessionName,
          addresses: spec.addresses.filter((a) => !a.ipv6),
          routes: nonExcludedRoutes.filter((r) => !r.ipv6),
          dnsAddresses: [],
          searchDomains: [],
          mtu: spec.mtu,
          allowIpv4: true,
          allowIpv6: false,
        });
      }

      let tunFd: number = -1;
      let activeConfig: vpnExtension.VpnConfig = vpnConfig;
      let activeSpec: PendingTunSpec = spec;
      let matchedTier: string = 'full';
      const traceParts: string[] = [];

      for (let i = 0; i < attempts.length; i++) {
        const attempt = attempts[i];
        try {
          tunFd = await localConn.create(attempt.cfg);
          activeConfig = attempt.cfg;
          activeSpec = attempt.spec;
          matchedTier = attempt.label;
          traceParts.push(`${attempt.shortLabel}:OK`);
          if (i > 0) {
            const ladder = traceParts.join(' | ');
            const note = `${protocol}: compat=${attempt.label} (${ladder})`;
            this.downgradeNote = note;
            this.lastDiagNote = note;
            hilog.warn(DOMAIN, TAG, '%{public}s TUN fallback succeeded fd=%{public}d %{public}s [%{public}s]',
              protocol, tunFd, this.formatVpnConfigShape(attempt.cfg), ladder);
          }
          break;
        } catch (createErr) {
          const msg = this.sanitizeErrorForLog(this.formatErrorMessage(createErr));
          const shape = this.formatVpnConfigShape(attempt.cfg);
          traceParts.push(`${attempt.shortLabel}:${this.shortErrCode(msg)}`);
          hilog.warn(DOMAIN, TAG, '%{public}s vpnConnection.create failed tier=%{public}s %{public}s: %{public}s',
            protocol, attempt.label, shape, msg);
          // ALWAYS destroy half-created VPN object and settle before retrying or exiting
          // so HarmonyOS never rejects the next attempt with 2203002 (VPN exist already).
          await this.destroyStaleVpn(localConn);
        }
      }

      // Only attempt rollback once if lastGoodSpec has a shape not already tried above.
      if (tunFd < 0 && this.lastGoodSpec) {
        try {
          const rollbackCfg = this.buildVpnConfigFromSpec(this.lastGoodSpec, protocol);
          const rbShape = this.formatVpnConfigShape(rollbackCfg);
          if (!seenShapes.has(rbShape)) {
            tunFd = await localConn.create(rollbackCfg);
            activeConfig = rollbackCfg;
            activeSpec = this.lastGoodSpec;
            matchedTier = 'rollback';
            traceParts.push('rb:OK');
            const note = `${protocol}: rollback (${traceParts.join(' | ')})`;
            this.downgradeNote = note;
            this.lastDiagNote = note;
            hilog.warn(DOMAIN, TAG, '%{public}s restored previous working TUN spec [%{public}s]',
              protocol, traceParts.join(' | '));
          }
        } catch (rbErr) {
          const rbMsg = this.sanitizeErrorForLog(this.formatErrorMessage(rbErr));
          traceParts.push(`rb:${this.shortErrCode(rbMsg)}`);
          await this.destroyStaleVpn(localConn);
        }
      }

      if (tunFd < 0) {
        throw new Error(`vpnConnection.create failed [${traceParts.join(' | ')}]`);
      }
      createdLocal = tunFd >= 0;

      // Re-check session generation after await so stale callbacks NEVER touch a newer session (P1 #1).
      if (this.sessionGen !== expectedGen || this.nativeHandle !== sessionHandle) {
        if (createdLocal && this.tunOwnerGen !== this.sessionGen) {
          try {
            await localConn.destroy();
          } catch (_) {}
        }
        return;
      }

      if (tunFd < 0) {
        throw new Error('系统创建 TUN 虚拟网卡失败');
      }

      this.hasCreatedDynamicTun = true;
      this.tunOwnerGen = expectedGen;
      this.lastGoodSpec = activeSpec;

      const rc = wg.provideTunFd(sessionHandle, tunFd);
      hilog.info(DOMAIN, TAG, '%{public}s dynamic TUN created fd=%{public}d mtu=%{public}d routes=%{public}d v6=%{public}s compat=%{public}s provideRc=%{public}d gen=%{public}d',
        protocol, tunFd, activeConfig.mtu ?? DEFAULT_MTU, activeConfig.routes?.length ?? 0,
        String(activeConfig.isIPv6Accepted), matchedTier, rc, expectedGen);
      if (rc !== 0) {
        throw new Error(`交付 TUN 句柄失败（code=${rc}）`);
      }
      const ipSummary = activeConfig.addresses.map((a) => `${a.address.address}/${a.prefixLength}`).join(',');
      const routeList = (activeConfig.routes ?? []).map((r) => `${r.isExcludedRoute ? '!' : ''}${r.destination.address.address}/${r.destination.prefixLength}`);
      const routeSummary = routeList.length > 8
        ? `${routeList.slice(0, 8).join(',')},+${routeList.length - 8}`
        : routeList.join(',');
      const compatSuffix = matchedTier !== 'full' ? `, compat=${matchedTier}` : '';
      const tunUpLine = `TUN up (ip=${ipSummary}, mtu=${activeConfig.mtu ?? DEFAULT_MTU}, routes=${routeSummary || 'none'}, dns=${activeConfig.dnsAddresses?.length ?? 0}${compatSuffix})`;
      this.lastTunSummary = tunUpLine;
      hilog.info(DOMAIN, TAG, '%{public}s %{public}s', protocol, tunUpLine);
    } catch (err) {
      const msg = this.sanitizeErrorForLog(this.formatErrorMessage(err));
      hilog.error(DOMAIN, TAG, 'applyDynamicTunSpec failed: %{public}s', msg);
      if (createdLocal && this.tunOwnerGen === expectedGen && this.vpnConnection) {
        try {
          await this.vpnConnection.destroy();
        } catch (_) {}
        this.hasCreatedDynamicTun = false;
        this.tunOwnerGen = 0;
      }
      if (this.sessionGen === expectedGen && this.nativeHandle === sessionHandle) {
        this.lastError = msg;
        this.currentState = TunnelState.FAILED;
        try {
          wg.provideTunFd(sessionHandle, -1);
        } catch (_) {}
        this.stopFailedDynamicSession(sessionHandle, expectedGen, msg);
      }
    } finally {
      release();
    }
  }

  private buildVpnConfigFromSpec(spec: PendingTunSpec, protocol?: TunnelProtocol): vpnExtension.VpnConfig {
    const v4Addr = spec.addresses.find((a) => !a.ipv6);
    const v6Addr = spec.addresses.find((a) => a.ipv6);

    const selfHostRoutes = new Set<string>();
    const addresses: vpnExtension.LinkAddress[] = [];
    for (const a of spec.addresses) {
      const ip = (a.address ?? '').trim();
      if (!ip) {
        continue;
      }
      const maxPrefix = a.ipv6 ? 128 : 32;
      const prefix = typeof a.prefixLength === 'number' && a.prefixLength >= 0 && a.prefixLength <= maxPrefix
        ? a.prefixLength
        : maxPrefix;
      const addr: connection.NetAddress = { address: ip, family: a.ipv6 ? 2 : 1, port: 0 };
      addresses.push({ address: addr, prefixLength: prefix });
      if (prefix === maxPrefix) {
        selfHostRoutes.add(`${ip}/${prefix}`);
      }
    }

    if (addresses.length === 0) {
      throw new Error('服务端未下发有效的虚拟网卡地址');
    }

    const routes: vpnExtension.RouteInfo[] = [];
    const seen = new Set<string>();
    for (const r of spec.routes ?? []) {
      const rip = (r.address ?? '').trim();
      if (!rip) {
        continue;
      }
      const maxPrefix = r.ipv6 ? 128 : 32;
      if (typeof r.prefixLength !== 'number' || r.prefixLength < 0 || r.prefixLength > maxPrefix) {
        continue;
      }
      // Skip redundant exact self-address /32 or /128 route (and never exclude self host IP).
      if (selfHostRoutes.has(`${rip}/${r.prefixLength}`)) {
        continue;
      }
      const key = `${rip}/${r.prefixLength}/${r.excluded ? 'x' : 'i'}`;
      if (seen.has(key)) {
        continue;
      }
      seen.add(key);
      if (!r.ipv6 && v4Addr) {
        const route: vpnExtension.RouteInfo = {
          interface: 'vpn-tun',
          destination: {
            address: { address: rip, family: 1, port: 0 },
            prefixLength: r.prefixLength,
          },
          gateway: { address: r.excluded ? '0.0.0.0' : v4Addr.address, family: 1, port: 0 },
          hasGateway: !r.excluded,
          isDefaultRoute: r.prefixLength === 0,
        };
        if (r.excluded) {
          route.isExcludedRoute = true;
        }
        routes.push(route);
      } else if (r.ipv6 && v6Addr) {
        const route: vpnExtension.RouteInfo = {
          interface: 'vpn-tun',
          destination: {
            address: { address: rip, family: 2, port: 0 },
            prefixLength: r.prefixLength,
          },
          gateway: { address: r.excluded ? '::' : v6Addr.address, family: 2, port: 0 },
          hasGateway: !r.excluded,
          isDefaultRoute: r.prefixLength === 0,
        };
        if (r.excluded) {
          route.isExcludedRoute = true;
        }
        routes.push(route);
      }
    }

    const cleanDns = (spec.dnsAddresses ?? []).map((d) => d.trim()).filter((d) => d.length > 0);
    const cleanDomains = (spec.searchDomains ?? []).map((d) => d.trim()).filter((d) => d.length > 0);
    const maxMtu = protocol === 'tailscale' ? 1280 : 1500;
    const defaultMtu = protocol === 'tailscale' ? 1280 : DEFAULT_MTU;
    const effectiveMtu = spec.mtu && spec.mtu >= 576 && spec.mtu <= maxMtu ? spec.mtu : defaultMtu;
    const blockedApps = this.getSelfBundleList();
    const cfg: vpnExtension.VpnConfig = {
      addresses: addresses,
      routes: routes,
      dnsAddresses: cleanDns,
      mtu: effectiveMtu,
      isIPv4Accepted: v4Addr !== undefined,
      isIPv6Accepted: v6Addr !== undefined,
      isBlocking: false,
    };
    if (blockedApps.length > 0) {
      cfg.blockedApplications = blockedApps;
    }
    if (cleanDomains.length > 0) {
      cfg.searchDomains = cleanDomains;
    }
    return cfg;
  }

  private async teardownLocked(preserveFailed: boolean = false): Promise<void> {
    // Bump generation FIRST so any in-flight dynamic TUN callback immediately becomes stale (P1 #1).
    this.sessionGen += 1;
    this.unwatchNetwork();
    const handle = this.nativeHandle;
    const protocol = this.activeProtocol;
    this.nativeHandle = 0;

    // 1. Stop native thread FIRST (eventfd / condvar wakeup + join) before waiting/destroying TUN
    if (handle > 0) {
      // Preserve FAILED (6) during failure teardown so AppController never sees a stuck STOPPING (5).
      this.currentState = preserveFailed ? TunnelState.FAILED : TunnelState.STOPPING;
      try {
        if (protocol === 'wireguard') {
          await wg.stopTunnel(handle);
        } else {
          await wg.stopSession(handle);
        }
        hilog.info(DOMAIN, TAG, 'Rust session handle=%{public}d (%{public}s) stopped and joined',
          handle, protocol);
      } catch (err) {
        hilog.warn(DOMAIN, TAG, 'stopSession err: %{public}s', JSON.stringify(err));
      }
    }

    // 2. Drain any in-flight applyDynamicTunSpec before destroying system TUN interface
    const releaseDyn = await this.dynamicTunLock.acquire();
    try {
      if (this.vpnConnection) {
        try {
          await this.vpnConnection.destroy();
          hilog.info(DOMAIN, TAG, 'VpnConnection destroyed');
        } catch (err) {
          hilog.debug(DOMAIN, TAG, 'vpnConnection.destroy skipped: %{public}s', JSON.stringify(err));
        }
      }
      this.hasCreatedDynamicTun = false;
      this.tunOwnerGen = 0;
    } finally {
      releaseDyn();
    }

    this.activeProtocol = 'wireguard';
    this.activeSummary = null;
    this.lastResolvedKey = '';
    this.lastGoodSpec = null;
    this.netLostWaiting = false;
    this.pendingInteraction = { kind: 'none', tunnelId: '', sessionGen: this.sessionGen, challengeId: 0 };
    await this.drainStatePersistQueues();
    await this.cleanupTempCertFiles();
    if (preserveFailed) {
      this.currentState = TunnelState.FAILED;
    } else {
      this.activeTunnelId = '';
      this.lastError = '';
      this.lastDiagNote = '';
      this.lastTunSummary = '';
      this.downgradeNote = '';
      this.currentState = TunnelState.DISCONNECTED;
    }
  }

  private enqueueStatePersist(tunnelId: string, expectedGen: number, seq: number, stateJson: string): void {
    const scopeKey = `${tunnelId}#${expectedGen}`;
    const prevSeq = this.lastPersistedSeq.get(scopeKey) ?? 0;
    if (seq > 0 && seq <= prevSeq) {
      return; // drop stale out-of-order snapshot
    }
    if (seq > 0) {
      this.lastPersistedSeq.set(scopeKey, seq);
    }
    const prevChain = this.statePersistChains.get(tunnelId) ?? Promise.resolve();
    const vault = new SecretVault(this.context.getApplicationContext().filesDir);
    const nextChain = prevChain
      .then(async () => {
        if (seq > 0 && seq < (this.lastPersistedSeq.get(scopeKey) ?? 0)) {
          return;
        }
        await vault.saveEncryptedState(tunnelId, stateJson);
      })
      .catch((err: Error) => {
        hilog.warn(DOMAIN, TAG, 'state_persist failed: %{public}s', this.sanitizeErrorForLog(err.message));
      });
    this.statePersistChains.set(tunnelId, nextChain);
  }

  private async drainStatePersistQueues(): Promise<void> {
    const pending: Promise<void>[] = [];
    this.statePersistChains.forEach((p: Promise<void>) => {
      pending.push(p);
    });
    if (pending.length > 0) {
      await Promise.all(pending);
    }
    this.statePersistChains.clear();
  }

  private async writeTempSecretFile(path: string, content: string): Promise<void> {
    // Register BEFORE open/write so teardown always scrubs & removes partial files on error
    if (!this.tempCertFiles.includes(path)) {
      this.tempCertFiles.push(path);
    }
    let file: fs.File | null = null;
    try {
      file = await fs.open(path, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      await fs.write(file.fd, content);
      await fs.fsync(file.fd);
      await fs.close(file);
      file = null;
    } catch (err) {
      if (file !== null) {
        try {
          await fs.close(file);
        } catch (_) {}
      }
      await this.scrubAndUnlinkFile(path);
      this.tempCertFiles = this.tempCertFiles.filter((p) => p !== path);
      throw err as Error;
    }
  }

  private async scrubAndUnlinkFile(path: string): Promise<void> {
    try {
      if (!(await fs.access(path))) {
        return;
      }
      try {
        const st = await fs.stat(path);
        if (st.size > 0) {
          const zeros = new ArrayBuffer(Math.min(st.size, 64 * 1024));
          const f = await fs.open(path, fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
          try {
            await fs.write(f.fd, zeros, { offset: 0, length: Math.min(st.size, 64 * 1024) });
            await fs.fsync(f.fd);
          } finally {
            await fs.close(f);
          }
        }
      } catch (_) {}
      await fs.unlink(path);
    } catch (_) {}
  }

  private async cleanupTempCertFiles(): Promise<void> {
    const list = this.tempCertFiles.splice(0, this.tempCertFiles.length);
    for (const p of list) {
      await this.scrubAndUnlinkFile(p);
    }
  }

  // ── Network change watcher & 3-tier recovery ──

  private watchNetwork(): void {
    this.unwatchNetwork();
    try {
      const nc = connection.createNetConnection();
      nc.on('netCapabilitiesChange', (info: connection.NetCapabilityInfo) => {
        const netId = info?.netHandle?.netId ?? -1;
        const bearers = info?.netCap?.bearerTypes ?? [];
        if (netId > 0) {
          this.netBearers.set(netId, bearers);
        }
        // Filter self-triggered BEARER_VPN events!
        if (this.isVpnOnly(bearers)) {
          hilog.debug(DOMAIN, TAG, 'Ignoring self BEARER_VPN netCapabilitiesChange');
          return;
        }
        this.scheduleRecovery('capabilitiesChange');
      });
      nc.on('netAvailable', (handle: connection.NetHandle) => {
        const bearers = this.netBearers.get(handle?.netId ?? -1) ?? [];
        if (this.isVpnOnly(bearers)) {
          return;
        }
        this.scheduleRecovery('netAvailable');
      });
      nc.on('netLost', (handle: connection.NetHandle) => {
        const netId = handle?.netId ?? -1;
        const bearers = this.netBearers.get(netId) ?? [];
        this.netBearers.delete(netId);
        if (this.isVpnOnly(bearers)) {
          return;
        }
        this.scheduleRecovery('netLost');
      });
      this.watchStartedAt = Date.now();
      this.lastNetEventAt = 0;
      nc.register((err: BusinessError) => {
        if (err) {
          hilog.warn(DOMAIN, TAG, 'netConnection register warn: %{public}s', err.message);
        } else {
          hilog.info(DOMAIN, TAG, 'Physical network watcher registered');
        }
      });
      this.netConn = nc;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'watchNetwork failed: %{public}s', JSON.stringify(err));
    }
  }

  private unwatchNetwork(): void {
    if (this.netDebounceTimer >= 0) {
      clearTimeout(this.netDebounceTimer);
      this.netDebounceTimer = -1;
    }
    this.pendingNetReason = '';
    if (!this.netConn) {
      return;
    }
    try {
      this.netConn.unregister((err: BusinessError) => {
        if (err) {
          hilog.debug(DOMAIN, TAG, 'netConnection unregister warn: %{public}s', err.message);
        }
      });
    } catch (_) {}
    this.netConn = null;
    this.netBearers.clear();
  }

  private isVpnOnly(bearers: number[]): boolean {
    if (bearers.length === 0) {
      return false;
    }
    return bearers.every((b) => b === connection.NetBearType.BEARER_VPN);
  }

  private scheduleRecovery(reason: string): void {
    if (this.nativeHandle <= 0) {
      return;
    }
    const now = Date.now();
    // Ignore the initial sticky netAvailable/capabilities snapshot fired right after register()
    if (reason !== 'netLost' && this.watchStartedAt > 0 && now - this.watchStartedAt < NET_WATCH_STARTUP_GRACE_MS) {
      hilog.debug(DOMAIN, TAG, 'Ignoring initial sticky network event (%{public}s)', reason);
      return;
    }
    if (reason === 'netLost') {
      this.netLostWaiting = true;
      // Immediately clear stale physicalNetId for dynamic protocols so reconnects don't bind dead netId.
      if (this.activeProtocol !== 'wireguard' && this.nativeHandle > 0) {
        try {
          wg.updateSessionPhysicalNetId(this.nativeHandle, 0);
        } catch (_) {}
      }
      // Do NOT tear down WireGuard on transient netLost; wait for netAvailable/capabilitiesChange.
      return;
    }
    // Trailing debounce: always deliver the latest transition at the end of the window.
    this.pendingNetReason = this.netLostWaiting ? 'netRecovered' : reason;
    this.netLostWaiting = false;
    if (this.netDebounceTimer >= 0) {
      clearTimeout(this.netDebounceTimer);
    }
    this.netDebounceTimer = setTimeout(() => {
      this.netDebounceTimer = -1;
      const pending = this.pendingNetReason;
      this.pendingNetReason = '';
      if (pending && this.nativeHandle > 0 && !this.recovering) {
        this.lastNetEventAt = Date.now();
        this.recoverNetwork(pending);
      }
    }, NET_CHANGE_DEBOUNCE_MS);
  }

  /**
   * 3-tier recovery strategy on physical network transitions:
   *  Tier 1: Endpoint IP unchanged -> re-initiate handshake on existing socket.
   *  Tier 2: Two-phase socket swap (prepareNetworkUpdate -> protect -> commitNetworkUpdate, with abort rollback).
   *  Tier 3: Full tunnel rebuild if socket swap fails.
   */
  async recoverNetwork(reason: string): Promise<RpcActionResult> {
    const release = await this.lock.acquire();
    if (this.recovering || this.nativeHandle <= 0 || !this.activeTunnelId) {
      release();
      return { ok: false, error: '当前无活动隧道' };
    }
    if (this.activeProtocol !== 'wireguard') {
      try {
        const netHint = await this.queryPhysicalNetHint();
        try {
          wg.updateSessionPhysicalNetId(this.nativeHandle, netHint.netId);
        } catch (_) {}
        if (netHint.netId <= 0 && reason !== 'manual') {
          this.netLostWaiting = true;
          hilog.info(DOMAIN, TAG, '%{public}s offline (netId=0), waiting for physical network', this.activeProtocol);
          return { ok: true, error: '' };
        }
        const rc = wg.reconnectSession(this.nativeHandle);
        hilog.info(DOMAIN, TAG, '%{public}s reconnectSession(reason=%{public}s, netId=%{public}d) rc=%{public}d',
          this.activeProtocol, reason, netHint.netId, rc);
        return rc === 0 ? { ok: true, error: '' } : { ok: false, error: '触发重连失败' };
      } finally {
        release();
      }
    }
    if (!this.activeSummary) {
      release();
      return { ok: false, error: '当前无活动隧道' };
    }
    this.recovering = true;
    try {
      const summary = this.activeSummary;
      const resolved = await this.resolveAllEndpoints(summary);
      const nextKey = JSON.stringify(resolved);
      hilog.info(DOMAIN, TAG, 'Network recovery triggered (%{public}s)', reason);

      // Tier 1: Manual re-handshake if endpoint unchanged and not a physical drop
      if (reason === 'manual' && nextKey === this.lastResolvedKey) {
        const rc = wg.triggerHandshake(this.nativeHandle);
        if (rc === 0) {
          return { ok: true, error: '' };
        }
      }

      // Tier 2: Two-phase UDP socket swap with rollback
      if (this.vpnConnection) {
        const prepRaw = await wg.prepareNetworkUpdate(this.nativeHandle, nextKey);
        const prep = JSON.parse(prepRaw) as PrepareTunnelResponse;
        if (prep.ok && prep.udpFds.length > 0) {
          try {
            for (const fd of prep.udpFds) {
              await this.vpnConnection.protect(fd);
            }
            const commitRaw = await wg.commitNetworkUpdate(this.nativeHandle);
            const commitRes = JSON.parse(commitRaw) as BasicNativeResponse;
            if (commitRes.ok) {
              this.lastResolvedKey = nextKey;
              hilog.info(DOMAIN, TAG, 'Tier-2 socket swap succeeded');
              return { ok: true, error: '' };
            }
          } catch (swapErr) {
            wg.abortNetworkUpdate(this.nativeHandle);
            hilog.warn(DOMAIN, TAG, 'Tier-2 socket swap aborted: %{public}s', JSON.stringify(swapErr));
          }
        }
      }

      // Tier 3: Full tunnel rebuild fallback
      hilog.warn(DOMAIN, TAG, 'Escalating to Tier-3 full tunnel rebuild');
      const id = this.activeTunnelId;
      await this.teardownLocked(false);
      try {
        await this.bringUpLocked(id);
      } catch (rebuildErr) {
        const rebuildMsg = rebuildErr instanceof Error ? rebuildErr.message : JSON.stringify(rebuildErr);
        hilog.error(DOMAIN, TAG, 'Tier-3 rebuild failed: %{public}s', rebuildMsg);
        this.lastError = rebuildMsg;
        this.currentState = TunnelState.FAILED;
        await this.teardownLocked(true);
        return { ok: false, error: rebuildMsg };
      }
      return { ok: true, error: '' };
    } catch (err) {
      const msg = err instanceof Error ? err.message : JSON.stringify(err);
      hilog.error(DOMAIN, TAG, 'Network recovery failed: %{public}s', msg);
      return { ok: false, error: msg };
    } finally {
      this.recovering = false;
      release();
    }
  }

  // ── Endpoint resolution & VpnConfig builder ──

  private async resolveAllEndpoints(summary: ConfigSummary): Promise<ResolvedEndpoint[]> {
    const out: ResolvedEndpoint[] = [];
    let resolvedCount = 0;
    let firstErr: string = '';
    for (let i = 0; i < summary.peers.length; i++) {
      const peer = summary.peers[i];
      if (!peer.endpointHost || !peer.endpointPort) {
        continue;
      }
      const host = peer.endpointHost.trim();
      const port = peer.endpointPort;
      if (this.isIpLiteral(host)) {
        out.push({ peerIndex: i, ip: host, port: port });
        resolvedCount += 1;
        continue;
      }
      try {
        const addrs = await connection.getAddressesByName(host);
        if (addrs && addrs.length > 0) {
          // Prefer IPv4 when available; fall back to IPv6 candidate seamlessly.
          const v4 = addrs.find((a) => !a.address.includes(':'));
          const picked = v4 ?? addrs[0];
          out.push({ peerIndex: i, ip: picked.address, port: port });
          resolvedCount += 1;
          hilog.info(DOMAIN, TAG, 'Resolved peer %{public}d endpoint host to %{public}s:%{public}d',
            i, picked.address, port);
        } else {
          const msg = `无法解析域名: ${host}`;
          if (!firstErr) firstErr = msg;
          hilog.warn(DOMAIN, TAG, 'Peer %{public}d DNS empty for %{public}s', i, host);
        }
      } catch (_) {
        const msg = `物理网络 DNS 解析失败 (${host})`;
        if (!firstErr) firstErr = msg;
        hilog.warn(DOMAIN, TAG, 'Peer %{public}d DNS lookup failed for %{public}s', i, host);
      }
    }
    if (resolvedCount === 0 && firstErr) {
      throw new Error(firstErr);
    }
    return out;
  }

  private buildVpnConfig(summary: ConfigSummary): vpnExtension.VpnConfig {
    const parsedAddrs: ParsedNetAddr[] = [];
    for (const rawAddr of summary.addresses) {
      const parsed = this.parseCidr(rawAddr);
      if (parsed !== null) {
        parsedAddrs.push(parsed);
      }
    }

    if (parsedAddrs.length === 0) {
      throw new Error('配置中缺少有效的虚拟网卡地址');
    }

    const v4Addr = parsedAddrs.find((a) => a.family === 1);
    const v6Addr = parsedAddrs.find((a) => a.family === 2);

    const addresses: vpnExtension.LinkAddress[] = parsedAddrs.map((a): vpnExtension.LinkAddress => {
      const addr: connection.NetAddress = { address: a.ip, family: a.family, port: 0 };
      const link: vpnExtension.LinkAddress = { address: addr, prefixLength: a.prefix };
      return link;
    });

    const routes: vpnExtension.RouteInfo[] = [];
    const seenRoutes = new Set<string>();
    for (const peer of summary.peers) {
      for (const cidrStr of peer.allowedIps) {
        const routeAddr = this.parseCidr(cidrStr);
        if (!routeAddr) {
          continue;
        }
        const key = `${routeAddr.ip}/${routeAddr.prefix}`;
        if (seenRoutes.has(key)) {
          continue;
        }
        seenRoutes.add(key);

        if (routeAddr.family === 1 && v4Addr) {
          routes.push({
            interface: 'vpn-tun',
            destination: {
              address: { address: routeAddr.ip, family: 1, port: 0 },
              prefixLength: routeAddr.prefix,
            },
            gateway: { address: v4Addr.ip, family: 1, port: 0 },
            hasGateway: true,
            isDefaultRoute: routeAddr.prefix === 0,
            isExcludedRoute: false,
          });
        } else if (routeAddr.family === 2 && v6Addr) {
          routes.push({
            interface: 'vpn-tun',
            destination: {
              address: { address: routeAddr.ip, family: 2, port: 0 },
              prefixLength: routeAddr.prefix,
            },
            gateway: { address: v6Addr.ip, family: 2, port: 0 },
            hasGateway: true,
            isDefaultRoute: routeAddr.prefix === 0,
            isExcludedRoute: false,
          });
        }
      }
    }

    // Clamp configured MTU to HarmonyOS legal [576, 1500] range; default 1420 only for TUN creation
    const effectiveMtu = summary.mtu && summary.mtu >= 576 && summary.mtu <= 1500
      ? summary.mtu
      : DEFAULT_MTU;

    const blockedApps = this.getSelfBundleList();
    const cfg: vpnExtension.VpnConfig = {
      addresses: addresses,
      routes: routes,
      dnsAddresses: summary.dns.length > 0 ? summary.dns : [],
      mtu: effectiveMtu,
      isIPv4Accepted: v4Addr !== undefined,
      isIPv6Accepted: v6Addr !== undefined,
      isBlocking: false,
    };
    if (blockedApps.length > 0) {
      cfg.blockedApplications = blockedApps;
    }
    return cfg;
  }

  private parseCidr(raw: string): ParsedNetAddr | null {
    const trimmed = raw.trim();
    if (!trimmed) {
      return null;
    }
    const parts = trimmed.split('/');
    const ip = parts[0].trim();
    const isV6 = ip.includes(':');
    const isV4 = this.isIPv4(ip);
    if (!isV4 && !isV6) {
      return null;
    }
    const defaultPrefix = isV6 ? 128 : 32;
    const prefix = parts.length > 1 ? parseInt(parts[1].trim(), 10) : defaultPrefix;
    const maxPrefix = isV6 ? 128 : 32;
    if (isNaN(prefix) || prefix < 0 || prefix > maxPrefix) {
      return null;
    }
    return {
      ip: ip,
      prefix: prefix,
      family: isV6 ? 2 : 1,
    };
  }

  private isIpLiteral(text: string): boolean {
    return this.isIPv4(text) || text.includes(':');
  }

  private isIPv4(text: string): boolean {
    const parts = text.split('.');
    if (parts.length !== 4) {
      return false;
    }
    for (const part of parts) {
      if (part === '') {
        return false;
      }
      const n = Number(part);
      if (!Number.isInteger(n) || n < 0 || n > 255) {
        return false;
      }
    }
    return true;
  }
}
