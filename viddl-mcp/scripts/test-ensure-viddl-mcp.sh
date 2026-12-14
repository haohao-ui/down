#!/usr/bin/env bash
# ensure-viddl-mcp.sh 的离线测试：用临时 HOME、伪造的二进制与本地 file:// 发布源，不访问网络。
# 用法：bash plugin/scripts/test-ensure-viddl-mcp.sh
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENSURE="$HERE/ensure-viddl-mcp.sh"
EXPECTED="0.1.5"

ROOT="$(mktemp -d)"
trap 'rm -rf "$ROOT"' EXIT

PASS=0
FAIL=0
ok() { echo "PASS  $1"; PASS=$((PASS + 1)); }
ko() { echo "FAIL  $1: $2"; FAIL=$((FAIL + 1)); }

# 伪造二进制：--version 输出 "viddl-mcp <ver>"；ver 为 none 时模拟不支持 --version 的老版本
make_fake() {
  local path="$1" ver="$2"
  mkdir -p "$(dirname "$path")"
  if [ "$ver" = none ]; then
    printf '#!/bin/sh\necho "error: unexpected argument" >&2\nexit 2\n' >"$path"
  else
    # shellcheck disable=SC2016
    printf '#!/bin/sh\nif [ "$1" = "--version" ]; then echo "viddl-mcp %s"; exit 0; fi\nexit 0\n' "$ver" >"$path"
  fi
  chmod +x "$path"
}

ASSET="$(VIDDL_PLUGIN_JSON=/nonexistent bash -c 'source "$1"; asset_name' _ "$ENSURE")"

# 本地发布源：$REL/viddl-mcp-v0.1.5/<asset>{,.sha256}，与 release.yml 产物格式一致
REL="$ROOT/release"
build_release() {
  local stage="$ROOT/stage" dir="$REL/viddl-mcp-v$EXPECTED"
  rm -rf "$stage" "$REL"
  mkdir -p "$stage" "$dir"
  make_fake "$stage/viddl-mcp" "$EXPECTED"
  echo readme >"$stage/README.md"
  (cd "$stage" && tar -czf "$dir/$ASSET" ./*)
  (
    cd "$dir"
    if command -v sha256sum >/dev/null 2>&1; then sha256sum "$ASSET"; else shasum -a 256 "$ASSET"; fi >"$ASSET.sha256"
  )
}
build_release

PLUGIN_JSON="$ROOT/plugin.json"
printf '{\n  "name": "viddl",\n  "version": "%s",\n  "author": { "name": "x" }\n}\n' "$EXPECTED" >"$PLUGIN_JSON"

SYS_PATH="/usr/bin:/bin:/usr/sbin:/sbin"
BASE=""
EXTRA_ENV=""

# 每个用例一个全新沙箱；输出写入 $OUT/$ERR，退出码写入 $RC
new_case() {
  CASE="$ROOT/case-$1"
  mkdir -p "$CASE/home" "$CASE/pathbin"
  LOCAL="$CASE/home/.viddl-mcp/bin/viddl-mcp"
  OUT="$CASE/stdout"
  ERR="$CASE/stderr"
}
run_ensure() {
  local extra=()
  [ -n "$EXTRA_ENV" ] && extra=("$EXTRA_ENV")
  RC=0
  env -i HOME="$CASE/home" PATH="$CASE/pathbin:$SYS_PATH" \
    VIDDL_PLUGIN_JSON="$PLUGIN_JSON" \
    VIDDL_MCP_DOWNLOAD_BASE="${BASE:-file://$REL}" \
    ${extra[@]+"${extra[@]}"} \
    bash "$ENSURE" "$@" >"$OUT" 2>"$ERR" || RC=$?
}
# shellcheck disable=SC2012 # 路径由测试自身生成；ls -i 在 macOS/Linux 上通用（stat 参数不通用）
inode() { ls -i "$1" | awk '{print $1}'; }
ver_of() { "$1" --version 2>/dev/null | awk '{print $NF}'; }
check_out() { # name expected_path expected_version
  local got lines
  got="$(cat "$OUT")"
  lines="$(wc -l <"$OUT" | tr -d ' ')"
  if [ "$RC" != 0 ]; then ko "$1" "退出码 $RC; stderr: $(cat "$ERR")"; return 1; fi
  if [ "$lines" != 1 ] || [ "$got" != "$2" ]; then ko "$1" "stdout=[$got] 期望 [$2]"; return 1; fi
  if [ "$(ver_of "$got")" != "$3" ]; then ko "$1" "版本 $(ver_of "$got") 期望 $3"; return 1; fi
  return 0
}

# a. 无二进制 -> 安装插件版本
new_case a
run_ensure
check_out "a 无二进制" "$LOCAL" "$EXPECTED" && ok "a 无二进制 -> 安装 0.1.5"

# b. 旧版本 -> 升级
new_case b; make_fake "$LOCAL" 0.1.3
run_ensure
check_out "b 旧版本" "$LOCAL" "$EXPECTED" && ok "b 0.1.3 -> 0.1.5 自动升级"

# c. 不支持 --version 的老二进制 -> 视为过期并升级
new_case c; make_fake "$LOCAL" none
run_ensure
check_out "c 无 --version" "$LOCAL" "$EXPECTED" && ok "c 不支持 --version 视为过期并升级"

# d. 同版本 -> 不下载、不替换（下载源指向不存在目录以证明未下载）
new_case d; make_fake "$LOCAL" "$EXPECTED"; before="$(inode "$LOCAL")"
BASE="file://$ROOT/nonexistent"
run_ensure
if check_out "d 同版本" "$LOCAL" "$EXPECTED"; then
  if [ "$(inode "$LOCAL")" = "$before" ] && [ ! -s "$ERR" ]; then ok "d 同版本不下载不替换"
  else ko "d 同版本" "文件被替换或有输出: $(cat "$ERR")"; fi
fi
BASE=""

# e. 无网络 -> 回退旧二进制，退出码 0，stderr 有日志
new_case e; make_fake "$LOCAL" 0.1.3; before="$(inode "$LOCAL")"
BASE="file://$ROOT/nonexistent"
run_ensure
if check_out "e 无网络" "$LOCAL" 0.1.3; then
  if [ "$(inode "$LOCAL")" = "$before" ] && grep -q "继续使用旧版本" "$ERR"; then ok "e 无网络回退旧版本并记录 stderr"
  else ko "e 无网络" "旧文件被动过或缺少日志: $(cat "$ERR")"; fi
fi
BASE=""

# f. VIDDL_MCP_BIN 指向旧二进制 -> 原样返回，不升级
new_case f; make_fake "$CASE/custom/viddl-mcp" 0.1.0
EXTRA_ENV="VIDDL_MCP_BIN=$CASE/custom/viddl-mcp"
run_ensure
if check_out "f VIDDL_MCP_BIN" "$CASE/custom/viddl-mcp" 0.1.0; then
  if [ ! -e "$LOCAL" ]; then ok "f VIDDL_MCP_BIN 不自动升级"; else ko "f VIDDL_MCP_BIN" "意外安装了 $LOCAL"; fi
fi
EXTRA_ENV=""

# g. 校验失败 -> 保留旧二进制，不留临时文件
new_case g; make_fake "$LOCAL" 0.1.3; before="$(inode "$LOCAL")"
BAD="$ROOT/badrel"; rm -rf "$BAD"; cp -R "$REL" "$BAD"
echo "0000000000000000000000000000000000000000000000000000000000000000  $ASSET" >"$BAD/viddl-mcp-v$EXPECTED/$ASSET.sha256"
BASE="file://$BAD"
run_ensure
if check_out "g 校验失败" "$LOCAL" 0.1.3; then
  if [ "$(inode "$LOCAL")" = "$before" ] && grep -q "SHA-256 校验失败" "$ERR"; then
    if ls "$CASE/home/.viddl-mcp/bin"/.viddl-mcp.* >/dev/null 2>&1; then ko "g 校验失败" "残留临时文件"
    else ok "g 校验失败保留旧版本"; fi
  else ko "g 校验失败" "$(cat "$ERR")"; fi
fi
BASE=""

# h. 只有 PATH 上的旧二进制 -> 安装到 LOCAL_BIN，PATH 上的不动
new_case h; make_fake "$CASE/pathbin/viddl-mcp" 0.1.3
run_ensure
if check_out "h PATH 旧版本" "$LOCAL" "$EXPECTED"; then
  if [ "$(ver_of "$CASE/pathbin/viddl-mcp")" = 0.1.3 ]; then ok "h PATH 上旧版本 -> 安装到 ~/.viddl-mcp/bin，PATH 上的不动"
  else ko "h PATH 旧版本" "PATH 上的二进制被改动"; fi
fi

# i. hook 模式：升级后 stdout 只有一行提示
new_case i; make_fake "$LOCAL" 0.1.3
run_ensure --hook
if [ "$RC" = 0 ] && grep -q "已自动升级到 $EXPECTED" "$OUT" && [ "$(wc -l <"$OUT" | tr -d ' ')" = 1 ]; then ok "i hook 模式输出升级提示"
else ko "i hook 模式" "rc=$RC stdout=$(cat "$OUT")"; fi

# j. plugin.json 缺失 -> 跳过版本检查（行为同旧版）
new_case j; make_fake "$LOCAL" 0.1.3
RC=0
env -i HOME="$CASE/home" PATH="$CASE/pathbin:$SYS_PATH" VIDDL_PLUGIN_JSON="$ROOT/missing.json" \
  VIDDL_MCP_DOWNLOAD_BASE="file://$ROOT/nonexistent" bash "$ENSURE" >"$OUT" 2>"$ERR" || RC=$?
check_out "j 无 plugin.json" "$LOCAL" 0.1.3 && ok "j plugin.json 缺失时不检查版本"

# k. 并发：两个进程同时升级，锁串行化后都拿到新版本
new_case k; make_fake "$LOCAL" 0.1.3
RC=0
for n in 1 2; do
  env -i HOME="$CASE/home" PATH="$CASE/pathbin:$SYS_PATH" VIDDL_PLUGIN_JSON="$PLUGIN_JSON" \
    VIDDL_MCP_DOWNLOAD_BASE="file://$REL" bash "$ENSURE" >"$CASE/out$n" 2>"$CASE/err$n" &
done
wait || RC=$?
if [ "$RC" = 0 ] && [ "$(cat "$CASE/out1")" = "$LOCAL" ] && [ "$(cat "$CASE/out2")" = "$LOCAL" ] \
  && [ "$(ver_of "$LOCAL")" = "$EXPECTED" ] && [ ! -e "$CASE/home/.viddl-mcp/bin.lock" ]; then ok "k 并发升级经目录锁串行化"
else ko "k 并发" "rc=$RC $(cat "$CASE/err1" "$CASE/err2")"; fi

# l. version_lt 单元测试
# shellcheck source=plugin/scripts/ensure-viddl-mcp.sh
lt() { (export VIDDL_PLUGIN_JSON=/nonexistent && source "$ENSURE" && version_lt "$1" "$2"); }
l_fail=""
lt 0.1.3 0.1.5 || l_fail+=" 0.1.3<0.1.5"
lt 0.1.10 0.1.9 && l_fail+=" 0.1.10!<0.1.9"
lt 0.1.9 0.1.10 || l_fail+=" 0.1.9<0.1.10"
lt 1.0 1.0.1 || l_fail+=" 1.0<1.0.1"
lt 1.0.0 1.0 && l_fail+=" 1.0.0!<1.0"
lt 0.1.5 0.1.5 && l_fail+=" 0.1.5!<0.1.5"
lt 0.2.0-beta 0.2.0 && l_fail+=" 0.2.0-beta==0.2.0"
lt v0.1.4 0.1.5 || l_fail+=" v0.1.4<0.1.5"
lt 0.0.0 0.1.5 || l_fail+=" 0.0.0<0.1.5"
lt 0.1.08 0.1.9 || l_fail+=" 0.1.08<0.1.9"
lt 0.2.0 0.1.99 && l_fail+=" 0.2.0!<0.1.99"
if [ -z "$l_fail" ]; then ok "l version_lt 单元测试"; else ko "l version_lt" "$l_fail"; fi

echo "---- $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
