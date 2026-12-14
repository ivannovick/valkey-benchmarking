#!/usr/bin/env python3
"""Market-data-shaped dataset generator for the Valkey RDB compression benchmark.

Emits RESP (valkey-cli --pipe wire protocol) on stdout.

    gen_md.py {flat|hash|ticks|random} [count] | valkey-cli -p 7777 --pipe
    gen_md.py --refresh-tickers      # rebuild data/tickers.txt from nasdaqtrader.com

Real US ticker symbols (Nasdaq Trader symbol directory snapshot in
data/tickers.txt), synthetic quotes. Seed is fixed at 42: the same Python
version + same tickers.txt always produces byte-identical output.

Instrument universe (used by flat and hash, truncated to `count`):
  1. every listed symbol x 12 venues          (~160k equity quotes)
  2. OCC option contracts off the same roots  (until `count` is reached)

Schemas:
  flat    q:<inst>      -> "bid|ask|bidsz|asksz|ts"            (string)
  hash    quote:<inst>  -> HSET bid ask bidsz asksz ts          (listpack hash)
  ticks   ticks:<sym>   -> ZADD score=ts member="px|sz|seq"     (200 ticks/symbol)
  random  rnd:<n>       -> 64 random bytes                      (incompressible floor)

Realism rules: lognormal prices clustered under $100, penny ticks, bid/ask
mostly one tick apart, round-lot sizes, monotonic millisecond timestamps
inside one snapshot window (shared leading digits).
"""

import math
import os
import random
import sys

SEED = 42
HERE = os.path.dirname(os.path.abspath(__file__))
TICKERS = os.path.join(HERE, "data", "tickers.txt")

# Venue codes (subset of CTA/UTP participant IDs) for symbol x venue quotes.
VENUES = ["Q", "N", "P", "Z", "K", "J", "Y", "V", "X", "B", "C", "H"]
# Snapshot window start: 2025-12-11 14:28:29.123 UTC, in ms.
TS0 = 1765463309123
OPTION_EXPIRIES = ["251219", "260116", "260220", "260320", "260417",
                   "260515", "260618", "261218"]
TICKS_PER_SYMBOL = 200
RANDOM_VALUE_BYTES = 64


# ----------------------------------------------------------------- tickers --

def refresh_tickers():
    import urllib.request
    base = "https://www.nasdaqtrader.com/dynamic/SymDir/"
    rows = {}
    for name, sym_col, exch_col, etf_col, test_col in (
            ("nasdaqlisted.txt", 0, None, 6, 3),
            ("otherlisted.txt", 0, 2, 4, 6)):
        req = urllib.request.Request(base + name,
                                     headers={"User-Agent": "valkey-benchmark/1.0"})
        text = urllib.request.urlopen(req, timeout=60).read().decode("ascii", "replace")
        for line in text.splitlines()[1:]:          # skip header
            if line.startswith("File Creation Time"):  # trailer
                continue
            f = line.split("|")
            if f[test_col] == "Y":
                continue
            exch = "Q" if exch_col is None else f[exch_col]
            rows[f[sym_col]] = (exch, f[etf_col])
    os.makedirs(os.path.dirname(TICKERS), exist_ok=True)
    with open(TICKERS, "w", newline="\n") as out:
        out.write("# symbol|listing_exchange|etf  (from nasdaqtrader.com SymDir)\n")
        for sym in sorted(rows):
            out.write("%s|%s|%s\n" % (sym, rows[sym][0], rows[sym][1]))
    print("wrote %d symbols to %s" % (len(rows), TICKERS), file=sys.stderr)


def load_tickers():
    syms = []
    with open(TICKERS) as f:
        for line in f:
            if line.startswith("#") or not line.strip():
                continue
            syms.append(line.split("|")[0])
    return syms


# ------------------------------------------------------------------ output --

class Resp:
    def __init__(self, stream):
        self.out = stream
        self.buf = []
        self.size = 0

    def cmd(self, *args):
        parts = [b"*%d\r\n" % len(args)]
        for a in args:
            if not isinstance(a, bytes):
                a = str(a).encode()
            parts.append(b"$%d\r\n" % len(a))
            parts.append(a)
            parts.append(b"\r\n")
        chunk = b"".join(parts)
        self.buf.append(chunk)
        self.size += len(chunk)
        if self.size > 1 << 20:
            self.flush()

    def flush(self):
        self.out.write(b"".join(self.buf))
        self.buf, self.size = [], 0


# ------------------------------------------------------------------ prices --

def base_price(rng):
    # Lognormal centred near $27; ~70% of symbols under $100, long right tail.
    p = math.exp(rng.gauss(3.3, 1.2))
    return min(max(p, 0.50), 4000.0)


def lot(rng):
    return 100 * rng.choice((1, 1, 1, 2, 2, 3, 5, 5, 10, 20))


def fmt_px(cents):
    return "%d.%02d" % divmod(cents, 100)


def quote(rng, mid_cents, ts):
    """One L1 quote around a mid price. Returns (bid, ask, bidsz, asksz, ts)."""
    bid = max(1, mid_cents + rng.choice((-2, -1, -1, 0, 0, 0, 1, 1, 2)))
    r = rng.random()
    spread = 1 if r < 0.70 else (2 if r < 0.90 else rng.randint(3, 10))
    return fmt_px(bid), fmt_px(bid + spread), lot(rng), lot(rng), ts


def occ_symbol(root, expiry, cp, strike_cents):
    # OCC: root padded to 6, YYMMDD, C/P, strike * 1000 in 8 digits.
    return "%-6s%s%s%08d" % (root[:6], expiry, cp, strike_cents * 10)


def strike_step(px_cents):
    if px_cents < 2500:
        return 50
    if px_cents < 20000:
        return 100 if px_cents < 10000 else 250
    return 500


def option_mid(rng, under_cents, strike_cents, cp, exp_idx):
    intrinsic = max(0, (under_cents - strike_cents) if cp == "C" else (strike_cents - under_cents))
    time_value = under_cents * 0.02 * math.sqrt(exp_idx + 1) * math.exp(
        -abs(under_cents - strike_cents) / max(under_cents * 0.15, 1))
    mid = int(intrinsic + time_value * rng.uniform(0.8, 1.2))
    if mid >= 300:          # nickel increments above $3
        mid -= mid % 5
    return max(mid, 1)


# ---------------------------------------------------------------- universe --

def instruments(rng, syms):
    """Yield (instrument_name, mid_cents) for the full equity+options universe."""
    mids = {s: int(round(base_price(rng) * 100)) for s in syms}
    for s in syms:
        for v in VENUES:
            yield "%s:%s" % (s, v), mids[s]
    roots = list(syms)
    rng.shuffle(roots)
    for root in roots:
        u = mids[root]
        step = strike_step(u)
        atm = u - (u % step)
        for ei, exp in enumerate(OPTION_EXPIRIES):
            for k in range(-10, 10):
                strike = atm + k * step
                if strike <= 0:
                    continue
                for cp in ("C", "P"):
                    yield occ_symbol(root, exp, cp, strike), option_mid(rng, u, strike, cp, ei)


def gen_quotes(resp, syms, count, as_hash):
    rng = random.Random(SEED)
    qrng = random.Random(SEED + 1)
    ts = TS0
    n = 0
    for inst, mid in instruments(rng, syms):
        if n >= count:
            break
        ts += qrng.randint(0, 3)        # monotonic, ~1 snapshot window
        bid, ask, bsz, asz, t = quote(qrng, mid, ts)
        if as_hash:
            resp.cmd("HSET", "quote:" + inst, "bid", bid, "ask", ask,
                     "bidsz", bsz, "asksz", asz, "ts", t)
        else:
            resp.cmd("SET", "q:" + inst, "%s|%s|%d|%d|%d" % (bid, ask, bsz, asz, t))
        n += 1


def gen_ticks(resp, syms, count):
    rng = random.Random(SEED)
    for s in syms[:count]:
        px = int(round(base_price(rng) * 100))
        ts = TS0 - rng.randint(0, 60000)
        args = ["ZADD", "ticks:" + s]
        for seq in range(TICKS_PER_SYMBOL):
            ts += rng.randint(1, 500)
            px = max(1, px + rng.choice((-2, -1, -1, 0, 0, 0, 0, 1, 1, 2)))
            args.append(ts)
            args.append("%s|%d|%d" % (fmt_px(px), lot(rng), seq))
        resp.cmd(*args)


def gen_random(resp, count):
    rng = random.Random(SEED)
    for i in range(count):
        resp.cmd("SET", "rnd:%d" % i, rng.randbytes(RANDOM_VALUE_BYTES))


DEFAULT_COUNT = {"flat": 2_000_000, "hash": 2_000_000, "ticks": 0, "random": 2_000_000}


def main(argv):
    if len(argv) >= 2 and argv[1] == "--refresh-tickers":
        refresh_tickers()
        return 0
    if len(argv) < 2 or argv[1] not in DEFAULT_COUNT:
        print(__doc__, file=sys.stderr)
        return 2
    schema = argv[1]
    count = int(argv[2]) if len(argv) > 2 else DEFAULT_COUNT[schema]
    syms = load_tickers()
    if schema == "ticks" and count == 0:
        count = len(syms)
    resp = Resp(sys.stdout.buffer)
    if schema == "flat":
        gen_quotes(resp, syms, count, as_hash=False)
    elif schema == "hash":
        gen_quotes(resp, syms, count, as_hash=True)
    elif schema == "ticks":
        gen_ticks(resp, syms, count)
    else:
        gen_random(resp, count)
    resp.flush()
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
