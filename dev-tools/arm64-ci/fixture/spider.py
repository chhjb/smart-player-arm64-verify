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
        # 分类可区分：tid=1 电影 → 仅 A；tid=2 连续剧 → 仅 B；其余 → 全部
        items = self._items()
        t = str(tid)
        if t == "1":
            items = items[:1]
        elif t == "2":
            items = items[1:]
        return {"list": items, "page": 1, "pagecount": 1,
                "limit": 20, "total": len(items)}

    def detailContent(self, ids):
        vid = ids[0] if isinstance(ids, (list, tuple)) and ids else "v1"
        if str(vid).startswith("s-"):
            name = "搜索-" + str(vid)[2:]
        else:
            name = "测试视频A" if str(vid) == "v1" else "测试视频B"
        # B 用独立文件 test2.mp4，与 A 各自有独立播放进度
        file_name = "test2.mp4" if str(vid) == "v2" else "test.mp4"
        return {"list": [{
            "vod_id": vid,
            "vod_name": name,
            "vod_play_from": "本地",
            "vod_play_url": "正片$%s/%s" % (BASE, file_name),
        }]}

    def playerContent(self, flag, id, vipFlags=None):
        return {"parse": 0, "playUrl": id, "header": {}}

    def searchContent(self, key, quick=False, pg="1"):
        # 搜索结果带关键词：证明 App 把输入词透传给了 searchContent
        return {"list": [{
            "vod_id": "s-%s" % key, "vod_name": "搜索-%s" % key,
            "vod_pic": "", "vod_remarks": "搜索结果", "type_name": "电影",
        }]}
