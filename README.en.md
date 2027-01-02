<div align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="./docs/assets/logo-dark.png" />
    <source media="(prefers-color-scheme: light)" srcset="./docs/assets/logo-light.png" />
    <img src="./docs/assets/logo-light.png" width="116" height="116" alt="WireNext Logo" />
  </picture>

  <h1>WireNext</h1>

  <p><strong>Native 5-Core VPN Client for HarmonyOS NEXT</strong><br />WireGuard · OpenVPN · EasyTier · Tailscale / Headscale · OpenConnect · Phone / Tablet / 2-in-1</p>

  <p>
    <img src="https://img.shields.io/badge/Version-V_1.2.0-9E181B?style=flat-square" alt="Version V 1.2.0" />
    <img src="https://img.shields.io/badge/HarmonyOS_NEXT-API_23%2B-16A34A?style=flat-square" alt="HarmonyOS NEXT API 23+" />
    <img src="https://img.shields.io/badge/Cores-WG_%7C_OVPN_%7C_ET_%7C_TS_%7C_OC-DEA584?style=flat-square" alt="WireGuard OpenVPN EasyTier Tailscale OpenConnect" />
    <img src="https://img.shields.io/badge/Permissions-Zero_ACL-0A59F7?style=flat-square" alt="Zero ACL Permissions" />
    <img src="https://img.shields.io/badge/Devices-Phone_%7C_Tablet_%7C_2in1-6366F1?style=flat-square" alt="Phone Tablet 2in1" />
    <img src="https://img.shields.io/badge/License-MIT-F59E0B?style=flat-square" alt="MIT License" />
  </p>

  <p>
    <a href="./README.md">简体中文</a> | <strong>English</strong>
  </p>

  <p>
    <a href="#screenshots-harmonyos-next">Screenshots</a> ·
    <a href="#highlights">Highlights</a> ·
    <a href="#permissions--security">Security</a> ·
    <a href="#architecture">Architecture</a> ·
    <a href="#install--build">Build</a> ·
    <a href="#support--donate">Support & Donate</a>
  </p>
</div>

---

**WireNext** (`dev.gelis.wglink`) is a native 5-core VPN client for **HarmonyOS NEXT**, built with **ArkTS / ArkUI V2**, **C++ NAPI**, and isolated multi-protocol engines (**WireGuard®**, **OpenVPN UDP/TCP**, **EasyTier**, **Tailscale / Headscale**, and **OpenConnect**). Designed for self-hosted NAS access, enterprise remote work, and private mesh networking with zero built-in servers, zero accounts, and zero restricted ACL permissions across **phone, tablet, and 2-in-1** devices.

> **AppGallery Invite Test**: [Join Invite Test](https://appgallery.huawei.com/link/invite-test-wap?taskId=6895a4b35e7f5989bf6554d18e25a0fc&invitationCode=VjVBq8bDPn) · Code: `VjVBq8bDPn` (Phone / Tablet / 2-in-1; version subject to AppGallery page)
>
> **Docs**: [Privacy Policy](https://gelis826.github.io/WireNext/privacy-policy.html) · [User Agreement](https://gelis826.github.io/WireNext/user-agreement.html) · [Open Source Licenses](https://gelis826.github.io/WireNext/open-source-licenses.html) · [Architecture (docs/architecture.md)](./docs/architecture.md) · [Issues](https://github.com/Gelis826/WireNext/issues)

---

## Screenshots (HarmonyOS NEXT)

<table>
  <tr>
    <td align="center"><img src="./docs/agc-release/screenshots/02_home_connected.jpeg" width="205" alt="Connected Home (Light)" /><br /><sub>Connected Home (Light)</sub></td>
    <td align="center"><img src="./docs/assets/home-dark.jpg" width="205" alt="Home (Dark)" /><br /><sub>Home (Dark)</sub></td>
    <td align="center"><img src="./docs/agc-release/screenshots/04_import_options.jpeg" width="205" alt="Zero-Permission Import" /><br /><sub>Zero-Permission Import</sub></td>
    <td align="center"><img src="./docs/agc-release/screenshots/03_about_diagnostics.jpeg" width="205" alt="About & Diagnostics" /><br /><sub>About & Diagnostics</sub></td>
  </tr>
</table>

---

## Highlights

- **5 Isolated Native Cores**:
  - `wgcore` (`boringtun 0.7`, BSD-3-Clause): statically linked into `libwg.so` with single-thread `poll`, Cryptokey Routing, and zero Tokio overhead;
  - `libovpn_engine.so` (`openvpn-connect 0.1.2` / OpenVPN 3 Core `3.11.7`, MPL-2.0 + `rustls` + static `lz4`): standalone `RTLD_LOCAL` library supporting UDP/TCP, `tls-crypt`/`tls-auth`, credentials, and pushed routes/DNS;
  - `libet_engine.so` (`EasyTier v2.7.2`, LGPL-3.0): standalone `RTLD_LOCAL` library with lazy single-thread Tokio runtime, DHCP/static VIP, peer list, and P2P/relay status;
  - `libts_engine.so` (`Tailscale v1.106.8` + `wireguard-go`, BSD-3-Clause): `GOOS=android` zero-`PT_TLS` lazy library supporting official Tailscale and Headscale, AuthKey / OAuth, MagicDNS, subnet routes, and Exit Nodes;
  - `liboc_engine.so` (`OpenConnect v9.21`, LGPL-2.1 + static `OpenSSL 3.5.10` / `libxml2` / `zlib`): HTTPS CSTP + DTLS 1.2 with automatic TCP fallback, multi-step forms/TOTP, SHA-256 cert pinning, and client certs.
- **HUKS Hardware-Backed Storage**: Private keys, PSKs, certificates, AuthKeys, and profiles are encrypted via `HUKS AES-256-GCM`, decrypted locally under the same UID by `VpnExtensionAbility`, never passed in plaintext over `Want` / RPC, and wiped with `zeroize`.
- **5 Zero-Permission Import Modes**: file picker, system QR scanner (`ScanKit`), offline Rust QR decoding from gallery images, `PasteButton` clipboard import, and manual creation/editing.
- **Native HarmonyOS Integration**: 2×2 / 2×4 service widgets, launcher shortcuts, system & Knock share, single silent ongoing notification with quick disconnect, live traffic sparkline, and adaptive light/dark themes.
- **2-in-1 / Tablet Desktop Polish**: Immersive titlebar, zero-permission monochrome status-bar tray (hover rate/uptime, switch/reconnect/quit), close-to-background persistence, dual-pane layouts, and keyboard/drag-and-drop import.
- **Decoupled UX & Compliance**: Independent circular `i` detail button, switch confirmation dialog, first-launch consent gating, and redacted diagnostic logs.

---

## Permissions & Security

Only **3 standard permissions** declared — **0 restricted ACL permissions**, zero ads, analytics, or telemetry SDKs:

| Permission | Purpose | Type |
| :--- | :--- | :--- |
| `ohos.permission.INTERNET` | Establish encrypted tunnels to your own WireGuard / OpenVPN / OpenConnect gateways or EasyTier / Tailscale / Headscale nodes | Standard |
| `ohos.permission.GET_NETWORK_INFO` | Detect network changes for re-handshake and handover recovery | Standard |
| `ohos.permission.KEEP_BACKGROUND_RUNNING` | Keep the VPN tunnel and status notification alive in background | Standard |

- **Zero sensitive media/clipboard permissions**: Clipboard reads use `PasteButton`; files/images use system pickers; QR gallery saves use system creation dialogs.
- **Local sandbox boundary**: No accounts or relay servers; all configs, keys, and logs remain on-device. See the [Privacy Policy](https://gelis826.github.io/WireNext/privacy-policy.html).

---

## Architecture

```mermaid
flowchart LR
  UI["EntryAbility (ArkUI V2 / Service Widgets / Tray)"] <-->|"RPC (UID verified · tunnelId only)"| EXT["VpnExtAbility (VpnExtensionAbility)"]
  EXT <-->|"C++ NAPI (async Promise / tsfn)"| BRIDGE["libwg.so (wgcore + dlopen bridge)"]
  BRIDGE -.->|"RTLD_LOCAL lazy load"| OVPN["libovpn_engine.so (OpenVPN3 + rustls)"]
  BRIDGE -.->|"RTLD_LOCAL lazy load"| ET["libet_engine.so (EasyTier v2.7.2)"]
  BRIDGE -.->|"RTLD_LOCAL preloaded"| TS["libts_engine.so (Tailscale v1.106.8)"]
  BRIDGE -.->|"RTLD_LOCAL lazy load"| OC["liboc_engine.so (OpenConnect v9.21)"]
  UI --- VAULT["SecretVault (HUKS AES-256-GCM)"]
  EXT --- VAULT
```

- `entry/src/main/ets/` — ArkUI V2 UI, state management, service widgets, status-bar tray, native `bindSheet`, and semantic color tokens.
- `entry/src/main/ets/extensionAbility/` — Long-lived `VpnExtAbility.ets` tunnel lifecycle and network handover recovery.
- `rust/` — `wgcore` (`boringtun 0.7`), `ovpn-engine`, `et-engine`, and shared `ohos-netconn` physical network / socket protection crate.
- `engines/` — `ts-engine` (Go `GOOS=android`, zero `PT_TLS`) and `oc-engine` (OpenConnect C ABI wrapper).
- `scripts/` — `build-rust.ps1`, `build-ts.ps1`, `build-openconnect.ps1`, `build-hap.ps1`, and `build-signed.ps1`.

---

## Install & Build

### End Users

- **AppGallery Invite Test (Recommended)**: [Join via invite link](https://appgallery.huawei.com/link/invite-test-wap?taskId=6895a4b35e7f5989bf6554d18e25a0fc&invitationCode=VjVBq8bDPn) (code: `VjVBq8bDPn`; Phone / Tablet / 2-in-1; version subject to AppGallery page).

### Local Build (3 Steps)

Requirements: Rust (with `aarch64-unknown-linux-ohos` / `x86_64-unknown-linux-ohos`), Go (for `libts_engine.so`), HarmonyOS Command Line Tools (`hvigorw` / `ohpm` / `hap-sign-tool`), and JDK 17/21.

1. Build native protocol engines (outputs to `entry/src/main/cpp/prebuilt/` and `entry/libs/`):

   ```powershell
   powershell -ExecutionPolicy Bypass -File scripts\build-rust.ps1 -Profile release -Arch all
   powershell -ExecutionPolicy Bypass -File scripts\build-ts.ps1 -Arch all
   powershell -ExecutionPolicy Bypass -File scripts\build-openconnect.ps1 -Arch all
   ```

2. Configure local signing: copy `scripts/signing.local.example.json` to `signing/signing.local.json` and fill in your certificate paths and passwords (`signing/` is gitignored).

3. Build, dual-sign, and verify Debug `.hap`, Release `.hap`, and Release `.app` (outputs to `dist/`):

   ```powershell
   powershell -ExecutionPolicy Bypass -File scripts\build-signed.ps1 -Mode both -SkipRust
   ```

---

## Docs, License & Disclaimer

- **Links**: [Privacy Policy](https://gelis826.github.io/WireNext/privacy-policy.html) · [User Agreement](https://gelis826.github.io/WireNext/user-agreement.html) · [Open Source Licenses](https://gelis826.github.io/WireNext/open-source-licenses.html) · [Issues](https://github.com/Gelis826/WireNext/issues)
- **License**: Released under the [MIT License](./LICENSE). Isolated engine libraries and dependencies remain under their respective licenses: `boringtun` / `Tailscale` (BSD-3-Clause), `OpenVPN 3 Core` / `openvpn-connect-rs` (MPL-2.0), `EasyTier` (LGPL-3.0), `OpenConnect` (LGPL-2.1), `wireguard-go` (MIT / BSD-3-Clause), and `OpenSSL` (Apache-2.0). See [Open Source Licenses](https://gelis826.github.io/WireNext/open-source-licenses.html).
- **Trademarks**: WireGuard® is a registered trademark of Jason A. Donenfeld; OpenVPN® is a registered trademark of OpenVPN Inc.; Tailscale® is a registered trademark of Tailscale Inc.; EasyTier, Headscale, and OpenConnect are names of their respective open-source projects. WireNext is an independent open-source client and is not affiliated with or endorsed by those projects.

---

<a id="support--donate"></a>

## Support & Donate

If **WireNext** is useful to you, feel free to support ongoing maintenance via WeChat Pay.

<p align="left">
  <img src="./entry/src/main/resources/base/media/wechat_donate.png" width="220" alt="WeChat Pay Donation QR Code" />
</p>
