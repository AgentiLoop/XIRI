#!/usr/bin/env python3
"""Bounded, acknowledged serial commands for an existing disposable XIRI guest.

The guest must already be at a csh prompt. Transfers disable history expansion
before sending uuencoded data, which can contain exclamation marks.
Transfers use uudecode, not binary printf. Successful commands do not establish
render completion; independently verify transferred bytes before loading code.
"""
import argparse
import binascii
import re
import shlex
import tempfile
import time
import uuid
from pathlib import Path


def acknowledgment(data, token):
    match = re.search(rb"(?:^|[\r\n])" + re.escape(token.encode()) + rb":([0-9]+)\r?\n", data)
    return None if match is None else int(match[1])


def control_line(command, token):
    if any(c in command for c in "\r\n\0") or "\\n" in command:
        raise ValueError("Command contains a control-file delimiter")
    line = command + "; echo " + token + ":$status"
    if len(line.encode()) + 1 > 240:
        raise ValueError("Serial command exceeds the conservative 240-byte limit")
    return ("serial " + line + "\\n\nwait 10\n").encode()


class Serial:
    def __init__(self, session, timeout=120):
        self.control = session / "control.txt"
        self.log = session / "run.log"
        if not self.control.is_file() or not self.log.is_file():
            raise ValueError("Existing control.txt and run.log required")
        self.timeout = timeout

    def send(self, command):
        token = "X6_" + uuid.uuid4().hex[:12]
        line = control_line(command, token)
        with self.log.open("rb") as log:
            log.seek(0, 2)
            with self.control.open("ab") as control:
                control.write(line)
            data = bytearray()
            deadline = time.monotonic() + self.timeout
            while time.monotonic() < deadline:
                data.extend(log.read())
                status = acknowledgment(data, token)
                if status is not None:
                    if status:
                        raise RuntimeError(f"Guest status {status}: {command}\n{data.decode(errors='replace')}")
                    return bytes(data)
                time.sleep(0.1)
        raise TimeoutError(f"No acknowledgment; command may remain pending, do not retry blindly: {command}\n{data[-600:]!r}")


def transfer_commands(data, destination):
    if not re.fullmatch(r"/tmp/[A-Za-z0-9_./-]+", destination) or ".." in destination.split("/"):
        raise ValueError("Transfer destination must be a simple temporary guest path")
    encoded = destination + ".uu"
    lines = ["begin 600 " + destination]
    lines += [binascii.b2a_uu(data[i:i + 45], backtick=True).decode().rstrip("\n")
              for i in range(0, len(data), 45)]
    lines += ["`", "end"]
    commands = ["printf '%s\\012' " + shlex.quote(line) + (" > " if i == 0 else " >> ") + encoded
                for i, line in enumerate(lines)]
    commands = ["set histchars = ''"] + commands
    commands += ["uudecode " + encoded, "sync"]
    for command in commands:
        control_line(command, "X6_000000000000")
    return commands


def self_test():
    token = "X6_test"
    echo = b"IRIS !# echo X6_test:$status\r\n"
    assert acknowledgment(echo, token) is None
    assert acknowledgment(echo + b"X6_test:0\r\n", token) == 0
    assert acknowledgment(b"X6_test:7\n", token) == 7
    assert acknowledgment(b"X6_test:0", token) is None
    assert acknowledgment(b"prefix X6_test:0\n", token) is None
    # Byte offsets must survive CRLF and non-ASCII output preceding a command.
    with tempfile.TemporaryDirectory() as directory:
        log = Path(directory) / "log"
        log.write_bytes("old\r\n\N{SNOWMAN}\r\n".encode())
        offset = log.stat().st_size
        with log.open("ab") as stream: stream.write(b"X6_test:0\r\n")
        with log.open("rb") as stream:
            stream.seek(offset)
            assert acknowledgment(stream.read(), token) == 0
    data = bytes(range(256)) + b"\0" * 80
    commands = transfer_commands(data, "/tmp/xiri-transfer-test")
    assert commands[0] == "set histchars = ''"
    lines = [shlex.split(command)[2] for command in commands[1:-2]]
    decoded = b"".join(binascii.a2b_uu(line) for line in lines[1:-2])
    assert decoded == data
    for command in ("echo bad\n", "echo bad\r", "echo bad\0", r"echo bad\n", "x" * 241):
        try: control_line(command, token)
        except ValueError: pass
        else: raise AssertionError("Unsafe serial command accepted")
    for destination in ("/usr/lib/library", "/tmp/../usr/file", "/tmp/a;echo"):
        try: transfer_commands(data, destination)
        except ValueError: pass
        else: raise AssertionError("Unsafe destination accepted")
    print("PASS: acknowledgment boundaries/status, byte offsets, all-byte uu roundtrip, command/path rejection")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--self-test", action="store_true")
    parser.add_argument("--session", type=Path)
    parser.add_argument("--command")
    parser.add_argument("--source", type=Path)
    parser.add_argument("--destination")
    args = parser.parse_args()
    if args.self_test:
        self_test(); return
    if args.session is None: parser.error("--session required")
    if args.command is not None and args.source is None and args.destination is None:
        commands = [args.command]
    elif args.command is None and args.source is not None and args.destination is not None:
        commands = transfer_commands(args.source.read_bytes(), args.destination)
    else: parser.error("Use --command or both --source and --destination")
    serial = Serial(args.session)
    for command in commands:
        print(serial.send(command).decode(errors="replace"), end="", flush=True)


if __name__ == "__main__": main()
