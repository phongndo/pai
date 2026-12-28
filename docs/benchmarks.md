# Benchmarks

Historical measurements on the named systems. Reproduce them with the [development instructions](development.md).

### Pai 0.5.1 measurements

Three runs per binary of `tests/bench.py --scale` on an Apple M4 Max,
using local mock ACP workers and no registered callbacks. Each timing is
the median of the three run medians. The baseline was `83f80219`.

| Metric | 0.5.0 | 0.5.1 |
| --- | ---: | ---: |
| Executable bytes | 782,512 | 799,040 |
| Idle daemon RSS, KiB | 4,144 | 4,176 |
| Fresh executable `ls`, µs | 2,468 | 2,265 |
| Socket `ls`, µs | 51 | 49 |
| Socket send + wait + read, µs | 371 | 346 |
| With 512 unrelated blocked waits, µs | 653 | 647 |
| With 16 stalled workers, µs | 316 | 325 |
| With those workers offline, µs | 326 | 316 |

These runs measure ordinary caller latency. Cycle detection runs only
when a managed turn would block on another turn. The 512-wait case
measures the cost of scanning existing clients. Run-to-run variation
overlaps for most timings.

The 0.5.1 crash test recovered 100 blocked mock workers and verified all
100 queued turns without duplicate dispatch in 0.96 s on Apple Silicon
and 1.23 s on x86-64 Linux. Those times include reload and verification.
The interrupted turns remained `uncertain`.

### Pai 0.5 measurements

These are single runs on the same Apple M4 Max against the 0.4 package
from `704162b8`. Each used the corresponding IPC version. Commands used
a warm daemon, no registered callbacks and deterministic mock ACP workers.
The shell comparison measured 101 invocations in an existing Zsh.

| Metric | 0.4 | 0.5 |
| --- | ---: | ---: |
| Executable bytes | 715,936 | 782,512 |
| Idle daemon RSS, KiB | 3,920 | 4,144 |
| Fresh executable `ls`, median µs | 1,980 | 1,953 |
| Loaded Zsh `ls`, median µs | 119 | 116 |
| Socket `ls`, median µs | 44 | 48 |
| Socket send + wait + read, median µs | 353 | 325 |
| Same with 512 unrelated waits, median µs | 678 | 648 |
| Same with 16 stalled workers, median µs | 348 | 307 |
| Same with those workers offline, median µs | 326 | 304 |
| 800 reads of 768 KiB, seconds | 8.21 | 8.18 |
| RSS after the readers and workers closed, KiB | 52,224 | 16,352 |

The large-read test uses eight concurrent clients and checks every answer.
A growing virtual arena returns excess scratch pages at the end of each
poll batch. Large reply buffers and turn answers have individual lifetimes.
Retained RSS fell by 69% in this workload. Startup and idle memory still
matter. These measurements do not establish a speedup for every operation.
On x86-64 Linux the 0.5 static binary was 2,885,904 bytes, idle RSS was
3,312 KiB and post-burst RSS was 6,944 KiB.

The 0.5 scale test also checks a coordinator collecting exactly 100 unique
completed child references in two cursor pages after the crash. Opening and
queueing took 0.42 s on macOS and 1.25 s on Linux. Recovery and verification
took 0.99 s and 1.21 s respectively. These times exclude actual model work.

### Pai 0.4 measurements

On 2026-12-28, `python3 tests/scale.py result/bin/pai` started 100 mock
ACP processes, blocked a turn on each, and queued a second keyed message
per mailbox. The test killed the daemon, checked the interrupted turns
were uncertain, explicitly resumed every native ID, and checked exactly
two dispatches per mailbox. No interrupted prompt was resubmitted.

| Host | Open and queue | Crash, resume and verify |
| --- | ---: | ---: |
| Apple Silicon macOS | 0.43 s | 1.00 s |
| x86-64 Linux | 1.28 s | 1.16 s |

One Apple M4 Max comparison with `tests/bench.py --shell` used the package
from `86a618b4` and Pai 0.4. Timings are medians in a running Zsh.

| Metric | 0.3 | 0.4 |
| --- | ---: | ---: |
| Executable bytes | 649,792 | 715,936 |
| Idle daemon RSS (KiB) | 3,760 | 3,936 |
| Fresh executable `ls` (µs) | 1,878 | 1,987 |
| Loaded function `ls` (µs) | 115 | 122 |
| Local socket `ls` (µs) | 45 | 49 |

With `--scale` the 0.4 median socket send, wait and read took 0.311 ms.
It took 0.379 ms with 128 unrelated blocked waits and 0.619 ms with 512.
The separate stalled-worker test measured 0.294 ms with 16 live, blocked
workers and 0.289 ms with those mailboxes offline. The poll loop still scans
connected clients. All measurements exclude provider latency.

### Pai 0.3 measurements

One Apple M4 Max run of `python3 tests/bench.py result/bin/pai --shell` measured
a 649,792-byte executable, 3,648 KiB idle daemon RSS and 45 µs median empty
socket list. A fresh `pai ls` took 1.874 ms median from Zsh versus 113 µs
through the loaded function. These measurements exclude native workers and
model time.

### Pai 0.2 measurements

Four alternating pairs on Apple M4 Max compared `2bde8a0f` with `ea1d1fda`
(AB, BA, AB, BA). Both used the same v1 echo worker, accepting either
initial version offer, and the corresponding private socket verb prefix.
These are medians across runs of `python3 tests/bench.py result/bin/pai --scale` with local SQLite
and no provider latency.

| Metric | 0.1 | 0.2 |
| --- | ---: | ---: |
| Executable bytes | 500,720 | 550,336 |
| Idle daemon RSS (KiB) | 3,416 | 3,616 |
| CLI startup (ms) | 2.142 | 2.039 |
| Cold list and DB creation (ms) | 8.934 | 9.061 |
| Empty socket list (µs) | 46 | 46 |
| Socket send, wait, read (ms) | 0.278 | 0.282 |
| Same turn with 512 unrelated waiters (ms) | 0.605 | 0.605 |
| CLI send, wait, read (ms) | 7.165 | 7.141 |
| 4,001 tool updates (ms) | 13.058 | 16.545 |
| Concurrent socket read during updates, p95 (ms) | 0.522 | 0.655 |
| Warm daemon RSS after bursts (KiB) | 7,512 | 9,352 |

The new runtime records structured updates and uses more memory after
bursts. Each benchmark run used five bursts. The Apple Silicon package
closure measured 544.1 KiB. The static x86-64 Linux executable measured
2,620,512 bytes. Its Nix closure also includes build-time references to
glibc and libgcc.

### Earlier tool-heavy workloads

On Apple M4 Max, four paired runs of `python3 tests/bench.py PATH_TO_PAI --scale` compared the
package from `bf0a65d3` with the hardened runtime in `9454da41`. Each run sent five bursts
of 4,001 tool notifications while another session served reads. The table
reports the median across runs of each metric, in AB, BA, AB, BA order.

| Measurement | Before | After |
| --- | ---: | ---: |
| Burst completion, median | 164.71 ms | 13.13 ms |
| Other session socket read, p95 during burst | 5.450 ms | 0.513 ms |
| CLI startup, median | 2.175 ms | 2.068 ms |
| Socket send, wait and read, median | 0.282 ms | 0.279 ms |
| Same turn with 512 unrelated waits | 0.586 ms | 0.601 ms |
| Executable | 484,208 bytes | 500,720 bytes |
| Idle daemon RSS | 3,304 KiB | 3,392 KiB |

The measurements include independent adapter pipes and model negotiation support.
The benchmark uses a mock adapter and excludes provider latency. One independent
x86-64 Linux run of the new static package measured 2,568,160 bytes, 2,680 KiB
idle RSS, 146 ms per burst and 5.69 ms p95 for concurrent socket reads. The
subsequent filename-only packaging change brought the Linux executable to
2,564,064 bytes and left the Apple Silicon executable at 500,720 bytes.

### Earlier size and latency comparison

Measured on 2026-12-28 using the packaged binary from `a258f220` and optimized
build `ab4375a6` on an Apple M4 Max and an x86-64 Linux host. The table shows the median
of four per-build medians in alternating pairs (AB, BA, AB, BA). Both binaries
used the then-current `python3 tests/bench.py PATH_TO_PAI --scale`, a fresh private
database per run, the same deterministic ACP worker and full SQLite sync.
The Linux machine had slower durable writes. Compare columns within one host.

| Measurement | macOS before | macOS after | Linux before | Linux after |
| --- | ---: | ---: | ---: | ---: |
| Executable bytes | 2,527,280 | 484,208 | 3,963,720 | 2,550,368 |
| Idle daemon RSS (KiB) | 4,248 | 3,288 | 3,700 | 2,714 |
| CLI startup (ms) | 2.138 | 1.952 | 0.283 | 0.269 |
| Cold `ls` with DB creation (ms) | 6.610 | 7.052 | 21.860 | 18.697 |
| Warm CLI `ls` (ms) | 2.201 | 1.973 | 0.275 | 0.270 |
| Empty socket `ls` (µs) | 52 | 42 | 16 | 22 |
| Read oldest turn by ID (µs) | 65 | 43 | 67 | 18.5 |
| CLI turn (ms) | 7.201 | 6.494 | 8.089 | 5.502 |
| Socket turn (ms) | 0.368 | 0.273 | 7.341 | 5.011 |
| Socket turn with 32 unrelated waits (ms) | 0.595 | 0.289 | 7.607 | 5.038 |
| With 128 waits (ms) | 1.378 | 0.324 | 8.387 | 5.022 |
| With 512 waits (ms) | 4.721 | 0.582 | 11.431 | 5.061 |
| With 16 stalled workers (ms) | 0.316 | 0.294 | 7.429 | 5.000 |
| With those 16 workers offline (ms) | 0.304 | 0.244 | 7.390 | 5.028 |

Each turn includes send, wait, read and a checked reply. Timing includes process
launch for CLI calls, socket connection and JSON handling for RPCs. Each run has
100 samples per timed row, 40 for CLI turns and one cold start. RSS measures the
daemon alone after startup and list calls. The scale test needs over 512 file
descriptors. The measurements exclude model latency. Cold macOS startup and
empty Linux socket lists got slower. macOS now shares SQLite with the OS, so
the file size savings include code supplied by the system.
