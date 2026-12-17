# Docker qualification results

## ACL and HA runs on 2026-12-16

Both successful runs passed the upstream Redis and Sentinel gates, binary publication, cache and RDB checks, and three-node replication, discovery and quorum in scenarios A through I. Each run exercised process loss, container loss and network partition in A, D, E and G. Durations are observed seconds across 12 trials per release.

| Redis | Detection | Promotion | Write interruption | Replication restored | Observed lost / acknowledged pre-fault writes | Successful run suffix |
|---|---:|---:|---:|---:|---:|---|
| 7.2.17 | 3 | 3–5 | 4–6 | 16–20 | 0 / 144 | `70da15547437c9e4c647f23c` |
| 8.12.2 | 3 | 3–5 | 4–5 | 16–19 | 0 / 144 | `a68b1280a8b8b7eaf26b1c05` |

The first 7.2.17 run (`3472c7519f87fd6a921f29b9`) stopped at the upstream Redis client-eviction test with exit 2 before publication. The unchanged retry passed. The initial failure remains unexplained. All three runs passed cleanup. Local sanitized logs are under `.codex-work/redis-docker/results/ghostbuster-redis-test-<suffix>/run.log`. These measurements do not establish a production recovery or data-loss guarantee.

### Separate rotation experiments

Three isolated SSH nodes with synthetic credentials exercised password-free migration in both orders (A → E → G on 7.2.17 and A → F → G on 8.12.2), independent rotation of all seven identities on each release, and interrupted replication sender recovery and rollback. On 8.12.2, 180 of 180 fresh discovery and write samples succeeded during the replication recovery exercise. Additional 8.12.2 checks covered migration rollback on each tier and recovery of a partially persisted Sentinel peer credential pair.

The unmodified diagnostic guard rejected Docker Desktop's piped core handler. The disposable fixture simulated diagnostic prerequisites and systemd readiness for positive rotation exercises. The full seven-identity runs preceded the last recovery and credential collision fixes. Focused checks followed those fixes. Full final-source rotation with real diagnostics and systemd remains outstanding.

## Historical pre-ACL results

Runs on 2026-12-14 and 2026-12-15. This report records compatibility evidence for SVN working copy `36417M`.

## Follow-up verification

An earlier December 15 sandboxed follow-up confirmed the recorded build, runtime and cleanup outcomes against the retained run logs and inventories. Bash syntax, Python parsing and `docker compose config --quiet` passed. The Windows client reported Docker Engine CLI 29.10.1 and Compose v5.8.1, but both `docker_engine` and `dockerDesktopLinuxEngine` named pipes returned access denied. Both `docker run --rm hello-world` and the harness `--smoke` exited 1 before creating test resources. The later upstream investigation used authorized engine access and independently verified the final Docker resource inventories, as recorded below.

## Docker environment

| Check | Status | Observation |
|---|---|---|
| `docker version` | PASS | Docker Desktop 4.101.0 with Linux/amd64 engine 29.10.1 on context `desktop-linux` |
| `docker info` | PASS | WSL2, overlay2, 20 CPUs, 31.2 GiB RAM, cgroupfs with cgroup v2 |
| `docker compose version` | PASS | v5.8.1 |
| `docker run --rm hello-world` | PASS | Linux image pulled and container returned exit 0. The probe's image was absent beforehand and was removed afterward. |
| Docker storage | PASS | The container root filesystem reported 948 GiB available before qualification. The Windows Docker host volume had approximately 85 GiB free. |
| systemd as container PID 1 | BLOCKED | Debian systemd 252.39-1~deb12u2 exited 255. With private `/run` and `/run/lock` tmpfs mounts, it reached cgroup initialization and failed to create `/init.scope` on the read-only cgroup filesystem. Probe containers were removed and verified by ownership label. |
| Existing isolated regression | PASS | `runuser -u redis-build -- bash -p tests/protected-mode-test.sh` exited 0 inside Debian. This is fixture and mocked dependency evidence. |

The sandboxed Windows Docker client could not access the Docker named pipe and configuration. The authorized Docker invocation connected to the already-running Linux engine.

The pre-probe engine inventory contained 0 containers, 3 default networks, 79 volumes and 31 images. After the Debian probe, the shared `debian:bookworm-slim` image was available for the harness. The base and shared build cache are retained.

## Redis runtime qualification

The sequential run is recorded under project `ghostbuster-redis-test-71fa31e82ac4f73ec6defd33`. The build invoked `sh scripts/build.sh VERSION` as UID 1000 with `MAKEFLAGS=-j4`. The download used `https://download.redis.io/releases/redis-VERSION.tar.gz`. Archive verification used the official release hash listing. [Redis release hashes](https://raw.githubusercontent.com/redis/redis-hashes/master/README)

Redis 8.12.2 matched SHA-256 `4e8d8d5d9922eff2357a1c091bf1dc88438c3cded5dd1a826b38d0a8dd667c00`. Compilation, both upstream test targets, and binary publication exited 0. The installed server, CLI and Sentinel reported 8.12.2. Both processes started from the production-generated configurations with verified listener addresses, process users and file permissions. All four authentication combinations passed. Private and wildcard binds with protected mode enabled denied non-loopback requests. The cache and RDB modes passed save, reload, stale snapshot, missing snapshot and restoration checks. The Redis protocol probe observed `LOADING` and subsequent `PONG` with and without authentication. Forced rotation with the production rule preserved log writing for both processes.

| Exact release | Archive SHA-256 | Compilation exit | Upstream Redis exit | Upstream Sentinel and publication |
|---|---|---:|---:|---|
| 5.0.0 | PASS `70c98b2d0640b2b73c9d8adb4df63bcb62bad34b788fe46d1634b6cf87dc99a4` | 2 | NOT TESTED | BLOCKED by compilation |
| 5.0.9 | PASS `53d0ae164cd33536c3d4b720ae9a128ea6166ebf04ff1add3b85f1242090cb85` | 0 | 2 | BLOCKED by upstream Redis suite |
| 6.0.0 | PASS `16d13ec1c3255206deb4818ed444dca6dda1482b551736f0033253c211b788fc` | 0 | 2 | BLOCKED by upstream Redis suite |
| 6.2.0 | PASS `67d624c25d962bd68aff8812a135df85bad07556b8825f3bcd5b522a9932dbca` | 0 | 2 | BLOCKED by upstream Redis suite |
| 7.4.12 | PASS `56588ee1648539556f2b6cf4e873e3734afbbe40fa952fec2fcd6b6d7dae2924` | 0 | 2 | BLOCKED by upstream Redis suite |
| 8.12.2 | PASS `4e8d8d5d9922eff2357a1c091bf1dc88438c3cded5dd1a826b38d0a8dd667c00` | 0 | 0 | PASS, both exit 0 |

The first run recorded four error markers each for 5.0.9 and 6.0.0 and two each for 6.2.0 and 7.4.12. No OOM state was reported. A new 6.0.0 run reproduced exit 2 and identified `tests/unit/bitfield.tcl` in project `5deffd3547408d8f00e2fdc9`. A new 7.4.12 run reproduced exit 2 and identified `tests/unit/type/hash-field-expire.tcl` in project `9e50b7243bf13a3565739751`. The investigation below records the exact assertions and diagnostic results.

The separate process diagnostics used verified real executables from those sources and ran the production configuration generators. They omitted production publication and its receipt. Redis 6.0.0 and 6.2.0 each completed the process suite with exit 0 in projects `8fb09d67aa03b6f0f8c191a7` and `f4b32af0b8ed39a222e4fb9e`. Each passed four authentication combinations, actual bind and protected-mode checks, manual snapshot creation and reload, and forced log rotation. The historical templates leave automatic save rules empty on 6.0.0 and retain `3600 1 300 100 60 10000` on 6.2.0. The harness corrected its initial 6.0.0 assertion to match the running server and upstream file-loading behavior. [Redis 6.0.0 startup](https://github.com/redis/redis/blob/6.0.0/src/server.c#L4716) · [Redis 6.2.0 config parsing](https://github.com/redis/redis/blob/6.2.0/src/config.c#L430-L447)

Redis 5.0.9 passed the corrected diagnostic process suite in project `97dcf2ecbfc49dd64b1253e4`, including all four authentication combinations and empty automatic save rules with manual RDB save and reload. For 5.0.0, project `4fe0a2add2c5d188e7747acd` reproduced the default compiler's `SDS_NOINIT` multiple-definition linker error. A disposable diagnostic build using `CFLAGS=-fcommon` and the subsequent process suite each exited 0. Both Sentinel credential-file options were rejected, while standalone Redis authentication worked. The normal build gate remains failed on the default toolchain. [GCC 10 porting guide](https://gcc.gnu.org/gcc-10/porting_to.html)

### Redis 8.12.2 HA measurements

Both authentication modes passed three-node replication, consistent reads, three-Sentinel discovery and quorum, replica recovery, Sentinel restart, and loss and restoration of quorum. Redis process loss, full primary container loss and network partition each led to promotion and client rediscovery. Before rejoining, the harness fenced the former primary and configured it as a replica of the promoted primary. The checks verified the rewritten Redis roles, Sentinel monitor endpoints and retained Sentinel IDs on disk. The Redis 8.12.2 runtime stage exited 0.

| Authentication | Primary fault | Detection (s) | Promotion (s) | Client interruption (s) | Replication restored (s) | Acknowledged writes missing |
|---|---|---:|---:|---:|---:|---:|
| Off | Redis process | 5 | 6 | 7 | 21 | 0 of 12 |
| Off | Container | Unobserved | 6 | 7 | 22 | 0 of 12 |
| Off | Network partition | 5 | 6 | 7 | 24 | 0 of 12 |
| Both services | Redis process | 4 | 5 | 6 | 20 | 0 of 12 |
| Both services | Container | Unobserved | 7 | 8 | 22 | 0 of 12 |
| Both services | Network partition | Unobserved | 7 | 7 | 23 | 0 of 12 |

The harness used a 3-second Sentinel detection threshold. Timings are whole-second observations in Docker, measured from fault initiation. Client interruption ends at the first successful Sentinel-discovered write. Three of the detection polls missed the transient down state. Write-loss counts apply to the 12 pre-fault synthetic acknowledgments per scenario. Redis replication is asynchronous, and the partition test used a single client on the surviving side.

### Redis 7.4.12 diagnostic HA measurements

The compiled-binary diagnostic project `0f59273fe7be6a85f5b507b7` passed the same process and HA checks with exit 0, including authentication, protected-mode behavior, cache/RDB recovery and log rotation. Detection uses the matching Sentinel event timestamp when available.

| Authentication | Primary fault | Detection (s) | Promotion (s) | Client interruption (s) | Replication restored (s) | Acknowledged writes missing |
|---|---|---:|---:|---:|---:|---:|
| Off | Redis process | 4 | 6 | 9 | 29 | 0 of 12 |
| Off | Container | 3 | 5 | 7 | 28 | 0 of 12 |
| Off | Network partition | 3 | 6 | 7 | 28 | 0 of 12 |
| Both services | Redis process | 3 | 9 | 10 | 27 | 0 of 12 |
| Both services | Container | 3 | 6 | 7 | 27 | 0 of 12 |
| Both services | Network partition | 3 | 8 | 10 | 28 | 0 of 12 |

### Runtime acceptance matrix

This matrix records completed evidence. Redis 5.0.0 and 5.0.9 were selected for Redis v5, 6.0.0 and 6.2.0 for v6, 7.4.12 for v7, and 8.12.2 for v8.

| Requirement | Redis v5 | Redis v6 | Redis v7 | Redis v8 | Evidence |
|---|---|---|---|---|---|
| Compilation | PASS (5.0.9), FAIL (5.0.0) | PASS | PASS | PASS | Default `make -C src all` |
| Upstream tests | FAIL (5.0.9), BLOCKED (5.0.0) | FAIL | FAIL | PASS | `make -C src test` and `make -C src test-sentinel` |
| Redis startup | PASS | PASS | PASS | PASS | Process identity, listener, permissions and PING |
| Sentinel startup | PASS | PASS | PASS | PASS | Process identity, listener, permissions and PING |
| Authentication | PASS within 5.0.0 limits | PASS | PASS | PASS | Four combinations where supported and missing/wrong credentials |
| Protected mode | PASS | PASS | PASS | PASS | Remote wildcard, loopback and private listeners |
| Persistence | PASS | PASS | PASS | PASS | Effective config, SAVE, stale/missing RDB and reload |
| Replication | NOT TESTED | NOT TESTED | PASS | PASS | One primary and two replicas with consistent data |
| Sentinel quorum | NOT TESTED | NOT TESTED | PASS | PASS | Discovery, quorum check, quorum loss and restoration |
| Automatic failover | NOT TESTED | NOT TESTED | PASS | PASS | Process, container and partition faults |
| Client rediscovery | NOT TESTED | NOT TESTED | PASS | PASS | Sentinel endpoints and resumed writes |
| Old-primary rejoin | NOT TESTED | NOT TESTED | PASS | PASS | Fenced recovery, restored replication and retained topology |
| Installation lifecycle | BLOCKED | BLOCKED | BLOCKED | BLOCKED | Systemd PID 1 could not initialize cgroups |
| Log rotation | PASS | PASS | PASS | PASS | Forced production rule and post-rotation writes |

Redis 5, 6 and 7 process PASS entries come from compiled-binary diagnostics. Their upstream gates and production publication statuses are listed separately above.

Disposable Linux VMs are still required for actual installer and uninstaller qualification, service readiness and ownership under systemd, boot activation, scheduled log rotation, retained-state reinstall, kernel tuning, THP and reboot. Production approval also requires three-VM GCE and GKE application validation and security, persistence and recovery policy approval.

## Upstream failure investigation

The four exact legacy releases compiled in the normal Debian 12 Docker workflow. All four default upstream Redis suites exited 2 before `make -C src test-sentinel` and binary publication. Redis 8.12.2 had already passed both test targets, publication, and Docker runtime qualification. The investigation reused that evidence.

### Commands and environment

The archived normal rerun used `bash tests/docker/run-tests.sh --build-only 7.4.12 6.2.0 6.0.0 5.0.9`, invoking `MAKEFLAGS=-j4 sh scripts/build.sh VERSION` as UID 1000. The production script used `make -C src all` and `make -C src test`. Sources were matched to the official Redis release SHA-256 index. The Linux amd64 Docker Desktop engine ran on WSL2 kernel 6.6.87.1 with a four-CPU quota and no explicit container memory cap. The toolchain was GCC 12.2.0 (`Debian 12.2.0-14+deb12u1`), glibc `2.36-9+deb12u15`, GNU Make 4.3 and Tcl 8.6.13. Redis used the release Makefile's `-O2 -g -ggdb` and bundled jemalloc. [Official release hashes](https://raw.githubusercontent.com/redis/redis-hashes/master/README)

The direct diagnostics used fresh verified archives. The comparison commands were `make -C src -j4 V=1 all` and `make -C src -j4 REDIS_CFLAGS=-fwrapv V=1 all`. The alternative full Redis test command was `make -C src -j4 REDIS_CFLAGS=-fwrapv test`. The verbose logs capture the actual `cc ... -O2 -g -ggdb ... -fwrapv ... -o bitops.o -c bitops.c` command and its default counterpart. The commands used `-std=c11` on 6.0.0 and `-std=c99` on 6.2.0 and 5.0.9. They ran directly against upstream sources, independently of `build.sh`. `-fwrapv` gives wrapping semantics to signed addition, subtraction and multiplication. It leaves full-width shifts outside those guarantees and can constrain optimizer transformations across the Redis compilation units that receive the flag. Compatibility beyond the measured cases and performance were unmeasured. No alternate compiler version was qualified. [GCC code generation options](https://gcc.gnu.org/onlinedocs/gcc/Code-Gen-Options.html)

### Redis 7.4.12 hash-field expiration

In `tests/unit/type/hash-field-expire.tcl`, `Active Expire - deletes hash that all its fields got expired (hashtable)` failed in setup at `assert_equal 1 [r HEXISTS hrand$h f$i]`. It expected `1` and got `0` immediately after assigning a random 70–99 ms TTL in a separate command. The failing command pair had no timestamps, so its actual elapsed time cannot be recovered. The subsequent timing probe measured server-bracketed elapsed time and returned `1` at 0.44–0.46 ms for a 70 ms TTL, `0` at 121.49–121.53 ms for a 70 ms TTL, and `1` at 121.71–121.73 ms for a 500 ms TTL. Active expiry later removed the final hash without another field read. By the first snapshot, the original container had throttled in 994 of 1,094 CPU periods. This establishes that throttling was present. The original pair's scheduling, Tcl and socket delays remain unmeasured. The evidence supports classifying this assertion as timing-sensitive and provides no evidence of premature expiry. The published hash index ended at 7.4.12 for the 7.4 series and the upstream `7.4` branch still had the same setup assertion when checked. [7.4.12 test](https://github.com/redis/redis/blob/7.4.12/tests/unit/type/hash-field-expire.tcl#L176-L197) · [7.4 branch test](https://github.com/redis/redis/blob/7.4/tests/unit/type/hash-field-expire.tcl)

### Signed BITFIELD overflow

`src/bitops.c:325`, `checkSignedBitfieldOverflow`, eagerly computes `int64_t maxincr = max-value` and `int64_t minincr = min-value`. `INT64_MAX - INT64_MIN` exceeds the signed range before branch selection in the observed case. A helper extracted from verified releases returned overflow status 0 at `gcc -O2` and detected overflow at `gcc -O2 -fwrapv`. The direct Redis builds confirm a command-level defect independent of the Ghostbuster build script. Redis 5.0.9 and 6.0.0 additionally shift a 64-bit mask by the field width in `getSignedBitfield` and in the signed wrap path. A shift by 64 is undefined at that width. Redis 6.2.0 already guards those shifts. [5.0.9 source](https://github.com/redis/redis/blob/5.0.9/src/bitops.c#L251-L370) · [6.0.0 source](https://github.com/redis/redis/blob/6.0.0/src/bitops.c#L251-L370) · [6.2.0 source](https://github.com/redis/redis/blob/6.2.0/src/bitops.c#L251-L377)

`tests/unit/bitfield.tcl` reported `OW not detected where needed: i64 -9223372036854775808+-9223372036854775808` on all three default builds. On 6.0.0, the wrap fuzz test also returned `9223372036854775807` where it expected `0`. The wire check used a disposable local server. For each overflow mode it issued `BITFIELD key OVERFLOW mode SET i64 0 -9223372036854775808`, `BITFIELD key GET i64 0`, `BITFIELD key OVERFLOW mode INCRBY i64 0 -9223372036854775808`, then `BITFIELD key GET i64 0`. Expected replies and stored values were RESP null and preserved minimum for `FAIL`, minimum and preserved minimum for `SAT`, and zero for both `WRAP` results. [BITFIELD protocol semantics](https://redis.io/docs/latest/commands/bitfield/)

Redis 6.2.8 and 6.0.17 contain the observed upper-bound correction. Redis 6.2.7 and 6.0.16 still use the old signed upper subtraction. The separate `i64` patch guards full-width shifts in both signed reads and wrap handling. Redis 6.0.20, 6.2.23 and 6.2.24 passed the boundary wire probe with the default compiler flags. The tested later 6.x code still uses signed subtraction for `minincr`, so the patch comparison is specific to the reproduced case. Upstream subsequently fixed the lower-bound computation separately. Redis 5.0.14 retains both original patterns and reproduced the default wire failure. [Upper-bound correction](https://github.com/redis/redis/commit/052e01e75df982d929821cdd704cf5c870cc757d) · [Full-width shift correction](https://github.com/redis/redis/commit/746297314f3c198a90ceab8462a40abd9fc69f26) · [5.0.14 source](https://github.com/redis/redis/blob/5.0.14/src/bitops.c#L325-L370) · [Later lower-bound fix](https://github.com/redis/redis/pull/15545)

#### Redis 5.0.9 suite and wire results

The full alternative Redis suite exited 0 once, in 140.9 seconds. The independent wire probe still returned `-1` for `GET i64` immediately after writing `INT64_MIN`, and after both `FAIL` and `SAT` preserved that value. A clean rebuild reproduced the discrepancy. A plain `GET` exposed `8000000000000000` before and after `FAIL` and `SAT`, which encodes `INT64_MIN`. The signed decoder gave the wrong answer. The unguarded `((uint64_t)-1) << bits` sign-extension expression in `getSignedBitfield` explains the observed `-1` on this build. The flag restored the measured overflow replies and left the signed readback defect reproducible. The full suite and its wire probe used `src/redis-server` from the same fresh tree. Its earlier binary hash was not retained. In the repeat the wire probe and unmodified Tcl BITFIELD unit used the same binary, whose hash was captured and verified after both.

The deterministic signed basics and saturation assertions use `i8`. The randomized `FAIL` test checks the presence of null replies, and the randomized `WRAP` test checks the final wrapped value. Those checks can pass when the signed `i64` initial read and preserved readback still return `-1`. The probe verifies each of those reads directly. The release is functionally unqualified under both compiler configurations. [5.0.9 upstream tests](https://github.com/redis/redis/blob/5.0.9/tests/unit/bitfield.tcl) · [5.0.9 command implementation](https://github.com/redis/redis/blob/5.0.9/src/bitops.c)

The independent decoder comparison wrote bytes with `redis-cli -s SOCKET --raw -x SET KEY`, verified the bytes with `redis-cli -s SOCKET --raw GET KEY`, then issued `redis-cli -s SOCKET --raw BITFIELD KEY GET i64 0`. Each case used a fresh synthetic key. The unsigned 64-bit accumulator contains the correct bits. The unguarded unsigned left shift by 64 in the negative-value sign-extension branch is undefined and accounts for the erroneous readback. Conversion from `uint64_t` to `int64_t` when the high bit is set is implementation-defined in these source versions. The guarded 6.2.0 implementation gives the expected two's-complement readback on the tested GCC target.

| Stored bytes | Expected signed `i64` value | 5.0.9 and 6.0.0, both flag settings | 6.2.0, both flag settings |
|---|---:|---:|---:|
| `8000000000000000` | −9223372036854775808 | −1 | −9223372036854775808 |
| `8000000000000001` | −9223372036854775807 | −1 | −9223372036854775807 |
| `fffffffffffffffe` | −2 | −1 | −2 |
| `ffffffffffffffff` | −1 | −1 | −1 |
| `0000000000000000` | 0 | 0 | 0 |
| `0000000000000001` | 1 | 1 | 1 |
| `7fffffffffffffff` | 9223372036854775807 | 9223372036854775807 | 9223372036854775807 |

The `i8` controls independently wrote `80`, `fe` and `7f` and expected −128, −2 and 127. The boundary run records the exact server path and SHA-256 per variant, verified release digests, verbose `bitops.c` build command and each decoded value. The same-binary `SET`/`INCRBY` comparison and this independent decoding check used separate disposable runs.

#### Full alternative Redis suite results

| Redis | Full `make -C src -j4 REDIS_CFLAGS=-fwrapv test` | What the retained output establishes |
|---|---|---|
| 6.2.0 | Exit 2 in the original run and in the capture repeat (1,416.3 s) | The repeated run completed 63/63 regular units, entered a solo phase and recorded the replica-buffer check passing. The filtered final log retained Make's underlying test exit 1. It did not retain an assertion or the solo subtest at exit. |
| 6.0.0 | Exit 2 (1,427.6 s) | The replica-buffer check passed. The filtered final log retained Make's underlying test exit 1. It did not retain a failed assertion or the subtest at exit. |
| 5.0.9 | Exit 0 (140.9 s) | The unmodified Redis suite passed once. The wire probe failed. |

Both 6.x releases have a 1,200-second no-progress watchdog. The runtimes and the observed 6.2.0 solo-phase stall support a watchdog explanation. Earlier log filtering omitted the watchdog state and raw logs were removed with the disposable container. The exact subtests at the end of the full runs remain unverified. In bounded follow-up diagnostics, `./runtest --single unit/bitfield --clients 1` passed with `-fwrapv` on both releases, and `./runtest --single unit/memefficiency --clients 1 --timeout 60` timed out after `Active defrag` and `Active defrag big keys` passed. The live Redis 6.0.0 report named `Active defrag big list` in progress. Running that subtest alone with `--timeout 35` and default flags also timed out on 6.2.0, and passed once on 6.0.0. The selected test expects completion and checks fragmentation, latency and data digest. The timeout provides no failed value from those assertions. Upstream later changed the bulk test client to drain replies in batches to avoid sockets blocking when both directions fill. The findings point to a separate test stall. They do not establish a new compiler-flag defect or a runtime defragmentation defect. The alternative runs did not establish Sentinel or GhostBuster runtime acceptance. [6.0.0 Tcl runner](https://github.com/redis/redis/blob/6.0.0/tests/test_helper.tcl) · [6.2.0 Tcl runner](https://github.com/redis/redis/blob/6.2.0/tests/test_helper.tcl) · [Upstream test socket fix](https://github.com/redis/redis/commit/5724eeced623df168e9d071a06cb13893775c5f5)

The case-insensitive application scan covered available source in GhostBuster `trunk`, `branches` and `poc`, and MorpheusFramework `trunk`. It found no explicit `BITFIELD`, `BITFIELD_RO`, typed `StringBitField`, or hash-field expiry calls. The GhostBuster common cache helpers use the Morpheus Redis abstractions for strings, hashes and sorted sets. Separately deployed clients, dynamically generated command strings and opaque dependency binaries are outside this static evidence. The prior 7.4.12 process and HA diagnostics passed. No affected GhostBuster call path was demonstrated.

### Redis 6.0.0 replica-buffer eviction

`tests/unit/maxmemory.tcl`, `replica buffer don't induce eviction`, failed at `assert {[$master dbsize] == 100}`. The primary returned a count other than 100. The original sanitized log recorded neither the number nor the counters at the assertion. The test fills 100 keys of about 100 kB, establishes replication, caps counted memory at the sampled baseline plus 20 KiB, stops the replica and sends 100,000 non-pipelined `SETRANGE` overwrites of 100 bytes. It uses `allkeys-random`, a 10 KiB backlog, replica buffer limits `100000000 100000000 300` and a 1,200-second replication timeout. Later assertions expect a replica output buffer above 2 MiB and a small change in non-replica/non-client memory. The original failure occurred before those assertions. [6.0.0 maxmemory test](https://github.com/redis/redis/blob/6.0.0/tests/unit/maxmemory.tcl)

`freeMemoryGetNotCountedMemory` excludes replica output buffers and configured AOF buffer overhead from eviction accounting. The test's 20 KiB allowance can also be consumed by ordinary client buffers and other counted allocations. Upstream commit `7d81f39222`, present in 6.2.2, increases the test allowance to 32 KiB after observing elevated `mem_clients_normal` in flaky runs. The commit concerns the test threshold. Redis 6.0.20 retains the 20 KiB allowance. The upstream correction, allocator activity, socket buffering and timing are relevant to test sensitivity. The original failure did not capture enough data to attribute it to one of them. The Docker run had no explicit memory cap and no OOM evidence. [6.0.0 eviction accounting](https://github.com/redis/redis/blob/6.0.0/src/evict.c) · [Upstream test stabilization](https://github.com/redis/redis/commit/7d81f39222360cf537f86f7c35111fbe53287885) · [6.0.20 maxmemory test](https://github.com/redis/redis/blob/6.0.20/tests/unit/maxmemory.tcl)

GhostBuster uses `maxmemory 16gb`, `maxmemory-policy volatile-ttl`, `repl-backlog-size 500mb`, `client-output-buffer-limit replica 1gb 512mb 120`, `repl-timeout 180`, and `repl-diskless-sync yes`. The upstream test uses a different policy, buffer limits and workload, and checks a primary key count during a deliberately stalled replica. It does not compare primary and replica data after recovery. The result supplies no evidence of replication corruption or a GhostBuster-specific HA defect. Redis 6.0.0’s GhostBuster runtime diagnostics were single-node and did not establish behavior under near-limit pressure with a slow replica. Any required legacy HA qualification should cover the original settings, key expiry policy, memory headroom, partial/full resync and failover under the expected workload. [Redis 6 template](../../templates/redis/redis_v6.conf) · [Redis eviction and buffer accounting](https://redis.io/docs/latest/develop/reference/eviction/)

#### Controlled eviction comparison

All four scenarios used verified Redis 6.0.0 source, GCC 12.2.0 with `-O2`, jemalloc 5.1.0, the four-CPU Docker quota, no explicit memory cap, and the same two-process test workload. The invocation was `./runtest --single unit/maxmemory --clients 1 --only "replica buffer don't induce eviction"`. The runs alternated scenario order and used six repetitions each. A and C used the original 20 KiB allowance and unchanged assertion. B and D substituted 32 KiB in a temporary extracted test file and restored the original bytes after each run. All four used the same observer. The first collector run was stopped and cleaned up after an instrumentation error. It is recorded in the evidence and excluded from the corrected, complete 24-trial comparison.

| Redis | Flags | Headroom | Executions | Passes | Failures | Expected keys | Actual keys | Replica output buffer at assertion | Conclusion |
|---|---|---:|---:|---:|---:|---:|---:|---:|---|
| 6.0.0 A | Default | 20 KiB | 6 | 6 | 0 | 100 | 100 each | 12,363,912 B | Original threshold held |
| 6.0.0 B | Default | 32 KiB | 6 | 6 | 0 | 100 | 100 each | 12,363,912 B | Diagnostic threshold held |
| 6.0.0 C | `-fwrapv` | 20 KiB | 6 | 6 | 0 | 100 | 100 each | 12,363,912 B | Original threshold held |
| 6.0.0 D | `-fwrapv` | 32 KiB | 6 | 6 | 0 | 100 | 100 each | 12,363,912 B | Diagnostic threshold held |

The collector captured three phases for each trial. It observed the exact upstream `DBSIZE` reply, then collected primary `INFO ALL` and `CLIENT LIST`. It additionally verified policy with `CONFIG GET maxmemory-policy` before writes, sampled `DBSIZE` before and after the test workload, and read container cgroup counters. The single upstream replica was online at the assertion and the test explicitly disconnected it after the assertion. Reported buffers went from zero to 12,363,912 bytes (`omem`) and the excluded value matched it in every trial. Counted memory stayed 20,400 bytes below the cap in A/C and 32,688 bytes below it in B/D. Counted memory moved just 48 bytes between the sampled before and assertion phases. All 24 trials recorded zero evictions, and the excluded memory returned to zero after the test killed the replica connection. Redis reported an effective 16,384-byte backlog, which filled from zero to capacity. The primary offset grew from zero to about 14.4 million while the stopped replica's acknowledged offset stayed zero. RSS, peak, allocator statistics, both offsets, connection state, CPU and memory samples are retained for all trials. The sampled cgroup peak was 500,064,256 bytes and all sampled OOM counters were zero.

The added commands can affect client buffers or timing. They used the existing primary connection and ran outside the overwrite loop. Separate uninstrumented Redis 6.0.0 runs of `./runtest --single unit/maxmemory --clients 1` passed twice at 20 KiB with default flags. With `-fwrapv`, one passed and one exited 1 after about 1,204 seconds without a retained assertion. The alternative full run passed the named replica-buffer assertion. Redis 6.0.20 and 6.2.24 each passed two uninstrumented focused runs with their respective released thresholds. These results leave the original key-count failure unresolved. The 32 KiB change is relevant to the test's susceptibility to ordinary counted allocations, and the comparison did not show that the extra headroom was needed in this environment. Allocator and CPU limits were held fixed, so their causal effect remains untested.

In GhostBuster, `volatile-ttl` restricts eviction candidates to keys with TTLs. Replica output buffers can raise process memory outside the counted eviction threshold. Replica output limits and timeout can disconnect slow replicas, and a retained backlog can allow partial resync when the replica reconnects. Missing history can require diskless full resync. These can affect latency and promotion readiness under load. The controlled test established the observed buffer exclusion and key retention while the replica was paused. It did not exercise these deployment outcomes or justify changing the accepted limits.

### Protocol comparison and qualification decision

In the table, `MIN` is `-9223372036854775808` and `MAX` is `9223372036854775807`. `S/G/I/G` denotes the four BITFIELD commands described above. The intermediate plain `GET` confirmed that every `SET i64` stored `8000000000000000`. Response entries show the initial read followed by the `increment reply / final signed read` pairs for `FAIL`, `SAT` and `WRAP`.

| Redis | Compiler flags | Command sequence | Encoded value after SET | Expected response | Actual response | Binary SHA-256 | Status |
|---|---|---|---|---|---|---|---|
| 5.0.9 | Default | S/G/I/G | `8000000000000000` | MIN, null/MIN, MIN/MIN, 0/0 | −1, MAX/MAX in all three modes | `d3281207208124d5b8abc01aac6b4835c878fd270dc1395d216624f9bba17729` | FAIL |
| 5.0.9 | `-fwrapv` | S/G/I/G | `8000000000000000` | MIN, null/MIN, MIN/MIN, 0/0 | −1, null/−1, MIN/−1, 0/0 | `5c0001f69b8171142aacb3d103fdf62f0ce53a748bb47e752b922ab2a743ae42` | FAIL |
| 6.0.0 | Default | S/G/I/G | `8000000000000000` | MIN, null/MIN, MIN/MIN, 0/0 | −1, MAX/MAX in all three modes | `0611395abb7bd98532d9295c2569bc6fc095d2e5221b62e6929f974271400663` | FAIL |
| 6.0.0 | `-fwrapv` | S/G/I/G | `8000000000000000` | MIN, null/MIN, MIN/MIN, 0/0 | −1, null/−1, MIN/−1, 0/0 | `1468c71d45dbd30b220733bd1887a1368ed91db11c56742be45e96da14cb938d` | FAIL |
| 6.2.0 | Default | S/G/I/G | `8000000000000000` | MIN, null/MIN, MIN/MIN, 0/0 | MIN, 0/0 in all three modes | `5faab24563a39ea3cbc18af02c8cf16739ef3f3e9039ce703b7a922c7655ab3c` | FAIL |
| 6.2.0 | `-fwrapv` | S/G/I/G | `8000000000000000` | MIN, null/MIN, MIN/MIN, 0/0 | MIN, null/MIN, MIN/MIN, 0/0 | `ce7bd1bd68fc280b160ca2b293c46a438502622999a4bc0752ba904a11971da2` | PASS for this probe |

| Redis | Failed test | Confirmed root cause | Functional impact | Diagnostic result | Proposed resolution | Action required |
|---|---|---|---|---|---|---|
| 7.4.12 | Hash-field active-expiry setup `HEXISTS` | Original command timing is unknown. A short cross-command TTL and measured CPU throttling support a timing explanation. | No premature expiry observed. No affected application path found. | Timestamped probe and earlier process/HA checks passed. | Continue with the qualified 8.12.2 path. Requalify a 7.4 release only for an explicit requirement. | Document the failed gate. |
| 6.2.0 | Signed BITFIELD overflow fuzzing | Undefined signed bound subtraction under GCC `-O2` | Incorrect Redis replies and mutation in the reproduced case. Application usage unobserved. | Flag passes focused Tcl and wire checks. Full alternative suite exits 2. | If Redis 6.2 is required, qualify 6.2.24 with default flags. | Document the failed gate. |
| 6.0.0 | Signed BITFIELD overflow and wrap fuzzing. Replica-buffer key count. | Undefined signed bound subtraction and full-width shifts. Original eviction root cause unresolved. | Incorrect signed 64-bit reads and default overflow results. HA impact from eviction unverified. | Flag passes BITFIELD unit and still fails the wire check. All 24 controlled eviction trials pass. Full alternative suite exits 2. | Prefer 8.12.2. Redis 6.0.20 demonstrates the BITFIELD correction and remains a diagnostic legacy point of comparison. | Document the failed gate. |
| 5.0.9 | Signed BITFIELD overflow and wrap fuzzing | Undefined signed bound subtraction and full-width shifts | Incorrect signed 64-bit reads and default overflow results. Application usage unobserved. | Flag passes the full upstream Redis suite once and fails wire correctness on the same build. 5.0.14 still fails the default wire check. | Prefer 8.12.2. Defer exact Redis 5 compatibility work pending a deployment requirement. | Document the failed gate. |

| Redis | Default upstream Redis suite | Alternative compiler suite | Protocol correctness | Normal publication | Qualification status |
|---|---|---|---|---|---|
| 8.12.2 | PASS | N/A | Prior runtime protocol checks PASS | PASS | Docker qualified. Linux VM and deployment acceptance tracked separately. |
| 7.4.12 | FAIL, exit 2 | NOT TESTED | Hash-expiry timing probe PASS | Blocked | Unqualified. Diagnostic runtime and HA checks passed. |
| 6.2.0 | FAIL, exit 2 | FAIL, exit 2 | Default FAIL, `-fwrapv` boundary probe PASS | Blocked | Unqualified |
| 6.0.0 | FAIL, exit 2 | FAIL, exit 2 | Both FAIL | Blocked | Unqualified |
| 5.0.9 | FAIL, exit 2 | PASS once | Both FAIL | Blocked | Functionally unqualified |

| Issue | Classification | Evidence | Impact on GhostBuster | Action required |
|---|---|---|---|---|
| 7.4.12 hash expiry | Timing-sensitive upstream assertion is the supported explanation. Original elapsed time is unknown. | Correct behavior before and after the deadline in instrumented probe. | No affected call path found. | Document failed default gate. |
| 5.0.9, 6.0.0 and 6.2.0 signed arithmetic overflow | Upstream functional defect exposed by GCC optimization. | Isolated helper, default Tcl fuzz checks, and default wire failure. | Available source contains no explicit BITFIELD calls. Usage by other clients is unknown. | Prefer a qualified upstream release. |
| 5.0.9 and 6.0.0 signed 64-bit decoding | Separate upstream functional defect from sign extension using a full-width shift. | Independently verified stored bytes yield incorrect signed reads under both flag settings. | Same application evidence limit as arithmetic overflow. | Withhold qualification of the exact releases. |
| 6.0.0 replica-buffer eviction | Unresolved original upstream assertion. Test-headroom sensitivity is credible. | 24 no-eviction runs and matching replica buffer exclusion. | Near-limit behavior of intended legacy HA topology remains unverified. | Document the limitation. |

The simplest option for all four historical versions is to retain the existing fail-fast gate and record exact-version results. Redis 7.4.12 has no verified released patch for its particular timing assertion. Redis 6.2.24 avoids the flag for the reproduced BITFIELD operation and is the strongest v6 candidate tested if v6 is required. Redis 6.0.20 avoids the flag for that operation and still has the earlier eviction test threshold. Redis 5.0.14 reproduced the Redis 5 failure. A compatible alternate compiler would require a deployment need and full qualification. The observed flag and a maintained source patch add no supported deployment path. Redis 7.4 and 6.2 are upstream-supported series at this assessment date, with listed EOL dates of December 1, 2029 and April 1, 2027. [Redis Open Source version lifecycle](https://redis.io/docs/latest/operate/oss_and_stack/install/version-mgmt/)

The investigation calls for qualification documentation in `README.md`, `Redis-Setup-Reference.html`, and this report. It identifies no changes required for `build.sh`, either configuration generator, installation and removal scripts, Redis or Sentinel templates, or the production Docker harness. The observer ran in a disposable copy of the harness. The existing build, Sentinel and publication gates remain applicable. Further legacy qualification requires a confirmed deployment need.

Investigation evidence is retained under `.codex-work/redis-upstream-investigation/results/`. The default rerun ends in `92416e3a5a1cd1dbc5ed1c6e`. The historical timing and compiler probe ends in `cbdd30186047492d94c4ebb9`. The alternative suites and later-release comparisons end in `c1831024faa4ee67c19f80a7` and `93949d3e3a901018b293bd96`. The corrected eviction matrix ends in `a91ab4c3bfec145d235617f7`. The same-binary protocol and solo-test audit ends in `66076e9013fa445021a85b81`. The independent signed decoding run ends in `a5d6c49f02565ce3499d82b0` and contains all 60 cases. Its initial invocation stopped because a runner argument was missing. That run, ending in `484945490cad55a8e9c7c74c`, was cleaned up before the corrected execution.

Final live inspection verified zero containers, networks, volumes and images by exact ownership label for the seven investigation runs, including the aborted collector and decoder runs. Every per-run image tag was absent and each `owned-after-cleanup` inventory was empty. The first fresh run's before and final run's after inventories matched exactly across containers, networks, volumes, image IDs and image tags. The run removed temporary builds, synthetic data and upstream test copies with the disposable containers. Local scratch helpers were removed after use. Sanitized logs, unrelated Docker resources, shared base images and shared build caches were preserved. No global prune was run. This investigation involved one agent and documentation changes, so separate design and implementation review stages were skipped.

### Docker closure and Linux VM handover

Docker qualification is closed for Redis 8.12.2. The four historical target releases remain unqualified. A separate documentation reviewer checked qualification status, unresolved findings, publication gates, retained cleanup evidence and SVN scope. The closure clarified that Redis 7.4.12 had no alternate suite run and distinguished an earlier sandboxed Docker access failure from the completed investigation. All 17 active production scripts and templates match the investigation baseline copies by SHA-256. Existing SVN changes were preserved. No SVN commit or further Docker run was needed.

Redis 8.12.2 Linux VM qualification is pending an authorized disposable VM. The current host's WSL inventory showed only Docker Desktop and Hyper-V enumeration was denied. After the VM checks, qualify the intended three-VM GCE topology with one primary, two replicas, Redis on `3001`, and Sentinel on `30001` with quorum two. Validate GKE connectivity, observed source addresses, failover and rejoin, application interruption, and acknowledged-write loss. Docker timings and sampled write retention establish no production recovery guarantees. Production approval is pending those checks and security, encryption, persistence and recovery policy approvals.

## Cleanup exercises

The full inventories and sanitized logs are under `.codex-work/redis-docker/results/`. Project names in the table use the prefix `ghostbuster-redis-test-`.

| Exercise | Project suffix | Original exit | Cleanup |
|---|---|---:|---|
| Successful Linux and network smoke | `cd0ea3a2fde4c0e2f8ea46bd`, `8266ecef12e1d0755dc137c8` | 0 | PASS |
| Compose failure after creating a node and its network | `d301baad29eb572e5d9b366d` | 1 | PASS |
| Build failure downloading an intentionally nonexistent release | `4cff88bb7249a8f5055a2711`, `0e3d6415360498f6675f46ba` | 8 | PASS |
| Runtime failure after intentionally stopping a verified Redis 7.4.12 process before its remote PING assertion | `bf95dda4da934d74633de380` | 1 | PASS |
| SIGTERM during Redis 5.0.9 compilation | `547997d46c43b3862ed0b23f` | 143 | PASS |
| SIGINT during Redis 5.0.0 compilation | `2ab923e8d4b7a97e0c387d18` | 130 | PASS |
| Repeated cleanup after SIGTERM | `547997d46c43b3862ed0b23f` | 0 twice | PASS |
| Docker Desktop stopped during the first qualification | `8ea0ba2df32df263bc3e13ba` | No final exit recorded | Automatic cleanup could not be verified. After Desktop restarted, project-scoped recovery removed the one container, one network and one custom image and verified zero owned resources. |
| Final runner with a separately owned test network retired between inventories | `d7e98112367e35824582cee0` | 0 | PASS |

Each completed automatic cleanup exercise verified preservation of the baseline inventories, including the concurrent Redis 8.12.2 project. The 8.12.2 archive digest and compilation passed before Desktop stopped. The upstream suite had started and had no recorded completion from that run.

| Resource | Before controlled runtime failure | Created by that run | Remaining run-owned | Status |
|---|---:|---:|---:|---|
| Containers | 9 | 3 | 0 | PASS |
| Networks | 11 | 2 | 0 | PASS |
| Volumes | 79 | 0 | 0 | PASS |
| Custom images | 37 total images | 1 | 0 | PASS |
| Temporary binaries and copied test helpers | 0 run-owned | In disposable containers | 0 | PASS |
| Synthetic credentials | 0 run-owned | In disposable containers | 0 | PASS |

The controlled runtime failure retained the exact failed assertion, per-container state and exit 1. All baseline resource IDs and image tags were preserved. Other active qualification projects added resources during the run.

Several overlapping diagnostic runs recorded an overall exit 125 after independently verifying zero owned resources. In particular, the successful 5.0.9, 6.0.0 and 7.4.12 process stages each recorded exit 0, then the earlier comparison treated IDs retired by concurrent qualification projects as unexplained losses. The final runner records the concurrent baseline separately. The controlled overlap verified that it preserves exit 0 for a recorded concurrent change and still verifies exact current-project ownership. Snapshots are sequential and an unexplained disappearance still fails verification.

The final engine audit matched the qualification baseline exactly: 0 containers, 3 networks, 79 volumes, 32 image IDs and 41 image tags. No run-labeled resources or systemd probe containers remained. The shared Debian base and build cache remained available. All temporary verification scripts, source trees, test data and synthetic credentials were removed. The retained evidence consists of sanitized reports and inventories.

## Review and SVN scope

The planner designed the disposable build and runtime topology. The harness and runtime implementers wrote the runner, Compose environment, build instrumentation and process tests. A separate reviewer approved the design and reviewed the implementation and cleanup evidence. The review led to exact image-ID removal with an alias guard, signal-safe report logging, failure diagnostics before container removal, and PID verification under the service user. The review checked the cleanup paths for deletion of unrelated resources. Bash syntax and Python parsing passed.

The task scheduled the Docker harness, guide and this report for SVN addition. The installation README links to the guide and the HTML reference links to the qualification results. Sanitized run logs and inventories remain unversioned. The pre-existing installation, reference and template work was preserved. Production approval remains pending.

In the follow-up, a separate reviewer approved the existing harness and cleanup design on static inspection and retained evidence. The reviewer found no Critical or High issues. Cleanup checks the engine ID and the exact run label, deletes containers and networks by ID, and checks image aliases before removal. The guide now distinguishes the one-off compiled-binary diagnostics from the reusable build-gated test path and specifies the scope of the smoke test. The follow-up updated only the Docker guide and this report. `svn status` confirmed the existing change scope. The sandbox denied writes to the SVN administrative temporary directory required by `svn diff --summarize`.
