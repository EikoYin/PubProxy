#!/bin/bash

# ==============================================================================
# 全局环境与基础依赖检查
# ==============================================================================
if [ "$EUID" -ne 0 ]; then
    echo -e "${RED}错误：请使用 root 权限运行此脚本 (例如: sudo bash $0)${NC}"
    exit 1
fi

# ==============================================================================
# 公共工具函数
# ==============================================================================

# 启用 IPv4 与 IPv6 内核转发（旁路网关透明代理必需）
enable_ip_forward() {
    echo -e "\n${GREEN}=== 启用 IPv4 / IPv6 内核转发 ===${NC}"
    if [ -f /etc/sysctl.d/99-forward.conf ] && grep -q "net.ipv4.ip_forward=1" /etc/sysctl.d/99-forward.conf; then
        echo -e "检测到 IP 转发配置已存在，跳过重复写入。"
    else
        echo -e 'net.ipv4.ip_forward=1\nnet.ipv6.conf.all.forwarding=1' > /etc/sysctl.d/99-forward.conf
        sysctl --system > /dev/null
        echo -e "${GREEN}内核 IPv4/IPv6 转发已生效。${NC}"
    fi
}

# 配置 Mihomo 与 SingBox 的 Systemd 双向互斥锁，防止双内核同时启动抢占端口与 TUN 网卡
setup_systemd_conflict() {
    echo -e "\n${GREEN}=== 配置 Mihomo 与 SingBox 服务互斥防冲突 ===${NC}"
    mkdir -p /etc/systemd/system/mihomo.service.d
    cat << 'EOF' > /etc/systemd/system/mihomo.service.d/override.conf
[Unit]
Conflicts=sing-box.service
After=sing-box.service
EOF

    mkdir -p /etc/systemd/system/sing-box.service.d
    cat << 'EOF' > /etc/systemd/system/sing-box.service.d/override.conf
[Unit]
Conflicts=mihomo.service
After=mihomo.service
EOF

    systemctl daemon-reload
    echo -e "${GREEN}已通过 Systemd Override 配置双向互斥锁（启动其一将自动停止另一方）。${NC}"
}

# ==============================================================================
# 模块 1：服务端部署 - VPS 系统优化与安全加固
# ==============================================================================
server_optimize() {
    echo -e "${GREEN}=== 1. 校准系统时区为 Asia/Shanghai ===${NC}"
    timedatectl set-timezone Asia/Shanghai
    timedatectl set-ntp true
    echo -e "当前系统时间: ${GREEN}$(date '+%Y-%m-%d %H:%M:%S %Z')${NC}"

    echo -e "\n${GREEN}=== 2. 配置 Swap 虚拟内存 ===${NC}"
    CURRENT_SWAP=$(free -m | awk '/^Swap:/ {print $2}')
    if [ "$CURRENT_SWAP" -gt 0 ]; then
        echo -e "检测到系统已存在 Swap (${GREEN}${CURRENT_SWAP} MB${NC})，跳过创建。"
    else
        echo "系统当前无 Swap，开始配置虚拟内存："
        echo "【配置建议参考】"
        echo "  - 512MB ~ 1G 内存 VPS ：建议 Swap 设为 1G，swappiness 设为 10"
        echo "  - 2G ~ 4G 内存 VPS    ：建议 Swap 设为 2G，swappiness 设为 10"
        echo "  - 4G 以上内存 VPS     ：建议 Swap 设为 4G，swappiness 设为 5"
        
        while true; do
            read -p "请输入需要创建的 Swap 大小 (例如: 1G 或 1024M): " swap_size < /dev/tty
            if [[ "$swap_size" =~ ^[0-9]+[GgMm]$ ]]; then
                break
            else
                echo -e "${RED}格式无效！请输入数字加 G 或 M（例如 1G 或 1024M）。${NC}"
            fi
        done

        while true; do
            read -p "请输入 vm.swappiness 值 [0-100] (小内存推荐 10): " swap_tendency < /dev/tty
            if [[ "$swap_tendency" =~ ^[0-9]+$ ]] && [ "$swap_tendency" -ge 0 ] && [ "$swap_tendency" -le 100 ]; then
                break
            else
                echo -e "${RED}输入无效！请输入 0 到 100 之间的整数。${NC}"
            fi
        done

        echo -e "${YELLOW}正在创建 ${swap_size} 的 Swap 文件...${NC}"
        if ! fallocate -l "$swap_size" /swapfile 2>/dev/null; then
            SIZE_NUM=$(echo "$swap_size" | grep -oE '^[0-9]+')
            SIZE_UNIT=$(echo "$swap_size" | grep -oE '[GgMm]$' | tr '[:lower:]' '[:upper:]')
            if [ "$SIZE_UNIT" == "G" ]; then
                COUNT=$((SIZE_NUM * 1024))
            else
                COUNT=$SIZE_NUM
            fi
            dd if=/dev/zero of=/swapfile bs=1M count="$COUNT" status=progress
        fi

        chmod 600 /swapfile
        mkswap /swapfile
        swapon /swapfile
        
        if ! grep -q "/swapfile" /etc/fstab; then
            echo '/swapfile none swap sw 0 0' >> /etc/fstab
        fi

        echo "vm.swappiness=${swap_tendency}" > /etc/sysctl.d/99-swappiness.conf
        sysctl --system > /dev/null
        echo -e "${GREEN}Swap (${swap_size}) 已启用，vm.swappiness=${swap_tendency} 已生效。${NC}"
    fi

    echo -e "\n${GREEN}=== 3. 设置 IPv4 优先解析 ===${NC}"
    FIRST_IP=$(getent ahosts www.cloudflare.com 2>/dev/null | awk 'NR==1 {print $1}')
    if [[ "$FIRST_IP" == *":"* ]]; then
        echo -e "${YELLOW}检测到当前系统为 IPv6 优先 (${FIRST_IP})，正在修改 /etc/gai.conf...${NC}"
        if [ -f /etc/gai.conf ]; then
            sed -i 's/^#precedence ::ffff:0:0\/96  100/precedence ::ffff:0:0\/96  100/' /etc/gai.conf
            sed -i 's/^# precedence ::ffff:0:0\/96  100/precedence ::ffff:0:0\/96  100/' /etc/gai.conf
            if ! grep -q "^precedence ::ffff:0:0/96  100" /etc/gai.conf; then
                echo "precedence ::ffff:0:0/96  100" >> /etc/gai.conf
            fi
        else
            echo "precedence ::ffff:0:0/96  100" > /etc/gai.conf
        fi
        NEW_FIRST_IP=$(getent ahosts www.cloudflare.com 2>/dev/null | awk 'NR==1 {print $1}')
        echo -e "修改完成！当前解析优先地址: ${GREEN}${NEW_FIRST_IP}${NC}"
    else
        echo -e "检测到当前系统已是 IPv4 优先 (${GREEN}${FIRST_IP:-IPv4}${NC})，跳过修改。"
    fi

    echo -e "\n${GREEN}=== 4. 安装并配置 Fail2ban 防暴力破解 ===${NC}"
    if command -v fail2ban-client &> /dev/null && [ -f /etc/fail2ban/jail.d/sshd.local ]; then
        echo -e "检测到 Fail2ban 已安装且已存在 sshd 规则配置，跳过设置。"
    else
        echo -e "${YELLOW}正在安装并配置 Fail2ban（10分钟内失败5次封禁1小时）...${NC}"
        apt-get update -y && apt-get install -y fail2ban
        cat << 'EOF' > /etc/fail2ban/jail.d/sshd.local
[sshd]
enabled = true
backend = systemd
maxretry = 5
findtime = 10m
bantime = 1h
EOF
        systemctl enable --now fail2ban
        systemctl restart fail2ban
        echo -e "${GREEN}Fail2ban 已启动并加载 systemd sshd 规则。${NC}"
    fi

    echo -e "\n${GREEN}=== 5. 是否安装 Docker（含日志大小限制） ===${NC}"
    echo "请选择是否安装 Docker："
    echo "  1) 安装 Docker（自动配置单容器日志上限 100MB × 5 份）"
    echo "  2) 跳过安装"
    read -p "请输入选项 [1 或 2] (默认 2): " docker_choice < /dev/tty

    if [ "$docker_choice" == "1" ]; then
        echo -e "${YELLOW}正在安装 Docker...${NC}"
        curl -fsSL https://get.docker.com | sh
        systemctl enable --now docker
        
        echo -e "${YELLOW}正在配置 Docker 日志限制 (/etc/docker/daemon.json)...${NC}"
        mkdir -p /etc/docker
        cat << 'EOF' > /etc/docker/daemon.json
{
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "10m",
    "max-file": "3"
  }
}
EOF
        systemctl restart docker
        echo -e "${GREEN}Docker 安装及日志限制配置完成！${NC}"
    else
        echo "已跳过 Docker 安装。"
    fi

    echo -e "\n${GREEN}=== 6. 配置 UFW 防火墙与修改 SSH 端口 ===${NC}"
    apt-get update -y && apt-get install -y ufw

    CURRENT_SSH_PORT=$(ss -tlnp | grep -E 'sshd|ssh\.socket' | awk '{print $4}' | grep -oE '[0-9]+$' | head -n 1)
    CURRENT_SSH_PORT=${CURRENT_SSH_PORT:-22}

    while true; do
        read -p "请输入新的 SSH 端口号 [1-65535] (当前为 ${CURRENT_SSH_PORT}，直接回车保持不变): " new_ssh_port < /dev/tty
        if [ -z "$new_ssh_port" ]; then
            new_ssh_port=$CURRENT_SSH_PORT
            break
        elif [[ "$new_ssh_port" =~ ^[0-9]+$ ]] && [ "$new_ssh_port" -ge 1 ] && [ "$new_ssh_port" -le 65535 ]; then
            break
        else
            echo -e "${RED}端口号无效！请输入 1 到 65535 之间的纯数字。${NC}"
        fi
    done

    echo -e "\n${YELLOW}配置额外放行端口（SSH 端口 ${new_ssh_port} 已自动放行，切勿重复输入）：${NC}"
    echo "1) 仅放行 TCP 协议的端口（多个端口用空格隔开，例如: 80 8080，无则直接回车）："
    read -p "TCP 端口: " tcp_ports < /dev/tty

    echo "2) 同时放行 TCP+UDP 协议的端口（多个端口用空格隔开，例如: 443 8443，无则直接回车）："
    read -p "TCP+UDP 端口: " all_ports < /dev/tty

    ufw allow "${CURRENT_SSH_PORT}/tcp" > /dev/null
    if [ "$new_ssh_port" != "$CURRENT_SSH_PORT" ]; then
        ufw allow "${new_ssh_port}/tcp" > /dev/null
    fi

    if [ -n "$tcp_ports" ]; then
        for port in $tcp_ports; do
            if [[ "$port" =~ ^[0-9]+$ ]]; then
                ufw allow "${port}/tcp"
                echo -e "已放行 TCP 端口: ${GREEN}${port}/tcp${NC}"
            fi
        done
    fi

    if [ -n "$all_ports" ]; then
        for port in $all_ports; do
            if [[ "$port" =~ ^[0-9]+$ ]]; then
                ufw allow "${port}"
                echo -e "已放行 TCP+UDP 端口: ${GREEN}${port}${NC}"
            fi
        done
    fi

    ufw --force enable
    echo -e "${GREEN}UFW 防火墙已启动！${NC}"

    if [ "$new_ssh_port" != "$CURRENT_SSH_PORT" ]; then
        echo -e "${YELLOW}正在将 SSH 端口修改为 ${new_ssh_port}...${NC}"
        if grep -qE "^#?Port " /etc/ssh/sshd_config; then
            sed -i -E "s/^#?Port .*/Port ${new_ssh_port}/" /etc/ssh/sshd_config
        else
            echo "Port ${new_ssh_port}" >> /etc/ssh/sshd_config
        fi

        systemctl daemon-reload
        if systemctl is-active --quiet ssh.socket; then
            systemctl restart ssh.socket
        fi
        systemctl restart ssh
        echo -e "${GREEN}SSH 端口已修改为 ${new_ssh_port} 并重启服务。${NC}"
    else
        echo "SSH 端口保持 ${CURRENT_SSH_PORT} 不变。"
    fi

    echo -e "\n${GREEN}====================================================${NC}"
    echo -e "${GREEN}   VPS 初始化与安全优化全部完成！                     ${NC}"
    echo -e "   当前 SSH 端口: ${YELLOW}${new_ssh_port}${NC}                         "
    if [ "$new_ssh_port" != "$CURRENT_SSH_PORT" ]; then
        echo -e "   提示：用新端口 ${YELLOW}${new_ssh_port}${NC} 测试登录成功后，可执行以下命令删除旧端口规则："
        echo -e "   ${YELLOW}ufw delete allow ${CURRENT_SSH_PORT}/tcp${NC}"
    fi
    echo -e "${GREEN}====================================================${NC}"
    ufw status numbered
}

# ==============================================================================
# 模块 2：服务端部署 - 搭建 SingBox 代理节点
# ==============================================================================
server_node_install() {
    echo -e "${GREEN}=== 1. 检查并开启 BBR 拥塞控制 ===${NC}"
    CURRENT_CC=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "")
    CURRENT_QDISC=$(sysctl -n net.core.default_qdisc 2>/dev/null || echo "")

    if [ "$CURRENT_CC" == "bbr" ] && [ "$CURRENT_QDISC" == "fq" ]; then
        echo "BBR 与 fq 队列已处于开启状态，跳过配置。"
    else
        echo -e "${YELLOW}正在配置并开启 BBR...${NC}"
        cat << 'EOF' > /etc/sysctl.d/99-bbr.conf
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
EOF
        sysctl --system > /dev/null
        echo -e "当前拥塞控制算法: ${GREEN}$(sysctl -n net.ipv4.tcp_congestion_control)${NC}"
        echo -e "当前默认队列算法: ${GREEN}$(sysctl -n net.core.default_qdisc)${NC}"
    fi

    echo -e "\n${GREEN}=== 2. 安装 SingBox 官方内核 ===${NC}"
    echo -e "${YELLOW}正在从官方源安装 SingBox...${NC}"
    if ! curl -fsSL https://sing-box.app/install.sh | sh; then
        echo -e "${RED}错误：SingBox 官方安装脚本执行失败！${NC}"
        return 1
    fi

    if ! command -v sing-box >/dev/null 2>&1 || { [ ! -f /lib/systemd/system/sing-box.service ] && [ ! -f /etc/systemd/system/sing-box.service ]; }; then
        echo -e "${RED}错误：未检测到 sing-box 可执行文件或 systemd 服务，安装未成功！${NC}"
        return 1
    fi

    echo -e "\n${GREEN}=== 3. 配置 config.json ===${NC}"
    mkdir -p /etc/sing-box
    echo "请选择配置文件获取方式："
    echo "  1) 远程链接下载（支持 GitHub / Secret Gist 原始链接）"
    echo "  2) 本地手动上传（需自行 SFTP 传至 /etc/sing-box/config.json）"
    read -p "请输入选项 [1 或 2]: " cfg_choice < /dev/tty

    if [ "$cfg_choice" == "1" ]; then
        read -p "请输入配置文件的下载链接: " cfg_url < /dev/tty
        if [ -z "$cfg_url" ]; then
            echo -e "${RED}错误：下载链接不能为空！${NC}"
            return 1
        fi
        
        echo "正在下载配置文件..."
        if ! curl -fsSL "$cfg_url" -o /tmp/temp_config.json; then
            echo -e "${RED}错误：下载失败，请检查链接或网络！${NC}"
            return 1
        fi
        
        if [ -s /tmp/temp_config.json ]; then
            mv -f /tmp/temp_config.json /etc/sing-box/config.json
            echo -e "${GREEN}下载完成，已自动重命名为 config.json 并覆盖默认配置。${NC}"
        else
            rm -f /tmp/temp_config.json
            echo -e "${RED}错误：下载的文件为空，保留原配置并终止！${NC}"
            return 1
        fi
    else
        echo -e "${YELLOW}请现在将配置文件上传至 /etc/sing-box/ 目录，确保文件名为 config.json 并覆盖原文件。${NC}"
        read -p "确认已覆盖妥当后，按 [回车键] 继续..." < /dev/tty
    fi

    if [ ! -s /etc/sing-box/config.json ]; then
        echo -e "${RED}错误：未检测到 /etc/sing-box/config.json 或文件为空，操作终止！${NC}"
        return 1
    fi

    echo "正在校验配置文件语法..."
    if ! sing-box check -c /etc/sing-box/config.json; then
        echo -e "${RED}错误：SingBox 配置文件校验未通过，请检查配置！${NC}"
        return 1
    fi

    echo -e "\n${GREEN}=== 4. UFW 防火墙放行节点端口 ===${NC}"
    if command -v ufw &> /dev/null; then
        while true; do
            echo "请输入节点监听的端口号（默认同时放行 TCP+UDP，多个端口用空格分隔，例如: 443 8443）："
            read -p "端口号: " fw_ports < /dev/tty
            if [ -n "$fw_ports" ] && [[ "$fw_ports" =~ ^[0-9[:space:]]+$ ]]; then
                for port in $fw_ports; do
                    ufw allow "$port"
                    echo -e "已放行端口 (TCP+UDP): ${GREEN}${port}${NC}"
                done
                break
            else
                echo -e "${RED}输入无效！端口号不能为空且只能包含数字（多个端口用空格隔开），请重新输入。${NC}"
            fi
        done
    else
        echo -e "${YELLOW}未检测到 ufw 命令，跳过防火墙端口放行。${NC}"
    fi

    echo -e "\n${GREEN}=== 5. 赋予 SingBox 目录权限 ===${NC}"
    if id sing-box >/dev/null 2>&1; then
        chown -R sing-box:sing-box /etc/sing-box/
        echo "已将 /etc/sing-box/ 所有权赋予 sing-box 用户。"
    fi

    echo -e "\n${GREEN}=== 6. 设置开机自启并启动服务 ===${NC}"
    systemctl enable sing-box
    systemctl restart sing-box
    echo "SingBox 服务已启动并设为开机自启。"

    echo -e "\n${GREEN}=========================================${NC}"
    echo -e "${GREEN}  SingBox 服务端部署完成！当前状态如下： ${NC}"
    echo -e "${GREEN}=========================================${NC}"
    systemctl status sing-box --no-pager
}

# ==============================================================================
# 模块 3：客户端部署 - 旁路网关系统与网络配置优化
# ==============================================================================
client_optimize() {
    echo "=========================================="
    echo "   1. 清理安装时创建的普通用户（保留纯 root）"
    echo "=========================================="
    echo "当前系统中的普通用户（UID >= 1000）如下："
    awk -F: '$3 >= 1000 && $1 != "nobody" {print " - " $1}' /etc/passwd
    echo ""
    read -p "请输入要彻底删除的用户名（直接回车跳过此步）: " DEL_USER < /dev/tty

    if [ -n "$DEL_USER" ]; then
        if id "$DEL_USER" &>/dev/null; then
            echo "正在结束用户 $DEL_USER 的运行进程..."
            pkill -u "$DEL_USER" 2>/dev/null || true
            sleep 1
            if pgrep -u "$DEL_USER" &>/dev/null; then
                echo "检测到残留进程，正在强制结束..."
                pkill -9 -u "$DEL_USER" 2>/dev/null || true
                sleep 1
            fi
            userdel -r "$DEL_USER"
            echo "✅ 用户 $DEL_USER 及其主目录已彻底删除。"
        else
            echo "⚠️ 未找到用户 $DEL_USER，已跳过。"
        fi
    else
        echo "已跳过删除用户步骤。"
    fi

    echo ""
    echo "=========================================="
    echo "   2. 配置静态 IP 与锁定网关 DNS"
    echo "=========================================="
    DEFAULT_IFACE=$(ip route | awk '/default/ {print $5; exit}')
    CURRENT_IP=$(ip -4 addr show "$DEFAULT_IFACE" 2>/dev/null | awk '/inet / {print $2}' | cut -d/ -f1 | head -n1)
    CURRENT_GW=$(ip route | awk '/default/ {print $3; exit}')

    echo "检测到主网卡名称: ${DEFAULT_IFACE:-未识别}"
    echo "当前获取到的 IP : ${CURRENT_IP:-无}"
    echo "当前默认网关    : ${CURRENT_GW:-无}"
    echo ""

    read -p "确认要配置静态 IP 的网卡名称 [回车默认 ${DEFAULT_IFACE}]: " INPUT_IFACE < /dev/tty
    IFACE=${INPUT_IFACE:-$DEFAULT_IFACE}

    if [ -n "$CURRENT_IP" ]; then
        IP_PREFIX="${CURRENT_IP%.*}"
        DEFAULT_GW="${CURRENT_GW:-${IP_PREFIX}.1}"
    else
        DEFAULT_GW="${CURRENT_GW:-192.168.1.1}"
    fi

    local STATIC_IP=""
    if [ -n "$CURRENT_IP" ]; then
        read -p "请输入旁路网关静态 IP [回车默认 ${CURRENT_IP}]: " INPUT_STATIC_IP < /dev/tty
        STATIC_IP=${INPUT_STATIC_IP:-$CURRENT_IP}
    else
        while [ -z "$STATIC_IP" ]; do
            read -p "请输入旁路网关静态 IP (例如 192.168.1.2): " STATIC_IP < /dev/tty
        done
    fi

    read -p "请输入子网掩码 [回车默认 255.255.255.0]: " INPUT_MASK < /dev/tty
    NETMASK=${INPUT_MASK:-255.255.255.0}

    read -p "请输入主路由网关地址 [回车默认 ${DEFAULT_GW}]: " INPUT_GW < /dev/tty
    GATEWAY=${INPUT_GW:-$DEFAULT_GW}

    echo ""
    echo "即将写入以下网络配置："
    echo "  网卡名称 : $IFACE"
    echo "  静态 IP  : $STATIC_IP"
    echo "  子网掩码 : $NETMASK"
    echo "  默认网关 : $GATEWAY"
    echo "  DNS服务器: $GATEWAY（同步写入 resolv.conf.head 并阻止 dhcpcd 重复分配 IP）"
    read -p "确认无误并写入配置文件？(y/n) [默认 y]: " CONFIRM < /dev/tty
    CONFIRM=${CONFIRM:-y}

    if [[ "$CONFIRM" =~ ^[Yy]$ ]]; then
        cp /etc/network/interfaces /etc/network/interfaces.bak

        cat << EOF > /etc/network/interfaces
source /etc/network/interfaces.d/*

auto lo
iface lo inet loopback

allow-hotplug $IFACE
iface $IFACE inet static
    address $STATIC_IP
    netmask $NETMASK
    gateway $GATEWAY
    dns-nameservers $GATEWAY
EOF
        # 写入 resolv.conf.head 防止 dhcpcd 覆盖 DNS
        cat << EOF > /etc/resolv.conf.head
nameserver $GATEWAY
EOF
        echo "nameserver $GATEWAY" > /etc/resolv.conf

        # 防止 dhcpcd 继续对该网卡分配第二个动态 IP（避免双 IP 冲突）
        if [ -f /etc/dhcpcd.conf ]; then
            if ! grep -q "^denyinterfaces ${IFACE}" /etc/dhcpcd.conf; then
                echo "" >> /etc/dhcpcd.conf
                echo "# 静态 IP 网卡由 /etc/network/interfaces 接管，防止 dhcpcd 分配双 IP" >> /etc/dhcpcd.conf
                echo "denyinterfaces ${IFACE}" >> /etc/dhcpcd.conf
            fi
        fi

        if systemctl is-active --quiet dhcpcd 2>/dev/null; then
            systemctl restart dhcpcd
        fi

        echo -e "${GREEN}✅ 静态 IP 与网关 DNS (nameserver $GATEWAY) 已写入！${NC}"

        echo -e "\n请选择网络生效方式："
        echo "  1) 暂不重启网卡（推荐：保持当前 SSH 连接，全部配置完后统一 reboot 重启系统）"
        echo "  2) 立即重启网卡（警告：若修改了新 IP，当前 SSH 连接将立即断开）"
        read -p "请输入选项 [1 或 2] (默认 1): " apply_net < /dev/tty

        if [ "$apply_net" == "2" ]; then
            echo -e "${YELLOW}正在重启网络服务...${NC}"
            systemctl restart networking
            echo -e "${GREEN}✅ 网络服务已重启，当前静态 IP (${STATIC_IP}) 已生效！${NC}"
        else
            echo -e "${GREEN}已保留当前连接，新静态 IP (${STATIC_IP}) 将在下次 reboot 重启系统后正式生效。${NC}"
        fi
    else
        echo "已取消网络修改。"
    fi
}

# ==============================================================================
# 模块 4：客户端部署 - 安装 Mihomo 内核
# 参数 $1: "dual" 表示双内核模式
# 参数 $2: 预设网络环境 ("1"=国内加速, "2"=海外直连)，为空则现场询问
# ==============================================================================
client_install_mihomo() {
    local MODE=${1:-"single"}
    local PRESET_NET=${2:-""}

    echo -e "\n${GREEN}=== [Mihomo] 1. 安装 Mihomo 内核 ===${NC}"
    echo "请选择内核获取方式："
    echo "  1) 在线下载（自动获取最新 Release 版本）"
    echo "  2) 手动上传（自行上传二进制文件至 /usr/local/bin/mihomo）"
    read -p "请输入选项 [1 或 2] (默认 1): " bin_choice < /dev/tty

    if [ "$bin_choice" == "2" ]; then
        echo -e "${YELLOW}请现在将你的内核文件上传至 /usr/local/bin/ 目录，并确保重命名为 mihomo。${NC}"
        read -p "确认已放置妥当后，按 [回车键] 继续..." < /dev/tty
        
        if [ ! -f /usr/local/bin/mihomo ]; then
            echo -e "${RED}错误：未检测到 /usr/local/bin/mihomo 文件，操作终止！${NC}"
            return 1
        fi
    else
        local net_choice="$PRESET_NET"
        if [ -z "$net_choice" ]; then
            echo "请选择当前机器的网络环境："
            echo "  1) 国内环境（使用 gh-proxy.com 镜像加速）"
            echo "  2) 海外环境（直连 GitHub 官方源）"
            read -p "请输入选项 [1 或 2] (默认 1): " net_choice < /dev/tty
            net_choice=${net_choice:-1}
        fi

        echo "正在获取 Mihomo 最新版本号..."
        API_URL="https://api.github.com/repos/MetaCubeX/mihomo/releases/latest"
        [ "$net_choice" != "2" ] && API_URL="https://gh-proxy.com/${API_URL}"
        
        LATEST_TAG=$(curl -fsSL "$API_URL" | grep -oE '"tag_name":[[:space:]]*"v[^"]+"' | head -n 1 | grep -oE 'v[^"]+')
        
        if [ -z "$LATEST_TAG" ]; then
            echo -e "${RED}错误：获取最新版本号失败，请检查网络或改用手动上传模式！${NC}"
            return 1
        fi
        echo -e "检测到最新版本: ${GREEN}${LATEST_TAG}${NC}"

        DOWNLOAD_URL="https://github.com/MetaCubeX/mihomo/releases/download/${LATEST_TAG}/mihomo-linux-amd64-v3-${LATEST_TAG}.gz"
        if [ "$net_choice" != "2" ]; then
            DOWNLOAD_URL="https://gh-proxy.com/${DOWNLOAD_URL}"
        fi

        echo -e "${YELLOW}正在下载并解压 Mihomo 内核...${NC}"
        if ! curl -fsSL "$DOWNLOAD_URL" -o /tmp/mihomo.gz; then
            echo -e "${RED}错误：内核下载失败！${NC}"
            return 1
        fi
        gzip -d -f /tmp/mihomo.gz
        mv -f /tmp/mihomo /usr/local/bin/mihomo
    fi

    chmod 755 /usr/local/bin/mihomo
    echo -e "${GREEN}内核就绪，已赋予 755 执行权限。${NC}"

    echo -e "\n${GREEN}=== [Mihomo] 2. 配置 config.yaml ===${NC}"
    mkdir -p /etc/mihomo

    echo "请选择配置文件获取方式："
    echo "  1) 远程链接下载（支持 GitHub / Secret Gist 原始链接）"
    echo "  2) 本地手动上传（需自行 SFTP 传至 /etc/mihomo/config.yaml）"
    read -p "请输入选项 [1 或 2]: " cfg_choice < /dev/tty

    if [ "$cfg_choice" == "1" ]; then
        read -p "请输入配置文件的下载链接: " cfg_url < /dev/tty
        if [ -z "$cfg_url" ]; then
            echo -e "${RED}错误：下载链接不能为空！${NC}"
            return 1
        fi
        
        echo "正在下载配置文件..."
        if ! curl -fsSL "$cfg_url" -o /tmp/temp_config.yaml; then
            echo -e "${RED}错误：配置文件下载失败！${NC}"
            return 1
        fi
        
        if [ -s /tmp/temp_config.yaml ]; then
            mv -f /tmp/temp_config.yaml /etc/mihomo/config.yaml
            echo -e "${GREEN}下载完成，已自动重命名为 config.yaml 并存入 /etc/mihomo/。${NC}"
        else
            rm -f /tmp/temp_config.yaml
            echo -e "${RED}错误：下载的文件为空，操作终止！${NC}"
            return 1
        fi
    else
        echo -e "${YELLOW}请现在将配置文件上传至 /etc/mihomo/ 目录，并确保文件名为 config.yaml。${NC}"
        read -p "确认已上传妥当后，按 [回车键] 继续..." < /dev/tty
    fi

    if [ ! -s /etc/mihomo/config.yaml ]; then
        echo -e "${RED}错误：未检测到 /etc/mihomo/config.yaml 或文件为空，操作终止！${NC}"
        return 1
    fi

    echo "正在校验配置文件语法..."
    if ! /usr/local/bin/mihomo -t -d /etc/mihomo; then
        echo -e "${RED}错误：Mihomo 配置文件校验未通过，请检查配置！${NC}"
        return 1
    fi

    echo -e "\n${GREEN}=== [Mihomo] 3. 创建 systemd 守护服务 ===${NC}"
    cat << 'EOF' > /etc/systemd/system/mihomo.service
[Unit]
Description=mihomo Daemon, Another Clash Kernel.
After=network.target NetworkManager.service systemd-networkd.service iwd.service

[Service]
Type=simple
LimitNPROC=500
LimitNOFILE=1000000
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_RAW CAP_NET_BIND_SERVICE CAP_SYS_TIME CAP_SYS_PTRACE CAP_DAC_READ_SEARCH CAP_DAC_OVERRIDE
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_RAW CAP_NET_BIND_SERVICE CAP_SYS_TIME CAP_SYS_PTRACE CAP_DAC_READ_SEARCH CAP_DAC_OVERRIDE
Restart=always
ExecStartPre=/usr/bin/sleep 1s
ExecStart=/usr/local/bin/mihomo -d /etc/mihomo
ExecReload=/bin/kill -HUP $MAINPID

[Install]
WantedBy=multi-user.target
EOF
    echo "已写入 /etc/systemd/system/mihomo.service。"
    systemctl daemon-reload

    if [ "$MODE" == "single" ]; then
        systemctl enable mihomo
        systemctl restart mihomo
        enable_ip_forward
        echo -e "\n${GREEN}=========================================${NC}"
        echo -e "${GREEN}   Mihomo 部署全部完成！当前状态如下：    ${NC}"
        echo -e "${GREEN}=========================================${NC}"
        systemctl status mihomo --no-pager
    else
        echo -e "${YELLOW}[双内核模式] Mihomo 已配置就绪，暂不启动，等待主备设置...${NC}"
    fi
}

# ==============================================================================
# 模块 5：客户端部署 - 安装 SingBox 内核
# 参数 $1: "dual" 表示双内核模式
# 参数 $2: 预设网络环境 ("1"=国内加速, "2"=海外直连)，为空则现场询问
# ==============================================================================
client_install_singbox() {
    local MODE=${1:-"single"}
    local PRESET_NET=${2:-""}

    echo -e "\n${GREEN}=== [SingBox] 1. 安装 SingBox 内核 ===${NC}"
    local net_choice="$PRESET_NET"
    if [ -z "$net_choice" ]; then
        echo "请选择当前机器的网络环境："
        echo "  1) 国内环境（使用 gh-proxy.com 镜像加速）"
        echo "  2) 海外环境（直连官方源 sing-box.app）"
        read -p "请输入选项 [1 或 2] (默认 1): " net_choice < /dev/tty
        net_choice=${net_choice:-1}
    fi

    if [ "$net_choice" != "2" ]; then
        echo -e "${YELLOW}正在通过国内代理镜像安装 SingBox...${NC}"
        if ! curl -fsSL https://gh-proxy.com/https://raw.githubusercontent.com/SagerNet/sing-box/stable/docs/installation/tools/install.sh | sed 's#https://github.com/#https://gh-proxy.com/https://github.com/#' | sh; then
            echo -e "${RED}错误：SingBox 安装失败！${NC}"
            return 1
        fi
    else
        echo -e "${YELLOW}正在通过海外官方源安装 SingBox...${NC}"
        if ! curl -fsSL https://sing-box.app/install.sh | sh; then
            echo -e "${RED}错误：SingBox 安装失败！${NC}"
            return 1
        fi
    fi

    # 强制校验安装是否真正落盘成功
    if ! command -v sing-box >/dev/null 2>&1 || { [ ! -f /lib/systemd/system/sing-box.service ] && [ ! -f /etc/systemd/system/sing-box.service ]; }; then
        echo -e "${RED}错误：未检测到 sing-box 程序或 sing-box.service 服务，安装失败，已终止后续步骤！${NC}"
        return 1
    fi

    echo -e "\n${GREEN}=== [SingBox] 2. 配置 config.json ===${NC}"
    mkdir -p /etc/sing-box
    echo "请选择配置文件获取方式："
    echo "  1) 远程链接下载（支持 GitHub / Secret Gist 原始链接）"
    echo "  2) 本地手动上传（需自行 SFTP 传至 /etc/sing-box/config.json）"
    read -p "请输入选项 [1 或 2]: " cfg_choice < /dev/tty

    if [ "$cfg_choice" == "1" ]; then
        read -p "请输入配置文件的下载链接: " cfg_url < /dev/tty
        if [ -z "$cfg_url" ]; then
            echo -e "${RED}错误：下载链接不能为空！${NC}"
            return 1
        fi
        
        echo "正在下载配置文件..."
        if ! curl -fsSL "$cfg_url" -o /tmp/temp_config.json; then
            echo -e "${RED}错误：配置文件下载失败！${NC}"
            return 1
        fi
        
        if [ -s /tmp/temp_config.json ]; then
            mv -f /tmp/temp_config.json /etc/sing-box/config.json
            echo -e "${GREEN}下载完成，已自动重命名为 config.json 并覆盖原默认配置。${NC}"
        else
            rm -f /tmp/temp_config.json
            echo -e "${RED}错误：下载的文件为空，操作终止！${NC}"
            return 1
        fi
    else
        echo -e "${YELLOW}请现在将配置文件上传至 /etc/sing-box/ 目录，确保文件名为 config.json 并覆盖原文件。${NC}"
        read -p "确认已覆盖妥当后，按 [回车键] 继续..." < /dev/tty
    fi

    if [ ! -s /etc/sing-box/config.json ]; then
        echo -e "${RED}错误：未检测到 /etc/sing-box/config.json 或文件为空，操作终止！${NC}"
        return 1
    fi

    echo "正在校验配置文件语法..."
    if ! sing-box check -c /etc/sing-box/config.json; then
        echo -e "${RED}错误：SingBox 配置文件校验未通过，请检查配置！${NC}"
        return 1
    fi

    echo -e "\n${GREEN}=== [SingBox] 3. 赋予目录权限 ===${NC}"
    if id sing-box >/dev/null 2>&1; then
        chown -R sing-box:sing-box /etc/sing-box
        echo "已将 /etc/sing-box 所有权赋予 sing-box 用户。"
    fi

    if [ "$MODE" == "single" ]; then
        systemctl enable sing-box
        systemctl restart sing-box
        enable_ip_forward
        echo -e "\n${GREEN}=========================================${NC}"
        echo -e "${GREEN}   SingBox 部署全部完成！当前状态如下：   ${NC}"
        echo -e "${GREEN}=========================================${NC}"
        systemctl status sing-box --no-pager
    else
        echo -e "${YELLOW}[双内核模式] SingBox 已配置就绪，暂不启动，等待主备设置...${NC}"
    fi
}

# ==============================================================================
# 模块 6：客户端部署 - 同时安装 Mihomo 和 SingBox（双内核互斥共存）
# ==============================================================================
client_install_both() {
    echo -e "\n${GREEN}=== 双内核安装前置设置 ===${NC}"
    echo "请选择当前机器的网络环境（两款内核将共用此下载源设置）："
    echo "  1) 国内环境（使用 gh-proxy.com 镜像加速）"
    echo "  2) 海外环境（直连 GitHub / 官方源）"
    read -p "请输入选项 [1 或 2] (默认 1): " shared_net < /dev/tty
    shared_net=${shared_net:-1}

    echo -e "\n${CYAN}>>> 第一步：安装并配置 Mihomo <<<${NC}"
    if ! client_install_mihomo "dual" "$shared_net"; then
        echo -e "${RED}Mihomo 安装中断，已返回上一级菜单。${NC}"
        return 1
    fi

    echo -e "\n${CYAN}>>> 第二步：安装并配置 SingBox <<<${NC}"
    if ! client_install_singbox "dual" "$shared_net"; then
        echo -e "${RED}SingBox 安装中断，已返回上一级菜单。${NC}"
        return 1
    fi

    # 统一执行一次 IP 转发
    enable_ip_forward

    # 写入 Systemd 互斥防冲突规则
    setup_systemd_conflict

    while true; do
        echo -e "\n${GREEN}=== 请选择默认主用内核 ===${NC}"
        echo "  1. Mihomo（同时停止并禁用 SingBox）"
        echo "  2. SingBox（同时停止并禁用 Mihomo）"
        echo "  0. 返回上一级"
        read -p "请输入选项 [0-2]: " primary_choice < /dev/tty
        case "$primary_choice" in
            1)
                systemctl disable --now sing-box 2>/dev/null || true
                systemctl enable --now mihomo
                echo -e "\n${GREEN}====================================================${NC}"
                echo -e "${GREEN}  双内核部署完成！当前默认主用内核：Mihomo          ${NC}"
                echo -e "${GREEN}====================================================${NC}"
                systemctl status mihomo --no-pager
                break
                ;;
            2)
                systemctl disable --now mihomo 2>/dev/null || true
                systemctl enable --now sing-box
                echo -e "\n${GREEN}====================================================${NC}"
                echo -e "${GREEN}  双内核部署完成！当前默认主用内核：SingBox         ${NC}"
                echo -e "${GREEN}====================================================${NC}"
                systemctl status sing-box --no-pager
                break
                ;;
            0)
                echo "已取消主备激活，返回上一级菜单。"
                break
                ;;
            *)
                echo -e "${RED}输入无效，请输入 0-2！${NC}"
                ;;
        esac
    done
}

# ==============================================================================
# 模块 7：客户端部署 - 切换默认主用内核
# ==============================================================================
client_switch_core() {
    echo -e "\n${GREEN}=== 切换默认主用内核（同步修改开机自启与运行状态） ===${NC}"
    local m_active=$(systemctl is-active mihomo 2>/dev/null || echo "未安装")
    local m_enabled=$(systemctl is-enabled mihomo 2>/dev/null || echo "未安装")
    local s_active=$(systemctl is-active sing-box 2>/dev/null || echo "未安装")
    local s_enabled=$(systemctl is-enabled sing-box 2>/dev/null || echo "未安装")

    echo -e "当前内核状态："
    echo -e "  Mihomo  -> 运行状态: ${CYAN}${m_active}${NC} | 开机自启: ${CYAN}${m_enabled}${NC}"
    echo -e "  SingBox -> 运行状态: ${CYAN}${s_active}${NC} | 开机自启: ${CYAN}${s_enabled}${NC}"
    echo ""
    echo "  1. 切换为 Mihomo 为主（禁用并停止 SingBox，启用并启动 Mihomo）"
    echo "  2. 切换为 SingBox 为主（禁用并停止 Mihomo，启用并启动 SingBox）"
    echo "  0. 返回上一级"
    read -p "请输入选项 [0-2]: " sw_choice < /dev/tty

    case "$sw_choice" in
        1)
            if ! command -v /usr/local/bin/mihomo >/dev/null 2>&1 && [ ! -f /etc/systemd/system/mihomo.service ]; then
                echo -e "${RED}错误：未检测到 Mihomo 服务，请先安装 Mihomo！${NC}"
                return 1
            fi
            systemctl disable --now sing-box 2>/dev/null || true
            systemctl enable --now mihomo
            echo -e "\n${GREEN}✅ 已彻底切换为 Mihomo 为主用内核！${NC}"
            systemctl status mihomo --no-pager
            ;;
        2)
            if ! command -v sing-box >/dev/null 2>&1; then
                echo -e "${RED}错误：未检测到 SingBox 服务，请先安装 SingBox！${NC}"
                return 1
            fi
            systemctl disable --now mihomo 2>/dev/null || true
            systemctl enable --now sing-box
            echo -e "\n${GREEN}✅ 已彻底切换为 SingBox 为主用内核！${NC}"
            systemctl status sing-box --no-pager
            ;;
        0)
            echo "已返回上一级菜单。"
            ;;
        *)
            echo -e "${RED}无效选项，请输入 0-2！${NC}"
            ;;
    esac
}

# ==============================================================================
# 模块 8：客户端部署 - 查看当前网络与代理状态
# ==============================================================================
client_check_status() {
    echo -e "\n${GREEN}====================================================${NC}"
    echo -e "${GREEN}           旁路网关当前网络与代理内核状态           ${NC}"
    echo -e "${GREEN}====================================================${NC}"

    local iface=$(ip route | awk '/default/ {print $5; exit}')
    local ips=$(ip -4 addr show "$iface" 2>/dev/null | awk '/inet / {print $2}' | tr '\n' ' ')
    local gw=$(ip route | awk '/default/ {print $3; exit}')
    local dns=$(grep -E '^nameserver' /etc/resolv.conf 2>/dev/null | awk '{print $2}' | tr '\n' ' ')
    local fwd4=$(sysctl -n net.ipv4.ip_forward 2>/dev/null || echo "0")
    local fwd6=$(sysctl -n net.ipv6.conf.all.forwarding 2>/dev/null || echo "0")

    echo -e "${CYAN}[网络配置]${NC}"
    echo -e "  主网卡接口 : ${GREEN}${iface:-未识别}${NC}"
    echo -e "  本机 IPv4  : ${GREEN}${ips:-无}${NC}"
    echo -e "  默认网关   : ${GREEN}${gw:-无}${NC}"
    echo -e "  当前 DNS   : ${GREEN}${dns:-空 (警告: 未生效!)}${NC}"
    echo -e "  内核转发   : IPv4=${GREEN}${fwd4}${NC} | IPv6=${GREEN}${fwd6}${NC}"

    echo -e "\n${CYAN}[代理内核状态]${NC}"
    local m_act=$(systemctl is-active mihomo 2>/dev/null || echo "未安装")
    local m_enb=$(systemctl is-enabled mihomo 2>/dev/null || echo "未安装")
    local s_act=$(systemctl is-active sing-box 2>/dev/null || echo "未安装")
    local s_enb=$(systemctl is-enabled sing-box 2>/dev/null || echo "未安装")
    echo -e "  Mihomo     : 运行=${YELLOW}${m_act}${NC} | 开机自启=${YELLOW}${m_enb}${NC}"
    echo -e "  SingBox    : 运行=${YELLOW}${s_act}${NC} | 开机自启=${YELLOW}${s_enb}${NC}"
    echo -e "${GREEN}====================================================${NC}"
    read -p "按 [回车键] 返回菜单..." < /dev/tty
}

# ==============================================================================
# 菜单导航系统
# ==============================================================================
menu_client_node() {
    while true; do
        echo -e "\n${CYAN}--- 客户端部署 > 代理内核安装与管理 ---${NC}"
        echo "  1. 单独安装 Mihomo"
        echo "  2. 单独安装 SingBox"
        echo "  3. 同时安装 Mihomo 和 SingBox（双内核互斥共存）"
        echo "  4. 切换默认主用内核（自动停止并禁用另一内核）"
        echo "  0. 返回上一级"
        read -p "请选择 [0-4]: " sub_node_choice < /dev/tty
        case "$sub_node_choice" in
            1) client_install_mihomo "single" ;;
            2) client_install_singbox "single" ;;
            3) client_install_both ;;
            4) client_switch_core ;;
            0) break ;;
            *) echo -e "${RED}无效选项，请重新输入！${NC}" ;;
        esac
    done
}

menu_client() {
    while true; do
        echo -e "\n${CYAN}=== 客户端部署（本地旁路网关 / 透明代理） ===${NC}"
        echo "  1. 旁路网关基础优化（清理普通用户 / 配置静态 IP 与锁定网关 DNS）"
        echo "  2. 代理内核管理（安装 Mihomo / SingBox / 双内核切换）"
        echo "  3. 查看当前网络与代理状态"
        echo "  4. 重启系统 (reboot)"
        echo "  0. 返回上一级"
        read -p "请选择 [0-4]: " client_choice < /dev/tty
        case "$client_choice" in
            1) client_optimize ;;
            2) menu_client_node ;;
            3) client_check_status ;;
            4)
                read -p "确认立即重启系统？(y/n) [默认 n]: " rb_confirm < /dev/tty
                if [[ "$rb_confirm" =~ ^[Yy]$ ]]; then
                    echo -e "${YELLOW}正在重启系统...${NC}"
                    reboot
                else
                    echo "已取消重启。"
                fi
                ;;
            0) break ;;
            *) echo -e "${RED}无效选项，请重新输入！${NC}" ;;
        esac
    done
}

menu_server() {
    while true; do
        echo -e "\n${CYAN}=== 服务端部署（海外 VPS 落地节点） ===${NC}"
        echo "  1. VPS 初始化与安全加固（时区 / Swap / IPv4优先 / Fail2ban / Docker / 防火墙与SSH端口）"
        echo "  2. 搭建 SingBox 代理节点（BBR / 安装内核 / 配置与校验 / 防火墙放行）"
        echo "  0. 返回上一级"
        read -p "请选择 [0-2]: " server_choice < /dev/tty
        case "$server_choice" in
            1) server_optimize ;;
            2) server_node_install ;;
            0) break ;;
            *) echo -e "${RED}无效选项，请重新输入！${NC}" ;;
        esac
    done
}

# 首页主循环入口
while true; do
    echo -e "\n${GREEN}======================================================${NC}"
    echo -e "${GREEN}          VPS 节点 & 本地旁路网关一键部署脚本         ${NC}"
    echo -e "${GREEN}======================================================${NC}"
    echo "  1. 服务端部署（海外 VPS 落地节点）"
    echo "  2. 客户端部署（本地旁路网关 / 透明代理）"
    echo "  0. 退出脚本"
    read -p "请选择 [0-2]: " main_choice < /dev/tty
    case "$main_choice" in
        1) menu_server ;;
        2) menu_client ;;
        0) echo "已退出。"; exit 0 ;;
        *) echo -e "${RED}无效选项，请重新输入！${NC}" ;;
    esac
done
