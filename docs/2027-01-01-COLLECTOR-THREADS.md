# Two threads for the collector

1 January 2027. Branch `long-lists`.

`infera` runs with one Haskell thread for each processor (`-N`), which the
divided `findall` needs. The collector of the Haskell heap then also used one
thread for each processor at every collection. It now uses two (`-qn2` in
`infera.cabal`).

The Haskell heap holds the program, the terms that are read and printed, and
the solutions that a `findall` copies out. The cells of a search are not in
it. So its collections are small, and waking twelve threads for each costs
more than the work they share.

## Measured

Ryzen 5 3600 under Linux (6 cores, 12 threads), elapsed ms, median of 7. The
first three columns are the old build with the collector on all threads, on
one and on two; (1) is a search that may be divided, (0) one that may not.

| query | all | one | two |
| --- | ---: | ---: | ---: |
| `t_primes_a 200000` (0) | 1854 | 952 | 972 |
| `t_primes_a 200000` (1) | 2159 | 1195 | 1280 |
| `t_primes_l 200000` (1) | 843 | 799 | 857 |
| `one 3000000` (0) | 1580 | 1038 | 1126 |
| `mapped 3000000` (0) | 3297 | 2260 | 2375 |
| `all24 1000000` (1) | 1713 | 1456 | 1400 |
| `t_member 1000 24` (1) | 928 | 893 | 888 |
| `t_queens 10` (1) | 161 | 127 | 133 |
| `t_smm` (1) | 744 | 772 | 691 |
| `nc_bits 24` (1) | 755 | 592 | 599 |
| `nl_sub 400` (1) | 307 | 269 | 263 |

A sweep over 1, 2, 3, 4, 6 and 8 threads (best of 3) gave the same picture:
one to three are the best for every query, and the time rises from four on.

On the Mac mini M4 (4 fast and 6 slow cores) no setting made a difference
that could be measured, for divided searches or others; with one thread a few
queries were 5 to 10% slower, with two none was. So two, which is also right
for a machine with two cores. The start of every run takes 3% fewer
instructions.

`GHCRTS=-qn4` and the like still change the number for a run.
