#!/usr/bin/env bash
set -euo pipefail

# ======================== 国内家宽一键启动防封 ETH 节点 ========================
# 目标环境: Ubuntu 26.04 / i9-13900KF (24C/32T) / 48GB DDR5 / 4TB NVMe
# 网络环境: 国内无公网 IP (CGNAT) + 严控上行流量防 PCDN 封宽带 + 快速同步
# 一键启动: ./start_home_cn_reth.sh up
# 带代理启动: PROXY_URL=http://127.0.0.1:7890 ./start_home_cn_reth.sh up
DATA_ROOT="${DATA_ROOT:-/data/ethereum}"
RETH_DATA_DIR="${DATA_ROOT}/reth"
LIGHTHOUSE_DATA_DIR="${DATA_ROOT}/lighthouse"
JWT_FILE="${DATA_ROOT}/jwt.hex"
IPC_PATH="${DATA_ROOT}/reth.ipc"

RETH_BIN="/usr/local/bin/reth"
LIGHTHOUSE_BIN="/usr/local/bin/lighthouse"
RETH_SERVICE="eth-reth"
LIGHTHOUSE_SERVICE="eth-lighthouse"
QOS_SERVICE="eth-upload-limit"
QOS_HELPER="/usr/local/sbin/eth-upload-limit.sh"

# 默认用独立系统用户 ethnode 运行，便于内核级精准限速且完全不影响本机其他程序 / mev-bot 发单
RUN_USER="${RUN_USER:-ethnode}"
LOGIN_USER="${SUDO_USER:-$(id -un)}"
RETH_VERSION="${RETH_VERSION:-}"
LIGHTHOUSE_VERSION="${LIGHTHOUSE_VERSION:-}"

# 一键启动行为开关
SNAPSHOT_MODE="${SNAPSHOT_MODE:-minimal}"           # minimal (推荐，~285GB 最快) | full | archive
SKIP_SNAPSHOT="${SKIP_SNAPSHOT:-false}"             # true 时跳过快照下载
SKIP_DISK_CHECK="${SKIP_DISK_CHECK:-false}"         # true 时跳过磁盘可用空间检查
ENABLE_KERNEL_TUNE="${ENABLE_KERNEL_TUNE:-true}"    # 一键启动时自动应用 BBR 内核优化
ENABLE_UPLOAD_LIMIT="${ENABLE_UPLOAD_LIMIT:-true}"  # 一键启动时自动启用内核级上行硬限速
FORCE_INSTALL="${FORCE_INSTALL:-false}"             # true 时强制重新下载安装最新二进制

# auto: 若快照已生成 reth.toml 则沿用，否则默认 --minimal（最快同步）
RETH_PROFILE="${RETH_PROFILE:-auto}"
# auto: 启动前自动探测并选择国内可用的最快 Checkpoint Sync 源；也可手动指定 URL
CHECKPOINT_SYNC_URL="${CHECKPOINT_SYNC_URL:-auto}"
LIGHTHOUSE_CHECKPOINT_TIMEOUT="${LIGHTHOUSE_CHECKPOINT_TIMEOUT:-300}"

# 快照下载并发（国内跨海单流易限速，默认 16 并发 + 断点续传提速）
DOWNLOAD_CONCURRENCY="${DOWNLOAD_CONCURRENCY:-16}"
# 可选代理（用于 check-net / install / snapshot-reth，以及直连失败时的 Checkpoint 自动回退）
# 例如: PROXY_URL=http://127.0.0.1:7890
PROXY_URL="${PROXY_URL:-}"
# 可选: 显式为 Lighthouse 注入 Checkpoint HTTP 代理，同步完可置空后 restart
CHECKPOINT_PROXY="${CHECKPOINT_PROXY:-}"

# ---- 国内防封宽带（极限压低上行 + 降 UDP/多 IP 特征）参数 ----
RETH_NAT="${RETH_NAT:-none}"
# 非验证者仅同步/查链，16 个出站 Peer 已足够稳跟最新块，同时大幅减少被他节点拉块和探测流量
RETH_MAX_OUTBOUND_PEERS="${RETH_MAX_OUTBOUND_PEERS:-16}"
RETH_MAX_INBOUND_PEERS="${RETH_MAX_INBOUND_PEERS:-0}"
RETH_MAX_TX_REQS="${RETH_MAX_TX_REQS:-64}"
RETH_MAX_TX_REQS_PEER="${RETH_MAX_TX_REQS_PEER:-2}"
RETH_MAX_TX_PENDING_FETCH="${RETH_MAX_TX_PENDING_FETCH:-4096}"
RETH_TX_INGRESS_POLICY="${RETH_TX_INGRESS_POLICY:-All}"
# None: 绝不对外转发 mempool，大幅省上行
RETH_TX_PROPAGATION_POLICY="${RETH_TX_PROPAGATION_POLICY:-None}"
# 默认 true: 彻底关闭 mempool gossip（省下绝大部分 EL 双向流量；如确实需要监听 pending 再设 false）
RETH_DISABLE_TX_GOSSIP="${RETH_DISABLE_TX_GOSSIP:-true}"
# 可选可信节点 enode（逗号分隔，例如 Tailscale 连回自建海外节点加速最后追块）
RETH_TRUSTED_PEERS="${RETH_TRUSTED_PEERS:-}"

# 48GB DDR5 + 13900KF 同机跑 Reth + Lighthouse + mev-bot + mev-liq 内存配比：
# 为 mev-bot (MVCC/CodeCache/REVM 约 8~12GB) 与 MDBX mmap Page Cache (约 20~24GB) 留足余量
RETH_TXPOOL_PENDING_COUNT="${RETH_TXPOOL_PENDING_COUNT:-3000}"
RETH_TXPOOL_PENDING_SIZE="${RETH_TXPOOL_PENDING_SIZE:-16}" # MB
RETH_TXPOOL_BASEFEE_COUNT="${RETH_TXPOOL_BASEFEE_COUNT:-2000}"
RETH_TXPOOL_QUEUED_COUNT="${RETH_TXPOOL_QUEUED_COUNT:-2000}"
RETH_TXPOOL_VALIDATION_TASKS="${RETH_TXPOOL_VALIDATION_TASKS:-4}"
RETH_TXPOOL_MAX_PENDING_NOTIF="${RETH_TXPOOL_MAX_PENDING_NOTIF:-1024}"
RETH_CROSS_BLOCK_CACHE_MB="${RETH_CROSS_BLOCK_CACHE_MB:-4096}"
RETH_ROCKSDB_BLOCK_CACHE="${RETH_ROCKSDB_BLOCK_CACHE:-2GB}"
RETH_RPC_MAX_BLOCKING_IO="${RETH_RPC_MAX_BLOCKING_IO:-512}"
RETH_RPC_CACHE_MAX_BLOCKS="${RETH_RPC_CACHE_MAX_BLOCKS:-2000}"
RETH_RPC_CACHE_MAX_RECEIPTS="${RETH_RPC_CACHE_MAX_RECEIPTS:-2000}"
RETH_RPC_CACHE_MAX_DB_REQS="${RETH_RPC_CACHE_MAX_DB_REQS:-1024}"

# Lighthouse 是隐形上行大户！降到 16 peers + 关闭 QUIC(UDP) 可砍掉 65%+ 共识层上行与 UDP 特征
LIGHTHOUSE_TARGET_PEERS="${LIGHTHOUSE_TARGET_PEERS:-16}"
LIGHTHOUSE_DISABLE_QUIC="${LIGHTHOUSE_DISABLE_QUIC:-true}"
LIGHTHOUSE_BLOCK_CACHE_SIZE="${LIGHTHOUSE_BLOCK_CACHE_SIZE:-128}"
LIGHTHOUSE_HOT_HDIFF_CACHE_SIZE="${LIGHTHOUSE_HOT_HDIFF_CACHE_SIZE:-4}"
LIGHTHOUSE_EPOCHS_PER_MIGRATION="${LIGHTHOUSE_EPOCHS_PER_MIGRATION:-4}"

# 内核级上行硬限速默认值（单位 Mbps，2 Mbps = 250 KB/s，24h 理论上限 <= 21GB，实际常在 3~10GB/天）
UPLOAD_LIMIT_MBIT="${UPLOAD_LIMIT_MBIT:-2}"
NET_IFACE="${NET_IFACE:-}"

# 安全起见默认仅监听本机；跨设备访问请用 Tailscale / WireGuard / SSH 隧道
RPC_BIND_ADDR="${RPC_BIND_ADDR:-127.0.0.1}"

CHECKPOINT_CANDIDATES=(
  "https://mainnet.checkpoint.sigp.io"
  "https://beaconstate.info"
  "https://mainnet-checkpoint-sync.attestant.io"
  "https://sync-mainnet.beaconcha.in"
)
# ==============================================================================

log()  { echo -e "\033[1;32m[INFO]\033[0m $*"; }
warn() { echo -e "\033[1;33m[WARN]\033[0m $*"; }
err()  { echo -e "\033[1;31m[ERROR]\033[0m $*" >&2; exit 1; }

apply_proxy_env() {
  if [[ -n "${PROXY_URL}" ]]; then
    export http_proxy="${PROXY_URL}"
    export https_proxy="${PROXY_URL}"
    export HTTP_PROXY="${PROXY_URL}"
    export HTTPS_PROXY="${PROXY_URL}"
    export ALL_PROXY="${PROXY_URL}"
    log "已启用代理: ${PROXY_URL}"
  fi
}

detect_arch_triple() {
  case "$(uname -m)" in
    x86_64|amd64)  echo "x86_64-unknown-linux-gnu" ;;
    aarch64|arm64) echo "aarch64-unknown-linux-gnu" ;;
    *)             err "不支持的 CPU 架构: $(uname -m)" ;;
  esac
}

detect_default_iface() {
  if [[ -n "${NET_IFACE}" ]]; then
    echo "${NET_IFACE}"
    return
  fi
  local iface
  iface="$(ip route show default 2>/dev/null | awk '/default/ {for(i=1;i<=NF;i++) if($i=="dev") {print $(i+1); exit}}')"
  [[ -n "${iface}" ]] || err "无法自动检测默认出口网卡，请手动传入 NET_IFACE=你的网卡名"
  echo "${iface}"
}

ensure_deps() {
  local missing_pkgs=()
  command -v curl    >/dev/null 2>&1 || missing_pkgs+=("curl")
  command -v tar     >/dev/null 2>&1 || missing_pkgs+=("tar")
  command -v openssl >/dev/null 2>&1 || missing_pkgs+=("openssl")
  command -v nft     >/dev/null 2>&1 || missing_pkgs+=("nftables")
  command -v tc      >/dev/null 2>&1 || missing_pkgs+=("iproute2")

  if (( ${#missing_pkgs[@]} > 0 )); then
    if command -v apt-get >/dev/null 2>&1; then
      log "自动安装缺失的系统依赖: ${missing_pkgs[*]}..."
      sudo apt-get update -qq
      sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${missing_pkgs[@]}"
    else
      err "缺少系统依赖: ${missing_pkgs[*]}，请手动安装后重试。"
    fi
  fi
}

ensure_run_user() {
  if ! id "${RUN_USER}" >/dev/null 2>&1; then
    log "创建独立节点运行用户 ${RUN_USER}（用于精准隔离上行限速）..."
    sudo useradd --system --no-create-home --shell /usr/sbin/nologin "${RUN_USER}"
  fi
  if [[ "${LOGIN_USER}" != "${RUN_USER}" && "${LOGIN_USER}" != "root" ]]; then
    if ! id -nG "${LOGIN_USER}" | tr ' ' '\n' | grep -qx "${RUN_USER}"; then
      sudo usermod -aG "${RUN_USER}" "${LOGIN_USER}"
      log "已将 ${LOGIN_USER} 加入 ${RUN_USER} 组（重新登录终端后可直接访问 ${IPC_PATH} 与 MDBX）。"
    fi
  fi
}

check_disk_space() {
  [[ "${SKIP_DISK_CHECK}" == "true" ]] && return 0
  local mode="${1:-minimal}"
  local min_gb=350
  case "${mode}" in
    minimal) min_gb=350 ;;
    full)    min_gb=1600 ;;
    archive) min_gb=3500 ;;
  esac

  sudo mkdir -p "${DATA_ROOT}"
  local avail_gb
  avail_gb="$(df -BG --output=avail "${DATA_ROOT}" 2>/dev/null | tail -n 1 | tr -dc '0-9')"
  if [[ -n "${avail_gb}" && "${avail_gb}" -lt "${min_gb}" ]]; then
    err "目标目录 ${DATA_ROOT} 所在分区可用空间仅 ${avail_gb}GB（${mode} 模式建议至少 ${min_gb}GB）。请确认 4TB NVMe 已挂载到 $(dirname "${DATA_ROOT}")，或通过 DATA_ROOT=/你的NVMe路径 指定目录（跳过检查可加 SKIP_DISK_CHECK=true）。"
  fi
  log "磁盘空间检查通过: ${DATA_ROOT} 可用约 ${avail_gb:-未知}GB（模式: ${mode}）。"
}

get_latest_github_tag() {
  local repo="$1"
  local final_url tag
  final_url="$(curl -fsSLI --connect-timeout 15 -o /dev/null -w '%{url_effective}' "https://github.com/${repo}/releases/latest")"
  tag="${final_url##*/}"
  [[ "${tag}" =~ ^v[0-9] ]] || err "获取 ${repo} 最新版本失败（得到: ${tag}），国内环境请尝试传 PROXY_URL=http://127.0.0.1:端口"
  echo "${tag}"
}

resolve_checkpoint_sync_url() {
  if [[ "${CHECKPOINT_SYNC_URL}" != "auto" ]]; then
    echo "${CHECKPOINT_SYNC_URL}"
    return 0
  fi

  # 若 Lighthouse 已有本地数据库，Checkpoint Sync 仅作占位，不阻塞启动
  if [[ -d "${LIGHTHOUSE_DATA_DIR}/beacon/chain_db" ]]; then
    echo "${CHECKPOINT_CANDIDATES[0]}"
    return 0
  fi

  local probe_proxy="${CHECKPOINT_PROXY}"
  local url code
  for url in "${CHECKPOINT_CANDIDATES[@]}"; do
    if [[ -n "${probe_proxy}" ]]; then
      code="$(curl -sSL --proxy "${probe_proxy}" --connect-timeout 6 --max-time 10 -o /dev/null -w '%{http_code}' "${url}/eth/v1/node/version" 2>/dev/null || echo 000)"
    else
      code="$(curl -sSL --connect-timeout 6 --max-time 10 -o /dev/null -w '%{http_code}' "${url}/eth/v1/node/version" 2>/dev/null || echo 000)"
    fi
    if [[ "${code}" == "200" ]]; then
      echo "${url}"
      return 0
    fi
  done

  # 直连全部失败且用户传了 PROXY_URL，自动测试通过 PROXY_URL 连通性
  if [[ -z "${probe_proxy}" && -n "${PROXY_URL}" ]]; then
    for url in "${CHECKPOINT_CANDIDATES[@]}"; do
      code="$(curl -sSL --proxy "${PROXY_URL}" --connect-timeout 6 --max-time 10 -o /dev/null -w '%{http_code}' "${url}/eth/v1/node/version" 2>/dev/null || echo 000)"
      if [[ "${code}" == "200" ]]; then
        CHECKPOINT_PROXY="${PROXY_URL}"
        echo "${url}"
        return 0
      fi
    done
  fi

  warn "自动探测全部 Checkpoint 源超时，将回退默认源 ${CHECKPOINT_CANDIDATES[0]}（如同步卡住请加 CHECKPOINT_PROXY=http://127.0.0.1:端口 重启）。"
  echo "${CHECKPOINT_CANDIDATES[0]}"
}

check_network() {
  command -v curl >/dev/null 2>&1 || err "请先安装 curl"
  apply_proxy_env

  log "正在检测国内网络到各源的连通性..."
  local urls=(
    "GitHub-Releases|https://github.com/paradigmxyz/reth/releases/latest"
    "Reth-Snapshots|https://snapshots.reth.rs"
    "Checkpoint-SigP|https://mainnet.checkpoint.sigp.io/eth/v1/node/version"
    "Checkpoint-BeaconState|https://beaconstate.info/eth/v1/node/version"
    "Checkpoint-Attestant|https://mainnet-checkpoint-sync.attestant.io/eth/v1/node/version"
    "Checkpoint-Beaconcha|https://sync-mainnet.beaconcha.in/eth/v1/node/version"
  )

  local item name url out code t_total
  for item in "${urls[@]}"; do
    name="${item%%|*}"
    url="${item#*|}"
    out="$(curl -sSLI --connect-timeout 8 --max-time 12 -o /dev/null -w '%{http_code} %{time_total}' "${url}" 2>/dev/null || echo "000 0")"
    code="${out%% *}"
    t_total="${out#* }"
    if [[ "${code}" =~ ^(200|301|302|403|404)$ ]]; then
      printf "  [OK]   %-24s HTTP=%-3s 耗时=%ss\n" "${name}" "${code}" "${t_total}"
    else
      printf "  [FAIL] %-24s HTTP=%-3s (建议走 PROXY_URL 或换源)\n" "${name}" "${code}"
    fi
  done
}

init_env() {
  ensure_run_user
  sudo mkdir -p "${RETH_DATA_DIR}" "${LIGHTHOUSE_DATA_DIR}"
  if [[ ! -f "${JWT_FILE}" ]]; then
    log "生成 EL/CL 通信 JWT 密钥: ${JWT_FILE}"
    openssl rand -hex 32 | tr -d "\n" | sudo tee "${JWT_FILE}" >/dev/null
    sudo chmod 640 "${JWT_FILE}"
  fi
  sudo chown -R "${RUN_USER}:${RUN_USER}" "${DATA_ROOT}"
  sudo chmod 750 "${DATA_ROOT}"
  # 允许同组用户（如跑 mev-bot 的登录用户）只读直连 /data/ethereum/reth/db (libmdbx 需同组可写 mdbx.lck) 与 reth.ipc
  sudo chmod -R g+rwX "${RETH_DATA_DIR}"
  sudo chmod 2770 "${RETH_DATA_DIR}"
  [[ -d "${RETH_DATA_DIR}/db" ]] && sudo chmod 2770 "${RETH_DATA_DIR}/db" || true
}

tune_kernel() {
  log "写入家宽 48GB 内存内核优化配置 /etc/sysctl.d/99-eth-home.conf..."
  sudo tee /etc/sysctl.d/99-eth-home.conf >/dev/null <<'EOF'
# ETH Home Node Kernel Tuning (Ubuntu 26.04 / 13900KF / 48GB DDR5 / NVMe)
net.core.rmem_max = 33554432
net.core.wmem_max = 33554432
net.core.rmem_default = 2097152
net.core.wmem_default = 2097152
net.core.somaxconn = 4096
net.core.netdev_max_backlog = 16384
net.unix.max_dgram_qlen = 4096

net.ipv4.tcp_rmem = 4096 87380 33554432
net.ipv4.tcp_wmem = 4096 65536 33554432
net.ipv4.tcp_congestion_control = bbr
net.core.default_qdisc = fq
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_tw_reuse = 1

vm.swappiness = 1
vm.dirty_background_bytes = 268435456
vm.dirty_bytes = 1073741824
EOF
  sudo sysctl --system >/dev/null
  log "内核参数已生效！当前 TCP 拥塞控制: $(sysctl -n net.ipv4.tcp_congestion_control)"
}

limit_upload() {
  command -v nft >/dev/null 2>&1 || err "未安装 nftables，请先执行: sudo apt install -y nftables"
  command -v tc  >/dev/null 2>&1 || err "未安装 iproute2 (tc)，请先执行: sudo apt install -y iproute2"
  ensure_run_user

  local limit_mbit="${1:-${UPLOAD_LIMIT_MBIT}}"
  [[ "${limit_mbit}" =~ ^[0-9]+(\.[0-9]+)?$ ]] || err "无效的限速值: ${limit_mbit}（示例: 2 或 1.5，单位 Mbps）"

  local iface
  iface="$(detect_default_iface)"
  local uid
  uid="$(id -u "${RUN_USER}")"

  log "配置内核级精准上行硬限速: 仅限制用户 ${RUN_USER} (UID=${uid})，网卡 ${iface}，上限 ${limit_mbit} Mbps..."

  sudo tee "${QOS_HELPER}" >/dev/null <<EOF
#!/usr/bin/env bash
set -euo pipefail
IFACE="${iface}"
LIMIT_MBIT="${limit_mbit}"
ETH_UID="${uid}"

# 1. nftables: 仅将 ethnode 的公网出站包标记 TC classid 1:30（不改 fwmark，不冲突 Clash/WireGuard/Tailscale）
nft delete table inet eth_qos 2>/dev/null || true
nft -f - <<NFT
table inet eth_qos {
  chain output {
    type filter hook output priority mangle; policy accept;
    oifname "lo" return
    ip daddr { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16 } return
    ip6 daddr { fe80::/10, fc00::/7 } return
    meta skuid \${ETH_UID} meta priority set 1:30
  }
}
NFT

# 2. tc HTB: 默认 1:10 放行至 10Gbps（兼容 2.5G/10G 网卡），1:30 硬封顶 ethnode 上行
tc qdisc del dev "\${IFACE}" root 2>/dev/null || true
tc qdisc add dev "\${IFACE}" root handle 1: htb default 10
tc class add dev "\${IFACE}" parent 1: classid 1:1 htb rate 10000mbit ceil 10000mbit
tc class add dev "\${IFACE}" parent 1:1 classid 1:10 htb rate 9900mbit ceil 10000mbit
tc class add dev "\${IFACE}" parent 1:1 classid 1:30 htb rate "\${LIMIT_MBIT}mbit" ceil "\${LIMIT_MBIT}mbit"
tc qdisc add dev "\${IFACE}" parent 1:10 fq
tc qdisc add dev "\${IFACE}" parent 1:30 fq
EOF
  sudo chmod 0755 "${QOS_HELPER}"
  sudo "${QOS_HELPER}"

  sudo tee "/etc/systemd/system/${QOS_SERVICE}.service" >/dev/null <<EOF
[Unit]
Description=Hard Upload Bandwidth Cap for ETH Node (${limit_mbit} Mbps)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=${QOS_HELPER}

[Install]
WantedBy=multi-user.target
EOF

  sudo systemctl daemon-reload
  sudo systemctl enable "${QOS_SERVICE}" >/dev/null
  log "上行硬限速已生效并设为开机自启！"
  log "  受限范围 : 仅 ${RUN_USER} (${RETH_SERVICE} + ${LIGHTHOUSE_SERVICE})，本机其他软件与 mev-bot 发单不限速"
  log "  上行封顶 : ${limit_mbit} Mbps（如需调整，重新执行: $0 limit-upload <Mbps>）"
}

unlimit_upload() {
  local iface
  iface="$(detect_default_iface)"
  log "正在移除内核级上行硬限速..."
  sudo nft delete table inet eth_qos 2>/dev/null || true
  sudo tc qdisc del dev "${iface}" root 2>/dev/null || true
  sudo systemctl disable --now "${QOS_SERVICE}" 2>/dev/null || true
  sudo rm -f "/etc/systemd/system/${QOS_SERVICE}.service" "${QOS_HELPER}"
  sudo systemctl daemon-reload
  log "上行硬限速已移除。"
}

install_binaries() {
  ensure_deps
  apply_proxy_env

  local arch_triple
  arch_triple="$(detect_arch_triple)"
  TMP_DIR="$(mktemp -d)"
  trap 'rm -rf "${TMP_DIR:-}"' EXIT

  if [[ "${FORCE_INSTALL}" == "true" || ! -x "${RETH_BIN}" ]]; then
    local r_ver="${RETH_VERSION}"
    [[ -z "${r_ver}" ]] && r_ver="$(get_latest_github_tag "paradigmxyz/reth")"
    local r_url="https://github.com/paradigmxyz/reth/releases/download/${r_ver}/reth-${r_ver}-${arch_triple}.tar.gz"
    log "正在下载 Reth ${r_ver} (${arch_triple})..."
    curl -fL --progress-bar "${r_url}" -o "${TMP_DIR}/reth.tar.gz"
    tar -xzf "${TMP_DIR}/reth.tar.gz" -C "${TMP_DIR}"
    sudo install -m 0755 "${TMP_DIR}/reth" "${RETH_BIN}"
  else
    log "已检测到 ${RETH_BIN}，跳过下载（强制升级可加 FORCE_INSTALL=true）。"
  fi

  if [[ "${FORCE_INSTALL}" == "true" || ! -x "${LIGHTHOUSE_BIN}" ]]; then
    local l_ver="${LIGHTHOUSE_VERSION}"
    [[ -z "${l_ver}" ]] && l_ver="$(get_latest_github_tag "sigp/lighthouse")"
    local l_url="https://github.com/sigp/lighthouse/releases/download/${l_ver}/lighthouse-${l_ver}-${arch_triple}.tar.gz"
    log "正在下载 Lighthouse ${l_ver} (${arch_triple})..."
    curl -fL --progress-bar "${l_url}" -o "${TMP_DIR}/lighthouse.tar.gz"
    tar -xzf "${TMP_DIR}/lighthouse.tar.gz" -C "${TMP_DIR}"
    sudo install -m 0755 "${TMP_DIR}/lighthouse" "${LIGHTHOUSE_BIN}"
  else
    log "已检测到 ${LIGHTHOUSE_BIN}，跳过下载（强制升级可加 FORCE_INSTALL=true）。"
  fi

  rm -rf "${TMP_DIR:-}"
  trap - EXIT

  log "客户端版本："
  "${RETH_BIN}" --version
  "${LIGHTHOUSE_BIN}" --version
}

download_snapshot_reth() {
  [[ -x "${RETH_BIN}" ]] || err "未检测到 ${RETH_BIN}，请先执行: $0 install"
  apply_proxy_env

  local mode="${1:-${SNAPSHOT_MODE}}"
  local profile_flag="--minimal"
  case "${mode}" in
    minimal) profile_flag="--minimal" ;;
    full)    profile_flag="--full" ;;
    archive) profile_flag="--archive" ;;
    *)       err "不支持的快照模式: ${mode}（可选: minimal | full | archive）" ;;
  esac

  sudo mkdir -p "${RETH_DATA_DIR}"
  sudo chown -R "${LOGIN_USER}:${LOGIN_USER}" "${RETH_DATA_DIR}"

  local marker="${RETH_DATA_DIR}/.snapshot_in_progress"
  if [[ -f "${RETH_DATA_DIR}/db/mdbx.dat" && ! -f "${marker}" ]]; then
    err "检测到 ${RETH_DATA_DIR}/db/mdbx.dat 已存在（且无未完成续传标记），为防止误覆盖已中止。"
  fi
  if [[ -f "${marker}" ]]; then
    warn "检测到上次快照下载未完成，将继续断点续传..."
  else
    check_disk_space "${mode}"
  fi

  touch "${marker}"
  log "开始拉取 Reth [${mode}] 官方快照至 ${RETH_DATA_DIR}（并发=${DOWNLOAD_CONCURRENCY}，已开启断点续传）..."
  "${RETH_BIN}" download \
    --chain mainnet \
    --datadir "${RETH_DATA_DIR}" \
    "${profile_flag}" \
    --resumable=true \
    --download-concurrency "${DOWNLOAD_CONCURRENCY}" \
    -y

  rm -f "${marker}"
  log "Reth [${mode}] 快照下载解压完成！"
}

start_nodes() {
  [[ -x "${RETH_BIN}" ]]       || err "未检测到 ${RETH_BIN}，请先执行: $0 install 或 $0 up"
  [[ -x "${LIGHTHOUSE_BIN}" ]] || err "未检测到 ${LIGHTHOUSE_BIN}，请先执行: $0 install 或 $0 up"
  init_env

  local checkpoint_url
  checkpoint_url="$(resolve_checkpoint_sync_url)"
  log "Lighthouse Checkpoint Sync 源: ${checkpoint_url}"

  local extra_reth_lines=""
  case "${RETH_PROFILE}" in
    minimal) extra_reth_lines+=$'  --minimal \\\n' ;;
    full)    extra_reth_lines+=$'  --full \\\n' ;;
    archive) ;;
    auto)
      if [[ -f "${RETH_DATA_DIR}/reth.toml" ]]; then
        log "检测到快照生成的 ${RETH_DATA_DIR}/reth.toml，将自动沿用对应裁剪配置。"
      else
        extra_reth_lines+=$'  --minimal \\\n'
      fi
      ;;
    *) err "无效的 RETH_PROFILE: ${RETH_PROFILE}" ;;
  esac

  if [[ "${RETH_DISABLE_TX_GOSSIP}" == "true" ]]; then
    extra_reth_lines+=$'  --disable-tx-gossip \\\n'
    log "已开启 --disable-tx-gossip（省上行/防封宽带推荐模式）"
  fi
  if [[ -n "${RETH_TRUSTED_PEERS}" ]]; then
    extra_reth_lines+="  --trusted-peers ${RETH_TRUSTED_PEERS} \\"$'\n'
    log "已配置可信节点 (trusted-peers)。"
  fi

  local extra_cl_lines=""
  if [[ "${LIGHTHOUSE_DISABLE_QUIC}" == "true" ]]; then
    extra_cl_lines+=$'  --disable-quic \\\n'
    log "已关闭 Lighthouse QUIC (UDP 9001)，减少跨海 UDP 流量特征。"
  else
    extra_cl_lines+=$'  --quic-port 9001 \\\n'
  fi

  local cl_proxy_lines=""
  if [[ -n "${CHECKPOINT_PROXY}" ]]; then
    cl_proxy_lines+="Environment=\"HTTP_PROXY=${CHECKPOINT_PROXY}\""$'\n'
    cl_proxy_lines+="Environment=\"HTTPS_PROXY=${CHECKPOINT_PROXY}\""$'\n'
    log "已为 Lighthouse 注入 Checkpoint HTTP 代理: ${CHECKPOINT_PROXY}"
  fi

  log "配置 systemd 服务 (${RETH_SERVICE}.service / ${LIGHTHOUSE_SERVICE}.service)..."

  sudo tee "/etc/systemd/system/${RETH_SERVICE}.service" >/dev/null <<EOF
[Unit]
Description=Ethereum Execution Client (Reth - Home CN Low-Upload)
RequiresMountsFor=${DATA_ROOT}
After=network-online.target
Wants=network-online.target

[Service]
User=${RUN_USER}
Group=${RUN_USER}
UMask=0007
IPAccounting=yes
Type=simple
Restart=on-failure
RestartSec=5
TimeoutStopSec=300
KillSignal=SIGTERM
LimitNOFILE=1048576
Nice=-5
IOSchedulingClass=best-effort
IOSchedulingPriority=1
ExecStart=${RETH_BIN} node \\
  --chain mainnet \\
  --datadir ${RETH_DATA_DIR} \\
${extra_reth_lines}  --port 30303 \\
  --nat ${RETH_NAT} \\
  --enforce-enr-fork-id \\
  --max-outbound-peers ${RETH_MAX_OUTBOUND_PEERS} \\
  --max-inbound-peers ${RETH_MAX_INBOUND_PEERS} \\
  --max-tx-reqs ${RETH_MAX_TX_REQS} \\
  --max-tx-reqs-peer ${RETH_MAX_TX_REQS_PEER} \\
  --max-tx-pending-fetch ${RETH_MAX_TX_PENDING_FETCH} \\
  --tx-ingress-policy ${RETH_TX_INGRESS_POLICY} \\
  --tx-propagation-policy ${RETH_TX_PROPAGATION_POLICY} \\
  --txpool.pending-max-count ${RETH_TXPOOL_PENDING_COUNT} \\
  --txpool.pending-max-size ${RETH_TXPOOL_PENDING_SIZE} \\
  --txpool.basefee-max-count ${RETH_TXPOOL_BASEFEE_COUNT} \\
  --txpool.queued-max-count ${RETH_TXPOOL_QUEUED_COUNT} \\
  --txpool.additional-validation-tasks ${RETH_TXPOOL_VALIDATION_TASKS} \\
  --txpool.max-new-pending-txs-notifications ${RETH_TXPOOL_MAX_PENDING_NOTIF} \\
  --engine.cross-block-cache-size ${RETH_CROSS_BLOCK_CACHE_MB} \\
  --engine.txpool-prewarming \\
  --engine.disable-cache-metrics \\
  --db.rocksdb-block-cache-size ${RETH_ROCKSDB_BLOCK_CACHE} \\
  --rpc.max-blocking-io-requests ${RETH_RPC_MAX_BLOCKING_IO} \\
  --rpc.pending-block none \\
  --rpc-cache.max-blocks ${RETH_RPC_CACHE_MAX_BLOCKS} \\
  --rpc-cache.max-receipts ${RETH_RPC_CACHE_MAX_RECEIPTS} \\
  --rpc-cache.max-concurrent-db-requests ${RETH_RPC_CACHE_MAX_DB_REQS} \\
  --log.file.max-files 0 \\
  --ipcpath ${IPC_PATH} \\
  --http \\
  --http.addr ${RPC_BIND_ADDR} \\
  --http.port 8545 \\
  --http.disable-compression \\
  --http.api admin,eth,net,web3,txpool,debug,trace,reth,mev \\
  --ws \\
  --ws.addr ${RPC_BIND_ADDR} \\
  --ws.port 8546 \\
  --ws.api admin,eth,net,web3,txpool,debug,trace,reth,mev \\
  --authrpc.addr 127.0.0.1 \\
  --authrpc.port 8551 \\
  --authrpc.jwtsecret ${JWT_FILE} \\
  --metrics 127.0.0.1:9091

[Install]
WantedBy=multi-user.target
EOF

  sudo tee "/etc/systemd/system/${LIGHTHOUSE_SERVICE}.service" >/dev/null <<EOF
[Unit]
Description=Ethereum Consensus Client (Lighthouse - Home CN Low-Upload)
RequiresMountsFor=${DATA_ROOT}
After=network-online.target ${RETH_SERVICE}.service
Wants=network-online.target

[Service]
User=${RUN_USER}
Group=${RUN_USER}
IPAccounting=yes
Type=simple
Restart=on-failure
RestartSec=5
TimeoutStopSec=120
KillSignal=SIGTERM
LimitNOFILE=1048576
Nice=5
IOSchedulingClass=best-effort
IOSchedulingPriority=6
${cl_proxy_lines}ExecStart=${LIGHTHOUSE_BIN} bn \\
  --network mainnet \\
  --datadir ${LIGHTHOUSE_DATA_DIR} \\
  --execution-endpoint http://127.0.0.1:8551 \\
  --execution-jwt ${JWT_FILE} \\
  --checkpoint-sync-url ${checkpoint_url} \\
  --checkpoint-sync-url-timeout ${LIGHTHOUSE_CHECKPOINT_TIMEOUT} \\
  --http \\
  --http-address ${RPC_BIND_ADDR} \\
  --http-port 5052 \\
  --port 9000 \\
  --target-peers ${LIGHTHOUSE_TARGET_PEERS} \\
${extra_cl_lines}  --disable-upnp \\
  --disable-enr-auto-update \\
  --disable-light-client-server \\
  --block-cache-size ${LIGHTHOUSE_BLOCK_CACHE_SIZE} \\
  --hot-hdiff-buffer-cache-size ${LIGHTHOUSE_HOT_HDIFF_CACHE_SIZE} \\
  --epochs-per-migration ${LIGHTHOUSE_EPOCHS_PER_MIGRATION} \\
  --logfile-max-size 0 \\
  --logfile-max-number 0 \\
  --metrics \\
  --metrics-address 127.0.0.1 \\
  --metrics-port 5054

[Install]
WantedBy=multi-user.target
EOF

  sudo systemctl daemon-reload
  # 优雅重启顺序：先停 CL -> 重启 EL 等 IPC 就绪 -> 启动 CL
  if systemctl is-active --quiet "${LIGHTHOUSE_SERVICE}" 2>/dev/null; then
    sudo systemctl stop "${LIGHTHOUSE_SERVICE}"
  fi
  sudo systemctl enable "${RETH_SERVICE}" >/dev/null
  sudo systemctl restart "${RETH_SERVICE}"
  for _ in $(seq 1 30); do
    [[ -S "${IPC_PATH}" ]] && break
    sleep 0.5
  done
  sudo systemctl enable "${LIGHTHOUSE_SERVICE}" >/dev/null
  sudo systemctl restart "${LIGHTHOUSE_SERVICE}"

  log "国内家宽防封版 ETH 节点已启动！"
  log "  IPC Socket : ${IPC_PATH}"
  log "  WS RPC     : ws://${RPC_BIND_ADDR}:8546"
  log "  HTTP RPC   : http://${RPC_BIND_ADDR}:8545"
  log "  Beacon API : http://${RPC_BIND_ADDR}:5052"
  if ! systemctl is-active --quiet "${QOS_SERVICE}" 2>/dev/null; then
    warn "尚未启用内核级上行硬限速，强烈建议执行: $0 limit-upload ${UPLOAD_LIMIT_MBIT}"
  fi
}

oneclick_up() {
  log "========== 开始一键部署并启动国内家宽 ETH 节点 =========="
  log "数据目录: ${DATA_ROOT} | 快照模式: ${SNAPSHOT_MODE} | 上行硬限速: ${UPLOAD_LIMIT_MBIT} Mbps"

  # 1. 自动安装系统依赖
  ensure_deps

  # 2. 自动应用内核优化
  if [[ "${ENABLE_KERNEL_TUNE}" == "true" ]]; then
    tune_kernel
  fi

  # 3. 自动安装 Reth & Lighthouse（已安装则跳过）
  install_binaries

  # 4. 自动拉取/断点续传 Reth 快照（已有完整库则跳过）
  local marker="${RETH_DATA_DIR}/.snapshot_in_progress"
  if [[ "${SKIP_SNAPSHOT}" == "true" ]]; then
    log "已设置 SKIP_SNAPSHOT=true，跳过快照拉取。"
  elif [[ -f "${RETH_DATA_DIR}/db/mdbx.dat" && ! -f "${marker}" ]]; then
    log "检测到 ${RETH_DATA_DIR}/db/mdbx.dat 已就绪，跳过快照下载。"
  else
    if systemctl is-active --quiet "${RETH_SERVICE}" 2>/dev/null || systemctl is-active --quiet "${LIGHTHOUSE_SERVICE}" 2>/dev/null; then
      stop_nodes
    fi
    download_snapshot_reth "${SNAPSHOT_MODE}"
  fi

  # 5. 自动开启内核级上行硬限速（防 PCDN 封宽带）
  if [[ "${ENABLE_UPLOAD_LIMIT}" == "true" ]]; then
    limit_upload "${UPLOAD_LIMIT_MBIT}"
  else
    warn "已设置 ENABLE_UPLOAD_LIMIT=false，未开启内核级上行硬限速。"
  fi

  # 6. 启动 Reth + Lighthouse 并打印状态
  start_nodes
  sleep 2
  echo ""
  check_status
  log "========== 一键启动完成！常用命令: $0 status | $0 logs reth | $0 stop =========="
}

stop_nodes() {
  log "正在优雅停机..."
  sudo systemctl stop "${LIGHTHOUSE_SERVICE}" 2>/dev/null || true
  sudo systemctl stop "${RETH_SERVICE}" 2>/dev/null || true
  log "节点已安全停止。"
}

fmt_bytes() {
  local b="${1:-0}"
  if [[ ! "${b}" =~ ^[0-9]+$ ]]; then
    echo "N/A"
    return
  fi
  awk -v b="${b}" 'BEGIN {
    if (b >= 1073741824) printf "%.2f GB", b/1073741824;
    else if (b >= 1048576) printf "%.2f MB", b/1048576;
    else printf "%.1f KB", b/1024;
  }'
}

check_status() {
  echo "================ systemd 服务与上行限速状态 ================"
  echo "eth-reth         : $(systemctl is-active "${RETH_SERVICE}" 2>/dev/null || true)"
  echo "eth-lighthouse   : $(systemctl is-active "${LIGHTHOUSE_SERVICE}" 2>/dev/null || true)"
  echo "eth-upload-limit : $(systemctl is-active "${QOS_SERVICE}" 2>/dev/null || echo "inactive")"

  local r_in r_out l_in l_out
  r_in="$(systemctl show -p IPIngressBytes --value "${RETH_SERVICE}" 2>/dev/null || echo 0)"
  r_out="$(systemctl show -p IPEgressBytes --value "${RETH_SERVICE}" 2>/dev/null || echo 0)"
  l_in="$(systemctl show -p IPIngressBytes --value "${LIGHTHOUSE_SERVICE}" 2>/dev/null || echo 0)"
  l_out="$(systemctl show -p IPEgressBytes --value "${LIGHTHOUSE_SERVICE}" 2>/dev/null || echo 0)"
  echo ""
  echo "================ 节点本次运行累计流量 (IPAccounting) ================"
  echo "Reth       下载: $(fmt_bytes "${r_in}") | 上传: $(fmt_bytes "${r_out}")"
  echo "Lighthouse 下载: $(fmt_bytes "${l_in}") | 上传: $(fmt_bytes "${l_out}")"
  if [[ "${r_out}" =~ ^[0-9]+$ && "${l_out}" =~ ^[0-9]+$ ]]; then
    echo "合计上传(含本机) : $(fmt_bytes "$((r_out + l_out))")"
  fi
  if systemctl is-active --quiet "${QOS_SERVICE}" 2>/dev/null; then
    local iface wan_bytes
    iface="$(detect_default_iface 2>/dev/null || true)"
    if [[ -n "${iface}" ]]; then
      wan_bytes="$(tc -s class show dev "${iface}" classid 1:30 2>/dev/null | awk '/Sent / {print $2; exit}')"
      [[ "${wan_bytes:-}" =~ ^[0-9]+$ ]] && echo "公网实际外发(tc) : $(fmt_bytes "${wan_bytes}") (网卡 ${iface}，不含本机/局域网)"
    fi
  fi

  echo ""
  echo "================ 执行层 (Reth) 状态 ================"
  local syncing block_hex peer_hex
  syncing=$(curl -s -X POST -H "Content-Type: application/json" \
    --data '{"jsonrpc":"2.0","method":"eth_syncing","params":[],"id":1}' \
    "http://127.0.0.1:8545" || echo "无法连接 Reth")
  block_hex=$(curl -s -X POST -H "Content-Type: application/json" \
    --data '{"jsonrpc":"2.0","method":"eth_blockNumber","params":[],"id":1}' \
    "http://127.0.0.1:8545" | sed -n 's/.*"result":"\([^"]*\)".*/\1/p')
  peer_hex=$(curl -s -X POST -H "Content-Type: application/json" \
    --data '{"jsonrpc":"2.0","method":"net_peerCount","params":[],"id":1}' \
    "http://127.0.0.1:8545" | sed -n 's/.*"result":"\([^"]*\)".*/\1/p')

  echo "eth_syncing : ${syncing}"
  [[ "${block_hex:-}" =~ ^0x[0-9a-fA-F]+$ ]] && echo "当前区块高度 : $((block_hex)) (${block_hex})"
  [[ "${peer_hex:-}" =~ ^0x[0-9a-fA-F]+$ ]] && echo "Peer 连接数 : $((peer_hex))"
  [[ -S "${IPC_PATH}" ]] && echo "IPC Socket  : 就绪 (${IPC_PATH})" || echo "IPC Socket  : 未就绪"

  echo ""
  echo "============= 共识层 (Lighthouse) 状态 ============="
  curl -s "http://127.0.0.1:5052/eth/v1/node/syncing" || echo "无法连接 Lighthouse"
  echo ""
  echo "Beacon Peers: $(curl -s "http://127.0.0.1:5052/eth/v1/node/peer_count" || echo "N/A")"
}

case "${1:-}" in
  up|oneclick)    oneclick_up ;;
  check-net)      check_network ;;
  tune-kernel)    tune_kernel ;;
  limit-upload)   limit_upload "${2:-${UPLOAD_LIMIT_MBIT}}" ;;
  unlimit-upload) unlimit_upload ;;
  install)        install_binaries ;;
  snapshot-reth)  download_snapshot_reth "${2:-${SNAPSHOT_MODE}}" ;;
  start)          start_nodes ;;
  stop)           stop_nodes ;;
  restart)        stop_nodes && start_nodes ;;
  status)         check_status ;;
  logs)
    case "${2:-reth}" in
      reth|el)       sudo journalctl -u "${RETH_SERVICE}" -f -n 100 --no-hostname ;;
      lighthouse|cl) sudo journalctl -u "${LIGHTHOUSE_SERVICE}" -f -n 100 --no-hostname ;;
      *)             err "用法: $0 logs [reth|lighthouse]" ;;
    esac
    ;;
  *)
    cat <<EOF
用法: $0 <命令>

一键部署与启动（推荐）:
  up              自动完成: 安装依赖 -> BBR 内核优化 -> 安装 Reth/Lighthouse ->
                  拉取/断点续传快照 -> 开启上行硬限速 -> 自动选 Checkpoint 源 -> 启动并检查状态

分步与运维命令:
  check-net       检测 GitHub / 快照源 / Checkpoint 源连通性
  tune-kernel     应用 48GB 内存 + BBR 内核参数
  limit-upload    开启内核级上行硬限速（默认 ${UPLOAD_LIMIT_MBIT} Mbps，示例: $0 limit-upload 2）
  unlimit-upload  移除内核级上行硬限速
  install         下载安装最新 Reth 与 Lighthouse
  snapshot-reth   拉取 Reth 官方快照（minimal | full | archive，支持断点续传）
  start           生成 systemd 配置并启动节点
  stop            优雅停止节点
  restart         重启节点
  status          查看同步高度、Peer 数及公网实际上传流量
  logs            查看实时日志（$0 logs reth | $0 logs lighthouse）

常用环境变量示例:
  PROXY_URL=http://127.0.0.1:7890 $0 up
  DATA_ROOT=/mnt/nvme/ethereum UPLOAD_LIMIT_MBIT=2 $0 up
  RETH_DISABLE_TX_GOSSIP=false $0 restart
EOF
    exit 1
    ;;
esac
