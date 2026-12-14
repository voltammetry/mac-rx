# Results

Vivado 2025.2, out of context place and route, part xc7a100tcsg324-1 (artix 7, slowest speed grade), requested period 2.5 ns.
Fmax = 1000 / (period minus WNS). All versions passed simulation (7/7 receiver configs, 21/21 crc configs) before timing.

## Receiver versions

| Version | Bytes/cycle | CRC | Fmax (MHz) | Throughput (Gb/s) | Latency (cycles) | Latency (ns) | LUTs | FFs | Logic levels | Slowest path |
|---|---|---|---|---|---|---|---|---|---|---|
| V1 | 1 | unsplit | 250 | 2.00 | 7 | 28.0 | 190 | 238 | 7 | a_q to cnt_q |
| V2 | 8 | unsplit | 206 | 13.16 | 10 | 48.6 | 1263 | 948 | 9 | a_q to cnt_q |
| V3 | 8 | split | 211 | 13.49 | 11 | 52.2 | 1261 | 1052 | 9 | g_dp1.p1_q to t_q |
| V3b | 8 | split, 2-cycle data half | 204 | 13.09 | 12 | 58.7 | 1289 | 1265 | 8 | g_dp2.p2_q to t_q |
| V4-unsplit | 16 | unsplit | 126 | 16.12 | 11 | 87.4 | 2187 | 1666 | 12 | st_q to st_q |
| V4-split | 16 | split | 128 | 16.37 | 12 | 93.8 | 2218 | 1843 | 11 | r0_data to st_q |
| V4 | 16 | split, 2-cycle data half | 135 | 17.25 | 13 | 96.4 | 2309 | 2121 | 9 | r0_data to s1_off |

## CRC loop only (crc_loop_bench)

| Bytes/cycle | CRC | Fmax (MHz) | Throughput (Gb/s) | LUTs | FFs | Logic levels | Slowest path |
|---|---|---|---|---|---|---|---|
| 1 | unsplit | 429 | 3.4 | 56 | 42 | 2 | crc_q to crc_q |
| 1 | split | 470 | 3.8 | 64 | 74 | 2 | crc_q to crc_q |
| 1 | split, 2-cycle data half | 478 | 3.8 | 64 | 106 | 2 | crc_q to crc_q |
| 2 | unsplit | 401 | 6.4 | 90 | 50 | 3 | crc_q to crc_q |
| 2 | split | 444 | 7.1 | 102 | 84 | 2 | crc_q to crc_q |
| 2 | split, 2-cycle data half | 420 | 6.7 | 151 | 145 | 2 | crc_q to crc_q |
| 4 | unsplit | 338 | 10.8 | 188 | 70 | 3 | r_data to crc_q |
| 4 | split | 374 | 12.0 | 172 | 100 | 2 | r_data to g_dp1.p1_dterm |
| 4 | split, 2-cycle data half | 396 | 12.7 | 195 | 223 | 2 | crc_q to crc_q |
| 8 | unsplit | 304 | 19.5 | 360 | 105 | 3 | r_data to crc_q |
| 8 | split | 355 | 22.7 | 311 | 144 | 2 | crc_q to crc_q |
| 8 | split, 2-cycle data half | 384 | 24.6 | 305 | 262 | 2 | crc_q to crc_q |
| 16 | unsplit | 266 | 34.0 | 457 | 200 | 4 | crc_q to crc_q |
| 16 | split | 301 | 38.5 | 445 | 224 | 3 | r_data to g_dp1.p1_dterm |
| 16 | split, 2-cycle data half | 360 | 46.1 | 481 | 331 | 3 | r_data to g_dp2.p1_part |
| 32 | unsplit | 229 | 58.7 | 775 | 301 | 4 | r_data to crc_q |
| 32 | split | 258 | 66.2 | 916 | 346 | 3 | r_data to g_dp1.p1_dterm |
| 32 | split, 2-cycle data half | 349 | 89.4 | 840 | 589 | 3 | r_data to g_dp2.p1_part |
| 64 | unsplit | 180 | 92.4 | 1343 | 553 | 4 | r_data to crc_q |
| 64 | split | 205 | 104.9 | 1283 | 598 | 4 | r_data to g_dp1.p1_dterm |
| 64 | split, 2-cycle data half | 344 | 176.2 | 1535 | 1100 | 3 | r_data to g_dp2.p1_part |

## Takeaways

* crc alone: from 1 to 64 bytes per cycle the unsplit loop loses 58% of its clock (429 to 180 MHz), the fully pipelined one loses 28% (478 to 344 MHz) and is nearly flat from 16 to 64 bytes (360 to 344 MHz). at 64 bytes: 180 vs 344 MHz, 92 vs 176 Gb/s.
* with the plain split, the slowest path at 4+ bytes becomes the data half (r_data to p1_dterm), not the loop. spreading the data half over two cycles fixes that.
* full receiver: splitting the crc barely matters (V2 206 vs V3 211 MHz) because the crc isn't the slowest path anymore. the limits are the byte counter (V1, V2), the last word logic (V3) and the serial sfd state machine at 16 bytes per cycle (V4, about 126 to 135 MHz regardless of crc mode).
* 10G needs 156.25 MHz at 8 bytes per cycle: V2/V3 meet it with about 30% margin. V4 reaches 17 Gb/s.
