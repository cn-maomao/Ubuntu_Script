#!/usr/bin/env bash
#
# ubuntu-cleanup.sh — Ubuntu 22.04 系统盘清理工具
#
# 交互式扫描并清理 /root /snap /var /var/www 等目录中的：
#   - APT/dpkg 缓存与残留依赖
#   - Snap 旧版本（disabled revisions）
#   - /var/log 日志与 systemd journal
#   - /tmp、/var/tmp 临时文件
#   - /root 及各用户 ~/.cache、缩略图缓存
#   - /var/www 大文件（仅报告）
#   - 全盘大文件（仅报告）
#
# 用法:
#   sudo ./ubuntu-cleanup.sh                 # 交互式，逐项确认（默认）
#   sudo ./ubuntu-cleanup.sh --dry-run       # 只扫描报告，不做任何删除
#   sudo ./ubuntu-cleanup.sh --yes           # 自动确认所有可删除项（危险）
#   sudo ./ubuntu-cleanup.sh --only apt,logs # 只运行指定模块
#   sudo ./ubuntu-cleanup.sh --skip www      # 跳过指定模块
#   sudo ./ubuntu-cleanup.sh --help
#
# 模块名: apt snap logs tmp caches www bigfiles
#
set -uo pipefail

# ----------------------------------------------------------------------------
# 全局配置
# ----------------------------------------------------------------------------
SCRIPT_NAME="$(basename "$0")"
VERSION="1.0.0"
LOG_FILE="/var/log/ubuntu-cleanup.log"

DRY_RUN=0          # --dry-run : 只报告
ASSUME_YES=0       # --yes     : 自动确认
ONLY_MODULES=""    # --only
SKIP_MODULES=""    # --skip

ALL_MODULES=(apt snap logs tmp caches www bigfiles)

# 阈值参数（可按需调整）
TMP_AGE_DAYS=7              # /tmp、/var/tmp 中超过该天数的文件才清理
BIGFILE_MIN_SIZE="200M"     # 全盘大文件扫描阈值
WWW_MIN_SIZE="50M"          # /var/www 大文件阈值
BIGFILE_TOP_N=30            # 大文件报告条数

# 统计
TOTAL_FREED=0              # 已释放字节数（估算）

# ----------------------------------------------------------------------------
# 颜色 / 输出
# ----------------------------------------------------------------------------
if [[ -t 1 ]]; then
    C_RESET=$'\e[0m'; C_BOLD=$'\e[1m'
    C_RED=$'\e[31m'; C_GREEN=$'\e[32m'; C_YELLOW=$'\e[33m'
    C_BLUE=$'\e[34m'; C_CYAN=$'\e[36m'; C_GREY=$'\e[90m'
else
    C_RESET=""; C_BOLD=""; C_RED=""; C_GREEN=""; C_YELLOW=""
    C_BLUE=""; C_CYAN=""; C_GREY=""
fi

log()    { echo "$(date '+%F %T') $*" >> "$LOG_FILE" 2>/dev/null || true; }
info()   { echo "${C_CYAN}ℹ${C_RESET} $*"; }
ok()     { echo "${C_GREEN}✔${C_RESET} $*"; }
warn()   { echo "${C_YELLOW}⚠${C_RESET} $*"; }
err()    { echo "${C_RED}✘${C_RESET} $*" >&2; }
hr()     { echo "${C_GREY}────────────────────────────────────────────────────────${C_RESET}"; }

header() {
    echo
    echo "${C_BOLD}${C_BLUE}━━━ $* ━━━${C_RESET}"
}

# ----------------------------------------------------------------------------
# 工具函数
# ----------------------------------------------------------------------------

# 人类可读大小（输入字节）
human() {
    local b=${1:-0} u=(B K M G T) i=0
    while (( b >= 1024 && i < 4 )); do b=$(( b / 1024 )); ((i++)); done
    echo "${b}${u[$i]}"
}

# 计算路径占用字节（不存在返回 0）
path_bytes() {
    local p="$1"
    [[ -e "$p" ]] || { echo 0; return; }
    du -sb --one-file-system "$p" 2>/dev/null | awk '{print $1}' || echo 0
}

# 累加已释放空间
add_freed() { TOTAL_FREED=$(( TOTAL_FREED + ${1:-0} )); }

# 询问确认：返回 0=是 1=否
# 在 --yes 模式自动是；--dry-run 模式自动否（不删除）
confirm() {
    local prompt="$1"
    if (( DRY_RUN )); then
        echo "  ${C_GREY}[dry-run] 跳过删除${C_RESET}"
        return 1
    fi
    if (( ASSUME_YES )); then
        echo "  ${C_GREY}[--yes] 自动确认${C_RESET}"
        return 0
    fi
    local ans
    read -r -p "  ${C_YELLOW}${prompt} [y/N]: ${C_RESET}" ans </dev/tty
    [[ "$ans" =~ ^[Yy]$ ]]
}

# 安全删除：删除前记录大小，删除后累加释放量
# 用法: safe_rm <描述> <路径...>
safe_rm() {
    local desc="$1"; shift
    local total=0 p
    for p in "$@"; do
        [[ -e "$p" ]] && total=$(( total + $(path_bytes "$p") ))
    done
    rm -rf -- "$@" 2>/dev/null
    add_freed "$total"
    ok "$desc — 释放 $(human "$total")"
    log "DELETE $desc freed=$total paths=$*"
}

# 模块是否启用
module_enabled() {
    local m="$1"
    if [[ -n "$ONLY_MODULES" ]]; then
        [[ ",$ONLY_MODULES," == *",$m,"* ]] || return 1
    fi
    if [[ -n "$SKIP_MODULES" ]]; then
        [[ ",$SKIP_MODULES," == *",$m,"* ]] && return 1
    fi
    return 0
}

require_root() {
    if [[ $EUID -ne 0 ]]; then
        err "需要 root 权限运行。请使用: sudo $SCRIPT_NAME"
        exit 1
    fi
}

# ----------------------------------------------------------------------------
# 清理模块
# ----------------------------------------------------------------------------

# 1) APT / dpkg
module_apt() {
    header "APT / dpkg 缓存与残留依赖"

    local cache_dir="/var/cache/apt/archives"
    local cache_bytes
    cache_bytes=$(path_bytes "$cache_dir")
    info "APT 包缓存 ($cache_dir): $(human "$cache_bytes")"
    if (( cache_bytes > 0 )) && confirm "清空 APT 包缓存 (apt-get clean)?"; then
        apt-get clean -y >/dev/null 2>&1
        add_freed "$cache_bytes"
        ok "APT 缓存已清空 — 释放 $(human "$cache_bytes")"
        log "apt clean freed=$cache_bytes"
    fi

    info "检查可自动移除的依赖 (autoremove) ..."
    local autoremove_list
    autoremove_list=$(apt-get -s autoremove 2>/dev/null | awk '/^Remv/{print $2}')
    if [[ -n "$autoremove_list" ]]; then
        local cnt
        cnt=$(echo "$autoremove_list" | wc -l)
        echo "${C_GREY}$(echo "$autoremove_list" | tr '\n' ' ')${C_RESET}"
        warn "可移除 $cnt 个不再需要的包"
        if confirm "执行 apt-get autoremove --purge?"; then
            local before after
            before=$(path_bytes /usr 2>/dev/null)
            apt-get autoremove --purge -y >/dev/null 2>&1
            after=$(path_bytes /usr 2>/dev/null)
            (( before > after )) && add_freed $(( before - after ))
            ok "残留依赖已移除"
            log "apt autoremove count=$cnt"
        fi
    else
        ok "没有可自动移除的依赖"
    fi

    # 旧的内核（保留当前与最新一个）
    info "检查可清理的旧内核 ..."
    local cur_kernel old_kernels
    cur_kernel=$(uname -r)
    old_kernels=$(dpkg -l 'linux-image-*' 2>/dev/null | awk '/^ii/{print $2}' \
        | grep -E 'linux-image-[0-9]' | grep -v "$cur_kernel" || true)
    if [[ -n "$old_kernels" ]]; then
        echo "${C_GREY}当前内核: $cur_kernel${C_RESET}"
        echo "${C_GREY}其它内核:${C_RESET}"
        echo "$old_kernels" | sed 's/^/    /'
        warn "建议用 'apt-get autoremove --purge' 处理旧内核（上一步通常已覆盖）。"
    else
        ok "没有多余的旧内核"
    fi
}

# 2) Snap 旧版本
module_snap() {
    header "Snap 旧版本 (/snap)"

    if ! command -v snap >/dev/null 2>&1; then
        info "未安装 snap，跳过"
        return
    fi

    local snap_bytes
    snap_bytes=$(path_bytes /var/lib/snapd/snaps 2>/dev/null)
    info "Snap 占用 (/var/lib/snapd/snaps): $(human "$snap_bytes")"

    # 列出 disabled（旧）版本
    local disabled
    disabled=$(snap list --all 2>/dev/null | awk '/disabled/{print $1, $3}')
    if [[ -z "$disabled" ]]; then
        ok "没有可清理的 snap 旧版本"
    else
        echo "${C_GREY}已禁用的旧版本 (name revision):${C_RESET}"
        echo "$disabled" | sed 's/^/    /'
        if confirm "移除所有 snap disabled 旧版本?"; then
            local before after
            before=$(path_bytes /var/lib/snapd/snaps)
            while read -r name rev; do
                [[ -n "$name" ]] || continue
                snap remove "$name" --revision="$rev" >/dev/null 2>&1 \
                    && echo "    ${C_GREEN}已移除${C_RESET} $name (rev $rev)"
                log "snap remove $name rev=$rev"
            done <<< "$disabled"
            after=$(path_bytes /var/lib/snapd/snaps)
            (( before > after )) && add_freed $(( before - after ))
            ok "Snap 旧版本清理完成"
        fi
    fi

    # 收紧保留版本数，减少未来堆积
    if (( ! DRY_RUN )); then
        local keep
        keep=$(snap get system refresh.retain 2>/dev/null || echo "")
        info "当前 snap 保留版本数 refresh.retain=${keep:-默认(3)}"
        if [[ "$keep" != "2" ]] && confirm "将 snap 保留版本数设为 2（最小值，减少占用）?"; then
            snap set system refresh.retain=2 >/dev/null 2>&1 \
                && ok "已设置 refresh.retain=2"
        fi
    fi
}

# 3) /var/log 与 journal
module_logs() {
    header "系统日志 (/var/log)"

    local log_bytes
    log_bytes=$(path_bytes /var/log)
    info "/var/log 总占用: $(human "$log_bytes")"

    # systemd journal
    if command -v journalctl >/dev/null 2>&1; then
        local jbytes
        jbytes=$(journalctl --disk-usage 2>/dev/null | grep -oE '[0-9.]+[KMGT]?B' | head -1 || echo "?")
        info "systemd journal 占用: ${jbytes:-?}"
        if confirm "压缩 journal 到最近 7 天 (journalctl --vacuum-time=7d)?"; then
            journalctl --vacuum-time=7d >/dev/null 2>&1
            ok "journal 已压缩到 7 天"
            log "journal vacuum 7d"
        fi
    fi

    # 轮转的压缩日志与 .1/.old 文件
    local rotated
    rotated=$(find /var/log -type f \( -name '*.gz' -o -name '*.xz' -o -name '*.[0-9]' \
        -o -name '*.old' -o -name '*.1' \) 2>/dev/null)
    if [[ -n "$rotated" ]]; then
        local rbytes=0 f
        while read -r f; do [[ -n "$f" ]] && rbytes=$(( rbytes + $(path_bytes "$f") )); done <<< "$rotated"
        local rcnt
        rcnt=$(echo "$rotated" | wc -l)
        warn "发现 $rcnt 个已轮转/归档日志，占用 $(human "$rbytes")"
        if confirm "删除这些已轮转的旧日志文件?"; then
            echo "$rotated" | xargs -r rm -f 2>/dev/null
            add_freed "$rbytes"
            ok "已删除轮转日志 — 释放 $(human "$rbytes")"
            log "rm rotated logs count=$rcnt freed=$rbytes"
        fi
    else
        ok "没有可清理的轮转日志"
    fi
}

# 4) /tmp 与 /var/tmp
module_tmp() {
    header "临时文件 (/tmp, /var/tmp)"

    local d
    for d in /tmp /var/tmp; do
        [[ -d "$d" ]] || continue
        local old
        old=$(find "$d" -mindepth 1 -mtime +"$TMP_AGE_DAYS" 2>/dev/null)
        local dbytes
        dbytes=$(path_bytes "$d")
        info "$d 总占用: $(human "$dbytes")（清理 ${TMP_AGE_DAYS} 天前的内容）"
        if [[ -z "$old" ]]; then
            ok "$d 没有超过 ${TMP_AGE_DAYS} 天的旧文件"
            continue
        fi
        local obytes=0 f
        while read -r f; do [[ -n "$f" ]] && obytes=$(( obytes + $(path_bytes "$f") )); done <<< "$old"
        local ocnt
        ocnt=$(echo "$old" | wc -l)
        warn "$d 中有 $ocnt 个 ${TMP_AGE_DAYS} 天前的条目，约 $(human "$obytes")"
        if confirm "删除 $d 中 ${TMP_AGE_DAYS} 天前的文件?"; then
            find "$d" -mindepth 1 -mtime +"$TMP_AGE_DAYS" -exec rm -rf -- {} + 2>/dev/null
            add_freed "$obytes"
            ok "$d 旧临时文件已清理 — 释放 $(human "$obytes")"
            log "clean $d count=$ocnt freed=$obytes"
        fi
    done
}

# 5) /root 与用户缓存
module_caches() {
    header "用户缓存 (/root, ~/.cache, 缩略图)"

    # 收集 root 与 /home/* 用户家目录
    local homes=(/root)
    local h
    for h in /home/*; do [[ -d "$h" ]] && homes+=("$h"); done

    for h in "${homes[@]}"; do
        local cache="$h/.cache"
        [[ -d "$cache" ]] || continue
        local cbytes
        cbytes=$(path_bytes "$cache")
        (( cbytes < 1048576 )) && continue   # 小于 1M 忽略
        info "$cache: $(human "$cbytes")"
        if confirm "清理 $cache 内容?"; then
            # 清内容而非删除目录本身
            find "$cache" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} + 2>/dev/null
            add_freed "$cbytes"
            ok "$cache 已清理 — 释放 $(human "$cbytes")"
            log "clean cache $cache freed=$cbytes"
        fi
    done

    # pip / npm / yarn 等常见缓存
    local extra=(
        /root/.npm/_cacache
        /root/.cache/pip
        /root/.cache/yarn
        /root/.composer/cache
    )
    local p
    for p in "${extra[@]}"; do
        [[ -d "$p" ]] || continue
        local pb
        pb=$(path_bytes "$p")
        (( pb < 1048576 )) && continue
        info "$p: $(human "$pb")"
        confirm "清理 $p?" && safe_rm "$p" "$p"
    done
}

# 6) /var/www 大文件（仅报告）
module_www() {
    header "/var/www 大文件扫描（仅报告，不自动删除）"

    if [[ ! -d /var/www ]]; then
        info "/var/www 不存在，跳过"
        return
    fi
    local www_bytes
    www_bytes=$(path_bytes /var/www)
    info "/var/www 总占用: $(human "$www_bytes")"

    echo "${C_GREY}≥ ${WWW_MIN_SIZE} 的文件:${C_RESET}"
    local found
    found=$(find /var/www -type f -size "+${WWW_MIN_SIZE}" -printf '%s\t%p\n' 2>/dev/null \
        | sort -rn | head -n "$BIGFILE_TOP_N")
    if [[ -z "$found" ]]; then
        ok "没有发现 ≥ ${WWW_MIN_SIZE} 的文件"
    else
        while IFS=$'\t' read -r sz path; do
            [[ -n "$path" ]] && printf '    %8s  %s\n' "$(human "$sz")" "$path"
        done <<< "$found"
        warn "以上为 Web 目录大文件，请人工核实后手动删除（可能为站点资源/数据）。"
    fi

    # 常见框架缓存目录提示
    local cdir
    for cdir in $(find /var/www -maxdepth 4 -type d \
        \( -name cache -o -name tmp -o -name storage \) 2>/dev/null); do
        echo "    ${C_GREY}缓存目录候选: $cdir ($(human "$(path_bytes "$cdir")"))${C_RESET}"
    done
}

# 7) 全盘大文件（仅报告）
module_bigfiles() {
    header "全盘大文件扫描（仅报告，≥ ${BIGFILE_MIN_SIZE}）"

    info "扫描中（排除 /proc /sys /dev /run）..."
    local found
    found=$(find / -xdev -type f -size "+${BIGFILE_MIN_SIZE}" -printf '%s\t%p\n' 2>/dev/null \
        | sort -rn | head -n "$BIGFILE_TOP_N")
    if [[ -z "$found" ]]; then
        ok "没有发现 ≥ ${BIGFILE_MIN_SIZE} 的文件"
    else
        echo "${C_GREY}Top $BIGFILE_TOP_N 大文件:${C_RESET}"
        while IFS=$'\t' read -r sz path; do
            [[ -n "$path" ]] && printf '    %8s  %s\n' "$(human "$sz")" "$path"
        done <<< "$found"
        warn "请人工判断是否删除上述文件。"
    fi

    # 各顶层目录占用概览
    echo
    info "顶层目录占用概览:"
    du -sh --one-file-system /root /var /snap /var/www /opt /usr /home 2>/dev/null \
        | sort -rh | sed 's/^/    /'
}

# ----------------------------------------------------------------------------
# 磁盘概览
# ----------------------------------------------------------------------------
show_disk() {
    header "磁盘使用概览"
    df -h / 2>/dev/null | sed 's/^/  /'
}

# ----------------------------------------------------------------------------
# 参数解析 / 帮助
# ----------------------------------------------------------------------------
usage() {
    cat <<EOF
${C_BOLD}$SCRIPT_NAME v$VERSION${C_RESET} — Ubuntu 22.04 系统盘清理工具

${C_BOLD}用法:${C_RESET}
  sudo $SCRIPT_NAME [选项]

${C_BOLD}选项:${C_RESET}
  --dry-run            只扫描并报告，不删除任何文件
  --yes, -y            自动确认所有可删除项（无人值守，慎用）
  --only  <模块,...>   只运行指定模块
  --skip  <模块,...>   跳过指定模块
  --tmp-age <天数>     /tmp 清理阈值（默认 $TMP_AGE_DAYS 天）
  --big-size <大小>    全盘大文件阈值（默认 $BIGFILE_MIN_SIZE）
  -h, --help           显示帮助

${C_BOLD}模块:${C_RESET} ${ALL_MODULES[*]}
  apt       APT/dpkg 缓存与残留依赖、旧内核
  snap      Snap 旧版本与保留策略
  logs      /var/log 与 systemd journal
  tmp       /tmp、/var/tmp 临时文件
  caches    /root 及用户 ~/.cache、pip/npm 等缓存
  www       /var/www 大文件（仅报告）
  bigfiles  全盘大文件（仅报告）

${C_BOLD}示例:${C_RESET}
  sudo $SCRIPT_NAME --dry-run
  sudo $SCRIPT_NAME --only apt,snap,logs
  sudo $SCRIPT_NAME --skip www,bigfiles --yes
EOF
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --dry-run)   DRY_RUN=1 ;;
            -y|--yes)    ASSUME_YES=1 ;;
            --only)      ONLY_MODULES="$2"; shift ;;
            --skip)      SKIP_MODULES="$2"; shift ;;
            --tmp-age)   TMP_AGE_DAYS="$2"; shift ;;
            --big-size)  BIGFILE_MIN_SIZE="$2"; shift ;;
            -h|--help)   usage; exit 0 ;;
            *)           err "未知参数: $1"; echo; usage; exit 1 ;;
        esac
        shift
    done
}

# ----------------------------------------------------------------------------
# 主流程
# ----------------------------------------------------------------------------
main() {
    parse_args "$@"
    require_root

    echo "${C_BOLD}${C_BLUE}╔══════════════════════════════════════════════╗${C_RESET}"
    echo "${C_BOLD}${C_BLUE}║   Ubuntu 22.04 系统盘清理工具  v$VERSION         ║${C_RESET}"
    echo "${C_BOLD}${C_BLUE}╚══════════════════════════════════════════════╝${C_RESET}"
    if (( DRY_RUN )); then
        warn "DRY-RUN 模式：只报告，不会删除任何文件"
    elif (( ASSUME_YES )); then
        warn "自动确认模式 (--yes)：将不经询问执行删除"
    else
        info "交互模式：每一项删除前都会请求确认"
    fi
    log "=== run start dry=$DRY_RUN yes=$ASSUME_YES only=$ONLY_MODULES skip=$SKIP_MODULES ==="

    local before_avail
    before_avail=$(df -B1 --output=avail / 2>/dev/null | tail -1 | tr -d ' ')

    show_disk

    local m
    for m in "${ALL_MODULES[@]}"; do
        module_enabled "$m" || continue
        "module_$m"
    done

    # 汇总
    hr
    header "清理完成"
    local after_avail diff
    after_avail=$(df -B1 --output=avail / 2>/dev/null | tail -1 | tr -d ' ')
    ok "本次估算释放空间: ${C_BOLD}$(human "$TOTAL_FREED")${C_RESET}"
    if [[ -n "$before_avail" && -n "$after_avail" ]]; then
        diff=$(( after_avail - before_avail ))
        (( diff > 0 )) && info "根分区可用空间实际增加: $(human "$diff")"
    fi
    show_disk
    info "日志已记录到 $LOG_FILE"
    log "=== run end freed=$TOTAL_FREED ==="
}

main "$@"
