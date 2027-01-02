import { fileIo as fs } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { hilog } from '@kit.PerformanceAnalysisKit';
import wg from 'libwg.so';
import {
  EasyTierSummaryMeta,
  ManualTunnelDraft,
  normalizeProtocol,
  OcCredentialsPayload,
  OpenConnectSummaryMeta,
  OvpnCredentialsPayload,
  OvpnSummaryMeta,
  ParseConfigResponse,
  ParseProfileResponse,
  StoredProfileMeta,
  TailscaleSummaryMeta,
  TunnelProtocol,
} from '../models/TunnelModels';
import { SecretVault } from './SecretVault';

const DOMAIN: number = 0x2026;
const TAG: string = 'ProfileRepo';

const PROFILES_FILE: string = 'profiles.json';
const ACTIVE_POINTER_FILE: string = 'active_tunnel.json';

interface ActivePointer {
  tunnelId: string;
  selectedAt: number;
  runningHint?: boolean;
}

async function atomicWriteText(targetPath: string, content: string): Promise<void> {
  const encoder = util.TextEncoder.create();
  const bytes = encoder.encodeInto(content);
  const tmpPath = `${targetPath}.tmp`;
  const file = await fs.open(tmpPath, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
  try {
    await fs.write(file.fd, bytes.buffer as ArrayBuffer, { offset: bytes.byteOffset, length: bytes.byteLength });
    await fs.fsync(file.fd);
  } finally {
    await fs.close(file);
  }
  await fs.rename(tmpPath, targetPath);
}

async function readTextIfExists(targetPath: string): Promise<string | null> {
  try {
    const exists = await fs.access(targetPath);
    if (!exists) {
      return null;
    }
    const st = await fs.stat(targetPath);
    if (st.size <= 0) {
      return null;
    }
    const buf = new ArrayBuffer(st.size);
    const file = await fs.open(targetPath, fs.OpenMode.READ_ONLY);
    try {
      await fs.read(file.fd, buf, { offset: 0, length: st.size });
    } finally {
      await fs.close(file);
    }
    const decoder = util.TextDecoder.create('utf-8');
    return decoder.decodeToString(new Uint8Array(buf));
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'readTextIfExists failed: %{public}s', JSON.stringify(e));
    return null;
  }
}

export function buildConfFromDraft(draft: ManualTunnelDraft): string {
  const lines: string[] = [];
  lines.push('[Interface]');
  lines.push(`PrivateKey = ${draft.privateKey.trim()}`);
  lines.push(`Address = ${draft.address.trim()}`);
  if (draft.dns.trim().length > 0) {
    lines.push(`DNS = ${draft.dns.trim()}`);
  }
  if (draft.mtu.trim().length > 0) {
    lines.push(`MTU = ${draft.mtu.trim()}`);
  }
  lines.push('');
  lines.push('[Peer]');
  lines.push(`PublicKey = ${draft.peerPublicKey.trim()}`);
  if (draft.presharedKey.trim().length > 0) {
    lines.push(`PresharedKey = ${draft.presharedKey.trim()}`);
  }
  lines.push(`AllowedIPs = ${draft.allowedIps.trim()}`);
  if (draft.endpoint.trim().length > 0) {
    lines.push(`Endpoint = ${draft.endpoint.trim()}`);
  }
  if (draft.persistentKeepalive.trim().length > 0) {
    lines.push(`PersistentKeepalive = ${draft.persistentKeepalive.trim()}`);
  }
  return lines.join('\n') + '\n';
}

export function extractDraftFromConf(name: string, confText: string): ManualTunnelDraft {
  const draft: ManualTunnelDraft = {
    name: name,
    privateKey: '',
    address: '',
    dns: '',
    mtu: '',
    peerPublicKey: '',
    presharedKey: '',
    allowedIps: '',
    endpoint: '',
    persistentKeepalive: '',
  };
  let section: string = '';
  let peerIndex: number = 0;
  const lines = confText.split(/\r?\n/);
  for (const raw of lines) {
    const trimmed = raw.trim();
    if (!trimmed || trimmed.startsWith('#') || trimmed.startsWith(';')) {
      continue;
    }
    if (trimmed.startsWith('[') && trimmed.endsWith(']')) {
      section = trimmed.slice(1, trimmed.length - 1).trim().toLowerCase();
      if (section === 'peer') {
        peerIndex += 1;
      }
      continue;
    }
    const eq = trimmed.indexOf('=');
    if (eq < 0) {
      continue;
    }
    const key = trimmed.slice(0, eq).trim().toLowerCase();
    const val = trimmed.slice(eq + 1).trim();
    if (section === 'interface') {
      if (key === 'privatekey') draft.privateKey = val;
      else if (key === 'address') draft.address = val;
      else if (key === 'dns') draft.dns = val;
      else if (key === 'mtu') draft.mtu = val;
    } else if (section === 'peer' && peerIndex === 1) {
      // Strictly parse ONLY the first [Peer] block so Peer 2..N fields never bleed into Peer 1.
      if (key === 'publickey') draft.peerPublicKey = val;
      else if (key === 'presharedkey') draft.presharedKey = val;
      else if (key === 'allowedips') draft.allowedIps = val;
      else if (key === 'endpoint') draft.endpoint = val;
      else if (key === 'persistentkeepalive') draft.persistentKeepalive = val;
    }
  }
  return draft;
}

/**
 * Strip userinfo (`user:pass@`), path, query (`?token=...`), and fragment (`#...`)
 * from an EasyTier peer URI before writing plaintext metadata to `profiles.json`.
 */
export function sanitizePeerUri(raw: string): string {
  const trimmed = raw.trim();
  const sepIdx = trimmed.indexOf('://');
  if (sepIdx <= 0) {
    return trimmed;
  }
  const scheme = trimmed.slice(0, sepIdx).toLowerCase();
  const rest = trimmed.slice(sepIdx + 3);
  let authorityEnd = rest.length;
  for (let i = 0; i < rest.length; i++) {
    const ch = rest[i];
    if (ch === '/' || ch === '?' || ch === '#') {
      authorityEnd = i;
      break;
    }
  }
  const authority = rest.slice(0, authorityEnd);
  const atIdx = authority.lastIndexOf('@');
  const hostPort = (atIdx >= 0 ? authority.slice(atIdx + 1) : authority).trim();
  return hostPort.length > 0 ? `${scheme}://${hostPort}` : '';
}

function sanitizeEasyTierSummary(raw: EasyTierSummaryMeta): EasyTierSummaryMeta {
  const safePeers = Array.isArray(raw.peerUrls)
    ? raw.peerUrls.map((u: string): string => sanitizePeerUri(u)).filter((u: string): boolean => u.length > 0)
    : [];
  return {
    networkName: raw.networkName,
    hasSecret: raw.hasSecret,
    dhcp: raw.dhcp,
    virtualIpv4: raw.virtualIpv4,
    networkLength: raw.networkLength,
    peerUrls: safePeers,
    peerCount: safePeers.length > 0 ? safePeers.length : raw.peerCount,
    hostname: raw.hostname,
    proxyCidrs: Array.isArray(raw.proxyCidrs) ? raw.proxyCidrs.slice() : [],
    routes: Array.isArray(raw.routes) ? raw.routes.slice() : [],
    mtu: raw.mtu,
  };
}

/**
 * Single-writer metadata repository in the main UI process.
 * Metadata (`profiles.json`) stores zero secrets; full WireGuard `.conf`
 * payloads are encrypted with HUKS AES-256-GCM via SecretVault.
 */
export class ProfileRepository {
  private filesDir: string;
  private vault: SecretVault;

  constructor(appFilesDir: string) {
    this.filesDir = appFilesDir;
    this.vault = new SecretVault(appFilesDir);
  }

  private profilesPath(): string {
    return `${this.filesDir}/${PROFILES_FILE}`;
  }

  private activePointerPath(): string {
    return `${this.filesDir}/${ACTIVE_POINTER_FILE}`;
  }

  async list(): Promise<StoredProfileMeta[]> {
    const raw = await readTextIfExists(this.profilesPath());
    if (!raw) {
      return [];
    }
    try {
      const parsed = JSON.parse(raw) as StoredProfileMeta[];
      if (!Array.isArray(parsed)) {
        return [];
      }
      return parsed.map((item: StoredProfileMeta): StoredProfileMeta => {
        item.protocol = normalizeProtocol(item.protocol);
        if (item.protocol === 'easytier') {
          if (item.endpoint) {
            item.endpoint = sanitizePeerUri(item.endpoint);
          }
          if (item.meshSummary) {
            item.meshSummary = sanitizeEasyTierSummary(item.meshSummary);
          }
        }
        if (item.protocol === 'tailscale') {
          if (item.endpoint) {
            item.endpoint = sanitizePeerUri(item.endpoint);
          }
          if (item.tailscaleSummary?.controlUrl) {
            item.tailscaleSummary.controlUrl = sanitizePeerUri(item.tailscaleSummary.controlUrl);
          }
        }
        if (item.protocol === 'openconnect') {
          if (item.endpoint) {
            item.endpoint = sanitizePeerUri(item.endpoint);
          }
          if (item.openconnectSummary?.serverUrl) {
            item.openconnectSummary.serverUrl = sanitizePeerUri(item.openconnectSummary.serverUrl);
          }
        }
        return item;
      });
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'profiles.json parse error: %{public}s', JSON.stringify(e));
      return [];
    }
  }

  async saveMetadataList(list: StoredProfileMeta[]): Promise<void> {
    await atomicWriteText(this.profilesPath(), JSON.stringify(list));
  }

  async parseAndValidate(confText: string): Promise<ParseConfigResponse> {
    const raw = await wg.parseConfig(confText);
    return JSON.parse(raw) as ParseConfigResponse;
  }

  async parseProtocolProfile(protocol: TunnelProtocol, rawText: string): Promise<ParseProfileResponse> {
    const raw = await wg.parseProfile(protocol, rawText);
    return JSON.parse(raw) as ParseProfileResponse;
  }

  async createOpenVpnProfile(
    name: string,
    ovpnText: string,
    creds?: OvpnCredentialsPayload
  ): Promise<StoredProfileMeta> {
    const parsed = await this.parseProtocolProfile('openvpn', ovpnText);
    if (!parsed.ok || !parsed.summary) {
      throw new Error(parsed.error || 'OpenVPN 配置校验失败');
    }
    const cleanName = name.trim();
    if (!cleanName) {
      throw new Error('请输入隧道名称');
    }
    const summary = parsed.summary as OvpnSummaryMeta;
    const now = Date.now();
    const id = `ovpn_${now.toString(36)}_${Math.floor(Math.random() * 100000).toString(36)}`;
    const meta: StoredProfileMeta = {
      id: id,
      name: cleanName,
      protocol: 'openvpn',
      publicKey: '',
      addresses: [],
      dns: [],
      allowedIps: [],
      endpoint: summary.primaryHost ? `${summary.primaryHost}:${summary.primaryPort}` : '',
      peerCount: summary.remotes.length,
      hasPresharedKey: summary.hasTlsCrypt || summary.hasTlsAuth,
      ovpnSummary: summary,
      createdAt: now,
      updatedAt: now,
    };
    await this.vault.saveEncryptedConfig(id, ovpnText);
    if (creds && (creds.username || creds.password || creds.privateKeyPassword)) {
      await this.vault.saveEncryptedCredentials(id, JSON.stringify(creds));
    }
    const list = await this.list();
    list.unshift(meta);
    await this.saveMetadataList(list);
    return meta;
  }

  async createEasyTierProfile(name: string, configJsonOrToml: string): Promise<StoredProfileMeta> {
    const parsed = await this.parseProtocolProfile('easytier', configJsonOrToml);
    if (!parsed.ok || !parsed.summary) {
      throw new Error(parsed.error || 'EasyTier 配置校验失败');
    }
    const cleanName = name.trim();
    if (!cleanName) {
      throw new Error('请输入组网名称');
    }
    const summary = sanitizeEasyTierSummary(parsed.summary as EasyTierSummaryMeta);
    const now = Date.now();
    const id = `et_${now.toString(36)}_${Math.floor(Math.random() * 100000).toString(36)}`;
    const addresses: string[] = (!summary.dhcp && summary.virtualIpv4)
      ? [`${summary.virtualIpv4}/${summary.networkLength || 24}`]
      : ['DHCP 自动分配'];
    const meta: StoredProfileMeta = {
      id: id,
      name: cleanName,
      protocol: 'easytier',
      publicKey: '',
      addresses: addresses,
      dns: [],
      mtu: summary.mtu,
      allowedIps: summary.proxyCidrs.slice(),
      endpoint: summary.peerUrls.length > 0 ? sanitizePeerUri(summary.peerUrls[0]) : '',
      peerCount: summary.peerCount,
      hasPresharedKey: summary.hasSecret,
      meshSummary: summary,
      createdAt: now,
      updatedAt: now,
    };
    await this.vault.saveEncryptedConfig(id, configJsonOrToml);
    const list = await this.list();
    list.unshift(meta);
    await this.saveMetadataList(list);
    return meta;
  }

  async readOpenVpnCredentials(id: string): Promise<OvpnCredentialsPayload | null> {
    const raw = await this.vault.loadDecryptedCredentials(id);
    if (!raw) {
      return null;
    }
    try {
      return JSON.parse(raw) as OvpnCredentialsPayload;
    } catch (_) {
      return null;
    }
  }

  async updateOpenVpnCredentials(id: string, creds: OvpnCredentialsPayload): Promise<void> {
    await this.vault.saveEncryptedCredentials(id, JSON.stringify(creds));
  }

  async createTailscaleProfile(name: string, configJson: string): Promise<StoredProfileMeta> {
    const parsed = await this.parseProtocolProfile('tailscale', configJson);
    if (!parsed.ok || !parsed.summary) {
      throw new Error(parsed.error || 'Tailscale 配置校验失败');
    }
    const cleanName = name.trim();
    if (!cleanName) {
      throw new Error('请输入组网名称');
    }
    const raw = parsed.summary as TailscaleSummaryMeta;
    const summary: TailscaleSummaryMeta = {
      controlUrl: sanitizePeerUri(raw.controlUrl),
      controlHost: raw.controlHost,
      isHeadscale: raw.isHeadscale,
      hasAuthKey: raw.hasAuthKey,
      acceptRoutes: raw.acceptRoutes,
      acceptDns: raw.acceptDns,
      exitNodeId: raw.exitNodeId,
      exitNodeIp: raw.exitNodeIp,
      hostname: raw.hostname,
    };
    const now = Date.now();
    const id = `ts_${now.toString(36)}_${Math.floor(Math.random() * 100000).toString(36)}`;
    const meta: StoredProfileMeta = {
      id: id,
      name: cleanName,
      protocol: 'tailscale',
      publicKey: '',
      addresses: [],
      dns: summary.acceptDns ? ['100.100.100.100'] : [],
      allowedIps: summary.acceptRoutes ? ['子网路由'] : [],
      endpoint: summary.controlUrl,
      peerCount: 0,
      hasPresharedKey: summary.hasAuthKey,
      tailscaleSummary: summary,
      createdAt: now,
      updatedAt: now,
    };
    await this.vault.saveEncryptedConfig(id, configJson);
    const list = await this.list();
    list.unshift(meta);
    await this.saveMetadataList(list);
    return meta;
  }

  async createOpenConnectProfile(
    name: string,
    configJson: string,
    creds?: OcCredentialsPayload
  ): Promise<StoredProfileMeta> {
    const parsed = await this.parseProtocolProfile('openconnect', configJson);
    if (!parsed.ok || !parsed.summary) {
      throw new Error(parsed.error || 'OpenConnect 配置校验失败');
    }
    const cleanName = name.trim();
    if (!cleanName) {
      throw new Error('请输入隧道名称');
    }
    const raw = parsed.summary as OpenConnectSummaryMeta;
    const safeUrl = sanitizePeerUri(raw.serverUrl);
    const summary: OpenConnectSummaryMeta = {
      serverUrl: safeUrl,
      host: raw.host,
      port: raw.port,
      path: raw.path,
      authGroup: raw.authGroup,
      username: raw.username,
      trustedSha256: raw.trustedSha256,
      allowDtls: raw.allowDtls,
    };
    const now = Date.now();
    const id = `oc_${now.toString(36)}_${Math.floor(Math.random() * 100000).toString(36)}`;
    const meta: StoredProfileMeta = {
      id: id,
      name: cleanName,
      protocol: 'openconnect',
      publicKey: '',
      addresses: [],
      dns: [],
      allowedIps: [],
      endpoint: safeUrl,
      peerCount: 1,
      hasPresharedKey: Boolean(creds?.clientCertPem),
      openconnectSummary: summary,
      createdAt: now,
      updatedAt: now,
    };
    await this.vault.saveEncryptedConfig(id, configJson);
    if (creds && (creds.username || creds.password || creds.privateKeyPassword || creds.clientCertPem)) {
      await this.vault.saveEncryptedCredentials(id, JSON.stringify(creds));
    }
    const list = await this.list();
    list.unshift(meta);
    await this.saveMetadataList(list);
    return meta;
  }

  async updateOpenConnectTrustedCert(id: string, sha256: string): Promise<void> {
    const list = await this.list();
    const idx = list.findIndex((p) => p.id === id);
    if (idx < 0 || !list[idx].openconnectSummary) {
      return;
    }
    // Persist inside encrypted config FIRST so reconnects and clears actually take effect.
    const rawCfg = await this.vault.loadDecryptedConfig(id);
    const cfgObj = JSON.parse(rawCfg) as Record<string, Object>;
    cfgObj['trustedSha256'] = sha256;
    await this.vault.saveEncryptedConfig(id, JSON.stringify(cfgObj));

    list[idx].openconnectSummary!.trustedSha256 = sha256;
    list[idx].updatedAt = Date.now();
    await this.saveMetadataList(list);
  }

  async readOpenConnectCredentials(id: string): Promise<OcCredentialsPayload | null> {
    const raw = await this.vault.loadDecryptedCredentials(id);
    if (!raw) {
      return null;
    }
    try {
      return JSON.parse(raw) as OcCredentialsPayload;
    } catch (_) {
      return null;
    }
  }

  async updateOpenConnectCredentials(id: string, creds: OcCredentialsPayload): Promise<void> {
    const existing = await this.readOpenConnectCredentials(id);
    const merged: OcCredentialsPayload = {
      username: creds.username,
      password: creds.password,
      privateKeyPassword: creds.privateKeyPassword || existing?.privateKeyPassword,
      authGroup: creds.authGroup,
      clientCertPem: creds.clientCertPem || existing?.clientCertPem,
      clientKeyPem: creds.clientKeyPem || existing?.clientKeyPem,
    };
    await this.vault.saveEncryptedCredentials(id, JSON.stringify(merged));
    const list = await this.list();
    const idx = list.findIndex((p) => p.id === id);
    if (idx >= 0) {
      list[idx].hasPresharedKey = Boolean(merged.clientCertPem);
      if (list[idx].openconnectSummary) {
        list[idx].openconnectSummary!.authGroup = merged.authGroup ?? '';
        list[idx].openconnectSummary!.username = merged.username ?? '';
      }
      list[idx].updatedAt = Date.now();
      await this.saveMetadataList(list);
    }
  }

  async createProfile(name: string, confText: string): Promise<StoredProfileMeta> {
    const parsed = await this.parseAndValidate(confText);
    if (!parsed.ok || !parsed.summary) {
      throw new Error(parsed.error || '配置校验失败');
    }
    const cleanName = name.trim();
    if (!cleanName) {
      throw new Error('请输入隧道名称');
    }
    const now = Date.now();
    const id = `wg_${now.toString(36)}_${Math.floor(Math.random() * 100000).toString(36)}`;
    const firstPeer = parsed.summary.peers[0];
    const meta: StoredProfileMeta = {
      id: id,
      name: cleanName,
      protocol: 'wireguard',
      publicKey: parsed.summary.publicKey,
      addresses: parsed.summary.addresses,
      dns: parsed.summary.dns,
      mtu: parsed.summary.mtu,
      allowedIps: firstPeer ? firstPeer.allowedIps : [],
      endpoint: firstPeer && firstPeer.endpoint ? firstPeer.endpoint : '',
      peerCount: parsed.summary.peers.length,
      hasPresharedKey: parsed.summary.peers.some((p) => p.hasPresharedKey),
      persistentKeepalive: firstPeer ? firstPeer.persistentKeepalive : undefined,
      createdAt: now,
      updatedAt: now,
    };

    // Encrypt secret payload FIRST before committing metadata
    await this.vault.saveEncryptedConfig(id, confText);
    const list = await this.list();
    list.unshift(meta);
    await this.saveMetadataList(list);
    return meta;
  }

  async updateProfile(id: string, name: string, confText: string): Promise<StoredProfileMeta> {
    const parsed = await this.parseAndValidate(confText);
    if (!parsed.ok || !parsed.summary) {
      throw new Error(parsed.error || '配置校验失败');
    }
    const cleanName = name.trim();
    if (!cleanName) {
      throw new Error('请输入隧道名称');
    }
    const list = await this.list();
    const idx = list.findIndex((p) => p.id === id);
    if (idx < 0) {
      throw new Error('未找到对应的隧道配置');
    }
    const firstPeer = parsed.summary.peers[0];
    const updated: StoredProfileMeta = {
      id: id,
      name: cleanName,
      protocol: 'wireguard',
      publicKey: parsed.summary.publicKey,
      addresses: parsed.summary.addresses,
      dns: parsed.summary.dns,
      mtu: parsed.summary.mtu,
      allowedIps: firstPeer ? firstPeer.allowedIps : [],
      endpoint: firstPeer && firstPeer.endpoint ? firstPeer.endpoint : '',
      peerCount: parsed.summary.peers.length,
      hasPresharedKey: parsed.summary.peers.some((p) => p.hasPresharedKey),
      persistentKeepalive: firstPeer ? firstPeer.persistentKeepalive : undefined,
      createdAt: list[idx].createdAt,
      updatedAt: Date.now(),
    };
    await this.vault.saveEncryptedConfig(id, confText);
    list[idx] = updated;
    await this.saveMetadataList(list);
    return updated;
  }

  async deleteProfile(id: string): Promise<void> {
    const list = await this.list();
    const next = list.filter((p) => p.id !== id);
    await this.saveMetadataList(next);
    await this.vault.deleteSecret(id);
    const activeId = await this.getActiveTunnelId();
    if (activeId === id) {
      await this.clearActiveTunnelId();
    }
  }

  async readDecryptedConfig(id: string): Promise<string> {
    return await this.vault.loadDecryptedConfig(id);
  }

  async setActiveTunnelId(tunnelId: string, runningHint?: boolean): Promise<void> {
    const prev = await this.readActivePointer();
    const pointer: ActivePointer = {
      tunnelId: tunnelId,
      selectedAt: Date.now(),
      runningHint: runningHint !== undefined ? runningHint : (prev?.runningHint ?? false),
    };
    await atomicWriteText(this.activePointerPath(), JSON.stringify(pointer));
  }

  async setRunningHint(running: boolean): Promise<void> {
    const prev = await this.readActivePointer();
    const pointer: ActivePointer = {
      tunnelId: prev?.tunnelId ?? '',
      selectedAt: Date.now(),
      runningHint: running,
    };
    await atomicWriteText(this.activePointerPath(), JSON.stringify(pointer));
  }

  async getRunningHint(): Promise<boolean> {
    const prev = await this.readActivePointer();
    return prev?.runningHint === true;
  }

  private async readActivePointer(): Promise<ActivePointer | null> {
    const raw = await readTextIfExists(this.activePointerPath());
    if (!raw) {
      return null;
    }
    try {
      return JSON.parse(raw) as ActivePointer;
    } catch (_) {
      return null;
    }
  }

  async getActiveTunnelId(): Promise<string> {
    const pointer = await this.readActivePointer();
    return pointer?.tunnelId ?? '';
  }

  async clearActiveTunnelId(): Promise<void> {
    await atomicWriteText(this.activePointerPath(), JSON.stringify({ tunnelId: '', selectedAt: Date.now(), runningHint: false }));
  }
}
