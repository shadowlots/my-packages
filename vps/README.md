# VPS 侧入库签名与发布部署指南（Rootless Podman + 三账号离线隔离版）

本目录采用 **三账号权限隔离 + Rootless Podman（无 Docker / 无 root 提权面）+ 解析与签名进程拆分 + 离线断网签名** 的高安全模型：

| 账号 | 职责 | 容器 / 网络 | 生产私钥 (`keys/`) |
| :--- | :--- | :--- | :---: |
| **`pkg-upload`** | GHA `rrsync -wo` 上传 | 无容器；`authorized_keys` 锁死只写 `incoming/` | ❌ 不可见 |
| **`pkg-indexer`** | 包校验、解析、生成临时索引 | **Rootless Podman**，`PrivateNetwork=yes` + `--network=none` | ❌ 不可见（`InaccessiblePaths` + `0700`） |
| **`pkg-signer`** | 仅对 `staging/` 中的索引文件签名 | **Rootless Podman**，`PrivateNetwork=yes` + `--network=none` | ✅ **唯一只读可见** |

- `pkg-ingest.path` 监听 `/srv/pkg-repo/incoming/.ingest-trigger` → 启动 **`pkg-indexer.service`**；
- 仅当 `pkg-indexer.service` 成功退出后，通过 systemd `OnSuccess=` 自动触发 **`pkg-signer.service`**；
- **签名进程永远不解析任何 `.apk`/`.deb` 包体，且在 systemd 和 Podman 两层均彻底断网**。

## 目录布局与权限（`/srv/pkg-repo`）

```text
/srv/pkg-repo/                  (root:root                 0755)
├── incoming/                   (pkg-upload:pkg-incoming   2770)  # pkg-upload 写；pkg-indexer 读删
├── staging/                    (pkg-indexer:pkg-pipeline  2770)  # pkg-indexer 写临时索引；pkg-signer 读删
├── state/                      (pkg-indexer:pkg-indexer   0700)  # reprepro db/conf 与解析锁
├── state-signer/               (pkg-signer:pkg-signer     0700)  # 签名锁
├── keys/                       (pkg-signer:pkg-signer     0700)  # 生产私钥，仅 pkg-signer 可读
│   ├── openwrt-apk-v3.pem
│   ├── alpine-apk-v2.rsa
│   └── gnupg/
└── public/                     (pkg-indexer:pkg-pipeline  2775)  # Nginx (www-data) 只读根目录
    ├── keys/                   (pkg-signer:www-data       0755)  # 导出的公钥
    ├── openwrt/25.12/aarch64_cortex-a53/
    ├── alpine/...
    └── apt/...
```

## 1. VPS 端一次性初始化

### 安装前置依赖（不再需要 Docker）
```bash
sudo apt update
sudo apt install -y podman uidmap slirp4netns rsync openssl nginx
```
> 若之前安装过 Docker 仅用于本项目，可将 `pkg-signer` 从 `docker` 组移除（`sudo gpasswd -d pkg-signer docker`）。

### 创建三套隔离账号与目录权限

```bash
# 1. 创建隔离组与三个账号（pkg-indexer / pkg-signer 需有 home 目录和 subuid/subgid 供 rootless podman 使用）
sudo groupadd -f pkg-incoming
sudo groupadd -f pkg-pipeline

sudo useradd -m -s /bin/sh -g pkg-incoming pkg-upload 2>/dev/null || sudo usermod -g pkg-incoming pkg-upload
sudo useradd -m -s /usr/sbin/nologin pkg-indexer 2>/dev/null || true
sudo useradd -m -s /usr/sbin/nologin pkg-signer 2>/dev/null || true

sudo usermod -aG pkg-incoming,pkg-pipeline pkg-indexer
sudo usermod -aG pkg-pipeline pkg-signer

# 确保 pkg-indexer 和 pkg-signer 具备 rootless podman 所需的 subuid/subgid
grep -q '^pkg-indexer:' /etc/subuid || sudo usermod --add-subuids 200000-265535 --add-subgids 200000-265535 pkg-indexer
grep -q '^pkg-signer:'  /etc/subuid || sudo usermod --add-subuids 300000-365535 --add-subgids 300000-365535 pkg-signer

# 2. 创建目录并设置最小权限
sudo mkdir -p /srv/pkg-repo/{incoming,staging,state/apt,state-signer,keys,public/keys}
sudo chown root:root /srv/pkg-repo && sudo chmod 0755 /srv/pkg-repo
sudo chown pkg-upload:pkg-incoming /srv/pkg-repo/incoming && sudo chmod 2770 /srv/pkg-repo/incoming
sudo chown pkg-indexer:pkg-pipeline /srv/pkg-repo/staging && sudo chmod 2770 /srv/pkg-repo/staging
sudo chown -R pkg-indexer:pkg-indexer /srv/pkg-repo/state && sudo chmod 0700 /srv/pkg-repo/state
sudo chown -R pkg-signer:pkg-signer /srv/pkg-repo/keys /srv/pkg-repo/state-signer
sudo chmod 0700 /srv/pkg-repo/keys /srv/pkg-repo/state-signer
sudo chown -R pkg-indexer:pkg-pipeline /srv/pkg-repo/public && sudo chmod 2775 /srv/pkg-repo/public
sudo chown -R pkg-signer:www-data /srv/pkg-repo/public/keys && sudo chmod 0755 /srv/pkg-repo/public/keys

# 3. 安装脚本
sudo install -m 0755 vps/pkg-index.sh /usr/local/bin/pkg-index
sudo install -m 0755 vps/pkg-sign.sh /usr/local/bin/pkg-sign
sudo install -m 0755 vps/init-keys.sh /usr/local/bin/pkg-init-keys

# 4. 以 pkg-signer 身份初始化签名密钥（已有密钥会自动跳过）
sudo -u pkg-signer /usr/local/bin/pkg-init-keys

# 5. 预拉取离线容器镜像到 pkg-indexer 和 pkg-signer 各自的 rootless podman 仓库
# 仅 OpenWrt 25.12 用默认参数；如需同时支持 Alpine v2 和 Debian/Ubuntu APT 加 --all
sudo bash vps/prepare-images.sh
```

### 配置 `pkg-upload` 的受限 SSH（`rrsync -wo`）

在 `/home/pkg-upload/.ssh/authorized_keys` 中锁死只写 `incoming/`：
```text
restrict,command="/usr/bin/rrsync -wo /srv/pkg-repo/incoming" ssh-ed25519 AAAA... gha-pkg-upload
```

### 启用 `systemd.path` + 解析/签名串联服务

```bash
# 如之前启过旧版 pkg-ingest.service，先移除
sudo systemctl disable --now pkg-ingest.path 2>/dev/null || true
sudo rm -f /etc/systemd/system/pkg-ingest.service /usr/local/bin/pkg-ingest

sudo cp vps/systemd/pkg-ingest.path vps/systemd/pkg-indexer.service vps/systemd/pkg-signer.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now pkg-ingest.path
```

查看解析与签名日志：
```bash
journalctl -u pkg-indexer.service -u pkg-signer.service -f
```

## 2. Nginx + Cloudflare Tunnel

[vps/nginx-pkg-repo.conf](nginx-pkg-repo.conf) 配置不变（仅监听 `127.0.0.1:8080` 给 `cloudflared` 转发）。

## 3. 客户端接入（OpenWrt 25.12 `@personal` 锁定来源）

```sh
wget -O /etc/apk/keys/personal-repo-openwrt.pem \
  https://packages.shadowlot.me/keys/personal-repo-openwrt.pem

echo "@personal https://packages.shadowlot.me/openwrt/25.12/aarch64_cortex-a53/packages.adb" \
  >> /etc/apk/repositories.d/customfeeds.list

apk update
apk add tailscale@personal
```
