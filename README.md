# GKUI-Pack

把 [gx-bangsong](https://github.com/gx-bangsong) 的 GKUI 应用打包为 Magisk 模块。仓库只保存构建脚本和清单；APK 在构建时从各项目的 GitHub Releases 下载。

目前模块包含 8 个应用：日历、图库、计算器、时钟、录音机、拨号器、联系人和短信。`scripts/install_all.sh` 的 ADB 安装清单仍只有前 5 个；后三个仅通过 Magisk 模块安装。现用 standalone APK 的整套最低 SDK 为 31（Android 12）；单个应用的 minSdk 见 `apps.yaml` 注释。

## 构建模块

需要 Bash、Python 3、`zip`、`unzip` 和 GitHub CLI（`gh`）。先从 `apps.yaml` 指定的 Releases 下载 APK 到 `dist/apks/`，文件名须与 `asset_name` 完全相同。缺少文件时，构建会提示对应的下载命令。

```bash
bash build.sh --check --strict
bash build.sh
```

成功后模块 ZIP 位于 `dist/`。提交前可运行：

```bash
bash tests/test_build.sh
```

## 安装

### Magisk 模块

设备需已安装 Magisk 并能正常启动。Magisk 应用 → 模块 → 从本地安装，选择 `dist/GKUI-Pack-*.zip`，然后重启。

安装时按音量下可保留 ROM 自带应用；不按则模块会在开机后停用对应的 stock 应用。此操作可逆，卸载模块后会安排恢复本模块停用的应用。

刷入前，若 standalone GKUI 同包名应用已装在 `/data`，请先自行卸载；安装程序检测到这种情况会中止，不会替你卸载。五款原有应用切换为 standalone 后包名已改变，不是原位升级，旧版应用数据和设置不会自动迁移。请先备份，并在目标设备检查旧包状态。模块不会覆盖 stock APK，也不会改写系统分区中的文件。

拨号器以普通 `/system/app` 应用安装。它请求的部分特权权限不会因此获授，依赖这些权限的功能可能不可用；联系人和短信还需要在系统设置中选择默认应用。

### ADB 安装

ADB 路径仍用于日历、图库、计算器、时钟和录音机：

```bash
bash scripts/install_all.sh --dry-run
bash scripts/install_all.sh
bash scripts/uninstall_all.sh --dry-run
```

拨号器、联系人和短信不会通过这些脚本安装或卸载。

### Magisk 管理器在线更新

模块 ZIP 内的 `module.prop` 声明 `updateJson`，指向 GitHub 最新正式 Release 的 `update.json`。Release 工作流会把该 JSON 与普通版模块 ZIP 一并发布；Magisk 管理器可据此检查版本、打开更新日志并下载 ZIP。此更新通道只有在包含 `update.json` 的 Release 发布后才可用；本分支 / PR 构建本身不会成为在线更新源。

管理器更新包固定是普通版 `GKUI-Pack-<version>.zip`。如果当前刷的是 `recorderpriv` 特权变体，在线更新会回到普通版；如需继续使用特权变体，更新后需手动刷入同版本 `-recorderpriv.zip`。在线更新仅更新本模块，不会升级手机 ROM/Android 系统，也不迁移旧包名应用数据。

## 关于模拟器测试

Magisk 可以运行在 Android Emulator 上，但不是用 `adb install Magisk.apk` 就能完成：要修补 AVD 的 ramdisk/boot 镜像，再冷启动模拟器。API 26 的早期 GHA 实验已用 Magisk v31.1 修补并验证 root；当前最新应用组合的完整模块验收最低改为 API 31，因为 Recorder standalone 的 `minSdk=31`。独立 APK 在 API 31/36 上的包名、签名和安装探测，与 Magisk 模块刷入测试是不同验证范围。模拟器结果不代表真实设备兼容或通话/短信功能正常。详情见 [实验记录](docs/TELEPHONY-MAGISK-ANALYSIS.md)。

## 相关说明

- [通讯应用与 Magisk 分析](docs/TELEPHONY-MAGISK-ANALYSIS.md)：包名、签名、权限限制和未验证事项。
- `apps.yaml`：Release 版本、资产名称和 SHA-256 等构建信息。
- `NOTICE.md`：项目来源和许可说明。

GKUI-Pack 是独立的第三方打包项目，与 gx-bangsong 及 Magisk 官方项目无隶属关系。GKUIMessage APK 的再分发条款未能独立确认；本仓库按其 LineageOS 上游 Apache-2.0 许可记录并继续纳入，相关残余风险见分析文档。
