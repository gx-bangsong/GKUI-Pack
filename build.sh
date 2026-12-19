#!/usr/bin/env bash
# shellcheck shell=bash
# =============================================================================
# build.sh —— GKUI-Pack 构建入口,同时也是全仓库唯一的 apps.yaml 解析入口
#
# 用法:
#   bash build.sh                    校验清单 → APK 门禁 → 渲染模块 → 打包 zip
#   bash build.sh --check            只校验清单(字段规则 + TODO 门禁)
#   bash build.sh --dump-apps-json   输出 apps.yaml 规范化 JSON(其他脚本复用)
#   bash build.sh --list             打印条目摘要(不校验,不会失败)
#   bash build.sh --no-zip           渲染模块但不打包(调试用)
#   bash build.sh --collect-only     只采集真实值(不产出模块,永远返回非零)
#                                    用途:apps.yaml 里 signer_sha256 / sha256 还是 TODO 时,
#                                    先用它在 CI/本地把"该填什么值"打印出来。
#                                    它**不会**改写 apps.yaml,也不产出任何 zip。
#
# 供其它脚本复用的机器可读输出(本仓库其它脚本一律通过这两个模式读取 apps.yaml,
# 不允许各自解析 YAML):
#   bash build.sh --emit-tsv         制表符分隔,仅 module enabled 条目
#   bash build.sh --emit-tsv-adb     制表符分隔,仅 adb_install!=false 的条目
#   bash build.sh --emit-tsv-all     制表符分隔,含 disabled 条目
#   字段顺序:id name application_id stock_package repo upstream license source_url
#            release_tag asset_name sha256 signer_sha256 installed_version_code
#            install_as mode confidence enabled
#
# 选项:
#   --strict       disabled 条目里的 TODO/unverified 也视为失败(字面版 C7)
#   --no-color     关闭彩色输出
#   --help
#
# 环境变量:
#   APK_DIR        APK 来源目录,默认 <repo>/dist/apks
#   DIST_DIR       产物目录,默认 <repo>/dist
#   VERSION        module.prop 的 version(默认取 git describe / 短 sha)
#   VERSION_CODE   module.prop 的 versionCode(默认按 UTC 时间生成,必须是整数)
#   AAPT / APKSIGNER   传给 scripts/preflight-apk.sh 的工具路径覆盖
#
# 退出码:0 成功 | 1 校验或门禁失败 | 2 用法/环境错误
#
# 设计要点(勿改,改了会破坏硬约束):
#   C1/C7  未知值必须是 TODO,并且在构建时**失败**,绝不降级为 warning。
#   C2     mode 只允许 coexist;绝不写 stock 应用目录或替换 stock APK;原始包名映射导致
#          PackageManager 合并的 stock 名称必须跳过停用;其余只通过 pm disable-user / pm enable 可逆切换。
#   C3     普通版只装 system/app;普通 APK 不进入特权目录或生成白名单 XML。
#          检出 privileged 权限申请的条目默认**被排除出普通版**(fail-safe);
#          只有条目**显式写明** privileged_ack: true 时,才允许以 install_as: system_app
#          纳入 /system/app —— 这些权限在 /system/app 下**不会被授予**,依赖它们的
#          功能不会生效,因此报告 / 清单 / 构建摘要必须逐条标注申请了哪些特权权限
#          (可选字段 privileged_note 用来写明具体后果,如"通话录音不会生效")。
#          唯一例外是构建后单独生成的 Recorder 特权变体。
#   C5     构建产物只进 dist/(已被 .gitignore 忽略),仓库内不落任何 APK。
#   C8     与 /data 同包名的冲突检查由 module/customize.sh 在安装期执行。
# =============================================================================

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APPS_YAML="$ROOT/apps.yaml"
APK_DIR="${APK_DIR:-$ROOT/dist/apks}"
DIST_DIR="${DIST_DIR:-$ROOT/dist}"
PREFLIGHT="$ROOT/scripts/preflight-apk.sh"

MODE="build"
STRICT=0
NO_ZIP=0
COLLECT=0

# ---------------------------------------------------------------------------
# 输出helpers
# ---------------------------------------------------------------------------
if [ -t 1 ]; then
  C_RED=$'\033[31m'; C_GRN=$'\033[32m'; C_YEL=$'\033[33m'; C_BLD=$'\033[1m'; C_RST=$'\033[0m'
else
  C_RED=''; C_GRN=''; C_YEL=''; C_BLD=''; C_RST=''
fi

log()  { printf '%s\n' "$*"; }
info() { printf '%s\n' "[信息] $*"; }
warn() { printf '%s%s%s\n' "$C_YEL" "[警告] $*" "$C_RST" >&2; }
die()  { printf '%s%s%s\n' "$C_RED" "[失败] $*" "$C_RST" >&2; exit "${2:-1}"; }

usage() {
  sed -n '3,30p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

# ---------------------------------------------------------------------------
# apps.yaml 解析器(受限 YAML 子集,纯 stdlib,离线可用)
#
# 为什么不用 PyYAML:本工程要求"离线、零第三方依赖"就能跑通;CI 与用户机器都不
# 保证装了 PyYAML。因此这里实现一个**受限子集**解析器,只支持本清单实际用到的
# 语法:块式映射、块式序列、标量、整行注释、行尾注释。
# 不支持(遇到即报错,绝不猜测):内联集合 [] {}、多行标量 | >、锚点/别名 & *、
# 多文档 --- ...、制表符缩进、复杂键。apps.yaml 的完整 YAML 合法性由 CI 的
# yamllint 兜底。
# ---------------------------------------------------------------------------
apps_python() {
  python3 - "$APPS_YAML" "$@" <<'PYEOF'
# -*- coding: utf-8 -*-
"""apps.yaml 受限子集解析 + 规范化 + 校验(由 build.sh 内嵌调用)"""
import json
import re
import sys

FIELDS = [
    "id", "name", "application_id", "stock_package", "repo", "upstream", "license",
    "source_url", "release_tag", "asset_name", "sha256", "signer_sha256",
    "installed_version_code", "install_as", "mode", "confidence", "enabled",
]
# 可选字段(不进入 --emit-tsv 的 17 列契约,只出现在 --dump-apps-json 里):
#   standalone_ack   C4 窄范围例外:只允许经验证的 gx-bangsong 三款独立包名 variant。
#                    APK 仍必须在 preflight 中无 sharedUserId;此 ack 不放宽该门禁。
#   adb_install      缺省 true；false 表示只进入 systemless module,不进入 adb install/uninstall 脚本。
#   privileged_ack   C3 显式确认制:true 时允许"申请了特权权限"的 APK 以普通系统应用
#                    (system/app)纳入模块;缺省 / false 一律保持原有排除行为(fail-safe)。
#   privileged_note  仅与 privileged_ack: true 搭配:写明这些权限拿不到的具体后果
#                    (如"通话录音不会生效,需 priv 变体"),原样进入报告 / 清单 / 摘要。
#   runtime_permissions_only / runtime_permissions_exclude 可选的、互斥的运行时权限过滤器。
#     最终列表始终以 APK aapt badging 的 uses-permission 与设备权限表为准。
OPTIONAL_FIELDS = [
    "standalone_ack",
    "adb_install",
    "privileged_ack",
    "privileged_note",
    "runtime_permissions_only",
    "runtime_permissions_exclude",
    "previous_release_tag",
    "previous_asset_name",
    "previous_sha256",
    "previous_signer_sha256",
]
ALL_FIELDS = FIELDS + OPTIONAL_FIELDS
REQUIRED = [
    "id", "name", "application_id", "stock_package", "repo", "upstream", "license",
    "release_tag", "asset_name", "sha256", "signer_sha256", "installed_version_code",
    "install_as", "mode", "confidence", "enabled",
]
# C4:仅允许显式登记、经 GHA 实测可独立安装的三个 gx-bangsong standalone APK。
# 其他匹配类别仍 fail-closed;所有 APK 的 sharedUserId 由 preflight G2 单独拒绝。
C4_RE = re.compile(r"(dialer|telephony|messaging|contacts)", re.I)
STANDALONE_ALLOWLIST = {
    "dialer": ("gx-bangsong/GKUIDialer", "com.gkui.dialer", "com.android.dialer"),
    "contacts": ("gx-bangsong/GKUIContacts", "com.gkui.contacts", "com.android.contacts"),
    "sms": ("gx-bangsong/GKUIMessage", "com.gkui.messaging", "com.android.messaging"),
}
RE_ID = re.compile(r"^[a-z][a-z0-9_]*$")
RE_NAME = re.compile(r"^[A-Za-z][A-Za-z0-9_]*$")
RE_PKG = re.compile(r"^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z0-9_]+)+$")
RE_HEX64 = re.compile(r"^[0-9a-f]{64}$")
# 目录名卫生:这些名字不能作为模块内 app 目录名
FORBIDDEN_NAMES = {"priv-app", "priv_app", "app", "system", "build", "dist"}
ALLOWED_MODE = {"coexist"}
ALLOWED_INSTALL_AS = {"system_app"}


class YamlError(Exception):
    """受限 YAML 子集解析错误"""


def strip_comment(text):
    """去掉行尾注释(尊重引号;只在 ' #' 处截断)"""
    out = []
    in_s = in_d = False
    for i, ch in enumerate(text):
        if ch == "'" and not in_d:
            in_s = not in_s
        elif ch == '"' and not in_s:
            in_d = not in_d
        elif ch == "#" and not in_s and not in_d and (i == 0 or text[i - 1] in " \t"):
            break
        out.append(ch)
    return "".join(out).rstrip()


def to_scalar(tok, ln):
    """标量转换(token, 行号)"""
    tok = tok.strip()
    if tok == "":
        return None
    if len(tok) >= 2 and tok[0] == tok[-1] and tok[0] in ('"', "'"):
        return tok[1:-1]
    low = tok.lower()
    if low in ("null", "~"):
        return None
    if low in ("true", "false"):
        return low == "true"
    if re.fullmatch(r"-?\d+", tok):
        return int(tok)
    if tok[0] in "[{&*!|>%@`":
        raise YamlError(
            "第 %d 行:本工程只支持受限 YAML 块式子集,不支持该语法: %s" % (ln, tok)
        )
    return tok


def split_kv(text, ln):
    """按第一个 '键: 值' 拆分(尊重引号;冒号后必须紧跟空格或行尾)"""
    in_s = in_d = False
    for i, ch in enumerate(text):
        if ch == "'" and not in_d:
            in_s = not in_s
        elif ch == '"' and not in_s:
            in_d = not in_d
        elif ch == ":" and not in_s and not in_d and (i + 1 == len(text) or text[i + 1] == " "):
            return text[:i].strip(), text[i + 1:].strip()
    raise YamlError('第 %d 行:不是合法的 "键: 值" 形式: %s' % (ln, text))


def looks_kv(text):
    try:
        split_kv(text, 0)
        return True
    except YamlError:
        return False


def preprocess(text):
    """按行预处理 → [(缩进, 文本, 行号)]"""
    out = []
    for n, raw in enumerate(text.splitlines(), 1):
        lead = raw[: len(raw) - len(raw.lstrip(" \t"))]
        if "\t" in lead:
            raise YamlError("第 %d 行:缩进中不允许使用制表符(请改用空格)" % n)
        line = strip_comment(raw)
        if not line.strip():
            continue
        if line.strip() in ("---", "..."):
            if n == 1 and line.strip() == "---":
                continue
            raise YamlError("第 %d 行:不支持多文档分隔符 %s" % (n, line.strip()))
        indent = len(line) - len(line.lstrip(" "))
        out.append((indent, line.strip(), n))
    return out


def parse_seq(lines, pos, indent):
    items = []
    while pos < len(lines):
        ind, text, ln = lines[pos]
        if ind < indent:
            break
        if ind > indent:
            raise YamlError("第 %d 行:序列项缩进不一致" % ln)
        if not (text == "-" or text.startswith("- ")):
            break
        rest = text[1:].strip()
        pos += 1
        if rest == "":
            if pos < len(lines) and lines[pos][0] > indent:
                val, pos = parse_block(lines, pos, lines[pos][0])
                items.append(val)
            else:
                items.append(None)
            continue
        if not looks_kv(rest):
            items.append(to_scalar(rest, ln))
            continue
        # 序列项内部是映射:第一对键值写在同一行,后续键在更深缩进处
        item = {"__line__": ln}
        key, val = split_kv(rest, ln)
        if val == "":
            if pos < len(lines) and lines[pos][0] > indent:
                sub, pos = parse_block(lines, pos, lines[pos][0])
                item[key] = sub
            else:
                item[key] = None
        else:
            item[key] = to_scalar(val, ln)
        while pos < len(lines):
            ind2, text2, ln2 = lines[pos]
            if ind2 <= indent:
                break
            if not looks_kv(text2):
                raise YamlError("第 %d 行:此处应为 键: 值: %s" % (ln2, text2))
            key2, val2 = split_kv(text2, ln2)
            if key2 in item:
                raise YamlError("第 %d 行:重复键 %s" % (ln2, key2))
            pos += 1
            if val2 == "":
                if pos < len(lines) and lines[pos][0] > ind2:
                    sub2, pos = parse_block(lines, pos, lines[pos][0])
                    item[key2] = sub2
                else:
                    item[key2] = None
            else:
                item[key2] = to_scalar(val2, ln2)
        items.append(item)
    return items, pos


def parse_map(lines, pos, indent):
    out = {}
    while pos < len(lines):
        ind, text, ln = lines[pos]
        if ind < indent:
            break
        if ind > indent:
            raise YamlError("第 %d 行:缩进不一致" % ln)
        if text == "-" or text.startswith("- "):
            raise YamlError("第 %d 行:此处不应出现序列项" % ln)
        key, val = split_kv(text, ln)
        if key in out:
            raise YamlError("第 %d 行:重复键 %s" % (ln, key))
        pos += 1
        if val == "":
            if pos < len(lines) and lines[pos][0] > indent:
                sub, pos = parse_block(lines, pos, lines[pos][0])
                out[key] = sub
            else:
                out[key] = None
        else:
            out[key] = to_scalar(val, ln)
    return out, pos


def parse_block(lines, pos, indent):
    if pos >= len(lines):
        return None, pos
    text = lines[pos][1]
    if text == "-" or text.startswith("- "):
        return parse_seq(lines, pos, indent)
    return parse_map(lines, pos, indent)


def load_apps_yaml(path):
    with open(path, "r", encoding="utf-8") as fh:
        text = fh.read()
    lines = preprocess(text)
    if not lines:
        raise YamlError("文件为空")
    if lines[0][0] != 0:
        raise YamlError("第 %d 行:顶层内容必须顶格(缩进 0)" % lines[0][2])
    doc, pos = parse_block(lines, 0, 0)
    if pos != len(lines):
        raise YamlError("第 %d 行:解析在预期之外结束" % lines[pos][2])
    if not isinstance(doc, dict):
        raise YamlError("顶层必须是映射(键: 值)")
    return doc


def is_todo(val):
    return isinstance(val, str) and val.strip().upper().startswith("TODO")


def norm_hex(val):
    return re.sub(r"[:\s]", "", str(val)).lower()


def norm_entry(raw, idx):
    """规范化单条目:补齐字段顺序,记录 TODO / 未知字段"""
    raw = dict(raw)
    line_no = raw.pop("__line__", None)
    entry = {"_index": idx, "_line": line_no}
    unknown = []
    for key in raw:
        if key not in ALL_FIELDS:
            unknown.append(key)
    for key in ALL_FIELDS:
        entry[key] = raw.get(key)
    entry["_unknown"] = unknown
    entry["_present_fields"] = list(raw.keys())
    entry["_todo_fields"] = [k for k in ALL_FIELDS if is_todo(entry.get(k))]
    if isinstance(raw.get("enabled"), bool):
        pass
    entry["_enabled"] = entry.get("enabled") is True
    return entry


def load(path):
    doc = load_apps_yaml(path)
    for key in doc:
        if key not in ("schema_version", "apps"):
            raise YamlError("顶层出现未知键: %s" % key)
    if "apps" not in doc or not isinstance(doc.get("apps"), list):
        raise YamlError("缺少顶层 apps 列表")
    entries = [norm_entry(a, i) for i, a in enumerate(doc["apps"])]
    return doc.get("schema_version"), entries


def validate(schema_version, entries, strict=False, allow_todo=False):
    """返回 (errors, warnings, skipped)

    allow_todo=True(仅 --collect-only 采集模式使用)时,把 TODO / confidence 类问题
    从"错误"降级为"警告"。**任何硬规则(C2/C3/C4/格式/重复)依然必须失败**。
    """
    errors, warnings, skipped = [], [], []
    for entry in entries:
        eid = entry.get("id") if isinstance(entry.get("id"), str) else "#%d" % (entry["_index"] + 1)
        if entry.get("_line"):
            eid = "%s(第 %d 行)" % (eid, entry["_line"])
        problems, notes = [], []

        if schema_version != 1:
            errors.append("schema_version 必须是 1,当前为 %r" % (schema_version,))

        for key in entry["_unknown"]:
            errors.append("%s: 出现未知字段 %s(可能是拼写错误)" % (eid, key))

        # --- C4:类别只允许经验证的三款 standalone APK,并要求显式确认 ---
        c4_fields = [
            key for key in FIELDS
            if isinstance(entry.get(key), str) and C4_RE.search(entry.get(key))
        ]
        standalone_ack = entry.get("standalone_ack")
        if standalone_ack is not None and not isinstance(standalone_ack, bool):
            errors.append("%s: standalone_ack 只允许 true/false" % eid)
        if c4_fields or standalone_ack is True:
            allowed = STANDALONE_ALLOWLIST.get(entry.get("id"))
            actual = (entry.get("repo"), entry.get("application_id"), entry.get("stock_package"))
            if standalone_ack is not True:
                errors.append(
                    "%s: C4 类别必须显式写 standalone_ack: true(仅经验证的独立 variant 可纳入)" % eid
                )
            if allowed is None or actual != allowed:
                errors.append(
                    "%s: C4 standalone variant 不在窄范围 allowlist 中(id/repo/application_id/stock 不匹配)" % eid
                )

        # --- mode / install_as:任何条目都不许越界 ---
        mode = entry.get("mode")
        if mode not in ALLOWED_MODE:
            errors.append(
                "%s: mode=%r 非法;只允许 coexist(C2:模块不覆盖 stock APK,PackageManager rename/merge 由运行期映射保护)" % (eid, mode)
            )
        install_as = entry.get("install_as")
        if install_as not in ALLOWED_INSTALL_AS:
            errors.append(
                "%s: install_as=%r 非法;只允许 system_app(C3:禁止使用特权应用目录)" % (eid, install_as)
            )

        enabled = entry["_enabled"]
        if enabled is None or entry.get("enabled") is None:
            errors.append("%s: 缺少 enabled 字段" % eid)

        # --- 必填字段与 TODO 门禁(C1/C7) ---
        for key in REQUIRED:
            val = entry.get(key)
            if key == "stock_package" and key in entry["_present_fields"] and val in (None, "", "-"):
                # 明确登记无对应 stock 包时允许为空或 '-'；构建时不生成到 stock 列表。
                continue
            if val is None:
                problems.append("缺少必填字段 %s" % key)
            elif is_todo(val):
                problems.append("%s 为 TODO(需实测/实算后填入)" % key)

        runtime_filter_fields = (
            "runtime_permissions_only",
            "runtime_permissions_exclude",
        )
        if all(key in entry["_present_fields"] for key in runtime_filter_fields):
            errors.append(
                "%s: runtime_permissions_only 与 runtime_permissions_exclude 互斥,不可同时设置" % eid
            )
        for key in OPTIONAL_FIELDS:
            if key in runtime_filter_fields:
                runtime_permissions = entry.get(key)
                if key in entry["_present_fields"] and not isinstance(runtime_permissions, list):
                    errors.append("%s: %s 必须是权限名字符串列表" % (eid, key))
                elif isinstance(runtime_permissions, list):
                    seen_runtime_permissions = set()
                    for permission in runtime_permissions:
                        if not isinstance(permission, str) or not RE_PKG.fullmatch(permission):
                            errors.append(
                                "%s: %s 含非法权限名 %r" % (eid, key, permission)
                            )
                        elif permission in seen_runtime_permissions:
                            errors.append(
                                "%s: %s 重复声明 %s" % (eid, key, permission)
                            )
                        else:
                            seen_runtime_permissions.add(permission)
                continue
            if is_todo(entry.get(key)):
                problems.append("%s 为 TODO(需实测/实算后填入)" % key)

        if entry.get("confidence") != "confirmed":
            problems.append("confidence=%r 不是 confirmed" % (entry.get("confidence"),))
        if entry.get("enabled") is not None and not isinstance(entry.get("enabled"), bool):
            errors.append("%s: enabled 必须是 true/false" % eid)
        if "adb_install" in entry["_present_fields"] and not isinstance(entry.get("adb_install"), bool):
            errors.append("%s: adb_install 必须是 true/false" % eid)

        # --- C3 显式确认制:privileged_ack 只能是 true/false;note 只能伴随 ack: true ---
        ack = entry.get("privileged_ack")
        if ack is not None and not isinstance(ack, bool):
            errors.append(
                "%s: privileged_ack=%r 非法;只允许 true/false(缺省等同 false:检出特权权限即排除)" % (eid, ack)
            )
        note = entry.get("privileged_note")
        if note is not None:
            if not isinstance(note, str) or not note.strip():
                errors.append("%s: privileged_note 必须是非空文本" % eid)
            elif ack is not True:
                errors.append(
                    "%s: privileged_note 只能与 privileged_ack: true 搭配使用(当前 privileged_ack=%r)" % (eid, ack)
                )

        # --- 字段格式 ---
        if isinstance(entry.get("id"), str) and not is_todo(entry["id"]) and not RE_ID.match(entry["id"]):
            errors.append("%s: id 只允许小写字母/数字/下划线,且以字母开头" % eid)
        name = entry.get("name")
        if isinstance(name, str) and not is_todo(name):
            if not RE_NAME.match(name):
                errors.append("%s: name=%r 非法(仅允许字母/数字/下划线,字母开头)" % (eid, name))
            elif name.lower() in FORBIDDEN_NAMES:
                errors.append("%s: name=%r 是保留名,不能作为模块内目录名" % (eid, name))
        for key in ("application_id", "stock_package"):
            val = entry.get(key)
            if key == "stock_package" and key in entry["_present_fields"] and val in (None, "", "-"):
                continue
            if isinstance(val, str) and not is_todo(val) and not RE_PKG.match(val):
                errors.append("%s: %s=%r 不是合法的包名形式" % (eid, key, val))
        # --- C2:GKUI applicationId 必须与 stock 包名不同 ---
        aid, stock = entry.get("application_id"), entry.get("stock_package")
        if isinstance(aid, str) and isinstance(stock, str) and stock not in ("", "-") and not is_todo(aid) and not is_todo(stock):
            if aid == stock:
                errors.append(
                    "%s: application_id 与 stock_package 相同(%s);coexist 模式要求两者不同(C2)" % (eid, aid)
                )
        for key in ("sha256", "signer_sha256", "previous_sha256", "previous_signer_sha256"):
            val = entry.get(key)
            if isinstance(val, str) and not is_todo(val) and not RE_HEX64.match(norm_hex(val)):
                errors.append("%s: %s 必须是 64 位小写 hex(当前为 %r)" % (eid, key, val))
        ivc = entry.get("installed_version_code")
        # 允许整数(设备实测的 versionCode)或字面量 none(实测:设备上未安装该包名)。
        # none 是**测量结果**,不是"未知":设备上无副本 → 不存在被 /data 压制的问题。
        if (ivc is not None and not is_todo(ivc) and not isinstance(ivc, int)
                and str(ivc).lower() != "none"):
            errors.append("%s: installed_version_code 必须是整数或 none(均为设备实测值)" % eid)
        lic = entry.get("license")
        if isinstance(lic, str) and not is_todo(lic) and lic.upper().startswith("GPL"):
            src = entry.get("source_url")
            if src is None or is_todo(src):
                problems.append("license=%s 必须提供 source_url(GPL 的对应源码链接)" % lic)

        if problems:
            if enabled and allow_todo:
                warnings.extend("%s: %s(采集模式:仅提示,不阻断)" % (eid, p) for p in problems)
            elif enabled:
                errors.extend("%s: %s" % (eid, p) for p in problems)
            else:
                reason = "条目已禁用(enabled: false),未参与构建"
                skipped.append((eid, reason, problems))
                if strict:
                    errors.extend("%s: %s(strict 模式)" % (eid, p) for p in problems)
                # 非 strict 时不逐条刷警告:完整缺口清单已在上面的 [跳过] 行里给出
        elif not enabled:
            skipped.append((eid, "条目已禁用(enabled: false),未参与构建", []))

        notes and warnings.extend(notes)
    # --- 重复检查 ---
    seen_ids, seen_names, seen_stock, seen_application_ids = {}, {}, {}, {}
    all_stock_packages, all_application_ids = {}, {}
    for entry in entries:
        eid = entry.get("id")
        if isinstance(eid, str) and not is_todo(eid):
            if eid in seen_ids:
                errors.append("id 重复: %s" % eid)
            seen_ids[eid] = True
        application_id = entry.get("application_id")
        stock = entry.get("stock_package")
        if isinstance(application_id, str) and not is_todo(application_id):
            all_application_ids[application_id] = True
        if isinstance(stock, str) and stock not in ("", "-") and not is_todo(stock):
            all_stock_packages[stock] = True
        if not entry["_enabled"]:
            continue
        if isinstance(application_id, str) and not is_todo(application_id):
            if application_id in seen_application_ids:
                errors.append("两个 enabled 条目共享同一个 application_id(%s)" % application_id)
            seen_application_ids[application_id] = True
        name = entry.get("name")
        if isinstance(name, str) and not is_todo(name):
            if name.lower() in seen_names:
                errors.append("enabled 条目的 name 重复: %s(模块内目录会冲突)" % name)
            seen_names[name.lower()] = True
        if isinstance(stock, str) and stock not in ("", "-") and not is_todo(stock):
            if stock in seen_stock:
                errors.append(
                    "两个 enabled 条目共享同一个 stock_package(%s):同类应用重复入包" % stock
                )
            seen_stock[stock] = True
    for stock in all_stock_packages:
        if stock in all_application_ids:
            errors.append(
                "stock_package %s 与任意 application_id 冲突;拒绝生成可能误停 GKUI 应用的包清单" % stock
            )
    if not any(e["_enabled"] for e in entries):
        errors.append("没有任何 enabled: true 的条目,模块无内容")
    return errors, warnings, skipped


def emit_report(schema_version, entries, errors, warnings, skipped):
    lines = []
    lines.append("apps.yaml 校验: schema_version=%r,条目 %d 条" % (schema_version, len(entries)))
    for entry in entries:
        state = "纳入构建" if entry["_enabled"] else "跳过"
        ack = "  privileged_ack=true" if entry.get("privileged_ack") is True else ""
        lines.append(
            "  [%s] id=%-10s name=%-16s application_id=%-28s stock=%s%s"
            % (state, entry.get("id"), entry.get("name"), entry.get("application_id"), entry.get("stock_package"), ack)
        )
    for eid, reason, problems in skipped:
        detail = (";" + "、".join(problems)) if problems else ""
        lines.append("  [跳过] %s:%s%s" % (eid, reason, detail))
    for text in warnings:
        lines.append("  [警告] %s" % text)
    for text in errors:
        lines.append("  [错误] %s" % text)
    return "\n".join(lines)


def main():
    if len(sys.argv) < 2:
        sys.stderr.write("用法: build.sh --check|--dump-apps-json|--list|--emit-tsv|--emit-tsv-adb|--emit-tsv-all\n")
        return 2
    path = sys.argv[1]
    flags = sys.argv[2:]
    mode = flags[0] if flags else "--validate"
    strict = "--strict" in flags
    allow_todo = "--allow-todo" in flags
    try:
        schema_version, entries = load(path)
    except YamlError as exc:
        sys.stderr.write("[失败] 解析 apps.yaml 失败: %s\n" % exc)
        return 1
    if mode == "--dump-apps-json":
        out = {"schema_version": schema_version, "apps": []}
        for entry in entries:
            clean = {k: entry.get(k) for k in ALL_FIELDS}
            clean["_line"] = entry["_line"]
            clean["_todo_fields"] = entry["_todo_fields"]
            clean["_enabled"] = entry["_enabled"]
            out["apps"].append(clean)
        json.dump(out, sys.stdout, ensure_ascii=False, indent=2)
        sys.stdout.write("\n")
        return 0
    errors, warnings, skipped = validate(schema_version, entries, strict=strict, allow_todo=allow_todo)
    if mode == "--list":
        sys.stdout.write(emit_report(schema_version, entries, [], warnings, skipped) + "\n")
        return 0
    if mode in ("--emit-tsv", "--emit-tsv-adb", "--emit-tsv-all"):
        for entry in entries:
            if not entry["_enabled"] and mode in ("--emit-tsv", "--emit-tsv-adb"):
                continue
            if mode == "--emit-tsv-adb" and entry.get("adb_install") is False:
                continue
            row = []
            for k in FIELDS:
                val = entry.get(k)
                if isinstance(val, bool):
                    val = "true" if val else "false"
                row.append("" if val is None else "%s" % val)
            if any("\t" in cell or "\n" in cell for cell in row):
                sys.stderr.write("[失败] %s 的字段含制表符/换行,无法传递\n" % entry.get("id"))
                return 1
            sys.stdout.write("\t".join(row) + "\n")
        return 0
    sys.stdout.write(emit_report(schema_version, entries, errors, warnings, skipped) + "\n")
    if errors:
        sys.stdout.write(
            "\n校验失败:%d 处问题。\n"
            "说明:本工程禁止编造未知值(C1/C7)。请先用 scripts/probe-device.sh 采集设备实测值、\n"
            "     用 scripts/preflight-apk.sh 采集 sha256/签名指纹,再回填 apps.yaml。\n"
            "     若某项确实无法确认,请保持 TODO 并让构建失败,不要填入猜测值。\n" % len(errors)
        )
        return 1
    sys.stdout.write("\n校验通过。\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
PYEOF
}

# ---------------------------------------------------------------------------
# 小工具
# ---------------------------------------------------------------------------
need_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "缺少命令 $1,请先安装" 2
}

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    die "缺少 sha256 工具(sha256sum 或 shasum)" 2
  fi
}

norm_hex() { printf '%s' "${1:-}" | tr -d ':\ ' | tr '[:upper:]' '[:lower:]'; }

# 从 preflight 的 JSON 结果里取一个顶层字段
json_get() { # $1=json文件 $2=字段名
  python3 -c '
import json, sys
try:
    with open(sys.argv[1], "r", encoding="utf-8") as fh:
        data = json.load(fh)
except Exception:
    sys.stdout.write("")
    sys.exit(0)
val = data.get(sys.argv[2], "")
if isinstance(val, bool):
    val = "true" if val else "false"
sys.stdout.write("" if val is None else str(val))
' "$1" "$2"
}

collect_values() { # $1=门禁json $2=app-id $3=包名 $4=解包后 APK sha256 $5=资产 sha256 $6=资产名
  python3 - "$1" "$2" "$3" "$4" "$5" "$6" <<'PYEOF'
# -*- coding: utf-8 -*-
"""输出一个便于人工回填的采集块(只打印,不写 apps.yaml)"""
import json
import sys

path, app_id, pkg, apk_sha, asset_sha, asset_name = sys.argv[1:7]
try:
    with open(path, "r", encoding="utf-8") as fh:
        data = json.load(fh)
except Exception:
    data = {}


def val(key):
    v = data.get(key)
    return "<未取到>" if v in (None, "") else str(v)


print("=== %s ===" % app_id)
print("  apps.yaml 当前 application_id : %s" % pkg)
print("  APK 内真实 application_id     : %s" % val("application_id"))
print("  version_code                  : %s" % val("version_code"))
print("  version_name                  : %s" % val("version_name"))
print("  signer_sha256                 : %s" % val("signer_sha256"))
print("  asset_name                    : %s" % asset_name)
print("  asset_sha256                  : %s" % asset_sha)
print("  apk_sha256(解包后待安装物)    : %s" % apk_sha)
print("  module_suitable               : %s" % ("true" if data.get("module_suitable") else "false"))
perms = data.get("privileged_permissions") or []
print("  privileged_permissions        : %s" % ("/".join(perms) if perms else "(无)"))
print("  preflight_result              : %s" % (data.get("result") or "unknown"))
print("")
PYEOF
}

# 从 preflight 的 JSON 结果里取一个列表字段,用分隔符连接后输出
json_join() { # $1=json文件 $2=字段名 $3=分隔符
  python3 -c '
import json, sys
try:
    with open(sys.argv[1], "r", encoding="utf-8") as fh:
        data = json.load(fh)
except Exception:
    sys.exit(0)
val = data.get(sys.argv[2]) or []
if isinstance(val, list):
    sys.stdout.write(sys.argv[3].join(str(v) for v in val))
' "$1" "$2" "$3"
}

set_preflight_metadata() { # $1=preflight JSON
  PREFLIGHT_MERGED="$(json_get "$1" merge_with_stock)"
  [ -n "$PREFLIGHT_MERGED" ] || PREFLIGHT_MERGED=false
  PREFLIGHT_ORIGINALS="$(json_join "$1" original_packages ',')"
  PREFLIGHT_SHARED_UID="$(json_get "$1" shared_user_id)"
  PREFLIGHT_AUTHORITIES="$(json_join "$1" authorities ',')"
  PREFLIGHT_REQUESTED="$(json_join "$1" requested_permissions ',')"
  PREFLIGHT_DECLARED="$(json_join "$1" declared_permissions ',')"
  PREFLIGHT_DECLARED_LEVELS="$(json_join "$1" declared_permission_protection_levels ',')"
  [ -n "$PREFLIGHT_ORIGINALS" ] || PREFLIGHT_ORIGINALS='-'
  [ -n "$PREFLIGHT_SHARED_UID" ] || PREFLIGHT_SHARED_UID='-'
  [ -n "$PREFLIGHT_AUTHORITIES" ] || PREFLIGHT_AUTHORITIES='-'
  [ -n "$PREFLIGHT_REQUESTED" ] || PREFLIGHT_REQUESTED='-'
  [ -n "$PREFLIGHT_DECLARED" ] || PREFLIGHT_DECLARED='-'
  [ -n "$PREFLIGHT_DECLARED_LEVELS" ] || PREFLIGHT_DECLARED_LEVELS='-'
}

record_merged_stock() { # $1=stock package
  [ "$PREFLIGHT_MERGED" = true ] || return 0
  [ -n "$1" ] && [ "$1" != "-" ] || return 0
  grep -Fqx "$1" "$WORK/stock-merged.list" 2>/dev/null || printf '%s\n' "$1" >> "$WORK/stock-merged.list"
}

# C3 显式确认制的标注文案(报告 / 清单 / 构建摘要三处共用,保证措辞一致)
privileged_annotation() { # $1=以 / 连接的特权权限列表 $2=privileged_note(可空)
  local text="该 APK 申请特权权限 $1;以普通系统应用(/system/app)纳入,这些权限不会被授予"
  if [ -n "${2:-}" ]; then
    text="$text;$2"
  else
    text="$text,依赖它们的功能不会生效"
  fi
  printf '%s' "$text"
}

render_placeholder() { # $1=文件 $2=占位符 $3=替换文本
  python3 - "$1" "$2" "$3" <<'PYEOF'
# -*- coding: utf-8 -*-
import sys
path, key, val = sys.argv[1], sys.argv[2], sys.argv[3]
with open(path, "r", encoding="utf-8") as fh:
    data = fh.read()
if key not in data:
    sys.stderr.write("[失败] %s 中缺少占位符 %s\n" % (path, key))
    sys.exit(1)
with open(path, "w", encoding="utf-8") as fh:
    fh.write(data.replace(key, val))
PYEOF
}

render_module_scripts() { # $1=stage directory $2=Recorder system subdirectory $3=privapp XML enabled
  render_placeholder "$1/customize.sh" '__RECORDER_SUBDIR__' "$2"
  render_placeholder "$1/customize.sh" '__PRIVAPP_XML_ENABLED__' "$3"
  render_placeholder "$1/service.sh" '__RECORDER_SUBDIR__' "$2"
}

assert_recorder_variant_diff() { # $1=base script $2=generated variant script
  _variant_diff="$(diff -u "$1" "$2" || true)"
  _variant_changed=0
  while IFS= read -r _variant_line; do
    case "$_variant_line" in
      +++*|---*|@@*) continue ;;
      +*|-*)
        _variant_changed=$((_variant_changed + 1))
        case "$_variant_line" in
          *priv-app*|*privapp-permissions*) : ;;
          *) die "生成的 Recorder 变体含非落点/XML 差异($1): $_variant_line" ;;
        esac
        ;;
    esac
  done <<EOF
$_variant_diff
EOF
  [ "$_variant_changed" -gt 0 ] || die "Recorder 变体脚本没有预期的落点/XML 差异: $1"
}

verify_stage_lists() { # $1=staging directory
  for _list in gkui-packages.list stock-packages.list stock-gkui-map.list runtime-grants.list stock-merged.list; do
    [ -f "$1/$_list" ] || die "模块暂存目录缺少必需清单 $_list: $1"
  done
  [ -f "$1/appop-map.txt" ] || die "模块暂存目录缺少运行时 AppOps 映射 appop-map.txt: $1"
}

verify_zip_lists() { # $1=zip path; require package maps, grants and merged marker list
  [ -f "$1" ] || die "模块 zip 不存在: $1"
  _zip_entries="$(unzip -Z1 "$1" 2>/dev/null)" || die "无法读取模块 zip 清单: $1"
  for _list in gkui-packages.list stock-packages.list stock-gkui-map.list runtime-grants.list stock-merged.list; do
    printf '%s\n' "$_zip_entries" | grep -Fqx "$_list" \
      || die "模块 zip 缺少必需清单 $_list: $1"
  done
  printf '%s\n' "$_zip_entries" | grep -Fqx 'appop-map.txt' \
    || die "模块 zip 缺少 runtime AppOps 映射 appop-map.txt: $1"
}

# 从 apps.yaml 条目中取单个字段(dump JSON → 取值)
entry_field() { # $1=app-id $2=字段名
  apps_python --dump-apps-json | python3 -c '
import json, sys
data = json.load(sys.stdin)
for app in data["apps"]:
    if app.get("id") == sys.argv[1]:
        val = app.get(sys.argv[2], "")
        sys.stdout.write("" if val is None else str(val))
        break
' "$1" "$2"
}

# 从 apps.yaml 规范化 JSON 生成包映射清单。运行时权限清单在所有 APK
# preflight 完成后,依据实际 uses-permission 与 device/framework-permissions.txt 生成。
build_module_package_lists() { # $1=输出目录
  apps_python --dump-apps-json | python3 -c '
import json, os, sys
out_dir = sys.argv[1]
os.makedirs(out_dir, exist_ok=True)
data = json.load(sys.stdin)
gkui, stock, pairs = [], [], []
seen_gkui, seen_stock, seen_pairs = set(), set(), set()
for app in data["apps"]:
    if app.get("enabled") is not True:
        continue
    package = app.get("application_id")
    if not isinstance(package, str) or not package:
        raise SystemExit("enabled 条目的 application_id 必须是包名")
    if package not in seen_gkui:
        seen_gkui.add(package)
        gkui.append(package)
    stock_package = app.get("stock_package")
    if stock_package not in (None, "", "-"):
        if not isinstance(stock_package, str):
            raise SystemExit("enabled 条目的 stock_package 必须是包名、空值或 '-' ")
        if stock_package not in seen_stock:
            seen_stock.add(stock_package)
            stock.append(stock_package)
        pair = stock_package + "|" + package
        if pair not in seen_pairs:
            seen_pairs.add(pair)
            pairs.append(pair)
for name, rows in (("gkui-packages.list", gkui),
                   ("stock-packages.list", stock),
                   ("stock-gkui-map.list", pairs),
                   ("runtime-grants.list", [])):
    with open(os.path.join(out_dir, name), "w", encoding="utf-8") as fh:
        if rows:
            fh.write("\n".join(rows) + "\n")
' "$1"
}

# Build-time second check for every emitted runtime grant. Anything not provably
# dangerous or explicitly mapped as appop fails closed before a zip is written.
validate_runtime_grants() { # $1=runtime-grants.list $2=device permission dump $3=appop map
  python3 - "$1" "$2" "$3" <<'PYRUNTIME'
import re, sys
from pathlib import Path
list_path, dump_path, map_path = map(Path, sys.argv[1:4])
re_pkg = re.compile(r"^[A-Za-z][A-Za-z0-9_]*(?:\.[A-Za-z0-9_]+)+$")
re_appop = re.compile(r"^[A-Z][A-Z0-9_]*$")
levels, current = {}, None
if dump_path.is_file():
    for line in dump_path.read_text(encoding="utf-8").splitlines():
        match = re.match(r"^\s*[+*]?\s*permission\s*:\s*([A-Za-z][A-Za-z0-9_.]+)\s*$", line, re.I)
        if match:
            current = match.group(1)
            continue
        if current is not None:
            match = re.match(r"^\s*protectionLevel\s*:\s*(.*?)\s*$", line, re.I)
            if match:
                level = match.group(1).strip("\"'").lower().replace(" ", "")
                if current in levels and levels[current] != level:
                    raise SystemExit("framework permission level 冲突: %s" % current)
                levels[current] = level
                current = None
appops = {}
if map_path.is_file():
    for number, raw in enumerate(map_path.read_text(encoding="utf-8").splitlines(), 1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        fields = line.split("|")
        if len(fields) != 2 or not all(fields):
            raise SystemExit("%s:%d: appop-map 格式必须为 permission|appop" % (map_path, number))
        permission, op = fields
        if not re_pkg.fullmatch(permission) or not re_appop.fullmatch(op):
            raise SystemExit("%s:%d: 非法 permission/appop 名称" % (map_path, number))
        if permission in appops:
            raise SystemExit("%s:%d: 重复 appop 映射 %s" % (map_path, number, permission))
        appops[permission] = op
errors, seen = [], set()
if not list_path.is_file():
    raise SystemExit("缺少 runtime-grants.list")
for number, raw in enumerate(list_path.read_text(encoding="utf-8").splitlines(), 1):
    if not raw or raw.startswith("#"):
        continue
    fields = raw.split("|")
    if len(fields) != 3 or not all(fields):
        errors.append("%s:%d: 格式必须为 package|permission|method" % (list_path, number))
        continue
    package, permission, method = fields
    if not re_pkg.fullmatch(package) or not re_pkg.fullmatch(permission):
        errors.append("%s:%d: 非法 package/permission" % (list_path, number))
    key = (package, permission)
    if key in seen:
        errors.append("%s:%d: 重复 grant %s|%s" % (list_path, number, package, permission))
    seen.add(key)
    level = levels.get(permission)
    if level is None:
        errors.append("%s:%d: %s 不在 device/framework-permissions.txt,无法证明 protectionLevel" % (list_path, number, permission))
        continue
    tokens = set(level.split("|"))
    if method == "grant":
        if "dangerous" not in tokens:
            errors.append("%s:%d: method=grant 但 %s 的 protectionLevel=%s,仅 dangerous 可 pm grant" % (list_path, number, permission, level))
    elif method == "appops":
        if "dangerous" in tokens or "appop" not in tokens or permission not in appops:
            errors.append("%s:%d: method=appops 对 %s 不受支持(protectionLevel=%s, mapping=%s)" % (list_path, number, permission, level, appops.get(permission, "missing")))
    else:
        errors.append("%s:%d: 不支持的 runtime grant method=%r" % (list_path, number, method))
if errors:
    raise SystemExit("runtime grant 校验失败(fail closed):\n  - " + "\n  - ".join(errors))
PYRUNTIME
}

generate_runtime_grants() { # write runtime-grants.list after preflight has generated included.txt
  apps_python --dump-apps-json > "$WORK/apps.json"
  python3 "$ROOT/scripts/generate-runtime-grants.py" \
    --apps-json "$WORK/apps.json" \
    --included "$WORK/included.txt" \
    --preflight-dir "$WORK" \
    --framework-permissions "$ROOT/device/framework-permissions.txt" \
    --appop-map "$ROOT/scripts/appop-map.txt" \
    --dependencies "$ROOT/scripts/runtime-permission-dependencies.txt" \
    --out "$WORK/runtime-grants.list" \
    --report "$WORK/runtime-grants-report.txt"
}

# ---------------------------------------------------------------------------
# 参数解析
# ---------------------------------------------------------------------------
while [ $# -gt 0 ]; do
  case "${1:-}" in
    --check)          MODE=check ;;
    --dump-apps-json) MODE=dump ;;
    --emit-tsv)       MODE=tsv ;;
    --emit-tsv-adb)   MODE=tsv-adb ;;
    --emit-tsv-all)   MODE=tsv-all ;;
    --list)           MODE=list ;;
    --no-zip)         NO_ZIP=1 ;;
    --collect-only)   MODE=collect ;;
    --strict)         STRICT=1 ;;
    --no-color)       C_RED=''; C_GRN=''; C_YEL=''; C_BLD=''; C_RST='' ;;
    -h|--help)        usage; exit 0 ;;
    *)                die "未知参数: $1(用 --help 查看用法)" 2 ;;
  esac
  shift
done

case "$MODE" in
  dump) apps_python --dump-apps-json; exit $? ;;
  tsv) apps_python --emit-tsv; exit $? ;;
  tsv-adb) apps_python --emit-tsv-adb; exit $? ;;
  tsv-all) apps_python --emit-tsv-all; exit $? ;;
  list) apps_python --list; exit $? ;;
  check) STRICT_FLAG=(); [ "$STRICT" = 1 ] && STRICT_FLAG=(--strict); apps_python --validate "${STRICT_FLAG[@]}"; exit $? ;;
esac

# ---------------------------------------------------------------------------
# 构建主流程
# ---------------------------------------------------------------------------
need_cmd python3
need_cmd zip
need_cmd unzip

printf '%s=== GKUI-Pack 构建 ===%s\n' "$C_BLD" "$C_RST"
[ -f "$APPS_YAML" ] || die "找不到 $APPS_YAML"

STRICT_FLAG=()
[ "$STRICT" = 1 ] && STRICT_FLAG=(--strict)
if [ "$MODE" = collect ]; then
  COLLECT=1
  STRICT_FLAG+=(--allow-todo)
  printf '%s%s%s\n' "$C_YEL" \
    "注意:当前是 --collect-only 只采集模式:只打印真实值,不产出模块 zip,最终一定返回非零。" "$C_RST"
fi
# 1) 清单校验(任何 TODO/规则违例都会在这里失败 C1/C2/C3/C7)
apps_python --validate "${STRICT_FLAG[@]}"

# 2) 版本信息
if [ -z "${VERSION:-}" ]; then
  VERSION="$(git -C "$ROOT" describe --tags --always --dirty 2>/dev/null || true)"
  [ -n "$VERSION" ] || VERSION="unreleased"
fi
VERSION_CODE="${VERSION_CODE:-$(date -u +%y%m%d%H)}"
case "$VERSION_CODE" in
  ''|*[!0-9]*) die "VERSION_CODE 必须是整数(module.prop 要求),当前为 '$VERSION_CODE'" 2 ;;
esac

WORK="$(mktemp -d "${TMPDIR:-/tmp}/gkui-pack.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

PERM_DUMP=""
PERM_MODE=""
PRIV_IS_TEST=0
if [ -f "$ROOT/device/framework-permissions.txt" ]; then
  PERM_DUMP="$ROOT/device/framework-permissions.txt"
  PERM_MODE="device"
  PRIV_IS_TEST=0
elif [ -f "$ROOT/device/framework-permissions.source.txt" ]; then
  PERM_DUMP="$ROOT/device/framework-permissions.source.txt"
  PERM_MODE="source"
  PRIV_IS_TEST=1
fi

REPORT="$DIST_DIR/PREFLIGHT-REPORT.md"
mkdir -p "$DIST_DIR" "$APK_DIR"
{
  printf '# PREFLIGHT-REPORT — GKUI-Pack APK 门禁报告\n\n'
  if [ "$PRIV_IS_TEST" = 1 ]; then
    printf '> **⚠️ [TEST 警告] 白名单来源：源码推导，未经设备验证**\n'
    # shellcheck disable=SC2016  # Markdown backticks are literal report content.
    printf '> - 来源文件: `device/framework-permissions.source.txt`（提取自 `LineageOS/android_frameworks_base` 分支 `lineage-23.2` commit `f4ed08a03b518772ba77c3c0a1b4185fa1712c9b` 的 `core/res/AndroidManifest.xml`）\n'
    # shellcheck disable=SC2016  # Markdown backticks are literal report content.
    printf '> - 风险说明: 仓库当前缺少目标设备实测 `device/framework-permissions.txt`（`pm list permissions -f`），特权包标记为 `GKUI-Pack-%s-recorderpriv-TEST.zip`。若目标 ROM 对特权权限的定义与源码不一致，启动阶段可能触发 `PackageManager` 异常（模块内置二次重启自动禁用自救）。\n\n' "$VERSION"
  elif [ -n "$PERM_DUMP" ]; then
    printf '> **特权变体白名单来源：AndVM 虚拟机权限快照；真机行为未验证。**\n'
    # shellcheck disable=SC2016  # Markdown backticks are literal report content.
    printf '> - 来源文件: `device/framework-permissions.txt`（ro.lineage.version=`23.2-20261005-NIGHTLY-redfin`; incremental=`45397edbf2`; ro.build.date.utc=`1791158517`; ro.control_privapp_permissions=`enforce`; permission records preserved unchanged）\n'
    printf '> - 验证范围：已在虚拟机环境（AndVM，Pixel 5 / OnePlus7TPro 配置）验证；真机、KernelSU/APatch、A/B 与 OTA 尚未验证。\n'
    printf '> - 换设备或换 Android 大版本时必须重新采集权限表，不得跨环境复用。\n\n'
  fi
  printf -- '- 生成者: scripts/preflight-apk.sh(由 build.sh 调用)\n'
  printf -- '- 生成时间(UTC): %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
  printf -- '- 模块版本: %s (versionCode %s)\n' "$VERSION" "$VERSION_CODE"
  printf -- '- APK 来源目录: %s\n\n' "$APK_DIR"
} > "$REPORT"

COLLECT_VALUES="$DIST_DIR/collected-values.txt"
COLLECT_TSV="$WORK/collected.tsv"
: > "$COLLECT_TSV"
if [ "$COLLECT" = 1 ]; then
  {
    printf '# GKUI-Pack 值采集报告(--collect-only)
'
    printf '# 生成时间(UTC): %s
' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    printf '# 用途:apps.yaml 中 signer_sha256 / sha256 等 TODO 字段的真实取值。
'
    printf '# 注意:本文件只是"值",不会自动写入 apps.yaml —— 请人工核对后填写。

'
  } > "$COLLECT_VALUES"
fi

# Bash 将 IFS 中的 tab 当作空白字符并折叠连续分隔符;把空字段编码为 '-'
# 仅用于内部解析,避免 stock_package 为空时后续 TSV 列错位。
apps_python --emit-tsv | python3 -c '
import sys
for line in sys.stdin:
    cells = line.rstrip("\n").split("\t")
    if len(cells) != 17:
        raise SystemExit("enabled 条目 TSV 列数异常: %d" % len(cells))
    cells = [cell if cell else "-" for cell in cells]
    sys.stdout.write("\t".join(cells) + "\n")
' > "$WORK/enabled.tsv"
build_module_package_lists "$WORK"
: > "$WORK/stock-merged.list"
: > "$WORK/included.txt"
: > "$WORK/excluded.txt"

# 3) 逐个 enabled 条目:取资产 → 校验 sha256 → 解包 → 门禁 → 决定是否入模块
while IFS=$'\t' read -r APP_ID APP_NAME APP_PKG STOCK_PKG APP_REPO APP_UP APP_LIC \
        APP_SRC APP_TAG APP_ASSET APP_SHA APP_SIGNER APP_IVC APP_AS APP_MODE \
        APP_CONF APP_ENABLED; do
  [ -n "$APP_ID" ] || continue
  log ""
  printf '%s--- %s (%s) ---%s\n' "$C_BLD" "$APP_ID" "$APP_PKG" "$C_RST"
  info "mode=$APP_MODE install_as=$APP_AS confidence=$APP_CONF enabled=$APP_ENABLED"
  info "上游=$APP_UP 许可=$APP_LIC"
  info "来源=$APP_REPO @ $APP_TAG / $APP_ASSET"
  info "对应源码=$APP_SRC"
  info "apps.yaml 记录:签名证书=$APP_SIGNER 已安装 versionCode=$APP_IVC"

  asset_path="$APK_DIR/$APP_ASSET"
  if [ ! -f "$asset_path" ]; then
    die "缺少 Release 资产: $asset_path
      请先从 $APP_REPO 的 Release '$APP_TAG' 下载 asset '$APP_ASSET' 到该目录。
      提示:CI(release.yml)会自动下载;本地可用
            gh release download $APP_TAG -R $APP_REPO -p $APP_ASSET -D $APK_DIR"
  fi

  # 3.1 资产 sha256 校验(C5:APK 由 CI 下载并校验 sha256)
  actual_asset_sha="$(sha256_of "$asset_path")"
  if [ "$COLLECT" = 1 ]; then
    info "采集模式:实际资产 sha256 = $actual_asset_sha(apps.yaml 记录: $APP_SHA)"
  elif [ "$actual_asset_sha" != "$(norm_hex "$APP_SHA")" ]; then
    die "资产 sha256 不匹配: $asset_path
      期望(apps.yaml): $(norm_hex "$APP_SHA")
      实际(本地文件): $actual_asset_sha
      拒绝继续:可能是资产被替换、下载不完整,或 apps.yaml 尚未更新到该版本。"
  else
    info "资产 sha256 校验通过: ${actual_asset_sha:0:16}…"
  fi

  # 3.2 必要时解包(zip 包装的资产),取其中唯一的 APK
  mkdir -p "$WORK/apks"
  staged="$WORK/apks/$APP_NAME.apk"
  case "$APP_ASSET" in
    *.zip)
      info "资产是 zip 包装,解压取 APK"
      mkdir -p "$WORK/unzip/$APP_ID"
      unzip -qq -o "$asset_path" -d "$WORK/unzip/$APP_ID" || die "解压失败: $asset_path"
      found="$(find "$WORK/unzip/$APP_ID" -type f -name '*.apk' | sort)"
      count="$(printf '%s' "$found" | grep -c 'apk$' || true)"
      if [ "$count" -eq 0 ]; then
        die "压缩包内没有 .apk: $asset_path"
      elif [ "$count" -gt 1 ]; then
        die "压缩包内有多个 .apk,无法自动判定该用哪个(禁止猜测):
$(printf '%s\n' "$found")"
      fi
      cp "$found" "$staged"
      ;;
    *.apk)
      cp "$asset_path" "$staged"
      ;;
    *)
      die "asset_name 既不是 .apk 也不是 .zip,无法处理: $APP_ASSET" 2
      ;;
  esac
  staged_sha="$(sha256_of "$staged")"
  staged_size="$(wc -c < "$staged" | tr -d ' ')"
  info "待安装 APK: $(basename "$staged")  sha256=${staged_sha:0:16}…  ${staged_size} 字节"

  # 3.3 APK 门禁(七项)
  pf_json="$WORK/preflight-$APP_ID.json"
  rc=0
  bash "$PREFLIGHT" "$staged" "$APP_ID" --report "$REPORT" --json "$pf_json" || rc=$?

  if [ "$COLLECT" = 1 ]; then
    [ "$rc" = 3 ] && die "APK 门禁环境不完整(aapt/apksigner 缺失),无法采集 $APP_ID 的值" 2
    # 采集模式:门禁失败也要把"该填什么值"记录下来,便于回填 apps.yaml
    collect_values "$pf_json" "$APP_ID" "$APP_PKG" "$staged_sha" "$actual_asset_sha" "$APP_ASSET" >> "$COLLECT_VALUES"
    printf '%s\t%s\t%s\t%s\t%s\n' \
      "$APP_ID" "$actual_asset_sha" "$staged_sha" \
      "$(json_get "$pf_json" signer_sha256)" "$(json_get "$pf_json" version_code)" >> "$COLLECT_TSV"
    printf '%s|%s|%s|%s|%s\n' "$APP_ID" "$APP_NAME" "$APP_PKG" "$STOCK_PKG" "$staged_sha" >> "$WORK/collect-included.txt"
    printf '%s[采集] %s:%s\n' "$C_YEL" "$APP_ID" "$C_RST"
    while IFS=$'\t' read -r k v; do
      [ -n "$k" ] && printf '        %-24s %s\n' "$k" "$v"
    done < <(python3 - "$pf_json" <<'PYC'
import json, sys
try:
    d = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception:
    sys.exit(0)
for k in ("application_id", "version_code", "version_name", "signer_sha256", "module_suitable", "result"):
    v = d.get(k, "")
    if isinstance(v, bool):
        v = "true" if v else "false"
    if v != "":
        print("%s\t%s" % (k, v))
PYC
)
    continue
  fi

  priv_perms="-"
  priv_note=""
  case "$rc" in
    0) : ;;
    2)
      # C3:检出 privileged 权限申请。
      #   * 缺省(未写 privileged_ack 或为 false)→ 排除出模块,仅提示走 adb install(fail-safe);
      #   * 条目显式写明 privileged_ack: true → 以普通系统应用(system/app)纳入,
      #     但这些权限不会被授予:报告 / 清单 / 摘要必须逐条标注申请了哪些特权权限。
      #   此处只处理普通版纳入/排除决策;Recorder 特权变体在稍后的独立路径生成。
      APP_ACK="$(entry_field "$APP_ID" privileged_ack)"
      priv_perms="$(json_join "$pf_json" privileged_permissions /)"
      [ -n "$priv_perms" ] || priv_perms="(门禁未列出具体权限)"
      if [ "$APP_ACK" = "True" ] || [ "$APP_ACK" = "true" ]; then
        priv_note="$(entry_field "$APP_ID" privileged_note)"
        warn "$APP_ID 申请特权权限($priv_perms),apps.yaml 已显式确认(privileged_ack: true)→ 仅以普通系统应用纳入 system/app"
        warn "    $(privileged_annotation "$priv_perms" "$priv_note")"
      else
        warn "$APP_ID 检出 signature|privileged 权限申请($priv_perms),不适合模块化;已排除出本模块,仅可走 adb install"
        warn "    (若明知这些权限不会生效仍要以普通系统应用纳入,请在 apps.yaml 该条目显式写 privileged_ack: true)"
        set_preflight_metadata "$pf_json"
        record_merged_stock "$STOCK_PKG"
        printf '%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\n' \
          "$APP_ID" "$APP_NAME" "$APP_PKG" "$STOCK_PKG" "申请特权权限 $priv_perms" \
          "$PREFLIGHT_MERGED" "$PREFLIGHT_ORIGINALS" "$PREFLIGHT_SHARED_UID" \
          "$PREFLIGHT_AUTHORITIES" "$PREFLIGHT_REQUESTED" "$PREFLIGHT_DECLARED" \
          "$PREFLIGHT_DECLARED_LEVELS" >> "$WORK/excluded.txt"
        rm -f "$staged"
        continue
      fi
      ;;
    3) die "APK 门禁环境不完整(aapt/apksigner 缺失),无法校验 $APP_ID" 2 ;;
    *) die "APK 门禁失败: $APP_ID(详见 $REPORT)" ;;
  esac

  [ -f "$pf_json" ] || die "APK 门禁未产出结果文件: $pf_json(门禁脚本异常)"
  set_preflight_metadata "$pf_json"
  record_merged_stock "$STOCK_PKG"
  vc="$(json_get "$pf_json" version_code)"
  signer="$(json_get "$pf_json" signer_sha256)"
  if [ -z "$vc" ]; then
    # 未声明 versionCode 的 APK:平台按 0 处理。G7 已用有效 versionCode=0 与
    # apps.yaml 的 installed_version_code 完成比较(该记录仅代表 AndVM 虚拟机配置,
    # 不推断真机行为),因此这里只做记录,不再拦截。
    vc="0(未声明)"
    warn "$APP_ID 的 APK 未声明 versionCode → 按平台语义记为 0(未声明)"
  fi
  [ -n "$signer" ] || die "APK 门禁结果缺少签名摘要: $pf_json"
  # 第 9/10 列为 C3 标注;后续列保存 preflight 的所有 manifest 元数据。
  printf '%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\n' \
    "$APP_ID" "$APP_NAME" "$APP_PKG" "$STOCK_PKG" "$vc" "$signer" "$staged_sha" "$APP_ASSET" \
    "$(printf '%s' "$priv_perms" | tr '|' '/')" "$(printf '%s' "$priv_note" | tr '|' '/')" \
    "$PREFLIGHT_MERGED" "$PREFLIGHT_ORIGINALS" "$PREFLIGHT_SHARED_UID" \
    "$PREFLIGHT_AUTHORITIES" "$PREFLIGHT_REQUESTED" "$PREFLIGHT_DECLARED" "$PREFLIGHT_DECLARED_LEVELS" \
    >> "$WORK/included.txt"
done < "$WORK/enabled.tsv"

if [ "$COLLECT" = 1 ]; then
  printf '\n%s=== 只采集模式结果(未产出模块 zip)===%s\n' "$C_BLD" "$C_RST"
  printf '真实值报告: %s\n' "$COLLECT_VALUES"
  printf '门禁报告  : %s\n' "$REPORT"
  printf '\n%s可回填到 apps.yaml 的片段(请人工核对;installed_version_code 是设备事实,\n用 bash scripts/probe-device.sh 采集):%s\n' "$C_BLD" "$C_RST"
  python3 - "$COLLECT_TSV" <<'PYEOF'
# -*- coding: utf-8 -*-
"""把采集到的值排版成 apps.yaml 片段(仅打印)"""
import sys

with open(sys.argv[1], "r", encoding="utf-8") as fh:
    rows = [ln.rstrip("\n").split("\t") for ln in fh if ln.strip()]
for row in rows:
    while len(row) < 5:
        row.append("")
    app_id, asset_sha, apk_sha, signer, vc = row[:5]
    print("  # %s" % app_id)
    print("      sha256: %s          # 资产 %s 的 sha256" % (asset_sha, app_id))
    if asset_sha != apk_sha:
        print("      # 注意:该资产是 zip 包装,解包后 APK 的 sha256 = %s" % apk_sha)
    print("      signer_sha256: %s" % (signer or "<未取到>"))
    print("      # version_code(该 APK)= %s;installed_version_code 请在设备上实测" % (vc or "<未取到>"))
    print("")
PYEOF
  printf '%s重要:%s本模式**不产出任何模块 zip**,且退出码为 1(C7:apps.yaml 仍有 TODO 时不许假装构建成功)。\n' "$C_YEL" "$C_RST"
  printf '请把上面的值填入 apps.yaml(并删除对应的 TODO 注释),然后执行:\n'
  printf '    bash build.sh --check\n'
  if [ -f "$WORK/preflight-recorder.json" ] && [ -n "$PERM_DUMP" ] && [ -f "$ROOT/module-priv/module.prop" ]; then
    RECORDER_PACKAGE="$(json_get "$WORK/preflight-recorder.json" application_id)"
    PRIV_XML_PREVIEW="$WORK/privapp-permissions-$RECORDER_PACKAGE.xml"
    if priv_preview_out="$(python3 "$ROOT/scripts/generate-privapp-permissions.py" \
      --dump "$PERM_DUMP" \
      --mode "$PERM_MODE" \
      --app-json "$WORK/preflight-recorder.json" \
      --out "$PRIV_XML_PREVIEW" 2>&1)"; then
      printf '\n=== [采集预览] recorder-priv 权限判定明细 ===\n%s\n' "$priv_preview_out"
      printf '\n=== [采集预览] %s 全文 ===\n' "$(basename "$PRIV_XML_PREVIEW")"
      cat "$PRIV_XML_PREVIEW"
      # 在 $WORK/preview-zips 下试构建普通版与 TEST 版两个 zip 并输出各自的 unzip -l(不写入 $DIST_DIR)
      P_STAGE="$WORK/preview-stage"
      P_STAGE_PRIV="$WORK/preview-stage-priv"
      P_ZIPS="$WORK/preview-zips"
      mkdir -p "$P_STAGE/apks" "$P_STAGE_PRIV/apks" "$P_STAGE_PRIV/system/etc/permissions" "$P_ZIPS"
      cp -a "$ROOT/module/." "$P_STAGE/"
      cp -a "$ROOT/module/." "$P_STAGE_PRIV/"
      cp "$ROOT/module-priv/module.prop" "$P_STAGE_PRIV/module.prop"
      cp "$WORK/stock-packages.list" "$WORK/gkui-packages.list" \
        "$WORK/stock-gkui-map.list" "$WORK/stock-merged.list" "$WORK/runtime-grants.list" "$P_STAGE/"
      cp "$ROOT/scripts/appop-map.txt" "$P_STAGE/appop-map.txt"
      cp "$WORK/stock-packages.list" "$WORK/gkui-packages.list" \
        "$WORK/stock-gkui-map.list" "$WORK/stock-merged.list" "$WORK/runtime-grants.list" "$P_STAGE_PRIV/"
      cp "$ROOT/scripts/appop-map.txt" "$P_STAGE_PRIV/appop-map.txt"
      cp "$PRIV_XML_PREVIEW" "$P_STAGE_PRIV/system/etc/permissions/$(basename "$PRIV_XML_PREVIEW")"
      P_ENTRIES=""
      P_PREDS=""
      while IFS='|' read -r C_ID C_NAME C_PKG _C_STOCK C_SHA; do
        [ -n "$C_ID" ] || continue
        cp "$WORK/apks/$C_NAME.apk" "$P_STAGE/apks/$C_NAME.apk"
        cp "$WORK/apks/$C_NAME.apk" "$P_STAGE_PRIV/apks/$C_NAME.apk"
        P_ENTRIES="${P_ENTRIES}${C_PKG}|${C_NAME}|${C_SHA}"$'\n'
        p_tag="$(entry_field "$C_ID" previous_release_tag)"
        p_sha="$(entry_field "$C_ID" previous_sha256)"
        p_sig="$(entry_field "$C_ID" previous_signer_sha256)"
        c_tag="$(entry_field "$C_ID" release_tag)"
        if [ -n "$p_tag" ] || [ -n "$p_sha" ] || [ -n "$p_sig" ]; then
          P_PREDS="${P_PREDS}${C_PKG}|${C_NAME}|${p_tag}|$(norm_hex "$p_sha")|$(norm_hex "$p_sig")|${c_tag}"$'\n'
        fi
      done < "$WORK/collect-included.txt"
      P_ENTRIES="${P_ENTRIES%$'\n'}"
      P_PREDS="${P_PREDS%$'\n'}"
      render_placeholder "$P_STAGE/module.prop"  '__VERSION__' "$VERSION"
      render_placeholder "$P_STAGE/module.prop"  '__VERSION_CODE__' "$VERSION_CODE"
      render_placeholder "$P_STAGE/customize.sh" '__APP_ENTRIES__' "$P_ENTRIES"
      render_placeholder "$P_STAGE/customize.sh" '__PREDECESSOR_ENTRIES__' "$P_PREDS"
      render_placeholder "$P_STAGE/service.sh"   '__VERSION__' "$VERSION"
      render_module_scripts "$P_STAGE" "app" "false"
      render_placeholder "$P_STAGE_PRIV/module.prop"  '__VERSION__' "$VERSION"
      render_placeholder "$P_STAGE_PRIV/module.prop"  '__VERSION_CODE__' "$VERSION_CODE"
      render_placeholder "$P_STAGE_PRIV/module.prop"  '__PRIV_NAME_SUFFIX__' "recorderpriv-TEST"
      render_placeholder "$P_STAGE_PRIV/module.prop"  '__PRIV_SOURCE_NOTE__' "[TEST] 白名单来源：源码推导；AndVM 与真机行为未验证"
      render_placeholder "$P_STAGE_PRIV/customize.sh" '__APP_ENTRIES__' "$P_ENTRIES"
      render_placeholder "$P_STAGE_PRIV/customize.sh" '__PREDECESSOR_ENTRIES__' "$P_PREDS"
      render_placeholder "$P_STAGE_PRIV/service.sh"   '__VERSION__' "$VERSION"
      render_module_scripts "$P_STAGE_PRIV" "priv-app" "true"
      assert_recorder_variant_diff "$P_STAGE/customize.sh" "$P_STAGE_PRIV/customize.sh"
      assert_recorder_variant_diff "$P_STAGE/service.sh" "$P_STAGE_PRIV/service.sh"
      verify_stage_lists "$P_STAGE"
      verify_stage_lists "$P_STAGE_PRIV"
      chmod 0755 "$P_STAGE"/*.sh "$P_STAGE/META-INF/com/google/android/update-binary"
      chmod 0755 "$P_STAGE_PRIV"/*.sh "$P_STAGE_PRIV/META-INF/com/google/android/update-binary"
      P_ZIP_NORM="$P_ZIPS/GKUI-Pack-$VERSION.zip"
      P_ZIP_TEST="$P_ZIPS/GKUI-Pack-$VERSION-recorderpriv-TEST.zip"
      ( cd "$P_STAGE" && zip -q -r9 "$P_ZIP_NORM" . )
      ( cd "$P_STAGE_PRIV" && zip -q -r9 "$P_ZIP_TEST" . )
      verify_zip_lists "$P_ZIP_NORM"
      verify_zip_lists "$P_ZIP_TEST"
      printf '\n=== [采集预览] 普通版 zip (unzip -l %s) ===\n' "$(basename "$P_ZIP_NORM")"
      unzip -l "$P_ZIP_NORM"
      printf '\n=== [采集预览] TEST 版 zip (unzip -l %s) ===\n' "$(basename "$P_ZIP_TEST")"
      unzip -l "$P_ZIP_TEST"
      if [ "${GITHUB_ACTIONS:-}" = "true" ]; then
        python3 - "$WORK/preflight-recorder.json" "$PRIV_XML_PREVIEW" "$priv_preview_out" "$P_ZIP_NORM" "$P_ZIP_TEST" <<'PYEOF'
# -*- coding: utf-8 -*-
import os, subprocess, sys

pf_path, xml_path, priv_out, zip_norm, zip_test = sys.argv[1:6]

def emit_notice(title, text):
    escaped = text.replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")
    sys.stdout.write("::notice title=%s::%s\n" % (title, escaped))

with open(pf_path, "r", encoding="utf-8") as fh:
    emit_notice("collect-preflight-recorder", fh.read())

emit_notice("collect-privapp-judgment", priv_out)

with open(xml_path, "r", encoding="utf-8") as fh:
    emit_notice("collect-privapp-xml", fh.read())

u_norm = subprocess.check_output(["unzip", "-l", zip_norm]).decode("utf-8", "replace")
u_test = subprocess.check_output(["unzip", "-l", zip_test]).decode("utf-8", "replace")
emit_notice("collect-unzip-list", "=== %s ===\n%s\n=== %s ===\n%s" % (
    os.path.basename(zip_norm), u_norm, os.path.basename(zip_test), u_test
))
PYEOF
      fi
    fi
  fi
  exit 1
fi

generate_runtime_grants || die "runtime-grants.list 生成失败(fail closed)"
validate_runtime_grants "$WORK/runtime-grants.list" "$ROOT/device/framework-permissions.txt" "$ROOT/scripts/appop-map.txt" \
  || die "runtime-grants.list 中存在无法由设备权限表与 appop-map 证明的条目(fail closed)"
{
  printf '\n## Runtime grants (default-on; opt-out via $MODDIR/no-auto-grant)\n\n'
  printf '从每个通过 preflight 的 APK `aapt dump badging` uses-permission 清单派生;只列入设备权限表标为 dangerous 的 pm grant,或已映射的非-dangerous appop。撤销后不会重复授予;更换 versionCode 会产生一个新 marker。\n\n'
  printf '```text\n'
  if [ -s "$WORK/runtime-grants.list" ]; then cat "$WORK/runtime-grants.list"; else printf '(empty)\n'; fi
  printf '```\n\n'
  cat "$WORK/runtime-grants-report.txt"
} >> "$REPORT"

included_count="$(grep -c . "$WORK/included.txt" || true)"
excluded_count="$(grep -c . "$WORK/excluded.txt" || true)"
[ "$included_count" -gt 0 ] || die "没有任何条目通过门禁,模块为空,已中止"

# 4) 渲染模块
STAGE="$WORK/stage"
mkdir -p "$STAGE/apks"
cp -a "$ROOT/module/." "$STAGE/"
cp "$WORK/stock-packages.list" "$WORK/gkui-packages.list" \
  "$WORK/stock-gkui-map.list" "$WORK/stock-merged.list" "$WORK/runtime-grants.list" "$STAGE/"
cp "$ROOT/scripts/appop-map.txt" "$STAGE/appop-map.txt"
verify_stage_lists "$STAGE"

ENTRY_LINES=""
PREDECESSOR_LINES=""
while IFS='|' read -r APP_ID APP_NAME APP_PKG _STOCK_PKG _VC _SIGNER APK_SHA _ASSET _PRIV _NOTE _MERGED _ORIGINALS _SHARED_UID _AUTHORITIES _REQUESTED _DECLARED _DECLARED_LEVELS; do
  [ -n "$APP_ID" ] || continue
  cp "$WORK/apks/$APP_NAME.apk" "$STAGE/apks/$APP_NAME.apk"
  ENTRY_LINES="${ENTRY_LINES}${APP_PKG}|${APP_NAME}|${APK_SHA}"$'\n'
  prev_tag="$(entry_field "$APP_ID" previous_release_tag)"
  prev_sha="$(entry_field "$APP_ID" previous_sha256)"
  prev_signer="$(entry_field "$APP_ID" previous_signer_sha256)"
  curr_tag="$(entry_field "$APP_ID" release_tag)"
  if [ -n "$prev_tag" ] || [ -n "$prev_sha" ] || [ -n "$prev_signer" ]; then
    PREDECESSOR_LINES="${PREDECESSOR_LINES}${APP_PKG}|${APP_NAME}|${prev_tag}|$(norm_hex "$prev_sha")|$(norm_hex "$prev_signer")|${curr_tag}"$'\n'
  fi
done < "$WORK/included.txt"
ENTRY_LINES="${ENTRY_LINES%$'\n'}"
PREDECESSOR_LINES="${PREDECESSOR_LINES%$'\n'}"

render_placeholder "$STAGE/module.prop"   '__VERSION__'      "$VERSION"
render_placeholder "$STAGE/module.prop"   '__VERSION_CODE__' "$VERSION_CODE"
render_placeholder "$STAGE/customize.sh"  '__APP_ENTRIES__'  "$ENTRY_LINES"
render_placeholder "$STAGE/customize.sh"  '__PREDECESSOR_ENTRIES__' "$PREDECESSOR_LINES"
render_placeholder "$STAGE/service.sh"    '__VERSION__'      "$VERSION"
render_module_scripts "$STAGE" "app" "false"

leftover="$(grep -rn -I -E '__[A-Z][A-Z0-9_]+__' "$STAGE" || true)"
if [ -n "$leftover" ]; then
  die "模块内仍有未渲染的占位符,拒绝打包:
$leftover"
fi
chmod 0755 "$STAGE"/*.sh "$STAGE/META-INF/com/google/android/update-binary"

# 4b) 渲染并生成 recorder-priv 特权变体(与普通版同次构建双包输出)
PRIV_ZIP_OUT=""
if grep -q '^recorder|' "$WORK/included.txt" 2>/dev/null && [ -d "$ROOT/module-priv" ]; then
  [ -n "$PERM_DUMP" ] || die "缺少框架权限清单(device/framework-permissions.txt 或 device/framework-permissions.source.txt),无法生成 recorder-priv 白名单"
  RECORDER_PACKAGE="$(json_get "$WORK/preflight-recorder.json" application_id)"
  PRIV_XML="$WORK/privapp-permissions-$RECORDER_PACKAGE.xml"
  priv_gen_out="$(python3 "$ROOT/scripts/generate-privapp-permissions.py" \
    --dump "$PERM_DUMP" \
    --mode "$PERM_MODE" \
    --app-json "$WORK/preflight-recorder.json" \
    --out "$PRIV_XML" 2>&1)" || die "recorder-priv 白名单生成失败:
$priv_gen_out"
  if [ "$PERM_MODE" = device ]; then
    info "recorder-priv 白名单来源：AndVM 虚拟机权限快照；真机行为未验证"
  else
    info "recorder-priv 白名单来源：源码推导（未经设备验证，产物带 TEST 标记）"
  fi
  info "recorder-priv 白名单已生成($PERM_MODE): $(basename "$PRIV_XML")"
  printf '%s\n' "$priv_gen_out"
  cat "$PRIV_XML"

  # 设备权限表模式:用同一份 preflight 结果从源码回退表再生成一份参考 XML,
  # 与设备表产物逐字节比对。v0.0.4 priv-TEST 包内 XML 即由源码表确定性生成,
  # 因此二者一致等价于"正式版 XML 与 v0.0.4 TEST 版逐字节相同"。
  # 任何差异都必须停下来报告,绝不带着差异继续出包。
  if [ "$PERM_MODE" = device ] && [ -f "$ROOT/device/framework-permissions.source.txt" ]; then
    PRIV_XML_REF="$WORK/privapp-permissions-reference-source.xml"
    priv_ref_out="$(python3 "$ROOT/scripts/generate-privapp-permissions.py" \
      --dump "$ROOT/device/framework-permissions.source.txt" \
      --mode source \
      --app-json "$WORK/preflight-recorder.json" \
      --out "$PRIV_XML_REF" 2>&1)" || die "源码参考白名单生成失败(无法完成逐字节比对):
$priv_ref_out"
    if ! cmp -s "$PRIV_XML" "$PRIV_XML_REF"; then
      diff_out="$(diff -u "$PRIV_XML_REF" "$PRIV_XML" || true)"
      die "设备权限表 XML 与 v0.0.4 TEST 版(源码表生成)不一致,拒绝继续:
--- 源码表参考 XML ---
$(cat "$PRIV_XML_REF")
--- 设备表 XML ---
$(cat "$PRIV_XML")
--- 差异 ---
$diff_out"
    fi
    info "设备表 XML 与 v0.0.4 TEST 版逐字节一致（仅 CAPTURE_AUDIO_OUTPUT 一项）"
  fi

  STAGE_PRIV="$WORK/stage-priv"
  mkdir -p "$STAGE_PRIV/apks" "$STAGE_PRIV/system/etc/permissions"
  cp -a "$ROOT/module/." "$STAGE_PRIV/"
  cp "$ROOT/module-priv/module.prop" "$STAGE_PRIV/module.prop"
  cp "$WORK/stock-packages.list" "$WORK/gkui-packages.list" \
    "$WORK/stock-gkui-map.list" "$WORK/stock-merged.list" "$WORK/runtime-grants.list" "$STAGE_PRIV/"
  cp "$ROOT/scripts/appop-map.txt" "$STAGE_PRIV/appop-map.txt"
  verify_stage_lists "$STAGE_PRIV"
  cp -a "$STAGE/apks/." "$STAGE_PRIV/apks/"
  cp "$PRIV_XML" "$STAGE_PRIV/system/etc/permissions/$(basename "$PRIV_XML")"

  if [ "$PRIV_IS_TEST" = 1 ]; then
    PRIV_NAME_SUFFIX="recorderpriv-TEST"
    PRIV_SOURCE_NOTE="[TEST] 白名单来源：源码推导；AndVM 与真机行为未验证"
    PRIV_ZIP_OUT="$DIST_DIR/GKUI-Pack-$VERSION-recorderpriv-TEST.zip"
  else
    PRIV_NAME_SUFFIX="recorderpriv"
    PRIV_SOURCE_NOTE="白名单来源：device/framework-permissions.txt（AndVM 虚拟机快照；真机未验证）"
    PRIV_ZIP_OUT="$DIST_DIR/GKUI-Pack-$VERSION-recorderpriv.zip"
  fi

  render_placeholder "$STAGE_PRIV/module.prop"   '__VERSION__'          "$VERSION"
  render_placeholder "$STAGE_PRIV/module.prop"   '__VERSION_CODE__'     "$VERSION_CODE"
  render_placeholder "$STAGE_PRIV/module.prop"   '__PRIV_NAME_SUFFIX__' "$PRIV_NAME_SUFFIX"
  render_placeholder "$STAGE_PRIV/module.prop"   '__PRIV_SOURCE_NOTE__' "$PRIV_SOURCE_NOTE"
  render_placeholder "$STAGE_PRIV/customize.sh"  '__APP_ENTRIES__'      "$ENTRY_LINES"
  render_placeholder "$STAGE_PRIV/customize.sh"  '__PREDECESSOR_ENTRIES__' "$PREDECESSOR_LINES"
  render_placeholder "$STAGE_PRIV/service.sh"    '__VERSION__'          "$VERSION"
  render_module_scripts "$STAGE_PRIV" "priv-app" "true"
  assert_recorder_variant_diff "$STAGE/customize.sh" "$STAGE_PRIV/customize.sh"
  assert_recorder_variant_diff "$STAGE/service.sh" "$STAGE_PRIV/service.sh"

  leftover_priv="$(grep -rn -I -E '__[A-Z][A-Z0-9_]+__' "$STAGE_PRIV" || true)"
  if [ -n "$leftover_priv" ]; then
    die "特权变体模块内仍有未渲染的占位符,拒绝打包:
$leftover_priv"
  fi
  chmod 0755 "$STAGE_PRIV"/*.sh "$STAGE_PRIV/META-INF/com/google/android/update-binary"
fi

# 5) 打包(单次构建同时产出普通版与特权变体双包,并写出指向普通版的 update.json)
ZIP_OUT="$DIST_DIR/GKUI-Pack-$VERSION.zip"
UPDATE_JSON="$DIST_DIR/update.json"
if [ "$NO_ZIP" = 1 ]; then
  verify_stage_lists "$STAGE"
  [ -z "$PRIV_ZIP_OUT" ] || verify_stage_lists "$STAGE_PRIV"
  info "--no-zip:已跳过打包,渲染结果在 $STAGE"
else
  rm -f "$ZIP_OUT"
  ( cd "$STAGE" && zip -q -r9 "$ZIP_OUT" . )
  verify_zip_lists "$ZIP_OUT"
  info "模块包(普通版): $ZIP_OUT ($(wc -c < "$ZIP_OUT" | tr -d ' ') 字节)"
  unzip -l "$ZIP_OUT"
  if [ -n "$PRIV_ZIP_OUT" ]; then
    rm -f "$PRIV_ZIP_OUT"
    ( cd "$STAGE_PRIV" && zip -q -r9 "$PRIV_ZIP_OUT" . )
    verify_zip_lists "$PRIV_ZIP_OUT"
    info "模块包(特权版): $PRIV_ZIP_OUT ($(wc -c < "$PRIV_ZIP_OUT" | tr -d ' ') 字节)"
    unzip -l "$PRIV_ZIP_OUT"
  fi
  python3 - "$UPDATE_JSON" "$VERSION" "$VERSION_CODE" <<'PYU'
import json, sys
out_path, ver, vc = sys.argv[1], sys.argv[2], int(sys.argv[3])
data = {
    "version": ver,
    "versionCode": vc,
    # zipUrl 恒指向普通版:特权包与普通版模块 id 相同,管理器点"更新"时回到普通版
    "zipUrl": f"https://github.com/gx-bangsong/GKUI-Pack/releases/download/{ver}/GKUI-Pack-{ver}.zip",
    "changelog": f"https://raw.githubusercontent.com/gx-bangsong/GKUI-Pack/main/docs/RELEASE-NOTES-{ver}.md",
}
with open(out_path, "w", encoding="utf-8") as fh:
    json.dump(data, fh, ensure_ascii=False, indent=2)
    fh.write("\n")
PYU
fi

# 6) 构建清单
MANIFEST="$DIST_DIR/build-manifest.txt"
{
  printf '# GKUI-Pack 构建清单\n'
  printf '# 生成时间(UTC): %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
  printf '# 模块版本: %s (versionCode %s)\n' "$VERSION" "$VERSION_CODE"
  printf '# 产物: %s\n' "$ZIP_OUT"
  printf '#\n# 说明:asset_sha256 是 Release 资产文件的 sha256(即 apps.yaml 的 sha256);\n'
  printf '#       apk_sha256 是解包后实际写入 /system/app 的 APK 的 sha256。\n'
  printf '#       merge_with_stock=true 表示 <original-package> 命中 stock_package;PackageManager 以改名/替换形式共享 PackageSetting。\n'
  printf '#       requested_permissions 为 APK 全部 uses-permission;declared_permissions/protection_levels 是 APK 自声明的 <permission>。\n'
  printf '#       录音机普通版在 system/app;recorderpriv 变体将其放入特权目录并附对应白名单 XML。\n'
  printf 'state\tapp_id\tapplication_id\tstock_package\tname\tasset_sha256\tapk_sha256\tversion_code\tsigner_sha256\tmerge_with_stock\toriginal_packages\tshared_user_id\tprovider_authorities\trequested_permissions\tdeclared_permissions\tdeclared_permission_protection_levels\tnote\n'
  while IFS='|' read -r APP_ID APP_NAME APP_PKG STOCK_PKG VC SIGNER APK_SHA _ASSET PRIV NOTE MERGED ORIGINALS SHARED_UID AUTHORITIES REQUESTED DECLARED DECLARED_LEVELS; do
    [ -n "$APP_ID" ] || continue
    note="-"
    [ "$PRIV" = "-" ] || note="$(privileged_annotation "$PRIV" "$NOTE")"
    printf 'included\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$APP_ID" "$APP_PKG" "$STOCK_PKG" "$APP_NAME" "$(entry_field "$APP_ID" sha256)" "$APK_SHA" "$VC" "$SIGNER" \
      "$MERGED" "$ORIGINALS" "$SHARED_UID" "$AUTHORITIES" "$REQUESTED" "$DECLARED" "$DECLARED_LEVELS" "$note"
  done < "$WORK/included.txt"
  while IFS='|' read -r APP_ID APP_NAME APP_PKG STOCK_PKG REASON MERGED ORIGINALS SHARED_UID AUTHORITIES REQUESTED DECLARED DECLARED_LEVELS; do
    [ -n "$APP_ID" ] || continue
    printf 'excluded\t%s\t%s\t%s\t%s\t-\t-\t-\t-\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$APP_ID" "$APP_PKG" "$STOCK_PKG" "$APP_NAME" "$MERGED" "$ORIGINALS" "$SHARED_UID" \
      "$AUTHORITIES" "$REQUESTED" "$DECLARED" "$DECLARED_LEVELS" "$REASON;不适合模块化 → 仅走 adb install(未写 privileged_ack: true)"
  done < "$WORK/excluded.txt"
} > "$MANIFEST"

# 7) 摘要
log ""
printf '%s=== 构建摘要 ===%s\n' "$C_BLD" "$C_RST"
printf '纳入模块(%s 项):\n' "$included_count"
ack_count=0
while IFS='|' read -r APP_ID APP_NAME APP_PKG _STOCK_PKG VC SIGNER APK_SHA _ASSET PRIV NOTE MERGED ORIGINALS SHARED_UID AUTHORITIES _REQUESTED DECLARED DECLARED_LEVELS; do
  [ -n "$APP_ID" ] || continue
  printf '  ✔ %-12s %-28s → system/app/%s/%s.apk  versionCode=%s  签名=%s…\n' \
    "$APP_ID" "$APP_PKG" "$APP_NAME" "$APP_NAME" "$VC" "$(printf '%s' "$SIGNER" | cut -c1-16)"
  if [ "$MERGED" = true ]; then
    printf '    ⚠ [MERGED/替换] <original-package> 命中 stock_package(%s);共享 PackageSetting,旧数据预期继承;不执行 stock disable。\n' "$_STOCK_PKG"
  fi
  if [ "$PRIV" != "-" ]; then
    ack_count=$((ack_count + 1))
    printf '    %s⚠ [privileged_ack] %s%s\n' "$C_YEL" "$(privileged_annotation "$PRIV" "$NOTE")" "$C_RST"
  fi
done < "$WORK/included.txt"
if [ "$ack_count" -gt 0 ]; then
  printf '%s注意:上面带 [privileged_ack] 标注的 %s 项是以普通系统应用纳入的 —— /system/app 只是"系统应用"标记,%s\n' \
    "$C_YEL" "$ack_count" "$C_RST"
  printf '%s      并不会授予 signature|privileged 权限;本模块不进 priv-app、不生成白名单 XML(C3)。%s\n' "$C_YEL" "$C_RST"
fi
if [ "$excluded_count" -gt 0 ]; then
  printf '%s因检出 privileged 权限申请被排除(未写 privileged_ack: true;仅走 adb install,见 README):%s\n' "$C_YEL" "$C_RST"
  while IFS='|' read -r APP_ID APP_NAME APP_PKG _STOCK_PKG REASON _MERGED _ORIGINALS _SHARED_UID _AUTHORITIES _REQUESTED _DECLARED _DECLARED_LEVELS; do
    [ -n "$APP_ID" ] || continue
    printf '  ✘ %-12s %-28s (%s)\n' "$APP_ID" "$APP_PKG" "$REASON"
  done < "$WORK/excluded.txt"
fi
printf '被跳过的条目(未参与构建):\n'
skipped_lines="$(apps_python --list 2>/dev/null | grep -E '^  \[跳过\] [a-z][a-z0-9_]*:' | sed 's/^/  /' || true)"
if [ -n "$skipped_lines" ]; then
  printf '%s\n' "$skipped_lines"
else
  printf '  (无)\n'
fi
printf '报告: %s\n' "$REPORT"
printf '清单: %s\n' "$MANIFEST"
[ "$NO_ZIP" = 1 ] || printf '模块包: %s\n' "$ZIP_OUT"
[ "$NO_ZIP" = 1 ] || [ -z "$PRIV_ZIP_OUT" ] || printf '特权包: %s\n' "$PRIV_ZIP_OUT"
log ""
printf '%s完成。%s模块为 coexist 模式:不替换或改写 stock 文件;默认在开机后可逆停用对应 stock 包,可通过 keep-stock 保留。\n' "$C_GRN" "$C_RST"
printf '提醒:模块与设备 /data 中已安装的同包名应用会冲突,刷入前请先按 README 处理(C8)。\n'
