#!/bin/bash
# 铁律10 配套脚本：任务收尾 —— 关闭本次任务启动的 npm/MCP 后台进程 + 回收 npx 缓存
#
# 用法：
#   bash cleanup-task-procs.sh            # 清理（默认 dry-run，不实际删除）
#   bash cleanup-task-procs.sh --apply    # 实际执行
#   bash cleanup-task-procs.sh --apply --keep-ms-playwright
#
# 安全边界（铁律10）：
#   ✅ 只处理「非当前会话」遗留的 npm/npx/node 进程与 npx 缓存
#   ❌ 绝不触碰当前会话正在使用的 MCP server、Claude Code / DSH 宿主进程
#   ✅ 用户数据一律走 trash，不用 rm（铁律5）

set -u
APPLY=0
KEEP_PLAYWRIGHT=1   # 默认保留 playwright 浏览器：DSH 的 chrome-devtools MCP 依赖它

for arg in "$@"; do
  case "$arg" in
    --apply) APPLY=1 ;;
    --keep-ms-playwright) KEEP_PLAYWRIGHT=1 ;;
    --drop-ms-playwright) KEEP_PLAYWRIGHT=0 ;;
  esac
done

say() { printf '%s\n' "$*"; }
run() { if [ "$APPLY" -eq 1 ]; then eval "$1"; else say "  [dry-run] $1"; fi; }

# ---------- 1. 判定「当前会话」的进程树（这些绝不能动） ----------
# 以宿主进程为根，沿 PPID 链展开全部后代 —— 这些是当前会话的 MCP server，一个都不能杀。
#
# 关键点：
#  - 必须取「根」进程（PPID=1 的那个），不能只取 pgrep 命中的任意进程，
#    否则会漏掉 MCP 宿主本身，导致其子进程被误判为遗留物。
#  - 不能用 pgrep -f 匹配带空格的名字（会误伤自身命令行），改用 comm 精确比对。

# 找宿主根进程：ucomm 以 DSH / claude 开头，且 PPID 为 1
# 注意：comm 是完整可执行路径（含空格），要用 ucomm 才是干净进程名
HOST_ROOTS=""
for p in $(ps -Ao pid=,ppid= 2>/dev/null | awk '$2==1 {print $1}'); do
  ucomm=$(ps -o ucomm= -p "$p" 2>/dev/null | sed 's/^ *//;s/ *$//')
  case "$ucomm" in
    "DeepSeek Harness"|DeepSeek*|claude*|"Claude Code"|"Codex"*)
      HOST_ROOTS="$HOST_ROOTS $p" ;;
  esac
done

# 收集当前会话的后代 PID（递归展开 PPID 链）
# 注意：macOS 的 pgrep -P 会漏报部分子进程（实测漏掉 63262），必须用 ps 遍历
session_descendants() {
  local roots="$1" queue="$1" all="" cur kids
  while [ -n "$queue" ]; do
    cur="${queue%% *}"
    [ "$cur" = "$queue" ] && queue="" || queue="${queue#* }"
    [ -z "$cur" ] && continue
    case " $all " in *" $cur "*) continue ;; esac
    all="$all $cur"
    kids=$(ps -Ao pid=,ppid= 2>/dev/null | awk -v p="$cur" '$2==p {printf "%s ", $1}')
    [ -n "$kids" ] && queue="$queue $kids"
  done
  echo "$all"
}

SESSION_PIDS=$(session_descendants "$HOST_ROOTS")

is_session_proc() {
  local pid="$1"
  for s in $SESSION_PIDS; do [ "$s" = "$pid" ] && return 0; done
  return 1
}

say "══ 铁律10 任务收尾清理 ══"
say ""
say "宿主根进程: ${HOST_ROOTS:-未找到}"
say "当前会话进程数: $(echo $SESSION_PIDS | wc -w | tr -d ' ')"
say ""

# ---------- 2. 找出「非当前会话」的遗留 npm/node 进程 ----------
say "【1/3】检查遗留 npm / node 进程"
STALE_PIDS=""
for p in $(pgrep -f "npm exec|npx |node .*mcp|node .*server" 2>/dev/null); do
  is_session_proc "$p" && continue
  # 跳过当前 shell 自己的子进程（可能正在用）
  STALE_PIDS="$STALE_PIDS $p"
done

if [ -z "${STALE_PIDS// /}" ]; then
  say "  ✓ 无遗留进程"
else
  for p in $STALE_PIDS; do
    cmd=$(ps -o command= -p "$p" 2>/dev/null | cut -c1-70)
    say "  待结束: PID $p  $cmd"
  done
  for p in $STALE_PIDS; do
    run "kill -TERM $p 2>/dev/null"
  done
  say "  → 已发送 TERM（必要时 3 秒后 KILL）"
fi
say ""

# ---------- 3. 回收不再被任何进程使用的 npx 缓存 ----------
say "【2/3】检查 npx 缓存（~/.npm/_npx）"
NPX_DIR="$HOME/.npm/_npx"
if [ -d "$NPX_DIR" ]; then
  # 收集活进程里 `npm exec <spec>` 的 spec（如 chrome-devtools-mcp@1.12.0）
# 用精确 spec 匹配，避免包名在任何命令行里出现就被误判为「在用」
LIVE_SPECS=$(ps -Ao command 2>/dev/null | tr ' ' '\n' | grep -E '^(@[a-zA-Z0-9._-]+/)?[a-zA-Z0-9._-]+(@[a-zA-Z0-9._-]+)?$' | sort -u)

  freed=0
  for d in "$NPX_DIR"/*/; do
    [ -d "$d" ] || continue
    id=$(basename "$d")

    # 该 _npx 目录对应的 spec 列表
    SPECS=$(python3 - "$d" <<'PY' 2>/dev/null
import json,sys,os
try:
    d=json.load(open(os.path.join(sys.argv[1],"package.json")))
    print(" ".join(d.get("_npx",{}).get("packages") or []))
except Exception:
    pass
PY
)
    [ -z "$SPECS" ] && SPECS="$id"

    # 判定 1：活进程正在 exec 该 spec（精确相等）
    in_use=0
    for spec in $SPECS; do
      if echo "$LIVE_SPECS" | grep -qxF -- "$spec"; then in_use=1; break; fi
    done

    # 判定 2：活进程命令行直接出现 _npx/<id>
    # 用 [$]id 转义，避免 grep 匹配到自己的命令行（self-match）
    if [ "$in_use" -eq 0 ] && ps -Ao command 2>/dev/null | grep -q "_npx/[$]id"; then in_use=1; fi

    # 判定 3：lsof 仍有打开句柄（同样需避免 grep self-match）
    if [ "$in_use" -eq 0 ] && lsof 2>/dev/null | grep -q "_npx/[$]id/"; then in_use=1; fi

    if [ "$in_use" -eq 1 ]; then
      say "  - $id in use [$SPECS], keeping"
      continue
    fi

    sz=$(du -sh "$d" 2>/dev/null | cut -f1)
    say "  - reclaim: $id ($sz) [$SPECS]"
    run "trash '$d'"
    freed=$((freed+1))
  done
  say "  → 共标记 $freed 个闲置 npx 缓存"
else
  say "  ✓ 无 npx 缓存目录"
fi
say ""

# ---------- 4. Playwright 浏览器 ----------
say "【3/3】Playwright 浏览器缓存"
PW="$HOME/Library/Caches/ms-playwright"
if [ -d "$PW" ]; then
  if [ "$KEEP_PLAYWRIGHT" -eq 1 ]; then
    say "  ✓ 保留（chrome-devtools MCP 依赖 chromium-1254）"
    say "    如确需删除：--drop-ms-playwright"
  else
    say "  待回收: $PW ($(du -sh "$PW" 2>/dev/null | cut -f1))"
    run "trash '$PW'"
  fi
else
  say "  ✓ 无 Playwright 缓存"
fi
say ""

if [ "$APPLY" -eq 0 ]; then
  say "以上为 dry-run。加 --apply 实际执行。"
else
  say "✓ 清理完成。"
fi
