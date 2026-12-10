#!/usr/bin/env python3
"""
mac_model.py -- Python models of the MAC receiver.

Two models live here:

1. reference_rx(): the *spec*. Works one byte at a time on the stream coming
   from the PHY and says which frames should come out and whether each one
   is good or bad. It knows nothing about clock cycles or bus widths.

2. RxModel: a *register-level* copy of rtl/mac_rx.sv. Every register in the
   RTL has a field with the same name here, and step() does exactly what one
   clock edge does in the hardware: compute every next value from the current
   values, then update them all at once. If this model matches the reference
   on thousands of frames, the architecture is right; the SystemVerilog is a
   line-by-line translation of it.

The stimulus generator (make_stream) is also here so the SystemVerilog
testbench and this model use the exact same test frames.
"""
import random
import zlib

from crc_gen import build_matrices, raw_crc

SFD, PRE = 0xD5, 0x55
IDLE, PREAMBLE, FRAME, DROP = 0, 1, 2, 3
RESIDUE = 0xDEBB20E3
INIT = 0xFFFFFFFF

_MATS = {}


def mats(k):
    if k not in _MATS:
        _MATS[k] = build_matrices(k)
    return _MATS[k]


def crc_a(c, k):
    A, _ = mats(k)
    return sum((bin(c & A[i]).count("1") & 1) << i for i in range(32))


def crc_b(d, k):
    _, B = mats(k)
    return sum((bin(d & B[i]).count("1") & 1) << i for i in range(32))


# --------------------------------------------------------------------------
# Reference model (the spec)
# --------------------------------------------------------------------------
def reference_rx(byte_stream, minlen=64, maxlen=1518):
    """byte_stream: list of (dv, byte). Returns list of dicts, one per frame."""
    frames, st, cur = [], IDLE, None

    def close():
        if cur:  # a frame with zero bytes produces nothing
            frames.append(verdict(bytes(cur), minlen, maxlen))

    for dv, b in byte_stream:
        if not dv:
            if st == FRAME:
                close()
            st, cur = IDLE, None
        elif st == FRAME:
            cur.append(b)
        elif st != DROP:
            if b == PRE:
                st = PREAMBLE
            elif b == SFD:
                st, cur = FRAME, []
            else:
                st = DROP
    if st == FRAME:
        close()
    return frames


def verdict(data, minlen=64, maxlen=1518):
    crc_err = raw_crc(data) != RESIDUE
    runt = len(data) < minlen
    long_ = len(data) > maxlen
    return dict(data=data, crc_err=crc_err, runt=runt, long=long_,
                bad=crc_err or runt or long_)


# --------------------------------------------------------------------------
# Stimulus generator
# --------------------------------------------------------------------------
def good_frame(rng, length):
    """A frame of `length` bytes total (addresses..payload..FCS) with a good CRC."""
    body = bytes(rng.getrandbits(8) for _ in range(length - 4))
    return body + zlib.crc32(body).to_bytes(4, "little")


def flip_bits(rng, data, kind):
    d = bytearray(data)
    nbits = len(d) * 8
    if kind == "single":
        pos = [rng.randrange(nbits)]
    elif kind == "multi":
        pos = rng.sample(range(nbits), rng.randint(2, 8))
    else:  # burst up to 32 bits long, first and last bit flipped
        blen = rng.randint(2, 32)
        start = rng.randrange(nbits - blen)
        pos = [start, start + blen - 1] + [start + j for j in range(1, blen - 1)
                                           if rng.random() < 0.5]
    for p in pos:
        d[p // 8] ^= 1 << (p % 8)
    return bytes(d)


def make_stream(W, seed=1, nframes=200, min_gap=12, sweep=True):
    """Returns (words, byte_stream, notes).
    words: list of (dv_mask, data_int) -- one entry per clock cycle.
    The design needs: idle gap between runs >= W bytes and >= min_gap."""
    rng = random.Random(seed)
    stream = []
    notes = []
    gap_min = max(min_gap, W)

    def idle(n):
        for _ in range(n):
            stream.append((0, rng.getrandbits(8)))   # junk data on idle lanes

    def send(frame_bytes, pre_len=7, sfd=True, truncate=None):
        run = [PRE] * pre_len + ([SFD] if sfd else []) + list(frame_bytes)
        if truncate is not None:
            run = run[:pre_len + 1 + truncate]
        for b in run:
            stream.append((1, b))

    idle(rng.randint(0, 3 * W + 5))       # random start alignment

    plan = []
    if sweep:
        # every start lane x every end lane, with lengths around the minimum
        for s in range(W):
            for r in range(W):
                plan.append(("align", s, r))
        plan += [("good", 64), ("good", 1518), ("good", 65), ("good", 1517)]
        # tiny frames (fit in one or two words) and an empty one (SFD, then idle)
        plan += [("tiny", L) for L in range(1, W + 3)] + [("tiny", 0)]
    kinds = (["good"] * 10 + ["single", "multi", "burst"] * 2 +
             ["runt", "long", "trunc", "nosfd", "junk", "shortpre"])
    nsweep = len(plan)
    while len(plan) < nsweep + nframes:
        plan.append((rng.choice(kinds),))

    for item in plan:
        kind = item[0]
        gap = gap_min if rng.random() < 0.4 else rng.randint(gap_min, gap_min + 40)
        if kind == "align":
            _, s, r = item
            # pad the idle gap so the SFD lands on lane s, and pick a length
            # so the frame's last byte lands on lane r
            pos = len(stream) + gap + 7            # where the SFD would go
            gap += (s - pos) % W
            idle(gap)
            first = len(stream) + 8
            L = 64 + ((r - (first + 64 - 1)) % W) + W * rng.randint(0, 2)
            send(good_frame(rng, L))
            notes.append(f"align s={s} r={r} len={L}")
            continue
        idle(gap)
        if kind == "good":
            L = item[1] if len(item) > 1 else rng.randint(64, 1518)
            send(good_frame(rng, L))
        elif kind in ("single", "multi", "burst"):
            send(flip_bits(rng, good_frame(rng, rng.randint(64, 1518)), kind))
        elif kind == "runt":
            send(good_frame(rng, rng.randint(5, 63)) if rng.random() < .7
                 else bytes(rng.getrandbits(8) for _ in range(rng.randint(1, 4))))
        elif kind == "tiny":
            L = item[1]   # 4+ bytes: give it a correct FCS so only the length is wrong
            send(good_frame(rng, L) if L >= 4 else bytes(rng.getrandbits(8) for _ in range(L)))
        elif kind == "long":
            send(good_frame(rng, rng.randint(1519, 1700)))
        elif kind == "trunc":
            f = good_frame(rng, rng.randint(64, 1518))
            send(f, truncate=rng.randint(1, len(f) - 1))
        elif kind == "nosfd":
            send(good_frame(rng, rng.randint(64, 200)), sfd=False)
        elif kind == "junk":
            for _ in range(rng.randint(1, 3 * W + 10)):
                stream.append((1, rng.getrandbits(8)))
        elif kind == "shortpre":
            send(good_frame(rng, rng.randint(64, 300)), pre_len=rng.randint(0, 6))
        notes.append(kind)
    idle(gap_min + 2 * W)
    while len(stream) % W:
        stream.append((0, 0))
    # pack bytes into W-lane words
    words = []
    for k in range(0, len(stream), W):
        dv = data = 0
        for i in range(W):
            v, b = stream[k + i]
            dv |= v << i
            data |= b << (8 * i)
        words.append((dv, data))
    return words, stream, notes


# --------------------------------------------------------------------------
# Register-level model of rtl/mac_rx.sv
# --------------------------------------------------------------------------
class RxModel:
    def __init__(self, W, dpipe=1, nparts=4, minlen=64, maxlen=1518):
        assert W in (1, 2, 4, 8, 16, 32, 64)
        assert dpipe in (0, 1, 2)
        self.W, self.dpipe, self.minlen, self.maxlen = W, dpipe, minlen, maxlen
        self.nparts = max(1, min(nparts, W))
        self.NT = W.bit_length()             # tail stages: sizes W, W/2, ..., 1
        self.D = dpipe + self.NT + 2          # delay line depth
        self.wmask = (1 << W) - 1
        self.dmask = (1 << (8 * W)) - 1
        self.K = crc_a(INIT, W)
        # part masks for dpipe=2
        bpp = W // self.nparts
        self.part_mask = [((1 << (8 * bpp)) - 1) << (8 * bpp * j) for j in range(self.nparts)]
        self.reset()

    def reset(self):
        Z = dict
        self.r0 = Z(dv=0, data=0)
        self.st = IDLE
        self.s1 = Z(data=0, fm=0, sfd=0, off=0)
        self.s2 = Z(data=0, fm=0, sfd=0, off=0)
        self.o_reg = 0
        self.mid = 0
        self.a = Z(valid=0, data=0, keep=0, first=0, last=0)
        self.p1 = Z(valid=0, data=0, keep=0, first=0, last=0, dterm=0, parts=[0] * self.nparts)
        self.p2 = Z(valid=0, data=0, keep=0, first=0, last=0, dterm=0)
        self.crc = 0
        self.cnt = 0
        self.t = [Z(valid=0, crc=0, data=0, n=0, len=0) for _ in range(self.NT + 1)]
        self.v = Z(valid=0, crc_err=0, runt=0, long=0)
        self.dl = [Z(valid=0, data=0, keep=0, first=0, last=0) for _ in range(self.D)]
        self.out = Z(valid=0, data=0, keep=0, first=0, last=0,
                     bad=0, crc_err=0, runt=0, long=0)
        self.check_errors = []

    def step(self, in_dv, in_data):
        W = self.W
        # ---------------- stage S1: preamble/SFD state machine on r0
        st, fm, sfd, off = self.st, 0, 0, 0
        for i in range(W):
            dvi = (self.r0["dv"] >> i) & 1
            b = (self.r0["data"] >> (8 * i)) & 0xFF
            if not dvi:
                st = IDLE
            elif st == FRAME:
                fm |= 1 << i
            elif st != DROP:
                if b == PRE:
                    st = PREAMBLE
                elif b == SFD:
                    st, sfd, off = FRAME, 1, (i + 1) % W
                else:
                    st = DROP
        s1_n = dict(data=self.r0["data"], fm=fm, sfd=sfd, off=off)

        # ---------------- align: prev = s2, cur = s1
        o = self.s2["off"] if self.s2["sfd"] else self.o_reg
        comb_d = (self.s1["data"] << (8 * W)) | self.s2["data"]
        comb_f = (self.s1["fm"] << W) | self.s2["fm"]
        a_data = (comb_d >> (8 * o)) & self.dmask
        a_keep = (comb_f >> o) & self.wmask
        emit = a_keep & 1
        nxt = (self.s1["fm"] >> o) & 1
        a_last = 1 if (emit and not nxt) else 0
        a_first = 1 if (emit and not self.mid) else 0
        mid_n = (0 if a_last else 1) if emit else self.mid
        a_n = dict(valid=emit, data=a_data, keep=a_keep, first=a_first, last=a_last)

        # ---------------- data half of the CRC (0, 1 or 2 pipeline stages)
        A = self.a
        p1_n = dict(A, dterm=0, parts=[0] * self.nparts)
        if self.dpipe == 1:
            p1_n["dterm"] = crc_b(A["data"], W)
            p1_n["parts"] = [0] * self.nparts
        elif self.dpipe == 2:
            p1_n["dterm"] = 0
            p1_n["parts"] = [crc_b(A["data"] & m, W) for m in self.part_mask]
        p2_n = {k: self.p1[k] for k in ("valid", "data", "keep", "first", "last")}
        x = 0
        for p in self.p1["parts"]:
            x ^= p
        p2_n["dterm"] = x

        if self.dpipe == 0:
            L = dict(A)
            L["dterm"] = crc_b(A["data"], W)
        elif self.dpipe == 1:
            L = self.p1
        else:
            L = self.p2

        # ---------------- loop half of the CRC + byte counter
        n = popcount_prefix(L["keep"], W)
        crc_n = self.crc
        if L["valid"] and not L["last"]:
            crc_n = ((self.K if L["first"] else crc_a(self.crc, W)) ^ L["dterm"])
        base = 0 if L["first"] else self.cnt
        tot = min(base + n, 0xFFFF)
        cnt_n = tot if L["valid"] else self.cnt
        t_n = [None] * (self.NT + 1)
        t_n[0] = dict(valid=1 if (L["valid"] and L["last"]) else 0,
                      crc=INIT if L["first"] else self.crc,
                      data=L["data"], n=n, len=tot)

        # ---------------- tail: last (partial) word, sizes W, W/2, ..., 1
        for s in range(self.NT):
            k = W >> s
            t = self.t[s]
            if t["n"] & k:
                c = crc_a(t["crc"], k) ^ crc_b(t["data"] & ((1 << (8 * k)) - 1), k)
                d = t["data"] >> (8 * k)
            else:
                c, d = t["crc"], t["data"]
            t_n[s + 1] = dict(valid=t["valid"], crc=c, data=d, n=t["n"], len=t["len"])

        tl = self.t[self.NT]
        v_n = dict(valid=tl["valid"], crc_err=int(tl["crc"] != RESIDUE),
                   runt=int(tl["len"] < self.minlen), long=int(tl["len"] > self.maxlen))

        # ---------------- delay line and output register
        dl_n = [dict(A)] + [dict(x) for x in self.dl[:-1]]
        y = self.dl[-1]
        last_bad = y["valid"] and y["last"]
        if last_bad and not self.v["valid"]:
            self.check_errors.append("verdict not lined up with last word")
        out_n = dict(valid=y["valid"], data=y["data"], keep=y["keep"],
                     first=y["first"], last=y["last"],
                     crc_err=self.v["crc_err"] if last_bad else 0,
                     runt=self.v["runt"] if last_bad else 0,
                     long=self.v["long"] if last_bad else 0)
        out_n["bad"] = int(out_n["crc_err"] or out_n["runt"] or out_n["long"])

        # ---------------- clock edge: everything updates at once
        self.r0 = dict(dv=in_dv, data=in_data)
        self.st = st
        self.s1, self.s2 = s1_n, dict(self.s1)
        self.o_reg, self.mid = o, mid_n
        self.a = a_n
        self.p1, self.p2 = p1_n, p2_n
        self.crc, self.cnt = crc_n, cnt_n
        self.t = t_n
        self.v = v_n
        self.dl = dl_n
        self.out = out_n
        return out_n


def popcount_prefix(keep, W):
    """Number of valid bytes in a word whose valid bytes start at lane 0."""
    n = 0
    for i in range(W):
        if (keep >> i) & 1:
            n = i + 1
    return n


def collect(outputs, W):
    """Turn a list of output-register snapshots into frames."""
    frames, cur, errs = [], None, []
    for o in outputs:
        if not o["valid"]:
            continue
        if o["first"]:
            if cur is not None:
                errs.append("first before last")
            cur = bytearray()
        if cur is None:
            errs.append("data outside frame")
            continue
        k = o["keep"]
        if not o["last"] and (o["bad"] or o["crc_err"] or o["runt"] or o["long"]):
            errs.append("error flag on a word that is not last")
        if not o["last"] and k != (1 << W) - 1:
            errs.append("partial word that is not last")
        for i in range(W):
            if (k >> i) & 1:
                cur.append((o["data"] >> (8 * i)) & 0xFF)
        if o["last"]:
            frames.append(dict(data=bytes(cur), crc_err=bool(o["crc_err"]),
                               runt=bool(o["runt"]), long=bool(o["long"]),
                               bad=bool(o["bad"])))
            cur = None
    return frames, errs


def compare(got, want):
    errs = []
    if len(got) != len(want):
        errs.append(f"frame count: got {len(got)}, expected {len(want)}")
    for i, (g, w) in enumerate(zip(got, want)):
        for key in ("data", "crc_err", "runt", "long", "bad"):
            if g[key] != w[key]:
                errs.append(f"frame {i}: {key} mismatch")
                break
    return errs
