#!/usr/bin/env python3
"""测试源 HTTP 服务器：在标准静态服务上补 Range 支持（206），模拟真实 CDN。

背景：Python 自带 http.server 忽略 Range 头。App 的断点续播/拖动进度会 seek，
Exo 与 mpv 可能依赖 Range；不支持 Range 的测试源会让「续播」出现环境性失败。
仅真机自验用，不随 App 分发。
"""
import datetime
import http.server
import os
import re
import sys

ROOT = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else ".")
PORT = int(sys.argv[2] if len(sys.argv) > 2 else 8088)


def _epg_xml():
    """按当前时刻生成 XMLTV 实验数据：+08:00 冒号时区、省略 stop、由下一档收尾。

    用于端到端验证 App 的 EPG 拉取 → 解析 → 当前/下一节目 UI 显示，
    无需依赖外部节目单源。每次请求动态生成，避免时间漂移导致误判。
    """
    now = datetime.datetime.now(datetime.timezone.utc)
    start = now - datetime.timedelta(minutes=20)
    next_start = now + datetime.timedelta(minutes=10)
    final_start = now + datetime.timedelta(minutes=50)
    final_end = now + datetime.timedelta(minutes=90)

    def fmt(dt):
        return (dt + datetime.timedelta(hours=8)).strftime("%Y%m%d%H%M%S") + " +08:00"

    channels = (("ch1", "测试频道一"), ("ch2", "测试频道二"))
    parts = ['<?xml version="1.0" encoding="UTF-8"?>', '<tv>']
    for cid, name in channels:
        parts.append(f'  <channel id="{cid}"><display-name>{name}</display-name></channel>')
    for cid, _ in channels:
        parts.append(
            f'  <programme start="{fmt(start)}" stop="{fmt(next_start)}" channel="{cid}">'
            '<title>EPG自测·当前·冒号时区</title></programme>'
        )
        # 省略 stop：应由同频道下一档 start 收尾
        parts.append(
            f'  <programme start="{fmt(next_start)}" channel="{cid}">'
            '<title>EPG自测·下一·省略stop</title></programme>'
        )
        parts.append(
            f'  <programme start="{fmt(final_start)}" stop="{fmt(final_end)}" channel="{cid}">'
            '<title>EPG自测·后续</title></programme>'
        )
    parts.append('</tv>')
    return "\n".join(parts)


def _epg_fast_xml():
    """密集短档 XMLTV：每 10 秒一档，用于端到端验证直播页时钟驱动自动切档。

    与 /epg.xml 分开，避免影响主流程的 2 频道/换台断言。
    """
    now = datetime.datetime.now(datetime.timezone.utc)
    base = now - datetime.timedelta(seconds=60)

    def fmt(dt):
        return (dt + datetime.timedelta(hours=8)).strftime("%Y%m%d%H%M%S") + " +08:00"

    parts = [
        '<?xml version="1.0" encoding="UTF-8"?>',
        '<tv>',
        '  <channel id="chfast"><display-name>密集自测</display-name></channel>',
    ]
    for i in range(60):
        a = base + datetime.timedelta(seconds=10 * i)
        b = a + datetime.timedelta(seconds=10)
        parts.append(
            f'  <programme start="{fmt(a)}" stop="{fmt(b)}" channel="chfast">'
            f'<title>EPG时钟档{i:02d}</title></programme>'
        )
    parts.append('</tv>')
    return "\n".join(parts)


class RangeHandler(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *a, **kw):
        super().__init__(*a, directory=ROOT, **kw)

    def do_GET(self):
        path = self.path.split("?", 1)[0]
        if path in ("/epg.xml", "/epg-fast.xml"):
            body = (_epg_fast_xml() if path == "/epg-fast.xml" else _epg_xml()).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/xml; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(body)
            return
        return super().do_GET()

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
