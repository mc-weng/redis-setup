"""Send a single test command using RESP2, without exposing AUTH arguments."""

import socket
import sys
from pathlib import Path


def command(connection, arguments):
    request = [b"*%d\r\n" % len(arguments)]
    for argument in arguments:
        request.extend((b"$%d\r\n" % len(argument), argument, b"\r\n"))
    connection.sendall(b"".join(request))


def reply(stream):
    tag = stream.read(1)
    if not tag:
        raise EOFError
    value = stream.readline().removesuffix(b"\r\n")
    if tag == b"-":
        # Keep only error classes. Some old releases use ERR for wrong AUTH.
        error_class, _, message = value.partition(b" ")
        if error_class == b"ERR" and message.lower().startswith(
            (b"invalid password", b"invalid username-password pair")
        ):
            error_class = b"WRONGPASS"
        known = {b"ERR", b"WRONGPASS", b"NOAUTH", b"NOPERM", b"DENIED", b"LOADING",
                 b"READONLY", b"NOQUORUM", b"MASTERDOWN", b"NOMASTERLINK"}
        return error_class.decode() if error_class in known else "REDIS_ERROR"
    if tag in (b"$", b"*"):
        size = int(value)
        if size == -1:
            return None
        if tag == b"*":
            return [reply(stream) for _ in range(size)]
        value = stream.read(size)
        if len(value) != size or stream.read(2) != b"\r\n":
            raise EOFError
    return value.decode("ascii")


def show(value):
    if isinstance(value, list):
        for item in value:
            show(item)
    elif value is not None:
        print(value.replace("\r", ""))


def main():
    host, port, credential, *arguments = sys.argv[1:]
    with socket.create_connection((host, int(port)), timeout=1) as connection:
        with connection.makefile("rb") as stream:
            if credential != "-":
                username = None
                if ":" in credential:
                    username, credential = credential.split(":", 1)
                password = Path(credential).read_bytes().rstrip(b"\n")
                auth = (b"AUTH", password) if username is None else (
                    b"AUTH", username.encode("ascii"), password
                )
                command(connection, auth)
                response = reply(stream)
                if response != "OK":
                    print(response if response in {"WRONGPASS", "NOAUTH", "ERR", "DENIED", "LOADING"} else "AUTH_ERROR")
                    return
            command(connection, [argument.encode("ascii") for argument in arguments])
            show(reply(stream))


if __name__ == "__main__":
    try:
        main()
    except ConnectionRefusedError:
        print("REFUSED")
    except (EOFError, OSError, ValueError):
        print("UNAVAILABLE")
