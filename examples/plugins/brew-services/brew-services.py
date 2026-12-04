#!/usr/bin/env python3
"""Mac Perf Widget plugin: monitors & controls Homebrew services."""
import json
import shutil
import subprocess


def main():
    brew = shutil.which("brew") or "/opt/homebrew/bin/brew"
    try:
        res = subprocess.run([brew, "services", "list", "--json"], capture_output=True, text=True, timeout=6)
        services = json.loads(res.stdout) if res.returncode == 0 and res.stdout.strip() else []
    except Exception as e:
        print(json.dumps({"summary": "Brew error", "subtitle": str(e), "items": []}))
        return

    items = []
    running = 0
    errored = []

    for svc in services:
        name = svc.get("name", "unknown")
        status_raw = (svc.get("status") or "none").lower()
        is_running = status_raw == "started"
        is_error = status_raw == "error"
        if is_running:
            running += 1
        if is_error:
            errored.append(name)

        status = "ok" if is_running else ("error" if is_error else "idle")
        actions = []
        if is_running or is_error:
            actions.append({
                "id": f"restart-{name}",
                "label": f"Restart {name}",
                "icon": "arrow.clockwise",
                "tint": "blue",
                "command": [brew, "services", "restart", name],
            })
            actions.append({
                "id": f"stop-{name}",
                "label": f"Stop {name}",
                "icon": "stop.fill",
                "tint": "red",
                "command": [brew, "services", "stop", name],
            })
        else:
            actions.append({
                "id": f"start-{name}",
                "label": f"Start {name}",
                "icon": "play.fill",
                "tint": "green",
                "command": [brew, "services", "start", name],
            })

        items.append({
            "id": name,
            "title": name,
            "subtitle": f"Status: {status_raw}",
            "detail": svc.get("file") or f"Homebrew service {name}",
            "status": status,
            "tag": status_raw.upper() if status_raw != "none" else None,
            "actions": actions,
        })

    items.sort(key=lambda x: (0 if x["status"] == "error" else (1 if x["status"] == "ok" else 2), x["title"]))

    recs = []
    if errored:
        recs.append({
            "id": "brew-errored",
            "severity": "warning",
            "icon": "mug.fill",
            "title": f"{len(errored)} Errored Brew Service(s)",
            "detail": f"Services in error state: {', '.join(errored[:3])}. Stop or restart them to avoid crash loops.",
            "actions": [
                {
                    "id": f"stop-err-{errored[0]}",
                    "label": f"Stop {errored[0]}",
                    "icon": "stop.fill",
                    "tint": "orange",
                    "command": [brew, "services", "stop", errored[0]],
                }
            ],
        })

    print(json.dumps({
        "badge": str(running) if running > 0 else None,
        "badgeColor": "orange" if errored else "green",
        "summary": f"Brew: {running} running",
        "subtitle": f"{len(errored)} errored" if errored else f"{len(services)} total services",
        "items": items,
        "recommendations": recs,
    }))


if __name__ == "__main__":
    main()
