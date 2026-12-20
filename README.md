# eth-node

原生 Linux (`systemd`) 以太坊主网执行层 (**Reth**) + 共识层 (**Lighthouse**) 一键部署与运维脚本，包含两套场景脚本：

- `start_home_cn_reth.sh`：**国内家宽防封一键版**（适配 Ubuntu 26.04 / i9-13900KF / 48GB DDR5 / 4TB NVMe / 无公网 IP CGNAT / 防 PCDN 封宽带 / 支持同机 MEV Bot 直读 MDBX 与 IPC）。
- `start_aws_mev_reth.sh`：**海外云主机 / AWS 高配 MEV 节点版**（适配大内存公网机房节点）。

---

## 国内家宽一键启动（推荐）

建议先将 4TB NVMe 挂载到 `/data`（或通过 `DATA_ROOT` 指定路径），并在 `tmux` 会话中运行，防止拉取快照期间 SSH 断开：

```bash
git clone https://github.com/billionairiam/eth-node.git
cd eth-node
chmod +x start_home_cn_reth.sh

# 一键完成：依赖安装 -> BBR 内核优化 -> 安装 Reth/Lighthouse ->
# 拉取 minimal 快照（~285GB，16 并发断点续传）-> 开启 2Mbps 公网上行硬限速 ->
# 自动选最快 Checkpoint Sync 源 -> 启动服务并打印状态
./start_home_cn_reth.sh up
```

### 常用启动变体

```bash
# 1. 国内下载 GitHub / 快照慢时挂代理（拉快照请务必使用不限流/大流量代理）
PROXY_URL=http://127.0.0.1:7890 ./start_home_cn_reth.sh up

# 2. 自定义 NVMe 挂载目录与上行硬限速（单位 Mbps，2 Mbps = 250 KB/s）
DATA_ROOT=/mnt/nvme/ethereum UPLOAD_LIMIT_MBIT=2 ./start_home_cn_reth.sh up

# 3. 已有快照或中途断网，重跑同一条 up 命令即可自动断点续传/跳过已完成步骤
./start_home_cn_reth.sh up
```

---

## 核心特性（防封宽带 + 快速同步 + MEV 兼容）

1. **双层防 PCDN 封宽带**：
   - **应用层降上行与 UDP**：Reth 默认 `--nat none`、`--max-outbound-peers 16`、`--max-inbound-peers 0`、`--tx-propagation-policy None`、`--disable-tx-gossip`；Lighthouse 默认 `--target-peers 16`、`--disable-quic`（关闭 UDP 9001）、`--disable-enr-auto-update`、`--disable-light-client-server`。
   - **内核层物理硬封顶**：节点独立运行在系统用户 `ethnode` 下，通过 `nftables`（`meta skuid` 写 `TC classid`，**不改 `fwmark`**，不与 Clash/WireGuard/Tailscale 冲突）+ `tc` HTB 精准将 `ethnode` 的公网出站封顶在 `2 Mbps`（24h 理论上限 <= 21.6GB，实际常在 3~10GB/天），且**完全不限速本机其他软件和普通用户运行的 MEV Bot 发单**。
2. **断点续传高速同步**：
   - 使用 Reth 官方 `minimal` 快照（约 285GB），开启 `--resumable=true --download-concurrency 16`，中断后直接重跑自动续传；
   - 自动探测并挑选国内可用的 Lighthouse Checkpoint Sync 源（`sigp.io` / `beaconstate.info` / `attestant.io` / `beaconcha.in`）。
3. **同机 MEV 引擎兼容**：
   - 自动为 `/data/ethereum/reth` 与 `db/` 配置 `ethnode` 组权限（`2770`），并将当前登录用户加入 `ethnode` 组，普通用户下的 MEV Bot 可直接只读 mmap `mdbx.dat`（含 `mdbx.lck`）及访问 `/data/ethereum/reth.ipc`；systemd 服务请加 `SupplementaryGroups=ethnode`。
   - 48GB 内存默认按同机跑 Bot 预留了缓存配比（`RETH_CROSS_BLOCK_CACHE_MB=4096`、`RETH_ROCKSDB_BLOCK_CACHE=2GB`）。

---

## 常用运维命令

```bash
# 查看同步进度、Peer 数、以及 tc 统计的真实公网外发流量（不含本机/局域网）
./start_home_cn_reth.sh status

# 查看实时日志
./start_home_cn_reth.sh logs reth
./start_home_cn_reth.sh logs lighthouse

# 调整或关闭内核级上行硬限速
./start_home_cn_reth.sh limit-upload 1.5
./start_home_cn_reth.sh unlimit-upload

# 停止 / 重启（夜间无需 24h 挂机时可停机进一步降低风控概率）
./start_home_cn_reth.sh stop
./start_home_cn_reth.sh restart

# 若通过海外单隧道运行且需要监听公开 mempool
RETH_DISABLE_TX_GOSSIP=false RETH_MAX_OUTBOUND_PEERS=35 ./start_home_cn_reth.sh restart
```

---

## 注意事项

- **硬件建议（i9-13900KF）**：请确认主板 BIOS 已更新至 Intel `0x129` / `0x12B` 及以上微码，使用 Intel Default Settings 并将 PL1/PL2 限制在 `125W~180W`，保证 7×24 长期稳定运行。
- **网络安全**：RPC 默认仅监听 `127.0.0.1`（`8545`/`8546`/`5052`），切勿将 RPC 端口映射到公网；异地访问请使用 Tailscale / WireGuard / SSH 隧道。
