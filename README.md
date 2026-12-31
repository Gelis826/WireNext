# WireNext

面向 HarmonyOS NEXT 的原生 WireGuard® 客户端，采用 ArkTS / ArkUI V2 界面、Rust BoringTun 隧道核心、NAPI 桥接与 HUKS 硬件级密钥保护。

## 核心特性

- **原生隧道引擎**：基于 Rust + BoringTun 0.7（`aarch64-unknown-linux-ohos`），单线程 `poll` 事件循环，支持 Cryptokey Routing 与网络切换自动恢复（重握手 / 双阶段 Socket 热替换 / 全量重建）。
- **本地安全存储**：配置文件与私钥经 HUKS AES-256-GCM 加密保存在应用沙箱内，UI 与 `VpnExtensionAbility` 同 UID 解密，零明文云端传输。
- **多种导入方式**：支持 `.conf` 文件导入、相机扫码、相册二维码离线识别（纯 Rust 解码）、剪贴板零权限 `PasteButton` 导入与手动编辑。
- **系统原生体验**：纯 ArkUI V2 界面与深浅色自适应、实时流量曲线、2×2 / 2×4 桌面服务卡片、快捷方式、系统分享与碰一碰分享、静默单卡片常驻通知栏（支持一键断开）。
- **多端适配与合规**：支持手机 / 折叠屏 / 平板 / 2in1 断点布局，内置首启隐私政策同意门控、用户协议与开源许可声明页。

## 技术架构

```text
ArkUI V2 (EntryAbility / Index / Service Widgets)
  ├── AppController + NotificationKeepAlive + ConsentStore
  ├── SecretVault (HUKS AES-256-GCM)
  └── VpnClient ── IPC/RPC ── VpnExtAbility (VpnExtensionAbility)
                                  └── NAPI (entry/src/main/cpp)
                                        └── libwgcore.a (Rust: boringtun / qr / config / engine)
```

- **UI 层**：`entry/src/main/ets/`（ArkUI V2 状态管理、原生 `bindSheet`、语义化深浅色资源令牌）
- **VPN 扩展层**：`entry/src/main/ets/extensionAbility/VpnExtAbility.ets`（独立长生命周期隧道管理与网络监听）
- **Rust 核心层**：`rust/src/`（配置解析校验、隧道引擎、Cryptokey Routing、纯 Rust 二维码编解码）
- **发布与工具**：`scripts/build-rust.ps1`、`scripts/build-signed.ps1`、`docs/agc-release/`

## 本地构建与双签

环境依赖：Rust（含 `aarch64-unknown-linux-ohos` / `x86_64-unknown-linux-ohos` target）、HarmonyOS Command Line Tools（`hvigorw` / `ohpm` / `hap-sign-tool` / `app_packing_tool`）与 JDK 17/21。

1. 编译 Rust 核心静态库（产物写入 `entry/src/main/cpp/prebuilt/`）：

   ```powershell
   powershell -ExecutionPolicy Bypass -File scripts\build-rust.ps1 -Profile release -Arch all
   ```

2. 准备本地签名配置：将 `scripts/signing.local.example.json` 复制为 `signing/signing.local.json`，填入本地 `.p12` / `.cer` / `.p7b` 路径与密码（`signing/` 已被 `.gitignore` 忽略，请勿提交）。

3. 构建并验证 Debug `.hap`、Release `.hap` 与 Release `.app`（含内嵌 HAP `-signCode 1` 双签）：

   ```powershell
   powershell -ExecutionPolicy Bypass -File scripts\build-signed.ps1 -Mode both -SkipRust
   ```

   产物输出至 `dist/`，脚本会自动执行 `hap-sign-tool verify-app` 验签。

## 相关文档

- [隐私政策](https://gelis826.github.io/WireNext/privacy-policy.html)
- [用户协议](https://gelis826.github.io/WireNext/user-agreement.html)
- [开源许可声明](https://gelis826.github.io/WireNext/open-source-licenses.html)
- [问题反馈](https://github.com/Gelis826/WireNext/issues)

## 开源许可

本项目基于 [MIT License](./LICENSE) 开源。第三方组件（如 BoringTun 等）遵循其各自许可协议，详见应用内「关于与诊断 → 开源许可声明」或上述在线页面。

> "WireGuard" 为 Jason A. Donenfeld 的注册商标，WireNext 为独立开源客户端项目。
