#!/usr/bin/env bash
# guard-backup — DSH_HOME 的硬链接快照备份引擎（dsh-guard 家族，独立脚本）。
#
# 为什么单独一个文件：备份和「启动自愈」是两条时间线。自愈要在 harness 起不来时
# 也能跑，备份则要能在它活着的时候随时拍一张；把备份塞进 dsh-guard 主脚本会让
# 主脚本的启动逻辑多背一个 rsync/压缩的依赖。集成由安装脚本那边接线。
#
# 设计要点：
#   · tree/ 用 rsync -a --link-dest=<上一张的 tree>：没变过的文件在两张快照之间
#     共享 inode，第二张起几乎不占空间，但每张都是一棵完整可恢复的目录树。
#   · config.tar.zst 只装文本配置，恢复/查看时不用翻整棵树。
#   · 删除与裁剪只 mv 到 trash/，本脚本里没有 rm -rf。
#   · 快照文件从不写回 $DSH_HOME；restore 才写，且写之前先留 pre-restore。
#
# 用法见 usage()。
set -uo pipefail

# 版本号跟仓库的 VERSION 走；装到 ~/.local/bin 后由 install.sh 放一份 dsh-guard-version。
# 写死版本号的话，升级后 manifest 里会永远留着旧版本，排查时会误导人。
_here="$(cd "$(dirname "$0")" && pwd)"
GUARD_VERSION="$(cat "$_here/VERSION" 2>/dev/null || cat "$_here/dsh-guard-version" 2>/dev/null || echo unknown)"

DSH_HOME="${DSH_HOME:-$HOME/.dsh}"
CONFIG_FILE="$DSH_HOME/guard/config.json"

# 配置优先级：环境变量 > config.json > 默认。
# 没有它就换不了备份位置，也没法把登录凭据排除在快照之外。
_cfg_read() {
  python3 - "$CONFIG_FILE" "$1" <<'PY'
import json, sys
try:
    doc = json.load(open(sys.argv[1], encoding='utf-8'))
except Exception:
    doc = {}
value = doc.get(sys.argv[2])
if value is None:
    print('')
elif isinstance(value, bool):
    print('true' if value else 'false')
else:
    print(value)
PY
}
CFG_ROOT="$(_cfg_read backupRoot)"
CFG_SECRETS="$(_cfg_read includeSecrets)"

BACKUP_ROOT="${DSH_BACKUP_ROOT:-${CFG_ROOT:-$DSH_HOME/guard/backups}}"
INCLUDE_SECRETS="${DSH_BACKUP_INCLUDE_SECRETS:-${CFG_SECRETS:-1}}"
case "$INCLUDE_SECRETS" in 0|false|False|no|none) INCLUDE_SECRETS=0 ;; *) INCLUDE_SECRETS=1 ;; esac
TRASH_DIR="$BACKUP_ROOT/trash"
LAST_GOOD="$BACKUP_ROOT/last-good"
KEEP="${DSH_BACKUP_KEEP:-7}"
MAX_GB="${DSH_BACKUP_MAX_GB:-20}"
MIN_HOURS="${DSH_BACKUP_MIN_HOURS:-24}"
LOG="${DSH_GUARD_LOG:-$DSH_HOME/guard.log}"

PROFILE_DIR="${DSH_PROFILE_DIR:-$DSH_HOME/profiles/web}"
PROFILE_DIR="${PROFILE_DIR%/}"
PROFILE_NAME="$(basename "$PROFILE_DIR")"

# 保护清单（顺序就是 manifest.included 的顺序）与永远不进入 tree 的东西。
INCLUDE_ORDER=(profiles sessions diary skills temperature plugin-shelf)
# 登录凭据默认进快照（不然恢复出来的环境登不上），但可以关掉。
[ "$INCLUDE_SECRETS" = 1 ] && INCLUDE_ORDER+=(.credentials.yaml)
EXCLUDE_ORDER=(attachments rea-engines rea-jdk cache guard/backups .trash)

INCLUDED=()
CONFIG_BUNDLE=""
CONFIG_BYTES=0
CONFIG_COMPRESSOR=""
CONFIG_REUSED=0

JSON=0
for _arg in "$@"; do
  [ "$_arg" = "--json" ] && JSON=1
done

# ── 基础输出 ────────────────────────────────────────────────────────────────
# 人读的东西走 stdout（--json 时闭嘴），机器读的 JSON 永远是单行。
say() { [ "$JSON" = 1 ] || printf '%s\n' "$*"; }
note() { printf '%s\n' "$*" >&2; }

log() {
  mkdir -p "$(dirname "$LOG")" 2>/dev/null || true
  printf '%s %s\n' "$(date '+%F %T')" "$*" >>"$LOG" 2>/dev/null || true
}

usage() {
  cat >&2 <<'EOF'
用法:
  guard-backup.sh create [--reason R] [--json]        # 显式创建，总是建一张
  guard-backup.sh list [--json]
  guard-backup.sh show <id> [--json]
  guard-backup.sh delete <id> [--json]
  guard-backup.sh restore <id> [--dry-run|--yes] [--json]
  guard-backup.sh prune [--keep N] [--max-gb X] [--json]
  guard-backup.sh verify <id> [--json]
  guard-backup.sh auto [--force] [--json]             # 定时器用；--force 越过 too-soon
  guard-backup.sh config [--json]                     # 看备份存在哪、要不要带登录凭据
  guard-backup.sh config --root <路径> [--json]        # 换保存位置（已有快照不搬）
  guard-backup.sh config --secrets 0|1 [--json]       # 是否把 .credentials.yaml 放进快照
  guard-backup.sh reveal [<id>]                       # 在文件管理器里打开备份目录

环境变量:
  DSH_HOME             DSH 用户数据目录（默认 $HOME/.dsh）
  DSH_BACKUP_ROOT      备份根目录（默认 $DSH_HOME/guard/backups）
  DSH_BACKUP_KEEP      保留份数（默认 7）
  DSH_BACKUP_MAX_GB    备份总大小上限（默认 20）
  DSH_BACKUP_MIN_HOURS auto 的最小间隔小时数（默认 24）
  DSH_GUARD_LOG        日志路径（默认 $DSH_HOME/guard.log）

退出码: 0 成功 / 1 一般错误 / 2 用法错误 / 3 目标不存在
EOF
}

die() {
  local code="$1"; shift
  local msg="$*"
  note "guard-backup: $msg"
  if [ "$JSON" = 1 ]; then
    python3 - "$msg" <<'PY'
import json, sys
print(json.dumps({"ok": False, "error": sys.argv[1]}, ensure_ascii=False))
PY
  fi
  exit "$code"
}

# ── 小工具 ──────────────────────────────────────────────────────────────────
clean_text() { printf '%s' "$1" | tr '\n\r\t' '   ' | cut -c1-200; }

sanitize_id() {
  local s
  s="$(printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '-' | sed -e 's/^-\{1,\}//' -e 's/-\{1,\}$//' | cut -c1-40)"
  [ -n "$s" ] || s="r"
  printf '%s' "$s"
}

is_valid_id() {
  # 拒绝 "." / ".." / 隐藏目录：这些会被拼成 backup root 之外或内部保留目录的路径。
  case "$1" in ''|.|..|.*|*[!A-Za-z0-9._-]*) return 1 ;; esac
  return 0
}

human_bytes() {
  awk -v b="${1:-0}" 'BEGIN {
    split("B KiB MiB GiB TiB", u, " "); i = 1
    while (b >= 1024 && i < 5) { b /= 1024; i++ }
    if (i == 1) printf "%d %s", b, u[i]; else printf "%.1f %s", b, u[i]
  }'
}

detect_dsh_version() {
  local d
  d="$(ls -1d "$HOME"/.dsh-cli/*/ 2>/dev/null | sort -V | tail -n 1)"
  if [ -n "$d" ]; then basename "${d%/}"; return; fi
  d="$(ls -1d "$HOME"/.npm/_npx/*/node_modules/.bin/dsh 2>/dev/null | head -n 1)"
  if [ -n "$d" ]; then
    d="$(dirname "$(dirname "$(dirname "$d")")")"
    basename "$d"
    return
  fi
  printf 'unknown'
}

manifest_get() {
  python3 -c 'import json, sys
try:
    d = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception:
    sys.exit(0)
v = d.get(sys.argv[2], "")
print("" if v is None else v)' "$BACKUP_ROOT/$1/manifest.json" "$2" 2>/dev/null
}

# 目录内容指纹：相对路径 + 大小 + mtime(秒)，排序后 sha256。
# 只统计普通文件；软链接两边都同样被忽略，不会造成 create/auto 的假变化。
hash_items() {
  local base="$1"; shift
  local -a paths=()
  local p
  for p in "$@"; do
    [ -e "$base/$p" ] && paths+=("$p")
  done
  if [ "${#paths[@]}" -eq 0 ]; then
    printf '' | sha256sum | cut -d' ' -f1
    return 0
  fi
  ( cd "$base" && find "${paths[@]}" -type f -printf '%p\t%s\t%T@\n' ) \
    | awk -F'\t' '{ t = $3; sub(/\..*/, "", t); printf "%s\t%s\t%s\n", $1, $2, t }' \
    | LC_ALL=C sort \
    | sha256sum | cut -d' ' -f1
}

tree_stats() {
  find "$1" -type f -printf '%s\n' 2>/dev/null \
    | awk '{ n++; s += $1 } END { printf "%d %d\n", n + 0, s + 0 }'
}

latest_id() {
  [ -d "$BACKUP_ROOT" ] || return 0
  python3 - "$BACKUP_ROOT" <<'PY'
import json, os, sys
from datetime import datetime
root = sys.argv[1]

def ts(s):
    try:
        return datetime.fromisoformat(str(s).replace('Z', '+00:00')).timestamp()
    except Exception:
        return 0.0

rows = []
for name in os.listdir(root):
    if name.startswith('.') or name in ('trash', 'last-good'):
        continue
    man = os.path.join(root, name, 'manifest.json')
    if not os.path.isfile(man):
        continue
    try:
        d = json.load(open(man, encoding='utf-8'))
        mt = os.stat(os.path.join(root, name)).st_mtime_ns
    except Exception:
        continue
    rows.append((ts(d.get('createdAt')), mt, name))
rows.sort()
if rows:
    print(rows[-1][2])
PY
}

collect_included() {
  INCLUDED=()
  local name
  for name in "${INCLUDE_ORDER[@]}"; do
    [ -e "$DSH_HOME/$name" ] && INCLUDED+=("$name")
  done
}

# ── 配置包：只挑文本类，node_modules / vendor / attachments / rea-* 一律不碰 ──
# config_select 生成待打包文件清单（NUL 分隔、排序后），并回一个「配置指纹」：
# 对同样的 tar 输入取 sha256。指纹相同 = 配置包可以整包复用，不必重压。
config_select() {
  local tree="$1" list="$2"
  local rel size mt rest base
  : >"$list"
  while IFS=$'\t' read -r -d '' rel size mt; do
    [ -n "$rel" ] || continue
    case "$rel" in
      */node_modules/*|node_modules/*|*/vendor/*|vendor/*) continue ;;
      */attachments/*|attachments/*|*/rea-engines/*|*/rea-jdk/*) continue ;;
    esac
    case "$rel" in
      profiles/*)
        rest="${rel#profiles/}"
        case "$rest" in */*/*) continue ;; esac   # 只要 profiles/<name>/<file> 这一层
        case "$rest" in */*) ;; *) continue ;; esac
        base="${rest##*/}"
        case "$base" in
          cordis.patch.yml|package.json|*.yaml|*.yml|*.json)
            [ "$size" -le 4194304 ] || continue ;;
          *) continue ;;
        esac
        ;;
      diary/*.json*) ;;
      temperature/*|plugin-shelf/*|skills/*)
        case "$rel" in
          *.yaml|*.yml|*.json|*.jsonl|*.json5|*.toml|*.ini|*.conf|*.cfg)
            [ "$size" -le 1048576 ] || continue ;;
          *) continue ;;
        esac
        ;;
      *)
        case "$rel" in */*) continue ;; esac
        case "$rel" in
          *.yaml|*.yml|*.json|*.toml|*.ini|*.conf|*.cfg) ;;
          *) continue ;;
        esac
        ;;
    esac
    printf '%s\0' "$rel" >>"$list"
  done < <(
    find "$tree" -mindepth 1 -maxdepth 1 -type f -printf '%P\t%s\t%T@\0' 2>/dev/null
    if [ -d "$tree/profiles" ]; then
      find "$tree/profiles" -mindepth 2 -maxdepth 2 -type f -printf 'profiles/%P\t%s\t%T@\0' 2>/dev/null
    fi
    if [ -d "$tree/diary" ]; then
      find "$tree/diary" -type f -printf 'diary/%P\t%s\t%T@\0' 2>/dev/null
    fi
    for d in temperature plugin-shelf skills; do
      if [ -d "$tree/$d" ]; then
        find "$tree/$d" -type f -printf "$d/%P\t%s\t%T@\0" 2>/dev/null
      fi
    done
  )
  # tar 的顺序必须稳定，否则「同样的配置」会得到不同指纹。
  LC_ALL=C sort -z -o "$list" "$list" 2>/dev/null || true
  if [ ! -s "$list" ]; then
    printf '' | sha256sum | cut -d' ' -f1
    return 0
  fi
  tar -C "$tree" --ignore-failed-read --null -T "$list" -cf - 2>/dev/null \
    | sha256sum | cut -d' ' -f1
}

# 生成配置包。第三参数是上一张快照的 id：配置指纹一致时直接复用它的包
# （接口约定：只有会话在追加、配置没动，不重打 config.tar.zst）。
config_build() {
  local tree="$1" work="$2" prev="${3:-}"
  local list
  list="$(mktemp "${TMPDIR:-/tmp}/guard-backup-cfg.XXXXXX")" || return 1
  local sig
  sig="$(config_select "$tree" "$list")" || { rm -f "$list"; return 1; }

  if [ -n "$prev" ] && [ -d "$BACKUP_ROOT/$prev/tree" ]; then
    local pname pcomp plist psig
    pname="$(manifest_get "$prev" configBundle)"
    pcomp="$(manifest_get "$prev" configCompressor)"
    if [ -n "$pname" ] && [ -f "$BACKUP_ROOT/$prev/$pname" ]; then
      plist="$(mktemp "${TMPDIR:-/tmp}/guard-backup-cfg.XXXXXX")" || plist=""
      if [ -n "$plist" ]; then
        psig="$(config_select "$BACKUP_ROOT/$prev/tree" "$plist")"
        rm -f "$plist"
        if [ -n "$psig" ] && [ "$psig" = "$sig" ]; then
          if cp -p "$BACKUP_ROOT/$prev/$pname" "$work/$pname" 2>/dev/null; then
            rm -f "$list"
            CONFIG_BUNDLE="$pname"
            CONFIG_COMPRESSOR="$pcomp"
            CONFIG_BYTES="$(stat -c %s "$work/$pname")"
            CONFIG_REUSED=1
            return 0
          fi
        fi
      fi
    fi
  fi

  local out="" comp=""
  if command -v zstd >/dev/null 2>&1; then
    out="$work/config.tar.zst"
    if tar -C "$tree" --ignore-failed-read --null -T "$list" -cf - 2>/dev/null \
        | zstd -q -19 --long=27 -T0 -o "$out"; then
      comp="zstd"
    else
      rm -f "$out"
      out=""
    fi
  fi
  if [ -z "$out" ]; then
    out="$work/config.tar.gz"
    if ! tar -C "$tree" --ignore-failed-read --null -T "$list" -cf - | gzip -9 >"$out"; then
      rm -f "$list" "$out"
      return 1
    fi
    comp="gzip"
  fi
  rm -f "$list"
  [ -s "$out" ] || return 1
  CONFIG_COMPRESSOR="$comp"
  CONFIG_BUNDLE="$(basename "$out")"
  CONFIG_BYTES="$(stat -c %s "$out")"
  CONFIG_REUSED=0
  return 0
}

# manifest.json：字段顺序按契约固定，单行，0600。
manifest_write() {
  local dest="$1" id="$2" created="$3" reason="$4" dshver="$5" profile="$6" \
        patchsha="$7" treesha="$8" files="$9" bytes="${10}" included="${11}" \
        excluded="${12}" bundle="${13}" cbytes="${14}" compressor="${15}" secrets="${16}"
  python3 - "$dest" "$id" "$created" "$reason" "$dshver" "$GUARD_VERSION" "$profile" \
    "$patchsha" "$treesha" "$files" "$bytes" "$included" "$excluded" "$bundle" \
    "$cbytes" "$compressor" "$secrets" <<'PY'
import json, sys
a = sys.argv[1:]
m = {
    "version": 1,
    "id": a[1],
    "createdAt": a[2],
    "reason": a[3],
    "kind": "hardlink",
    "dshVersion": a[4],
    "guardVersion": a[5],
    "profile": a[6],
    "patchSha256": a[7],
    "treeSha256": a[8],
    "files": int(a[9]),
    "bytes": int(a[10]),
    "included": [x for x in a[11].split(',') if x],
    "excluded": [x for x in a[12].split(',') if x],
    "configBundle": a[13],
    "configBytes": int(a[14]),
    "configCompressor": a[15],
    "containsSecrets": a[16] == '1',
    "status": "ok",
}
with open(a[0], 'w', encoding='utf-8') as f:
    f.write(json.dumps(m, ensure_ascii=False, separators=(',', ':')) + "\n")
PY
  chmod 600 "$dest" 2>/dev/null || true
}

abort_create() {
  local work="$1"
  [ -d "$work" ] || return 0
  mkdir -p "$TRASH_DIR" 2>/dev/null || true
  local dest="$TRASH_DIR/partial-$(basename "$work" | sed 's/^\.tmp-//')-$(date +%s)"
  while [ -e "$dest" ]; do dest="$dest-$$"; done
  if mv "$work" "$dest" 2>/dev/null; then
    log "create: partial moved to $dest"
  else
    note "guard-backup: 清理失败，半成品留在 $work"
  fi
}

# ── create ──────────────────────────────────────────────────────────────────
# ── 配置：备份存在哪、要不要把登录凭据放进快照 ─────────────────────────────
cmd_config() {
  local root="" secrets="" as_json=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --json) as_json=1; shift ;;
      --root) root="${2:-}"; shift 2 ;;
      --secrets) secrets="${2:-}"; shift 2 ;;
      *) die 2 "未知参数: $1" ;;
    esac
  done
  if [ -n "$root" ] || [ -n "$secrets" ]; then
    python3 - "$CONFIG_FILE" "$root" "$secrets" <<'PY'
import json, os, sys
path, root, secrets = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    doc = json.load(open(path, encoding='utf-8'))
except Exception:
    doc = {}
if root:
    doc['backupRoot'] = os.path.abspath(os.path.expanduser(root))
if secrets != '':
    doc['includeSecrets'] = secrets in ('1', 'true', 'True', 'yes')
os.makedirs(os.path.dirname(path), exist_ok=True)
open(path, 'w', encoding='utf-8').write(json.dumps(doc, ensure_ascii=False, indent=2) + '\n')
os.chmod(path, 0o600)
PY
    [ $? -eq 0 ] || die 1 "写配置失败: $CONFIG_FILE"
    BACKUP_ROOT="${DSH_BACKUP_ROOT:-$( _cfg_read backupRoot )}"
    [ -n "$BACKUP_ROOT" ] || BACKUP_ROOT="$DSH_HOME/guard/backups"
    # 刚写进去的 secrets 要立刻反映到输出里，否则 config 自己的回显会骗人
    CFG_SECRETS="$(_cfg_read includeSecrets)"
    case "$CFG_SECRETS" in 0|false|False|no|none) INCLUDE_SECRETS=0 ;; *) INCLUDE_SECRETS=1 ;; esac
  fi
  python3 - "$CONFIG_FILE" "$BACKUP_ROOT" "$INCLUDE_SECRETS" "$as_json" <<'PY'
import json, os, sys
path, root, secrets, as_json = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
payload = {
    "ok": True,
    "configFile": path,
    "configExists": os.path.exists(path),
    "backupRoot": root,
    "includeSecrets": secrets == '1',
}
print(json.dumps(payload, ensure_ascii=False, separators=(',', ':')))
PY
}

# ── 在文件管理器里打开备份目录（或某一张）─────────────────────────────────
cmd_reveal() {
  local id="${1:-}"
  [ "${id:-}" = "--json" ] && id="${2:-}"
  local target="$BACKUP_ROOT"
  [ -n "$id" ] && target="$BACKUP_ROOT/$id"
  [ -d "$target" ] || die 3 "目录不存在: $target"
  case "$(uname -s)" in
    Darwin) open "$target" >/dev/null 2>&1 || true ;;
    MINGW*|MSYS*|CYGWIN*) explorer.exe "$(cygpath -w "$target" 2>/dev/null || printf '%s' "$target")" >/dev/null 2>&1 || true ;;
    *) xdg-open "$target" >/dev/null 2>&1 & ;;
  esac
  python3 - "$target" <<'PY'
import json, sys
print(json.dumps({"ok": True, "opened": sys.argv[1]}, ensure_ascii=False, separators=(',', ':')))
PY
}

cmd_create() {
  local reason="manual" force=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --reason) [ "$#" -ge 2 ] || die 2 "--reason 需要一个值"; reason="$2"; shift 2 ;;
      --force) force=1; shift ;;
      --json) shift ;;
      *) die 2 "未知参数: $1" ;;
    esac
  done
  reason="$(clean_text "$reason")"
  [ -n "$reason" ] || reason="manual"

  [ -d "$DSH_HOME" ] || die 3 "DSH_HOME 不存在: $DSH_HOME"

  collect_included
  if [ "${#INCLUDED[@]}" -eq 0 ]; then
    die 1 "DSH_HOME 里没有可备份的内容: $DSH_HOME"
  fi

  # create 总是生成一张新快照；「没变化就跳过」是 auto 的职责，不是 create 的。
  # --force 是契约里的参数，这里接受但不需要改变行为（去重由 auto 判定）。
  : "$force"
  local prev
  prev="$(latest_id)"

  mkdir -p "$BACKUP_ROOT" || die 1 "无法创建备份根目录: $BACKUP_ROOT"
  chmod 700 "$BACKUP_ROOT" 2>/dev/null || true
  mkdir -p "$TRASH_DIR" || die 1 "无法创建 trash: $TRASH_DIR"
  chmod 700 "$TRASH_DIR" 2>/dev/null || true

  local stamp base id n work rc
  stamp="$(date '+%Y%m%d-%H%M%S')"
  base="$stamp-$(sanitize_id "$reason")"
  id="$base"; n=1
  while [ -e "$BACKUP_ROOT/$id" ] || [ -e "$BACKUP_ROOT/.tmp-$id" ]; do
    n=$((n + 1)); id="$base-$n"
  done
  work="$BACKUP_ROOT/.tmp-$id"
  mkdir -m 700 "$work" || die 1 "无法创建备份目录: $work"
  local tree="$work/tree"
  mkdir -m 700 "$tree" || { abort_create "$work"; die 1 "无法创建 tree"; }

  local prev_tree=""
  if [ -n "$prev" ] && [ -d "$BACKUP_ROOT/$prev/tree" ]; then
    prev_tree="$BACKUP_ROOT/$prev/tree"
  fi
  local -a rargs=(-a)
  [ -n "$prev_tree" ] && rargs+=("--link-dest=$prev_tree")
  local -a src=()
  local name
  for name in "${INCLUDED[@]}"; do src+=("$DSH_HOME/$name"); done

  rsync "${rargs[@]}" "${src[@]}" "$tree/" 2>"$work/.rsync.err"
  rc=$?
  if [ "$rc" -ne 0 ] && [ "$rc" -ne 24 ]; then
    local detail
    detail="$(tail -c 300 "$work/.rsync.err" 2>/dev/null | tr '\n' ' ')"
    abort_create "$work"
    die 1 "rsync 失败（退出码 $rc）：$detail"
  fi
  rm -f "$work/.rsync.err"

  local files bytes
  read -r files bytes < <(tree_stats "$tree")

  local tree_sha patch_sha secrets=0
  tree_sha="$(hash_items "$tree" "${INCLUDED[@]}")"
  if [ -f "$PROFILE_DIR/cordis.patch.yml" ]; then
    patch_sha="$(sha256sum "$PROFILE_DIR/cordis.patch.yml" | cut -d' ' -f1)"
  else
    patch_sha=""
  fi
  if find "$tree" -name '.credentials.yaml' -type f -print -quit 2>/dev/null | grep -q .; then
    secrets=1
  fi

  if ! config_build "$tree" "$work" "${prev:-}"; then
    abort_create "$work"
    die 1 "配置包生成失败"
  fi

  local created included_csv excluded_csv
  # 契约里的形状是秒级 ISO8601；同一秒内的先后靠目录 mtime(ns) 兜底。
  created="$(date -Is)"
  included_csv="$(IFS=,; printf '%s' "${INCLUDED[*]}")"
  excluded_csv="$(IFS=,; printf '%s' "${EXCLUDE_ORDER[*]}")"
  manifest_write "$work/manifest.json" "$id" "$created" "$reason" \
    "$(detect_dsh_version)" "$PROFILE_NAME" "$patch_sha" "$tree_sha" "$files" "$bytes" \
    "$included_csv" "$excluded_csv" "$CONFIG_BUNDLE" "$CONFIG_BYTES" \
    "$CONFIG_COMPRESSOR" "$secrets" || { abort_create "$work"; die 1 "manifest 写入失败"; }

  printf '%s\n' "$created" >"$work/AT"
  printf '%s\n' "$reason" >"$work/REASON"
  chmod 600 "$work/AT" "$work/REASON" 2>/dev/null || true
  chmod 700 "$work" "$tree" 2>/dev/null || true

  mv "$work" "$BACKUP_ROOT/$id" || { abort_create "$work"; die 1 "无法把备份落盘"; }
  log "create: id=$id reason=$reason files=$files bytes=$bytes config=$CONFIG_BUNDLE($CONFIG_BYTES)"

  if [ "$JSON" = 1 ]; then
    python3 - "$id" "$created" "$reason" "$files" "$bytes" "$CONFIG_BYTES" \
      "$CONFIG_COMPRESSOR" "$tree_sha" "$secrets" "$BACKUP_ROOT/$id" <<'PY'
import json, sys
a = sys.argv[1:]
print(json.dumps({
    "ok": True, "id": a[0], "createdAt": a[1], "reason": a[2],
    "files": int(a[3]), "bytes": int(a[4]), "configBytes": int(a[5]),
    "configCompressor": a[6], "treeSha256": a[7], "containsSecrets": a[8] == '1',
    "path": a[9],
}, ensure_ascii=False, separators=(',', ':')))
PY
  else
    say "已创建备份 $id"
    say "  文件 $files 个，逻辑大小 $(human_bytes "$bytes")"
    say "  配置包 $CONFIG_BUNDLE（$(human_bytes "$CONFIG_BYTES")，$CONFIG_COMPRESSOR）$([ "$CONFIG_REUSED" = 1 ] && echo '，配置没动，复用上一张')"
    say "  目录 $BACKUP_ROOT/$id"
  fi
  return 0
}

# ── list ────────────────────────────────────────────────────────────────────
cmd_list() {
  while [ "$#" -gt 0 ]; do
    case "$1" in --json) shift ;; *) die 2 "未知参数: $1" ;; esac
  done
  if [ ! -d "$BACKUP_ROOT" ]; then
    if [ "$JSON" = 1 ]; then
      printf '%s\n' '{"ok":true,"count":0,"backups":[]}'
    else
      say "还没有备份（$BACKUP_ROOT 不存在）"
    fi
    return 0
  fi
  python3 - "$BACKUP_ROOT" "$JSON" <<'PY'
import json, os, sys
from datetime import datetime
root, as_json = sys.argv[1], sys.argv[2] == '1'

def ts(s):
    try:
        return datetime.fromisoformat(str(s).replace('Z', '+00:00')).timestamp()
    except Exception:
        return 0.0

rows = []
for name in os.listdir(root):
    if name.startswith('.') or name in ('trash', 'last-good'):
        continue
    man = os.path.join(root, name, 'manifest.json')
    if not os.path.isfile(man):
        continue
    try:
        d = json.load(open(man, encoding='utf-8'))
        d['_mt'] = os.stat(os.path.join(root, name)).st_mtime_ns
    except Exception:
        continue
    rows.append(d)
rows.sort(key=lambda d: (ts(d.get('createdAt')), d.get('_mt', 0)), reverse=True)

def human(n):
    n = float(n or 0); u = ['B', 'KiB', 'MiB', 'GiB', 'TiB']; i = 0
    while n >= 1024 and i < 4: n /= 1024; i += 1
    return ('%d %s' % (n, u[i])) if i == 0 else ('%.1f %s' % (n, u[i]))

if as_json:
    out = {"ok": True, "count": len(rows), "backups": [{
        "id": d.get('id'), "createdAt": d.get('createdAt'), "reason": d.get('reason'),
        "files": d.get('files'), "bytes": d.get('bytes'),
        "configBytes": d.get('configBytes'), "configCompressor": d.get('configCompressor'),
        "containsSecrets": d.get('containsSecrets'), "status": d.get('status'),
        "treeSha256": d.get('treeSha256'),
    } for d in rows]}
    print(json.dumps(out, ensure_ascii=False, separators=(',', ':')))
else:
    if not rows:
        print('还没有备份（%s）' % root)
    for d in rows:
        print('%-28s %-10s %6s files %10s  %s' % (
            d.get('id'), d.get('reason'), d.get('files'),
            human(d.get('bytes')), d.get('createdAt')))
PY
}

# ── show ────────────────────────────────────────────────────────────────────
cmd_show() {
  local id=""
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --json) shift ;;
      -*) die 2 "未知参数: $1" ;;
      *) [ -z "$id" ] || die 2 "多余参数: $1"; id="$1"; shift ;;
    esac
  done
  [ -n "$id" ] || die 2 "show 需要 <id>"
  is_valid_id "$id" || die 2 "非法 id: $id"
  [ -f "$BACKUP_ROOT/$id/manifest.json" ] || die 3 "备份不存在: $id"
  if [ "$JSON" = 1 ]; then
    python3 - "$BACKUP_ROOT/$id/manifest.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding='utf-8'))
print(json.dumps({"ok": True, "id": d.get('id'), "manifest": d}, ensure_ascii=False, separators=(',', ':')))
PY
  else
    python3 - "$BACKUP_ROOT/$id/manifest.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding='utf-8'))
for k, v in d.items():
    if isinstance(v, list):
        v = ', '.join(str(x) for x in v)
    print('%-18s %s' % (k, v))
PY
  fi
}

# ── verify ──────────────────────────────────────────────────────────────────
# 返回 0 通过 / 1 校验失败 / 3 目标不存在；失败原因放 VERIFY_MSG。
VERIFY_MSG=""
VERIFY_FILES=0
VERIFY_BYTES=0
VERIFY_COMPRESSOR=""
verify_impl() {
  local id="$1" write="${2:-0}"
  VERIFY_MSG=""; VERIFY_FILES=0; VERIFY_BYTES=0; VERIFY_COMPRESSOR=""
  local dir="$BACKUP_ROOT/$id" man="$BACKUP_ROOT/$id/manifest.json"
  [ -d "$dir" ] || { VERIFY_MSG="备份不存在: $id"; return 3; }
  [ -f "$man" ] || { VERIFY_MSG="manifest.json 不存在: $id"; return 3; }
  local tree="$dir/tree"
  [ -d "$tree" ] || { VERIFY_MSG="tree 不存在: $id"; return 1; }

  local meta
  meta="$(python3 - "$man" <<'PY'
import json, sys
try:
    d = json.load(open(sys.argv[1], encoding='utf-8'))
except Exception as e:
    sys.stderr.write(str(e)); sys.exit(1)
print('\t'.join([
    str(d.get('files', '')), str(d.get('bytes', '')), str(d.get('treeSha256', '')),
    str(d.get('configBundle', '')), str(d.get('configBytes', '')),
    str(d.get('configCompressor', '')), ','.join(d.get('included') or []),
]))
PY
)" || { VERIFY_MSG="manifest.json 解析失败"; return 1; }
  local m_files m_bytes m_sha m_bundle m_cbytes m_comp m_included
  IFS=$'\t' read -r m_files m_bytes m_sha m_bundle m_cbytes m_comp m_included <<<"$meta"

  local files bytes
  read -r files bytes < <(tree_stats "$tree")
  VERIFY_FILES="$files"; VERIFY_BYTES="$bytes"; VERIFY_COMPRESSOR="$m_comp"
  if [ "$files" != "$m_files" ]; then
    VERIFY_MSG="文件数不吻合：manifest $m_files，实际 $files"
    return 1
  fi
  if [ "$bytes" != "$m_bytes" ]; then
    VERIFY_MSG="总大小不吻合：manifest $m_bytes，实际 $bytes"
    return 1
  fi

  local -a inc=()
  [ -n "$m_included" ] && IFS=',' read -r -a inc <<<"$m_included"
  local actual_sha
  if [ "${#inc[@]}" -gt 0 ]; then
    actual_sha="$(hash_items "$tree" "${inc[@]}")"
  else
    actual_sha="$(printf '' | sha256sum | cut -d' ' -f1)"
  fi
  if [ -n "$m_sha" ] && [ "$actual_sha" != "$m_sha" ]; then
    VERIFY_MSG="tree 指纹不吻合：内容或 mtime 被改过"
    return 1
  fi

  local bundle="$dir/$m_bundle"
  if [ -z "$m_bundle" ] || [ ! -f "$bundle" ]; then
    VERIFY_MSG="配置包不存在: ${m_bundle:-<未记录>}"
    return 1
  fi
  local cbytes
  cbytes="$(stat -c %s "$bundle" 2>/dev/null || echo -1)"
  if [ "$cbytes" != "$m_cbytes" ]; then
    VERIFY_MSG="配置包大小不吻合：manifest $m_cbytes，实际 $cbytes"
    return 1
  fi
  case "$m_comp" in
    zstd)
      command -v zstd >/dev/null 2>&1 || { VERIFY_MSG="缺少 zstd，无法校验配置包"; return 1; }
      zstd -t "$bundle" >/dev/null 2>&1 || { VERIFY_MSG="配置包 zstd -t 失败"; return 1; }
      ;;
    gzip)
      command -v gzip >/dev/null 2>&1 || { VERIFY_MSG="缺少 gzip，无法校验配置包"; return 1; }
      gzip -t "$bundle" >/dev/null 2>&1 || { VERIFY_MSG="配置包 gzip -t 失败"; return 1; }
      ;;
    *)
      VERIFY_MSG="未知压缩器: ${m_comp:-<空>}"
      return 1
      ;;
  esac

  if [ "$write" = 1 ]; then
    mkdir -p "$LAST_GOOD" && chmod 700 "$LAST_GOOD" 2>/dev/null
    if cp -f "$man" "$LAST_GOOD/manifest.json" 2>/dev/null; then
      chmod 600 "$LAST_GOOD/manifest.json" 2>/dev/null || true
    else
      note "guard-backup: 无法写入 $LAST_GOOD/manifest.json"
    fi
  fi
  return 0
}

cmd_verify() {
  local id=""
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --json) shift ;;
      -*) die 2 "未知参数: $1" ;;
      *) [ -z "$id" ] || die 2 "多余参数: $1"; id="$1"; shift ;;
    esac
  done
  [ -n "$id" ] || die 2 "verify 需要 <id>"
  is_valid_id "$id" || die 2 "非法 id: $id"
  verify_impl "$id" 1
  local rc=$?
  if [ "$rc" -ne 0 ]; then
    die "$([ "$rc" -eq 3 ] && echo 3 || echo 1)" "$VERIFY_MSG"
  fi
  if [ "$JSON" = 1 ]; then
    python3 - "$id" "$VERIFY_FILES" "$VERIFY_BYTES" "$VERIFY_COMPRESSOR" <<'PY'
import json, sys
a = sys.argv[1:]
print(json.dumps({"ok": True, "id": a[0], "files": int(a[1]), "bytes": int(a[2]),
                  "configCompressor": a[3], "lastGood": True}, ensure_ascii=False))
PY
  else
    say "校验通过 $id：$VERIFY_FILES 个文件，$(human_bytes "$VERIFY_BYTES")，配置包 $VERIFY_COMPRESSOR 正常"
    say "已更新 $LAST_GOOD/manifest.json"
  fi
}

# ── delete ──────────────────────────────────────────────────────────────────
# 删掉一张之后，如果 last-good 正好指向它，那指针就悬空了。
# 把 last-good 整个挪进 trash——它是「最后一次校验通过」的凭据，
# 让它指着一个已经不存在的快照，比没有更糟。
drop_dangling_last_good() {
  local id="$1"
  [ -f "$LAST_GOOD/manifest.json" ] || return 0
  local pointed
  pointed="$(python3 - "$LAST_GOOD/manifest.json" <<'PY'
import json, sys
try:
    print(json.load(open(sys.argv[1], encoding='utf-8')).get('id', ''))
except Exception:
    print('')
PY
)"
  [ "$pointed" = "$id" ] || return 0
  local dest="$TRASH_DIR/last-good-$id-$(date '+%Y%m%d-%H%M%S')"
  while [ -e "$dest" ]; do dest="$dest-$$"; done
  mkdir -p "$TRASH_DIR" 2>/dev/null || true
  mv "$LAST_GOOD" "$dest" 2>/dev/null && log "last-good 指向被删的 $id，已挪进 $dest"
}

cmd_delete() {
  local id=""
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --json) shift ;;
      -*) die 2 "未知参数: $1" ;;
      *) [ -z "$id" ] || die 2 "多余参数: $1"; id="$1"; shift ;;
    esac
  done
  [ -n "$id" ] || die 2 "delete 需要 <id>"
  is_valid_id "$id" || die 2 "非法 id: $id"
  case "$id" in trash|last-good) die 3 "不是备份: $id" ;; esac
  [ -d "$BACKUP_ROOT/$id" ] || die 3 "备份不存在: $id"

  local ts dest
  ts="$(date '+%Y%m%d-%H%M%S')"
  dest="$TRASH_DIR/$id-$ts"
  while [ -e "$dest" ]; do dest="$dest-$$"; done
  log "delete: $id -> $dest"
  mkdir -p "$TRASH_DIR" || die 1 "无法创建 trash"
  chmod 700 "$TRASH_DIR" 2>/dev/null || true
  mv "$BACKUP_ROOT/$id" "$dest" || die 1 "移入 trash 失败: $id"
  drop_dangling_last_good "$id"

  if [ "$JSON" = 1 ]; then
    python3 - "$id" "$dest" <<'PY'
import json, sys
print(json.dumps({"ok": True, "id": sys.argv[1], "trash": sys.argv[2]}, ensure_ascii=False))
PY
  else
    say "已删除 $id（移入 $dest，并未真正抹掉）"
  fi
}

# ── prune ───────────────────────────────────────────────────────────────────
cmd_prune() {
  local keep="$KEEP" maxgb="$MAX_GB"
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --keep) [ "$#" -ge 2 ] || die 2 "--keep 需要一个值"; keep="$2"; shift 2 ;;
      --max-gb) [ "$#" -ge 2 ] || die 2 "--max-gb 需要一个值"; maxgb="$2"; shift 2 ;;
      --json) shift ;;
      *) die 2 "未知参数: $1" ;;
    esac
  done
  case "$keep" in ''|*[!0-9]*) die 2 "--keep 需要非负整数: $keep" ;; esac
  awk -v x="$maxgb" 'BEGIN { if (x !~ /^[0-9]+(\.[0-9]+)?$/) exit 1 }' \
    || die 2 "--max-gb 需要非负数字: $maxgb"

  local -a del_ids=() kept_ids=()
  local action id bytes reclaimed=0
  while IFS=$'\t' read -r action id bytes; do
    [ -n "${action:-}" ] || continue
    if [ "$action" = "D" ]; then
      del_ids+=("$id"); reclaimed=$((reclaimed + bytes))
    else
      kept_ids+=("$id")
    fi
  done < <(python3 - "$BACKUP_ROOT" "$keep" "$maxgb" <<'PY'
import json, os, sys
from datetime import datetime
root, keep, maxgb = sys.argv[1], int(sys.argv[2]), float(sys.argv[3])

def ts(s):
    try:
        return datetime.fromisoformat(str(s).replace('Z', '+00:00')).timestamp()
    except Exception:
        return 0.0

rows = []
if os.path.isdir(root):
    for name in os.listdir(root):
        if name.startswith('.') or name in ('trash', 'last-good'):
            continue
        man = os.path.join(root, name, 'manifest.json')
        if not os.path.isfile(man):
            continue
        try:
            d = json.load(open(man, encoding='utf-8'))
            mt = os.stat(os.path.join(root, name)).st_mtime_ns
        except Exception:
            continue
        rows.append({'id': name, 'createdAt': str(d.get('createdAt', '')),
                     'mt': mt, 'bytes': int(d.get('bytes') or 0)})
rows.sort(key=lambda r: (ts(r['createdAt']), r['mt']), reverse=True)
remaining = rows[:keep]
deleted = rows[keep:]
total = sum(r['bytes'] for r in remaining)
limit = maxgb * (1024 ** 3)
while total > limit and len(remaining) > 1:
    old = remaining.pop()
    deleted.append(old)
    total -= old['bytes']
for r in deleted:
    print('D\t%s\t%d' % (r['id'], r['bytes']))
for r in remaining:
    print('K\t%s\t%d' % (r['id'], r['bytes']))
PY
)

  if [ "${#del_ids[@]}" -gt 0 ]; then
    log "prune: deleting ${del_ids[*]}"
    mkdir -p "$TRASH_DIR" || die 1 "无法创建 trash"
    chmod 700 "$TRASH_DIR" 2>/dev/null || true
    local ts dest
    ts="$(date '+%Y%m%d-%H%M%S')"
    for id in "${del_ids[@]}"; do
      dest="$TRASH_DIR/$id-$ts"
      while [ -e "$dest" ]; do dest="$dest-$$"; done
      mv "$BACKUP_ROOT/$id" "$dest" || die 1 "移入 trash 失败: $id"
      drop_dangling_last_good "$id"
    done
  fi

  local del_csv kept_count
  del_csv="$(IFS=,; printf '%s' "${del_ids[*]}")"
  kept_count=${#kept_ids[@]}
  if [ "$JSON" = 1 ]; then
    python3 - "$del_csv" "$kept_count" "$reclaimed" <<'PY'
import json, sys
deleted = [x for x in sys.argv[1].split(',') if x]
print(json.dumps({"ok": True, "deleted": deleted, "kept": int(sys.argv[2]),
                  "reclaimedBytes": int(sys.argv[3])}, ensure_ascii=False))
PY
  else
    if [ "${#del_ids[@]}" -eq 0 ]; then
      say "没有需要裁剪的备份（保留 $kept_count 份）"
    else
      say "已裁剪 ${#del_ids[@]} 份（移入 $TRASH_DIR），保留 $kept_count 份"
      local one
      for one in "${del_ids[@]}"; do say "  - $one"; done
    fi
  fi
}

# ── restore ─────────────────────────────────────────────────────────────────
# 注意：--delete 只在「单个被保护的顶层项」范围内使用。整棵 $DSH_HOME 上跑
# rsync --delete 会把 attachments/rea-engines 这些不在 tree 里的东西删掉。
cmd_restore() {
  local id="" mode="dry" saw_yes=0 saw_dry=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --dry-run) saw_dry=1; mode="dry"; shift ;;
      --yes) saw_yes=1; mode="yes"; shift ;;
      --json) shift ;;
      -*) die 2 "未知参数: $1" ;;
      *) [ -z "$id" ] || die 2 "多余参数: $1"; id="$1"; shift ;;
    esac
  done
  if [ "$saw_yes" = 1 ] && [ "$saw_dry" = 1 ]; then
    die 2 "--dry-run 与 --yes 不能同时用"
  fi
  [ -n "$id" ] || die 2 "restore 需要 <id>"
  is_valid_id "$id" || die 2 "非法 id: $id"
  [ -d "$BACKUP_ROOT/$id" ] || die 3 "备份不存在: $id"

  # 先把关：verify 不过就不许动任何东西。
  verify_impl "$id" "$([ "$mode" = "yes" ] && echo 1 || echo 0)"
  local vrc=$?
  if [ "$vrc" -ne 0 ]; then
    [ "$vrc" -eq 3 ] && die 3 "$VERIFY_MSG"
    die 1 "校验失败，拒绝恢复：$VERIFY_MSG"
  fi

  local tree="$BACKUP_ROOT/$id/tree"
  local name t c

  if [ "$mode" = "dry" ]; then
    local -a item_rows=()
    local total_add=0 total_chg=0 total_del=0 add chg dele counts
    for name in "${INCLUDE_ORDER[@]}"; do
      t="$tree/$name"; c="$DSH_HOME/$name"
      add=0; chg=0; dele=0
      if [ -d "$t" ]; then
        counts="$(rsync -an --delete --out-format='%i' "$t/" "$c/" 2>/dev/null | awk '
          /^\*deleting/ { d++; next }
          /^>f/ { if ($0 ~ /^>f\+\+\+\+\+\+\+\+\+/) a++; else ch++; next }
          END { printf "%d %d %d", a + 0, ch + 0, d + 0 }')"
        read -r add chg dele <<<"${counts:-0 0 0}"
      elif [ -f "$t" ] || [ -L "$t" ]; then
        counts="$(rsync -an --out-format='%i' "$t" "$DSH_HOME/" 2>/dev/null | awk '
          /^>f/ { if ($0 ~ /^>f\+\+\+\+\+\+\+\+\+/) a++; else ch++; next }
          END { printf "%d %d", a + 0, ch + 0 }')"
        read -r add chg <<<"${counts:-0 0}"
        dele=0
      elif [ -e "$c" ]; then
        dele=1
      else
        continue
      fi
      [ $((add + chg + dele)) -eq 0 ] && continue
      item_rows+=("$name:$add:$chg:$dele")
      total_add=$((total_add + add)); total_chg=$((total_chg + chg)); total_del=$((total_del + dele))
    done

    if [ "$JSON" = 1 ]; then
      local rows_csv=""
      local row
      for row in "${item_rows[@]}"; do rows_csv="${rows_csv:+$rows_csv,}$row"; done
      python3 - "$id" "$rows_csv" "$total_add" "$total_chg" "$total_del" <<'PY'
import json, sys
items = []
for spec in sys.argv[2].split(','):
    if not spec:
        continue
    name, a, c, d = spec.split(':')
    items.append({"item": name, "added": int(a), "changed": int(c), "deleted": int(d)})
print(json.dumps({"ok": True, "dryRun": True, "id": sys.argv[1], "items": items,
                  "added": int(sys.argv[3]), "changed": int(sys.argv[4]),
                  "deleted": int(sys.argv[5])}, ensure_ascii=False))
PY
    else
      say "恢复预演 $id（不会写任何文件）"
      if [ "${#item_rows[@]}" -eq 0 ]; then
        say "  目标已经和这份备份一致"
      else
        local row2
        for row2 in "${item_rows[@]}"; do
          IFS=':' read -r name add chg dele <<<"$row2"
          say "  $name: 新增 $add，改动 $chg，删除 $dele"
        done
        say "合计：新增 $total_add，改动 $total_chg，删除 $total_del"
        say "加 --yes 才会真的恢复；动手前当前内容会移到 $DSH_HOME/guard/pre-restore-<时间戳>/"
      fi
    fi
    return 0
  fi

  # --yes：真的动手。
  local stamp pre
  stamp="$(date '+%Y%m%d-%H%M%S')"
  pre="$DSH_HOME/guard/pre-restore-$stamp"
  local k=1
  while [ -e "$pre" ]; do k=$((k + 1)); pre="$DSH_HOME/guard/pre-restore-$stamp-$k"; done
  log "restore: id=$id pre-restore=$pre"
  mkdir -p "$pre" || die 1 "无法创建 pre-restore 目录: $pre"
  chmod 700 "$pre" 2>/dev/null || true

  # 先把当前内容整体挪走——这既是回退点，也让后面的 rsync 没有「旧文件」可留。
  for name in "${INCLUDE_ORDER[@]}"; do
    [ -e "$DSH_HOME/$name" ] || continue
    mv "$DSH_HOME/$name" "$pre/$name" || die 1 "移动到 pre-restore 失败: $name"
  done

  local -a restored=()
  for name in "${INCLUDE_ORDER[@]}"; do
    t="$tree/$name"; c="$DSH_HOME/$name"
    if [ -d "$t" ]; then
      mkdir -p "$c" || die 1 "无法创建目标目录: $c"
      rsync -a --delete "$t/" "$c/" || die 1 "恢复 $name 失败"
      restored+=("$name")
    elif [ -f "$t" ] || [ -L "$t" ]; then
      rsync -a "$t" "$DSH_HOME/" || die 1 "恢复 $name 失败"
      restored+=("$name")
    fi
  done

  log "restore: done id=$id items=${restored[*]:-none}"
  if [ "$JSON" = 1 ]; then
    local restored_csv
    restored_csv="$(IFS=,; printf '%s' "${restored[*]}")"
    python3 - "$id" "$pre" "$restored_csv" <<'PY'
import json, sys
print(json.dumps({"ok": True, "restored": sys.argv[1], "preRestore": sys.argv[2],
                  "items": [x for x in sys.argv[3].split(',') if x]}, ensure_ascii=False))
PY
  else
    say "已从 $id 恢复：${restored[*]:-（无可恢复项）}"
    say "恢复前的当前内容在 $pre"
  fi
}

# ── auto ────────────────────────────────────────────────────────────────────
# 先比指纹（没变化就什么都不写），再比间隔（太频繁同样什么都不写）。
cmd_auto() {
  local force=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --force) force=1; shift ;;
      --json) shift ;;
      *) die 2 "未知参数: $1" ;;
    esac
  done
  [ -d "$DSH_HOME" ] || die 3 "DSH_HOME 不存在: $DSH_HOME"
  collect_included
  if [ "${#INCLUDED[@]}" -eq 0 ]; then
    die 1 "DSH_HOME 里没有可备份的内容: $DSH_HOME"
  fi

  local prev
  prev="$(latest_id)"
  if [ -z "$prev" ]; then
    cmd_create --reason auto
    return $?
  fi

  local cur cur_prev
  cur="$(hash_items "$DSH_HOME" "${INCLUDED[@]}")"
  cur_prev="$(manifest_get "$prev" treeSha256)"
  if [ -n "$cur_prev" ] && [ "$cur_prev" = "$cur" ]; then
    if [ "$JSON" = 1 ]; then
      printf '%s\n' '{"ok":true,"skipped":"no-change"}'
    else
      say "没有变化，跳过（上一张 $prev）"
    fi
    return 0
  fi

  local min_s age created_s now_s
  min_s="$(awk -v h="$MIN_HOURS" 'BEGIN {
    if (h !~ /^[0-9]+(\.[0-9]+)?$/) exit 1
    printf "%d", h * 3600
  }')" || die 2 "DSH_BACKUP_MIN_HOURS 不是非负数: $MIN_HOURS"
  local prev_created=""
  prev_created="$(manifest_get "$prev" createdAt)"
  if [ -n "$prev_created" ]; then
    created_s="$(date -d "$prev_created" +%s 2>/dev/null || echo 0)"
  else
    created_s=0
  fi
  now_s="$(date +%s)"
  age=$((now_s - created_s))
  [ "$age" -lt 0 ] && age=0
  if [ "$force" != 1 ] && [ "$created_s" -gt 0 ] && [ "$age" -lt "$min_s" ]; then
    if [ "$JSON" = 1 ]; then
      printf '%s\n' '{"ok":true,"skipped":"too-soon"}'
    else
      say "距上一张 $prev 只过了 $((age / 60)) 分钟（下限 $MIN_HOURS 小时），跳过"
    fi
    return 0
  fi

  cmd_create --reason auto
}

# ── 入口 ────────────────────────────────────────────────────────────────────
cmd="${1:-}"
[ -n "$cmd" ] || { usage; exit 2; }
shift

case "$cmd" in
  create)  cmd_create "$@" ;;
  config)  cmd_config "$@" ;;
  reveal)  cmd_reveal "$@" ;;
  list)    cmd_list "$@" ;;
  show)    cmd_show "$@" ;;
  delete)  cmd_delete "$@" ;;
  restore) cmd_restore "$@" ;;
  prune)   cmd_prune "$@" ;;
  verify)  cmd_verify "$@" ;;
  auto)    cmd_auto "$@" ;;
  -h|--help) usage; exit 0 ;;
  *) die 2 "未知命令: $cmd" ;;
esac
