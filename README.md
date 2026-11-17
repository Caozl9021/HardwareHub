# HardwareHub

面向蓝天（Clevo）模具黑苹果（macOS / Hackintosh）的硬件状态监控与风扇温控套件，包含内核驱动 `ClevoFanProbe.kext`、后台守护进程 `hardwarehubd`、命令行工具 `hardwarehub` 以及原生菜单栏应用 `Hardware Hub.app`。

---

## 1. 开发起因

本项目最初是为了解决蓝天模具笔记本在 macOS 下**无法接管私有 EC 风扇控制**导致的噪音痛点：

- **独显无法屏蔽**：在搭配 `Intel UHD Graphics 630 + NVIDIA GeForce GTX 1650` 的双显卡机型上，因日常远程（如 UURemote）需要独显硬件加速，不能禁用独显（保持 `nvrm-pm = running`）。
- **EC 风扇频繁起转**：独显在 macOS 下保持待机通电会触发主板 EC 的风扇起转阈值，导致即便 CPU 温度不高、整机处于低负载状态，风扇也会频繁起转、噪音明显。
- **现有方案失效**：常规的 `SMCSuperIO.kext` 无法识别或控制蓝天私有 EC 风扇；而早期社区项目（如 `datasone/ClevoControl`，停更于 2019 年且面向旧款 P650RS）并不适用于当前模具与新版 macOS。

为此，项目通过分析 ACPI `WMI`（`PNP0C14`）暴露的 `WMBB` 接口，从零编写了 `ClevoFanProbe.kext` 内核驱动，并配套开发了持久化温控守护进程与 macOS 原生界面，实现静音、可控的风扇策略。

---

## 2. 适用机器与环境

- **已验证主力机型**：
  - 蓝天（Clevo）模具笔记本（PCI 子系统 ID：`1558:8560`）
  - SMBIOS：`MacBookPro16,1`
  - 显卡：`Intel UHD Graphics 630` + `NVIDIA GeForce GTX 1650`
- **理论兼容范围**：
  - 其他使用蓝天 ACPI `WMI`（`PNP0C14`）`WMBB` 方法读写温度/转速及设置风扇占空比（`SetDuty` / `SetAuto`）的蓝天系模具（含部分神舟、机械师、雷神等基于蓝天公模的笔记本）。
  - *注意：不同代际蓝天模具的 `WMBB` 方法定义或风扇数量可能存在差异，建议先使用 U 盘引导测试，确认 `ioreg` 能正常读取温度与转速后再写入主力 EFI。*
- **已测试系统与编译环境**：
  - `macOS 26.7.3`（Build `25G342`，Darwin `25.6.0`，`x86_64`）
  - OpenCore 引导，使用 Xcode Command Line Tools（`clang` / `make`）与 macOS SDK 编译。

---

## 3. 项目结构与功能

```text
HardwareHub/
├── ClevoFanProbe/       # IOKit 内核扩展 (Kext)，绑定 PNP0C14 (WMBB) 读写传感器与风扇占空比
├── daemon/              # hardwarehubd 后台守护进程 (LaunchDaemon)，负责温控曲线与策略执行
├── cli/                 # hardwarehub 命令行工具
├── app/                 # Hardware Hub.app (Cocoa 原生菜单栏与主控面板)
├── install.sh           # 一键编译并安装 daemon / cli / app
├── uninstall.sh         # 卸载服务与 App，恢复 EC 自动温控
└── sync_internal_efi.sh # 将编译好的 ClevoFanProbe.kext 同步到内置硬盘 EFI (disk0s1)
```

### 核心特性
- **三种温控模式**：
  - `Auto`：交还主板 EC 自动控制（进程退出时也会自动恢复 `SetAuto`）。
  - `Manual`：手动设定双风扇（Fan1 / Fan2）固定转速百分比，支持双风扇联动。
  - `Curve`：温控曲线模式，支持无级线性插值与 **2°C 降温迟滞（Hysteresis）**，防止临界温度附近风扇频繁启停；内置静音、平衡、性能三套预设曲线。
- **系统监控面板**：实时展示 CPU 温度与占用率、核显/独显温度与占用率、双风扇 RPM 与占空比、物理与压缩内存、系统卷磁盘占用。
- **降级读取**：即使后台服务 `hardwarehubd` 未连接，App 仍会直接从 IORegistry 读取 `ClevoFanProbe` 暴露的温度与转速信息。

---

## 4. 安装与使用

### 第一步：注入内核驱动 (`ClevoFanProbe.kext`)
1. 从 [Releases](../../releases) 下载打包压缩包（或自行 `make -C ClevoFanProbe` 编译）。
2. 将 `ClevoFanProbe.kext` 放入 OpenCore 的 `EFI/OC/Kexts/` 目录，并在 `config.plist` 的 `Kernel -> Add` 中启用它（可参考 `sync_internal_efi.sh` 中的配置项）。
3. 重启后可通过以下命令验证驱动是否加载成功：
   ```bash
   ioreg -c ClevoFanProbe -w 0
   ```

### 第二步：安装后台服务与客户端
在解压或源码目录中执行：
```bash
sudo ./install.sh
```
脚本会自动完成编译/部署 `/usr/local/bin/hardwarehubd`、`/usr/local/bin/hardwarehub`、注册 `/Library/LaunchDaemons/com.hardwarehub.daemon.plist`，并将 `Hardware Hub.app` 安装至 `/Applications/`。

### 卸载
```bash
sudo ./uninstall.sh
```

---

## 5. 后续规划 (Roadmap)

目前项目仍处于早期可用阶段，后续计划重点改进以下方面：

1. **服务稳定性增强**：优化 `hardwarehubd` 的 LaunchDaemon 生命周期管理、Socket 异常恢复与日志输出，解决偶发连接失败（界面提示“未安装服务”）的问题，并在 App 内增加一键启动/重启后台服务功能。
2. **自定义温控曲线编辑器**：支持在 GUI 界面中直接拖拽或编辑曲线控制点，并支持 CPU/GPU 独立双风扇曲线。
3. **更多蓝天模具与传感器适配**：收集不同型号蓝天模具的 `WMBB` / EC 差异，补充更多温度传感器（如 NVMe、主板供电等）监控。
4. **开机自启与菜单栏体验优化**：完善登录项管理与低开销刷新机制。

---

## 6. 开源协议

本项目基于 [MIT License](LICENSE) 开源。
