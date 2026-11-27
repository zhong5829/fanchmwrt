#!/bin/sh
# fwx_channel_opt.sh - 2.4G 全网信道自动优化
#
# 仅网关(默认路由非 br-lan 的节点)执行编排; AP 节点运行时自动退出。
# 由 /etc/init.d/fwx_chopt 在开机时注册 cron(每小时 :20)。
#
# 原理: 利用 mac80211 ACS 同款机制——触发一次驻留扫描, 扫描驻留期间
#       每个信道的 survey busy/active 计数会累计, 用双快照差分得到
#       各候选信道的真实占用率(连不发 beacon 的隐藏干扰源也能测到)。
#
# 决策: 当前信道占用率 > 60% 才触发; 候选信道占用率需 < 40% 且 < 当前的一半;
#       两次切换至少间隔 6 小时; 上一次因拥塞离开的信道 24 小时内不再进入
#       (防在两个拥塞信道间来回震荡); 三台同步切换(先推 uci 再同时 reload,
#       5G Mesh 回程在线保底); 5G 信道不碰。
#
# 一次性初始化(仅网关需要): 免密 SSH 密钥, 用于协调 Mesh 节点同步切换
#   dropbearkey -t ed25519 -f /etc/dropbear/client_ed25519
#   dropbearkey -y -f /etc/dropbear/client_ed25519   # 输出公钥
#   # 将公钥追加到各 AP 的 /etc/dropbear/authorized_keys
#
# 用法: fwx_channel_opt.sh [-n]   (-n = dry-run, 只报告不切换)

CANDIDATES="1 6 11 13"
BUSY_MAX=60
SWITCH_MAX=40
MIN_INTERVAL=21600
PREV_EXCLUDE=86400
LOCK=/tmp/fwx_chopt.lock
TS_STATE=/etc/fwx_chopt.state
PREV_STATE=/etc/fwx_chopt.prev
KEY=/etc/dropbear/client_ed25519
PEERS="192.168.110.2 192.168.110.3"
IFACE=phy0-ap0

DRY=0
[ "$1" = "-n" ] && DRY=1

log() { logger -t fwx_chopt "$1"; }

# --- 仅网关执行编排 ---
route_dev=$(ip -4 route show default 2>/dev/null | awk '{print $5; exit}')
if [ "$route_dev" = "br-lan" ]; then
    log "skip: not gateway (leader), exiting"
    exit 0
fi

[ -f "$LOCK" ] && { log "skip: another run in progress"; exit 0; }
: > "$LOCK"
trap 'rm -f "$LOCK"' EXIT

cur_ch=$(uci -q get wireless.radio0.channel)
[ -z "$cur_ch" ] && { log "abort: cannot read current channel"; exit 1; }
freq=$(awk -v c="$cur_ch" 'BEGIN{printf "%d", 2407 + c*5}')

# --- 当前信道占用率(%): 30s 双采样 ---
b1=$(iw dev $IFACE survey dump 2>/dev/null | awk -v F="$freq" '/frequency:/{if ($2+0==F) f=1} f && /channel busy time:/{print $4; exit}')
sleep 30
b2=$(iw dev $IFACE survey dump 2>/dev/null | awk -v F="$freq" '/frequency:/{if ($2+0==F) f=1} f && /channel busy time:/{print $4; exit}')
if [ -z "$b1" ] || [ -z "$b2" ]; then log "abort: survey unreadable"; exit 1; fi
busy=$(awk -v a="$b1" -v b="$b2" 'BEGIN{printf "%d", (b-a)/300}')

log "channel $cur_ch busy ${busy}% (threshold $BUSY_MAX%)"
[ "$busy" -lt "$BUSY_MAX" ] && { log "OK: no switch needed"; exit 0; }

# --- 防抖动 ---
now=$(date +%s)
last_ts=$(cat "$TS_STATE" 2>/dev/null)
if [ -n "$last_ts" ] && [ $((now - last_ts)) -lt "$MIN_INTERVAL" ]; then
    log "skip: switched within last 6h"
    exit 0
fi
prev_ch=$(cat "$PREV_STATE" 2>/dev/null)
prev_ts=$(cat "$PREV_STATE.ts" 2>/dev/null)

# --- SSH 密钥检查 ---
if [ ! -f "$KEY" ]; then
    log "abort: no SSH key $KEY - see script header for one-time setup"
    exit 1
fi

# --- 安全校验: 三台当前信道必须一致 ---
for p in $PEERS; do
    pc=$(dbclient -y -i $KEY root@$p "uci -q get wireless.radio0.channel" 2>/dev/null | tail -1)
    [ "$pc" = "$cur_ch" ] || { log "abort: peer $p channel '$pc' != ours '$cur_ch', needs manual fix"; exit 1; }
done

# --- 扫描窗口内实测各候选信道占用率 ---
# 用 iw duration 驻留扫描(passive, 只听不发), 每候选信道约 1s 样本;
# 驻留期间 survey 的 busy/active 计数按信道累计, 双快照差分即真实占用率
snap() { iw dev $IFACE survey dump > "$1" 2>/dev/null; }
snap /tmp/fwx_c1
cand_freqs=""
for c in $CANDIDATES; do
    [ "$c" = "$cur_ch" ] && continue
    cand_freqs="$cand_freqs $(awk -v c="$c" 'BEGIN{printf "%d", 2407 + c*5}')"
done
iw dev $IFACE scan freq $cand_freqs duration 500 passive >/dev/null 2>&1
iw dev $IFACE scan freq $cand_freqs duration 500 passive >/dev/null 2>&1
snap /tmp/fwx_c2

getfreq() { awk '/frequency:/{f=$2+0} f && /channel active time:/{a=$4} f && /channel busy time:/{print f, $4, a; f=0}' "$1"; }
getfreq /tmp/fwx_c1 > /tmp/fwx_c1f
getfreq /tmp/fwx_c2 > /tmp/fwx_c2f

rm -f /tmp/fwx_chopt_scores
for c in $CANDIDATES; do
    [ "$c" = "$cur_ch" ] && continue
    # 24h 内因拥塞离开的信道不再进入
    if [ "$c" = "$prev_ch" ] && [ -n "$prev_ts" ] && [ $((now - prev_ts)) -lt "$PREV_EXCLUDE" ]; then
        log "candidate $c skipped (left it 24h ago due to congestion)"
        continue
    fi
    f=$(awk -v c="$c" 'BEGIN{printf "%d", 2407 + c*5}')
    occ=$(awk -v F="$f" '
        NR==FNR { b[F]=$2; a[F]=$3; next }
        $1==F && F in b {
            da=$3-b[F]; db=$2-b[F];
            if (da > 300) printf "%d", db/da*100; else printf "NA"
        }' /tmp/fwx_c1f /tmp/fwx_c2f)
    log "candidate $c occupancy ${occ}% (scan-window sample)"
    [ "$occ" = "NA" ] && continue
    echo "$c $occ" >> /tmp/fwx_chopt_scores
done

# --- 选最优 ---
best_ch=""; best_occ=999
if [ -f /tmp/fwx_chopt_scores ]; then
    for line in $(cat /tmp/fwx_chopt_scores); do
        c=${line% *}; o=${line#* }
        if [ "$o" -lt "$best_occ" ]; then best_ch=$c; best_occ=$o; fi
    done
fi
if [ -z "$best_ch" ]; then
    log "abort: no candidate channel could be measured"
    exit 1
fi
limit=$(awk -v b="$busy" 'BEGIN{printf "%d", b/2}')
if [ "$best_occ" -ge "$SWITCH_MAX" ] || [ "$best_occ" -ge "$limit" ]; then
    log "abort: best candidate $best_ch occupancy ${best_occ}% not better enough (current ${busy}%), staying"
    exit 1
fi

# --- 三台同步切换 ---
if [ "$DRY" = "1" ]; then
    log "dry-run: would switch all nodes 2.4G $cur_ch -> $best_ch (occupancy ${busy}% -> ${best_occ}%)"
    exit 0
fi

log "switching all nodes 2.4G -> channel $best_ch"
for p in $PEERS; do
    dbclient -y -i $KEY root@$p "uci set wireless.radio0.channel=$best_ch; uci commit wireless" >/dev/null 2>&1 \
        || { log "abort: peer $p uci push failed"; exit 1; }
done
for p in $PEERS; do
    dbclient -y -i $KEY root@$p "wifi up radio0" >/dev/null 2>&1 &
done
uci set wireless.radio0.channel=$best_ch
uci commit wireless
wifi up radio0
wait
echo "$now" > "$TS_STATE"
echo "$cur_ch" > "$PREV_STATE"
echo "$now" > "$PREV_STATE.ts"
log "done: all nodes now on channel $best_ch"
