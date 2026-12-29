# Benchmarks

Historical measurements on the named systems. Reproduce them with the [development instructions](development.md).

### Collecting worker results

On 2026-12-28 the macOS arm64 checkout ran `tests/bench.py PAI --collection`
with eight local mock ACP sessions and a warm daemon. Each result contained
an echoed 4 KiB task. Timings below are medians of 25 runs. Wire sizes count
the JSON lines printed by the CLI.

| Measurement | Eight separate calls | One batch |
| --- | ---: | ---: |
| Progress snapshot | 35.49 ms | 5.12 ms |
| Result output | 33,632 bytes in full | 9,325 bytes with `--brief` |

A batch wait for the eight previously completed briefs took 4.83 ms. The
progress measurement primarily captures avoided CLI launches. The second
comparison includes shortening answers. Neither measures model latency.
The 100-worker recovery test also verified checkpoints, progress pages and
batch collection after a forced daemon restart.

In two independent live code reviews with agy 1.6.5, Gemini Neon at high
effort returned 8,635 bytes of answers combined. Collecting both briefs
returned 2,395 bytes including JSON metadata. The native logs across the
18 model responses recorded 190,299 input tokens, 877,390 cache reads in
tokens and 130,297 output tokens. These counters have different meanings.
A shorter answer for the coordinator does not reduce inference that the
workers already performed. Both reviews used a development build before
the fixes they prompted.

### Unicode and SQLite read-ahead

On 2026-12-28, the Apple M4 Max and an x86-64 Linux host ran the
`61af76a5` source baseline and `1d852be4` against the same updated
benchmarks. Each value is the median of three runs per binary with
alternating order and a fresh state directory. The tables report wall
time for eight concurrent readers. The Python clients check every decoded
answer. Model latency is excluded.

| Workload | macOS before | macOS after | Linux before | Linux after |
| --- | ---: | ---: | ---: | ---: |
| `--unicode` 80 reads, s | 3.29 | 0.55 | 2.61 | 0.46 |
| `--varied` 80 reads, s | 4.49 | 2.27 | 3.26 | 1.65 |
| `--memory` 800 ASCII reads, s | 2.14 | 1.46 | 0.81 | 0.66 |

The repeated Unicode fixture mixes CJK, emoji, combining marks, quotes,
backslashes and controls in about 768 KiB. The varied fixture cycles
through 4,096 distinct CJK characters in 768 KiB, exceeding the 127
entries in the encoder's per-window table. Daemon CPU time on macOS
fell from 3.22 to 0.37 s for repeated text, 4.48 to 2.26 s for varied
text and 1.77 to 0.97 s for ASCII.

An exact 768 KiB ASCII result with a read-ahead slot needs eight SQLite
blob reads instead of 28. After the first 28 KiB, each read can cover
four output windows. Reopening the blob still walks earlier overflow
pages. The 1 MiB budget covers nine concurrent read-ahead buffers.
Other readers can continue without a slot.

| Control workload | Before | After |
| --- | ---: | ---: |
| macOS daemon RSS at 128 slow readers, KiB | 10,256 | 10,288 |
| Linux daemon RSS at 128 slow readers, KiB | 8,784 | 9,892 |
| macOS daemon RSS after 800 fast reads, KiB | 6,128 | 6,064 |
| macOS socket send + wait + read, ms | 0.328 | 0.334 |
| Same with 512 unrelated waits, ms | 0.666 | 0.663 |
| macOS socket `ls`, ms | 0.046 | 0.046 |
| macOS executable bytes | 816,096 | 816,096 |

Extra memory depends on how many readers have drained their first
window and how the allocator maps pages. The Linux pressure run used
about 1.1 MiB more RSS. The daemon releases read-ahead storage on client
close. See [development](development.md) for the exact commands.

### Daemon memory under backpressure

On 2026-12-28, an Apple M4 Max ran `ba9fc979` and `825c7fae` against
the same fixtures from `6dff5885`. Each value is the median of three
runs per binary, alternating order with a fresh private state directory
each time. RSS comes from `ps` for the daemon alone. It includes shared
pages and excludes clients, harnesses and kernel socket buffers.

`--pressure` stores 128 **distinct** 768 KiB answers and closes the
worker. Half the readers request an exact turn and half use
`wait --result`. Each reads just the status byte before pausing. The
test samples RSS, times unrelated `ls` requests and verifies all 96 MiB
of decoded answers against the fixture.

| Daemon RSS, KiB | Before | After |
| --- | ---: | ---: |
| Fresh daemon | 4,224 | 4,256 |
| After worker closes, before readers | 14,464 | 6,016 |
| 16 slow readers | 28,736 | 6,640 |
| 64 slow readers | 66,368 | 8,192 |
| 128 slow readers | 116,560 | 10,256 |
| One second after readers close | 16,224 | 6,160 |

At 128 slow readers, total RSS fell **11.4×**. The increase over the
pre-reader measurement fell from 102,096 to 4,240 KiB. A cursor holds
row IDs and frozen headers. The daemon encodes one window at a time,
reuses it after a successful write and closes the SQLite blob before
returning to poll. Header sizes, prompt lengths and JSON escaping affect
the cost per reader. The fresh daemon stayed around 4.1 MiB.

`--pages` makes 16 requests for the latest 20 turns readable in one
poll batch. Each page includes 20 clipped 64 KiB answers. RSS with the
readers paused fell from 56,800 to 6,896 KiB. The separate macOS
`vmmap -summary` peak physical footprint fell from 88.0 to 5.66 MiB
(**15.6×**). This high-water mark includes temporary query allocations.

| Time or resource | Before | After |
| --- | ---: | ---: |
| Socket `ls` p95 with 128 slow readers, ms | 0.068 | 0.081 |
| Serve and verify the 128 replies, s | 0.423 | 0.516 |
| Socket send + wait + read, ms | 0.336 | 0.339 |
| Same with 512 unrelated waits, ms | 0.652 | 0.663 |
| ACP 4,001 tool events, ms | 22.024 | 22.686 |
| 800 large reads, wall seconds | 1.28 | 2.13 |
| 800 large reads, daemon CPU seconds | 0.68 | 1.78 |
| Released daemon RSS after 800 reads, KiB | 16,320 | 6,064 |
| Executable bytes | 815,808 | 816,096 |

The smaller page cache and incremental reads cost throughput on hot
data. In `--memory`, eight fast clients repeatedly fetch the same eight
answers, totaling 600 MiB. Use `wait` without `--result` when only the
outcome matters. Use `read ID:TURN --packet` for a bounded handoff.

On native x86-64 Linux, three runs per binary with the same fixtures
gave medians of 105,300 → 8,780 KiB RSS (**12.0×**) at 128 slow readers
and 56,632 → 5,316 KiB for 16 history pages. The separate crash test
recovered 100 queued turns without duplicates in 1.19 s on Linux and
0.98 s on Apple Silicon.

### Coordinator replay and native progress

On 2026-12-28, an Apple M4 Max ran the mise-installed 0.6.0 binary and
the local build from `ba9fc979`. Each row reports the median of three
runs with alternating order and fresh state directories. Two earlier
pairs overlapped a separate test suite and are excluded. The benchmark
launches each executable directly. Socket timings include a new connection
and Python JSON decoding. CLI timings also include process startup.

`--history` runs a mock ACP child through a short turn and 16 bursts,
then replays 17 completions from cursor zero across 64,016 tool events.
Each measurement has 30 samples per run. The three-command workload
collects the child completions, reads the first turn's events and checks
for a context report. The fixture never reports a context estimate.

| Median time, ms | 0.6.0 | Local |
| --- | ---: | ---: |
| CLI `wait ID --children --event completed --after 0` | 31.285 | 2.454 |
| CLI three-command catch-up | 57.728 | 6.978 |
| Socket child completions | 28.552 | 0.151 |
| Socket project completions | 15.877 | 0.136 |
| Socket session completions | 17.141 | 0.133 |
| Socket events from the first turn | 11.475 | 0.076 |
| Socket context lookup | 9.958 | 0.063 |
| Socket latest 50 events | 0.311 | 0.242 |

The five filtered socket workloads together used 2.47 s of daemon CPU
before and about 0.01 s after, near the resolution of macOS `ps`. The
database grew from 11,152 to 11,156 KiB in this tool-heavy fixture.
Existing databases build two partial indexes on first open. Storage cost
depends on the mix of events. Unfiltered reads still include tool progress.

`--native` runs five bursts of 2,000 tool starts and 2,000 finishes per
driver. A second client reads an unrelated completed turn throughout each
burst. The benchmark checks every tool ID and event in order. These are
deterministic protocol fixtures with no provider latency or model work.

| Driver | Burst before, ms | Burst after, ms | Peer read p95 before, ms | Peer read p95 after, ms |
| --- | ---: | ---: | ---: | ---: |
| Codex | 247.746 | 22.141 | 14.929 | 0.877 |
| Claude | 211.912 | 27.119 | 11.415 | 0.907 |
| Pi | 212.536 | 20.284 | 22.624 | 1.274 |

Adjacent progress shares a transaction within a read. SQLite still uses
WAL with `synchronous=FULL`. The 100-worker crash test recovered all 100
queued turns without duplicate dispatch in 0.94 s.

`--memory` checks 800 replies of 768 KiB each with eight readers.
The mock returns printable ASCII. The daemon writes runs of ordinary
bytes together and uses Odin's JSON escaping for everything else.
Unicode and escape-heavy text have different costs.

| Resource or control workload | 0.6.0 | Local |
| --- | ---: | ---: |
| Large replies, wall seconds | 8.08 | 1.32 |
| Large replies, daemon CPU seconds | 7.46 | 0.69 |
| Daemon RSS after readers close, KiB | 16,256 | 16,480 |
| Idle RSS, KiB | 4,144 | 4,176 |
| Executable bytes | 799,296 | 815,808 |
| Socket `ls`, ms | 0.045 | 0.044 |
| Socket send + wait + read, ms | 0.340 | 0.358 |
| Same with 512 unrelated waits, ms | 0.648 | 0.662 |
| CLI send + wait + read, ms | 7.183 | 8.038 |
| Existing ACP batch of 4,001 tool events, ms | 21.534 | 22.140 |

Small turns and executable startup saw no speedup. The `--scale`
runs measured `--version` at 2.112 and 2.511 ms. A separate test
alternating the two installed executables on each invocation measured
2.009 and 2.097 ms over 300 samples each. The main gains come when
catching up across long tool histories, handling native bursts and
serializing large answers.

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
