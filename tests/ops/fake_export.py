# Lokale nabootsing van de Edge Function huos-ops-backup-export (alleen voor tests; synthetische bestanden).
import http.server, json, os, sys, psycopg2, urllib.parse
DSN, ROOT, TOKEN, PORT = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_POST(self):
        if self.headers.get('Authorization') != 'Bearer ' + TOKEN: self.send_response(401); self.end_headers(); return
        b = json.loads(self.rfile.read(int(self.headers.get('Content-Length') or 0)) or b'{}')
        c = psycopg2.connect(DSN); c.autocommit = True; cur = c.cursor()
        cur.execute("set role service_role"); cur.execute("select name,size,updated_at from public.huos_ops_backup_objects(%s,%s)", (b.get('after', ''), b.get('limit', 200)))
        rows = cur.fetchall(); lim = b.get('limit', 200)
        out = {'items': [{'path': n, 'size': s, 'updated_at': u.isoformat(), 'url': f'http://127.0.0.1:{PORT}/f/' + urllib.parse.quote(n)} for n, s, u in rows],
               'next': rows[-1][0] if len(rows) == lim else None}
        self.send_response(200); self.end_headers(); self.wfile.write(json.dumps(out).encode())
    def do_GET(self):
        p = os.path.join(ROOT, urllib.parse.unquote(self.path[3:]))
        if not os.path.isfile(p): self.send_response(404); self.end_headers(); return
        self.send_response(200); self.end_headers(); self.wfile.write(open(p, 'rb').read())
http.server.HTTPServer(('127.0.0.1', PORT), H).serve_forever()
