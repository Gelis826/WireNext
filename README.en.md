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

**WireNext** (`dev.gelis.wglink`) is a native 5-core VPN client for **HarmonyOS NEXT**, built with **ArkTS / ArkUI V2**, **C++ NAPI**, and isolated multi-protocol engines (**WireGuard®**, **OpenVPN**, **EasyTier**, **Tailscale / Headscale**, and **OpenConnect**). It ships with zero built-in servers, zero accounts, and zero restricted ACL permissions, adapting across **phone, tablet, and 2-in-1** devices.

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

- **Rust BoringTun Core**: Powered by `boringtun 0.7` (`aarch64` / `x86_64-unknown-linux-ohos`) with no Go runtime — single-thread `poll` loop, Cryptokey Routing, and 3-tier network handover recovery.
- **HUKS Hardware-Backed Storage**: Private keys, PSKs, and configs are encrypted via `HUKS AES-256-GCM`, decrypted locally under the same UID by `VpnExtensionAbility`, never passed in plaintext over `Want` / RPC, and wiped with `zeroize` in Rust.
- **5 Zero-Permission Import Modes**: `.conf` file picker, system QR scanner (`ScanKit`), offline Rust QR decoding from gallery images, `PasteButton` clipboard import, and manual creation/editing.
- **Native HarmonyOS Integration**: 2×2 / 2×4 service widgets, launcher shortcuts, system & Knock share, single silent ongoing notification with quick disconnect, live traffic sparkline, and adaptive light/dark themes.
- **Decoupled UX & Switch Confirmation**: Independent circular `i` detail button leaves the active Hero card untouched; switching while connected prompts a native confirmation dialog before disconnecting and reconnecting.
- **Multi-Device & Compliance**: Breakpoint layouts for phone, foldable, tablet, and 2-in-1 (dual-pane split), plus first-launch consent gating and redacted diagnostic logs.

---

## Permissions & Security

Only **3 standard permissions** declared — **0 restricted ACL permissions**, zero ads, analytics, or telemetry SDKs:

| Permission | Purpose | Type |
| :--- | :--- | :--- |
| `ohos.permission.INTERNET` | Establish encrypted UDP WireGuard tunnels to your own peers | Standard |
| `ohos.permission.GET_NETWORK_INFO` | Detect network changes for re-handshake and handover recovery | Standard |
| `ohos.permission.KEEP_BACKGROUND_RUNNING` | Keep the VPN tunnel and status notification alive in background | Standard |

- **Zero sensitive media/clipboard permissions**: Clipboard reads use `PasteButton`; files/images use system pickers; QR gallery saves use system creation dialogs.
- **Local sandbox boundary**: No accounts or relay servers; all configs, keys, and logs remain on-device. See the [Privacy Policy](https://gelis826.github.io/WireNext/privacy-policy.html).

---

## Architecture

```mermaid
flowchart LR
  UI["EntryAbility (ArkUI V2 / Service Widgets)"] <-->|"RPC (UID verified · tunnelId only)"| EXT["VpnExtAbility (VpnExtensionAbility)"]
  EXT <-->|"C++ NAPI (async Promise)"| CORE["libwgcore.a (Rust BoringTun 0.7)"]
  UI --- VAULT["SecretVault (HUKS AES-256-GCM)"]
  EXT --- VAULT
  CORE --- LOOP["poll(tun_fd / udp_fd / eventfd) + LPM routing"]
```

- `entry/src/main/ets/` — ArkUI V2 UI, state management, service widgets, native `bindSheet`, and semantic light/dark color tokens.
- `entry/src/main/ets/extensionAbility/` — Long-lived `VpnExtAbility.ets` tunnel lifecycle and network change recovery.
- `rust/src/` — `boringtun 0.7` engine, unified config parser/validator, Cryptokey Routing, and pure-Rust QR codec.
- `scripts/` — `build-rust.ps1`, `build-hap.ps1`, `build-signed.ps1`, and dual-signature verification.

---

## Install & Build

### End Users

- **AppGallery / Invite Test**: Will open once Huawei AppGallery review completes; in the meantime, you can build and self-sign from source below.

### Local Build (3 Steps)

Requirements: Rust (with `aarch64-unknown-linux-ohos` / `x86_64-unknown-linux-ohos`), HarmonyOS Command Line Tools (`hvigorw` / `ohpm` / `hap-sign-tool`), and JDK 17/21.

1. Build the Rust core static library (outputs to `entry/src/main/cpp/prebuilt/`):

   ```powershell
   powershell -ExecutionPolicy Bypass -File scripts\build-rust.ps1 -Profile release -Arch all
   ```

2. Configure local signing: copy `scripts/signing.local.example.json` to `signing/signing.local.json` and fill in your certificate paths and passwords (`signing/` is gitignored).

3. Build, dual-sign, and verify Debug `.hap`, Release `.hap`, and Release `.app` (outputs to `dist/`):

   ```powershell
   powershell -ExecutionPolicy Bypass -File scripts\build-signed.ps1 -Mode both -SkipRust
   ```

---

## Docs, License & Disclaimer

- **Links**: [Privacy Policy](https://gelis826.github.io/WireNext/privacy-policy.html) · [User Agreement](https://gelis826.github.io/WireNext/user-agreement.html) · [Open Source Licenses](https://gelis826.github.io/WireNext/open-source-licenses.html) · [Issues](https://github.com/Gelis826/WireNext/issues)
- **License**: Released under the [MIT License](./LICENSE). Third-party crates (including `boringtun`, BSD-3-Clause) remain under their respective licenses.
- **Trademark**: "WireGuard" is a registered trademark of Jason A. Donenfeld. WireNext is an independent open-source client and is not affiliated with or endorsed by the WireGuard project.

---

<a id="support--donate"></a>

## Support & Donate

If **WireNext** is useful to you, feel free to support ongoing maintenance via WeChat Pay.

<p align="left">
  <img src="./entry/src/main/resources/base/media/wechat_donate.png" width="220" alt="WeChat Pay Donation QR Code" />
</p>
