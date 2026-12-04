#!/usr/bin/env python3
"""Mac Perf Widget plugin: monitors loaded Ollama models and lets you unload them."""
import json
import shutil
import subprocess


def main():
    ollama = shutil.which("ollama") or "/usr/local/bin/ollama"
    try:
        res = subprocess.run([ollama, "ps"], capture_output=True, text=True, timeout=5)
        if res.returncode != 0:
            print(json.dumps({"summary": "Ollama: Off", "subtitle": "Daemon not running", "items": []}))
            return
    except Exception:
        print(json.dumps({"summary": "Ollama: Off", "subtitle": "Not running", "items": []}))
        return

    lines = [l for l in res.stdout.splitlines()[1:] if l.strip()]
    items = []
    for line in lines:
        cols = [c.strip() for c in line.split("  ") if c.strip()]
        name = cols[0] if len(cols) > 0 else line.strip()
        size = cols[2] if len(cols) > 2 else ""
        proc = cols[3] if len(cols) > 3 else ""
        until = cols[4] if len(cols) > 4 else ""
        items.append({
            "id": name,
            "title": name,
            "subtitle": f"{size} · {proc}".strip(" ·"),
            "detail": f"Loaded in memory ({size}, {proc}). Expires: {until}",
            "status": "ok",
            "tag": size or None,
            "actions": [
                {
                    "id": f"stop-{name}",
                    "label": f"Unload {name}",
                    "icon": "stop.fill",
                    "tint": "red",
                    "command": [ollama, "stop", name],
                }
            ],
        })

    recs = []
    if len(items) >= 2:
        recs.append({
            "id": "ollama-multi-loaded",
            "severity": "warning",
            "icon": "brain",
            "title": f"{len(items)} Ollama Models Loaded in RAM",
            "detail": "Multiple local LLMs are resident in memory simultaneously. Unload unused models to reclaim RAM.",
            "actions": [
                {
                    "id": f"unload-first-{items[0]['id']}",
                    "label": f"Unload {items[0]['id']}",
                    "icon": "stop.fill",
                    "tint": "orange",
                    "command": [ollama, "stop", items[0]["id"]],
                }
            ],
        })

    print(json.dumps({
        "badge": str(len(items)) if items else None,
        "badgeColor": "purple",
        "summary": f"Ollama: {len(items)} loaded",
        "subtitle": "Models resident in RAM" if items else "No models loaded",
        "items": items,
        "recommendations": recs,
    }))


if __name__ == "__main__":
    main()
