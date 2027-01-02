import {
  APP_LICENSE_NAME,
  APP_NAME,
  APP_VERSION_DISPLAY,
  BUNDLE_NAME,
  DEVELOPER_NAME,
  LEGAL_EFFECTIVE_DATE,
  PRIVACY_POLICY_VERSION,
  REPO_URL,
  SUPPORT_EMAIL,
} from '../constants/AppBrandConfig';

export type LegalDocumentKind = 'privacy' | 'terms' | 'licenses';

export interface LegalSection {
  heading: string;
  body: string;
}

export interface LegalDocumentData {
  title: string;
  updatedAt: string;
  sections: LegalSection[];
}

export function getLegalDocument(kind: LegalDocumentKind): LegalDocumentData {
  if (kind === 'terms') {
    return getUserAgreement();
  }
  if (kind === 'licenses') {
    return getOpenSourceLicenses();
  }
  return getPrivacyPolicy();
}

function getPrivacyPolicy(): LegalDocumentData {
  return {
    title: '隐私政策',
    updatedAt: `版本 v${PRIVACY_POLICY_VERSION} · 生效日期：${LEGAL_EFFECTIVE_DATE} · ${APP_VERSION_DISPLAY}`,
    sections: [
      {
        heading: '一、应用定位与零服务器承诺',
        body: `${APP_NAME}（包名：${BUNDLE_NAME}，开发者：${DEVELOPER_NAME}）是一款支持开源 WireGuard、OpenVPN、EasyTier、Tailscale/Headscale 与 OpenConnect 协议的 HarmonyOS 原生客户端，面向企业远程办公、NAS 内网访问与异地组网场景。\n\n本应用无内置服务器、无用户账号系统、不接入任何第三方广告、统计或行为追踪 SDK。开发者不会收集、上传、存储或中转您的任何网络流量、配置文件、私钥或连接日志。`,
      },
      {
        heading: '二、VPN 扩展能力与密钥安全存储',
        body: '• VPN 扩展能力（VpnExtensionAbility）：仅在您主动点击「连接」并经系统弹窗授权后启动，用于建立到您自行配置的 WireGuard、OpenVPN、OpenConnect 网关或 EasyTier、Tailscale/Headscale 组网节点的加密隧道，所有流量仅在您的设备与您指定的节点之间传输。\n• 私钥与配置加密：您导入或创建的隧道私钥、预共享密钥、证书、AuthKey、节点状态、账号密码及完整配置（.conf / .ovpn / .toml / .json）仅保存于本机应用沙箱内，并使用 HarmonyOS 硬件级密钥库（HUKS AES-256-GCM）加密保护；交互式认证响应（如动态口令 / 单次密码）仅在同应用 UID 本地 IPC 通道内单次传递并即用即清，不会通过网络或第三方离开本机。\n• 脱敏诊断日志：仅在内存中保留有限条数运行状态日志，不包含私钥、密码、AuthKey、Cookie 或预共享密钥；未经您主动复制或导出，日志不会离开设备。',
      },
      {
        heading: '三、系统权限与安全控件使用说明',
        body: '本应用遵循权限最小化原则，不申请任何受限 ACL 权限，不申请相机、相册读写、位置、通讯录或麦克风权限：\n• INTERNET：仅用于向您配置的 WireGuard / OpenVPN / OpenConnect 网关或 EasyTier / Tailscale / Headscale 节点建立加密连接及必要的域名解析。\n• GET_NETWORK_INFO：感知 Wi-Fi / 蜂窝 / 以太网切换状态，用于隧道状态展示与重连。\n• KEEP_BACKGROUND_RUNNING：在隧道连接期间维持长时任务（DATA_TRANSFER）通知，提升后台连接稳定性。\n• 扫码、二维码识别、文件与客户端证书导入导出、剪贴板读取与保存相册均通过系统扫一扫、系统选择器与安全控件按需触发。',
      },
      {
        heading: '四、本地数据管理与删除',
        body: '您可以在隧道详情页随时删除任意隧道配置，相关 HUKS 加密文件将同步清除；您也可通过系统设置清除应用数据或卸载本应用，以彻底删除全部本地存储。',
      },
      {
        heading: '五、政策更新与联系我们',
        body: `若本隐私政策发生实质性变更，我们将在应用内通过更新版本号重新提示并征得您的同意。\n\n开发者：${DEVELOPER_NAME}\n联系邮箱：${SUPPORT_EMAIL}\n项目地址：${REPO_URL}`,
      },
    ],
  };
}

function getUserAgreement(): LegalDocumentData {
  return {
    title: '用户协议',
    updatedAt: `版本 v${PRIVACY_POLICY_VERSION} · 生效日期：${LEGAL_EFFECTIVE_DATE} · ${APP_VERSION_DISPLAY}`,
    sections: [
      {
        heading: '一、服务说明',
        body: `${APP_NAME}（包名：${BUNDLE_NAME}，开发者：${DEVELOPER_NAME}）是一款纯客户端开源协议工具，仅用于管理与连接您自有或获授权访问的 WireGuard、OpenVPN、OpenConnect 网关及 EasyTier、Tailscale/Headscale 私有异地组网。本应用不提供任何公共节点、账号订阅或流量中转服务。`,
      },
      {
        heading: '二、合法合规使用义务',
        body: '1. 您需自行准备并合法维护所要连接的 WireGuard / OpenVPN / OpenConnect 服务端或 EasyTier / Tailscale / Headscale 私有组网资源。\n2. 您承诺严格遵守所在国家或地区的法律法规（包括《网络安全法》《数据安全法》等），仅将本应用用于合法的内网办公、家庭网络互联、开发测试及安全远程访问，不得利用本应用从事任何违法违规或危害网络安全的活动。',
      },
      {
        heading: '三、密钥保管与风险提示',
        body: '导出的配置文件（.conf / .ovpn / .toml）或分享的二维码可能包含明文私钥、证书或预共享密钥。在您执行导出、保存二维码或系统分享前，应用会进行二次确认提示。请妥善保管相关凭证，避免在不安全渠道传播。',
      },
      {
        heading: '四、知识产权与免责声明',
        body: `本应用客户端源码基于 ${APP_LICENSE_NAME} 开源协议发布。WireGuard® 是 Jason A. Donenfeld 的注册商标，OpenVPN® 是 OpenVPN Inc. 的注册商标，Tailscale® 是 Tailscale Inc. 的注册商标；本应用为兼容上述公开协议及 EasyTier、Headscale、OpenConnect 协议的独立开源客户端，与各官方无隶属或背书关系。\n\n本应用按“现状”提供，开发者不对您自行配置的节点可用性、第三方网络质量或因配置不当导致的连接中断承担责任。`,
      },
      {
        heading: '五、协议生效与联系方式',
        body: `您在首次启动时点击「同意并继续」即表示已阅读并接受本协议与《隐私政策》；如不同意，可点击「不同意并退出」。本协议适用中华人民共和国法律法规。\n\n联系邮箱：${SUPPORT_EMAIL}`,
      },
    ],
  };
}

function getOpenSourceLicenses(): LegalDocumentData {
  return {
    title: '开源许可声明',
    updatedAt: `${APP_NAME} · ${APP_LICENSE_NAME} · 依 rust/Cargo.lock、engines/ts-engine/go.mod 与 scripts/build-openconnect.sh 如实列示`,
    sections: [
      {
        heading: 'WireNext 客户端主体',
        body: `${APP_NAME} 客户端代码及 Rust NAPI 适配层采用 ${APP_LICENSE_NAME} 许可协议。\n项目地址：${REPO_URL}`,
      },
      {
        heading: '核心隧道与密码学依赖',
        body: '• boringtun (0.7.1) — BSD-3-Clause\n  Cloudflare 开源的用户态 WireGuard 协议实现。\n• openvpn-connect-rs (0.1.2) — MPL-2.0\n  https://github.com/networks-rs/openvpn-connect-rs\n  OpenVPN 3 Core 的 Rust 安全绑定（独立动态库 libovpn_engine.so）。\n• OpenVPN 3 Core (3.11.7) — MPL-2.0（双许可 AGPL-3.0 / MPL-2.0，本项目选用 MPL-2.0）\n  https://github.com/OpenVPN/openvpn3\n• Asio (1.24.0) — BSL-1.0\n  https://github.com/chriskohlhoff/asio\n• lz4 (1.10.0) — BSD-2-Clause\n  https://github.com/lz4/lz4\n• EasyTier (v2.7.2) — LGPL-3.0\n  https://github.com/EasyTier/EasyTier\n  去中心化 Mesh 组网引擎（独立动态库 libet_engine.so）。\n• Tailscale (v1.106.8) — BSD-3-Clause\n  https://github.com/tailscale/tailscale\n  私有异地组网与 Headscale 兼容控制面引擎（独立动态库 libts_engine.so）。\n• wireguard-go — MIT / BSD-3-Clause\n  https://github.com/tailscale/wireguard-go\n  Tailscale 引擎内置的用户态 WireGuard 数据面。\n• OpenConnect (v9.21) — LGPL-2.1\n  https://gitlab.com/openconnect/openconnect\n  Cisco AnyConnect / ocserv 兼容引擎（独立动态库 liboc_engine.so，动态链接边界隔离）。\n• OpenSSL (3.5.10) — Apache-2.0\n  https://www.openssl.org/\n  OpenConnect 引擎 TLS / DTLS 1.2 密码学实现。\n• libxml2 (2.15.4) — MIT\n  https://gitlab.gnome.org/GNOME/libxml2\n  OpenConnect XML 表单解析库。\n• zlib (1.3.1) — Zlib\n  https://zlib.net/\n  OpenConnect 数据流压缩库。\n• rustls (0.23.x) — Apache-2.0 OR ISC OR MIT\n  纯 Rust TLS 1.2/1.3 实现。\n• ring (0.17.14) — ISC / BoringSSL / OpenSSL\n• x25519-dalek (2.0.1) — BSD-3-Clause\n• chacha20poly1305 (0.10.1) — Apache-2.0 OR MIT\n• blake2 (0.10.6) — MIT OR Apache-2.0\n• zeroize (1.9.2) — Apache-2.0 OR MIT\n• rand_core (0.6.4) — MIT OR Apache-2.0',
      },
      {
        heading: '路由、编码与二维码依赖',
        body: '• ip_network (0.4.1) — BSD-2-Clause\n  IPv4/IPv6 CIDR 网络地址解析。\n• ip_network_table (0.2.0) — MIT\n  基于基数树的高效路由前缀匹配。\n• base64 (0.22.1) — MIT OR Apache-2.0\n• serde (1.0.230) / serde_json (1.0.157) — MIT OR Apache-2.0\n• png (0.18.1) — MIT OR Apache-2.0\n• qrcode (0.15.0) — MIT OR Apache-2.0\n• rqrr (0.11.0) — MIT OR Apache-2.0\n• zune-jpeg (0.5.19) — MIT OR Apache-2.0 OR Zlib\n• libc (0.2.192) — MIT OR Apache-2.0',
      },
      {
        heading: '动态链接边界与源码获取',
        body: 'libet_engine.so（EasyTier v2.7.2，LGPL-3.0）与 libovpn_engine.so（OpenVPN 3 Core，MPL-2.0）均以独立动态库形式集成于应用包内；liboc_engine.so（OpenConnect v9.21，LGPL-2.1）在独立动态库内静态归档 libopenconnect.a、libxml2.a、libssl.a、libcrypto.a 与 libz.a 并通过版本脚本隔离内部符号，对宿主应用保持独立动态链接边界。对应上游源码与本项目的适配封装层可在上述官方仓库及 https://github.com/Gelis826/WireNext 获取。\n\nWireGuard® 是 Jason A. Donenfeld 的注册商标；OpenVPN® 是 OpenVPN Inc. 的注册商标；Tailscale® 是 Tailscale Inc. 的注册商标。本应用仅实现与上述公开协议的互操作，不隶属于各官方项目。',
      },
    ],
  };
}
