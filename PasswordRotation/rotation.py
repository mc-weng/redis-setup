"""Designated-controller Redis/Sentinel credential rotation."""

import argparse
import contextlib
import fcntl
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import re
import resource
import secrets
import shlex
import stat
import subprocess
import sys
import tempfile
import time


STATE = Path("/var/lib/redis-setup/rotation")
LEGACY_STATE = Path("/var/lib/ghostbuster-redis-rotation")
ID = r"[0-9a-f]{24}"
LABEL = r"[A-Za-z0-9][A-Za-z0-9_.-]{0,62}"
PREFIX = r"[A-Za-z0-9][A-Za-z0-9_-]{0,46}"
ROLES = {
    "redis": {"application": "app", "replication": "repl", "monitoring": "monitor", "operator": "ops"},
    "sentinel": {"client": "sentinel-client", "peer": "sentinel-peer", "operator": "ops"},
}


def identities(prefix):
    require(re.fullmatch(PREFIX, prefix), "invalid ACL prefix")
    return {side: {role: (side if role == "operator" else prefix) + "-" + suffix
                   for role, suffix in roles.items()} for side, roles in ROLES.items()}


def managed_users(side, names):
    # Unrelated users are not rotation targets. A second managed suffix is ambiguous.
    suffixes = tuple("-" + value for value in ROLES[side].values() if value != "ops")
    return {name for name in names if name == side + "-ops" or name.endswith(suffixes)}


def resolve_prefix(inv, configs, requested, migrating=None):
    """Pin existing tiers from their persisted senders. Never infer from a partial new tier."""
    prefixes = set()
    for pair in configs:
        for side, field, suffix in (("redis", "masteruser", "-repl"),
                                    ("sentinel", "sentinel-user", "-sentinel-peer")):
            if inv[side + "_auth"] == "acl":
                user = pair[side].get(field, "")
                require(user.endswith(suffix), "missing or unexpected ACL sender")
                prefixes.add(user.removesuffix(suffix))
    require(len(prefixes) <= 1, "inconsistent deployment ACL prefixes")
    prefix = next(iter(prefixes), requested or "redis")
    require(requested is None or requested == prefix, "ACL prefix conflicts with deployment or journal")
    names = identities(prefix)
    for pair in configs:
        for side in ROLES:
            present = set(pair[side]["names"]) - {"default"}
            expected = set(names[side].values())
            if inv[side + "_auth"] == "acl":
                require(managed_users(side, present) == expected, "inconsistent deployed ACL identities")
            elif side == migrating:
                require(present <= expected, "unexpected migration identities")
            else:
                allowed = {"sentinel-ops"} if side == "sentinel" and (inv["redis_auth"] == "acl" or migrating == "redis") else set()
                require(present <= allowed, "unexpected ACL identities")
        for side, field, tier, role in (("redis", "masteruser", "redis", "replication"),
                                        ("sentinel", "auth-user", "redis", "monitoring"),
                                        ("sentinel", "sentinel-user", "sentinel", "peer")):
            value = pair[side].get(field, "")
            expected = names[tier][role]
            allowed = {expected} if inv[tier + "_auth"] == "acl" else ({"", expected} if tier == migrating else {""})
            require(value in allowed, "inconsistent deployed ACL sender")
    return prefix


class Stop(Exception):
    pass


def require(condition, description):
    if not condition:
        raise Stop(description)


def trusted_parents(path):
    require(path.is_absolute() and ".." not in path.parts, "inputs require absolute trusted paths")
    for directory in reversed(path.parents):
        info = directory.lstat()
        require(stat.S_ISDIR(info.st_mode) and info.st_uid == 0 and not info.st_mode & 0o022,
                "input parent is not a trusted root directory")


def private(path):
    path = Path(path)
    trusted_parents(path)
    info = path.lstat()
    require(stat.S_ISREG(info.st_mode) and info.st_uid == 0 and stat.S_IMODE(info.st_mode) in (0o400, 0o600),
            "input is not a private root file")
    return path


def password(path, legacy=False):
    with private(path).open("rb") as file:
        data = file.read(514)
    token = data.removesuffix(b"\n")
    pattern = rb"[A-Za-z0-9._~!@%+=:,-]{1,512}" if legacy else rb"[A-Za-z0-9_-]{22,512}"
    require(re.fullmatch(pattern, token), "invalid credential file contents")
    return token.decode()


def digest(secret):
    return hashlib.sha256(secret.encode()).hexdigest()


def inventory(path):
    content = json.loads(private(path).read_bytes())
    require(isinstance(content, dict) and set(content) == {"group", "redis_auth", "sentinel_auth",
                                                          "known_hosts", "nodes"}, "invalid inventory fields")
    require(re.fullmatch(LABEL, content["group"]), "invalid Sentinel group")
    for side in ROLES:
        require(content[f"{side}_auth"] in ("none", "password", "acl"), "invalid inventory listener mode")
    require(len(content["nodes"]) == 3, "inventory needs exactly three nodes")
    private(content["known_hosts"])
    for node in content["nodes"]:
        require(set(node) == {"id", "ip", "ssh"} and re.fullmatch(LABEL, node["id"]), "invalid node fields")
        require(isinstance(node["ip"], str), "expected literal IP")
        address = ipaddress.IPv4Address(node["ip"])
        require(any(address in ipaddress.ip_network(block) for block in
                    ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16")), "inventory requires private IPv4")
        require(re.fullmatch(r"root@[A-Za-z0-9][A-Za-z0-9.-]{0,252}", node["ssh"]),
                "inventory requires explicit root SSH targets")
    for field in ("id", "ip", "ssh"):
        require(len({node[field] for node in content["nodes"]}) == 3, "duplicate inventory nodes")
    return content


def save(path, state):
    with tempfile.NamedTemporaryFile(mode="w", dir=STATE, delete=False) as file:
        temporary = Path(file.name)
        try:
            json.dump(state, file, sort_keys=True)
            file.flush()
            os.fsync(file.fileno())
            os.replace(temporary, path)
            fd = os.open(STATE, os.O_DIRECTORY)
            try:
                os.fsync(fd)
            finally:
                os.close(fd)
        finally:
            temporary.unlink(missing_ok=True)


FINISHED = ("complete", "rolled-back")
FILES = {"redis": ("app", "replication", "monitoring"), "sentinel": ("sentinel", "sentinel-peer")}


def profiles(side, credentials, prefix, restricted=False):
    """Use the installer policy verbatim. No secrets in the command line."""
    names = identities(prefix)
    source = Path(__file__).resolve().parents[1] / "InstallScripts/scripts/gen-redis-settings.sh"
    result = subprocess.run(
        ["/bin/bash", "-p", "-ec", '''
        source "$1"
        read -r app_password replication_password monitoring_password sentinel_password peer_password ops_password
        setup_acl_users "$2" "$3"
        ''', "render", str(source), "sentinel-open" if restricted else side, prefix],
        input=" ".join(credentials.get(user, "-") for user in
                       (names["redis"]["application"], names["redis"]["replication"], names["redis"]["monitoring"],
                        names["sentinel"]["client"], names["sentinel"]["peer"], side+"-ops")) + "\n",
        text=True, capture_output=True, env={"PATH": "/usr/bin:/bin"})
    require(result.returncode == 0, "cannot render installer ACL policy")
    rules = {line.split()[1]: line.split()[2:] for line in result.stdout.splitlines()}
    require(set(rules) == {"default", *credentials}, "incomplete installer ACL policy")
    return rules


def permissions(rules):
    # Redis serializes an empty key/channel set differently after a rewrite.
    groups = " ".join(rules).replace(")", "").split("(")
    return [sorted(token for token in group.split() if not token.startswith("#") and token not in
                   ("resetkeys", "resetchannels", "sanitize-payload", "reset", "-@all"))
            for group in groups]


class Rotation:
    def __init__(self, state, path, options):
        self.state, self.path = state, path
        self.inv, self.tier, self.role = state["inventory"], state["tier"], state["role"]
        self.nodes = self.inv["nodes"]
        self.migration = self.role is None
        self.remote = "exec /usr/bin/python3 -I -c " + shlex.quote(
            Path(__file__).with_name("node.py").read_text(encoding="utf-8"))
        self.management, self.policy, self.credentials = {}, {}, {}
        self.open_sentinel = self.inv["sentinel_auth"] == "none"
        self.scenario_e = self.open_sentinel and self.inv["redis_auth"] == "acl"
        self.user = None
        supplied = {name: options.__dict__[name.replace("-", "_") + "_password_file"]
                    for names in FILES.values() for name in names}
        # Bind file direction without persisting credential values, paths or hashes.
        inputs = {}
        for key, filename in vars(options).items():
            if key.endswith("_file") and filename:
                identity = private(filename).stat()
                inputs[key] = [identity.st_dev, identity.st_ino, identity.st_ctime_ns]
        require(state.setdefault("inputs", inputs) == inputs, "resupply the original unchanged credential files")
        # Earlier journals predate configurable identities and always targeted gb.
        requested = state.get("acl_prefix", "gb") if options.operation else options.acl_prefix
        configs = [self.request(node, "sentinel", "identities", []) for node in self.nodes]
        prefix = resolve_prefix(self.inv, configs, requested, self.tier if self.migration else None)
        state["acl_prefix"] = prefix
        self.roles = identities(prefix)
        self.user = self.roles[self.tier].get(self.role)
        self.old = self.new = None
        if self.migration:
            require(not options.old_file and not options.new_file and
                    {key for key, value in supplied.items() if value} == set(FILES[self.tier]) and
                    options.ops_password_file, "provide exactly the installer ACL files for the migrating tier")
            users = dict(zip(self.roles[self.tier].values(),
                             [password(supplied[key]) for key in FILES[self.tier]] + [password(options.ops_password_file)]))
            self.credentials[self.tier] = users
            self.policy[self.tier] = profiles(self.tier, users, prefix)
            if self.tier == "redis" and self.open_sentinel:
                require(options.sentinel_ops_file, "scenario E needs a new Sentinel operator file")
                users = {"sentinel-ops": password(options.sentinel_ops_file)}
                self.credentials["sentinel"] = users
                self.policy["sentinel"] = profiles("sentinel", users, prefix, True)
        else:
            require(options.old_file and options.new_file and not any(supplied.values()) and
                    not options.ops_password_file, "provide only old and new role files and applicable operator files")
            self.old = password(options.old_file, legacy=True)
            self.new = password(options.new_file)
            require(self.old != self.new, "new password must differ from the old password")
        values = [v for users in self.credentials.values() for v in users.values()] or [self.old, self.new]
        for side in ROLES:
            mode = self.inv[side + "_auth"]
            path_option = getattr(options, side + "_ops_file")
            if side in self.credentials:
                require(side != self.tier or not path_option, "use --ops-password-file for migrating tier")
                self.management[side] = [side + "-ops", self.credentials[side][side + "-ops"]]
            elif side == self.tier and self.role == "operator":
                require(not path_option, "operator rotation uses old and new files")
                self.management[side] = [self.user, self.old]
            elif side == "redis":
                if self.tier == "sentinel":
                    require(not path_option, "unexpected Redis management file")
                    continue
                require(path_option, "Redis operator file required")
                self.management[side] = ["redis-ops", password(path_option, legacy=True)]
                values.append(self.management[side][-1])
            else:
                require(path_option, "Sentinel management file required")
                secret = password(path_option, legacy=True)
                values.append(secret)
                self.management[side] = [secret] if mode == "password" else ["sentinel-ops", secret]
        require(len(values) == len(set(values)), "credentials must be distinct")

    def record(self, **updated):
        self.state.update(updated)
        save(self.path, self.state)

    def mark(self, node, step, status):
        self.state["nodes"].setdefault(node["id"], {})[step] = status
        self.record()

    def auth(self, node, side):
        auth = self.management[side]
        if self.role == "operator" and self.tier == side and self.state["phase"] == "revoking":
            return [self.user, self.new]
        if side in self.credentials and not self.request(node, side, "ping", auth):
            require(not (side == "sentinel" and self.scenario_e), "existing Sentinel operator required")
            return []
        return auth

    def request(self, node, tier, action, auth=None, **arguments):
        if auth is None:
            auth = self.auth(node, tier)
        payload = dict(ip=node["ip"], tier=tier, action=action, auth=auth, user=self.user if tier == self.tier else None,
                       users=list(self.credentials.get(tier, {})),
                       group=self.inv["group"], **arguments)
        if action == "inspect":
            payload["senders"] = self.senders()
            payload["candidates"] = ({name: digest(value) for users in self.credentials.values()
                                      for name, value in users.items()} if self.migration else
                                     {self.user: digest(self.new)})
        result = subprocess.run(
            ["/usr/bin/ssh", "-F", "/dev/null", "-oBatchMode=yes", "-oStrictHostKeyChecking=yes",
             "-oCheckHostIP=yes", "-oUpdateHostKeys=no", "-oConnectTimeout=5",
             "-oUserKnownHostsFile=" + self.inv["known_hosts"], "-oGlobalKnownHostsFile=/dev/null",
             "-oClearAllForwardings=yes", "-oForwardAgent=no", "--", node["ssh"], self.remote],
            input=json.dumps(payload).encode(), capture_output=True, timeout=20, check=False,
        )
        require(result.returncode == 0, f"{node['id']} {tier}: SSH or guarded {action} failed")
        return json.loads(result.stdout)["result"]

    def inspect(self, *, refresh=False, repair=None):
        nodes = self.inv["nodes"]
        ips = {node["ip"] for node in nodes}
        data = {}
        for node in nodes:
            status = {"sentinel": self.request(node, "sentinel", "inspect")}
            if "redis" in self.management:
                status["redis"] = self.request(node, "redis", "inspect")
            for side, result in status.items():
                if self.inv[side + "_auth"] == "acl":
                    require(managed_users(side, result["names"]) == set(self.roles[side].values()),
                            "live ACL identities differ from deployment")
            data[node["ip"]] = status
        # Sentinel discovery, reported roles and epochs must agree at every observer.
        sentinel_ids = {status["sentinel"]["myid"] for status in data.values()}
        require(len(sentinel_ids) == 3, "Sentinel IDs must be distinct")
        views = set()
        # Only a journaled sender may temporarily be missing during its own repair.
        source, role = repair or (None, None)
        replica = source if role == "replication" else None
        for ip, status in data.items():
            sent = status["sentinel"]
            monitor = sent["monitor"]
            views.add((monitor["ip"], monitor["config-epoch"]))
            reconnect = ip == source and role == "monitoring"
            peer_repair = role == "peer" and source == ip
            require(monitor["ip"] in ips and monitor["port"] == "3001" and monitor["quorum"] == "2" and
                    (monitor["flags"] == "master" or (reconnect and "o_down" not in monitor["flags"])) and
                    (sent["quorum"].startswith("OK 3 ") or (peer_repair and sent["quorum"].startswith(("OK 2 ", "NOQUORUM")))),
                    "Sentinel quorum or primary is not stable")
            require({r["ip"] for r in sent["replicas"]} == ips - {monitor["ip"]} and
                    all(r["port"] == "3001" and (r["ip"] == replica or reconnect or
                        (r["flags"] == "slave" and r["master-link-status"] == "ok"))
                        for r in sent["replicas"]), "Sentinel replica view is not healthy")
            require({r["ip"] for r in sent["peers"]} == ips - {ip} and
                    {r["runid"] for r in sent["peers"]} == sentinel_ids - {sent["myid"]} and
                    all(r["port"] == "30001" and (peer_repair or
                        (r["flags"] == "sentinel" and int(r["last-ok-ping-reply"]) < int(monitor["down-after-milliseconds"])))
                        for r in sent["peers"]), "Sentinel peer view is not healthy")
            if "redis" in status:
                rep = status["redis"]["replication"]
                healthy = (rep["role"] == "master" and rep["connected_slaves"] in (("1", "2") if replica else ("2",))) if ip == monitor["ip"] else (
                    rep["role"] == "slave" and rep["master_host"] == monitor["ip"] and
                    rep["master_port"] == "3001" and (ip == replica or rep["master_link_status"] == "up") and
                    rep["master_sync_in_progress"] == "0")
                require(healthy, "Redis replication is not healthy")
        require(len(views) == 1, "Sentinel primary or epoch disagrees")
        primary, epoch = views.pop()
        generation = [primary, epoch, {ip: {side: value["run"] for side, value in state.items()}
                                       for ip, state in data.items()}]
        if self.state.get("generation") and not refresh:
            require(generation == self.state["generation"], "process or topology changed; revalidate before recovery")
        return data, generation


    def write(self, node, side, action, data, **args):
        primary, epoch, _ = self.state["generation"]
        require(self.request(node, side, action, run=data[node["ip"]][side]["run"],
                             primary=primary, epoch=epoch, **args) is True, "remote write not acknowledged")

    def change(self, data, node, side, user, rules, auth=None):
        step = side + "/" + user
        account = data[node["ip"]][side]["accounts"][user]
        self.mark(node, step, "pending")
        self.write(node, side, "acl" if rules else "delete", data, identity=user, rules=rules, auth=auth,
                   expected=account["acl"], exists=bool(account["flags"]))
        self.mark(node, step, "written")

    def receiver_check(self, data, stage):
        for node in self.nodes:
            receiver = data[node["ip"]][self.tier]
            account = receiver["accounts"][self.user]
            require("on" in account["flags"] and "nopass" not in account["flags"] and not receiver["legacy"],
                    "role is not an enabled password-protected ACL user")
            old, new = [digest(self.old)], [digest(self.new)]
            both = sorted(old + new)
            allowed = {"initial": [old], "preparing": [old, both], "overlap": [both], "revoking": [both, new],
                       "rolling-back": [old, both], "complete": [new], "rolled-back": [old]}[stage]
            live, disk = account["acl"], account["disk"]
            require(live in allowed and disk in allowed, f"{node['id']}: unexpected receiver credentials")
            for value in (self.old, self.new):
                require(self.request(node, self.tier, "ping", [self.user, value]) is (digest(value) in live),
                        f"{node['id']}: fresh authentication mismatch")

    def receivers(self, stage):
        data, _ = self.inspect()
        adding = stage == "preparing"
        target = sorted([digest(self.old), digest(self.new)]) if adding else [
            digest(self.new if stage == "revoking" else self.old)]
        for node in self.nodes:
            self.receiver_check(data, stage)
            if not adding:
                self.check_senders(data, int(stage == "revoking"))
            account = data[node["ip"]][self.tier]["accounts"][self.user]
            if account["acl"] != target or account["disk"] != target:
                # A previous write may have reached memory but failed before rewrite.
                self.change(data, node, self.tier, self.user, ["resetpass", *("#" + value for value in target)])
                data, _ = self.inspect()
            self.mark(node, self.user, stage)
        self.receiver_check(data, {"preparing": "overlap", "revoking": "complete",
                                   "rolling-back": "rolled-back"}[stage])
        if not adding:
            self.check_senders(data, int(stage == "revoking"))
        return data

    def sender_links(self, data, primary, sender, role, username):
        source = sender["ip"]
        if role == "replication":
            if source == primary:
                return set()
            peers = [(primary, "redis", None)]
        elif role == "monitoring":
            tag = "sentinel-" + data[source]["sentinel"]["myid"][:8]
            peers = [(node["ip"], "redis", tag) for node in self.inv["nodes"]]
        elif role == "peer":
            tag = "sentinel-" + data[source]["sentinel"]["myid"][:8]
            peers = [(node["ip"], "sentinel", tag) for node in self.inv["nodes"] if node["ip"] != source]
        else:
            return set()
        found = set()
        for receiver, tier, tag in peers:
            connections = data[receiver][tier]["clients"]
            matches = [client for client in connections if client["addr"].rsplit(":", 1)[0] == source and
                       (username is None or client["user"] == username) and (("S" in client["flags"]) if tag is None else
                                                       client["name"].startswith(tag + "-"))]
            require(len(matches) == (2 if role == "monitoring" else 1),
                    f"{sender['id']}: link identity ambiguous")
            if role == "monitoring":
                require({client["name"].rsplit("-", 1)[-1] for client in matches} == {"cmd", "pubsub"} and
                        any(int(client["sub"]) > 0 for client in matches), f"{sender['id']}: monitor links incomplete")
            found.update(f"{receiver}/{client['id']}" for client in matches)
        return found

    def senders(self):
        if self.migration:
            return ("replication", "monitoring") if self.tier == "redis" else ("peer",)
        return (self.role,) if self.role in ("replication", "monitoring", "peer") else ()

    def outgoing(self, data, node, role):
        status = data[node["ip"]]["redis" if role == "replication" else "sentinel"]
        key = "monitor_" if role == "monitoring" else ""
        return ((status["monitor_user" if key else "outgoing_user"] or [""])[0],
                (status[key + "outgoing"] or [""])[0])

    def sender_values(self, role):
        user = self.roles[self.tier][role]
        return (("", ""), (user, self.credentials[self.tier][user])) if self.migration else (
            (user, self.old), (user, self.new))

    def check_senders(self, data, target):
        for role in self.senders():
            values = self.sender_values(role)
            for node in self.nodes:
                actual = self.outgoing(data, node, role)
                require(actual in values and (target is None or actual == values[target]),
                        f"{node['id']}: unexpected durable {role} credentials")
                self.sender_links(data, self.state["generation"][0], node, role, actual[0] or "default")

    def switch_senders(self, data, target):
        primary = self.state["generation"][0]
        nodes = sorted(self.nodes, key=lambda node: node["ip"] == primary)
        for role in self.senders():
            side = "redis" if role == "replication" else "sentinel"
            values = self.sender_values(role)
            username, secret = values[target]
            for node in nodes:
                ip = node["ip"]
                step = "sender/" + role
                progress = self.state["nodes"].get(node["id"], {}).get(step)
                actual = self.outgoing(data, node, role)
                require(actual in values, "unexpected persisted sender credentials")
                if actual == values[target] and progress not in ("pending", "refresh"):
                    self.sender_links(data, primary, node, role, username or "default")
                    continue
                links = self.sender_links(data, primary, node, role, None)
                self.mark(node, step, "pending")
                self.write(node, side, role, data, sender=username, secret=secret)
                if role == "replication" and links:
                    data, _ = self.inspect()
                    if links.intersection(self.sender_links(data, primary, node, role, None)):
                        self.write(nodes[-1], "redis", "kill-replica", data, id=next(iter(links)).split("/")[1],
                                   source=ip)
                deadline = time.monotonic() + 45
                offset = int(data[primary]["redis"]["replication"]["master_repl_offset"]) if role == "replication" else 0
                while True:
                    try:
                        fresh, _ = self.inspect()
                        refreshed = self.sender_links(fresh, primary, node, role, username or "default")
                        require(not links.intersection(refreshed), "sender sockets have not refreshed")
                        if role == "replication" and ip != primary:
                            require(int(fresh[ip]["redis"]["replication"]["slave_repl_offset"]) >= offset,
                                    "replica has not caught up")
                        require(self.outgoing(fresh, node, role) == values[target], "sender not persisted")
                        data = fresh
                        break
                    except Stop:
                        if time.monotonic() >= deadline:
                            raise
                        time.sleep(1)
                self.mark(node, step, "verified" if target else "restored")
        self.check_senders(data, target)
        return data

    def migration_check(self, data, stage):
        for side, users in self.credentials.items():
            existing_operator = side == "sentinel" and self.scenario_e
            for node in self.nodes:
                status = data[node["ip"]][side]
                require(set(status["names"]) <= {"default", *users} and not status["legacy"],
                        "migration requires a managed password-free listener")
                for user, secret in users.items():
                    account = status["accounts"][user]
                    present = bool(account["flags"])
                    expected = [digest(secret)]
                    retained = user == "sentinel-ops" and existing_operator
                    if stage in ("initial", "rolled-back"):
                        require(present == retained, "unexpected pre-existing ACL identity")
                    if retained or stage in ("overlap", "revoking", "complete"):
                        require(present, "missing named identity")
                    require((not present or ("on" in account["flags"] and account["acl"] == expected and
                                             "nopass" not in account["flags"])) and
                            account["disk"] in ([], expected), "unexpected migration credential")
                    if stage not in ("preparing", "rolling-back"):
                        require(account["disk"] == account["acl"], "migration ACL not persisted")
                    if present and stage not in ("preparing", "rolling-back"):
                        expected_rules = permissions(self.policy[side][user])
                        require(permissions(account["rules"]) == permissions(account["stored"]) == expected_rules,
                                f"{node['id']}: named role permissions differ from installer policy")
                    if present:
                        require(self.request(node, side, "ping", [user, secret]), "named login failed")
                default = status["accounts"]["default"]
                anonymous = "nopass" in default["flags"] and "on" in default["flags"]
                restricted = side != self.tier
                if stage != "revoking":
                    expected_open = stage != "complete" or restricted
                    require(anonymous == expected_open and self.request(node, side, "ping", []) is expected_open,
                            "unexpected anonymous access")
                if stage == "complete":
                    stored = default["stored"]
                    if restricted:
                        require(permissions(default["rules"]) == permissions(stored) == permissions(self.policy[side]["default"]),
                                "restricted Sentinel selectors not persisted")
                        require(self.request(node, side, "restricted", []), "anonymous Sentinel policy mismatch")
                    else:
                        require("off" in stored and "off" in default["flags"], "anonymous revocation not durable")

    def provision(self, data):
        self.migration_check(data, "preparing")
        for side, users in self.credentials.items():
            for node in self.nodes:
                self.mark(node, side + "/readiness", "pending")
                self.write(node, side, "readiness", data)
                self.mark(node, side + "/readiness", "reconciled")
        for side, users in self.credentials.items():
            for node in self.nodes:
                for identity in reversed(users):
                    if identity == "sentinel-ops" and self.scenario_e:
                        continue
                    self.change(data, node, side, identity, ["reset", *self.policy[side][identity]])
                self.mark(node, side, "named accounts staged")
                data, _ = self.inspect()
                self.migration_check(data, "preparing")
        self.migration_check(data, "overlap")
        return data

    def migrate_finish(self, data, undo=False):
        for side, users in self.credentials.items():
            for node in self.nodes:
                self.migration_check(data, "rolling-back" if undo else "revoking")
                self.check_senders(data, 0 if undo else 1)
                if undo:
                    for identity in users:
                        if identity == "sentinel-ops" and self.scenario_e:
                            continue
                        account = data[node["ip"]][side]["accounts"][identity]
                        if account["flags"]:
                            self.change(data, node, side, identity, [], auth=[] if not self.scenario_e else None)
                        elif account["disk"]:
                            self.write(node, side, "flush", data)
                else:
                    self.change(data, node, side, "default", self.policy[side]["default"])
                data, _ = self.inspect()
                self.mark(node, side, "removed staged users" if undo else "default reconciled")
        self.migration_check(data, "rolled-back" if undo else "complete")
        self.check_senders(data, 0 if undo else 1)

    def check(self, data, stage):
        if self.migration:
            self.migration_check(data, stage)
        else:
            self.receiver_check(data, stage)

    def recover_sender(self):
        # A lost response normally just needs a replay under healthy HA. If the
        # write broke its own link, repair that sender alone before proceeding.
        pending = [(node, role) for node in self.nodes for role in self.senders()
                   if self.state["nodes"].get(node["id"], {}).get("sender/" + role) == "pending"]
        if not pending:
            return
        require(len(pending) == 1, "ambiguous interrupted senders")
        node, role = pending[0]
        values = self.sender_values(role)
        try:
            data, generation = self.inspect(refresh=True)
            healthy = True
        except Stop:
            healthy = False
            data, generation = self.inspect(refresh=True, repair=(node["ip"], role))
        self.check(data, "revoking" if self.state["phase"] == "revoking" else "overlap")
        actual = self.outgoing(data, node, role)
        if healthy and actual in values:
            # Keep a mandatory reconnect, but retire the interrupted write before
            # another sender can become pending (including a change of direction).
            self.sender_links(data, generation[0], node, role, None)
            self.mark(node, "sender/" + role, "refresh")
            return
        # Only the pending sender may have restarted. Leave the journal generation
        # unchanged so the caller still invalidates pre-restart connection proofs.
        side = "redis" if role == "replication" else "sentinel"
        ip = node["ip"]
        primary, epoch, runs = self.state["generation"]
        if generation != self.state["generation"]:
            updated = {**runs[ip], side: generation[2][ip][side]}
            require(generation == [primary, epoch, {**runs, ip: updated}], "topology changed during sender repair")
        # Only the interrupted migration may contain half of a two-field change.
        require(actual in values or (self.migration and role in ("monitoring", "peer") and
                actual[0] in ("", values[1][0]) and actual[1] in ("", values[1][1])), "unexpected interrupted sender")
        sender, secret = values[0 if self.state["phase"] == "rolling-back" else 1]
        self.write(node, side, role, data, sender=sender, secret=secret, repair=True)
        deadline = time.monotonic() + 45
        while True:
            try:
                fresh, current = self.inspect(refresh=True)
                require(current == generation, "topology changed during sender repair")
                self.sender_links(fresh, self.state["generation"][0], node, role, sender or "default")
                require(self.outgoing(fresh, node, role) == (sender, secret), "repair was not persisted")
                self.mark(node, "sender/" + role, "refresh")
                return
            except Stop:
                if time.monotonic() >= deadline:
                    raise
                time.sleep(1)

    def prepare(self):
        phase = self.state["phase"]
        require(phase in ("initial", "preparing", "prepared", "verified"), "cannot prepare in this phase")
        self.recover_sender()
        data, generation = self.inspect(refresh=True)
        if phase == "initial":
            self.check(data, "initial")
            self.state["generation"] = generation
            self.check_senders(data, 0)
        else:
            self.check(data, "preparing" if phase == "preparing" else "overlap")
        if generation != self.state["generation"]:
            # Invalidate every pre-promotion/restart proof. Reconnect each sender under the new topology.
            for node in self.nodes:
                for role in self.senders():
                    self.state["nodes"].setdefault(node["id"], {})["sender/" + role] = "refresh"
        self.record(phase="preparing", generation=generation)
        data = self.provision(data) if self.migration else self.receivers("preparing")
        self.switch_senders(data, 1)
        self.record(phase="prepared")

    def verify(self):
        require(self.state["phase"] in ("prepared", "verified"), "resume the interrupted action first")
        data, _ = self.inspect()
        self.check(data, "overlap")
        self.check_senders(data, 1)
        self.record(phase="verified")
        return data

    def finalize(self):
        require(self.state["phase"] in ("verified", "revoking"), "verify first")
        resuming = self.state["phase"] == "revoking"
        if resuming:
            self.recover_sender()
        data, generation = self.inspect(refresh=resuming)
        self.check(data, "revoking" if resuming else "overlap")
        if generation != self.state["generation"]:
            self.state["generation"] = generation
            for node in self.nodes:
                for role in self.senders():
                    self.state["nodes"][node["id"]]["sender/" + role] = "refresh"
            self.record()
        if resuming:
            data = self.switch_senders(data, 1)
        else:
            self.check_senders(data, 1)
        self.record(phase="revoking")
        if self.migration:
            self.migrate_finish(data)
        else:
            self.receivers("revoking")
        self.record(phase="complete")

    def rollback(self):
        require(self.state["phase"] in ("preparing", "prepared", "verified", "rolling-back"),
                "rollback prohibited after revocation")
        self.recover_sender()
        data, generation = self.inspect(refresh=True)
        self.check(data, "rolling-back")
        self.record(phase="rolling-back", generation=generation)
        data = self.switch_senders(data, 0)
        if self.migration:
            self.migrate_finish(data, undo=True)
        else:
            self.receivers("rolling-back")
        self.record(phase="rolled-back")


class Parser(argparse.ArgumentParser):
    def error(self, message):
        self.exit(2, "Invalid rotation arguments. See PasswordRotation/README.md.\n")


def parse(argv):
    parser = Parser(allow_abbrev=False, add_help=False)
    parser.add_argument("tier", choices=ROLES)
    parser.add_argument("action", choices=("prepare", "verify", "status", "finalize", "rollback"))
    parser.add_argument("--operation")
    parser.add_argument("--inventory")
    parser.add_argument("--from", dest="migration", choices=["password-free"])
    parser.add_argument("--role")
    parser.add_argument("--acl-prefix")
    parser.add_argument("--confirm-consumers-migrated", action="store_true")
    for flag in ("old", "new", "redis-ops", "sentinel-ops", "ops-password", "app-password",
                 "monitoring-password", "replication-password", "sentinel-password", "sentinel-peer-password"):
        parser.add_argument("--" + flag + "-file")
    args = parser.parse_args(argv)
    flags = [word.partition("=")[0] for word in argv if word.startswith("--")]
    if len(set(flags)) != len(flags) or args.confirm_consumers_migrated != (args.action == "finalize"):
        parser.error("")
    if args.acl_prefix is not None and (args.operation or not re.fullmatch(PREFIX, args.acl_prefix)):
        parser.error("")
    if args.operation is None:
        if (args.action != "prepare" or not args.inventory or bool(args.role) == bool(args.migration)
                or args.role and (args.role not in ROLES[args.tier] or not args.old_file or not args.new_file)
                or args.migration and (args.old_file or args.new_file or not args.ops_password_file)):
            parser.error("")
    elif (not re.fullmatch(ID, args.operation) or args.inventory or args.role or args.migration or
          args.action == "status" and len(flags) != 1):
        parser.error("")
    return args


@contextlib.contextmanager
def exclusive():
    trusted_parents(STATE.parent)
    # Older controllers must be disabled before use. Their lock is a different inode.
    try:
        LEGACY_STATE.lstat()
    except FileNotFoundError:
        pass
    else:
        raise Stop("legacy rotation state present, stop and reconcile before proceeding")
    STATE.parent.mkdir(mode=0o700, exist_ok=True)
    trusted_parents(STATE)
    STATE.mkdir(mode=0o700, exist_ok=True)
    fd = os.open(STATE, os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        info = os.fstat(fd)
        require(info.st_uid == 0 and stat.S_IMODE(info.st_mode) == 0o700, "unsafe journal directory")
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise Stop("controller busy") from None
        yield
    finally:
        os.close(fd)


def load(path):
    state = json.loads(private(path).read_bytes())
    require(state["id"] == path.stem and re.fullmatch(ID, path.stem), "journal identity mismatch")
    return state


def execute(args):
    if args.operation:
        path = STATE / (args.operation + ".json")
        state = load(path)
        require(state["tier"] == args.tier, "wrong tier for operation")
        if args.action == "status":
            print(json.dumps({key: state[key] for key in ("id", "tier", "role", "phase", "nodes")}))
            return
        require(state["phase"] not in FINISHED, "operation already closed")
        private(state["inventory"]["known_hosts"])
    else:
        inv = inventory(args.inventory)
        mode = inv[args.tier + "_auth"]
        if args.migration:
            require(mode == "none", "only password-free migration is supported")
        else:
            require(mode == "acl" or (args.tier == "sentinel" and mode == "none" and
                    inv["redis_auth"] == "acl" and args.role == "operator"), "role requires ACL authentication")
        op = secrets.token_hex(12)
        state = dict(id=op, inventory=inv, tier=args.tier, role=args.role, phase="initial", nodes={})
        path = STATE / (op + ".json")
        require(not path.exists(), "operation already exists")
    for entry in STATE.glob("*.json"):
        if entry != path and load(entry)["phase"] not in FINISHED:
            raise Stop("unfinished operation " + entry.stem)
    operation = Rotation(state, path, args)
    print("operation=" + state["id"], flush=True)
    getattr(operation, args.action)()
    print("phase=" + state["phase"])


def main():
    args = parse(sys.argv[1:])
    try:
        os.umask(0o077)
        resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
        require(os.geteuid() == 0, "run on the designated controller as root")
        with exclusive():
            execute(args)
    except Stop as error:
        print(str(error), file=sys.stderr)
        return 1
    except Exception:
        print("Rotation stopped. Inspect the journal before retrying.", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
