export type TunnelProtocol = 'wireguard' | 'openvpn' | 'easytier' | 'tailscale' | 'openconnect';

export function normalizeProtocol(raw?: string): TunnelProtocol {
  if (raw === 'openvpn' || raw === 'ovpn') {
    return 'openvpn';
  }
  if (raw === 'easytier' || raw === 'et') {
    return 'easytier';
  }
  if (raw === 'tailscale' || raw === 'headscale' || raw === 'ts') {
    return 'tailscale';
  }
  if (raw === 'openconnect' || raw === 'anyconnect' || raw === 'oc') {
    return 'openconnect';
  }
  return 'wireguard';
}

export function getProtocolBadgeLabel(raw?: string): string {
  const p = normalizeProtocol(raw);
  if (p === 'openvpn') {
    return 'OVPN';
  }
  if (p === 'easytier') {
    return 'ET';
  }
  if (p === 'tailscale') {
    return 'TS';
  }
  if (p === 'openconnect') {
    return 'OC';
  }
  return 'WG';
}

export interface TailscaleSummaryMeta {
  controlUrl: string;
  controlHost: string;
  isHeadscale: boolean;
  hasAuthKey: boolean;
  acceptRoutes: boolean;
  acceptDns: boolean;
  exitNodeId?: string;
  exitNodeIp?: string;
  hostname?: string;
}

export interface OpenConnectSummaryMeta {
  serverUrl: string;
  host: string;
  port: number;
  path: string;
  authGroup: string;
  username: string;
  trustedSha256: string;
  allowDtls: boolean;
}

export interface OcCredentialsPayload {
  username: string;
  password: string;
  privateKeyPassword?: string;
  authGroup?: string;
  clientCertPem?: string;
  clientKeyPem?: string;
}

export interface OcAuthChoice {
  name: string;
  label: string;
}

export interface OcAuthField {
  name: string;
  label: string;
  type: 'text' | 'password' | 'select' | 'token';
  secondAuth: boolean;
  isAuthGroup?: boolean;
  defaultValue?: string;
  choices?: OcAuthChoice[];
}

export interface OcAuthChallengePayload {
  challengeId?: number;
  banner: string;
  fields: OcAuthField[];
}

export interface OcCertConfirmPayload {
  challengeId?: number;
  host: string;
  port: number;
  sha256: string;
  reason: string;
}

export interface PendingInteractionPayload {
  kind: 'none' | 'auth_url' | 'auth_challenge' | 'cert_confirm';
  tunnelId: string;
  sessionGen?: number;
  challengeId?: number;
  authUrl?: string;
  authChallenge?: OcAuthChallengePayload;
  certConfirm?: OcCertConfirmPayload;
}

export interface OvpnRemoteMeta {
  host: string;
  port: number;
  proto: string;
}

export interface OvpnSummaryMeta {
  remotes: OvpnRemoteMeta[];
  primaryHost: string;
  primaryPort: number;
  primaryProto: string;
  hasCa: boolean;
  hasCert: boolean;
  hasKey: boolean;
  hasTlsAuth: boolean;
  hasTlsCrypt: boolean;
  hasTlsCryptV2: boolean;
  requiresAuth: boolean;
  isTun: boolean;
  cipher: string;
  authDigest: string;
  compression: string;
  tlsMinWarning: string;
}

export interface OvpnCredentialsPayload {
  username: string;
  password: string;
  privateKeyPassword?: string;
}

export interface EasyTierSummaryMeta {
  networkName: string;
  hasSecret: boolean;
  dhcp: boolean;
  virtualIpv4: string;
  networkLength: number;
  peerUrls: string[];
  peerCount: number;
  hostname: string;
  proxyCidrs: string[];
  routes: string[];
  mtu: number;
}

export interface MeshPeerInfo {
  peerId: number;
  hostname: string;
  virtualIp: string;
  latencyMs: number;
  connType: string;
  tunnelProto: string;
  rxBytes: number;
  txBytes: number;
  proxyCidrs: string[];
  isPublicServer: boolean;
}

export interface PendingTunAddress {
  address: string;
  prefixLength: number;
  ipv6: boolean;
}

export interface PendingTunRoute {
  address: string;
  prefixLength: number;
  ipv6: boolean;
  excluded: boolean;
}

export interface PendingTunSpec {
  sessionName: string;
  addresses: PendingTunAddress[];
  routes: PendingTunRoute[];
  dnsAddresses: string[];
  searchDomains: string[];
  mtu: number;
  allowIpv4: boolean;
  allowIpv6: boolean;
}

export interface ParseProfileResponse {
  ok: boolean;
  protocol?: TunnelProtocol;
  summary?: ConfigSummary | OvpnSummaryMeta | EasyTierSummaryMeta | TailscaleSummaryMeta | OpenConnectSummaryMeta;
  rawAddresses?: string[];
  error?: string;
}

export interface PrepareSessionResponse {
  ok: boolean;
  handle: number;
  udpFds: number[];
  mode?: 'static_tun' | 'dynamic_tun';
  error: string;
}

export enum TunnelState {
  DISCONNECTED = 0,
  PREPARING = 1,
  CONNECTING = 2,
  CONNECTED = 3,
  RECONNECTING = 4,
  STOPPING = 5,
  FAILED = 6,
}

export interface PeerSummary {
  publicKey: string;
  hasPresharedKey: boolean;
  allowedIps: string[];
  endpoint?: string;
  endpointHost?: string;
  endpointPort?: number;
  persistentKeepalive?: number;
}

export interface ConfigSummary {
  publicKey: string;
  addresses: string[];
  dns: string[];
  mtu?: number;
  peers: PeerSummary[];
}

export interface ParseConfigResponse {
  ok: boolean;
  summary?: ConfigSummary;
  rawAddresses?: string[];
  error?: string;
}

export interface KeyPairResponse {
  privateKey: string;
  publicKey: string;
}

export interface DerivePubKeyResponse {
  ok: boolean;
  publicKey: string;
  error: string;
}

export interface PrepareTunnelResponse {
  ok: boolean;
  handle: number;
  udpFds: number[];
  error: string;
}

export interface BasicNativeResponse {
  ok: boolean;
  error: string;
}

export interface DecodeQrResponse {
  ok: boolean;
  text: string;
  error: string;
}

export interface ResolvedEndpoint {
  peerIndex: number;
  ip: string;
  port: number;
}

export interface TunnelStatsPayload {
  protocol?: number;
  state: number;
  stateName: string;
  errorCode: number;
  errorMessage: string;
  diagNote?: string;
  rxBytes: number;
  txBytes: number;
  rxPackets: number;
  txPackets: number;
  rxDrops: number;
  txDrops: number;
  decryptErrors: number;
  handshakes: number;
  lastHandshakeSec: number;
  connectedAtSec: number;
  uptimeSec: number;
  peerCount: number;
  endpointResolved: string;
  rttMs: number;
  virtualIp?: string;
  meshPeers?: MeshPeerInfo[];
  activeTunnelId: string;
}

export interface StoredProfileMeta {
  id: string;
  name: string;
  protocol?: TunnelProtocol;
  publicKey: string;
  addresses: string[];
  dns: string[];
  mtu?: number;
  allowedIps: string[];
  endpoint: string;
  peerCount: number;
  hasPresharedKey: boolean;
  persistentKeepalive?: number;
  ovpnSummary?: OvpnSummaryMeta;
  meshSummary?: EasyTierSummaryMeta;
  tailscaleSummary?: TailscaleSummaryMeta;
  openconnectSummary?: OpenConnectSummaryMeta;
  createdAt: number;
  updatedAt: number;
}

export interface ManualTunnelDraft {
  name: string;
  privateKey: string;
  address: string;
  dns: string;
  mtu: string;
  peerPublicKey: string;
  presharedKey: string;
  allowedIps: string;
  endpoint: string;
  persistentKeepalive: string;
}

@ObservedV2
export class TunnelProfileVM {
  id: string = '';
  @Trace name: string = '';
  @Trace protocol: TunnelProtocol = 'wireguard';
  @Trace publicKey: string = '';
  @Trace addresses: string[] = [];
  @Trace dns: string[] = [];
  @Trace mtu: number = 0;
  @Trace allowedIps: string[] = [];
  @Trace endpoint: string = '';
  @Trace peerCount: number = 1;
  @Trace hasPresharedKey: boolean = false;
  @Trace persistentKeepalive: number = 0;
  @Trace ovpnSummary?: OvpnSummaryMeta = undefined;
  @Trace meshSummary?: EasyTierSummaryMeta = undefined;
  @Trace tailscaleSummary?: TailscaleSummaryMeta = undefined;
  @Trace openconnectSummary?: OpenConnectSummaryMeta = undefined;
  @Trace createdAt: number = 0;
  @Trace updatedAt: number = 0;

  static fromMeta(meta: StoredProfileMeta): TunnelProfileVM {
    const vm = new TunnelProfileVM();
    vm.id = meta.id;
    vm.name = meta.name;
    vm.protocol = normalizeProtocol(meta.protocol);
    vm.publicKey = meta.publicKey;
    vm.addresses = meta.addresses.slice();
    vm.dns = meta.dns.slice();
    vm.mtu = meta.mtu ?? 0;
    vm.allowedIps = meta.allowedIps.slice();
    vm.endpoint = meta.endpoint;
    vm.peerCount = meta.peerCount;
    vm.hasPresharedKey = meta.hasPresharedKey;
    vm.persistentKeepalive = meta.persistentKeepalive ?? 0;
    vm.ovpnSummary = meta.ovpnSummary;
    vm.meshSummary = meta.meshSummary;
    vm.tailscaleSummary = meta.tailscaleSummary;
    vm.openconnectSummary = meta.openconnectSummary;
    vm.createdAt = meta.createdAt;
    vm.updatedAt = meta.updatedAt;
    return vm;
  }

  toMeta(): StoredProfileMeta {
    return {
      id: this.id,
      name: this.name,
      protocol: this.protocol,
      publicKey: this.publicKey,
      addresses: this.addresses.slice(),
      dns: this.dns.slice(),
      mtu: this.mtu > 0 ? this.mtu : undefined,
      allowedIps: this.allowedIps.slice(),
      endpoint: this.endpoint,
      peerCount: this.peerCount,
      hasPresharedKey: this.hasPresharedKey,
      persistentKeepalive: this.persistentKeepalive > 0 ? this.persistentKeepalive : undefined,
      ovpnSummary: this.ovpnSummary,
      meshSummary: this.meshSummary,
      tailscaleSummary: this.tailscaleSummary,
      openconnectSummary: this.openconnectSummary,
      createdAt: this.createdAt,
      updatedAt: this.updatedAt,
    };
  }
}

const SPARKLINE_SAMPLES: number = 24;

export function createEmptyTrafficHistory(): number[] {
  const arr: number[] = [];
  for (let i = 0; i < SPARKLINE_SAMPLES; i++) {
    arr.push(0);
  }
  return arr;
}

@ObservedV2
export class LiveTelemetryVM {
  @Trace state: number = TunnelState.DISCONNECTED;
  @Trace activeTunnelId: string = '';
  @Trace errorMessage: string = '';
  @Trace rxBytes: number = 0;
  @Trace txBytes: number = 0;
  @Trace rxPackets: number = 0;
  @Trace txPackets: number = 0;
  @Trace rxDrops: number = 0;
  @Trace txDrops: number = 0;
  @Trace decryptErrors: number = 0;
  @Trace handshakes: number = 0;
  @Trace lastHandshakeSec: number = 0;
  @Trace uptimeSec: number = 0;
  @Trace rxRateBps: number = 0;
  @Trace txRateBps: number = 0;
  @Trace endpointResolved: string = '';
  @Trace rttMs: number = -1;
  @Trace virtualIp: string = '';
  @Trace meshPeers: MeshPeerInfo[] = [];
  @Trace trafficHistory: number[] = createEmptyTrafficHistory();
  @Trace trafficVersion: number = 0;

  private prevSampleMs: number = 0;
  private prevRxBytes: number = 0;
  private prevTxBytes: number = 0;
  private hasTrafficSamples: boolean = false;

  applySnapshot(snap: TunnelStatsPayload): void {
    const nowMs = Date.now();
    const sameActive = snap.activeTunnelId === this.activeTunnelId;
    if (
      snap.state === TunnelState.CONNECTED &&
      sameActive &&
      this.prevSampleMs > 0 &&
      nowMs > this.prevSampleMs
    ) {
      const dtSec = (nowMs - this.prevSampleMs) / 1000;
      const dRx = Math.max(0, snap.rxBytes - this.prevRxBytes);
      const dTx = Math.max(0, snap.txBytes - this.prevTxBytes);
      this.rxRateBps = dRx / dtSec;
      this.txRateBps = dTx / dtSec;
    } else if (snap.state !== TunnelState.CONNECTED) {
      this.rxRateBps = 0;
      this.txRateBps = 0;
    }
    this.prevSampleMs = nowMs;
    this.prevRxBytes = snap.rxBytes;
    this.prevTxBytes = snap.txBytes;

    if (snap.state === TunnelState.CONNECTED) {
      const base = sameActive ? this.trafficHistory.slice(1) : createEmptyTrafficHistory().slice(1);
      base.push(Math.max(0, this.rxRateBps + this.txRateBps));
      this.trafficHistory = base;
      this.hasTrafficSamples = true;
      this.trafficVersion += 1;
    } else if (this.hasTrafficSamples) {
      this.trafficHistory = createEmptyTrafficHistory();
      this.hasTrafficSamples = false;
      this.trafficVersion += 1;
    }

    this.state = snap.state;
    this.activeTunnelId = snap.activeTunnelId;
    this.errorMessage = snap.errorMessage;
    this.rxBytes = snap.rxBytes;
    this.txBytes = snap.txBytes;
    this.rxPackets = snap.rxPackets;
    this.txPackets = snap.txPackets;
    this.rxDrops = snap.rxDrops;
    this.txDrops = snap.txDrops;
    this.decryptErrors = snap.decryptErrors;
    this.handshakes = snap.handshakes;
    this.lastHandshakeSec = snap.lastHandshakeSec;
    this.uptimeSec = snap.uptimeSec;
    this.endpointResolved = snap.endpointResolved;
    this.rttMs = snap.rttMs;
    this.virtualIp = snap.virtualIp ?? '';
    this.meshPeers = snap.meshPeers ? snap.meshPeers.slice() : [];
  }

  resetToIdle(): void {
    this.state = TunnelState.DISCONNECTED;
    this.activeTunnelId = '';
    this.errorMessage = '';
    this.rxRateBps = 0;
    this.txRateBps = 0;
    this.uptimeSec = 0;
    this.rttMs = -1;
    this.virtualIp = '';
    this.meshPeers = [];
    this.prevSampleMs = 0;
    if (this.hasTrafficSamples) {
      this.trafficHistory = createEmptyTrafficHistory();
      this.hasTrafficSamples = false;
      this.trafficVersion += 1;
    }
  }
}

export function createEmptyStats(tunnelId: string = ''): TunnelStatsPayload {
  return {
    state: TunnelState.DISCONNECTED,
    stateName: 'disconnected',
    errorCode: 0,
    errorMessage: '',
    rxBytes: 0,
    txBytes: 0,
    rxPackets: 0,
    txPackets: 0,
    rxDrops: 0,
    txDrops: 0,
    decryptErrors: 0,
    handshakes: 0,
    lastHandshakeSec: 0,
    connectedAtSec: 0,
    uptimeSec: 0,
    peerCount: 0,
    endpointResolved: '',
    rttMs: -1,
    activeTunnelId: tunnelId,
  };
}

export function getStateLabel(state: number): string {
  switch (state) {
    case TunnelState.PREPARING:
      return '准备中';
    case TunnelState.CONNECTING:
      return '连接中';
    case TunnelState.CONNECTED:
      return '已连接';
    case TunnelState.RECONNECTING:
      return '重连中';
    case TunnelState.STOPPING:
      return '断开中';
    case TunnelState.FAILED:
      return '连接失败';
    default:
      return '未连接';
  }
}

export function getStateColor(state: number): Resource {
  switch (state) {
    case TunnelState.CONNECTED:
      return $r('app.color.status_connected');
    case TunnelState.PREPARING:
    case TunnelState.CONNECTING:
    case TunnelState.RECONNECTING:
    case TunnelState.STOPPING:
      return $r('app.color.status_pending');
    case TunnelState.FAILED:
      return $r('app.color.status_failed');
    default:
      return $r('app.color.status_idle');
  }
}

export function getStateSoftColor(state: number): Resource {
  switch (state) {
    case TunnelState.CONNECTED:
      return $r('app.color.status_connected_soft');
    case TunnelState.PREPARING:
    case TunnelState.CONNECTING:
    case TunnelState.RECONNECTING:
    case TunnelState.STOPPING:
      return $r('app.color.status_pending_soft');
    case TunnelState.FAILED:
      return $r('app.color.status_failed_soft');
    default:
      return $r('app.color.status_idle_soft');
  }
}

export function isBusyState(state: number): boolean {
  return (
    state === TunnelState.PREPARING ||
    state === TunnelState.CONNECTING ||
    state === TunnelState.RECONNECTING ||
    state === TunnelState.STOPPING
  );
}

export function formatBytes(bytes: number): string {
  if (bytes < 1024) {
    return `${Math.max(0, Math.round(bytes))} B`;
  }
  const kb = bytes / 1024;
  if (kb < 1024) {
    return `${kb.toFixed(kb >= 100 ? 0 : 1)} KB`;
  }
  const mb = kb / 1024;
  if (mb < 1024) {
    return `${mb.toFixed(mb >= 100 ? 1 : 2)} MB`;
  }
  return `${(mb / 1024).toFixed(2)} GB`;
}

export function formatRate(bps: number): string {
  if (bps < 1024) {
    return `${Math.max(0, Math.round(bps))} B/s`;
  }
  const kbps = bps / 1024;
  if (kbps < 1024) {
    return `${kbps.toFixed(kbps >= 100 ? 0 : 1)} KB/s`;
  }
  return `${(kbps / 1024).toFixed(2)} MB/s`;
}

export function formatDuration(seconds: number): string {
  const total = Math.max(0, Math.floor(seconds));
  const h = Math.floor(total / 3600);
  const m = Math.floor((total % 3600) / 60);
  const s = total % 60;
  const pad = (n: number): string => (n < 10 ? `0${n}` : `${n}`);
  if (h > 0) {
    return `${pad(h)}:${pad(m)}:${pad(s)}`;
  }
  return `${pad(m)}:${pad(s)}`;
}

export function formatDurationHms(seconds: number): string {
  const total = Math.max(0, Math.floor(seconds));
  const h = Math.floor(total / 3600);
  const m = Math.floor((total % 3600) / 60);
  const s = total % 60;
  const pad = (n: number): string => (n < 10 ? `0${n}` : `${n}`);
  return `${pad(h)}:${pad(m)}:${pad(s)}`;
}

export function isFullTunnel(allowedIps: string[]): boolean {
  for (let i = 0; i < allowedIps.length; i++) {
    const cidr = allowedIps[i].trim();
    if (cidr === '0.0.0.0/0' || cidr === '::/0') {
      return true;
    }
  }
  return false;
}

export function formatHandshakeAgo(lastHandshakeSec: number): string {
  if (lastHandshakeSec <= 0) {
    return '尚未握手';
  }
  const nowSec = Math.floor(Date.now() / 1000);
  const diff = Math.max(0, nowSec - lastHandshakeSec);
  if (diff < 5) {
    return '刚刚';
  }
  if (diff < 60) {
    return `${diff} 秒前`;
  }
  if (diff < 3600) {
    return `${Math.floor(diff / 60)} 分钟前`;
  }
  return `${Math.floor(diff / 3600)} 小时前`;
}

export function shortKey(key: string): string {
  if (!key || key.length <= 16) {
    return key;
  }
  return `${key.slice(0, 8)}...${key.slice(key.length - 6)}`;
}
