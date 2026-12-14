#!/usr/bin/env bash
# Build the two Valkey binaries the benchmark compares.
#   9.1.0  plain build (rdbcompression: no | yes)
#   9.2.2  BUILD_ZSTD=yes (rdbcompression: no | yes | lzf | lz4 | zstd)
# Needs: build-essential, pkg-config, libzstd-dev (static libzstd.a, >= 1.4.7).
set -euo pipefail

V91=${V91:-9.1.0}
V92=${V92:-9.2.2}
OUT=${OUT:-$PWD/bin}
SRC=${SRC:-$PWD/src-valkey}
JOBS=${JOBS:-$(nproc)}

mkdir -p "$OUT" "$SRC"

build() {
    local tag=$1; shift
    local dir="$SRC/$tag"
    if [ ! -d "$dir" ]; then
        git clone --quiet --depth 1 --branch "$tag" https://github.com/valkey-io/valkey.git "$dir"
    fi
    make -C "$dir" -j"$JOBS" "$@" >"$OUT/build-$tag.log" 2>&1 || { tail -50 "$OUT/build-$tag.log"; exit 1; }
    mkdir -p "$OUT/$tag"
    cp "$dir/src/valkey-server" "$dir/src/valkey-cli" "$OUT/$tag/"
    echo "built $tag: $("$OUT/$tag/valkey-server" --version)"
}

echo "libzstd: $(pkg-config --modversion libzstd)"
build "$V91"
build "$V92" BUILD_ZSTD=yes

# Guard: the 9.2 binary must actually support zstd, or every zstd cell is fake.
"$OUT/$V92/valkey-server" --port 0 --rdbcompression zstd --daemonize no --save "" \
    --logfile "$OUT/zstd-check.log" &
pid=$!
sleep 1
if ! kill -0 "$pid" 2>/dev/null; then
    cat "$OUT/zstd-check.log"
    echo "FATAL: $V92 binary refuses rdbcompression zstd" >&2
    exit 1
fi
kill "$pid"; wait "$pid" 2>/dev/null || true
echo "zstd check: OK"
