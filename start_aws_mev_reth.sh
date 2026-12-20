#!/usr/bin/env bash
set -euo pipefail

# ======================== 原生 AWS MEV 节点配置 ========================
DATA_ROOT="${DATA_ROOT:-/data/ethereum}"
RETH_DATA_DIR="${DATA_ROOT}/reth"
LIGHTHOUSE_DATA_DIR="${DATA_ROOT}/lighthouse"
JWT_FILE="${DATA_ROOT}/jwt.hex"
IPC_PATH="${DATA_ROOT}/reth.ipc"

RETH_BIN="/usr/local/bin/reth"
LIGHTHOUSE_BIN="/usr/local/bin/lighthouse"
RETH_SERVICE="eth-reth"
LIGHTHOUSE_SERVICE="eth-lighthouse"

RUN_USER="${RUN_USER:-${SUDO_USER:-$(id -un)}}"
RETH_VERSION="${RETH_VERSION:-}"
LIGHTHOUSE_VERSION="${LIGHTHOUSE_VERSION:-}"

# auto: 若快照已生成 reth.toml 则沿用，否则默认 --minimal
RETH_PROFILE="${RETH_PROFILE:-auto}"
CHECKPOINT_SYNC_URL="${CHECKPOINT_SYNC_URL:-https://mainnet.checkpoint.sigp.io}"

# MEV 低延迟 + 控 AWS 出站流量默认参数（可随时传环境变量覆盖）
RETH_NAT="${RETH_NAT:-publicip}"
RETH_MAX_OUTBOUND_PEERS="${RETH_MAX_OUTBOUND_PEERS:-80}"
RETH_MAX_INBOUND_PEERS="${RETH_MAX_INBOUND_PEERS:-5}"
RETH_MAX_TX_REQS="${RETH_MAX_TX_REQS:-512}"
RETH_MAX_TX_REQS_PEER="${RETH_MAX_TX_REQS_PEER:-4}"
RETH_MAX_TX_PENDING_FETCH="${RETH_MAX_TX_PENDING_FETCH:-51200}"
RETH_TX_INGRESS_POLICY="${RETH_TX_INGRESS_POLICY:-All}"
RETH_TX_PROPAGATION_POLICY="${RETH_TX_PROPAGATION_POLICY:-None}"
RETH_TXPOOL_PENDING_COUNT="${RETH_TXPOOL_PENDING_COUNT:-15000}"
RETH_TXPOOL_PENDING_SIZE="${RETH_TXPOOL_PENDING_SIZE:-80}" # MB
RETH_TXPOOL_BASEFEE_COUNT="${RETH_TXPOOL_BASEFEE_COUNT:-8000}"
RETH_TXPOOL_QUEUED_COUNT="${RETH_TXPOOL_QUEUED_COUNT:-8000}"
RETH_TXPOOL_VALIDATION_TASKS="${RETH_TXPOOL_VALIDATION_TASKS:-4}"
RETH_TXPOOL_MAX_PENDING_NOTIF="${RETH_TXPOOL_MAX_PENDING_NOTIF:-2048}"
RETH_CROSS_BLOCK_CACHE_MB="${RETH_CROSS_BLOCK_CACHE_MB:-24576}"
RETH_ROCKSDB_BLOCK_CACHE="${RETH_ROCKSDB_BLOCK_CACHE:-8GB}"
RETH_RPC_MAX_BLOCKING_IO="${RETH_RPC_MAX_BLOCKING_IO:-1024}"
RETH_RPC_CACHE_MAX_BLOCKS="${RETH_RPC_CACHE_MAX_BLOCKS:-5000}"
RETH_RPC_CACHE_MAX_RECEIPTS="${RETH_RPC_CACHE_MAX_RECEIPTS:-5000}"
RETH_RPC_CACHE_MAX_DB_REQS="${RETH_RPC_CACHE_MAX_DB_REQS:-2048}"

LIGHTHOUSE_TARGET_PEERS="${LIGHTHOUSE_TARGET_PEERS:-80}"
LIGHTHOUSE_BLOCK_CACHE_SIZE="${LIGHTHOUSE_BLOCK_CACHE_SIZE:-256}"
LIGHTHOUSE_HOT_HDIFF_CACHE_SIZE="${LIGHTHOUSE_HOT_HDIFF_CACHE_SIZE:-8}"
LIGHTHOUSE_EPOCHS_PER_MIGRATION="${LIGHTHOUSE_EPOCHS_PER_MIGRATION:-4}"

RPC_BIND_ADDR="${RPC_BIND_ADDR:-127.0.0.1}"
# ======================================================================

log()  { echo -e "\033[1;32m[INFO]\033[0m $*"; }
warn() { echo -e "\033[1;33m[WARN]\033[0m $*"; }
err()  { echo -e "\033[1;31m[ERROR]\033[0m $*" >&2; exit 1; }

detect_arch_triple() {
  case "$(uname -m)" in
    x86_64|amd64)  echo "x86_64-unknown-linux-gnu" ;;
    aarch64|arm64) echo "aarch64-unknown-linux-gnu" ;;
    *)             err "不支持的 CPU 架构: $(uname -m)" ;;
  esac
}

get_latest_github_tag() {
  local repo="$1"
  local final_url tag
  final_url="$(curl -fsSLI -o /dev/null -w '%{url_effective}' "https://github.com/${repo}/releases/latest")"
  tag="${final_url##*/}"
  [[ "${tag}" =~ ^v[0-9] ]] || err "获取 ${repo} 最新版本失败（得到: ${tag}）"
  echo "${tag}"
}

init_env() {
  mkdir -p "${RETH_DATA_DIR}" "${LIGHTHOUSE_DATA_DIR}"
  if [[ ! -f "${JWT_FILE}" ]]; then
    log "生成 EL/CL 通信 JWT 密钥: ${JWT_FILE}"
    openssl rand -hex 32 | tr -d "\n" > "${JWT_FILE}"
    chmod 644 "${JWT_FILE}"
  fi
}

install_binaries() {
  command -v curl >/dev/null 2>&1 || err "请先安装 curl"
  command -v tar  >/dev/null 2>&1 || err "请先安装 tar"

  local arch_triple
  arch_triple="$(detect_arch_triple)"
  TMP_DIR="$(mktemp -d)"
  trap 'rm -rf "${TMP_DIR:-}"' EXIT

  local r_ver="${RETH_VERSION}"
  [[ -z "${r_ver}" ]] && r_ver="$(get_latest_github_tag "paradigmxyz/reth")"
  local r_url="https://github.com/paradigmxyz/reth/releases/download/${r_ver}/reth-${r_ver}-${arch_triple}.tar.gz"
  log "正在下载 Reth ${r_ver} (${arch_triple})..."
  curl -fL --progress-bar "${r_url}" -o "${TMP_DIR}/reth.tar.gz"
  tar -xzf "${TMP_DIR}/reth.tar.gz" -C "${TMP_DIR}"
  sudo install -m 0755 "${TMP_DIR}/reth" "${RETH_BIN}"

  local l_ver="${LIGHTHOUSE_VERSION}"
  [[ -z "${l_ver}" ]] && l_ver="$(get_latest_github_tag "sigp/lighthouse")"
  local l_url="https://github.com/sigp/lighthouse/releases/download/${l_ver}/lighthouse-${l_ver}-${arch_triple}.tar.gz"
  log "正在下载 Lighthouse ${l_ver} (${arch_triple})..."
  curl -fL --progress-bar "${l_url}" -o "${TMP_DIR}/lighthouse.tar.gz"
  tar -xzf "${TMP_DIR}/lighthouse.tar.gz" -C "${TMP_DIR}"
  sudo install -m 0755 "${TMP_DIR}/lighthouse" "${LIGHTHOUSE_BIN}"

  log "安装完成！验证版本："
  "${RETH_BIN}" --version
  "${LIGHTHOUSE_BIN}" --version
}

download_snapshot_reth() {
  [[ -x "${RETH_BIN}" ]] || err "未检测到 ${RETH_BIN}，请先执行: $0 install"
  mkdir -p "${RETH_DATA_DIR}"
  if [[ -f "${RETH_DATA_DIR}/db/mdbx.dat" ]]; then
    err "检测到 ${RETH_DATA_DIR}/db/mdbx.dat 已存在，为防止误覆盖已中止。"
  fi

  local mode="${1:-minimal}"
  local profile_flag="--minimal"
  case "${mode}" in
    minimal) profile_flag="--minimal" ;;
    full)    profile_flag="--full" ;;
    archive) profile_flag="--archive" ;;
    *)       err "不支持的快照模式: ${mode}（可选: minimal | full | archive）" ;;
  esac

  log "开始拉取 Reth [${mode}] 官方快照至 ${RETH_DATA_DIR}（默认支持断点续传）..."
  "${RETH_BIN}" download \
    --chain mainnet \
    --datadir "${RETH_DATA_DIR}" \
    "${profile_flag}" \
    -y

  log "Reth [${mode}] 快照下载解压完成！接下来执行: $0 start"
}

start_nodes() {
  [[ -x "${RETH_BIN}" ]]       || err "未检测到 ${RETH_BIN}，请先执行: $0 install"
  [[ -x "${LIGHTHOUSE_BIN}" ]] || err "未检测到 ${LIGHTHOUSE_BIN}，请先执行: $0 install"
  init_env

  local extra_reth_args=""
  case "${RETH_PROFILE}" in
    minimal) extra_reth_args="--minimal " ;;
    full)    extra_reth_args="--full " ;;
    archive) extra_reth_args="" ;;
    auto)
      if [[ -f "${RETH_DATA_DIR}/reth.toml" ]]; then
        log "检测到快照生成的 ${RETH_DATA_DIR}/reth.toml，将自动沿用对应裁剪配置。"
      else
        extra_reth_args="--minimal "
      fi
      ;;
    *) err "无效的 RETH_PROFILE: ${RETH_PROFILE}" ;;
  esac

  log "配置 systemd 服务 (${RETH_SERVICE}.service / ${LIGHTHOUSE_SERVICE}.service)..."

  sudo tee "/etc/systemd/system/${RETH_SERVICE}.service" >/dev/null <<EOF
[Unit]
Description=Ethereum Execution Client (Reth - AWS MEV)
After=network-online.target
Wants=network-online.target

[Service]
User=${RUN_USER}
Group=${RUN_USER}
Type=simple
Restart=on-failure
RestartSec=5
TimeoutStopSec=300
KillSignal=SIGTERM
LimitNOFILE=1048576
Nice=-5
IOSchedulingClass=best-effort
IOSchedulingPriority=1
CPUWeight=150
ExecStart=${RETH_BIN} node \\
  --chain mainnet \\
  --datadir ${RETH_DATA_DIR} ${extra_reth_args}\\
  --port 30303 \\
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
Description=Ethereum Consensus Client (Lighthouse - AWS MEV)
After=network-online.target ${RETH_SERVICE}.service
Wants=network-online.target

[Service]
User=${RUN_USER}
Group=${RUN_USER}
Type=simple
Restart=on-failure
RestartSec=5
TimeoutStopSec=120
KillSignal=SIGTERM
LimitNOFILE=1048576
Nice=5
IOSchedulingClass=best-effort
IOSchedulingPriority=6
CPUWeight=60
IOWeight=50
ExecStart=${LIGHTHOUSE_BIN} bn \\
  --network mainnet \\
  --datadir ${LIGHTHOUSE_DATA_DIR} \\
  --execution-endpoint http://127.0.0.1:8551 \\
  --execution-jwt ${JWT_FILE} \\
  --checkpoint-sync-url ${CHECKPOINT_SYNC_URL} \\
  --http \\
  --http-address ${RPC_BIND_ADDR} \\
  --http-port 5052 \\
  --port 9000 \\
  --quic-port 9001 \\
  --target-peers ${LIGHTHOUSE_TARGET_PEERS} \\
  --disable-upnp \\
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
  sudo systemctl enable --now "${RETH_SERVICE}"
  for _ in $(seq 1 30); do
    [[ -S "${IPC_PATH}" ]] && break
    sleep 0.5
  done
  sudo systemctl enable --now "${LIGHTHOUSE_SERVICE}"

  log "原生 ETH MEV 节点已通过 systemd 启动！"
  log "  IPC Socket (Bot 首选): ${IPC_PATH}"
  log "  WS RPC               : ws://${RPC_BIND_ADDR}:8546"
  log "  HTTP RPC             : http://${RPC_BIND_ADDR}:8545"
  log "  Beacon API           : http://${RPC_BIND_ADDR}:5052"
}

stop_nodes() {
  log "正在优雅停机..."
  sudo systemctl stop "${LIGHTHOUSE_SERVICE}" 2>/dev/null || true
  sudo systemctl stop "${RETH_SERVICE}" 2>/dev/null || true
  log "节点已安全停止。"
}

check_status() {
  echo "================ systemd 服务状态 ================"
  echo "eth-reth       : $(systemctl is-active "${RETH_SERVICE}" 2>/dev/null || true)"
  echo "eth-lighthouse : $(systemctl is-active "${LIGHTHOUSE_SERVICE}" 2>/dev/null || true)"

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
}

case "${1:-}" in
  install)       install_binaries ;;
  snapshot-reth) download_snapshot_reth "${2:-minimal}" ;;
  start)         start_nodes ;;
  stop)          stop_nodes ;;
  restart)       stop_nodes && start_nodes ;;
  status)        check_status ;;
  logs)
    case "${2:-reth}" in
      reth|el)       sudo journalctl -u "${RETH_SERVICE}" -f -n 100 --no-hostname ;;
      lighthouse|cl) sudo journalctl -u "${LIGHTHOUSE_SERVICE}" -f -n 100 --no-hostname ;;
      *)             err "用法: $0 logs [reth|lighthouse]" ;;
    esac
    ;;
  *)
    echo "用法: $0 {install | snapshot-reth [minimal|full|archive] | start | stop | restart | status | logs [reth|lighthouse]}"
    exit 1
    ;;
esac
