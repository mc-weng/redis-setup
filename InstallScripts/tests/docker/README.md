# Docker runtime tests

Use a Docker Linux engine with the Docker Compose plugin and Bash. On Windows, use Git Bash with Docker Desktop in Linux container mode. The harness copies the working tree's scripts and templates into a root-owned Debian Bookworm image and normalizes shell line endings there.

Plan for at least 4 CPU cores, 8 GiB of Docker memory, and 10 GiB of free Docker storage for one sequential run. Fresh Redis 7/8 instances use 70% of Linux host `MemTotal` unless given `--maxmemory SIZE`. The detected RAM may exceed the container limit. Redis 5/6 retain their 16 GiB setting. Allow for the 500 MiB replication backlog and use small datasets. The engine needs access to Debian repositories, Docker Hub, Redis downloads, and the official Redis digest list on GitHub.

The Redis 7/8 persistence checks compare cache mode with the node's detected RAM and RDB mode with an explicit `4gb` limit. Both verify the initial `volatile-ttl` policy, change the limit and policy, run `CONFIG REWRITE`, then check the effective values and save settings after a Redis process restart. These checks use isolated processes without systemd or a VM reboot.

The Dockerfile uses the [VM package list](../../README.md) plus `procps` for process checks, `python3` for test credentials and RESP probes, and `sudo` for build publication. It also includes `systemd`, but Compose starts the processes directly. The build wrapper captures compiler output, so a successful Make stage can hide missing-tool warnings.

From `InstallScripts`, run the ACL qualification targets explicitly. The historical default list omits 7.2.17.

~~~bash
bash tests/docker/run-tests.sh 7.2.17 8.12.2
~~~

Other supported invocations

~~~bash
bash tests/docker/run-tests.sh
bash tests/docker/run-tests.sh 8.12.2
bash tests/docker/run-tests.sh --build-only 7.4.12
bash tests/docker/run-tests.sh --smoke
~~~

The default exact releases are 8.12.2, 7.4.12, 6.0.0, 6.2.0, 5.0.9 and 5.0.0. Each release gets a fresh build container with external network access. The harness invokes the production `build.sh` as an unprivileged user. The build must verify the archive against the [official Redis SHA-256 manifest](https://raw.githubusercontent.com/redis/redis-hashes/master/README). The harness checks actual compilation, both upstream suites and a `passed` receipt, then exercises repeat-build reuse and installer trust checks.

The [operator build](../../README.md) accepts `sh ./scripts/build.sh 8.12.2 --skip-tests` to skip both upstream suites. This produces unqualified binaries on a fresh host. Run the same command without the flag to rebuild and test them. Docker qualification always requires both suites, including in `--build-only` mode. A successful installation or an earlier Docker run cannot qualify a different build.

The full run starts runtime checks for a release after its production build and binary publication succeed. A failed release records the failed stage and exit status, and the runner proceeds to the next release. The compiled-binary diagnostics in the qualification report were separate runs. They are unavailable as a mode of `run-tests.sh`. Run the isolated regression separately on Linux from `InstallScripts` with `bash -p tests/protected-mode-test.sh`.

The runtime suite sends traffic from a client on an internal network to Redis and Sentinel running as distinct unprivileged users. For 8.12.2 and 7.2.17 the HA topology adds two replicas and uses three Sentinels at stable private addresses. Redis uses TCP 3001 and Sentinel uses TCP 30001 with quorum two. The HA suite checks A–I for discovery, authentication, quorum and replication. A, D, E and G also exercise replica recovery, quorum loss, process loss, container loss and partition. Metric labels identify the management connections. The timed recovery write uses the application role in E and G and the discovery query uses anonymous selectors in E and the Sentinel client role in G. It sets Sentinel's failure detection threshold to 3 seconds for bounded test runs. The harness creates synthetic credentials at runtime under private paths and sends passwords over stdin where needed. Service ports remain inside the test network. The smoke command checks private-network attachment, filesystem capacity, the container's cgroup view and cleanup. The full run checks protocol connectivity.

The Compose suite covers generated service configurations. It does not invoke the rotation controller or a real systemd manager. Run the controller tests separately on an isolated Linux host from the workspace root (the recovery fixture checks root-only journal permissions).

~~~bash
python3 -B PasswordRotation/tests/cli-test.py
sudo python3 -B PasswordRotation/tests/recovery-test.py
~~~

## Post-installation HA check

~~~text
sh ./scripts/test-ha.sh <master-name> <node1-ip> <node2-ip> <node3-ip> [options]
~~~

Replace the angle-bracket placeholders with actual values. The first health-check argument must exactly match the name configured by `install-sentinel.sh` on all three Sentinels. Use ASCII letters, digits, dots, underscores or hyphens. `MyRedisHA` is an example. A missing or invalid name exits 2. An unknown group exits 1 before any writes, even if another group is healthy.

For a running three-node deployment, use the [operator check](../../README.md#post-installation-ha-check) from an authorized client with access to all six endpoints. From `InstallScripts`, substitute the actual node IPv4 addresses. These examples assume open access on an isolated network. For password or ACL setups use the protected file options in the linked guide.

~~~bash
sh ./scripts/test-ha.sh MyRedisHA 10.0.0.11 10.0.0.12 10.0.0.13
sh ./scripts/test-ha.sh MyRedisHA 10.0.0.11 10.0.0.12 10.0.0.13 --write-test
~~~

The standard HA workload uses `MyRedisHA` and omits `--acl-prefix` so fresh ACL installations exercise the `redis` default. The workload uses `redis-app` with `redis:synthetic:*` and `redis-sentinel-client` for discovery. For a functional check against these fixtures, supply the operator and application files from the linked guide and omit the prefix. Read-only checks do not take a prefix. The protected-mode regression suite retains explicit legacy and custom prefix coverage.

The first command is read-only. The second checks application writes, replication, expiration and cleanup. Neither starts containers or injects faults. Use the normal tested build for qualification. A successful snapshot after either build mode leaves upstream test status and all existing HA acceptance gates unchanged.

## Results and cleanup

The runner generates a 24-character lowercase hexadecimal run ID. It prints the Compose project `redis-setup-test-<run-id>` and the workspace report directory `.codex-work/redis-docker/results/redis-setup-test-<run-id>/`. The image is `redis-setup-test-<run-id>:tools`. Build and runtime statuses refer to the exact release printed in each report. HA timings use bounded polls and, when available, the matching Sentinel detection event timestamp. The acknowledged-write loss measurement applies to the synthetic sequence acknowledged before each fault. Redis replication is asynchronous. See [the qualification results](RESULTS.md) for the recorded run.

Exit and catchable interruption trigger run-scoped cleanup. Containers, network state, data, credentials and the custom image are disposable. The shared Debian base and Docker build cache may be retained. A cleanup error produces a failure status alongside the original test result. A host crash, an unavailable engine or SIGKILL can leave resources behind. After the affected runner has terminated, restore access to the recorded Docker context and run the following command from `InstallScripts` with the affected project ID:

~~~bash
bash tests/docker/run-tests.sh --cleanup redis-setup-test-RUN_ID
~~~

The recovery command checks the recorded engine ID and removes resources with the exact run label. To inspect ownership directly, set `context` and `project` to the values from the run report:

~~~bash
docker --context "$context" ps -a --filter "label=org.redis-setup.redis-test.run=$project"
docker --context "$context" network ls --filter "label=org.redis-setup.redis-test.run=$project"
docker --context "$context" volume ls --filter "label=org.redis-setup.redis-test.run=$project"
docker --context "$context" image ls --filter "label=org.redis-setup.redis-test.run=$project"
~~~

## Qualification levels

| Level | Evidence |
|---|---|
| Static validation | Syntax or source inspection |
| Isolated regression | Fixtures and mocked dependencies in `tests/protected-mode-test.sh` |
| Redis runtime | Actual binaries, generated configurations and protocol behavior |
| Docker HA | Actual replication and failover across Linux containers |
| Docker systemd | Actual installers, uninstallers and systemd service management |
| Linux VM | Systemd lifecycle, log rotation, kernel tuning, reboot and recovery |
| GCE and GKE | Real three-VM topology, firewall paths and application connectivity |

The default harness launches processes from the generated configurations and invokes the production logrotate rule directly. On Docker Desktop with WSL2, systemd reached cgroup initialization with private tmpfs mounts and exited because the cgroup filesystem was read-only. Installer lifecycle, unit readiness checks, boot activation and scheduled log rotation remain Linux systemd VM qualification. Host kernel tuning and reboot validation also belong on disposable VMs.
