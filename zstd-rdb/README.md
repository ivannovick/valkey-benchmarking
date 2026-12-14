# Valkey RDB compression benchmark: 9.1 vs 9.2 (LZF, LZ4, zstd)

Valkey 9.2 lets `rdbcompression` take `lz4` and `zstd` for whole-stream
compression of RDB files (valkey-io/valkey#3531, #3798), alongside the legacy
per-string LZF (`yes`) and `no`. This benchmark measures what each costs and
saves on market-data-shaped datasets.

## Matrix

| Version | `rdbcompression` modes | Notes |
|---|---|---|
| 9.1.0 | `no`, `yes` | control |
| 9.2.2 | `no`, `yes`, `lz4`, `zstd` | built with `BUILD_ZSTD=yes`, `forkless-policy require-fork` |
| 9.2.2-forkless | `yes`, `lz4`, `zstd` | optional second axis: `forkless-infrastructure-enabled yes`, `forkless-policy prefer-forkless` |

9.1 `no`/`yes` against 9.2 `no`/`yes` is the control: if sizes differ by more
than 0.5% the summariser exits non-zero and flags it.

## Datasets (`gen_md.py`, seed 42)

Real US tickers (`data/tickers.txt`, a snapshot of the nasdaqtrader.com
symbol directory) plus synthetic quotes: lognormal prices clustered under
$100, penny ticks, mostly one-tick spreads, round lots, monotonic ms timestamps.

| Dataset | Key → value | Why |
|---|---|---|
| `flat` | `q:<inst>` → `"22.81\|22.82\|100\|500\|1765463309123"` | many small strings: LZF's worst case |
| `hash` | `quote:<inst>` → HSET bid ask bidsz asksz ts | small listpack hashes: one blob per key, LZF partly effective |
| `ticks` | `ticks:<sym>` → ZSET of 200 ticks (score=ts, member=`px\|sz\|seq`) | large aggregates (skiplist encoding) |
| `random` | `rnd:<n>` → 64 random bytes | incompressible floor |

`flat` and `hash` use the same instrument universe: ~160k symbol × venue
equity quotes, then OCC option contracts (`AAPL  251219C00190000`) off the same
roots, up to 2M keys by default.

## Metrics per cell (median of reps)

- **bytes**: size of `dump.rdb`
- **save_sec**: wall time from `BGSAVE` to `rdb_bgsave_in_progress:0`
- **cpu_sec**: delta of `used_cpu_{user,sys}` + `used_cpu_{user,sys}_children`
- **load_cold_sec**: `DB loaded from disk` after `echo 3 > /proc/sys/vm/drop_caches`
- **load_warm_sec**: same, page cache warm

A loader server is started on every saved RDB and its `DBSIZE` must match the
writer's key count, or the run aborts.

## Run it

GitHub Actions: **Actions → zstd-rdb benchmark → Run workflow**.

Locally (Linux, needs `build-essential pkg-config libzstd-dev bc python3`, and
passwordless sudo for the cold-cache drop):

```sh
cd zstd-rdb
bash build.sh
REPS=3 FORKLESS=1 bash run_bench.sh
python3 summarize.py results/results.csv
```

## Downgrade note

An AOF base or RDB written with `lz4` or `zstd` can only be read by a Valkey
that supports streaming-compressed RDB files. Before downgrading, set
`rdbcompression` back to `yes` (or `no`) and run `BGREWRITEAOF` / `BGSAVE`.
