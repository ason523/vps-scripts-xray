#!/usr/bin/env bash
# ============================================================================
#  Xray (VLESS + REALITY) 部署 / 多用户管理 / 体检 一体化脚本
# ----------------------------------------------------------------------------
#  适用：Debian 12/13、Ubuntu 22.04/24.04（VPS，root 运行）
#
#  基础：
#    bash xsetup.sh help                 打印完整命令速查表
#    bash xsetup.sh                      首次部署（443 / SNI=www.microsoft.com）
#    PORT=8443 SNI=www.tesla.com bash xsetup.sh
#    FORCE_NEW=1 bash xsetup.sh          重置全部凭据（所有人需重新导入）
#
#  用户管理（走轻量模式，只改配置并重启，约 2 秒）：
#    LIST=1 bash xsetup.sh               列出用户
#    ADD_USER="张三" bash xsetup.sh       新增用户
#    DEL_USER="张三" bash xsetup.sh       删除用户
#    DEL_USER="all" bash xsetup.sh        清空分享用户
#
#  查看与运维：
#    CHECK=1 bash xsetup.sh              一键体检（服务/端口/BBR/内存/日志）
#    TRAFFIC=1 bash xsetup.sh            看每个用户用了多少流量
#    QR=1 bash xsetup.sh                 终端打印二维码（手机扫码导入）
#    QR_USER="张三" bash xsetup.sh        只打印某个人的二维码
#    LINK=1 bash xsetup.sh               只输出链接（手机复制用）
#    EXPORT=1 bash xsetup.sh             备份到 /root/xray-backup-<时间>.tar.gz
#    IMPORT=/root/xxx.tar.gz bash xsetup.sh   从备份恢复
#
#  文件：
#    /root/xray-keys.env     服务器身份（UUID/私钥/公钥/shortId/上次端口SNI）
#    /root/xray-users.list   分享用户名单，格式：备注|UUID
#    /root/vless.txt         所有链接汇总
#    /root/xsetup.log        运行日志（自动保留最近 4000 行）
# ============================================================================
set -euo pipefail

KEYS_FILE="/root/xray-keys.env"
USERS_FILE="/root/xray-users.list"
CFG="/usr/local/etc/xray/config.json"
CFG_BAK="/usr/local/etc/xray/config.json.bak"
LOG_FILE="/root/xsetup.log"

saved() { sed -n "s/^$1=//p" "${KEYS_FILE}" 2>/dev/null | head -1 || true; }

PORT="${PORT:-$(saved LAST_PORT)}";  PORT="${PORT:-443}"
SNI="${SNI:-$(saved LAST_SNI)}";     SNI="${SNI:-www.microsoft.com}"
NODE_NAME="${NODE_NAME:-node}"

green()  { printf '\033[32m[+]\033[0m %s\n' "$*"; }
yellow() { printf '\033[33m[!]\033[0m %s\n' "$*"; }
red()    { printf '\033[31m[x]\033[0m %s\n' "$*"; exit 1; }
hr()     { echo "------------------------------------------------------------"; }

# ---------------------------------------------------------------- 帮助
show_help() {
cat <<'HELP'

============================================================
 xsetup.sh —— 部署 / 用户管理 / 体检
============================================================

【部署】
  bash xsetup.sh                          首次部署（443 / SNI 微软）
  PORT=8443 SNI=www.tesla.com bash xsetup.sh
  FORCE_NEW=1 bash xsetup.sh              重置全部凭据（所有人重导）

【用户管理】（轻量模式，约 2 秒）
  LIST=1 bash xsetup.sh                   查看所有用户
  ADD_USER="张三" bash xsetup.sh           新增用户
  DEL_USER="张三" bash xsetup.sh           删除用户
  DEL_USER="all" bash xsetup.sh            清空分享用户（自己的不动）

【查看 / 运维】
  CHECK=1 bash xsetup.sh                  一键体检
  TRAFFIC=1 bash xsetup.sh                每用户流量用量
  QR=1 bash xsetup.sh                     打印二维码（手机扫码导入）
  QR_USER="张三" bash xsetup.sh            只打印某人的二维码
  LINK=1 bash xsetup.sh                   只输出链接（手机复制用）
  EXPORT=1 bash xsetup.sh                 备份凭据+用户名单
  IMPORT=/root/xxx.tar.gz bash xsetup.sh  从备份恢复
  cat /root/vless.txt                     所有链接
  journalctl -u xray -n 50 --no-pager     启动日志

【排错常用】
  systemctl status xray --no-pager        服务状态
  ss -tlnp | grep 443                     端口监听
  xray -test -config /usr/local/etc/xray/config.json   配置校验
  sysctl net.ipv4.tcp_congestion_control  BBR 状态
  free -h                                 内存

【换端口 / 换域名】
  PORT=8443 bash xsetup.sh                换端口
  SNI=www.tesla.com bash xsetup.sh        换 SNI

【三条提醒】
  · SNI 别用 www.microsoft.com —— Xray 会警告易被封
  · 端口优先 443，被封再换 8443
  · 阿里云必须在安全组放行端口

============================================================

HELP
}

case "${1:-}" in
    -h|--help|help|-help) show_help; exit 0 ;;
esac
[[ "${HELP:-0}" == "1" ]] && { show_help; exit 0; }

[[ ${EUID} -eq 0 ]] || red "请用 root 运行（或 sudo bash -c '...'）"

# ---------------------------------------------------------------- 自检
# bash 是边解析边执行，后半段的语法错误只会在跑到那里才爆。
# 先整份过一遍语法，能避免"apt 跑完了、配置写一半就崩"。
if [[ -f "${BASH_SOURCE[0]}" ]]; then
    if ! bash -n "${BASH_SOURCE[0]}" 2>/tmp/xsetup-syntax.err; then
        printf '\033[31m[x]\033[0m 脚本自身有语法错误，已中止（未改动任何配置）\n' >&2
        sed 's/^/    /' /tmp/xsetup-syntax.err >&2 2>/dev/null || true
        rm -f /tmp/xsetup-syntax.err
        exit 1
    fi
    rm -f /tmp/xsetup-syntax.err
fi

# ---------------------------------------------------------------- 校验
[[ "${PORT}" =~ ^[0-9]+$ ]] || red "PORT 必须是数字，当前：${PORT}"
(( PORT >= 1 && PORT <= 65535 )) || red "PORT 超出范围（1-65535），当前：${PORT}"
[[ -n "${SNI}" && "${SNI}" == *.* ]] || red "SNI 看起来不是域名：${SNI}"

# 链接里的节点名必须安全：去掉会破坏 URL 的字符（含空格）
# 用 | 作 sed 分隔符，避免 / 在字符类里被当成定界符
link_label() { printf '%s' "$1" | sed 's|[][# &%?=+/\\]|_|g'; }

# URL 片段编码：非 ASCII（中文）和保留字符都转成 %XX
# 否则部分客户端解析 #node-张三 会失败
urlencode() {
    local LC_ALL=C
    local s c out="" b i
    s="$(printf '%s' "$1" | tr -d "\\\\'")"   # 去掉反斜杠和单引号，避免 printf 解析异常
    for ((i = 0; i < ${#s}; i++)); do
        c="${s:i:1}"
        case "$c" in
            [a-zA-Z0-9.~_-]) out="${out}${c}" ;;
            *)
                b=$(printf '%d' "'${c}" 2>/dev/null) || b=0
                out="${out}$(printf '%%%02X' $(( b & 255 )))"
                ;;
        esac
    done
    printf '%s' "${out}"
}

# ---------------------------------------------------------------- 日志
# 先轮转再加 tee（顺序反了会丢掉本次运行写入的内容）
if [[ -f "${LOG_FILE}" ]] && (( $(wc -l < "${LOG_FILE}" || echo 0) > 4000 )); then
    tail -n 3000 "${LOG_FILE}" > "${LOG_FILE}.tmp" && mv -f "${LOG_FILE}.tmp" "${LOG_FILE}"
fi
touch "${LOG_FILE}" 2>/dev/null || true      # 先建文件，后面 chmod 才有效
chmod 600 "${LOG_FILE}" 2>/dev/null || true
exec > >(tee -a "${LOG_FILE}") 2>&1
echo "===== $(date '+%F %T')  参数: PORT=${PORT} SNI=${SNI} ADD=${ADD_USER:-} DEL=${DEL_USER:-} ====="

# ---------------------------------------------------------------- 用户文件
users_all() { [[ -f "${USERS_FILE}" ]] || return 0
              grep -vE '^[[:space:]]*#[^|]*$' "${USERS_FILE}" 2>/dev/null | sed '/^[[:space:]]*$/d'; }
user_exists() { awk -F'|' -v L="$1" '$1==L{f=1} END{exit !f}' "${USERS_FILE}" 2>/dev/null; }
user_uuid()   { awk -F'|' -v L="$1" '$1==L{print $2; exit}' "${USERS_FILE}" 2>/dev/null; }

# ---------------------------------------------------------------- LIST
if [[ "${LIST:-0}" == "1" ]]; then
    hr
    echo " 自己的 UUID : $(saved UUID)"
    echo " 端口 / SNI  : ${PORT} / ${SNI}"
    echo " 用户名单    : ${USERS_FILE}"
    hr
    if users_all | grep -q .; then
        printf '%-18s %s\n' "备注" "UUID"
        users_all | while IFS='|' read -r L U; do
            [[ -n "${U:-}" ]] || continue
            printf '%-18s %s\n' "${L}" "${U}"
        done
    else
        echo "（暂无分享用户）"
    fi
    hr
    echo "新增：ADD_USER=\"备注\" bash $0"
    echo "删除：DEL_USER=\"备注\" bash $0"
    echo "二维码：QR=1 bash $0   或   QR_USER=\"备注\" bash $0"
    exit 0
fi

# ---------------------------------------------------------------- QR（只读，不重启）
if [[ "${QR:-0}" == "1" || -n "${QR_USER:-}" ]]; then
    if ! command -v qrencode >/dev/null 2>&1; then
        echo "首次使用，先装 qrencode ..."
        export DEBIAN_FRONTEND=noninteractive
        apt-get update -y >/dev/null 2>&1 || true
        apt-get install -y --no-install-recommends qrencode >/dev/null 2>&1 \
            || red "qrencode 安装失败，请手动：apt update && apt install -y qrencode"
    fi
    UUID_ME="$(saved UUID)"; PUB_ME="$(saved PUB)"; SID_ME="$(saved SID)"
    [[ -n "${UUID_ME}" && -n "${PUB_ME}" && -n "${SID_ME}" ]] \
        || red "凭据不完整（${KEYS_FILE}），先跑一次 bash $0"

    Q_IP=$(curl -4 -s --max-time 8 https://ifconfig.me 2>/dev/null || true)
    [[ -n "${Q_IP}" ]] || red "取不到公网 IPv4"

    Q_Q="encryption=none&security=reality&sni=${SNI}&fp=chrome&pbk=${PUB_ME}&sid=${SID_ME}&type=tcp&flow=xtls-rprx-vision"

    qr_show() {
        local title="$1" link="$2" png
        echo
        echo "【${title}】"
        echo "${link}"
        echo "（字符数 ${#link}，终端至少需要 $(( ${#link} / 3 + 40 )) 列才不折行）"
        echo
        qrencode -t UTF8 -m 1 -l L -o - "${link}" 2>/dev/null || yellow "终端二维码生成失败"

        # 同时生成高清 PNG —— 终端里扫不出来时用这张
        png="/root/qr-$(link_label "${title}").png"
        if qrencode -o "${png}" -s 10 -m 2 -l L "${link}" 2>/dev/null; then
            chmod 600 "${png}"
            yellow "已存高清图：${png}"
        fi
    }

    if [[ -n "${QR_USER:-}" ]]; then
        U="$(user_uuid "${QR_USER}")"
        [[ -n "${U}" ]] || red "没有名为「${QR_USER}」的用户（用 LIST=1 查看）"
        qr_show "${QR_USER}" "vless://${U}@${Q_IP}:${PORT}?${Q_Q}#$(urlencode "${NODE_NAME}-${QR_USER}")"
    else
        qr_show "我的（端口 ${PORT}）" "vless://${UUID_ME}@${Q_IP}:${PORT}?${Q_Q}#$(urlencode "${NODE_NAME}-v4")"
        users_all | while IFS='|' read -r L U; do
            [[ -n "${U:-}" ]] || continue
            qr_show "${L}" "vless://${U}@${Q_IP}:${PORT}?${Q_Q}#$(urlencode "${NODE_NAME}-${L}")"
        done || true
    fi

    hr
    echo " 扫不出来？按顺序试："
    echo "   1) 终端窗口拉到 120 列以上（或 Ctrl+- 缩小字号）再重跑"
    echo "   2) 用高清热：把 /root/qr-*.png 传到电脑/手机上看大图再扫"
    echo "      scp root@本机IP:/root/qr-*.png D:\\"
    hr
    exit 0
fi

# ---------------------------------------------------------------- DEL
if [[ -n "${DEL_USER:-}" ]]; then
    if [[ ! -f "${USERS_FILE}" ]]; then
        yellow "没有用户文件，无可删除"; exit 0
    fi
    if [[ "${DEL_USER}" == "all" ]]; then
        cp -f "${USERS_FILE}" "${USERS_FILE}.bak" 2>/dev/null || true
        : > "${USERS_FILE}"
        yellow "已清空所有分享用户（旧名单备份在 ${USERS_FILE}.bak）"
    elif user_exists "${DEL_USER}"; then
        OLD_UUID="$(user_uuid "${DEL_USER}")"
        # 用 awk 精确按第一列匹配删除，避免备注里的特殊字符破坏 sed 正则
        awk -F'|' -v L="${DEL_USER}" '$1!=L' "${USERS_FILE}" > "${USERS_FILE}.tmp" \
            && mv -f "${USERS_FILE}.tmp" "${USERS_FILE}"
        chmod 600 "${USERS_FILE}" 2>/dev/null || true
        if user_exists "${DEL_USER}"; then
            red "删除失败：用户 ${DEL_USER} 仍在名单里"
        fi
        yellow "已删除用户：${DEL_USER}（UUID ${OLD_UUID:0:8}… 已失效）"
    else
        yellow "没有名为「${DEL_USER}」的用户"
    fi
fi

# ---------------------------------------------------------------- ADD
if [[ -n "${ADD_USER:-}" ]]; then
    LABEL="$(printf '%s' "${ADD_USER}" | tr -d '|' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
    [[ -n "${LABEL}" ]] || red "备注不能为空"
    if user_exists "${LABEL}"; then
        yellow "用户「${LABEL}」已存在，UUID 不变"
    else
        NEW_UUID=$(cat /proc/sys/kernel/random/uuid)
        printf '%s|%s\n' "${LABEL}" "${NEW_UUID}" >> "${USERS_FILE}"
        chmod 600 "${USERS_FILE}"
        green "已新增用户：${LABEL}  (UUID=${NEW_UUID})"
    fi
fi

# 兼容旧版 SHARE_UUID
LEGACY_SHARE=$(sed -n 's/^SHARE_UUID=//p' "${KEYS_FILE}" 2>/dev/null | head -1 || true)
if [[ -n "${LEGACY_SHARE:-}" ]]; then
    grep -q "|${LEGACY_SHARE}$" "${USERS_FILE}" 2>/dev/null \
        || printf 'share|%s\n' "${LEGACY_SHARE}" >> "${USERS_FILE}"
    sed -i '/^SHARE_UUID=/d' "${KEYS_FILE}"
    yellow "已把旧的 SHARE_UUID 迁移为分享用户「share」"
fi

# ---------------------------------------------------------------- 备份 / 恢复
if [[ "${EXPORT:-0}" == "1" ]]; then
    FILES=()
    [[ -f "${KEYS_FILE}"  ]] && FILES+=("$(basename "${KEYS_FILE}")")
    [[ -f "${USERS_FILE}" ]] && FILES+=("$(basename "${USERS_FILE}")")
    [[ ${#FILES[@]} -gt 0 ]] || red "没有可备份的文件（${KEYS_FILE} 不存在）"
    TGZ="/root/xray-backup-$(date +%Y%m%d-%H%M%S).tar.gz"
    tar -czf "${TGZ}" -C /root "${FILES[@]}" || red "打包失败"
    chmod 600 "${TGZ}"
    green "已备份到：${TGZ}  （含 ${#FILES[@]} 个文件）"
    echo "取回本地：scp root@本机IP:${TGZ} D:\\"
    exit 0
fi

if [[ -n "${IMPORT:-}" ]]; then
    [[ -f "${IMPORT}" ]] || red "文件不存在：${IMPORT}"
    tmpd=$(mktemp -d)
    tar -xzf "${IMPORT}" -C "${tmpd}" || red "解压失败"
    [[ -f "${tmpd}/xray-keys.env" ]] || red "包里没有 xray-keys.env"
    cp -f "${tmpd}/xray-keys.env" "${KEYS_FILE}"
    [[ -f "${tmpd}/xray-users.list" ]] && cp -f "${tmpd}/xray-users.list" "${USERS_FILE}"
    chmod 600 "${KEYS_FILE}" "${USERS_FILE}" 2>/dev/null || true
    rm -rf "${tmpd}"
    green "已从备份恢复凭据和用户名单"
    PORT="$(saved LAST_PORT)"; PORT="${PORT:-443}"
    SNI="$(saved LAST_SNI)";   SNI="${SNI:-www.microsoft.com}"
fi

# ---------------------------------------------------------------- CHECK
if [[ "${CHECK:-0}" == "1" ]]; then
    hr; echo " Xray 体检"; hr
    printf '%-22s ' "Xray 版本"; xray version 2>/dev/null | head -1 || echo "未安装"
    printf '%-22s ' "服务状态"
    if systemctl is-active --quiet xray; then echo "active (running)"; else echo "❌ 未运行"; fi
    printf '%-22s ' "运行时长"; systemctl show xray -p ActiveEnterTimestamp --value 2>/dev/null || echo "-"
    printf '%-22s ' "端口 ${PORT} 监听"
    if ss -tlnp 2>/dev/null | grep -qw "${PORT}"; then echo "✅ 在监听"; else echo "❌ 没有"; fi
    printf '%-22s ' "配置语法"
    if xray -test -config "${CFG}" >/dev/null 2>&1; then echo "✅ 通过"; else echo "❌ 报错"; fi
    printf '%-22s ' "分享用户数"; users_all | grep -c . || true
    printf '%-22s ' "BBR"
    sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "-"
    printf '%-22s ' "时区"; date '+%Z %F %T'
    printf '%-22s ' "内存可用"
    free -m | awk '/^Mem:/{printf "%s MB / %s MB\n", $7, $2}'
    printf '%-22s ' "磁盘 /"
    df -h / | awk 'NR==2{printf "%s 已用 / %s\n", $3, $2}'
    printf '%-22s ' "公网出口"
    curl -4 -s --max-time 6 https://ifconfig.me 2>/dev/null || echo "取不到"
    hr
    echo " 最近 5 条日志："
    journalctl -u xray -n 5 --no-pager 2>/dev/null | sed 's/^/   /' || true
    hr
    exit 0
fi

# ---------------------------------------------------------------- TRAFFIC（只读，绝不重启）
if [[ "${TRAFFIC:-0}" == "1" ]]; then
    hr; echo " 每用户流量（自上次重启起累计）"; hr
    if ! ss -tlnp 2>/dev/null | grep -q ':10085 '; then
        yellow "API 端口 10085 没在监听"
        yellow "说明当前配置还没有 stats/api 段，先跑一次 bash \$0 让它生效"
        exit 1
    fi
    printf '%-16s %12s %12s\n' "备注" "下行" "上行"
    users_all | while IFS='|' read -r L U; do
        [[ -n "${U:-}" ]] || continue
        D=$(xray api statsquery --server=127.0.0.1:10085 \
              -pattern "user>>>${U}>>>traffic>>>downlink" 2>/dev/null \
              | sed -n 's/.*value[": ]\+\([0-9][0-9]*\).*/\1/p' | head -1 || true)
        P=$(xray api statsquery --server=127.0.0.1:10085 \
              -pattern "user>>>${U}>>>traffic>>>uplink" 2>/dev/null \
              | sed -n 's/.*value[": ]\+\([0-9][0-9]*\).*/\1/p' | head -1 || true)
        printf '%-16s %12s %12s\n' "${L}" \
            "$(awk -v b="${D:-0}" 'BEGIN{printf "%.1f MB", b/1048576}')" \
            "$(awk -v b="${P:-0}" 'BEGIN{printf "%.1f MB", b/1048576}')"
    done || true
    hr
    echo " 说明：统计随服务重启清零；账号总流量请看云控制台的流量图表"
    hr
    exit 0
fi

# ---------------------------------------------------------------- 轻量模式
LIGHT=0
if [[ -n "${ADD_USER:-}" || -n "${DEL_USER:-}" ]]; then
    if command -v xray >/dev/null 2>&1 && [[ -f "${CFG}" && -f "${KEYS_FILE}" ]]; then
        LIGHT=1
    fi
fi

echo "============================================================"
echo " Xray + VLESS + REALITY   端口=${PORT}   伪装域名=${SNI}"
(( LIGHT == 1 )) && echo " 模式：轻量（只重建配置并重启）"
echo "============================================================"

if (( LIGHT == 0 )); then
green "1/7 更新软件源、安装依赖、设置时区"
export DEBIAN_FRONTEND=noninteractive
apt-get update -y
apt-get install -y --no-install-recommends \
    curl openssl ca-certificates iproute2 procps tar

timedatectl set-timezone Asia/Shanghai 2>/dev/null \
    || ln -sf /usr/share/zoneinfo/Asia/Shanghai /etc/localtime 2>/dev/null \
    || true
green "当前时间：$(date '+%F %T %Z')"

if command -v xray >/dev/null 2>&1; then
    yellow "已检测到 Xray（$(xray version | head -1)），跳过安装"
else
    green "2/7 安装 Xray 官方版"
    bash -c "$(curl -L https://github.com/XTLS/Xray-install/raw/main/install-release.sh)" @ install
fi
command -v xray >/dev/null 2>&1 || red "Xray 安装失败，请检查网络"
fi   # LIGHT==0 结束（依赖 + 安装）

# ---------------------------------------------------------------- 凭据
green "3/7 处理凭据"
if [[ -f "${KEYS_FILE}" && "${FORCE_NEW:-0}" != "1" ]]; then
    # shellcheck disable=SC1090
    source "${KEYS_FILE}"
    green "复用 ${KEYS_FILE} 中的凭据（客户端只需改 IP）"
    [[ -n "${UUID:-}" && -n "${PRIV:-}" && -n "${PUB:-}" && -n "${SID:-}" ]] \
        || red "凭据文件不完整，删掉 ${KEYS_FILE} 后重跑，或加 FORCE_NEW=1"
else
    UUID=$(xray uuid)
    KEYS_RAW=$(xray x25519)
    PRIV=$(printf '%s\n' "$KEYS_RAW" | sed '/^$/d' | sed -n '1p' | awk '{print $NF}')
    PUB=$(printf  '%s\n' "$KEYS_RAW" | sed '/^$/d' | sed -n '2p' | awk '{print $NF}')
    [[ -n "${PRIV:-}" ]] || red "无法解析私钥，请手动运行 xray x25519 查看输出"
    [[ -n "${PUB:-}"  ]] || red "无法解析公钥，请手动运行 xray x25519 查看输出"
    SID=$(openssl rand -hex 8)
    {
        echo "# 凭据文件 —— 备份它，换机器时传回 /root/xray-keys.env 即可复用"
        echo "UUID=${UUID}"
        echo "PRIV=${PRIV}"
        echo "PUB=${PUB}"
        echo "SID=${SID}"
    } > "${KEYS_FILE}"
    chmod 600 "${KEYS_FILE}"
    green "已生成新凭据并保存到 ${KEYS_FILE}"
fi

sed -i '/^LAST_PORT=/d;/^LAST_SNI=/d' "${KEYS_FILE}" 2>/dev/null || true
printf 'LAST_PORT=%s\nLAST_SNI=%s\n' "${PORT}" "${SNI}" >> "${KEYS_FILE}"

green "UUID       = ${UUID}"
green "publicKey  = ${PUB}"
green "shortId    = ${SID}"
echo "privateKey 已保存（不打印）"

# ---------------------------------------------------------------- 配置
green "4/7 生成配置"
mkdir -p /usr/local/etc/xray
# 注意：Xray 靠扩展名判断格式，临时文件必须以 .json 结尾
TMPCFG="/tmp/xray-config.new.$$.json"

CLIENTS_STR="          { \"id\": \"${UUID}\", \"flow\": \"xtls-rprx-vision\" }"
mapfile -t ULIST < <(users_all)
if (( ${#ULIST[@]} > 0 )); then
    for entry in "${ULIST[@]}"; do
        [[ -n "${entry}" ]] || continue
        UID_="$(printf '%s' "${entry}" | awk -F'|' '{print $2}')"
        [[ -n "${UID_}" ]] || continue
        CLIENTS_STR="${CLIENTS_STR},
          { \"id\": \"${UID_}\", \"flow\": \"xtls-rprx-vision\" }"
    done
fi

cat > "${TMPCFG}" <<EOF
{
  "log": { "loglevel": "warning" },
  "stats": {},
  "policy": {
    "levels": {
      "0": { "statsUserUplink": true, "statsUserDownlink": true }
    },
    "system": {
      "statsInboundUplink": true,
      "statsInboundDownlink": true
    }
  },
  "api": { "tag": "api", "services": ["StatsService"] },
  "routing": {
    "rules": [
      { "type": "field", "inboundTag": ["api"], "outboundTag": "api" }
    ]
  },
  "inbounds": [
    {
      "listen": "0.0.0.0",
      "port": ${PORT},
      "protocol": "vless",
      "settings": {
        "clients": [
${CLIENTS_STR}
        ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "tcp",
        "security": "reality",
        "realitySettings": {
          "show": false,
          "dest": "${SNI}:443",
          "xver": 0,
          "serverNames": ["${SNI}"],
          "privateKey": "${PRIV}",
          "shortIds": ["${SID}"]
        }
      },
      "sniffing": {
        "enabled": true,
        "destOverride": ["http", "tls", "quic"]
      }
    },
    {
      "listen": "127.0.0.1",
      "port": 10085,
      "protocol": "dokodemo-door",
      "tag": "api",
      "settings": { "address": "127.0.0.1" }
    }
  ],
  "outbounds": [
    { "protocol": "freedom",   "tag": "direct" },
    { "protocol": "blackhole", "tag": "block"  }
  ]
}
EOF

xray -test -config "${TMPCFG}" || { rm -f "${TMPCFG}"; red "配置语法错误（原配置未改，服务仍在跑旧配置）"; }
[[ -f "${CFG}" ]] && cp -f "${CFG}" "${CFG_BAK}" 2>/dev/null || true
mv -f "${TMPCFG}" "${CFG}"
green "配置校验通过并写入"

if (( LIGHT == 0 )); then
green "5/7 开启 BBR"
modprobe tcp_bbr 2>/dev/null || true
cat > /etc/sysctl.d/99-bbr.conf <<'EOF'
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
EOF
sysctl --system >/dev/null 2>&1 || true
if sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null | grep -q bbr; then
    green "BBR 已启用（qdisc=$(sysctl -n net.core.default_qdisc)）"
else
    yellow "BBR 未生效（不影响 Xray 使用）"
fi
fi   # LIGHT==0 结束（BBR）

# ---------------------------------------------------------------- 启动
green "6/7 启动服务"
OCC="$(ss -tlnp 2>/dev/null | grep ":${PORT} " | grep -v '"xray"' || true)"
[[ -n "${OCC}" ]] && { yellow "端口 ${PORT} 被其他进程占用："; printf '%s\n' "${OCC}"; }

systemctl enable xray >/dev/null 2>&1 || true
systemctl restart xray || true
sleep 2

if ! systemctl is-active --quiet xray; then
    yellow "启动失败，尝试回滚到上一个配置…"
    if [[ -f "${CFG_BAK}" ]]; then
        cp -f "${CFG_BAK}" "${CFG}"
        systemctl restart xray || true
        sleep 2
        systemctl is-active --quiet xray \
            && { yellow "已回滚到上一版配置，服务恢复运行"; \
                 yellow "注意：回滚后监听的是【旧配置的端口/SNI】，不是本次参数"; \
                 red "新配置有问题，请用 CHECK=1 体检并查看日志"; }
    fi
    red "Xray 启动失败，请执行：journalctl -u xray -n 50 --no-pager"
fi
green "服务运行中"

if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw allow "${PORT}/tcp" >/dev/null 2>&1 || true
    green "已在 ufw 放行 ${PORT}/tcp"
fi

# ---------------------------------------------------------------- 流量统计（见前段提前退出）
# TRAFFIC=1 在脚本前半段直接处理并退出，此处不再重复，
# 否则每次查流量都会重启服务、把统计清零。


# ---------------------------------------------------------------- 链接
green "7/7 生成链接"

IP4=$(curl -4 -s --max-time 8 https://ifconfig.me 2>/dev/null || true)
if [[ -z "${IP4:-}" ]]; then
    IP4=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{print $7; exit}' || true)
fi
[[ -n "${IP4:-}" ]] || red "无法获取公网 IPv4"

IP6=$(ip -6 addr show scope global 2>/dev/null \
      | sed -n 's/.*inet6 \([0-9a-fA-F:]\{2,\}\)\/.*/\1/p' | head -1 || true)
[[ -z "${IP6:-}" ]] && IP6=$(curl -6 -s --max-time 8 https://ifconfig.me 2>/dev/null || true)
case "${IP6:-}" in *:*:* ) : ;; * ) IP6="" ;; esac

QUERY="encryption=none&security=reality&sni=${SNI}&fp=chrome&pbk=${PUB}&sid=${SID}&type=tcp&flow=xtls-rprx-vision"
# 片段（#后面的节点名）按规范做 percent-encoding，中文才不会让客户端解析失败
FRAG_ME="$(urlencode "${NODE_NAME}-v4")"
LINK4="vless://${UUID}@${IP4}:${PORT}?${QUERY}#${FRAG_ME}"
LINK6=""
[[ -n "${IP6:-}" ]] && LINK6="vless://${UUID}@[${IP6}]:${PORT}?${QUERY}#$(urlencode "${NODE_NAME}-v6")"

write_report() {
    {
        echo "部署时间 : $(date '+%F %T')"
        echo "IPv4     : ${IP4}"
        echo "IPv6     : ${IP6:-（无）}"
        echo "端口     : ${PORT}"
        echo "SNI      : ${SNI}"
        echo "UUID(我) : ${UUID}"
        echo "publicKey: ${PUB}"
        echo "shortId  : ${SID}"
        echo
        echo "我的链接(IPv4)："; echo "${LINK4}"
        [[ -n "${LINK6}" ]] && { echo; echo "我的链接(IPv6)："; echo "${LINK6}"; }
        if (( ${#ULIST[@]} > 0 )); then
            echo; echo "---- 分享用户 ----"
            for entry in "${ULIST[@]}"; do
                [[ -n "${entry}" ]] || continue
                L="$(printf '%s' "${entry}" | awk -F'|' '{print $1}')"
                U="$(printf '%s' "${entry}" | awk -F'|' '{print $2}')"
                [[ -n "${U}" ]] || continue
                echo; echo "[${L}]"
                echo "vless://${U}@${IP4}:${PORT}?${QUERY}#$(urlencode "${NODE_NAME}-${L}")"
            done
        fi
        echo; hr
        echo "验证 : Test-NetConnection ${IP4} -Port ${PORT}"
        echo "体检 : CHECK=1 bash \$0"
        echo "日志 : journalctl -u xray -n 50 --no-pager"
    } > /root/vless.txt
    chmod 600 /root/vless.txt
}
write_report

# 手机友好：只要链接
if [[ "${LINK:-0}" == "1" ]]; then
    echo
    echo "${LINK4}"
    [[ -n "${LINK6}" ]] && echo "${LINK6}"
    if (( ${#ULIST[@]} > 0 )); then
        for entry in "${ULIST[@]}"; do
            [[ -n "${entry}" ]] || continue
            L="$(printf '%s' "${entry}" | awk -F'|' '{print $1}')"
            U="$(printf '%s' "${entry}" | awk -F'|' '{print $2}')"
            [[ -n "${U}" ]] || continue
            echo "${L}"
            echo "vless://${U}@${IP4}:${PORT}?${QUERY}#$(urlencode "${NODE_NAME}-${L}")"
        done
    fi
    exit 0
fi

# ---------------------------------------------------------------- 输出
echo
echo "============================================================"
green "完成 —— 链接已存 /root/vless.txt"
echo "============================================================"
echo
echo "我的链接（IPv4）："
echo "${LINK4}"
if [[ -n "${LINK6}" ]]; then
    echo
    echo "我的链接（IPv6）："
    echo "${LINK6}"
fi

if (( ${#ULIST[@]} > 0 )); then
    echo; hr; echo " 分享用户（别把自己的发出去）"; hr
    for entry in "${ULIST[@]}"; do
        [[ -n "${entry}" ]] || continue
        L="$(printf '%s' "${entry}" | awk -F'|' '{print $1}')"
        U="$(printf '%s' "${entry}" | awk -F'|' '{print $2}')"
        [[ -n "${U}" ]] || continue
        echo; echo "【${L}】"
        echo "vless://${U}@${IP4}:${PORT}?${QUERY}#$(urlencode "${NODE_NAME}-${L}")"
    done
    echo
    yellow "查看：LIST=1 bash \$0    删除：DEL_USER=\"备注\" bash \$0"
fi

echo
hr
echo " 下一步"
hr
echo " ① Test-NetConnection ${IP4} -Port ${PORT}   ← 必须是 True"
echo " ② 导入链接，访问 https://ip.sb 确认出口为 ${IP4}"
echo " ③ 不通：换端口 PORT=8443 bash \$0 / 检查云防火墙"
echo " ④ 体检：CHECK=1 bash \$0    流量：TRAFFIC=1 bash \$0"
echo " ⑤ 备份：EXPORT=1 bash \$0"
hr
