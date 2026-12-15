#!/usr/bin/env python3
from __future__ import annotations
import os
import plistlib
import subprocess
import sys
import uuid

MARC_BIN = "$HOME/.local/bin/marc"


def make_shell_action(script: str, input_var: str | None = None) -> dict:
    params = {
        "Script": script,
        "Shell": "/bin/zsh",
        "InputMode": "to arguments" if input_var else "to stdin",
    }
    if input_var:
        params["Input"] = {
            "Value": {
                "OutputName": "Provided Input",
                "OutputUUID": input_var,
                "Type": "ActionOutput",
            },
            "WFSerializationType": "WFTextTokenAttachment",
        }
    return {
        "WFWorkflowActionIdentifier": "is.workflow.actions.runshellscript",
        "WFWorkflowActionParameters": params,
    }


def make_shortcut_plist(title: str, target: str, color: int, glyph: int) -> dict:
    group_id = str(uuid.uuid4()).upper()
    ask_uuid = str(uuid.uuid4()).upper()

    menu_items = [
        "Volume Up (+10%)",
        "Volume Down (-10%)",
        "Toggle Mute",
        "Set Exact %...",
    ]

    actions = [
        # Menu Header (mode 0)
        {
            "WFWorkflowActionIdentifier": "is.workflow.actions.choosefrommenu",
            "WFWorkflowActionParameters": {
                "GroupingIdentifier": group_id,
                "WFControlFlowMode": 0,
                "WFMenuItems": menu_items,
                "WFMenuPrompt": f"{title} ({target})",
            },
        },
        # Case 1: Volume Up
        {
            "WFWorkflowActionIdentifier": "is.workflow.actions.choosefrommenu",
            "WFWorkflowActionParameters": {
                "GroupingIdentifier": group_id,
                "WFControlFlowMode": 1,
                "WFMenuItemTitle": menu_items[0],
            },
        },
        make_shell_action(f'"{MARC_BIN}" {target} up 10'),
        # Case 2: Volume Down
        {
            "WFWorkflowActionIdentifier": "is.workflow.actions.choosefrommenu",
            "WFWorkflowActionParameters": {
                "GroupingIdentifier": group_id,
                "WFControlFlowMode": 1,
                "WFMenuItemTitle": menu_items[1],
            },
        },
        make_shell_action(f'"{MARC_BIN}" {target} down 10'),
        # Case 3: Toggle Mute
        {
            "WFWorkflowActionIdentifier": "is.workflow.actions.choosefrommenu",
            "WFWorkflowActionParameters": {
                "GroupingIdentifier": group_id,
                "WFControlFlowMode": 1,
                "WFMenuItemTitle": menu_items[2],
            },
        },
        make_shell_action(f'"{MARC_BIN}" {target} toggle-mute'),
        # Case 4: Set Exact %
        {
            "WFWorkflowActionIdentifier": "is.workflow.actions.choosefrommenu",
            "WFWorkflowActionParameters": {
                "GroupingIdentifier": group_id,
                "WFControlFlowMode": 1,
                "WFMenuItemTitle": menu_items[3],
            },
        },
        {
            "WFWorkflowActionIdentifier": "is.workflow.actions.ask",
            "WFWorkflowActionParameters": {
                "UUID": ask_uuid,
                "WFAskActionPrompt": f"Set {title} (0–100):",
                "WFInputType": "Number",
                "WFAskActionDefaultAnswerNumber": 50,
            },
        },
        make_shell_action(f'"{MARC_BIN}" {target} set "$1"', input_var=ask_uuid),
        # Menu End (mode 2)
        {
            "WFWorkflowActionIdentifier": "is.workflow.actions.choosefrommenu",
            "WFWorkflowActionParameters": {
                "GroupingIdentifier": group_id,
                "WFControlFlowMode": 2,
            },
        },
    ]

    return {
        "WFWorkflowActions": actions,
        "WFWorkflowClientVersion": "2605.0.5",
        "WFWorkflowHasOutputFallback": False,
        "WFWorkflowHasShortcutInputVariables": False,
        "WFWorkflowIcon": {
            "WFWorkflowIconGlyphNumber": glyph,
            "WFWorkflowIconStartColor": color,
        },
        "WFWorkflowImportQuestions": [],
        "WFWorkflowInputContentItemClasses": ["WFStringContentItem"],
        "WFWorkflowMinimumClientVersion": 900,
        "WFWorkflowMinimumClientVersionString": "900",
        "WFWorkflowOutputContentItemClasses": [],
        "WFWorkflowTypes": ["NCWidget", "WatchKit"],
    }


def main():
    out_dir = sys.argv[1] if len(sys.argv) > 1 else "Shortcuts"
    os.makedirs(out_dir, exist_ok=True)

    specs = [
        ("Combined Volume", "combined", 4282601983, 59843),  # Blue speaker glyph
        ("Mac Volume", "mac", 4274264319, 59746),            # Indigo/Teal
        ("Desktop Volume", "desktop", 4292093695, 59761),    # Orange/Display
    ]

    for name, target, color, glyph in specs:
        signed_path = os.path.join(out_dir, f"{name}.shortcut")
        plist = make_shortcut_plist(name, target, color, glyph)
        if "--sign" in sys.argv:
            import shutil
            import time
            unsigned_tmp = f"/tmp/marc_{target}_u.shortcut"
            signed_tmp = f"/tmp/marc_{target}_s.shortcut"
            try:
                with open(unsigned_tmp, "wb") as f:
                    plistlib.dump(plist, f, fmt=plistlib.FMT_BINARY)
                os.chmod(unsigned_tmp, 0o644)
                for attempt in range(3):
                    res = subprocess.run(
                        ["shortcuts", "sign", "-m", "anyone", "-i", unsigned_tmp, "-o", signed_tmp],
                        capture_output=True,
                        text=True,
                    )
                    if res.returncode == 0 and os.path.exists(signed_tmp):
                        break
                    time.sleep(1.0)
                else:
                    raise RuntimeError(f"shortcuts sign failed: {res.stderr}")
                shutil.copy2(signed_tmp, signed_path)
            finally:
                for p in (unsigned_tmp, signed_tmp):
                    if os.path.exists(p):
                        os.remove(p)
            print(f"Signed shortcut: {signed_path}")
        else:
            unsigned_path = os.path.join(out_dir, f"{name}.unsigned.shortcut")
            with open(unsigned_path, "wb") as f:
                plistlib.dump(plist, f, fmt=plistlib.FMT_BINARY)
            print(f"Generated unsigned: {unsigned_path}")


if __name__ == "__main__":
    main()
