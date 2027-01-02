#!/usr/bin/python3
"""reset-image.py FILE: a FAT image with an x86-64 UEFI program that only resets the machine. Root, test machine only."""
import os
import struct
import subprocess
import sys
import tempfile

# ResetSystem(EfiResetCold, 0, 0, 0): SystemTable (rdx) + 0x58 is the table of runtime services, ResetSystem is at 0x68.
code = bytes.fromhex("4883ec28 488b4258 31c9 31d2 4531c0 4531c9 ff5068 ebfe".replace(" ", ""))
text = code.ljust(0x200, b"\0")
dos = b"MZ".ljust(0x3C, b"\0") + struct.pack("<I", 0x40)
coff = b"PE\0\0" + struct.pack("<HHIIIHH", 0x8664, 1, 0, 0, 0, 0xF0, 0x22)
opt = struct.pack("<HBBIIIII", 0x20B, 0, 0, 0x200, 0, 0, 0x1000, 0x1000)
opt += struct.pack("<QIIHHHHHHIIIIHH", 0x400000, 0x1000, 0x200, 0, 0, 0, 0, 0, 0, 0, 0x2000, 0x200, 0, 10, 0)
opt += struct.pack("<QQQQII", 0, 0, 0, 0, 0, 16) + bytes(128)
section = b".text\0\0\0" + struct.pack("<IIIIIIHHI", 0x200, 0x1000, 0x200, 0x200, 0, 0, 0, 0, 0x60000020)
assert len(opt) == 0xF0 and len(section) == 40
efi = (dos + coff + opt + section).ljust(0x200, b"\0") + text

image = sys.argv[1]
with open(image, "xb") as f:
    f.truncate(64 << 20)
subprocess.run(["mkfs.fat", "-F", "32", image], check=True, stdout=subprocess.DEVNULL)
with tempfile.TemporaryDirectory() as mount:
    subprocess.run(["mount", "-o", "loop", image, mount], check=True)
    try:
        os.makedirs(mount + "/EFI/BOOT")
        with open(mount + "/EFI/BOOT/BOOTX64.EFI", "wb") as f:
            f.write(efi)
    finally:
        subprocess.run(["umount", mount], check=True)
