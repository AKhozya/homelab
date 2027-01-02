#!/usr/bin/python3
"""qmp COMMAND [JSON-ARGS]: sends one command to QEMU's control socket and prints the answer."""
import json
import socket
import sys

s = socket.socket(socket.AF_UNIX)
s.settimeout(5)
s.connect("/run/t3vm/qmp.sock")
f = s.makefile("rw")
json.loads(f.readline())


def do(command, args=None):
    f.write(json.dumps({"execute": command, **({"arguments": args} if args else {})}) + "\n")
    f.flush()
    while True:
        m = json.loads(f.readline())
        if "return" in m or "error" in m:
            return m


do("qmp_capabilities")
m = do(sys.argv[1], json.loads(sys.argv[2]) if len(sys.argv) > 2 else None)
if "error" in m:
    sys.exit("qmp: " + m["error"]["class"])
r = m["return"]
print(r if isinstance(r, str) else json.dumps(r))
