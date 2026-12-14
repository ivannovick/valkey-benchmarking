#!/usr/bin/env python3
"""RESP generator for the RDB-load regression repro.
  gen.py hash N   -> N keys, HSET with 5 short fields (listpack hash)
  gen.py zset N M -> N keys, ZADD with M members (M<=128: listpack zset)
  gen.py str  N   -> N keys, SET with ~40-byte value (control)
"""
import random, sys
kind, n = sys.argv[1], int(sys.argv[2])
m = int(sys.argv[3]) if len(sys.argv) > 3 else 200
rng = random.Random(42)
out = sys.stdout.buffer
def cmd(*a):
    p = [b"*%d\r\n" % len(a)]
    for x in a:
        x = x if isinstance(x, bytes) else str(x).encode()
        p += [b"$%d\r\n" % len(x), x, b"\r\n"]
    return b"".join(p)
buf = []
ts = 1765463309123
for i in range(n):
    ts += rng.randint(0, 3)
    bid = rng.randint(100, 10000)
    if kind == "hash":
        buf.append(cmd("HSET", "quote:%d" % i, "bid", "%d.%02d" % divmod(bid, 100),
                       "ask", "%d.%02d" % divmod(bid + 1, 100), "bidsz", 100 * rng.randint(1, 20),
                       "asksz", 100 * rng.randint(1, 20), "ts", ts))
    elif kind == "zset":
        args = ["ZADD", "ticks:%d" % i]
        for j in range(m):
            args += [ts + j, "%d.%02d|%d|%d" % (bid // 100, bid % 100, 100 * rng.randint(1, 9), j)]
        buf.append(cmd(*args))
    else:
        buf.append(cmd("SET", "q:%d" % i, "%d.%02d|%d.%02d|%d|%d|%d" % (bid // 100, bid % 100, bid // 100, bid % 100 + 1, 100, 200, ts)))
    if len(buf) >= 10000:
        out.write(b"".join(buf)); buf = []
out.write(b"".join(buf))
