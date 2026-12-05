"""Prints the original (repository) path of linked source files by name:
  python -I win/ACWindows/scripts/origin.py Daemon.swift PlatformCompat.swift
"""
import json, os, sys
PKG = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
found = {}
for t in os.listdir(os.path.join(PKG, "Sources")):
    p = os.path.join(PKG, "Sources", t, "_linked", "origins.json")
    if os.path.exists(p):
        for rel, orig in json.load(open(p)).items():
            found.setdefault(os.path.basename(rel), orig)
for name in sys.argv[1:]:
    print(found.get(name, f"? {name}"))
