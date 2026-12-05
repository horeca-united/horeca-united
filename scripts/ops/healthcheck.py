#!/usr/bin/env python3
"""HUOS – controle van buitenaf (elk uur via GitHub Actions). Geen externe meldingsdienst:
bij een storing faalt de workflow en mailt GitHub de eigenaar ('Notify on failed workflows').
Gebruikt alleen de publieke anon-sleutel en de leesrol huos_backup; geen service_role.
Omgeving: HUOS_SUPABASE_URL, HUOS_SUPABASE_ANON_KEY, HUOS_BACKUP_DB_URL"""
import json, os, subprocess, sys, urllib.request, urllib.error

URL, KEY, DB = os.environ["HUOS_SUPABASE_URL"].rstrip("/"), os.environ["HUOS_SUPABASE_ANON_KEY"], os.environ["HUOS_BACKUP_DB_URL"]

def http(path):
    req = urllib.request.Request(URL + path, headers={"apikey": KEY})
    try:
        with urllib.request.urlopen(req, timeout=15) as r: return r.status
    except urllib.error.HTTPError as e: return e.code
    except Exception: return 0

def psql(sql, **v):
    args = ["psql", DB, "-v", "ON_ERROR_STOP=1", "-Atq", "-f", "-"]
    for k, x in v.items(): args += ["-v", f"{k}={x}"]
    r = subprocess.run(args, input=sql.encode(), capture_output=True, timeout=60)
    if r.returncode: raise RuntimeError("database niet bereikbaar")
    return r.stdout.decode().strip()

def beat(c, ok, d): psql("select public.huos_ops_heartbeat(:'c', :'o'::boolean, :'d');", c=c, o="true" if ok else "false", d=d)

checks = {}
a = http("/auth/v1/health"); checks["auth"] = (a == 200, f"auth-health HTTP {a}")
# Privébucket mag NIET openbaar leesbaar zijn: verwacht 400/404, niet 200; 5xx/0 = opslag onbereikbaar
s = http("/storage/v1/object/public/huos-pilot-private/huos-healthcheck-bestaat-niet.txt")
checks["storage"] = (s in (400, 404), f"opslag bereikbaar, privébucket niet openbaar (HTTP {s})" if s in (400, 404) else f"opslag: onverwacht HTTP {s}")
try:
    for c, (ok, d) in checks.items(): beat(c, ok, d)
    beat("healthcheck", True, "controle van buitenaf uitgevoerd")
    overall = json.loads(psql("select public.huos_ops_overall();"))
except Exception as e:
    print(f"STORING: {e}"); sys.exit(1)
print(json.dumps({"controles": {k: v[0] for k, v in checks.items()}, **overall}, ensure_ascii=False))
if overall["storing"]:
    print("STORING in: " + ", ".join(overall["storing"]) + " — zie Beheer › Systeemstatus"); sys.exit(1)
