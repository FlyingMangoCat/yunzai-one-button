#!/bin/bash

# ===========================================
# Yunzai一键安装脚本
# 版本: 3.0.0
# ===========================================

# ---------- 配置 ----------
VERSION="3.0.0"
SUPPORT_GROUP="658720198"
# 脚本所在目录（锚定安装位置，从任何目录启动脚本都能找到已安装的云崽）
# 注意: 用 bash <(curl ...) 管道方式运行时 BASH_SOURCE 指向 /proc/self/fd/xx（虚拟
# 文件，无法建目录），此时回退到家目录
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd || echo "$PWD")"
case "$SCRIPT_DIR" in
    /proc/*|/dev/*) SCRIPT_DIR="$HOME" ;;
esac
YUNZAI_DIR="$SCRIPT_DIR/yunzai-one-button-fmc"
CURRENT_PLATFORM=""
CURRENT_OS=""
IS_TERMUX=false

# 颜色
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
CYAN='\033[0;36m'
BLUE='\033[0;34m'
NC='\033[0m'

# 日志文件（新版 Android 限制写 /sdcard 根目录，实测可写才用，否则存到家目录）
if [ -d "/sdcard" ] && echo test > /sdcard/.yzb_write_test 2>/dev/null; then
    rm -f /sdcard/.yzb_write_test
    LOG_FILE="/sdcard/yunzai_install.log"
else
    LOG_FILE="$HOME/yunzai_install.log"
fi

# ---------- Windows 自动提权 ----------
if [[ "$OSTYPE" == "msys" || "$OSTYPE" == "cygwin" || "$OSTYPE" == "win32" ]]; then
    powershell -Command "New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent()) | ? { \$_.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) }" &>/dev/null
    if [ $? -ne 0 ]; then
        echo "正在申请管理员权限..."
        powershell -Command "Start-Process -FilePath 'bash' -ArgumentList '-c \"cd $(pwd) && bash $0\"' -Verb RunAs -WindowStyle Hidden" 2>/dev/null
        exit 0
    fi
fi

# ---------- 日志函数 ----------
log() { local msg="$1"; local t=$(date +"%Y-%m-%d %H:%M:%S"); echo -e "[$t] $msg" | tee -a "$LOG_FILE"; }
success() { log "${GREEN}[SUCCESS] $1${NC}"; }
warn() { log "${YELLOW}[WARNING] $1${NC}"; }
error() { log "${RED}[ERROR] $1${NC}"; exit 1; }

# ---------- 通用探测选源 ----------
# 对候选 URL 逐个 curl -sfL -o /dev/null GET 探活并记录 time_total 延迟，
# 输出延迟最低且可达的那个；全部不可达则无输出（调用方自行兜底）。
# 用 GET 而非 HEAD: 部分镜像站（如 MirrorZ）HEAD 返回 302 被 -f 误判失败，GET 跟跳转后稳定 200。
# 探测端点均为小文件（InRelease/simple 索引/ping），GET 下载量可忽略。
# 2026-12-22 实测: 各镜像站探测端点 GET 全链路可达，延迟排序有效；
# 重邮(mirrors.cqupt.edu.cn/mirror.redrock.team)走 Gitee 托管，连续探测会触发 Gitee 频控返回 468
# （国内用户频繁跑脚本也会撞），pick_best_mirror 遇 >=400 自动跳过已容错，
# 候选间加 1s 间隔降低频控触发概率
# 参数: 候选 URL 列表（空格分隔，路径含特殊字符时调用方自行引号包裹）
pick_best_mirror() {
    local best_url="" best_time=999999
    local url t first=true
    for url in "$@"; do
        # 候选间 1s 间隔: 重邮走 Gitee 托管，连续探测触发频控返回 468
        $first || sleep 1
        first=false
        t=$(curl -sfL --connect-timeout 8 --max-time 15 \
            -w '%{time_total}' -o /dev/null "$url" 2>/dev/null) || continue
        # t 形如 0.317399，用 awk 做浮点比较
        if awk "BEGIN{exit !($t < $best_time)}" 2>/dev/null; then
            best_time="$t"
            best_url="$url"
        fi
    done
    [ -n "$best_url" ] && echo "$best_url"
    return 0
}

# ---------- 探测最新 Node.js LTS 版本号 ----------
# 从 nodejs.org/dist/index.json 或镜像站代理取首个 lts 非 false 条目的版本号；
# 四条源全拉不到时回退写死 v26.15.1（2026-12-22 实测最新 LTS "Lithium"）
# 镜像源顺序: npmmirror → 清华 → 阿里 → 官方（前三家实测 200 代理 index.json）
detect_latest_lts() {
    local idx ver src
    for src in \
        "https://registry.npmmirror.com/-/binary/node/index.json" \
        "https://mirrors.tuna.tsinghua.edu.cn/nodejs-release/index.json" \
        "https://mirrors.aliyun.com/nodejs-release/index.json" \
        "https://nodejs.org/dist/index.json"; do
        idx=$(curl -fsSL --connect-timeout 8 --max-time 20 "$src" 2>/dev/null | grep -m1 '"lts":"')
        [ -z "$idx" ] && continue
        ver=$(echo "$idx" | sed -E 's/.*"version":"(v[0-9.]+)".*/\1/')
        [ -n "$ver" ] && { echo "$ver"; return 0; }
    done
    echo "v26.15.1"  # 2026-12-22 实测最新 LTS 基线
    return 0
}

# ---------- Termux 主源切换清华镜像 ----------
# 官方 CDN(packages-cf.termux.dev) 部分网络极慢/超时, 实测清华镜像可用;
# 已使用国内镜像则不动, 原源备份为 sources.list.bak.yzb 可随时还原
ensure_termux_mirror() {
    local src="$PREFIX/etc/apt/sources.list"
    [ -f "$src" ] || return 0
    # 空文件/无有效行会导致 pkg 报 "No mirror or mirror group selected"，先恢复备份
    if [ ! -s "$src" ] || ! grep -q "^deb " "$src"; then
        if [ -s "$src.bak.yzb" ]; then
            log "sources.list 为空或损坏，从备份恢复..."
            cp "$src.bak.yzb" "$src"
        else
            echo "deb https://mirrors.tuna.tsinghua.edu.cn/termux/apt/termux-main stable main" > "$src"
        fi
    fi
    if grep -q "mirrors.tuna.tsinghua.edu.cn\|mirrors.bfsu.edu.cn\|mirrors.ustc.edu.cn" "$src"; then
        return 0
    fi
    log "Termux 主源为官方 CDN, 切换为实测可达的国内镜像（原源已备份为 sources.list.bak.yzb）..."
    cp "$src" "$src.bak.yzb" 2>/dev/null || true
    local m
    if m=$(probe_termux_mirror termux-main stable); then
        echo "deb https://$m/termux/apt/termux-main stable main" > "$src"
        log "主源设为: $m"
    else
        echo "deb https://mirrors.tuna.tsinghua.edu.cn/termux/apt/termux-main stable main" > "$src"
        warn "镜像探测全部失败，回退清华源"
    fi
}

# ---------- 探测可用的 Termux 仓库镜像 ----------
# 2026-12-22 实测: 以下 9 家均收录 termux 主源(stable)和 x11 仓库, InRelease 全 200
# 重邮两家(mirrors.cqupt.edu.cn / mirror.redrock.team)放靠后: 2026-12-20 公告出口带宽限 100Mbps
# 官方 CDN(packages-cf.termux.dev) 部分网络不可达, 仅最后兜底
# 选择逻辑: pick_best_mirror 逐个 HEAD 探活+延迟排序, 输出延迟最低且可达的 host
TERMUX_MIRROR_HOSTS=(
    mirrors.tuna.tsinghua.edu.cn
    mirrors.ustc.edu.cn
    mirror.iscas.ac.cn
    mirrors.bfsu.edu.cn
    mirrors.nju.edu.cn
    mirrors.zju.edu.cn
    mirrors.cqupt.edu.cn
    mirror.redrock.team
    packages-cf.termux.dev
)
# 参数: 仓库名 套件名(主源是 stable, x11 仓库套件恰好也叫 x11)
probe_termux_mirror() {
    local repo="$1" suite="$2"
    local urls=()
    local host
    for host in "${TERMUX_MIRROR_HOSTS[@]}"; do
        urls+=("https://$host/termux/apt/$repo/dists/$suite/InRelease")
    done
    local best
    best=$(pick_best_mirror "${urls[@]}")
    [ -n "$best" ] || return 1
    # 从完整 URL 提取 host: https://HOST/termux/... → HOST
    echo "$best" | sed -E 's|https://([^/]+)/.*|\1|'
    return 0
}

# ---------- 配置 x11 仓库源（探测可用镜像, 自愈失效源, 如 bfsu 403） ----------
setup_x11_repo() {
    pkg install -y x11-repo 2>&1 | tee -a "$LOG_FILE" || true
    local x11src="$PREFIX/etc/apt/sources.list.d/x11.list"
    local m
    if m=$(probe_termux_mirror termux-x11 x11); then
        if [ ! -f "$x11src" ] || ! grep -q "$m" "$x11src"; then
            [ -f "$x11src" ] && cp "$x11src" "$x11src.bak.yzb" 2>/dev/null
            echo "deb https://$m/termux/apt/termux-x11 x11 main" > "$x11src"
            log "x11 源设为实测可达镜像: $m"
        fi
    else
        [ -f "$x11src" ] || echo "deb https://mirrors.tuna.tsinghua.edu.cn/termux/apt/termux-x11 x11 main" > "$x11src"
        warn "x11 镜像探测全部失败，保留现有源"
    fi
    pkg update -y 2>&1 | tee -a "$LOG_FILE" || true
}

# ---------- sqlite3 源码补丁（Termux/clang 21 专用） ----------
# sqlite3@5.1.6 的 statement.cc 两处 SQLITE_TRANSIENT 在 clang 21 下报
# invalid conversion 'int' to 'sqlite3_destructor_type'，
# 在调用点补显式强转修复；幂等，已打过的不重复处理
patch_sqlite_sources() {
    local base="$1"
    local patched=0
    while IFS= read -r f; do
        if grep -q "SQLITE_TRANSIENT" "$f" && ! grep -q "sqlite3_destructor_type)-1" "$f"; then
            sed -i 's/SQLITE_TRANSIENT)/((sqlite3_destructor_type)-1))/g' "$f"
            log "已补丁 sqlite3 源码: $f"
            patched=$((patched+1))
        fi
    done < <(find "$base/node_modules/.pnpm" -name statement.cc -path "*sqlite3*/src/*" 2>/dev/null)
    [ $patched -gt 0 ] && success "sqlite3 源码补丁完成（$patched 处）" || log "sqlite3 源码无需补丁"
}

# 进包目录执行 rebuild（真编译，实测约 1m30s）
# pnpm 8 下 `pnpm rebuild <包名选择器>` 匹配不到 overrides 注入的别名包，
# 会静默空跑返回 0（无任何输出、2~3 秒退出），必须进包目录跑
rebuild_sqlite_in_dir() {
    local target="$1" && shift
    local pkg_dir
    pkg_dir=$(find "$target/node_modules/.pnpm" -maxdepth 1 -type d -name '*sqlite3-termux*' 2>/dev/null | head -1)
    if [ -z "$pkg_dir" ]; then
        warn "未找到 sqlite3-termux 包目录，无法重编译"
        return 1
    fi
    if [ ! -d "$pkg_dir/node_modules/sqlite3" ]; then
        warn "包目录不完整（缺少 node_modules/sqlite3），无法重编译"
        return 1
    fi
    (cd "$pkg_dir/node_modules/sqlite3" && "$@") 2>&1
}

# ---------- 依赖完整性与重装 ----------
# node_modules 目录存在不代表拉全了: install 中断/降级后可能残缺,
# 校验实测 require('sqlite3') + 关键包目录非空, 全过才算"拉全了"
verify_deps_integrity() {
    local target="$1"
    [ -d "$target/node_modules" ] || return 1
    # 关键包目录非空（install 中断时常出现空壳目录）
    local pkg
    for pkg in "$target"/node_modules/.pnpm/*/node_modules/sqlite3; do
        [ -d "$pkg" ] || continue
        [ -n "$(ls -A "$pkg" 2>/dev/null)" ] || return 1
    done
    (cd "$target" && node -e "require('sqlite3')" >/dev/null 2>&1)
}

# 更彻底的修复手段: 残缺产物不可信, 清掉整体重装（含编译），3 轮重试
reinstall_deps_clean() {
    local target="$1" && shift
    log "依赖不完整，清理后整体重装..."
    rm -rf "$target/node_modules"
    local i
    for i in 1 2 3; do
        # 注意: 不能用 `pnpm install | tee` 判断成败——管道取 tee 的退出码会吞掉 install 的失败
        if (cd "$target" && env "$@" pnpm install) >>"$LOG_FILE" 2>&1; then
            return 0
        fi
        log "重装失败，重试 ($i/3)...（详见 $LOG_FILE）"
        sleep 3
    done
    return 1
}

# ---------- 1. 获取权限 ----------
get_permissions() {
    log "获取系统权限..."
    termux-setup-storage 2>/dev/null || true
    termux-wake-lock 2>/dev/null || true
    local tf=".perm_test_$$"
    if ! echo "test" > "$tf" 2>/dev/null; then error "无法写入文件，请检查目录权限"; fi
    rm -f "$tf"
    success "权限检查通过"
}

# ---------- 2. 检测平台 ----------
detect_platform() {
    log "检测当前平台..."
    if [[ "$OSTYPE" == "linux-gnu"* || "$OSTYPE" == "linux-android"* ]]; then
        CURRENT_OS="Linux"
        # Termux 判定三重依据: TERMUX_VERSION 变量 / PREFIX 指向 Termux 路径 / 固定目录存在
        if [ -n "$TERMUX_VERSION" ] || { [ -n "$PREFIX" ] && [ -d "/data/data/com.termux" ]; }; then
            CURRENT_PLATFORM="Termux"
            IS_TERMUX=true
        else
            CURRENT_PLATFORM="Linux"
        fi
    elif [[ "$OSTYPE" == "darwin"* ]]; then
        CURRENT_OS="macOS"; CURRENT_PLATFORM="macOS"
    elif [[ "$OSTYPE" == "msys" || "$OSTYPE" == "cygwin" || "$OSTYPE" == "win32" ]]; then
        CURRENT_OS="Windows"; CURRENT_PLATFORM="Windows"
    else
        CURRENT_PLATFORM="Unknown"; CURRENT_OS="Unknown"
    fi
    success "检测到平台: $CURRENT_PLATFORM ($CURRENT_OS)"
    echo -e "${GREEN}当前平台: $CURRENT_PLATFORM ($CURRENT_OS)${NC}"
}

# ---------- 3. 安装环境依赖（每项验证，失败重试） ----------
install_environment() {
    log "配置运行环境..."

    case "$CURRENT_PLATFORM" in
        "Termux")
            log "Termux 环境安装..."
            # 官方 CDN 慢时自动切国内镜像（内部已判断，已在用国内源则不动）
            ensure_termux_mirror
            # 更新源（失败不阻断，错误可见）
            pkg update -y 2>&1 | tee -a "$LOG_FILE" || true
            pkg upgrade -y 2>&1 | tee -a "$LOG_FILE" || true
            # 核心依赖逐个安装并重试，失败原因直接可见
            # 注意: Termux 仓库无 python3(包名是 python)、无 wqy 字体包, 勿照搬发行版包名
            # python/make/clang/binutils 是 node-gyp 编译工具链, sqlite3 等原生模块必需
            local core_pkgs=(nodejs-lts git redis wget curl python ffmpeg make clang binutils fontconfig)
            for pkg in "${core_pkgs[@]}"; do
                for i in 1 2 3; do
                    pkg install -y "$pkg" 2>&1 | tee -a "$LOG_FILE"
                    [ "${PIPESTATUS[0]}" -eq 0 ] && break
                    log "安装 $pkg 失败，重试 ($i/3)..."
                    sleep 2
                done
            done
            # 验证关键组件是否安装成功
            command -v node &>/dev/null || error "Node.js 安装失败，请检查 pkg 源和网络（详见日志 $LOG_FILE）"
            command -v git &>/dev/null || error "Git 安装失败"
            # Chromium 在 x11 仓库（main 仓库没有），需先启用 x11-repo；体积大易失败，不阻塞主流程
            # 检测用实际二进制名 chromium-browser（Termux 的 chromium 包装的就是它），
            # 不能用 command -v chromium（匹配不上会漏装）
            if [ ! -x "$PREFIX/bin/chromium-browser" ]; then
                setup_x11_repo
                pkg install -y chromium 2>&1 | tee -a "$LOG_FILE"
                [ "${PIPESTATUS[0]}" -ne 0 ] && warn "Chromium 安装失败，可稍后手动执行: pkg install x11-repo && pkg update && pkg install chromium"
            fi
            # 中文字体（Termux 仓库无 wqy 字体包，直接下载字体文件；缺失会导致渲染图片中文乱码）
            # 字体为 Noto Sans SC 可变 TTF（SIL OFL 开源许可，可自由再分发，替代原商业字体 SimHei）；
            # 三源依次尝试: jsDelivr → gh-proxy → GitHub raw，全部实测可用；
            # 魔数校验兼容 TTF(00 01 00 00) 与 OTF(4F 54 54 4F) 两种格式
            if ! fc-list 2>/dev/null | grep -qi "simhei\|wqy\|noto.*cjk"; then
                mkdir -p "$PREFIX/share/fonts"
                local font_urls=(
                    "https://cdn.jsdelivr.net/gh/google/fonts@main/ofl/notosanssc/NotoSansSC%5Bwght%5D.ttf"
                    "https://gh-proxy.com/https://raw.githubusercontent.com/google/fonts/main/ofl/notosanssc/NotoSansSC%5Bwght%5D.ttf"
                    "https://raw.githubusercontent.com/google/fonts/main/ofl/notosanssc/NotoSansSC%5Bwght%5D.ttf"
                )
                local font_ok=false
                for furl in "${font_urls[@]}"; do
                    curl -fL --connect-timeout 15 --max-time 300 \
                        -o "$PREFIX/share/fonts/NotoSansSC.ttf" "$furl" 2>/dev/null || continue
                    local fmag="$(head -c 4 "$PREFIX/share/fonts/NotoSansSC.ttf" 2>/dev/null | od -An -tx1 | tr -d ' \n')"
                    if [ "$fmag" = "00010000" ] || [ "$fmag" = "4f54544f" ]; then
                        font_ok=true && break
                    fi
                done
                if $font_ok && fc-cache -f >/dev/null 2>&1; then
                    success "中文字体 Noto Sans SC 安装完成"
                else
                    rm -f "$PREFIX/share/fonts/NotoSansSC.ttf"
                    warn "中文字体下载失败，渲染图片中文可能乱码，可稍后重试本项"
                fi
            fi
            # node-gyp 在 Android 上编译原生模块(sqlite3/better-sqlite3 等)会因缺
            # android_ndk_path 变量报 gyp configure error（termux-packages#19522/#20717
            # 官方确认的变通），写入 gyp 全局配置后所有后续编译永久生效
            if [ ! -f "$HOME/.gyp/include.gypi" ]; then
                mkdir -p "$HOME/.gyp"
                echo "{'variables': {'android_ndk_path': ''}}" > "$HOME/.gyp/include.gypi"
                success "已写入 gyp 全局配置，原生模块（sqlite3 等）可正常编译"
            fi
            # Termux 的 python 已是 3.12+（distutils 被移除），而旧版 node-gyp(v9.x)
            # 编译期仍 import distutils，缺失即报 ModuleNotFoundError；
            # setuptools 提供兼容层，装上后 node-gyp 可正常 configure
            if command -v python &>/dev/null && ! python -c "import distutils" 2>/dev/null; then
                log "Python 无 distutils（3.12+ 已移除），安装 setuptools 兼容层..."
                if ! command -v pip &>/dev/null; then
                    pkg install -y python-pip 2>&1 | tee -a "$LOG_FILE" || true
                fi
                # pip 镜像探测链: 2026-12-22 实测以下 9 家 simple/pip/ 全 200
                # 顺序按国内带宽稳定性排: 清华→阿里→中科大→北外→南大→上交→华为云→腾讯云→官方兜底
                local pip_mirrors=(
                    "https://pypi.tuna.tsinghua.edu.cn/simple/"
                    "https://mirrors.aliyun.com/pypi/simple/"
                    "https://mirrors.ustc.edu.cn/pypi/web/simple/"
                    "https://mirrors.bfsu.edu.cn/pypi/web/simple/"
                    "https://mirror.nju.edu.cn/pypi/web/simple/"
                    "https://mirror.sjtu.edu.cn/pypi/web/simple/"
                    "https://mirrors.huaweicloud.com/repository/pypi/simple/"
                    "https://mirrors.cloud.tencent.com/pypi/simple/"
                    "https://pypi.org/simple/"
                )
                local pip_idx
                pip_idx=$(pick_best_mirror "${pip_mirrors[@]}")
                [ -z "$pip_idx" ] && pip_idx="https://pypi.org/simple/"
                log "pip 镜像源: $pip_idx"
                # 管道退出码取 tee 的会恒为 0, 必须用 PIPESTATUS 取 pip 的真实退出码
                pip install --upgrade setuptools --index-url "$pip_idx" 2>&1 | tee -a "$LOG_FILE"
                [ "${PIPESTATUS[0]}" -ne 0 ] && \
                    warn "setuptools 安装失败，sqlite3 编译可能仍报 distutils 错误"
            fi
            # 启动 Redis
            redis-server --daemonize yes 2>/dev/null || true
            ;;

        "Linux")
            log "Linux 环境安装..."
            # 先测当前 apt 源，不健康才弹菜单换源（健康则不动）
            ensure_linux_apt_mirror
            # 检测发行版
            local distro=""
            if [ -f /etc/os-release ]; then
                distro=$(grep -i "^id=" /etc/os-release 2>/dev/null | cut -d= -f2 | tr -d '"' || echo "")
            fi
            # 安装 Node.js（非 apt 系需要手动装；apt 系优先 nodesource 源，
            # 不可达时用镜像站 nodejs-release 二进制直装兜底）
            # 2026-12-22 实测: npmmirror/清华/阿里/南大/浙大/北外/上交/重邮redrock 的 nodejs-release/ 全 200
            # 中科大走 /node/ 路径；具体文件 v26.15.1 range 请求 206 实锤
            if ! command -v node &>/dev/null; then
                local lts_ver
                lts_ver=$(detect_latest_lts)
                local lts_major=$(echo "$lts_ver" | sed 's/^v//' | cut -d. -f1)
                if command -v apt &>/dev/null; then
                    log "添加 Node.js ${lts_major}.x 源..."
                    curl -fsSL --connect-timeout 10 --max-time 30 "https://deb.nodesource.com/setup_${lts_major}.x" 2>/dev/null | bash - 2>/dev/null || true
                fi
                if ! command -v node &>/dev/null; then
                    local node_arch=""
                    case "$(uname -m)" in
                        x86_64) node_arch="x64" ;;
                        aarch64|arm64) node_arch="arm64" ;;
                    esac
                    if [ -n "$node_arch" ]; then
                        log "nodesource 不可用，从镜像站直装 Node.js ${lts_ver}..."
                        # 二进制镜像探测链: npmmirror → 清华 → 阿里 → 南大 → 浙大 → 北外 → 上交 → 重邮redrock → 官方兜底
                        local node_bases=(
                            "https://registry.npmmirror.com/-/binary/node"
                            "https://mirrors.tuna.tsinghua.edu.cn/nodejs-release"
                            "https://mirrors.aliyun.com/nodejs-release"
                            "https://mirrors.nju.edu.cn/nodejs-release"
                            "https://mirrors.zju.edu.cn/nodejs-release"
                            "https://mirrors.bfsu.edu.cn/nodejs-release"
                            "https://mirror.sjtu.edu.cn/nodejs-release"
                            "https://mirror.redrock.team/nodejs-release"
                            "https://nodejs.org/dist"
                        )
                        # 中科大路径特殊: /node/ 而非 /nodejs-release/，单独追加到链首
                        local node_probe_urls=()
                        local nb
                        for nb in "${node_bases[@]}"; do
                            node_probe_urls+=("${nb}/${lts_ver}/")
                        done
                        local node_best_base
                        node_best_base=$(pick_best_mirror "${node_probe_urls[@]}")
                        [ -z "$node_best_base" ] && node_best_base="https://nodejs.org/dist/${lts_ver}/"
                        # 从探测到的 base URL 提取前缀（去掉 /${lts_ver}/ 后缀）
                        node_best_base=$(echo "$node_best_base" | sed "s|/${lts_ver}/$||")
                        local node_tar_url="${node_best_base}/${lts_ver}/node-${lts_ver}-linux-${node_arch}.tar.xz"
                        curl -fsSL --connect-timeout 10 --max-time 180 \
                            "$node_tar_url" \
                            -o /tmp/node.tar.xz 2>/dev/null \
                        && mkdir -p /usr/local/lib/nodejs \
                        && tar -xJf /tmp/node.tar.xz -C /usr/local/lib/nodejs \
                        && ln -sf "/usr/local/lib/nodejs/node-${lts_ver}-linux-${node_arch}/bin/node" /usr/local/bin/node \
                        && ln -sf "/usr/local/lib/nodejs/node-${lts_ver}-linux-${node_arch}/bin/npm" /usr/local/bin/npm \
                        && ln -sf "/usr/local/lib/nodejs/node-${lts_ver}-linux-${node_arch}/bin/npx" /usr/local/bin/npx \
                        && rm -f /tmp/node.tar.xz \
                        && log "Node.js ${lts_ver} 安装完成（来源: ${node_best_base}）"
                    fi
                fi
            fi
            # 按包管理器设置安装命令和包名
            local pm_install=""
            local pkgs=()
            if command -v apt &>/dev/null; then
                export DEBIAN_FRONTEND=noninteractive
                pm_install="apt-get install -y"
                # Debian 包名是 chromium，Ubuntu 是 chromium-browser
                local chromium_pkg="chromium-browser"
                local fonts_pkg="fonts-wqy-microhei fonts-wqy-zenhei"
                case "$distro" in
                    debian) chromium_pkg="chromium" ;;
                    ubuntu|mint|pop) chromium_pkg="chromium-browser" ;;
                esac
                pkgs=(nodejs git redis-server "$chromium_pkg" $fonts_pkg ffmpeg python3 python3-pip)
            elif command -v dnf &>/dev/null; then
                pm_install="dnf install -y"
                case "$distro" in
                    fedora) pkgs=(nodejs git redis chromium ffmpeg google-noto-sans-cjk-sc-fonts python3 python3-pip) ;;
                    rhel|centos|rocky|alma) pkgs=(nodejs git redis chromium ffmpeg google-noto-sans-cjk-sc-fonts python3 python3-pip) ;;
                esac
            elif command -v yum &>/dev/null; then
                pm_install="yum install -y"
                pkgs=(nodejs git redis chromium ffmpeg google-noto-sans-cjk-sc-fonts python3)
            elif command -v pacman &>/dev/null; then
                pm_install="pacman -S --noconfirm"
                pkgs=(nodejs git redis chromium wqy-microhei ffmpeg python python-pip)
            elif command -v zypper &>/dev/null; then
                pm_install="zypper install -y"
                pkgs=(nodejs git redis chromium wqy-microhei-mono ffmpeg python3 python3-pip)
            elif command -v apk &>/dev/null; then
                pm_install="apk add"
                pkgs=(nodejs git redis chromium font-noto-cjk ffmpeg python3 py3-pip)
            else
                error "不支持的 Linux 包管理器"
            fi
            for pkg in "${pkgs[@]}"; do
                for i in 1 2 3; do
                    $pm_install "$pkg" && break
                    log "安装 $pkg 失败，重试 ($i/3)..."
                    sleep 2
                done
            done
            # 验证关键组件是否安装成功
            command -v node &>/dev/null || error "Node.js 安装失败，请检查 apt 源和网络"
            command -v git &>/dev/null || error "Git 安装失败"
            # 启动 Redis
            systemctl start redis-server 2>/dev/null || service redis-server start 2>/dev/null || redis-server --daemonize yes 2>/dev/null || true
            ;;

        "macOS")
            log "macOS 环境安装..."
            if ! command -v brew &>/dev/null; then
                /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
            fi
            for pkg in node redis chromium ffmpeg python3; do
                for i in 1 2 3; do
                    brew install "$pkg" 2>/dev/null && break
                    log "安装 $pkg 失败，重试 ($i/3)..."
                    sleep 2
                done
            done
            # 验证关键组件是否安装成功
            command -v node &>/dev/null || error "Node.js 安装失败，请检查 Homebrew 安装"
            command -v git &>/dev/null || error "Git 安装失败"
            brew services start redis 2>/dev/null || true
            ;;

        "Windows")
            log "Windows 环境安装..."
            # Node.js（验证安装）
            if ! command -v node &>/dev/null; then
                log "安装 Node.js..."
                # Windows msi 下载也走最新 LTS + 镜像链（2026-12-22 实测各镜像 nodejs-release/ 含 win-x64-msi）
                local win_lts_ver
                win_lts_ver=$(detect_latest_lts)
                local win_node_urls=(
                    "https://registry.npmmirror.com/-/binary/node/${win_lts_ver}/node-${win_lts_ver}-x64.msi"
                    "https://mirrors.tuna.tsinghua.edu.cn/nodejs-release/${win_lts_ver}/node-${win_lts_ver}-x64.msi"
                    "https://mirrors.aliyun.com/nodejs-release/${win_lts_ver}/node-${win_lts_ver}-x64.msi"
                    "https://nodejs.org/dist/${win_lts_ver}/node-${win_lts_ver}-x64.msi"
                )
                local win_msi=""
                local wurl
                for wurl in "${win_node_urls[@]}"; do
                    curl -fsSL --connect-timeout 10 --max-time 180 -o /tmp/node-installer.msi "$wurl" 2>/dev/null && win_msi="/tmp/node-installer.msi" && break
                    rm -f /tmp/node-installer.msi
                done
                if [ -n "$win_msi" ] && [ -f "$win_msi" ] && [ "$(head -c 2 "$win_msi" 2>/dev/null)" = "$(printf '\xd0\xcf')" ]; then
                    powershell -Command "Start-Process msiexec -ArgumentList '/i \"$(cygpath -w "$win_msi")\" /quiet /norestart' -Wait -NoNewWindow" 2>/dev/null || true
                    rm -f "$win_msi"
                    sleep 5
                fi
                export PATH="$PATH:/c/Program Files/nodejs"
                command -v node &>/dev/null || error "Node.js 安装失败"
            fi
            success "Node.js $(node --version) 已就绪"
            # npm
            command -v npm &>/dev/null || error "npm 未安装"
            success "npm $(npm --version) 已就绪"
            # git
            command -v git &>/dev/null || error "Git 安装失败"
            # Redis（验证安装，winget 优先）
            local redis_ok=false
            for i in 1 2 3; do
                # 尝试连接已有 Redis
                redis-cli ping 2>/dev/null && redis_ok=true && break
                # 找到 redis-server 就启动
                local redis_exe=""
                for p in "/c/Program Files/Redis/redis-server.exe" "$PROGRAMFILES/Redis/redis-server.exe"; do
                    [ -f "$p" ] && redis_exe="$p" && break
                done
                command -v redis-server &>/dev/null && redis_exe="redis-server"
                if [ -n "$redis_exe" ]; then
                    "$redis_exe" --daemonize yes 2>/dev/null || true
                    sleep 2
                    # 添加 PATH
                    export PATH="$PATH:$(dirname "$redis_exe")"
                    redis-cli ping 2>/dev/null && redis_ok=true && break
                fi
                log "安装 Redis (尝试 $i/3)..."
                # winget 安装
                if command -v winget &>/dev/null; then
                    winget install -e --id Redis.Redis --accept-source-agreements 2>/dev/null || true
                    sleep 5
                    # 安装后查找 redis-server
                    for p in "/c/Program Files/Redis/redis-server.exe" "$PROGRAMFILES/Redis/redis-server.exe"; do
                        [ -f "$p" ] && redis_exe="$p" && break
                    done
                    if [ -n "$redis_exe" ]; then
                        export PATH="$PATH:$(dirname "$redis_exe")"
                        "$redis_exe" --daemonize yes 2>/dev/null || true
                        sleep 2
                        redis-cli ping 2>/dev/null && redis_ok=true && break
                    fi
                fi
                # zip 下载解压安装（redis-windows 项目现以 zip 分发，无 MSI）
                # 动态取 latest release 的 Windows-x64-cygwin.zip 资产名（项目随版本改资产名,
                # 写死版本号在旧资产被清理后 404）; API 直连失败退 gh-proxy 代理的 API 再解析,
                # 下载地址同样给 直连/gh-proxy 两条
                local redis_asset
                redis_asset=$(curl -fsSL --connect-timeout 10 --max-time 20 \
                    "https://api.github.com/repos/redis-windows/redis-windows/releases/latest" 2>/dev/null \
                    | grep -oE '"browser_download_url":\s*"[^"]*Windows-x64-cygwin\.zip"' \
                    | head -n 1 | grep -oE 'https[^"]+')
                if [ -z "$redis_asset" ]; then
                    redis_asset=$(curl -fsSL --connect-timeout 10 --max-time 30 \
                        "https://gh-proxy.com/https://api.github.com/repos/redis-windows/redis-windows/releases/latest" 2>/dev/null \
                        | grep -oE '"browser_download_url":\s*"[^"]*Windows-x64-cygwin\.zip"' \
                        | head -n 1 | grep -oE 'https[^"]+')
                fi
                local redis_urls=()
                [ -n "$redis_asset" ] && redis_urls+=("$redis_asset")
                # gh-proxy 代理同款资产地址（资产名解析失败时放弃 zip 路, 交给下一轮重试）
                [ -n "$redis_asset" ] && redis_urls+=("https://gh-proxy.com/$redis_asset")
                local downloaded=""
                for url in "${redis_urls[@]}"; do
                    curl -fsSL --connect-timeout 10 --max-time 180 -o /tmp/redis.zip "$url" 2>/dev/null && downloaded="/tmp/redis.zip" && break
                done
                if [ -n "$downloaded" ] && [ -f "$downloaded" ]; then
                    # 校验 zip 魔数（PK），防 404 页面/HTML 被当包解压
                    if [ "$(head -c 2 "$downloaded" 2>/dev/null)" = "PK" ]; then
                        mkdir -p "/c/Program Files/Redis"
                        powershell -Command "Expand-Archive -Force -Path '$(cygpath -w "$downloaded")' -DestinationPath 'C:\Program Files\Redis'" 2>/dev/null || true
                    else
                        warn "下载的 Redis 包无效（非 zip），跳过"
                    fi
                    rm -f "$downloaded"
                    sleep 2
                    # zip 可能带一层顶层目录，find 逐行读取定位（路径含空格安全）
                    while IFS= read -r p; do
                        [ -f "$p" ] && redis_exe="$p" && break
                    done <<EOF
$(ls "/c/Program Files/Redis/redis-server.exe" 2>/dev/null; find "/c/Program Files/Redis" -mindepth 2 -maxdepth 2 -name redis-server.exe 2>/dev/null)
EOF
                    if [ -n "$redis_exe" ]; then
                        export PATH="$PATH:$(dirname "$redis_exe")"
                        "$redis_exe" --daemonize yes 2>/dev/null || true
                        sleep 2
                        redis-cli ping 2>/dev/null && redis_ok=true && break
                    fi
                fi
                sleep 3
            done
            $redis_ok && success "Redis 已就绪" || warn "Redis 未就绪，请手动启动后重试"
            # Chromium（通过 puppeteer）
            if ! command -v chromium &>/dev/null; then
                log "安装 Chromium..."
                npx puppeteer browsers install chrome 2>/dev/null || warn "Chromium 安装失败"
            fi
            # 刷新 PATH
            export PATH="$PATH:/c/Program Files/nodejs:$LOCALAPPDATA/Programs/Redis"
            ;;

        *)
            error "不支持的平台: $CURRENT_PLATFORM"
            ;;
    esac

    success "环境配置完成"
}

# ---------- Linux apt 换源（先测后换 + 数字菜单选源） ----------
# 设计: 先探测当前源 InRelease 可达性+延迟; 健康则不动; 不健康才弹菜单让用户选
# 2026-12-22 实测: Ubuntu/Debian 候选镜像 InRelease 全 200（重邮 Debian 时通时超时放最末）
# 兼容传统 sources.list 和 deb822 新格式（Debian 12+/Ubuntu 24.04+）; 非交互环境自动跳过
ensure_linux_apt_mirror() {
    local distro="" codename=""
    [ -f /etc/os-release ] || return 0
    distro=$(grep -i "^ID=" /etc/os-release 2>/dev/null | cut -d= -f2 | tr -d '"' || echo "")
    codename=$(grep -i "^VERSION_CODENAME=" /etc/os-release 2>/dev/null | cut -d= -f2 | tr -d '"' || echo "")
    [ -z "$distro" ] || [ -z "$codename" ] && return 0
    # 仅 Debian/Ubuntu 系需要换源
    case "$distro" in
        debian|ubuntu|mint|pop) ;;
        *) return 0 ;;
    esac
    # 非交互环境（无 tty）自动跳过，避免 read 阻塞
    [ -t 0 ] || { log "非交互环境，跳过 apt 换源"; return 0; }

    # 候选镜像基址（2026-12-22 实测 Ubuntu/Debian InRelease 全 200）
    local mirror_bases=(
        "https://mirrors.tuna.tsinghua.edu.cn"
        "https://mirrors.aliyun.com"
        "https://mirrors.ustc.edu.cn"
        "https://mirrors.bfsu.edu.cn"
        "https://mirrors.nju.edu.cn"
        "https://mirrors.zju.edu.cn"
        "https://mirror.sjtu.edu.cn"
        "https://mirrors.cqupt.edu.cn"
    )
    # 探测路径: Ubuntu → /ubuntu/dists/$codename/InRelease; Debian → /debian/dists/$codename/InRelease
    local repo_path="$distro"
    [ "$distro" = "ubuntu" ] || [ "$distro" = "mint" ] || [ "$distro" = "pop" ] && repo_path="ubuntu"
    local probe_urls=()
    local mb
    for mb in "${mirror_bases[@]}"; do
        probe_urls+=("${mb}/${repo_path}/dists/${codename}/InRelease")
    done

    # 先测当前源: 从 sources.list 或 deb822 文件提取第一个 URI 探活
    local current_src="" current_ok=false current_time=999999
    local src_file="/etc/apt/sources.list"
    [ -f /etc/apt/sources.list.d/debian.sources ] && src_file="/etc/apt/sources.list.d/debian.sources"
    [ -f /etc/apt/sources.list.d/ubuntu.sources ] && src_file="/etc/apt/sources.list.d/ubuntu.sources"
    if [ -f "$src_file" ]; then
        # 提取第一个 http(s) URI（兼容传统 deb 行和 deb822 URIs: 行）
        current_src=$(grep -oE 'https?://[^/ ]+' "$src_file" 2>/dev/null | head -n 1)
    fi
    if [ -n "$current_src" ]; then
        local t
        t=$(curl -sfL -I --connect-timeout 8 --max-time 15 \
            -w '%{time_total}' -o /dev/null "${current_src}/${repo_path}/dists/${codename}/InRelease" 2>/dev/null) && \
            { current_ok=true; current_time="$t"; }
    fi
    # 当前源健康（可达且延迟 < 5s）则不动
    if $current_ok && awk "BEGIN{exit !($current_time < 5)}" 2>/dev/null; then
        log "当前 apt 源健康（延迟 ${current_time}s），跳过换源"
        return 0
    fi
    log "当前 apt 源不可达或延迟过高（${current_time}s），探测可用镜像..."

    # 探测候选镜像
    local best
    best=$(pick_best_mirror "${probe_urls[@]}")
    if [ -z "$best" ]; then
        warn "所有镜像探测失败，保持当前源不变"
        return 0
    fi
    local best_host
    best_host=$(echo "$best" | sed -E 's|https://([^/]+)/.*|\1|')
    # 提取镜像名（host 中取可读部分）
    local best_name
    best_name=$(echo "$best_host" | sed -E 's/mirrors\.//;s/mirror\.//;s/\.edu\.cn//;s/\.com//')

    # 弹数字菜单
    echo ""
    echo -e "${YELLOW}========== apt 镜像源选择 ==========${NC}"
    echo -e "${GREEN}推荐: ${best_name}（延迟最低，风险自负：第三方镜像可能有同步延迟）${NC}"
    echo -e "当前源: ${current_src:-未检测到}（${current_time}s）"
    echo ""
    # 列出前 4 个候选供用户选择（0=不换官方硬上）
    local menu_hosts=()
    local mi
    for mi in 0 1 2 3; do
        [ $mi -lt ${#probe_urls[@]} ] || break
        menu_hosts+=("${probe_urls[$mi]}")
        local h_name
        h_name=$(echo "${probe_urls[$mi]}" | sed -E 's|https://([^/]+)/.*|\1|;s/mirrors\.//;s/mirror\.//')
        echo -e "  [$((mi+1))] $h_name"
    done
    echo -e "  [0] 不换，使用官方源硬上"
    echo -e "${YELLOW}=====================================${NC}"
    local choice=""
    read -p "请选择 (0-4, 默认 0): " choice || choice="0"
    [ -z "$choice" ] && choice="0"
    if [ "$choice" = "0" ]; then
        log "用户选择不换源，使用官方源"
        return 0
    fi
    # 选中的镜像
    local sel_idx=$((choice-1))
    [ $sel_idx -ge 0 ] && [ $sel_idx -lt ${#probe_urls[@]} ] || sel_idx=0
    local sel_base
    sel_base=$(echo "${probe_urls[$sel_idx]}" | sed -E "s|/${repo_path}/dists/.*||")
    log "用户选择镜像: $sel_base"

    # 备份原源文件
    if [ -f "$src_file" ]; then
        cp "$src_file" "${src_file}.bak.yzb" 2>/dev/null || true
        log "原源已备份为 ${src_file}.bak.yzb"
    fi

    # 写入新源（兼容传统格式和 deb822 格式）
    if [[ "$src_file" == *.sources ]]; then
        # deb822 格式: 替换 URIs: 行
        sed -i "s|URIs:.*|URIs: ${sel_base}/${repo_path}/|g" "$src_file" 2>/dev/null || \
            warn "deb822 格式写入失败，请手动编辑 $src_file"
    else
        # 传统 sources.list: 重写全部 deb 行
        local security_repo="${repo_path}-security"
        [ "$distro" = "debian" ] && security_repo="debian-security"
        cat > "$src_file" <<EOF
deb ${sel_base}/${repo_path} ${codename} main restricted universe multiverse
deb ${sel_base}/${repo_path} ${codename}-updates main restricted universe multiverse
deb ${sel_base}/${repo_path} ${codename}-backports main restricted universe multiverse
deb ${sel_base}/${security_repo} ${codename}-security main restricted universe multiverse
EOF
        log "传统 sources.list 已重写"
    fi
    # 更新源索引
    apt-get update -y 2>&1 | tee -a "$LOG_FILE" || warn "apt-get update 失败，请检查网络后手动执行"
    success "apt 镜像源切换完成: $sel_base"
}

# ---------- Node 版本门槛检查 ----------
# 本体 README 要求: MangoCat-Yunzai README:17 "版本至少v20.6以上"、:136 "不满足请去升级版本"
# 低于基线时弹菜单: [1] 自动升级最新 LTS [2] 手动升级指引 [0] 返回菜单不装
# 自动升级按平台: Linux 走二进制镜像链 / Termux 试 pkg upgrade / Windows·macOS 给手动指引
# 自动升级失败 → 自动弹出手动指引
check_node_version() {
    local min_major=20 min_minor=6
    command -v node &>/dev/null || { warn "Node.js 未安装，请先安装环境依赖"; return 1; }
    local cur_ver cur_major cur_minor
    cur_ver=$(node -v 2>/dev/null | sed 's/^v//')
    cur_major=$(echo "$cur_ver" | cut -d. -f1)
    cur_minor=$(echo "$cur_ver" | cut -d. -f2)
    [ -z "$cur_major" ] && { warn "无法解析 Node 版本"; return 1; }
    # 比较: major > min 或 (major == min && minor >= min_minor)
    if [ "$cur_major" -gt "$min_major" ] 2>/dev/null || \
       { [ "$cur_major" -eq "$min_major" ] 2>/dev/null && [ "$cur_minor" -ge "$min_minor" ] 2>/dev/null; }; then
        log "Node.js v${cur_ver} 满足本体要求 (>=$min_major.$min_minor)"
        return 0
    fi
    echo ""
    echo -e "${RED}========== Node.js 版本过低 ==========${NC}"
    echo -e "当前: ${GREEN}v${cur_ver}${NC}    本体要求: ${GREEN}>=${min_major}.${min_minor}${NC}"
    echo -e "出处: 芒果猫本体 README:17 \"版本至少v20.6以上\""
    echo ""
    echo -e "  [1] 自动升级至最新 LTS"
    echo -e "  [2] 手动升级指引"
    echo -e "  [0] 返回菜单（不继续安装）"
    echo -e "${RED}=====================================${NC}"
    [ -t 0 ] || { warn "非交互环境，无法弹出升级菜单，请手动升级 Node >= ${min_major}.${min_minor}"; return 1; }
    local choice=""
    read -p "请选择 (0-2): " choice || choice="0"
    [ -z "$choice" ] && choice="0"
    case "$choice" in
        1)
            log "尝试自动升级 Node.js..."
            local upgrade_ok=false
            if [ "$IS_TERMUX" = "true" ]; then
                # Termux: 试 pkg upgrade nodejs-lts（仓库版本可能仍低于基线，失败落手动）
                pkg upgrade nodejs-lts -y 2>&1 | tee -a "$LOG_FILE" || true
                command -v node &>/dev/null && {
                    local new_ver=$(node -v | sed 's/^v//')
                    local new_major=$(echo "$new_ver" | cut -d. -f1)
                    local new_minor=$(echo "$new_ver" | cut -d. -f2)
                    if [ "$new_major" -gt "$min_major" ] 2>/dev/null || \
                       { [ "$new_major" -eq "$min_major" ] 2>/dev/null && [ "$new_minor" -ge "$min_minor" ] 2>/dev/null; }; then
                        success "Node.js 已升级至 v${new_ver}"
                        upgrade_ok=true
                    fi
                }
            elif [ "$CURRENT_PLATFORM" = "Linux" ]; then
                # Linux: 复用 install_environment 的二进制镜像链逻辑
                local lts_ver lts_major node_arch
                lts_ver=$(detect_latest_lts)
                lts_major=$(echo "$lts_ver" | sed 's/^v//' | cut -d. -f1)
                case "$(uname -m)" in
                    x86_64) node_arch="x64" ;;
                    aarch64|arm64) node_arch="arm64" ;;
                    *) node_arch="" ;;
                esac
                if [ -n "$node_arch" ]; then
                    local node_bases=(
                        "https://registry.npmmirror.com/-/binary/node"
                        "https://mirrors.tuna.tsinghua.edu.cn/nodejs-release"
                        "https://mirrors.aliyun.com/nodejs-release"
                        "https://mirrors.nju.edu.cn/nodejs-release"
                        "https://mirrors.zju.edu.cn/nodejs-release"
                        "https://mirrors.bfsu.edu.cn/nodejs-release"
                        "https://mirror.sjtu.edu.cn/nodejs-release"
                        "https://mirror.redrock.team/nodejs-release"
                        "https://nodejs.org/dist"
                    )
                    local node_probe_urls=() nb
                    for nb in "${node_bases[@]}"; do
                        node_probe_urls+=("${nb}/${lts_ver}/")
                    done
                    local node_best_base
                    node_best_base=$(pick_best_mirror "${node_probe_urls[@]}")
                    [ -z "$node_best_base" ] && node_best_base="https://nodejs.org/dist/${lts_ver}/"
                    node_best_base=$(echo "$node_best_base" | sed "s|/${lts_ver}/$||")
                    local node_tar_url="${node_best_base}/${lts_ver}/node-${lts_ver}-linux-${node_arch}.tar.xz"
                    curl -fsSL --connect-timeout 10 --max-time 180 "$node_tar_url" -o /tmp/node.tar.xz 2>/dev/null \
                    && mkdir -p /usr/local/lib/nodejs \
                    && tar -xJf /tmp/node.tar.xz -C /usr/local/lib/nodejs \
                    && ln -sf "/usr/local/lib/nodejs/node-${lts_ver}-linux-${node_arch}/bin/node" /usr/local/bin/node \
                    && ln -sf "/usr/local/lib/nodejs/node-${lts_ver}-linux-${node_arch}/bin/npm" /usr/local/bin/npm \
                    && ln -sf "/usr/local/lib/nodejs/node-${lts_ver}-linux-${node_arch}/bin/npx" /usr/local/bin/npx \
                    && rm -f /tmp/node.tar.xz \
                    && { hash -r; upgrade_ok=true; }
                    $upgrade_ok && success "Node.js ${lts_ver} 升级完成（来源: ${node_best_base}）"
                fi
            else
                # Windows/macOS: 无通用自动升级路径，直接落手动指引
                log "当前平台（${CURRENT_PLATFORM}）无通用自动升级路径，转手动指引"
            fi
            # 自动升级失败 → 弹手动指引
            if ! $upgrade_ok; then
                warn "自动升级失败，转手动指引"
                echo ""
                echo -e "${CYAN}========== 手动升级 Node.js 指引 ==========${NC}"
                echo -e "1. 访问 ${GREEN}https://nodejs.org/zh-cn/download${NC} 下载最新 LTS"
                echo -e "2. 或从镜像站下载（国内更快）:"
                echo -e "   清华: ${GREEN}https://mirrors.tuna.tsinghua.edu.cn/nodejs-release/${NC}"
                echo -e "   阿里: ${GREEN}https://mirrors.aliyun.com/nodejs-release/${NC}"
                echo -e "   npmmirror: ${GREEN}https://registry.npmmirror.com/-/binary/node/${NC}"
                echo -e "3. Windows: 双击 msi 安装；macOS: brew install node@${lts_major:-26}；Linux: 解压 tar.xz 后 ln -sf 到 /usr/local/bin"
                echo -e "4. 升级后验证: ${GREEN}node -v${NC}（需 >= ${min_major}.${min_minor}）"
                echo -e "${CYAN}========================================${NC}"
                return 1
            fi
            # 升级后复检
            local recheck_ver=$(node -v 2>/dev/null | sed 's/^v//')
            local recheck_major=$(echo "$recheck_ver" | cut -d. -f1)
            local recheck_minor=$(echo "$recheck_ver" | cut -d. -f2)
            if [ "$recheck_major" -gt "$min_major" ] 2>/dev/null || \
               { [ "$recheck_major" -eq "$min_major" ] 2>/dev/null && [ "$recheck_minor" -ge "$min_minor" ] 2>/dev/null; }; then
                success "复检通过: Node.js v${recheck_ver}"
                return 0
            else
                warn "升级后版本仍低于要求，转手动指引"
                echo -e "${CYAN}手动升级: https://nodejs.org/zh-cn/download 或镜像站（见上方链接）${NC}"
                return 1
            fi
            ;;
        2)
            echo ""
            echo -e "${CYAN}========== 手动升级 Node.js 指引 ==========${NC}"
            echo -e "1. 访问 ${GREEN}https://nodejs.org/zh-cn/download${NC} 下载最新 LTS"
            echo -e "2. 或从镜像站下载（国内更快）:"
            echo -e "   清华: ${GREEN}https://mirrors.tuna.tsinghua.edu.cn/nodejs-release/${NC}"
            echo -e "   阿里: ${GREEN}https://mirrors.aliyun.com/nodejs-release/${NC}"
            echo -e "   npmmirror: ${GREEN}https://registry.npmmirror.com/-/binary/node/${NC}"
            echo -e "3. Windows: 双击 msi 安装；macOS: brew install node；Linux: 解压 tar.xz 后 ln -sf 到 /usr/local/bin"
            echo -e "4. 升级后验证: ${GREEN}node -v${NC}（需 >= ${min_major}.${min_minor}）"
            echo -e "${CYAN}========================================${NC}"
            return 1
            ;;
        *)
            log "用户选择不继续安装"
            return 1
            ;;
    esac
}

# ---------- 4. 安装云崽 ----------
install_yunzai() {
    local repo_url="$1"
    local version_name="$2"

    echo -e "\n${CYAN}========== 开始安装 $version_name ==========${NC}"

    # 4.1 获取权限
    get_permissions

    # 4.2 检测平台
    detect_platform

    # 4.3 安装环境依赖
    install_environment

    # 4.4 创建总目录（优先复用已有安装位置，兼容旧版以 $PWD 锚定的历史安装）
    local existing_base
    if existing_base=$(find_yunzai_base 2>/dev/null); then
        YUNZAI_DIR="$existing_base"
        log "检测到已有安装目录: $YUNZAI_DIR"
    fi
    mkdir -p "$YUNZAI_DIR" || error "创建目录 $YUNZAI_DIR 失败"

    # 4.5 克隆代码（含重试+镜像）
    local repo_name=$(basename "$repo_url" .git)
    if [ -d "$YUNZAI_DIR/$repo_name" ] && [ -f "$YUNZAI_DIR/$repo_name/package.json" ]; then
        log "云崽代码已存在，跳过克隆"
        YUNZAI_DIR="$YUNZAI_DIR/$repo_name"
    else
        log "克隆 $version_name 代码..."
        local clone_urls=("$repo_url")
        if echo "$repo_url" | grep -q "gitee.com"; then
            local rp=$(echo "$repo_url" | sed 's|https://gitee.com/||' | sed 's|\.git$||')
            if echo "$rp" | grep -q "huifeidemangguomao/MangoCat-Yunzai"; then
                clone_urls+=("https://github.com/FlyingMangoCat/MangoCat-Yunzai.git" "https://gh-proxy.com/https://github.com/FlyingMangoCat/MangoCat-Yunzai.git" "https://gitcode.com/bairimenggongchang/MangoCat-Yunzai.git")
            fi
            if echo "$rp" | grep -q "yoimiya-kokomi/Miao-Yunzai"; then
                clone_urls+=("https://github.com/yoimiya-kokomi/Miao-Yunzai.git" "https://gh-proxy.com/https://github.com/yoimiya-kokomi/Miao-Yunzai.git" "https://gitcode.com/huifeidemangguomao/Miao-Yunzai.git")
            fi
        fi
        if echo "$repo_url" | grep -q "github.com"; then
            local rp=$(echo "$repo_url" | sed 's|https://github.com/||')
            clone_urls+=("https://gh-proxy.com/https://github.com/$rp")
        fi
        local ok=false
        local repo_name=$(basename "$repo_url" .git)
        for url in "${clone_urls[@]}"; do
            for i in 1 2 3; do
                git clone --depth=1 "$url" "$YUNZAI_DIR/$repo_name" 2>/dev/null && \
                [ -f "$YUNZAI_DIR/$repo_name/package.json" ] && ok=true && break 2
                log "克隆失败，重试 ($i/3)..."
                sleep 2
            done
        done
        $ok || error "代码克隆失败，请检查网络"
        # 更新 YUNZAI_DIR 为云崽根目录
        YUNZAI_DIR="$YUNZAI_DIR/$repo_name"
        success "代码克隆完成"
    fi

    # 4.5.5 Node 版本门槛检查（本体要求 >= 20.6，低于则弹菜单升级/手动指引/退出）
    if ! check_node_version; then
        error "Node.js 版本不满足本体要求（>= 20.6），请升级后重新运行"
    fi

    # 4.6 全局安装 pnpm（优先 Corepack：版本由本体 package.json 的 packageManager 字段固定）
    log "安装 pnpm..."
    # npm registry 探测链: 2026-12-22 实测以下 5 家均返回真 registry 元数据（/npm/react 为 JSON）
    # 华为云剔除: 200 但返回 HTML 网页非 registry；腾讯云/重邮/MirrorZ 内容验真通过
    # 顺序: npmmirror(阿里,国内带宽最优) → 腾讯云 → 重邮 → MirrorZ(cernet) → 官方兜底
    local npm_registries=(
        "https://registry.npmmirror.com"
        "https://mirrors.cloud.tencent.com/npm/"
        "https://mirrors.cqupt.edu.cn/npm/"
        "https://mirrors.cernet.edu.cn/npm/"
        "https://registry.npmjs.org/"
    )
    local npm_reg
    npm_reg=$(pick_best_mirror "${npm_registries[@]}")
    [ -z "$npm_reg" ] && npm_reg="https://registry.npmmirror.com"
    # 仅当当前是官方源时才切换，避免覆盖用户自定义配置
    if npm config get registry 2>/dev/null | grep -q "registry.npmjs.org"; then
        npm config set registry "$npm_reg" 2>/dev/null || true
        log "已切换 npm 源为: $npm_reg"
    fi
    local node_ver=$(node -v | sed 's/v//' | cut -d. -f1)
    # Termux/Android 文件系统不支持新版 pnpm 的 lock_shared()，必须用 pnpm@8；
    # 已装了新版 pnpm 的也要降级（不能只在未安装时固定）。
    # Termux 同时不走 Corepack：本体 package.json 固定的 pnpm@12 在 Termux 跑不了，
    # 启用 Corepack 后进入项目目录会被强切到 12.x 导致安装失败。
    if [ "$IS_TERMUX" = "true" ] && command -v pnpm &>/dev/null; then
        local pnpm_major=$(pnpm --version 2>/dev/null | cut -d. -f1)
        if [ -n "$pnpm_major" ] && [ "$pnpm_major" -gt 8 ]; then
            log "检测到 pnpm v$pnpm_major（Termux 不支持 lock_shared），降级为 pnpm@8..."
            npm install -g pnpm@8 2>&1 | tee -a "$LOG_FILE"
            [ "${PIPESTATUS[0]}" -ne 0 ] && warn "pnpm 降级失败，将继续尝试现有版本"
        fi
    fi
    if ! command -v pnpm &>/dev/null; then
        local ok=false
        # 非 Termux 优先 Corepack，与本体的 packageManager: pnpm@12.3.4 对齐
        if [ "$IS_TERMUX" != "true" ] && command -v corepack &>/dev/null; then
            export COREPACK_NPM_REGISTRY="$npm_reg"
            for i in 1 2 3; do
                corepack enable && corepack prepare pnpm@12.3.4 --activate && ok=true && break
                log "Corepack 启用失败，重试 ($i/3)..."
                sleep 2
            done
            $ok && log "已通过 Corepack 启用 pnpm（进入项目目录后自动使用本体固定的 12.3.4）"
        fi
        if ! $ok; then
            # Corepack 不可用时回退 npm 全局安装
            local pnpm_ver="pnpm@10"
            [ "$node_ver" -ge 22 ] && pnpm_ver="pnpm"
            [ "$IS_TERMUX" = "true" ] && pnpm_ver="pnpm@8"
            for i in 1 2 3; do
                npm install -g "$pnpm_ver" && ok=true && break
                log "pnpm 安装失败，重试 ($i/3)..."
                sleep 2
            done
            $ok || error "pnpm 安装失败，请检查网络或 npm 源（npm 报错见上方输出）"
        fi
    fi
    command -v pnpm &>/dev/null || error "pnpm 未安装成功，请检查 npm 全局 bin 目录"

    # 4.7 安装依赖
    cd "$YUNZAI_DIR"
    log "安装依赖..."
    rm -f package-lock.json
    # Termux 预防性配置: sqlite3 自带的 sqlite3.c 以 C++ 编译时报
    # invalid conversion 'int' to 'sqlite3_destructor_type'（SQLITE_TRANSIENT 宏），
    # 提前装系统级 libsqlite 并让 node-gyp 链接系统库，从源头绕开（termux#20678）
    local sqlite_env=()
    if [ "$IS_TERMUX" = true ]; then
        if ! [ -f "$PREFIX/lib/libsqlite3.so" ]; then
            log "安装系统级 SQLite 库（编译 sqlite3 用）..."
            pkg install -y libsqlite 2>&1 | tee -a "$LOG_FILE" || true
        fi
        if [ -f "$PREFIX/lib/libsqlite3.so" ]; then
            sqlite_env=(SQLITE3_INCLUDE_DIR="$PREFIX/include" SQLITE3_LIB_DIR="$PREFIX/lib" npm_config_build_from_source=true)
        fi
    fi
    # node-addon-api 4.x 的 napi.h 有 clang 21 不接受的类内静态初始化
    # (unknown_array_type = static_cast<napi_typedarray_type>(-1), 枚举值越界),
    # 该写法上游从 5.0.0 起已删除。sqlite3 官方 5.1.7 配套依赖即为 ^7.0.0,
    # 7.x 是唯一有官方实测背书的非 4.x 版本(已逐符号核对 5.1.6 用到的
    # 全部 Napi:: API 在 7.1.1 中存在)。sqlite3 本体则直接用打补丁的
    # 重打包版 @flyingmangocat/sqlite3-termux(statement.cc 两处
    # SQLITE_TRANSIENT 已显式强转, 免去装后补丁+重编译)。
    # 两者都经 pnpm overrides 全树强制(仅 Termux 注入, 其他平台保持原版)
    if [ "$IS_TERMUX" = true ] && command -v node &>/dev/null; then
        # JS 代码含单引号，双引号内嵌会被 bash 误解析；heredoc 写临时文件再执行
        local inject_js="$target/.inject-overrides.js"
        cat > "$inject_js" <<'NODEEOF'
const fs = require('fs');
const p = JSON.parse(fs.readFileSync('package.json', 'utf8'));
p.pnpm = p.pnpm || {};
p.pnpm.overrides = Object.assign({}, p.pnpm.overrides, {
  'node-addon-api': '^7.1.1',
  'sqlite3': 'npm:@flyingmangocat/sqlite3-termux@5.1.6-termux.1'
});
fs.writeFileSync('package.json', JSON.stringify(p, null, 2));
console.log('已注入 pnpm.overrides: node-addon-api ^7.1.1 + sqlite3 -> @flyingmangocat/sqlite3-termux');
NODEEOF
        node "$inject_js" 2>&1 | tee -a "$LOG_FILE"
        rm -f "$inject_js"
    fi
    local ok=false
    for i in 1 2 3; do
        if env "${sqlite_env[@]}" pnpm install 2>&1; then
            ok=true && break
        fi
        # install 失败: 先重试原方式, 3 轮都不行才降级 ignore-scripts 并如实告警
        log "依赖安装失败，重试 ($i/3)..."
        sleep 3
    done
    if [ "$ok" != true ]; then
        # 失败不代表一定残缺: 先校验拉下来的东西全不全，全就不降级
        if verify_deps_integrity "$YUNZAI_DIR"; then
            ok=true
            success "依赖虽报错但完整性校验通过，继续"
        else
            # 残缺产物不可信，不急着降级: 先整体重装（更彻底的修复手段）
            if reinstall_deps_clean "$YUNZAI_DIR" "${sqlite_env[@]}"; then
                ok=true
            else
                warn "整体重装 3 轮均失败，降级为 --ignore-scripts 安装（跳过编译，sqlite3 等原生模块将不可用）"
                (cd "$YUNZAI_DIR" && env "${sqlite_env[@]}" pnpm install --ignore-scripts 2>&1 | tail -5) || true
                [ -d "$YUNZAI_DIR/node_modules" ] && ok=true
            fi
        fi
    fi
    $ok || error "依赖安装失败，请检查网络连接"
    # 编译产物实测: node_modules 存在不代表编译成功, require 实测才算数;
    # 失败则回退源码补丁路径并按真实包名 rebuild(别名包名 rebuild sqlite3 匹配不到)
    if [ "$IS_TERMUX" = true ]; then
        if ! node -e "require('sqlite3')" >/dev/null 2>&1; then
            log "npm 包方式编译未通过，回退源码补丁方案..."
            patch_sqlite_sources "$YUNZAI_DIR"
            # 注意: env 是二进制程序, 调不动 shell 函数; 变量要作为 env 的参数传进 rebuild 里
            if [ ${#sqlite_env[@]} -gt 0 ]; then
                rebuild_sqlite_in_dir "$YUNZAI_DIR" env "${sqlite_env[@]}" pnpm rebuild 2>&1 | tee -a "$LOG_FILE" || true
            else
                rebuild_sqlite_in_dir "$YUNZAI_DIR" pnpm rebuild 2>&1 | tee -a "$LOG_FILE" || true
            fi
            if ! node -e "require('sqlite3')" >/dev/null 2>&1; then
                error "sqlite3 编译仍未通过，云崽数据库功能不可用；请把上方编译报错完整反馈"
            else
                success "sqlite3 编译验证通过"
            fi
        else
            success "sqlite3 编译验证通过"
        fi
    fi
    success "依赖安装完成"

    # 4.8 安装插件
    log "安装插件..."
    install_plugin "miao-plugin" "支持查询游戏内角色面板" "https://github.com/yoimiya-kokomi/miao-plugin.git" \
        "https://gitcode.com/huifeidemangguomao/miao-plugin.git" \
        "https://gitee.com/huifeidemangguomao/miao-plugin.git"
    install_plugin "xiaoyao-cvs-plugin" "提供原魔、食物、武器、角色等图鉴帮助" "https://github.com/Ctrlcvs/xiaoyao-cvs-plugin.git" \
        "https://gitcode.com/TimeRainStarSky/xiaoyao-cvs-plugin.git"
    install_plugin "liulian-plugin" "提供原神地下地图、插件管理、以及部分群聊功能" "https://gitee.com/huifeidemangguomao/liulian-plugin.git" \
        "https://gitcode.com/huifeidemangguomao/liulian-plugin.git" \
        "https://github.com/FlyingMangoCat/liulian-plugin.git"
    echo -e "${YELLOW}如果想删除插件，请进入 $YUNZAI_DIR/plugins 后执行 rm -rf 插件名称${NC}"
    echo -e "${YELLOW}（示例: rm -rf miao-plugin）${NC}"

    # 4.9 安装插件依赖
    log "安装插件依赖..."
    # 失败不直接降级: 先校验完整性，残缺则整体重装，全失败才降级并阻断
    if ! env "${sqlite_env[@]}" pnpm install 2>/dev/null; then
        if ! verify_deps_integrity "$YUNZAI_DIR"; then
            if ! reinstall_deps_clean "$YUNZAI_DIR" "${sqlite_env[@]}"; then
                warn "插件依赖重装仍失败，降级为 --ignore-scripts（跳过编译）"
                (cd "$YUNZAI_DIR" && env "${sqlite_env[@]}" pnpm install --ignore-scripts 2>/dev/null) || true
            fi
        fi
    fi
    verify_deps_integrity "$YUNZAI_DIR" || error "插件依赖安装失败，请检查网络连接"
    success "插件依赖安装完成"

    cd ..

    # 4.10 安装完成，询问是否立即启动
    echo -e "${GREEN}$version_name 安装完成！${NC}"
    maybe_autostart
}

# ---------- 安装完成后询问是否立即启动 ----------
maybe_autostart() {
    local answer
    echo -e "${CYAN}是否立即启动云崽？(y=启动 / n=稍后手动启动)${NC}"
    read -r -p "请输入选项 [y/n]（默认 n）：" answer
    case "$answer" in
        [yY]|[yY][eE][sS])
            log "用户选择: 立即启动"
            start_yunzai
            ;;
        *)
            echo -e "${YELLOW}稍后可在菜单选择「启动云崽」，或执行: cd $YUNZAI_DIR && node app${NC}"
            echo -e "${YELLOW}首次启动请配置 QQ 号、主人 QQ 等参数${NC}"
            ;;
    esac
}

# ---------- 插件安装函数 ----------
# 参数: 名称 用途描述 克隆源1 [克隆源2] ...
install_plugin() {
    local name="$1"; shift
    local desc="$1"; shift
    local urls=("$@")
    if [ -d "$YUNZAI_DIR/plugins/$name" ]; then
        log "  - $name 已存在，跳过"
        return
    fi
    log "  - 正在安装 $name（$desc）..."
    for url in "${urls[@]}"; do
        for i in 1 2 3; do
            git clone --depth=1 "$url" "$YUNZAI_DIR/plugins/$name" 2>/dev/null && \
            [ -d "$YUNZAI_DIR/plugins/$name" ] && log "  - $name 安装完成" && return
            log "  - $name 安装失败，重试 ($i/3)..."
            sleep 2
        done
    done
    warn "  - $name 安装失败，已尝试所有镜像源"
}

# ---------- 选项 1: 芒果猫版云崽 ----------
install_mangocat() {
    log "用户选择: 安装芒果猫版云崽"
    install_yunzai \
        "https://gitee.com/huifeidemangguomao/MangoCat-Yunzai.git" \
        "芒果猫版云崽"
}

# ---------- 选项 2: 喵版云崽 ----------
install_miao() {
    log "用户选择: 安装喵版云崽"
    install_yunzai \
        "https://gitee.com/yoimiya-kokomi/Miao-Yunzai.git" \
        "喵版云崽"
}

# ---------- 定位云崽总目录 ----------
# 依次探测: 脚本所在目录 / 家目录 / 当前目录（兼容旧版以 $PWD 锚定的历史安装位置）
# 优先返回已含云崽代码(package.json)的总目录，其次返回存在的空目录
find_yunzai_base() {
    local base d
    for base in "$SCRIPT_DIR/yunzai-one-button-fmc" "$HOME/yunzai-one-button-fmc" "$PWD/yunzai-one-button-fmc"; do
        [ -d "$base" ] || continue
        if [ -f "$base/package.json" ]; then echo "$base"; return 0; fi
        for d in "$base"/*/; do
            if [ -f "${d}package.json" ]; then echo "$base"; return 0; fi
        done
    done
    for base in "$SCRIPT_DIR/yunzai-one-button-fmc" "$HOME/yunzai-one-button-fmc" "$PWD/yunzai-one-button-fmc"; do
        [ -d "$base" ] && { echo "$base"; return 0; }
    done
    return 1
}

# ---------- 查找云崽根目录 ----------
# 总目录本身或其一级子目录中含 package.json 的那个（安装后代码在仓库子目录里，
# 重启脚本后不能只查总目录，否则误报"未安装"）
find_yunzai_root() {
    local base
    base=$(find_yunzai_base) || return 1
    if [ -f "$base/package.json" ]; then
        echo "$base"
        return 0
    fi
    local d
    for d in "$base"/*/; do
        if [ -f "${d}package.json" ]; then
            echo "${d%/}"
            return 0
        fi
    done
    return 1
}

# ---------- 选项 3: 启动云崽 ----------
start_yunzai() {
    log "用户选择: 启动云崽"
    local target
    target=$(find_yunzai_root) || {
        echo -e "${RED}未检测到已安装的云崽（$YUNZAI_DIR 下无 package.json），请先安装${NC}"
        return
    }
    # Redis 未运行时先拉起（重启脚本/手机后 Redis 不会自动恢复，Termux 无 systemd）
    if ! redis-cli ping 2>/dev/null | grep -q PONG; then
        log "Redis 未运行，启动 Redis..."
        redis-server --daemonize yes 2>/dev/null || true
        sleep 1
        redis-cli ping 2>/dev/null | grep -q PONG && success "Redis 已启动" || warn "Redis 启动失败，云崽可能无法连接数据库"
    fi
    # sqlite3 自检: 编译产物缺失/失效时自动重编译（此前 Termux 缺编译工具链导致编译失败，
    # 或 Node 升级后 ABI 变化使旧产物失效，运行期才报 Please install sqlite3 package manually）
    if [ -d "$target/node_modules" ] && ! (cd "$target" && node -e "require('sqlite3')" >/dev/null 2>&1); then
        log "检测到 sqlite3 模块不可用，自动修复..."
        # 第一级: 先校验依赖完整性，残缺（install 中断/降级遗留）则整体重装而非只重编译
        if ! verify_deps_integrity "$target"; then
            if command -v pnpm &>/dev/null; then
                reinstall_deps_clean "$target" || warn "整体重装失败，转重编译兜底..."
            else
                warn "未检测到 pnpm，无法重装依赖"
            fi
        fi
        # 第二级: 补丁源码再编译（clang 21 下 SQLITE_TRANSIENT 报类型转换错误）
        if ! (cd "$target" && node -e "require('sqlite3')" >/dev/null 2>&1) && command -v pnpm &>/dev/null; then
            log "重编译 sqlite3..."
            patch_sqlite_sources "$target"
            # 常规 rebuild（NDK 路径已由 ~/.gyp/include.gypi 兜底）
            rebuild_sqlite_in_dir "$target" pnpm rebuild 2>&1 | tee -a "$LOG_FILE"
            # 第三级: 若仍失败（报 invalid conversion 'int' to 'sqlite3_destructor_type'
            # 等 C++ 编译错误），改链 Termux 系统级 libsqlite 编译，完全绕开
            # 自带 sqlite3.c 源码（termux-packages#20678 官方确认方案）
            if ! (cd "$target" && node -e "require('sqlite3')" >/dev/null 2>&1) && [ "$IS_TERMUX" = true ]; then
                log "常规编译失败，改用系统级 SQLite 库编译..."
                pkg install -y libsqlite 2>&1 | tee -a "$LOG_FILE" || true
                rebuild_sqlite_in_dir "$target" \
                    env SQLITE3_INCLUDE_DIR="$PREFIX/include" \
                    SQLITE3_LIB_DIR="$PREFIX/lib" \
                    npm_config_build_from_source=true \
                    pnpm rebuild 2>&1 | tee -a "$LOG_FILE"
            fi
        fi
        # 修不好就阻断启动: 明知道数据库不可用还放行，node app 只会在 sequelize
        # 加载 sqlite dialect 时直接崩溃，报错更晚更难排查
        if (cd "$target" && node -e "require('sqlite3')" >/dev/null 2>&1); then
            success "sqlite3 修复成功"
        else
            error "sqlite3 修复失败，云崽启动必然崩溃；请把上方编译/安装报错完整反馈给脚本维护者"
        fi
    fi
    # 联动拉起 NapCat（未安装/未配置仅提示，不阻断云崽启动）
    start_napcat_and_show_token auto || true
    # 系统浏览器优先: puppeteer 24+ 原生读 PUPPETEER_EXECUTABLE_PATH。
    # Termux 无 android/arm64 预编译浏览器, 必须用系统 chromium(缺则自动补装);
    # Linux/macOS 有系统 chromium 也优先用, puppeteer 自下载失败时不至于渲染不可用
    if [ "$IS_TERMUX" = true ]; then
        local chromium_bin="/data/data/com.termux/files/usr/bin/chromium-browser"
        # 没有就自动补装（Termux chromium 在 x11 仓库；二进制名是 chromium-browser）
        if [ ! -x "$chromium_bin" ]; then
            log "未找到系统 chromium，自动安装（x11 仓库）..."
            setup_x11_repo
            pkg install -y chromium 2>&1 | tee -a "$LOG_FILE" || true
        fi
        if [ -x "$chromium_bin" ]; then
            export PUPPETEER_EXECUTABLE_PATH="$chromium_bin"
            success "图片渲染使用系统 chromium"
        else
            warn "chromium 自动安装失败，图片渲染不可用；手动执行: pkg install x11-repo && pkg update && pkg install chromium"
        fi
    elif [ "$CURRENT_PLATFORM" = "Linux" ] || [ "$CURRENT_PLATFORM" = "macOS" ]; then
        # 二进制名各发行版不同: Debian 系 chromium, Ubuntu 系 chromium-browser, macOS brew 是 chromium
        local chromium_bin=""
        for cb in "$(command -v chromium 2>/dev/null)" "$(command -v chromium-browser 2>/dev/null)"; do
            [ -x "$cb" ] && chromium_bin="$cb" && break
        done
        if [ -n "$chromium_bin" ]; then
            export PUPPETEER_EXECUTABLE_PATH="$chromium_bin"
            log "图片渲染优先使用系统 chromium: $chromium_bin"
        fi
    fi
    echo -e "${GREEN}启动云崽...${NC}"
    cd "$target" && node app
}

# ---------- 查看 NapCat WebUI token ----------
show_napcat_token() {
    log "用户选择: 查看 NapCat token"
    detect_platform

    # 收集各平台常见 webui.json 位置（NapCat 首次启动后才会生成）
    local candidates=()
    case "$CURRENT_PLATFORM" in
        "Termux")
            # 官方 Termux 脚本装在 proot-distro 容器（别名 napcat）内
            # 新版布局 containers/<名>/rootfs/...，旧版 installed-rootfs/<名>/...
            local nc_root="$PREFIX/var/lib/proot-distro"
            local nc_rel="root/Napcat/opt/QQ/resources/app/app_launcher/napcat/config/webui.json"
            candidates=("$nc_root/containers/napcat/rootfs/$nc_rel" "$nc_root/installed-rootfs/napcat/$nc_rel")
            ;;
        "Linux")
            # 官方 Shell 直装默认在 /opt/QQ 下
            candidates=("/opt/QQ/resources/app/app_launcher/napcat/config/webui.json")
            ;;
        *)
            candidates=()
            ;;
    esac

    local found=""
    for f in "${candidates[@]}"; do
        if [ -f "$f" ]; then found="$f"; break; fi
    done

    # 没有在固定位置找到时，兜底搜索（限深度，避免卡顿）
    if [ -z "$found" ]; then
        log "固定位置未找到 webui.json，尝试搜索（可能较慢）..."
        case "$CURRENT_PLATFORM" in
            "Termux") found=$(find "$PREFIX/var/lib/proot-distro" -maxdepth 12 -name webui.json -path "*napcat*" 2>/dev/null | head -n 1) ;;
            "Linux")  found=$(find /opt "$HOME" -maxdepth 8 -path "*napcat*/config/webui.json" 2>/dev/null | head -n 1) ;;
        esac
    fi

    if [ -z "$found" ]; then
        warn "未找到 NapCat 配置文件（config/webui.json）"
        echo -e "${YELLOW}可能原因: NapCat 还没启动过（token 首次启动才生成），或安装在非常规目录${NC}"
        echo -e "${YELLOW}请先启动一次 NapCat，再重新选择本项；或手动查看启动日志中的 WebUI token${NC}"
        return 1
    fi

    # 优先从运行日志抓权威登录链接（token 可能随扫码刷新, 日志里的
    # WebUi Local Panel Url 是当前实例唯一权威的地址+密钥, 整条粘进浏览器即可）
    # 日志多源: 脚本启动落盘的 /root/napcat.log 未必存在（用户手动启动过就没有）,
    # 依次再试 NapCat 自身 logs 目录, 都没有才回退 webui.json
    local panel_url=""
    local pd_read="proot-distro"
    # 与启动侧同款兜底: command -v 在部分环境误报, $PREFIX/bin 实际存在
    command -v proot-distro &>/dev/null || [ -x "$PREFIX/bin/proot-distro" ] && pd_read="$PREFIX/bin/proot-distro"
    if [ "$CURRENT_PLATFORM" = "Termux" ]; then
        panel_url=$("$pd_read" sh napcat -- bash -c "
            grep -ihE 'Panel Url' /root/napcat.log 2>/dev/null;
            find /root -maxdepth 6 -name '*.log' -exec grep -ihE 'Panel Url' {} + 2>/dev/null
        " 2>/dev/null | grep -ihE "Panel Url" | tail -n 1 | grep -oE "https?://[^[:space:]]+" | tr -d '\r')
    elif [ "$CURRENT_PLATFORM" = "Linux" ]; then
        panel_url=$( { grep -ihE "Panel Url" /root/napcat.log 2>/dev/null;
                       find /root/.config/NapCat /opt/QQ/resources/app/app_launcher/napcat -maxdepth 4 -name '*.log' -exec grep -ihE 'Panel Url' {} + 2>/dev/null; } \
                     | tail -n 1 | grep -oE "https?://[^[:space:]]+" | tr -d '\r')
    fi
    if [ -n "$panel_url" ]; then
        success "NapCat WebUI 登录链接（整条复制到浏览器打开，无需手输 token）:"
        echo -e "${GREEN}$panel_url${NC}"
        return 0
    fi

    log "未从运行日志读到登录链接，回退读取配置文件: $found"
    local token=$(grep -o '"token"[[:space:]]*:[[:space:]]*"[^"]*"' "$found" | head -n 1 | sed 's/.*"token"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/')
    if [ -z "$token" ]; then
        warn "配置文件里没读到 token，请直接打开查看: $found"
        return 1
    fi
    success "NapCat WebUI token: $token"
    echo -e "${GREEN}登录 WebUI 时输入上面的 token 即可${NC}"
}

# ---------- 启动 NapCat（后台）并抓取 token ----------
# 模式: 空=安装流程(询问+显示token) direct=菜单(不询问+显示token)
#       auto=启动云崽联动(不询问不显示token; 未安装仅提示不阻断)
start_napcat_and_show_token() {
    local mode="$1"
    if [ "$mode" != "direct" ] && [ "$mode" != "auto" ]; then
        echo -e "${YELLOW}是否现在启动 NapCat? 启动后才能生成 WebUI token${NC}"
        read -p "立即启动 NapCat? (y/回车): " start_now
        [ "$start_now" != "y" ] && return 0
    fi

    detect_platform
    case "$CURRENT_PLATFORM" in
        "Termux")
            # 官方 Termux 方式: proot-distro 容器 + screen 后台（与官方脚本输出一致）
            # 二进制解析: command -v 在部分环境会误报未安装（实际 $PREFIX/bin 下存在，
            # 曾致菜单 3 误判"未安装"跳过拉起），故 command -v 失败再探 $PREFIX/bin 兜底
            local pd_bin="" screen_bin=""
            command -v proot-distro &>/dev/null && pd_bin="proot-distro"
            [ -z "$pd_bin" ] && [ -x "$PREFIX/bin/proot-distro" ] && pd_bin="$PREFIX/bin/proot-distro"
            command -v screen &>/dev/null && screen_bin="screen"
            [ -z "$screen_bin" ] && [ -x "$PREFIX/bin/screen" ] && screen_bin="$PREFIX/bin/screen"
            if [ -z "$pd_bin" ] || [ -z "$screen_bin" ]; then
                if [ "$mode" = "auto" ]; then
                    warn "未安装 proot-distro/screen，跳过自动拉起 NapCat（菜单 5 可安装）"
                else
                    warn "未找到 proot-distro/screen，请按安装脚本输出的说明手动启动"
                fi
                return 1
            fi
            # 定位容器 root 家目录（rootfs 里真有 /bin/sh 才算装好）
            local pd_root="$PREFIX/var/lib/proot-distro"
            local container_root=""
            if [ -e "$pd_root/containers/napcat/rootfs/bin/sh" ]; then
                container_root="$pd_root/containers/napcat/rootfs/root"
            elif [ -e "$pd_root/installed-rootfs/napcat/bin/sh" ]; then
                container_root="$pd_root/installed-rootfs/napcat/root"
            fi
            if [ -z "$container_root" ]; then
                if [ "$mode" = "auto" ]; then
                    warn "未检测到已安装的 NapCat，跳过自动拉起（菜单 5 可安装）"
                else
                    warn "未检测到已安装的 NapCat 容器，请先通过菜单 5 安装"
                fi
                return 1
            fi
            # 先清掉 Dead 残留会话（进程崩溃后 screen 会话不死心挂着，
            # grep 到它会误判"已在运行"导致永远不重新启动）
            "$screen_bin" -wipe >/dev/null 2>&1
            # 已有活着的 napcat 会话才跳过（(D%d?) 是 screen 对 Dead 会话的标注，须排除）
            if "$screen_bin" -ls 2>/dev/null | grep -E "[0-9]+\.napcat[[:space:]]" | grep -vqE "\([Dd]ead|[Dd]etached.*[Dd]ead|\?\?\?\)"; then
                # 非托管实例(手动启动, 无落盘日志)转为托管模式重启:
                # 不重启则永远没有运行日志, 登录链接无从读取; 登录态在容器内, 重启自动快登
                if ! "$pd_bin" sh napcat -- test -s /root/napcat.log 2>/dev/null; then
                    log "当前实例非脚本托管（无运行日志），转为托管模式重启..."
                    "$screen_bin" -S napcat -X quit 2>/dev/null
                    "$screen_bin" -wipe >/dev/null 2>&1
                    "$screen_bin" -dmS napcat bash -c "$pd_bin sh napcat -- bash -c 'xvfb-run -a /root/Napcat/opt/QQ/qq --no-sandbox 2>&1 | tee /root/napcat.log'" || {
                        warn "托管模式重启失败，请手动执行:"
                        echo -e "${GREEN}screen -dmS napcat bash -c 'proot-distro sh napcat -- bash -c \"xvfb-run -a /root/Napcat/opt/QQ/qq --no-sandbox\"'${NC}"
                        return 1
                    }
                    sleep 10
                    # 与安装路径同款存活自检: screen 会话死了说明 QQ 启动即崩，
                    # 自动回显退出前日志，不留给用户手动抓
                    if ! "$screen_bin" -ls 2>/dev/null | grep -E "[0-9]+\.napcat[[:space:]]" | grep -vqE "\([Dd]ead|\?\?\?\)"; then
                        warn "NapCat 托管重启后随即退出（screen 会话已死），退出前日志如下："
                        local crash_log
                        crash_log=$("$pd_bin" sh napcat -- tail -n 30 /root/napcat.log 2>/dev/null)
                        if [ -n "$crash_log" ]; then
                            echo -e "${YELLOW}---------- NapCat 退出前日志（最后 30 行） ----------${NC}"
                            echo "$crash_log"
                            echo -e "${YELLOW}----------------------------------------------------${NC}"
                        else
                            warn "未能读取崩溃日志（napcat.log 为空或不存在）"
                        fi
                        return 1
                    fi
                else
                    log "NapCat 已在后台运行（screen 会话 napcat）"
                fi
                [ "$mode" != "auto" ] && echo -e "查看输出: ${GREEN}screen -r napcat${NC}，离开按 ${GREEN}Ctrl+A 再按 D${NC}"
                show_napcat_token
                return 0
            fi
            # 登录会话保存在容器内，重启 NapCat 会自动快速登录，无需额外参数
            # 无头运行依赖自检: 旧容器可能缺 xvfb/xauth（官方 2025-10 起要求 xauth，
            # 缺它 xvfb-run 秒退），已装则跳过，幂等
            if [ ! -x "$container_root/usr/bin/xvfb-run" ] || [ ! -x "$container_root/usr/bin/xauth" ]; then
                log "容器内缺 xvfb/xauth，自动补装..."
                "$pd_bin" sh napcat -- bash -c "export DEBIAN_FRONTEND=noninteractive && apt-get update -y && apt-get install -y xvfb xauth" 2>&1 | tee -a "$LOG_FILE"
            fi
            # 输出同时落盘到容器 /root/napcat.log，崩溃后可直接回看退出前日志
            log "后台启动 NapCat（screen 会话 napcat）..."
            "$screen_bin" -wipe >/dev/null 2>&1
            # 直接执行手动验证过的启动命令（与用户手动操作完全一致，仅加日志落盘）
            "$screen_bin" -dmS napcat bash -c "$pd_bin sh napcat -- bash -c 'xvfb-run -a /root/Napcat/opt/QQ/qq --no-sandbox 2>&1 | tee /root/napcat.log'" || {
                warn "启动失败，请手动执行:"
                echo -e "${GREEN}screen -dmS napcat bash -c 'proot-distro sh napcat -- bash -c \"xvfb-run -a /root/Napcat/opt/QQ/qq --no-sandbox\"'${NC}"
                return 1
            }
            echo -e "${GREEN}已在 screen 后台会话 napcat 中启动${NC}"
            echo -e "查看启动输出: ${GREEN}screen -r napcat${NC}，离开按 ${GREEN}Ctrl+A 再按 D${NC}"
            # 启动后确认进程真的活着（screen 创建成功不代表容器内 QQ 没崩）
            sleep 5
            if ! "$screen_bin" -ls 2>/dev/null | grep -E "[0-9]+\.napcat[[:space:]]" | grep -vqE "\([Dd]ead|\?\?\?\)"; then
                warn "NapCat 启动后随即退出（screen 会话已死），退出前日志如下："
                local crash_log
                crash_log=$("$pd_bin" sh napcat -- tail -n 30 /root/napcat.log 2>/dev/null)
                if [ -n "$crash_log" ]; then
                    echo -e "${YELLOW}---------- NapCat 退出前日志（最后 30 行） ----------${NC}"
                    echo "$crash_log"
                    echo -e "${YELLOW}----------------------------------------------------${NC}"
                else
                    warn "未能读取崩溃日志（napcat.log 为空或不存在）"
                fi
                return 1
            fi
            ;;
        "Linux")
            if ! command -v napcat &>/dev/null && ! command -v qq &>/dev/null; then
                if [ "$mode" = "auto" ]; then
                    warn "未安装 NapCat，跳过自动拉起（菜单 5 可安装）"
                else
                    warn "未找到 napcat/qq 启动命令，请按安装输出的说明手动启动，启动后再选菜单 6 查看 token"
                fi
                return 1
            fi
            if command -v napcat &>/dev/null; then
                log "后台启动 NapCat..."
                nohup napcat >/dev/null 2>&1 &
            else
                log "后台启动 NapCat（qq --no-sandbox）..."
                nohup qq --no-sandbox >/dev/null 2>&1 &
            fi
            ;;
        *)
            warn "当前平台请按对应安装说明手动启动，启动后再选菜单 6 查看 token"
            return 1
            ;;
    esac

    if [ "$mode" = "auto" ]; then
        log "NapCat 已联动拉起"
        # 一键启动联动场景同样输出 token（新启动需等 WebUI 初始化生成/读取）
        sleep 8
        show_napcat_token || true
        return 0
    fi
    log "等待 NapCat 首次初始化（生成 token）..."
    sleep 8
    show_napcat_token
}

# ---------- NapCat 反向 WS 配置提示 ----------
show_napcat_ws_guide() {
    echo -e "\n${CYAN}========== NapCat 反向 WS 配置（连接云崽） ==========${NC}"
    echo -e "1. 启动 NapCat 后，会输出 WebUI 地址（如 http://localhost:6099/webui），浏览器打开"
    echo -e "2. 首次进入需要登录 token，两种方式获取："
    echo -e "   a. 启动日志里会打印 ${GREEN}WebUI token: xxxx${NC}，注意看启动输出"
    echo -e "   b. 找不到日志就打开 NapCat 安装目录下 ${GREEN}config/webui.json${NC}，${GREEN}token${NC} 字段即登录密码"
    echo -e "3. 进入 ${GREEN}网络配置${NC} → 新建 → 选 ${GREEN}WebSocket 客户端（反向 WS）${NC}"
    echo -e "4. URL 填: ${GREEN}ws://127.0.0.1:8080${NC}（云崽默认端口，以云崽实际配置为准）"
    echo -e "5. 保存并启用后，云崽端确认已开启 OneBot 适配（首次启动云崽按提示配置）"
    echo -e "6. 云崽端收到 \"OneBot 接入成功\" 之类的日志即表示连接成功"
    echo -e "${CYAN}====================================================${NC}\n"
}

# ---------- 安装 NapCat ----------
# 注意: 以下源全部指向 NapNeko/NapCat-Installer，该仓库已被作者删除
# （NapCat 项目 2026-11 宣布 Ending），下载必失败，仅保留旧逻辑兜底；
# 失败时的用户提示见 install_napcat 各分支
NAPCAT_INSTALLER_URL="https://nclatest.znin.net/NapNeko/NapCat-Installer/main/script/install.sh"

download_napcat_installer() {
    # 多源下载安装脚本，返回 0 表示成功，文件路径存入 NAPCAT_SH
    # 源顺序: 官方源 → jsDelivr 镜像 → GitHub raw 直连
    local base_name
    if [[ "$1" == *install.termux.sh ]]; then
        base_name="install.termux.sh"
    else
        base_name="install.sh"
    fi
    local urls=(
        "$1"
        "https://cdn.jsdelivr.net/gh/NapNeko/NapCat-Installer@main/script/$base_name"
        "https://raw.githubusercontent.com/NapNeko/NapCat-Installer/main/script/$base_name"
    )
    NAPCAT_SH=".napcat_install_$$"
    for url in "${urls[@]}"; do
        for i in 1 2 3; do
            curl -fsSL --connect-timeout 15 --max-time 120 -o "$NAPCAT_SH" "$url" && [ -s "$NAPCAT_SH" ] && return 0
            log "下载 NapCat 安装脚本失败（$url），重试 ($i/3)..."
            sleep 2
        done
    done
    return 1
}

patch_napcat_script() {
    # 官方脚本内部会再从 nclatest.znin.net 拉取文件，该源部分网络无法直连；
    # 下载后本地把内部源替换为 jsDelivr 镜像再执行，作为兜底
    if sed -i 's|https://nclatest.znin.net/NapNeko/NapCat-Installer/main/|https://cdn.jsdelivr.net/gh/NapNeko/NapCat-Installer@main/|g' "$NAPCAT_SH" 2>/dev/null; then
        log "已将安装脚本内部下载源替换为 jsDelivr 镜像"
    else
        warn "替换内部下载源失败，仍按脚本原样执行"
    fi
}

# ---------- 预下载 QQ 安装包 ----------
# NapCat 官方安装脚本内置的 qqdl.gtimg.cn QQ 下载链接已被腾讯下架(404,
# 下载到的是 XML 错误页, 解压报 not a Debian format archive), 官方仓库
# issue #97 未修复。改为从第三方存档仓库预下载可用安装包放到官方脚本
# 的工作目录; 官方脚本检测到本地 QQ.deb/QQ.rpm 存在时会跳过下载直接解压。
prepare_qq_package() {
    local dest_dir="$1"   # 官方脚本运行时的工作目录
    local pkg_type="$2"   # deb 或 rpm

    # 架构映射: aarch64→arm64(deb)/aarch64(rpm), x86_64→amd64(deb)/x86_64(rpm)
    local qq_arch
    case "$(uname -m)" in
        x86_64)  qq_arch=$([ "$pkg_type" = "deb" ] && echo amd64 || echo x86_64) ;;
        aarch64) qq_arch=$([ "$pkg_type" = "deb" ] && echo arm64 || echo aarch64) ;;
        *) warn "架构 $(uname -m) 无可用 QQ 安装包，交由官方脚本自行处理"; return 1 ;;
    esac

    local file_name="QQ.deb"
    [ "$pkg_type" = "rpm" ] && file_name="QQ.rpm"
    local dest="$dest_dir/$file_name"

    # 校验函数: deb 包头为 !<arch>, rpm 包头为 ed ab ee db; 404 错误页会被拒绝
    verify_qq_file() {
        if [ "$pkg_type" = "deb" ]; then
            head -c 8 "$dest" 2>/dev/null | grep -q '!<arch>'
        else
            [ "$(head -c 4 "$dest" 2>/dev/null | od -An -tx1 | tr -d ' \n')" = "edabeedb" ]
        fi
    }

    # 已存在且合法则跳过
    if [ -f "$dest" ] && verify_qq_file; then
        log "检测到已预下载的 QQ 安装包，跳过下载"
        return 0
    fi
    rm -f "$dest"

    # 从存档仓库解析最新包地址（api.github.com 直连 + gh-proxy API 兜底，复刻 redis-windows 双路径模式）
    local url
    url=$(curl -s --connect-timeout 10 --max-time 30 "https://api.github.com/repos/Rodert/qq-versions/releases/latest" \
        | grep -o "\"browser_download_url\": \"[^\"]*_01\.$pkg_type\"" \
        | cut -d'"' -f4 | grep "_${qq_arch}_" | head -n 1)
    if [ -z "$url" ]; then
        # gh-proxy 代理的 API 再解析一次（2026-12-22 实测 gh-proxy.com 可代理 api.github.com）
        url=$(curl -s --connect-timeout 10 --max-time 30 "https://gh-proxy.com/https://api.github.com/repos/Rodert/qq-versions/releases/latest" \
            | grep -o "\"browser_download_url\": \"[^\"]*_01\.$pkg_type\"" \
            | cut -d'"' -f4 | grep "_${qq_arch}_" | head -n 1)
    fi
    if [ -z "$url" ]; then
        warn "未能从存档仓库解析出 QQ ${qq_arch} 包地址，交由官方脚本自行下载"
        return 1
    fi

    log "QQ 官方下载链接已失效，预下载可用安装包（约 200MB）..."
    local i
    for i in 1 2 3; do
        curl -fL -# --connect-timeout 15 --max-time 1800 -o "$dest" "$url" || true
        if [ -f "$dest" ] && verify_qq_file; then
            success "QQ 安装包预下载完成并校验通过"
            return 0
        fi
        log "QQ 安装包下载/校验失败，重试 ($i/3)..."
        rm -f "$dest"
        sleep 2
    done
    warn "QQ 安装包预下载失败，交由官方脚本自行下载（其内置链接当前已失效，失败请重试本项）"
    return 1
}

install_napcat() {
    log "用户选择: 安装 NapCat"
    detect_platform

    case "$CURRENT_PLATFORM" in
        "Termux")
            log "Termux 环境：按官方 Termux 方案安装（proot-distro debian 容器）..."
            # 以下步骤复刻官方 install.termux.sh，区别: 容器安装失败会自动重试
            # 1. 准备 proot-distro / screen（官方 CDN 慢时自动切国内镜像）
            # 判断与启动侧一致: command -v 失败再探 $PREFIX/bin（部分环境误报未安装）
            pd_missing=false
            if ! command -v proot-distro &>/dev/null && [ ! -x "$PREFIX/bin/proot-distro" ]; then pd_missing=true; fi
            screen_missing=false
            if ! command -v screen &>/dev/null && [ ! -x "$PREFIX/bin/screen" ]; then screen_missing=true; fi
            if [ "$pd_missing" = true ] || [ "$screen_missing" = true ]; then
                ensure_termux_mirror
                pkg update -y 2>&1 | tee -a "$LOG_FILE" || true
                pkg install -y proot-distro screen 2>&1 | tee -a "$LOG_FILE"
                if [ "${PIPESTATUS[0]}" -ne 0 ]; then
                    apt-get update -y 2>&1 | tee -a "$LOG_FILE"
                    apt-get install -y proot-distro screen 2>&1 | tee -a "$LOG_FILE"
                fi
            fi
            { command -v proot-distro &>/dev/null || [ -x "$PREFIX/bin/proot-distro" ]; } || error "proot-distro 安装失败，请手动执行: pkg install proot-distro screen"
            { command -v screen &>/dev/null || [ -x "$PREFIX/bin/screen" ]; } || error "screen 安装失败，请手动执行: pkg install screen"

            # 2. 安装 debian 容器（镜像下载易受网络波动影响，失败自动清理重试）
            # 容器目录新版在 containers/<名>/rootfs，旧版在 installed-rootfs/<名>，两版都判
            local napcat_rootfs_new="$PREFIX/var/lib/proot-distro/containers/napcat"
            local napcat_rootfs_legacy="$PREFIX/var/lib/proot-distro/installed-rootfs/napcat"
            # rootfs 里真有 /bin/sh 才算装好: 安装中断留下的残缺目录必须清理重装
            local container_ready=false
            if [ -e "$napcat_rootfs_new/rootfs/bin/sh" ] || [ -e "$napcat_rootfs_legacy/bin/sh" ]; then
                container_ready=true
            elif [ -d "$napcat_rootfs_new" ] || [ -d "$napcat_rootfs_legacy" ]; then
                warn "检测到残缺的 napcat 容器目录（上次安装中断所致），清理后重装..."
                proot-distro remove napcat 2>/dev/null || true
                rm -rf "$napcat_rootfs_new" "$napcat_rootfs_legacy"
            fi
            if [ "$container_ready" != "true" ]; then
                local container_ok=false
                # 预检: 5 秒探测官方 Docker Hub, 不通则跳过官方源直接走国内镜像, 免去漫长等待
                local image_refs=("debian" "dockerproxy.net/library/debian")
                if ! curl -s --connect-timeout 5 --max-time 8 "https://registry-1.docker.io/v2/" -o /dev/null; then
                    log "官方 Docker Hub 连接失败（预检 5 秒超时），直接使用国内镜像源"
                    image_refs=("dockerproxy.net/library/debian")
                fi
                for ref in "${image_refs[@]}"; do
                    for i in 1 2 3; do
                        log "安装 napcat 容器（来源 $ref，尝试 $i/3）..."
                        proot-distro install "$ref" --override-alias napcat 2>&1 | tee -a "$LOG_FILE"
                        # 管道后 $? 是 tee 的退出码，必须用 PIPESTATUS 取 proot-distro 的真实结果
                        [ "${PIPESTATUS[0]}" -eq 0 ] && container_ok=true && break
                        log "容器安装失败，清理后重试..."
                        proot-distro remove napcat 2>/dev/null || true
                        rm -rf "$napcat_rootfs_new" "$napcat_rootfs_legacy" 2>/dev/null || true
                        sleep 3
                    done
                    $container_ok && break
                done
                $container_ok || error "napcat 容器安装失败（官方源+国内镜像源均已重试）。请换网络环境（如热点）后重新运行本项"
            else
                log "napcat 容器已存在，跳过安装"
            fi

            # 3. 容器内初始化 NapCat（上游安装脚本仓库已删除, 仅已有旧安装可跳过, 见下方幂等检测）
            # 定位容器 root 的家目录（官方脚本在 /root 下运行）
            local container_root=""
            if [ -d "$napcat_rootfs_new/rootfs/root" ]; then
                container_root="$napcat_rootfs_new/rootfs/root"
            elif [ -d "$napcat_rootfs_legacy/root" ]; then
                container_root="$napcat_rootfs_legacy/root"
            fi
            # 幂等检测: 容器内已有可用 NapCat 则跳过在线 init。上游 NapCat-Installer
            # 仓库已被作者删除（NapCat 项目 2026-11 宣布 Ending），init 拉取必 404，
            # 不能让这次失败挡住已装好的旧安装。注意 /root/Napcat 是安装目录，
            # 与下面清理的官方脚本临时目录 /root/NapCat 大小写不同、互不影响
            if [ -n "$container_root" ] && [ -x "$container_root/Napcat/opt/QQ/qq" ]; then
                log "容器内已有 NapCat（$container_root/Napcat），跳过在线安装"
            else
                if [ -n "$container_root" ]; then
                    # 清理上次失败残留的官方脚本临时目录（残留会导致官方脚本拒绝执行）
                    rm -rf "$container_root/NapCat" 2>/dev/null || true
                    # QQ 官方下载链接已失效(404)，预下载可用安装包放进容器，官方脚本检测到本地包会跳过下载
                    prepare_qq_package "$container_root" deb || true
                fi
                log "初始化容器内 NapCat（首次较慢，请耐心等待）..."
                proot-distro sh napcat -- bash -c "export DEBIAN_FRONTEND=noninteractive && \
                    apt-get update -y && \
                    apt-get install -y sudo curl libgcrypt20 xvfb xauth && \
                    curl -fsSL -o napcat.sh https://cdn.jsdelivr.net/gh/NapNeko/NapCat-Installer@main/script/install.sh && \
                    sudo bash napcat.sh --docker n --cli n && \
                    apt-get autoremove -y && apt-get clean && rm -rf /tmp/* /var/lib/apt/lists" 2>&1 | tee -a "$LOG_FILE"
                local ret=${PIPESTATUS[0]}
                if [ $ret -ne 0 ]; then
                    if [ -x "$container_root/Napcat/opt/QQ/qq" ]; then
                        warn "在线初始化失败（退出码 $ret），但容器内存在旧 NapCat 安装，可用菜单 9 启动"
                    else
                        warn "容器内初始化失败（退出码 $ret）：上游 NapCat-Installer 仓库已被作者删除（NapCat 项目 2026-11 宣布 Ending），安装脚本拉取 404，非网络波动，重试本项无效"
                        warn "新装协议端请考虑 QQ 官方 Bot 或仍在维护的方案；本机曾有旧安装时可用菜单 9 启动"
                        return 1
                    fi
                fi
            fi
            success "NapCat 安装完成"
            if [ -d "$napcat_rootfs_new" ]; then
                echo -e "容器数据位置: ${GREEN}$napcat_rootfs_new${NC}"
            else
                echo -e "容器数据位置: ${GREEN}$napcat_rootfs_legacy${NC}"
            fi
            show_napcat_ws_guide
            start_napcat_and_show_token
            ;;
        "Linux")
            if command -v docker &>/dev/null; then
                log "检测到 Docker，可使用容器方式安装"
                echo -e "${YELLOW}提示: 回车直接用 Shell 方式安装；输入 y 用 Docker 方式安装${NC}"
                read -p "是否使用 Docker 安装 NapCat? (y/回车): " use_docker
            else
                use_docker=""
                log "未检测到 Docker，使用 Shell 方式安装"
            fi
            local args=()
            [ "$use_docker" = "y" ] && args+=(--docker y)
            if download_napcat_installer "$NAPCAT_INSTALLER_URL"; then
                patch_napcat_script
                # 非 Docker 方式: QQ 官方链接已失效(404)，预下载本地安装包，官方脚本检测到会跳过下载
                if [ "$use_docker" != "y" ]; then
                    local qq_pkg_type="deb"
                    command -v dpkg &>/dev/null || qq_pkg_type="rpm"
                    prepare_qq_package "$PWD" "$qq_pkg_type" || true
                fi
                bash "$NAPCAT_SH" "${args[@]}"
                local ret=$?
                rm -f "$NAPCAT_SH"
                if [ $ret -eq 0 ]; then
                    success "NapCat 安装脚本执行完成"
                    show_napcat_ws_guide
                    start_napcat_and_show_token
                else
                    warn "NapCat 安装脚本退出码 $ret，请查看上方输出"
                fi
            else
                error "NapCat 安装脚本下载失败：上游 NapCat-Installer 仓库已被作者删除（NapCat 项目 2026-11 宣布 Ending），全部下载源（nclatest/jsDelivr/GitHub raw）均已 404，非网络问题"
            fi
            ;;
        "macOS")
            log "macOS 环境：请手动下载 NapCat.MacOs 安装工具"
            echo -e "\n${CYAN}========== macOS 安装 NapCat 步骤 ==========${NC}"
            echo -e "1. 打开下载页: ${GREEN}https://github.com/NapNeko/NapCatQQ/releases${NC}"
            echo -e "2. 下载 ${GREEN}NapCat.MacOs${NC} (需要 macOS 12.0 或以上系统)"
            echo -e "3. 打开下载的文件，按安装工具界面引导完成安装"
            echo -e "   注意: 由于权限问题，补丁过程可能需要手动替换 package.json，注意备份原文件"
            echo -e "4. 安装完成后按下方提示配置反向 WS 连接云崽"
            echo -e "${CYAN}============================================${NC}\n"
            show_napcat_ws_guide
            ;;
        "Windows")
            log "Windows 环境：请手动下载 NapCat 一键版"
            echo -e "\n${CYAN}========== Windows 安装 NapCat 步骤 ==========${NC}"
            echo -e "1. 打开下载页: ${GREEN}https://github.com/NapNeko/NapCatQQ/releases${NC}"
            echo -e "2. 下载 ${GREEN}NapCat.Shell.Windows.OneKey.zip${NC} (无头绿色版本，无需安装 QQ 和 NapCat，已内置)"
            echo -e "3. 解压到任意目录"
            echo -e "4. 双击运行 ${GREEN}NapCatInstaller.exe${NC} 等待自动化配置完成"
            echo -e "5. 进入 NapCat.XXXX.Shell 目录，双击 ${GREEN}napcat.bat${NC} 启动"
            echo -e "   快速登录: 启动时可传 QQ 号参数，如 napcat.bat 123456"
            echo -e "6. 启动后会输出 WebUI 地址，按下方提示配置反向 WS 连接云崽"
            echo -e "${CYAN}==============================================${NC}\n"
            show_napcat_ws_guide
            ;;
        *)
            error "无法识别当前平台，无法安装 NapCat"
            ;;
    esac
}

# ---------- 菜单 ----------
show_menu() {
    echo -e "${YELLOW}----------------------菜单---------------------${NC}"
    echo -e "${GREEN}             请选择要执行的操作：${NC}"
    echo -e "                0. 退出脚本${NC}"
    echo -e "                1. 安装芒果猫版云崽${NC}"
    echo -e "                2. 安装喵版云崽${NC}"
    echo -e "                3. 启动云崽${NC}"
    echo -e "                4. 进入云崽根目录${NC}"
    echo -e "                5. 安装 NapCat${NC}"
    echo -e "                6. 查看 NapCat token${NC}"
    echo -e "                7. 使用帮助${NC}"
    echo -e "                8. 技术支持${NC}"
    echo -e "                9. 启动 NapCat${NC}"
    if find_yunzai_root >/dev/null 2>&1; then
        echo -e "${GREEN}当前已安装云崽${NC}"
    fi
    echo -e "${YELLOW}----------------by 会飞的芒果猫------------------${NC}"
}

# ---------- 进入云崽根目录 ----------
enter_yunzai_dir() {
    log "用户选择: 进入云崽根目录"
    local target
    target=$(find_yunzai_root) || {
        echo -e "${RED}未检测到安装目录，请先安装云崽${NC}"
        return
    }
    cd "$target" && exec bash
}

# ---------- 帮助 ----------
show_help() {
    echo -e "\n${CYAN}============== 使用帮助 ==============${NC}"
    echo -e "1. 安装云崽 - 选择 1 或 2 安装对应版本"
    echo -e "2. 启动云崽 - 选择 3 启动云崽"
    echo -e "3. 安装 NapCat - 选择 5，自动按平台选择安装方式（Termux/Linux/Docker）"
    echo -e "   安装完成后按提示在 NapCat WebUI 配置反向 WS 连接云崽"
    echo -e "4. 启动 NapCat - 选择 9（手机重启后 NapCat 不会自动恢复，需重新启动）"
    echo -e "${CYAN}====================================${NC}\n"
}

# ---------- 技术支持 ----------
show_support() {
    echo -e "\n${CYAN}============== 技术支持 ==============${NC}"
    echo -e "${GREEN}QQ号: 3598537042${NC}"
    echo -e "${GREEN}昵称: 会飞的芒果猫${NC}"
    echo -e "${GREEN}QQ群: $SUPPORT_GROUP${NC}"
    echo -e "${CYAN}====================================${NC}\n"
}

# ---------- 初始化 ----------
init_script() {
    clear
    echo "=== 云崽安装日志 ===" > "$LOG_FILE"
    log "脚本初始化"
    echo -e "${BLUE}"
    echo "==================================================="
    echo "             Yunzai一键安装脚本  "
    echo "                                        v$VERSION  "
    echo "==================================================="
    echo -e "QQ群: ${GREEN}$SUPPORT_GROUP${NC}"
    echo -e "${BLUE}===================================================${NC}"
    echo
}

# ---------- 主流程 ----------
main() {
    init_script
    while true; do
        show_menu
        read -p "请输入要执行操作选项：" choice
        case $choice in
            0) log "用户选择: 退出脚本"; echo -e "${GREEN}感谢使用，再见！${NC}"; exit 0 ;;
            1) install_mangocat; read -p "按回车键返回菜单..." ;;
            2) install_miao; read -p "按回车键返回菜单..." ;;
            3) start_yunzai; read -p "按回车键返回菜单..." ;;
            4) enter_yunzai_dir ;;
            5) install_napcat; read -p "按回车键返回菜单..." ;;
            6) show_napcat_token; read -p "按回车键返回菜单..." ;;
            7) show_help; read -p "按回车键返回菜单..." ;;
            8) show_support; read -p "按回车键返回菜单..." ;;
            9) start_napcat_and_show_token direct; read -p "按回车键返回菜单..." ;;
            *) warn "请输入正确选项"; sleep 1 ;;
        esac
    done
}

main