#!/usr/bin/env bash
# 确保 viddl-mcp 二进制可用：已安装则输出路径，未安装则从 GitHub Releases 下载到 ~/.viddl-mcp/bin。
# 若 ~/.viddl-mcp/bin 下（或 PATH 上）的二进制版本低于插件版本（plugin.json 的 version），自动升级到同版本。
# 所有日志写 stderr，stdout 只输出二进制路径（--hook 模式下输出给 Claude 的提示）。
# 用法：ensure-viddl-mcp.sh [--hook]
#
# 环境变量：
#   VIDDL_MCP_BIN            指定二进制路径，原样使用，永不自动升级
#   VIDDL_MCP_VERSION        首次安装时固定版本（如 v0.1.3）
#   VIDDL_MCP_HOME           安装根目录，默认 ~/.viddl-mcp
#   VIDDL_PLUGIN_JSON        插件清单路径（测试用），默认 ../.claude-plugin/plugin.json
#   VIDDL_MCP_DOWNLOAD_BASE  下载源（测试用），默认 GitHub Releases
set -euo pipefail

REPO="haohao-ui/down"
INSTALL_DIR="${VIDDL_MCP_HOME:-$HOME/.viddl-mcp}/bin"
LOCAL_BIN="$INSTALL_DIR/viddl-mcp"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN_JSON="${VIDDL_PLUGIN_JSON:-$SCRIPT_DIR/../.claude-plugin/plugin.json}"
DOWNLOAD_BASE="${VIDDL_MCP_DOWNLOAD_BASE:-https://github.com/$REPO/releases/download}"

log() { echo "[viddl] $*" >&2; }

find_bin() {
  if [ -n "${VIDDL_MCP_BIN:-}" ] && [ -x "$VIDDL_MCP_BIN" ]; then
    echo "$VIDDL_MCP_BIN"
  elif [ -x "$LOCAL_BIN" ]; then
    echo "$LOCAL_BIN"
  elif command -v viddl-mcp >/dev/null 2>&1; then
    command -v viddl-mcp
  else
    return 1
  fi
}

# 规范化版本号：去掉前缀 v 与 -prerelease/+build 后缀；非 X.Y.Z 形式返回失败
normalize_version() {
  local v="${1#v}"
  v="${v%%[-+]*}"
  [[ "$v" =~ ^[0-9]+(\.[0-9]+)*$ ]] || return 1
  echo "$v"
}

# 纯 bash 比较：A < B 返回 0。逐段按数字比较，缺失段视为 0（兼容 bash 3.2）
version_lt() {
  local a b i x y n
  a="$(normalize_version "$1")" || a="0"
  b="$(normalize_version "$2")" || b="0"
  local -a pa pb
  IFS=. read -r -a pa <<<"$a"
  IFS=. read -r -a pb <<<"$b"
  n=${#pa[@]}
  [ "${#pb[@]}" -gt "$n" ] && n=${#pb[@]}
  for ((i = 0; i < n; i++)); do
    x=$((10#${pa[i]:-0}))
    y=$((10#${pb[i]:-0}))
    [ "$x" -lt "$y" ] && return 0
    [ "$x" -gt "$y" ] && return 1
  done
  return 1
}

# 插件期望的二进制版本：取 plugin.json 顶层 version 字段；读不到则返回失败（跳过版本检查）
expected_version() {
  local v
  [ -r "$PLUGIN_JSON" ] || return 1
  v="$(sed -n 's/^[[:space:]]*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$PLUGIN_JSON" | head -n 1)"
  normalize_version "$v"
}

# 已装二进制的版本（输出形如 "viddl-mcp 0.1.5"）；不支持 --version 的老版本视为 0.0.0
bin_version() {
  local out v
  out="$("$1" --version </dev/null 2>/dev/null)" || out=""
  out="${out%%$'\n'*}"
  v="${out##*[[:space:]]}"
  normalize_version "$v" || echo "0.0.0"
}

EXPECTED="$(expected_version || true)"

needs_upgrade() {
  [ -n "$EXPECTED" ] && version_lt "$(bin_version "$1")" "$EXPECTED"
}

asset_name() {
  case "$(uname -s)/$(uname -m)" in
    Linux/x86_64) echo "viddl-mcp-linux-x86_64.tar.gz" ;;
    Darwin/arm64) echo "viddl-mcp-macos-aarch64.tar.gz" ;;
    Darwin/x86_64) echo "viddl-mcp-macos-x86_64.tar.gz" ;;
    *) return 1 ;;
  esac
}

# 发布仓库存放多个项目，tag 以项目名为前缀：viddl-mcp-vX.Y.Z 为固定版本，viddl-mcp-latest 始终指向最新版
download_asset() {
  local asset="$1" version="$2" dir="$3" tag base proto='=https'
  if [ -n "$version" ]; then tag="viddl-mcp-v${version#v}"; else tag="viddl-mcp-latest"; fi
  base="$DOWNLOAD_BASE/$tag/$asset"
  # 仅在显式覆盖下载源（测试）时放开 file 协议，默认只允许 https
  [ -n "${VIDDL_MCP_DOWNLOAD_BASE:-}" ] && proto='=https,file'
  local curl_opts=(--proto "$proto" --tlsv1.2 --retry 3 --connect-timeout 15 --max-time 600 -fsSL)
  curl "${curl_opts[@]}" "$base" -o "$dir/$asset" || return 1
  # 供应链完整性：必须同时下载并校验 .sha256，失败即中止。
  curl "${curl_opts[@]}" "$base.sha256" -o "$dir/$asset.sha256" || {
    log "无法下载校验文件: $base.sha256"
    return 1
  }
  [ -s "$dir/$asset.sha256" ] || {
    log "校验文件为空: $base.sha256"
    return 1
  }
  (
    cd "$dir"
    if command -v sha256sum >/dev/null 2>&1; then
      sha256sum -c "$asset.sha256"
    elif command -v shasum >/dev/null 2>&1; then
      shasum -a 256 -c "$asset.sha256"
    else
      log "未找到 sha256sum/shasum，无法校验下载完整性"
      exit 1
    fi
  ) >&2 || {
    log "SHA-256 校验失败: $asset"
    return 1
  }
}

# 下载并原子替换 $LOCAL_BIN：先写入同目录临时文件，再 mv 覆盖，避免留下半截二进制
install_bin() {
  local version="$1" asset tmp staged=""
  if ! asset="$(asset_name)"; then
    log "暂不支持的平台: $(uname -s)/$(uname -m)，请从源码编译: cargo build --release"
    return 1
  fi

  tmp="$(mktemp -d)"
  log "正在下载 viddl-mcp ${version:-latest} ($asset) ..."
  if download_asset "$asset" "$version" "$tmp" \
    && tar -xzf "$tmp/$asset" -C "$tmp" \
    && [ -f "$tmp/viddl-mcp" ] \
    && mkdir -p "$INSTALL_DIR" \
    && staged="$(mktemp "$INSTALL_DIR/.viddl-mcp.XXXXXX")" \
    && cp "$tmp/viddl-mcp" "$staged" \
    && chmod 755 "$staged" \
    && mv -f "$staged" "$LOCAL_BIN"; then
    rm -rf "$tmp"
    log "已安装到 $LOCAL_BIN"
  else
    rm -rf "$tmp"
    if [ -n "$staged" ]; then rm -f "$staged"; fi
    log "下载或解压失败: ${version:-latest}/$asset"
    return 1
  fi
}

# hook 与 MCP 启动可能同时触发安装，用目录锁串行化
LOCK_DIR="$INSTALL_DIR.lock"
with_lock() {
  local waited=0 rc=0
  mkdir -p "$(dirname "$LOCK_DIR")"
  until mkdir "$LOCK_DIR" 2>/dev/null; do
    sleep 1
    waited=$((waited + 1))
    # 超时视为残留锁
    if [ "$waited" -ge 120 ]; then rm -rf "$LOCK_DIR"; fi
  done
  trap 'rm -rf "$LOCK_DIR"' EXIT
  "$@" || rc=$?
  rm -rf "$LOCK_DIR"
  trap - EXIT
  return "$rc"
}

ensure() {
  find_bin >/dev/null 2>&1 || install_bin "${VIDDL_MCP_VERSION:-$EXPECTED}"
}

# 持锁后复查：其他进程可能已完成升级
upgrade() {
  if [ -x "$LOCAL_BIN" ] && ! needs_upgrade "$LOCAL_BIN"; then
    return 0
  fi
  install_bin "$EXPECTED"
}

main() {
  local hook_mode=0 action=none bin old
  [ "${1:-}" = "--hook" ] && hook_mode=1

  if [ -n "${VIDDL_MCP_BIN:-}" ] && [ -x "$VIDDL_MCP_BIN" ]; then
    # 显式指定的二进制由用户自行管理，不自动升级
    bin="$VIDDL_MCP_BIN"
  elif bin="$(find_bin)"; then
    if needs_upgrade "$bin"; then
      old="$bin"
      log "检测到 viddl-mcp $(bin_version "$old") ($old) 低于插件版本 $EXPECTED，正在自动升级 ..."
      if with_lock upgrade; then
        bin="$LOCAL_BIN"
        action=upgraded
      else
        log "自动升级失败，继续使用旧版本: $old"
        bin="$old"
      fi
    fi
  else
    with_lock ensure || {
      if [ "$hook_mode" = 1 ]; then
        echo "viddl-mcp 未安装且自动安装失败，请手动运行: curl -fsSL https://raw.githubusercontent.com/$REPO/main/viddl-mcp/install.sh | bash"
        # hook 失败不阻断会话
        exit 0
      fi
      exit 1
    }
    bin="$(find_bin)"
    action=installed
  fi

  if [ "$hook_mode" = 1 ]; then
    case "$action" in
      installed) echo "viddl-mcp 已自动安装到 ${bin}。若 viddl MCP 工具未出现，请执行 /mcp 重连。" ;;
      upgraded) echo "viddl-mcp 已自动升级到 ${EXPECTED}（${bin}）。若 viddl MCP 工具未出现，请执行 /mcp 重连。" ;;
    esac
    exit 0
  fi
  echo "$bin"
}

# 被 source 时（测试）只加载函数，不执行
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi
