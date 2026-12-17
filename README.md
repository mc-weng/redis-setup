# Redis and Sentinel setup

Build Redis from source and manage Redis and Sentinel as systemd services on Debian or Ubuntu. The repository also includes tools to check three-node high availability (HA) and rotate credentials on an existing deployment.

**Start with the [installation guide](InstallScripts/README.md)** or download the [HTML guide](InstallScripts/Redis-Setup-Reference.html) for offline use. Both cover prerequisites, commands, defaults and verification.

## Choose a deployment

| Goal | Setup |
| --- | --- |
| Test on one isolated VM | Use the `--bind 127.0.0.1` examples in [Step 6](InstallScripts/README.md#6-install-redis) and [Step 7](InstallScripts/README.md#7-install-sentinel). A single Sentinel cannot reach the configured quorum of two. |
| Run three VMs | Use one primary, two replicas and one Sentinel per VM. Prefer a private network and reserved static IPs. Follow the [ACL examples](InstallScripts/README.md#authentication) for Redis and Sentinel. |

Use IPv4 or IPv6 literals for `--bind`. Replicas accept an IP or hostname with `slaveof` or `replicaof`. Sentinel requires Redis 6.2 or later to monitor a hostname. Test the same address you will install.

**Check network access before starting services.** With no bind or authentication options, both installers listen on `0.0.0.0` with protected mode off and no password. Restrict access to the intended clients, peers and administrators.

## First installation

1. On each VM, follow [Steps 1–2](InstallScripts/README.md#fresh-installation). Use Bash with sudo access. Copy the reviewed `InstallScripts/scripts/` and `InstallScripts/templates/` directories into `$HOME/InstallScripts/` with Linux line endings.
2. Choose one exact Redis release per VM. The repository has templates for Redis 5–8. The example below uses Redis 8.12.2. Run [Steps 3–4](InstallScripts/README.md#3-build-redis) as your normal login user.

   ```bash
   cd -P "$HOME/InstallScripts" &&
   sh ./scripts/build.sh 8.12.2 &&
   sh ./scripts/prepare.sh
   ```

   `build.sh` verifies the download, builds Redis and runs both upstream test suites before publishing binaries to `/usr/local/bin`. It can reuse a previously tested build. `prepare.sh` installs the trusted scripts and templates under `/opt/InstallScripts` without checking the binaries.

3. Continue with [Steps 5–10](InstallScripts/README.md#5-optimize-the-operating-system) for host tuning, service installation, boot settings, log rotation and verification. Fresh Redis 7/8 instances require `--persistence=cache` or `--persistence=rdb`. The default memory limit is 70% of host RAM **per instance**. See [Redis installation options](InstallScripts/README.md#redis-installation-options) for overrides and Redis 5/6 differences.

## Existing deployments

| Task | Where to start |
| --- | --- |
| [Refresh scripts](InstallScripts/README.md#2-copy-the-installation-files) | Follow Steps 2 and 4. Pause maintenance and credential changes before replacing the tree. Re-enter `/opt/InstallScripts` in each shell afterward. |
| [Check HA](InstallScripts/README.md#post-installation-ha-check) | `test-ha.sh` requires three distinct private or loopback IPv4 addresses, Redis 7.2.17 or 8.12.2 on port `3001`, Sentinel on `30001` and quorum two. It is read-only unless you pass `--write-test`. |
| [Rotate credentials or migrate to ACLs](PasswordRotation/README.md) | For managed Redis 7/8 deployments on three distinct private IPv4 addresses, keep `PasswordRotation/` and `InstallScripts/` together on one trusted Linux controller with Bash, Python 3.9+ and OpenSSH. |
| [Uninstall, restore or start fresh](InstallScripts/README.md#uninstallation-and-restoration) | Ordinary uninstall retains configuration, credentials and data. Restore by port, verify the role and start manually. Use `--purge` only to permanently remove the instance before a fresh installation. |

Both management tools require matching numeric IPv4 addresses throughout the topology. Do not use them for hostname, IPv6 or mixed deployments. Check the [rotation prerequisites](PasswordRotation/README.md) before any credential change.

Keep passwords, inventories, rendered configurations, database files and rotation journals outside the repository. Preserve the original credential files and journals through [rotation recovery](PasswordRotation/README.md#recovery).

## Testing

For a Docker environment check, run this from the repository root with Bash, a Linux Docker engine and Docker Compose.

```bash
bash InstallScripts/tests/docker/run-tests.sh --smoke
```

The smoke check covers containers and networking. See the [test guide](InstallScripts/tests/docker/README.md) for full builds, replication, failover and separate controller tests. The [recorded results](InstallScripts/tests/docker/RESULTS.md) distinguish Docker coverage from pending VM and systemd checks.
