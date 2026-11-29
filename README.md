# Cloudflare 代理（橙色云朵）默认就能处理以下 HTTP/HTTPS 端口，回源时也会自动连接这些端口，不需要在 CF 上做专门的“打通”操作：

HTTP：80, 8080, 8880, 2052, 2082, 2086, 2095

HTTPS：443, 2053, 2083, 2087, 2096, 8443

不过要留意，部分非标准端口（如 8080、8443 等）虽然能回源，但 CDN 缓存可能会被禁用，流量会直接透传。


# vps_optimize

一款兼容主流 Linux 发行版（Debian / Ubuntu / CentOS / RHEL / Rocky / AlmaLinux / Fedora / Alpine / Arch / openSUSE）的 **VPS 一键初始化与网络性能优化脚本**，基于 POSIX `sh` 编写，无需预装 `bash`。

## 一键运行

### 方式一：下载到本地后运行（推荐）

使用 `curl`：

```bash
curl -fsSL https://raw.githubusercontent.com/jamesszg/vps_optimize/main/vps_optimize.sh -o vps_optimize.sh && chmod +x vps_optimize.sh && sudo ./vps_optimize.sh
```

使用 `wget`：

```bash
wget -qO vps_optimize.sh https://raw.githubusercontent.com/jamesszg/vps_optimize/main/vps_optimize.sh && chmod +x vps_optimize.sh && sudo ./vps_optimize.sh
```

> 如果当前已是 `root` 用户（或精简镜像未安装 `sudo`），将末尾的 `sudo ./vps_optimize.sh` 替换为 `./vps_optimize.sh` 即可。

### 方式二：管道直接运行

使用 `curl`：

```bash
curl -fsSL https://raw.githubusercontent.com/jamesszg/vps_optimize/main/vps_optimize.sh | sudo sh
```

使用 `wget`：

```bash
wget -qO- https://raw.githubusercontent.com/jamesszg/vps_optimize/main/vps_optimize.sh | sudo sh
```

> 脚本内交互输入通过 `/dev/tty` 读取，因此使用管道方式也可以正常完成密码、SSH 端口与防火墙的交互确认；无 `sudo` 时将 `sudo sh` 改为 `sh`。

---

## 常用参数

| 参数 | 说明 |
| --- | --- |
| *(无参数)* | 完整执行：1) root 密码 → 2) SSH 配置 → 3) 防火墙配置 → 4) BBR + High-BDP 优化 |
| `--network-only` | 跳过交互式可用性配置，仅执行 BBR + High-BDP 网络性能优化 |
| `--uninstall` | 移除脚本生成的 `/etc/sysctl.d/99-bbr-high-bdp.conf` 与 `/etc/modules-load.d/99-bbr.conf` 并重载 sysctl（保留 root/SSH/防火墙修改） |
| `-h`, `--help` | 查看命令行帮助 |

只执行网络优化示例：

```bash
curl -fsSL https://raw.githubusercontent.com/jamesszg/vps_optimize/main/vps_optimize.sh | sudo sh -s -- --network-only
```

---

## 功能说明

### 1. 检查并配置 `root` 用户与密码
- 检查 `/etc/passwd` 中 `root` 的登录 Shell（若为 `nologin`/`false` 会自动修复为 `/bin/bash`、`/bin/ash` 或 `/bin/sh`）。
- 检查 `/etc/shadow` 中 `root` 是否锁定或未设置密码。
- 隐藏回显交互输入并二次确认 `root` 新密码（若已有密码，直接回车可保留原密码），自动解锁并更新密码。

### 2. 检查并配置 SSH
- 自动启用：
  - `PubkeyAuthentication yes`（允许公钥登录）
  - `PermitRootLogin yes`（允许 root 登录）
  - `PasswordAuthentication yes`（允许密码登录）
- 交互修改 SSH 端口（`1-65535`，直接回车保持当前端口）。
- 兼容处理 `/etc/ssh/sshd_config.d/*.conf` 覆盖（如 `50-cloud-init.conf`）及多 `Port` 叠加问题、Ubuntu 22.10+/24.04 的 `ssh.socket` 端口覆盖、RHEL/CentOS/Rocky/Alma 的 SELinux `ssh_port_t` 放行。
- 重启 SSH 服务前先执行 `sshd -t` 校验配置，校验失败自动从 `.bak.<时间戳>` 备份回滚。

### 3. 检查防火墙并选择是否开放所有端口
- 自动检测 `ufw`、`firewalld`、`nftables`、`iptables` / `ip6tables` 状态。
- 交互询问是否开放所有端口（`[y/N]`）：
  - **选择 `y`**：停用/关闭拦截规则，并将 `iptables` / `ip6tables` 的 `INPUT`/`OUTPUT` 设为 `ACCEPT`（若检测到 Docker 正在运行，保留 `FORWARD`/`DOCKER` 链以免影响容器网络；若存在 `netfilter-persistent` 则自动持久化）。
  - **选择 `N`（默认）**：保留现有防火墙，并自动在活跃防火墙中放行本次配置的 SSH 端口，防止失联。

### 4. BBR + High-BDP 网络性能优化
- 自动检测发行版、虚拟化环境（OpenVZ/只读容器会提前提示退出）及内核版本（`>= 4.9` 启用 `bbr`，低于 `4.9` 或未内置时自动跳过 BBR 并继续应用其余 TCP 参数）。
- 自动加载并持久化 `tcp_bbr` 与队列调度 `fq`（若精简内核缺失 `fq` 则自动回退至 `fq_codel`）。
- 自动注释 `/etc/sysctl.conf` 中可能覆盖的同名旧参数（操作前自动备份），写入 `/etc/sysctl.d/99-bbr-high-bdp.conf` 并立即生效。
- 默认收发缓冲区上限为 **32 MiB**（当 VPS 总内存 `< 512 MiB` 时自动封顶为 **16 MiB** 以降低 OOM 风险），并启用 `tcp_notsent_lowat = 16384`、`tcp_fastopen = 3`、`tcp_mtu_probing = 1`、`tcp_slow_start_after_idle = 0` 等高 BDP 低延迟参数。

---

## 注意事项

1. 请使用 `root` 或具备 `sudo` 权限的用户运行。
2. 如果在脚本中修改了 SSH 端口，请**不要立即关闭当前 SSH 会话**，先新开终端确认新端口和密钥/密码均能正常登录后再断开旧连接；若使用阿里云、腾讯云、AWS、GCP、Oracle Cloud 等云厂商，还需确保云控制台**安全组 / 入站规则**已放行对应端口。
3. 本仓库中的 `vps_optimize.sh` 仅针对 Linux 服务器；若在 OpenVZ 或无特权容器中运行，内核参数与模块通常无法修改。
