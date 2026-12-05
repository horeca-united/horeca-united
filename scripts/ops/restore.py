#!/usr/bin/env python3
"""HUOS – herstel uit de versleutelde back-up naar een APARTE omgeving (nooit productie overschrijven).

Gebruik (herstelproef):
  restore.py --dump huos-db-….dump.age --identity ~/huos-backup-key.txt --target 'postgresql://…/huos_restore' \
             [--files-remote hidrive:huos-backup --files-dir ./bestanden] [--erasure-csv nieuwste_verwijderlog.csv]
- Weigert als het doel productie is (projectref of dezelfde host als HUOS_BACKUP_DB_URL) of al HUOS-gegevens bevat.
- Past daarna de verwijderlog toe (uit de back-up + optioneel de nieuwste uit productie), zodat verwijderde
  persoonsgegevens niet terugkomen; verwijderde bestanden worden niet teruggezet.
- Meet de hersteltijd (voor de RTO van 4 uur) en schrijft een kort rapport zonder persoonsgegevens.
"""
import argparse, csv, hashlib, json, os, subprocess, sys, tempfile, time, urllib.parse

PROD_REF = "yyvzqnjumnpotawnrvfw"

def run(cmd, **kw):
    r = subprocess.run(cmd, capture_output=True, **kw)
    if r.returncode: sys.exit(f"{os.path.basename(cmd[0])} faalde: {r.stderr.decode()[-400:]}")
    return r.stdout

def host_of(url):
    u = urllib.parse.urlparse(url); q = urllib.parse.parse_qs(u.query)
    return ((u.hostname or (q.get("host") or [""])[0]), u.port or (q.get("port") or [""])[0], (u.path or "/").lstrip("/"))

def main():
    a = argparse.ArgumentParser(); a.add_argument("--dump", required=True); a.add_argument("--identity", required=True)
    a.add_argument("--target", required=True); a.add_argument("--files-remote"); a.add_argument("--files-dir")
    a.add_argument("--erasure-csv"); a.add_argument("--report", default="herstelrapport.json")
    o = a.parse_args(); t0 = time.time()
    if PROD_REF in o.target: sys.exit("GEWEIGERD: doel is de productiedatabase.")
    prod = os.environ.get("HUOS_BACKUP_DB_URL")
    if prod and host_of(prod) == host_of(o.target): sys.exit("GEWEIGERD: doel is dezelfde database als de back-upbron.")
    psql = ["psql", o.target, "-v", "ON_ERROR_STOP=1", "-Atq"]
    if run(psql + ["-c", "select to_regclass('public.huos_pilot_organizations') is not null"]).strip() == b"t":
        sys.exit("GEWEIGERD: doel bevat al HUOS-gegevens. Gebruik een lege database/een nieuw project.")
    with tempfile.TemporaryDirectory() as tmp:
        plain = os.path.join(tmp, "db.dump")
        run(["age", "-d", "-i", o.identity, "-o", plain, o.dump])
        # Schema's die in het doel al bestaan (public; bij Supabase ook auth/storage) niet opnieuw aanmaken
        have = set(run(psql + ["-c", "select nspname from pg_namespace"]).decode().split())
        toc = [l for l in run(["pg_restore", "-l", plain]).decode().splitlines()
               if not any(f" SCHEMA - {n} " in l + " " for n in have)]
        open(os.path.join(tmp, "toc"), "w").write("\n".join(toc) + "\n")
        r = subprocess.run(["pg_restore", "--no-owner", "--no-privileges", "--exit-on-error", "-L", os.path.join(tmp, "toc"), "-d", o.target, plain], capture_output=True)
        if r.returncode: sys.exit("pg_restore faalde: " + r.stderr.decode()[-600:])
        os.remove(plain)
        # Verwijderlog: uit de back-up + nieuwste export uit productie (alleen technische sleutels)
        rows = [tuple(x.split("|", 1)) for x in run(psql + ["-c", "select subject_type||'|'||subject_id from public.huos_erasure_log"]).decode().split("\n") if x]
        if o.erasure_csv:
            rows += [(r["subject_type"], r["subject_id"]) for r in csv.DictReader(open(o.erasure_csv))]
        rows = sorted(set(rows))
        load = "set huos.restore_target = 'ja';\ncreate temp table erasure(subject_type text, subject_id text);\n" + "".join(
            "insert into erasure values (%s, %s);\n" % ("'" + s.replace("'", "''") + "'", "'" + i.replace("'", "''") + "'") for s, i in rows)
        out = subprocess.run(psql + ["-f", "-"], input=(load + open(os.path.join(os.path.dirname(__file__), "erasure_replay.sql")).read()).encode(), capture_output=True)
        if out.returncode: sys.exit("verwijderlog toepassen faalde: " + out.stderr.decode()[-400:])
        # Bestanden: alleen wat na de verwijderlog nog in storage.objects staat
        nfiles = 0
        if o.files_remote and o.files_dir:
            keep = set(run(psql + ["-c", "select name from storage.objects where bucket_id='huos-pilot-private'"]).decode().split("\n")) - {""}
            run(["rclone", "copyto", o.files_remote.rstrip("/") + "/files/paths.json.age", os.path.join(tmp, "p.age")])
            run(["age", "-d", "-i", o.identity, "-o", os.path.join(tmp, "p.json"), os.path.join(tmp, "p.age")])
            paths = json.load(open(os.path.join(tmp, "p.json"))); os.remove(os.path.join(tmp, "p.json"))
            for h, p in paths.items():
                if p not in keep: continue
                dst = os.path.join(o.files_dir, p); os.makedirs(os.path.dirname(dst), exist_ok=True)
                run(["rclone", "copyto", o.files_remote.rstrip("/") + f"/files/current/{h}.age", os.path.join(tmp, "f.age")])
                run(["age", "-d", "-i", o.identity, "-o", dst, os.path.join(tmp, "f.age")]); nfiles += 1
        counts = run(psql + ["-c", "select (select count(*) from public.huos_pilot_organizations)||','||(select count(*) from public.huos_pilot_documents)||','||(select count(*) from auth.users)"]).decode().strip().split(",")
    rep = {"hersteld_op": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), "duur_seconden": round(time.time() - t0, 1),
           "organisaties": int(counts[0]), "documenten": int(counts[1]), "accounts": int(counts[2]),
           "verwijderregels_toegepast": len(rows), "bestanden_teruggezet": nfiles}
    json.dump(rep, open(o.report, "w"), indent=1); print(json.dumps(rep))

if __name__ == "__main__": main()
