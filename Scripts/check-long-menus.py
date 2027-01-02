#!/usr/bin/env python3
"""No long list may be a system menu (owner's recording, 1 Jan 2027).

A system menu is rebuilt when the screen behind it refreshes, and then it loses its place and draws rows over each
other. Lists that can grow use ChoiceRow (App/ChoiceRow.swift). This check fails when a menu-style Picker is filled
from a list that hasn't been looked at by hand and found short.
"""
import os, re, sys
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SHORT = {  # title of the Picker: why it may stay a menu
    ('CharacterAvatar.swift', 'Jewelry'): "4 fixed choices",
    ('CharacterAvatar.swift', 'Pixel palette'): "PIX",
    ('GiftCards.swift', 'Card language'): "4 fixed languages",
    ('PersonalAvatar.swift', 'Color'): "5 fixed colors",
    ('PublicChatReport.swift', 'Reason'): "REA",
    ('WalletLink.swift', 'Disconnect sites when locked'): "LOCK",
}
bad = []
for folder, _, files in os.walk(os.path.join(ROOT, "App")):
    for name in files:
        if not name.endswith(".swift"): continue
        text = open(os.path.join(folder, name), encoding="utf-8").read()
        for m in re.finditer(r"(?<![A-Za-z])Picker\(", text):
            i = text.find("{", m.end()); depth = 0; j = i
            while j < len(text):
                depth += {"{": 1, "}": -1}.get(text[j], 0); j += 1
                if depth == 0: break
            # A Binding written inside the parentheses holds braces too: take the block after the closing parenthesis.
            k = m.end(); level = 1
            while level and k < len(text): level += {"(": 1, ")": -1}.get(text[k], 0); k += 1
            i = text.find("{", k); depth = 0; j = i
            while j < len(text):
                depth += {"{": 1, "}": -1}.get(text[j], 0); j += 1
                if depth == 0: break
            body, after = text[i:j], text[j:j + 160]
            if "ForEach" not in body or ".segmented" in after.split("\n\n")[0]: continue
            title = (re.match(r'(?:L10n\.t\()?"([^"]*)"|\$?(\w+)', text[m.end():]) or [None, None])[1] or text[m.end():m.end() + 24]
            if (name, title) not in SHORT: bad.append(f"{name}: Picker \"{title}\"")
if bad:
    print("LONG MENU CHECK FAILED. Use ChoiceRow, or add it to SHORT with a reason:"); print("\n".join(sorted(set(bad)))); sys.exit(1)
print("LONG MENU CHECK PASSED")
