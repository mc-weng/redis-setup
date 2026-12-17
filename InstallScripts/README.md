# Redis Setup

[Fresh installation](#fresh-installation) · [Refresh scripts](#2-copy-the-installation-files) · [Install Redis](#6-install-redis) · [Install Sentinel](#7-install-sentinel) · [Authentication](#authentication) · [Troubleshooting](#troubleshooting) · [Service management](#service-management) · [Restore](#uninstallation-and-restoration)

## Fresh installation

Use Bash on a Debian or Ubuntu VM with systemd and sudo. Run one exact Redis release (5–8) per VM. Stop on any error.

**Choose your deployment first.** For three nodes, complete Steps 1–5 on each VM. Replace the example addresses with your own. Restrict ingress and egress to approved clients, peers and management hosts before starting either service. Never expose ports 3001 or 30001 publicly. For a single isolated VM, choose the loopback commands in Steps 6–7.

**Three-node addressing.** Prefer a private network and reserved static IPs. The installers accept IPv4 and IPv6 without subnet restrictions. Replicas can follow a hostname on Redis 5–8. Sentinel can monitor a hostname from Redis 6.2. Password rotation requires its supported IPv4 topology throughout.

For hostnames, ensure fast, reliable resolution on every VM. Optionally check that the name resolves to the intended primary.

~~~bash
getent ahosts redis-primary.internal
~~~

### 1. Install prerequisites

On each VM, confirm PID 1 is systemd and allow outbound HTTPS to download.redis.io and raw.githubusercontent.com. Provide space for compilation and tests on an executable `/tmp`.

~~~bash
sudo apt update &&
sudo apt install -y build-essential tcl wget ca-certificates iproute2 logrotate pkg-config \
  coreutils util-linux procps passwd tar gzip diffutils findutils
~~~

### 2. Copy the installation files

Use your preferred secure transfer method. Copy the latest reviewed `scripts/` and `templates/` from the same release into a private `$HOME/InstallScripts/` on the VM. Verify the source, use Linux line endings and exclude symlinks, generated files, credentials, logs and operational state.

For a refresh, keep the clean, reviewed copy unchanged. Use a filesystem that supports directory renames under `/opt`. Skip to [Step 4](#4-prepare-or-refresh-installation-scripts). Wait for paused operations to finish and leave the old directory in every shell before replacement. Stop after Step 4 and run `cd -P /opt/InstallScripts` in each session before resuming work.

### 3. Build Redis

As your normal login user, run the tested build. It verifies the archive checksum and uses sudo only to publish the binaries. Use `build.sh MAJOR.MINOR.PATCH [--skip-tests]` for Redis 5, 6, 7 or 8, or `build.sh --help` for usage.

~~~bash
cd -P "$HOME/InstallScripts" &&
sh ./scripts/build.sh 8.12.2
~~~

Expect both upstream suites to pass or a tested build of the same version to be reused. For a scripts-only update, go directly to [step 4](#4-prepare-or-refresh-installation-scripts).

**Optional alternative.** Use this instead of the standard command only if you accept an unqualified new build. It never upgrades a skipped result to passed. To qualify a skipped or unknown build, run the standard command for the installed version.

~~~bash
cd -P "$HOME/InstallScripts" &&
sh ./scripts/build.sh 8.12.2 --skip-tests
~~~

### 4. Prepare or Refresh Installation Scripts

Copying a reviewed release into `$HOME/InstallScripts` leaves `/opt/InstallScripts` unchanged until you run this step. For a scripts-only refresh, follow Steps 2 and 4 only.

Before refreshing, pause all build, installation, removal, configuration generation, refresh, rotation and migration operations. Wait for them to finish and leave the old directory in every shell. Running Redis and Sentinel services may remain active.

Run as your normal login user.

~~~bash
cd -P "$HOME/InstallScripts" &&
sh ./scripts/prepare.sh
~~~

Each successful refresh keeps the preceding workspace in `/opt/InstallScripts.backup/previous`. After `Ready`, run `cd -P /opt/InstallScripts` in each maintenance shell. See Troubleshooting for exceptions and recovery.

Expected output:

~~~text
Ready: /opt/InstallScripts
~~~

Existing Redis binaries, configurations and data remain unchanged. No rebuild is required for a scripts-only refresh.

Successful preparation does not validate the Redis binary publication.

### 5. Optimize the operating system

Run on each VM approved for host-wide memory and network tuning. This also enables the transparent huge page settings at boot.

~~~bash
cd -P /opt/InstallScripts &&
sudo sh ./scripts/optimize_os.sh
~~~

### 6. Install Redis

Choose one Redis 7/8 example per fresh instance. For a single VM, use loopback and skip replication. On Redis 5/6, omit `--maxmemory` and `--persistence` and use open or shared-password mode.

**Before starting**, substitute your addresses and restrict access. The password-free commands listen on all IPv4 interfaces without protected mode. Any reachable client can issue commands. Use only on an isolated, firewalled network. For networked Redis 7/8, use the [ACL examples](#authentication).

**Primary — run on `10.0.0.11`.**

~~~bash
cd -P /opt/InstallScripts &&
sudo sh ./scripts/install-redis.sh 3001 --bind 0.0.0.0 --maxmemory 4gb --persistence=cache
~~~

<a name="verify-primary-connectivity"></a>

**Verify connectivity — run on both replica VMs.** Choose one command. Use the same IP or hostname for `PING` and installation.

~~~bash
/usr/local/bin/redis-cli -h 10.0.0.11 -p 3001 PING
~~~

~~~bash
/usr/local/bin/redis-cli -h redis-primary.internal -p 3001 PING
~~~

Expected output: `PONG`

For authenticated Redis, use the appropriate credentials. See [Authentication](#authentication).

**Proceed only when both replica VMs return `PONG` without authentication errors.** If authentication fails, stop even if `PONG` follows. See [Troubleshooting](#troubleshooting) for any failure.

**Replica — run on `10.0.0.12` and `10.0.0.13`.** Run the command that matches your connectivity check.

~~~bash
cd -P /opt/InstallScripts &&
sudo sh ./scripts/install-redis.sh 3001 "slaveof 10.0.0.11 3001" --bind 0.0.0.0 --maxmemory 4gb --persistence=cache
~~~

~~~bash
cd -P /opt/InstallScripts &&
sudo sh ./scripts/install-redis.sh 3001 "slaveof redis-primary.internal 3001" --bind 0.0.0.0 --maxmemory 4gb --persistence=cache
~~~

Both `slaveof` and `replicaof` are supported. Redis resolves the supplied name.

**Single-VM test** — listen only on loopback.

~~~bash
cd -P /opt/InstallScripts &&
sudo sh ./scripts/install-redis.sh 3001 --bind 127.0.0.1 --persistence=cache
~~~

#### Redis installation options

Use `install-redis.sh PORT ["slaveof HOST PORT"] [options]`. Supply each option once, using the spaces or equals signs shown. The same fresh arguments work with `gen-redis-settings.sh`.

| Argument or setting | Default | When to use it |
|---|---|---|
| `PORT` | Required | Listener port, for example `3001`. |
| `"slaveof HOST PORT"` or `"replicaof HOST PORT"` | Primary | For a replica, supply one quoted argument immediately after `PORT`. Use the upstream primary’s IP or hostname and port. |
| `--bind IP` | `0.0.0.0` | One local IPv4 or IPv6 literal. Use `127.0.0.1` or `::1` for loopback, `0.0.0.0` for all IPv4 interfaces or `::` for all IPv6 interfaces. |
| `--protected-mode=yes` or `--protected-mode=no` | `no` | Enabling it can reject unauthenticated remote connections and readiness probes. |
| `--maxmemory SIZE` | 70% of total host RAM per fresh 7/8 instance | Optional on 7/8. Redis 5/6 uses the template’s `16gb` limit and rejects this flag. |
| Eviction policy | `volatile-ttl` | Only expiring keys are eligible, shortest TTL first. Writes can fail when none qualify. No installer flag. |
| `--persistence=cache` or `--persistence=rdb` | Required on 7/8 | Choose one. Redis 5/6 rejects this flag and uses the release’s save schedule. Verify the active policy. |
| `--auth=none`, `--auth=password` or `--auth=acl` | None unless selected or inferred | Named ACL provisioning requires Redis 7/8 and explicit `--auth=acl`. |
| `--password-file FILE` | Omitted | Required for shared passwords. Infers password mode when `--auth` is omitted. Also supplies replication authentication. |
| `--acl-prefix PREFIX` | `redis` for fresh ACLs | Optional with ACL mode. Use the same prefix across nodes. |
| `--app-password-file FILE`, `--replication-password-file FILE`, `--monitoring-password-file FILE`, `--ops-password-file FILE` | No default files | All four required for ACL mode on both primary and replicas. Supply distinct application, replication, monitor and Redis operator credentials. |

For both installers use decimal ports from 1 to 65535 without leading zeros. Local listeners must meet the host’s unprivileged port threshold. Only listeners may use wildcard addresses. Never target the instance itself, including through a hostname alias.

#### Cache and RDB persistence

For Redis 7/8, **omit `--maxmemory` for automatic allocation**. Replace `--persistence=cache` with `--persistence=rdb` for scheduled snapshots. Choose one alternative below for a fresh primary. All four omit `--bind` and authentication. Use them only on an isolated, firewalled network. The explicit cache example has the same effect as the primary command above.

**Cache — automatic memory allocation**

~~~bash
cd -P /opt/InstallScripts &&
sudo sh ./scripts/install-redis.sh 3001 --persistence=cache
~~~

**Cache — explicit memory allocation**

~~~bash
cd -P /opt/InstallScripts &&
sudo sh ./scripts/install-redis.sh 3001 --maxmemory 4gb --persistence=cache
~~~

**RDB — automatic memory allocation**

~~~bash
cd -P /opt/InstallScripts &&
sudo sh ./scripts/install-redis.sh 3001 --persistence=rdb
~~~

**RDB — explicit memory allocation**

~~~bash
cd -P /opt/InstallScripts &&
sudo sh ./scripts/install-redis.sh 3001 --maxmemory 4gb --persistence=rdb
~~~

Both modes disable AOF and can load an existing RDB. Cache disables scheduled snapshots. RDB uses `save 3600 1 300 100 60 10000` (seconds and minimum changes per pair).

#### Memory limits

`4gb` means **4 GiB** (4,294,967,296 bytes). Use positive whole bytes or a case-insensitive suffix of `b`, decimal `k/m/g` or binary `kb/mb/gb`. Percentages and fractions are invalid. The automatic limit is calculated once. Resizing or reinstalling preserves it. Leave headroom for snapshots, replication, other instances and service limits.

#### Authentication

For networked installations use named ACL accounts on Redis 7/8. Authentication does not encrypt traffic. Restrict access to approved clients, peers and management hosts, including endpoints discovered after failover.

**Authenticated connectivity.** For the [Step 6 check](#verify-primary-connectivity), choose one command with Redis 8.12.2 CLI. Set `-h` to the primary IP or hostname used for installation. Enter the password at the hidden prompt. Adjust `redis-` if you use a custom ACL prefix.

Shared password — use the Redis password on each VM being checked.

~~~bash
/usr/local/bin/redis-cli -h 10.0.0.11 -p 3001 --askpass PING
~~~

Replica ACL — run on both replicas before installing Redis there.

~~~bash
/usr/local/bin/redis-cli -h 10.0.0.11 -p 3001 --user redis-repl --askpass PING
~~~

Sentinel ACL — run on all three VMs before installing Sentinel.

~~~bash
/usr/local/bin/redis-cli -h 10.0.0.11 -p 3001 --user redis-monitor --askpass PING
~~~

On each VM use a private root-owned directory such as `/run/redis-bootstrap` at `0700`. Supply absolute paths to root-owned regular files at `0600` or `0400`. All parents must be root-owned without group or other writes. No symlinks or `..` components. Keep secrets out of commands, environment variables, logs and source control.

Provision one random single-line value per file using your secure credential process. Reuse a role’s value across nodes, never across roles. Keep a protected durable copy because `/run` clears at reboot.

**ACL credentials.** 22–512 ASCII letters, digits, underscores or hyphens. Before activation, verify that crash and diagnostic collectors cannot expose credentials. An empty or piped `/proc/sys/kernel/core_pattern` blocks activation.

**Shared passwords.** 1–512 ASCII letters, digits or `._~!@%+=:,-`. Sentinel password options require 5.0.1 or later. Redis 5.0.9 may expose AUTH through monitoring or slow logs.

The default prefix `redis` creates `redis-app`, `redis-repl`, `redis-monitor`, `redis-sentinel-client` and `redis-sentinel-peer`. Give applications only the application and discovery credentials. The operators stay `redis-ops` and `sentinel-ops`. Check that the restricted application commands and `redis:synthetic:*` namespace fit your workload.

Use `--acl-prefix orders` on both applicable tiers for `orders-app` and `orders:synthetic:*`. Use 1–47 case-sensitive ASCII letters, digits, underscores or hyphens, starting with a letter or digit. Supply the same prefix on new members and functional ACL checks. Keep the original master name. Never rename existing users or keys during reinstall or [credential rotation](../PasswordRotation/README.md).

For a shared-password loopback installation, append `--password-file /run/redis-bootstrap/redis.pass` to the single-VM Redis command before running it.

**Private three-node ACL alternative** — provision the same seven files on each VM under `/run/redis-bootstrap` (`app.pass`, `repl.pass`, `monitor.pass`, `redis-ops.pass`, `client.pass`, `peer.pass` and `sentinel-ops.pass`). Use these commands instead of the open examples. The default prefix is `redis`.

On the primary:

~~~bash
cd -P /opt/InstallScripts &&
sudo sh ./scripts/install-redis.sh 3001 --bind 10.0.0.11 --persistence=cache --auth=acl \
  --app-password-file /run/redis-bootstrap/app.pass \
  --replication-password-file /run/redis-bootstrap/repl.pass \
  --monitoring-password-file /run/redis-bootstrap/monitor.pass \
  --ops-password-file /run/redis-bootstrap/redis-ops.pass
~~~

Run the [primary connectivity check](#verify-primary-connectivity) with the replication account before installing the ACL replicas.

On each replica, use its own address after `--bind`. Change `10.0.0.12` to `10.0.0.13` on the second replica.

~~~bash
cd -P /opt/InstallScripts &&
sudo sh ./scripts/install-redis.sh 3001 "replicaof 10.0.0.11 3001" \
  --bind 10.0.0.12 --persistence=cache --auth=acl \
  --app-password-file /run/redis-bootstrap/app.pass \
  --replication-password-file /run/redis-bootstrap/repl.pass \
  --monitoring-password-file /run/redis-bootstrap/monitor.pass \
  --ops-password-file /run/redis-bootstrap/redis-ops.pass
~~~

Expect `redis_3001 is running.` The installers manage the dedicated `redis` and `redis-sentinel` non-login accounts, groups, private configurations, logs and systemd units. Do not manually create accounts, grant sudo, add supplementary groups or change instance ownership.

### 7. Install Sentinel

**Before installing Sentinel**, repeat the [Step 6 connectivity check](#verify-primary-connectivity) from **all three VMs**, including the primary. Test the exact IP or hostname you will monitor. Use the [Redis monitoring credentials](#authentication) when required. Stop unless all three checks pass.

**Run on all three nodes.** Choose one command per VM. Use these password-free examples only on an isolated, firewalled network. Never expose Sentinel publicly. Use the hostname example only on Redis 6.2 or later.

~~~bash
cd -P /opt/InstallScripts &&
sudo sh ./scripts/install-sentinel.sh 30001 MyRedisHA 10.0.0.11 3001 --bind 0.0.0.0
~~~

~~~bash
cd -P /opt/InstallScripts &&
sudo sh ./scripts/install-sentinel.sh 30001 MyRedisHA redis-primary.internal 3001 --bind 0.0.0.0
~~~

Keep `MyRedisHA`, the primary address and port identical on all three VMs. `--bind` controls the local Sentinel listener. Use that VM’s IP to restrict it to one interface.

**Sentinel hostnames require Redis 6.2 or later.** Older versions require an IP. Only hostname targets enable `sentinel resolve-hostnames yes` and `sentinel announce-hostnames yes`. Check that clients accept names in Sentinel replies and that every node can resolve them. After failover a replica may be identified by IP unless it advertised a hostname.

**Single-VM test** — for the loopback Redis example, use this instead. One Sentinel cannot meet quorum two.

~~~bash
cd -P /opt/InstallScripts &&
sudo sh ./scripts/install-sentinel.sh 30001 MyRedisHA 127.0.0.1 3001 --bind 127.0.0.1
~~~

For the shared-password loopback alternative, append `--redis-password-file /run/redis-bootstrap/redis.pass --sentinel-password-file /run/redis-bootstrap/sentinel.pass` before running the command.

#### Sentinel installation options

Use `install-sentinel.sh PORT MASTER_GROUP MASTER_HOST MASTER_PORT [options]`. The same fresh arguments work with `gen-sentinel-settings.sh`.

| Argument or setting | Default | When to use it |
|---|---|---|
| `PORT` | Required | Local Sentinel port, for example `30001`. |
| `MASTER_GROUP` | Required | Group name using ASCII letters, digits, dots, underscores or hyphens. |
| `MASTER_HOST MASTER_PORT` | Both required | Initial Redis primary’s IP or hostname (Redis 6.2+) and Redis port. Never use a wildcard or Sentinel’s own endpoint. |
| Quorum | Fixed at `2` | Set by the template. No installer flag. |
| `--bind IP` | `0.0.0.0` | One local IPv4 or IPv6 literal. Use `127.0.0.1` or `::1` for loopback, `0.0.0.0` for all IPv4 interfaces or `::` for all IPv6 interfaces. |
| `--protected-mode=yes` or `--protected-mode=no` | `no` | Enabling it can reject unauthenticated remote connections and readiness probes. |
| `--auth=none`, `--auth=password` or `--auth=acl` | None unless selected or inferred | Select how clients and peers authenticate to Sentinel. |
| `--sentinel-password-file FILE` | Omitted | Shared Sentinel password or ACL client credential. Infers password mode if `--auth` is omitted. |
| `--sentinel-peer-password-file FILE` | Omitted | Required with the client and operator files for Sentinel ACL mode. |
| `--ops-password-file FILE` | Omitted | Sentinel operator credential for ACL mode or an open Sentinel monitoring ACL Redis. |
| `--redis-auth=none`, `--redis-auth=password` or `--redis-auth=acl` | None unless selected or inferred | Match Redis authentication independently of the Sentinel listener. |
| `--redis-password-file FILE` | Omitted | Redis shared password or ACL monitor credential. Infers password mode if `--redis-auth` is omitted. |
| `--acl-prefix PREFIX` | `redis` for fresh ACLs | Allowed with `--auth=acl` or `--redis-auth=acl`. Match the deployed prefix. |

Sentinel credentials require Redis 5.0.1 or later. Redis 7/8 supports all nine listener combinations. Select ACL modes explicitly. Use the protected files prepared in Step 6 and keep the two operator credentials distinct.

Open Sentinel monitoring ACL Redis requires explicit `--auth=none` and `--ops-password-file FILE`. Open Sentinel can expose control or peer actions. Shared Sentinel passwords grant client and peer access. Use mixed or legacy modes only with explicit approval.

**Private three-node ACL alternative** — run on all three VMs with each VM’s own `--bind` address. Use `10.0.0.12` and `10.0.0.13` on the replicas. Keep the monitored primary at `10.0.0.11`.

~~~bash
cd -P /opt/InstallScripts &&
sudo sh ./scripts/install-sentinel.sh 30001 MyRedisHA 10.0.0.11 3001 --bind 10.0.0.11 \
  --redis-auth=acl --redis-password-file /run/redis-bootstrap/monitor.pass \
  --auth=acl --sentinel-password-file /run/redis-bootstrap/client.pass \
  --sentinel-peer-password-file /run/redis-bootstrap/peer.pass \
  --ops-password-file /run/redis-bootstrap/sentinel-ops.pass
~~~

Expect `sentinel_30001 is running.` Continue with Steps 8–10 on each VM.

### 8. Enable services at boot

Fresh services start immediately. Enable those that should start after reboot on each VM.

~~~bash
sudo systemctl enable redis_3001.service sentinel_30001.service
~~~

### 9. Configure log rotation

If no existing rule covers these logs, install the bundled rule once. Confirm that the host includes the trusted `/etc/logrotate.d` directory and runs logrotate by timer or cron. If the destination exists, inspect it instead of overwriting it.

~~~bash
cd -P /opt/InstallScripts &&
sudo test ! -e /etc/logrotate.d/redis-setup &&
sudo test ! -L /etc/logrotate.d/redis-setup &&
sudo install -T -o root -g root -m 0644 -- ./templates/logrotate/logrotate.conf /etc/logrotate.d/redis-setup
~~~

After rotation, confirm both services continue writing under `/var/log/redis`.

### 10. Verify installation

On each VM, expect two `active` lines.

~~~bash
systemctl is-active redis_3001.service sentinel_30001.service
~~~

**Three nodes.** Run on each VM using its listener address (add `-h` for a specific non-loopback bind). Use the configured Sentinel group.

~~~bash
/usr/local/bin/redis-cli -p 3001 PING
/usr/local/bin/redis-cli -p 3001 INFO replication
/usr/local/bin/redis-cli -p 30001 SENTINEL get-master-addr-by-name MyRedisHA
/usr/local/bin/redis-cli -p 30001 SENTINEL replicas MyRedisHA
/usr/local/bin/redis-cli -p 30001 SENTINEL CKQUORUM MyRedisHA
~~~

Expect `PONG`, one primary with two connected replicas, both replicas with `master_link_status:up`, all Sentinels agreeing on the primary, two healthy discovered replicas and `OK` from quorum checks. Inspect the results on all nodes. This is basic read-only verification, not automated topology or failover qualification.

**Single VM.** For the loopback example, expect two `PONG` replies, then the memory limit in bytes and the active eviction policy.

~~~bash
/usr/local/bin/redis-cli -h 127.0.0.1 -p 3001 PING
/usr/local/bin/redis-cli -h 127.0.0.1 -p 30001 PING
/usr/local/bin/redis-cli -p 3001 CONFIG GET maxmemory
/usr/local/bin/redis-cli -p 3001 CONFIG GET maxmemory-policy
~~~

For password-protected probes add `--askpass` to each Redis 8.12.2 CLI command. For ACL administration add `--user redis-ops` or `--user sentinel-ops` as appropriate. Enter secrets at the hidden prompt.

## Troubleshooting

**Primary connectivity failures.** Correct the issue, then repeat the [Step 6 check](#verify-primary-connectivity) from every required VM.

- **Connection refused** — check the primary service, port and listener address.
- **Timeout** — check private routes and firewall rules for TCP port `3001` from the requesting VM.
- **DNS resolution failed** — check the DNS record and VM resolver, then retry with the same hostname.
- **Authentication failed** — check the username, password and permission to run `PING`.
- **Protected mode rejected the connection** — verify authentication and the private listener configuration. Keep network restrictions in place.

**Backup retention.** The helper stages files in `/opt/InstallScripts.backup/pending/new`. It exchanges directories atomically when supported. Otherwise it moves the active tree to `pending/rollback` before publishing the new one. It checks both directory identities before rotating `previous`. Only a standard superseded backup is removed. Extra files such as `generated/` or unusual file permissions cause the helper to preserve that tree under `/opt/InstallScripts.backup.XXXXXXXX/previous`. Legacy backups with random names are left alone. Treat these copies as private and review them separately.

**Interrupted preparation.** Keep maintenance paused and leave the old directory in all shells. The helper attempts to restore `pending/rollback` if publication failed with the destination absent. Inspect `/opt/InstallScripts` and the root-only `/opt/InstallScripts.backup`. If the original deployment is intact and `pending` is gone, correct the error and repeat Step 4.

**If `pending` remains**, another run will stop. Have an administrator compare the trees with the reviewed releases. After an exchange, `pending/new` can be the former live tree. `pending/expired` can hold the older backup or part of it. Restore a verified intact tree only if the destination is absent, including no dangling link. Never overwrite a workspace or backup. Once the active tree and backup are accounted for, move any remaining `pending` directory intact to a separate root-private recovery location before retrying. If the state is unclear, stop and investigate.

| Symptom | Likely cause | Action |
|---|---|---|
| “Use sudo with a trusted root-owned script tree” | User-owned or writable path, or a symlink | Inspect the path below. Use the verified copy from [step 4](#4-prepare-or-refresh-installation-scripts). |
| VM still runs old scripts | Only the login workspace changed | [Refresh the entire tree](#4-prepare-or-refresh-installation-scripts) from one release. |
| “Redis publication record is invalid” | Old reader or malformed record | Compare the trusted scripts with the reviewed release. A current record contains the version, status and three ordered SHA-256 hashes (server, CLI, benchmark). Refresh only if scripts differ. |
| “Redis binaries differ from the publication record” | Checksum mismatch | Stop. Verify the release and provenance of the server, CLI and benchmark binaries. |
| Missing or incomplete record, unknown status or version mismatch | Interrupted or inconsistent publication | Preserve the installation and investigate before recovery. Never edit or delete `/usr/local/bin/.redis-setup-version` or replace binaries manually. |
| Service fails to start | Port conflict, invalid bind, unsafe account or failed readiness check | Inspect the affected unit and its private log. Correct the cause without broadening permissions. Check retained state before retrying. |

Run only the relevant check on the affected VM. Expect real root-owned paths without group or other writes, and both units active. Keep diagnostic output private.

~~~bash
namei -l /opt/InstallScripts/scripts/{install-redis,install-sentinel,gen-redis-settings}.sh
~~~

~~~bash
sudo systemctl status redis_3001.service sentinel_30001.service --no-pager
~~~

## Service management

Start or stop one service at a time on the affected VM during approved maintenance. Stopping a primary can trigger failover.

For Redis, run `sudo systemctl stop redis_3001.service` or `sudo systemctl start redis_3001.service`. Substitute `sentinel_30001.service` for Sentinel. Verify role, replication and quorum after each change.

For an approved live change, use an operator connection on each affected node. `CONFIG SET maxmemory 6gb` takes effect immediately and can evict keys. Review other pending settings before `CONFIG REWRITE` persists them. Expect `OK` and verify after restart.

### Optional configuration generation

To render files without installing services, use the same fresh installation arguments with the generators. Expect private output under `/opt/InstallScripts/generated/`. Existing output is never replaced.

~~~bash
cd -P /opt/InstallScripts &&
sudo sh ./scripts/gen-redis-settings.sh 3001 --bind 127.0.0.1 --persistence=cache &&
sudo sh ./scripts/gen-sentinel-settings.sh 30001 MyRedisHA 127.0.0.1 3001 --bind 127.0.0.1
~~~

## Uninstallation and restoration

### 1. Uninstall and retain state

On the intended VM, choose one command. Ordinary uninstall stops and unregisters the service. It keeps configuration, installed credentials, logs, Redis application data and Sentinel monitoring and failover state.

~~~bash
cd -P /opt/InstallScripts &&
sudo sh ./scripts/uninstall-redis.sh 3001
~~~

~~~bash
cd -P /opt/InstallScripts &&
sudo sh ./scripts/uninstall-sentinel.sh 30001
~~~

### 2. Restore retained state

Restore the same release and service identities using the original listener port. The installer reuses the retained configuration, credentials and data. It does not apply fresh defaults or recalculate memory.

| Retained installation | Accepted installer arguments |
|---|---|
| Redis or Sentinel 5/6 | `PORT` only |
| Redis 7/8 | `PORT [--maxmemory SIZE] [--acl-prefix PREFIX]` |
| Sentinel 7/8 | `PORT [--acl-prefix PREFIX]` |

Optional values must match the saved configuration. Omit the prefix unless verifying a saved ACL prefix. Leave out fresh options, replication directives and Sentinel monitoring arguments. An already registered managed instance keeps its running or stopped state.

~~~bash
cd -P /opt/InstallScripts &&
sudo sh ./scripts/install-redis.sh 3001
~~~

~~~bash
cd -P /opt/InstallScripts &&
sudo sh ./scripts/install-sentinel.sh 30001
~~~

**Restored services remain stopped.** Verify the dataset, monitored primary and HA role before starting the restored service. A stale or empty primary can overwrite newer replica data.

~~~bash
sudo systemctl start redis_3001.service
~~~

~~~bash
sudo systemctl start sentinel_30001.service
~~~

Recheck boot enablement, connectivity and HA after recovery.

### 3. Permanently remove and install fresh

Use `--purge` directly on a registered or previously uninstalled instance with the same Redis release. It removes the instance configuration, installed credentials and active log. Shared accounts, external password files and rotated log archives remain.

If the installer rejects fresh settings, restore by port or purge first. Purge stops if it cannot verify ownership or finds unexpected files. Resolve the reported problem before retrying the same purge command.

**Redis purge permanently deletes the selected instance's application data.** Verify the port and role first.

~~~bash
cd -P /opt/InstallScripts &&
sudo sh ./scripts/uninstall-redis.sh 3001 --purge
~~~

After successful removal, use the fresh primary or replica command in Step 6 with the intended settings.

**Sentinel purge permanently deletes the selected instance's monitoring and failover state.** To correct a wrong primary address, purge only the affected Sentinel.

~~~bash
cd -P /opt/InstallScripts &&
sudo sh ./scripts/uninstall-sentinel.sh 30001 --purge
~~~

After successful removal, verify the current primary and connectivity. Repeat Step 7 with the correct address and authentication settings. This example assumes an isolated private network without authentication.

~~~bash
cd -P /opt/InstallScripts &&
sudo sh ./scripts/install-sentinel.sh 30001 MyRedisHA 10.0.0.11 3001 --bind 0.0.0.0
~~~

Fresh services start automatically. Recheck boot enablement and use Step 10 to verify replication, the monitored primary and quorum.
