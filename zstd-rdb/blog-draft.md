+++
title = "zstd RDB compression in Valkey 9.2: 78% smaller snapshots, and less CPU than the default"
date = 2026-12-XX
description = "We benchmarked Valkey 9.2's new whole-stream lz4 and zstd RDB compression against the per-string LZF that 9.1 offered, on market-data-shaped datasets."
authors = ["TBD"]
+++

Valkey 9.2 adds two new values for `rdbcompression`. In 9.1 the setting
accepts `yes` (compress each string in the snapshot individually with LZF) or
`no`. In 9.2 it also accepts `lz4` and `zstd`, which compress the whole RDB
stream at once
([#3531](https://github.com/valkey-io/valkey/pull/3531),
[#3798](https://github.com/valkey-io/valkey/pull/3798)).

## Why this matters

An RDB file is Valkey's snapshot of everything in memory, and it gets moved
around a lot:

- **Restarts and recovery:** Valkey reloads the RDB to rebuild its dataset.
- **Backups:** RDB files are copied to object storage and kept for disaster
  recovery.
- **Replication:** when a replica joins or falls too far behind, the primary
  sends it a full RDB snapshot over the network.
- **Cross-region copies:** snapshots shipped to another region for disaster
  recovery, where cloud providers bill data transfer per gigabyte.

Every byte in the snapshot is written to disk, stored, and often sent across
a network, so a smaller file directly lowers storage and transfer costs. The
cost of compression is CPU time while the snapshot is written.

Until 9.2, the only option was per-string LZF, which is on by default. This
post measures the compression ratio, CPU cost and load time of the new `lz4`
and `zstd` modes, against the LZF default that most deployments run today.

We used market data (stock quotes and trade histories) because it is a common
Valkey workload in trading and risk systems, and because it is made of
millions of short values, the case where per-string and whole-stream
compression should differ the most.

## Key findings

In plain terms, here is what we found when Valkey saved a snapshot of
2 million stock quotes:

- **zstd shrank the snapshot to about a third of its size.** The
  uncompressed file was 113 MB. With zstd it was 36 MB; with lz4, 62 MB.
- **The default setting did almost nothing for this data.** With the default
  (`rdbcompression yes`), the file was still 113 MB. The default compresses
  each value separately, and a single stock quote is too short to compress,
  so Valkey tries, fails, and stores it as is.
- **That failed attempt isn't free.** Saving with the default took about four
  times as much processor (CPU) time as saving with no compression at all:
  2.3 seconds instead of 0.6.
- **zstd was both smaller and cheaper than the default.** It used about half
  the processor time of the default (1.2 seconds) and produced a file a third
  the size. zstd compresses the whole file at once, so it can find the
  patterns that repeat across millions of quotes: the same ticker symbols,
  similar prices, timestamps that start with the same digits.
- **Restarting from a compressed file was not slower.** Valkey has to unpack
  the file when it starts, but it also has less to read, and in our tests the
  two balanced out or favoured compression slightly.
- **Data that is already random barely compresses.** For random bytes (like
  encrypted or already-compressed values), zstd saved only 8%.

The other two datasets (quotes stored as hashes, and trade histories) showed
the same pattern, with zstd files 66–78% smaller than uncompressed.

**Bottom line:** if your Valkey data is made of many small values, switching
from the default `rdbcompression yes` to `zstd` gives you snapshots 3–4.5×
smaller and uses less processor time to write them. `lz4` compresses less
but works in every Valkey 9.2 build and gives the fastest restarts. zstd
needs a Valkey build compiled with zstd support (see
[Turning it on](#turning-it-on)), and files written with `lz4` or `zstd`
cannot be read by Valkey 9.1 (see [Before you downgrade](#before-you-downgrade)).

The rest of this post covers how we tested, the full results for each
dataset, and how to reproduce them.

## What we varied

Exactly one Valkey setting changed between test cases: `rdbcompression`.
We ran each value on the version that offers it:

| Test case | Version | Setting | What it does |
|---|---|---|---|
| `no` | 9.1.0 and 9.2.2 | `rdbcompression no` | No compression |
| `yes` | 9.1.0 and 9.2.2 | `rdbcompression yes` | Per-string LZF on strings longer than 20 bytes (the default in both versions) |
| `lz4` | 9.2.2 only | `rdbcompression lz4` | **New in 9.2:** whole-stream LZ4 |
| `zstd` | 9.2.2 only | `rdbcompression zstd` | **New in 9.2:** whole-stream Zstandard (needs a `BUILD_ZSTD=yes` build) |

All other settings were the same in every run; they are listed in the
[appendix](#appendix-settings-held-constant).

## Why market data

Legacy RDB compression works one string at a time and skips anything of 20
bytes or less. A quote is a pile of short values: a bid of `22.81`, a size of
`500`, a timestamp. Each one alone is too small or too random to compress.
Across millions of keys, though, the data is extremely repetitive: the same
ticker roots, prices clustered in the same ranges, timestamps that share their
leading digits. Only a compressor that sees the whole stream can exploit that.

That makes market data close to a best case for whole-stream compression and
a worst case for LZF. It is also a real Valkey workload: quote caches, last-value
caches and tick stores in trading and risk systems.

## The datasets

### A 30-second primer on market data

- A **quote** is the current best price to buy or sell something. It has a
  **bid** (the highest price someone will pay), an **ask** (the lowest price
  someone will sell at), how many shares are available at each (**bid size**,
  **ask size**), and a **timestamp**. Quotes change constantly; a system
  typically keeps only the latest one per instrument.
- A **tick** is one event in the history, such as a trade at a price and size
  at a moment in time. A **tick history** is the list of recent ticks for a
  symbol, in time order.
- An **instrument** is anything that gets quoted. Here that is a stock on a
  particular exchange (Apple trades on Nasdaq, NYSE Arca and others, each with
  its own quote), or a listed option contract.

Trading and risk systems use Valkey for exactly this: a cache of the latest
quote for every instrument, and short tick histories for charts and analytics.

### The four datasets

The first two hold **the same 2 million quotes**, stored two different ways.
That lets us see how the *shape* of the data in Valkey affects compression,
not just its content.

**1. Flat quotes: one string per quote.** The whole quote is packed into a
single text value, fields separated by `|`:

```
SET q:AAPL:Q "187.42|187.43|300|500|1765463309123"
          #   bid    ask    bid ask  timestamp (ms)
          #                 size size
```

This is the simplest way to cache a quote: one key, one small string (about
32 bytes). Two million of them is two million small strings.

**2. Quote hashes: one hash per quote, one field per value.** The same quote
stored as a Valkey hash, so each field can be read or updated on its own:

```
HSET quote:AAPL:Q bid 187.42 ask 187.43 bidsz 300 asksz 500 ts 1765463309123
```

Valkey stores a small hash like this as a single compact block (a "listpack"),
and whole numbers such as sizes and timestamps as binary integers rather than
text.

**3. Ticks: a time-ordered history per symbol.** For each of 13,292 symbols, a
sorted set holding its last 200 ticks. The score is the timestamp, so ticks
come back in time order, and each member is `price|size|sequence`:

```
ZADD ticks:AAPL 1765463291225 "187.42|100|0" 1765463291603 "187.41|1000|1" ...
```

That's fewer keys (13,292), but each one is big: 200 entries, 2.66 million
in total.

**4. Random: the control.** 2 million keys of 64 random bytes each. Random data
can't be compressed, so this shows the floor: what compression costs when
there's nothing to gain.

### Where the data comes from

The symbols are real: 13,292 US tickers from the Nasdaq Trader symbol
directory. Each stock is quoted on 12 exchanges (about 160,000 quotes), and
the rest of the 2 million are option contracts written on the same stocks,
named in the standard OCC format (`AAPL  251219C00190000` = an AAPL call at
$190 expiring 19 Dec 2025).

The prices are **synthetic**, from a
[generator](https://github.com/ivannovick/valkey-benchmarking/tree/main/zstd-rdb)
with a fixed seed, so anyone can recreate the data byte for byte. It's built to
look like real quotes: most prices under $100, moving in pennies, bid and ask
usually one cent apart, share sizes in round lots of 100, timestamps a few
milliseconds apart. Fully random prices would make compression look worse than
it really is; repeating the same values would make it look better. (The
AAPL prices in the examples above are illustrative.)

## Results

### Summary

Medians of 5 runs, 2 million keys per dataset (13,292 for tick history):

| | Flat quotes | Quote hashes | Tick history | Random bytes |
|---|---:|---:|---:|---:|
| File size, `zstd` vs `no` | **−69%** | **−78%** | **−66%** | −8% |
| File size, `lz4` vs `no` | −45% | −65% | −46% | −3% |
| File size, `yes` (LZF default) vs `no` | 0% | −0.4% | 0% | 0% |
| Save CPU, `yes` → `zstd` | 2.34 → 1.19 s | 2.77 → 1.28 s | 0.28 → 0.55 s | 1.99 → 1.77 s |

### Full results per dataset

Medians of 5 runs on Valkey 9.2.2. `no` and `yes` behave identically in 9.1.0:
we ran both versions as a control, and the file sizes matched to the byte.
The CPU column is what the save actually cost, measured from the forked child
process that does the work.

#### Flat quotes (2M string keys)

| `rdbcompression` | RDB size | vs `no` | Save CPU (s) | Load (s) |
|---|---:|---:|---:|---:|
| `no` | 113.0 MB | — | 0.55 | 0.84 |
| `yes` (LZF, default) | 113.0 MB | 0% | **2.34** | 0.83 |
| `lz4` *(new)* | 61.6 MB | −45% | 1.44 | **0.67** |
| `zstd` *(new)* | **35.6 MB** | **−69%** | 1.19 | 0.80 |

#### Quote hashes (2M hashes, 5 fields each)

| `rdbcompression` | RDB size | vs `no` | Save CPU (s) | Load (s) |
|---|---:|---:|---:|---:|
| `no` | 183.3 MB | — | 0.74 | 1.62 |
| `yes` (LZF, default) | 182.6 MB | −0.4% | **2.77** | 1.62 |
| `lz4` *(new)* | 63.5 MB | −65% | 1.82 | **1.34** |
| `zstd` *(new)* | **40.2 MB** | **−78%** | 1.28 | 1.47 |

#### Tick history (13k sorted sets × 200 ticks)

| `rdbcompression` | RDB size | vs `no` | Save CPU (s) | Load (s) |
|---|---:|---:|---:|---:|
| `no` | 57.6 MB | — | 0.28 | 0.60 |
| `yes` (LZF, default) | 57.6 MB | 0% | 0.28 | 0.60 |
| `lz4` *(new)* | 31.4 MB | −46% | 0.69 | **0.52** |
| `zstd` *(new)* | **19.7 MB** | **−66%** | 0.55 | 0.55 |

#### Random bytes (incompressible control)

| `rdbcompression` | RDB size | vs `no` | Save CPU (s) | Load (s) |
|---|---:|---:|---:|---:|
| `no` | 156.9 MB | — | 0.76 | 0.88 |
| `yes` (LZF, default) | 156.9 MB | 0% | 1.99 | 0.88 |
| `lz4` *(new)* | 151.7 MB | −3% | **1.43** | **0.71** |
| `zstd` *(new)* | **144.5 MB** | **−8%** | 1.77 | **0.71** |

Run-to-run spread was small: every metric stayed within about 10% of its
median, and none of the comparisons above overlap.

## What the numbers say

**The default is the worst option on this data.** `rdbcompression yes` roughly
quadrupled save CPU on flat quotes and hashes and saved nothing. The values are
just over LZF's 20-byte threshold, so it attempts every one and almost always
gives up. The tick sorted sets show the other side: their members are under 20
bytes, so LZF skips them entirely and costs nothing, and also saves nothing.
Either way, per-string compression can't see the redundancy *between* keys,
and on small-value workloads that is where all of it is.

**zstd is the best trade here.** It produced files 3–4.5× smaller than the
default while using about half its CPU on flat and hash data. Only where LZF
does nothing at all (ticks) does zstd add CPU over the default: about 0.27 s
per 58 MB of snapshot.

**zstd beat lz4 on both size and CPU on compressible data.** That surprised
us: the conventional wisdom, and the PR author's own testing, is that lz4 saves
faster. On market data, zstd's much smaller output seems to more than pay for
its extra work. On random data the expected order returns and lz4 is cheaper.
We didn't investigate how much of this is the algorithms and how much is how
9.2 feeds the stream to each codec.

**Loading got faster, not slower.** Decompression cost no
measurable load time. zstd files loaded 5–19% faster than uncompressed ones, and
lz4 files 13–20% faster.

**A note on "faster to load from disk".** We measured every load twice: once
after dropping the OS page cache and once warm. On our test machine the two
were identical, so at these file sizes loading was limited by CPU (rebuilding
keys in memory), not by the disk. The claim that smaller files load faster
from slow storage is plausible, but this benchmark doesn't test it. Where it
should matter most: datasets in the hundreds of GB, throughput-capped cloud
volumes, and restores that first download a backup from object storage.

## What this means for cross-region costs

The best argument for zstd is network rather than disk. Every time a replica
needs a full sync, or a snapshot is shipped to another region for disaster
recovery, the RDB crosses the wire, and cloud providers bill inter-region
transfer per gigabyte. At the ratios above, a quote cache that ships a 100 GB
snapshot with today's default would ship roughly 22–31 GB with zstd. This
benchmark measured files on disk, not replication traffic; 9.2's separate
`repl-compression` setting covers the replication stream itself.

## Turning it on

```
rdbcompression zstd     # or lz4
```

It's a runtime setting (`CONFIG SET rdbcompression zstd`) and applies from the
next save.

- **lz4** is built into every Valkey 9.2 binary (it's vendored under `deps/`).
- **zstd** is a build-time option: Valkey must be compiled with
  `BUILD_ZSTD=yes` against a static libzstd 1.4.7 or newer. To check your
  build, run `CONFIG SET rdbcompression zstd`: a build without it returns
  "Zstandard compression is not available in this build" instead of `OK`.
- There is no compression-level setting; 9.2 uses each codec's default
  (level 3 for zstd).

### Before you downgrade

RDB files and AOF base files written with `lz4` or `zstd` can only be read by
a Valkey version that supports streaming-compressed RDB files. Before rolling
back to 9.1 or earlier, switch `rdbcompression` back to `yes` or `no` and run
`BGSAVE` (and `BGREWRITEAOF` if you use AOF), so that the files on disk are
in a format the older version understands.

## Methodology and reproducing it

- Valkey 9.1.0 and 9.2.2 built from source; 9.2.2 with `BUILD_ZSTD=yes`
  (libzstd 1.5.5, vendored lz4 1.10.0).
- GitHub Actions `ubuntu-24.04` runner: 4 vCPU Intel Xeon 6975P-C, 15 GiB RAM.
  A shared cloud VM, not dedicated hardware: absolute times on your hardware
  will differ, and file sizes won't.
- Fixed settings: see the [appendix](#appendix-settings-held-constant).
- Each cell: `BGSAVE`, wall time until `rdb_bgsave_in_progress:0`, CPU from
  `used_cpu_*` plus `used_cpu_*_children`. Each file is then loaded by a fresh
  server (cold and warm), the time read from the `DB loaded from disk` log line,
  and the key count checked against the original.
- 5 repetitions per cell, median reported.

Everything is in
[ivannovick/valkey-benchmarking](https://github.com/ivannovick/valkey-benchmarking/tree/main/zstd-rdb):
fork it, click **Run workflow**, and you get the same datasets and the same
matrix on your own GitHub Actions minutes, or run the scripts on your own
hardware. We'd especially like to see results from bigger datasets and slower
storage.

## Caveats

- The quotes are synthetic. They were built to look like real quotes, but real
  feeds may compress somewhat better or worse.
- We tested small-value workloads. Data with long, repetitive strings (JSON
  documents, for example) is where per-string LZF does work, and the gap to
  zstd will be smaller there.
- This is RDB files only. Replication-stream compression is a separate feature.

## Appendix: settings held constant

Everything other than `rdbcompression` was identical in every run:

```
save ""                         # no automatic saves; we trigger BGSAVE ourselves
appendonly no                   # RDB only, no AOF
rdbchecksum yes                 # checksum on (the default)
rdb-key-save-delay 0            # no artificial save delay (the default)
forkless-policy require-fork    # 9.2.2 only; its default, pinned so both versions save the same way
```

All other settings were left at their defaults, including the
`hash-max-listpack-*` and `zset-max-listpack-*` encoding thresholds. The 9.1
runs are a control: if `no` and `yes` produced different files on 9.1 and 9.2,
something other than compression would have changed. They matched to the byte.
