# WireNext — 鸿蒙原生五核 VPN 客户端技术方案（V1.2）

- **项目名称**：WireNext
- **包名**：`dev.gelis.wglink`
- **架构路线**：ArkTS + ArkUI V2（Stage / HDS）+ HarmonyOS RPC + C++ NAPI + `RTLD_LOCAL` 独立隔离五核引擎 + `VpnExtensionAbility`

## 1. 核心技术栈

| 模块 | 选型 |
|---|---|
| UI 与应用模型 | ArkTS + ArkUI V2（Stage 模型，手机 / 平板 / 2in1 响应式 + 状态栏托盘） |
| 系统 VPN | `@kit.NetworkKit` (`VpnExtensionAbility` + `protectProcessNet()` + `blockedApplications`) |
| 进程通信 | HarmonyOS RPC (`rpc.RemoteObject`，校验调用方 UID) |
| 原生桥接 | C++ NAPI（`libwg.so` 异步 Promise / `tsfn` + `engine_loader.cpp` `RTLD_LOCAL` 懒加载桥） |
| WireGuard 内核 | `boringtun 0.7`（BSD-3-Clause，静态链接 `libwgcore.a`，单线程 `poll` + `ip_network_table` LPM） |
| OpenVPN 内核 | `libovpn_engine.so`（`openvpn-connect 0.1.2` / OpenVPN 3 Core `3.11.7`，MPL-2.0 + `rustls` + 静态 `lz4`） |
| EasyTier 内核 | `libet_engine.so`（EasyTier `v2.7.2`，LGPL-3.0，惰性单线程 Tokio 运行时） |
| Tailscale 内核 | `libts_engine.so`（Tailscale `v1.106.8` + `wireguard-go`，BSD-3-Clause，`GOOS=android` 零 `PT_TLS`） |
| OpenConnect 内核 | `liboc_engine.so`（OpenConnect `v9.21`，LGPL-2.1 + 静态 `OpenSSL 3.5.10` / `libxml2` / `zlib`） |
| 共享网络保护 | `rust/ohos-netconn`（引用计数 + `OH_NetConn_BindSocket`） |
| 配置与密钥存储 | 主进程单写 Preferences + HUKS AES-256-GCM 硬件级加密存储 |
| 导入与扫码 | `DocumentViewPicker` + `PhotoViewPicker` + `ScanKit` + `PasteButton`（零敏感权限） |
| 编译目标 | `aarch64-unknown-linux-ohos`（真机）+ `x86_64-unknown-linux-ohos`（本地模拟器） |

## 2. 六条核心工程约束

1. **两阶段启动与两阶段切网（严禁 Rust 同步回调 ArkTS `protect`）**
   - 启动：ArkTS 走物理网解析 Endpoint → `prepareTunnel()` 返回 `handle + udpFds` → ArkTS `await protect(fd)` → `await create(vpnConfig)` → `startTunnel(handle, tunFd)`。
   - 切网：过滤 `BEARER_VPN` 自触发事件，三级恢复（① 物理网重解析 Endpoint 重握手 → ② `prepareNetworkUpdate` / `protect` / `commitNetworkUpdate` 带 `abortNetworkUpdate` 回滚 → ③ 完整重建 VPN）。
2. **连接状态机与握手语义**
   - `Disconnected → Preparing → Connecting → Connected ⇄ Reconnecting → Stopping → Disconnected / Failed`。
   - 建连主动发起一次初始握手确认 `Connected`；空闲期无新握手不误判掉线。
   - `PersistentKeepalive` 严格忠实 `.conf`（0/未配置则关闭），Rekey/重传交由 `boringtun::Tunn::update_timers()`。
3. **两层 `AllowedIPs` 路由与 Cryptokey Routing**
   - 系统层构造完整 `RouteInfo[]`；Rust 层做 LPM 与入站解密包源 IP 强校验。
4. **`tunFd` 所有权与 `eventfd` 退出**
   - Rust 仅借用 `tunFd`（不 `close`）；`stopTunnel()` 写 `eventfd` 毫秒级唤醒 `poll()` 并等待线程 `join()` 完全退出后，ArkTS 再调用 `vpnConnection.destroy()`。
5. **多进程安全与后台留存**
   - 私钥与 PSK 经 HUKS 加密存储，绝不经 `Want` 或 RPC 明文传输；Rust 侧使用 `zeroize` 清理敏感内存；日志严禁打印密钥。
   - 吸收 `tljk/FlClash-ohos` 后台长留存实践（VPN 扩展保活、系统长时任务/通知、RPC 断线重连与状态核验）。
6. **交叉编译依赖锁死**
   - `boringtun` 依赖 `ring`（含 C/ASM），构建脚本须配齐 OHOS NDK 的 `CC` / `AR` / `CFLAGS`，并将 `Cargo.lock` 纳入版本管理。
