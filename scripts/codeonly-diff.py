#!/usr/bin/env python3
"""Fail if anything but comments changed in Swift sources since a git ref.

Usage: scripts/codeonly-diff.py [ref] (default HEAD). Strips // and /* */
comments (outside string literals) and blank lines, then compares the code
of every Sources/**/*.swift file with the same file at `ref`.
"""
import subprocess, sys, pathlib

def strip(src: str) -> list[str]:
    out, i, n = [], 0, len(src)
    buf, in_str, multi = [], False, False
    while i < n:
        c = src[i]
        if in_str:
            buf.append(c)
            if multi and src.startswith('"""', i):
                buf.append('""'); i += 3; in_str = False; continue
            if not multi and c == "\\" and i + 1 < n:
                buf.append(src[i + 1]); i += 2; continue
            if not multi and c == '"':
                in_str = False
            i += 1; continue
        if src.startswith('"""', i):
            buf.append('"""'); i += 3; in_str = multi = True; continue
        if c == '"':
            buf.append(c); i += 1; in_str, multi = True, False; continue
        if src.startswith("//", i):
            while i < n and src[i] != "\n": i += 1
            continue
        if src.startswith("/*", i):
            j = src.find("*/", i + 2); i = n if j < 0 else j + 2; continue
        buf.append(c); i += 1
    for line in "".join(buf).split("\n"):
        t = " ".join(line.split())
        if t: out.append(t)
    return out

ref = sys.argv[1] if len(sys.argv) > 1 else "HEAD"
root = pathlib.Path(__file__).resolve().parent.parent
bad = 0
for f in sorted(root.glob("Sources/**/*.swift")):
    rel = f.relative_to(root).as_posix()
    old = subprocess.run(["git", "-C", str(root), "show", f"{ref}:{rel}"], capture_output=True, text=True)
    if old.returncode != 0:
        continue
    a, b = strip(old.stdout), strip(f.read_text())
    if a != b:
        bad += 1
        for k, (x, y) in enumerate(zip(a, b)):
            if x != y:
                print(f"{rel}: code differs at code line {k + 1}:\n  was: {x}\n  now: {y}"); break
        else:
            print(f"{rel}: code differs in length ({len(a)} vs {len(b)} lines)")
print("code unchanged" if not bad else f"{bad} file(s) with code changes")
sys.exit(1 if bad else 0)
