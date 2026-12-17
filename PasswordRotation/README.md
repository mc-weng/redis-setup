# Redis and Sentinel credential rotation

Use the two commands in this directory for v7/v8 infrastructure credentials on an already managed three-VM deployment. Keep Redis on 3001, Sentinel on 30001 and quorum at 2. See the [installer guide](../InstallScripts/README.md) for provisioning and the [qualification record](../InstallScripts/tests/docker/RESULTS.md) for exact-release evidence.

## Controller and credential files

Run the controller on a trusted Linux host with Bash, Python 3.9 or newer and the OpenSSH client (`openssh-client`). Each managed VM needs Python 3 at `/usr/bin/python3` and an SSH server (`openssh-server`). The Python helpers use the standard library.

Use one designated controller for the cluster. All three SSH destinations must be the approved private VMs, with pre-verified host keys and non-interactive authorized administrative access. Limit Redis and Sentinel egress to intended private addresses and ports, including destinations learned by discovery. A local controller lock does not fence another controller or an operator using a separate administrative session. Suspend parallel mutations during a change, and fence the old controller before transferring custody.

**Legacy installations only.** Disable older controllers before first use and keep them disabled. They lock a different directory. Stop if `/var/lib/ghostbuster-redis-rotation` or `/etc/ghostbuster/redis-diagnostics.ready` exists, even alongside the new paths. Preserve the evidence and coordinate recovery before proceeding. The controller and node reject these respective conflicts. Neither imports historical state. Never reuse an old attestation.

Keep credentials and inventory in trusted paths without symlinks. Use root-private directories and root-owned files at mode `0600` or `0400`. Use distinct random single-line ACL credentials of 22–512 URL-safe ASCII characters (letters, digits, underscore and hyphen). Keep inputs on durable, root-private storage until closure. Retain the original files unchanged through retries. The controller checks device, inode and change time per argument to detect replacement and reversal without storing credential data. Inbound ACL hashes are in service configuration. Usable outbound credentials remain in `masterauth`, Sentinel monitored Redis `auth-pass`, and Sentinel `sentinel-pass` as applicable. Keep config copies private, time-bound any backups, and keep both secrets and password hashes out of logs and version control. Redis ACL does not encrypt traffic.

Confirm that Redis and Sentinel have crash logging disabled, that process core limits and actual host core collection are safe, and that no request tracing or external collectors can capture passwords. Verify the running services and protected configs before issuing live ACL commands. A retained deployment may need an independently planned rolling startup change to activate diagnostic controls. Preserve two healthy Sentinel voters and a healthy alternate replica during that work.

**Check addresses before any rotation or migration.** The installers support more topologies than this controller. Verify that Sentinel discovery, Redis replica `master_host` values and live connections match the inventory’s private IPv4 addresses. Stop if you find hostnames, IPv6 or mixed representations. Sentinel-only rotation can change credentials without checking Redis replicas’ `master_host` values.

Keep the trusted `InstallScripts` and `PasswordRotation` directories together on the controller. Use this inventory shape, replacing the example addresses, group and current authentication modes. Use exactly three distinct private IPv4 addresses and matching pinned root SSH targets. The allowed listener modes are `none`, `password` and `acl`.

~~~json
{
  "group": "MyRedisHA",
  "redis_auth": "acl",
  "sentinel_auth": "acl",
  "known_hosts": "/etc/redis/redis_known_hosts",
  "nodes": [
    {"id":"n1","ip":"10.42.8.11","ssh":"root@10.42.8.11"},
    {"id":"n2","ip":"10.42.8.12","ssh":"root@10.42.8.12"},
    {"id":"n3","ip":"10.42.8.13","ssh":"root@10.42.8.13"}
  ]
}
~~~

On each node, prepare `/etc/redis-setup` as a root-owned directory (recommended mode `0700`) without symlinks or group or other write access. Manually create `/etc/redis-setup/redis-diagnostics.ready` as a root-owned private JSON file (mode `0600`). After verifying the running services and collectors, record `collectors_reviewed` as boolean true and set `redis` and `sentinel` to the respective current `INFO server` run IDs. Renew after each restart. A piped kernel core pattern, nonzero service core limits, missing `crash-log-enabled no`, or stale attestation stops guarded inspection. Never attest a host based on configuration alone.

## ACL identity selection

Use the actual monitored master name in the inventory. The group and ACL prefix are independent. On a new `prepare`, the controller checks the protected Redis and Sentinel configurations on all three nodes. It resolves existing ACL tiers from their managed usernames and outbound senders. A supplied `--acl-prefix <prefix>` must match. Missing or conflicting mappings stop the operation. Keep each tier’s declared mode accurate. Do not rename users or keys as part of a password change.

| Tier | Stable role | Default user |
|---|---|---|
| Redis | application / replication / monitoring | redis-app / redis-repl / redis-monitor |
| Sentinel | client / peer | redis-sentinel-client / redis-sentinel-peer |
| Redis / Sentinel | operator | redis-ops / sentinel-ops |

Only the first five usernames change with the prefix. The application policy permits `<prefix>:synthetic:*`. Existing deployments keep their current ACL identities and key namespaces. New journals record the prefix without saving secrets. When resuming an older operation whose journal has no prefix, the controller uses the original fixed prefix. Do not supply a prefix with `--operation`, including a retry of prepare. A journal or node mismatch requires operator reconciliation.

## Normal rotation

Redis selects `application`, `replication`, `monitoring` or `operator`. Sentinel selects `client`, `peer` or `operator`. Redis rotations need both `--redis-ops-file` and `--sentinel-ops-file` for HA inspection. Sentinel rotations need only `--sentinel-ops-file`. In scenario H, the Sentinel management file contains the legacy Sentinel password. Redis and Sentinel operator rotations authenticate via the old and new operator files for the tier being changed.

~~~sh
sudo ./PasswordRotation/rotate-redis-password.sh prepare --role monitoring \
    --inventory /etc/redis/ha.json \
    --redis-ops-file /etc/redis/rotation/redis-ops.pass \
    --sentinel-ops-file /etc/redis/rotation/sentinel-ops.pass \
    --old-file /etc/redis/rotation/monitor-old.pass \
    --new-file /etc/redis/rotation/monitor-new.pass
~~~

1. Record the operation ID. An ID printed before the first successful preflight may have no journal if the preflight fails. Prepare adds and persists the new password on every receiver, then verifies both passwords on fresh connections before changing infrastructure senders.
2. For `application` or Sentinel `client`, application operators update the relevant Kubernetes Secret and roll workloads themselves. Obtain evidence that the named workload cohort is running on the new password, reconnected and rediscovered the primary. The scripts do not modify Kubernetes or application configuration.
3. Use `status --operation ID` for journal status and `verify --operation ID` with the required private files to verify current links, persisted settings, quorum and role agreement. A promotion, restart, configuration drift or changed rollout cohort invalidates prior verification.
4. When the current cohort is verified, run `finalize --operation ID --confirm-consumers-migrated` with required credential files. Verify old-password rejection on fresh connections to every receiver. Password revocation may leave existing authenticated sessions alive.

Replication rotation reconnects only the selected replica and verifies catch-up before touching the other. Monitoring and peer rotation proceed one Sentinel at a time and require restored connectivity before the next change. Ordinary rotation is designed to avoid process restarts. Application interruption is a measured qualification result.

## Password-free migration

Install the current trusted scripts on each VM at `/opt/InstallScripts`. Before using credentials, prepare the existing managed units under operator control. On each affected host, use the existing internal helper from a trusted root Bash session for the affected service only.

~~~bash
/bin/bash -pe -c 'source /opt/InstallScripts/scripts/install-redis.sh; setup_reconcile_readiness redis 3001'
/bin/bash -pe -c 'source /opt/InstallScripts/scripts/install-redis.sh; setup_reconcile_readiness sentinel 30001'
~~~

The helper preserves the service configuration and updates the managed readiness probe and core limit. It does not restart a process. Ensure the retained configuration contains `crash-log-enabled no` and activate the diagnostic controls in a separately planned rolling maintenance window. Verify both live limits and host collectors before attesting. The migration rechecks managed readiness before staging users.

Use the same wrapper and inventory for one tier at a time. Replace `--role`, `--old-file` and `--new-file` with `--from=password-free` and the following files.

| Target | Required file arguments |
|---|---|
| Redis | `--app-password-file`, `--replication-password-file`, `--monitoring-password-file`, `--ops-password-file`, `--sentinel-ops-file` |
| Sentinel | `--sentinel-password-file`, `--sentinel-peer-password-file`, `--ops-password-file` |

For a fully password-free starting topology, migrate Sentinel first to avoid an intermediate anonymous Sentinel controlling ACL Redis. Update the inventory's completed tier to `acl` before starting the next operation. If migrating Redis first, `--sentinel-ops-file` provisions the new scenario E operator. When later migrating E to full Sentinel ACL, reuse that existing operator as `--ops-password-file`. The application rule is the installer's synthetic workload profile. Validate the actual workload before authorizing a deployment.

For new users with no existing mapping, omit the prefix for `redis` or select it once on the first tier. Use 1–47 ASCII letters, digits, underscores or hyphens starting with a letter or digit. The next tier inherits the existing mapping. For example, from the project root start A → F for `orders` with the following protected files.

~~~sh
d=/run/redis-bootstrap
inv=/etc/redis/ha.json
sudo sh ./PasswordRotation/rotate-sentinel-password.sh prepare --inventory "$inv" \
  --from=password-free --acl-prefix orders --sentinel-password-file "$d/client.pass" \
  --sentinel-peer-password-file "$d/peer.pass" --ops-password-file "$d/sentinel-ops.pass"
~~~

Complete verification, consumer migration and explicit finalization before updating the inventory to F. Then start F → G.

~~~sh
sudo sh ./PasswordRotation/rotate-redis-password.sh prepare --inventory "$inv" \
  --from=password-free --app-password-file "$d/app.pass" \
  --replication-password-file "$d/repl.pass" --monitoring-password-file "$d/monitor.pass" \
  --ops-password-file "$d/redis-ops.pass" --sentinel-ops-file "$d/sentinel-ops.pass"
~~~

For the approved A → E → G order, start with the Redis command and select the desired prefix there. After completing E and updating the inventory, use the Sentinel command without the prefix. Preserve the E operator credential and obtain the required mixed-mode risk acceptance.

Verify named operator access, new application and infrastructure consumers and healthy HA before finalizing. A mixed-mode change can retain password-free discovery and peers on the Sentinel tier only when deliberately implementing scenario E. B, E and H deployment require separate risk acceptance.

## Recovery

The controller creates `/var/lib/redis-setup` and its `rotation` directory at mode `0700` if absent. Keep both root-owned, without symlinks or group or other write access. The controller locks `/var/lib/redis-setup/rotation` (required mode `0700`) and blocks new operations while any journal there is unfinished. Preserve this directory and the original credential files. Run the same tier's `status --operation ID` without credentials to read per-node checkpoints. For all other follow-up actions resupply the same credential-file arguments and omit inventory, role and source mode.

| Journal phase | Action after checking the actual topology and consumer state |
|---|---|
| `preparing` | Repeat `prepare --operation ID` or roll back. |
| `prepared`, `verified` | Verify again after migration. After restart or failover, repeat prepare to refresh evidence before verification. |
| `revoking` | Resume `finalize --operation ID --confirm-consumers-migrated` with renewed operator confirmation. Rollback is prohibited. |
| `rolling-back` | Repeat `rollback --operation ID`. |
| `complete`, `rolled-back` | Terminal. Retain the journal as evidence. |

Stop for operator reconciliation if the original files are lost, configuration differs from the allowed credential states, multiple links are impaired or quorum cannot be established. Never clear a journal to unblock another operation.

Before revocation, `rollback --operation ID` restores prior sender credentials after the affected consumers move back. In an application-facing rollback, application operators restore and verify their previously approved credentials before infrastructure removes the staged credential. Resupply required credential files for verification and mutation. A failed response can follow a successful write. After interruption or partial revocation, check the operation ID and per-node dispositions, reconcile actual live and on-disk state and verify quorum before proceeding. Do not automatically restore a potentially compromised credential or overwrite current topology with an old full config. Authorize emergency session draining separately.

Exit status `0` means the requested action completed, `1` means failure or a safety stop, and `2` means an invalid invocation. A nonzero exit after mutation can indicate partial completion. Password-only conversion, credential removal, and authenticated-to-password-free conversion are outside these tools.
