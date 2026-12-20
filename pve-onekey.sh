#!/usr/bin/env bash
#
# Proxmox VE 8.4 一键安装脚本  (仅支持 Debian 12 bookworm)
#   项目地址: https://github.com/SenkinAdmin/pve8-install
#
# 功能分四个独立模块，可任选：
#   1) 系统准备      换国内镜像源 / 主机名与 hosts / 时区
#   2) 安装 PVE      安装 PVE 内核与 proxmox-ve，清理 Debian 旧内核（会重启 2-3 次）
#   3) 创建虚拟网段  新建 vmbr0 内部网桥 + DHCP + NAT 出网
#   4) 端口映射面板  Web 界面管理端口转发（默认 9999，首次登录强制改密码）
#
# 用法:
#   bash pve-onekey.sh                 # 交互式菜单
#   bash pve-onekey.sh --all           # 全自动安装 1+2+3+4
#   bash pve-onekey.sh --only 1,2      # 只装指定模块
#   bash pve-onekey.sh --check         # 只检查环境，不改动任何东西
#
# 重启后脚本会自动续跑（systemd 服务 pve-onekey-resume），无需人工干预。

VER="1.1.0"
STATE="/var/lib/pve-onekey.state"
LOG="/var/log/pve-onekey.log"
SELFRUN="/usr/local/sbin/pve-onekey.sh"
RESUME_UNIT="/etc/systemd/system/pve-onekey-resume.service"

# 在终端里运行时，脚本的全部输出（含 apt 等子命令）实时同时写到屏幕和日志。
# 后台续跑时 systemd 已把输出 append 到日志，这里不再重复写。
if [ -t 1 ]; then
    exec > >(tee -a "$LOG") 2>&1
fi

# ---------------- 默认参数（可被命令行覆盖） ----------------
MODE="nat"                 # nat = 内部网桥+NAT出网（推荐）; bridge = 桥接物理网卡
NAT_CIDR="10.10.10.0/24"
NAT_GW="10.10.10.1"
WEB_PORT="9999"
HOSTNAME_NEW=""
TIMEZONE="Asia/Shanghai"
MIRROR="cn"                # 软件源: cn=中科大, global=官方, system=保持系统原源
ASSUME_YES=0
CHECK_ONLY=0
RESUME=0
DO_1=0; DO_2=0; DO_3=0; DO_4=0

# ---------------- 输出 ----------------
C_R=$'\033[0m'; C_G=$'\033[32m'; C_Y=$'\033[33m'; C_B=$'\033[36m'; C_E=$'\033[31m'; C_D=$'\033[2m'
log()  { printf '%s [信息] %s\n' "$(date +%H:%M:%S)" "$*"; }
ok()   { printf '%s [完成] %s\n' "$(date +%H:%M:%S)" "$*"; }
warn() { printf '%s [注意] %s\n' "$(date +%H:%M:%S)" "$*"; }
err()  { printf '%s [错误] %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
die()  { err "$*"; state_set STAGE failed 2>/dev/null; cancel_resume 2>/dev/null; exit 1; }
hr()   { printf '%s\n' "------------------------------------------------------------"; }

# ---------------- 状态文件 ----------------
state_get() { [ -f "$STATE" ] && grep -m1 "^$1=" "$STATE" 2>/dev/null | cut -d= -f2- || true; }
state_set() {
    touch "$STATE" 2>/dev/null || return 0
    if grep -q "^$1=" "$STATE" 2>/dev/null; then
        sed -i "s|^$1=.*|$1=$2|" "$STATE"
    else
        printf '%s=%s\n' "$1" "$2" >> "$STATE"
    fi
}

# ---------------- 参数解析 ----------------
usage() {
    cat <<EOF
Proxmox VE 一键安装脚本 v$VER

用法:
  bash $0                    交互式菜单
  bash $0 --all              全自动安装全部模块（1+2+3+4）
  bash $0 --only 1,3         只执行指定模块
  bash $0 --check            仅检查环境，不做任何改动
  bash $0 --resume           内部使用（重启后自动续跑）

选项:
  --nat-cidr <CIDR>          虚拟网段，默认 10.10.10.0/24
  --gateway <IP>             网桥网关，默认取网段第一个可用地址
  --web-port <端口>          端口映射面板端口，默认 9999
  --hostname <名称>          指定主机名（默认沿用当前主机名）
  --timezone <时区>          默认 Asia/Shanghai
  --mirror <cn|global|system>  软件源：cn=中科大(默认) / global=官方 / system=系统原源
  --bridge                   网桥桥接物理网卡（默认是 NAT 模式，仅内部网桥）
  --yes                      跳过所有确认

模块说明:
  1  系统准备      换国内源、主机名与 hosts、时区
  2  安装 PVE      内核 + proxmox-ve + 清理，期间会重启 2-3 次
  3  创建虚拟网段  vmbr0 + DHCP(dnsmasq) + NAT 出网
  4  端口映射面板  Web 界面，默认 9999 端口，首次登录强制改密码
EOF
}

parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --all)      DO_1=1; DO_2=1; DO_3=1; DO_4=1 ;;
            --only)     shift; IFS=', ' read -ra arr <<< "$1"
                        for a in "${arr[@]}"; do
                            case "$a" in
                                1) DO_1=1 ;; 2) DO_2=1 ;; 3) DO_3=1 ;; 4) DO_4=1 ;;
                                *) die "无效模块: $a（只能是 1/2/3/4）" ;;
                            esac
                        done ;;
            --nat-cidr) shift; NAT_CIDR="$1" ;;
            --gateway)  shift; NAT_GW="$1" ;;
            --web-port) shift; WEB_PORT="$1" ;;
            --hostname) shift; HOSTNAME_NEW="$1" ;;
            --timezone) shift; TIMEZONE="$1" ;;
            --mirror)   shift
                        case "$1" in
                            cn|global|system) MIRROR="$1" ;;
                            *) die "无效软件源: $1（可选 cn / global / system）" ;;
                        esac ;;
            --bridge)   MODE="bridge" ;;
            --yes|-y)   ASSUME_YES=1 ;;
            --check)    CHECK_ONLY=1 ;;
            --resume)   RESUME=1 ;;
            --help|-h)  usage; exit 0 ;;
            *)          die "未知参数: $1（--help 查看用法）" ;;
        esac
        shift
    done
    grep -qE '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$' <<< "$NAT_CIDR" || die "网段格式错误: $NAT_CIDR"
}

# ---------------- 环境检测 ----------------
DEB_VER=""; DEB_SUITE=""; ARCH=""; WAN_IF=""; WAN_IP=""; MEM_MB=0; DISK_FREE_GB=0

detect_env() {
    [ -r /etc/debian_version ] || die "这不是 Debian 系统（找不到 /etc/debian_version）"
    DEB_VER=$(cut -d. -f1 /etc/debian_version 2>/dev/null)
    case "$DEB_VER" in
        12) DEB_SUITE="bookworm" ;;
        13) die "本脚本只装 PVE 8.4，需要 Debian 12 (bookworm)。

     为什么不支持 Debian 13（实测结果，不是猜的）：
       Debian 13 的 perl 是 5.40，而 PVE 8 的组件写死依赖 perlapi-5.36.0：
         pve-cluster        Depends: perlapi-5.36.0  -> 无法安装
         libpve-rs-perl     Depends: perlapi-5.36.0  -> 无法安装
         libpve-u2f-server-perl / librados2-perl 同样
         lxc-pve            Depends: libgnutlsxx30    -> 无法安装
         proxmox-backup-client Depends: libfuse3-3     -> 无法安装
       最终 apt 报：Unable to correct problems, you have held broken packages.

     两个可行做法：
       1) 装 PVE 8.4 -> 系统盘重装成 Debian 12，再运行本脚本
       2) 保留 Debian 13 -> 需要的是 PVE 9.x，不是 8.4" ;;
        *)  die "只支持 Debian 12，当前为 Debian ${DEB_VER:-未知}" ;;
    esac
    ARCH=$(dpkg --print-architecture 2>/dev/null || echo unknown)
    [ "$ARCH" = "amd64" ] || die "只支持 amd64，当前为 $ARCH"

    WAN_IF=$(ip route show default 2>/dev/null | awk '/^default/{print $5; exit}')
    [ -z "$WAN_IF" ] && WAN_IF=$(ip -4 -br a 2>/dev/null | awk '$1!="lo"{print $1; exit}')
    WAN_IP=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')
    [ -z "$WAN_IP" ] && WAN_IP=$(ip -4 -br a show "$WAN_IF" 2>/dev/null | awk '{print $3}' | cut -d/ -f1 | head -1)

    MEM_MB=$(awk '/MemTotal/{printf "%d", $2/1024}' /proc/meminfo 2>/dev/null)
    DISK_FREE_GB=$(df -BG / 2>/dev/null | awk 'NR==2{gsub(/G/,"",$4); print $4}')
    [ -z "$DISK_FREE_GB" ] && DISK_FREE_GB=0
}

show_env() {
    hr
    printf ' %sProxmox VE 一键安装脚本  v%s%s\n' "$C_B" "$VER" "$C_R"
    hr
    printf ' 系统      Debian %s (%s)  %s\n' "$(cat /etc/debian_version 2>/dev/null)" "$DEB_SUITE" "$ARCH"
    printf ' 内存      %s MB\n' "$MEM_MB"
    printf ' 磁盘可用  %s GB (根分区)\n' "$DISK_FREE_GB"
    printf ' 主网卡    %s   IP %s\n' "$WAN_IF" "${WAN_IP:-未检测到}"
    printf ' 主机名    %s   解析 %s\n' "$(hostname)" "$(hostname --ip-address 2>/dev/null | head -1)"
    printf ' 虚拟化    /dev/kvm %s   nested=%s\n' \
        "$([ -e /dev/kvm ] && echo 可用 || echo '不可用')" \
        "$(cat /sys/module/kvm_intel/parameters/nested 2>/dev/null || cat /sys/module/kvm_amd/parameters/nested 2>/dev/null || echo 未知)"
    printf ' 网络模式  %s   虚拟网段 %s\n' "$MODE" "$NAT_CIDR"
    if command -v pveversion >/dev/null 2>&1; then
        printf ' PVE       %s\n' "$(pveversion 2>/dev/null | head -1)"
    else
        printf ' PVE       未安装\n'
    fi
    hr
}

preflight() {
    local fail=0
    [ "$(id -u)" -eq 0 ] || die "请用 root 运行"

    if ! ping -c1 -W3 223.5.5.5 >/dev/null 2>&1 && ! timeout 5 bash -c "exec 3<>/dev/tcp/223.5.5.5/443" 2>/dev/null; then
        err "外网不通（无法连接 223.5.5.5），请先解决网络"; fail=1
    fi
    if [ "$DISK_FREE_GB" -lt 5 ]; then
        err "根分区只剩 ${DISK_FREE_GB}G，PVE 安装需要至少 5G（建议 10G 以上）"; fail=1
    elif [ "$DISK_FREE_GB" -lt 10 ]; then
        warn "根分区只剩 ${DISK_FREE_GB}G，勉强够用，建议先扩容"
    fi
    if [ ! -e /dev/kvm ]; then
        warn "/dev/kvm 不存在：装完只能跑 LXC 容器，KVM 虚拟机无法启动（需要宿主开启嵌套虚拟化）"
    fi
    if [ -d /proc/xen ] || [ -e /proc/vz ]; then
        warn "检测到非 KVM 虚拟化环境，可能无法运行 KVM 虚拟机"
    fi
    if [ -f /etc/pve/storage.cfg ] && [ "$DO_2" -eq 1 ]; then
        warn "系统已经安装过 PVE"
    fi
    [ "$fail" -eq 0 ] || die "前置检查未通过"
}

# ---------------- 续跑服务 ----------------
schedule_resume() {
    [ -f "$SELFRUN" ] || { warn "找不到 $SELFRUN，重启后需手动运行脚本继续"; return 1; }
    cat > "$RESUME_UNIT" <<EOF
[Unit]
Description=PVE onekey install - resume after reboot
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$SELFRUN --resume
TimeoutStartSec=0
StandardOutput=append:$LOG
StandardError=append:$LOG

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable pve-onekey-resume >/dev/null 2>&1
}

cancel_resume() {
    systemctl disable pve-onekey-resume >/dev/null 2>&1 || true
    rm -f "$RESUME_UNIT"
    systemctl daemon-reload >/dev/null 2>&1 || true
}

reboot_continue() {
    log "$1"
    log "系统将在 6 秒后重启，重启后由 pve-onekey-resume 服务自动继续"
    log "重连后可执行 tail -f $LOG 查看续跑进度，日志全部写入 $LOG"
    schedule_resume
    sync
    # 用 systemd 定时器延迟重启。若脚本运行在 systemd 服务里，普通后台进程会随服务结束被 systemd 杀掉，导致重启不执行
    if ! systemd-run --on-active=6 --unit="pve-onekey-reboot-$(date +%s)" --quiet /usr/bin/systemctl reboot 2>/dev/null; then
        ( sleep 6; systemctl reboot ) >/dev/null 2>&1 &
    fi
    exit 0
}

# ---------------- 通用小工具 ----------------
backup_file() {
    [ -e "$1" ] || return 0
    local d="/root/pve-onekey-backup"
    mkdir -p "$d"
    cp -a "$1" "$d/$(basename "$1").$(date +%Y%m%d-%H%M%S)" 2>/dev/null || true
}

prefix_to_mask() {
    local p=$1 mask=""
    local i
    for i in 1 2 3 4; do
        if [ "$p" -ge 8 ]; then mask="$mask.255"; p=$((p-8))
        else mask="$mask.$(( (256 - (1 << (8-p))) % 256 ))"; p=0; fi
    done
    echo "${mask#.}"
}

# 按网段计算网关地址（网段内第一个可用地址）
compute_gateway() {
    local cidr=$1 prefix ip a b c d
    prefix="${cidr#*/}"
    ip="${cidr%/*}"
    IFS=. read -r a b c d <<< "$ip"
    case "$prefix" in
        16) echo "$a.$b.0.1" ;;
        8)  echo "$a.0.0.1" ;;
        *)  echo "$a.$b.$c.1" ;;
    esac
}

# 读取输入：优先从终端读，没有终端时退回标准输入（便于管道/自动化测试）
read_input() {
    local prompt="$1" var="$2" def="${3:-}"
    local val=""
    if ( : < /dev/tty ) 2>/dev/null; then
        read -r -p "$prompt" val < /dev/tty 2>/dev/null || true
    else
        read -r -p "$prompt" val || true
    fi
    [ -z "${val:-}" ] && val="$def"
    printf -v "$var" '%s' "$val"
}

ask_yes() {
    [ "$ASSUME_YES" -eq 1 ] && return 0
    local a=""
    read_input "$1 [y/N] " a
    [[ "$a" =~ ^[Yy]$ ]]
}

# ============================================================
#  模块 1：系统准备
# ============================================================
setup_hostname() {
    local ip short fqdn cur
    ip="$WAN_IP"
    [ -z "$ip" ] && die "无法获取本机 IP"

    cur=$(hostname -s 2>/dev/null)
    short="${HOSTNAME_NEW:-$cur}"
    case "$short" in
        ""|localhost|localhost.localdomain|"("*) short="pve" ;;
    esac
    short=$(echo "$short" | tr -d ' ' | cut -d. -f1)

    fqdn="$short.lan"
    log "设置主机名: $fqdn（解析到 $ip）"

    hostnamectl set-hostname "$fqdn" 2>/dev/null || echo "$fqdn" > /etc/hostname

    # hosts 可能被 cloud-init 锁定，先解锁
    chattr -i /etc/hosts 2>/dev/null || true
    backup_file /etc/hosts
    cat > /etc/hosts <<EOF
127.0.0.1       localhost
$ip       $fqdn $short

# The following lines are desirable for IPv6 capable hosts
::1     localhost ip6-localhost ip6-loopback
ff02::1 ip6-allnodes
ff02::2 ip6-allrouters
EOF

    # 阻止 cloud-init 再次覆盖 hosts
    if [ -d /etc/cloud/cloud.cfg.d ]; then
        echo "manage_etc_hosts: false" > /etc/cloud/cloud.cfg.d/99-pve-fixed-hosts.cfg
        log "已禁用 cloud-init 对 /etc/hosts 的管理"
    fi
    chattr +i /etc/hosts 2>/dev/null || true

    local got
    got=$(hostname --ip-address 2>/dev/null | head -1)
    if [ -z "$got" ] || [[ "$got" == 127.* ]]; then
        err "主机名仍解析到回环地址（$got），PVE 的 pve-cluster 会启动失败"
        return 1
    fi
    ok "主机名解析正常: $(hostname -f) -> $got"
}

fix_dns_if_broken() {
    if getent hosts mirrors.ustc.edu.cn >/dev/null 2>&1; then
        return 0
    fi
    warn "DNS 解析失败，改用静态 DNS (223.5.5.5 / 119.29.29.29)"
    backup_file /etc/resolv.conf
    chattr -i /etc/resolv.conf 2>/dev/null || true
    rm -f /etc/resolv.conf
    cat > /etc/resolv.conf <<EOF
nameserver 223.5.5.5
nameserver 119.29.29.29
options timeout:2 attempts:2
EOF
    chattr +i /etc/resolv.conf 2>/dev/null || true
    getent hosts mirrors.ustc.edu.cn >/dev/null 2>&1 || { err "DNS 仍然不可用"; return 1; }
    ok "DNS 已修复"
}

setup_debian_sources() {
    local base sec s="$DEB_SUITE"
    case "$MIRROR" in
        system)
            log "软件源模式：system（保留系统当前 Debian 源，不做修改）"
            return 0 ;;
        global)
            base="http://deb.debian.org/debian"
            sec="http://security.debian.org/debian-security" ;;
        *)
            base="https://mirrors.ustc.edu.cn/debian"
            sec="https://mirrors.ustc.edu.cn/debian-security" ;;
    esac
    log "替换 Debian 源为 $base（$s）"

    backup_file /etc/apt/sources.list
    backup_file /etc/apt/sources.list.d/debian.sources

    if [ -f /etc/apt/sources.list ] && grep -qE '^[[:space:]]*deb[[:space:]]' /etc/apt/sources.list; then
        cat > /etc/apt/sources.list <<EOF
deb $base $s main contrib non-free non-free-firmware
deb $base $s-updates main contrib non-free non-free-firmware
deb $sec $s-security main contrib non-free non-free-firmware
EOF
        log "已写入 /etc/apt/sources.list"
    fi

    if [ -f /etc/apt/sources.list.d/debian.sources ]; then
        cat > /etc/apt/sources.list.d/debian.sources <<EOF
Types: deb
URIs: $base
Suites: $s $s-updates
Components: main contrib non-free non-free-firmware
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg

Types: deb
URIs: $sec
Suites: $s-security
Components: main contrib non-free non-free-firmware
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg
EOF
        log "已写入 /etc/apt/sources.list.d/debian.sources"
    fi

    # 去掉会让 apt update 直接 401 的企业源残留
    rm -f /etc/apt/sources.list.d/pve-enterprise.list \
          /etc/apt/sources.list.d/pve-enterprise.sources 2>/dev/null
    ok "Debian 源已切换"
}

setup_pve_repo() {
    local key=/usr/share/keyrings/proxmox-release-bookworm.gpg
    local pve_base key_url
    case "$MIRROR" in
        system|global)
            pve_base="http://download.proxmox.com/debian/pve"
            key_url="https://enterprise.proxmox.com/debian/proxmox-release-bookworm.gpg" ;;
        *)
            pve_base="https://mirrors.ustc.edu.cn/proxmox/debian/pve"
            key_url="https://mirrors.ustc.edu.cn/proxmox/debian/proxmox-release-bookworm.gpg" ;;
    esac
    log "添加 Proxmox VE 8.x 仓库：$pve_base（bookworm / pve-no-subscription）"

    rm -f /etc/apt/sources.list.d/pve-enterprise.list \
          /etc/apt/sources.list.d/pve-enterprise.sources 2>/dev/null
    mkdir -p /usr/share/keyrings /etc/apt/keyrings

    log "下载 PVE 密钥: $key_url"
    if ! curl -fsSL --retry 3 --connect-timeout 15 "$key_url" -o "$key"; then
        die "下载 PVE 密钥失败: $key_url"
    fi
    local got want
    got=$(sha512sum "$key" | cut -d' ' -f1)
    want="7da6fe34168adc6e479327ba517796d4702fa2f8b4f0a9833f5ea6e6b48f6507a6da403a274fe201595edc86a84463d50383d07f64bdde2e3658108db7d6dc87"
    [ "$got" = "$want" ] && ok "密钥校验通过 (sha512)" || warn "密钥哈希与官方不一致，可能镜像未同步（继续）"

    cat > /etc/apt/sources.list.d/pve-install-repo.list <<EOF
deb [arch=amd64 signed-by=$key] $pve_base bookworm pve-no-subscription
EOF
    log "已写入 pve-install-repo.list"
}

module_1() {
    log "===== 模块 1 / 4：系统准备 ====="
    log "[1.1] 检查 DNS"
    fix_dns_if_broken || die "DNS 修复失败，无法继续"
    log "[1.2] 配置主机名与 /etc/hosts"
    setup_hostname || die "主机名配置失败"
    log "[1.3] 设置时区 $TIMEZONE"
    timedatectl set-timezone "$TIMEZONE" && ok "时区设为 $TIMEZONE" || warn "时区设置失败（忽略）"

    log "[1.4] 配置软件源（模式: $MIRROR）"
    setup_debian_sources
    setup_pve_repo

    log "[1.5] 更新软件包索引（apt update，输出如下）"
    if ! DEBIAN_FRONTEND=noninteractive apt-get update -o Acquire::Retries=3; then
        die "apt update 失败"
    fi
    ok "软件包索引更新完成"

    log "[1.6] 升级系统基础包（apt full-upgrade，约 1-2 分钟，输出如下）"
    if ! DEBIAN_FRONTEND=noninteractive apt-get -y \
            -o Dpkg::Options::=--force-confdef \
            -o Dpkg::Options::=--force-confold \
            full-upgrade; then
        die "apt full-upgrade 失败"
    fi
    command -v update-grub >/dev/null && update-grub || true
    ok "系统基础包已升级"

    log "[1.7] 检查 PVE 软件包是否可用"
    if ! apt-cache policy proxmox-ve 2>/dev/null | grep -q "Candidate: [0-9]"; then
        apt-cache policy proxmox-ve
        die "软件源里找不到 proxmox-ve，请检查源配置"
    fi
    ok "PVE 软件包可用: $(apt-cache policy proxmox-ve 2>/dev/null | awk '/Candidate:/{print $2}')"
    state_set MOD1_done 1
    ok "模块 1 完成"
}

# ============================================================
#  模块 2：安装 PVE
# ============================================================
cleanup_debian_kernel() {
    log "[2.3.1] 清理 Debian 自带内核与 os-prober"
    local pkgs
    pkgs=$(dpkg-query -W -f='${Package}\n' 2>/dev/null | grep -E '^linux-image-[0-9]' | grep -v pve || true)
    if [ -n "$pkgs" ]; then
        log "将删除旧内核: $(echo $pkgs)"
        # shellcheck disable=SC2086
        DEBIAN_FRONTEND=noninteractive apt-get purge -y $pkgs || warn "部分旧内核删除失败"
    else
        log "未发现 Debian 旧内核"
    fi
    DEBIAN_FRONTEND=noninteractive apt-get purge -y linux-image-amd64 || true
    DEBIAN_FRONTEND=noninteractive apt-get purge -y os-prober || true
    DEBIAN_FRONTEND=noninteractive apt-get autoremove -y || true

    local rootfs
    rootfs=$(findmnt -no FSTYPE / 2>/dev/null)
    if [ "$rootfs" = "zfs" ]; then
        log "[2.3.2] 根分区是 ZFS，执行 proxmox-boot-tool refresh"
        proxmox-boot-tool refresh && ok "已执行 proxmox-boot-tool refresh"
    else
        log "[2.3.2] 更新 GRUB（update-grub）"
        update-grub && ok "GRUB 已更新" || warn "update-grub 执行异常"
    fi
}

module_2() {
    local stage
    stage=$(state_get STAGE)

    case "$stage" in
    after_kernel)
        log "===== 模块 2 / 4：安装 proxmox-ve 主体（第二阶段）====="
        if ! uname -r | grep -q pve; then
            die "重启后内核仍为 $(uname -r)，未进入 PVE 内核。请检查 GRUB 启动项后重跑"
        fi
        ok "当前内核: $(uname -r)"

        echo "postfix postfix/main_mailer_type select Local only" | debconf-set-selections
        echo "postfix postfix/mailname string $(hostname -f 2>/dev/null || hostname)" | debconf-set-selections

        log "[2.2] 安装 proxmox-ve（约 1-3 分钟，输出如下）..."
        local rec=""
        if [ "$DISK_FREE_GB" -ge 12 ]; then
            log "磁盘充足（${DISK_FREE_GB}G 可用），完整安装（含 ZFS 等组件）"
        else
            rec="--no-install-recommends"
            warn "磁盘仅 ${DISK_FREE_GB}G 可用，改用精简安装（跳过 ZFS/Samba 等可选组件）"
        fi
        # shellcheck disable=SC2086
        if ! DEBIAN_FRONTEND=noninteractive apt-get install -y $rec \
                proxmox-ve postfix open-iscsi chrony ifupdown2; then
            state_set STAGE failed
            die "proxmox-ve 安装失败"
        fi
        log "[2.2.1] 处理可能残留的半配置包（dpkg --configure -a）"
        dpkg --configure -a || true

        local vv
        vv=$(dpkg-query -W -f='${Version}' pve-manager 2>/dev/null)
        case "$vv" in
            8.4*) ok "已安装 pve-manager $vv（目标 8.4）" ;;
            "")   warn "未查到 pve-manager 版本" ;;
            *)    warn "实际安装版本为 $vv，不是 8.4（源可能已滚动更新）" ;;
        esac
        state_set STAGE after_pve
        reboot_continue "proxmox-ve 安装完成"
        ;;

    after_pve)
        log "===== 模块 2 / 4：收尾（第三阶段）====="
        cleanup_debian_kernel
        state_set STAGE pve_done
        ok "PVE 安装完成: $(pveversion 2>/dev/null | head -1)"
        ;;

    pve_done)
        log "检测到 PVE 已安装完成，跳过：$(pveversion 2>/dev/null | head -1)"
        ;;

    *)
        log "===== 模块 2 / 4：安装 PVE 内核（第一阶段）====="
        if uname -r | grep -q pve; then
            ok "已运行 PVE 内核 $(uname -r)，直接进入主体安装"
            state_set STAGE after_kernel
            module_2
            return
        fi
        log "[2.1] 安装 PVE 内核 proxmox-default-kernel（输出如下）..."
        if ! DEBIAN_FRONTEND=noninteractive apt-get install -y proxmox-default-kernel; then
            state_set STAGE failed
            die "PVE 内核安装失败（常见原因：磁盘空间不足）"
        fi
        ok "PVE 内核已安装: $(dpkg-query -W -f='${Package} ${Version}' 'proxmox-kernel-*' 2>/dev/null | tail -1)"
        # 确认 GRUB 默认项指向 pve 内核
        if [ -f /etc/default/grub ]; then
            sed -i 's/^GRUB_DEFAULT=.*/GRUB_DEFAULT=0/' /etc/default/grub 2>/dev/null || true
            command -v update-grub >/dev/null && update-grub || true
        fi
        state_set STAGE after_kernel
        reboot_continue "PVE 内核安装完成"
        ;;
    esac
}

# ============================================================
#  模块 3：创建虚拟网段
# ============================================================
setup_local_ssh_trust() {
    mkdir -p /root/.ssh
    chmod 700 /root/.ssh
    local names="" n
    for n in "$(hostname)" "$(hostname -f 2>/dev/null)" "$(hostname --ip-address 2>/dev/null | head -1)" "127.0.0.1"; do
        [ -n "$n" ] && names="$names $n"
    done
    # shellcheck disable=SC2086
    ssh-keyscan -T 3 $names 2>/dev/null >> /root/.ssh/known_hosts
    sort -u -o /root/.ssh/known_hosts /root/.ssh/known_hosts 2>/dev/null || true
    chmod 600 /root/.ssh/known_hosts
    if ssh -o BatchMode=yes -o ConnectTimeout=5 "root@$(hostname -f 2>/dev/null || hostname)" true >/dev/null 2>&1; then
        ok "本机 SSH 信任已配置（known_hosts）"
    else
        warn "本机 SSH 免密校验未通过（PVE 节点 SSH 功能可能受影响）"
    fi
}

ensure_vmbr0() {
    local prefix mask cidr_net
    prefix="${NAT_CIDR#*/}"
    mask=$(prefix_to_mask "$prefix")
    cidr_net="${NAT_CIDR%/*}"

    if ip link show vmbr0 >/dev/null 2>&1; then
        log "vmbr0 已存在，只做地址与桥接参数校正"
    else
        ip link add name vmbr0 type bridge 2>/dev/null || warn "创建网桥失败（可能已存在）"
    fi
    ip link set vmbr0 up

    if ! ip -4 addr show vmbr0 2>/dev/null | grep -q "$NAT_GW/"; then
        ip addr add "$NAT_GW/$prefix" dev vmbr0 2>/dev/null || true
    fi

    if [ "$MODE" = "bridge" ] && [ -n "$WAN_IF" ]; then
        local cur
        cur=$(cat "/sys/class/net/vmbr0/brif/$WAN_IF/port_no" 2>/dev/null && echo y || true)
        if [ ! -d "/sys/class/net/vmbr0/brif/$WAN_IF" ]; then
            warn "桥接模式：把 $WAN_IF 加入 vmbr0（若服务商限制桥接可能断网）"
            ip link set "$WAN_IF" down 2>/dev/null
            ip link set "$WAN_IF" master vmbr0 2>/dev/null || warn "加入网桥失败"
            ip link set "$WAN_IF" up 2>/dev/null
        fi
    fi
    ok "网桥就绪: vmbr0 = $NAT_GW/$prefix ($mask)"
}

write_interfaces_vmbr0() {
    local f=/etc/network/interfaces
    local prefix="${NAT_CIDR#*/}"
    backup_file "$f"
    # 过时的 /etc/network/interfaces.new（PVE 的未应用 pending 配置）会遮住真实配置，
    # 导致 Web 界面「创建容器/虚拟机」的桥接下拉里看不到 vmbr0，必须清掉
    if [ -f /etc/network/interfaces.new ]; then
        backup_file /etc/network/interfaces.new
        rm -f /etc/network/interfaces.new
        log "已清除过时的 /etc/network/interfaces.new（否则 PVE 界面看不到 vmbr0）"
    fi
    touch "$f"
    if grep -qE "^[[:space:]]*iface[[:space:]]+vmbr0" "$f" 2>/dev/null; then
        log "/etc/network/interfaces 已有 vmbr0 定义，跳过"
        return 0
    fi
    local ports="none"
    [ "$MODE" = "bridge" ] && ports="$WAN_IF"
    cat >> "$f" <<EOF

# ---- PVE 虚拟网段（由 pve-onekey 脚本添加）----
auto vmbr0
iface vmbr0 inet static
        address $NAT_GW/$prefix
        bridge-ports $ports
        bridge-stp off
        bridge-fd 0
        post-up echo 1 > /proc/sys/net/ipv4/ip_forward
        post-up iptables -t nat -C POSTROUTING -s $NAT_CIDR -o $WAN_IF -j MASQUERADE 2>/dev/null || iptables -t nat -A POSTROUTING -s $NAT_CIDR -o $WAN_IF -j MASQUERADE
        post-down iptables -t nat -D POSTROUTING -s $NAT_CIDR -o $WAN_IF -j MASQUERADE 2>/dev/null || true
EOF
    ok "/etc/network/interfaces 已写入 vmbr0"
}

write_nat_service() {
    cat > /usr/local/sbin/pve-net-up.sh <<EOF
#!/bin/bash
# 确保虚拟网段与 NAT 生效（幂等，开机自动执行）
GW="$NAT_GW"; PREFIX="${NAT_CIDR#*/}"; CIDR="$NAT_CIDR"; WAN="$WAN_IF"
ip link show vmbr0 >/dev/null 2>&1 || ip link add name vmbr0 type bridge 2>/dev/null
ip link set vmbr0 up 2>/dev/null
ip -4 addr show vmbr0 2>/dev/null | grep -q "\$GW/" || ip addr add "\$GW/\$PREFIX" dev vmbr0 2>/dev/null
echo 1 > /proc/sys/net/ipv4/ip_forward
iptables -t nat -C POSTROUTING -s "\$CIDR" -o "\$WAN" -j MASQUERADE 2>/dev/null || \\
  iptables -t nat -A POSTROUTING -s "\$CIDR" -o "\$WAN" -j MASQUERADE
systemctl is-active dnsmasq >/dev/null 2>&1 || systemctl start dnsmasq 2>/dev/null
exit 0
EOF
    chmod 755 /usr/local/sbin/pve-net-up.sh

    cat > /etc/systemd/system/pve-net-up.service <<EOF
[Unit]
Description=PVE virtual network (vmbr0 + NAT)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/pve-net-up.sh

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable pve-net-up >/dev/null 2>&1
    ok "已安装开机自愈服务 pve-net-up.service"
}

setup_dnsmasq() {
    local net prefix mask hstart hend
    prefix="${NAT_CIDR#*/}"
    mask=$(prefix_to_mask "$prefix")
    net="${NAT_CIDR%/*}"
    net="${net%.*}"
    if [ "$prefix" -eq 24 ]; then
        hstart="${net}.100"; hend="${net}.200"
    elif [ "$prefix" -eq 16 ]; then
        net="${net%.*}"
        hstart="${net%.*}.10.100"; hend="${net%.*}.10.200"
    else
        warn "网段前缀 /$prefix 不在支持范围（建议 /24），跳过 DHCP"
        return 1
    fi

    if ! command -v dnsmasq >/dev/null 2>&1; then
        log "[3.4] 安装 dnsmasq（DHCP + DNS，输出如下）..."
        DEBIAN_FRONTEND=noninteractive apt-get install -y dnsmasq || die "dnsmasq 安装失败"
    else
        log "[3.4] dnsmasq 已安装: $(dnsmasq -v 2>/dev/null | head -1)"
    fi

    cat > /etc/dnsmasq.d/vmbr0.conf <<EOF
# 由 pve-onekey 脚本生成：为 vmbr0 上的虚拟机/容器提供 DHCP 与 DNS
interface=vmbr0
bind-dynamic
no-resolv
server=223.5.5.5
server=119.29.29.29
dhcp-range=$hstart,$hend,$mask,12h
dhcp-option=option:router,$NAT_GW
dhcp-option=option:dns-server,$NAT_GW
cache-size=1000
domain-needed
bogus-priv
EOF
    log "[3.5] 写入 /etc/dnsmasq.d/vmbr0.conf，重启 dnsmasq"
    systemctl enable dnsmasq
    systemctl restart dnsmasq || die "dnsmasq 启动失败"
    sleep 1
    systemctl is-active dnsmasq || die "dnsmasq 未运行"
    ok "DHCP 已启用: $hstart - $hend，网关 $NAT_GW"
}

module_3() {
    log "===== 模块 3 / 4：创建虚拟网段 ====="
    [ -n "$WAN_IF" ] || die "未检测到主网卡，无法配置 NAT"
    log "[3.0] 配置本机 SSH 信任（known_hosts）"
    setup_local_ssh_trust
    log "[3.1] 创建网桥 vmbr0（$NAT_GW/${NAT_CIDR#*/}，${MODE} 模式）"
    ensure_vmbr0
    log "[3.2] 写入 /etc/network/interfaces"
    write_interfaces_vmbr0

    log "[3.3] 开启转发并配置 NAT（MASQUERADE -> $WAN_IF）"
    echo 1 > /proc/sys/net/ipv4/ip_forward
    cat > /etc/sysctl.d/99-pve-nat.conf <<EOF
net.ipv4.ip_forward=1
EOF
    sysctl -p /etc/sysctl.d/99-pve-nat.conf || true

    if ! iptables -t nat -C POSTROUTING -s "$NAT_CIDR" -o "$WAN_IF" -j MASQUERADE 2>/dev/null; then
        iptables -t nat -A POSTROUTING -s "$NAT_CIDR" -o "$WAN_IF" -j MASQUERADE
    fi
    ok "NAT 已生效: $NAT_CIDR -> $WAN_IF"

    write_nat_service
    setup_dnsmasq || true

    state_set MOD3_done 1
    ok "模块 3 完成：虚拟机/容器选 DHCP 即可上网（网关 $NAT_GW，DNS $NAT_GW）"
}

# ============================================================
#  模块 4：端口映射 Web 面板
# ============================================================
install_pf_backend() {
    cat > /usr/local/sbin/pve-portforward.sh <<'APPLY'
#!/bin/bash
# 读取 /etc/pve-portforward.conf 应用 DNAT 规则到自定义链 PVEFWD
CONF=/etc/pve-portforward.conf
CHAIN=PVEFWD
WAN=$(ip route show default | awk '/^default/{print $5; exit}')
[ -z "$WAN" ] && WAN=eth0

iptables -t nat -N "$CHAIN" 2>/dev/null || true
iptables -t nat -F "$CHAIN"
iptables -t nat -C PREROUTING -i "$WAN" -j "$CHAIN" 2>/dev/null || \
    iptables -t nat -I PREROUTING 1 -i "$WAN" -j "$CHAIN"

n=0
while read -r proto pubport dst dport _rest; do
    case "$proto" in ''|'#'*) continue ;; esac
    [ -z "${dst:-}" ] && continue
    [ -z "${dport:-}" ] && continue
    iptables -t nat -A "$CHAIN" -p "$proto" --dport "$pubport" \
        -j DNAT --to-destination "$dst:$dport" && n=$((n+1))
done < "$CONF"
echo "已加载 $n 条端口转发规则"
APPLY
    chmod 755 /usr/local/sbin/pve-portforward.sh

    if [ ! -f /etc/pve-portforward.conf ]; then
        cat > /etc/pve-portforward.conf <<'CONF'
# PVE NAT 端口转发规则（Web 面板与 pve-pf 命令共用）
# 格式: 协议  公网端口  目标内网IP  目标端口
#
# tcp   2222   10.10.10.144   22
CONF
    fi

    cat > /etc/systemd/system/pve-portforward.service <<'UNIT'
[Unit]
Description=PVE NAT port forwarding (DNAT)
After=network-online.target pve-net-up.service
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/pve-portforward.sh
ExecReload=/usr/local/sbin/pve-portforward.sh

[Install]
WantedBy=multi-user.target
UNIT
    systemctl daemon-reload
    systemctl enable --now pve-portforward >/dev/null 2>&1
}

write_pf_cli() {
    cat > /usr/local/sbin/pve-pf <<'TOOL'
#!/bin/bash
CONF=/etc/pve-portforward.conf
SVC=pve-portforward
usage() {
cat <<EOF
用法:
  pve-pf list                                      列出规则
  pve-pf add <tcp|udp> <公网端口> <目标IP> <目标端口>  添加
  pve-pf del <公网端口>                             删除
  pve-pf apply                                     重新加载
EOF
}
case "${1:-list}" in
list)
    printf "%-5s %-10s %-16s %-8s\n" 协议 公网端口 目标IP 目标端口
    while read -r p pu d dp _r; do
        case "$p" in ''|'#'*) continue ;; esac
        [ -z "${d:-}" ] && continue
        printf "%-5s %-10s %-16s %-8s\n" "$p" "$pu" "$d" "$dp"
    done < "$CONF"
    echo; iptables -t nat -S PVEFWD 2>/dev/null | grep DNAT | sed 's/^-A PVEFWD /  /' || echo "  (无)"
    ;;
add)
    [ $# -ne 5 ] && { usage; exit 1; }
    case "$2" in tcp|udp) ;; *) echo "协议只能是 tcp/udp"; exit 1 ;; esac
    echo "$2   $3   $4   $5" >> "$CONF"
    systemctl restart "$SVC"; echo "已添加 $2 $3 -> $4:$5"
    ;;
del)
    [ -z "${2:-}" ] && { usage; exit 1; }
    sed -i -E "/^[[:space:]]*(tcp|udp)[[:space:]]+$2[[:space:]]/d" "$CONF"
    systemctl restart "$SVC"; echo "已删除公网端口 $2"
    ;;
apply) systemctl restart "$SVC" ;;
*) usage ;;
esac
TOOL
    chmod 755 /usr/local/sbin/pve-pf
}

write_pf_web() {
    cat > /usr/local/sbin/pve-pf-web.py <<'PVEWEB_PY'
#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""PVE 端口映射 Web 面板（单文件，仅用 Python3 标准库）"""

import base64
import hashlib
import hmac
import json
import os
import re
import secrets
import subprocess
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

CONF = os.environ.get("PF_CONF", "/etc/pve-portforward.conf")
AUTH = os.environ.get("PF_AUTH", "/etc/pve-pf-web.conf")
SERVICE = "pve-portforward"
PORT = int(os.environ.get("PF_WEB_PORT", "9999"))
ITER = 100000

PAGE = r"""<!DOCTYPE html>
<html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>端口映射 - PVE</title>
<style>
*{box-sizing:border-box;margin:0;padding:0}
body{font-family:-apple-system,"Segoe UI","Microsoft YaHei",sans-serif;background:#f4f5f7;color:#1f2328;padding:24px;line-height:1.5}
.wrap{max-width:1000px;margin:0 auto}
h1{font-size:20px;font-weight:600;margin-bottom:4px}
.sub{color:#6b7280;font-size:13px;margin-bottom:20px}
.card{background:#fff;border:1px solid #e3e5e8;border-radius:10px;padding:18px;margin-bottom:18px}
.card h2{font-size:14px;font-weight:600;margin-bottom:14px;color:#374151}
.row{display:flex;gap:10px;flex-wrap:wrap;align-items:flex-end}
.field{display:flex;flex-direction:column;gap:5px}
.field label{font-size:12px;color:#6b7280}
input,select{height:36px;padding:0 10px;border:1px solid #d0d4da;border-radius:6px;font-size:13px;background:#fff;outline:none}
input:focus,select:focus{border-color:#e57000;box-shadow:0 0 0 3px rgba(229,112,0,.12)}
input[type=number]{width:110px}
.grow{flex:1;min-width:160px}
button{height:36px;padding:0 16px;border:0;border-radius:6px;font-size:13px;font-weight:500;cursor:pointer;background:#e57000;color:#fff}
button:hover{background:#c95f00}
button.danger{background:#fff;border:1px solid #f0c4c4;color:#c02626;height:28px;padding:0 10px;font-size:12px}
button.danger:hover{background:#fdf2f2}
table{width:100%;border-collapse:collapse;font-size:13px}
th{text-align:left;font-weight:500;color:#6b7280;font-size:12px;padding:8px;border-bottom:1px solid #eceef1}
td{padding:10px 8px;border-bottom:1px solid #f2f3f5}
tr:last-child td{border-bottom:0}
.tag{display:inline-block;padding:1px 7px;border-radius:4px;background:#eef2f7;color:#456;font-size:11px;font-weight:600;text-transform:uppercase}
.mono{font-family:ui-monospace,Consolas,monospace}
.muted{color:#9ca3af}
.empty{text-align:center;color:#9ca3af;padding:26px 0;font-size:13px}
.hint{font-size:12px;color:#6b7280;margin-top:10px;line-height:1.7}
.hint code{background:#f2f3f5;padding:1px 5px;border-radius:4px;font-size:11px}
.toast{position:fixed;top:20px;left:50%;transform:translateX(-50%);background:#1f2328;color:#fff;padding:10px 18px;border-radius:8px;font-size:13px;opacity:0;transition:.25s;pointer-events:none;z-index:99}
.toast.show{opacity:1}
.toast.err{background:#c02626}
.bar{display:flex;justify-content:space-between;align-items:center;margin-bottom:14px}
.wan{font-size:12px;color:#6b7280}
.wan b{color:#1f2328}
</style></head><body>
<div class="wrap">
  <h1>端口映射</h1>
  <div class="sub">把公网端口转发到内网虚拟机 / 容器，添加后立即生效。</div>
  <div class="card">
    <h2>新增映射</h2>
    <div class="row">
      <div class="field"><label>协议</label>
        <select id="proto"><option value="tcp">TCP</option><option value="udp">UDP</option></select></div>
      <div class="field"><label>公网端口</label>
        <input type="number" id="pub" placeholder="8080" min="1" max="65535"></div>
      <div class="field grow"><label>目标机器</label>
        <select id="target"><option value="">-- 手动填写 IP --</option></select></div>
      <div class="field"><label>内网端口</label>
        <input type="number" id="dport" placeholder="80" min="1" max="65535"></div>
      <button onclick="addRule()">添加并生效</button>
    </div>
    <div id="manualWrap" style="display:none;margin-top:10px">
      <div class="field"><label>内网 IP</label>
        <input id="manualIp" placeholder="10.10.10.50" style="width:180px"></div>
    </div>
    <div class="hint">
      公网端口不要用 <code>22</code>、<code>8006</code>、<code>9999</code>（主机自己占着）。
      目标列表来自运行中的 VM/容器，IP 由 DHCP 租约自动识别。
    </div>
  </div>
  <div class="card">
    <div class="bar">
      <h2 style="margin:0">当前规则 <span id="count" class="muted" style="font-weight:400"></span></h2>
      <div class="wan" id="wanInfo"></div>
    </div>
    <div id="rules"></div>
  </div>
</div>
<div class="toast" id="toast"></div>
<script>
function toast(m,e){var t=document.getElementById('toast');t.textContent=m;t.className='toast show'+(e?' err':'');setTimeout(function(){t.className='toast';},2200);}
async function api(p,b){
  var o=b?{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(b)}:{};
  var r=await fetch(p,o); var j=await r.json();
  if(j&&j.setup){location.href='/setup';return j;}
  if(!r.ok||j.error){throw new Error(j.error||('HTTP '+r.status));}
  return j;
}
async function load(){
  var s;
  try{ s=await api('/api/state'); }catch(e){ toast(e.message,true); return; }
  if(!s||!s.rules) return;
  document.getElementById('count').textContent='('+s.rules.length+')';
  document.getElementById('wanInfo').innerHTML='公网 IP <b class="mono">'+s.wan_ip+'</b>';
  var sel=document.getElementById('target'), cur=sel.value;
  var h='<option value="">-- 手动填写 IP --</option>';
  s.targets.forEach(function(t){
    var lb=(t.type==='ct'?'CT ':'VM ')+t.vmid+' · '+t.name+(t.ip?' · '+t.ip:' · 无IP');
    h+='<option value="'+t.ip+'">'+lb+'</option>';
  });
  sel.innerHTML=h; sel.value=cur;
  var box=document.getElementById('rules');
  if(!s.rules.length){ box.innerHTML='<div class="empty">还没有映射规则</div>'; return; }
  var t='<table><thead><tr><th>协议</th><th>公网端口</th><th>目标</th><th>状态</th><th></th></tr></thead><tbody>';
  s.rules.forEach(function(r){
    t+='<tr><td><span class="tag">'+r.proto+'</span></td>'+
       '<td class="mono"><b>'+s.wan_ip+':'+r.pub+'</b></td>'+
       '<td class="mono">'+r.dst+':'+r.dport+'</td>'+
       '<td>'+(r.active?'<span style="color:#0a7d32">生效中</span>':'<span style="color:#c02626">未生效</span>')+'</td>'+
       '<td style="text-align:right"><button class="danger" onclick="delRule(\''+r.proto+'\','+r.pub+')">删除</button></td></tr>';
  });
  box.innerHTML=t+'</tbody></table>';
}
async function addRule(){
  var proto=document.getElementById('proto').value;
  var pub=document.getElementById('pub').value.trim();
  var dport=document.getElementById('dport').value.trim();
  var dst=document.getElementById('target').value||document.getElementById('manualIp').value.trim();
  if(!pub||!dport||!dst){toast('各项都要填',true);return;}
  try{ await api('/api/add',{proto:proto,pub:Number(pub),dst:dst,dport:Number(dport)});
    toast('已添加 '+pub+' -> '+dst+':'+dport);
    document.getElementById('pub').value=''; document.getElementById('dport').value='';
    await load();
  }catch(e){toast(e.message,true);}
}
async function delRule(proto,pub){
  if(!confirm('删除公网端口 '+pub+' 的映射？'))return;
  try{ await api('/api/del',{proto:proto,pub:pub}); toast('已删除 '+pub); await load(); }
  catch(e){ toast(e.message,true); }
}
document.getElementById('target').addEventListener('change',function(){
  document.getElementById('manualWrap').style.display=this.value?'none':'block';
});
load(); setInterval(load,15000);
</script></body></html>
"""

SETUP_PAGE = r"""<!DOCTYPE html>
<html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>首次设置密码</title>
<style>
*{box-sizing:border-box;margin:0;padding:0}
body{font-family:-apple-system,"Segoe UI","Microsoft YaHei",sans-serif;background:#f4f5f7;display:flex;align-items:center;justify-content:center;min-height:100vh;padding:20px}
.box{background:#fff;border:1px solid #e3e5e8;border-radius:12px;padding:28px;width:100%;max-width:380px}
h1{font-size:18px;margin-bottom:6px}
p.sub{color:#6b7280;font-size:13px;margin-bottom:20px;line-height:1.6}
label{display:block;font-size:12px;color:#6b7280;margin-bottom:5px}
input{width:100%;height:38px;padding:0 11px;border:1px solid #d0d4da;border-radius:6px;font-size:13px;margin-bottom:14px;outline:none}
input:focus{border-color:#e57000;box-shadow:0 0 0 3px rgba(229,112,0,.12)}
button{width:100%;height:38px;border:0;border-radius:6px;background:#e57000;color:#fff;font-size:14px;font-weight:500;cursor:pointer}
button:hover{background:#c95f00}
.msg{font-size:13px;margin-top:12px;line-height:1.6}
.err{color:#c02626}
.okc{color:#0a7d32}
</style></head><body>
<div class="box">
  <h1>首次使用，请设置新密码</h1>
  <p class="sub">面板当前使用默认账号 <b>admin</b> / 密码 <b>admin</b>，首次登录请先改成你自己的密码（至少 8 位）。</p>
  <label>新密码（至少 8 位）</label>
  <input type="password" id="p1" autocomplete="new-password">
  <label>确认新密码</label>
  <input type="password" id="p2" autocomplete="new-password">
  <button onclick="save()">保存新密码</button>
  <div class="msg" id="msg"></div>
</div>
<script>
async function save(){
  var a=document.getElementById('p1').value, b=document.getElementById('p2').value;
  var m=document.getElementById('msg');
  if(a.length<8){ m.className='msg err'; m.textContent='密码至少 8 位'; return; }
  if(a!==b){ m.className='msg err'; m.textContent='两次输入不一致'; return; }
  try{
    var r=await fetch('/api/setpass',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({new:a})});
    var j=await r.json();
    if(!r.ok||j.error){ throw new Error(j.error||('HTTP '+r.status)); }
    m.className='msg okc';
    m.textContent='密码已修改，3 秒后跳转，请用新密码重新登录';
    setTimeout(function(){ location.href='/'; }, 3000);
  }catch(e){ m.className='msg err'; m.textContent=e.message; }
}
</script></body></html>
"""


def sh(cmd):
    return subprocess.run(cmd, shell=True, capture_output=True, text=True).stdout


def hash_pw(pw, salt):
    return hashlib.pbkdf2_hmac("sha256", pw.encode(), salt.encode(), ITER).hex()


def load_auth():
    d = {"user": "admin", "salt": "", "hash": "", "first": "0"}
    try:
        with open(AUTH, "r", encoding="utf-8") as f:
            for line in f:
                if "=" in line:
                    k, v = line.strip().split("=", 1)
                    d[k] = v
    except FileNotFoundError:
        pass
    return d


def save_auth(d):
    with open(AUTH, "w", encoding="utf-8") as f:
        for k in ("user", "salt", "hash", "first"):
            f.write("%s=%s\n" % (k, d.get(k, "")))
    os.chmod(AUTH, 0o600)


def read_conf():
    rules = []
    try:
        with open(CONF, "r", encoding="utf-8") as f:
            for line in f:
                s = line.strip()
                if not s or s.startswith("#"):
                    continue
                p = s.split()
                if len(p) < 4:
                    continue
                try:
                    rules.append({"proto": p[0], "pub": int(p[1]), "dst": p[2], "dport": int(p[3])})
                except ValueError:
                    continue
    except FileNotFoundError:
        pass
    return rules


def write_conf(rules):
    lines = ["# PVE NAT 端口转发规则（Web 面板与 pve-pf 命令共用）",
             "# 格式: 协议  公网端口  目标内网IP  目标端口", ""]
    for r in rules:
        lines.append("%-5s %-10d %-16s %-8d" % (r["proto"], r["pub"], r["dst"], r["dport"]))
    with open(CONF, "w", encoding="utf-8") as f:
        f.write("\n".join(lines) + "\n")


def active_rules():
    out = sh("iptables -t nat -S PVEFWD 2>/dev/null")
    s = set()
    for line in out.splitlines():
        m = re.search(r"-p (\w+).*--dport (\d+).*--to-destination ([\d.]+):(\d+)", line)
        if m:
            s.add((m.group(1), int(m.group(2)), m.group(3), int(m.group(4))))
    return s


def leases():
    d = {}
    try:
        with open("/var/lib/misc/dnsmasq.leases", "r", encoding="utf-8", errors="ignore") as f:
            for line in f:
                p = line.split()
                if len(p) >= 4:
                    d[p[1].lower()] = p[2]
    except FileNotFoundError:
        pass
    return d


def targets():
    lease = leases()
    out = []
    for line in sh("pct list 2>/dev/null").splitlines()[1:]:
        p = line.split()
        if len(p) < 2 or p[1] != "running":
            continue
        vmid = p[0]
        name = p[2] if len(p) > 2 else vmid
        cfg = sh("pct config %s 2>/dev/null" % vmid)
        m = re.search(r"hwaddr=([0-9A-Fa-f:]{17})", cfg)
        ip = lease.get(m.group(1).lower(), "") if m else ""
        if not ip:
            m2 = re.search(r"\bip=([\d.]+)/", cfg)
            if m2:
                ip = m2.group(1)
        out.append({"vmid": vmid, "type": "ct", "name": name, "ip": ip})
    for line in sh("qm list 2>/dev/null").splitlines()[1:]:
        p = line.split()
        if len(p) < 3 or p[2] != "running":
            continue
        vmid, name = p[0], p[1]
        cfg = sh("qm config %s 2>/dev/null" % vmid)
        ip = ""
        for mac in re.findall(r"([0-9A-Fa-f]{2}(?::[0-9A-Fa-f]{2}){5})", cfg):
            if mac.lower() in lease:
                ip = lease[mac.lower()]
                break
        out.append({"vmid": vmid, "type": "vm", "name": name, "ip": ip})
    return out


def wan_ip():
    out = sh("ip -4 -br a show eth0 2>/dev/null")
    m = re.search(r"inet (\d+\.\d+\.\d+\.\d+)", out)
    if m:
        return m.group(1)
    for tok in out.split():
        if "/" in tok:
            return tok.split("/")[0]
    return "?"


def valid_ip(s):
    p = s.split(".")
    if len(p) != 4:
        return False
    try:
        return all(0 <= int(x) <= 255 for x in p)
    except ValueError:
        return False


class H(BaseHTTPRequestHandler):
    server_version = "pve-pf-web/1.1"

    def log_message(self, fmt, *a):
        pass

    def _auth(self):
        a = load_auth()
        if not a["hash"]:
            return True
        h = self.headers.get("Authorization", "")
        if not h.startswith("Basic "):
            return False
        try:
            raw = base64.b64decode(h[6:]).decode("utf-8")
            u, p = raw.split(":", 1)
            if u != a["user"]:
                return False
            return hmac.compare_digest(hash_pw(p, a["salt"]), a["hash"])
        except Exception:
            return False

    def _need_auth(self):
        if self._auth():
            return False
        self.send_response(401)
        self.send_header("WWW-Authenticate", 'Basic realm="PVE Port Forward"')
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.end_headers()
        self.wfile.write("需要登录".encode("utf-8"))
        return True

    def _send(self, body, ctype="text/html; charset=utf-8", code=200):
        data = body.encode("utf-8") if isinstance(body, str) else body
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(data)

    def _json(self, o, code=200):
        self._send(json.dumps(o, ensure_ascii=False), "application/json; charset=utf-8", code)

    def do_GET(self):
        if self._need_auth():
            return
        a = load_auth()
        first = a.get("first") == "1"
        p = self.path.split("?")[0]
        if p == "/setup":
            return self._send(SETUP_PAGE)
        if p in ("/", "/index.html"):
            return self._send(SETUP_PAGE if first else PAGE)
        if p == "/api/state":
            if first:
                return self._json({"setup": True, "error": "请先修改初始密码"}, 403)
            act = active_rules()
            rules = []
            for r in read_conf():
                rules.append(dict(r, active=(r["proto"], r["pub"], r["dst"], r["dport"]) in act))
            return self._json({"rules": rules, "targets": targets(), "wan_ip": wan_ip()})
        self._json({"error": "not found"}, 404)

    def do_POST(self):
        if self._need_auth():
            return
        try:
            n = int(self.headers.get("Content-Length", "0"))
            body = json.loads(self.rfile.read(n).decode("utf-8")) if n else {}
        except Exception:
            return self._json({"error": "请求体格式错误"}, 400)

        p = self.path.split("?")[0]
        a = load_auth()

        if p == "/api/setpass":
            new = str(body.get("new", ""))
            if len(new) < 8:
                return self._json({"error": "密码至少 8 位"}, 400)
            salt = secrets.token_hex(16)
            a["salt"] = salt
            a["hash"] = hash_pw(new, salt)
            a["first"] = "0"
            save_auth(a)
            return self._json({"ok": True})

        if a.get("first") == "1":
            return self._json({"setup": True, "error": "请先修改初始密码"}, 403)

        if p == "/api/add":
            proto = str(body.get("proto", "")).lower()
            dst = str(body.get("dst", "")).strip()
            try:
                pub = int(body.get("pub", 0))
                dport = int(body.get("dport", 0))
            except Exception:
                return self._json({"error": "端口必须是数字"}, 400)
            if proto not in ("tcp", "udp"):
                return self._json({"error": "协议只能是 tcp 或 udp"}, 400)
            if not (1 <= pub <= 65535 and 1 <= dport <= 65535):
                return self._json({"error": "端口范围 1-65535"}, 400)
            if not valid_ip(dst):
                return self._json({"error": "目标 IP 格式不正确"}, 400)
            if pub in (22, 8006, PORT):
                return self._json({"error": "公网端口 %d 被主机占用，换一个" % pub}, 400)
            rules = read_conf()
            for r in rules:
                if r["pub"] == pub:
                    return self._json({"error": "公网端口 %d 已被规则 %s:%d 占用" % (pub, r["dst"], r["dport"])}, 400)
            rules.append({"proto": proto, "pub": pub, "dst": dst, "dport": dport})
            write_conf(rules)
            sh("systemctl restart %s" % SERVICE)
            return self._json({"ok": True})

        if p == "/api/del":
            proto = str(body.get("proto", "")).lower()
            try:
                pub = int(body.get("pub", 0))
            except Exception:
                return self._json({"error": "端口必须是数字"}, 400)
            rules = read_conf()
            left = [r for r in rules if not (r["pub"] == pub and r["proto"] == proto)]
            if len(left) == len(rules):
                return self._json({"error": "没有找到这条规则"}, 404)
            write_conf(left)
            sh("systemctl restart %s" % SERVICE)
            return self._json({"ok": True})

        self._json({"error": "not found"}, 404)


def main():
    # 明文学 HTTP，不用自签证书（浏览器不再弹证书告警）
    httpd = ThreadingHTTPServer(("0.0.0.0", PORT), H)
    print("HTTP on %d" % PORT, flush=True)
    httpd.serve_forever()


if __name__ == "__main__":
    main()
PVEWEB_PY
    chmod 755 /usr/local/sbin/pve-pf-web.py
}

setup_pf_web_auth() {
    local pass="admin" salt hash
    salt=$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')
    hash=$(python3 -c "import hashlib,sys;print(hashlib.pbkdf2_hmac('sha256',sys.argv[1].encode(),sys.argv[2].encode(),100000).hex())" "$pass" "$salt")

    cat > /etc/pve-pf-web.conf <<EOF
user=admin
salt=$salt
hash=$hash
first=1
EOF
    chmod 600 /etc/pve-pf-web.conf
    INIT_PASS="$pass"
}

module_4() {
    log "===== 模块 4 / 4：端口映射面板 ====="
    log "[4.1] 安装端口转发后端（pve-portforward）"
    install_pf_backend
    log "[4.2] 安装命令行工具 pve-pf"
    write_pf_cli
    log "[4.3] 写入 Web 面板程序 /usr/local/sbin/pve-pf-web.py"
    write_pf_web
    log "[4.4] 生成初始密码（PBKDF2 哈希存储）"
    setup_pf_web_auth

    log "[4.5] 启动面板服务 pve-pf-web（端口 $WEB_PORT）"
    cat > /etc/systemd/system/pve-pf-web.service <<EOF
[Unit]
Description=PVE Port Forward Web Panel
After=network-online.target pve-portforward.service
Wants=network-online.target

[Service]
Type=simple
Environment=PF_WEB_PORT=$WEB_PORT
ExecStart=/usr/bin/python3 /usr/local/sbin/pve-pf-web.py
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable pve-pf-web
    systemctl restart pve-pf-web || die "面板服务启动失败"
    sleep 2
    systemctl is-active pve-pf-web || die "面板未运行，查看 journalctl -u pve-pf-web"
    log "端口监听: $(ss -lntp 2>/dev/null | grep ":$WEB_PORT " | head -1)"

    state_set MOD4_done 1
    WEB_PASS_HINT="$INIT_PASS"
    ok "面板已启动，端口 $WEB_PORT"
}

# ============================================================
#  PVE 健康检查
# ============================================================
ensure_pve_health() {
    command -v pveversion >/dev/null 2>&1 || return 0
    log "检查 PVE 服务状态..."

    local ip
    ip=$(hostname --ip-address 2>/dev/null | head -1)
    if [ -z "$ip" ] || [[ "$ip" == 127.* ]]; then
        err "主机名解析到回环地址，pve-cluster 会失败。请检查 /etc/hosts"
        return 1
    fi

    local s
    for s in pve-cluster pvestatd pvedaemon pveproxy; do
        if ! systemctl is-active "$s" >/dev/null 2>&1; then
            log "启动服务 $s"
            systemctl start "$s" >/dev/null 2>&1
        fi
    done
    sleep 3

    if [ -d /etc/pve ] && command -v pvesm >/dev/null 2>&1; then
        if ! pvesm status 2>/dev/null | grep -qE "^(local|data)[[:space:]]"; then
            log "初始化存储配置（local -> /var/lib/vz）"
            pvesm add dir local --path /var/lib/vz \
                --content iso,vztmpl,backup,images,rootdir,snippets \
                --prune-backups keep-all=1 || warn "存储初始化失败，请在 Web 界面手动添加"
        else
            log "存储已就绪: $(pvesm status 2>/dev/null | awk 'NR>1{print $1}' | tr '\n' ' ')"
        fi
    fi

    local bad=0
    for s in pve-cluster pvestatd pvedaemon pveproxy; do
        systemctl is-active "$s" >/dev/null 2>&1 || { err "服务 $s 未运行"; bad=1; }
    done
    [ "$bad" -eq 0 ] && ok "PVE 四个核心服务全部正常"
    setup_local_ssh_trust >/dev/null 2>&1 || true
    return 0
}

# ============================================================
#  菜单与主流程
# ============================================================
interactive_menu() {
    show_env
    cat <<EOF

 ${C_B}请选择要执行的功能（可多选，用空格或逗号分隔）${C_R}

   ${C_G}1)${C_R} 系统准备       换国内镜像源、设置主机名与 hosts、时区
   ${C_G}2)${C_R} 安装 PVE       安装 PVE 内核与 proxmox-ve，清理旧内核（会重启 2-3 次）
   ${C_G}3)${C_R} 创建虚拟网段   新建 vmbr0 内网桥 + DHCP + NAT 出网（虚拟机靠它上网）
   ${C_G}4)${C_R} 端口映射面板   Web 界面管理端口转发（端口 $WEB_PORT，首次登录改密码）

   ${C_Y}a)${C_R} 全部安装（1 2 3 4）
   ${C_Y}q)${C_R} 退出

EOF
    local ans
    read_input " 输入 [1-4 / a / q]: " ans
    case "$ans" in
        q|Q|"") log "已退出"; exit 0 ;;
        a|A|all) DO_1=1; DO_2=1; DO_3=1; DO_4=1 ;;
        *)
            ans=$(echo "$ans" | tr ',' ' ')
            local x
            for x in $ans; do
                case "$x" in
                    1) DO_1=1 ;; 2) DO_2=1 ;; 3) DO_3=1 ;; 4) DO_4=1 ;;
                    *) warn "忽略无效选项: $x" ;;
                esac
            done ;;
    esac
    [ $((DO_1+DO_2+DO_3+DO_4)) -gt 0 ] || { log "没有选择任何功能"; exit 0; }

    # 软件源选择（涉及装包的模块才问）
    if [ "$DO_1" -eq 1 ] || [ "$DO_2" -eq 1 ]; then
        cat <<EOF

 ${C_B}软件源选择（安装 Debian 包和 PVE 使用）${C_R}

   ${C_G}1)${C_R} 系统提供的源   不修改现有 Debian 源，PVE 用官方源
   ${C_G}2)${C_R} 大陆源         中科大镜像（国内推荐）
   ${C_G}3)${C_R} 海外源         官方 deb.debian.org + download.proxmox.com

EOF
        local ms=""
        read_input " 输入 [1-3，默认 2 大陆源]: " ms
        case "$ms" in
            1) MIRROR="system" ;;
            3) MIRROR="global" ;;
            *) MIRROR="cn" ;;
        esac
        log "软件源选择: $MIRROR"
    fi

    if [ "$DO_3" -eq 1 ]; then
        local cidr=""
        read_input " 虚拟网段 [回车使用 $NAT_CIDR]: " cidr
        [ -n "${cidr:-}" ] && NAT_CIDR="$cidr"
        grep -qE '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$' <<< "$NAT_CIDR" || die "网段格式错误: $NAT_CIDR"
        NAT_GW=$(compute_gateway "$NAT_CIDR")
        log "虚拟网段: $NAT_CIDR   网关: $NAT_GW"
    fi

    local sel=""
    [ "$DO_1" -eq 1 ] && sel="$sel 1"
    [ "$DO_2" -eq 1 ] && sel="$sel 2"
    [ "$DO_3" -eq 1 ] && sel="$sel 3"
    [ "$DO_4" -eq 1 ] && sel="$sel 4"
    log "已选模块:$sel   软件源: $MIRROR   开始执行"
}

summary() {
    echo
    hr
    printf '%s 安装结果%s\n' "$C_B" "$C_R"
    hr
    command -v pveversion >/dev/null 2>&1 && printf ' PVE 版本    %s\n' "$(pveversion | head -1)"
    printf ' 内核        %s\n' "$(uname -r)"
    if [ "$(state_get MOD3_done)" = "1" ] || [ "$DO_3" -eq 1 ]; then
        printf ' 虚拟网段    %s  网关 %s\n' "$NAT_CIDR" "$NAT_GW"
        printf ' 虚拟机上网  选 DHCP，或静态填 网关 %s / DNS %s\n' "$NAT_GW" "$NAT_GW"
    fi
    if [ "$(state_get MOD4_done)" = "1" ] || [ "$DO_4" -eq 1 ]; then
        local ip
        ip=$(ip -4 -br a show "$(ip route show default | awk '/^default/{print $5;exit}')" 2>/dev/null | awk '{print $3}' | cut -d/ -f1 | head -1)
        printf ' 面板地址    http://%s:%s\n' "${ip:-<服务器IP>}" "$WEB_PORT"
        printf ' 面板账号    admin\n'
        printf ' 默认密码    %s   %s(首次登录必须修改)%s\n' "${WEB_PASS_HINT:-admin}" "$C_Y" "$C_R"
    fi
    echo
    command -v pveversion >/dev/null 2>&1 && printf ' PVE 面板    https://%s:8006  (PAM / root)\n' "${ip:-<服务器IP>}"
    echo
    hr
}

main() {
    parse_args "$@"

    detect_env
    show_env

    if [ "$CHECK_ONLY" -eq 1 ]; then
        preflight && ok "环境检查通过（未做任何改动）"
        exit 0
    fi

    # 安装自身，供重启后自动续跑
    local self
    self=$(readlink -f "$0" 2>/dev/null)
    if [ -n "$self" ] && [ -f "$self" ] && [ "$self" != "$SELFRUN" ]; then
        install -m 755 "$self" "$SELFRUN" 2>/dev/null || true
    fi

    [ "$RESUME" -eq 1 ] || preflight

    if [ "$RESUME" -eq 1 ]; then
        log "从状态文件续跑（STAGE=$(state_get STAGE)）"
        DO_1=$(state_get DO1); DO_2=$(state_get DO2)
        DO_3=$(state_get DO3); DO_4=$(state_get DO4)
        DO_1=${DO_1:-0}; DO_2=${DO_2:-0}; DO_3=${DO_3:-0}; DO_4=${DO_4:-0}
    else
        if [ $((DO_1+DO_2+DO_3+DO_4)) -eq 0 ]; then
            interactive_menu
        fi

        # 只选了 2（装 PVE）没选 1：如果 PVE 软件源还不可用，自动补做系统准备
        if [ "$DO_2" -eq 1 ] && [ "$DO_1" -eq 0 ]; then
            if ! apt-cache policy proxmox-ve 2>/dev/null | grep -q "Candidate: [0-9]"; then
                log "检测到尚未配置 PVE 软件源，自动先执行模块 1（系统准备）"
                DO_1=1
            fi
        fi

        # 保存本次选择与参数
        : > "$STATE"
        state_set DO1 "$DO_1"; state_set DO2 "$DO_2"
        state_set DO3 "$DO_3"; state_set DO4 "$DO_4"
        state_set NAT_CIDR "$NAT_CIDR"; state_set NAT_GW "$NAT_GW"
        state_set WEB_PORT "$WEB_PORT"; state_set MODE "$MODE"
        state_set MIRROR "$MIRROR"
        state_set STAGE start
    fi

    # 续跑时恢复参数
    NAT_CIDR=$(state_get NAT_CIDR); NAT_GW=$(state_get NAT_GW)
    WEB_PORT=$(state_get WEB_PORT); MODE=$(state_get MODE)
    [ -n "$(state_get MIRROR)" ] && MIRROR=$(state_get MIRROR)

    if [ "$DO_1" = "1" ] && [ "$(state_get MOD1_done)" != "1" ]; then
        module_1
    fi

    if [ "$DO_2" = "1" ] && [ "$(state_get STAGE)" != "pve_done" ]; then
        module_2
    fi

    if [ "$DO_3" = "1" ] && [ "$(state_get MOD3_done)" != "1" ]; then
        module_3
    fi

    if [ "$DO_4" = "1" ] && [ "$(state_get MOD4_done)" != "1" ]; then
        module_4
    fi

    if [ "$DO_2" = "1" ]; then
        ensure_pve_health
    fi

    state_set STAGE done
    cancel_resume
    rm -f "$STATE"

    summary
    log "全部完成，日志: $LOG"
}

main "$@"
