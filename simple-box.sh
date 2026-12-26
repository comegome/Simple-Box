#!/usr/bin/env bash
# Simple-Box Manager —— 自用 sing-box 服务端管理脚本
# 协议: VLESS-Reality-Vision / Hysteria 2；Caddy 提供订阅分发与证书
# 改动前请先读 MAINTAINING.md（权限收紧与安全变更规范）
set -e

RED=$'\033[0;31m'
GREEN=$'\033[0;32m'
YELLOW=$'\033[0;33m'
CYAN=$'\033[0;36m'
PLAIN=$'\033[0m'
GRAY=$'\033[0;90m'
BOLD=$'\033[1m'

# 写配置的互斥锁：只包 render_and_reload 这一段，不拦「开着面板看状态」的另一个实例
SIMBO_LOCK="/run/simbo.lock"
CONF_DIR="/etc/sing-box"
CONF_FILE="${CONF_DIR}/config.json"
CERT_DIR="${CONF_DIR}/cert"
WEB_DIR="${CONF_DIR}/web"
ENV_FILE="${CONF_DIR}/env.conf"
# GitHub API 不可用且本机尚未安装内核时的兜底版本；正常安装跟随官方 latest。
SINGBOX_FALLBACK_TAG="v1.14.10"

# 读取 env.conf：同一进程内只读一次；write_env_config 会清空缓存强制重读
ENV_LOADED=""
load_env() {
    [[ -n "$ENV_LOADED" ]] && return 0
    [[ -f "$ENV_FILE" ]] || return 1
    # 写成 if 条件：env.conf 末条命令失败也不会在 set -e 下把调用方带走，
    # 调用处因此不需要 set +e / set -e 包裹（原先 9 处已删）。
    if . "$ENV_FILE"; then :; fi
    ENV_LOADED=1
}
TEMPLATE_FILE="${CONF_DIR}/template.yaml"

SCRIPT_URL="https://raw.githubusercontent.com/comegome/Simple-Box/main/simple-box.sh"
# 升级走「API 取 commit SHA → 拉不可变路径」：raw 的 main 分支受 Fastly 缓存影响
# （默认忽略客户端 Cache-Control，query string 也不保证穿透旧缓存），刚 push 完
# 可能拿到旧内容，把新脚本静默降级。SHA 路径的内容不可变。
SCRIPT_REPO_RAW="https://raw.githubusercontent.com/comegome/Simple-Box"
GITHUB_API_COMMITS="https://api.github.com/repos/comegome/Simple-Box/commits/main"

# acme.sh 的 SAVED_CF_Token 是「每个 home 一份」，不是每个域名一份：同一个 home
# 里同时挂接入域（ducto.net）和内容域（yuzhaizu.com）时，后签的那个覆盖前者，
# 另一个 zone 到期续期静默失败（cron 输出进 /dev/null，没人会发现）。
# 所以内容域证书统一放独立的 site home；接入域继续用默认 home。
ACME_SITE_HOME="${ACME_SITE_HOME:-$HOME/.acme.sh-site}"

# 按需创建 site home：复制 acme.sh 骨架（不复制任何已签域名），写入本 zone 的
# token，并幂等挂上自己的 cron。成功时输出 home 路径。
acme_site_home_ensure() {
    local token="${1:-}" home="$ACME_SITE_HOME" base="$HOME/.acme.sh" d email
    if [[ -x "$home/acme.sh" ]]; then printf '%s' "$home"; return 0; fi
    [[ -f "$base/acme.sh" ]] || return 1
    mkdir -p "$home" || return 1
    cp -a "$base/acme.sh" "$home/" 2>/dev/null || return 1
    for d in dnsapi deploy notify ca; do
        [[ -e "$base/$d" ]] && cp -a "$base/$d" "$home/" 2>/dev/null
    done
    [[ -f "$base/http.header" ]] && cp -a "$base/http.header" "$home/" 2>/dev/null
    email=$(sed -n "s/^ACCOUNT_EMAIL='\(.*\)'/\1/p" "$base/account.conf" 2>/dev/null | head -1)
    {
        printf "ACCOUNT_EMAIL='%s'\n" "${email:-admin@localhost}"
        [[ -n "$token" ]] && printf "SAVED_CF_Token='%s'\n" "$token"
    } > "$home/account.conf"
    chmod 600 "$home/account.conf" 2>/dev/null || true
    if ! crontab -l 2>/dev/null | grep -qF "$home"; then
        { crontab -l 2>/dev/null; echo "26 2,8,14,20 * * * \"$home\"/acme.sh --cron --home \"$home\" > /dev/null"; } | crontab - 2>/dev/null || true
    fi
    printf '%s' "$home"
}

# 临时文件兜底：正常路径各自删，异常退出（Ctrl-C / 报错）时由主流程里的 EXIT trap 收尾。
# 只在入口设置 trap——被 source 时不能往调用方 shell 里塞 trap。
TMP_CLEANUP=()
cleanup_tmp() { local _f; for _f in "${TMP_CLEANUP[@]}"; do [[ -n "$_f" ]] && rm -rf "$_f"; done; }

# 管道执行（curl ... | bash）不受支持，且必须在此处就拦下：
# bash 从 stdin 读取脚本正文，脚本里的 read 会与 bash 抢同一条流，
# 用户看到的每个提问都会把脚本剩余代码当成答案吃掉，结果是静默错乱而非报错。
# 检测依据：BASH_SOURCE[0] 为空 且 stdin 不是终端。
if [[ -z "${BASH_SOURCE[0]:-}" ]]; then
    cat >/dev/null 2>&1 || true   # 抽干管道，让外层 curl 正常结束（否则 curl: (23)）
    echo -e "${RED}不支持管道执行（curl ... | bash）：交互提问会和脚本正文抢 stdin。${PLAIN}"
    echo -e "${YELLOW}请先下载再运行：${PLAIN}"
    echo -e "  curl -fsSL ${SCRIPT_URL} -o /tmp/simple-box.sh && sudo bash /tmp/simple-box.sh"
    exit 1
fi

get_arch() {
    local arch
    arch=$(uname -m)
    case "$arch" in
        x86_64)  echo "amd64" ;;
        aarch64) echo "arm64" ;;
        *) return 1 ;;
    esac
}

# 架构校验（供需要中止流程处调用，避免在 $(...) 子 shell 中 exit 被吞掉）
require_arch() {
    local a
    if ! a=$(get_arch); then
        echo -e "${RED}不支持的系统架构: $(uname -m)（仅支持 x86_64 / aarch64）${PLAIN}"
        return 1
    fi
    echo "$a"
}

# 支持范围：Ubuntu 24.04+ / Debian 12+（x86_64 / aarch64）。
# 收缩到这个范围是为了让所有依赖都直接用发行版仓库，无需第三方 apt 源：
#   - caddy 自 Ubuntu noble / Debian bookworm 起才进发行版仓库（22.04 jammy 没有这个包）
#   - 两者仓库里的 2.6.2 已实测能完整承载本脚本的订阅地址配置
#   - 两者共用 apt + systemd，脚本的系统调用完全同构
# 已知版本下限（供后续新增依赖时对照）：
#   caddy 2.6.2 | openssl 3.0 | qrencode 4.1.1
MIN_UBUNTU_VERSION="24.04"
MIN_DEBIAN_VERSION="12"

# 版本号比较：$1 >= $2 返回 0
ver_ge() {
    [[ "$(printf '%s\n' "$1" "$2" | sort -V | head -n1)" == "$2" ]]
}

require_os() {
    local id="" ver="" name=""
    local osrel="${OS_RELEASE_FILE:-/etc/os-release}"
    if [[ -r "$osrel" ]]; then
        # shellcheck disable=SC1091
        . "$osrel"
        id="${ID:-}"; ver="${VERSION_ID:-}"; name="${PRETTY_NAME:-$id $ver}"
    fi

    local min=""
    case "$id" in
        ubuntu) min="$MIN_UBUNTU_VERSION" ;;
        debian) min="$MIN_DEBIAN_VERSION" ;;
        *)
            echo -e "${RED}不支持的操作系统: ${name:-未知}${PLAIN}"
            echo -e "${YELLOW}本脚本仅支持 Ubuntu ${MIN_UBUNTU_VERSION}+ 或 Debian ${MIN_DEBIAN_VERSION}+（x86_64 / aarch64）。${PLAIN}"
            return 1
            ;;
    esac

    # 用 sort -V 比较：字符串比较会把 24.10 判成低于 24.04
    if [[ -z "$ver" ]] || ! ver_ge "$ver" "$min"; then
        echo -e "${RED}系统版本过低: ${name:-$id $ver}${PLAIN}"
        echo -e "${YELLOW}本脚本要求 ${id} ${min} 及以上（当前 ${ver:-未知}）。${PLAIN}"
        echo -e "${CYAN}  原因: 更早的版本仓库不含 caddy，无法直接安装证书管理服务。${PLAIN}"
        return 1
    fi
    echo "$name"
}

# 端口与端口段合法性校验
validate_port() {
    local p="${1:-}"
    [[ "$p" =~ ^[0-9]{1,5}$ ]] || return 1
    (( p >= 1 && p <= 65535 ))
}

# IPv4 严格校验：拒绝越界八位组（999.1.1.1）。
is_ipv4() {
    local v="${1:-}" o
    [[ "$v" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    local -a _parts; IFS=. read -r -a _parts <<< "$v"
    for o in "${_parts[@]}"; do (( 10#$o <= 255 )) || return 1; done
    return 0
}

# 主机名或 IPv4 的严格校验：拒绝空标签（a..b）与越界八位组（999.1.1.1）。
# 只用作防注入白名单；单标签主机名（node1）也接受，落点常见。
valid_host_or_ip() {
    local v="${1:-}"
    # IPv4 形状只按 IPv4 校验：否则 999.999.999.999 会被下面的主机名正则误收。
    if [[ "$v" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
        is_ipv4 "$v"
        return
    fi
    [[ "$v" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*$ ]]
}

validate_domain() {
    local d="${1:-}"
    [[ "$d" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?\.[A-Za-z]{2,}$ ]]
}

# 域名/证书模式输入分类：domain | selfsigned | ip-mismatch
# 字母 ip 是历史触发词；本机公网 IPv4 也按自签处理，签错地址的其它 IP 明确拒绝。
classify_domain_input() {
    local input="${1:-}" server_ip="${2:-}"
    case "${input,,}" in
        ip|self|selfsigned) printf 'selfsigned'; return 0 ;;
    esac
    if is_ipv4 "$input"; then
        if [[ "$input" == "$server_ip" ]]; then
            printf 'selfsigned'
        else
            printf 'ip-mismatch'
        fi
        return 0
    fi
    printf 'domain'
}

# 校验域名是否已解析到本机公网 IP（软提示，不强行阻断）
# $1=域名 $2=本机公网 IP
# 匹配返回 0；不匹配或未解析时给出诊断提示并询问用户是否强行使用（选 y 返回 0，放弃返回 1）
check_domain_ip_binding() {
    local domain="${1:-}"
    local server_ip="${2:-}"
    [[ -z "$domain" || -z "$server_ip" ]] && return 0

    echo -e "正在检测域名 ${domain} 的 DNS 解析..."
    local resolved_ips
    resolved_ips=$(timeout 4 getent ahostsv4 "$domain" 2>/dev/null | awk '{print $1}' | sort -u || true)

    if [[ -z "$resolved_ips" ]]; then
        echo -e "${YELLOW}⚠️  警告: 域名 ${domain} 当前未检测到任何 A 记录解析！${PLAIN}"
        echo -e "${YELLOW}可能原因: 1. A 记录尚未在 Cloudflare 添加 2. 全球 DNS 尚未刷新生效${PLAIN}"
    elif echo "$resolved_ips" | grep -qw "$server_ip"; then
        echo -e "${GREEN}✓ 域名解析已成功指向本机公网 IP (${server_ip})！${PLAIN}"
        return 0
    else
        local ip_list
        ip_list=$(echo "$resolved_ips" | tr '\n' ' ' | sed 's/[[:space:]]*$//')
        echo -e "${YELLOW}⚠️  警告: 域名 ${domain} 当前解析为 [${ip_list}]，未指向本机公网 IP (${server_ip})！${PLAIN}"
        echo -e "${YELLOW}可能原因:${PLAIN}"
        echo -e "${YELLOW}  1. Cloudflare 开启了【小黄云】代理（必须设为灰色云朵【仅限 DNS】，否则 UDP 无法连通）${PLAIN}"
        echo -e "${YELLOW}  2. A 记录填写错误或尚未更新生效${PLAIN}"
    fi

    local confirm=""
    ask "是否仍要继续使用该域名？y/N (回车放弃，重新输入域名或使用 IP): " confirm
    if [[ "${confirm,,}" == "y" || "${confirm,,}" == "yes" ]]; then
        echo -e "${YELLOW}已确认继续使用未匹配的域名: ${domain}${PLAIN}"
        return 0
    fi
    return 1
}

# 把值转义成可安全嵌进 env.conf 双引号里的形式：换行压平，$ ` " \ 全部转义。
# env.conf 由 load_env 用 `.` 执行，任何一个未转义的 $(...) 都是 root 执行入口。
_env_dq() {
    local v="${1-}"
    v="${v//$'\r'/}"
    v="${v//$'\n'/ }"
    v="${v//\\/\\\\}"
    v="${v//\"/\\\"}"
    v="${v//\$/\\\$}"
    v="${v//\`/\\\`}"
    printf '%s' "$v"
}

# 剔除字符串首尾的空白字符与引号（清洗换行符、制表符、空格与单双引号任意层嵌套）
trim_string() {
    local val="${1:-}"
    echo "$val" | tr -d '\r\n' | sed -E ':loop; s/^[[:space:]]+|[[:space:]]+$//g; s/^["'"'"']+|["'"'"']+$//g; t loop'
}

# 统一输入：ask 纯输入 / ask_trim 去空格+默认值 / confirm_yes 确认
# 统一的单行输入。stdin 关闭（EOF）时置 ASK_EOF=1，菜单循环据此退出，
# 否则 read 一直失败、选项一直为空，会变成死循环。
ASK_EOF=0
ask() {
    local _in=""
    if read -r -p "$1" _in; then ASK_EOF=0; else _in=""; ASK_EOF=1; fi
    printf -v "$2" '%s' "$_in"
}
ask_trim() {
    local _in=""
    if read -r -p "$1" _in; then ASK_EOF=0; else _in=""; ASK_EOF=1; fi
    printf -v "$3" '%s' "$(trim_string "${_in:-$2}")"
}
confirm_yes() { local _in=""; read -r -p "$1" _in || _in=""; [[ "${_in,,}" == y* ]]; }


# 判断 CERT_DIR 中的证书是否确实签给指定域名（含有效期与公私钥配对校验）
# 用途：复用旧域名时可免输 Token，但必须确认证书真的覆盖该域名，
#       否则会把「IP 自签证书」误当成域名证书复用，最终 CERT_MODE 与实际情况不符。
cert_covers_domain() {
    local domain="${1:-}"
    local crt="${CERT_DIR}/fullchain.cer"
    local key="${CERT_DIR}/private.key"
    [[ -z "$domain" ]] && return 1
    [[ -s "$crt" && -s "$key" ]] || return 1

    # 有效期：至少还剩 1 天
    openssl x509 -in "$crt" -noout -checkend 86400 >/dev/null 2>&1 || return 1

    # 证书主题/SAN 必须覆盖该域名
    openssl x509 -in "$crt" -noout -checkhost "$domain" 2>/dev/null | grep -q "does match" || return 1

    # 公私钥配对（与 find_cert_dir 用同一套判定）
    cert_pair_ok "$crt" "$key" || return 1

    return 0
}

# 在线校验 Cloudflare API Token 有效性
verify_cloudflare_token() {
    local token="${1:-}"
    token=$(trim_string "$token")
    [[ -z "$token" ]] && return 1

    echo -e "正在在线校验 Cloudflare API Token..."
    local check_res
    check_res=$(printf 'header = "Authorization: Bearer %s"\n' "$token" | curl -s -m 8 -K - https://api.cloudflare.com/client/v4/user/tokens/verify || true)
    if echo "$check_res" | grep -q '"status":"active"'; then
        echo -e "${GREEN}✓ Cloudflare API Token 校验通过 (Active)！${PLAIN}"
        return 0
    else
        echo -e "${RED}✗ Cloudflare API Token 校验失败 (无效或权限不足)！${PLAIN}"
        echo -e "${YELLOW}请确认: 1. 区域资源是否包含该域名 2. 权限是否为 [编辑区域 DNS]${PLAIN}"
        return 1
    fi
}

# 收紧私钥权限
# 私钥不能 644（任何本地用户可读），也不能 600 root:root
# —— caddy 以 caddy 用户运行，要读它来做 TLS，600 root:root 会让 caddy
# 启动/reload 直接失败（permission denied）。
# 正确做法：属主 root、属组 caddy、640。sing-box 以 root 运行，不受影响。
harden_private_key() {
    local key="${CERT_DIR}/private.key"
    [[ -f "$key" ]] || return 0
    # caddy 组可能尚不存在：全新机器上证书签发发生在 install_caddy 之前。
    # 那种情况下 chown 会失败（invalid group），私钥会留在 root:root，
    # caddy 装好后就读不到 —— 所以这里必须区分两种情况，不能一律 || true 吞掉。
    if getent group caddy >/dev/null 2>&1; then
        chown root:caddy "$key" 2>/dev/null || true
        chmod 640 "$key" 2>/dev/null || true
    else
        # caddy 尚未安装：先按 root:root 640 收紧，装好 caddy 后由
        # setup_caddy_subscription 再调一次本函数补上属组。
        chmod 640 "$key" 2>/dev/null || true
    fi
    return 0
}

# 引导用户输入 Cloudflare API Token
# 成功时设置全局 PROMPTED_CF_TOKEN 并返回 0；用户放弃或输入为空时返回 1（调用方回退 IP 自签）
# 注意：不能用 $(prompt_cf_token) 取返回值，函数内的指引文字会一起被捕获，
# 所以结果走全局变量。不能叫 CF_TOKEN —— 那是支持无人值守部署的预置环境变量名。
prompt_cf_token() {
    PROMPTED_CF_TOKEN=""
    echo -e "\n${GRAY}----------------- Cloudflare API Token 获取指引 -----------------${PLAIN}"
    echo -e " 1. 登录 CF -> 右上角头像 -> [配置文件] -> 左侧导航 [API 令牌]"
    echo -e " 2. 点击 [创建令牌] -> 找到 [编辑区域 DNS (Edit zone DNS)] 点击 [使用模板]"
    echo -e " 3. 区域资源选择: [包括] -> [特定区域] -> 选择你的域名"
    echo -e " 4. 底部点击 [继续以显示摘要] -> 最终确认页点击 [创建令牌] 并复制生成的令牌"
    echo -e "${GRAY}-----------------------------------------------------------------${PLAIN}"
    local token=""
    while true; do
        ask "请输入 Cloudflare API Token: " token
        token=$(trim_string "$token")
        if [[ -z "$token" ]]; then
            echo -e "${YELLOW}未输入 Token，域名证书无法签发；要用 IP 自签请在向导里输入字母 ip 或本机公网 IP。${PLAIN}"
            return 1
        fi
        if verify_cloudflare_token "$token"; then
            PROMPTED_CF_TOKEN="$token"
            return 0
        fi
        local retry=""
        ask "是否重新输入 Token？Y/n (回车重试，输入 n 中止域名证书签发): " retry
        if [[ "${retry,,}" == "n" ]]; then
            echo -e "${YELLOW}已中止域名证书签发（要改用 IP 自签，请在向导里输入字母 ip 或本机公网 IP 后重跑安装）。${PLAIN}"
            return 1
        fi
    done
}

# 校验一个 TCP/UDP 端口是否与已分配的其它服务冲突
# $1=待校验端口 $2=tcp|udp $3=当前正在配置的服务名（跳过与自身的比较）
# 冲突时打印原因并返回 1
check_port_conflict() {
    local port="${1:-}" proto="${2:-tcp}" self="${3:-}"
    local label
    [[ "$proto" == "udp" ]] && label="UDP" || label="TCP"

    if [[ -n "${VL_PORT:-}" && "$self" != "vless" && "$port" == "$VL_PORT" ]]; then
        echo -e "${RED}端口冲突: 该端口已分配给 VLESS-Reality (${VL_PORT})，不能共用！${PLAIN}"
        return 1
    fi
    if [[ -n "${HY_PORT:-}" && "$self" != "hy2" && "$port" == "$HY_PORT" ]]; then
        echo -e "${RED}端口冲突: 该端口已分配给 Hysteria2 (${HY_PORT})，不能共用！${PLAIN}"
        return 1
    fi
    if [[ -n "${SUB_PORT:-}" && "$self" != "sub" && "$port" == "$SUB_PORT" ]]; then
        echo -e "${RED}端口冲突: 该端口已分配给 Caddy 订阅 (${SUB_PORT})，不能共用！${PLAIN}"
        return 1
    fi

    check_port_occupied "$port" "$proto" && return 0
    echo -e "${YELLOW}请更换其他未占用的 ${label} 端口！${PLAIN}"
    return 1
}

# 端口冲突检测
check_port_occupied() {
    local port="${1:-}"
    local proto="${2:-}"
    local in_use=""
    # 支持范围内（Ubuntu 24.04+/Debian 12+）的 iproute2 都带 ss，无需 netstat 回退
    if [[ "$proto" == "tcp" ]]; then
        in_use=$(ss -tlnp 2>/dev/null | grep -E "[: ]${port} " || true)
    elif [[ "$proto" == "udp" ]]; then
        in_use=$(ss -ulnp 2>/dev/null | grep -E "[: ]${port} " || true)
    fi
    if [[ -n "$in_use" ]]; then
        if echo "$in_use" | grep -q "sing-box"; then
            echo -e "提示: 端口 ${port} 当前由已有 sing-box 进程使用，重置安装将自动平滑接管。"
            return 0
        elif echo "$in_use" | grep -q "caddy"; then
            # 只有「订阅端口」才谈得上复用。Caddy 的其它站点（例如 Reality 伪装站
            # 占着 443）与 sing-box 抢同一端口，必须当冲突拒绝，否则装完起不来：
            # sing-box 报 "bind: address already in use" 然后无限重启。
            if [[ -n "${SUB_PORT:-}" && "$port" == "$SUB_PORT" ]]; then
                echo -e "提示: 端口 ${port} 当前由已有 caddy 订阅服务使用，重置安装将自动复用。"
                return 0
            fi
            echo -e "${RED}警告: ${proto^^} 端口 ${port} 被 Caddy 的其它站点占用（订阅端口是 ${SUB_PORT:-未设置}）！${PLAIN}"
            echo -e "${YELLOW}占用详情: ${in_use}${PLAIN}"
            echo -e "${YELLOW}提示: 伪装站占用 443 时 Reality 不能也用 443，请换端口或先把伪装站移走。${PLAIN}"
            return 1
        else
            echo -e "${RED}警告: ${proto^^} 端口 ${port} 已被外部服务占用！${PLAIN}"
            echo -e "${YELLOW}占用详情: ${in_use}${PLAIN}"
            return 1
        fi
    fi
    return 0
}

# 基础依赖检查与安装
# 支持范围内的系统必然是 apt + systemd，直接 apt 安装，无需分支。
install_deps() {
    local missing=()
    for cmd in curl tar openssl python3 qrencode; do
        command -v "$cmd" &>/dev/null || missing+=("$cmd")
    done

    if [ ${#missing[@]} -gt 0 ]; then
        echo -e "安装必要基础组件: ${missing[*]}..."
        export DEBIAN_FRONTEND=noninteractive
        apt-get -o DPkg::Lock::Timeout=180 update -qq || echo -e "${YELLOW}apt-get update 失败，尝试直接安装。${PLAIN}"
        apt-get -o DPkg::Lock::Timeout=180 install -y -qq "${missing[@]}" \
            || echo -e "${YELLOW}部分依赖安装失败，将尝试继续（缺少 qrencode 仅影响二维码显示）。${PLAIN}"
    fi

    # 关键依赖缺失时给出明确警告（python3 缺失会让配置生成整条链路失效）
    local critical_missing=()
    for cmd in curl tar openssl python3; do
        command -v "$cmd" &>/dev/null || critical_missing+=("$cmd")
    done
    if [ ${#critical_missing[@]} -gt 0 ]; then
        echo -e "${RED}关键依赖缺失: ${critical_missing[*]}${PLAIN}"
        echo -e "${YELLOW}请手动安装后重试，例如: apt-get install -y ${critical_missing[*]}${PLAIN}"
        return 1
    fi
    return 0
}



# 检查并自动安装 Caddy（证书管理）
# 支持范围内（Ubuntu 24.04+ / Debian 12+）的发行版仓库自带 caddy，无需第三方源。
# 已有 caddy 则原样使用：不升级、不重启，避免打断用户自己托管在它上面的站点。
install_caddy() {
    # deb-systemd-helper 在 apt remove 时会 mask caddy.service，
    # 而 unmask 只在 configure 阶段执行；包处于 rc 状态重装时不会触发，
    # 服务将永久起不来。因此无论走哪条路径都先解除 mask。
    [[ "$(systemctl is-enabled caddy 2>/dev/null)" == "masked" ]] && systemctl unmask caddy >/dev/null 2>&1

    if command -v caddy &>/dev/null; then
        systemctl enable caddy >/dev/null 2>&1 || true
        return 0
    fi

    echo -e "正在安装 Caddy 用于证书管理..."
    export DEBIAN_FRONTEND=noninteractive
    # 全新系统首次开机时 unattended-upgrades 常驻占用 apt 锁，直接 install 会以
    # 「Could not get lock」失败——节点照样装好，但订阅端点起不来，用户只看到一个
    # 打不开的订阅地址。这里让 apt 排队等锁，而不是立即放弃。
    apt-get -o DPkg::Lock::Timeout=180 update -qq >/dev/null 2>&1 || true
    if ! apt-get -o DPkg::Lock::Timeout=180 install -y -qq caddy; then
        echo -e "${RED}Caddy 安装失败。${PLAIN}"
        echo -e "${YELLOW}请先执行 apt-get update 后重试，或手动安装: apt-get install -y caddy${PLAIN}"
        return 1
    fi

    # 全新安装后也解除一次，避免 rc 残留状态导致 mask 未清
    systemctl unmask caddy >/dev/null 2>&1 || true

    # 归属标记：只有本脚本装的包，卸载时才连软件包一起清理
    mkdir -p "$CONF_DIR" 2>/dev/null || true
    : > "${CONF_DIR}/.caddy_installed_by_script" 2>/dev/null || true
    systemctl enable caddy >/dev/null 2>&1 || true
}

# ---------------------------------------------------------------- 网络基线
# 配置文件与归属标记。
# 文件名用 99-zz-*：sysctl.d 按文件名字典序应用，这样才能排在服务商的
# 99-bbr.conf / 99-network-tuning.conf 之后——只写自己的文件，以我为准。
BBR_MARK="# managed-by: simple-box"
NET_CONF_NAME="99-zz-simbo-net.conf"
LEGACY_BBR_NAME="99-bbr.conf"

# 应用网络基线（安装/重装时调用，无交互）。
# 只写「影响性能、不影响功能」的键；不碰 vm.swappiness / kernel.panic /
# rmem_max —— 前两个不是网络参数，rmem_max 对 sing-box 无效（quic-go 用
# SO_RCVBUFFORCE 绕过它，实测 socket 缓冲本来就是 16 MB）。
# 不覆盖、不解析服务商的 sysctl 文件：靠文件名排在它们之后生效。
apply_net_baseline() {
    local dir="${SYSCTL_DIR:-/etc/sysctl.d}"
    local conf="${dir}/${NET_CONF_NAME}"
    local legacy="${dir}/${LEGACY_BBR_NAME}"
    local key want got mism=0 count=0

    # 旧版文件名（同样带标记）迁走，内容已包含在新基线里
    if [[ -f "$legacy" ]] && grep -qxF "$BBR_MARK" "$legacy"; then
        rm -f "$legacy" || true
    fi

    # 报告被覆盖的外部文件：只写自己的文件，但要让人知道当前以谁为准。
    # 不能只看 99-bbr.conf —— 服务商还可能写 99-network-tuning.conf。
    local others names
    others=$(grep -lsE '^[[:space:]]*(net\.core\.default_qdisc|net\.ipv4\.tcp_congestion_control|net\.ipv4\.tcp_rmem|net\.ipv4\.tcp_wmem|net\.ipv4\.tcp_slow_start_after_idle|net\.ipv4\.tcp_mtu_probing|net\.core\.somaxconn|net\.ipv4\.tcp_max_syn_backlog|net\.core\.netdev_max_backlog)[[:space:]]*=' \
        "$dir"/*.conf 2>/dev/null | grep -v "/${NET_CONF_NAME}$" || true)
    if [[ -n "$others" ]]; then
        names=""
        while IFS= read -r f; do names+="${names:+、}$(basename "$f")"; done <<< "$others"
        echo -e "${CYAN}原有 sysctl 配置未改动（${names}）；当前以 Simple-Box 基线为准，卸载并重启后恢复。${PLAIN}"
    fi

    if ! mkdir -p "$dir" 2>/dev/null || ! cat > "$conf" <<EOF
${BBR_MARK}
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.ipv4.tcp_rmem = 4096 131072 16777216
net.ipv4.tcp_wmem = 4096 65536 16777216
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_mtu_probing = 1
net.core.somaxconn = 4096
net.ipv4.tcp_max_syn_backlog = 4096
net.core.netdev_max_backlog = 16384
EOF
    then
        echo -e "${YELLOW}⚠ 网络基线写入失败（${dir} 不可写），未应用${PLAIN}"
        return 0
    fi

    sysctl -p "$conf" >/dev/null 2>&1 || true

    # 回读校验：不一致只告警，不中止安装——网络性能不是功能依赖。
    while IFS='=' read -r key want; do
        key=$(printf '%s' "$key" | tr -d ' \t')
        [[ "$key" == net.* ]] || continue
        want=$(printf '%s' "$want" | tr -s ' \t' ' ' | sed 's/^ //; s/ $//')
        count=$((count + 1))
        if ! got=$(sysctl -n "$key" 2>/dev/null); then
            echo -e "${YELLOW}⚠ ${key} 当前内核不支持，已跳过${PLAIN}"
            continue
        fi
        got=$(printf '%s' "$got" | tr -s ' \t' ' ' | sed 's/^ //; s/ $//')
        if [[ "$got" != "$want" ]]; then
            echo -e "${YELLOW}⚠ ${key} 期望 ${want}，实际 ${got}${PLAIN}"
            mism=$((mism + 1))
        fi
    done < <(grep '^net\.' "$conf")

    if [[ "$mism" -eq 0 ]]; then
        echo -e "${GREEN}✓ 网络基线已应用（${count} 项一致）${PLAIN}"
    else
        echo -e "${YELLOW}⚠ 网络基线有 ${mism}/${count} 项未生效，重启后复查${PLAIN}"
    fi

    # /etc/sysctl.conf 在 sysctl.d/* 之后应用，会把基线静默盖掉
    if grep -qE '^[[:space:]]*(net\.core\.default_qdisc|net\.ipv4\.tcp_congestion_control)[[:space:]]*=' /etc/sysctl.conf 2>/dev/null; then
        echo -e "${YELLOW}⚠ /etc/sysctl.conf 也设置了 qdisc/CC，它在本文件之后应用，会覆盖基线${PLAIN}"
    fi

    apply_qdisc_live
}

# 让运行中的网卡立即用上 fq（net.core.default_qdisc 只对新队列生效）。
# 队列重建会有毫秒级丢包，但不断连接；失败只告警，不回滚已写入的基线。
apply_qdisc_live() {
    local dev
    dev=$(ip -4 route show default 2>/dev/null | awk '{print $5; exit}')
    if [[ -z "$dev" ]]; then
        echo -e "${YELLOW}⚠ 未找到默认路由网卡，qdisc 保持现状${PLAIN}"
        return 0
    fi
    if tc qdisc replace dev "$dev" root fq >/dev/null 2>&1 \
       && tc qdisc show dev "$dev" 2>/dev/null | grep -q 'qdisc fq '; then
        echo -e "${GREEN}✓ ${dev} 队列规则已切换为 fq${PLAIN}"
    else
        echo -e "${YELLOW}⚠ ${dev} 切换 fq 失败（sch_fq 不可用？），qdisc 保持现状${PLAIN}"
    fi
}

# 卸载时调用：只删除本脚本创建的文件（含旧版文件名），不改运行中的拥塞控制
# 算法——卸载代理软件不该动系统网络栈，而且多数机器的 bbr 也写在
# /etc/sysctl.conf 里，这里改成 cubic 会在下次 sysctl --system 时被覆盖回去，
# "恢复系统默认"本就做不到。用户/服务商的配置一律不碰。
remove_net_baseline() {
    local dir="${SYSCTL_DIR:-/etc/sysctl.d}" f
    for f in "${dir}/${NET_CONF_NAME}" "${dir}/${LEGACY_BBR_NAME}"; do
        [[ -f "$f" ]] && grep -qxF "$BBR_MARK" "$f" && rm -f "$f" || true
    done
}


# 从 release JSON 里取指定资产的 sha256 digest。
# asset 对象里 "digest" 排在 "name" 之后，所以先记住命中目标名的对象，再吐紧随其后的 digest。
_release_digest() {
    local json="${1:-}" want="${2:-}"
    [[ -n "$json" && -n "$want" ]] || return 0
    awk -v want="$want" '
        index($0, want) && /"name"/ { hit = 1 }
        hit && /"digest":/ {
            v = $0
            sub(/.*"digest":[[:space:]]*"/, "", v)
            sub(/".*/, "", v)
            print v; exit
        }' <<<"$json"
}

# 获取并升级官方 sing-box 内核（带精准版本校验）
# 第二个参数 pinned_tag 为空时走官方 latest；传入 tag 时只安装该版本（保留给特殊回退用）。
update_singbox_core() {
    local force_flag="${1:-}" pinned_tag="${2:-}"
    local cur_ver="未安装"
    if [[ -f /usr/local/bin/sing-box ]]; then
        cur_ver=$(/usr/local/bin/sing-box version 2>/dev/null | head -n1 | awk '{print $3}')
    fi

    local rel_json="" tag=""
    if [[ -n "$pinned_tag" ]]; then
        echo -e "准备安装固定版本 ${CYAN}${pinned_tag}${PLAIN}..."
        rel_json=$(curl -sSL --max-time 20 "https://api.github.com/repos/SagerNet/sing-box/releases/tags/${pinned_tag}" 2>/dev/null || true)
        tag="$pinned_tag"
    else
        echo -e "检查 sing-box 官方最新版本..."
        rel_json=$(curl -sSL --max-time 20 "https://api.github.com/repos/SagerNet/sing-box/releases/latest" 2>/dev/null || true)
        tag=$(grep -Po '"tag_name": "\K[^"]*' <<<"$rel_json" || true)
        if [[ -z "$tag" ]]; then
            if [[ -f /usr/local/bin/sing-box ]]; then
                echo -e "${YELLOW}获取最新版本失败（GitHub API 不通或被限流），已保留现有版本 (v${cur_ver})。${PLAIN}"
                return 0
            else
                echo -e "${YELLOW}GitHub API 限流，启用内置稳定发布版本 (${SINGBOX_FALLBACK_TAG}) 进行安装...${PLAIN}"
                tag="$SINGBOX_FALLBACK_TAG"
            fi
        fi
    fi
    local latest_ver=${tag#v}
    local arch
    arch=$(require_arch) || return 1

    if [[ -n "$pinned_tag" ]]; then
        echo -e "本地当前版本: ${CYAN}v${cur_ver}${PLAIN} | 安装固定版本: ${GREEN}${tag}${PLAIN} (${arch})"
    else
        echo -e "本地当前版本: ${CYAN}v${cur_ver}${PLAIN} | 官方最新版本: ${GREEN}${tag}${PLAIN} (${arch})"
    fi

    if [[ "$cur_ver" == "$latest_ver" && "$force_flag" != "force" ]]; then
        if [[ -n "$pinned_tag" ]]; then
            echo -e "${GREEN}当前已是固定版本 ${tag}，无需重复更新！${PLAIN}"
        else
            echo -e "${GREEN}当前已是官方最新版本，无需重复更新！${PLAIN}"
        fi
        if [ -t 0 ]; then
            read -r -p "是否强制重新下载覆盖安装？(y/N): " re_install
            [[ "$re_install" != "y" && "$re_install" != "Y" ]] && return 0
        else
            return 0
        fi
    fi

    # 官方 release 不发布 checksum 文件，但 API 的 asset 对象自带 sha256 digest。
    # 校验挡的是「下到半截 / 变体选错 / 中间设备替换」，且不需要用户手抄哈希。
    local pkg="sing-box-${latest_ver}-linux-${arch}.tar.gz"
    local want_sha=""
    want_sha=$(_release_digest "$rel_json" "$pkg")
    # API 没有 digest（限流兜底 / 旧版无 digest 字段）时用内置值，不再静默跳过校验
    [[ -n "$want_sha" ]] || want_sha=$(_builtin_digest "$tag" "$arch" || true)
    local url="https://github.com/SagerNet/sing-box/releases/download/${tag}/${pkg}"
    local tmp_dir
    tmp_dir=$(mktemp -d)
    TMP_CLEANUP+=("$tmp_dir")
    local tmp_tar="${tmp_dir}/sing-box.tar.gz"

    echo -e "正在下载并更新内核..."
    if ! curl -fsSL "$url" -o "$tmp_tar"; then
        # 部分机房到 GitHub 的 releases/download 路径会稳定回 504：实测台北某线路对
        # 任意仓库、任意版本的资产都 504，而 api.github.com 与 objects.githubusercontent.com
        # 均正常。改走官方 API 的资产端点，拿到的是同一个文件，不引入第三方镜像。
        echo -e "${YELLOW}直连 releases 失败，改用 GitHub API 资产端点重试...${PLAIN}"
        local asset_id=""
        # 资产 JSON 里 "id" 在 "name" 之前，用 awk 记住最近一个合法 id，命中目标名时吐出。
        # 不要用 grep -o 在 name 那行找 id——两者不在同一行。
        asset_id=$(curl -sSL --max-time 20 "https://api.github.com/repos/SagerNet/sing-box/releases/tags/${tag}" 2>/dev/null \
            | awk -v want="$pkg" '
                /"id":/ {
                    v = $0
                    sub(/.*"id":[[:space:]]*/, "", v)
                    sub(/,.*/, "", v)
                    if (v ~ /^[0-9]+$/) id = v
                }
                index($0, want) && /"name"/ { print id; exit }
            ')
        if [[ -z "$asset_id" ]] || ! curl -fsSL --max-time 600 \
                -H "Accept: application/octet-stream" \
                -o "$tmp_tar" \
                "https://api.github.com/repos/SagerNet/sing-box/releases/assets/${asset_id}"; then
            echo -e "${RED}内核下载失败（网络不通或该版本无 ${arch} 构建），已保留现有版本。${PLAIN}"
            rm -rf "$tmp_dir"
            return 1
        fi
    fi
    # 校验失败立刻中止：此刻现网二进制一个字节都没动
    if [[ -n "$want_sha" ]]; then
        local got_sha
        got_sha=$(sha256sum "$tmp_tar" | awk '{print $1}')
        if [[ "sha256:${got_sha}" != "$want_sha" ]]; then
            echo -e "${RED}内核包 sha256 校验失败，已中止（现有内核未改动）。${PLAIN}"
            echo -e "${GRAY}期望: ${want_sha#sha256:}${PLAIN}"
            echo -e "${GRAY}实际: ${got_sha}${PLAIN}"
            rm -rf "$tmp_dir"
            return 1
        fi
        echo -e "${GREEN}✓ 内核包 sha256 校验通过${PLAIN}"
    else
        echo -e "${YELLOW}未取到官方 sha256（API 未返回 digest），跳过校验。${PLAIN}"
    fi
    if ! tar -xzf "$tmp_tar" -C "$tmp_dir" --strip-components=1 2>/dev/null; then
        echo -e "${RED}内核压缩包解压失败，已保留现有版本。${PLAIN}"
        rm -rf "$tmp_dir"
        return 1
    fi
    if [[ -f "$tmp_dir/sing-box" ]]; then
        # 升级前备份旧内核，新内核若无法解析现有配置则自动回滚
        local old_bin_backup=""
        if [[ -x /usr/local/bin/sing-box ]]; then
            old_bin_backup="/usr/local/bin/sing-box.bak.$$"
            cp -f /usr/local/bin/sing-box "$old_bin_backup" 2>/dev/null || old_bin_backup=""
            # 备份必须可执行：cp 覆盖已存在的同名文件时不改权限
            [[ -n "$old_bin_backup" ]] && chmod 755 "$old_bin_backup" 2>/dev/null || true
        fi
        install -m 755 "$tmp_dir/sing-box" /usr/local/bin/sing-box
        rm -rf "$tmp_dir"

        if [[ -f "$CONF_FILE" ]] && ! /usr/local/bin/sing-box check -c "$CONF_FILE" >/dev/null 2>&1; then
            echo -e "${RED}新内核无法解析现有配置，正在回滚到旧版本...${PLAIN}"
            if [[ -n "$old_bin_backup" ]]; then
                mv -f "$old_bin_backup" /usr/local/bin/sing-box
                echo -e "${GREEN}已回滚，仍使用原内核: $(/usr/local/bin/sing-box version | head -n1)${PLAIN}"
            else
                echo -e "${RED}无旧内核备份可回滚，请手动重装。${PLAIN}"
            fi
            return 1
        fi
        [[ -n "$old_bin_backup" ]] && rm -f "$old_bin_backup" 2>/dev/null || true

        echo -e "${GREEN}sing-box 内核更新成功: $(/usr/local/bin/sing-box version | head -n1)${PLAIN}"
        if systemctl is-active --quiet sing-box; then
            systemctl restart sing-box
            echo -e "${GREEN}sing-box 服务已自动平滑重启！${PLAIN}"
        fi
    else
        echo -e "${RED}下载或更新失败！${PLAIN}"
        rm -rf "$tmp_dir"
        return 1
    fi
}

# 证书签发（支持 CF API 证书与无域名自签证书）
# 结果通过全局 CERT_MODE 回传: domain | selfsigned
CERT_MODE=""
issue_cert_bundle() {
    local domain="${1:-}"
    local cf_token="${2:-}"
    local server_ip="${3:-}"
    local acme_bin="$HOME/.acme.sh/acme.sh"
    CERT_MODE="selfsigned"

    mkdir -p "$CERT_DIR"

    # 模式 A0: 有域名但无 Token —— 尝试复用本地已有的该域名证书（免输 Token 场景）
    # 必须先于下面的失败降级逻辑判断，否则会把有效域名证书覆盖成自签证书
    if [[ -n "$domain" && -z "$cf_token" ]]; then
        # 本机已有该域名的证书（/etc/ssl/<域名> 或 acme.sh 目录）→ 拷进 CERT_DIR 直接复用
        local _src="" _rc=0
        if ! cert_covers_domain "$domain"; then
            _src=$(find_cert_dir "$domain") || _rc=$?
            if [[ "$_rc" -eq 0 && -n "$_src" && "$_src" != "$CERT_DIR" ]]; then
                install_cert_to "$_src" "$CERT_DIR" || true
                echo -e "${GREEN}检测到本机已有 ${domain} 的证书（${_src}），已同步复用。${PLAIN}"
            fi
        fi
        if cert_covers_domain "$domain"; then
            echo -e "${GREEN}本地已有覆盖 ${domain} 的有效证书，直接复用（无需重新申请）。${PLAIN}"
            chmod 755 "$CONF_DIR" "$CERT_DIR" 2>/dev/null || true
            chmod 640 "${CERT_DIR}"/* 2>/dev/null || true; chmod 644 "${CERT_DIR}/fullchain.cer" 2>/dev/null || true
            harden_private_key
            CERT_MODE="domain"
            echo -e "${GREEN}TLS 证书已就绪: ${CERT_DIR} (模式: ${CERT_MODE})${PLAIN}"
            return 0
        fi
        echo -e "${RED}本地无覆盖 ${domain} 的有效证书，且未提供 CF Token，已中止（未改动任何证书）。${PLAIN}"
        echo -e "${YELLOW}  提供 Token 后重试；或输入字母 ip / 本机公网 IP 改用 IP 自签。${PLAIN}"
        return 1
    fi

    # 模式 A: 自有域名 + CF Token，走 DNS-01 申请 Let's Encrypt
    if [[ -n "$domain" && -n "$cf_token" ]]; then
        echo -e "配置 acme.sh 证书环境..."
        if [[ ! -f "$acme_bin" ]]; then
            curl -sSL https://get.acme.sh | sh -s email="admin@${domain}" || true
        fi
        if [[ ! -f "$acme_bin" ]]; then
            echo -e "${RED}acme.sh 安装失败（无法访问 get.acme.sh）。${PLAIN}"
        else
            export CF_Token="$cf_token"
            if [[ -f "$HOME/.acme.sh/${domain}_ecc/fullchain.cer" && -f "$HOME/.acme.sh/${domain}_ecc/${domain}.key" ]]; then
                echo -e "${GREEN}检测到本地已有 ${domain} 的证书，直接同步部署...${PLAIN}"
            else
                echo -e "通过 Cloudflare DNS API 申请证书（DNS-01，无需 80 端口）..."
                "$acme_bin" --set-default-ca --server letsencrypt || true
                "$acme_bin" --issue --dns dns_cf -d "$domain" --dnssleep 20 --keylength ec-256 --force || true
            fi
            "$acme_bin" --install-cert -d "$domain" --ecc \
                --fullchain-file "${CERT_DIR}/fullchain.cer" \
                --key-file "${CERT_DIR}/private.key" \
                --reloadcmd "systemctl reload sing-box 2>/dev/null || true; systemctl reload caddy 2>/dev/null || true" || true
        fi
    fi

    # 校验：域名证书是否真的落地（含有效期 + 公私钥配对，避免 acme 写半截）
    local ok=false
    if [[ -s "${CERT_DIR}/fullchain.cer" && -s "${CERT_DIR}/private.key" ]]; then
        if openssl x509 -in "${CERT_DIR}/fullchain.cer" -noout -checkend 0 >/dev/null 2>&1; then
            local d_crt_pub d_key_pub
            d_crt_pub=$(openssl x509 -in "${CERT_DIR}/fullchain.cer" -noout -pubkey 2>/dev/null | openssl md5 2>/dev/null | awk '{print $NF}')
            d_key_pub=$(openssl pkey -in "${CERT_DIR}/private.key" -pubout 2>/dev/null | openssl md5 2>/dev/null | awk '{print $NF}')
            if [[ -n "$d_crt_pub" && "$d_crt_pub" == "$d_key_pub" ]]; then
                ok=true
            else
                echo -e "${RED}域名证书与私钥不配对（acme 写入异常）。${PLAIN}"
            fi
        fi
    fi

    # 域名证书还必须真的覆盖该域名，否则视为申请失败（防止 acme 返回旧证书/空证书）
    if [[ "$ok" == true && -n "$domain" ]]; then
        if ! openssl x509 -in "${CERT_DIR}/fullchain.cer" -noout -checkhost "$domain" 2>/dev/null | grep -q "does match"; then
            echo -e "${RED}已签发的证书未覆盖域名 ${domain}。${PLAIN}"
            ok=false
        fi
    fi

    if [[ -n "$domain" ]]; then
        if [[ "$ok" != true ]]; then
            # 证书没就绪就中止：降级成 IP 自签会让「域名客户端」全部 x509 失败，
            # 而安装日志还会说节点可用。宁可失败得响一点。
            echo -e "${RED}✗ ${domain} 的证书未就绪，安装中止（未改动任何证书）。${PLAIN}"
            echo -e "${YELLOW}  检查 Token 权限 / 域名拼写 / CF 网络后重试；要 IP 自签请在安装向导里输入字母 ip 或本机公网 IP。${PLAIN}"
            return 1
        fi
        CERT_MODE="domain"
        echo -e "${GREEN}域名证书部署成功: ${domain}${PLAIN}"
    else
        # 模式 B: 安装时显式选择 IP 自签，为公网 IP 生成 10 年 ECC 证书
        echo -e "${YELLOW}使用 IP 自签证书（10 年期 ECC，仅 IP 直连可用）${PLAIN}"
        if ! issue_self_signed_cert "$server_ip"; then
            echo -e "${RED}自签证书生成失败。${PLAIN}"
            return 1
        fi
        CERT_MODE="selfsigned"
    fi

    chmod 755 "$CONF_DIR" "$CERT_DIR" 2>/dev/null || true
    chmod 640 "${CERT_DIR}"/* 2>/dev/null || true; chmod 644 "${CERT_DIR}/fullchain.cer" 2>/dev/null || true
    harden_private_key

    if [[ ! -s "${CERT_DIR}/fullchain.cer" || ! -s "${CERT_DIR}/private.key" ]]; then
        echo -e "${RED}致命错误: 证书文件未能生成，请检查 openssl 是否可用。${PLAIN}"
        return 1
    fi
    echo -e "${GREEN}TLS 证书已就绪: ${CERT_DIR} (模式: ${CERT_MODE})${PLAIN}"
    return 0
}

# 为「非 Hy2 域名」单独签一张站点证书，写 <CERT_SSL_ROOT>/<域名>，不动 sing-box 的 CERT_DIR。
# 用于伪装站想用别的域名（菜单「伪装站点」/ 安装向导）时，该域名此前从未签过证书。
issue_site_cert() {
    local domain="${1:-}" cf_token="${2:-}"
    local dir="${CERT_SSL_ROOT}/${domain}"
    local acme_home="" acme_bin=""
    [[ -n "$domain" ]] || return 1

    # 已有证书时这一步只是「部署 + 挂续期钩子」，不需要 Token
    local have_cert=0
    [[ -f "$ACME_SITE_HOME/${domain}_ecc/fullchain.cer" ]] && have_cert=1
    # 旧布局（证书还躺在默认 home 里）也算已有，后面就地迁移，不重签
    [[ "$have_cert" == 0 && -f "$HOME/.acme.sh/${domain}_ecc/fullchain.cer" ]] && have_cert=1

    if [[ -z "$cf_token" ]]; then cf_token="${CF_TOKEN:-}"; fi
    # 内容域的 token 单独放一份：/root/.cf-token 是接入域那个 zone 的，
    # 拿它去签内容域只会得到 invalid domain。
    if [[ -z "$cf_token" && -f /root/.cf-token-site ]]; then
        cf_token=$(tr -d '\r\n' < /root/.cf-token-site)
    fi
    if [[ -z "$cf_token" && -f /root/.cf-token ]]; then
        cf_token=$(tr -d '\r\n' < /root/.cf-token)
    fi
    if [[ "$have_cert" == 0 && -z "$cf_token" ]]; then
        prompt_cf_token || { echo -e "${YELLOW}没有 CF Token，无法签发 ${domain} 的证书${PLAIN}"; return 1; }
        cf_token="$PROMPTED_CF_TOKEN"
    fi

    if [[ ! -f "$HOME/.acme.sh/acme.sh" ]]; then
        echo -e "安装 acme.sh ..."
        curl -sSL https://get.acme.sh | sh -s email="admin@${domain}" >/dev/null 2>&1 || true
    fi
    [[ -f "$HOME/.acme.sh/acme.sh" ]] || { echo -e "${RED}acme.sh 不可用${PLAIN}"; return 1; }

    # 内容域用独立 home：一个 home 只能存一个 zone 的 token（见文件头说明）
    acme_home=$(acme_site_home_ensure "$cf_token") || {
        echo -e "${RED}无法准备内容域证书实例（${ACME_SITE_HOME}）${PLAIN}"; return 1; }
    acme_bin="$acme_home/acme.sh"
    if [[ -d "$HOME/.acme.sh/${domain}_ecc" && ! -d "$acme_home/${domain}_ecc" ]]; then
        mv "$HOME/.acme.sh/${domain}_ecc" "$acme_home/" 2>/dev/null || true
    fi

    export CF_Token="$cf_token"
    if [[ ! -f "$acme_home/${domain}_ecc/fullchain.cer" ]]; then
        echo -e "通过 Cloudflare DNS API 申请 ${domain} 的证书（DNS-01）..."
        "$acme_bin" --home "$acme_home" --set-default-ca --server letsencrypt >/dev/null 2>&1 || true
        "$acme_bin" --home "$acme_home" --issue --dns dns_cf -d "$domain" --dnssleep 20 --keylength ec-256 --force >/dev/null 2>&1 || true
    fi
    install -d -m 755 "$dir" || return 1
    "$acme_bin" --home "$acme_home" --install-cert -d "$domain" --ecc \
        --fullchain-file "${dir}/fullchain.cer" \
        --key-file "${dir}/private.key" \
        --reloadcmd "systemctl reload caddy 2>/dev/null || true" >/dev/null 2>&1 || true
    chgrp caddy "${dir}/private.key" 2>/dev/null || true
    chmod 640 "${dir}/private.key" 2>/dev/null || true
    chmod 644 "${dir}/fullchain.cer" 2>/dev/null || true

    if find_cert_dir "$domain" >/dev/null 2>&1; then
        echo -e "${GREEN}✓ 已签发并部署 ${domain} 的证书（${dir}）${PLAIN}"
        return 0
    fi
    echo -e "${RED}✗ ${domain} 的证书申请失败（Token 权限 / DNS 记录 / CF 网络）${PLAIN}"
    return 1
}

# 仅签发 IP 自签证书（独立函数，供子菜单复用）
issue_self_signed_cert() {
    local server_ip="${1:-}"
    mkdir -p "$CERT_DIR"
    [[ -z "$server_ip" ]] && { echo -e "${RED}缺少公网 IP，无法生成自签证书。${PLAIN}"; return 1; }

    echo -e "${YELLOW}为服务器 IP (${server_ip}) 生成 10 年期自签 ECC 证书...${PLAIN}"
    local tmp_key="${CERT_DIR}/.private.key.tmp"
    local tmp_crt="${CERT_DIR}/.fullchain.cer.tmp"
    if ! openssl ecparam -genkey -name prime256v1 -out "$tmp_key" >/dev/null 2>&1; then
        echo -e "${RED}自签私钥生成失败（openssl 不可用？）。${PLAIN}"; return 1
    fi
    if ! openssl req -new -x509 -days 3650 -key "$tmp_key" -out "$tmp_crt" \
        -subj "/CN=${server_ip}" -addext "subjectAltName=IP:${server_ip},IP:127.0.0.1" >/dev/null 2>&1; then
        rm -f "$tmp_key" "$tmp_crt"
        echo -e "${RED}自签证书生成失败。${PLAIN}"; return 1
    fi
    # 原子替换，避免 sing-box/caddy 读到半写状态
    # 先校验新证书与私钥确实配对，再原子替换，避免上线后握手失败
    # 统一用公钥比对（RSA/ECC 通用；-modulus 对 ECC 无效）
    local crt_pub key_pub
    crt_pub=$(openssl x509 -in "$tmp_crt" -noout -pubkey 2>/dev/null | openssl md5 2>/dev/null | awk '{print $NF}')
    key_pub=$(openssl pkey -in "$tmp_key" -pubout 2>/dev/null | openssl md5 2>/dev/null | awk '{print $NF}')
    if [[ -z "$crt_pub" || -z "$key_pub" || "$crt_pub" != "$key_pub" ]]; then
        rm -f "$tmp_key" "$tmp_crt"
        echo -e "${RED}自签证书与私钥不匹配 (crt=${crt_pub:-空} key=${key_pub:-空})，已放弃本次写入（原证书保持不变）。${PLAIN}"
        return 1
    fi

    mv -f "$tmp_key" "${CERT_DIR}/private.key"
    mv -f "$tmp_crt" "${CERT_DIR}/fullchain.cer"
    chmod 755 "$CONF_DIR" "$CERT_DIR" 2>/dev/null || true
    chmod 640 "${CERT_DIR}"/* 2>/dev/null || true; chmod 644 "${CERT_DIR}/fullchain.cer" 2>/dev/null || true
    harden_private_key
    echo -e "${GREEN}IP 自签证书已就绪 (10 年有效期，公私钥已配对校验)。${PLAIN}"
    return 0
}

# 清理旧版（4.0 之前）遗留的端口跳跃规则。
# 4.0 起不再使用端口跳跃；升降级时那条 REDIRECT 会一直留在 PREROUTING 里，
# 把整段 UDP 继续重定向到旧端口，所以安装与卸载各清理一次。
# 只删「-p udp --dport 起:止 -j REDIRECT --to-ports N」这一种形态，不碰其它规则。

# 等待 systemd 单元回到 active（reload / restart 之后用）
# reload 会立刻返回 0，但新增/变更监听（例如 Caddy 的 UDP/HTTP3）时进程可能卡在 reloading，
# 只凭退出码会漏掉「重载成功但没生效」。
wait_service_active() {
    local unit="$1" secs="${2:-10}" i
    for ((i = 1; i <= secs; i++)); do
        [[ "$(systemctl is-active "$unit" 2>/dev/null)" == "active" ]] && return 0
        sleep 1
    done
    return 1
}

reload_caddy_safe() {
    # 先校验配置，优先 reload，失败才 restart，并解除 systemd 限流
    if ! command -v caddy &>/dev/null; then
        echo -e "${YELLOW}未安装 Caddy，跳过订阅地址重载。${PLAIN}"
        return 1
    fi

    # 1. 配置语法校验（不通过就不要碰运行中的服务）
    if ! caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile >/dev/null 2>&1; then
        echo -e "${RED}Caddyfile 校验失败，已保持现有订阅服务不变。${PLAIN}"
        caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile 2>&1 | tail -5
        return 1
    fi

    # 包被 apt remove 后 deb-systemd-helper 会留下 mask，此处兜底解除
    [[ "$(systemctl is-enabled caddy 2>/dev/null)" == "masked" ]] && systemctl unmask caddy >/dev/null 2>&1

    # 2. 运行中优先热重载，避免反复 restart 触发 systemd start-limit-hit
    if systemctl is-active --quiet caddy; then
        if systemctl reload caddy 2>/dev/null; then
            wait_service_active caddy 10 && return 0
            echo -e "${YELLOW}Caddy 重载后 10 秒内未回到 active，改为重启...${PLAIN}"
        else
            echo -e "${YELLOW}Caddy 热重载未生效，改为重启...${PLAIN}"
        fi
    else
        # 3. 未运行（或曾被限流）时先清除失败计数，再启动
        systemctl reset-failed caddy 2>/dev/null || true
    fi

    systemctl restart caddy 2>/dev/null && wait_service_active caddy 10 && return 0
    echo -e "${RED}Caddy 启动失败，请查看: journalctl -u caddy -n 30${PLAIN}"
    return 1
}

# 校验 Caddy 是否真的在目标端口监听（重载后调用，防止"配置成功但没生效"）
verify_caddy_listening() {
    local port="${1:-}"
    local i
    for i in 1 2 3 4 5; do
        ss -tln 2>/dev/null | grep -qE "[:.]${port} " && return 0
        sleep 1
    done
    echo -e "${RED}警告: Caddy 未在端口 ${port} 上监听，订阅链接当前不可用。${PLAIN}"
    echo -e "${YELLOW}请检查: journalctl -u caddy -n 30${PLAIN}"
    return 1
}

# ---- Caddyfile 归属：内容判据，不是标记判据 ----
# 标记只说明「装的时候是我写的」；用户完全可能之后在这份文件里加站点或全局选项。
# 只有内容仍是脚本骨架（或旧版「只有 import 一行」）才算我们的，才敢重写/删除。
caddyfile_is_ours() {
    local f="${CADDYFILE:-/etc/caddy/Caddyfile}" body skeleton
    [[ -f "$f" ]] || return 1
    body=$(cat "$f")
    skeleton=$(printf '{\n\t# 本机只有订阅站点，不需要 HTTP->HTTPS 重定向，避免额外监听 80\n\tauto_https disable_redirects\n}\nimport sites/*.caddy')
    [[ "$body" == "$skeleton" ]] && return 0
    [[ "$(printf '%s' "$body" | sed '/^[[:space:]]*$/d')" == "import sites/*.caddy" ]] && return 0
    return 1
}

# 决定 Caddyfile 怎么处理，打印 written / appended / ours / foreign 之一。
#   written  新装或旧版骨架 → 写成规范形态（含 auto_https disable_redirects）
#   appended 我们的文件以外、缺 import → 只追加一行（订阅站靠它加载）
#   ours     已经是规范形态 → 一个字节都不动
#   foreign  用户改过且已有 import → 保留原样
ensure_caddyfile() {
    local caddyfile="${CADDYFILE:-/etc/caddy/Caddyfile}" ours=false
    mkdir -p "$(dirname "$caddyfile")" 2>/dev/null || true
    [[ -f "$caddyfile" ]] && caddyfile_is_ours && ours=true

    if [[ ! -f "$caddyfile" ]] || [[ "$ours" == "true" ]]; then
        if [[ ! -f "$caddyfile" ]] || ! grep -q "auto_https disable_redirects" "$caddyfile"; then
            cat > "$caddyfile" <<'CADDYEOF'
{
	# 本机只有订阅站点，不需要 HTTP->HTTPS 重定向，避免额外监听 80
	auto_https disable_redirects
}
import sites/*.caddy
CADDYEOF
            printf 'written\n'
        else
            printf 'ours\n'
        fi
        : > "${CONF_DIR}/.caddyfile_created_by_script" 2>/dev/null || true
        return 0
    fi
    if ! grep -q "import sites/\*\\.caddy" "$caddyfile"; then
        printf '\nimport sites/*.caddy\n' >> "$caddyfile"
        : > "${CONF_DIR}/.caddyfile_appended_by_script" 2>/dev/null || true
        printf 'appended\n'
        return 0
    fi
    printf 'foreign\n'
}

# 部署 Caddy 证书管理服务
setup_caddy_subscription() {
    local domain_or_ip="${1:-}"
    local token="${2:-}"
    local sub_port="${3:-}"
    local cert_mode="${4:-selfsigned}"

    if ! install_caddy; then
        echo -e "${RED}Caddy 不可用，订阅地址无法访问。${PLAIN}"
        echo -e "${YELLOW}节点本身是好的：Reality / Hysteria2 照常可用，原生链接也不受影响，${PLAIN}"
        echo -e "${YELLOW}只有 http://<地址>:${sub_port}/ 这个订阅端点不会响应。${PLAIN}"
        echo -e "${YELLOW}装好 Caddy 后重跑菜单 3「Clash 订阅地址配置」即可补上，不用重装节点。${PLAIN}"
        return 1
    fi

    # caddy 装好后 caddy 组才存在。全新机器上证书先于 caddy 签发，那时
    # harden_private_key 只能把私钥留在 root:root，caddy 读不到会直接
    # permission denied 起不来。这里补调一次把属组补上。
    harden_private_key

    mkdir -p "/etc/caddy/sites"

    # Caddyfile 只在「文件不存在」或「内容仍是本脚本那份骨架」时才写。
    # 用户在这份文件里加过站点/全局选项时一律保留（只写 sites/ 下的订阅站点），
    # 否则一次保存订阅就会把人家自己的站点抹掉。
    local _cf_action
    _cf_action=$(ensure_caddyfile)
    case "$_cf_action" in
        foreign) echo -e "${CYAN}检测到 Caddyfile 已被修改，保留原样（订阅站只写 sites/）${PLAIN}" ;;
        appended) echo -e "${GRAY}已在 Caddyfile 追加 import sites/*.caddy${PLAIN}" ;;
    esac

    # 清理所有旧版 simple-box caddy 配置文件
    rm -f /etc/caddy/sites/*-${sub_port}.caddy /etc/caddy/sites/simple-box*.caddy

    if [[ "$cert_mode" == "domain" ]]; then
        echo -e "配置 Caddy HTTPS 域名证书 (端口 ${sub_port})..."
        # 续期目标就是 CERT_DIR（acme --install-cert 写这里），优先用它。
        # /etc/ssl/<域名> 可能只是 find_cert_dir 规范化时留下的副本，续期不会更新它——
        # 优先读那边会在下一次续期后让订阅站继续用旧证书。
        local tls_dir="$CERT_DIR" _c
        if [[ -n "${HY_DOMAIN:-}" ]] && cert_covers_host "${CERT_DIR}/fullchain.cer" "$HY_DOMAIN" \
            && cert_pair_ok "${CERT_DIR}/fullchain.cer" "${CERT_DIR}/private.key"; then
            tls_dir="$CERT_DIR"
        else
            for _c in "/etc/ssl/${HY_DOMAIN:-}" "/etc/ssl/${HY_DOMAIN%%.*}"; do
                [[ -n "${HY_DOMAIN:-}" && -f "$_c/fullchain.cer" && -f "$_c/private.key" ]] && { tls_dir="$_c"; break; }
            done
        fi
        cat > "/etc/caddy/sites/simple-box-sub.caddy" <<EOF
# Simple-Box HTTPS 域名证书
:${sub_port} {
    bind tcp4/0.0.0.0
    tls ${tls_dir}/fullchain.cer ${tls_dir}/private.key

    @sub path /${token}/config.yaml /${token}/provider.yaml /${token}/links.txt
    handle @sub {
        root * ${WEB_DIR}
        header Content-Type "text/plain; charset=utf-8"
        file_server
    }

    handle {
        respond 404
    }
}
EOF
    else
        echo -e "配置 Caddy HTTP 自签证书 (端口 ${sub_port}, 客户端直接导入免证书报错)..."
        cat > "/etc/caddy/sites/simple-box-sub.caddy" <<EOF
# Simple-Box HTTP 自签证书
http://:${sub_port} {
    bind tcp4/0.0.0.0
    @sub path /${token}/config.yaml /${token}/provider.yaml /${token}/links.txt
    handle @sub {
        root * ${WEB_DIR}
        header Content-Type "text/plain; charset=utf-8"
        file_server
    }

    handle {
        respond 404
    }
}
EOF
    fi

    chmod 755 "$WEB_DIR" 2>/dev/null || true
    if ! command -v caddy &>/dev/null; then
        echo -e "${RED}Caddy 未安装成功，在线订阅不可用。${PLAIN}"
        echo -e "${YELLOW}节点本身不受影响；可稍后手动安装 Caddy 再重跑本项。${PLAIN}"
        return 0
    fi
    reload_caddy_safe || echo -e "${YELLOW}订阅地址配置已写入，但 Caddy 未能生效，可稍后手动 systemctl restart caddy。${PLAIN}"

    # 自检：订阅端点真的取到文件才算部署成功。只看 caddy 是 active 不够——
    # 站点配置写错、端口被占、bind 失败都会表现成「服务在跑，订阅 404/超时」，
    # 而用户是在客户端里才发现的。
    local _scheme="http" _code="000"
    [[ "$cert_mode" == "domain" ]] && _scheme="https"
    sleep 1
    _code=$(curl -s -o /dev/null -m 8 -k -w '%{http_code}' \
        "${_scheme}://127.0.0.1:${sub_port}/${token}/provider.yaml" 2>/dev/null || echo 000)
    if [[ "$_code" == "200" ]]; then
        echo -e "${GREEN}✓ 订阅端点自检通过 (${_scheme}://<本机>:${sub_port}/${token}/provider.yaml)${PLAIN}"
    else
        echo -e "${YELLOW}订阅端点自检未通过 (HTTP ${_code})${PLAIN}"
        echo -e "${YELLOW}节点本身可用，但客户端拉订阅会失败。排查: systemctl status caddy; ss -ltn | grep :${sub_port}${PLAIN}"
    fi
}


# 面板：入站/出站固定四行（槽位不随状态跳动）
print_io_status() {
    local st
    sync_env_locals   # env 存分协议字段，这里解析成当前生效的一组

    # ---- 入站（两个协议固定占位）----
    for _p in $PROTOCOLS; do
        local name; name=$(proto_human "$_p")
        # 集合是安装期常量：不在集合里就是「没装」，在集合里但配置缺 inbound 说明渲染失败
        if ! proto_in_set "$_p"; then
            printf ' 入站 %-14s %s\n' "$name" "${GRAY}[未安装]${PLAIN}"
            continue
        fi
        if set_has "$(proto_tag "$_p")"; then
            st="${GREEN}[已启用]${PLAIN}"
            case "$_p" in
                reality) printf ' 入站 %-14s %s  TCP %s   %s\n' "$name" "$st" "${VL_PORT:-443}" "${VL_SNI:-}";;
                hy2)     printf ' 入站 %-14s %s  UDP %s  %s\n' "$name" "$st" "${HY_PORT:-8443}" \
                            "${HY_DOMAIN:-$SERVER_IP}";;
            esac
        else
            printf ' 入站 %-14s %s\n' "$name" "${RED}[配置缺失]${PLAIN}"
        fi
    done

    # ---- 出站：直连是默认行为（route.final=direct），不占行；只报中转 ----
    local ep="" en="" eshow="" _ip="" n="" _name="" _any=0 _vlp="" _hyp=""
    for n in $(exit_active_slots); do
        exit_slot_env "$n"
        # 所有槽共用主入站：显示真实监听端口，不再显示已废弃的每槽入口端口
        ep=""
        if [[ "$SE_TYPE" == "ss2022" || "$SE_TCP_ONLY" == "true" ]]; then
            set_has "vless-reality-in" && ep="TCP ${VL_PORT:-443}"
        else
            set_has "vless-reality-in" && ep="TCP ${VL_PORT:-443}"
            set_has "hy2-in" && ep="${ep:+$ep / }UDP ${HY_PORT:-8443}"
        fi
        [[ -n "$ep" ]] || continue
        ep="$ep(共享)"
        _any=1
        en="$(exit_type_label "$SE_TYPE")"
        # 连接仍用域名（落地机换 IP 时自动跟随），面板显示解析结果，便于和实测出口 IP 对照。
        # 不做缓存：解析失败就退回域名，避免出现「面板显示旧 IP」的假象。
        eshow="$SE_SERVER"
        _ip=$(timeout 2 getent ahostsv4 "$SE_SERVER" 2>/dev/null | awk '{print $1; exit}')
        [[ -n "$_ip" ]] && eshow="$_ip"
        _name="Relay $SE_LABEL"
        printf ' 出站 %-14s %s  %s  →  %s (%s)\n' "$_name" "${GREEN}[已启用]${PLAIN}" \
            "$ep" "$eshow" "$en"
    done
    [[ "$_any" == "1" ]] || printf ' 出站 %-14s %s\n' "Relay" "${GRAY}[已停用]${PLAIN}"
}

# 订阅协议由证书模式唯一决定：domain → https，其余（含自签）→ http。
# 全脚本只在这里判断一次，避免各菜单分支各推一遍、改规则时漏改。
sub_scheme() {
    [[ "${CERT_MODE:-selfsigned}" == "domain" ]] && printf 'https' || printf 'http'
}

# 校验并规整「直连域名后缀」：非法项打警告后丢弃，返回空格分隔的干净串。
clean_suffixes() {
    local s out=""
    for s in $1; do
        if [[ "$s" =~ ^([a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?\.)+[a-zA-Z]{2,}$ ]]; then
            out+="${s} "
        else
            echo -e "${YELLOW} 忽略无效域名后缀: ${s}${PLAIN}" >&2
        fi
    done
    printf '%s' "${out% }"
}


# 从当前作用域的变量重建订阅（render_and_reload / install_node / 子菜单共用）
# 依赖 bash 动态作用域：调用方的 local 变量在函数内可见，无需显式传 13 个参数。
# 参数错位只可能发生在这里一处，调用点全部是单行。
#   $1 可选：指定 token（token 轮换时传新值），缺省用调用方的 $sub_token
regen_subscription() {
    local _token="${1:-${sub_token:-}}"
    # 端口存在 ≠ 协议启用：以 config.json 里的 inbound 为准，
    # 否则停用协议后任何一次重建都会把它又写回订阅。
    set_has "vless-reality-in" || vl_port=""
    set_has "hy2-in" || hy_port=""
    generate_full_client_config \
        "${target_host:-}" "$_token" "${node_prefix:-}" "${server_ip:-}" \
        "${vl_port:-}" "${user_uuid:-}" "${vl_sni:-}" "${vl_pubkey:-}" "${vl_shortid:-}" \
        "${hy_port:-}" "${hy_password:-}"
}

# 组装客户端订阅与独立链接

# ==================== 协议注册表 ====================
# 加新协议：在 PROTOCOLS 里加名字，再补 proto_tag/human/label 与渲染分支。
# PROTOCOLS = 本脚本支持哪些协议；PROTO_SET（写在 env.conf）= 这台机器装了哪些。
# 后者是**安装期常量**：运行期没有任何代码路径改它，要换集合只能重跑安装向导。
PROTOCOLS="reality hy2"
PROTO_SET="${PROTO_SET:-reality hy2}"

proto_in_set() { [[ " ${PROTO_SET:-reality hy2} " == *" $1 "* ]]; }

# Reality 占 443 时，本机伪装站退到回环的这个端口。安装期常量，不再进 env。
FLIP_PORT=9443

# 规范成 PROTOCOLS 顺序；空集或含未知协议名时返回 1
proto_set_canon() {
    local s="" p t
    for t in $1; do
        case " $PROTOCOLS " in *" $t "*) ;; *) return 1 ;; esac
    done
    for p in $PROTOCOLS; do [[ " $1 " == *" $p "* ]] && s+="$p "; done
    [[ -n "$s" ]] || return 1
    printf '%s' "${s% }"
}

# SUB_ENTRIES（多入口节点）：空格分隔的 LABEL=host[:port]。
# 空 = 单入口（CONNECT_HOST），非空 = 每个条目 × 每个协议出一条 base 节点。
# host 只接受域名或 IPv4；label 只接受 [A-Za-z0-9._-]；重复 label 拒绝。
validate_sub_entries() {
    local raw="${1:-}" tok label addr host port
    local -a toks=()
    local seen=" "
    read -r -a toks <<< "$raw"
    for tok in "${toks[@]}"; do
        [[ "$tok" == *=* ]] || return 1
        label="${tok%%=*}"; addr="${tok#*=}"
        [[ "$label" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || return 1
        [[ "$seen" == *" $label "* ]] && return 1
        seen+="$label "
        host="$addr"; port=""
        if [[ "$addr" == *:* ]]; then
            host="${addr%:*}"; port="${addr##*:}"
            [[ "$port" =~ ^[0-9]+$ ]] || return 1
            (( 10#$port >= 1 && 10#$port <= 65535 )) || return 1
        fi
        valid_host_or_ip "$host" || return 1
    done
    return 0
}

proto_tag()   { case "$1" in reality) echo "vless-reality-in" ;; hy2) echo "hy2-in" ;; esac; }
proto_human() { case "$1" in reality) echo "Reality" ;; hy2) echo "Hysteria2" ;; esac; }
proto_label() { case "$1" in reality) echo "TCP" ;; hy2) echo "UDP" ;; esac; }

# 取某协议在「直连 / 出口」两种形态下实际监听的端口；该形态未启用则输出空。
# 第三个参数是槽位编号（缺省 1，字段名与历史一致）。
node_port() {
    local _p="$1" _shape="${2:-direct}" _slot="${3:-1}" _port="" _v
    if [[ "$_shape" == "exit" ]]; then
        # 多 user 模型：所有槽共用主入站端口，靠 uuid/密码区分槽位
        case "$_p" in
            reality) _port="${vl_port:-}" ;;
            hy2)     _port="${hy_port:-}" ;;
        esac
    else
        case "$_p" in
            reality) _port="${vl_port:-}" ;;
            hy2)     _port="${hy_port:-}" ;;
        esac
    fi
    printf '%s' "$_port"
}

generate_full_client_config() {
    local domain_or_ip="${1:-}" token="${2:-}" node_prefix="${3:-}" server_ip="${4:-}"
    local vl_port="${5:-}" user_uuid="${6:-}" vl_sni="${7:-}"
    local vl_pubkey="${8:-}" vl_shortid="${9:-}" hy_port="${10}" hy_password="${11}"

    # 入参校验：这些字段任一为空都会生成一份「看起来正常但连不上」的订阅，
    # 且 mihomo -t 照样通过（空 server / 空 uuid 都是合法 YAML）。必须显式拦截。
    local _missing=""
    [[ -z "$token" ]] && _missing+=" token"
    [[ -z "$server_ip" ]] && _missing+=" server_ip"
    [[ -z "$user_uuid" ]] && _missing+=" user_uuid"
    [[ -z "$vl_pubkey" ]] && _missing+=" vl_pubkey"
    [[ -z "$vl_shortid" ]] && _missing+=" vl_shortid"
    [[ -z "$hy_password" ]] && _missing+=" hy_password"
    if [[ -n "$_missing" ]]; then
        echo -e "${RED}内部错误: 订阅生成参数缺失 (${_missing# })，已中止（未写入任何文件）。${PLAIN}" >&2
        return 1
    fi

    mkdir -p "${WEB_DIR}/${token}" || return 1
    ensure_template || true

    local n
    for n in $(exit_active_slots); do
        exit_slot_env "$n"
        exit_slot_creds "$n" || return 1
    done
    local ov
    ov=$(prepare_env \
        "HY_DOMAIN=$domain_or_ip" "SUB_TOKEN=$token" "NODE_PREFIX=$node_prefix" \
        "SERVER_IP=$server_ip" "VL_PORT=$vl_port" "VL_UUID=$user_uuid" \
        "VL_SNI=$vl_sni" "VL_PUBKEY=$vl_pubkey" "VL_SHORTID=$vl_shortid" \
        "HY_PORT=$hy_port" "HY_PASS=$hy_password") || return 1
    render_py --env "$ov" --web "$WEB_DIR" --template "$TEMPLATE_FILE" --cert-dir "${CERT_DIR:-/etc/sing-box/cert}"
    local rc=$?
    rm -f "$ov"
    return $rc
}

install_simbo_command() {
    local share_dir="/usr/local/share/simple-box"
    local target="${share_dir}/simple-box.sh"

    mkdir -p "$share_dir"

    # 仅当 $0 确实是一个真实的脚本文件时才复制（管道执行时 $0 为 bash，不能复制）
    if [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" && -r "${BASH_SOURCE[0]}" ]]; then
        install -m 755 "${BASH_SOURCE[0]}" "$target" 2>/dev/null \
            || cp -f "${BASH_SOURCE[0]}" "$target" 2>/dev/null || true
    fi

    # 管道执行（$0 为 /dev/fd/xx）或复制失败时，从仓库拉取一份落地
    if [[ ! -s "$target" ]]; then
        curl -fsSL "$SCRIPT_URL" -o "$target" 2>/dev/null || true
        chmod 755 "$target" 2>/dev/null || true
    fi

    if [[ -s "$target" ]]; then
        ln -sf "$target" /usr/local/bin/simbo
        echo -e "${GREEN}已注册全局指令: simbo${PLAIN}"
    else
        echo -e "${YELLOW}未能自动注册 simbo 指令，可稍后手动: curl -fsSL <脚本地址> -o /usr/local/bin/simbo${PLAIN}"
    fi
}

# 解析 main 分支最新提交 SHA。
# 不能只拉 raw/main：前端是 Fastly，客户端 Cache-Control 会被忽略，query string
# 也不保证穿透旧缓存——刚 push 完可能拉到旧内容，把新脚本静默降级成旧脚本。
# <sha>/simple-box.sh 是不可变路径，不存在这个窗口。
resolve_script_sha() {
    local body sha
    body=$(curl -fsSL --max-time 15 \
        -H 'Accept: application/vnd.github+json' \
        -H 'User-Agent: simple-box-updater' \
        "${GITHUB_API_COMMITS}" 2>/dev/null) || return 1
    # API 返回的是紧凑单行 JSON，不要用行首 sed 去切（行首是 `{`，会匹配不到）；
    # 也不要贪婪匹配——响应里还有 tree/file 的 sha，只有顶层第一个才是 commit。
    sha=$(printf '%s' "$body" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("sha",""))' 2>/dev/null) || return 1
    [[ $sha =~ ^[0-9a-f]{40}$ ]] || return 1
    printf '%s' "$sha"
}

# 拉取仓库最新脚本到指定路径
# 返回 0 表示拿到了一份完整可用的脚本，1 表示网络失败或内容不可信
# 成功时把实际版本写进全局 FETCHED_SCRIPT_SHA（API 失败回退 main 时为空）
fetch_latest_script() {
    local dest="${1:-}"
    [[ -z "$dest" ]] && return 1
    local tmp="${dest}.dl.$$" sha="" url=""
    FETCHED_SCRIPT_SHA=""

    if sha=$(resolve_script_sha); then
        url="${SCRIPT_REPO_RAW}/${sha}/simple-box.sh"
        echo -e "${GRAY}目标版本: ${sha:0:7}${PLAIN}" >&2
    else
        url="$SCRIPT_URL"
        echo -e "${YELLOW}GitHub API 不可用或已限流，回退 raw/main（可能受 CDN 缓存影响）${PLAIN}" >&2
    fi

    curl -fsSL --max-time 20 "$url" -o "$tmp" 2>/dev/null || { rm -f "$tmp"; return 1; }

    # 必须是一份完整的 bash 脚本：非空 + 语法通过 + 含标志串。
    # 否则可能把 404 页面、限流提示或半截下载当成脚本执行。
    if [[ ! -s "$tmp" ]] \
        || ! bash -n "$tmp" >/dev/null 2>&1 \
        || ! grep -q 'Simple-Box Manager' "$tmp"; then
        rm -f "$tmp"
        return 1
    fi

    mv -f "$tmp" "$dest"
    FETCHED_SCRIPT_SHA="$sha"
}

# 用磁盘上的最新脚本起新进程执行子命令。
# 菜单进程可能来自刚被替换掉的旧脚本（内存里是旧 render_py），直接调用
# render_set / install_node 等于没换脚本。所有「换脚本后立即生效」的动作都走这里。
_simbo_run_disk() {
    local sub="${1:-}" target="/usr/local/share/simple-box/simple-box.sh"
    [[ -z "$sub" ]] && return 1
    if [[ -f "$target" ]]; then
        bash "$target" "$sub"
    else
        bash "${BASH_SOURCE[0]:-$0}" "$sub"
    fi
}

# 主菜单 5：更新脚本 / 仅重渲染 / 完整重装。
# 三件事必须分开：只换脚本不等于重装；重装也不能拿来代替换脚本。
menu_script_upgrade() {
    local opt=""
    echo -e "${GRAY}----------------------------------------------------${PLAIN}"
    echo -e " 1. 更新脚本（按最新 SHA 拉取；可选立即重渲染）"
    echo -e " 2. 仅重渲染配置与订阅（不联网、不走安装向导）"
    echo -e " 3. 完整重装向导（默认沿用凭据）"
    echo -e " 0. 返回"
    echo -e "${GRAY}----------------------------------------------------${PLAIN}"
    read -r -p "请输入选项 [0-3]: " opt || opt="0"
    local _ran=0
    case "$opt" in
        1) update_script_only || true; _ran=1 ;;
        2) _simbo_run_disk regen || true; _ran=1 ;;
        3)
            local yn=""
            ask "完整重装会重走协议集合/端口/证书/站点翻转，默认沿用凭据。继续？(y/N): " yn
            if [[ "$yn" == "y" || "$yn" == "Y" ]]; then
                _simbo_run_disk install || true
            else
                echo -e "${GRAY}已取消。${PLAIN}"
            fi
            _ran=1
            ;;
        0|"") return 0 ;;
        *) echo -e "${YELLOW}无效选项${PLAIN}" ;;
    esac
    # 主菜单下一轮会 clear，比对结果和备份路径必须停住给用户看。
    # 只在交互终端暂停：非 TTY（管道执行、simbo regen）不阻塞、不吃后续输入。
    if [[ $_ran -eq 1 && -t 0 ]]; then
        read -r -p "按回车键返回..." _ || true
    fi
}

# 只换脚本：按不可变 SHA 拉取 → 备份旧脚本 → 覆盖 → 询问是否用新进程重渲染
update_script_only() {
    local share_dir="/usr/local/share/simple-box"
    local target="${share_dir}/simple-box.sh"
    local latest
    latest=$(mktemp /tmp/simple-box.latest.XXXXXX)
    TMP_CLEANUP+=("$latest")

    echo -e "正在检查仓库最新脚本..."
    if ! fetch_latest_script "$latest"; then
        rm -f "$latest"
        echo -e "${RED}获取最新脚本失败，已中止，没有动任何配置。${PLAIN}"
        echo -e "${YELLOW}拉取失败不会改动任何配置；可重试，或手工覆盖 ${target}。${PLAIN}"
        echo -e "${GRAY}（重装默认沿用凭据，但它会重走安装期步骤，不能拿来代替换脚本）${PLAIN}"
        return 1
    fi
    local ver="${FETCHED_SCRIPT_SHA:0:7}"

    if [[ -f "$target" ]] && cmp -s "$latest" "$target"; then
        rm -f "$latest"
        echo -e "${GREEN}当前已是最新脚本${ver:+（${ver}）}，无需更换。${PLAIN}"
        local yn=""
        ask "是否仅重渲染配置与订阅？(y/N): " yn
        if [[ "$yn" == "y" || "$yn" == "Y" ]]; then
            _simbo_run_disk regen
        fi
        return 0
    fi

    mkdir -p "$share_dir"
    local backup="${target}.bak.$(date +%Y%m%d-%H%M%S)"
    if [[ -f "$target" ]]; then
        cp -f "$target" "$backup" 2>/dev/null || true
        chmod 755 "$backup" 2>/dev/null || true
    fi
    # 脚本备份也只留最近 5 份，避免升级多次后堆满目录
    ls -1dt "${target}".bak.* 2>/dev/null | tail -n +6 | xargs -r rm -f
    if ! install -m 755 "$latest" "$target" 2>/dev/null && ! cp -f "$latest" "$target"; then
        rm -f "$latest"
        echo -e "${RED}脚本更新失败（磁盘只读？），已中止，没有动任何配置。${PLAIN}"
        return 1
    fi
    chmod 755 "$target" 2>/dev/null || true
    rm -f "$latest"
    ln -sf "$target" /usr/local/bin/simbo

    echo -e "${GREEN}脚本已更新${ver:+到 ${ver}}。${PLAIN}"
    if [[ -f "$backup" ]]; then
        echo -e "${GRAY}旧脚本备份: ${backup}${PLAIN}"
    fi
    echo -e "${YELLOW}新脚本的渲染逻辑要重渲染后才生效。${PLAIN}"
    local yn=""
    ask "是否立即用新脚本重渲染配置与订阅？(Y/n): " yn
    if [[ "$yn" == "n" || "$yn" == "N" ]]; then
        echo -e "${GRAY}已跳过重渲染：脚本是新的，产物仍是旧版。可稍后选「2. 仅重渲染」。${PLAIN}"
        return 0
    fi
    # 必须新进程执行：当前进程内存里是旧脚本的 render_py，直接调用等于没换
    bash "$target" regen
}

# 仅重渲染：备份四份产物 → 重渲染 → 比对 md5。
# 只报告哪些文件变了与备份路径，不打印内容或 diff——产物里有私钥、密码和订阅 token。
regen_config() {
    if [[ ! -f "$ENV_FILE" ]]; then
        echo -e "${RED}未找到 ${ENV_FILE}，这台机器还没安装 Simple-Box。${PLAIN}"
        return 1
    fi
    load_env || { echo -e "${RED}读取 ${ENV_FILE} 失败。${PLAIN}"; return 1; }
    sync_env_locals

    local backup_dir="${CONF_DIR}/backup/regen-$(date +%Y%m%d-%H%M%S)"
    mkdir -p "$backup_dir" || { echo -e "${RED}无法创建备份目录 ${backup_dir}${PLAIN}"; return 1; }
    chmod 700 "$backup_dir" 2>/dev/null || true

    local -a files=("$CONF_FILE")
    local -a names=("config.json")
    local f
    for f in config.yaml provider.yaml links.txt; do
        if [[ -f "$WEB_DIR/$SUB_TOKEN/$f" ]]; then
            files+=("$WEB_DIR/$SUB_TOKEN/$f")
            names+=("web/<token>/$f")
        fi
    done

    local i
    for i in "${!files[@]}"; do
        if [[ -f "${files[$i]}" ]]; then
            cp -f "${files[$i]}" "$backup_dir/$(basename "${files[$i]}")" 2>/dev/null || true
            chmod 600 "$backup_dir/$(basename "${files[$i]}")" 2>/dev/null || true
        fi
    done

    local -a before=()
    for i in "${!files[@]}"; do
        before[$i]=$(md5sum "${files[$i]}" 2>/dev/null | cut -d' ' -f1) || true
    done

    echo -e "正在重渲染配置与订阅..."
    if ! render_set; then
        echo -e "${RED}写入 config.json 失败，未改动运行态。${PLAIN}"
        return 1
    fi
    if ! render_and_reload; then
        echo -e "${RED}应用失败（配置已落盘，服务可能仍是旧的）。备份: ${backup_dir}${PLAIN}"
        return 1
    fi

    echo -e "${GREEN}重渲染完成。${PLAIN}"
    local changed=0 after
    for i in "${!files[@]}"; do
        after=$(md5sum "${files[$i]}" 2>/dev/null | cut -d' ' -f1) || true
        if [[ "${before[$i]}" == "$after" ]]; then
            echo -e "  ${names[$i]}  未变"
        else
            echo -e "  ${YELLOW}${names[$i]}  已变  ${before[$i]:0:8} → ${after:0:8}${PLAIN}"
            changed=$((changed+1))
        fi
    done
    if [[ $changed -eq 0 ]]; then
        echo -e "${GREEN}四份产物逐字节不变。${PLAIN}"
    else
        echo -e "${YELLOW}${changed} 份产物发生变化；完整内容只在备份里，未打印。${PLAIN}"
    fi
    echo -e "${GRAY}备份: ${backup_dir}（700，含凭据，勿外传）${PLAIN}"

    # 只保留最近 5 份 regen 备份
    ls -1dt "${CONF_DIR}/backup"/regen-* 2>/dev/null | tail -n +6 | while read -r old; do
        rm -rf "$old"
    done
    return 0
}

# 兼容旧入口名（回归按函数名定位）
reinstall_with_latest() { menu_script_upgrade; }

# 部署与配置主函数
# 集中生成 sing-box 服务端配置文件
# ---------------------------------------------------------------- 渲染层
# config.json 与三份订阅产物全部由内嵌 render.py 从 env.conf 派生：Bash 只写状态，
# 不再拼 JSON / YAML。Python 走 stdin 执行，不落盘、不需要版本号/拷贝同步。
render_py() {
    python3 - "$@" <<'RENDER_PY_EOF'
#!/usr/bin/env python3
"""Simple-Box 渲染器：从 env.conf 一次产出 config.json 与三份订阅产物。

env.conf 是唯一事实来源；本文件不写 env、不碰 systemd，只做「状态 → 产物」的纯派生。

用法：
  render.py --env <env.conf> --config <config.json> [--web <web 目录>] [--template <tpl>]
            [--dry-run]

--web 给了才产出 config.yaml / provider.yaml / links.txt（需要 SUB_TOKEN、WEB_DIR）。
"""
import argparse
import json
import os
import pathlib
import re
import sys

FIELDS = ("TYPE", "METHOD", "SERVER", "PORT", "PASS", "SNI", "SKIP_CERT", "LABEL", "VL_UUID", "HY_PW", "TCP_ONLY")
PROTO_LABEL = {"reality": "TCP", "hy2": "UDP"}
DEFAULT_CERT_DIR = "/etc/sing-box/cert"


class Env:
    def __init__(self, path):
        self.path = pathlib.Path(path)
        raw = self.path.read_text()
        pairs = re.findall(r'^([A-Z0-9_]+)="(.*)"$', raw, re.M)
        # 反转义 _env_dq 的四种转义；否则密码里的 " 和 $ 会带着反斜杠进配置
        self.kv = {k: re.sub(r'\\([\\"$`])', r'\1', v) for k, v in pairs}

    def get(self, key, default=""):
        return self.kv.get(key, default)

    def slot(self, n):
        """返回第 n 个槽的字段 dict；SERVER 为空视为未启用。"""
        d = {f: self.get(f"EXIT{n}_{f}") for f in FIELDS}
        return d

    def active_slots(self):
        out = []
        for n in range(1, int(self.get("EXIT_SLOTS_MAX", "5") or 5) + 1):
            s = self.slot(n)
            if (s["SERVER"] and s["PORT"].isdigit()
                    and s["TYPE"].lower() not in ("none", "off", "disabled")):
                out.append((n, s))
        return out

    def protocols(self):
        return [p for p in (self.get("PROTO_SET") or "reality hy2").split() if p]


def slot_tag(n, kind):
    return f"exit-{kind}" if n == 1 else f"exit{n}-{kind}"


def slot_type(slot):
    """出口协议：hy2（默认）或 ss2022；ss/shadowsocks 为历史别名。"""
    t = (slot.get("TYPE") or "hy2").strip().lower()
    return "ss2022" if t in ("ss", "ss2022", "shadowsocks") else "hy2"


def build_config(env, cert_dir=DEFAULT_CERT_DIR):
    """生成与历史实现逐字节等价的 config.json 结构。"""
    vl_port = env.get("VL_PORT")
    hy_port = env.get("HY_PORT")
    handshake_host = env.get("VL_HANDSHAKE_HOST") or env.get("VL_SNI")
    handshake_port = int(env.get("VL_HANDSHAKE_PORT") or 443)
    provs = env.protocols()

    inbounds = []
    if "reality" in provs and vl_port:
        users = [{"uuid": env.get("VL_UUID"), "flow": "xtls-rprx-vision"}]
        for n, s in env.active_slots():
            if s["VL_UUID"]:
                users.append({"name": f"exit{n}", "uuid": s["VL_UUID"], "flow": "xtls-rprx-vision"})
        hs = {"server": handshake_host, "server_port": handshake_port}
        inbounds.append({
            "type": "vless", "tag": "vless-reality-in", "listen": "0.0.0.0",
            "listen_port": int(vl_port), "users": users,
            "tls": {"enabled": True, "server_name": env.get("VL_SNI"),
                    "reality": {"enabled": True, "handshake": hs,
                                "private_key": env.get("VL_PRIVKEY"),
                                "short_id": [env.get("VL_SHORTID")]}},
        })
    if "hy2" in provs and hy_port:
        users = [{"password": env.get("HY_PASS")}]
        for n, s in env.active_slots():
            if slot_type(s) == "hy2" and s["HY_PW"] and s.get("TCP_ONLY") != "true":
                users.append({"name": f"exit{n}", "password": s["HY_PW"]})
        inbounds.append({
            "type": "hysteria2", "tag": "hy2-in", "listen": env.get("HY_LISTEN") or "0.0.0.0",
            "listen_port": int(hy_port), "users": users,
            "tls": {"enabled": True,
                    "certificate_path": f"{cert_dir}/fullchain.cer",
                    "key_path": f"{cert_dir}/private.key"},
        })

    outbounds = [{"type": "direct", "tag": "direct"}]
    rules = []
    for n, s in env.active_slots():
        tag = slot_tag(n, "out")
        if slot_type(s) == "ss2022":
            method = s.get("METHOD") or "2022-blake3-aes-128-gcm"
            if method != "2022-blake3-aes-128-gcm":
                raise SystemExit(f"EXIT{n}_METHOD 不支持: {method!r}")
            outbounds.append({
                "type": "shadowsocks", "tag": tag,
                "server": s["SERVER"], "server_port": int(s["PORT"]),
                "method": method, "password": s["PASS"],
            })
        else:
            outbounds.append({
                "type": "hysteria2", "tag": tag,
                "server": s["SERVER"], "server_port": int(s["PORT"]),
                "password": s["PASS"],
                "tls": {"enabled": True, "server_name": s["SNI"] or s["SERVER"],
                        "insecure": s["SKIP_CERT"] == "true" or is_ip(s["SNI"] or s["SERVER"])},
            })
        rules.append({"auth_user": [f"exit{n}"], "outbound": tag})

    # 出站地址族策略（可选）：只作用于 direct 出站，不影响 exit<n>-out 拨号。
    # 空值时一个字段都不产生，保持与历史实现逐字节等价（黄金夹具契约）。
    strategy = (env.get("OUTBOUND_STRATEGY") or "").strip()
    if strategy not in ("", "prefer_ipv4", "prefer_ipv6", "ipv4_only"):
        raise SystemExit(f"OUTBOUND_STRATEGY 取值非法: {strategy!r}")
    if strategy:
        outbounds[0]["domain_resolver"] = {"server": "local", "strategy": strategy}

    route = {"rules": rules, "final": "direct"}
    if strategy:
        # 1.14 起 outbound 用域名地址时依赖 domain_resolver / default_domain_resolver。
        # 一旦注入 dns.servers，entry 机的 exit<n>-out 就必须显式给出默认解析器；
        # 这里指向不带 strategy 的 local，出口拨号行为不变，只有 direct 走策略。
        route["default_domain_resolver"] = "local"

    cfg = {"log": {"disabled": False, "level": "warn", "timestamp": True},
           "inbounds": inbounds, "outbounds": outbounds, "route": route}
    if strategy:
        cfg["dns"] = {"servers": [{"type": "local", "tag": "local"}]}
    return cfg


def is_ip(s):
    if not re.match(r"^[0-9]{1,3}(\.[0-9]{1,3}){3}$", s or ""):
        return False
    return all(int(o) <= 255 for o in s.split("."))


ENTRY_LABEL_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]*$")
ENTRY_HOST_RE = re.compile(
    r"^[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?"
    r"(?:\.[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?)*$")


def valid_entry_host(h):
    """与 bash 的 valid_host_or_ip 同口径：IPv4 形状按 is_ipv4（八位组 <=255），否则主机名。"""
    if re.match(r"^([0-9]{1,3}\.){3}[0-9]{1,3}$", h or ""):
        return is_ip(h)
    return bool(ENTRY_HOST_RE.match(h or ""))


def parse_entries(env):
    """SUB_ENTRIES：空格分隔的 LABEL=host[:port]，显式列出多条入口。

    空值 → 沿用单入口（CONNECT_HOST + 协议端口），产物与历史逐字节一致。
    非空 → 每个条目 × 每个协议出一条 base 节点（名字 <prefix>-<PROTO_LABEL>-<LABEL>），
    条目给了端口就用它，否则用该协议端口；槽位节点不受影响。
    """
    raw = (env.get("SUB_ENTRIES") or "").strip()
    out, seen = [], set()
    for tok in raw.split():
        if "=" not in tok:
            raise SystemExit(f"SUB_ENTRIES 条目格式非法: {tok!r}（应为 LABEL=host[:port]）")
        label, addr = tok.split("=", 1)
        if not ENTRY_LABEL_RE.match(label):
            raise SystemExit(f"SUB_ENTRIES 标签非法: {label!r}")
        if label in seen:
            raise SystemExit(f"SUB_ENTRIES 标签重复: {label!r}")
        host, port = addr, None
        if ":" in addr:
            host, _, ps = addr.rpartition(":")
            if not ps.isdigit() or not (1 <= int(ps) <= 65535):
                raise SystemExit(f"SUB_ENTRIES 端口非法: {tok!r}")
            port = int(ps)
        if not valid_entry_host(host):
            raise SystemExit(f"SUB_ENTRIES 地址非法: {tok!r}")
        seen.add(label)
        out.append((label, host, port))
    return out


def proxy_block(env, proto, name, port, slot=None, server=None):
    srv = server or env.get("CONNECT_HOST") or env.get("SERVER_IP")
    if proto == "reality":
        uuid = slot["VL_UUID"] if slot else env.get("VL_UUID")
        return (f'  - name: "{name}"\n'
                f"    type: vless\n"
                f"    server: {srv}\n"
                f"    port: {port}\n"
                f"    uuid: {uuid}\n"
                f"    network: tcp\n"
                f"    tls: true\n"
                f"    udp: true\n"
                f"    flow: xtls-rprx-vision\n"
                f"    servername: {env.get('VL_SNI')}\n"
                f"    reality-opts:\n"
                f"      public-key: {env.get('VL_PUBKEY')}\n"
                f"      short-id: {env.get('VL_SHORTID')}\n"
                f"    client-fingerprint: chrome\n")
    pw = slot["HY_PW"] if slot else env.get("HY_PASS")
    skip = "false" if env.get("CERT_MODE") == "domain" else "true"
    return (f'  - name: "{name}"\n'
            f"    type: hysteria2\n"
            f"    server: {srv}\n"
            f"    port: {port}\n"
            f'    password: {json.dumps(pw, ensure_ascii=False)}\n'
            f"    sni: {env.get('HY_DOMAIN') or srv}\n"
            f"    skip-cert-verify: {skip}\n")


def link_line(env, proto, name, port, slot=None, server=None):
    srv = server or env.get("CONNECT_HOST") or env.get("SERVER_IP")
    if proto == "reality":
        uuid = slot["VL_UUID"] if slot else env.get("VL_UUID")
        fp = env.get("LINK_FP") or "chrome"
        fp_key = "fingerprint" if env.get("LINK_FP") else "fp"
        return ("vless://%s@%s:%s?security=reality&encryption=none&pbk=%s&headerType=none&%s=%s"
                "&type=tcp&flow=xtls-rprx-vision&sni=%s&sid=%s#%s"
                % (uuid, srv, port, env.get("VL_PUBKEY"), fp_key, fp, env.get("VL_SNI"), env.get("VL_SHORTID"), name))
    pw = slot["HY_PW"] if slot else env.get("HY_PASS")
    ins = "1" if (env.get("CERT_MODE") != "domain" or is_ip(env.get("HY_DOMAIN") or srv)) else "0"
    return "hy2://%s@%s:%s/?sni=%s&insecure=%s#%s" % (
        pw, srv, port, env.get("HY_DOMAIN") or srv, ins, name)


def node_port(env, proto):
    return env.get("VL_PORT") if proto == "reality" else env.get("HY_PORT")


def slot_protos(env, slot):
    ps = [p for p in env.protocols() if node_port(env, p)]
    # SS-2022 出站只承载 TCP；入口只暴露 Reality 用户，不再给 Hy2 分配凭据。
    if slot_type(slot) == "ss2022" or slot.get("TCP_ONLY") == "true":
        ps = [p for p in ps if p == "reality"]
    return ps


def render_subscriptions(env, web_root, template_path):
    token = env.get("SUB_TOKEN")
    prefix = env.get("NODE_PREFIX")
    provs = [p for p in env.protocols() if node_port(env, p)]
    slots = env.active_slots()
    entries = parse_entries(env)
    # base 节点：SUB_ENTRIES 为空 → 单入口（历史行为）；非空 → 每条目 × 每协议一条
    if entries:
        base_nodes = [(p, f"{prefix}-{PROTO_LABEL[p]}-{label}",
                       eport if eport else node_port(env, p), host)
                      for p in provs for (label, host, eport) in entries]
    else:
        base_nodes = [(p, f"{prefix}-{PROTO_LABEL[p]}", node_port(env, p), None) for p in provs]
    outdir = pathlib.Path(web_root) / token
    outdir.mkdir(parents=True, exist_ok=True)

    # provider.yaml
    prov_lines = ["proxies:\n"]
    for p, name, port, esrv in base_nodes:
        prov_lines.append(proxy_block(env, p, name, port, server=esrv))
    for n, s in slots:
        for p in slot_protos(env, s):
            prov_lines.append(proxy_block(env, p, f"{prefix}-{PROTO_LABEL[p]}-{s['LABEL']}", node_port(env, p), s))
    provider = "".join(prov_lines)
    _write(outdir / "provider.yaml", tidy_proxies(provider))

    # links.txt
    links = []
    for p, name, port, esrv in base_nodes:
        links.append(link_line(env, p, name, port, server=esrv))
    for n, s in slots:
        for p in slot_protos(env, s):
            links.append(link_line(env, p, f"{prefix}-{PROTO_LABEL[p]}-{s['LABEL']}", node_port(env, p), s))
    _write(outdir / "links.txt", "\n\n".join(links) + "\n")

    # config.yaml
    tpl = pathlib.Path(template_path).read_text() if pathlib.Path(template_path).exists() else "mixed-port: 7890\nmode: rule\nrules:\n"
    srv = env.get("CONNECT_HOST") or env.get("SERVER_IP")
    # 入口地址全部走 DIRECT，避免客户端把入口自己再塞进代理。
    # CONNECT_HOST 始终保留：槽位节点仍连它（SUB_ENTRIES 只替换 base 节点）。
    rule_hosts = []
    if srv:
        rule_hosts.append(srv)
    for _, _, _, eh in base_nodes:
        if eh and eh not in rule_hosts:
            rule_hosts.append(eh)
    if not rule_hosts:
        rule_hosts = [srv]
    rule_lines = []
    for hh in rule_hosts:
        if is_ip(hh):
            rule_lines.append(f"  - IP-CIDR,{hh}/32,DIRECT,no-resolve")
        else:
            rule_lines.append(f"  - DOMAIN,{hh},DIRECT")
    for suffix in (env.get("DIRECT_SUFFIXES") or "").split():
        rule_lines.append(f"  - DOMAIN-SUFFIX,{suffix},DIRECT")
    body = insert_rules(tpl, rule_lines)
    body += "\n# ==================== Simple-Box 动态生成节点 ====================\nproxies:\n"
    for p, name, port, esrv in base_nodes:
        body += proxy_block(env, p, name, port, server=esrv)
    for n, s in slots:
        for p in slot_protos(env, s):
            body += proxy_block(env, p, f"{prefix}-{PROTO_LABEL[p]}-{s['LABEL']}", node_port(env, p), s)
    body += '\nproxy-groups:\n  - name: "📌节点选择"\n    type: select\n    proxies:\n'
    for p in provs:
        for bp, bname, _, _ in base_nodes:
            if bp == p:
                body += f'      - "{bname}"\n'
        for n, s in slots:
            # 与 proxies 段同一判据：ss2022 / TCP_ONLY 槽只出 Reality 节点，
            # 漏了会让 config.yaml 的 proxy-groups 引用不存在的节点（Mihomo 导入直接失败）。
            if p not in slot_protos(env, s):
                continue
            body += f'      - "{prefix}-{PROTO_LABEL[p]}-{s["LABEL"]}"\n'
    body += '      - "DIRECT"\n'
    _write(outdir / "config.yaml", tidy_proxies(body))


def _write(path, text):
    path.write_text(text)
    os.chmod(path, 0o644)


def insert_rules(tpl, rule_lines):
    lines = tpl.splitlines()
    out = []
    done = False
    for ln in lines:
        out.append(ln)
        if not done and re.match(r"^rules:\s*$", ln):
            out.extend(rule_lines)
            done = True
    if not done:
        out.append("rules:")
        out.extend(rule_lines)
    return "\n".join(out) + "\n"


def tidy_proxies(text):
    """与历史实现等价：proxies 段内去空行、每个节点前补一个空行。"""
    out, in_px, first = [], False, True
    for line in text.splitlines():
        if line.startswith("proxies:"):
            in_px = True; out.append(line); continue
        if in_px and re.match(r"^[A-Za-z_-]+:", line):
            in_px = False
            if out and out[-1].strip():
                out.append("")
        if in_px:
            if not line.strip():
                continue
            if line.startswith("  - name:"):
                if not first and out and out[-1].strip():
                    out.append("")
                first = False
            out.append(line)
        else:
            out.append(line)
    return "\n".join(out).rstrip("\n") + "\n"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--env", required=True)
    ap.add_argument("--config")
    ap.add_argument("--web")
    ap.add_argument("--template", default="/etc/sing-box/template.yaml")
    ap.add_argument("--cert-dir", default=DEFAULT_CERT_DIR)
    ap.add_argument("--dry-run", action="store_true")
    a = ap.parse_args()

    env = Env(a.env)
    cfg = build_config(env, a.cert_dir)
    text = json.dumps(cfg, ensure_ascii=False, indent=2)
    if a.dry_run:
        print(text)
    elif a.config:
        tmp = f"{a.config}.tmp.{os.getpid()}"
        with open(tmp, "w", encoding="utf-8") as fh:
            fh.write(text)
            fh.flush(); os.fsync(fh.fileno())
        os.chmod(tmp, os.stat(a.config).st_mode & 0o777 if os.path.exists(a.config) else 0o600)
        os.replace(tmp, a.config)
        print(f"config: {a.config}")
    if a.web:
        render_subscriptions(env, a.web, a.template)
        print(f"subscriptions: {a.web}")


if __name__ == "__main__":
    main()

RENDER_PY_EOF
}

# overlay_env KEY=VAL ...：把若干键覆盖到 env.conf 的临时副本，输出副本路径。
overlay_env() {
    local pairf out k v
    # 覆盖键值先过 _env_dq 转义，再交给 python 写文件：既不进 argv（/proc/<pid>/cmdline），
    # 也不会把 $(...) 这类内容原样落进 env.conf（下次 load_env 会执行）。
    pairf=$(mktemp "$(dirname "$CONF_FILE")/.env.pairs.XXXXXX") || return 1
    chmod 600 "$pairf" 2>/dev/null
    TMP_CLEANUP+=("$pairf")
    for v in "$@"; do
        printf '%s=%s\n' "${v%%=*}" "$(_env_dq "${v#*=}")"
    done > "$pairf" || { rm -f "$pairf"; return 1; }

    out=$(mktemp "$(dirname "$CONF_FILE")/.env.overlay.XXXXXX") || { rm -f "$pairf"; return 1; }
    chmod 600 "$out" 2>/dev/null
    TMP_CLEANUP+=("$out")
    python3 - "$ENV_FILE" "$out" "$pairf" <<'PY'
import pathlib, re, sys
src, out, pairf = sys.argv[1], sys.argv[2], sys.argv[3]
p = pathlib.Path(src)
txt = p.read_text() if p.exists() else ""
for line in pathlib.Path(pairf).read_text().splitlines():
    if not line.strip():
        continue
    k, v = line.split("=", 1)          # v 已由 _env_dq 转义，原样入文件
    new_line = f'{k}="{v}"'
    if any(l.startswith(k + "=") for l in txt.splitlines()):
        txt = re.sub(rf"^{re.escape(k)}=.*$", lambda m: new_line, txt, count=1, flags=re.M)
    else:
        txt = txt.rstrip("\n") + "\n" + new_line + "\n"
pathlib.Path(out).write_text(txt)
PY
    rm -f "$pairf"
    [[ -s "$out" ]] || return 1
    printf '%s' "$out"
}

# state_overlay_args：把内存里的全局状态铺成 KEY=VAL 列表（非空才覆盖 env 文件）。
state_overlay_args() {
    local v n f
    for v in PROTO_SET VL_PORT VL_SNI VL_UUID VL_PRIVKEY VL_PUBKEY VL_SHORTID \
             HY_PORT HY_PASS HY_DOMAIN CONNECT_HOST NODE_PREFIX SERVER_IP CERT_MODE \
             DIRECT_SUFFIXES SUB_TOKEN EXIT_SLOTS_MAX OUTBOUND_STRATEGY LINK_FP SUB_ENTRIES HY_LISTEN; do
        [[ -n "${!v+x}" ]] && printf '%s=%s\n' "$v" "${!v:-}"
    done
    for n in $(seq 1 "${EXIT_SLOTS_MAX:-5}"); do
        for f in TYPE METHOD SERVER PORT PASS SNI SKIP_CERT LABEL VL_UUID HY_PW TCP_ONLY; do
            v="EXIT${n}_${f}"
            [[ -n "${!v+x}" ]] && printf '%s=%s\n' "$v" "${!v:-}"
        done
    done
    # 443 翻转：VL_SNI 在本机 Caddy 里有站点块 → 回落 127.0.0.1:FLIP_PORT，
    # 否则直接用该域名（外部 SNI）。派生值不落 env。
    local hs="${VL_HANDSHAKE_HOST:-}" hsp="${VL_HANDSHAKE_PORT:-}"
    if [[ -z "$hs" && -n "${VL_SNI:-}" ]] && site_file_for "$VL_SNI" >/dev/null 2>&1; then
        hs="127.0.0.1"; hsp="${hsp:-$FLIP_PORT}"
    fi
    [[ -n "$hs" ]] && printf 'VL_HANDSHAKE_HOST=%s\nVL_HANDSHAKE_PORT=%s\n' "$hs" "${hsp:-443}"
}

# prepare_env [KEY=VAL ...]：产出「env + 内存状态 + 显式覆盖」的临时文件路径。
prepare_env() {
    local -a kv=()
    local line
    while IFS= read -r line; do [[ -n "$line" ]] && kv+=("$line"); done < <(state_overlay_args)
    overlay_env "${kv[@]}" "$@"
}

# ensure_template：订阅模板缺失时补齐。模板决定 TUN/DNS/Sniffer/分流，
# 缺了会让订阅退化成只有 mixed-port 的空壳（渲染器有兜底，但那是降级不是正常路径）。
ensure_template() {
    [[ -n "${TEMPLATE_FILE:-}" ]] || return 0
    [[ -f "$TEMPLATE_FILE" ]] && return 0
    mkdir -p "$(dirname "$TEMPLATE_FILE")" 2>/dev/null || true
    local script_dir=""
    if [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]]; then
        script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    fi
    if [[ -n "$script_dir" && -f "${script_dir}/template.yaml" ]]; then
        cp -f "${script_dir}/template.yaml" "$TEMPLATE_FILE" 2>/dev/null || true
    fi
    if [[ ! -f "$TEMPLATE_FILE" ]]; then
        curl -fsSL https://raw.githubusercontent.com/comegome/Simple-Box/main/template.yaml \
            -o "$TEMPLATE_FILE" 2>/dev/null || true
    fi
    [[ -f "$TEMPLATE_FILE" ]]
}

# render_env [KEY=VAL ...]：重建 config.json；RENDER_WEB 非空时连订阅一起。
render_env() {
    local ov; ov=$(prepare_env "$@") || return 1
    render_py --env "$ov" --config "$CONF_FILE" --template "$TEMPLATE_FILE" \
        --cert-dir "${CERT_DIR:-/etc/sing-box/cert}" ${RENDER_WEB:+--web "$RENDER_WEB"}
    local rc=$?
    rm -f "$ov"
    return $rc
}

write_singbox_config() {
    local vl_port="${1:-}" vl_sni="${2:-}" user_uuid="${3:-}" vl_privkey="${4:-}" vl_shortid="${5:-}"
    local hy_port="${6:-}" hy_password="${7:-}"
    # 第 8/9 个参数给「443 翻转」用：回落目标（默认自身域名 + 443）
    local vl_hs="${8:-$vl_sni}" vl_hs_port="${9:-443}"

    render_env \
        "VL_PORT=$vl_port" "VL_SNI=$vl_sni" "VL_UUID=$user_uuid" \
        "VL_PRIVKEY=$vl_privkey" "VL_SHORTID=$vl_shortid" \
        "HY_PORT=$hy_port" "HY_PASS=$hy_password" \
        "VL_HANDSHAKE_HOST=$vl_hs" "VL_HANDSHAKE_PORT=$vl_hs_port"
}

set_env_scene() {
    node_prefix="${1:-${NODE_PREFIX:-}}"
    connect_host="${CONNECT_HOST:-$SERVER_IP}"
    server_ip="$connect_host"
    vl_port="$VL_PORT"
    vl_sni="$VL_SNI"
    user_uuid="$VL_UUID"
    vl_privkey="${VL_PRIVKEY:-}"
    vl_pubkey="$VL_PUBKEY"
    vl_shortid="$VL_SHORTID"
    hy_domain="${HY_DOMAIN:-}"
    target_host="${TARGET_HOST:-$server_ip}"
    hy_port="${HY_PORT:-8443}"
    hy_password="${HY_PASS:-}"
    sub_port="${SUB_PORT:-8444}"
    sub_token="$SUB_TOKEN"
    CERT_MODE="${CERT_MODE:-selfsigned}"
}

write_env_config() {
    # 连接地址只有一处来源：没显式给就退回 server_ip，避免各调用点各写一遍
    local connect_host="${connect_host:-${server_ip:-}}"
    # 关键字段必须非空：这些值由调用方在函数内用 local 搬运，漏搬一行就会静默
    # 写入空串（曾导致 NODE_PREFIX="" 让节点名变成 "-TCP"）。
    # 这里显式拦住，宁可报错也不写坏配置。
    local missing_keys="" v
    for v in node_prefix connect_host server_ip vl_port vl_sni user_uuid vl_privkey vl_pubkey \
             vl_shortid hy_port hy_password sub_port sub_token; do
        [[ -z "${!v:-}" ]] && missing_keys="${missing_keys} ${v}"
    done
    if [[ -n "$missing_keys" ]]; then
        echo -e "${RED}内部错误: 环境变量缺失 (${missing_keys# })，已中止写入 ${ENV_FILE}。${PLAIN}" >&2
        return 1
    fi

    # 协议集合是安装期常量：只允许 PROTOCOLS 的非空子集，写库前统一成规范顺序
    local _canon
    _canon=$(proto_set_canon "${PROTO_SET:-reality hy2}") || {
        echo -e "${RED}内部错误: PROTO_SET 取值非法 (${PROTO_SET:-空})，已中止写入 ${ENV_FILE}。${PLAIN}" >&2
        return 1
    }
    PROTO_SET="$_canon"

    # 槽位桥接断言：写了落点就必须有完整参数，否则配置里会出现连向空地址的出口
    local _n _f _v
    for ((_n = 1; _n <= EXIT_SLOTS_MAX; _n++)); do
        _v="EXIT${_n}_SERVER";   local _srv="${!_v:-}"
        [[ -n "$_srv" ]] || continue
        for _f in SERVER PORT PASS; do
            _v="EXIT${_n}_${_f}"
            if [[ -z "${!_v:-}" ]]; then
                echo -e "${RED}内部错误: ${_v} 为空，槽 ${_n} 参数不完整，已中止写入 ${ENV_FILE}。${PLAIN}" >&2
                return 1
            fi
        done
    done

    # 600：env.conf 含 Reality 私钥、Hy2 密码、订阅 Token，不能给其它本地用户读
    # DIRECT_SUFFIXES 是部署方的私有配置（自有域名直连），重写时必须保留：
    # 优先用内存中的值，否则从旧文件里捞回来，避免菜单改配置时被清空。
    local direct_suffixes="${DIRECT_SUFFIXES:-}"
    # 同 OUTBOUND_STRATEGY：unset 才从旧文件捞回，显式空串（菜单输入 - 清空）必须生效
    if [[ -z "${DIRECT_SUFFIXES+x}" && -f "$ENV_FILE" ]]; then
        direct_suffixes=$(grep -oP '^DIRECT_SUFFIXES="\K[^"]*' "$ENV_FILE" 2>/dev/null || true)
    fi
    # 出站地址族策略：部署方可选配置，重写时必须保留（同 DIRECT_SUFFIXES）。
    # 取值白名单写在这里：非法值会让 sing-box 1.14 直接 FATAL 起不来，
    # 所以在写库前拦住，宁可报错也不落盘。
    local outbound_strategy="${OUTBOUND_STRATEGY:-}"
    # 用 +x 区分「未定义」与「显式空串」：菜单选「默认」会把变量设成 ""，
    # 那种情况必须覆盖清空，而不是从旧文件捞回旧值。
    if [[ -z "${OUTBOUND_STRATEGY+x}" && -f "$ENV_FILE" ]]; then
        outbound_strategy=$(grep -oP '^OUTBOUND_STRATEGY="\K[^"]*' "$ENV_FILE" 2>/dev/null || true)
    fi
    case "$outbound_strategy" in
        ""|prefer_ipv4|prefer_ipv6|ipv4_only) ;;
        *)
            echo -e "${RED}内部错误: OUTBOUND_STRATEGY 取值非法 (${outbound_strategy})，已中止写入 ${ENV_FILE}。${PLAIN}" >&2
            return 1
            ;;
    esac
    OUTBOUND_STRATEGY="$outbound_strategy"
    # Shadowrocket links.txt 的指纹覆盖：空值保持默认 fp=chrome；非空时写 fingerprint=<值>。
    local link_fp="${LINK_FP:-}"
    if [[ -z "${LINK_FP+x}" && -f "$ENV_FILE" ]]; then
        link_fp=$(grep -oP '^LINK_FP="\K[^"]*' "$ENV_FILE" 2>/dev/null || true)
    fi
    if [[ -n "$link_fp" && ! "$link_fp" =~ ^[A-Za-z0-9_.-]+$ ]]; then
        echo -e "${RED}内部错误: LINK_FP 取值非法 (${link_fp})，已中止写入 ${ENV_FILE}。${PLAIN}" >&2
        return 1
    fi
    LINK_FP="$link_fp"
    # Hy2 入站监听地址：默认 0.0.0.0；需要 IPv6 双栈时设为 ::（部署方配置，重写时保留）
    local hy_listen="${HY_LISTEN:-}"
    if [[ -z "${HY_LISTEN+x}" && -f "$ENV_FILE" ]]; then
        hy_listen=$(grep -oP '^HY_LISTEN="\K[^"]*' "$ENV_FILE" 2>/dev/null || true)
    fi
    case "$hy_listen" in
        ""|0.0.0.0|::) ;;
        *)
            echo -e "${RED}内部错误: HY_LISTEN 取值非法 (${hy_listen})，已中止写入 ${ENV_FILE}。${PLAIN}" >&2
            return 1
            ;;
    esac
    HY_LISTEN="$hy_listen"
    # 多入口节点（SUB_ENTRIES）：可选配置，重写 env 时必须保留；非法值写库前拒绝。
    local sub_entries="${SUB_ENTRIES:-}"
    if [[ -z "${SUB_ENTRIES+x}" && -f "$ENV_FILE" ]]; then
        sub_entries=$(grep -oP '^SUB_ENTRIES="\K[^"]*' "$ENV_FILE" 2>/dev/null || true)
    fi
    if ! validate_sub_entries "$sub_entries"; then
        echo -e "${RED}内部错误: SUB_ENTRIES 取值非法 (${sub_entries})，已中止写入 ${ENV_FILE}。${PLAIN}" >&2
        return 1
    fi
    SUB_ENTRIES="$sub_entries"
    # 所有槽统一写 EXIT<n>_*，由循环统一写出，加槽位只需要改 EXIT_SLOTS_MAX。
    local _env_tmp
    _env_tmp=$(mktemp "${ENV_FILE}.tmp.XXXXXX") || {
        echo -e "${RED}内部错误: 无法创建 ${ENV_FILE} 的临时文件，已中止。${PLAIN}" >&2
        return 1
    }
    TMP_CLEANUP+=("$_env_tmp")
    # 先写临时文件再 mv：中途被打断时旧 env 完整保留，不会留下半截配置。
    ( umask 077; cat > "$_env_tmp" <<EOF
NODE_PREFIX="$(_env_dq "${node_prefix}")"
SERVER_IP="$(_env_dq "${server_ip}")"
VL_PORT="$(_env_dq "${vl_port}")"
VL_SNI="$(_env_dq "${vl_sni}")"
VL_UUID="$(_env_dq "${user_uuid}")"
VL_PRIVKEY="$(_env_dq "${vl_privkey}")"
VL_PUBKEY="$(_env_dq "${vl_pubkey}")"
VL_SHORTID="$(_env_dq "${vl_shortid}")"
HY_DOMAIN="$(_env_dq "${hy_domain}")"
CONNECT_HOST="$(_env_dq "${connect_host:-$server_ip}")"
TARGET_HOST="$(_env_dq "${target_host}")"
HY_PORT="$(_env_dq "${hy_port}")"
HY_LISTEN="$(_env_dq "${hy_listen}")"
HY_PASS="$(_env_dq "${hy_password}")"
SUB_PORT="$(_env_dq "${sub_port}")"
SUB_TOKEN="$(_env_dq "${sub_token}")"
CERT_MODE="$(_env_dq "${CERT_MODE:-selfsigned}")"
PROTO_SET="$(_env_dq "${PROTO_SET}")"
DIRECT_SUFFIXES="$(_env_dq "${direct_suffixes}")"
OUTBOUND_STRATEGY="$(_env_dq "${outbound_strategy}")"
LINK_FP="$(_env_dq "${link_fp}")"
SUB_ENTRIES="$(_env_dq "${sub_entries}")"
EOF
        for ((_n = 1; _n <= EXIT_SLOTS_MAX; _n++)); do
            for _f in TYPE METHOD SERVER PORT PASS SNI SKIP_CERT LABEL VL_UUID HY_PW TCP_ONLY; do
                _v="EXIT${_n}_${_f}"
                printf 'EXIT%d_%s="%s"\n' "$_n" "$_f" "$(_env_dq "${!_v:-}")" >> "$_env_tmp"
            done
        done
    ) || { rm -f "$_env_tmp"; return 1; }
    chmod 600 "$_env_tmp" 2>/dev/null || true
    if ! mv -f "$_env_tmp" "$ENV_FILE"; then
        rm -f "$_env_tmp"
        echo -e "${RED}内部错误: 写入 ${ENV_FILE} 失败，原文件未改动。${PLAIN}" >&2
        return 1
    fi
    ENV_LOADED=""

}

# 校验 sing-box 配置、重启并全量刷新客户端文件与 Caddy 订阅。
# 这是唯一会改配置/重启服务/重建订阅的写路径，两个实例同时进来会互相覆盖
# （结果取决于谁最后 restart），所以在这里串行化。锁只包这一段：菜单本身不取锁。
render_and_reload() {
    local _fd
    if ! exec {_fd}>"$SIMBO_LOCK"; then
        echo -e "${RED}无法创建锁文件 ${SIMBO_LOCK}，本次未执行。${PLAIN}"
        return 1
    fi
    if ! flock -w 5 "$_fd"; then
        exec {_fd}>&-
        echo -e "${RED}另一个 simbo 实例正在写配置（等待 5 秒未拿到锁），本次未执行。${PLAIN}"
        return 1
    fi
    local _rc=0
    _render_and_reload || _rc=$?
    flock -u "$_fd"
    exec {_fd}>&-
    return "$_rc"
}

_render_and_reload() {
    if [[ ! -x /usr/local/bin/sing-box ]]; then
        echo -e "${RED}未找到 sing-box 内核，无法应用配置。${PLAIN}"
        return 1
    fi

    # 出口字段是运行时派生的：漏 sync 会让 apply_exit_config 认为槽位为空，
    # 中转单元与 2053/2054 静默消失（本仓库发生过两次）。
    sync_env_locals

    # 不做配置回滚：调用方已经用 write_singbox_config 把新配置 mv 到正式位置，
    # 此处再备份只会备份到「刚写入的新配置」，回滚等于把坏配置复制回自己。
    # 与其保留一个假的保护，不如直接失败并要求重装（重装会用同一份输入重建）。
    # 调用方是 `_render_and_reload || _rc=$?`，处于 || 左侧时 set -e 整体失效，
    # 所以每一步都必须显式接返回值，否则 fail-closed 会被吞掉继续重启服务。
    apply_exit_config || return 1

    if ! /usr/local/bin/sing-box check -c "$CONF_FILE" >/dev/null 2>&1; then
        echo -e "${RED}sing-box 配置校验失败，服务未启动。${PLAIN}"
        /usr/local/bin/sing-box check -c "$CONF_FILE" 2>&1 | tail -3 || true
        echo -e "${YELLOW}请重新运行本脚本并选择「脚本升级 / 重装」重建配置。${PLAIN}"
        return 1
    fi

    if systemctl is-active --quiet sing-box 2>/dev/null; then
        systemctl restart sing-box 2>/dev/null || { echo -e "${RED}sing-box 重启失败，请查看: journalctl -u sing-box -n 30${PLAIN}"; return 1; }
    else
        systemctl start sing-box 2>/dev/null || { echo -e "${RED}sing-box 启动失败，请查看: journalctl -u sing-box -n 30${PLAIN}"; return 1; }
    fi
    sleep 1
    if ! systemctl is-active --quiet sing-box 2>/dev/null; then
        echo -e "${RED}sing-box 未能进入运行状态，请查看: journalctl -u sing-box -n 30${PLAIN}"
        return 1
    fi

    regen_subscription || return 1

    # setup_caddy_subscription 末尾已经 reload 过一次 Caddy，这里不再重复调用，
    # 只补一次监听校验（热重载后端口偶尔要几百毫秒才起来）。
    setup_caddy_subscription "$target_host" "$sub_token" "$sub_port" "$CERT_MODE"
    verify_caddy_listening "$sub_port" || true
}

# 公网 IPv4 探测：必须校验格式，别把代理/劫持返回的字符串当 IP 写进配置
# （曾出现 icanhazip 返回 "public-ip-xxxx" 被当成 IP，导致订阅里 server 不可解析）
detect_public_ip() {
    local ip u
    for u in https://api.ipify.org https://icanhazip.com https://ifconfig.me/ip; do
        ip=$(curl -s4m5 "$u" 2>/dev/null | tr -d '[:space:]')
        [[ "$ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || continue
        [[ "$ip" =~ ^(10\.|127\.|169\.254\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.) ]] && continue
        printf '%s\n' "$ip"; return 0
    done
    return 1
}

# 安装向导第一问：装哪些协议。结果写进 PROTO_SET（安装期常量）。
# 重装时默认沿用 env 里现有集合；stdin 关闭时返回 1，由调用方中止安装。
# 逐协议勾选：加第 3/4 个协议时不用碰这里，只要 PROTOCOLS 里有它
ask_proto_set() {
    local p ans sel="" cur="${PROTO_SET:-}"
    echo -e "${GRAY} 集合装完即固定：以后要增删协议只能重跑安装，客户端需重取订阅${PLAIN}"
    for p in $PROTOCOLS; do
        local def="n" hint="Y/n"
        if [[ -n "$cur" ]]; then
            [[ " $cur " == *" $p "* ]] && def="y"
        else
            def="y"                      # 全新安装：默认全选
        fi
        [[ "$def" == "y" ]] || hint="y/N"
        ask "启用 $(proto_human "$p")？[${hint}]: " ans
        [[ "${ASK_EOF:-0}" == "1" ]] && return 1
        ans=$(trim_string "$ans"); ans="${ans:-$def}"
        [[ "$ans" =~ ^[Yy] ]] && sel="$sel $p"
    done
    sel=$(trim_string "$sel")
    if [[ -z "$sel" ]]; then
        echo -e "${RED}至少要启用一个协议${PLAIN}"
        return 1
    fi
    PROTO_SET="$sel"
    return 0
}

install_node() {
    require_os >/dev/null || return 1
    require_arch >/dev/null || return 1

    if ! install_deps; then
        echo -e "${RED}基础依赖检查未通过，安装中止。${PLAIN}"
        return 1
    fi

    # 每个连接多等 200-300ms，装完再修就白测一轮。

    if [[ ! -f /usr/local/bin/sing-box ]]; then
        update_singbox_core "force" || { echo -e "${RED}内核安装失败，无法继续。${PLAIN}"; return 1; }
    fi

    mkdir -p "$CONF_DIR" "$WEB_DIR"

    # 读取既有配置，作为重置时的默认值（直接回车即沿用）
    # 既有凭据：重装默认沿用，客户端订阅不用改；显式选轮换才重新生成
    local keep_uuid="" keep_privkey="" keep_pubkey="" keep_shortid="" keep_hypass="" keep_token=""
    local old_vl_port="" old_vl_sni="" old_hy_port="" old_sub_port="" old_prefix="" old_domain=""
    if [[ -f "$ENV_FILE" ]]; then
        load_env
        old_vl_port="$VL_PORT"; old_vl_sni="$VL_SNI"; old_hy_port="$HY_PORT"
        old_sub_port="$SUB_PORT"; old_prefix="$NODE_PREFIX"
        old_domain="${HY_DOMAIN:-}"
        keep_uuid="${VL_UUID:-}"; keep_privkey="${VL_PRIVKEY:-}"; keep_pubkey="${VL_PUBKEY:-}"
        keep_shortid="${VL_SHORTID:-}"; keep_hypass="${HY_PASS:-}"; keep_token="${SUB_TOKEN:-}"
        # 若 env.conf 中无域名记录，探测 acme.sh 目录中是否曾签发过历史域名证书
        if [[ -z "$old_domain" ]] && [[ -d "$HOME/.acme.sh" ]]; then
            local acme_d
            acme_d=$(find "$HOME/.acme.sh" -maxdepth 1 -type d -name "*_ecc" 2>/dev/null | head -n1)
            if [[ -n "$acme_d" ]]; then
                local found_d
                found_d=$(basename "$acme_d" | sed 's/_ecc$//')
                if validate_domain "$found_d"; then
                    old_domain="$found_d"
                fi
            fi
        fi
    fi

    local server_ip
    server_ip=$(detect_public_ip || true)
    server_ip=${server_ip:-}
    # 连接地址是安装期常量：重装沿用 env 里已有的 CONNECT_HOST，否则用探测到的 IP
    local connect_host="${CONNECT_HOST:-$server_ip}"
    if [[ -z "$server_ip" ]]; then
        echo -e "${RED}无法探测本机公网 IPv4（curl icanhazip/ipify 均失败）。${PLAIN}"
        echo -e "${YELLOW}自签证书需要真实公网 IP，请检查网络后重试。${PLAIN}"
        return 1
    fi

    # 协议集合：安装期唯一一次选择。重装默认沿用 env 里的现有集合。
    echo -e "\n${GRAY}──────── ${BOLD}协议集合${PLAIN}"
    ask_proto_set || { echo -e "${RED}输入结束，安装中止。${PLAIN}"; return 1; }

    # 集合是安装期常量：不在集合里的协议连参数都不问，也不校验端口
    local vl_port="${old_vl_port:-443}" vl_sni="" handover_domain=""
    local local_sites=() _site_default
    mapfile -t local_sites < <(local_site_domains)

    if ! proto_in_set reality; then
        echo -e "\n${GRAY}──────── ${BOLD}[1/3] VLESS-Reality 未安装（跳过）${PLAIN}"
    else
        echo -e "\n${GRAY}──────── ${BOLD}[1/3] VLESS-Reality${PLAIN}"

        while true; do
            ask_trim "请输入 Reality 监听端口 [默认: ${CYAN}${old_vl_port:-443}${PLAIN}]: " "${old_vl_port:-443}" vl_port
            if [[ "${ASK_EOF:-0}" == "1" ]]; then
                echo -e "${RED}输入结束，安装中止。${PLAIN}"; return 1
            fi
            if ! validate_port "$vl_port"; then
                echo -e "${RED}端口非法（应为 1-65535 的整数），请重新输入。${PLAIN}"; continue
            fi

            local _holder=""
            _holder=$(port_holder "$vl_port" tcp 2>/dev/null || true)

            # 端口被本机 Caddy 站点占着：把站点搬到回环，腾出端口给 Reality（伪装站交接）
            if [[ "$_holder" == *caddy* ]]; then
                if (( ${#local_sites[@]} == 0 )); then
                    echo -e "${RED}${vl_port} 被 Caddy 占用，但 /etc/caddy/sites 里没有可接管的站点块。${PLAIN}"
                    echo -e "${YELLOW}  请先停掉占用该端口的服务，或换一个 Reality 端口。${PLAIN}"
                    continue
                fi
                local _pick="" _i=1 _d
                if (( ${#local_sites[@]} == 1 )); then
                    _pick="${local_sites[0]}"
                else
                    echo -e "${GREEN}检测到本机站点：${PLAIN}"
                    for _d in "${local_sites[@]}"; do echo -e "   ${_i}) ${_d}"; _i=$((_i+1)); done
                    ask "用哪个站点做伪装？[1-${#local_sites[@]}]：" _pick
                    [[ "$_pick" =~ ^[0-9]+$ ]] && (( _pick >= 1 && _pick <= ${#local_sites[@]} )) || _pick=1
                    _pick="${local_sites[$((_pick-1))]}"
                fi
                local _site=""
                if ! _site=$(site_file_for "$_pick"); then
                    echo -e "${RED}✗ 找不到 ${_pick} 的站点文件，无法接管。${PLAIN}"; continue
                fi
                echo -e "${YELLOW}${vl_port} 现在由 Caddy 的 ${_pick} 占用，将搬到 127.0.0.1:$FLIP_PORT，把 ${vl_port} 让给 Reality。${PLAIN}"
                if ! site_handover_to_loopback "$_site" "$_pick" "$FLIP_PORT"; then
                    echo -e "${RED}✗ 站点迁移失败（Caddy 校验 / 重载 / 回环 HTTPS 探测未通过），已还原。${PLAIN}"
                    echo -e "${YELLOW}  请手工把站点改到 127.0.0.1:$FLIP_PORT，或换一个 Reality 端口。${PLAIN}"
                    continue
                fi
                handover_domain="$_pick"
                echo -e "${GREEN}✓ ${_pick} 已搬到 127.0.0.1:$FLIP_PORT，伪装域名将固定为它${PLAIN}"
                check_port_conflict "$vl_port" "tcp" "vless" && break
                continue
            fi

            if [[ -n "$_holder" && "$_holder" != *sing-box* ]]; then
                echo -e "${RED}检测到 ${_holder} 占用 ${vl_port}，本脚本只接管 Caddy 站点。${PLAIN}"
                echo -e "${YELLOW}  请手工把它挪到 127.0.0.1:$FLIP_PORT，或换一个 Reality 端口。${PLAIN}"
                continue
            fi

            check_port_conflict "$vl_port" "tcp" "vless" && break
        done
        # 写入全局，供后续 hy_port / sub_port 的冲突校验比较（新建时 env.conf 里还没有值）
        VL_PORT="$vl_port"

        if [[ -n "$handover_domain" ]]; then
            # 站点已经搬到回环当回落目标，SNI 必须就是它，否则回落会打到别的域名上
            vl_sni="$handover_domain"
            echo -e "${GREEN}✓ 伪装域名: ${vl_sni}${PLAIN}"
        else
            if (( ${#local_sites[@]} )); then
                if (( ${#local_sites[@]} == 1 )); then
                    echo -e "${GREEN}✓ 检测到本机站点: ${local_sites[0]}${PLAIN}"
                    echo -e "${GRAY}  用它做伪装域名，探测者访问该域名看到的是真实站点，伪装效果最好。${PLAIN}"
                else
                    echo -e "${GREEN}✓ 检测到本机站点:${PLAIN}"
                    local _i=1 _d
                    for _d in "${local_sites[@]}"; do echo -e "   ${_i}) ${_d}"; _i=$((_i+1)); done
                fi
            fi
            _site_default="${local_sites[0]:-}"
            if [[ -z "$old_vl_sni" && -n "$_site_default" ]]; then
                _site_default="$_site_default"
            else
                _site_default="${old_vl_sni:-www.icloud.com}"
            fi
            while true; do
                ask "请输入 Reality 借壳伪装域名 [默认: ${CYAN}${_site_default}${PLAIN}]: " vl_sni
                if [[ "${ASK_EOF:-0}" == "1" ]]; then
                    echo -e "${RED}输入结束，安装中止。${PLAIN}"; return 1
                fi
                vl_sni=$(trim_string "$vl_sni")
                vl_sni=${vl_sni:-$_site_default}
                if [[ "$vl_sni" == "$server_ip" ]]; then
                    echo -e "${RED}Reality 伪装域名不能是本机 IP，请重新输入！${PLAIN}"; continue
                fi
                if ! validate_domain "$vl_sni"; then
                    echo -e "${RED}域名格式非法（示例: www.icloud.com），请重新输入！${PLAIN}"; continue
                fi
                break
            done
        fi
    fi
    # 没装 Reality 时 VL_SNI 只是 env 的占位值（订阅与回落都不用），优先沿用旧值
    [[ -n "$vl_sni" ]] || vl_sni="${old_vl_sni:-}"

    echo -e "\n${GRAY}──────── ${BOLD}[2/3] 域名与证书${PLAIN}"

    local hy_domain=""
    local _domain_mode=""

    # 1. 优先检测本地已存在的域名配置
    if [[ -n "$old_domain" ]]; then
        echo -e "检测到当前已配置域名: ${CYAN}${old_domain}${PLAIN}"
        local reuse_domain=""
        ask "是否继续使用此域名？Y/n (回车沿用，输入 n 更换域名或使用 IP): " reuse_domain
        if [[ -z "$reuse_domain" || "${reuse_domain,,}" == "y" || "${reuse_domain,,}" == "yes" ]]; then
            hy_domain="$old_domain"
            echo -e "已选择沿用当前域名: ${hy_domain}"
            if ! check_domain_ip_binding "$hy_domain" "$server_ip"; then
                hy_domain=""
            fi
        fi
    fi

    # 2. 若无已配置域名，或用户输入 n 放弃沿用，则提示输入
    if [[ -z "$hy_domain" ]]; then
        echo -e "${GRAY}域名需在 Cloudflare 指向 ${server_ip}（仅限 DNS，小黄云会断 UDP）${PLAIN}"
        echo -e "${GRAY}证书模式在安装时确定：填域名 = Let's Encrypt 证书；输入字母 ip 或本机公网 IP = IP 自签（之后要换只能重跑安装）${PLAIN}"
        if (( ${#local_sites[@]} )); then
            echo -e "${GRAY}本机站点 ${local_sites[0]} 可复用现成证书（推荐）${PLAIN}"
        fi

        while true; do
            ask "请输入域名（IP 自签请输入字母 ip 或本机公网 IP）: " hy_domain
            if [[ "${ASK_EOF:-0}" == "1" ]]; then
                echo -e "${RED}输入结束，安装中止。${PLAIN}"; return 1
            fi
            hy_domain=$(trim_string "$hy_domain")

            case "${hy_domain,,}" in
                "") echo -e "${RED}必须填域名；确实要用 IP 自签请输入字母 ip 或本机公网 IP（自签只适用于 IP 直连，不推荐）${PLAIN}"; continue ;;
            esac

            _domain_mode=$(classify_domain_input "$hy_domain" "$server_ip")
            case "$_domain_mode" in
                selfsigned) hy_domain=""; break ;;
                ip-mismatch)
                    echo -e "${RED}IP 地址 ${hy_domain} 不是本机公网 IP (${server_ip})；IP 自签只能用本机公网 IP，或输入字母 ip。${PLAIN}"
                    continue
                    ;;
            esac

            if ! validate_domain "$hy_domain"; then
                echo -e "${RED}域名格式非法: ${hy_domain}（示例: node.example.com）${PLAIN}"
                continue
            fi
            if ! check_domain_ip_binding "$hy_domain" "$server_ip"; then
                echo -e "${YELLOW}请重新输入域名（或输入字母 ip / 本机公网 IP 使用 IP 自签）。${PLAIN}"
                continue
            fi
            break
        done
    fi

    local target_host="$hy_domain"
    local cf_token=""

    if [[ -z "$hy_domain" ]]; then
        echo -e "${YELLOW}已选择 IP 自签证书模式 (IP 直连 + skip-cert-verify)；之后要改用域名需重跑安装。${PLAIN}"
        target_host="$server_ip"
    else
        target_host="$hy_domain"
        # 支持预置 CF_TOKEN 环境变量（无人值守部署）；必须同步到局部变量，否则会误判为「没 Token」
        if [[ -n "${CF_TOKEN:-}" ]]; then
            cf_token="$CF_TOKEN"
        fi

        # 检查本地是否已有「确实覆盖该域名」且配对有效的证书：若是，可免输 Token 直接复用
        local reuse_local_cert=false
        if cert_covers_domain "$hy_domain"; then
            reuse_local_cert=true
            echo -e "${GREEN}检测到本地已有 ${hy_domain} 的有效证书，已自动复用（免输 CF Token）。${PLAIN}"
        fi

        if [[ -z "$cf_token" && "$reuse_local_cert" != "true" ]]; then
            if prompt_cf_token; then
                cf_token="$PROMPTED_CF_TOKEN"
            else
                echo -e "${RED}未提供 CF Token，无法为 ${hy_domain} 签发证书，安装中止。${PLAIN}"
                echo -e "${YELLOW}  重跑安装并填 Token；或输入字母 ip / 本机公网 IP 改用 IP 自签。${PLAIN}"
                return 1
            fi
        fi
    fi

    # Reality 的伪装目标在签证书前先判掉：站点证书坏了 / 有站点却不是 443 / 外部 SNI 不通，
    # 这三条都会让「配置、进程、订阅全绿但所有客户端握手失败」。
    if proto_in_set reality; then
        reality_target_check "$vl_port" "$vl_sni" || return 1
    fi

    local hy_port="${old_hy_port:-8443}"
    if proto_in_set hy2; then
        while true; do
            ask_trim "请输入 Hysteria2 主监听 UDP 端口 [默认: ${CYAN}${old_hy_port:-8443}${PLAIN}]: " "${old_hy_port:-8443}" hy_port
            if [[ "${ASK_EOF:-0}" == "1" ]]; then
                echo -e "${RED}输入结束，安装中止。${PLAIN}"; return 1
            fi
            if ! validate_port "$hy_port"; then
                echo -e "${RED}端口非法（应为 1-65535 的整数），请重新输入。${PLAIN}"; continue
            fi
            check_port_conflict "$hy_port" "udp" "hy2" && break
        done
    fi
    HY_PORT="$hy_port"

    echo -e "\n${GRAY}──────── ${BOLD}[3/3] 订阅与节点${PLAIN}"
    local sub_port
    while true; do
        ask_trim "请输入 Caddy 订阅监听端口 [默认: ${CYAN}${old_sub_port:-8444}${PLAIN}]: " "${old_sub_port:-8444}" sub_port
        if [[ "${ASK_EOF:-0}" == "1" ]]; then
            echo -e "${RED}输入结束，安装中止。${PLAIN}"; return 1
        fi
        if ! validate_port "$sub_port"; then
            echo -e "${RED}端口非法（应为 1-65535 的整数），请重新输入。${PLAIN}"; continue
        fi
        check_port_conflict "$sub_port" "tcp" "sub" && break
    done

    local node_prefix
    ask_trim "请输入节点名称前缀 (如 HK / US / JP) [默认: ${CYAN}${old_prefix:-Node}${PLAIN}]: " "${old_prefix:-Node}" node_prefix
    # 去掉会破坏 YAML/URI 的字符（引号、逗号、井号、冒号、反斜杠）
    node_prefix=$(printf '%s' "$node_prefix" | tr -d '\"'"'"',#:\\')
    [[ -z "$node_prefix" ]] && node_prefix="Node"

    # 证书重生成前先停 sing-box，避免文件监视器读到写入中途的 cert/key 组合
    if systemctl is-active --quiet sing-box; then
        systemctl stop sing-box 2>/dev/null || true
    fi

    # 签发证书（域名走 CF DNS API，无域名走 10 年 IP ECC 自签）
    if ! issue_cert_bundle "$hy_domain" "$cf_token" "$server_ip"; then
        systemctl start sing-box 2>/dev/null || true
        echo -e "${RED}证书阶段失败，已恢复原有 sing-box 服务，安装中止。${PLAIN}"
        return 1
    fi
    if [[ "$CERT_MODE" == "domain" ]]; then
        target_host="$hy_domain"
    else
        target_host="$server_ip"
        hy_domain=""
    fi
    # Hy2 是证书的消费者：域名模式下证书必须覆盖该域名，否则中止（不回退自签）
    if proto_in_set hy2; then
        hy2_cert_sync "$hy_domain" || {
            systemctl start sing-box 2>/dev/null || true
            return 1
        }
    fi
    # 没装 Reality 时 VL_SNI 只占位；优先沿用旧值，其次用域名/本机 IP（env 要求非空）
    [[ -n "$vl_sni" ]] || vl_sni="${hy_domain:-$server_ip}"

    # 生成密钥凭证（任一步失败都必须中止，否则空值会写进配置导致服务起不来）
    local key_pair vl_privkey vl_pubkey vl_shortid user_uuid hy_password sub_token
    local rotate_creds="N"
    if [[ -n "$keep_uuid$keep_token$keep_hypass" ]]; then
        echo -e "\n${CYAN}凭据${PLAIN}"
        echo -e "${GRAY}检测到现有凭据（UUID / Reality 密钥 / Hy2 密码 / 订阅 token）。${PLAIN}"
        echo -e "${GRAY}默认沿用，客户端订阅不用改；轮换会让所有客户端失效。${PLAIN}"
        ask "要轮换全部凭据吗？(y/N): " rotate_creds
    fi
    if [[ "${rotate_creds,,}" == "y" ]]; then
        keep_uuid=""; keep_privkey=""; keep_pubkey=""; keep_shortid=""; keep_hypass=""; keep_token=""
        echo -e "${YELLOW}将生成全新凭据，客户端需要重新获取订阅。${PLAIN}"
    fi

    if [[ -n "$keep_privkey" && -n "$keep_pubkey" && -n "$keep_uuid" && -n "$keep_shortid" ]]; then
        vl_privkey="$keep_privkey"; vl_pubkey="$keep_pubkey"
        user_uuid="$keep_uuid"; vl_shortid="$keep_shortid"
        echo -e "${GREEN}✓ 沿用现有 Reality 凭据（UUID / 私钥 / short-id）${PLAIN}"
    else
        echo -e "生成安全密钥凭证..."
        key_pair=$(/usr/local/bin/sing-box generate reality-keypair) || {
            echo -e "${RED}Reality 密钥对生成失败，已中止。${PLAIN}"; return 1; }
        vl_privkey=$(echo "$key_pair" | awk '/PrivateKey/{print $2}')
        vl_pubkey=$(echo "$key_pair" | awk '/PublicKey/{print $2}')
        vl_shortid=$(/usr/local/bin/sing-box generate rand 8 --hex) || vl_shortid=""
        user_uuid=$(/usr/local/bin/sing-box generate uuid) || user_uuid=""
    fi
    if [[ -n "$keep_hypass" ]]; then
        hy_password="$keep_hypass"; echo -e "${GREEN}✓ 沿用现有 Hysteria2 密码${PLAIN}"
    else
        hy_password=$(/usr/local/bin/sing-box generate rand 16 --base64 | tr -dc 'a-zA-Z0-9' | head -c 16) || hy_password=""
    fi
    if [[ -n "$keep_token" ]]; then
        sub_token="$keep_token"; echo -e "${GREEN}✓ 沿用现有订阅 token（旧链接继续有效）${PLAIN}"
    else
        sub_token=$(openssl rand -hex 12) || sub_token=""
    fi
    if [[ -z "$vl_privkey" || -z "$vl_pubkey" || -z "$vl_shortid" || -z "$user_uuid" || -z "$sub_token" ]]; then
        echo -e "${RED}关键凭证生成不完整（privkey/uuid/shortid/token 有空值），已中止安装。${PLAIN}"
        return 1
    fi
    if [[ -z "$hy_password" ]]; then
        echo -e "${RED}Hysteria2 密码生成失败，已中止安装。${PLAIN}"
        return 1
    fi

    # 先清理本脚本可能遗留的端口跳跃规则（旧版本装的），再继续
    # 4.0 起不再使用端口跳跃：旧 iptables REDIRECT 只在这里清理一次，
    # 否则升级后那条规则会继续把 UDP 段重定向到旧端口。

    # 自有域名直连（可选）：填了就让客户端配置把这些后缀的流量直连，不绕代理。
    # 典型用途：自建 DERP 中继、管理面板、订阅分发、SSH。留空则不插入任何规则。
    # 重装时默认沿用 env.conf 里的旧值，输入 "-" 可清空。
    local old_suffixes="${DIRECT_SUFFIXES:-}" suffixes_input=""
    echo -e "\n${CYAN}自有域名直连（可选）${PLAIN}"
    echo -e " ${GRAY}这台机器若还跑着你自己的服务（自建 DERP / 管理面板 / 订阅分发 / SSH），${PLAIN}"
    echo -e " ${GRAY}填它们的域名后缀可让这些流量在客户端里直连，不绕代理。${PLAIN}"
    echo -e " ${GRAY}多个后缀用空格分隔，例如: example.com mycorp.net${PLAIN}"
    if [[ -n "$old_suffixes" ]]; then
        ask " 直连域名后缀 [回车=${old_suffixes}，输入 - 清空]: " suffixes_input
        [[ -z "$suffixes_input" ]] && suffixes_input="$old_suffixes"
    else
        ask " 直连域名后缀 [回车=跳过]: " suffixes_input
    fi
    # 两个分支都要认 "-"：没有旧值时输入它也应静默跳过，不该走到校验里报"无效后缀"
    [[ "$suffixes_input" == "-" ]] && suffixes_input=""
    DIRECT_SUFFIXES=$(clean_suffixes "$suffixes_input")
    [[ -n "$DIRECT_SUFFIXES" ]] && echo -e " ${GREEN}✓${PLAIN} 将直连: ${DIRECT_SUFFIXES}" \
                                || echo -e " ${GRAY}已跳过（不插入任何直连规则）${PLAIN}"

    # 换伪装域名 / 去掉 Reality 时，旧站点必须从回环搬回公网 443：
    # 翻转是「站点块」上的状态，不跟着 env 走，漏了这一步站点会永久消失。
    if [[ -n "$old_vl_sni" ]] && site_file_for "$old_vl_sni" >/dev/null 2>&1 \
       && { ! proto_in_set reality || [[ "$old_vl_sni" != "$vl_sni" ]]; }; then
        if flip_site off "$old_vl_sni"; then
            echo -e "${GREEN}✓ 旧站点 ${old_vl_sni} 已搬回公网 443${PLAIN}"
        else
            echo -e "${YELLOW}⚠ 旧站点 ${old_vl_sni} 未能搬回公网，请手工检查${PLAIN}"
        fi
    fi

    if ! write_env_config; then
        echo -e "${RED}环境配置写入失败，安装中止。${PLAIN}"
        return 1
    fi
    apply_net_baseline

    # 配置 systemd 服务
    cat > /etc/systemd/system/sing-box.service <<EOF
[Unit]
Description=sing-box service
Documentation=https://sing-box.sagernet.org
After=network.target nss-lookup.target

[Service]
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW
ExecStart=/usr/local/bin/sing-box run -c ${CONF_FILE}
ExecReload=/bin/kill -HUP \$MAINPID
Restart=on-failure
RestartSec=10s
LimitNOFILE=infinity

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload
    systemctl enable sing-box >/dev/null 2>&1 || true

    install_simbo_command

    # 每次重装换新 Token（顺手换锁），并把旧 Token 目录与历史残留一次清干净。
    find "$WEB_DIR" -mindepth 1 -maxdepth 1 -type d ! -name "$sub_token" -exec rm -rf {} + 2>/dev/null || true

    # 订阅站不在安装层单独建：render_and_reload 内部按「先写文件、再写站点、再自检」的顺序做，
    # 安装层提前建一次会拿旧 token 去自检，导致一次无意义的 404 告警。

    # 大写字段一律从刚落盘的 env 回读：内存里再维护一套赋值，漏一行就会写坏订阅。
    load_env || { echo -e "${RED}回读 ${ENV_FILE} 失败，安装中止。${PLAIN}"; return 1; }

    # 按冻结的集合一次渲染（不再分协议各渲染一次、各重启一次）
    if ! render_set; then
        echo -e "${RED}配置生成失败，安装中止。${PLAIN}"
        return 1
    fi
    # 站点必须在 sing-box 抢 443 之前让出端口（Caddy 还占着时重启会 bind 失败）
    if proto_in_set reality; then
        if ! flip_site on "$vl_sni"; then
            echo -e "${RED}✗ 伪装站点未能让出 443，安装中止（站点文件已还原）${PLAIN}"
            return 1
        fi
    fi
    if ! render_and_reload; then
        echo -e "${RED}配置应用失败，安装中止。${PLAIN}"
        return 1
    fi

    echo -e "\n${GRAY}====================================================${PLAIN}"
    echo -e " ${GREEN}✓${PLAIN} ${BOLD}Simple-Box 安装就绪！${PLAIN}"
    echo -e " 随时在终端输入 ${CYAN}simbo${PLAIN} 即可打开控制台。"
    echo -e "${GRAY}====================================================${PLAIN}\n"
}

# 输出可直接粘贴进 mihomo / Clash.Meta 的片段。
# 直接 cat provider.yaml，保证与订阅同源；不套 ANSI 颜色（要整段复制）。
show_clash_snippet() {
    if [[ ! -f "$ENV_FILE" ]]; then
        echo -e "${RED}未找到节点环境配置，请先执行安装！${PLAIN}"
        return 1
    fi

    # 子 shell 隔离：source env.conf 的变量不外泄到调用方作用域
    (
        load_env
        local prov="${WEB_DIR}/${SUB_TOKEN}/provider.yaml"
        if [[ ! -s "$prov" ]]; then
            regen_subscription "${SUB_TOKEN:-}" >/dev/null 2>&1 || true
        fi
        if [[ ! -s "$prov" ]]; then
            echo -e "${RED}未生成订阅文件，请先重建配置${PLAIN}"
            exit 1
        fi

        echo ""
        echo -e "${GRAY}================ Clash.Meta / Mihomo 片段 ================${PLAIN}"
        echo " 整段复制，粘到你配置的 proxies: 下面（缩进已对齐）"
        echo ""
        # 直接输出生成器的产物：直连与中转节点都在里面，不再手拼
        cat "$prov"
        echo ""
        echo -e "${GRAY}---------- 可选：把这些节点挂进策略组 ----------${PLAIN}"
        echo ""
        echo "proxy-groups:"
        echo "  - name: \"节点选择\""
        echo "    type: select"
        echo "    proxies:"
        grep -oE '^  - name: "[^"]+"' "$prov" | sed 's/^  - name: /      - /'
        echo "      - \"DIRECT\""
        echo -e "${GRAY}==========================================================${PLAIN}"
        echo ""
    )
}

# 展示单独节点链接与二维码
show_links() {
    if [[ ! -f "$ENV_FILE" ]]; then
        echo -e "${RED}未找到节点环境配置，请先执行安装！${PLAIN}"
        return 1
    fi
    load_env
    sync_env_locals

    # 链接不再手拼：直接重建订阅（生成器含链式节点），再展示 links.txt，
    # 保证「菜单里看到的」= 「客户端拉到的」。
    regen_subscription "${SUB_TOKEN:-}" >/dev/null 2>&1 || true
    local web_links="${WEB_DIR}/${SUB_TOKEN}/links.txt"
    if [[ ! -s "$web_links" ]]; then
        echo -e "${RED}未生成链接文件，请先重建配置${PLAIN}"
        return 1
    fi

    # 片段在前、链接在后：片段是「贴进配置」的动作，链接是「复制/扫码」的动作
    show_clash_snippet || true

    echo -e "\n${GRAY}==================== 原生链接 ====================${PLAIN}"
    local i=0 line name
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        i=$((i+1))
        name="${line##*#}"
        echo -e " [${i}] ${BOLD}${name}${PLAIN}"
        echo -e " ${CYAN}${line}${PLAIN}"
        if command -v qrencode &>/dev/null; then
            qrencode -t ANSIUTF8 "$line"
        fi
        echo
    done < "$web_links"
    if [[ -n "$(exit_active_slots)" ]]; then
        echo -e "${GRAY}共 ${i} 条（含链式节点）${PLAIN}"
    else
        echo -e "${GRAY}共 ${i} 条${PLAIN}"
    fi
    echo -e "${GRAY}==============================================================${PLAIN}\n"
    read -r -p "按回车键返回主菜单..." dummy || true
}

# 彻底干净卸载
uninstall_all() {
    echo -e "${YELLOW}警告: 即将彻底卸载 sing-box 并清除所有节点、订阅与证书配置！${PLAIN}"
    echo -e "${YELLOW}      同时会删除 ${CONF_DIR}、/usr/local/share/simple-box 以及 simbo 入口本身。${PLAIN}"
    local confirm=""
    ask "确认卸载吗？(y/N): " confirm
    [[ "$confirm" != "y" && "$confirm" != "Y" ]] && echo "已取消。" && return 0

    echo -e "正在停止并移除服务..."
    systemctl stop sing-box 2>/dev/null || true
    systemctl disable sing-box 2>/dev/null || true
    rm -f /etc/systemd/system/sing-box.service
    systemctl daemon-reload

    # 旧版本留下的端口跳跃规则一并清掉（4.0 起不再使用）

    if [[ -f "$ENV_FILE" ]]; then
        load_env
        rm -f /etc/caddy/sites/*-"${SUB_PORT:-8444}".caddy /etc/caddy/sites/simple-box*.caddy
        systemctl reload caddy 2>/dev/null || true
    fi

    # 伪装站点同样是本脚本生成的：camo-*.caddy + 它声明的 /var/www 目录一起清掉，
    # 否则卸载后残留的站点块会让 foreign_sites 判定误以为「用户还有自己的站点」，
    # 从而跳过 Caddy 卸载，站点还会指向已删除的 /etc/sing-box/cert 报错。
    local _cf _croot
    for _cf in /etc/caddy/sites/camo-*.caddy; do
        [[ -f "$_cf" ]] || continue
        _croot=$(awk '/^[[:space:]]*root \*/{print $3; exit}' "$_cf" 2>/dev/null || true)
        rm -f "$_cf"
        [[ -n "$_croot" && "$_croot" == /var/www/* ]] && rm -rf "$_croot"
    done

    # 清理 acme.sh 中本机签发的续期任务（仅当存在 acme.sh 时）
    if [[ -x "$HOME/.acme.sh/acme.sh" && -f "$ENV_FILE" ]]; then
        local un_domain
        un_domain=$(grep -oP '^HY_DOMAIN="\K[^"]*' "$ENV_FILE" 2>/dev/null || true)
        if [[ -n "$un_domain" ]]; then
            "$HOME/.acme.sh/acme.sh" --remove -d "$un_domain" --ecc >/dev/null 2>&1 || true
        fi
    fi

    rm -f /usr/local/bin/sing-box
    rm -f /usr/local/bin/sing-box.bak.* 2>/dev/null || true
    rm -f /usr/local/bin/simbo
    rm -rf /usr/local/share/simple-box

    # ---- Caddy 收尾 ----
    # 站点配置一律删除；Caddyfile 中的 import 行只在「本脚本加的」才回退；
    # 软件包只在「本脚本装的」才卸载，避免误删用户原有的 caddy。
    local caddy_owned=false caddyfile_created=false caddyfile_appended=false
    [[ -f "${CONF_DIR}/.caddy_installed_by_script" ]] && caddy_owned=true
    [[ -f "${CONF_DIR}/.caddyfile_created_by_script" ]] && caddyfile_created=true
    [[ -f "${CONF_DIR}/.caddyfile_appended_by_script" ]] && caddyfile_appended=true

    # 标记只说明「装的时候是我写的」。用户之后在这份 Caddyfile 里加过站点或全局选项时，
    # 按标记删文件 = 连人家的站点一起删。内容不再是脚本骨架就一律按用户所有处理：
    # 保留 Caddyfile、保留 import 行、保留 caddy 包，只删本脚本的站点文件。
    if [[ "$caddyfile_created" == "true" ]] && ! caddyfile_is_ours; then
        caddyfile_created=false
        caddy_owned=false
        echo -e "${YELLOW}检测到 Caddyfile 已被修改（不再是本脚本写入的形态），将保留 Caddyfile 与 Caddy 软件包${PLAIN}"
    fi

    # 关键判定：sites 目录里是否还有「不是本脚本的」站点。
    # 场景：脚本装了 caddy（有归属标记），用户后来用这个 caddy 跑了自己的服务。
    # 此时若直接删包，用户的站点会全部停摆 —— 必须降级为「只删本站点」。
    local foreign_sites=0
    if [[ -d /etc/caddy/sites ]]; then
        foreign_sites=$(find /etc/caddy/sites -maxdepth 1 -type f \
            ! -name 'simple-box*' ! -name 'camo-*' ! -name "*-${SUB_PORT:-8444}.caddy" 2>/dev/null | wc -l)
    fi
    if [[ "$foreign_sites" -gt 0 ]]; then
        caddy_owned=false
        echo -e "${YELLOW}检测到 /etc/caddy/sites 下还有 ${foreign_sites} 个其它站点配置，${PLAIN}"
        echo -e "${YELLOW}说明 Caddy 已承载你自己的服务，将保留软件包与 Caddyfile，仅移除本脚本的订阅地址。${PLAIN}"
    fi

    if [[ "$caddy_owned" == "true" && "$caddyfile_created" == "true" ]]; then
        # 包是本脚本装的、Caddyfile 也是本脚本建的：一并删除（包已卸载，无副作用）
        rm -f /etc/caddy/Caddyfile
        echo -e "已移除本脚本创建的 Caddyfile"
    elif [[ "$caddyfile_created" == "true" || "$caddyfile_appended" == "true" ]]; then
        # Caddy 归用户使用（原有的，或已被用户接管）：只回退本脚本加的 import 行。
        # 有用户站点时 import 必须留着，否则用户的站点不会生效。
        if [[ "$foreign_sites" -gt 0 ]]; then
            echo -e "${CYAN}保留 Caddyfile 中的 import sites/*.caddy（你自己的站点依赖它生效）${PLAIN}"
        elif [[ -f /etc/caddy/Caddyfile ]]; then
            sed -i '\|^import sites/\*\.caddy$|d' /etc/caddy/Caddyfile
            sed -i -e :a -e '/^\n*$/{$d;N;};/\n$/ba' /etc/caddy/Caddyfile 2>/dev/null || true
            echo -e "已回退本脚本追加的 Caddyfile import 行"
        fi
    fi

    if [[ "$caddy_owned" == "true" ]]; then
        echo -e "正在卸载本脚本安装的 Caddy..."
        # 必须 purge 而非 remove：caddy.postrm 的 remove 分支会 mask 服务且不解除，
        # 留下 rc 残留状态，下次重装时 caddy.service 仍是 masked，永远起不来。
        # purge 分支才会 unmask 并清掉 /etc/caddy 与 /var/lib/caddy。
        #
        # DEBIAN_FRONTEND=noninteractive + force-confold 不能省：
        # /etc/caddy/Caddyfile 被本脚本改过，purge 时 dpkg 会弹 conffile 询问；
        # 无人应答（脚本里 stdin 是管道）就会报 "end of file on stdin at conffile
        # prompt"，把包卡在 iU 半安装状态，之后任何 apt 操作都失败。
        DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=180 purge -y -qq \
            -o Dpkg::Options::="--force-confold" caddy >/dev/null 2>&1 || true
        DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=180 autoremove -y -qq >/dev/null 2>&1 || true
        # apt remove 不删配置目录：只清理本脚本创建的站点文件，
        # 目录为空才 rmdir —— 用户后来自己加的站点配置必须保留。
        rm -f /etc/caddy/sites/simple-box*.caddy /etc/caddy/sites/*-"${SUB_PORT:-8444}".caddy 2>/dev/null || true
        rmdir /etc/caddy/sites 2>/dev/null || true
        rmdir /etc/caddy 2>/dev/null || true
        echo -e "已卸载本脚本安装的 Caddy 软件包"
    elif command -v caddy &>/dev/null; then
        systemctl reload caddy 2>/dev/null || systemctl restart caddy 2>/dev/null || true
        if [[ "$foreign_sites" -gt 0 ]]; then
            echo -e "${CYAN}Caddy 保留运行，你的 ${foreign_sites} 个站点未受影响${PLAIN}"
        else
            echo -e "${CYAN}Caddy 为系统预装/他处安装，仅移除本站点配置，软件包保留${PLAIN}"
        fi
    fi

    rm -rf "$CONF_DIR"

    echo -e "${GREEN}sing-box 与订阅配置已彻底干净卸载！${PLAIN}"
    echo -e "${YELLOW}本脚本自身的入口 (simbo) 也已删除，控制台即将退出。${PLAIN}"
    echo -e "${YELLOW}如需重装，请重新执行一键安装命令。${PLAIN}"
    remove_net_baseline
    # 卸载后目录与入口都已不存在，继续停留在菜单毫无意义（面板还会读到已删除的配置）
    UNINSTALL_DONE=true
}

# 交互控制台主循环

# ==================== 模块化独立子菜单 ====================

# 1. VLESS-Reality 独立模块配置

# ==================== 出站槽位 ====================
# 结构按 N 槽写，上限由 EXIT_SLOTS_MAX 锁死（5）；env 持久化由循环按槽写出，
# 加槽位只需要改这个常量（入口端口表 EXIT_ENTRY_PORT_PAIRS 够长即可）。
# 注意：多 user + auth_user 改造后，所有槽实际共用 443(VL)/8443(Hy2) 两个入站，
# EXIT<n>_ENTRY_* 只用于面板显示与端口冲突校验，不再各自起监听。
# 槽 1 沿用历史字段与 tag（exit-vless-in / exit-hy2-in / exit-out），
# 槽 n>1 用 EXIT<n>_* 字段与 exit<n>-* tag。槽 1 的字段名与 tag 一个都不许改：
# 存量节点的订阅、客户端配置全都指着它们。
EXIT_SLOTS_MAX=5
EXIT_SS_METHOD="2022-blake3-aes-128-gcm"

# 出站协议规范名：hy2（默认）或 ss2022；历史别名 ss/shadowsocks 兼容读取。
exit_type_canon() {
    case "${1:-}" in
        ss|ss2022|shadowsocks) printf 'ss2022' ;;
        hy2|hysteria2)         printf 'hy2' ;;
        *)                     printf '%s' "${1:-}" ;;
    esac
}

exit_type_label() {
    case "$(exit_type_canon "$1")" in
        ss2022) printf 'SS-2022' ;;
        hy2)    printf 'Hysteria2' ;;
        *)      printf '%s' "${1:-}" ;;
    esac
}

# 把槽 n 映射成统一局部变量 SE_*。所有槽读 EXIT<n>_*，
# 槽 n>1 读 EXIT<n>_*；两种都直接读 env，不依赖调用方先 sync。
exit_slot_env() {
    local n="${1:-1}" _v _type=""
    SE_TYPE="none"; SE_METHOD="$EXIT_SS_METHOD"; SE_SERVER=""; SE_PORT=""; SE_SNI=""; SE_SKIP="false"
    SE_LABEL="SG"; SE_PASS=""; SE_UUID=""; SE_PW=""; SE_TCP_ONLY=""
    _v="EXIT${n}_TYPE";      _type="${!_v:-}"
    _v="EXIT${n}_METHOD";    [[ -n "${!_v:-}" ]] && SE_METHOD="${!_v}"
    _v="EXIT${n}_SERVER";    SE_SERVER="${!_v:-}"
    _v="EXIT${n}_PORT";      SE_PORT="${!_v:-}"
    _v="EXIT${n}_PASS";      SE_PASS="${!_v:-}"
    _v="EXIT${n}_SNI";       SE_SNI="${!_v:-}"
    _v="EXIT${n}_SKIP_CERT"; SE_SKIP="${!_v:-false}"
    _v="EXIT${n}_LABEL";     SE_LABEL="${!_v:-EXIT${n}}"
    _v="EXIT${n}_TCP_ONLY";  SE_TCP_ONLY="${!_v:-}"
    if [[ -n "$SE_SERVER" ]]; then
        SE_TYPE="$(exit_type_canon "${_type:-hy2}")"
    fi
    # 渲染期派生（槽 1..N 统一）：落点 SNI 是裸 IP ⇒ 对方必然用自签证书，校验必须关掉。
    if [[ "$SE_SNI" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then SE_SKIP="true"; fi
    SE_UUID="$(exit_slot_get "$n" UUID)"
    SE_PW="$(exit_slot_get "$n" PW)"
}

# 读 env 里的单键值；不存在时输出空串并返回 1
env_get_kv() {
    local k="$1"
    [[ -n "${ENV_FILE:-}" && -f "$ENV_FILE" ]] || { printf ''; return 1; }
    awk -v k="$k" 'index($0, k "=")==1 { v=$0; sub(/^[^=]*=/,"",v); gsub(/^"|"$/,"",v); print v; exit }' "$ENV_FILE"
}

# 单键写回 env（原子）。槽凭据必须「生成即落盘」：否则配置渲染与订阅渲染
# 各自调用一次 exit_slot_creds，会各生成一套，服务端与客户端凭据对不上。
env_put_kv() {
    local k="$1" v="$2" tmp
    [[ -n "${ENV_FILE:-}" && -f "$ENV_FILE" ]] || {
        echo -e "${RED}env_put_kv: ENV_FILE 未设置或不存在，凭据无法落盘（${k}）${PLAIN}" >&2
        return 1
    }
    tmp=$(mktemp "${ENV_FILE}.tmp.XXXXXX") || return 1
    TMP_CLEANUP+=("$tmp")
    # 键匹配与 env_get_kv 保持一致：用 index() 字面匹配前缀，不用正则（键里出现
    # 正则元字符时 "$0 ~ ^" k "=" 会匹配到别的行）
    awk -v k="$k" -v v="$v" '
        BEGIN { done = 0 }
        index($0, k "=") == 1 { print k "=\"" v "\""; done = 1; next }
        { print }
        END { if (!done) print k "=\"" v "\"" }
    ' "$ENV_FILE" > "$tmp" || { rm -f "$tmp"; return 1; }
    chmod 600 "$tmp" 2>/dev/null
    mv -f "$tmp" "$ENV_FILE"
}

# 读取槽凭据；为空时生成一次并写回同名全局（随后由 write_env_config 落盘）。
# 生成后就固定，重跑菜单不会轮换——换凭据是显式动作，不是副作用。
exit_slot_creds() {
    local n="${1:-1}" u pw
    u=$(exit_slot_get "$n" UUID); pw=$(exit_slot_get "$n" PW)
    local _k
    # 内存为空 ≠ 没生成过：apply_exit_config 在子 shell 里生成的那一套已经落盘，
    # 子 shell 退出后父进程内存是空的。这里必须先回读磁盘，否则订阅渲染会再生成
    # 一套（服务端 A、客户端 B），新加出口首次保存后直接连不上。
    if [[ -z "$u" ]]; then
        _k=$(exit_slot_field_var "$n" UUID)
        u=$(env_get_kv "$_k" 2>/dev/null || true)
        [[ -n "$u" ]] && exit_slot_set "$n" UUID "$u"
    fi
    if [[ -z "$pw" ]]; then
        _k=$(exit_slot_field_var "$n" PW)
        pw=$(env_get_kv "$_k" 2>/dev/null || true)
        [[ -n "$pw" ]] && exit_slot_set "$n" PW "$pw"
    fi
    if [[ -z "$u" ]]; then
        u=$(cat /proc/sys/kernel/random/uuid 2>/dev/null || python3 -c 'import uuid;print(uuid.uuid4())')
        _k=$(exit_slot_field_var "$n" UUID)
        env_put_kv "$_k" "$u" || return 1
        # 回读：写没写进去只有文件说了算，不能信返回值
        [[ "$(env_get_kv "$_k")" == "$u" ]] || {
            echo -e "${RED}槽 ${n} 的 UUID 未能写入 env（${_k}），已中止，避免配置与订阅各生成一套${PLAIN}" >&2
            return 1
        }
        exit_slot_set "$n" UUID "$u"
    fi
    if [[ -z "$pw" ]]; then
        pw=$(openssl rand -hex 12 2>/dev/null || od -An -tx1 -N12 /dev/urandom | tr -d ' \n')
        _k=$(exit_slot_field_var "$n" PW)
        env_put_kv "$_k" "$pw" || return 1
        [[ "$(env_get_kv "$_k")" == "$pw" ]] || {
            echo -e "${RED}槽 ${n} 的密码未能写入 env（${_k}），已中止${PLAIN}" >&2
            return 1
        }
        exit_slot_set "$n" PW "$pw"
    fi
    SE_UUID="$u"; SE_PW="$pw"
}

# 槽位是否已配置：落点与端口都在
exit_slot_active() {
    exit_slot_env "${1:-1}"
    [[ "$SE_TYPE" != "none" && -n "$SE_SERVER" && -n "$SE_PORT" ]]
}

# 已配置的槽位编号，一行一个（订阅生成、面板、配置渲染都遍历它）
exit_active_slots() {
    local n
    for ((n = 1; n <= EXIT_SLOTS_MAX; n++)); do
        exit_slot_active "$n" && printf '%s\n' "$n"
    done
}

# 槽位对应的 inbound/outbound tag；槽 1 保持历史命名
exit_slot_tag() {
    local n="${1:-1}" kind="$2"
    [[ "$n" == "1" ]] && printf 'exit-%s' "$kind" || printf 'exit%s-%s' "$n" "$kind"
}

# 按槽位给 config.json 追加「链式入口 + 出口」；无启用槽时一个字节都不改
apply_exit_config() {
    [[ -f "$CONF_FILE" ]] || return 0
    local n
    # 1) 凭据先定型（缺失的生成并落盘）；
    # 2) 把内存里的 EXIT<n>_* 状态刷回 env，让 env 始终是渲染的单一事实来源；
    # 3) 渲染。
    persist_exit_vars || return 1          # 内存状态先落盘：之后一切以 env 为准
    for n in $(exit_active_slots); do
        exit_slot_env "$n"
        exit_slot_creds "$n" || return 1
    done
    persist_exit_vars || return 1          # 新生成的凭据再刷一次
    render_env
}

# hydrate_exit_vars：把 env 文件里已有、但内存为空的槽位字段补进内存。
# 只填空值，不覆盖 —— 内存里有值说明正在编辑，编辑值优先。
hydrate_exit_vars() {
    [[ -n "${ENV_FILE:-}" && -f "$ENV_FILE" ]] || return 0
    local n f k cur
    for n in $(seq 1 "${EXIT_SLOTS_MAX:-5}"); do
        for f in TYPE METHOD SERVER PORT PASS SNI SKIP_CERT LABEL VL_UUID HY_PW TCP_ONLY; do
            k="EXIT${n}_${f}"; cur="${!k:-}"
            [[ -n "$cur" ]] && continue
            printf -v "$k" '%s' "$(env_get_kv "$k" 2>/dev/null || true)"
        done
    done
}

# 把当前内存中的槽位字段写回 env.conf（未设置的变量不动）。
persist_exit_vars() {
    [[ -n "${ENV_FILE:-}" ]] || return 0
    [[ -f "$ENV_FILE" ]] || return 0
    local n f v
    local -a ovr=()
    for n in $(seq 1 "${EXIT_SLOTS_MAX:-5}"); do
        for f in TYPE METHOD SERVER PORT PASS SNI SKIP_CERT LABEL VL_UUID HY_PW TCP_ONLY; do
            v="EXIT${n}_${f}"
            [[ -n "${!v+x}" ]] && ovr+=("$v=${!v:-}")
        done
    done
    [[ ${#ovr[@]} -gt 0 ]] || return 0
    local ov tmp rc
    ov=$(overlay_env "${ovr[@]}") || return 1
    cmp -s "$ov" "$ENV_FILE" && { rm -f "$ov"; return 0; }
    # 同目录 mktemp(0600) + mv：中途打断时 env.conf 保持完整，权限也不会掉
    tmp=$(mktemp "${ENV_FILE}.tmp.XXXXXX") || { rm -f "$ov"; return 1; }
    TMP_CLEANUP+=("$tmp")
    cat "$ov" > "$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$ENV_FILE"
    rc=$?
    rm -f "$ov"
    return $rc
}

_builtin_digest() {
    case "${1:-}:${2:-}" in
        v1.14.3:amd64) echo "sha256:e2bdf179c15a3652955dc44867e33ca0965c9c9b91b34267dcc5a5d639a5feee" ;;
        v1.14.3:arm64) echo "sha256:29dae24d76bea3bc62d07dd3e60cfc12003de7debbd6b768df9be9c68360174e" ;;
        v1.14.4:amd64) echo "sha256:699a1b510aa4396b2176d32d1181920399ebf1e267835da6f3b598d0f7c24968" ;;
        v1.14.4:arm64) echo "sha256:436441f76ee2f7fe21b5b2d426d3cb261a480455a704865789ad533e4273ec26" ;;
        v1.14.10:amd64) echo "sha256:735c69efe07748af75f29ab5cb6c75b233980cc8591cb8439b037e2d1d1d00ef" ;;
        v1.14.10:arm64) echo "sha256:93eb704158172adbc85b44670a3dc547db43efd4613a99400e84fdc079de7578" ;;
        *) return 1 ;;
    esac
}

# ---------------------------------------------------------------- 协议模块
# enabled 的唯一事实来源：config.json 里的 inbound
current_inbounds() {
    [[ -f "$CONF_FILE" ]] || return 0
    python3 - "$CONF_FILE" <<'PY' 2>/dev/null
import json, sys
try:
    d = json.load(open(sys.argv[1]))
    print(" ".join(i.get("tag", "") for i in d.get("inbounds", [])))
except Exception:
    pass
PY
}

set_has() { [[ " $(current_inbounds) " == *" $1 "* ]]; }

port_holder() {
    local port="$1" proto="${2:-tcp}" flag="-ltnp"
    [[ "$proto" == "udp" ]] && flag="-lunp"
    ss $flag 2>/dev/null | grep ":$port " | grep -oE 'users:\(\("[^"]+' | head -1 | sed 's/.*("//'
}

# 在 Caddy 配置里按「站点块首字段」精确找域名，避免子串误命中
# 列出本机 Caddy 站点域名（去掉端口，去重）
local_site_domains() {
    local dir="${CADDY_SITES_DIR:-/etc/caddy/sites}" f line d seen=""
    for f in "$dir"/*.caddy; do
        [[ -f "$f" ]] || continue
        while IFS= read -r line; do
            [[ "$line" =~ ^[[:space:]]*(https?://)?([A-Za-z0-9.-]+\.[A-Za-z]{2,})(:[0-9]+)?[[:space:]]*\{ ]] || continue
            d="${BASH_REMATCH[2]}"
            [[ ",$seen," == *",$d,"* ]] && continue
            seen+="$d,"; printf '%s\n' "$d"
        done < "$f"
    done
}

# ---- 证书目录：唯一的事实来源 ----
# 证书在盘上有三种摆法（/etc/sing-box/cert、/etc/ssl/<域名>、acme.sh 的 <域名>_ecc），
# 私钥还有两种命名（private.key / <域名>.key，Caddy 只认前者）。所有寻找证书的地方
# 都必须走这里，返回值保证「Caddy 与 sing-box 都能直接用」：
#   · fullchain.cer 存在     · 私钥存在（两种命名都认）
#   · 证书覆盖该域名         · 公私钥配对
# 命名不规范时（acme.sh）就地补一份 <SSL_ROOT>/<域名>/private.key。
# 返回 0=可用目录（stdout），1=没有该域名的证书，2=有证书但不覆盖域名/不配对。
CERT_SSL_ROOT="${CERT_SSL_ROOT:-/etc/ssl}"
CERT_ACME_ROOT="${CERT_ACME_ROOT:-/root/.acme.sh}"

cert_pair_ok() {   # 证书与私钥是否配对（没有 openssl 时不阻塞）
    local crt="${1:-}" key="${2:-}" a b
    [[ -s "$crt" && -s "$key" ]] || return 1
    command -v openssl >/dev/null 2>&1 || return 0
    a=$(openssl x509 -in "$crt" -noout -pubkey 2>/dev/null | openssl md5 2>/dev/null | awk '{print $NF}')
    b=$(openssl pkey -in "$key" -pubout 2>/dev/null | openssl md5 2>/dev/null | awk '{print $NF}')
    [[ -n "$a" && "$a" == "$b" ]]
}

find_cert_dir() {
    local d="${1:-}" c crt key bad=""
    [[ -n "$d" ]] || return 1
    for c in "$CERT_DIR" "${CERT_SSL_ROOT}/$d" "${CERT_SSL_ROOT}/${d%%.*}" "${CERT_ACME_ROOT}/${d}_ecc"; do
        crt="$c/fullchain.cer"
        [[ -f "$crt" ]] || continue
        key="$c/private.key"; [[ -f "$key" ]] || key="$c/$d.key"
        [[ -f "$key" ]] || continue
        cert_covers_host "$crt" "$d" || { bad="${bad:-$crt}"; continue; }
        cert_pair_ok "$crt" "$key" || { bad="${bad:-$crt}"; continue; }
        if [[ "$key" != "$c/private.key" ]]; then
            install -d -m 755 "${CERT_SSL_ROOT}/$d" 2>/dev/null || return 1
            install -m 644 "$crt" "${CERT_SSL_ROOT}/$d/fullchain.cer" || return 1
            install -m 640 -g caddy "$key" "${CERT_SSL_ROOT}/$d/private.key" 2>/dev/null \
                || install -m 600 "$key" "${CERT_SSL_ROOT}/$d/private.key" || return 1
            c="${CERT_SSL_ROOT}/$d"
        fi
        printf '%s\n' "$c"; return 0
    done
    [[ -n "$bad" ]] && echo -e "${YELLOW}证书校验未通过：${bad}（域名不匹配或公私钥不成对）${PLAIN}" >&2
    [[ -n "$bad" ]] && return 2
    return 1
}

# 把一份证书装进目标目录，统一成 fullchain.cer + private.key（唯一改权限的地方）
install_cert_to() {
    local src="${1:-}" dst="${2:-}"
    [[ -f "$src/fullchain.cer" && -f "$src/private.key" && -n "$dst" ]] || return 1
    mkdir -p "$dst" || return 1
    install -m 644 "$src/fullchain.cer" "$dst/fullchain.cer" || return 1
    install -m 640 -g caddy "$src/private.key" "$dst/private.key" 2>/dev/null \
        || install -m 600 "$src/private.key" "$dst/private.key" || return 1
}

site_file_for() {
    local d="${1//./\\.}" f hits=()
    local dir="${CADDY_SITES_DIR:-/etc/caddy/sites}" main="${CADDYFILE:-/etc/caddy/Caddyfile}"
    for f in "$dir"/*.caddy "$main"; do
        [[ -f "$f" ]] || continue
        grep -qE "^[[:space:]]*(https?://)?${d}(:[0-9]+)?[[:space:]]*\{" "$f" && hits+=("$f")
    done
    (( ${#hits[@]} )) || return 1
    printf '%s\n' "${hits[0]}"
}

# 站点块里显式 tls 指向的证书是否可用。返回 0 = 没写 tls（Caddy 自管，无法判断）或可用；
# 返回 1 并把原因打到 stdout。站点是 Reality 的回落目标，证书坏了等于所有客户端握手失败。
site_cert_problem() {
    local file="${1:-}" domain="${2:-}" crt="" key=""
    [[ -f "$file" && -n "$domain" ]] || return 0
    read -r crt key < <(awk '/^[[:space:]]*tls[[:space:]]/{print $2, $3; exit}' "$file")
    [[ -n "${crt:-}" ]] || return 0
    [[ -f "$crt" && -n "${key:-}" && -f "$key" ]] || { printf '证书或私钥文件缺失: %s\n' "$crt"; return 1; }
    cert_covers_host "$crt" "$domain" || { printf '证书不覆盖 %s\n' "$domain"; return 1; }
    cert_pair_ok "$crt" "$key" || { printf '证书与私钥不配对: %s\n' "$crt"; return 1; }
    openssl x509 -in "$crt" -noout -checkend 0 >/dev/null 2>&1 || { printf '证书已过期: %s\n' "$crt"; return 1; }
    return 0
}


# 外部伪装域名必须支持 TLS 1.3 + h2，否则 Reality 握手失败但配置看起来正常
probe_external_sni() {
    local d="$1"
    timeout 8 openssl s_client -connect "${d}:443" -servername "$d" -tls1_3 -alpn h2 </dev/null 2>/dev/null \
        | grep -q "ALPN protocol: h2"
}

# 证书是否覆盖某个域名（含通配符）。没有 openssl 时不阻塞流程。
cert_covers_host() {
    local cert="$1" host="$2"
    [[ -f "$cert" && -n "$host" ]] || return 1
    command -v openssl >/dev/null 2>&1 || return 0
    openssl x509 -in "$cert" -noout -checkhost "$host" 2>/dev/null | grep -q "does match"
}

sync_hy2_cert() {
    local d="${1:-}" src rc=0
    [[ -n "$d" ]] || return 1
    src=$(find_cert_dir "$d") || rc=$?
    if [[ "$rc" -eq 2 ]]; then return 2; fi
    if [[ "$rc" -ne 0 || -z "$src" ]]; then return 1; fi
    [[ "$src" == "$CERT_DIR" ]] && return 0        # 已就位
    install_cert_to "$src" "$CERT_DIR"
}


# 把大写 env 变量搬进 write_env_config 需要的变量名
sync_env_locals() {
    node_prefix="$NODE_PREFIX"
    # 唯一连接地址，安装期定死：CONNECT_HOST（老 env 没有该键时退回 SERVER_IP）。
    # 渲染期不做任何「域名优先 / 解析 / 回退」——地址只有一处来源，域名只用于 TLS。
    server_ip="${CONNECT_HOST:-$SERVER_IP}"
    vl_port="$VL_PORT"; vl_sni="$VL_SNI"; user_uuid="$VL_UUID"
    vl_privkey="$VL_PRIVKEY"; vl_pubkey="$VL_PUBKEY"; vl_shortid="$VL_SHORTID"
    hy_domain="${HY_DOMAIN:-}"
    # target_host 只给 Caddy 订阅端点与证书用，绝不作为节点 server
    target_host="${TARGET_HOST:-$server_ip}"
    hy_port="$HY_PORT"; hy_password="$HY_PASS"
    sub_port="$SUB_PORT"
    sub_token="$SUB_TOKEN"
}

# 出口连通性自检 + 结果播报（三态）
report_exit_health() {
    exit_health_check "${1:-1}"
    case $? in
        0) echo -e "${GREEN}✓ 出站连通性正常${PLAIN}" ;;
        1) echo -e "${RED}✗ 出站连不通${PLAIN}"
           echo -e "${YELLOW}  检查落地机与端口放行${PLAIN}" ;;
        2) echo -e "${YELLOW}⚠ 出站 IP 与落地机不一致（对方可能也在中转）${PLAIN}" ;;
    esac
}

# 保存出口参数 → 重建配置 → 重载服务（菜单里三个入口共用）
apply_exit_reload() {
    sync_env_locals
    write_env_config || return 1
    render_set || return 1
    sync_env_locals
    render_and_reload
}

# 按 env.conf 里冻结的集合写 config.json。集合是安装期常量，这里只读不判断开关。
render_set() {
    local vl_p="" hy_p=""
    proto_in_set reality && vl_p="$VL_PORT"
    proto_in_set hy2 && hy_p="$HY_PORT"
    # 翻转不落库：VL_SNI 在本机 Caddy 里有站点块 → 回落 127.0.0.1:FLIP_PORT，
    # 否则直接用该域名（外部 SNI）。只有这一个判据。
    local hs="${VL_SNI:-}" hsp="443"
    if proto_in_set reality && [[ -n "${VL_SNI:-}" ]] && site_file_for "$VL_SNI" >/dev/null 2>&1; then
        hs="127.0.0.1"; hsp="$FLIP_PORT"
    fi
    write_singbox_config "$vl_p" "${VL_SNI:-}" "${VL_UUID:-}" "${VL_PRIVKEY:-}" "${VL_SHORTID:-}" \
        "$hy_p" "${HY_PASS:-}" "$hs" "$hsp"
}

# ---------------------------------------------------------------- 安装期的协议检查
# 协议集合冻结后，这两个函数是「启用某协议」唯一剩下的检查入口：只在 install_node
# 里调用，运行期没有第二次机会（要改就重跑安装）。两者都只检查、不写配置。

# Reality 的伪装目标必须可用：本机站点（证书有效且 Reality 只能占 443）或外部 SNI。
# 通过时不记录任何状态：翻转目标恒为 VL_SNI 的站点块（由 site_file_for 现场解析）。
reality_target_check() {
    local port="$1" sni="$2" site="" why=""
    if site=$(site_file_for "$sni"); then
        # 站点是 Reality 的回落目标：它出示的证书坏了，所有客户端握手都会失败，
        # 而配置、进程、订阅看起来全绿。显式 tls 的站点能在启用前就判掉。
        if ! why=$(site_cert_problem "$site" "$sni"); then
            echo -e "${RED}✗ 本机站点 ${site} 的证书不可用：${why}${PLAIN}"
            echo -e "${YELLOW}  站点是 Reality 的回落目标，证书坏了会让所有客户端握手失败，已中止${PLAIN}"
            echo -e "${YELLOW}  续期或重签该域名的证书后重跑安装${PLAIN}"
            return 1
        fi
        # 有本机站点时，只能把站点搬到回环、由 Reality 在 443 上代它回落。
        # Reality 换到非 443 端口时 443 会彻底空着，站点从此在公网消失（比不伪装更可疑）。
        # 宁可直接拒绝，也不做这种「成功了一半」的迁移。
        if [[ "$port" != "443" ]]; then
            echo -e "${RED}✗ ${sni} 在本机有站点（${site}），Reality 只能监听 443 才能让它继续对外服务${PLAIN}"
            echo -e "${YELLOW}  二选一：① Reality 端口用 443；② 伪装域名换成外部借壳域名（如 www.icloud.com）${PLAIN}"
            return 1
        fi
        echo -e "${GREEN}✓ 本机站点 ${site} 作为回落目标（${FLIP_PORT}）${PLAIN}"
        return 0
    fi
    echo -e "${YELLOW}本机没有 ${sni} 的站点，按外部伪装域名校验 TLS 1.3 + h2 ...${PLAIN}"
    if ! probe_external_sni "$sni"; then
        echo -e "${RED}✗ ${sni} 不支持 TLS 1.3 + h2 或不可达${PLAIN}"
        echo -e "${YELLOW}  换一个域名；或装完后用菜单「伪装站点」为该域名建站，"
        echo -e "  它会自动把 Reality 的伪装域名切过去（客户端需重拉订阅）${PLAIN}"
        return 1
    fi
    echo -e "${GREEN}✓ 外部伪装域名可用${PLAIN}"
    echo -e "${GRAY}  装完后可以用自有域名建站替换它：菜单「伪装站点」→ 输入域名，"
    echo -e "  会提示一次 SNI 变更（客户端需重拉订阅），确认后自动切换${PLAIN}"
}

# Hy2 证书必须覆盖该域名。证书模式不可中途切换：找不到就中止，不回退自签
# （回退的后果是「域名客户端全部 x509 失败，而日志说节点可用」）。
hy2_cert_sync() {
    local domain="${1:-}" rc=0
    [[ -n "$domain" ]] || return 0        # IP 自签模式：CERT_DIR 里就是要用的自签证书
    sync_hy2_cert "$domain" || rc=$?
    if [[ "$rc" -eq 2 ]]; then
        echo -e "${RED}证书与域名不匹配，已中止安装（换证书或改域名后重试）${PLAIN}"
        return 1
    fi
    if [[ "$rc" -ne 0 ]]; then
        echo -e "${RED}✗ 没有 ${domain} 的可用证书，已中止安装${PLAIN}"
        echo -e "${YELLOW}  证书模式不可中途切换：先让本机拥有该域名的证书（重跑安装，或菜单「伪装站点」建站时自动签发）${PLAIN}"
        return 1
    fi
    echo -e "${GREEN}✓ 已同步 ${domain} 的证书${PLAIN}"
}

menu_sub_module() {
    if [[ ! -f "$ENV_FILE" ]]; then
        echo -e "${RED}未检测到已安装的配置，请先运行选项 5 重新安装 Simple-Box！${PLAIN}"
        read -r -p "按回车键返回..." dummy || true
        return 0
    fi
    load_env

    while true; do
        [ -t 1 ] && clear
        echo -e "
${GRAY}================= Clash 订阅地址配置 =================${PLAIN}"
        echo -e " 1. 重置并更新 Clash 订阅地址参数"
        echo -e " 2. 重置并更新节点名称前缀"
        echo -e " 3. 自有域名直连设置（可选）"
        echo -e " 0. 返回主菜单"
        echo -e "${GRAY}======================================================${PLAIN}"
        local opt=""
        ask "请输入选项 [0-3]: " opt
        [[ "$ASK_EOF" == "1" ]] && break
        case "$opt" in
            1)
                echo -e "\n${YELLOW}=== Clash 订阅地址参数 ===${PLAIN}"
                local sub_port
                while true; do
                    ask_trim "请输入新的订阅监听端口 [默认: ${CYAN}${SUB_PORT}${PLAIN}]: " "${SUB_PORT}" sub_port
                    # stdin 关闭时必须退出：否则空端口 → 校验失败 → continue 无限刷屏
                    [[ "${ASK_EOF:-0}" == "1" ]] && return 0
                    if ! validate_port "$sub_port"; then
                        echo -e "${RED}端口非法，请重新输入。${PLAIN}"; continue
                    fi
                    [[ "$sub_port" == "$SUB_PORT" ]] && break
                    check_port_conflict "$sub_port" "tcp" "sub" && break
                done

                local rotate_token=""
                ask "是否同时刷新订阅 Token (旧链接将立即 404 作废)？[y/N]: " rotate_token
                rotate_token=$(trim_string "$rotate_token")

                local old_token="$SUB_TOKEN"
                local new_token="$SUB_TOKEN"
                if [[ "${rotate_token,,}" == "y" ]]; then
                    new_token=$(openssl rand -hex 12)
                    [[ -n "${old_token:-}" ]] && rm -rf "${WEB_DIR:?}/${old_token:?}"
                    mkdir -p "${WEB_DIR}/${new_token}"
                    echo -e "${YELLOW}Token 已轮换为新路径，旧 Token 链接已销毁。${PLAIN}"
                fi

                SUB_PORT="$sub_port"
                SUB_TOKEN="$new_token"
                # 证书模式以 env.conf 持久化的 CERT_MODE 为准（安装时确定，运行期不可变；
                # 订阅里的 skip-cert-verify 与 scheme 都由它派生）
                set_env_scene
                sub_token="$new_token"
                if ! write_env_config; then
                    echo -e "${RED}订阅参数写入失败，配置未变更。${PLAIN}"
                    read -r -p "按回车键返回..." dummy || true
                    continue
                fi

                regen_subscription "$new_token"

                setup_caddy_subscription "$target_host" "$new_token" "$SUB_PORT" "$CERT_MODE"
                # setup_caddy_subscription 末尾已 reload，此处只补监听校验
                verify_caddy_listening "$SUB_PORT" || true

                echo -e "\n${GREEN}✓ 在线订阅地址已成功更新！${PLAIN}"
                echo -e "当前在线订阅（Shadowrocket）: ${CYAN}$(sub_scheme)://${target_host}:${SUB_PORT}/${new_token}/links.txt${PLAIN}"
                echo -e "当前在线订阅（Clash/Mihomo）: ${CYAN}$(sub_scheme)://${target_host}:${SUB_PORT}/${new_token}/config.yaml${PLAIN}"
                echo -e "${YELLOW}提示: 订阅参数已更新，请在客户端 (如 ClashX.Meta) 中修改端口或更新订阅 URL。${PLAIN}"
                read -r -p "按回车键返回..." dummy || true
                load_env
                ;;
            2)
                echo -e "\n${YELLOW}=== 重置节点名称前缀 ===${PLAIN}"
                echo -e "${CYAN}前缀用于节点显示名，如 HK-TCP、US-UDP。${PLAIN}"
                echo -e "${CYAN}会过滤引号、逗号、井号、冒号与反斜杠，避免破坏 YAML 与分享链接。${PLAIN}"
                local new_prefix=""
                while true; do
                    ask_trim "请输入节点名称前缀 [当前: ${CYAN}${NODE_PREFIX:-Node}${PLAIN}]: " "${NODE_PREFIX:-Node}" new_prefix
                    [[ "${ASK_EOF:-0}" == "1" ]] && return 0
                    new_prefix=$(printf '%s' "$new_prefix" | tr -d '\"'"'"',#:\\')
                    if [[ -z "$new_prefix" ]]; then
                        echo -e "${RED}前缀不能为空（过滤特殊字符后为空），请重新输入。${PLAIN}"; continue
                    fi
                    break
                done

                set_env_scene "$new_prefix"

                if ! write_env_config; then
                    echo -e "${RED}节点前缀写入失败，配置未变更。${PLAIN}"
                    read -r -p "按回车键返回..." dummy || true
                    continue
                fi

                regen_subscription

                echo -e "\n${GREEN}✓ 节点名称前缀已更新为: ${new_prefix}${PLAIN}"
                echo -e "提示: 订阅链接保持不变，客户端点击「更新订阅」即可同步新节点名。"
                read -r -p "按回车键返回..." dummy || true
                load_env
                ;;
            3)
                echo -e "\n${YELLOW}=== 自有域名直连 ===${PLAIN}"
                echo -e "${CYAN}填了之后，客户端配置会把这些后缀的流量直连，不绕代理。${PLAIN}"
                echo -e "${CYAN}典型用途：自建 DERP 中继、管理面板、订阅分发、SSH。${PLAIN}"
                echo -e "${CYAN}留空表示不插入任何直连规则（不影响节点本身）。${PLAIN}"
                echo -e "当前设置: ${CYAN}${DIRECT_SUFFIXES:-（未设置）}${PLAIN}"
                local suffixes_input=""
                ask "请输入域名后缀（空格分隔，输入 - 清空，回车保持不变）: " suffixes_input
                if [[ -z "$suffixes_input" ]]; then
                    echo -e "${GRAY}保持不变。${PLAIN}"
                    read -r -p "按回车键返回..." dummy || true
                    continue
                fi
                [[ "$suffixes_input" == "-" ]] && suffixes_input=""
                DIRECT_SUFFIXES=$(clean_suffixes "$suffixes_input")

                set_env_scene

                if ! write_env_config; then
                    echo -e "${RED}写入失败，配置未变更。${PLAIN}"
                    read -r -p "按回车键返回..." dummy || true
                    continue
                fi

                regen_subscription

                echo -e "\n${GREEN}✓ 自有域名直连设置已保存${PLAIN}"
                if [[ -n "$DIRECT_SUFFIXES" ]]; then
                    echo -e " 将直连: ${CYAN}${DIRECT_SUFFIXES}${PLAIN}"
                else
                    echo -e " 已清空: 订阅配置不插入任何直连规则。"
                fi
                echo -e "${YELLOW}提示: 客户端点击「更新订阅」即可同步。${PLAIN}"
                read -r -p "按回车键返回..." dummy || true
                load_env
                ;;
            0) break ;;
            *) echo -e "${RED}无效选项${PLAIN}"; sleep 1 ;;
        esac
    done
}

# 6. sing-box 内核管理独立模块 (合并启停、更新、日志)
menu_singbox_manage() {
    while true; do
        [ -t 1 ] && clear
        echo -e "\n${GRAY}====================== 内核管理 ======================${PLAIN}"
        echo -e " 1. 重启 / 启动 sing-box 服务"
        echo -e " 2. 检查并更新 sing-box 内核"
        echo -e " 3. 查看实时运行日志"
        echo -e " 0. 返回主菜单"
        echo -e "${GRAY}==========================================================${PLAIN}"
        local opt=""
        ask "请输入选项 [0-3]: " opt
        [[ "$ASK_EOF" == "1" ]] && break
        case "$opt" in
            1)
                if systemctl is-active --quiet sing-box 2>/dev/null; then
                    systemctl restart sing-box 2>/dev/null && echo -e "\n${GREEN}✓ sing-box 服务已成功平滑重启！${PLAIN}" || echo -e "\n${RED}重启失败${PLAIN}"
                else
                    systemctl start sing-box 2>/dev/null && echo -e "\n${GREEN}✓ sing-box 服务已成功启动！${PLAIN}" || echo -e "\n${RED}启动失败${PLAIN}"
                fi
                echo ""
                read -r -p "按回车键继续..." dummy || true
                ;;
            2)
                update_singbox_core || true
                read -r -p "按回车键返回..." dummy || true
                ;;
            3)
                echo -e "\n正在获取 sing-box 最近 40 行运行日志：\n"
                journalctl -u sing-box -o cat -n 40 --no-pager || true
                echo ""
                read -r -p "按回车键返回..." dummy || true
                ;;
            0) break ;;
            *) echo -e "${RED}无效选项${PLAIN}"; sleep 1 ;;
        esac
    done
}

# ---------------------------------------------------------------- 站点翻转
# 把某个域名的站点块在「公网 443」与「127.0.0.1:9443」之间搬动（on / off）。
# 目标只有一处来源：该域名的站点文件。没有站点（外部 SNI）时什么都不做、返回 0。
flip_site() {
    local mode="${1:-}" domain="${2:-}" site port="$FLIP_PORT"
    [[ "$mode" == "on" || "$mode" == "off" ]] && [[ -n "$domain" ]] || return 1
    site=$(site_file_for "$domain" 2>/dev/null) || return 0
    local backup; backup=$(mktemp /tmp/caddy-site.XXXXXX)
    cp -f "$site" "$backup" || return 1
    if ! flip_transform "$site" "$domain" "$port" "$mode"; then
        cp -f "$backup" "$site"; rm -f "$backup"
        echo -e "${RED}✗ 站点块首行无法识别（需写成 ${domain} { 或 ${domain}:端口 {），已还原文件${PLAIN}"
        return 1
    fi
    if ! caddy validate --config "${CADDYFILE:-/etc/caddy/Caddyfile}" >/dev/null 2>&1; then
        cp -f "$backup" "$site"; rm -f "$backup"
        echo -e "${RED}✗ Caddy 配置校验失败，已还原站点文件${PLAIN}"
        return 1
    fi
    rm -f "$backup"
    # 用 reload 而不是 restart：连续翻转/建站会撞 systemd 的 start-limit-hit（5 次/10 秒）
    reload_caddy_safe
}

# 把占着公网端口的 Caddy 站点搬到 127.0.0.1:<port>，给 Reality 让出端口。
# 失败会尝试还原站点文件和服务；返回 0 表示「端口已腾出且站点在回环上仍能提供 HTTPS」。
site_handover_to_loopback() {
    local site="${1:-}" domain="${2:-}" port="${3:-9443}"
    [[ -f "$site" && -n "$domain" ]] || return 1
    flip_transform "$site" "$domain" "$port" on || return 1
    local ok=1
    caddy validate --config "${CADDYFILE:-/etc/caddy/Caddyfile}" >/dev/null 2>&1 || ok=0
    if [[ "$ok" == "1" ]]; then
        reload_caddy_safe >/dev/null 2>&1 || ok=0
    fi
    if [[ "$ok" == "1" ]]; then
        sleep 1
        curl -sk -o /dev/null -m 8 --resolve "${domain}:${port}:127.0.0.1" "https://${domain}:${port}/" || ok=0
    fi
    if [[ "$ok" != "1" ]]; then
        flip_transform "$site" "$domain" "$port" off >/dev/null 2>&1 || true
        reload_caddy_safe >/dev/null 2>&1 || true
        return 1
    fi
    return 0
}


# 纯文件变换（可单测）：只改站点块的监听地址与 bind，不动其它内容
# 块首行按「行首 + 域名 + 可选 scheme/端口 + {」匹配，绝不裸子串替换：
#   裸 replace("domain {", ...) 会漏掉 `domain:443 {` / `https://domain {` 两种写法
#   （此时 site_file_for 已经命中、校验也通过，但文件一字未改 → 443 仍被 Caddy 占着，
#    紧接着 sing-box restart 报 bind: address already in use，节点当场死掉），
#   也会误改 `sub.domain {` 里的子串。匹配不到就返回 2，由调用方还原并报错。
flip_transform() {
    python3 - "$1" "$2" "$3" "$4" <<'PYEOF'
import sys, pathlib, re
site, domain, port, mode = sys.argv[1:5]
p = pathlib.Path(site); s = p.read_text()
d = re.escape(domain)
head = re.compile(r"^(?P<indent>[ \t]*)(?:https?://)?" + d + r"(?::[0-9]+)?[ \t]*\{", re.M)
flipped_addr = "https://%s:%s {" % (domain, port)
on_head = re.compile(r"^(?P<indent>[ \t]*)https://" + d + r":" + re.escape(port) + r"[ \t]*\{", re.M)

if mode == "on":
    if flipped_addr in s:
        print("already flipped"); sys.exit(0)
    m = head.search(s)
    if not m:
        sys.stderr.write("找不到 %s 的站点块首行（写成 %s { 或 %s:端口 { 均可）\n" % (domain, domain, domain))
        sys.exit(2)
    new_head = m.group("indent") + flipped_addr
    rest = s[m.end():]
    if "bind 127.0.0.1" in s:
        s = s[:m.start()] + new_head + rest
    else:
        s = s[:m.start()] + new_head + "\n\tbind 127.0.0.1" + rest
else:
    m = on_head.search(s)
    if not m:
        print("already plain"); sys.exit(0)
    rest = s[m.end():]
    # 只摘掉块首行后面紧跟的那一行 bind，不碰用户自己写的其它 bind
    rest = re.sub(r"^\n[ \t]*bind 127\.0\.0\.1[ \t]*(?=\n|$)", "", rest, count=1)
    s = s[:m.start()] + m.group("indent") + domain + " {" + rest
p.write_text(s)
PYEOF
}

# 从订阅 URL（provider.yaml）导入出口参数；打印 KEY<TAB>VALUE 供白名单赋值
# $2 = 槽位号：统一输出 EXIT<n>_TYPE/SERVER/PORT/PASS/SNI/METHOD。
# 优先导入 Hysteria2 节点，其次 SS-2022（仅 2022-blake3-aes-128-gcm）。
exit_parse_url() {
    local url="${1:-}" slot="${2:-1}"
    local body
    # 先按证书校验取；失败才降级 -k（落地机用 IP 自签时只能这样）。降级必须留痕：
    # 这条回退路径意味着内容可能来自中间人，后面还有一层字段白名单校验兜底。
    local _crc=0
    body=$(curl -fsS -m 20 "$url" 2>/dev/null) || _crc=$?
    if (( _crc != 0 )); then
        # 只有证书错误才降级 -k（51 证书无效 / 60 本地 CA 无法验证）。404、超时、
        # DNS 失败重试也不会成功，只会让用户白等第二次 20 秒并被误导成证书问题。
        if (( _crc == 51 || _crc == 60 )); then
            echo -e "${YELLOW}证书校验未通过（curl ${_crc}），改为跳过校验重试（内容可能被篡改）${PLAIN}" >&2
            body=$(curl -fsSk -m 20 "$url" 2>/dev/null) || return 1
        else
            echo -e "${YELLOW}拉取订阅失败（curl ${_crc}）${PLAIN}" >&2
            return 1
        fi
    fi
    local tmpf; tmpf=$(mktemp /tmp/exitimport.XXXXXX)
    TMP_CLEANUP+=("$tmpf")
    printf '%s' "$body" > "$tmpf"
    local out
    out=$(python3 - "$tmpf" "$slot" <<'PY'
import sys
lines = open(sys.argv[1]).read().splitlines()
blocks, cur = [], None
for ln in lines:
    if ln.strip().startswith("- name:"):
        if cur: blocks.append(cur)
        cur = {"__name": ln.split(":", 1)[1].strip().strip('"')}
        continue
    if cur is None:
        continue
    st = ln.strip()
    if st.startswith("reality-opts:"):
        cur["__reality"] = True
        continue
    if ":" in st and not st.startswith("#"):
        k, v = st.split(":", 1)
        cur.setdefault(k.strip(), v.strip().strip('"'))
if cur: blocks.append(cur)

def pick(t):
    for b in blocks:
        if b.get("type") == t: return b
    return None

b = pick("hysteria2")
ptype = "hy2"
if not b:
    b = pick("shadowsocks")
    ptype = "ss2022"
if b:
    _slot = sys.argv[2] if len(sys.argv) > 2 and sys.argv[2] else "1"
    pairs = [(f"EXIT{_slot}_TYPE", ptype),
             (f"EXIT{_slot}_SERVER", b.get("server", "")),
             (f"EXIT{_slot}_PORT", b.get("port", "")),
             (f"EXIT{_slot}_PASS", b.get("password", ""))]
    if ptype == "ss2022":
        method = b.get("method") or b.get("cipher") or ""
        if method != "2022-blake3-aes-128-gcm":
            sys.exit(1)
        pairs.append((f"EXIT{_slot}_METHOD", method))
    else:
        pairs.append((f"EXIT{_slot}_SNI", b.get("sni") or b.get("server", "")))
    for k, v in pairs:
        print(f"{k}\t{v}")
    sys.exit(0)
sys.exit(1)
PY
)
    local rc=$?
    rm -f "$tmpf"
    [[ $rc -eq 0 ]] || return $rc

    # 字段白名单校验：内容来自远端（且可能走的是 -k），不合格就整条拒绝，
    # 不让它进 env.conf / sing-box 配置。
    local k v
    while IFS=$'\t' read -r k v; do
        [[ -n "$k" ]] || continue
        case "$k" in
            *_PORT)
                [[ "$v" =~ ^[0-9]{1,5}$ ]] && (( 10#$v >= 1 && 10#$v <= 65535 )) || {
                    echo -e "${RED}导入失败：${k} 不是合法端口（1-65535）${PLAIN}" >&2; return 1; } ;;
            *_SERVER|*_SNI)
                valid_host_or_ip "$v" || {
                    echo -e "${RED}导入失败：${k} 不是合法域名或 IPv4${PLAIN}" >&2; return 1; } ;;
            *_PASS)
                v=$(printf '%s' "$v" | tr -d '\000-\037')
                [[ -n "$v" ]] || { echo -e "${RED}导入失败：密码为空${PLAIN}" >&2; return 1; } ;;
            *_TYPE)
                case "$v" in
                    hy2|ss2022|ss|shadowsocks) v=$(exit_type_canon "$v") ;;
                    *) echo -e "${RED}导入失败：不支持的出口协议 ${v}${PLAIN}" >&2; return 1 ;;
                esac ;;
            *_METHOD)
                [[ "$v" == "$EXIT_SS_METHOD" ]] || {
                    echo -e "${RED}导入失败：只支持 SS-2022 ${EXIT_SS_METHOD}${PLAIN}" >&2; return 1; } ;;
            *) continue ;;
        esac
        printf '%s\t%s\n' "$k" "$v"
    done <<< "$out"
}

# 出口生效性自检：起临时 socks 走该槽的出口，看出口 IP 是否符合预期
# 返回 0=正常 1=连不通 2=IP 不符
exit_health_check() {
    local n="${1:-1}" port=11080 tmp got want out_tag
    out_tag="$(exit_slot_tag "$n" out)"
    exit_slot_env "$n"
    tmp=$(mktemp /tmp/exitprobe.XXXXXX.json)
    python3 - "$CONF_FILE" "$tmp" "$port" "$out_tag" <<'PY' || { rm -f "$tmp"; return 1; }
import json, sys
d = json.load(open(sys.argv[1]))
out = [o for o in d.get("outbounds", []) if o.get("tag") == sys.argv[4]]
if not out:
    sys.exit(1)
cfg = {"log": {"level": "error"},
       "inbounds": [{"type": "socks", "tag": "in", "listen": "127.0.0.1", "listen_port": int(sys.argv[3])}],
       "outbounds": out}
json.dump(cfg, open(sys.argv[2], "w"))
PY
    /usr/local/bin/sing-box run -c "$tmp" >/dev/null 2>&1 &
    local pid=$!
    sleep 2
    got=$(curl -s -m 15 --socks5-hostname "127.0.0.1:${port}" https://api.ipify.org 2>/dev/null || true)
    kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; rm -f "$tmp"
    [[ -n "$got" ]] || return 1
    want=$(getent hosts "${SE_SERVER:-}" | awk '{print $1}' | head -1)
    [[ -n "$want" ]] || return 0
    [[ "$got" == "$want" ]] && return 0
    printf '%s %s\n' "$got" "$want" > /tmp/exitprobe.result
    return 2
}

# ==================== 8. 伪装站点（BYO 静态站） ====================
# 让 Reality 的回落目标从「借来的外部站点」变成「本机真实存在的小站」：
# 证书、域名、内容、IP 四者自洽，探测者看到的是一个正常运营的垂直小站。
# 站点由 camo-site.py 生成：纯静态、无 JS、无外部字体、无图片、全站 noindex。

CAMO_ROOT="${CAMO_ROOT:-/var/www}"
CAMO_PY="${CAMO_PY:-/usr/local/share/simple-box/camo-site.py}"
CAMO_URL="${CAMO_URL:-${SCRIPT_URL%/*}/camo/camo-site.py}"

# 纯函数：Caddy 站点块（test-regression.sh 覆盖）
camo_caddy_block() {
    local domain="${1:-}" root="${2:-}" cert="${3:-}"
    [[ -n "$domain" && -n "$root" ]] || return 1
    printf '# 伪装站点（simbo 生成，全站 noindex）\n'
    printf '%s {\n' "$domain"
    printf '\troot * %s\n' "$root"
    if [[ -n "$cert" ]]; then
        printf '\ttls %s/fullchain.cer %s/private.key\n' "$cert" "$cert"
    fi
    printf '\tencode gzip\n'
    printf '\theader {\n\t\tX-Robots-Tag "noindex, nofollow"\n\t\t-Server\n\t}\n'
    printf '\thandle_errors {\n\t\trewrite * /404.html\n\t\tfile_server\n\t}\n'
    printf '\tfile_server\n}\n'
}

# 生成器落地：优先用已安装版本，否则从仓库拉一份并做语法校验
ensure_camo_generator() {
    if [[ -s "$CAMO_PY" ]]; then printf '%s\n' "$CAMO_PY"; return 0; fi
    mkdir -p "$(dirname "$CAMO_PY")" 2>/dev/null || true
    local tmp="${CAMO_PY}.dl.$$"
    if curl -fsSL --max-time 25 "$CAMO_URL" -o "$tmp" 2>/dev/null \
        && [[ -s "$tmp" ]] \
        && python3 -c 'import ast,sys;ast.parse(open(sys.argv[1]).read())' "$tmp" 2>/dev/null; then
        mv -f "$tmp" "$CAMO_PY"
        chmod 755 "$CAMO_PY"
        printf '%s\n' "$CAMO_PY"
        return 0
    fi
    rm -f "$tmp"
    return 1
}

# 域名 → 内容源的确定性映射（同一个域名每次都是同一个源）

# 内容源：1-4 显式选择，空输入随机（与版式「回车=自动」一致）
pick_camo_source() {
    case "${1:-}" in
        "") shuf -n1 -e eso wikimedia w3c bhl ;;
        1) echo eso ;;
        2) echo wikimedia ;;
        3) echo w3c ;;
        4) echo bhl ;;
        *) return 1 ;;
    esac
}

# 生成 / 重建站点，并挂到 Caddy；Reality 在跑就同步翻转成 127.0.0.1:FLIP_PORT
build_camo_site() {
    local domain="$1" source="$2" style="${3:-}"
    local gen dir caddy_file cert switch_sni=0 ans
    # Reality 在跑时 443 归 sing-box。给「不是当前伪装域名」的域名建站时，站本身
    # 只能先挂在回环上；要让它真正对外，必须把 Reality 的伪装域名一起切过去。
    # 以前这里直接拒绝，于是安装（没有站点只能选外部域名）与建站互相死锁：
    # 安装要求先有站点，建站又要求先改 VL_SNI。现在改成确认后一次做完。
    if [[ -f "$CONF_FILE" ]] && set_has "vless-reality-in" && [[ "$domain" != "${VL_SNI:-}" ]]; then
        echo -e "${YELLOW}Reality 当前用 ${VL_SNI:-} 作伪装域名，${domain} 还不是它的回落目标。${PLAIN}"
        echo -e "${YELLOW}继续会把 Reality 的伪装域名切换成 ${domain}：${PLAIN}"
        echo -e "${GRAY}  · 证书走 DNS-01，不依赖 443，但域名要能解析${PLAIN}"
        echo -e "${RED}  · 所有客户端必须重新拉订阅（SNI 变了，旧订阅会握手失败）${PLAIN}"
        ask "继续切换？(y/N): " ans
        [[ "${ans,,}" == "y" ]] || { echo -e "${GRAY}已取消，未做任何改动${PLAIN}"; return 1; }
        switch_sni=1
    fi
    # 同一域名已有站点块时不能再写 camo-<域名>.caddy：Caddy 会因同一个地址出现两次而加载失败
    local _exist
    _exist=$(site_file_for "$domain" 2>/dev/null || true)
    if [[ -n "$_exist" && "$_exist" != "/etc/caddy/sites/camo-${domain}.caddy" ]]; then
        echo -e "${RED}✗ 本机已有 ${domain} 的站点配置：${_exist}${PLAIN}"
        echo -e "${YELLOW}  不再重复建站（会与它抢同一个地址）。要接管请先手工移除那份站点块${PLAIN}"
        return 1
    fi
    gen=$(ensure_camo_generator) || {
        echo -e "${RED}✗ 无法获取站点生成器（${CAMO_URL}）${PLAIN}"
        echo -e "${YELLOW}  节点本身不受影响，可稍后重试${PLAIN}"
        return 1
    }
    # 伪装站证书单独落 /etc/ssl/<域名>，并把 acme 续期目标也指到这里（issue_site_cert 负责）。
    # 接入域（HY_DOMAIN / TARGET_HOST）例外：那张证书由 CERT_DIR 统一供给 sing-box 与订阅站，
    # 不能再复制一份到 /etc/ssl，否则续期只会更新其中一处。
    if [[ -n "${HY_DOMAIN:-}" && ( "$domain" == "$HY_DOMAIN" || "$domain" == "${TARGET_HOST:-}" ) ]]; then
        cert=$(find_cert_dir "$domain" 2>/dev/null || true)
        [[ -n "$cert" ]] || {
            echo -e "${RED}✗ 接入域 ${domain} 的证书缺失，先重跑证书签发${PLAIN}"
            return 1
        }
    else
        issue_site_cert "$domain" || return 1
        cert="$CERT_SSL_ROOT/$domain"
    fi

    dir="${CAMO_ROOT}/${domain}"
    mkdir -p "$dir" || return 1
    local -a args=(--source "$source" --node "$(hostname -s)" --output "$dir")
    [[ -n "$style" ]] && args+=(--style "$style")
    echo -e "生成站点内容（${source}）..."
    if ! python3 "$gen" "${args[@]}"; then
        echo -e "${RED}✗ 站点生成失败（源站不可达或合格文章不足）${PLAIN}"
        return 1
    fi
    chmod -R a+rX "$dir" 2>/dev/null || true

    caddy_file="${CADDY_SITES_DIR:-/etc/caddy/sites}/camo-${domain}.caddy"
    mkdir -p "${CADDY_SITES_DIR:-/etc/caddy/sites}"
    camo_caddy_block "$domain" "$dir" "$cert" > "$caddy_file" || return 1

    if [[ -f "$CONF_FILE" ]] && set_has "vless-reality-in"; then
        flip_site on "$domain" || { echo -e "${RED}✗ Caddy 重载失败${PLAIN}"; return 1; }
    else
        reload_caddy_safe || { echo -e "${RED}✗ Caddy 重载失败${PLAIN}"; return 1; }
    fi

    # 自检：真的取到页面才算成功（配置写错 / 端口被占 都表现为「服务在跑但 404」）
    # 只有「Reality 在跑、站点已翻转」时才在回环高位端口上；否则站点就在公网 443
    local port="443" code="000"
    if [[ -f "$CONF_FILE" ]] && set_has "vless-reality-in"; then port="$FLIP_PORT"; fi
    sleep 1
    code=$(curl -s -o /dev/null -k -m 8 -w '%{http_code}' --resolve "${domain}:${port}:127.0.0.1" \
        "https://${domain}:${port}/" 2>/dev/null || echo 000)
    if [[ "$code" == "200" ]]; then
        echo -e "${GREEN}✓ 伪装站点已上线：https://${domain}/（回落端口 ${port}）${PLAIN}"
        echo -e "  目录: ${dir}   配置: ${caddy_file}"
        # 站点自检通过后才改 VL_SNI：先证实这个域名真的能服 200，再把 Reality
        # 的回落目标切过去。失败时站点留在回环上，VL_SNI 不动，旧节点继续可用。
        if [[ "$switch_sni" == "1" ]]; then
            local old_sni="${VL_SNI:-}"
            VL_SNI="$domain"
            # write_env_config 读的是小写场景变量（装配期契约），只改大写 VL_SNI
            # 不调 set_env_scene 会以「环境变量缺失」中止——这条路径曾经因此必失败。
            set_env_scene
            if ! write_env_config; then
                VL_SNI="$old_sni"; set_env_scene
                echo -e "${RED}✗ 写入 env 失败，VL_SNI 已回滚为 ${VL_SNI}（站点已建好）${PLAIN}"
                return 1
            fi
            if ! render_set; then
                # 配置没落盘：回滚 env，让磁盘状态与运行中的服务保持一致
                VL_SNI="$old_sni"; set_env_scene
                write_env_config >/dev/null 2>&1 || true
                echo -e "${RED}✗ 配置生成失败，VL_SNI 已回滚为 ${old_sni}（站点文件保留）${PLAIN}"
                return 1
            fi
            if ! render_and_reload; then
                # 配置已按新 SNI 落盘，此时回滚 env 只会造成「env 旧、配置新」的第二种错位
                echo -e "${RED}✗ env 已切到 ${domain}，但 sing-box 未成功重载${PLAIN}"
                echo -e "${YELLOW}  磁盘配置是新的，运行中的进程可能仍是旧的${PLAIN}"
                echo -e "${YELLOW}  先看 journalctl -u sing-box -n 30，修好后重跑菜单「伪装站点」重建${PLAIN}"
                return 1
            fi
            echo -e "${GREEN}✓ Reality 伪装域名已切换为 ${domain}（回落 ${FLIP_PORT}）${PLAIN}"
            echo -e "${RED}  所有客户端必须重新拉订阅：SNI 已变，旧订阅会握手失败${PLAIN}"
            if [[ -n "$old_sni" ]] && site_file_for "$old_sni" >/dev/null 2>&1; then
                echo -e "${GRAY}  旧域名 ${old_sni} 的站点仍在回环 ${FLIP_PORT} 上；Reality 不再回落它，${PLAIN}"
                echo -e "${GRAY}  如需继续对外服务，请给它单配端口或删除站点${PLAIN}"
            fi
        fi
    else
        echo -e "${YELLOW}⚠ 站点已生成但自检返回 HTTP ${code}${PLAIN}"
        echo -e "  排查: systemctl status caddy; ss -ltnp | grep :${port}"
        return 1
    fi
}

menu_camo() {
    local domain source style choice
    while true; do
        load_env
        [ -t 1 ] && clear
        echo -e "${GRAY}=================== 伪装站点 ===================${PLAIN}"
        echo -e "Reality 的回落目标用本机静态站（证书/域名/内容自洽），比借用外部站点更干净。"
        echo -e "${GRAY}------------------------------------------------${PLAIN}"
        local sites
        sites=$(find "$CAMO_ROOT" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | head -6 || true)
        if [[ -n "$sites" ]]; then
            echo -e "已生成："
            printf '%s\n' "$sites" | sed 's/^/  /'
            echo -e "${GRAY}------------------------------------------------${PLAIN}"
        fi
        echo -e " 1. 生成 / 重建站点"
        echo -e " 2. 删除站点"
        echo -e " 0. 返回主菜单"
        echo -e "${GRAY}------------------------------------------------${PLAIN}"
        read -r -p "请选择 [0-2]: " choice || return 0
        case "$choice" in
            1)
                read -r -p "域名 [${HY_DOMAIN:-}]: " domain || return 0
                domain="$(trim_string "${domain:-${HY_DOMAIN:-}}")"
                [[ -n "$domain" ]] || { echo -e "${RED}域名不能为空${PLAIN}"; continue; }
                validate_domain "$domain" || { echo -e "${RED}域名格式不合法${PLAIN}"; continue; }
                echo -e " 内容源: 1) ESO 天文  2) Wikimedia 开放知识  3) W3C 标准  4) BHL 自然史"
                read -r -p "内容源 [1-4]（回车=随机）: " source || return 0
                if ! source=$(pick_camo_source "$source"); then
                    echo -e "${RED}无效选项${PLAIN}"; continue
                fi
                echo -e "${GRAY}  使用内容源：${source}${PLAIN}"
                read -r -p "版式 0-7（回车=自动）: " style || return 0
                [[ "$style" =~ ^[0-7]$ ]] || style=""
                build_camo_site "$domain" "$source" "$style" || true
                read -r -p "按回车键继续..." _ || true
                ;;
            2)
                read -r -p "要删除的域名: " domain || return 0
                domain="$(trim_string "${domain:-}")"
                [[ -n "$domain" ]] || continue
                # 正在给 Reality 当回落的站点不能直接删：删掉站点块后 443 会被转发到
                # 一个已经没人监听的 9443，探测者拿到的是连接重置，比不伪装更可疑。
                if [[ -f "$CONF_FILE" ]] && set_has "vless-reality-in" && [[ "${VL_SNI:-}" == "$domain" ]]; then
                    echo -e "${RED}✗ ${domain} 正被 Reality 当作伪装域名，不能直接删除${PLAIN}"
                    echo -e "${YELLOW}  先重跑安装向导把伪装域名换成别的，再回来删${PLAIN}"
                    read -r -p "按回车键继续..." _ || true
                    continue
                fi
                local d="${CAMO_ROOT}/${domain}" f="/etc/caddy/sites/camo-${domain}.caddy"
                # 只删自己生成的东西：手工维护的站点（如 o1 的 signal.caddy）不归 simbo 管，
                # 目标都不存在时不能说「已删除」——那会让人以为站点没了。
                if [[ ! -f "$f" && ! -d "$d" ]]; then
                    echo -e "${YELLOW}未找到 simbo 生成的 ${domain} 站点（${f}）${PLAIN}"
                    echo -e "${GRAY}  本机这份站点可能是手工维护的，请在 Caddy 里改；simbo 不删不属于自己的文件${PLAIN}"
                    read -r -p "按回车键继续..." _ || true
                    continue
                fi
                rm -f "$f"
                rm -rf "$d"
                reload_caddy_safe || true
                echo -e "${GREEN}✓ 已删除 ${domain} 的站点${PLAIN}"
                read -r -p "按回车键继续..." _ || true
                ;;
            0) return 0 ;;
            *) echo -e "${RED}无效选项${PLAIN}"; sleep 1 ;;
        esac
    done
}

# ---------------------------------------------------------------- 出站槽位编辑
# 字段名按槽位推导：所有槽统一 EXIT<n>_*
exit_slot_field_var() {
    local f="$2"
    case "$f" in
        SKIP) f="SKIP_CERT" ;;   # 凭据字段沿用 VL_UUID / HY_PW，与订阅渲染保持一致
        UUID) f="VL_UUID" ;;
        PW)   f="HY_PW" ;;
    esac
    printf 'EXIT%s_%s' "$1" "$f"
}

exit_slot_get() {
    local v; v=$(exit_slot_field_var "$1" "$2")
    printf '%s' "${!v:-}"
}

exit_slot_set() {
    local v; v=$(exit_slot_field_var "$1" "$2")
    printf -v "$v" '%s' "${3:-}"
}

# 第一个未启用的槽位编号；全满返回 1
exit_next_free_slot() {
    local n
    for ((n = 1; n <= EXIT_SLOTS_MAX; n++)); do
        if ! exit_slot_active "$n"; then printf '%s' "$n"; return 0; fi
    done
    return 1
}


# 选一个已启用的槽位；取消或无效返回 1
exit_pick_slot() {
    local in=""
    ask "选择出口编号（0=取消）: " in
    [[ -z "$in" || "$in" == "0" ]] && return 1
    if ! exit_slot_active "$in"; then
        echo -e "${RED}没有编号 ${in} 的出口${PLAIN}" >&2
        return 1
    fi
    printf '%s' "$in"
}

exit_detail() {
    local n _en _res _any=0
    echo
    for n in $(exit_active_slots); do
        exit_slot_env "$n"
        _any=1
        _res=$(timeout 2 getent ahostsv4 "$SE_SERVER" 2>/dev/null | awk '{print $1; exit}')
        echo -e " 出口 ${n}: ${CYAN}[$(exit_type_label "$SE_TYPE")]${PLAIN} → ${SE_SERVER}:${SE_PORT}${_res:+  (${_res})}"
        if [[ "$SE_TYPE" == "ss2022" || "$SE_TCP_ONLY" == "true" ]]; then
            echo -e "   入口: 共享主端口 TCP ${VL_PORT:-443}（user: exit${n}，仅 Reality）"
        else
            echo -e "   入口: 共享主端口 TCP ${VL_PORT:-443} / UDP ${HY_PORT:-8443}（user: exit${n}）"
        fi
        echo -e "   后缀: -${SE_LABEL}"
        echo
    done
    [[ "$_any" == "1" ]] || echo -e " 出站: ${GRAY}[已停用]${PLAIN} 只保留直连"
    echo
    read -r -p "按回车返回..." _ || true
}

# 保存一个槽位并重建（新增 / 编辑共用）
# $1=槽位 $2=落点地址 $3=落点端口 $4=密码 $5=SNI $6=后缀 $7=skip_cert
# $8=协议（hy2|ss2022，默认 hy2）；$9=SS-2022 方法（固定 2022-blake3-aes-128-gcm）
exit_save_slot() {
    local n="$1" ptype pmethod old_type
    ptype="$(exit_type_canon "${8:-hy2}")"
    case "$ptype" in hy2|ss2022) ;; *) return 1 ;; esac
    pmethod="${9:-$EXIT_SS_METHOD}"
    [[ "$ptype" == "ss2022" ]] && pmethod="$EXIT_SS_METHOD"
    old_type="$(exit_type_canon "$(exit_slot_get "$n" TYPE)")"
    exit_slot_set "$n" SERVER "$2"
    exit_slot_set "$n" PORT "$3"
    exit_slot_set "$n" PASS "$4"
    exit_slot_set "$n" SNI "$5"
    exit_slot_set "$n" LABEL "$6"
    # 第 7 个参数显式给 skip；没给时按「落点是裸 IP ⇒ 自签证书」兜底。
    # 不自作主张只依赖 IP 形状：落地用自签但填了域名的场景同样存在。
    if [[ -n "${7:-}" ]]; then
        exit_slot_set "$n" SKIP_CERT "$7"
    elif [[ "$5" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
        exit_slot_set "$n" SKIP_CERT "true"
    else
        exit_slot_set "$n" SKIP_CERT "false"
    fi
    exit_slot_set "$n" TYPE "$ptype"
    exit_slot_set "$n" METHOD "$([[ "$ptype" == "ss2022" ]] && printf '%s' "$pmethod")"
    # SS-2022 出站天然只走 TCP，不再需要 TCP_ONLY 兼容开关；从 SS 切回 Hy2 时清掉旧标记。
    if [[ "$ptype" == "ss2022" || "$old_type" == "ss2022" ]]; then
        exit_slot_set "$n" TCP_ONLY ""
    fi
    apply_exit_reload || return 1
    return 0
}

# 交互式选择出站协议；默认沿用当前值（新槽默认 Hysteria2）。
exit_ask_type() {
    local cur def ans
    cur="$(exit_type_canon "${1:-hy2}")"
    def="1"; [[ "$cur" == "ss2022" ]] && def="2"
    ask "出口协议 [1=Hysteria2 2=SS-2022，默认 ${def}]: " ans
    ans="$(trim_string "$ans")"; ans="${ans:-$def}"
    case "$ans" in
        2|ss|ss2022|SS|SS-2022) printf 'ss2022' ;;
        *)                      printf 'hy2' ;;
    esac
}

exit_add() {
    local n srv prt pw sni lbl evl ehy dvl dhy mode="" url="" _imp="" _k _v _ans="" _sk="" skip_flag="" ptype="hy2" pmethod="$EXIT_SS_METHOD"
    if ! n=$(exit_next_free_slot); then
        echo -e "${YELLOW}已达上限 ${EXIT_SLOTS_MAX} 个出口，请先删除一个${PLAIN}"
        read -r -p "按回车返回..." _ || true
        return 0
    fi
    srv=$(exit_slot_get "$n" SERVER); prt=$(exit_slot_get "$n" PORT)
    pw=$(exit_slot_get "$n" PASS);   sni=$(exit_slot_get "$n" SNI)
    lbl=$(exit_slot_get "$n" LABEL)
    ask "设置方式 [1=粘贴订阅地址导入 2=手动填写，默认 2]: " mode

    if [[ "$mode" == "1" ]]; then
        ask "粘贴落地机的 provider.yaml 地址: " url
        if [[ -z "$url" ]] || ! _imp=$(exit_parse_url "$url" "$n"); then
            echo -e "${RED}✗ 导入失败：地址不可达，或对方没有 Hysteria2 / SS-2022 节点${PLAIN}"
            read -r -p "按回车返回..." _ || true
            return 0
        fi
        while IFS=$'\t' read -r _k _v; do
            case "$_k" in
                EXIT[0-9]_TYPE|EXIT[0-9]_METHOD|EXIT[0-9]_SERVER|EXIT[0-9]_PORT|EXIT[0-9]_PASS|EXIT[0-9]_SNI)
                    printf -v "$_k" '%s' "$_v" ;;
            esac
        done <<< "$_imp"
        srv=$(exit_slot_get "$n" SERVER); prt=$(exit_slot_get "$n" PORT)
        pw=$(exit_slot_get "$n" PASS);   sni=$(exit_slot_get "$n" SNI)
        ptype="$(exit_type_canon "$(exit_slot_get "$n" TYPE)")"
        pmethod="$(exit_slot_get "$n" METHOD)"; [[ -n "$pmethod" ]] || pmethod="$EXIT_SS_METHOD"
        echo -e "${GREEN}✓ 已导入 $(exit_type_label "$ptype") 落点 ${srv}:${prt}${PLAIN}"
    else
        ptype="$(exit_ask_type hy2)"
        if [[ "$ptype" == "ss2022" ]]; then
            ask_trim "落点地址 [${srv:-必填}]: " "$srv" srv
            ask_trim "落点端口 [${prt:-443}]: " "${prt:-443}" prt
            ask "落点 SS-2022 密码 [回车沿用]: " _ans
            pw="${_ans:-$pw}"
            sni=""
        else
            ask_trim "落点地址 [${srv:-必填}]: " "$srv" srv
            ask_trim "落点端口 [${prt:-8443}]: " "${prt:-8443}" prt
            ask "落点 Hysteria2 密码 [回车沿用]: " _ans
            pw="${_ans:-$pw}"
            ask_trim "落点 SNI [${sni:-$srv}]: " "${sni:-$srv}" sni
        fi
    fi

    if [[ -z "$srv" || -z "$pw" ]] || ! validate_port "$prt"; then
        echo -e "${RED}落点地址 / 端口 / 密码不完整${PLAIN}"
        read -r -p "按回车返回..." _ || true
        return 0
    fi
    if [[ "$ptype" == "ss2022" ]]; then
        sni=""; skip_flag="false"
    else
        [[ -n "$sni" ]] || sni="$srv"
        _sk=""; ask "落地证书 [1=正规域名证书 2=自签(IP，跳过校验)，默认 2]: " _sk
        [[ "$_sk" == "1" ]] && skip_flag="false" || skip_flag="true"
    fi

    ask_trim "节点后缀 [${lbl:-EXIT$n}]: " "${lbl:-EXIT$n}" lbl
    if [[ ! "$lbl" =~ ^[A-Za-z0-9_-]+$ ]]; then
        echo -e "${RED}后缀只能用字母、数字、- 和 _${PLAIN}"
        read -r -p "按回车返回..." _ || true
        return 0
    fi

    if exit_save_slot "$n" "$srv" "$prt" "$pw" "$sni" "$lbl" "$skip_flag" "$ptype" "$pmethod"; then
        if [[ "$ptype" == "ss2022" ]]; then
            echo -e "${GREEN}✓ 出口 ${n} 已保存（SS-2022 → ${srv}:${prt}，入口仅 Reality TCP ${VL_PORT:-443}）${PLAIN}"
        else
            echo -e "${GREEN}✓ 出口 ${n} 已保存（Hysteria2 → ${srv}:${prt}，入口共用 ${VL_PORT:-443}/${HY_PORT:-8443}）${PLAIN}"
        fi
        report_exit_health "$n"
    else
        echo -e "${RED}✗ 应用失败${PLAIN}"
    fi
    read -r -p "按回车返回..." _ || true
}

exit_edit() {
    local n srv prt pw sni lbl evl ehy dvl dhy _ans="" _sk="" _skd="" skip_flag="" ptype pmethod
    n=$(exit_pick_slot) || return 0
    exit_slot_env "$n"
    srv="$SE_SERVER"; prt="$SE_PORT"; pw="$SE_PASS"; sni="$SE_SNI"
    lbl="$SE_LABEL"; ptype="$(exit_type_canon "$SE_TYPE")"; pmethod="$SE_METHOD"
    ptype="$(exit_ask_type "$ptype")"

    if [[ "$ptype" == "ss2022" ]]; then
        ask_trim "落点地址 [${srv:-必填}]: " "$srv" srv
        ask_trim "落点端口 [${prt:-443}]: " "${prt:-443}" prt
        ask "落点 SS-2022 密码 [回车沿用]: " _ans
        pw="${_ans:-$pw}"
        sni=""; skip_flag="false"
    else
        ask_trim "落点地址 [${srv:-必填}]: " "$srv" srv
        ask_trim "落点端口 [${prt:-8443}]: " "${prt:-8443}" prt
        ask "落点 Hysteria2 密码 [回车沿用]: " _ans
        pw="${_ans:-$pw}"
        ask_trim "落点 SNI [${sni:-$srv}]: " "${sni:-$srv}" sni
        _skd="2"; [[ "$SE_SKIP" == "true" ]] || _skd="1"
        _sk=""; ask "落地证书 [1=正规域名证书 2=自签(IP，跳过校验)，当前 ${_skd}]: " _sk
        _sk="${_sk:-$_skd}"
        [[ "$_sk" == "1" ]] && skip_flag="false" || skip_flag="true"
    fi
    if [[ -z "$srv" || -z "$pw" ]] || ! validate_port "$prt"; then
        echo -e "${RED}落点地址 / 端口 / 密码不完整${PLAIN}"
        read -r -p "按回车返回..." _ || true
        return 0
    fi
    if [[ "$ptype" == "hy2" ]]; then
        [[ -n "$sni" ]] || sni="$srv"
    fi

    ask_trim "节点后缀 [${lbl:-EXIT$n}]: " "${lbl:-EXIT$n}" lbl
    if [[ ! "$lbl" =~ ^[A-Za-z0-9_-]+$ ]]; then
        echo -e "${RED}后缀只能用字母、数字、- 和 _${PLAIN}"
        read -r -p "按回车返回..." _ || true
        return 0
    fi

    if exit_save_slot "$n" "$srv" "$prt" "$pw" "$sni" "$lbl" "$skip_flag" "$ptype" "$pmethod"; then
        echo -e "${GREEN}✓ 出口 ${n} 已更新（$(exit_type_label "$ptype")）${PLAIN}"
        report_exit_health "$n"
    else
        echo -e "${RED}✗ 应用失败${PLAIN}"
    fi
    read -r -p "按回车返回..." _ || true
}

exit_delete() {
    local n _k _ans=""
    n=$(exit_pick_slot) || return 0
    exit_slot_env "$n"
    ask "确认删除出口 ${n}（${SE_SERVER}:${SE_PORT}，-${SE_LABEL}）？[y/N]: " _ans
    if [[ "${_ans,,}" != y* ]]; then
        echo -e "${YELLOW}已取消${PLAIN}"
        read -r -p "按回车返回..." _ || true
        return 0
    fi
    exit_slot_set "$n" TYPE "none"
    for _k in METHOD SERVER PORT PASS SNI SKIP_CERT LABEL UUID PW TCP_ONLY; do
        exit_slot_set "$n" "$_k" ""
    done
    if apply_exit_reload; then
        echo -e "${GREEN}✓ 已删除出口 ${n}（入口 / 出口 / 路由 / 订阅节点一并移除）${PLAIN}"
    else
        echo -e "${RED}✗ 删除失败${PLAIN}"
    fi
    read -r -p "按回车返回..." _ || true
}

# 出站地址族策略：只作用于 direct 出站（落地机连目标网站），
# 不影响 exit<n>-out 的拨号解析。空值 = 不干预，与历史行为一致。
outbound_strategy_menu() {
    load_env
    sync_env_locals
    while true; do
        local cur="${OUTBOUND_STRATEGY:-}" label
        case "$cur" in
            "")            label="默认（交给系统解析）" ;;
            prefer_ipv4)   label="优先 IPv4" ;;
            prefer_ipv6)   label="优先 IPv6" ;;
            ipv4_only)     label="仅 IPv4（屏蔽坏 IPv6）" ;;
            *)             label="$cur" ;;
        esac
        [ -t 1 ] && clear
        echo -e "${GRAY}============= 出站地址族策略 =============${PLAIN}"
        echo -e " 当前: ${CYAN}${label}${PLAIN}"
        echo -e " ${GRAY}只作用于 direct 出站（连目标网站），不影响 exit 拨号。${PLAIN}"
        echo " 1. 默认（不干预）"
        echo " 2. 优先 IPv4"
        echo " 3. 优先 IPv6"
        echo " 4. 仅 IPv4（屏蔽坏 IPv6）"
        echo " 0. 返回"
        echo -e "${GRAY}==========================================${PLAIN}"
        local opt="" v="" _set=0
        ask "请输入选项 [0-4]: " opt
        [[ "$ASK_EOF" == "1" ]] && break
        case "$opt" in
            1) v="" ;;
            2) v="prefer_ipv4" ;;
            3) v="prefer_ipv6" ;;
            4) v="ipv4_only" ;;
            0) break ;;
            *) echo -e "${RED}无效选项${PLAIN}"; sleep 1; continue ;;
        esac
        _set=1
        # 软探活：只在菜单里做，渲染路径保持确定性、无网络依赖
        if [[ "$v" == "prefer_ipv6" ]] && ! curl -6 -fsS -m 3 https://api6.ipify.org >/dev/null 2>&1; then
            echo -e "${YELLOW}⚠ 本机 IPv6 探活失败：双栈站点会先等 200-300ms 再回退 IPv4。${PLAIN}"
            confirm_yes "仍要开启？[y/N]: " || { echo -e "${GRAY}已取消，未做修改。${PLAIN}"; sleep 1; continue; }
        fi
        [[ "$_set" == "1" ]] || continue
        OUTBOUND_STRATEGY="$v"
        # 走现成的 apply_exit_reload：0 槽（落地/直连机）与多槽机都会重建 config.json
        if apply_exit_reload; then
            if [[ -n "$v" ]]; then
                echo -e "${GREEN}✓ 已保存：出站策略 ${CYAN}${v}${PLAIN}"
            else
                echo -e "${GREEN}✓ 已恢复默认（不干预解析）${PLAIN}"
            fi
        else
            echo -e "${RED}✗ 写入或重载失败，配置未变更${PLAIN}"
            # 回滚内存值，避免面板显示成未生效的新策略
            OUTBOUND_STRATEGY="$cur"
        fi
        read -r -p "按回车键返回..." _ || true
        load_env
    done
}

menu_exit() {
    while true; do
        load_env
        # env 里统一 EXIT<n>_*，先 sync 再展示
        sync_env_locals
        [ -t 1 ] && clear
        echo -e "${GRAY}=================== 出站管理 ===================${PLAIN}"
        printf '   %s%s%s%s%s\n' "#  " "协议        " "落点                        " "入口(共享)      " "标签"
        local n _any=0 _pname
        for n in $(exit_active_slots); do
            exit_slot_env "$n"
            _any=1
            _pname="$(exit_type_label "$SE_TYPE")"
            local _entry="TCP ${VL_PORT:-443}/UDP ${HY_PORT:-8443}"
            if [[ "$SE_TYPE" == "ss2022" || "$SE_TCP_ONLY" == "true" ]]; then
                _entry="TCP ${VL_PORT:-443}"
            fi
            printf '   %-3s%-12s%-28s%-16s%s\n' "$n" "$_pname" "${SE_SERVER}:${SE_PORT}" \
                "$_entry" "$SE_LABEL"
        done
        [[ "$_any" == "1" ]] || echo -e "   ${GRAY}（未配置出站，全部走直连）${PLAIN}"
        echo -e "${GRAY}------------------------------------------------${PLAIN}"
        echo " 1. 查看出站详情"
        echo " 2. 新增出口"
        echo " 3. 编辑出口"
        echo " 4. 删除出口"
        echo " 5. 出站地址族策略（IPv4/IPv6）"
        echo " 0. 返回主菜单"
        echo -e "${GRAY}================================================${PLAIN}"
        local opt=""
        ask "请输入选项 [0-5]: " opt
        [[ "$ASK_EOF" == "1" ]] && break
        case "$opt" in
            1) exit_detail ;;
            2) exit_add ;;
            3) exit_edit ;;
            4) exit_delete ;;
            5) outbound_strategy_menu ;;
            0) break ;;
            *) echo -e "${RED}无效选项${PLAIN}"; sleep 1 ;;
        esac
    done
}

menu() {
    while true; do
        [ -t 1 ] && clear
        echo -e "${GRAY}====================================================${PLAIN}"
        echo -e "${BOLD}                 Simple-Box 控制台                  ${PLAIN}"
        echo -e "${GRAY}====================================================${PLAIN}"
        
        # 1. 宿主机基本信息提取（OS 已在入口解析并缓存，此处不再读文件）
        local os_name arch cur_ip bbr_status
        os_name="${OS_NAME:-Linux}"
        arch=$(get_arch 2>/dev/null || echo "unknown")
        # 优先读已持久化的 SERVER_IP，避免每次刷新面板都外呼 curl（菜单响应从 3s 降到瞬时）
        if [[ -f "$ENV_FILE" ]]; then
            cur_ip=$(grep -oP '^SERVER_IP="\K[^"]*' "$ENV_FILE" 2>/dev/null || true)
        fi
        [[ -z "${cur_ip:-}" ]] && cur_ip=$(detect_public_ip 2>/dev/null || echo "检测中...")
        local cc_algo
        cc_algo=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "关闭")
        if [[ "$cc_algo" == "bbr" ]]; then
            bbr_status="${GREEN}BBR${PLAIN}"
        else
            bbr_status="${YELLOW}${cc_algo^^}${PLAIN}"
        fi

        # 2. 服务运行状态与版本提取
        local sb_ver=""
        local sb_status="${RED}未运行${PLAIN}"
        if [[ -f /usr/local/bin/sing-box ]]; then
            sb_ver=$(/usr/local/bin/sing-box version 2>/dev/null | head -n1 | awk '{print $3}')
            sb_ver="v${sb_ver#v}"
            if systemctl is-active --quiet sing-box; then
                sb_status="${GREEN}运行中 (sing-box ${sb_ver})${PLAIN}"
            else
                sb_status="${RED}已停止 (sing-box ${sb_ver})${PLAIN}"
            fi
        else
            sb_status="${RED}未安装${PLAIN}"
        fi

        # 证书管理 = Caddy 进程在跑 + 本脚本的订阅地址配置确实存在。
        # 只判服务不判站点，卸载或站点丢失后会谎报「运行中」。
        local caddy_ver=""
        local caddy_status="${RED}未安装${PLAIN}"
        if command -v caddy &>/dev/null; then
            caddy_ver=$(caddy version 2>/dev/null | head -n1 | awk '{print $1}')
            caddy_ver="v${caddy_ver#v}"
            if ! systemctl is-active --quiet caddy; then
                caddy_status="${RED}已停止 (Caddy ${caddy_ver})${PLAIN}"
            elif [[ -f /etc/caddy/sites/simple-box-sub.caddy ]]; then
                caddy_status="${GREEN}运行中 (Caddy ${caddy_ver})${PLAIN}"
            else
                caddy_status="${YELLOW}无订阅地址 (Caddy ${caddy_ver})${PLAIN}"
            fi
        fi

        local cert_display="未配置"
        if [[ -f "$ENV_FILE" ]]; then
            load_env
            if [[ "${CERT_MODE:-selfsigned}" == "domain" && -n "${HY_DOMAIN:-}" ]]; then
                cert_display="${HY_DOMAIN} (CA 证书)"
            else
                cert_display="自签 IP 证书"
            fi
        fi

        # 3. 打印系统面板
        echo -e " 操作系统: ${os_name} (${arch})"
        echo -e " 公网地址: ${cur_ip}"
        echo -e " TLS 证书: ${cert_display}"
        echo -e " TCP 加速: ${bbr_status}"
        echo -e " 证书管理: ${caddy_status}"
        echo -e " 代理服务: ${sb_status}"
        
        if [[ -f "$ENV_FILE" ]]; then
            echo -e "${GRAY}----------------------------------------------------${PLAIN}"
            print_io_status
            
            local proto
            proto=$(sub_scheme)
            local host=${TARGET_HOST:-${HY_DOMAIN:-$SERVER_IP}}
            local port=${SUB_PORT:-8444}
            echo -e "${GRAY}----------------------------------------------------${PLAIN}"
            echo -e " Shadowrocket 通用订阅: ${CYAN}${proto}://${host}:${port}/${SUB_TOKEN}/links.txt${PLAIN}"
            echo -e " Clash/Mihomo 订阅配置: ${CYAN}${proto}://${host}:${port}/${SUB_TOKEN}/config.yaml${PLAIN}"
            echo -e " Clash/Mihomo 节点列表: ${CYAN}${proto}://${host}:${port}/${SUB_TOKEN}/provider.yaml${PLAIN}"
            if [[ "$proto" == "http" ]]; then
                echo -e " ${YELLOW}✗ (无域名证书加密，建议在可信网络下更新)${PLAIN}"
            else
                echo -e " ${GREEN}✓ (TLS 1.3 强加密保护，直连防死锁)${PLAIN}"
            fi
        fi

        echo -e "${GRAY}----------------------------------------------------${PLAIN}"
        echo -e " 1. 原始订阅信息"
        echo -e " 2. 出站管理"
        echo -e " 3. 订阅地址配置"
        echo -e " 4. sing-box 内核管理"
        echo -e " 5. 脚本升级 / 重装"
        echo -e " 6. 脚本卸载"
        echo -e " 7. 伪装站点"
        echo -e " 0. 退出控制台"
        echo -e "${GRAY}====================================================${PLAIN}"
        
        local opt=""
        read -r -p "请输入选项 [0-7]: " opt || opt="0"
        case "$opt" in
            1) show_links || true ;;
            2) menu_exit || true ;;
            3) menu_sub_module || true ;;
            4) menu_singbox_manage || true ;;
            5) reinstall_with_latest || true ;;
            6)
                uninstall_all || true
                # 卸载已彻底完成：脚本与配置目录均被删除，直接退出
                if [[ "${UNINSTALL_DONE:-false}" == "true" ]]; then
                    exit 0
                fi
                ;;
            7) menu_camo || true ;;
            0) echo -e "${GREEN}已退出。随时输入 simbo 即可重新打开面板。${PLAIN}"; exit 0 ;;
            *) echo -e "${RED}无效选项！${PLAIN}"; sleep 1 ;;
        esac
    done
}

# 入口守卫：三种执行方式都要能进入主流程
#   1) ./simple-box.sh / bash simple-box.sh  -> BASH_SOURCE[0] == $0
#   2) bash <(curl ...)                      -> BASH_SOURCE[0] == /dev/fd/63 == $0
#   3) curl ... | bash                       -> BASH_SOURCE[0] 为空，$0 为 bash（管道）
_ENTRY_SRC="${BASH_SOURCE[0]:-}"
if [[ -z "$_ENTRY_SRC" || "$_ENTRY_SRC" == "$0" ]]; then
    # EUID 只拦「真正执行」。被 source 时必须允许普通用户加载函数定义，否则纯函数
    # 单测永远起不来；需要 root 的动作在调用处自然失败（权限错误），或用 require_root。
    if [[ $EUID -ne 0 ]]; then
        echo -e "${RED}错误: 必须使用 root 权限运行此脚本！${PLAIN}"
        exit 1
    fi
    trap cleanup_tmp EXIT
    # 系统不在支持范围内就直接退出，别让用户走到一半才失败
    OS_NAME=$(require_os) || exit 1
    export OS_NAME
    case "${1:-}" in
        install|reinstall) install_node || exit 1 ;;
        regen) regen_config || exit 1 ;;
        "")
            # 判定依据只能是「配置是否存在」，不能看二进制：
            # 卸载会删配置目录，但残留的 sing-box 二进制（或旧版本卸载未清理）会让
            # 「二进制在、配置没了」这种半残状态被误判成已安装，于是直接弹空面板，
            # 表现为「假安装」—— 瞬间进菜单、全是未配置/未运行。
            if [[ ! -f "$ENV_FILE" ]]; then
                if [[ -f /usr/local/bin/sing-box ]]; then
                    echo -e "${YELLOW}检测到残留的 sing-box 内核但无配置，视为未安装，正在进入安装向导...${PLAIN}"
                else
                    echo -e "${YELLOW}未检测到已安装的 Simple-Box，正在进入安装向导...${PLAIN}"
                fi
                install_node || exit 1
            else
                menu
            fi
            ;;
        *) menu ;;
    esac
fi
