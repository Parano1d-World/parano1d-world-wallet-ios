#!/usr/bin/env python3
"""Nothing disappears without approval (owner rule, 31 December 2026).

Counts every control the app shows (buttons, paste buttons, menus, toggles, pickers, links, fields, sheets, gestures,
spoken labels) and every setting with its default value, and compares them with the approved list in
Scripts/approved-controls.json. The build stops if anything is missing, appears fewer times, or a default changed.

  check-nothing-removed.py            check (every build runs this)
  check-nothing-removed.py --add      add NEW controls to the list; refuses while anything is missing
A removal must be written in Scripts/approved-removals.json: {"item": ..., "count": n, "date": ..., "approval": ...}.
"""
import collections, json, os, re, sys

ROOT = sys.argv[sys.argv.index("--root") + 1] if "--root" in sys.argv else os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DIRS = ["App", "PhoneWidgets", "WatchApp", "WatchWidgets"]
KINDS = ["Button", "PasteButton", "ShareLink", "Menu", "Toggle", "Picker", "NavigationLink", "Link", "TextField", "SecureField",
         "TextEditor", "Stepper", "Slider", "DisclosureGroup", "PhotosPicker", "DatePicker", "ColorPicker"]
STRING = r'"((?:[^"\\\n]|\\.)*)"'
RULES = [("control", re.compile(r"(?<![\w.])(" + "|".join(KINDS) + r")\s*(?:\(\s*(?:" + STRING + r")?|\{)"))]
LISTS = re.compile(r"(?<![\w.])(?:ChoiceRow|ChoiceList)\(\s*title:\s*(?:" + STRING + r")?")
WORDS = [("spoken label", re.compile(r"\.accessibilityLabel\(\s*" + STRING)), ("icon", re.compile(r"(?:systemImage|systemName):\s*" + STRING)),
         ("menu tag", re.compile(r"\.(swipeActions|contextMenu|refreshable|onLongPressGesture|fileImporter|searchable)\b"))]
SETTING = re.compile(r"@(?:AppStorage|SceneStorage)\(([^)]*)\)[^=\n]*?\bvar\s+(\w+)[^=\n]*=\s*([^\n;/{]+)")

def read(root):
    found = collections.Counter()
    for d in DIRS:
        for path, _, files in sorted(os.walk(os.path.join(root, d))):
            for name in sorted(files):
                if not name.endswith(".swift"): continue
                text = open(os.path.join(path, name), encoding="utf-8").read()
                text = re.sub(r"(?m)^\s*//.*$", "", text)
                for _, rule in RULES:
                    for m in rule.finditer(text): found[f"{m.group(1)}: {m.group(2) or '(drawn)'}"] += 1
                # Build 168: a long list opens as ChoiceRow or ChoiceList instead of a system menu. Same control, same name.
                for m in LISTS.finditer(text): found[f"Picker: {m.group(1) or '(drawn)'}"] += 1
                for kind, rule in WORDS:
                    for m in rule.finditer(text): found[f"{kind}: {m.group(1)}"] += 1
                for m in SETTING.finditer(text): found[f"setting: {name} {m.group(1).strip()} starts as {m.group(3).strip()}"] += 1
    return found

def main():
    base_path, gone_path = os.path.join(ROOT, "Scripts/approved-controls.json"), os.path.join(ROOT, "Scripts/approved-removals.json")
    now = read(ROOT)
    base = collections.Counter(json.load(open(base_path))) if os.path.exists(base_path) else collections.Counter()
    allowed = collections.Counter()
    for r in (json.load(open(gone_path)) if os.path.exists(gone_path) else []):
        assert r["approval"].strip() and r["date"].strip(), "a removal needs the date and the approval"
        allowed[r["item"]] += r["count"]
    missing = [(k, n, now[k]) for k, n in sorted(base.items()) if now[k] + allowed[k] < n]
    if missing:
        print("STOPPED: these were in the last build and are missing now. Put them back, or get the owner's approval first.")
        for k, was, is_now in missing: print(f"  {k}   was {was}, now {is_now}")
        sys.exit(1)
    if "--add" in sys.argv:
        for k, n in now.items(): base[k] = max(base[k], n)
        json.dump(dict(sorted(base.items())), open(base_path, "w"), indent=1, ensure_ascii=False); open(base_path, "a").write("\n")
    elif not base: print("STOPPED: the approved list is missing"); sys.exit(1)
    print(f"NOTHING REMOVED: {sum(now.values())} controls, labels and settings checked")

if __name__ == "__main__": main()
