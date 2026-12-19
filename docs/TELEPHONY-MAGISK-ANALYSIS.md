# Standalone APK 更新与 Magisk 兼容性

## 范围与测试来源

本记录针对 gx-bangsong 的 standalone Release APK；它们不是 ROM platform 签名版，也不代表通话、短信或联系人功能已完整验证。

- [Standalone GKUI app emulator probe，run 50433473736](https://github.com/gx-bangsong/GKUI-Pack/actions/runs/50433473736)：Android API 31、36 两个干净 Google APIs x86_64 AVD。对 8 个 Release APK 校验资产 SHA-256，使用 `aapt` / `apksigner` 读取包名、版本、SDK、签名，检查无 `sharedUserId`，并执行 `adb install -r`；8 款 APK 在两个 API 上均安装通过。
- [Magisk and GKUI module on AVD，run 50434582625](https://github.com/gx-bangsong/GKUI-Pack/actions/runs/50434582625)：Android API 31 x86_64 AVD，Magisk v31.1，安装普通版 GKUI-Pack 模块、重启并验证模块激活、模块 APK 和 PackageManager 路径。
- 旧的 [Magisk API 26 root-only baseline，run 50226530810](https://github.com/gx-bangsong/GKUI-Pack/actions/runs/50226530810) 只证明 API 26 AVD 中 Magisk root 可运行，不代表本次最新应用组合支持 API 26。

| 应用 | Release | APK `applicationId` | versionCode / versionName | min / target SDK | APK signer SHA-256 | Release asset SHA-256 |
|---|---|---|---:|---:|---|---|
| 日历 | `v20261217.7742` | `io.github.gxbangsong.gkuicalendar` | 7742 / `20261217.7742` | 23 / 34 | `2eaa964c9eae1ee70e131a6ca5f8f06d7c1c152a037cac33d01f585c758f214a` | `efbbb5c7914fa98e07398de51d8fc1c08d1ab5e41b4e96351ba8e9da995d5d7f` |
| 图库 | `v20261210.709` | `io.github.gxbangsong.gkuiphotos` | 709 / `20261210.709` | 30 / 36 | `2eaa964c9eae1ee70e131a6ca5f8f06d7c1c152a037cac33d01f585c758f214a` | `3953d81bbde47452597fc79742e0e67fb012204ef094b7a65eb5731c5efbcd84` |
| 计算器 | `v20261215.2426` | `io.github.gxbangsong.gkuicalculator` | 2426 / `20261215.2426` | 30 / 35 | `2eaa964c9eae1ee70e131a6ca5f8f06d7c1c152a037cac33d01f585c758f214a` | `4aa19bbdb72129aa9b6f2e94e7fe576b456772290e800b1dd3ed72438db313f2` |
| 时钟 | `v20261209.11533` | `io.github.gxbangsong.gkuiclock` | 11533 / `20261209.11533` | 27 / 34 | `2eaa964c9eae1ee70e131a6ca5f8f06d7c1c152a037cac33d01f585c758f214a` | `d229c68b082b016502a3f0a1eea568db8b10a953b2451ecc3051b29081a0f049` |
| 录音机 | `v20261206.505` | `io.github.gxbangsong.gkuirecorder` | 505 / `20261206.505` | 31 / 36 | `2eaa964c9eae1ee70e131a6ca5f8f06d7c1c152a037cac33d01f585c758f214a` | `3e458adb4da88d3d82d2e4d0240bca9a78ad0dbd14b8f1ed65484f03280b9207` |
| 拨号器 | `v23.10` | `com.gkui.dialer` | 2900010 / `23.10` | 26 / 36 | `26f0b587ad1db92f2ad345e67c5edeec7e94723230e60feaed4ffa8aa65a43f1` | `63d5b06299ab84d8994000681b28766201a9cc875915901664014da2fff8da88` |
| 联系人 | `v1.7.41` | `com.gkui.contacts` | 10741 / `1.7.41` | 26 / 36 | `26f0b587ad1db92f2ad345e67c5edeec7e94723230e60feaed4ffa8aa65a43f1` | `9abab65880bcb48238c5ea5993f5461af8b9a7733537d3500e2b54bb58669558` |
| 短信 | `v1.0.46` | `com.gkui.messaging` | 10001046 / `1.0.46` | 26 / 34 | `9b36cd2b5b8a59f33f86e0e7eaa2c593f546e46040edc49249dcd2ace87247c4` | `eb9b47e7bd98436e03123448a47fc8d719d216c8d3f64d4d0d0d18064ecb80b4` |

资产摘要来自 GitHub Releases API；APK 包名、版本、SDK 和 signer 来自真实 APK 检查。现用整套 standalone APK 的最低兼容 API 是 **31（Android 12）**，由 Recorder 的 `minSdk=31` 决定。

## 包名变更与用户数据边界

日历、图库、计算器、时钟和录音机的旧 legacy/debug 包名分别为 `ws.xsoh.etar.debug`、`org.lineageos.glimpse.dev`、`com.android.calculator2.dev`、`com.android.deskclock.dev`、`org.lineageos.recorder.dev`；本次采用的 standalone APK 使用表中的新包名。新旧包名不同，不属于同包覆盖升级，应用数据、设置、默认角色不会自动迁移。新包在干净 AVD 上未预装，但这不证明用户真机 `/data` 中没有同包副本；安装器 C8 检测到新包已有 `/data` 副本时会中止，不代为卸载。

## Magisk 可行性与权限边界

API 31 AVD 的完整模块安装验证证明：普通 `/system/app` systemless 挂载可在该测试镜像上让 PackageManager 注册本次模块应用。它不能证明真实 ROM、不同 ABI 或启动方式下都一致。

- 拨号 APK 请求 `CAPTURE_AUDIO_OUTPUT`、`MODIFY_PHONE_STATE`、`READ_PRIVILEGED_PHONE_STATE`、`STATUS_BAR`；录音机请求 `CAPTURE_AUDIO_OUTPUT`。普通 `/system/app` 不会因此自动获得这些特权，依赖它们的功能可能不可用。`privileged_ack` 表示接受功能受限，不代表授权已成功。
- 联系人和短信受 runtime permission 与 Android 默认应用角色约束；安装成功不等于已成为默认联系人、拨号器或短信应用。
- stock APK 不被覆盖。模块服务仍按映射可逆地管理 stock 包启用状态；`keep-stock` 与卸载恢复行为的真实设备表现仍需目标 ROM 验证。

## 仍未验证

真实设备和真实 ROM、KernelSU/APatch、A/B/OTA、通话/接听、SIM/电话状态、SMS/MMS 收发、联系人同步/账户、默认角色迁移、旧包数据迁移、bootloop 与卸载恢复均未验证。模拟器安装和 PackageManager 注册不等同于应用功能测试。APK 的部分上游许可证 / Release 二进制再分发条款也未能独立确认，详见仓库 `NOTICE.md` 和 `apps.yaml` 对应来源信息。
