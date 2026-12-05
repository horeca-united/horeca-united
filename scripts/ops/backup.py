#!/usr/bin/env python3
"""HUOS – nachtelijke versleutelde back-up (database + originele bestanden), los van productie.

Draait in GitHub Actions (of lokaal). Leest alleen; schrijft nooit naar productie behalve één statusregel
(huos_ops_heartbeat) zodat Beheer › Systeemstatus de laatste back-up toont.

Omgeving (GitHub Secrets):
  HUOS_BACKUP_DB_URL        postgres-URL van de leesrol huos_backup (nooit service_role)
  HUOS_BACKUP_AGE_RECIPIENT publieke age-sleutel (age1…); de privésleutel staat offline bij de eigenaar
  HUOS_BACKUP_REMOTE        rclone-doel, bijv. hidrive:huos-backup  (lokaal testen: een map)
  HUOS_BACKUP_EXPORT_URL    https://<project>.supabase.co/functions/v1/huos-ops-backup-export
  HUOS_BACKUP_TOKEN         token voor die functie (≥40 tekens)
Bewaren: dagelijks 30 dagen, maandelijks 12 maanden. Verwijderde bestanden: 30 dagen in deleted/, daarna weg.
Logs bevatten geen paden, e-mailadressen of inhoud; alleen aantallen en groottes.
"""
import datetime as dt, hashlib, json, os, re, subprocess, sys, tempfile, urllib.request

DAILY_KEEP, MONTHLY_KEEP, DELETED_KEEP = 30, 12, 30
NOW = dt.datetime.now(dt.timezone.utc)
env = lambda k, req=True: os.environ.get(k) or (sys.exit(f"ontbreekt: {k}") if req else "")

def run(cmd, **kw):
    r = subprocess.run(cmd, capture_output=True, **kw)
    if r.returncode: raise RuntimeError(f"{cmd[0]} faalde (code {r.returncode})")  # geen stderr: kan URL's bevatten
    return r.stdout

def rc(*a, **kw): return run(["rclone", *a], **kw)
def remote(p): return env("HUOS_BACKUP_REMOTE").rstrip("/") + "/" + p
def lsf(p, *flags):
    try: return rc("lsf", *flags, remote(p)).decode().split()
    except RuntimeError: return []   # map bestaat nog niet

def heartbeat(component, ok, detail):
    try:
        run(["psql", env("HUOS_BACKUP_DB_URL"), "-v", "ON_ERROR_STOP=1", "-Atq", "-f", "-",
             "-v", f"c={component}", "-v", f"o={'true' if ok else 'false'}", "-v", f"d={detail[:250]}"],
            input=b"select public.huos_ops_heartbeat(:'c', :'o'::boolean, :'d');")
    except Exception: print(f"waarschuwing: status {component} kon niet worden gemeld")

def encrypt(src, dst):
    run(["age", "-r", env("HUOS_BACKUP_AGE_RECIPIENT"), "-o", dst, src])

def backup_db(tmp):
    plain, enc = os.path.join(tmp, "db.dump"), os.path.join(tmp, "db.dump.age")
    # public (alle HUOS-gegevens incl. verwijderlog), auth (accounts, MFA-factoren) en storage (bestandsmetadata)
    run(["pg_dump", env("HUOS_BACKUP_DB_URL"), "-Fc", "--no-owner", "--no-privileges",
         "-n", "public", "-n", "auth", "-n", "storage", "-f", plain])
    size = os.path.getsize(plain)
    encrypt(plain, enc); os.remove(plain)
    sha = hashlib.sha256(open(enc, "rb").read()).hexdigest()
    day = NOW.strftime("%Y-%m-%dT%H%MZ")
    rc("copyto", enc, remote(f"db/daily/huos-db-{day}.dump.age"))
    month = NOW.strftime("%Y-%m")
    existing = lsf("db/monthly/")
    if f"huos-db-{month}.dump.age" not in existing:
        rc("copyto", enc, remote(f"db/monthly/huos-db-{month}.dump.age"))
    rc("rcat", remote(f"db/daily/huos-db-{day}.sha256"), input=f"{sha}  huos-db-{day}.dump.age\n".encode())
    return size

def rotate():
    removed = 0
    for name in lsf("db/daily/"):
        m = re.match(r"huos-db-(\d{4}-\d{2}-\d{2})T", name)
        if m and (NOW.date() - dt.date.fromisoformat(m[1])).days > DAILY_KEEP:
            rc("deletefile", remote("db/daily/" + name)); removed += 1
    for name in lsf("db/monthly/"):
        m = re.match(r"huos-db-(\d{4})-(\d{2})\.", name)
        if m and (NOW.year * 12 + NOW.month) - (int(m[1]) * 12 + int(m[2])) >= MONTHLY_KEEP:
            rc("deletefile", remote("db/monthly/" + name)); removed += 1
    for d in lsf("files/deleted/", "--dirs-only"):
        m = re.match(r"(\d{4}-\d{2}-\d{2})/", d)
        if m and (NOW.date() - dt.date.fromisoformat(m[1])).days > DELETED_KEEP:
            rc("purge", remote("files/deleted/" + d)); removed += 1
    return removed

def list_objects():
    items, after = [], ""
    while True:
        req = urllib.request.Request(env("HUOS_BACKUP_EXPORT_URL"), method="POST",
              data=json.dumps({"after": after, "limit": 200}).encode(),
              headers={"Authorization": "Bearer " + env("HUOS_BACKUP_TOKEN"), "Content-Type": "application/json"})
        with urllib.request.urlopen(req, timeout=60) as r: page = json.load(r)
        items += page["items"]
        if not page.get("next"): return items
        after = page["next"]

def backup_files(tmp):
    """Incrementeel: alleen nieuwe/gewijzigde bestanden. Namen en inhoud versleuteld (sha256 van pad + age)."""
    man_enc = os.path.join(tmp, "paths.json.age")
    try:
        idx = json.loads(rc("cat", remote("files/index.json")).decode())
    except Exception: idx = {}
    objs = list_objects(); seen = set(); new = changed = 0; nbytes = 0
    for o in objs:
        h = hashlib.sha256(o["path"].encode()).hexdigest(); seen.add(h)
        sig = f'{o["size"]}|{o["updated_at"]}'
        if idx.get(h) == sig: continue
        if not o.get("url"): raise RuntimeError("geen downloadlink")
        plain, enc = os.path.join(tmp, "f"), os.path.join(tmp, "f.age")
        with urllib.request.urlopen(o["url"], timeout=120) as r, open(plain, "wb") as f:
            while chunk := r.read(1 << 20): f.write(chunk)
        nbytes += os.path.getsize(plain)
        encrypt(plain, enc); os.remove(plain)
        rc("copyto", enc, remote(f"files/current/{h}.age"))
        new += h not in idx; changed += h in idx; idx[h] = sig
    gone = [h for h in idx if h not in seen]
    for h in gone:   # verwijderd in productie: 30 dagen bewaren in deleted/, daarna door rotate() weg
        rc("moveto", remote(f"files/current/{h}.age"), remote(f"files/deleted/{NOW:%Y-%m-%d}/{h}.age")); idx.pop(h)
    # Versleuteld pad-overzicht (alleen te lezen met de offline privésleutel), voor herstel
    full = {hashlib.sha256(o["path"].encode()).hexdigest(): o["path"] for o in objs}
    p = os.path.join(tmp, "paths.json"); json.dump(full, open(p, "w")); encrypt(p, man_enc); os.remove(p)
    rc("copyto", man_enc, remote("files/paths.json.age"))
    rc("rcat", remote("files/index.json"), input=json.dumps(idx).encode())
    return len(objs), new, changed, len(gone), nbytes

def main():
    what = sys.argv[1:] or ["db", "files"]
    failed = False
    with tempfile.TemporaryDirectory() as tmp:
        if "db" in what:
            try:
                size = backup_db(tmp); r = rotate()
                heartbeat("backup", True, f"database {size // 1024} kB, versleuteld; {r} oude kopie(en) opgeruimd")
                print("database: geslaagd")
            except Exception as e:
                failed = True; heartbeat("backup", False, f"database-back-up mislukt: {e}"); print(f"database: MISLUKT ({e})")
        if "files" in what:
            try:
                n, new, ch, gone, b = backup_files(tmp)
                heartbeat("backup_storage", True, f"{n} bestanden; {new} nieuw, {ch} gewijzigd, {gone} verwijderd; {b // 1024} kB overgezet")
                print(f"bestanden: geslaagd ({n})")
            except Exception as e:
                failed = True; heartbeat("backup_storage", False, f"bestanden-back-up mislukt: {e}"); print(f"bestanden: MISLUKT ({e})")
    sys.exit(1 if failed else 0)

if __name__ == "__main__": main()
