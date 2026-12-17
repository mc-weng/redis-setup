"""Host-side Redis management, loaded by the controller through pinned SSH."""

import fcntl
import json
import os
from pathlib import Path
import shlex
import socket
import stat
import sys
import resource
import subprocess


class ResponseError(Exception):
    pass


def private_file(path, owner=0):
    path = Path(path)
    if not path.is_absolute() or ".." in path.parts:
        raise ValueError
    for parent in path.parents:
        record = parent.lstat()
        if not stat.S_ISDIR(record.st_mode) or record.st_uid not in (0, owner) or record.st_mode & 0o022:
            raise ValueError
    record = path.lstat()
    if not stat.S_ISREG(record.st_mode) or record.st_uid != owner or record.st_mode & 0o077:
        raise ValueError
    return path


def receive(stream):
    header = stream.readline(16_384)
    if len(header) < 3 or not header.endswith(b"\r\n"):
        raise ValueError
    kind, value = header[:1], header[1:-2]
    if kind == b"-":
        raise ResponseError(value)
    if kind == b"+":
        return value.decode()
    if kind == b":":
        return int(value)
    length = int(value)
    if length == -1:
        return None
    if length < 0 or length > 16_777_216:
        raise ValueError
    if kind == b"*":
        return [receive(stream) for _ in range(length)]
    if kind != b"$":
        raise ValueError
    payload = stream.read(length + 2)
    if len(payload) != length + 2 or not payload.endswith(b"\r\n"):
        raise ValueError
    return payload[:-2].decode()


class Client:
    def __init__(self, host, port):
        self.socket = socket.create_connection((host, port), timeout=5)
        self.stream = self.socket.makefile("rb")

    def close(self):
        self.stream.close()
        self.socket.close()

    def command(self, *args):
        request = [f"*{len(args)}\r\n".encode()]
        for argument in args:
            part = str(argument).encode()
            request.extend((f"${len(part)}\r\n".encode(), part, b"\r\n"))
        self.socket.sendall(b"".join(request))
        return receive(self.stream)


def mapping(items):
    return dict(zip(items[::2], items[1::2]))


def info(message):
    return dict(line.split(":", 1) for line in message.splitlines() if ":" in line and not line.startswith("#"))


def client_rows(reply):
    rows = [dict(word.split("=", 1) for word in line.split() if "=" in word) for line in reply.splitlines()]
    return [{key: row[key] for key in ("id", "addr", "name", "user", "flags", "sub") if key in row} for row in rows]


def records(config):
    return [shlex.split(line, comments=False) for line in config.splitlines()
            if line.strip() and not line.lstrip().startswith("#")]


def last(rows, *prefix):
    return next((row[len(prefix):] for row in reversed(rows) if row[:len(prefix)] == list(prefix)), [])


def identity_fields(rows, group):
    """Only return identity fields from unambiguous inline configurations."""
    names, senders = [], {}
    for row in rows:
        directive = row[0].lower()
        if directive in ("include", "aclfile"):
            raise ValueError
        if directive == "user":
            if row[1] in names:
                raise ValueError
            names.append(row[1])
        if directive == "sentinel":
            directive = row[1].lower()
            if directive == "auth-user" and row[2] != group:
                raise ValueError
        elif directive != "masteruser":
            continue
        if directive in ("masteruser", "sentinel-user", "auth-user"):
            size = {"masteruser": 2, "sentinel-user": 3, "auth-user": 4}[directive]
            if len(row) != size or directive in senders:
                raise ValueError
            senders[directive] = row[-1]
    return {"names": names, **senders}


def hash_rule(rows, user):
    return sorted(token[1:] for row in rows if row[:2] == ["user", user]
                  for token in row[2:] if token.startswith("#"))


def quorum(client, group):
    try:
        return client.command("SENTINEL", "CKQUORUM", group)
    except ResponseError as error:
        if error.args[0].startswith(b"NOQUORUM "):
            return "NOQUORUM"
        raise


def diagnostics():
    legacy = Path("/etc/ghostbuster/redis-diagnostics.ready")
    try:
        if not stat.S_ISDIR(legacy.parent.lstat().st_mode):
            raise ValueError
        legacy.lstat()
    except FileNotFoundError:
        pass
    else:
        raise ValueError
    record = json.loads(private_file("/etc/redis-setup/redis-diagnostics.ready").read_text())
    if not all(isinstance(record.get(key), str) and record[key] for key in ("redis", "sentinel")):
        raise ValueError
    return record


def main(request):
    tier = request["tier"]
    port = {"redis": 3001, "sentinel": 30001}[tier]
    name = f"{tier}_{port}"
    owner = __import__("pwd").getpwnam("redis" if tier == "redis" else "redis-sentinel").pw_uid
    config = private_file(f"/opt/redis/{name}/{name}.conf", owner)
    receipt = private_file(f"/opt/redis/.redis-setup/{name}/version")
    rows = records(config.read_text())
    if request["action"] == "identities":
        uid = __import__("pwd").getpwnam("redis").pw_uid
        redis = private_file("/opt/redis/redis_3001/redis_3001.conf", uid)
        return {"redis": identity_fields(records(redis.read_text()), request["group"]),
                "sentinel": identity_fields(rows, request["group"])}
    attestation = diagnostics()
    pid = int(Path(f"/run/{name}/{tier}.pid").read_text())
    if pid <= 1 or Path(f"/proc/{pid}").stat().st_uid != owner:
        raise ValueError
    limits = Path(f"/proc/{pid}/limits").read_text().splitlines()
    core = next(line for line in limits if line.startswith("Max core file size")).split()
    if (core[4:6] != ["0", "0"] or Path("/proc/sys/kernel/core_pattern").read_text().startswith("|")
            or last(rows, "crash-log-enabled") != ["no"] or not attestation.get(tier)
            or attestation.get("collectors_reviewed") is not True):
        raise ValueError
    client = Client(request["ip"], port)
    credential = request["auth"]
    try:
        if credential:
            try:
                if client.command("AUTH", *credential) != "OK":
                    raise ValueError
            except ResponseError as error:
                if request["action"] == "ping" and error.args[0].startswith(b"WRONGPASS "):
                    return False
                raise
        if request["action"] == "restricted":
            client.command("SENTINEL", "GET-MASTER-ADDR-BY-NAME", request["group"])
            for command in (("ACL", "LIST"), ("SUBSCRIBE", "__sentinel__:hello")):
                try:
                    client.command(*command)
                except ResponseError as error:
                    if error.args[0].startswith(b"NOPERM "):
                        continue
                    raise
                return False
            return True
        if request["action"] == "ping":
            try:
                return client.command("PING") == "PONG"
            except ResponseError as error:
                if not credential and error.args[0].startswith((b"NOAUTH ", b"NOPERM ")):
                    return False
                raise
        server = info(client.command("INFO", "server"))
        if server["redis_version"].split(".")[0] not in ("7", "8") or server["redis_mode"] != (
            "standalone" if tier == "redis" else "sentinel"
        ):
            raise ValueError
        if (int(server["process_id"]) != pid or attestation[tier] != server["run_id"]
                or receipt.read_text().strip() != server["redis_version"]):
            raise ValueError
        action, user, group = request["action"], request["user"], request["group"]
        if tier == "redis":
            current = mapping(client.command("CONFIG", "GET", "save", "appendonly"))
            if current != {"save": " ".join(last(rows, "save")), "appendonly": " ".join(last(rows, "appendonly"))}:
                raise ValueError
        rewrite = ("CONFIG", "REWRITE") if tier == "redis" else ("SENTINEL", "FLUSHCONFIG")
        if action == "inspect":
            users = request["users"] or ([user] if user else [])
            policies = {parts[1]: parts[2:] for parts in (line.split() for line in client.command("ACL", "LIST"))}
            # Compare hashes locally. Sentinel-only operations need no Redis
            # management credential to check the colocated persisted ACL.
            stored = rows
            if tier == "sentinel":
                uid = __import__("pwd").getpwnam("redis").pw_uid
                paired = private_file("/opt/redis/redis_3001/redis_3001.conf", uid)
                stored = rows + records(paired.read_text())
            for identity, candidate in request["candidates"].items():
                if any(row[0] == "user" and row[1] != identity and "#" + candidate in row[2:] for row in stored):
                    raise ValueError
                if any("#" + candidate in policy for name, policy in policies.items() if name != identity):
                    raise ValueError
            accounts = {}
            for identity in ["default", *users]:
                acl = client.command("ACL", "GETUSER", identity)
                record = mapping(acl) if acl else {}
                accounts[identity] = {
                    "rules": policies.get(identity, []),
                    "flags": record.get("flags", []),
                    "acl": sorted(record.get("passwords", [])),
                    "disk": hash_rule(rows, identity),
                    "stored": last(rows, "user", identity),
                }
            names = list(policies)
            if "requirepass" in [row[0] for row in rows] and request["users"]:
                raise ValueError
            response = {
                "run": server["run_id"],
                "legacy": bool(last(rows, "requirepass")),
                "accounts": accounts,
                "names": names,
                "clients": client_rows(client.command("CLIENT", "LIST")),
            }
            if tier == "redis":
                response.update(replication=info(client.command("INFO", "replication")))
                if "replication" in request["senders"]:
                    response.update(outgoing=last(rows, "masterauth"), outgoing_user=last(rows, "masteruser"))
            else:
                response.update(myid=client.command("SENTINEL", "MYID"),
                                monitor=mapping(client.command("SENTINEL", "MASTER", group)),
                                replicas=[mapping(row) for row in client.command("SENTINEL", "REPLICAS", group)],
                                peers=[mapping(row) for row in client.command("SENTINEL", "SENTINELS", group)],
                                quorum=quorum(client, group))
                if "peer" in request["senders"]:
                    response.update(outgoing=last(rows, "sentinel", "sentinel-pass"),
                                    outgoing_user=last(rows, "sentinel", "sentinel-user"))
                if "monitoring" in request["senders"]:
                    response.update(monitor_outgoing=last(rows, "sentinel", "auth-pass", group),
                                    monitor_user=last(rows, "sentinel", "auth-user", group))
            return response
        if request.get("run") != server["run_id"]:
            raise ValueError
        if action == "readiness":
            subprocess.run(["/bin/bash", "-p", "-ec",
                            'source /opt/InstallScripts/scripts/install-redis.sh; setup_reconcile_readiness "$1" "$2"',
                            "migration", tier, str(port)], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            return True
        with os.fdopen(os.open("/run/redis-setup.lock", os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600), "rb+") as lock:
            lock_stat = os.fstat(lock.fileno())
            if lock_stat.st_uid or not stat.S_ISREG(lock_stat.st_mode) or lock_stat.st_mode & 0o022:
                raise ValueError
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            repair = request.get("repair") and action in ("replication", "monitoring", "peer")
            if tier == "redis":
                rep = info(client.command("INFO", "replication"))
                if request["ip"] == request["primary"]:
                    if rep["role"] != "master" or rep["connected_slaves"] != "2":
                        raise ValueError
                elif rep.get("master_host") != request["primary"] or (rep.get("master_link_status") != "up" and not repair):
                    raise ValueError
            else:
                view = mapping(client.command("SENTINEL", "MASTER", group))
                if (view["ip"] != request["primary"] or view["config-epoch"] != request["epoch"]
                        or (view["flags"] != "master" and not (repair and action == "monitoring" and
                            "o_down" not in view["flags"]))
                        or (not (repair and action == "peer") and not quorum(client, group).startswith("OK 3 "))):
                    raise ValueError
            if action in ("acl", "delete"):
                user = request["identity"]
                prior = client.command("ACL", "GETUSER", user)
                live = sorted(mapping(prior)["passwords"]) if prior else []
                if live != request["expected"] or bool(prior) != request["exists"]:
                    raise ValueError
            if action == "acl":
                if client.command("ACL", "SETUSER", user, *request["rules"]) != "OK":
                    raise ValueError
            elif action == "delete":
                if user == "default" or client.command("ACL", "DELUSER", user) != 1:
                    raise ValueError
            elif action == "replication":
                if tier != "redis" or client.command("CONFIG", "SET", "masteruser", request["sender"],
                                                    "masterauth", request["secret"]) != "OK":
                    raise ValueError
            elif action == "monitoring":
                if tier != "sentinel" or client.command("SENTINEL", "SET", group,
                                                       "auth-user", request["sender"], "auth-pass",
                                                       request["secret"]) != "OK":
                    raise ValueError
            elif action == "peer":
                if tier != "sentinel" or client.command("SENTINEL", "CONFIG", "SET", "sentinel-user",
                                                       request["sender"], "sentinel-pass",
                                                       request["secret"]) != "OK":
                    raise ValueError
            elif action == "flush":
                pass
            elif action == "kill-replica":
                matches = [row for row in client_rows(client.command("CLIENT", "LIST"))
                           if row["id"] == request["id"] and "S" in row["flags"] and
                           row["addr"].rsplit(":", 1)[0] == request["source"]]
                if len(matches) != 1 or request["ip"] != request["primary"]:
                    raise ValueError
                if tier != "redis" or client.command("CLIENT", "KILL", "ID", request["id"],
                                                    "TYPE", "replica") != 1:
                    raise ValueError
                return True
            else:
                raise ValueError
            if client.command(*rewrite) != "OK":
                raise ValueError
            return True
    finally:
        client.close()


try:
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    result = main(json.load(sys.stdin))
    print(json.dumps({"result": result}))
except Exception:
    # Remote tracebacks and Redis error text can include configuration or AUTH material.
    sys.exit(1)
