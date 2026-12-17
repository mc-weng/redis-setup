"""Offline validation tests that cannot connect to an inventory or Redis."""

import subprocess
import sys
from pathlib import Path


ENTRY_POINT = Path(__file__).resolve().parents[1] / "rotation.py"
MARKER = "synthetic-secret-marker-never-echo"


def rejects(arguments):
    result = subprocess.run(
        [sys.executable, str(ENTRY_POINT), *arguments],
        capture_output=True,
        timeout=10,
    )
    assert MARKER.encode() not in result.stdout + result.stderr, "CLI echoed an argument value"
    assert result.returncode == 2, f"Expected invalid invocation, received exit {result.returncode}"


def main():
    for tier, unavailable_role, role in (
        ("redis", "peer", "application"),
        ("sentinel", "monitoring", "client"),
    ):
        rejects([tier, "prepare", "--role", unavailable_role])
        rejects([tier, "prepare", "--role", MARKER])
        rejects([tier, "prepare", "--role", role])
        rejects([tier, "prepare", "--from=password-free", "--role", role])
        rejects([tier, "prepare", "--from=password-free", "--old-file", MARKER])
        rejects([tier, "prepare", "--" + MARKER])
        for operation in ("status", "verify", "finalize", "rollback"):
            rejects([tier, operation])
        rejects([tier, "finalize", "--operation", "synthetic-no-such-operation"])
        op = "a" * 24
        rejects([tier, "finalize", "--operation", op])
        rejects([tier, "verify", "--operation", op, "--confirm-consumers-migrated"])
        rejects([tier, "status", "--operation", op, "--old-file", MARKER])
        rejects([tier, "prepare", "--operation", op, "--role", role])
        rejects([tier, "status", "--operation", op, "--operation", op])
        rejects([tier, "prepare", "--from=password", "--inventory", MARKER])
        rejects([tier, "prepare", "--role", role, "--inventory", MARKER, "--old-file", MARKER])
    print("Rotation CLI rejected incomplete and conflicting arguments without echoing values.")


if __name__ == "__main__":
    main()
