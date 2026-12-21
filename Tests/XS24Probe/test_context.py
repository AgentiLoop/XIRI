#!/usr/bin/env python3
"""Standalone CLI regression: swift build -c release && python3 Tests/XS24Probe/test_context.py.
Uses generated MIPS instructions only; no SGI ROM, guest disk or NVRAM required.
"""
import pathlib
import re
import struct
import subprocess
import sys
import tempfile

binary = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else ".build/release/xiri").resolve()


def run(directory, words, *, probe=True, limit=1000):
    prom = directory / "synthetic.bin"
    prom.write_bytes(b"".join(struct.pack(">I", word) for word in words))
    command = [str(binary), "--prom", str(prom), "--instructions", str(limit), "--dump-state"]
    if probe:
        command.append("--xs24-probe")
    result = subprocess.run(command, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=20)
    assert result.returncode == 0, result.stderr
    return result.stderr


def check_context(output, pc, count, history_count):
    assert output.count("GR2 unsupported-access CPU") == 1, output
    assert f"GR2 unsupported-access CPU PC={pc:08x} n={count} " in output, output
    registers = re.findall(r"^  GR2 r(\d{2})=([0-9a-f]{16})$", output, re.M)
    assert [int(index) for index, _ in registers] == list(range(32)), registers
    history = re.findall(r"^  GR2 history PC=([0-9a-f]{8}) sp=([0-9a-f]{8})$", output, re.M)
    assert len(history) == history_count, history
    assert history[-1] == (f"{pc:08x}", "00000000"), history
    assert all(int(address, 16) >= 0xbfc00000 for address, _ in history), history
    return dict(registers), history


with tempfile.TemporaryDirectory(prefix="xiri-xs24-context-") as temporary:
    directory = pathlib.Path(temporary)
    # t0 = bf06c000; t1 = 46 (not a documented configuration value); store,
    # then overwrite t1 and store again.
    # A stop request takes effect at the slice boundary, not at the store.
    store = [0x3c08bf06, 0x3508c000, 0x24090046, 0xa1090000,
             0x24090099, 0xa1090000, 0x1000ffff, 0]
    output = run(directory, store)
    registers, history = check_context(output, 0xbfc0000c, 4, 4)
    assert registers["08"] == "ffffffffbf06c000", registers
    assert registers["09"] == "0000000000000046", registers
    assert "  r09=0000000000000099" in output, output
    assert output.count("phys=1f06c000") == 1, output
    assert "after 1000 instructions" in output, output
    print("PASS: access-time registers, short history, and first-access-only reporting")

    output = run(directory, [0] * 80 + store)
    _, history = check_context(output, 0xbfc0014c, 84, 64)
    assert history[0][0] == "bfc00050", history
    print("PASS: history is bounded to the last 64 instructions in execution order")

    # An unsupported load must snapshot the old destination before exception entry.
    load = [0x3c08bf06, 0x3508c008, 0x24090047, 0x91090000] + [0] * 252
    output = run(directory, load)
    registers, _ = check_context(output, 0xbfc0000c, 4, 4)
    assert registers["09"] == "0000000000000047", registers
    assert "R1 phys=1f06c008 value=unhandled handled=0" in output, output
    assert "Status=00400004 Cause=00000000" in output, output
    print("PASS: unsupported reads capture pre-exception context")

    # Supported identity reads do not generate a failure snapshot.
    supported = [0x3c08bf06, 0x3508c000, 0x91090000, 0x1000ffff, 0]
    output = run(directory, supported)
    assert "handled=1" in output and "unsupported-access CPU" not in output, output
    assert "GR2 history" not in output and "instruction limit reached" in output, output
    print("PASS: supported accesses do not emit failure context")

    output = run(directory, [0x1000ffff, 0], probe=False)
    assert "GR2" not in output, output
    assert "instruction limit reached" in output, output
    print("PASS: default LG1 mode does not emit GR2 diagnostics")

    # Repeated supported reads reach the print bound; the run continues to its limit.
    repeated = [0x3c08bf06, 0x3508c000, 0x91090000, 0x1000fffe, 0]
    output = run(directory, repeated, limit=20000)
    assert output.count("GR2 PC=") == 4096, output[-2000:]
    assert "4096-access trace limit" in output, output[-2000:]
    assert "unsupported-access CPU" not in output, output[-2000:]
    assert "instruction limit reached" in output, output[-2000:]
    print("PASS: supported-access trace bound stops printing, not the run")

    # Code outside the PROM (here five instructions copied to RAM) has its own
    # print bound and line format.
    ram_program = [0x3c0abf06, 0x354ac000, 0x914b0000, 0x1000fffe, 0]
    copier = [0x3c08a800, 0x35081000]                      # t0 = a8001000
    for index, word in enumerate(ram_program):
        copier += [0x3c090000 | word >> 16, 0x35290000 | word & 0xffff, 0xad090000 | index * 4]
    copier += [0x01000008, 0]                              # jr t0
    output = run(directory, copier, limit=20000)
    assert output.count("GR2 system software PC=a8001008 ") == 4096, output[-2000:]
    assert "R1 phys=1f06c000 value=000000000000000b" in output, output[-2000:]
    assert output.count("GR2 PC=") == 0 and "unsupported-access CPU" not in output, output[-2000:]
    assert "instruction limit reached" in output, output[-2000:]
    print("PASS: accesses from outside the PROM are traced with their own bound")
