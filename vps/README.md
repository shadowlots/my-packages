# VPS 侧入库签名与发布部署指南（权限隔离加固版）

本目录采用 **双账号权限隔离 + `rrsync` 限制 + `systemd.path` 本地监听入库** 的安全模型：

- **`pkg-upload`**（仅给 GitHub Actions 用）：**不在 `docker` 组**、无法读取私钥 `keys/`、无法修改 `public/`；SSH `authorized_keys` 使用 `rrsync -wo` 锁死，只能向 `/srv/pkg-repo/incoming/` 写入文件，禁止交互式 shell 和任何远程命令执行。
- **`pkg-signer`**（本机入库签名服务账号）：无 SSH 登录权限（`nologin`），仅由 `systemd.path` 在本机监听 `/srv/pkg-repo/incoming/.ingest-trigger` 后触发 `/usr/local/bin/pkg-ingest` 执行签名与索引发布。

## 目录布局与权限（`/srv/pkg-repo`）

```text
/srv/pkg-repo/                 (root:pkg-repo      0755)
├── incoming/                  (pkg-upload:pkg-repo 2770)  # 仅 pkg-upload 可写，pkg-signer 可读删
├── keys/                      (pkg-signer:pkg-repo 0700)  # 私钥目录，仅 pkg-signer 可访问
│   ├── openwrt-apk-v3.pem
│   ├── alpine-apk-v2.rsa
│   └── gnupg/
├── state/                     (pkg-signer:pkg-repo 0700)  # reprepro db/conf 与锁文件，仅 pkg-signer 可访问
└── public/                    (pkg-signer:www-data 0755)  # Nginx 对外只读根目录
    ├── keys/                  # 导出的公钥，供客户端 curl 下载
    ├── openwrt/25.12/aarch64_cortex-a53/
    │   ├── tailscale-1.x.x-r1.apk
    │   └── packages.adb
    ├── alpine/...
    └── apt/...
```

## 1. VPS 端一次性初始化

### 前置依赖
- **Docker**（用于以 `alpine:3.23` 运行 `apk-tools` v3 的 `apk adbsign` / `apk mkndx`，以及 `alpine:3.22` 的 `abuild-sign`）
- **rsync**（含 `rrsync`；Debian/Ubuntu 一般在 `/usr/bin/rrsync` 或 `/usr/share/doc/rsync/scripts/rrsync`）
- **OpenSSL**、**Nginx**、**`cloudflared`**
- 如需托管 Debian/Ubuntu APT 仓库：`sudo apt install -y reprepro gnupg`

### 创建隔离账号与目录权限

```bash
# 1. 创建共享组与两个隔离账号
sudo groupadd -f pkg-repo
sudo useradd -m -s /bin/sh -g pkg-repo pkg-upload
sudo useradd -r -s /usr/sbin/nologin -g pkg-repo -G docker pkg-signer

# 2. 创建目录并严格设置权限
sudo mkdir -p /srv/pkg-repo/{incoming,keys,state/apt,public/keys}
sudo chown root:pkg-repo /srv/pkg-repo && sudo chmod 0755 /srv/pkg-repo
sudo chown pkg-upload:pkg-repo /srv/pkg-repo/incoming && sudo chmod 2770 /srv/pkg-repo/incoming
sudo chown -R pkg-signer:pkg-repo /srv/pkg-repo/keys /srv/pkg-repo/state
sudo chmod 0700 /srv/pkg-repo/keys /srv/pkg-repo/state
sudo chown -R pkg-signer:www-data /srv/pkg-repo/public && sudo chmod 0755 /srv/pkg-repo/public

# 3. 安装脚本
sudo install -m 0755 vps/pkg-ingest.sh /usr/local/bin/pkg-ingest
sudo install -m 0755 vps/init-keys.sh /usr/local/bin/pkg-init-keys

# 4. 以 pkg-signer 身份初始化签名密钥
sudo -u pkg-signer /usr/local/bin/pkg-init-keys
```

### 配置 `pkg-upload` 的受限 SSH（`rrsync -wo`）

确认 `rrsync` 路径（例如 `which rrsync`，若在 `/usr/share/doc/rsync/scripts/rrsync` 可复制到 `/usr/local/bin/rrsync` 并 `chmod +x`）：

```bash
sudo mkdir -p /home/pkg-upload/.ssh
sudo chmod 700 /home/pkg-upload/.ssh
```

在 `/home/pkg-upload/.ssh/authorized_keys` 中写入 GHA 专用公钥，并在公钥前加上严格限制：

```text
restrict,command="/usr/bin/rrsync -wo /srv/pkg-repo/incoming" ssh-ed25519 AAAA... gha-pkg-upload
```

```bash
sudo chown -R pkg-upload:pkg-repo /home/pkg-upload/.ssh
sudo chmod 600 /home/pkg-upload/.ssh/authorized_keys
```

> 在本地或 VPS 上获取主机公钥指纹，填入 GitHub Secret `VPS_SSH_KNOWN_HOSTS`（必填，禁用自动信任）：
> ```bash
> ssh-keyscan -p <SSH_PORT> -H <VPS_HOST>
> ```

### 启用 `systemd.path` 自动监听入库

```bash
sudo cp vps/systemd/pkg-ingest.service vps/systemd/pkg-ingest.path /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now pkg-ingest.path
```

（可选）在 `/etc/systemd/system/pkg-ingest.service` 中取消注释 `Environment="ALLOWED_PACKAGES=tailscale"` 开启包名白名单。

查看入库日志：
```bash
journalctl -u pkg-ingest.service -f
```

## 2. 配置 Nginx + Cloudflare Tunnel

```bash
sudo cp vps/nginx-pkg-repo.conf /etc/nginx/sites-available/pkg-repo
sudo ln -sf /etc/nginx/sites-available/pkg-repo /etc/nginx/sites-enabled/pkg-repo
sudo nginx -t && sudo systemctl reload nginx
```

在 Cloudflare Zero Trust → Networks → Tunnels 中添加 Public Hostname：
- Hostname: `pkg.example.com`
- Service: `http://127.0.0.1:8080`

## 3. 客户端接入示例

### OpenWrt 25.12 (`aarch64_cortex-a53`)

```sh
# 1. 下载公钥到 /etc/apk/keys/
wget -O /etc/apk/keys/personal-repo-openwrt.pem \
  https://pkg.example.com/keys/personal-repo-openwrt.pem

# 2. 添加自定义软件源
echo "https://pkg.example.com/openwrt/25.12/aarch64_cortex-a53/packages.adb" \
  >> /etc/apk/repositories.d/customfeeds.list

# 3. 更新索引并安装
apk update
apk add tailscale
```

### Debian / Ubuntu（配合 `unattended-upgrades`）

```bash
# 1. 下载 GPG 公钥
curl -fsSL https://pkg.example.com/keys/personal-repo-apt.gpg \
  | sudo tee /etc/apt/keyrings/personal-repo.gpg >/dev/null

# 2. 添加 deb822 源（以 debian bookworm 为例）
sudo tee /etc/apt/sources.list.d/personal-repo.sources >/dev/null <<'EOF'
Types: deb
URIs: https://pkg.example.com/apt/debian
Suites: bookworm
Components: main
Signed-By: /etc/apt/keyrings/personal-repo.gpg
EOF

sudo apt update
```

在 `/etc/apt/apt.conf.d/50unattended-upgrades` 中加入：
```text
Unattended-Upgrade::Allowed-Origins {
    "personal-repo:${distro_codename}";
};
```
