#!/usr/bin/env python3
"""Send HMP commands to a QEMU monitor socket and print its reply.

Used by the boot-path harness when a guest needs a screendump or a keypress and
socat is not available.
"""
import socket
import sys
import time

sock_path = sys.argv[1]
commands = sys.argv[2:]
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(5)
s.connect(sock_path)
time.sleep(0.3)
try:
    s.recv(65536)
except socket.timeout:
    pass
for cmd in commands:
    s.sendall(cmd.encode() + b"\n")
    time.sleep(0.5)
    out = b""
    try:
        while True:
            chunk = s.recv(65536)
            if not chunk:
                break
            out += chunk
    except socket.timeout:
        pass
    text = out.decode("utf-8", "replace").strip()
    print(f"{cmd}: {text}")
s.close()
