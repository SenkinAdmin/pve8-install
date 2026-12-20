# PVE 8.4 一键安装脚本

> 适用系统：**Debian 12 (bookworm) x86_64** ｜ 当前版本：**v1.1.0**（2026-12-20）  
> 项目地址：https://github.com/SenkinAdmin/pve8-install

在 Debian 12 上一键完成 **Proxmox VE 8.4** 安装，并附带内网虚拟网段（vmbr0 + DHCP + NAT 出网）与端口映射管理面板。单文件脚本、无外部依赖，支持重启后自动续跑。

## 功能模块

| 模块 | 名称 | 说明 |
| --- | --- | --- |
| 1 | 系统准备 | 切换国内/官方软件源、校验 PVE 密钥、配置主机名与 hosts、设置时区、升级系统 |
| 2 | 安装 PVE | 安装 PVE 内核与 proxmox-ve、自动重启续跑、清理 Debian 旧内核 |
| 3 | 创建虚拟网段 | 新建 vmbr0 内部网桥 + dnsmasq DHCP + NAT 出网，不动主机网络 |
| 4 | 端口映射面板 | Web 界面管理端口转发（默认 9999，首次登录强制改密），附 `pve-pf` 命令行 |

## 环境要求

- **Debian 12 (bookworm) amd64**，root 权限
- 根分区可用空间 ≥ 5GB（≥ 12GB 自动完整安装，含 ZFS 等可选组件）
- 需要运行 KVM 虚拟机时，宿主机需开启嵌套虚拟化（`/dev/kvm` 可用）
- 支持 **NAT 型 VPS**：模块 3 默认使用内部网桥 + NAT，不桥接物理网卡，可避免失联

## 快速开始

### 一键安装

```bash
wget -O pve-onekey.sh https://raw.githubusercontent.com/SenkinAdmin/pve8-install/main/pve-onekey.sh
chmod +x pve-onekey.sh
./pve-onekey.sh
```

运行后按提示选择功能模块（可多选）；直接回车使用默认值。

也可以从 [Releases](https://github.com/SenkinAdmin/pve8-install/releases) 页面下载 `pve-onekey.sh` 上传服务器运行。

### 全自动安装

```bash
./pve-onekey.sh --all --yes                 # 依次执行 1+2+3+4，全程无需确认
./pve-onekey.sh --only 1,2                  # 只装指定模块
./pve-onekey.sh --only 1,2 --mirror cn      # 指定软件源（默认 cn 中科大）
./pve-onekey.sh --check                     # 仅检查环境，不做任何改动
```

### 常用参数

| 参数 | 说明 |
| --- | --- |
| `--all` | 执行全部模块（1+2+3+4） |
| `--only 1,3` | 只执行指定模块 |
| `--mirror cn\|global\|system` | 软件源：中科大（默认）/ 官方 / 保持系统原源 |
| `--nat-cidr <CIDR>` | 虚拟网段，默认 `10.10.10.0/24` |
| `--gateway <IP>` | 网桥网关，默认取网段第一个可用地址 |
| `--web-port <端口>` | 端口映射面板端口，默认 `9999` |
| `--hostname <名称>` | 指定主机名（默认沿用当前主机名） |
| `--timezone <时区>` | 默认 `Asia/Shanghai` |
| `--bridge` | 桥接物理网卡（默认 NAT 模式，仅内部网桥） |
| `--yes` / `-y` | 跳过所有确认 |
| `--resume` | 内部使用：重启后自动续跑 |
| `--check` / `--help` | 环境检查 / 查看帮助 |

## 模块说明

### 1 系统准备

- 软件源三选一：大陆源（默认，Debian 与 PVE 均走中科大镜像）、海外源（官方 `deb.debian.org` + `download.proxmox.com`）、保持系统原源
- 下载并校验 PVE 8 签名密钥（SHA-512），移除会导致 `apt update` 401 的 `pve-enterprise` 源
- 主机名配置为 `xxx.lan`，在 `/etc/hosts` 中绑定真实 IP（避免 `pve-cluster` 因回环解析启动失败），并防止 cloud-init 再次覆盖
- DNS 异常时自动切换为静态 DNS
- 执行 `apt full-upgrade` 升级系统基础包

### 2 安装 PVE

按三阶段自动执行，每阶段后自动重启并续跑：

| 阶段 | 动作 |
| --- | --- |
| 1 | 安装 `proxmox-default-kernel` → 重启 |
| 2 | 安装 `proxmox-ve`、`postfix`、`open-iscsi`、`chrony` 等 → 重启 |
| 3 | 清理 Debian 旧内核与 `os-prober`，更新 GRUB / ZFS 引导 |

- postfix 预置为 Local only，安装过程无交互弹窗
- 安装完成后校验 `pve-manager` 版本是否为 8.4.x
- 自动检查并修复 PVE 核心服务与默认存储

### 3 创建虚拟网段

默认配置（可在菜单或参数中修改）：

```
vmbr0       10.10.10.1/24      （内部网桥，不绑定物理网卡）
DHCP 地址池  10.10.10.100 - 200
DNS / 网关   223.5.5.5 / 119.29.29.29 / 10.10.10.1
出网         iptables MASQUERADE -> 默认路由网卡
```

- 安装 `pve-net-up.service` 开机自愈服务，重启后网桥与 NAT 自动恢复
- 创建虚拟机 / 容器时：桥接选 **vmbr0**，IPv4 选 **DHCP** 即可直接上网

### 4 端口映射面板

```
http://服务器IP:9999        默认账号 admin / 默认密码 admin
```

- 首次登录强制跳转修改密码页面，修改后才能使用
- 明文 HTTP，浏览器无证书告警
- 目标机器下拉列表自动识别运行中的 VM / 容器及其 IP
- 自动校验重复公网端口、占用端口（22 / 8006 / 9999）及 IP 格式
- 与命令行工具共用配置 `/etc/pve-portforward.conf`

命令行管理：

```bash
pve-pf list
pve-pf add tcp 8080 10.10.10.144 80
pve-pf del 8080
pve-pf apply
```

## 重启自动续跑

模块 2 需要重启 2~3 次。脚本在重启前保存状态至 `/var/lib/pve-onekey.state`，并注册 `pve-onekey-resume.service`，开机后自动执行下一阶段，**只需运行一次命令，无需人工守护**。

- 全程日志：`/var/log/pve-onekey.log`（可 `tail -f` 实时查看）
- 文件备份：`/root/pve-onekey-backup/`
- 全部完成后自动移除续跑服务与状态文件，并输出安装结果

## 安装完成后

| 项目 | 地址 / 说明 |
| --- | --- |
| PVE 管理面板 | `https://服务器IP:8006`（PAM / root 登录） |
| 端口映射面板 | `http://服务器IP:9999`（`admin` / 初始密码见安装输出） |
| 虚拟机上网 | 桥接选 `vmbr0`，IPv4 选 DHCP；如需静态 IP，使用 `10.10.10.2-99` 并设置网关 `10.10.10.1` |
| 端口映射命令 | `pve-pf` |

## 常见问题

| 现象 | 处理 |
| --- | --- |
| Debian 13 无法安装 | PVE 8.x 依赖 Debian 12 的 Perl/系统库，请使用 Debian 12；Debian 13 对应 PVE 9.x |
| `pve-cluster` 启动失败 / `ipcc_send_rec failed` | 主机名解析到了回环地址，确保 `hostname --ip-address` 返回真实 IP |
| 8006 打不开但端口已监听 | 检查 `systemctl status pveproxy pvedaemon pve-cluster` |
| `apt update` 报 401 | 确认 `pve-enterprise` 源已移除（重新执行模块 1） |
| 虚拟机 / 容器无法上网 | 确认桥接为 `vmbr0`，系统网络为 DHCP 或已按上方配置静态地址 |
| 9999 面板打不开 | 使用 `http://` 而非 `https://`；检查 `systemctl status pve-pf-web` |
| 创建 VM/容器时下拉看不到 vmbr0 | 删除过时的 `/etc/network/interfaces.new` |
| 提示 `Host key verification failed` | 执行 `ssh-keyscan -T 3 本机主机名 IP 127.0.0.1 >> /root/.ssh/known_hosts` |
| 无法修改 `/etc/hosts` | `chattr -i /etc/hosts` 解锁，修改后再 `chattr +i /etc/hosts` |

## 回滚

改动前的文件均备份在 `/root/pve-onekey-backup/`。

```bash
# 撤销网络模块
systemctl disable --now pve-net-up dnsmasq
sed -i '/# ---- PVE 虚拟网段/,/post-down/d' /etc/network/interfaces
ip link del vmbr0
iptables -t nat -D POSTROUTING -s 10.10.10.0/24 -o eth0 -j MASQUERADE

# 撤销端口映射面板
systemctl disable --now pve-pf-web pve-portforward
rm -f /usr/local/sbin/pve-pf-web.py /usr/local/sbin/pve-pf

# 卸载 PVE（保留 Debian 系统）
apt purge -y proxmox-ve pve-manager pve-kernel-* 2>/dev/null
```

## 更新日志

### v1.1.0（2026-12-20）

- 首个正式版本发布
- 四模块独立可选：系统准备 / 安装 PVE / 虚拟网段 / 端口映射面板
- 支持重启自动续跑、`--check` 环境体检与全自动 `--all` 模式
- 自动适配 NAT 型 VPS，默认中科大镜像源，支持软件源三选一
- 内置端口映射 Web 面板与 `pve-pf` 命令行工具
- 已在 Debian 12.15 x86_64 环境完整实测通过：PVE 8.4 安装、vmbr0/DHCP/NAT、9999 面板权限校验、服务开机自启

## 免责声明

本项目仅供学习、研究与测试环境使用，请勿用于任何违反当地法律法规的用途。因使用本脚本造成的一切后果由使用者自行承担。
