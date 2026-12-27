# -*- coding: utf-8 -*-
"""对照 HTTP 服务：/api/list 只认浏览器 DEFAULT_UA，其余 403；静态文件正常提供。"""
import json, os, sys
from http.server import ThreadingHTTPServer, SimpleHTTPRequestHandler

DEFAULT_UA = "Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 Chrome/120 Mobile Safari/537.36"
ROOT = sys.argv[1] if len(sys.argv) > 1 else "."
PORT = int(sys.argv[2]) if len(sys.argv) > 2 else 8089

class H(SimpleHTTPRequestHandler):
    def __init__(self, *a, **kw):
        super().__init__(*a, directory=ROOT, **kw)
    def do_GET(self):
        ua = self.headers.get("User-Agent", "")
        if self.path.startswith("/api/list"):
            if ua == DEFAULT_UA:
                body = json.dumps({"list": [
                    {"vod_id": "ua1", "vod_name": "UA浏览器放行", "vod_pic": "",
                     "vod_remarks": "200", "type_name": "电影"}]}).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers(); self.wfile.write(body)
                print("API 200 ua=%r" % ua, flush=True)
            else:
                body = b'{"error":"403 custom UA rejected"}'
                self.send_response(403)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers(); self.wfile.write(body)
                print("API 403 ua=%r" % ua, flush=True)
            return
        return super().do_GET()

ThreadingHTTPServer(("0.0.0.0", PORT), H).serve_forever()
