#!/bin/bash
# =============================================================
#  MateBook 13 / Realtek ALC256 耳机麦克风修复 v3
#
#  进展记录：
#   v1 试 model=headset-mic / headset-mode / 引脚 0x19 / 0x18 / 0x1b —— 全失败
#   v2 现场验证发现 0x13 = 第二颗内置麦（拔耳机后电平不变），线索作废
#   v3 找到同型机（MateBook 13 + ALC256）的公认解：
#        options snd-hda-intel model=alc255-acer,dell-headset-multi
#      来源：ALSA 维护者 Takashi Iwai 在 openSUSE bug 1149040 的回复，
#            以及 nekr0z/linux-on-huawei-matebook-13-2019 的 Soundcard 章节
#      预期行为：耳机麦不会自动切过去，但"输入"里会出现可选项；
#                拔下耳机后自动切回内置麦。
#
#  用法：
#    sudo bash fix-headset-mic.sh            # 自动按优先级逐个试
#    sudo bash fix-headset-mic.sh quick      # 直接上首选方案并录音验证
#    sudo bash fix-headset-mic.sh apply mb13 # 只固化某个方案
#    sudo bash fix-headset-mic.sh dump       # 导出完整诊断
#    sudo bash fix-headset-mic.sh test       # 录音自检（自动切到耳机麦端口）
#    sudo bash fix-headset-mic.sh compare    # 耳机麦 vs 内置麦 对比判定
#    sudo bash fix-headset-mic.sh revert     # 还原
# =============================================================
set -uo pipefail

CONF="/etc/modprobe.d/alc256-headset-mic.conf"
FW="/lib/firmware/hda-headset-mic.fw"
BACKUP="/root/alc256-headset-backup"
DUMP="/tmp/alc256-audio.txt"
CODEC="/proc/asound/card0/codec#0"
CODEC_ID="0x10ec0256 0x1e833235 0"

REAL_USER="${SUDO_USER:-$(id -un)}"
REAL_UID="$(id -u "$REAL_USER" 2>/dev/null || echo 1000)"
XDG="/run/user/${REAL_UID}"

C_OK="\033[32m"; C_NO="\033[31m"; C_WARN="\033[33m"; C_0="\033[0m"
ok()   { echo -e "  ${C_OK}✓${C_0} $*"; }
no()   { echo -e "  ${C_NO}✗${C_0} $*"; }
warn() { echo -e "  ${C_WARN}!${C_0} $*"; }

need_root() { [ "$(id -u)" -eq 0 ] || { echo "请用 root 运行：sudo bash $0 ${1:-fix}"; exit 1; }; }

# ---------- 一律以登录用户身份操作 PipeWire ----------
pactl_user() {
    if [ "$(id -u)" -eq 0 ]; then
        runuser -u "$REAL_USER" -- env XDG_RUNTIME_DIR="$XDG" pactl "$@" 2>/dev/null
    else
        XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}" pactl "$@" 2>/dev/null
    fi
}
pw_stop() {
    runuser -u "$REAL_USER" -- env XDG_RUNTIME_DIR="$XDG" \
        systemctl --user stop pipewire.socket pipewire-pulse.socket \
        pipewire.service pipewire-pulse.service wireplumber.service >/dev/null 2>&1
    sleep 2
}
pw_start() {
    runuser -u "$REAL_USER" -- env XDG_RUNTIME_DIR="$XDG" \
        systemctl --user start wireplumber.service pipewire.service pipewire-pulse.service >/dev/null 2>&1
    sleep 3
}

reload_driver() {
    pw_stop
    if ! modprobe -r snd_hda_intel 2>/dev/null; then
        pkill -f wireplumber >/dev/null 2>&1
        pkill -f pipewire    >/dev/null 2>&1
        sleep 2
        modprobe -r snd_hda_intel 2>/dev/null || { pw_start; return 1; }
    fi
    sleep 1
    modprobe snd_hda_intel 2>/dev/null || { pw_start; return 1; }
    sleep 2
    pw_start
    return 0
}

# ---------- 方案表 ----------
cand_conf() {
    case "$1" in
        mb13)      echo "options snd-hda-intel model=alc255-acer,dell-headset-multi";;
        dellmulti) echo "options snd-hda-intel model=dell-headset-multi";;
        hsmic)     echo "options snd-hda-intel model=headset-mic";;
        hsmode)    echo "options snd-hda-intel model=headset-mode";;
        *)         echo "options snd-hda-intel model=alc255-acer,dell-headset-multi";;
    esac
}
cand_pin() {
    case "$1" in
        mic19) echo 0x19 0x03a11120;;
        mic1b) echo 0x1b 0x03a11020;;
        mic18) echo 0x18 0x03a11120;;
        *)     echo "" "";;
    esac
}
cand_desc() {
    case "$1" in
        mb13)      echo "model=alc255-acer,dell-headset-multi（同型机公认解）";;
        dellmulti) echo "model=dell-headset-multi（耳机麦当作无检测线路输入）";;
        hsmic)     echo "model=headset-mic";;
        hsmode)    echo "model=headset-mode";;
        mic19)     echo "引脚 0x19 强制定义为耳机麦";;
        mic1b)     echo "引脚 0x1b 强制定义为耳机麦";;
        mic18)     echo "引脚 0x18 强制定义为耳机麦";;
    esac
}

write_conf() {
    local key="$1" pin val line
    read -r pin val <<<"$(cand_pin "$key")"
    line=$(cand_conf "$key")
    if [ -n "$pin" ]; then
        if [ -w /lib/firmware ]; then
            printf '[codec]\n%s\n\n[pincfg]\n%s %s\n' "$CODEC_ID" "$pin" "$val" > "$FW"
        else
            line=$(printf '%s' "$line" | sed 's/ patch=[^ ]*//')
            warn "/lib/firmware 只读，固件补丁写不了 —— 引脚覆盖请改用 pin19 模式"
        fi
    else
        rm -f "$FW"
    fi
    printf '%s\n' "$line" > "$CONF"
}

# ---------- 状态 ----------
src_count()     { pactl_user list short sources | grep -v monitor | wc -l; }
headset_ports() { pactl_user list cards 2>/dev/null | grep -oE "analog-input-(headset|mic)[a-z-]*" | sort -u; }
has_headset()   {
    pactl_user list cards 2>/dev/null | grep -qiE "headset" && return 0
    amixer -c 0 scontrols 2>/dev/null | grep -qiE "headset" && return 0
    return 1
}

show_state() {
    echo
    echo "── 输入端口 ──"
    pactl_user list cards 2>/dev/null | grep -Ei "analog-input|headset" | sed 's/^[[:space:]]*/  /'
    echo "── 输入源 ──"
    pactl_user list short sources 2>/dev/null | grep -v monitor | sed 's/^/  /'
    echo "── 混音器麦克风控件 ──"
    amixer -c 0 scontrols 2>/dev/null | grep -iE "mic|headset" | sed 's/^/  /'
    echo
    if has_headset; then ok "耳机麦端口：存在"; else no "耳机麦端口：不存在"; fi
}

pin_table() {
    python3 - "$CODEC" <<'PY'
import re, sys
txt = open(sys.argv[1]).read()
for n in re.split(r'(?=^Node )', txt, flags=re.M):
    m = re.match(r'Node (0x[0-9a-f]+) \[Pin Complex\]', n)
    if not m: continue
    pd = re.search(r'Pin Default (0x[0-9a-f]+): (.*)', n)
    print(f"  {m.group(1)}  {pd.group(1) if pd else '?'}  {pd.group(2).strip() if pd else ''}")
PY
}

# ---------- 录音 ----------
rms_report() {
    python3 - "$1" <<'PY'
import wave, array, sys
try:
    w = wave.open(sys.argv[1], 'rb')
    n = w.getnframes(); data = w.readframes(n)
    if not data:
        print("  没录到数据"); raise SystemExit(1)
    a = array.array('h'); a.frombytes(data)
    mean = sum(a) / len(a)
    var = sum((x - mean) ** 2 for x in a) / len(a)
    std = var ** 0.5
    rms = (sum(x * x for x in a) / len(a)) ** 0.5
    clip = sum(1 for x in a if abs(x) >= 32000) / len(a)
    print(f"  时长 {n/w.getframerate():.1f}s  均方根={rms:.0f}  峰值={max(abs(x) for x in a)}  标准差={std:.0f}  削顶={clip*100:.0f}%")
    if clip > 0.20:
        print("\n  \033[31m✗ 输入饱和：大片样本削顶\033[0m")
        print(f"     {clip*100:.0f}% 的样本贴在满刻度，这是麦克风偏置加在空脚上/增益爆表的特征，")
        print("     不是人声。真的接到麦克风不可能有这种比例。")
    elif std < 40:
        print("\n  \033[31m✗ 整段几乎没有波动（恒定直流/静音）—— 不是真实声音\033[0m")
    elif rms > 300:
        print("\n  \033[32m✓ 波形正常，这条通道在收音\033[0m")
    elif rms > 60:
        print("\n  \033[33m! 电平偏低\033[0m")
    else:
        print("\n  \033[31m✗ 几乎静音\033[0m")
except Exception as e:
    print("  解析失败:", e)
PY
}

# ---------- 录音验证 ----------
# 关键：只能对"声卡自己的 source"设端口。
# effect_output.rnnoise / echo-cancel-source / null-sink 都没有声卡端口，
# 对它们 set-source-port 必然失败 —— v3 就是踩了这个坑。
card_sources() {
    pactl_user list short sources | awk '$2 ~ /^alsa_input\./ {print $2}'
}

card_source() {
    local s
    s=$(card_sources | head -1)
    if [ -z "$s" ]; then
        s=$(pactl_user list short sources \
            | awk '$2 !~ /monitor|echo-cancel|null-sink|rnnoise|effect_/ {print $2}' | head -1)
    fi
    printf '%s\n' "$s"
}

port_avail() {   # $1 端口名 → available / unknown / not available
    pactl_user list cards 2>/dev/null \
        | grep -F "$1:" \
        | grep -oE 'availability (not available|unknown|available)' | head -1 | cut -d' ' -f2-
}

switch_port() {  # $1 端口名 → 成功则回显所用 source
    local port="$1" s
    for s in $(card_sources) $(card_source); do
        [ -z "$s" ] && continue
        if pactl_user set-source-port "$s" "$port" >/dev/null 2>&1; then
            printf '%s\n' "$s"; return 0
        fi
    done
    return 1
}

active_input_port() {
    pactl_user list sources 2>/dev/null \
        | grep -E '活动端口：|Active Port:' \
        | grep -oE 'analog-input-[a-z-]+' | head -1
}

rec_run() {      # $1 source  $2 秒  $3 输出文件 ; 成功时设 REC_DEV
    local src="$1" secs="$2" out="$3" dev
    rm -f "$out"
    for dev in pulse default pipewire plughw:0,0; do
        : >/tmp/arecord.err
        if [ "$(id -u)" -eq 0 ]; then
            runuser -u "$REAL_USER" -- env XDG_RUNTIME_DIR="$XDG" PULSE_SOURCE="$src" \
                arecord -D "$dev" -f S16_LE -r 48000 -c 1 -d "$secs" "$out" 2>/tmp/arecord.err
        else
            XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}" PULSE_SOURCE="$src" \
                arecord -D "$dev" -f S16_LE -r 48000 -c 1 -d "$secs" "$out" 2>/tmp/arecord.err
        fi
        if [ -s "$out" ]; then REC_DEV="$dev"; return 0; fi
    done
    REC_DEV=""
    return 1
}

wav_rms() {      # 输出 "均方根 峰值"
    python3 - "$1" <<'PY'
import wave, array, sys
try:
    w = wave.open(sys.argv[1], 'rb')
    a = array.array('h'); a.frombytes(w.readframes(w.getnframes()))
    if not len(a):
        print("0 0")
    else:
        print(f"{(sum(x*x for x in a)/len(a))**0.5:.0f} {max(abs(x) for x in a)}")
except Exception:
    print("0 0")
PY
}

mix_dump() {   # 打印关键采集控件的音量/开关，供切端口前后对比
    local c v m
    for c in 'Capture' 'Headset Mic' 'Internal Mic' 'Headset Mic Boost' 'Internal Mic Boost'; do
        v=$(amixer -c 0 sget "$c" 2>/dev/null | grep -oE '\[[0-9]+%\]' | head -1)
        m=$(amixer -c 0 sget "$c" 2>/dev/null | grep -oE '\[on\]|\[off\]' | head -1)
        echo "    $c = ${v:-}${m:+ $m}"
    done
}

record_test() {
    local port src now out=/tmp/hsmic-test.wav avail
    port=$(headset_ports | grep -i headset | head -1)
    if [ -z "$port" ]; then
        warn "系统里还没有 headset 端口，先跑：sudo bash $0 quick"
        return 1
    fi
    avail=$(port_avail "$port")
    echo "  耳机麦端口：$port（availability: ${avail:-?}）"
    [ "$avail" = "not available" ] && warn "端口 not available —— 耳机没插好，或插孔检测没报到这个脚上"

    echo "  ── 切端口前控件 ──"; mix_dump
    src=$(switch_port "$port")
    sleep 1
    echo "  ── 切端口后控件 ──"; mix_dump
    if [ -n "$src" ]; then
        echo "  已切到端口：$port"
        echo "  输入源：$src"
    else
        warn "切端口失败，录音将走默认输入（很可能仍是内置麦）"
        src=$(card_source)
        [ -z "$src" ] && { warn "没有可用输入源"; return 1; }
    fi
    now=$(active_input_port)
    [ -n "$now" ] && echo "  当前活动输入端口：$now"

    # 'Headset Mic' 是纯开关控件（无百分比），WirePlumber 切端口可能把它静音 —— 强制回已知状态
    echo "  ── 录音前强制增益 ──"
    amixer -c 0 sset 'Headset Mic' unmute    >/dev/null 2>&1
    amixer -c 0 sset 'Internal Mic' mute     >/dev/null 2>&1
    amixer -c 0 sset 'Capture' 70%           >/dev/null 2>&1
    amixer -c 0 sset 'Headset Mic Boost' 1   >/dev/null 2>&1
    mix_dump

    echo -e "  ${C_WARN}>>> 对着耳机麦克风说话，5 秒 <<<${C_0}"
    sleep 1
    if ! rec_run "$src" 5 "$out"; then
        warn "录音失败，arecord 原始报错："
        sed 's/^/    /' /tmp/arecord.err | head -6
        return 1
    fi
    echo "  录制设备：${REC_DEV:-?}"
    rms_report "$out"
    echo "  录音文件：$out"

    if [ -n "$now" ] && [ "$now" != "$port" ]; then
        warn "活动端口是 $now 而不是 $port —— 这段录音可能来自另一颗麦"
    fi
    return 0
}

compare_test() {
    local port int src s2 rms_h peak_h rms_i peak_i
    port=$(headset_ports | grep -i headset | head -1)
    [ -z "$port" ] && { warn "系统里还没有 headset 端口"; return 1; }
    int=$(pactl_user list cards 2>/dev/null | grep -oE 'analog-input-(internal-mic|mic)' | head -1)
    [ -z "$int" ] && { warn "找不到内置麦端口"; return 1; }

    echo "对比测试：同一句话，分别从【耳机麦】和【内置麦】各录 5 秒。"
    echo "  · 耳机麦有电平、内置麦明显小 → 耳机麦真的通了"
    echo "  · 两者电平几乎相同            → 耳机端口其实连的还是内置麦"
    echo

    src=$(switch_port "$port") || { warn "切不到 $port"; return 1; }
    echo -e "  ${C_WARN}>>> 1/2 请用【耳机麦克风】说话 5 秒 <<<${C_0}"
    sleep 1
    rec_run "$src" 5 /tmp/cmp-headset.wav || { warn "耳机麦录音失败"; return 1; }
    read -r rms_h peak_h <<<"$(wav_rms /tmp/cmp-headset.wav)"
    echo "  耳机麦：均方根=$rms_h  峰值=$peak_h"

    s2=$(switch_port "$int") || { warn "切不到 $int"; return 1; }
    echo -e "  ${C_WARN}>>> 2/2 请改对【电脑内置麦克风】说话 5 秒（音量同上） <<<${C_0}"
    sleep 1
    rec_run "$s2" 5 /tmp/cmp-internal.wav || { warn "内置麦录音失败"; return 1; }
    read -r rms_i peak_i <<<"$(wav_rms /tmp/cmp-internal.wav)"
    echo "  内置麦：均方根=$rms_i  峰值=$peak_i"
    echo
    echo "  文件：/tmp/cmp-headset.wav  /tmp/cmp-internal.wav"

    rms_h=${rms_h:-0}; rms_i=${rms_i:-0}
    if [ "$rms_h" -gt $(( rms_i * 2 + 200 )) ]; then
        ok "耳机麦明显强于内置麦 → 走的确实是耳机上的麦克风"
    elif [ "$rms_i" -gt $(( rms_h * 2 + 200 )) ]; then
        warn "耳机端口反而比内置麦弱 —— 可能是距离不同，也可能端口没真切"
    else
        no "两者电平接近 → 耳机端口很可能仍连在内置麦上"
    fi
    switch_port "$int" >/dev/null
}

# ---------- ALSA 层直采：绕过 PipeWire / echo-cancel，判定硬件 ----------
wav_stat() {   # 输出 "rms peak std mean clip%"
    python3 - "$1" <<'PY'
import wave, array, sys
w = wave.open(sys.argv[1], 'rb'); a = array.array('h')
a.frombytes(w.readframes(w.getnframes()))
if not len(a):
    print("0 0 0 0 0"); raise SystemExit
mean = sum(a) / len(a)
var = sum((x - mean) ** 2 for x in a) / len(a)
clip = sum(1 for x in a if abs(x) >= 32000) / len(a) * 100
print(f"{(sum(x*x for x in a)/len(a))**0.5:.0f} {max(map(abs,a))} {var**0.5:.0f} {mean:.0f} {clip:.0f}")
PY
}

hw_select() {   # $1=headset|internal → 回显选择方式
    local k="$1" cand
    if amixer -c 0 sget 'Input Source' >/dev/null 2>&1; then
        case "$k" in
            headset)  set -- "Headset Mic" "Headset" "Mic 2" "Mic2" ;;
            internal) set -- "Internal Mic" "Internal" "Mic" "Mic 1" ;;
        esac
        for cand in "$@"; do
            if amixer -c 0 sset 'Input Source' "$cand" >/dev/null 2>&1; then
                amixer -c 0 sget 'Input Source' 2>/dev/null \
                    | sed -n "s/.*Item0: '\(.*\)'/\1/p" | head -1
                return 0
            fi
        done
        return 1
    fi
    # 没有 Input Source 选择器（model=alc255-acer,dell-headset-multi 的形态）：
    # 用两个独立的输入音量控件当选择器，再抬高总 Capture
    case "$k" in
        headset)  amixer -c 0 sset 'Headset Mic' 70% cap unmute  >/dev/null 2>&1
                  amixer -c 0 sset 'Internal Mic' 0% cap mute    >/dev/null 2>&1 ;;
        internal) amixer -c 0 sset 'Internal Mic' 70% cap unmute >/dev/null 2>&1
                  amixer -c 0 sset 'Headset Mic' 0% cap mute     >/dev/null 2>&1 ;;
    esac
    amixer -c 0 sset 'Capture' 70% cap unmute >/dev/null 2>&1
    echo "mixer-select:$k"
}

hw_record() {   # $1 秒 $2 输出 → 成功回显设备名
    local secs="$1" out="$2" dev
    rm -f "$out"
    for dev in plughw:0,0 hw:0,0; do
        : >/tmp/arecord.err
        arecord -D "$dev" -f S16_LE -r 48000 -c 2 -d "$secs" "$out" >/dev/null 2>/tmp/arecord.err
        if [ -s "$out" ]; then echo "$dev"; return 0; fi
    done
    return 1
}

hw_one() {   # $1 headset|internal  $2 中文标签
    local k="$1" label="$2" out="/tmp/hw-$1.wav" dev sel rms peak std mean clip
    if ! sel=$(hw_select "$k"); then
        warn "无法把 Input Source 切到 $label（控件不存在或名称不同）"
        return 1
    fi
    echo "  输入选择：$sel"
    case "$k" in
        headset)  amixer -c 0 sset 'Headset Mic Boost' 1 >/dev/null 2>&1 ;;
        internal) amixer -c 0 sset 'Internal Mic Boost' 1 >/dev/null 2>&1 ;;
    esac
    echo -e "  ${C_WARN}>>> 请对着【$label】说话，录音持续 5 秒 <<<${C_0}"
    printf '      准备好后按回车开始（最多等 60 秒）：'
    read -r -t 60 _ || true
    echo
    # codec 的 Auto-Mic 可能在我们设置后立刻抢回控制权，录音前再读一次
    echo "  录音前 Input Source = $(amixer -c 0 sget 'Input Source' 2>/dev/null | sed -n "s/.*Item0: '\(.*\)'/\1/p" | head -1)"
    if ! dev=$(hw_record 5 "$out"); then
        warn "ALSA 直录失败："; sed 's/^/    /' /tmp/arecord.err | head -4; return 1
    fi
    echo "  录音后 Input Source = $(amixer -c 0 sget 'Input Source' 2>/dev/null | sed -n "s/.*Item0: '\(.*\)'/\1/p" | head -1)"
    read -r rms peak std mean clip <<<"$(wav_stat "$out")"
    echo "  设备=$dev  均方根=$rms  峰值=$peak  标准差=$std  直流均值=$mean  削顶=${clip}%"
    if [ "${clip:-0}" -gt 20 ]; then
        no "输入饱和：${clip}% 的样本削顶 —— 偏置加在空脚 / 增益爆表，不是人声"
    elif [ "${std:-0}" -lt 40 ]; then
        no "整段无波动（标准差=$std）—— 恒定直流/静音，不是真实声音"
    elif [ "${rms:-0}" -gt 300 ]; then
        ok "波形正常，这条通道在收音"
    else
        warn "电平很低"
    fi
    echo "  文件：$out"
}

hwtest() {
    need_root hwtest
    command -v amixer >/dev/null || { warn "缺 amixer：sudo apt install -y alsa-utils"; return 1; }
    echo "=== ALSA 直采测试（绕过 PipeWire / echo-cancel）==="
    # plughw 是独占设备，PipeWire 占着会报"设备或资源忙"，先停再录
    pw_stop
    trap 'pw_start' EXIT
    echo
    echo "── 采集相关混音器控件 ──"
    amixer -c 0 scontrols 2>/dev/null | grep -iE "mic|input|capture|boost" | sed 's/^/  /'
    if amixer -c 0 sget 'Input Source' >/dev/null 2>&1; then
        echo "── Input Source 可选值 ──"
        amixer -c 0 sget 'Input Source' 2>/dev/null | sed -n '/Items:/,/^$/p' | sed 's/^/  /'
    else
        warn "没有 'Input Source' 选择器"
    fi
    echo
    hw_one headset "耳机麦克风"
    echo
    hw_one internal "电脑内置麦克风"
    echo
    echo "判读：两轮都有真实波动 → 两路各自独立，耳机麦确实可用。"
    echo "      耳机那轮恒定直流/静音 → ALSA 层就没信号，问题在插头或触点。"
}

# ---------- 引脚运行时覆盖（/lib/firmware 只读时的替代方案）----------
# 等价于 hdajackretask 的 "Apply now"：hda-verb 改引脚默认值 + 让 codec 重新探测
# 0x03a11120 = 组合插孔 / 麦克风输入 / 1/8" / 黑 —— 按字节序 20 11 a1 03 写入 0x47c~0x47f
pin_verbs() {
    local HWD="$1"
    hda-verb "$HWD" 0x19 0x47c 0x20 && \
    hda-verb "$HWD" 0x19 0x47d 0x11 && \
    hda-verb "$HWD" 0x19 0x47e 0xa1 && \
    hda-verb "$HWD" 0x19 0x47f 0x03
}

pin19() {
    need_root pin19
    command -v hda-verb >/dev/null || { warn "缺 hda-verb：sudo apt install -y alsa-tools"; return 1; }
    local HWD
    HWD=$(ls /dev/snd/hwC*D0 2>/dev/null | head -1)
    [ -z "$HWD" ] && { warn "找不到 /dev/snd/hwC*D0"; return 1; }
    # conf 里如果残留 patch= 参数（固件写不了），清掉
    if grep -q "patch=" "$CONF" 2>/dev/null; then
        sed -i 's/ patch=[^ ]*//' "$CONF"
        ok "已从 $CONF 移除无效 patch 参数"
    fi
    echo "把 0x19 引脚默认值改为 0x03a11120（组合插孔/麦克风输入）并重新探测 codec…"
    if ! pin_verbs "$HWD"; then warn "hda-verb 写入失败"; return 1; fi
    # codec 上有活动流时 reconfig 会 EBUSY，先停音频服务
    pw_stop
    if ! echo 1 > /sys/class/sound/hwC0D0/reconfig 2>/tmp/reconfig.err; then
        warn "reconfig 失败，内核报错："
        cat /tmp/reconfig.err | sed 's/^/    /'
        ls -l /sys/class/sound/hwC0D0/reconfig | sed 's/^/    /'
        pw_start
        return 1
    fi
    sleep 2
    pw_start
    ok "codec 已重新探测，当前引脚表："
    pin_table
    echo
    echo "下一步：sudo bash $0 hwtest 验证；通了之后 sudo bash $0 persist 固化开机自动应用"
}

persist() {
    need_root persist
    [ -f "$CONF" ] || { warn "$CONF 不存在，先跑：sudo bash $0 apply mb13"; return 1; }
    echo "设置日常增益：开关全开、Boost 1、总 Capture 70%（路由开关交给 WirePlumber）…"
    amixer -c 0 sset 'Headset Mic' unmute   >/dev/null 2>&1
    amixer -c 0 sset 'Internal Mic' unmute  >/dev/null 2>&1
    amixer -c 0 sset 'Headset Mic Boost' 1  >/dev/null 2>&1
    amixer -c 0 sset 'Internal Mic Boost' 1 >/dev/null 2>&1
    amixer -c 0 sset 'Capture' 70% cap unmute >/dev/null 2>&1
    # 关键：WirePlumber 切端口时会按自己记录的源音量覆盖硬件增益，
    # 源音量 100% → Capture 打回 0dB → 再次饱和。把 PipeWire 侧也降到 60%。
    local src
    src=$(card_source)
    if [ -n "$src" ]; then
        pactl_user set-source-volume "$src" 60% >/dev/null 2>&1
        sleep 1
        ok "PipeWire 源音量已降为 60%（$src）"
    fi
    alsactl store 0 2>&1 | sed 's/^/  /'
    ok "混音器状态已存 /var/lib/alsa/asound.state"
    echo "  开机由 90-alsa-restore.rules 自动恢复，重启后增益不回满刻度。"
    echo "  conf：$(cat "$CONF" 2>/dev/null)"
    echo "  撤销：sudo bash $0 revert"
}

# ---------- 各模式 ----------
try_key() {
    local key="$1" base i
    base=$(src_count)
    echo
    echo "=============================================="
    echo "试：$(cand_desc "$key")"
    echo "=============================================="
    write_conf "$key"
    if ! reload_driver; then
        warn "驱动重载失败，配置已写入，重启后生效：sudo reboot"
        return 2
    fi
    for i in $(seq 1 12); do
        has_headset && break
        [ "$(src_count)" -gt "$base" ] && break
        sleep 1
    done
    if has_headset || [ "$(src_count)" -gt "$base" ]; then
        ok "出现了耳机麦克风端口/输入源"
        show_state
        return 0
    fi
    no "没有变化"
    return 1
}

auto_fix() {
    need_root fix
    echo "BIOS $(cat /sys/class/dmi/id/bios_version 2>/dev/null)   Codec: ALC256 (0x1e833235)"
    mkdir -p "$BACKUP"; [ -f "$CONF" ] && cp -a "$CONF" "$BACKUP/"
    echo "当前引脚表："; pin_table

    local key rc
    for key in mb13 dellmulti hsmic hsmode mic19 mic1b mic18; do
        try_key "$key"; rc=$?
        if [ $rc -eq 0 ]; then
            echo
            echo -e "${C_OK}生效方案：$key${C_0}"
            echo "已固化到 $CONF，重启后依然有效。"
            record_test
            return 0
        fi
        [ $rc -eq 2 ] && { echo; warn "需要重启：sudo reboot 后重跑本脚本"; exit 2; }
    done

    echo
    echo -e "${C_NO}全部方案都没建出耳机麦通道${C_0}"
    revert_conf; reload_driver >/dev/null 2>&1
    echo "已还原原始配置。结论：这颗 codec 的耳机麦触点硬件上没接进来，"
    echo "建议用带 ADC 的 USB 声卡 / USB-C 转接头绕过它。"
    return 1
}

apply_one() {
    need_root apply
    local key="${1:-mb13}"
    mkdir -p "$BACKUP"; [ -f "$CONF" ] && cp -a "$CONF" "$BACKUP/"
    write_conf "$key"
    echo "已写入：$(cand_desc "$key")"
    echo "配置内容："; sed 's/^/  /' "$CONF"
    if [ -f "$FW" ]; then echo "补丁内容："; sed 's/^/  /' "$FW"; fi
    echo
    if reload_driver; then ok "驱动已重载"; else warn "请重启生效"; fi
    show_state
    echo
    echo "接着在 声音 → 输入 里选新的麦克风，或运行：sudo bash $0 test"
}

quick() {
    need_root quick
    echo "直接用首选方案：$(cand_desc mb13)"
    apply_one mb13
    echo
    record_test
    echo
    echo "若刚才有声，再做判别：拔掉耳机后跑 sudo bash $0 test —— 应该明显变小或静音。"
}

dump_all() {
    {
        echo "=== 时间 ==="; date
        echo "=== 机型 / BIOS ==="
        for f in product_name product_version board_name bios_version bios_date; do
            printf '%-16s %s\n' "$f:" "$(cat /sys/class/dmi/id/$f 2>/dev/null)"
        done
        echo "=== 引脚表 ==="; pin_table
        echo "=== 当前 modprobe 配置 ==="
        sed 's/^/  /' "$CONF" 2>/dev/null || echo "  (无)"
        echo "=== 输入源 ==="; pactl_user list short sources
        echo "=== 卡片端口 ==="; pactl_user list cards 2>/dev/null | grep -Ei "analog-input|analog-output|headset|活动|端口"
        echo "=== 混音器 ==="; amixer -c 0 contents 2>/dev/null
    } | tee "$DUMP"
    echo
    ok "已保存到 $DUMP"
}

revert_conf() {
    rm -f "$CONF" "$FW"
    if [ -d "$BACKUP" ]; then
        [ -f "$BACKUP/$(basename "$CONF")" ] && cp -a "$BACKUP/$(basename "$CONF")" "$CONF"
        [ -f "$BACKUP/$(basename "$FW")" ]   && cp -a "$BACKUP/$(basename "$FW")"   "$FW"
    fi
    return 0
}

case "${1:-fix}" in
    fix|"") auto_fix;;
    quick)  quick;;
    apply)  apply_one "${2:-mb13}";;
    dump)   need_root dump; dump_all;;
    test)   need_root test; record_test;;
    compare) need_root compare; compare_test;;
    hwtest)  hwtest;;
    pin19)   pin19;;
    persist) persist;;
    reset)
        need_root reset
        runuser -u "$REAL_USER" -- env XDG_RUNTIME_DIR="$XDG" \
            systemctl --user restart wireplumber.service pipewire.service pipewire-pulse.service \
            >/dev/null 2>&1
        sleep 4
        ok "音频服务已重启"
        show_state
        ;;
    status) show_state;;
    revert)
        need_root revert
        systemctl disable --now alc256-pin19.service >/dev/null 2>&1
        rm -f /etc/systemd/system/alc256-pin19.service /etc/alc256-pin19.sh
        systemctl daemon-reload 2>/dev/null
        revert_conf
        echo "已删除配置并还原备份"
        if reload_driver; then ok "驱动已重载"; else warn "请重启"; fi
        show_state
        ;;
    *) echo "用法: sudo bash $0 [fix|quick|apply <mb13|dellmulti|hsmic|hsmode|mic19|mic1b|mic18>|pin19|persist|dump|test|compare|hwtest|reset|status|revert]"; exit 1;;
esac
