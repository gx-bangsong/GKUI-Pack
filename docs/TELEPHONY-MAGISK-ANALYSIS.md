# Standalone 通讯应用与 Magisk 可行性

## 范围与测试来源

本记录针对 gx-bangsong 的 standalone Release APK，不代表 ROM 平台签名版本，也不代表完整电话/短信功能已验证。

GHA 工作流：[`Standalone GKUI app emulator probe`](https://github.com/gx-bangsong/GKUI-Pack/actions/runs/50179889098)，运行日期 2026-12-17。两个干净 AVD（Android API 26、36）逐 APK 执行了：GitHub Release asset SHA-256 校验、`aapt dump badging` / `xmltree`、`apksigner verify --print-certs`、stock 包是否存在、安装前 GKUI 包是否存在，以及 `adb install -r`。两端结果均为三款独立 APK 安装 PASS，安装前 GKUI 包均 absent，stock 同类包均 present；未检出 `sharedUserId`。

| 应用 | Release | `applicationId` | versionCode / versionName | min / target SDK | APK signer SHA-256 | Release asset SHA-256 |
|---|---|---|---|---|---|---|
| 拨号器 | `v23.10` | `com.gkui.dialer` | `2900010` / `23.10` | 26 / 36 | `26f0b587ad1db92f2ad345e67c5edeec7e94723230e60feaed4ffa8aa65a43f1` | `63d5b06299ab84d8994000681b28766201a9cc875915901664014da2fff8da88` |
| 联系人 | `v1.7.41` | `com.gkui.contacts` | `10741` / `1.7.41` | 26 / 36 | `26f0b587ad1db92f2ad345e67c5edeec7e94723230e60feaed4ffa8aa65a43f1` | `9abab65880bcb48238c5ea5993f5461af8b9a7733537d3500e2b54bb58669558` |
| 短信 | `v1.0.46` | `com.gkui.messaging` | `10001046` / `1.0.46` | 26 / 34 | `9b36cd2b5b8a59f33f86e0e7eaa2c593f546e46040edc49249dcd2ace87247c4` | `eb9b47e7bd98436e03123448a47fc8d719d216c8d3f64d4d0d0d18064ecb80b4` |

已知 stock 包（GHA emulator 中均存在）：`com.android.dialer`、`com.android.contacts`、`com.android.messaging`。三款 APK 均设置 `adb_install: false`：它们参与 systemless module 构建，但不进入 ADB 安装/卸载清单。

## Magisk 可行性判断

**结论：作为普通 `/system/app` systemless 文件叠加，技术上可行；完整替代 ROM 通讯应用的可用性未证实。** GHA 只证明相同 APK 可在 Android API 26/36 上作为独立用户应用与 stock 包并存安装，不能证明 Magisk mount、开机扫描、默认角色迁移或真实通话/短信工作。

预期模块流程是把 APK 放进本仓库已有的 `system/app/<Name>/` 树，由 Magisk 在开机时 systemless 挂载，PackageManager 重启扫描后识别为系统应用。`mode` 仍为 `coexist`，不覆盖 stock APK/分区；当前模块服务按 `stock-gkui-map.list` 在路径不同且 stock 启用时可逆停用 stock。用户已选择保留现有 stock-disable 行为；`keep-stock` 和卸载恢复仍可用于回退。

### 重要权限边界

- 拨号 APK 经实测请求 `CAPTURE_AUDIO_OUTPUT`、`MODIFY_PHONE_STATE`、`READ_PRIVILEGED_PHONE_STATE`、`STATUS_BAR`。它以非 platform 证书签名，且本仓库只把它放在 `/system/app`；这四项不会因此被授予。清单中的 `privileged_ack` 只是显式接受功能受限，不是授权豁免。依赖这些权限的通话录音、受保护电话状态或状态栏控制可能失效。
- 不把三款应用扩展到 `/system/priv-app`，不生成新的 privileged allowlist。即使改成 `priv-app`，Magisk 也不会把 debug 签名变成 ROM 的 platform 签名，signature 权限仍不能假定可得。
- 联系人/短信应用仍受 Android runtime permission 和默认应用角色控制。安装成功不等于已成为默认拨号器或默认短信应用；需要在系统设置中显式选择并在目标 ROM 验证。

## 许可证与再分发状态

`apps.yaml` 的 `Apache-2.0` 按其对应的 LineageOS 上游代码许可证记录；但在 GKUIMessage 源码提交 `5208c24e00fe3b23d3bd035f25869793454cb2a6` 的 GitHub tree 中未找到 `LICENSE` / `NOTICE` 文件，GitHub License API 也返回 404。Release 页面可下载 APK 并不等于获得明确的二进制再分发授权；本次无法独立确认 APK 的完整 third-party notices、商标/资源许可或 Release asset redistribution terms。用户已选择按 Apache-2.0 上游来源推定继续纳入并接受此残余风险。该决定不是对 APK/Release 二进制条款完成独立核验的结论。

## 未验证与安全边界

未在 GHA 或本地安装/启动 Magisk，也未实测模块刷入、重启后的 package scan、service 的 stock disable/恢复、角色切换、SIM/电话状态、MMS/SMS 收发、联系人同步/账户、数据继承、bootloop 或真实设备。API 26/36 的 AOSP emulator 仅用于 APK metadata 和 package install 试验；真实 ROM 的预装包、权限策略和默认角色实现可能不同。KernelSU/APatch 不属于本轮支持范围。

因此，在实际使用前应备份，确认目标设备已经 root 且 Magisk 可用；刷入后检查模块日志/`GKUI-diag.txt`，再手动设置默认拨号与短信应用并验证来电、拨出、SMS/MMS、联系人同步。若任何一步异常，使用 `keep-stock` 或卸载模块恢复 stock。不要把“APK emulator install PASS”表述为“Magisk 已验证”或“通讯功能已验证”。
