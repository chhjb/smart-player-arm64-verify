# -*- coding: utf-8 -*-
"""UA 对照蜘蛛（仅真机自验，不入交付包）：经 App 注入的 requests shim 发小写 user-agent。"""
import json
import requests

BASE = "http://__HOST__:8089"


class Spider:
    def init(self, extend=""):
        pass

    def homeContent(self, filter=False):
        # 走 App 的 _do() → _CaseInsensitiveDict，触发 v5.0.118/119 差异
        resp = requests.get(BASE + "/api/list",
                            headers={"user-agent": "CUSTOM-SPIDER-UA"}, timeout=10)
        return {"class": [{"type_id": "1", "type_name": "电影"}],
                "list": resp.json()["list"]}

    def categoryContent(self, tid, pg, filter=False, extend=None):
        return self.homeContent()

    def detailContent(self, ids):
        return {"list": [{"vod_id": ids[0], "vod_name": "UA对照视频",
                          "vod_play_from": "本地",
                          "vod_play_url": "正片$" + BASE + "/test.mp4"}]}

    def playerContent(self, flag, id, vipFlags=None):
        return {"parse": 0, "playUrl": id, "header": {}}

    def searchContent(self, key, quick=False, pg="1"):
        return {"list": []}
