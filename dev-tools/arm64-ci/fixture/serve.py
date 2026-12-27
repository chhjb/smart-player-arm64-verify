#!/usr/bin/env python3
"""测试源 HTTP 服务器：在标准静态服务上补 Range 支持（206），模拟真实 CDN。

背景：Python 自带 http.server 忽略 Range 头。App 的断点续播/拖动进度会 seek，
Exo 与 mpv 可能依赖 Range；不支持 Range 的测试源会让「续播」出现环境性失败。
仅真机自验用，不随 App 分发。
"""
import http.server
import os
import re
import sys

ROOT = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else ".")
PORT = int(sys.argv[2] if len(sys.argv) > 2 else 8088)


class RangeHandler(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *a, **kw):
        super().__init__(*a, directory=ROOT, **kw)

    def send_head(self):
        rng = self.headers.get("Range")
        path = self.translate_path(self.path)
        if rng and os.path.isfile(path):
            size = os.path.getsize(path)
            m = re.match(r"bytes=(\d*)-(\d*)$", rng.strip())
            if m:
                start = int(m.group(1)) if m.group(1) else 0
                end = int(m.group(2)) if m.group(2) else size - 1
                if start >= size:
                    self.send_response(416)
                    self.send_header("Content-Range", "bytes */%d" % size)
                    self.end_headers()
                    return None
                end = min(end, size - 1)
                f = open(path, "rb")
                f.seek(start)
                self.send_response(206)
                self.send_header("Content-Type", self.guess_type(path))
                self.send_header("Accept-Ranges", "bytes")
                self.send_header("Content-Range", "bytes %d-%d/%d" % (start, end, size))
                self.send_header("Content-Length", str(end - start + 1))
                self.end_headers()
                self._range = (start, end)
                return f
        self._range = None
        return super().send_head()

    def copyfile(self, source, outputfile):
        r = getattr(self, "_range", None)
        if not r:
            return super().copyfile(source, outputfile)
        start, end = r
        remaining = end - start + 1
        self._range = None
        while remaining > 0:
            buf = source.read(min(65536, remaining))
            if not buf:
                break
            outputfile.write(buf)
            remaining -= len(buf)


if __name__ == "__main__":
    http.server.ThreadingHTTPServer(("0.0.0.0", PORT), RangeHandler).serve_forever()
