#!/usr/bin/env python3
"""Prints the tag a kit is published under: the first 12 hex digits of SHA-256 over its files, sorted by name,
each as its name, a zero byte, its text and a zero byte. AI Studio computes the same from the copy it carries
(SandboxKits.tag), so it asks the registry for exactly the kit it has.
    python3 scripts/kit-tag.py go"""
import hashlib, os, sys

def tag(folder):
    digest = hashlib.sha256()
    for name in sorted(os.listdir(folder)):
        path = os.path.join(folder, name)
        if not os.path.isfile(path): continue
        digest.update(name.encode() + b"\0" + open(path, "rb").read() + b"\0")
    return digest.hexdigest()[:12]

if __name__ == "__main__":
    root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    print(tag(os.path.join(root, "kits", sys.argv[1])))
