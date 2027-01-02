#!/usr/bin/python3
"""probe refused ADDR...  exit 0 only if the kernel refuses (EPERM) a packet to every blocked range, and loopback works
probe free ADDR...     exit 0 only if no packet is refused; exit 3 if this node has no route, so nothing can be proven

ADDR: this node's LAN address and the router, which the role knows.
"""
import errno
import socket
import sys

# One address for each blocked range that the check covers. tests/test-offline.sh compares them with both block lists.
TARGETS = ["10.42.0.1", "10.43.0.1", "172.16.0.1", "100.64.0.1", "169.254.1.1", "224.0.0.1"]


def send(addr):
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    # A packet that gets out ends at the first router.
    s.setsockopt(socket.IPPROTO_IP, socket.IP_TTL, 1)
    try:
        s.sendto(b"t3vm", (addr, 9))
        return 0
    except OSError as e:
        return e.errno
    finally:
        s.close()


if len(sys.argv) < 3 or sys.argv[1] not in ("free", "refused"):
    sys.exit("usage: probe free|refused ADDR...")
targets = sys.argv[2:] + TARGETS
if sys.argv[1] == "free":
    got = {a: send(a) for a in targets}
    if any(e in (errno.ENETUNREACH, errno.EHOSTUNREACH) for e in got.values()):
        sys.exit(3)
    bad = [a for a, e in got.items() if e == errno.EPERM]
else:
    bad = [a for a in targets if send(a) != errno.EPERM]
    if send("127.0.0.1"):
        bad.append("loopback")
if bad:
    sys.exit(f"{sys.argv[1]}: unexpected result for {' '.join(bad)}")
