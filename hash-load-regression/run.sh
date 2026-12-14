#!/usr/bin/env bash
# Repro: RDB load of small listpack hashes/zsets is slower on 9.2.2 than 9.1.0.
# Builds four Valkey revisions, writes each dataset to an RDB once (with
# 9.1.0, rdbcompression no), then loads the same file REPS times per
# revision/config and records the "DB loaded from disk" time.
set -euo pipefail
cd "$(dirname "$0")"
REPS=${REPS:-5}
HASH_N=${HASH_N:-2000000}
ZSET_N=${ZSET_N:-40000}
STR_N=${STR_N:-2000000}
JOBS=$(nproc)
BIN=$PWD/bin; SRC=$PWD/src; WORK=$PWD/work; RES=$PWD/results
mkdir -p "$BIN" "$SRC" "$WORK" "$RES"

# label=git-ref
REVS="9.1.0=9.1.0 pre-e4fdae4=8ee3fd704ce3d42854cae55005433ff711206015 e4fdae4=e4fdae45ab0d7f3867c55e44515762cf6f805d63 9.2.2=9.2.2"

for rv in $REVS; do
  label=${rv%%=*}; ref=${rv#*=}; d=$SRC/$label
  if [ ! -x "$BIN/$label/valkey-server" ]; then
    rm -rf "$d"; mkdir -p "$d"
    git -C "$d" init -q
    git -C "$d" remote add origin https://github.com/valkey-io/valkey.git
    git -C "$d" fetch -q --depth 1 origin "$ref"
    git -C "$d" checkout -q FETCH_HEAD
    make -C "$d" -j"$JOBS" OPTIMIZATION=-O2 >"$RES/build-$label.log" 2>&1 || { tail -50 "$RES/build-$label.log"; exit 1; }
    mkdir -p "$BIN/$label"; cp "$d/src/valkey-server" "$d/src/valkey-cli" "$BIN/$label/"
  fi
  echo "built $label ($ref): $("$BIN/$label/valkey-server" --version)"
done

CLI=$BIN/9.1.0/valkey-cli
PORT=7777

start() { # bin dir dbfile extra...
  local b=$1 dir=$2 db=$3; shift 3
  "$BIN/$b/valkey-server" --port $PORT --bind 127.0.0.1 --dir "$dir" --dbfilename "$db" \
     --save "" --appendonly no --logfile "$dir/server.log" --daemonize no "$@" &
  SPID=$!
  for _ in $(seq 1 6000); do
    r=$("$CLI" -p $PORT PING 2>/dev/null || true); [ "$r" = PONG ] && return 0; sleep 0.05
  done
  echo "server did not come up"; cat "$dir/server.log"; exit 1
}
stop() { "$CLI" -p $PORT SHUTDOWN NOSAVE >/dev/null 2>&1 || true; wait "$SPID" 2>/dev/null || true; }

echo "dataset,rev,config,rep,load_s,rdb_bytes" > "$RES/results.csv"
for ds in hash zset100 zset200 str; do
  case $ds in hash) n=$HASH_N; g="hash $n";; zset100) n=$ZSET_N; g="zset $n 100";; zset200) n=$ZSET_N; g="zset $n 200";; str) n=$STR_N; g="str $n";; esac
  dir=$WORK/$ds; mkdir -p "$dir"; rm -f "$dir"/*.rdb
  start 9.1.0 "$dir" gen.rdb --rdbcompression no
  python3 gen.py $g | "$CLI" -p $PORT --pipe | tail -1
  "$CLI" -p $PORT OBJECT ENCODING "$( "$CLI" -p $PORT RANDOMKEY )"
  "$CLI" -p $PORT SAVE >/dev/null; stop
  size=$(stat -c %s "$dir/gen.rdb"); echo "$ds: $n keys, rdb $size bytes"
  for rv in $REVS; do
    label=${rv%%=*}
    for cfg in default sanitize-yes; do
      extra=(); [ $cfg = sanitize-yes ] && extra=(--sanitize-dump-payload yes)
      for r in $(seq 1 "$REPS"); do
        : > "$dir/server.log"
        start "$label" "$dir" gen.rdb "${extra[@]}"
        t=$(grep -o 'DB loaded from disk: [0-9.]* seconds' "$dir/server.log" | grep -o '[0-9.]*' | head -1)
        san=$("$CLI" -p $PORT INFO stats | grep -o 'dump_payload_sanitizations:[0-9]*' || true)
        stop
        echo "$ds,$label,$cfg,$r,$t,$size" >> "$RES/results.csv"
        echo "$ds $label $cfg rep$r: ${t}s ($san)"
      done
    done
  done
done

# perf profile of one hash load per side (best effort).
if command -v perf >/dev/null 2>&1; then
  dir=$WORK/hash
  for label in 9.1.0 9.2.2; do
    : > "$dir/server.log"
    perf record -F 999 -g -o "$RES/perf-$label.data" -- "$BIN/$label/valkey-server" --port $PORT --bind 127.0.0.1 \
      --dir "$dir" --dbfilename gen.rdb --save "" --logfile "$dir/server.log" --daemonize no &
    PP=$!
    for _ in $(seq 1 6000); do r=$("$CLI" -p $PORT PING 2>/dev/null || true); [ "$r" = PONG ] && break; sleep 0.05; done
    "$CLI" -p $PORT SHUTDOWN NOSAVE >/dev/null 2>&1 || true; wait $PP || true
    perf report -i "$RES/perf-$label.data" --no-children --percent-limit 1 --stdio -g none 2>/dev/null | head -60 > "$RES/perf-$label.txt" || true
    perf report -i "$RES/perf-$label.data" --children --percent-limit 2 --stdio -g none 2>/dev/null | head -60 > "$RES/perf-children-$label.txt" || true
    echo "== perf $label (self)"; cat "$RES/perf-$label.txt"
  done
  rm -f "$RES"/perf-*.data
fi

python3 - "$RES/results.csv" <<'PY' | tee "$RES/summary.md"
import csv, sys, statistics as st, collections
rows = collections.defaultdict(list)
for r in csv.DictReader(open(sys.argv[1])):
    if r["load_s"]: rows[(r["dataset"], r["rev"], r["config"])].append(float(r["load_s"]))
print("| dataset | rev | sanitize-dump-payload | median load s | min | max |")
print("|---|---|---|---|---|---|")
for k, v in rows.items():
    print("| %s | %s | %s | %.3f | %.3f | %.3f |" % (k[0], k[1], k[2], st.median(v), min(v), max(v)))
PY
