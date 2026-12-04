#!/usr/bin/env python3
"""Mac Perf Widget plugin: lists listening local TCP dev ports with one-click Stop."""
import json
import os
import re
import subprocess
import sys


def main():
    uid = str(os.getuid())
    try:
        res = subprocess.run(
            ["/usr/sbin/lsof", "-a", "-nP", "-iTCP", "-sTCP:LISTEN", "-u", uid],
            capture_output=True,
            text=True,
            timeout=5,
        )
    except Exception as e:
        print(json.dumps({"summary": "Ports error", "subtitle": str(e), "items": []}))
        return

    seen = set()
    items = []
    for line in res.stdout.splitlines()[1:]:
        parts = line.split()
        if len(parts) < 9:
            continue
        cmd, pid = parts[0], parts[1]
        addr = parts[8]
        m = re.search(r":(\d+)$", addr)
        if not m:
            continue
        port = int(m.group(1))
        key = (pid, port)
        if key in seen:
            continue
        seen.add(key)

        items.append({
            "id": f"{pid}-{port}",
            "title": f":{port}  {cmd}",
            "subtitle": f"PID {pid} · {addr}",
            "detail": f"Listening TCP socket {addr} owned by {cmd} (PID {pid}).",
            "status": "ok",
            "tag": f":{port}",
            "actions": [
                {
                    "id": f"stop-{pid}-{port}",
                    "label": f"Stop {cmd} (PID {pid})",
                    "icon": "stop.fill",
                    "tint": "red",
                    "command": ["/bin/kill", "-TERM", pid],
                    "confirm": True,
                }
            ],
        })

    items.sort(key=lambda x: int(x["tag"].lstrip(":")))

    recs = []
    if len(items) >= 8:
        recs.append({
            "id": "many-dev-ports",
            "severity": "tip",
            "icon": "network",
            "title": f"{len(items)} Local Dev Ports Listening",
            "detail": "Multiple background servers are listening on localhost. Review and stop any you no longer need.",
        })

    payload = {
        "badge": str(len(items)) if items else None,
        "badgeColor": "cyan",
        "summary": f"Ports: {len(items)} open",
        "subtitle": "Listening local TCP servers" if items else "No listening dev servers",
        "items": items[:25],
        "recommendations": recs,
    }
    print(json.dumps(payload))


if __name__ == "__main__":
    main()
