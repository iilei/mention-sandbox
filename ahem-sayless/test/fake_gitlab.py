"""A stand-in for the parts of GitLab that ahem.sh uses, including git over HTTP. State lives in a JSON file."""
import base64, json, os, subprocess, sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit
root, state, token = sys.argv[1], sys.argv[2], "glpat-test"

class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def out(self, code, obj):
        b = json.dumps(obj).encode(); self.send_response(code); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
    def body(self):
        if "chunked" in self.headers.get("Transfer-Encoding", ""):
            b = b""
            while n := int(self.rfile.readline(), 16): b += self.rfile.read(n); self.rfile.readline()
            self.rfile.readline(); return b
        return self.rfile.read(int(self.headers.get("Content-Length") or 0))
    def git(self, body):
        want = "Basic " + base64.b64encode(f"oauth2:{token}".encode()).decode()
        if self.headers.get("Authorization") != want: self.send_response(401); self.send_header("Content-Length", "0"); self.end_headers(); return
        u = urlsplit(self.path)
        env = dict(os.environ, GIT_PROJECT_ROOT=root, GIT_HTTP_EXPORT_ALL="1", PATH_INFO=u.path, QUERY_STRING=u.query, REQUEST_METHOD=self.command,
                   CONTENT_TYPE=self.headers.get("Content-Type", ""), CONTENT_LENGTH=str(len(body)), REMOTE_USER="bot", HTTP_CONTENT_ENCODING=self.headers.get("Content-Encoding", ""))
        for k in ("GIT_CONFIG_COUNT", "GIT_CONFIG_KEY_0", "GIT_CONFIG_VALUE_0"): env.pop(k, None)
        head, _, data = subprocess.run(["git", "http-backend"], input=body, env=env, capture_output=True).stdout.partition(b"\r\n\r\n")
        lines = [l.split(": ", 1) for l in head.decode().split("\r\n") if l]
        self.send_response(int(dict(lines).get("Status", "200").split()[0]))
        for k, v in lines:
            if k != "Status": self.send_header(k, v)
        self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
    def handle_all(self):
        body = self.body()
        if self.path.startswith("/g/p.git/"): return self.git(body)
        if self.headers.get("PRIVATE-TOKEN") != token: return self.out(401, {"message": "401 Unauthorized"})
        db = json.load(open(state))
        if self.path == "/api/v4/user": return self.out(200, {"username": "project_1_bot"})
        if self.path == "/api/graphql":
            v = json.loads(body)["variables"]; c = db.get(v["r"], {"notes": []})
            if db.get("broken"): return self.out(200, {"errors": [{"message": "boom"}]})
            i = int(v["a"] or 0); n = c["notes"]  # one note per page, to exercise paging
            return self.out(200, {"data": {"project": {"repository": {"commit": {"author": c.get("author") and {"username": c["author"]},
                "notes": {"nodes": n[i:i + 1], "pageInfo": {"hasNextPage": i + 1 < len(n), "endCursor": str(i + 1)}}}}}}})
        if self.path.startswith("/api/v4/projects/7/repository/commits/") and self.command == "POST":
            sha = self.path.split("/")[-2]; c = db.setdefault(sha, {"notes": []})
            c["notes"].append({"id": f"gid://gitlab/Note/{sha[:6]}", "body": json.loads(body)["note"], "url": f"http://x/{sha}#note_1", "system": False,
                               "author": {"username": "project_1_bot"}, "awardEmoji": {"nodes": []}})
            json.dump(db, open(state, "w")); return self.out(201, {"note": "ok"})
        self.out(404, {"message": "404"})
    do_GET = do_POST = handle_all

s = ThreadingHTTPServer(("127.0.0.1", 0), H); print(s.server_port, flush=True); s.serve_forever()
