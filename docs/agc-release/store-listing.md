# WireNext 华为 AGC 上架资料

> 版本：`V 1.0.0 (Build 20261231)` · 包名：`dev.gelis.wglink` · App ID：`6917625915075387542`

---

## 基础信息

| 字段 | 中文（简体） | English (US) |
| --- | --- | --- |
| 应用名称 | `WireNext` | `WireNext` |
| 一句话简介 | 开源协议 WireGuard 原生客户端，安全接入私有内网 | Native HarmonyOS client for the WireGuard protocol |
| 应用分类 | 实用工具 / 网络工具 | Utilities / Network |
| 年龄分级 | `3+` | `3+` |
| 收费模式 | 免费、无广告、无内购 | Free, no ads, no IAP |
| 开发者 | `Gelis.xu` | `Gelis.xu` |
| 联系邮箱 | `806938079@qq.com` | `806938079@qq.com` |
| 开源仓库 | `https://github.com/Gelis826/WireNext` | `https://github.com/Gelis826/WireNext` |
| 隐私政策 URL | `https://gelis826.github.io/WireNext/privacy-policy.html` | `https://gelis826.github.io/WireNext/privacy-policy.html` |
| 用户协议 URL | `https://gelis826.github.io/WireNext/user-agreement.html` | `https://gelis826.github.io/WireNext/user-agreement.html` |
| 开源许可声明 URL | `https://gelis826.github.io/WireNext/open-source-licenses.html` | `https://gelis826.github.io/WireNext/open-source-licenses.html` |
| 关键词 | `WireGuard,内网穿透,私有网络,远程办公,安全隧道,网络工具,开源` | `WireGuard,intranet,private network,remote access,tunnel,open source` |

---

## 应用简介

### 中文简介

WireNext 是一款面向 HarmonyOS NEXT 的开源协议 WireGuard 原生客户端，用于连接您自有或获授权访问的办公内网、家庭网络及开发测试节点。

核心特性：
- 纯原生内核：基于 Rust 与 boringtun 用户态实现，直接运行于 HarmonyOS VpnExtensionAbility，低功耗、低延迟。
- 硬件级密钥保护：私钥与完整 .conf 配置仅存本机沙箱，经系统 HUKS AES-256-GCM 加密保护。
- 多方式快捷导入：支持 .conf 文件、系统扫码、相册二维码离线识别、剪贴板与手动创建。
- 全场景生态体验：适配手机、平板与 PC/2in1 双栏布局，提供桌面快捷开关/详情服务卡片、长按快捷方式与深浅色自适应。
- 零内置服务器：无账号体系、无内置节点、无广告统计，所有流量直连您自行配置的对端。

注：WireNext 为独立开源客户端，不提供任何公共代理服务。WireGuard® 是 Jason A. Donenfeld 的注册商标。

### English Description

WireNext is a native HarmonyOS client for the open-source WireGuard protocol, built for connecting securely to your own office intranet, home lab, and development networks.

Key features:
- Native Rust core powered by boringtun running inside HarmonyOS VpnExtensionAbility.
- Hardware-backed HUKS AES-256-GCM encryption for private keys and .conf profiles.
- Import via .conf files, camera QR scan, offline QR image decode, clipboard, or manual form.
- Responsive layouts for phone, tablet, and PC/2in1, with service widgets, shortcuts, and dark mode.
- Zero built-in servers, zero accounts, zero ads or telemetry.

Note: WireNext is an independent open-source client and provides no public VPN servers. WireGuard® is a registered trademark of Jason A. Donenfeld.

---

## 版本新特性（V 1.0.0）

- 首发 HarmonyOS NEXT 原生 WireGuard 协议客户端（Rust + boringtun + ArkUI V2）。
- 支持 HUKS AES-256-GCM 本地加密存储、实时速率曲线、桌面服务卡片与快捷方式。
- 新增首次启动《用户协议与隐私政策》门控弹窗及应用内完整法务与开源许可页面。
- 适配浅色/深色双套桌面分层图标与手机/平板/PC 多端布局。

---

## 审核备注模板

```text
尊敬的华为应用市场审核老师：

1. WireNext（dev.gelis.wglink，V 1.0.0）是基于开源 WireGuard 协议的独立客户端工具，仅用于用户连接自有私有内网/办公网络/家庭网络，不内置任何服务器、节点或订阅服务。
2. 首次启动展示《用户协议与隐私政策》同意弹窗，用户同意前不发起网络请求、不绑定 VPN 扩展、不启动后台任务；拒绝则优雅退出应用。
3. 本应用无账号登录，零受限 ACL 权限，仅声明 INTERNET、GET_NETWORK_INFO、KEEP_BACKGROUND_RUNNING 三项常规权限。VPN 能力仅在用户主动点击「连接」并通过系统授权弹窗确认后启用。
4. 私钥与配置文件仅通过 HarmonyOS HUKS AES-256-GCM 加密保存在本机沙箱，应用不收集、不中转任何用户数据。
5. 如需协助，请联系开发者：806938079@qq.com。
```

---

## 上架物料清单

- `docs/agc-release/icon-1024x1024.png`（1024×1024 不透明 RGB PNG，三端通用）
- `AppScope/resources/dark/media/{background,foreground,app_icon}.png`（深色分层主图标）
- `docs/agc-release/privacy-policy.html` / `user-agreement.html` / `open-source-licenses.html`
- `docs/agc-release/screenshots/`（实测商店截图）
