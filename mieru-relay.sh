#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

APP="Mieru Relay Manager"
SCRIPT_PATH="/root/mieru-relay.sh"
BASE="/etc/mieru-relay"
DATA="$BASE/data"
EXPORT="$BASE/export"
CORE="/usr/local/bin/mihomo-mieru"
CONFIG="$BASE/config.yaml"
SERVICE="mieru-relay.service"
UNIT="/etc/systemd/system/$SERVICE"
LINK="/usr/local/bin/m"

USERS="$DATA/users.json"
POOL="$DATA/ss_pool.json"
SETTINGS="$DATA/settings.json"

GREEN='\033[1;32m'
RED='\033[1;31m'
YELLOW='\033[1;33m'
CYAN='\033[1;36m'
BOLD='\033[1m'
RESET='\033[0m'

die() {
    echo -e "${RED}[错误] $*${RESET}"
    return 1
}

clear_screen() {
    clear 2>/dev/null || true
}

title() {
    echo -e "${CYAN}========== ${BOLD}$1${RESET}${CYAN} ==========${RESET}"
}

# 菜单项：编号、文字、可选颜色
item() {
    echo -e "  ${YELLOW}$1.${RESET} ${3:-}$2${RESET}"
}

pause() {
    echo
    read -r -p "按回车继续..."
}

confirm_y_n() {
    local prompt="$1" answer
    read -r -p "$prompt [y/N]: " answer
    [[ "$answer" == "y" || "$answer" == "Y" ]]
}

require_root() {
    if [[ $EUID -ne 0 ]]; then
        echo "请使用 root 运行。"
        exit 1
    fi
}

install_dependencies() {
    local missing=()
    local cmd

    for cmd in curl jq gzip ss systemctl; do
        command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
    done

    if ((${#missing[@]})); then
        echo "缺少依赖：${missing[*]}"
        echo "正在安装依赖..."

        if command -v apt-get >/dev/null 2>&1; then
            apt-get -qq update
            DEBIAN_FRONTEND=noninteractive apt-get -y -qq install \
                curl jq gzip iproute2 systemd

        elif command -v dnf >/dev/null 2>&1; then
            dnf -q install -y curl jq gzip iproute systemd

        elif command -v yum >/dev/null 2>&1; then
            yum -q install -y curl jq gzip iproute systemd

        else
            die "不支持的包管理器，请使用 Debian/Ubuntu 或 RHEL 系。"
            exit 1
        fi
    fi

    for cmd in curl jq gzip ss systemctl; do
        command -v "$cmd" >/dev/null 2>&1 ||
            { die "依赖安装后仍缺少：$cmd"; exit 1; }
    done

    [[ -d /run/systemd/system ]] ||
        { die "当前系统没有运行 systemd，无法使用本脚本的服务管理功能。"; exit 1; }
}

init_files() {
    mkdir -p "$DATA" "$EXPORT"

    [[ -f "$USERS" ]] || echo '[]' > "$USERS"
    [[ -f "$POOL" ]] || echo '[]' > "$POOL"
    chmod 600 "$USERS" "$POOL"

    if [[ ! -f "$SETTINGS" ]]; then
        jq -n '{
            listen: "::",
            ipv6: false,
            server_address: ""
        }' > "$SETTINGS"
    fi

    # 默认双栈监听（listen "::"），但固定关闭 mihomo 的 IPv6 解析/出站：
    # 只需要 v6 入站可用，不需要解析/出站 v6。
    # 旧版配置没有 ipv6 字段 → 迁为双栈监听并清理遗留字段；
    # 已有的 ipv6=true 也统一归一为 false。
    if ! jq -e 'has("ipv6")' "$SETTINGS" >/dev/null; then
        jq 'del(.next_port) | .ipv6 = false |
            (if .listen == "0.0.0.0" or .listen == "" then .listen = "::" else . end)' \
            "$SETTINGS" > "$SETTINGS.tmp"
        mv "$SETTINGS.tmp" "$SETTINGS"
    elif jq -e '.ipv6 != false' "$SETTINGS" >/dev/null; then
        jq '.ipv6 = false' "$SETTINGS" > "$SETTINGS.tmp"
        mv "$SETTINGS.tmp" "$SETTINGS"
    fi

    jq -e 'type == "object" and
        (.listen | type == "string") and
        (.ipv6 | type == "boolean")' "$SETTINGS" >/dev/null ||
        { die "监听设置格式错误：$SETTINGS"; exit 1; }

    chmod 600 "$SETTINGS"
    chmod 700 "$BASE" "$DATA" "$EXPORT"
    for export_file in "$EXPORT"/*; do
        [[ -f "$export_file" ]] && chmod 600 "$export_file"
    done

    jq -e 'type == "array"' "$USERS" >/dev/null ||
        { die "用户数据库格式错误：$USERS"; exit 1; }

    jq -e 'type == "array"' "$POOL" >/dev/null ||
        { die "SS 节点数据库格式错误：$POOL"; exit 1; }
}

install_shortcut() {
    if [[ ! -f "$SCRIPT_PATH" ]]; then
        if [[ -f "${BASH_SOURCE[0]}" ]]; then
            install -m 700 "${BASH_SOURCE[0]}" "$SCRIPT_PATH"
        else
            echo -e "${YELLOW}注意：请将脚本保存为 $SCRIPT_PATH 后再运行，本次跳过快捷命令。${RESET}"
            return 0
        fi
    fi

    if [[ -e "$LINK" && ! -L "$LINK" ]]; then
        echo -e "${YELLOW}注意：$LINK 已存在且不是软链接，未覆盖。${RESET}"
        return 0
    fi

    if [[ -L "$LINK" ]]; then
        local target
        target="$(readlink -f "$LINK" 2>/dev/null || true)"
        if [[ "$target" != "$SCRIPT_PATH" ]]; then
            echo -e "${YELLOW}注意：$LINK 指向其他程序，未覆盖。${RESET}"
            return 0
        fi
    fi

    ln -sfn "$SCRIPT_PATH" "$LINK"
    chmod +x "$SCRIPT_PATH"
}

# 只返回版本号，如 v1.19.35。先完整读取输出再解析，
# 避免 head 提前关闭管道，在 pipefail 下被判为失败
version_info() {
    [[ -x "$CORE" ]] || { echo "未安装"; return 0; }

    local out
    out="$("$CORE" -v 2>/dev/null)" || out=""

    if [[ "$out" =~ [[:space:]](v[0-9]+(\.[0-9]+)+[^[:space:]]*) ]]; then
        echo "${BASH_REMATCH[1]}"
    else
        echo "版本读取失败"
    fi
}

service_state() {
    if systemctl is-active --quiet "$SERVICE" 2>/dev/null; then
        echo -e "${GREEN}运行中${RESET}"
    elif systemctl is-failed --quiet "$SERVICE" 2>/dev/null; then
        echo -e "${RED}运行失败${RESET}"
    else
        echo -e "${RED}未运行${RESET}"
    fi
}

startup_state() {
    if systemctl is-enabled --quiet "$SERVICE" 2>/dev/null; then
        echo -e "${GREEN}已启用${RESET}"
    else
        echo -e "${RED}未启用${RESET}"
    fi
}

# 清屏并显示顶部标题，主菜单和子菜单共用
show_banner() {
    clear_screen
    echo -e "${CYAN}==============================================${RESET}"
    echo -e "${BOLD}             $APP${RESET}"
    echo -e "${CYAN}==============================================${RESET}"
}

show_header() {
    show_banner

    echo -e "快捷命令：在终端输入 ${YELLOW}[m]${RESET} 打开管理面板"
    echo -e "Mihomo 安装：$(if [[ -x "$CORE" ]]; then echo -e "${GREEN}已安装${RESET}"; else echo -e "${RED}未安装${RESET}"; fi)"
    echo -e "当前版本：$(version_info)"
    echo -e "运行状态：$(service_state)"
    echo -e "开机自启动：$(startup_state)"
    echo -e "监听模式：$(listen_mode_text)"

    echo -e "${CYAN}----------------------------------------------${RESET}"
    echo "SS 节点数量：$(jq 'length' "$POOL")"
    echo "Mieru 用户数量：$(jq 'length' "$USERS")"
    echo -e "${CYAN}==============================================${RESET}"
    echo
}

valid_port() {
    [[ "$1" =~ ^[0-9]+$ ]] &&
        ((10#$1 >= 1 && 10#$1 <= 65535))
}

valid_name() {
    [[ "$1" =~ ^[a-zA-Z0-9_.-]{1,32}$ ]]
}

valid_ss_name() {
    jq -en --arg v "$1" \
        '($v | length) >= 1 and ($v | length) <= 32 and ($v | test("[[:cntrl:]]") | not)' \
        >/dev/null
}

port_used() {
    local port="$1"
    ss -H -lntu 2>/dev/null |
        awk -v p=":${port}$" '$5 ~ p { found=1 } END { exit !found }'
}

snapshot_data() {
    cp "$USERS" "$USERS.bak"
    cp "$POOL" "$POOL.bak"
    cp "$SETTINGS" "$SETTINGS.bak"
}

restore_data() {
    if [[ -f "$USERS.bak" ]]; then mv "$USERS.bak" "$USERS"; fi
    if [[ -f "$POOL.bak" ]]; then mv "$POOL.bak" "$POOL"; fi
    if [[ -f "$SETTINGS.bak" ]]; then mv "$SETTINGS.bak" "$SETTINGS"; fi
    return 0
}

clear_snapshot() {
    rm -f "$USERS.bak" "$POOL.bak" "$SETTINGS.bak"
}

ensure_service() {
    cat > "$UNIT" <<EOF || return 1
[Unit]
Description=Mieru Relay - Mihomo
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=$CORE -d $BASE -f $CONFIG
Restart=always
RestartSec=3
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload || return 1
    systemctl enable "$SERVICE" >/dev/null || return 1
}

build_config() {
    local output="$1"

    jq -n \
        --slurpfile users "$USERS" \
        --slurpfile pool "$POOL" \
        --arg listen "$(jq -r '.listen' "$SETTINGS")" \
        '
        ($users[0]) as $u |
        ($pool[0]) as $p |
        {
            "mode": "rule",
            "log-level": "warning",
            "ipv6": false,
            "proxies": [
                $p[] |
                {
                    "name": ("SS_" + .id),
                    "type": "ss",
                    "server": .server,
                    "port": .port,
                    "cipher": .cipher,
                    "password": .password,
                    "udp": true
                } + (if .uot == true then
                    {"udp-over-tcp": true, "udp-over-tcp-version": 2}
                else {} end)
            ],
            "listeners": [
                $u[] |
                {
                    "name": ("mieru_" + .id),
                    "type": "mieru",
                    "listen": $listen,
                    "port": .port,
                    "transport": .transport,
                    "users": {
                        (.username): .password
                    },
                    "proxy": ("SS_" + .ss_id)
                }
            ],
            "rules": ["MATCH,DIRECT"]
        }
        ' > "$output"
}

apply_config() {
    [[ -x "$CORE" ]] || {
        echo "Mihomo 尚未安装，配置暂存，安装 Mihomo 后自动应用。"
        return 0
    }

    local candidate="$BASE/config.new.yaml"
    local old="$BASE/config.previous.yaml"

    build_config "$candidate" || {
        rm -f "$candidate"
        die "配置生成失败。"
        return 1
    }

    echo "正在检查并应用配置..."

    if ! "$CORE" -t -d "$BASE" -f "$candidate" >/dev/null; then
        rm -f "$candidate"
        die "配置检查失败，未应用新配置。"
        return 1
    fi

    if [[ -f "$CONFIG" ]]; then
        cp "$CONFIG" "$old"
    else
        rm -f "$old"
    fi

    mv "$candidate" "$CONFIG"

    if ! ensure_service; then
        [[ -f "$old" ]] && cp "$old" "$CONFIG"
        die "服务文件写入或启用失败，未应用新配置。"
        return 1
    fi

    if ! systemctl restart "$SERVICE"; then
        echo "服务重启失败，正在恢复旧配置..."

        if [[ -f "$old" ]]; then
            cp "$old" "$CONFIG"
            systemctl restart "$SERVICE" || true
        else
            rm -f "$CONFIG"
        fi

        return 1
    fi

    local waited=0
    while ((waited < 5)) && ! systemctl is-active --quiet "$SERVICE"; do
        sleep 0.5
        waited=$((waited + 1))
    done

    if ! systemctl is-active --quiet "$SERVICE"; then
        echo "服务启动失败，正在恢复旧配置..."

        if [[ -f "$old" ]]; then
            cp "$old" "$CONFIG"
            systemctl restart "$SERVICE" || true
        fi

        return 1
    fi

    rm -f "$old"

    local port failed=0 try ok
    while read -r port; do
        ok=0
        for try in 1 2 3 4 5; do
            if ss -H -lntup 2>/dev/null |
                awk -v p=":${port}$" '$5 ~ p && /mihomo/ { f=1 } END { exit !f }'; then
                ok=1
                break
            fi
            sleep 0.5
        done
        if ((ok == 0)); then
            echo -e "${YELLOW}警告：端口 $port 未监听成功，请查看运行日志。${RESET}"
            failed=1
        fi
    done < <(jq -r '.[].port' "$USERS")

    if ((failed == 0)); then
        ok "配置已应用，服务运行正常。"
    fi
}

ok() {
    echo -e "${GREEN}[成功] $*${RESET}"
}

download_core() {
    echo
    echo "正在检查 Mihomo 版本..."

    local api release tag arch asset tmp

    api="https://api.github.com/repos/MetaCubeX/mihomo/releases/latest"

    release="$(curl -fsSL --retry 3 "$api")" || {
        die "获取 Mihomo 版本失败。"
        return 1
    }

    tag="$(jq -r '.tag_name // empty' <<< "$release")"

    [[ -n "$tag" ]] || {
        die "无法读取版本号。"
        return 1
    }

    if [[ -x "$CORE" ]]; then
        local current
        current="$(version_info)"
        echo "当前版本：$current，最新版本：$tag"

        if [[ "$current" == "$tag" ]]; then
            confirm_y_n "已是最新版本，是否强制重装？" || return 0
        fi
    fi

    case "$(uname -m)" in
        x86_64|amd64) arch="amd64" ;;
        aarch64|arm64) arch="arm64" ;;
        armv7l) arch="armv7" ;;
        *)
            die "不支持的 CPU 架构：$(uname -m)"
            return 1
            ;;
    esac

    asset="$(jq -r --arg n "mihomo-linux-${arch}-compatible-${tag}.gz" \
        '.assets[] | select(.name == $n) | .browser_download_url' <<< "$release")"

    if [[ -z "$asset" ]]; then
        asset="$(jq -r --arg n "mihomo-linux-${arch}-${tag}.gz" \
            '.assets[] | select(.name == $n) | .browser_download_url' <<< "$release")"
    fi

    [[ -n "$asset" ]] || {
        die "没有找到适合当前架构的下载文件。"
        return 1
    }

    echo "正在下载并安装 Mihomo..."

    tmp="$(mktemp -d)"

    if ! curl -fsSL --retry 3 "$asset" -o "$tmp/core.gz"; then
        rm -rf "$tmp"
        die "下载失败。"
        return 1
    fi

    local expected actual
    expected="$(jq -r --arg u "$asset" \
        '.assets[] | select(.browser_download_url == $u) | .digest // empty' <<< "$release")"
    expected="${expected#sha256:}"
    actual="$(sha256sum "$tmp/core.gz" | cut -d' ' -f1)"

    if [[ -z "$expected" || "$actual" != "$expected" ]]; then
        rm -rf "$tmp"
        die "SHA256 校验失败或发布页未提供摘要，已放弃安装。"
        return 1
    fi

    if ! gzip -t "$tmp/core.gz"; then
        rm -rf "$tmp"
        die "下载文件校验失败。"
        return 1
    fi

    gzip -dc "$tmp/core.gz" > "$tmp/mihomo"
    chmod 755 "$tmp/mihomo"

    if ! "$tmp/mihomo" -v >/dev/null 2>&1; then
        rm -rf "$tmp"
        die "下载的 Mihomo 无法运行。"
        return 1
    fi

    if [[ -x "$CORE" ]]; then
        cp -a "$CORE" "$CORE.backup"
    fi

    install -m 755 "$tmp/mihomo" "$CORE"
    rm -rf "$tmp"

    ok "Mihomo 安装完成：$(version_info)"

    if ! apply_config; then
        if [[ -f "$CORE.backup" ]]; then
            mv "$CORE.backup" "$CORE"
            systemctl restart "$SERVICE" || true
        fi
        die "新版本应用失败，已尝试恢复旧版本。"
        return 1
    fi

    rm -f "$CORE.backup"
    ok "Mihomo 已自动启动并设置开机自启动。"
}

list_ss() {
    echo
    title "SS 节点池"

    jq -r '
        def c($n; $v): "\u001b[\($n)m\($v)\u001b[0m";
        if length == 0 then c("1;33"; "暂无 SS 节点")
        else .[] |
        "\(c("36"; "ID:")) \(c("1;33"; .id))\n" +
        "\(c("36"; "名称:")) \(c("1;32"; .name))\n" +
        "\(c("36"; "服务器:")) \(.server):\(.port)\n" +
        "\(c("36"; "加密:")) \(.cipher)\n" +
        "\(c("36"; "UDP over TCP:")) \(if .uot == true then c("1;32"; "开") else "关" end)\n"
        end
    ' "$POOL"
}

decode_ss_base64() {
    local value="$1"
    value="${value//-/+}"
    value="${value//_/\/}"
    while (( ${#value} % 4 != 0 )); do value+="="; done
    printf '%s' "$value" | base64 -d 2>/dev/null
}

uri_decode() {
    local value="$1" out="" match char
    while [[ "$value" =~ %([0-9A-Fa-f]{2}) ]]; do
        match="${BASH_REMATCH[0]}"
        printf -v char '%b' "\\x${BASH_REMATCH[1]}"
        out+="${value%%"$match"*}$char"
        value="${value#*"$match"}"
    done
    printf '%s' "$out$value"
}

choose_cipher() {
    local choice
    echo
    echo "选择 Shadowsocks 加密方式："
    echo "1. aes-128-gcm"
    echo "2. aes-192-gcm"
    echo "3. aes-256-gcm"
    echo "4. chacha20-ietf-poly1305"
    echo "5. xchacha20-poly1305"
    echo "6. 2022-blake3-aes-128-gcm"
    echo "7. 2022-blake3-aes-256-gcm"
    echo "8. 2022-blake3-chacha20-poly1305"
    local default_choice="3"
    case "${1:-aes-256-gcm}" in
        aes-128-gcm) default_choice="1" ;;
        aes-192-gcm) default_choice="2" ;;
        aes-256-gcm) default_choice="3" ;;
        chacha20-ietf-poly1305) default_choice="4" ;;
        xchacha20-poly1305) default_choice="5" ;;
        2022-blake3-aes-128-gcm) default_choice="6" ;;
        2022-blake3-aes-256-gcm) default_choice="7" ;;
        2022-blake3-chacha20-poly1305) default_choice="8" ;;
    esac
    read -r -p "请选择 [${default_choice}]: " choice
    case "${choice:-$default_choice}" in
        1) CIPHER_CHOICE="aes-128-gcm" ;;
        2) CIPHER_CHOICE="aes-192-gcm" ;;
        3) CIPHER_CHOICE="aes-256-gcm" ;;
        4) CIPHER_CHOICE="chacha20-ietf-poly1305" ;;
        5) CIPHER_CHOICE="xchacha20-poly1305" ;;
        6) CIPHER_CHOICE="2022-blake3-aes-128-gcm" ;;
        7) CIPHER_CHOICE="2022-blake3-aes-256-gcm" ;;
        8) CIPHER_CHOICE="2022-blake3-chacha20-poly1305" ;;
        *) die "无效的加密方式选择。"; return 1 ;;
    esac
}

parse_ss_link() {
    local link raw tag query decoded userinfo hostport auth
    local method password server port plain=0

    read -r -p "粘贴 SS 分享链接: " link
    [[ "$link" == ss://* ]] || { die "链接必须以 ss:// 开头。"; return 1; }

    raw="${link#ss://}"
    tag=""
    if [[ "$raw" == *#* ]]; then
        tag="${raw#*#}"
        raw="${raw%%#*}"
    fi
    # SIP002 查询参数不一定是插件。type=tcp 等传输标记可直接忽略；
    # 只有明确出现 plugin= 时才按 SIP003 插件处理并提示不支持。
    if [[ "$raw" == *\?* ]]; then
        query="${raw#*\?}"
        raw="${raw%%\?*}"
        if [[ "&$query&" == *"&plugin="* ]]; then
            die "该 SS 链接使用 SIP003 插件参数，当前 Mihomo 节点导入尚未配置插件支持。"
            return 1
        fi
        if [[ "$query" =~ (^|\&)type=([^\&]+) ]]; then
            local link_type="${BASH_REMATCH[2]}"
            [[ "$link_type" == "tcp" ]] || {
                die "当前只支持 Shadowsocks TCP 链接，检测到 type=$link_type。"
                return 1
            }
        fi
    fi
    raw="${raw%/}"

    if [[ "$raw" == *@* ]]; then
        userinfo="${raw%@*}"
        hostport="${raw##*@}"
        if [[ "$userinfo" == *:* ]]; then
            auth="$userinfo"
            plain=1
        else
            auth="$(decode_ss_base64 "$(uri_decode "$userinfo")")" || {
                die "无法解码 SS 用户信息。"; return 1;
            }
        fi
    else
        decoded="$(decode_ss_base64 "$raw")" || {
            die "无法识别 SS 链接格式。"; return 1;
        }
        [[ "$decoded" == *@* ]] || {
            die "SS 链接内容格式错误。"; return 1;
        }
        auth="${decoded%@*}"
        hostport="${decoded##*@}"
    fi

    [[ "$auth" == *:* ]] || { die "SS 链接缺少加密方式或密码。"; return 1; }
    method="${auth%%:*}"
    password="${auth#*:}"
    if ((plain)); then
        method="$(uri_decode "$method")"
        password="$(uri_decode "$password")"
    fi
    case "$method" in
        aes-128-gcm|aes-192-gcm|aes-256-gcm|chacha20-ietf-poly1305|xchacha20-poly1305|2022-blake3-aes-128-gcm|2022-blake3-aes-256-gcm|2022-blake3-chacha20-poly1305) ;;
        *) die "不支持的 Shadowsocks 加密方式：$method"; return 1 ;;
    esac
    [[ -n "$method" && -n "$password" ]] || {
        die "SS 链接的加密方式或密码为空。"; return 1;
    }

    if [[ "$hostport" =~ ^\[([^]]+)\]:([0-9]+)$ ]]; then
        server="${BASH_REMATCH[1]}"
        port="${BASH_REMATCH[2]}"
    elif [[ "$hostport" =~ ^(.+):([0-9]+)$ ]]; then
        server="${BASH_REMATCH[1]}"
        port="${BASH_REMATCH[2]}"
    else
        die "无法解析 SS 服务器地址和端口。"
        return 1
    fi

    valid_port "$port" || { die "SS 链接中的端口无效。"; return 1; }
    port=$((10#$port))
    [[ -n "$server" ]] || { die "SS 服务器地址为空。"; return 1; }

    SS_SERVER="$server"
    SS_PORT="$port"
    SS_CIPHER="$method"
    SS_PASSWORD="$password"

    if [[ -n "$tag" ]]; then
        tag="$(jq -rn --arg v "$(uri_decode "$tag")" \
            '$v | gsub("[[:cntrl:]]"; "") | .[0:32]')"
    fi
    SS_NAME="${tag:-ss_${server//[^a-zA-Z0-9_.-]/_}_${port}}"
    SS_NAME="${SS_NAME:0:32}"
    valid_ss_name "$SS_NAME" || SS_NAME="ss_${port}"
}

add_ss() {
    local mode name server port cipher password id

    echo
    echo "添加 SS 节点："
    echo "1. 粘贴 ss:// 分享链接（一键解析）"
    echo "2. 手动输入节点信息"
    read -r -p "请选择 [1]: " mode
    mode="${mode:-1}"

    if [[ "$mode" == "1" ]]; then
        parse_ss_link || return 1
        name="$SS_NAME"
        server="$SS_SERVER"
        port="$SS_PORT"
        cipher="$SS_CIPHER"
        password="$SS_PASSWORD"
        echo
        echo "解析结果："
        echo "节点名称：$name"
        echo "服务器：$server:$port"
        echo "加密方式：$cipher"
    elif [[ "$mode" == "2" ]]; then
        read -r -p "节点名称: " name
        valid_ss_name "$name" || { die "名称不能为空，且最多 32 个字符。"; return 1; }

        read -r -p "服务器地址: " server
        [[ -n "$server" ]] || { die "服务器不能为空。"; return 1; }

        read -r -p "服务器端口: " port
        valid_port "$port" || { die "端口无效。"; return 1; }
        port=$((10#$port))

        choose_cipher || return 1
        cipher="$CIPHER_CHOICE"

        read -r -s -p "密码: " password
        echo
        [[ -n "$password" ]] || { die "密码不能为空。"; return 1; }
    else
        die "无效选项。"
        return 1
    fi

    if jq -e --arg n "$name" 'any(.name == $n)' "$POOL" >/dev/null; then
        die "节点名称已存在。"
        return 1
    fi

    id="ss$(date +%s%N | sha256sum | cut -c1-10)"

    snapshot_data

    jq \
        --arg id "$id" \
        --arg name "$name" \
        --arg server "$server" \
        --argjson port "$port" \
        --arg cipher "$cipher" \
        --arg password "$password" \
        '. += [{
            id:$id,
            name:$name,
            server:$server,
            port:$port,
            cipher:$cipher,
            password:$password
        }]' "$POOL" > "$POOL.tmp"

    mv "$POOL.tmp" "$POOL"

    if apply_config; then
        clear_snapshot
        ok "SS 节点添加成功。"
    else
        restore_data
        apply_config || true
        die "添加失败，已恢复原数据。"
    fi
}

edit_ss() {
    list_ss
    local id old name server port cipher password

    read -r -p "输入节点 ID: " id
    old="$(jq -c --arg id "$id" '.[] | select(.id==$id)' "$POOL")"

    [[ -n "$old" ]] || { die "节点不存在。"; return 1; }

    read -r -p "新名称 [$(jq -r '.name' <<< "$old")]: " name
    read -r -p "新服务器 [$(jq -r '.server' <<< "$old")]: " server
    read -r -p "新端口 [$(jq -r '.port' <<< "$old")]: " port
    choose_cipher "$(jq -r '.cipher' <<< "$old")" || return 1
    cipher="$CIPHER_CHOICE"
    read -r -s -p "新密码（留空保留）: " password
    echo

    local uot uot_now uot_input
    uot="$(jq -r '.uot == true' <<< "$old")"
    uot_now="关"
    [[ "$uot" == "true" ]] && uot_now="开"
    read -r -p "UDP over TCP（需服务端支持）y=开 n=关 [当前：$uot_now，回车保留]: " uot_input
    case "$uot_input" in
        "") ;;
        y|Y) uot="true" ;;
        n|N) uot="false" ;;
        *) die "请输入 y、n 或直接回车。"; return 1 ;;
    esac

    name="${name:-$(jq -r '.name' <<< "$old")}"
    server="${server:-$(jq -r '.server' <<< "$old")}"
    port="${port:-$(jq -r '.port' <<< "$old")}"
    password="${password:-$(jq -r '.password' <<< "$old")}"

    valid_ss_name "$name" && valid_port "$port" ||
        { die "名称或端口无效。"; return 1; }
    port=$((10#$port))

    if jq -e --arg id "$id" --arg n "$name" \
        'any(.id!=$id and .name==$n)' "$POOL" >/dev/null; then
        die "节点名称已存在。"
        return 1
    fi

    snapshot_data

    jq \
        --arg id "$id" \
        --arg name "$name" \
        --arg server "$server" \
        --argjson port "$port" \
        --arg cipher "$cipher" \
        --arg password "$password" \
        --argjson uot "$uot" \
        'map(if .id==$id then
            .name=$name | .server=$server | .port=$port |
            .cipher=$cipher | .password=$password | .uot=$uot
        else . end)' "$POOL" > "$POOL.tmp"

    mv "$POOL.tmp" "$POOL"

    jq --arg id "$id" --arg name "$name" \
        'map(if .ss_id==$id then .ss_name=$name else . end)' \
        "$USERS" > "$USERS.tmp"

    mv "$USERS.tmp" "$USERS"

    if apply_config; then
        clear_snapshot
        ok "SS 节点修改成功。"
    else
        restore_data
        apply_config || true
        die "修改失败，已恢复原数据。"
    fi
}

delete_ss() {
    list_ss
    local id

    read -r -p "输入要删除的节点 ID: " id

    jq -e --arg id "$id" 'any(.id==$id)' "$POOL" >/dev/null ||
        { die "节点不存在。"; return 1; }

    if jq -e --arg id "$id" 'any(.ss_id==$id)' "$USERS" >/dev/null; then
        die "该 SS 节点仍被用户绑定，请先修改或删除相关用户。"
        return 1
    fi

    confirm_y_n "确认删除该 SS 节点？" || return 0

    echo "正在删除 SS 节点..."
    snapshot_data

    jq --arg id "$id" 'map(select(.id!=$id))' \
        "$POOL" > "$POOL.tmp"

    mv "$POOL.tmp" "$POOL"

    if apply_config; then
        clear_snapshot
        ok "节点已删除。"
    else
        restore_data
        apply_config || true
        die "删除失败，已恢复原数据。"
    fi
}

run() {
    set +e
    ( set -e; "$@" )
    set -e
}

ss_menu() {
    while true; do
        show_banner
        title "SS 节点管理"
        item 1 "查看节点"
        item 2 "添加节点" "$GREEN"
        item 3 "修改节点"
        item 4 "删除节点" "$RED"
        item 0 "返回" "$CYAN"
        echo

        read -r -p "请选择: " c

        case "$c" in
            1) run list_ss; pause ;;
            2) run add_ss; pause ;;
            3) run edit_ss; pause ;;
            4) run delete_ss; pause ;;
            0) return ;;
            *) echo -e "${RED}无效选项${RESET}"; sleep 1 ;;
        esac
    done
}

choose_ss() {
    list_ss

    (($(jq 'length' "$POOL") > 0)) ||
        { die "请先添加 SS 节点。"; return 1; }

    read -r -p "输入绑定的 SS 节点 ID: " SS_CHOICE

    jq -e --arg id "$SS_CHOICE" 'any(.id==$id)' "$POOL" >/dev/null ||
        { die "SS 节点不存在。"; return 1; }
}

list_users() {
    echo
    title "Mieru 用户"

    jq -r '
        def c($n; $v): "\u001b[\($n)m\($v)\u001b[0m";
        if length == 0 then c("1;33"; "暂无用户")
        else .[] |
        "\(c("36"; "ID:")) \(c("1;33"; .id))\n" +
        "\(c("36"; "备注:")) \(c("1;32"; .name))\n" +
        "\(c("36"; "用户名:")) \(.username)\n" +
        "\(c("36"; "端口:")) \(c("1;35"; .port))\n" +
        "\(c("36"; "传输:")) \(.transport)\n" +
        "\(c("36"; "SS:")) \(.ss_name)\n"
        end
    ' "$USERS"
}

# 未设置服务器地址时不生成客户端配置，避免“成功”后紧跟红色错误
export_user_if_ready() {
    local id="$1"
    if [[ -n "$(jq -r '.server_address // empty' "$SETTINGS")" ]]; then
        export_user "$id"
    else
        echo -e "${YELLOW}提示：尚未设置服务器公网 IP/域名，暂不生成客户端配置。${RESET}"
    fi
}

# 生成随机 Mieru 用户名和密码（结果放在 GEN_USERNAME / GEN_PASSWORD）
gen_mieru_credentials() {
    local u
    u="u$(head -c 9 /dev/urandom | base64 | tr '+/' '-_' | tr -d '=\n')"
    while jq -e --arg n "$u" 'any(.username==$n)' "$USERS" >/dev/null; do
        u="u$(head -c 9 /dev/urandom | base64 | tr '+/' '-_' | tr -d '=\n')"
    done
    GEN_USERNAME="$u"
    GEN_PASSWORD="$(head -c 24 /dev/urandom | base64 | tr '+/' '-_' | tr -d '=\n')"
}

add_user() {
    local name username password port transport id ss_id ss_name

    choose_ss || return 1

    read -r -p "用户备注: " name
    [[ -n "$name" ]] || { die "备注不能为空。"; return 1; }

    # 自动生成 Mieru 用户名和密码，避免手动填写及重复
    gen_mieru_credentials
    username="$GEN_USERNAME"
    password="$GEN_PASSWORD"

    # NAT 可用端口有限，由用户手动指定映射到本机的端口
    read -r -p "Mieru 监听端口（填写 NAT 分配的端口）: " port
    valid_port "$port" || { die "端口无效，请输入 1-65535 的端口号。"; return 1; }
    port=$((10#$port))
    if port_used "$port" ||
        jq -e --argjson p "$port" 'any(.port==$p)' "$USERS" >/dev/null; then
        die "该端口已被系统占用或已分配给其他 Mieru 用户。"
        return 1
    fi

    read -r -p "传输方式 TCP/UDP [TCP]: " transport
    transport="${transport:-TCP}"
    transport="${transport^^}"
    [[ "$transport" == "TCP" || "$transport" == "UDP" ]] ||
        { die "只支持 TCP 或 UDP。"; return 1; }

    id="u$(date +%s%N | sha256sum | cut -c1-10)"
    ss_id="$SS_CHOICE"
    ss_name="$(jq -r --arg id "$ss_id" '.[] | select(.id==$id) | .name' "$POOL")"

    snapshot_data

    jq \
        --arg id "$id" \
        --arg name "$name" \
        --arg username "$username" \
        --arg password "$password" \
        --argjson port "$port" \
        --arg ss_id "$ss_id" \
        --arg ss_name "$ss_name" \
        --arg transport "$transport" \
        '. += [{
            id:$id,
            name:$name,
            username:$username,
            password:$password,
            port:$port,
            ss_id:$ss_id,
            ss_name:$ss_name,
            transport:$transport
        }]' "$USERS" > "$USERS.tmp"

    mv "$USERS.tmp" "$USERS"

    if apply_config; then
        clear_snapshot
        ok "用户添加成功。"
        echo "备注：$name"
        echo "用户名：$username"
        echo "密码：$password"
        echo "端口：$port"
        echo "出口：$ss_name"
        export_user_if_ready "$id"
    else
        restore_data
        apply_config || true
        die "添加失败，已恢复原数据。"
    fi
}

edit_user() {
    list_users

    local id old name username password port transport ss_id ss_name

    read -r -p "输入用户 ID: " id
    old="$(jq -c --arg id "$id" '.[] | select(.id==$id)' "$USERS")"

    [[ -n "$old" ]] || { die "用户不存在。"; return 1; }

    local reset=""
    read -r -p "是否一键重置用户名和密码？[y/N]: " reset
    if [[ "$reset" == "y" || "$reset" == "Y" ]]; then
        gen_mieru_credentials
        username="$GEN_USERNAME"
        password="$GEN_PASSWORD"
        echo "新用户名：$username"
        echo "新密码：$password"
    else
        read -r -p "备注 [$(jq -r '.name' <<< "$old")]: " name
        read -r -p "用户名 [$(jq -r '.username' <<< "$old")]: " username
        read -r -s -p "密码（留空保留）: " password
        echo
    fi
    read -r -p "端口 [$(jq -r '.port' <<< "$old")]: " port

    name="${name:-$(jq -r '.name' <<< "$old")}"
    username="${username:-$(jq -r '.username' <<< "$old")}"
    password="${password:-$(jq -r '.password' <<< "$old")}"
    port="${port:-$(jq -r '.port' <<< "$old")}"

    valid_name "$username" && valid_port "$port" ||
        { die "用户名或端口无效。"; return 1; }
    port=$((10#$port))

    if jq -e --arg id "$id" --arg n "$username" \
        'any(.id!=$id and .username==$n)' "$USERS" >/dev/null; then
        die "用户名已被其他用户使用。"
        return 1
    fi

    if jq -e --arg id "$id" --argjson p "$port" \
        'any(.id!=$id and .port==$p)' "$USERS" >/dev/null; then
        die "端口已被其他用户使用。"
        return 1
    fi

    local old_port
    old_port="$(jq -r '.port' <<< "$old")"

    if [[ "$port" != "$old_port" ]] && port_used "$port"; then
        die "端口已被系统其他程序占用。"
        return 1
    fi

    transport="$(jq -r '.transport' <<< "$old")"
    read -r -p "传输方式 TCP/UDP [$transport]: " new_transport
    transport="${new_transport:-$transport}"
    transport="${transport^^}"

    [[ "$transport" == "TCP" || "$transport" == "UDP" ]] ||
        { die "传输方式无效。"; return 1; }

    ss_id="$(jq -r '.ss_id' <<< "$old")"
    ss_name="$(jq -r '.ss_name' <<< "$old")"

    echo "当前 SS 出口：$ss_name"

    if confirm_y_n "更换 SS 节点？"; then
        choose_ss || return 1
        ss_id="$SS_CHOICE"
        ss_name="$(jq -r --arg id "$ss_id" '.[] | select(.id==$id) | .name' "$POOL")"
    fi

    snapshot_data

    jq \
        --arg id "$id" \
        --arg name "$name" \
        --arg username "$username" \
        --arg password "$password" \
        --argjson port "$port" \
        --arg ss_id "$ss_id" \
        --arg ss_name "$ss_name" \
        --arg transport "$transport" \
        'map(if .id==$id then
            .name=$name |
            .username=$username |
            .password=$password |
            .port=$port |
            .ss_id=$ss_id |
            .ss_name=$ss_name |
            .transport=$transport
        else . end)' "$USERS" > "$USERS.tmp"

    mv "$USERS.tmp" "$USERS"

    if apply_config; then
        clear_snapshot
        rm -f "$EXPORT/$(jq -r '.username' <<< "$old").txt"
        ok "用户修改成功。"
        export_user_if_ready "$id"
    else
        restore_data
        apply_config || true
        die "修改失败，已恢复原数据。"
    fi
}

delete_user() {
    list_users

    local id
    read -r -p "输入要删除的用户 ID: " id

    jq -e --arg id "$id" 'any(.id==$id)' "$USERS" >/dev/null ||
        { die "用户不存在。"; return 1; }

    confirm_y_n "确认删除该 Mieru 用户？" || return 0

    echo "正在删除 Mieru 用户..."
    local old_name
    old_name="$(jq -r --arg id "$id" '.[] | select(.id==$id) | .username' "$USERS")"
    snapshot_data

    jq --arg id "$id" 'map(select(.id!=$id))' \
        "$USERS" > "$USERS.tmp"

    mv "$USERS.tmp" "$USERS"

    if apply_config; then
        clear_snapshot
        rm -f "$EXPORT/${old_name}.txt"
        ok "用户已删除。"
    else
        restore_data
        apply_config || true
        die "删除失败，已恢复原数据。"
    fi
}

user_menu() {
    while true; do
        show_banner
        title "Mieru 用户管理"
        item 1 "查看用户"
        item 2 "添加用户" "$GREEN"
        item 3 "修改用户（可一键重置用户名/密码）"
        item 4 "删除用户" "$RED"
        item 5 "查看用户配置（Mieru 链接 / Mihomo 配置）"
        item 6 "修改服务器公网 IP / 域名"
        item 0 "返回" "$CYAN"
        echo

        read -r -p "请选择: " c

        case "$c" in
            1) run list_users; pause ;;
            2) run add_user; pause ;;
            3) run edit_user; pause ;;
            4) run delete_user; pause ;;
            5) run export_user; pause ;;
            6) run set_server_address; pause ;;
            0) return ;;
            *) echo -e "${RED}无效选项${RESET}"; sleep 1 ;;
        esac
    done
}

valid_address() {
    local a="$1" o
    if [[ "$a" == *:* ]]; then
        # IPv6：十六进制和冒号（允许内嵌 IPv4），:: 最多一次
        [[ "$a" =~ ^[0-9a-fA-F:.]+$ && "$a" == *:*:* && "$a" != *:::* && "$a" != *::*::* ]]
    elif [[ "$a" =~ ^[0-9.]+$ ]]; then
        [[ "$a" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
        for o in ${a//./ }; do ((10#$o <= 255)) || return 1; done
    else
        [[ ${#a} -le 253 &&
            "$a" =~ ^([a-zA-Z0-9_]([a-zA-Z0-9_-]{0,61}[a-zA-Z0-9_])?\.)+[a-zA-Z][a-zA-Z0-9-]*$ ]]
    fi
}

set_server_address() {
    local address
    local current

    current="$(jq -r '.server_address // empty' "$SETTINGS")"
    echo "当前服务器地址：${current:-未设置}"
    read -r -p "输入新的服务器公网 IP 或域名: " address
    [[ -n "$address" ]] || {
        echo "未修改服务器地址。"
        return 0
    }

    address="${address#\[}"
    address="${address%\]}"
    valid_address "$address" || {
        die "地址格式不正确。请填 IPv4、IPv6 或域名，不要带端口、协议头或空格。"
        return 1
    }
    jq --arg a "$address" '.server_address=$a' \
        "$SETTINGS" > "$SETTINGS.tmp"
    mv "$SETTINGS.tmp" "$SETTINGS"
    ok "服务器地址已更新：$address"
}

export_user() {
    local id="${1:-}" user address output username password transport port remark
    local ss_id ss_name share_link proxy_name listener_name link_address
    local ip_address="" domain_name=""

    if [[ -z "$id" ]]; then
        list_users
        read -r -p "输入要查看/导出的用户 ID: " id
    fi

    user="$(jq -c --arg id "$id" '.[] | select(.id==$id)' "$USERS")"
    if [[ -z "$user" ]]; then
        die "用户不存在。" || true
        return 0
    fi

    address="$(jq -r '.server_address // empty' "$SETTINGS")"
    if [[ -z "$address" ]]; then
        die "尚未设置服务器公网 IP/域名，请先在用户管理中选择“修改服务器地址”。" || true
        return 0
    fi

    address="${address#[}"
    address="${address%]}"

    username="$(jq -r '.username' <<< "$user")"
    password="$(jq -r '.password' <<< "$user")"
    transport="$(jq -r '.transport' <<< "$user")"
    port="$(jq -r '.port' <<< "$user")"
    remark="$(jq -r '.name' <<< "$user")"
    ss_id="$(jq -r '.ss_id' <<< "$user")"
    ss_name="$(jq -r '.ss_name' <<< "$user")"

    proxy_name="Mieru_${username}"
    listener_name="mieru_$(jq -r '.id' <<< "$user")"

    link_address="$address"
    if [[ "$address" == *:* && "$address" != \[*\] ]]; then
        link_address="[$address]"
    fi

    if [[ "$address" =~ ^[0-9]+(\.[0-9]+){3}$ || "$address" == *:* ]]; then
        ip_address="$address"
    else
        domain_name="$address"
    fi

    share_link="mierus://${username}:$(jq -rn --arg v "$password" '$v|@uri')@${link_address}?profile=default&mtu=1400&multiplexing=MULTIPLEXING_OFF&handshake-mode=HANDSHAKE_NO_WAIT&port=${port}&protocol=${transport}"

    output="$EXPORT/${username}.txt"

    {
        echo "========== Mieru 用户配置 =========="
        echo "备注：$remark"
        echo "服务器：$address"
        echo "端口：$port"
        echo "传输方式：$transport"
        echo "绑定 SS 出口：$ss_name"
        echo
        echo "========== Mieru 一键分享链接 =========="
        echo "$share_link"
        echo
        echo "========== Mihomo 客户端配置 =========="
        echo "proxies:"
        printf '  - name: %s\n' "$(jq -rn --arg v "$remark" '$v|@json')"
        echo "    type: mieru"
        printf '    server: %s\n' "$(jq -rn --arg v "$address" '$v|@json')"
        echo "    port: $port"
        echo "    transport: $transport"
        echo "    udp: true"
        printf '    username: %s\n' "$(jq -rn --arg v "$username" '$v|@json')"
        printf '    password: %s\n' "$(jq -rn --arg v "$password" '$v|@json')"
        echo "    multiplexing: MULTIPLEXING_OFF"
        echo "    handshake-mode: HANDSHAKE_NO_WAIT"
        echo
        echo "========== Mihomo 服务端 Listener 配置 =========="
        echo "listeners:"
        printf '  - name: %s\n' "$(jq -rn --arg v "$listener_name" '$v|@json')"
        echo "    type: mieru"
        printf '    listen: %s\n' "$(jq -c '.listen' "$SETTINGS")"
        echo "    port: $port"
        echo "    transport: $transport"
        echo "    users:"
        printf '      %s: %s\n' \
            "$(jq -rn --arg v "$username" '$v|@json')" \
            "$(jq -rn --arg v "$password" '$v|@json')"
        printf '    proxy: %s\n' "$(jq -rn --arg v "SS_${ss_id}" '$v|@json')"
    } > "$output"

    ok "配置已生成：$output"
    echo
    sed -E \
        -e $'s/^(==========.*==========)$/\e[1;36m\\1\e[0m/' \
        -e $'s#^(mierus://.*)$#\e[1;32m\\1\e[0m#' \
        "$output"
}

export_menu() {
    show_banner
    run export_user
    pause
}

service_logs() {
    show_banner
    journalctl -u "$SERVICE" -n 100 --no-pager || true
    pause
}

service_restart() {
    run apply_config
    pause
}

uninstall_all() {
    echo
    echo -e "${RED}警告：完整卸载将删除 Mihomo Relay 程序、配置、所有用户和 SS 节点数据。${RESET}"
    echo "将同时删除管理脚本 /root/mieru-relay.sh 和快捷命令 /usr/local/bin/m。"
    confirm_y_n "确认彻底卸载所有程序、配置和数据？" || {
        echo "已取消卸载。"
        return 0
    }

    echo "正在停止服务并删除程序及全部数据..."

    # 停止并禁用服务
    systemctl disable --now "$SERVICE" >/dev/null 2>&1 || true

    # 删除 systemd 服务定义并刷新 systemd
    rm -f "$UNIT"
    systemctl daemon-reload
    systemctl reset-failed "$SERVICE" >/dev/null 2>&1 || true

    # 仅删除确认指向本脚本的快捷命令，避免误删其他程序
    if [[ -L "$LINK" ]] &&
        [[ "$(readlink -f "$LINK" 2>/dev/null || true)" == "$SCRIPT_PATH" ]]; then
        rm -f "$LINK"
    fi

    # 删除核心程序及可能存在的升级备份
    rm -f "$CORE" "$CORE.backup"

    # 删除配置、导出文件、用户数据库、SS 节点池及全部数据
    rm -rf "$BASE"

    # 最后删除正在执行的管理脚本本身
    rm -f "$SCRIPT_PATH"

    clear 2>/dev/null || printf '\033[2J\033[H'
    exit 0
}

listen_mode_text() {
    jq -r '
        if .listen == "::" then "IPv4 + IPv6 双栈 (::)"
        elif .listen == "0.0.0.0" then "仅 IPv4 (0.0.0.0)"
        else .listen end
    ' "$SETTINGS"
}

main_menu() {
    while true; do
        show_header

        item 1 "安装 / 更新 Mihomo" "$GREEN"
        item 2 "SS 节点池管理"
        item 3 "Mieru 用户管理"
        item 4 "导出 Mieru 客户端配置"
        item 5 "查看运行日志"
        item 6 "重启服务"
        item 7 "卸载" "$RED"
        item 0 "退出" "$CYAN"
        echo

        read -r -p "请选择: " choice

        case "$choice" in
            1) run download_core; pause ;;
            2) ss_menu ;;
            3) user_menu ;;
            4) export_menu ;;
            5) service_logs ;;
            6) service_restart ;;
            7) uninstall_all; pause ;;
            0) clear_screen; exit 0 ;;
            *) echo "无效选项"; sleep 1 ;;
        esac
    done
}

require_root
install_dependencies
init_files

# 首次运行自动创建固定命令 m
install_shortcut

# 如果 Mihomo 已安装，但服务文件不存在，则自动补齐
if [[ -x "$CORE" ]]; then
    if [[ ! -f "$CONFIG" ]]; then
        build_config "$CONFIG"
    fi

    if [[ ! -f "$UNIT" ]]; then
        apply_config || true
    fi
fi

main_menu
