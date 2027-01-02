#!/usr/bin/python3
"""Every minute, as root, outside t3vm.slice: prove the blocks, cut or restore the VM's network, write the metrics."""
import os
import socket
import subprocess
import time

PROM = "/var/lib/node_exporter/textfile/t3vm.prom"
LAST_FAILURE = "/var/lib/t3vm-last-fence-failure"


def systemctl(*args):
    return subprocess.run(["systemctl", *args], capture_output=True, text=True)


def show(unit, prop):
    return systemctl("show", "-p", prop, "--value", unit).stdout.strip()


def replace(path, text):
    with open(path + ".tmp", "w") as f:
        f.write(text)
    os.replace(path + ".tmp", path)


fenced = systemctl("start", "t3vm-fence.service").returncode == 0
no_route = show("t3vm-fence.service", "ExecMainStatus") == "3"
vm = systemctl("is-active", "t3vm.service").stdout.strip()
net = systemctl("is-active", "t3vm-net.service").stdout.strip()
if not fenced:
    # The time of the last failure stays, so a failure between two scrapes still raises the alert. Written before the
    # slow steps, because systemd ends this script after 50 s. If the script cannot save the time, it
    # still cuts the network.
    try:
        if not no_route:
            replace(LAST_FAILURE, str(int(time.time())))
    finally:
        if net != "inactive":
            systemctl("stop", "t3vm-net.service")
if fenced and vm == "active" and net != "active":
    systemctl("start", "--no-block", "t3vm-net.service")

# After the install, check the port that the LAN uses. Before it, only passt listens.
port = 65322 if os.path.exists("/etc/t3vm/installed") else 2222
ssh = 0
try:
    # passt accepts a connection before the guest does, so only the greeting counts.
    with socket.create_connection(("127.0.0.1", port), 3) as s:
        s.settimeout(5)
        ssh = int(s.recv(4) == b"SSH-")
except OSError:
    pass

last = open(LAST_FAILURE).read() if os.path.exists(LAST_FAILURE) else "0"
replace(
    PROM,
    f"t3vm_running {int(vm == 'active')}\n"
    f"t3vm_ssh_up {ssh}\n"
    f"t3vm_fenced {int(fenced)}\n"
    f"t3vm_restarts {show('t3vm.service', 'NRestarts') or 0}\n"
    f"t3vm_fence_last_failure_timestamp_seconds {last}\n",
)
