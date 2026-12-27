#!/usr/bin/env python3
"""比较两张竖屏截图中心视频区域的帧间差异（0~255 平均绝对差）。

用于验证「回前台后视频仍在动」：控制栏 3 秒自动隐藏、uiautomator dump 又较慢，
语义树取不到进度时，直接比较画面像素更可靠。暂停/静止画面差异≈0，播放中差异明显 >0。

用法：img_diff.py <a.png> <b.png> [top_ratio] [bottom_ratio]
"""
import sys
from PIL import Image, ImageChops, ImageStat


def main():
    if len(sys.argv) < 3:
        print("usage: img_diff.py <a.png> <b.png> [top_ratio] [bottom_ratio]", file=sys.stderr)
        sys.exit(2)
    a = Image.open(sys.argv[1]).convert("RGB")
    b = Image.open(sys.argv[2]).convert("RGB")
    top = float(sys.argv[3]) if len(sys.argv) > 3 else 0.36
    bottom = float(sys.argv[4]) if len(sys.argv) > 4 else 0.64
    w, h = a.size
    box = (0, int(h * top), w, int(h * bottom))
    d = ImageChops.difference(a.crop(box), b.crop(box))
    mean = sum(ImageStat.Stat(d).mean) / 3.0
    print(f"{mean:.2f}")


if __name__ == "__main__":
    main()
