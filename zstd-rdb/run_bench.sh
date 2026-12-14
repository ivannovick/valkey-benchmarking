#!/usr/bin/env bash
# RDB compression benchmark: Valkey 9.1 (no|yes) vs 9.2 (no|yes|lz4|zstd).
#
#   BIN=./bin REPS=3 DATASETS="flat hash ticks random" ./run_bench.sh
#
# Per dataset and version: load the dataset once into a "writer" server, then
# for each mode and rep: BGSAVE, record size / wall time / CPU, then start a
# separate "loader" server on that RDB twice: once after dropping the page
# cache (cold) and once without (warm).
#
# Output: $OUT/results.csv and $OUT/env.txt
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
BIN=${BIN:-$HERE/bin}
OUT=${OUT:-$HERE/results}
WORK=${WORK:-$HERE/work}
REPS=${REPS:-3}
DATASETS=${DATASETS:-"flat hash ticks random"}
COUNT=${COUNT:-}               # empty = generator default per dataset
V91=${V91:-9.1.0}
V92=${V92:-9.2.2}
FORKLESS=${FORKLESS:-0}        # 1 = add a 9.2 forkless-snapshot axis
PY=${PY:-python3}
WPORT=7777
LPORT=7778

declare -A MODES=(
    [$V91]="no yes"
    [$V92]="no yes lz4 zstd"
    [$V92-forkless]="yes lz4 zstd"
)
VERSIONS="$V91 $V92"
[ "$FORKLESS" = 1 ] && VERSIONS="$VERSIONS $V92-forkless"

mkdir -p "$OUT" "$WORK"
CSV=$OUT/results.csv
echo "version,mode,dataset,rep,status,keys,used_memory,bytes,save_sec,cpu_sec,load_cold_sec,load_warm_sec,save_type" >"$CSV"

log() { echo "[$(date +%H:%M:%S)] $*" >&2; }
now() { date +%s.%N; }

# ------------------------------------------------------------ environment --
CAN_DROP=0
if sync && sudo -n sh -c 'echo 3 > /proc/sys/vm/drop_caches' 2>/dev/null; then
    CAN_DROP=1
else
    log "WARNING: cannot drop page cache; load_cold_sec will be NA"
fi
{
    echo "date: $(date -u +%FT%TZ)"
    echo "host: $(uname -srm)"
    echo "cpu: $(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2- | sed 's/^ //') x $(nproc)"
    echo "mem: $(free -g | awk '/Mem:/{print $2}') GiB"
    echo "governor: $(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null || echo n/a)"
    echo "disk: $(df -h "$WORK" | tail -1)"
    echo "libzstd: $(pkg-config --modversion libzstd 2>/dev/null || echo n/a)"
    echo "python: $($PY --version 2>&1)"
    for v in $V91 $V92; do
        echo "$v: $("$BIN/$v/valkey-server" --version)"
    done
    lz4h=$(find "$HERE/src-valkey/$V92/deps" -name lz4.h 2>/dev/null | head -1)
    [ -n "$lz4h" ] && echo "lz4 (vendored): $(awk '/define LZ4_VERSION_(MAJOR|MINOR|RELEASE) /{printf "%s.", $3}' "$lz4h" | sed 's/\.$//')"
    echo "page cache drop: $CAN_DROP"
    echo "reps: $REPS"
} | tee "$OUT/env.txt" >&2

# ---------------------------------------------------------------- helpers --
binof() { echo "$BIN/${1%-forkless}"; }

server_args() {   # version dir logfile port
    local v=$1 dir=$2 logf=$3 port=$4
    local a=(--port "$port" --dir "$dir" --dbfilename dump.rdb --logfile "$logf"
             --save "" --appendonly no --rdbchecksum yes --rdb-key-save-delay 0
             --daemonize no --bind 127.0.0.1)
    case $v in
        "$V92") a+=(--forkless-policy require-fork) ;;     # pin the 9.1 save path
        *-forkless) a+=(--forkless-infrastructure-enabled yes --forkless-policy prefer-forkless) ;;
    esac
    printf '%s\n' "${a[@]}"
}

cli() { "$CLI" -p "$1" "${@:2}"; }

info_field() { cli "$1" INFO "$2" | tr -d '\r' | awk -F: -v k="$3" '$1==k{print $2}'; }

wait_pong() {
    local port=$1 i
    for i in $(seq 1 6000); do
        [ "$(cli "$port" PING 2>/dev/null)" = PONG ] && return 0
        sleep 0.05
    done
    return 1
}

start_server() {  # version dir logfile port -> sets SPID
    local v=$1 dir=$2 logf=$3 port=$4
    mapfile -t args < <(server_args "$v" "$dir" "$logf" "$port")
    "$(binof "$v")/valkey-server" "${args[@]}" &
    SPID=$!
}

stop_server() {   # port pid
    cli "$1" SHUTDOWN NOSAVE >/dev/null 2>&1 || true
    wait "$2" 2>/dev/null || true
}

total_cpu() {     # parent + reaped children, user + sys
    cli "$1" INFO cpu | tr -d '\r' | awk -F: '/^used_cpu_(sys|user)(_children)?:/{s+=$2} END{printf "%.6f", s}'
}

load_once() {     # version rdbdir -> prints seconds from "DB loaded from disk"
    local v=$1 dir=$2 logf=$2/load.log
    : >"$logf"
    start_server "$v" "$dir" "$logf" "$LPORT"
    local lpid=$SPID
    wait_pong "$LPORT" || { log "loader never answered"; stop_server "$LPORT" "$lpid"; echo NA; return; }
    cli "$LPORT" DBSIZE >"$dir/keys"
    stop_server "$LPORT" "$lpid"
    grep -o 'DB loaded from disk: [0-9.]*' "$logf" | awk '{print $NF}' | tail -1
}

# ------------------------------------------------------------------- main --
for ds in $DATASETS; do
    resp=$WORK/$ds.resp
    log "generating $ds ${COUNT:-default}"
    $PY "$HERE/gen_md.py" "$ds" $COUNT >"$resp"
    echo "dataset $ds: $(stat -c %s "$resp") bytes resp, sha256 $(sha256sum "$resp" | cut -c1-16)" | tee -a "$OUT/env.txt" >&2

    for v in $VERSIONS; do
        CLI=$(binof "$v")/valkey-cli
        wdir=$WORK/$v-$ds; ldir=$WORK/$v-$ds-load
        rm -rf "$wdir" "$ldir"; mkdir -p "$wdir" "$ldir"
        start_server "$v" "$wdir" "$wdir/server.log" "$WPORT"
        wpid=$SPID
        wait_pong "$WPORT"
        log "$v/$ds: loading"
        cli "$WPORT" --pipe <"$resp" >"$wdir/pipe.log"
        keys=$(cli "$WPORT" DBSIZE)
        mem=$(info_field "$WPORT" memory used_memory)
        log "$v/$ds: $keys keys, used_memory $mem"

        for mode in ${MODES[$v]}; do
            if ! out=$(cli "$WPORT" CONFIG SET rdbcompression "$mode" 2>&1) || [ "$out" != OK ]; then
                log "SKIP $v/$mode/$ds: CONFIG SET rdbcompression $mode -> $out"
                echo "$v,$mode,$ds,0,SKIPPED:${out//,/;},$keys,$mem,,,,,," >>"$CSV"
                continue
            fi
            for rep in $(seq 1 "$REPS"); do
                rm -f "$wdir/dump.rdb"
                cpu0=$(total_cpu "$WPORT"); t0=$(now)
                cli "$WPORT" BGSAVE >/dev/null
                while [ "$(info_field "$WPORT" persistence rdb_bgsave_in_progress)" != 0 ]; do sleep 0.01; done
                t1=$(now); cpu1=$(total_cpu "$WPORT")
                st=$(info_field "$WPORT" persistence rdb_last_bgsave_status)
                stype=$(info_field "$WPORT" persistence rdb_last_bgsave_type)
                [ "$st" = ok ] || { log "BGSAVE failed: $v/$mode/$ds"; tail "$wdir/server.log" >&2; exit 1; }
                bytes=$(stat -c %s "$wdir/dump.rdb")
                save=$(echo "$t1 - $t0" | bc -l); cpu=$(echo "$cpu1 - $cpu0" | bc -l)

                mv "$wdir/dump.rdb" "$ldir/dump.rdb"
                cold=NA
                if [ "$CAN_DROP" = 1 ]; then
                    sync; sudo -n sh -c 'echo 3 > /proc/sys/vm/drop_caches'
                    cold=$(load_once "$v" "$ldir")
                fi
                warm=$(load_once "$v" "$ldir")
                if [ "$(cat "$ldir/keys")" != "$keys" ]; then
                    log "FATAL: $v/$mode/$ds loaded $(cat "$ldir/keys") keys, expected $keys"; exit 1
                fi
                printf '%s,%s,%s,%d,ok,%s,%s,%s,%.3f,%.3f,%s,%s,%s\n' "$v" "$mode" "$ds" "$rep" \
                    "$keys" "$mem" "$bytes" "$save" "$cpu" "$cold" "$warm" "${stype:-fork}" | tee -a "$CSV" >&2
            done
        done
        stop_server "$WPORT" "$wpid"
        rm -rf "$wdir/dump.rdb" "$ldir"
    done
    rm -f "$resp"
done
log "done: $CSV"
