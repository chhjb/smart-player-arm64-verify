# -*- coding: utf-8 -*-
"""本地测试蜘蛛（仅真机自验用，不随 App 分发、不入交付包）。"""
import json

BASE = "http://__HOST__:8088"


class Spider:
    def init(self, extend=""):
        pass

    def _items(self):
        return [
            {"vod_id": "v1", "vod_name": "测试视频A", "vod_pic": "",
             "vod_remarks": "第1集", "type_name": "电影"},
            {"vod_id": "v2", "vod_name": "测试视频B", "vod_pic": "",
             "vod_remarks": "第2集", "type_name": "电影"},
        ]

    def homeContent(self, filter=False):
        return {
            "class": [
                {"type_id": "1", "type_name": "电影"},
                {"type_id": "2", "type_name": "连续剧"},
            ],
            "list": self._items(),
        }

    def categoryContent(self, tid, pg, filter=False, extend=None):
        return {"list": self._items(), "page": 1, "pagecount": 1,
                "limit": 20, "total": 2}

    def detailContent(self, ids):
        vid = ids[0] if isinstance(ids, (list, tuple)) and ids else "v1"
        name = "测试视频A" if str(vid) == "v1" else "测试视频B"
        return {"list": [{
            "vod_id": vid,
            "vod_name": name,
            "vod_play_from": "本地",
            "vod_play_url": "正片$%s/test.mp4" % BASE,
        }]}

    def playerContent(self, flag, id, vipFlags=None):
        return {"parse": 0, "playUrl": id, "header": {}}

    def searchContent(self, key, quick=False, pg="1"):
        return {"list": self._items()}
