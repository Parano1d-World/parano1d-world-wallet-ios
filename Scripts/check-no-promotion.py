#!/usr/bin/env python3
"""Neutral-wording guard (owner decision, 11 Dec 2026).

The app shows token facts only: name, ticker, price, change, supply. It never
recommends, ranks or promotes a token. This check fails the build if a
user-facing string in the app, widgets or Watch app uses promotional wording.
"""
import os, re, sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DIRS = ["App", "PhoneWidgets", "WatchApp", "WatchWidgets"]
BANNED = re.compile(
    r"\btrending\b|\btop (?:picks?|tokens?|coins?|gainers?|movers?|losers?|markets?|collections?)\b|"
    r"\bgainers?\b|\blosers?\b|\bmovers?\b|\bfeatured\b|\bspotlight\b|\bhot (?:tokens?|coins?|picks?|markets?|collections?|nfts?)\b|"
    r"\bbuy now\b|\bget in early\b|\bdon.?t miss\b|\bnext trade\b|\bto the moon\b|\bmoonshot\b|"
    r"\b\d+x gains?\b|\bprice predictions?\b|\bguaranteed (?:returns?|profits?|gains?)\b|\bundervalued\b|"
    r"\bbest (?:tokens?|coins?|investments?|time to buy)\b|\bhidden gems?\b|\bpicks? of the (?:day|week)\b",
    re.I)
# A line ending in this comment holds a data key sent to or read from a server (for example the names
# records key "featured"), never text shown to anyone. Reviewed by hand; keep the list short.
KEY_MARK = "// data key, not shown"
LITERAL = re.compile(r'"((?:[^"\\\n]|\\.)*)"')

problems = []
for d in DIRS:
    base = os.path.join(ROOT, d)
    for dirpath, _, files in os.walk(base):
        for name in files:
            path = os.path.join(dirpath, name)
            if name.endswith(".swift"):
                texts = ((i, m.group(1)) for i, line in enumerate(open(path, encoding="utf-8", errors="ignore"), 1)
                         if not line.lstrip().startswith("//") and not line.rstrip().endswith(KEY_MARK)
                         for m in LITERAL.finditer(line))
            elif name == "Localizable.strings" and "/en.lproj" in path.replace(os.sep, "/") or (name.endswith(".strings") and "lproj" not in path):
                texts = ((i, line) for i, line in enumerate(open(path, encoding="utf-8", errors="ignore"), 1))
            else:
                continue
            for i, text in texts:
                m = BANNED.search(text)
                if m:
                    problems.append(f"{os.path.relpath(path, ROOT)}:{i}: \"{m.group(0)}\" in \"{text[:90]}\"")

if problems:
    print("STOPPED (neutral wording): promotional wording found. Show facts only.")
    print("\n".join(problems))
    sys.exit(1)
print("NEUTRAL WORDING PASSED: no promotional token wording")
