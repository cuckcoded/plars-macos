#!/usr/bin/env python3
"""Print the useful part of a macOS crash report (.ips): the exception and
the crashed thread's frames."""
import json, sys

for path in sys.argv[1:]:
    with open(path) as f:
        text = f.read()
    head, _, body = text.partition("\n")
    try:
        meta, report = json.loads(head), json.loads(body)
    except ValueError:
        print(text[:4000])
        continue
    print(f"== {path}: {meta.get('app_name', '')} {meta.get('timestamp', '')}")
    print("exception:", json.dumps(report.get("exception", {})))
    print("termination:", json.dumps(report.get("termination", {})))
    for k in ("asi", "ktriageinfo"):
        if k in report:
            print(f"{k}:", json.dumps(report[k])[:2000])
    images = report.get("usedImages", [])
    def frames(fs):
        for i, fr in enumerate(fs):
            img = images[fr.get("imageIndex", -1)].get("name", "?") if 0 <= fr.get("imageIndex", -1) < len(images) else "?"
            sym = fr.get("symbol", hex(fr.get("imageOffset", 0)))
            loc = f" + {fr['symbolLocation']}" if "symbolLocation" in fr else ""
            src = f"  ({fr['sourceFile']}:{fr.get('sourceLine', '')})" if "sourceFile" in fr else ""
            print(f"  {i:3} {img:28} {sym}{loc}{src}")
    if "lastExceptionBacktrace" in report:
        print("last exception backtrace:")
        frames(report["lastExceptionBacktrace"])
    for n, t in enumerate(report.get("threads", [])):
        if t.get("triggered"):
            print(f"crashed thread {n} {t.get('name', '')} {t.get('queue', '')}:")
            frames(t.get("frames", [])[:60])
