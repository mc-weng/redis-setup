"""Offline controller tests. No SSH, live processes, or production journal."""
import contextlib
import copy
import io
import json
import os
from pathlib import Path
import secrets
import sys
import tempfile
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import rotation as r


def mapping(prefix):
    roles = r.identities(prefix)
    return {"redis": {"names": list(roles["redis"].values()), "masteruser": prefix+"-repl"},
            "sentinel": {"names": list(roles["sentinel"].values()), "sentinel-user": prefix+"-sentinel-peer",
                         "auth-user": prefix+"-monitor"}}


def prefix_contract():
    fresh = dict(redis_auth="none", sentinel_auth="none")
    empty = {side: {"names": ["default"]} for side in r.ROLES}
    for prefix in ("redis", "gb", "orders"):
        pair = mapping(prefix)
        for tier in r.ROLES:
            assert r.resolve_prefix(fresh, [empty]*3, None, tier) == "redis"
            assert r.resolve_prefix(fresh, [empty]*3, prefix, tier) == prefix
            credentials = {u: secrets.token_urlsafe(32) for u in pair[tier]["names"]}
            policy = r.profiles(tier, credentials, prefix)
            for user, value in credentials.items():
                assert "#" + r.digest(value) in policy[user]
            if tier == "redis":
                assert "~"+prefix+":synthetic:*" in policy[prefix+"-app"]
            # Complete either second leg with no prefix repeated.
            partial = copy.deepcopy(pair)
            partial[tier] = copy.deepcopy(empty[tier])
            if tier == "redis":
                del partial["sentinel"]["auth-user"]
            else:
                partial["sentinel"].update(names=["sentinel-ops"], **{"auth-user": prefix+"-monitor"})
            inv = dict(redis_auth="acl", sentinel_auth="acl")
            inv[tier+"_auth"] = "none"
            assert r.resolve_prefix(inv, [partial]*3, None, tier) == prefix
            assert r.resolve_prefix(inv, [pair, partial, partial], prefix, tier) == prefix
        inv = dict(redis_auth="acl", sentinel_auth="acl")
        pair["redis"]["names"].append("unrelated")
        assert r.resolve_prefix(inv, [pair]*3, None) == prefix
        for configs, requested in (([pair]*3, "wrong"), ([pair, pair, mapping("wrong")], None)):
            try:
                r.resolve_prefix(inv, configs, requested)
            except r.Stop:
                continue
            raise AssertionError("conflicting prefix accepted")
    print("PASS prefix resolution, policy rendering and both migration orders")


def credential_drift():
    op = object.__new__(r.Rotation)
    op.roles = r.identities("gb")
    op.nodes = [dict(id=str(i), ip=str(i)) for i in range(3)]
    op.role, op.tier, op.user, op.migration = "peer", "sentinel", "gb-sentinel-peer", False
    op.old, op.new = "previous", "replacement"
    both = sorted([r.digest(op.old), r.digest(op.new)])
    op.state = dict(nodes={}, generation=["0", "1", {}])
    op.record = lambda **kw: op.state.update(kw)
    op.sender_links = lambda *args: set()
    op.inspect = lambda: (data, op.state["generation"])
    op.request = lambda node, side, action, auth: r.digest(auth[1]) in data[node["ip"]][side]["accounts"][op.user]["acl"]

    for drift in ("sender", "receiver"):
        data = {n["ip"]: {"sentinel": dict(legacy=False, outgoing_user=[op.user], outgoing=[op.new],
                accounts={op.user: dict(acl=both, disk=both, flags=["on"])})} for n in op.nodes}
        writes = []

        def write(node, side, action, current, **kwargs):
            writes.append(node["ip"])
            current[node["ip"]][side]["accounts"][op.user].update(acl=[r.digest(op.new)], disk=[r.digest(op.new)])
            if len(writes) != 1:
                return
            if drift == "sender":
                current["1"][side]["outgoing"] = [op.old]
            else:
                current["1"][side]["accounts"][op.user]["acl"] = [r.digest("unexpected")]

        op.write = write
        try:
            op.receivers("revoking")
            raise AssertionError(f"{drift} drift ignored")
        except r.Stop as error:
            assert "unexpected" in str(error) and writes == ["0"]
    print("PASS sender and receiver drift stop revocation before the next write")


def interrupted_senders():
    # Drive the production sender loop with deterministic links and lost replies.
    op = object.__new__(r.Rotation)
    op.roles = r.identities("gb")
    op.nodes = [dict(id=str(i), ip=str(i)) for i in range(3)]
    op.role, op.tier, op.migration = "peer", "sentinel", False
    op.inv = dict(nodes=op.nodes)
    op.old, op.new = "previous", "replacement"
    generation = ["2", "1", {n["ip"]: {"sentinel": n["ip"]} for n in op.nodes}]
    op.state = dict(nodes={n["id"]: {} for n in op.nodes}, generation=generation, phase="preparing")
    op.record = lambda **kw: op.state.update(kw)
    op.check = lambda data, stage: None
    op.receivers = lambda stage: None
    before, after = op.sender_values("peer")
    data = {n["ip"]: {"sentinel": dict(outgoing_user=[before[0]], outgoing=[before[1]], link=1)}
            for n in op.nodes}
    op.inspect = lambda **kw: (data, generation)
    op.sender_links = lambda d, p, n, role, username: {d[n["ip"]]["sentinel"]["link"]}
    failures = ["1", "0"]

    def write(node, side, action, current, **kw):
        item = data[node["ip"]][side]
        if action == "acl":
            assert kw["identity"] == "default"
            item["accounts"]["default"].update(flags=["off"], stored=["off"])
            return
        item.update(outgoing_user=[kw["sender"]], outgoing=[kw["secret"]], link=item["link"]+1)
        if failures and failures[0] == node["id"]:
            failures.pop(0)
            raise r.Stop("lost reply")

    op.write = write
    for action in (lambda: op.switch_senders(data, 1), op.rollback):
        try:
            action()
            raise AssertionError("interruption not reached")
        except r.Stop as error:
            assert str(error) == "lost reply"
        assert sum(info.get("sender/peer") == "pending" for info in op.state["nodes"].values()) == 1
    op.rollback()
    assert op.state["phase"] == "rolled-back"
    op.check_senders(data, 0)

    # A disrupted, partially persisted migration refresh during revocation
    # can only repair the journaled sender with the already-staged credentials.
    op.migration, op.role = True, None
    op.credentials = {"sentinel": {after[0]: after[1]}}
    del op.check
    op.scenario_e = False
    op.policy = {"sentinel": {after[0]: ["on"], "default": ["off"]}}
    op.request = lambda node, side, action, auth: auth == list(after)
    expected = [r.digest(after[1])]
    for partial in ((after[0], ""), ("", after[1])):
        op.state["phase"] = "revoking"
        op.mark(op.nodes[0], "sender/peer", "pending")
        for item in data.values():
            item["sentinel"].update(outgoing_user=[after[0]], outgoing=[after[1]], legacy=False,
                names=["default", after[0]], accounts={
                    "default": dict(flags=["on", "nopass"], acl=[]),
                    after[0]: dict(flags=["on"], acl=expected, disk=expected, rules=["on"], stored=["on"])})
        data["0"]["sentinel"].update(outgoing_user=[partial[0]], outgoing=[partial[1]])
        data["1"]["sentinel"].update(outgoing_user=[], outgoing=[])

        def inspect(*, refresh=False, repair=None):
            if op.outgoing(data, op.nodes[0], "peer") == partial and repair != ("0", "peer"):
                raise r.Stop("unhealthy pending peer")
            if not refresh and generation != op.state["generation"]:
                raise r.Stop("process changed")
            return copy.deepcopy(data), generation

        op.inspect = inspect
        previous = generation
        generation = [*previous[:2], {**previous[2], "1": {"sentinel": "unrelated"}}]
        try:
            op.finalize()
            raise AssertionError("unrelated restart accepted during repair")
        except r.Stop:
            assert op.outgoing(data, op.nodes[0], "peer") == partial
        generation = [*previous[:2], {**previous[2], "0": {"sentinel": secrets.token_hex(4)}}]
        op.finalize()
        assert op.state["phase"] == "complete"
        op.check_senders(data, 1)
    print("PASS interrupted sender reversal and partial peer repair during revocation")


def asymmetric_quorum():
    op = object.__new__(r.Rotation)
    op.roles = r.identities("gb")
    op.nodes = [dict(ip=str(i)) for i in range(3)]
    op.inv = dict(nodes=op.nodes)
    op.inv["sentinel_auth"] = "acl"
    op.management, op.state = {"sentinel": []}, {}
    degraded = set()

    def inspect(node, tier, action):
        ip = node["ip"]
        bad = ip in degraded
        return dict(run=ip, myid=ip, names=["default", *op.roles["sentinel"].values()], quorum="NOQUORUM" if bad else "OK 3 usable Sentinels.",
                    monitor={"ip":"0", "port":"3001", "config-epoch":"5", "quorum":"2",
                             "flags":"master", "down-after-milliseconds":"3000"},
                    replicas=[{"ip":peer, "port":"3001", "flags":"slave", "master-link-status":"ok"}
                              for peer in ("1", "2")],
                    peers=[{"ip":peer, "runid":peer, "port":"30001", "last-ok-ping-reply":"10",
                            "flags":"sentinel,disconnected" if bad else "sentinel"}
                           for peer in ("0", "1", "2") if peer != ip])

    op.request = inspect
    op.state["generation"] = op.inspect()[1]
    degraded.add("1")
    op.inspect(repair=("1", "peer"))
    for repair in (None, ("2", "peer"), ("1", "monitoring")):
        try:
            op.inspect(repair=repair)
            raise AssertionError("unrelated quorum loss accepted")
        except r.Stop:
            pass
    degraded.add("2")
    try:
        op.inspect(repair=("1", "peer"))
        raise AssertionError("multiple impaired observers accepted")
    except r.Stop:
        pass
    print("PASS only the journaled peer can have an impaired outbound view")


def main():
    prefix_contract()
    credential_drift()
    asymmetric_quorum()
    interrupted_senders()
    # Exercise the real trusted ancestor checks outside world-writable /tmp.
    with tempfile.TemporaryDirectory(dir=Path.home()) as tmp:
        directory = Path(tmp)
        r.STATE = directory / "redis-setup" / "rotation"
        r.LEGACY_STATE = directory / "legacy"
        r.LEGACY_STATE.mkdir()
        try:
            with r.exclusive():
                raise AssertionError("legacy state accepted")
        except r.Stop as exc:
            assert "legacy rotation state" in str(exc)
        r.LEGACY_STATE.rmdir()
        names = ["old", "new", "redis", "sentinel"]
        tokens = {key: secrets.token_urlsafe(32) for key in names}
        for key, value in tokens.items():
            (directory / key).write_text(value)
        inv = dict(group="synthetic", redis_auth="acl", sentinel_auth="acl", known_hosts=str(directory / "hosts"),
                   nodes=[dict(id=str(i), ip=f"10.11.12.{i}", ssh=f"root@node{i}") for i in range(1, 4)])
        (directory / "hosts").touch()
        (directory / "inventory").write_text(json.dumps(inv))
        files = ["--old-file", str(directory / "old"), "--new-file", str(directory / "new"),
                 "--redis-ops-file", str(directory / "redis"), "--sentinel-ops-file", str(directory / "sentinel")]
        start = ["redis", "prepare", "--inventory", str(directory / "inventory"), "--role", "application", *files]
        old, new = (r.digest(tokens[name]) for name in ("old", "new"))
        accounts = {n["ip"]: dict(flags=["on"], acl=[old], disk=[old]) for n in inv["nodes"]}
        failure = ["2"]

        def inspect(self, *, refresh=False):
            return {ip: {"redis": dict(run=ip, legacy=False, accounts={"gb-app": record})}
                    for ip, record in accounts.items()}, ["10.11.12.1", "9", {}]

        def request(self, node, tier, action, auth=None, **kw):
            if action == "identities":
                return mapping("gb")
            account = accounts[node["ip"]]
            if action == "ping":
                return r.digest(auth[1]) in account["acl"]
            assert action == "acl" and kw["expected"] == account["acl"]
            account["acl"] = sorted(value[1:] for value in kw["rules"] if value.startswith("#"))
            if failure and failure[0] == node["id"]:
                failure.pop()
                raise r.Stop("synthetic interruption")
            account["disk"] = account["acl"]
            return True

        def call(args, error=None):
            output = io.StringIO()
            try:
                with r.exclusive(), contextlib.redirect_stdout(output):
                    r.execute(r.parse(args))
                assert error is None, "operation unexpectedly succeeded"
            except r.Stop as exc:
                assert error and error in str(exc), str(exc)
            audit = output.getvalue() + "".join(path.read_text() for path in r.STATE.glob("*.json"))
            assert not any(secret in audit or r.digest(secret) in audit for secret in tokens.values())
            return output.getvalue()

        with patch.object(r.Rotation, "inspect", inspect), \
                patch.object(r.Rotation, "request", request):
            with r.exclusive():
                assert r.STATE.parent.stat().st_mode & 0o777 == 0o700
                assert r.STATE.stat().st_mode & 0o777 == 0o700
                call(start, "busy")
            call(start, "interruption")
            journal, = r.STATE.glob("*.json")
            assert journal.stat().st_mode & 0o777 == 0o600
            assert r.load(journal)["phase"] == "preparing"
            legacy = r.load(journal)
            assert legacy.pop("acl_prefix") == "gb"
            r.save(journal, legacy)
            op = ["--operation", journal.stem]
            assert "pending" in call(["redis", "status", *op])
            call(start, "unfinished")
            call(["redis", "prepare", *op, *files])
            call(["redis", "verify", *op, *files])
            finish = ["redis", "finalize", *op, *files, "--confirm-consumers-migrated"]
            swapped = finish.copy()
            i, j = swapped.index("--old-file")+1, swapped.index("--new-file")+1
            swapped[i], swapped[j] = swapped[j], swapped[i]
            call(swapped, "original unchanged")
            failure.append("2")
            call(finish, "interruption")
            call(["redis", "rollback", *op, *files], "prohibited")
            call(finish)
            assert all(a["acl"] == a["disk"] == [new] for a in accounts.values())
            assert r.load(journal)["phase"] == "complete"
            for account in accounts.values():
                account.update(acl=[old], disk=[old])
            call(start)
            second, = [p for p in r.STATE.glob("*.json") if p != journal]
            undo = ["redis", "rollback", "--operation", second.stem, *files]
            failure.append("1")
            call(undo, "interruption")
            call(undo)
            assert all(a["acl"] == a["disk"] == [old] for a in accounts.values())
            assert r.load(second)["phase"] == "rolled-back"
    print("PASS controller exclusion, secret-free checkpoints, resumed prepare, revocation and rollback")


if __name__ == "__main__":
    os.umask(0o077)
    main()
