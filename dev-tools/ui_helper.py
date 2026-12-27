#!/usr/bin/env python3
"""解析 adb uiautomator dump 的 XML：文本断言 + 找节点中心坐标（供真机脚本用）。

用法：
  ui_helper.py has  <ui.xml> <substr>   # 任一节点 text/content-desc 含 substr → 退出 0
  ui_helper.py tap  <ui.xml> <substr>   # 打印节点中心 "x y"（优先 Button/clickable）
  ui_helper.py tapclass <ui.xml> <cls>  # 按控件类名（如 EditText）打印首个可点节点中心
  ui_helper.py rightbtn <ui.xml>        # 打印 EditText 同行右侧 Button 中心（搜索提交按钮）
  ui_helper.py print <ui.xml>           # 打印全部非空节点的 bounds/文本（留证）
  ui_helper.py times <ui.xml>           # 打印界面上的 mm:ss 时间文本
"""
import re
import sys
import xml.etree.ElementTree as ET


def nodes(path):
    try:
        root = ET.parse(path).getroot()
    except Exception:
        return []
    out = []
    for n in root.iter("node"):
        txt = (n.get("text") or "") + "\n" + (n.get("content-desc") or "")
        out.append((txt, n.get("bounds", ""), n.get("clickable") == "true",
                    n.get("class", "")))
    return out


def center(bounds):
    m = re.match(r"\[(-?\d+),(-?\d+)\]\[(-?\d+),(-?\d+)\]", bounds or "")
    if not m:
        return None
    x1, y1, x2, y2 = map(int, m.groups())
    return (x1 + x2) // 2, (y1 + y2) // 2


def main():
    if len(sys.argv) < 3:
        print("usage: ui_helper.py has|tap|print <xml> [substr]", file=sys.stderr)
        sys.exit(2)
    cmd, path = sys.argv[1], sys.argv[2]
    ns = nodes(path)
    if cmd == "print":
        for t, b, c, cl in ns:
            tt = t.strip()
            if tt:
                print(f"  {b} clickable={c} {cl.split('.')[-1]} :: {tt[:140]!r}")
        return
    if cmd == "times":
        # 打印界面上的 mm:ss 时间文本（播放进度/总时长），用于验证进度真在走
        # 注意：本命令只需 2 个参数，必须放在 len<4 检查之前
        seen = []
        for t, _, _, _ in ns:
            for m in re.findall(r"\b\d{1,2}:\d{2}\b", t):
                seen.append(m)
        print(" ".join(seen) if seen else "")
        return
    if cmd == "rightbtn":
        # 找 EditText 同一水平行右侧最近的可点 Button（搜索图标按钮无文本语义）
        edit = None
        for t, b, c, cl in ns:
            if "EditText" in cl:
                edit = center(b)
                break
        if not edit:
            sys.exit(2)
        cands = []
        for t, b, c, cl in ns:
            if not c or "Button" not in cl:
                continue
            xy = center(b)
            if not xy:
                continue
            if xy[0] > edit[0] and abs(xy[1] - edit[1]) < 60:
                cands.append(xy)
        if not cands:
            sys.exit(2)
        cands.sort(key=lambda p: p[0])
        print(cands[0][0], cands[0][1])
        return
    if len(sys.argv) < 4:
        sys.exit(2)
    pat = sys.argv[3]
    if cmd == "has":
        sys.exit(0 if any(pat in t for t, _, _, _ in ns) else 1)
    if cmd == "tapclass":
        for t, b, c, cl in ns:
            if pat in cl and c:
                xy = center(b)
                if xy:
                    print(xy[0], xy[1])
                    return
        sys.exit(2)
    if cmd == "tap":
        cands = [(t, b, c, cl) for t, b, c, cl in ns if pat in t]
        if not cands:
            sys.exit(2)
        # 优先 Button 类（底部 tab 的语义节点）
        for t, b, c, cl in cands:
            if "Button" in cl and c:
                xy = center(b)
                if xy:
                    print(xy[0], xy[1])
                    return
        for t, b, c, cl in cands:
            if c:
                xy = center(b)
                if xy:
                    print(xy[0], xy[1])
                    return
        t, b, c, cl = cands[0]
        xy = center(b)
        if xy:
            print(xy[0], xy[1])
            return
        sys.exit(2)
    sys.exit(2)


if __name__ == "__main__":
    main()
