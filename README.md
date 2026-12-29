# Personal Package CI/CD

基于 **GitHub Actions 构建打包 → SSH/rsync 上传海外 VPS → VPS 本地签名并生成仓库索引 → Cloudflare Tunnel 发布** 的个人软件包流水线。

## 目录结构

```text
.
├── .github/workflows/
│   ├── _upload.yml                 # 通用复用上传 workflow (rrsync 受限只写上传)
│   ├── pkg-tailscale-openwrt.yml   # Tailscale (OpenWrt 25.12 aarch64_cortex-a53)
│   └── pkg-derper-debian.yml       # Tailscale DERP Server (Debian amd64)
├── packages/
│   ├── tailscale-openwrt/
│   │   ├── pkg.env                 # PKG_RELEASE 版本号管理
│   │   ├── build.sh                # Tailscale multicall 编译与 APK v3 打包脚本
│   │   └── files/                  # OpenWrt 25.12 官方 procd / UCI 配置
│   └── derper-debian/
│       ├── pkg.env                 # PKG_RELEASE 版本号管理
│       ├── build.sh                # derper 静态编译与 nfpm .deb 打包脚本
│       ├── nfpm.yaml               # Debian 打包元数据
│       ├── files/                  # derper.service / derper.default
│       └── scripts/                # postinstall / preremove
└── vps/
    ├── init-keys.sh                # VPS 签名密钥初始化 (pkg-signer)
    ├── prepare-images.sh           # 预拉取离线 Rootless Podman 镜像
    ├── pkg-index.sh                # 解析与索引进程 (pkg-indexer，无私钥、断网)
    ├── pkg-sign.sh                 # 纯签名进程 (pkg-signer，仅见私钥、断网)
    ├── nginx-pkg-repo.conf         # 本地 127.0.0.1:8080 静态发布配置
    ├── systemd/                    # pkg-ingest.path -> pkg-indexer -> pkg-signer
    └── README.md                   # VPS Rootless Podman 三账号隔离部署指南
```

## GitHub Secrets / Variables 配置

在仓库 **Settings → Secrets and variables → Actions** 中配置：

### Secrets（上传到 VPS 时需要）

| 名称 | 必填 | 说明 |
| :--- | :---: | :--- |
| `VPS_HOST` | 是 | VPS IP 或域名（SSH 直连地址） |
| `VPS_USER` | 是 | 受限上传账号（建议 `pkg-upload`，`rrsync -wo` 锁死在 `incoming/`） |
| `VPS_SSH_KEY` | 是 | 对应的专用 SSH 私钥 |
| `VPS_SSH_KNOWN_HOSTS` | 是 | `ssh-keyscan` 输出的主机公钥（强制校验，防 MITM） |
| `VPS_PORT` | 否 | SSH 端口，默认 `22` |

> 安全建议：可将 workflow 中引用的第三方 Actions（如 `actions/checkout`）通过 Dependabot/Renovate 固定到完整 commit SHA，并开启 `main` 分支保护。

### Variables（可选）

| 名称 | 说明 |
| :--- | :--- |
| `REPO_BASE_URL` | 对外仓库基础 URL（如 `https://pkg.example.com`），用于定时构建跳过已发布版本 |

## 首个包验证：OpenWrt 25.12 Tailscale

`pkg-tailscale-openwrt.yml` 针对 **OpenWrt 25.12 (`aarch64_cortex-a53`)**：
- 使用 `./tool/go run ./cmd/featuretags --min --add=osrouter,cli,health,gro,listenrawdisco,advertiseroutes,useroutes,nattraversal,tailnetlock,advertiseexitnode` 并启用 `ts_include_cli`（multicall 单二进制，`/usr/sbin/tailscale -> tailscaled`），**不使用 UPX**。
- 使用 `alpine:3.23` 中的 `apk-tools` v3 (`apk mkpkg`) 生成 OpenWrt 25.12 原生兼容的 **APK v3** 包（未签名，待 VPS 侧用 `apk adbsign` / `apk mkndx` 签名并生成 `packages.adb`）。

### 尚未配置 VPS 时的快速测试
1. 推送仓库到 GitHub 后，打开 **Actions → Build tailscale (OpenWrt 25.12 aarch64_cortex-a53)**。
2. 点击 **Run workflow**，勾选 **`skip_upload: true`**。
3. 构建完成后下载 Artifact 中的 `tailscale-*.apk`，传到路由器上即可先测试本地安装：
   ```sh
   apk add --allow-untrusted ./tailscale-*.apk
   ```

## 新增其他软件包

1. 在 `packages/<name>/` 下放入对应的构建与打包配置（`.deb` / `.apk` / `.ipk` 均可）。
2. 新建 `.github/workflows/pkg-<name>.yml`，编译打包并上传 Artifact，最后调用 `./.github/workflows/_upload.yml` 指定对应的 `target-path`（例如 `apt/debian/bookworm/amd64` 或 `alpine/v3.22/x86_64`）。
