#!/usr/bin/env python3
"""Double-fork + setsid launcher.

usage: detach.py <logfile> <pidfile> <cmd> [args...]

Spawns <cmd> fully detached from the calling shell/session, with stdout+stderr
redirected to <logfile>, and writes the child pid to <pidfile> (also prints it).
The child is exec'd directly (same pid), so the recorded pid is the process.
"""
import os
import sys

logpath, pidfile, cmd = sys.argv[1], sys.argv[2], sys.argv[3:]

r, w = os.pipe()
pid = os.fork()
if pid == 0:
    os.close(r)
    os.setsid()
    p2 = os.fork()
    if p2 == 0:
        os.close(w)
        log = open(logpath, "ab")
        os.dup2(log.fileno(), 1)
        os.dup2(log.fileno(), 2)
        try:
            os.execvp(cmd[0], cmd)
        finally:
            os._exit(127)
    os.write(w, str(p2).encode())
    os.close(w)
    os._exit(0)

os.close(w)
data = os.read(r, 32).decode().strip()
os.waitpid(pid, 0)
with open(pidfile, "w") as f:
    f.write(data + "\n")
print(data)
