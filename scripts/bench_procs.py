#!/usr/bin/env python3
"""List (and optionally kill) Celeste/Everest game processes with the game dir they belong to.

usage: bench_procs.py [--pattern REGEX] [--kill] [--quiet] [--count] [--kind game|host|any]

A "game process" is identified robustly regardless of which executable name the process currently
shows (the native `.../Resources/Celeste` apphost, or the re-exec'd `dotnet Celeste.dll`):
  * comm ends with "/Resources/Celeste"  -> game dir = comm minus "/Celeste.app/Contents/Resources/Celeste"
  * args contain "Celeste.dll"           -> game dir from the process cwd (we always launch with cwd=Resources)
Output (one line per process): "<pid>\\t<kind>\\t<game dir>"
--pattern limits to game dirs matching REGEX (default: /task285/game-bench|/work285/game-bench).
--count prints the number of matching processes and nothing else.
--kill sends SIGKILL to matching processes (except this script and its ancestors).
"""
import argparse
import os
import re
import signal
import subprocess
import sys

SUFFIX = "/Celeste.app/Contents/Resources"


def ps(args):
    p = subprocess.run(["ps", "-eo"] + args, capture_output=True, text=True)
    return p.stdout.splitlines()


def cwd_of(pid):
    try:
        p = subprocess.run(["lsof", "-a", "-p", str(pid), "-d", "cwd", "-Fn"], capture_output=True, text=True, timeout=5)
        for line in p.stdout.splitlines():
            if line.startswith("n"):
                return line[1:]
    except Exception:
        pass
    return ""


def ancestors():
    keep = set()
    p = os.getpid()
    while p and p > 1 and p not in keep:
        keep.add(p)
        try:
            with open(f"/dev/null") as _:
                pass
            out = subprocess.run(["ps", "-o", "ppid=", "-p", str(p)], capture_output=True, text=True).stdout.strip()
            p = int(out) if out else 0
        except Exception:
            break
    return keep


def find(pattern):
    rx = re.compile(pattern)
    res = {}
    # full comm (not truncated when no other columns are requested)
    for line in ps(["pid=,comm="]):
        parts = line.strip().split(None, 1)
        if len(parts) != 2:
            continue
        pid, comm = parts
        if comm.endswith("/Resources/Celeste"):
            resdir = comm[: -len("/Celeste")]
            if resdir.endswith(SUFFIX):
                res[pid] = ("game", resdir[: -len(SUFFIX)])
    # any process whose args mention Celeste.dll (dotnet host, or re-exec'd game process)
    for line in ps(["pid=,args="]):
        parts = line.strip().split(None, 1)
        if len(parts) != 2:
            continue
        pid, args = parts
        if "Celeste.dll" not in args or pid in res:
            continue
        resdir = cwd_of(pid)
        if resdir.endswith(SUFFIX):
            res[pid] = ("host", resdir[: -len(SUFFIX)])
    return [(int(pid), kind, gdir) for pid, (kind, gdir) in res.items() if rx.search(gdir)]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--pattern", default=r"/task285/game-bench|/work285/game-bench")
    ap.add_argument("--game-dir", default=None, help="exact game dir (overrides --pattern)")
    ap.add_argument("--kind", default="any", choices=["any", "game", "host"])
    ap.add_argument("--kill", action="store_true")
    ap.add_argument("--count", action="store_true")
    ap.add_argument("--quiet", action="store_true")
    args = ap.parse_args()

    if args.game_dir:
        pattern = "^" + re.escape(args.game_dir) + "$"
    else:
        pattern = args.pattern
    procs = find(pattern)
    if args.kind != "any":
        procs = [p for p in procs if p[1] == args.kind]
    if args.kill:
        keep = ancestors()
        killed = 0
        for pid, kind, gdir in procs:
            if pid in keep:
                continue
            try:
                os.kill(pid, signal.SIGKILL)
                killed += 1
                if not args.quiet:
                    print(f"killed pid {pid} ({kind}) {gdir}")
            except ProcessLookupError:
                pass
            except PermissionError:
                if not args.quiet:
                    print(f"cannot kill pid {pid} (permission)")
        if not args.quiet:
            print(f"bench_procs: killed={killed}")
        return 0
    if args.count:
        print(len(procs))
        return 0
    for pid, kind, gdir in sorted(procs):
        print(f"{pid}\t{kind}\t{gdir}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
