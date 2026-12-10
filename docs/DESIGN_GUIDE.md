# Design Guide: Pipelined Ethernet MAC Receiver

This is written for you to learn the design from, in order. Each section says
which file and which signal names to look at. Read it with `rtl/mac_rx.sv`
open next to it.

---

## 1. What the receiver does

The PHY (physical layer chip) hands us bytes every clock. Some are idle,
some are part of a frame. A frame on the wire looks like:

```
 idle ... | 55 55 55 55 55 55 55 | D5 | DA(6) SA(6) Type(2) Payload(46-1500) FCS(4) | idle ...
          |      preamble        | SFD|<------------- the frame: 64 to 1518 bytes ------------>|
```

The receiver has to:

1. find the `D5` byte (SFD = start frame delimiter);
2. take every byte after it until the PHY says the bytes stopped (`rx_dv` goes low);
3. check the CRC (the FCS = frame check sequence, the last 4 bytes);
4. check the length (under 64 bytes is a *runt*, over 1518 is *too long*);
5. pass the frame on, marking it bad if any check failed.

It must never fall behind: there is no way to tell the sender to wait.

### The interface

Inputs, every clock (`W` = bytes per clock):

| Signal | Meaning |
|---|---|
| `rx_data[8W-1:0]` | W bytes. Byte 0 is bits `[7:0]` and is the first one on the wire. |
| `rx_dv[W-1:0]` | One "data valid" bit per byte. 0 = idle. |

Outputs (AXI-Stream style, but with no "ready", because a MAC can't stall):

| Signal | Meaning |
|---|---|
| `m_valid` | This clock carries part of a frame |
| `m_data`, `m_keep` | The bytes, always starting in lane 0; `m_keep` marks valid bytes (all ones except maybe the last word) |
| `m_first`, `m_last` | First / last word of a frame |
| `m_bad` | On the last word: throw this frame away |
| `m_crc_err`, `m_runt`, `m_long` | On the last word: why it is bad |

The 4 FCS bytes are kept in the output. Stripping them is a good extension
(Section 10).

---

## 2. The pipeline, stage by stage

```
rx_dv/rx_data
     |
  [r0]  input register
     |
  S1: walk the W lanes, find the SFD, mark frame bytes  (always_comb, fm_v / sfd_v / off_v)
     |
  [s1] --> [s2]          two words in a row: s2 = older ("prev"), s1 = newer ("cur")
     |        |
  ALIGN: take W bytes starting at lane o of prev    (a_n)
     |
  [a]  aligned word: data, keep, first, last
     |\
     | \_____________________________ delay line [dl_q x D] ___________________ [out] --> m_*
     |                                                                       ^
  CRC data half (0, 1 or 2 register stages, DPIPE)                           |
     |                                                                       |
  CRC loop  [crc_q]  <-- the only feedback loop                              |
     |                                                                       |
  [t0] -> tail stages [t1..tNT] (last word only) -> [v] verdict  -----------+
```

Every box in brackets is a register. Data and verdict travel side by side and
meet at the output register exactly when the frame's last word comes out.

### 2.1 Input register `r0`

Just a register on the inputs, so every timing path starts at a flip-flop.

### 2.2 S1: finding the frame (`always_comb` block with `st_v`)

A four-state machine, the same one you'd write for a byte-at-a-time receiver:

| State | Meaning | On a valid byte |
|---|---|---|
| `S_IDLE` | between frames | `55` → PRE, `D5` → FRAME, anything else → DROP |
| `S_PRE` | in the preamble | same as IDLE |
| `S_FRAME` | inside a frame | mark the byte as a frame byte |
| `S_DROP` | junk, ignore until idle | stay |

Any idle byte (`rx_dv[i]=0`) sends it back to `S_IDLE`. That is also how the
end of a frame is detected.

With W lanes, the `for` loop runs the state machine W times in a row
*within one clock*. Synthesis turns that into a chain of W small state machines.
**That chain gets longer as W grows. At W=16 it might become the slowest path
once the CRC is fixed. That is a result worth looking for in the timing reports.**

Outputs per word:
* `fm_v[i]` = 1 if lane i is a frame byte;
* `sfd_v` = an SFD was seen in this word;
* `off_v` = which lane the frame's first byte is in (`(SFD lane + 1) mod W`).

### 2.3 ALIGN: moving the frame to lane 0

A frame can start in any lane. Downstream logic (and whoever receives our
output) wants byte 0 of the frame in lane 0. So we glue two consecutive words
together, `{s1, s2}` = 2W bytes, and take the W bytes starting at lane `o`:

```
         s2 (prev)                s1 (cur)
lanes:  0 1 2 3 4 5 6 7  |  0 1 2 3 4 5 6 7      o = 3
              [x x x x x |  x x x]               <- aligned word = prev[3..7], cur[0..2]
```

In SystemVerilog that's one line: `a_n.data = comb_d[8*o_eff +: 8*W];`
Synthesis builds it as W multiplexers, each picking one byte from W choices.

**How we know a word is the last one:** the next aligned word would start at
lane `o` of `cur`. If `cur` lane `o` is not a frame byte (`nxt = s1_fm[o_eff]`
is 0), this word is the last. That's why we need two words: one of lookahead.

**The subtle part: when does `o` change?** When a new frame's SFD shows up in
`cur`, the *previous* frame's last word may still be coming out of `prev` and
needs the *old* offset. So the new offset is used only once the SFD word has
moved into `prev`:

```
o_eff = s2_sfd ? s2_off : o_q;
```

This was checked on purpose: changing it to use `s1` (one cycle too early)
makes the tests fail at W=16. See Section 8.

**The one assumption:** between the end of one frame and the next SFD there
must be at least W idle bytes, so two frames never share a word.
Real Ethernet has at least 12 bytes of gap plus a 7-byte preamble, so W ≤ 16
is always safe. Going wider means handling two frames in one word, which is
a real redesign (Section 10).

### 2.4 The CRC (Section 3 explains the math)

* **Data half** (`L_dterm`): `B_W × data`, one XOR tree per CRC bit.
  Depends only on the data.
* **Loop half** (`crc_q`): `crc_q <= (first ? K_W : A_W × crc_q) ^ L_dterm`.
  `K_W = A_W × 0xFFFFFFFF` is a constant, used to restart the CRC at the
  start of each frame.

`DPIPE` decides where the data half is computed:

| DPIPE | Where | Loop path contains |
|---|---|---|
| 0 (V1, V2) | same cycle as the loop | data XOR tree **+** CRC XOR tree |
| 1 (V3) | one cycle earlier, registered (`p1_dterm`) | CRC XOR tree only |
| 2 (V4) | cut into `NPARTS` pieces in cycle 1 (`p1_part`), pieces XORed in cycle 2 | CRC XOR tree only, and the data half itself is shorter per cycle |

Delaying the data half by a cycle is fine because **everything** is delayed
by that cycle together (`p1_q` carries the word's flags along). The answer
just comes out one cycle later.

The loop only takes **full, non-last** words. The last word goes to the tail.

### 2.5 The tail: the last, partly filled word

The last word has `n` = 1..W valid bytes. We'd need a different CRC update for
every possible `n`: W different sets of equations. Instead, write `n` in binary
and do it in steps. For W=8 and n=7 (binary 0111): stage for 8 bytes (skip),
4 bytes (do), 2 bytes (do), 1 byte (do). Each stage is one register
(`t_q[s]`, function `tail_step`). That's `log2(W)+1` stages using only the
power-of-two equation sets we already have.

This happens once per frame, after the loop, so it never slows the loop. And
since each stage is pipelined, a new frame's tail can start every cycle.

### 2.6 The verdict: the residue trick

We run the CRC over the whole frame **including the 4 FCS bytes**. For any
frame with no errors, the CRC register always ends at the same value:
`0xDEBB20E3` (the "residue"). So we never need to find the FCS bytes or
compare against them. The check is one 32-bit compare against a constant
(`v_crc_err`). `crc_gen.py` checks this on random frames.

The byte counter `cnt_q` adds `n` each word (saturating at 65535), giving
`v_runt` and `v_long`.

### 2.7 Delay line instead of a frame buffer

The proposal planned a buffer to hold each frame until its check finishes.
That turned out to be unnecessary: the verdict is ready a **fixed** number of
cycles after the last word (`D = DPIPE + NT + 2`). So the words just go
through a shift register `dl_q` that long and the verdict lands on the last
word. This is what real MACs do ("cut-through with error on last"). The
receiver after us drops the frame if `m_bad` is set.

### 2.8 Latency (first byte in → first byte out, from the model)

| Version | Cycles |
|---|---|
| V1 (W=1) | 7 |
| V2 (W=8, unsplit) | 10 |
| V3 (W=8, split) | 11 |
| V3b (W=8, 2-cycle data half) | 12 |
| W=16 unsplit / split / V4 | 11 / 12 / 13 |

Multiply by the clock period from synthesis to get nanoseconds. `report.py` does this.

---

## 3. The CRC math

### 3.1 A CRC is linear

The bit-serial CRC (look at `crc_serial` in `model/crc_gen.py`) is only shifts
and XORs. No ANDs between two signals, no carries. So the CRC register after
k bytes is a *linear* function of (old CRC, data):

```
crc_new = A_k · crc_old  ⊕  B_k · data          (matrix math with XOR as addition)
```

A_k is 32×32, B_k is 32×(8k). Row i is a bit mask saying which inputs to XOR
to make output bit i.

### 3.2 Finding the matrices

Because it's linear, put a single 1 in and see what comes out: that's one
column. `build_matrices()` does exactly this, 32 + 8k times. Then
`self_test()` checks the matrices against the bit-serial CRC and against
Python's `zlib.crc32` on random data.

In SystemVerilog, bit i is `^(c & A_k[i])`. The `^` is the XOR of all bits,
and with a constant mask synthesis builds exactly the XOR tree for that bit
(`rtl/crc32_pkg.sv`).

### 3.3 Why the loop limits speed, in FPGA terms

`python3 model/crc_gen.py` prints:

```
bytes  bits  total  oldCRC  data  XOR2 lvls  LUT6 lvls  loop LUT6 after split
    1     8     14       7     7          4          2                      2
    8    64     52      19    34          6          3                      2
   16   128     89      20    69          7          3                      2
   64   512    288      21   271          9          4                      2
```

The XOR2 column (2-input gates) is the proposal's table. **An FPGA doesn't
use 2-input gates. It uses 6-input lookup tables (LUT6)**, and one LUT6 can
XOR 6 bits at once. So:

* 1 level of LUT6 handles up to 6 inputs, 2 levels up to 36, 3 levels up to 216.
* Unsplit loop at W=8: 52 inputs → **3** LUT levels. Split: 19 old-CRC bits
  + 1 data term + the `first` mux ≈ 21 → **2** levels.
* At W=64: unsplit 288 → **4** levels. Split: still **2**.

What this predicts (you'll find out if it's true when you run synthesis):

1. **V2 → V3 will help, but maybe not dramatically**: 3 → 2 LUT levels. Routing
   delay between LUTs is often as big as the LUT delay itself, so expect
   something like 10–30%, not 2×.
2. **The gap grows with width.** The CRC sweep (`crc_loop_bench`, up to 64
   bytes) is where the proposal's argument shows up best: the unsplit loop
   should keep slowing down as W grows, and the split loop should stay
   nearly flat.
3. **Once the CRC is split, something else will become the slowest path.**
   Likely suspects: the S1 lane chain (2.2), the ALIGN multiplexers (2.3), or
   the tail stages at W=16. The "Slowest path" column in `results.md` tells
   you which one.

These are predictions, not results. Don't put them in the report as results.
Report what Vivado actually measures, and explain it with this reasoning.

---

## 4. Files, in the order to read them

1. `model/crc_gen.py`: CRC math (short).
2. `model/mac_model.py`: `reference_rx()` (the spec, ~30 lines), then
   `RxModel.step()` (the hardware, one clock edge). Every variable in
   `step()` has the same name as a register in the RTL.
3. `rtl/mac_rx.sv`: same thing in SystemVerilog.
4. `rtl/crc_loop_bench.sv`: just the CRC part, for the sweep.
5. `tb/tb_mac_rx.sv`, `model/gen_vectors.py`, `model/check_sim.py`: testing.
6. `scripts/sim.tcl`, `scripts/synth.tcl`: running it.

---

## 5. Parameters

| Parameter | Values | Meaning |
|---|---|---|
| `W` | 1, 2, 4, 8, 16 (bench: up to 64) | bytes per clock |
| `DPIPE` | 0, 1, 2 | CRC split (see 2.4) |
| `NPARTS` | power of 2 ≤ W | pieces for DPIPE=2 |
| `MINLEN` / `MAXLEN` | 64 / 1518 | length limits (raise MAXLEN to 1522 for VLAN tags) |

Throughput = Fmax × 8 × W bits/s. 10 Gb/s needs 156.25 MHz at W=8, or
78.1 MHz at W=16.

---

## 6. How the testing works

Three layers, each checking the next:

1. **CRC equations vs. zlib** (`crc_gen.py self_test`): every width, random data.
2. **Register-level model vs. reference** (`run_model_tests.py`): same
   stimulus into both, frames compared bit for bit, including all four
   flags. Stimulus (`make_stream`) covers:
   * every (start lane, end lane) pair: W² frames, all W² combinations hit;
   * shortest (64) and longest (1518) legal frames, and lengths next to them;
   * tiny frames of 0 to W+2 bytes (the ones that fit in a single word), with a
     correct FCS when they're long enough to have one;
   * random lengths, frames back to back at the minimum gap;
   * single-bit, multi-bit and burst (up to 32-bit) errors;
   * runts (with a correct CRC, so only the length catches them), oversize frames;
   * frames cut off midway, missing SFD, shortened preambles, random junk.
3. **RTL vs. reference** (`sim.tcl`): the same stimulus through the
   SystemVerilog, output compared by `check_sim.py`. `tb_crc_loop` separately
   checks the CRC bench at every width against a bit-serial CRC written in
   SystemVerilog.

**Does the testing actually catch bugs?** Four bugs were planted in the model
on purpose. All four were caught:

| Planted bug | Caught at |
|---|---|
| offset switches one cycle too early (2.3) | W=16 only |
| "last word" decided by `keep` instead of lookahead | every width |
| a one-word frame's CRC starts from the old CRC instead of INIT | W ≥ 4 (at W = 1 or 2 a one-word frame is at most 2 bytes and fails its CRC either way, so the bug can't change any output) |
| byte counter saturates too early (10 bits) | every width |

The first one is a good lesson: some bugs only show up at certain widths. It's
why every version gets the full test suite.

---

## 7. Reading the Vivado results

For each version, `build/synth/<name>/`:

* `worst_paths.rpt`: the 10 slowest paths. For each one, look at the
  **source** and **destination** registers (that tells you which stage) and
  the list of cells in between: `LUT6`, `LUT5`, `CARRY4`, `MUXF7`, and so on.
  Count the LUTs: that's the logic depth. Compare "logic delay" and "net
  delay": on FPGAs the wires often cost as much as the logic.
* `utilization.rpt`: LUTs and flip-flops.
* `timing_summary.rpt`: WNS (worst negative slack). Fmax = 1000/(period − WNS) MHz.

Things to put in the report:

* V1 vs. V2: how much slower the clock got going 8× wider, and how much
  higher the throughput is anyway.
* V2 vs. V3: the effect of splitting the CRC. Is the slowest path still in
  the CRC after splitting? If not, where is it?
* V3 vs. V4: does going to 16 bytes keep the clock up?
* The CRC sweep plot: unsplit vs. split as width grows.
* Area: what the speed costs (the delay line and pipeline registers add flip-flops).

---

## 8. Things that came up while building it

* **The proposal's frame buffer isn't needed** (2.7).
* **Offset timing in ALIGN** (2.3) is the trickiest part of the design.
  Draw the two words on paper for a frame ending in one lane and the next
  starting a few words later. Then see why `s2_sfd`, not `s1_sfd`, decides
  when the offset changes.
* **Last-word detection needs lookahead.** If a frame's last byte is in lane
  W−1, you can't know it's the last until you see the next word start with
  an idle byte. That's why ALIGN looks at two words.
* **The tail uses binary decomposition** (2.5), so only log2(W)+1 sets of
  equations are needed instead of W.

---

## 9. Limitations

* Assumes at least W idle bytes between frames (always true for W ≤ 16 with
  normal Ethernet gaps).
* Input must be valid every clock. Real 10G PCS sometimes skips cycles
  (64b/66b gearbox); that would need an input valid signal.
* Doesn't check the preamble length or decode XGMII control characters; it
  uses `rx_dv` like GMII.
* Keeps the FCS bytes in the output.

---

## 10. Ideas for after the semester

Roughly easiest to hardest:

1. **Strip the FCS.** Needs one more word of lookahead, because the 4 FCS
   bytes can be split across two words.
2. **Statistics counters**: good frames, CRC errors, runts. Every real MAC has them.
3. **Speed up S1** with a parallel-prefix version of the lane chain, if it
   turns out to be the slowest path at W=16.
4. **Add an input valid** to handle gearbox gaps.
5. **Real XGMII input**: control characters `/S/` (start) and `/T/`
   (terminate) instead of `rx_dv`.
6. **W = 32 or 64 for the full receiver.** Two frames can end and start in
   the same word, so you need two CRC calculations at once and a way to
   split the word. This is how 100G/400G MACs are built, and a
   serious project on its own.
7. **Put it on a board** (Arty A7 + a PHY, or loop back through a
   transceiver on a bigger board) and receive real packets.
8. **Try Vivado's retiming** (`synth_design -retiming`) on V2 and see if the
   tool finds the V3 split by itself.
