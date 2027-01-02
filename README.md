<div align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="./docs/assets/logo-dark.png" />
    <source media="(prefers-color-scheme: light)" srcset="./docs/assets/logo-light.png" />
    <img src="./docs/assets/logo-light.png" width="116" height="116" alt="WireNext Logo" />
  </picture>

  <h1>WireNext</h1>

  <p><strong>面向 HarmonyOS NEXT 的纯血原生五核 VPN 客户端</strong><br />WireGuard · OpenVPN · EasyTier · Tailscale / Headscale · OpenConnect · 手机 / 平板 / 二合一</p>

  <p>
    <img src="https://img.shields.io/badge/Version-V_1.2.0-9E181B?style=flat-square" alt="Version V 1.2.0" />
    <img src="https://img.shields.io/badge/HarmonyOS_NEXT-API_23%2B-16A34A?style=flat-square" alt="HarmonyOS NEXT API 23+" />
    <img src="https://img.shields.io/badge/Cores-WG_%7C_OVPN_%7C_ET_%7C_TS_%7C_OC-DEA584?style=flat-square" alt="WireGuard OpenVPN EasyTier Tailscale OpenConnect" />
    <img src="https://img.shields.io/badge/Permissions-Zero_ACL-0A59F7?style=flat-square" alt="Zero ACL Permissions" />
    <img src="https://img.shields.io/badge/Devices-Phone_%7C_Tablet_%7C_2in1-6366F1?style=flat-square" alt="Phone Tablet 2in1" />
    <img src="https://img.shields.io/badge/License-MIT-F59E0B?style=flat-square" alt="MIT License" />
  </p>

  <p>
    <strong>简体中文</strong> | <a href="./README.en.md">English</a>
  </p>

  <p>
    <a href="#界面预览harmonyos-next">界面预览</a> ·
    <a href="#核心特性">核心特性</a> ·
    <a href="#权限与安全">权限与安全</a> ·
    <a href="#技术架构">技术架构</a> ·
    <a href="#安装与构建">安装与构建</a> ·
    <a href="#support--donate">赞赏与支持</a>
  </p>
</div>

---

**WireNext**（包名 `dev.gelis.wglink`）是一款基于 **ArkTS / ArkUI V2**、**C++ NAPI** 与独立隔离多协议引擎构建的 HarmonyOS NEXT 原生五核 VPN 客户端，同时支持 **WireGuard®**、**OpenVPN（UDP / TCP）**、**EasyTier 异地组网**、**Tailscale / Headscale** 与 **OpenConnect（AnyConnect / `ocserv`）**。面向企业远程办公、NAS 内网访问与异地组网，无内置服务器、零账号、零受限 ACL 权限，支持 **手机（`phone`）、平板（`tablet`）与二合一设备（`2in1`）**。

> **华为应用市场邀请测试（免配置推荐）**：[点击加入邀请测试并下载安装](https://appgallery.huawei.com/link/invite-test-wap?taskId=6895a4b35e7f5989bf6554d18e25a0fc&invitationCode=VjVBq8bDPn) · 邀请码：`VjVBq8bDPn`（支持 HarmonyOS 手机 / 平板 / PC(2in1)，具体在测版本以应用市场页面为准）
>
> **相关文档**：[隐私政策](https://gelis826.github.io/WireNext/privacy-policy.html) · [用户协议](https://gelis826.github.io/WireNext/user-agreement.html) · [开源许可声明](https://gelis826.github.io/WireNext/open-source-licenses.html) · [技术方案（docs/architecture.md）](./docs/architecture.md) · [Issues](https://github.com/Gelis826/WireNext/issues)

---

## 界面预览（HarmonyOS NEXT）

<table>
  <tr>
    <td align="center"><img src="./docs/agc-release/screenshots/02_home_connected.jpeg" width="205" alt="已连接首页（浅色）" /><br /><sub>已连接首页（浅色）</sub></td>
    <td align="center"><img src="./docs/assets/home-dark.jpg" width="205" alt="深色首页（圆圈 i 详情）" /><br /><sub>深色首页（圆圈 i 详情）</sub></td>
    <td align="center"><img src="./docs/agc-release/screenshots/04_import_options.jpeg" width="205" alt="五种零权限导入" /><br /><sub>五种零权限导入</sub></td>
    <td align="center"><img src="./docs/agc-release/screenshots/03_about_diagnostics.jpeg" width="205" alt="关于与诊断" /><br /><sub>关于与诊断</sub></td>
  </tr>
</table>

---

## 核心特性

- **五核独立隔离引擎**：
  - `wgcore`（`boringtun 0.7`）：静态链接进 `libwg.so`，单线程 `poll`、Cryptokey Routing、零 Tokio 启动开销；
  - `libovpn_engine.so`（`openvpn-connect 0.1.2` / OpenVPN 3 Core `3.11.7` + `rustls` + `RustCrypto` + 静态 `lz4`）：纯 C ABI 独立动态库（隔离 `libc++_static`），兼容群晖 / 飞牛 / OpenWrt 服务端（UDP / TCP、`tls-crypt` / `tls-auth`、账密认证、`push-route` / DNS）；
  - `libet_engine.so`（`EasyTier v2.7.2`）：纯 C ABI 独立动态库（LGPL-3.0 边界隔离），惰性精简单线程 Tokio 运行时 + 断开 `mallopt` 回收，支持 DHCP/静态虚拟 IP、Peer 列表与 P2P/中继状态；
  - `libts_engine.so`（`Tailscale v1.106.8` + `wireguard-go`，BSD-3-Clause）：`GOOS=android` + `RTLD_LOCAL` 零 `STATIC_TLS` 懒加载，支持官方 Tailscale 与自建 Headscale、AuthKey / 浏览器 OAuth 回调、MagicDNS、子网路由与 Exit Node，状态经 HUKS 加密持久化；
  - `liboc_engine.so`（`OpenConnect v9.21`，LGPL-2.1 边界隔离 + 静态 `OpenSSL 3.5.10` / `libxml2` / `zlib`）：支持 HTTPS CSTP + DTLS 1.2（失败自动回退 TCP）、多步认证表单 / AuthGroup / TOTP、服务端自签证书 SHA-256 指纹确认与客户端证书导入。
- **HUKS 硬件级加密**：私钥、PSK 与配置经 `HUKS AES-256-GCM` 加密保存，UI 与 `VpnExtensionAbility` 同 UID 解密；敏感参数不经 `Want` / RPC 明文传输，Rust 侧使用 `zeroize` 擦除内存。
- **5 种零权限导入**：`.conf` 文件选择器、系统相机扫码（`ScanKit`）、相册二维码离线识别（纯 Rust 解码）、剪贴板 `PasteButton` 安全控件导入与手动创建/编辑。
- **鸿蒙原生全家桶**：2×2 / 2×4 桌面服务卡片、桌面长按快捷方式、系统分享与碰一碰分享、单卡片静默常驻通知（支持一键断开）、实时流量曲线与浅/深色自适应。
- **解耦交互与切换确认**：列表右侧采用原生圆圈 `i` 独立详情入口，浏览详情不打断当前选中主卡；已连接其他隧道时切换弹出原生确认窗并顺序断开重连。
- **2in1 / 平板桌面级体验**：沉浸标题栏、零权限单色盘龙状态栏托盘（悬停速率/时长提示、一键切换/重连/退出）、关窗收进后台不断连，并覆盖手机 / 折叠屏 / 平板 / 二合一断点布局（宽屏双栏）及键鼠拖放导入。
- **多端一多与合规门控**：内置首启《用户协议与隐私政策》门控及脱敏运行日志，零受限 ACL 权限。

---

## 权限与安全

仅申请 **3 项常规权限**，**0 项受限 ACL 权限**，无广告、统计或遥测 SDK：

| 权限名称 | 用途说明 | 类型 |
| :--- | :--- | :--- |
| `ohos.permission.INTERNET` | 与你自配的 WireGuard / OpenVPN / OpenConnect 网关或 EasyTier / Tailscale / Headscale 节点建立加密连接 | 常规权限 |
| `ohos.permission.GET_NETWORK_INFO` | 监听网络切换事件，触发自动重握手或热迁移 | 常规权限 |
| `ohos.permission.KEEP_BACKGROUND_RUNNING` | 维持 VPN 隧道后台长生命周期运行与状态通知 | 常规权限 |

- **零敏感媒体/剪贴板权限**：剪贴板读取走官方 `PasteButton` 安全控件；文件与图片导入导出走系统选择器；二维码保存走相册创建确认弹窗。
- **本地沙箱边界**：不运营账号或中转服务器，所有配置、密钥与诊断日志仅保留在本机沙箱；完整条款见[隐私政策](https://gelis826.github.io/WireNext/privacy-policy.html)。

---

## 技术架构

```mermaid
flowchart LR
  UI["EntryAbility (ArkUI V2 / Service Widgets / Tray)"] <-->|"RPC (UID 校验 · 仅传 tunnelId)"| EXT["VpnExtAbility (VpnExtensionAbility)"]
  EXT <-->|"C++ NAPI (异步 Promise / tsfn)"| BRIDGE["libwg.so (wgcore + dlopen 引擎桥)"]
  BRIDGE -.->|"RTLD_LOCAL 按需加载"| OVPN["libovpn_engine.so (OpenVPN3 + rustls)"]
  BRIDGE -.->|"RTLD_LOCAL 按需加载"| ET["libet_engine.so (EasyTier v2.7.2)"]
  BRIDGE -.->|"RTLD_LOCAL 优先预加载"| TS["libts_engine.so (Tailscale v1.106.8)"]
  BRIDGE -.->|"RTLD_LOCAL 按需加载"| OC["liboc_engine.so (OpenConnect v9.21)"]
  UI --- VAULT["SecretVault (HUKS AES-256-GCM)"]
  EXT --- VAULT
```

- `entry/src/main/ets/` — ArkUI V2 界面、状态管理、服务卡片、状态栏托盘、原生 `bindSheet` 与深浅色语义令牌。
- `entry/src/main/ets/extensionAbility/` — `VpnExtAbility.ets` 长生命周期 VPN 扩展与五核统一生命周期/网络切换恢复。
- `rust/` — `wgcore`（`boringtun 0.7`）、`ovpn-engine`、`et-engine`、`ohos-netconn` 共享物理网卡与 socket protect crate。
- `engines/` — `ts-engine`（Go `GOOS=android` 零 `PT_TLS`）与 `oc-engine`（OpenConnect C ABI 封装）。
- `scripts/` — `build-rust.ps1`、`build-ts.ps1`、`build-openconnect.ps1`、`build-hap.ps1` 与 `build-signed.ps1`。

---

## 安装与构建

### 普通用户

- **华为应用市场邀请测试（推荐）**：打开 [邀请测试链接](https://appgallery.huawei.com/link/invite-test-wap?taskId=6895a4b35e7f5989bf6554d18e25a0fc&invitationCode=VjVBq8bDPn) 直接加入并从应用市场安装（无需编译或重签名）。
  - 邀请码：`VjVBq8bDPn`
  - 支持设备：HarmonyOS 手机 / 平板 / PC(2in1)（具体在测版本以应用市场页面为准）

### 开发者本地构建（3 步）

环境依赖：Rust（含 `aarch64-unknown-linux-ohos` / `x86_64-unknown-linux-ohos`）、Go（用于 `libts_engine.so`）、HarmonyOS Command Line Tools（`hvigorw` / `ohpm` / `hap-sign-tool`）与 JDK 17/21。

1. 编译多协议原生引擎（输出至 `entry/src/main/cpp/prebuilt/` 与 `entry/libs/`）：

   ```powershell
   powershell -ExecutionPolicy Bypass -File scripts\build-rust.ps1 -Profile release -Arch all
   powershell -ExecutionPolicy Bypass -File scripts\build-ts.ps1 -Arch all
   powershell -ExecutionPolicy Bypass -File scripts\build-openconnect.ps1 -Arch all
   ```

2. 配置本地签名：将 `scripts/signing.local.example.json` 复制为 `signing/signing.local.json` 并填入本地证书路径与密码（`signing/` 已被 `.gitignore` 忽略）。

3. 构建、双签并验签 Debug `.hap`、Release `.hap` 与 Release `.app`（产物输出至 `dist/`）：

   ```powershell
   powershell -ExecutionPolicy Bypass -File scripts\build-signed.ps1 -Mode both -SkipRust
   ```

---

## 相关文档、许可与免责声明

- **在线文档**：[隐私政策](https://gelis826.github.io/WireNext/privacy-policy.html) · [用户协议](https://gelis826.github.io/WireNext/user-agreement.html) · [开源许可声明](https://gelis826.github.io/WireNext/open-source-licenses.html) · [Issues 反馈](https://github.com/Gelis826/WireNext/issues)
- **开源协议**：WireNext 客户端主体基于 [MIT License](./LICENSE) 开源；独立动态库内核与核心依赖遵循各自协议：`boringtun` / `Tailscale`（BSD-3-Clause）、`OpenVPN 3 Core` / `openvpn-connect-rs`（MPL-2.0）、`EasyTier`（LGPL-3.0）、`OpenConnect`（LGPL-2.1）、`wireguard-go`（MIT / BSD-3-Clause）、`OpenSSL`（Apache-2.0）。详情见[开源许可声明](https://gelis826.github.io/WireNext/open-source-licenses.html)。
- **商标声明**：WireGuard® 为 Jason A. Donenfeld 的注册商标，OpenVPN® 为 OpenVPN Inc. 的注册商标，Tailscale® 为 Tailscale Inc. 的注册商标；EasyTier、Headscale 与 OpenConnect 为对应开源项目名称。WireNext 为独立开源客户端项目，与上述各官方项目无隶属或背书关系。

---

<a id="support--donate"></a>

## 赞赏与支持

如果 **WireNext** 对你有所帮助，欢迎微信扫码请作者喝杯咖啡，支持持续维护与功能迭代。

<p align="left">
  <img src="./entry/src/main/resources/base/media/wechat_donate.png" width="220" alt="微信赞赏码" />
</p>
