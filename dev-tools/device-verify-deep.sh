#!/usr/bin/env bash
# 智能播放器 · 真机深度验证（多阶段、机器判定）
#
# 与 device-verify.sh 的区别：
#   device-verify.sh  = 安装/权限/启动/截图（基础 4 项）
#   device-verify-deep.sh = 在真实 ARM64 Android 上跑「全新安装空态 → 注入配置 →
#                           点播/直播列表加载 → 起播 → 切后台 → 旋转 → 杀进程重启」
#                          各阶段，逐项硬断言并留证。
#
# 用法：
#   # 先起本地测试源（fixture 目录，spider.py / live.m3u / test.mp4）
#   (cd dev-tools/arm64-ci/fixture && python3 -m http.server 8088 --bind 0.0.0.0 &)
#   bash dev-tools/device-verify-deep.sh [APK路径]
#   环境变量：HOST_IP（设备可访问的宿主 IP，默认 172.17.0.1） ADB_DEVICE  APK
#
# 说明：fixture 仅本地自验用，不随 App 分发；App 本身不内置任何源。
set -u
export PATH=/opt/android-sdk/platform-tools:$PATH

PKG="com.workbuddy.smart_player"
APK="${1:-publish-download/智能播放器.apk}"
HOST_IP="${HOST_IP:-172.17.0.1}"
PORT="${PORT:-8088}"
FIX="${FIX_DIR:-dev-tools/arm64-ci/fixture}"
HTTP_LOG="${HTTP_LOG:-}"
OUT="device-verify-deep-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$OUT"
PASS=0; FAIL=0

# 预检：被测 APK 必须等于 publish-download 下最新版本化 APK。防「修复已提交、CI 仍在测旧主包」：
# v5.0.141 第 2/3 次容器验证曾因主包仍是 v5.0.140 白跑，阶段 13 必然 FAIL。
if [ -d publish-download ]; then
  _LATEST=$(ls publish-download/智能播放器_v*.apk 2>/dev/null \
    | sed -E 's/.*_v([0-9]+\.[0-9]+\.[0-9]+)\.apk/\1 &/' | sort -V | tail -1 | awk '{print $2}')
  if [ -n "$_LATEST" ] && [ -f "$APK" ]; then
    if [ "$(sha256sum "$APK" | awk '{print $1}')" != "$(sha256sum "$_LATEST" | awk '{print $1}')" ]; then
      echo "  [FAIL] 被测 APK 不是最新版本：$APK 与 $_LATEST 的 sha256 不一致——先同步主包再验证"
      exit 1
    fi
  fi
fi

ok()   { echo "  [PASS] $*"; echo "[PASS] $*" >> "$OUT/summary.txt"; PASS=$((PASS+1)); }
bad()  {
  echo "  [FAIL] $*"; echo "[FAIL] $*" >> "$OUT/summary.txt"; FAIL=$((FAIL+1))
  # 首次失败自动抓上下文（崩溃缓冲 + 最近日志 + 当前语义树），减少「不知断在哪」的返工
  if [ "$FAIL" = "1" ]; then
    {
      echo "== crash buffer =="; adb logcat -d -b crash -t 200 2>/dev/null || true
      echo "== logcat tail =="; adb logcat -d -t 120 2>/dev/null || true
      dump 99_fail_ui; echo "== ui dump =="; cat "$OUT/99_fail_ui.xml" 2>/dev/null || true
    } > "$OUT/fail_context.txt" 2>&1
  fi
}
note() { echo "  [留证] $*"; echo "[留证] $*" >> "$OUT/summary.txt"; }

echo "=== 智能播放器 · 真机深度验证 → $OUT ==="

# ---------- 前置：adb 与设备 ----------
if ! command -v adb >/dev/null 2>&1; then
  echo "  [FAIL] 未找到 adb"; exit 1
fi
DEVICES=$(adb devices | awk 'NR>1 && $2=="device" {print $1}')
if [ -n "${ADB_DEVICE:-}" ]; then
  DEV="$ADB_DEVICE"
  echo "$DEVICES" | grep -qx "$DEV" || { echo "  [FAIL] 设备不在线：$DEV"; adb devices; exit 1; }
else
  COUNT=$(echo "$DEVICES" | grep -c .)
  [ "$COUNT" = "1" ] || { echo "  [FAIL] 需要恰好 1 台设备（多设备用 ADB_DEVICE 指定），当前 $COUNT 台"; adb devices; exit 1; }
  DEV=$(echo "$DEVICES" | head -1)
fi
echo "  设备：$DEV"
adb() { command adb -s "$DEV" "$@"; }

dump() { # $1=证据名（uiautomator 偶发空/半截 XML 时重试，降低抓不到控件的假失败）
  local i=0
  while [ "$i" -lt 3 ]; do
    i=$((i+1))
    adb shell 'uiautomator dump /sdcard/ui.xml >/dev/null 2>&1' >/dev/null 2>&1 || true
    adb shell 'cat /sdcard/ui.xml 2>/dev/null' > "$OUT/$1.xml" || true
    grep -q '</hierarchy>' "$OUT/$1.xml" 2>/dev/null && return 0
    sleep 0.4
  done
  return 1
}
screen_size() { # 输出当前分辨率 "w h"（wm size 有 Override 时取最后一行；读不到回退 720x1280）
  local size w h
  size=$(adb shell wm size 2>/dev/null | tr -d '\r' | sed -n 's/.*size: \([0-9]*\)x\([0-9]*\).*/\1 \2/p' | tail -1)
  w=${size%% *}; h=${size##* }
  [ -n "$w" ] && [ -n "$h" ] || { w=720; h=1280; }
  echo "$w $h"
}
screen_center() { # 输出当前方向下的屏幕中心 "x y"：换分辨率/横竖屏后仍点得准
  local w h
  read -r w h <<< "$(screen_size)"
  echo "$((w / 2)) $((h / 2))"
}
swipe_up() { # 向上滑动一屏（按当前分辨率比例，从 68% 高到 26% 高）：换分辨率后同效
  local w h
  read -r w h <<< "$(screen_size)"
  adb shell input swipe $((w / 2)) $((h * 68 / 100)) $((w / 2)) $((h * 26 / 100)) 300 >/dev/null 2>&1
}
has()  { python3 dev-tools/ui_helper.py has "$OUT/$1.xml" "$2"; }
time_first() { # $1=证据名（不含 .xml）：输出最小 mm:ss（当前进度）；若为 00:00 输出空（未起播）
  python3 dev-tools/ui_helper.py times "$OUT/$1.xml" 2>/dev/null | tr ' ' '\n' \
    | grep -E '^[0-9]{2}:[0-5][0-9]$' | awk -F: '{print ($1*60+$2) " " $0}' \
    | sort -n | head -1 | awk '$1 > 0 {print $2}'
}
tap()  { # $1=证据名 $2=文本
  local xy
  xy=$(python3 dev-tools/ui_helper.py tap "$OUT/$1.xml" "$2" 2>/dev/null) || { bad "  UI 找不到可点元素：$2（dump=$1）"; return 1; }
  adb shell input tap $xy >/dev/null 2>&1
  sleep 1
}
wait_for() { # $1=证据名 $2=文本 $3=轮数(每轮2秒)
  local i
  for i in $(seq 1 "${3:-10}"); do
    dump "$1"
    if has "$1" "$2"; then return 0; fi
    sleep 2
  done
  return 1
}
shot() { adb exec-out screencap -p > "$OUT/$1.png" 2>/dev/null || true; }
show_ctrl() { # $1=证据名 $2=期望出现的按钮文本（默认 暂停）：控制栏隐藏时点画面中心唤出
  # 控制栏 3s 自动收起会与 dump 产生时序竞态：单次判断可能恰好落在边界。
  # 最多 3 次「无则点中心 → dump」，间隔 >0.6s 避免被判双击。
  local tag="$1" want="${2:-暂停}" i=0
  dump "$tag"
  while [ "$i" -lt 3 ]; do
    has "$tag" "$want" && return 0
    i=$((i+1))
    adb shell input tap $(screen_center) >/dev/null 2>&1
    sleep 0.6
    dump "$tag"
  done
  return 0
}
ctrl_tap() { # $1=证据名 $2=按钮文本 $3=点后应出现的文本（可选）；最多重试 3 次
  local tag="$1" btn="$2" expect="${3:-}" i=0
  while [ "$i" -lt 3 ]; do
    i=$((i+1))
    show_ctrl "$tag" "$btn"
    if has "$tag" "$btn"; then
      tap "$tag" "$btn"
      dump "$tag"
      if [ -z "$expect" ] || has "$tag" "$expect"; then return 0; fi
    fi
    sleep 1
  done
  return 1
}
crash_clean() { # $1=证据名
  adb logcat -d -b crash -t 400 > "$OUT/$1.crash.txt" 2>/dev/null || true
  if grep -qiE "FATAL EXCEPTION|ANR in $PKG" "$OUT/$1.crash.txt"; then
    return 1
  fi
  return 0
}

if [ ! -f "$APK" ]; then echo "  [FAIL] APK 不存在：$APK"; exit 1; fi

# =====================================================================
echo "--- 阶段 1：全新安装 + 首页/空态 ---"
adb uninstall "$PKG" >/dev/null 2>&1 || true
adb install "$APK" > "$OUT/01_install.log" 2>&1
if grep -qi "Success" "$OUT/01_install.log"; then ok "全新安装成功（旧数据已清空）"; else
  bad "全新安装失败：$(tail -3 "$OUT/01_install.log" | tr '\n' ' ')"; echo "--- 结果：PASS=$PASS FAIL=$FAIL ---"; exit 1
fi
# 跳过系统首次沉浸全屏提示（「Viewing full screen」），否则语义树被系统弹窗遮住
adb shell settings put secure immersive_mode_confirmations confirmed >/dev/null 2>&1 || true
# 关闭系统动画：减少转场期间语义树抓到中间态导致的偶发假失败
adb shell settings put global window_animation_scale 0 >/dev/null 2>&1 || true
adb shell settings put global transition_animation_scale 0 >/dev/null 2>&1 || true
adb shell settings put global animator_duration_scale 0 >/dev/null 2>&1 || true
adb logcat -c 2>/dev/null || true
adb logcat -c -b crash 2>/dev/null || true
adb shell am start -n "$PKG/.IconBlue" >/dev/null 2>&1
sleep 6
dump ui_01_home
has ui_01_home "智能播放器" && ok "冷启动后首页渲染（标题语义存在）" || bad "首页未渲染（无标题语义）"
has ui_01_home "打开媒体" && ok "首页「打开媒体」卡片可见" || bad "首页缺少「打开媒体」卡片"
shot 01_home

tap ui_01_home "Tab 3 of 5"
if wait_for ui_02_vod_empty "还没有点播配置" 8; then ok "点播页空态文案正确（全新安装无配置）"; else bad "点播空态未出现或文案不符"; fi
shot 02_vod_empty

tap ui_02_vod_empty "Tab 4 of 5"
if wait_for ui_03_live_empty "还没有直播配置" 8; then ok "直播页空态文案正确（点播/直播分离）"; else bad "直播空态未出现或文案不符"; fi
shot 03_live_empty

tap ui_03_live_empty "Tab 5 of 5"
sleep 2; dump ui_04_settings; shot 04_settings
has ui_04_settings "设置" && ok "设置页可达" || bad "设置页未打开"
PKG_VER=$(adb shell dumpsys package "$PKG" 2>/dev/null | sed -n 's/.*versionName=\([^ ]*\).*/\1/p' | head -1 | tr -d '\r')
PKG_VC=$(adb shell dumpsys package "$PKG" 2>/dev/null | sed -n 's/.*versionCode=\([0-9]*\).*/\1/p' | head -1 | tr -d '\r')
if [ -n "$PKG_VER" ] && has ui_04_settings "v$PKG_VER" && has ui_04_settings "($PKG_VC)"; then
  ok "设置页版本号与安装包一致（v$PKG_VER ($PKG_VC)）"
else
  bad "设置页版本号与安装包不一致（安装包 v$PKG_VER ($PKG_VC)，见 ui_04_settings.xml）"
fi
crash_clean 01 && ok "阶段 1 无崩溃/ANR" || bad "阶段 1 有崩溃/ANR"

# =====================================================================
echo "--- 阶段 2：注入配置（点播 py 蜘蛛 + 直播 M3U）并验证加载 ---"
adb shell am force-stop "$PKG" >/dev/null 2>&1 || true
adb root >/dev/null 2>&1 || true
sleep 2
adb wait-for-device >/dev/null 2>&1 || true
ROOTED=0
if adb shell id 2>/dev/null | tr -d '\r' | grep -q "uid=0"; then
  ROOTED=1; ok "adb root 可用（可写入私有配置做注入）"
else
  bad "adb root 不可用，无法注入配置（阶段 2-4 跳过）"
fi

if [ "$ROOTED" = "1" ]; then
  python3 - "$HOST_IP" "$PORT" "$OUT" "$FIX" <<'PY'
import json, sys, time
host, port, out, fix = sys.argv[1:5]
cfg = open(fix + "/config.json", encoding="utf-8").read().replace("__HOST__", host)
live = open(fix + "/live.m3u", encoding="utf-8").read().replace("__HOST__", host)
now = int(time.time() * 1000)
vod_id = f"http://{host}:{port}/config.json"
live_id = f"http://{host}:{port}/live.m3u"
prefs = {
    "tvConfigs": [
        {"id": vod_id, "name": "本地测试源", "url": vod_id, "cache": cfg,
         "lastSiteKey": "localpy", "kind": "vod", "addedAt": now, "lastUsed": now + 1},
        {"id": live_id, "name": "本地直播", "url": live_id, "cache": live,
         "lastSiteKey": "", "kind": "live", "addedAt": now, "lastUsed": now + 1},
    ],
    "activeVodConfigId": vod_id,
    "activeLiveConfigId": live_id,
    "liveLayout": 0,
}
open(out + "/prefs.json", "w", encoding="utf-8").write(json.dumps(prefs, ensure_ascii=False))
print("prefs.json 生成：vod cache=%d 字节, live cache=%d 字节" % (len(cfg), len(live)))
PY
  DIR="/data/user/0/$PKG/app_flutter"
  adb push "$OUT/prefs.json" /data/local/tmp/smart_player_prefs.json >/dev/null 2>&1
  adb shell "mkdir -p $DIR && cat /data/local/tmp/smart_player_prefs.json > $DIR/smart_player_prefs.json"
  APPUID=$(adb shell stat -c %u "$DIR" 2>/dev/null | tr -d '\r')
  APPGID=$(adb shell stat -c %g "$DIR" 2>/dev/null | tr -d '\r')
  adb shell "chown $APPUID:$APPGID $DIR/smart_player_prefs.json; chmod 600 $DIR/smart_player_prefs.json; restorecon $DIR/smart_player_prefs.json 2>/dev/null || true"
  adb shell "ls -lZ $DIR/smart_player_prefs.json" > "$OUT/02_prefs_ls.txt" 2>&1 || true
  cat "$OUT/02_prefs_ls.txt"

  adb logcat -c 2>/dev/null || true
  adb shell am start -n "$PKG/.IconBlue" >/dev/null 2>&1
  sleep 6
  dump ui_05_home_injected

  tap ui_05_home_injected "Tab 3 of 5"
  if wait_for ui_06_vod_entry "本地测试源" 8; then
    ok "点播入口卡片显示注入的配置（配置持久化读取正常）"
  else
    bad "点播入口卡片未显示注入的配置"
  fi
  tap ui_06_vod_entry "本地测试源"
  if wait_for ui_06_vod_loaded "测试视频A" 25; then
    ok "点播列表加载出测试视频（远程 py 蜘蛛 + 本地 HTTP fixture 链路通）"
  else
    bad "点播列表未加载出测试视频"
    note "留证: $OUT/ui_06_vod_loaded.xml / 05_vod_loaded.png / 02_logcat_vod.txt"
  fi
  shot 05_vod_loaded
  adb logcat -d -t 1200 > "$OUT/02_logcat_vod.txt" 2>/dev/null || true
  grep -iE "python|chaquopy|pyInvoke|spider|PySpider|error|Error|Exception" "$OUT/02_logcat_vod.txt" | tail -30 > "$OUT/02_logcat_vod_err.txt" 2>/dev/null || true

  echo "--- 阶段 2b：分类切换 + 站点搜索 ---"
  dump ui_06_vod_before_cat
  tap ui_06_vod_before_cat "连续剧"
  cat_ok=0
  for i in $(seq 1 12); do
    sleep 2; dump ui_06b_cat_series
    if has ui_06b_cat_series "测试视频B" && ! has ui_06b_cat_series "测试视频A"; then cat_ok=1; break; fi
  done
  shot 06c_cat_series
  if [ "$cat_ok" = "1" ]; then ok "分类切换生效（连续剧分类仅显示测试视频B）"; else bad "分类切换未生效（见 ui_06b_cat_series.xml）"; fi
  tap ui_06b_cat_series "电影"
  movie_ok=0
  for i in $(seq 1 12); do
    sleep 2; dump ui_06c_cat_movie
    if has ui_06c_cat_movie "测试视频A" && ! has ui_06c_cat_movie "测试视频B"; then movie_ok=1; break; fi
  done
  if [ "$movie_ok" = "1" ]; then ok "分类切换生效（电影分类仅显示测试视频A）"; else bad "电影分类内容不符（见 ui_06c_cat_movie.xml）"; fi
  # 搜索：fixture 的 searchContent 返回「搜索-<关键词>」，可证明关键词透传到脚本
  dump ui_06d_search_page
  XY_EDIT=$(python3 dev-tools/ui_helper.py tapclass "$OUT/ui_06d_search_page.xml" EditText 2>/dev/null)
  XY_SUBMIT=$(python3 dev-tools/ui_helper.py rightbtn "$OUT/ui_06d_search_page.xml" 2>/dev/null)
  if [ -n "$XY_EDIT" ] && [ -n "$XY_SUBMIT" ]; then
    adb shell input tap $XY_EDIT >/dev/null 2>&1; sleep 1
    adb shell input text "test" >/dev/null 2>&1; sleep 1
    adb shell input tap $XY_SUBMIT >/dev/null 2>&1
    if wait_for ui_06e_search_result "搜索-test" 15; then
      ok "站点搜索生效（关键词 test 透传到脚本并展示结果）"
    else
      bad "站点搜索未返回关键词结果（见 ui_06e_search_result.xml）"
    fi
    shot 06d_search_result
  else
    bad "点播页未找到搜索输入框/提交按钮（edit=$XY_EDIT submit=$XY_SUBMIT）"
  fi
  crash_clean 02b && ok "分类/搜索过程无崩溃/ANR" || bad "分类/搜索过程有崩溃/ANR"

  # 搜索态下返回栈不确定，冷启动回首页再进直播（配置已落盘）
  adb shell am force-stop "$PKG" >/dev/null 2>&1 || true
  sleep 1
  adb shell am start -n "$PKG/.IconBlue" >/dev/null 2>&1
  sleep 5
  dump ui_06f_restart_home
  tap ui_06f_restart_home "Tab 4 of 5"
  if wait_for ui_07_live_entry "本地直播" 8; then
    ok "直播入口卡片显示注入的配置"
  else
    bad "直播入口卡片未显示注入的配置"
  fi
  tap ui_07_live_entry "本地直播"
  if wait_for ui_07_live_loaded "测试频道一" 12; then
    ok "直播频道列表加载出测试频道（本地 M3U 链路通）"
  else
    bad "直播频道列表未加载出测试频道"
  fi
  shot 06_live_loaded

  # EPG 端到端：fixture 的 url-tvg 指向动态 XMLTV（+08:00 冒号时区 + 省略 stop），
  # 注入 liveLayout=0（带底部「正在播出/接下来」条带的布局）验证拉取 → 解析 → UI 全链路。
  if wait_for ui_07_live_epg "节目单 2 频道" 12; then
    ok "EPG 拉取与解析成功（节目单 2 频道）"
  else
    bad "EPG 未加载或解析为空（见 ui_07_live_epg.xml）"
  fi
  if has ui_07_live_epg "EPG自测·当前·冒号时区" && has ui_07_live_epg "EPG自测·下一·省略stop"; then
    ok "EPG 当前/下一节目正确（+08:00 冒号时区与省略 stop 生效）"
  else
    bad "EPG 当前/下一节目显示错误（见 ui_07_live_epg.xml）"
  fi
  CONTAINER_TZ=$(adb shell date +%z 2>/dev/null | tr -d '\r')
  EPG_TIME_OK=$(python3 - "$OUT/ui_07_live_epg.xml" "$CONTAINER_TZ" <<'PY'
import datetime, re, sys, xml.etree.ElementTree as ET
root = ET.parse(sys.argv[1]).getroot()
texts = []
for _n in root.iter('node'):
    for _a in ('text', 'content-desc'):
        _v = (_n.get(_a) or '').strip()
        if _v: texts.append(_v)
m = None
for i, t in enumerate(texts):
    if 'EPG自测·当前·冒号时区' in t:
        for cand in texts[i+1:i+6]:
            m = re.match(r'^(\d{2}:\d{2})\s*-\s*(\d{2}:\d{2})$', cand.strip())
            if m: break
    if m: break
if not m:
    print('0'); raise SystemExit
tz_raw = sys.argv[2] if len(sys.argv) > 2 else '+0000'
mt = re.match(r'^([+-])(\d{2})(\d{2})$', tz_raw)
if not mt:
    print('0'); raise SystemExit
off = (int(mt.group(2)) * 60 + int(mt.group(3))) * (1 if mt.group(1) == '+' else -1)
tz = datetime.timezone(datetime.timedelta(minutes=off))
now = datetime.datetime.now(datetime.timezone.utc).astimezone(tz)
want_s = (now - datetime.timedelta(minutes=20)).strftime('%H:%M')
want_e = (now + datetime.timedelta(minutes=10)).strftime('%H:%M')
def mins(s):
    h, mi = map(int, s.split(':'))
    return h * 60 + mi
print('1' if abs(mins(m.group(1)) - mins(want_s)) <= 1 and abs(mins(m.group(2)) - mins(want_e)) <= 1 else '0')
PY
)
  if [ "$EPG_TIME_OK" = "1" ]; then
    ok "EPG 时间窗与设备本地时区一致（+08:00 未偏 8 小时，省略 stop 正确收尾）"
  else
    bad "EPG 时间窗与设备本地时区不符（容器时区 $CONTAINER_TZ，见 ui_07_live_epg.xml）"
  fi
  crash_clean 02 && ok "阶段 2 无崩溃/ANR" || bad "阶段 2 有崩溃/ANR"

  echo "--- 阶段 3：点播起播 ---"
  # 回入口页 → 点播 → 点视频卡片（直接进播放页）
  adb shell input keyevent 4 >/dev/null 2>&1; sleep 2
  dump ui_08_back_main
  tap ui_08_back_main "Tab 3 of 5"
  if wait_for ui_08_vod_entry "本地测试源" 8; then
    tap ui_08_vod_entry "本地测试源"
  fi
  if wait_for ui_08_vod_list "测试视频A" 25; then
    HITS0=0
    if [ -n "$HTTP_LOG" ] && [ -f "$HTTP_LOG" ]; then HITS0=$(grep -c 'GET /test.mp4' "$HTTP_LOG" || true); fi
    tap ui_08_vod_list "测试视频A"
    sleep 8
    dump ui_08_player
    shot 07_player
    # 硬判定：播放进度必须真的在走——间隔 3 秒两次采样都非 00:00 且递增；
    # 仅「暂停按钮存在」或「有一个静态时间」都不算起播（v1 假阳性教训）。
    # 片源为 60 秒，避免 10 秒片在慢速 dump 下已播完停在 00:10 的边界误判。
    PROGRESS=""; PROGRESS2=""
    for i in $(seq 1 12); do
      # 控制栏起播 3s 后自动收起（主流体验），读进度前先唤出（已显示则不点）
      show_ctrl ui_08_player "暂停"
      T1=$(time_first ui_08_player)
      if [ -n "$T1" ]; then
        sleep 2
        show_ctrl ui_08_player "暂停"
        T2=$(time_first ui_08_player)
        if [ -n "$T2" ] && [ "$T1" != "$T2" ]; then
          PROGRESS="$T1"; PROGRESS2="$T2"; break
        fi
      fi
      sleep 2
    done
    shot 07b_player_progress
    if [ -n "$PROGRESS" ]; then
      ok "点播起播成功（播放进度在走：$PROGRESS → $PROGRESS2）"
    else
      bad "点播未真正起播（进度未前进或停在 00:00；见 07b_player_progress.png / 03_logcat_play_full.txt）"
    fi
    adb logcat -d -t 1500 > "$OUT/03_logcat_play_full.txt" 2>/dev/null || true
    if grep -qE "Playback error|ExoPlayerImplInternal: Playback error|UnknownHostException|Cleartext.*not permitted" "$OUT/03_logcat_play_full.txt"; then
      # 后端首开失败但自动回退成功（进度在走且无「播放失败」）算已恢复，单独留证不算失败
      if [ -n "$PROGRESS" ] && ! has ui_08_player "播放失败"; then
        ERR_LINE=$(grep -m1 -E "Playback error|UnknownHostException|Cleartext.*not permitted" "$OUT/03_logcat_play_full.txt" | tr -s ' ' | cut -c1-110)
        note "日志出现过播放错误但已自动回退恢复（进度在走）：$ERR_LINE"
      else
        bad "播放器日志出现 Playback error 且未恢复（见 03_logcat_play_full.txt）"
      fi
    else
      ok "播放器日志无 Playback error"
    fi
    if [ -n "$HTTP_LOG" ] && [ -f "$HTTP_LOG" ]; then
      HITS1=$(grep -c 'GET /test.mp4' "$HTTP_LOG" || true)
      if [ "${HITS1:-0}" -gt "${HITS0:-0}" ]; then
        ok "本地媒体服务器收到 test.mp4 请求（真实取流）"
      else
        bad "本地媒体服务器未收到 test.mp4 请求（未真实取流）"
      fi
    else
      note "未提供 HTTP_LOG，跳过取流请求计数"
    fi
    has ui_08_player "播放失败" && bad "播放页显示「播放失败」" || ok "播放页无「播放失败」提示"
    adb shell dumpsys audio > "$OUT/03_audio_play.txt" 2>/dev/null || true
    adb shell dumpsys media_session > "$OUT/03_media_session_play.txt" 2>/dev/null || true
    adb shell dumpsys power > "$OUT/03_power_play.txt" 2>/dev/null || true
    sleep 2
    shot 07c_player_after2s
    crash_clean 03 && ok "起播过程无崩溃/ANR" || bad "起播过程有崩溃/ANR"

    echo "--- 阶段 3b：暂停/继续 + 收藏 ---"
    if ctrl_tap ui_08_p_ctrl "暂停" "播放"; then
      TP1=$(time_first ui_08_p_ctrl)
      sleep 3
      dump ui_08_p_paused2
      TP2=$(time_first ui_08_p_paused2)
      if has ui_08_p_ctrl "播放" && [ -n "$TP1" ] && [ -n "$TP2" ] && [ "$TP1" = "$TP2" ]; then
        ok "暂停生效（按钮切为「播放」且进度冻结 $TP1 = $TP2）"
      else
        bad "暂停未生效（按钮/进度 $TP1 → $TP2，见 ui_08_p_ctrl.xml / ui_08_p_paused2.xml）"
      fi
      # 暂停态控制栏不会按 3 秒计时自动隐藏，在此验证收藏可稳定点击
      tap ui_08_p_paused2 "收藏"
      sleep 1
      dump ui_08_faved
      shot 07d_faved
      if has ui_08_faved "取消收藏"; then
        ok "播放页收藏生效（按钮变为「取消收藏」）"
      else
        bad "播放页收藏未生效（见 ui_08_faved.xml）"
      fi
      # 倍速（暂停态控制栏常驻，避免自动隐藏干扰）
      tap ui_08_faved "1.0x"
      sleep 1
      dump ui_08_speed_sheet
      if has ui_08_speed_sheet "播放速度" && has ui_08_speed_sheet "1.5x"; then
        tap ui_08_speed_sheet "1.5x"
        sleep 1
        dump ui_08_speed_15
        if has ui_08_speed_15 "1.5x" && ! has ui_08_speed_15 "播放速度"; then
          ok "倍速切换生效（1.0x → 1.5x，面板自动收起）"
        else
          bad "倍速未切到 1.5x（见 ui_08_speed_15.xml）"
        fi
        tap ui_08_speed_15 "1.5x"
        sleep 1
        dump ui_08_speed_sheet2
        if has ui_08_speed_sheet2 "播放速度"; then
          tap ui_08_speed_sheet2 "1.0x"
          sleep 1
          dump ui_08_speed_reset
          if has ui_08_speed_reset "1.0x" && ! has ui_08_speed_reset "播放速度"; then
            ok "倍速恢复 1.0x"
          else
            bad "倍速恢复 1.0x 失败（见 ui_08_speed_reset.xml）"
          fi
        else
          bad "再次打开倍速面板失败（见 ui_08_speed_sheet2.xml）"
        fi
      else
        bad "倍速面板未打开或缺少档位（见 ui_08_speed_sheet.xml）"
      fi
      # 继续播放：控制栏播放中会自动隐藏，改用帧间像素差证明画面真的在动
      tap ui_08_speed_reset "播放"
      sleep 2
      shot 08c_resume_a
      sleep 3
      shot 08c_resume_b
      RDIFF=$(python3 dev-tools/img_diff.py "$OUT/08c_resume_a.png" "$OUT/08c_resume_b.png" 2>/dev/null | tr -d '\r')
      if [ -n "$RDIFF" ] && awk -v d="$RDIFF" 'BEGIN{exit !(d>1.0)}'; then
        ok "继续播放生效（暂停后点击播放，画面帧间像素差 $RDIFF > 1.0）"
      else
        bad "继续播放未生效（画面帧间像素差 ${RDIFF:-NA}，见 08c_resume_a/b.png）"
      fi
    else
      bad "暂停按钮点击未生效（见 ui_08_p_ctrl.xml）"
    fi
    crash_clean 03b && ok "暂停/继续/收藏过程无崩溃/ANR" || bad "暂停/继续/收藏过程有崩溃/ANR"

    echo "--- 阶段 4：切后台 / 回前台 / 旋转 / 直播起播 ---"
    adb shell input keyevent 3 >/dev/null 2>&1   # HOME
    sleep 4
    adb shell dumpsys audio > "$OUT/04_audio_bg.txt" 2>/dev/null || true
    adb shell dumpsys media_session > "$OUT/04_media_session_bg.txt" 2>/dev/null || true
    adb shell dumpsys power > "$OUT/04_power_bg.txt" 2>/dev/null || true
    PID=$(adb shell pidof "$PKG" 2>/dev/null | tr -d '\r')
    echo "  后台 pid=$PID"
    if [ -n "$PID" ] && grep -A6 -i "Wake Locks" "$OUT/04_power_bg.txt" 2>/dev/null | grep -qE "pid=$PID|pid: $PID"; then
      bad "切后台后仍持有本包唤醒锁（耗电；见 04_power_bg.txt）"
    else
      ok "切后台后无本包唤醒锁残留"
    fi
    # 后台音频判定（用 dumpsys audio 的播放配置状态，media_session 在本 App 恒空，不能作证据）
    if [ -n "${APPUID:-}" ] && grep -iE "u/pid:?${APPUID}/|uid/?pid[ :=]+${APPUID}/|uid=${APPUID}\b|\(${APPUID}\)" "$OUT/04_audio_bg.txt" 2>/dev/null | grep -qiE "state[:=](started|3)|started"; then
      bad "切后台后本包音频仍处于 started（疑似后台外放；见 04_audio_bg.txt）"
    else
      ok "切后台后本包无 started 音频（无后台外放）"
    fi
    grep -iE "${APPUID:-__none__}|${PKG}" "$OUT/04_audio_bg.txt" 2>/dev/null | head -6 | sed 's/^/    /' || true

    adb shell am start -n "$PKG/.IconBlue" >/dev/null 2>&1
    sleep 5
    adb shell dumpsys activity activities > "$OUT/04_activities_fg.txt" 2>/dev/null || true
    if grep -iE "mResumedActivity|topResumedActivity" "$OUT/04_activities_fg.txt" | grep -qi "$PKG"; then
      ok "回前台成功（前台 Activity 为本包）"
    else
      bad "回前台失败（前台 Activity 不是本包）"
    fi
    shot 08_foreground_again
    adb shell dumpsys audio > "$OUT/04_audio_fg.txt" 2>/dev/null || true
    # 控制栏 3 秒自动隐藏 + uiautomator dump 较慢，改用帧间像素差证明视频仍在动，
    # 配合音频状态 started 证明回前台确实自动续播（而非停在暂停帧）。
    shot 08b_fg_a
    sleep 3
    shot 08b_fg_b
    FDIFF=$(python3 dev-tools/img_diff.py "$OUT/08b_fg_a.png" "$OUT/08b_fg_b.png" 2>/dev/null | tr -d '\r')
    FG_AUDIO=0
    if [ -n "${APPUID:-}" ] && grep -iE "u/pid:?${APPUID}/|uid/?pid[ :=]+${APPUID}/|uid=${APPUID}\b|\(${APPUID}\)" "$OUT/04_audio_fg.txt" 2>/dev/null | grep -qiE "state[:=](started|3)|started"; then
      FG_AUDIO=1
    fi
    if [ -n "$FDIFF" ] && awk -v d="$FDIFF" 'BEGIN{exit !(d>1.0)}' && [ "$FG_AUDIO" = "1" ]; then
      ok "回前台后自动恢复播放（画面帧间像素差 $FDIFF > 1.0，音频 started）"
    else
      bad "回前台后未恢复播放（像素差 ${FDIFF:-NA}，音频 started=$FG_AUDIO，见 08b_fg_*.png / 04_audio_fg.txt）"
    fi

    # 旋转到横屏再回竖屏
    adb shell settings put system accelerometer_rotation 0 >/dev/null 2>&1 || true
    adb shell settings put system user_rotation 1 >/dev/null 2>&1 || true
    sleep 4
    shot 09_landscape
    dump ui_09_landscape
    adb shell settings put system user_rotation 0 >/dev/null 2>&1 || true
    sleep 3
    crash_clean 04 && ok "旋转/回前台过程无崩溃/ANR" || bad "旋转/回前台过程有崩溃/ANR"
    # 回入口页并做直播起播
    adb shell input keyevent 4 >/dev/null 2>&1 || true
    sleep 1
    adb shell input keyevent 4 >/dev/null 2>&1 || true
    sleep 2
    adb shell am start -n "$PKG/.IconBlue" >/dev/null 2>&1; sleep 3
    dump ui_09b_main
    tap ui_09b_main "Tab 4 of 5"
    if wait_for ui_09c_live_entry "本地直播" 8; then
      tap ui_09c_live_entry "本地直播"
      if wait_for ui_09d_live_list "测试频道一" 12; then
        LIVE_HITS0=0
        if [ -n "$HTTP_LOG" ] && [ -f "$HTTP_LOG" ]; then LIVE_HITS0=$(grep -c 'GET /test.mp4' "$HTTP_LOG" || true); fi
        adb logcat -c 2>/dev/null || true
        tap ui_09d_live_list "测试频道一"
        sleep 9
        dump ui_09e_live_player
        # 首次进入沉浸全屏可能弹出系统「Viewing full screen」提示遮挡语义树，先点掉再取
        if has ui_09e_live_player "GOT IT"; then
          tap ui_09e_live_player "GOT IT"
          sleep 2
          dump ui_09e_live_player
        fi
        # 控制栏起播 3s 后自动收起：未识别到直播控制时点画面中心唤出再取
        if ! has ui_09e_live_player "直播中" && ! has ui_09e_live_player "选台" && ! has ui_09e_live_player "暂停" && ! has ui_09e_live_player "播放"; then
          adb shell input tap $(screen_center) >/dev/null 2>&1
          sleep 0.8
          dump ui_09e_live_player
        fi
        shot 07c_live_player
        adb logcat -d -t 800 > "$OUT/04c_logcat_live.txt" 2>/dev/null || true
        if has ui_09e_live_player "播放失败"; then
          bad "直播起播显示「播放失败」"
        elif has ui_09e_live_player "直播中" || has ui_09e_live_player "选台" || has ui_09e_live_player "暂停" || has ui_09e_live_player "播放"; then
          ok "直播起播成功（进入直播播放控制）"
        else
          bad "直播播放页未识别到播放控制（见 07c_live_player.png / ui_09e_live_player.xml）"
        fi
        if [ -n "$HTTP_LOG" ] && [ -f "$HTTP_LOG" ]; then
          LIVE_HITS1=$(grep -c 'GET /test.mp4' "$HTTP_LOG" || true)
          if [ "${LIVE_HITS1:-0}" -gt "${LIVE_HITS0:-0}" ]; then
            ok "直播真实取流（HTTP 命中 /test.mp4 递增）"
          else
            bad "直播未真实取流（HTTP 未收到 /test.mp4）"
          fi
        else
          note "未提供 HTTP_LOG，跳过直播取流请求计数"
        fi
        if grep -qE "Playback error|UnknownHostException|Cleartext.*not permitted" "$OUT/04c_logcat_live.txt"; then
          bad "直播日志出现播放错误（见 04c_logcat_live.txt）"
        else
          ok "直播日志无播放错误"
        fi
        crash_clean 04b && ok "直播起播无崩溃/ANR" || bad "直播起播有崩溃/ANR"
        # 直播换台：下一台 → 测试频道二；再下一台回绕 → 测试频道一
        # 控制栏 3 秒自动隐藏，故先 dump 看按钮，不在则点视频区唤出后再取
        live_btn_tap() { # $1=按钮文本 $2=证据名
          local btn="$1" tag="$2" xy
          # 点视频区翻转控制栏：隐藏→显示；显式显示→隐藏
          adb shell input tap $(screen_center) >/dev/null 2>&1
          sleep 0.6
          dump "$tag"
          if ! has "$tag" "$btn"; then
            # 刚才是显示态被我们收起 → 再点一次唤出，尽快 dump + 点按钮（<3s 自动隐藏）
            adb shell input tap $(screen_center) >/dev/null 2>&1
            sleep 0.5
            dump "$tag"
          fi
          xy=$(python3 dev-tools/ui_helper.py tap "$OUT/$tag.xml" "$btn" 2>/dev/null) || return 1
          adb shell input tap $xy >/dev/null 2>&1
          return 0
        }
        H2_0=0; H1_LIVE_0=0
        if [ -n "$HTTP_LOG" ] && [ -f "$HTTP_LOG" ]; then
          H2_0=$(grep -c 'GET /test2.mp4' "$HTTP_LOG" || true)
          H1_LIVE_0=$(grep -c 'GET /test.mp4' "$HTTP_LOG" || true)
        fi
        if live_btn_tap "1/2" ui_09f_live_ctrl; then
          sleep 2
          dump ui_09f_live_ch2
          if ! has ui_09f_live_ch2 "测试频道二"; then
            adb shell input tap $(screen_center) >/dev/null 2>&1; sleep 1; dump ui_09f_live_ch2
          fi
          shot 07d_live_ch2
          if has ui_09f_live_ch2 "测试频道二"; then
            ok "直播换台成功（下一台 → 测试频道二）"
          else
            bad "直播换台后未显示频道二（见 ui_09f_live_ch2.xml）"
          fi
          if [ -n "$HTTP_LOG" ] && [ -f "$HTTP_LOG" ]; then
            H2_1=$(grep -c 'GET /test2.mp4' "$HTTP_LOG" || true)
            if [ "${H2_1:-0}" -gt "${H2_0:-0}" ]; then
              ok "换台后真实取流 /test2.mp4（HTTP 命中递增）"
            else
              bad "换台未取流 /test2.mp4（HTTP 未收到请求）"
            fi
          fi
        else
          bad "直播控制栏未找到「1/2」（下一台）按钮"
        fi
        # 再下一台回绕到频道一
        if live_btn_tap "2/2" ui_09g_live_ctrl; then
          sleep 2
          dump ui_09h_live_back_ch1
          if ! has ui_09h_live_back_ch1 "测试频道一"; then
            adb shell input tap $(screen_center) >/dev/null 2>&1; sleep 1; dump ui_09h_live_back_ch1
          fi
          if has ui_09h_live_back_ch1 "测试频道一"; then
            ok "直播换台回绕成功（回到测试频道一）"
          else
            bad "直播换台回绕失败（见 ui_09h_live_back_ch1.xml）"
          fi
          if [ -n "$HTTP_LOG" ] && [ -f "$HTTP_LOG" ]; then
            H1_LIVE_1=$(grep -c 'GET /test.mp4' "$HTTP_LOG" || true)
            if [ "${H1_LIVE_1:-0}" -gt "${H1_LIVE_0:-0}" ]; then
              ok "换台回绕后真实取流 /test.mp4（HTTP 命中递增）"
            else
              bad "换台回绕未取流 /test.mp4（HTTP 未收到请求）"
            fi
          fi
        else
          bad "直播控制栏未找到「2/2」（下一台）按钮"
        fi
        # 选台浮层：打开 → 返回键只关浮层、不退播放页
        if live_btn_tap "选台" ui_10_live_sheet; then
          sleep 1
          dump ui_10_live_sheet
          if has ui_10_live_sheet "选台" && has ui_10_live_sheet "测试频道二" && has ui_10_live_sheet "最近观看"; then
            ok "选台浮层打开（含分组栏与频道列表）"
            shot 07e_live_sheet
            adb shell input keyevent 4 >/dev/null 2>&1; sleep 1
            dump ui_10_live_sheet_closed
            # 返回后仍在全屏直播播放页：全屏+控制栏隐藏时语义树只剩播放器根视图，
            # 用「浮层标记消失 + 不是直播列表/首页 + 仍在本 App」判定未误退页。
            # 浮层专有标记是「最近观看 / 全部 / 频道网格」；不能拿频道名当判据——
            # 控制栏本身也显示当前频道名（720 宽时恰为频道一，小屏换台后可能是频道二，会误伤）。
            if ! has ui_10_live_sheet_closed "最近观看" && ! has ui_10_live_sheet_closed "全部" \
              && ! has ui_10_live_sheet_closed "Tab 1 of 2" && ! has ui_10_live_sheet_closed "Tab 1 of 5" \
              && grep -q 'package="com.workbuddy.smart_player"' "$OUT/ui_10_live_sheet_closed.xml"; then
              ok "返回键先关闭选台浮层（仍停留在直播播放页）"
            else
              bad "返回键未关闭浮层或误退出播放页（见 ui_10_live_sheet_closed.xml）"
            fi
          else
            bad "选台浮层未显示分组栏/频道列表（见 ui_10_live_sheet.xml）"
          fi
        else
          bad "直播控制栏未找到「选台」按钮"
        fi
        crash_clean 04c && ok "直播换台无崩溃/ANR" || bad "直播换台有崩溃/ANR"
        adb shell input keyevent 3 >/dev/null 2>&1; sleep 3
        adb shell dumpsys audio > "$OUT/04b_audio_livebg.txt" 2>/dev/null || true
        adb shell dumpsys media_session > "$OUT/04b_media_session_livebg.txt" 2>/dev/null || true
      else
        bad "直播列表二次进入失败"
      fi
    else
      bad "直播入口卡片二次进入失败"
    fi
    adb shell am force-stop "$PKG" >/dev/null 2>&1 || true
  else
    bad "跳过起播：点播列表未加载"
  fi

  echo "--- 阶段 5：杀进程重启后配置/列表仍在 ---"
  sleep 1
  adb shell am start -n "$PKG/.IconBlue" >/dev/null 2>&1
  sleep 6
  dump ui_10_restart_home
  tap ui_10_restart_home "Tab 3 of 5"
  if wait_for ui_11_restart_vod_entry "本地测试源" 8; then
    tap ui_11_restart_vod_entry "本地测试源"
    if wait_for ui_11_restart_vod "测试视频A" 25; then
      ok "杀进程重启后点播配置仍生效、列表仍可加载"
    else
      bad "杀进程重启后点播列表丢失"
    fi
  else
    bad "杀进程重启后点播入口卡片丢失"
  fi
  # 返回入口页 → 直播
  adb shell input keyevent 4 >/dev/null 2>&1; sleep 2
  dump ui_11b_restart_main
  tap ui_11b_restart_main "Tab 4 of 5"
  if wait_for ui_12_restart_live_entry "本地直播" 8; then
    tap ui_12_restart_live_entry "本地直播"
    if wait_for ui_12_restart_live "测试频道一" 12; then
      ok "杀进程重启后直播频道列表仍在"
    else
      bad "杀进程重启后直播频道列表丢失"
    fi
  else
    bad "杀进程重启后直播入口卡片丢失"
  fi
  shot 10_restart_live
  crash_clean 05 && ok "重启后流程无崩溃/ANR" || bad "重启后流程有崩溃/ANR"

  echo "--- 阶段 6：继续观看（点播进度与续播）---"
  adb shell input keyevent 4 >/dev/null 2>&1; sleep 2
  dump ui_13_main
  tap ui_13_main "Tab 3 of 5"
  if wait_for ui_13_vod_entry "本地测试源" 8; then
    tap ui_13_vod_entry "本地测试源"
    if wait_for ui_13_vod_list "测试视频B" 25; then
      adb logcat -c 2>/dev/null || true
      tap ui_13_vod_list "测试视频B"
      sleep 7
      show_ctrl ui_13_vod_playing "暂停"
      shot 11_vod_playing
      adb logcat -d -t 1500 > "$OUT/07_logcat_stage6.txt" 2>/dev/null || true
      PV1=$(time_first ui_13_vod_playing)
      sleep 2
      show_ctrl ui_13_vod_playing2 "暂停"
      PV2=$(time_first ui_13_vod_playing2)
      if [ -n "$PV1" ] && [ -n "$PV2" ] && [ "$PV1" != "$PV2" ]; then
        ok "继续观看前置：点播再次起播（进度 $PV1 → $PV2）"
      else
        bad "继续观看前置：点播未起播（进度 $PV1 → $PV2）"
      fi
      # 退出播放器（触发进度落盘），再退一层回主界面
      adb shell input keyevent 4 >/dev/null 2>&1; sleep 2
      adb shell input keyevent 4 >/dev/null 2>&1; sleep 3
      dump ui_13_after_exit
      tap ui_13_after_exit "Tab 1 of 5"
      sleep 3
      dump ui_13_home
      shot 12_home_continue
      if has ui_13_home "继续观看" && has ui_13_home "测试视频B"; then
        ok "播放退出后首页出现「继续观看 · 测试视频B」"
      else
        bad "首页未出现点播继续观看卡片（见 ui_13_home.xml）"
      fi
      tap ui_13_home "测试视频B"
      sleep 5
      show_ctrl ui_13_resume "暂停"
      shot 13_resume
      if has ui_13_resume "播放失败"; then
        bad "继续观看续播显示「播放失败」"
      else
        TR1=$(time_first ui_13_resume)
        sleep 2
        show_ctrl ui_13_resume2 "暂停"
        TR2=$(time_first ui_13_resume2)
        if [ -n "$TR1" ] && [ -n "$TR2" ] && [ "$TR1" != "$TR2" ]; then
          ok "从继续观看续播成功（进度 $TR1 → $TR2）"
        else
          bad "从继续观看进入后未正常续播（进度 $TR1 → $TR2，见 ui_13_resume*.xml）"
        fi
      fi
      crash_clean 06 && ok "继续观看流程无崩溃/ANR" || bad "继续观看流程有崩溃/ANR"
    else
      bad "阶段 6 点播列表未加载"
    fi
  else
    bad "阶段 6 点播入口卡片丢失"
  fi

  echo "--- 阶段 7：覆盖安装后配置/历史不丢 ---"
  adb shell am force-stop "$PKG" >/dev/null 2>&1 || true
  sleep 1
  adb install -r "$APK" > "$OUT/07_install_r.log" 2>&1
  if grep -qi "Success" "$OUT/07_install_r.log"; then
    ok "覆盖安装成功（install -r）"
  else
    bad "覆盖安装失败：$(tail -2 "$OUT/07_install_r.log" | tr '\n' ' ')"
  fi
  adb shell am start -n "$PKG/.IconBlue" >/dev/null 2>&1
  sleep 6
  dump ui_14_after_upgrade_home
  if has ui_14_after_upgrade_home "继续观看" && has ui_14_after_upgrade_home "测试视频B"; then
    ok "覆盖安装后继续观看记录保留"
  else
    bad "覆盖安装后继续观看记录丢失（见 ui_14_after_upgrade_home.xml）"
  fi
  tap ui_14_after_upgrade_home "Tab 3 of 5"
  if wait_for ui_14_vod_entry "本地测试源" 8; then
    ok "覆盖安装后点播配置仍在"
  else
    bad "覆盖安装后点播配置丢失"
  fi
  tap ui_14_vod_entry "本地测试源"
  if wait_for ui_14_vod_list "测试视频A" 25; then
    ok "覆盖安装后点播列表仍可加载"
  else
    bad "覆盖安装后点播列表加载失败"
  fi
  adb shell input keyevent 4 >/dev/null 2>&1; sleep 2
  dump ui_14_main2
  tap ui_14_main2 "Tab 4 of 5"
  if wait_for ui_14_live_entry "本地直播" 8; then
    ok "覆盖安装后直播配置仍在"
  else
    bad "覆盖安装后直播配置丢失"
  fi
  tap ui_14_live_entry "本地直播"
  if wait_for ui_14_live_list "测试频道一" 12; then
    ok "覆盖安装后直播频道列表仍可加载"
  else
    bad "覆盖安装后直播列表加载失败"
  fi
  crash_clean 07 && ok "覆盖安装流程无崩溃/ANR" || bad "覆盖安装流程有崩溃/ANR"

  echo "--- 阶段 8：历史与收藏页（重启+升级后仍保留） ---"
  adb shell input keyevent 4 >/dev/null 2>&1; sleep 2
  dump ui_15_main
  tap ui_15_main "Tab 5 of 5"
  sleep 2
  for i in 1 2 3 4; do
    dump ui_15_settings
    if has ui_15_settings "观看历史与收藏"; then break; fi
    swipe_up
    sleep 1
  done
  dump ui_15_settings
  if has ui_15_settings "观看历史与收藏"; then
    tap ui_15_settings "观看历史与收藏"
    if wait_for ui_15_history "历史与收藏" 8; then
      dump ui_15_history
      shot 14_history
      if has ui_15_history "测试视频B"; then
        ok "观看历史页保留播放记录（含测试视频B）"
      else
        bad "观看历史页未保留测试视频B（见 ui_15_history.xml）"
      fi
      tap ui_15_history "我的收藏"
      sleep 2
      dump ui_15_fav
      shot 15_favorites
      if has ui_15_fav "测试视频A"; then
        ok "我的收藏页保留收藏条目（测试视频A，跨重启+覆盖安装）"
      else
        bad "我的收藏页缺少测试视频A（见 ui_15_fav.xml）"
      fi
      crash_clean 08 && ok "历史与收藏页无崩溃/ANR" || bad "历史与收藏页有崩溃/ANR"
    else
      bad "历史与收藏页未打开"
    fi
  else
    bad "设置页缺少「观看历史与收藏」入口"
  fi

  echo "--- 阶段 9：坏源失败提示 + 恢复后重试 ---"
  adb shell am force-stop "$PKG" >/dev/null 2>&1 || true
  sleep 1
  adb shell am start -n "$PKG/.IconBlue" >/dev/null 2>&1
  sleep 6
  dump ui_16_main
  tap ui_16_main "Tab 3 of 5"
  if wait_for ui_16_vod_entry "本地测试源" 8; then
    tap ui_16_vod_entry "本地测试源"
    if wait_for ui_16_vod_list "测试视频A" 25; then
      # 列表加载正常后停掉本地测试源，制造「连接失败」坏源
      SRV_PIDS=$(pgrep -f "serve.py" 2>/dev/null | tr '\n' ' ' || true)
      if [ -n "${SRV_PIDS// /}" ]; then
        kill $SRV_PIDS 2>/dev/null || true
        sleep 1
        SRV_LEFT=$(pgrep -f "serve.py" 2>/dev/null | tr '\n' ' ' || true)
        if [ -n "${SRV_LEFT// /}" ]; then
          kill -9 $SRV_LEFT 2>/dev/null || true
          sleep 1
          ok "已停止本地测试源（强制，制造连接失败）"
        else
          ok "已停止本地测试源（制造连接失败）"
        fi
      else
        bad "未找到本地测试源进程，无法制造失败"
      fi
      tap ui_16_vod_list "测试视频A"
      ERR_OK=0
      for i in $(seq 1 35); do
        dump ui_16_error
        if has ui_16_error "播放失败" && has ui_16_error "重试"; then ERR_OK=1; break; fi
        sleep 2
      done
      shot 16_play_error
      if [ "$ERR_OK" = "1" ]; then
        ok "坏源下显示「播放失败」+「重试」（未静默卡死）"
        if has ui_16_error "正在起播"; then
          bad "失败页仍显示「正在起播」（状态未收敛）"
        else
          ok "失败态已收敛（不再显示「正在起播」）"
        fi
      else
        bad "坏源下未出现「播放失败/重试」（见 ui_16_error.xml）"
      fi
      crash_clean 09b && ok "播放失败过程无崩溃/ANR" || bad "播放失败过程有崩溃/ANR"
      # 恢复测试源，点「重试」应重新起播
      nohup python3 dev-tools/arm64-ci/fixture/serve.py "$FIX" "$PORT" >> "${HTTP_LOG:-/tmp/http.log}" 2>&1 &
      REACH=0
      for i in $(seq 1 10); do
        if curl -s -o /dev/null --max-time 2 "http://127.0.0.1:$PORT/config.json"; then REACH=1; break; fi
        sleep 1
      done
      if [ "$REACH" = "1" ]; then ok "本地测试源已恢复"; else bad "本地测试源未能重启（curl 不可达）"; fi
      RH0=0
      if [ -n "$HTTP_LOG" ] && [ -f "$HTTP_LOG" ]; then RH0=$(grep -c 'GET /test.mp4' "$HTTP_LOG" || true); fi
      if has ui_16_error "重试"; then
        tap ui_16_error "重试"
        sleep 5
        dump ui_16_retry
        shot 16_retry_a
        sleep 3
        shot 16_retry_b
        RTR_DIFF=$(python3 dev-tools/img_diff.py "$OUT/16_retry_a.png" "$OUT/16_retry_b.png" 2>/dev/null | tr -d '\r')
        RH1=0
        if [ -n "$HTTP_LOG" ] && [ -f "$HTTP_LOG" ]; then RH1=$(grep -c 'GET /test.mp4' "$HTTP_LOG" || true); fi
        if ! has ui_16_retry "播放失败" && [ -n "$RTR_DIFF" ] && awk -v d="$RTR_DIFF" 'BEGIN{exit !(d>1.0)}' \
          && [ "${RH1:-0}" -gt "${RH0:-0}" ]; then
          ok "点「重试」恢复播放（帧间像素差 $RTR_DIFF，/test.mp4 取流 $RH0→$RH1）"
        else
          bad "点「重试」未恢复播放（像素差 ${RTR_DIFF:-NA}，取流 ${RH0}→${RH1}，见 ui_16_retry.xml / 16_retry_*.png）"
        fi
        sleep 1
        dump ui_16_retry2
        if has ui_16_retry2 "播放失败"; then
          bad "重试后又出现「播放失败」（未稳定恢复）"
        else
          ok "重试后播放页稳定（无「播放失败」）"
        fi
      else
        bad "失败页未找到「重试」按钮"
      fi
      crash_clean 09 && ok "重试恢复过程无崩溃/ANR" || bad "重试恢复过程有崩溃/ANR"
    else
      bad "阶段 9 点播列表未加载"
    fi
  else
    bad "阶段 9 点播入口卡片丢失"
  fi

  echo "--- 阶段 10：配置地址默认隐藏（点眼睛才明文）---"
  adb shell am force-stop "$PKG" >/dev/null 2>&1 || true
  sleep 1
  adb shell am start -n "$PKG/.IconBlue" >/dev/null 2>&1
  sleep 6
  dump ui_17_main
  tap ui_17_main "Tab 5 of 5"
  sleep 2
  for i in 1 2 3 4; do
    dump ui_17_settings
    if has ui_17_settings "点播配置"; then break; fi
    swipe_up
    sleep 1
  done
  dump ui_17_settings
  if has ui_17_settings "点播配置"; then
    tap ui_17_settings "点播配置"
    if wait_for ui_17_cfg "设置 / 配置管理" 10; then
      # 进入即为「配置」标签（openSettings）：说明表单在上、已保存配置列表在下，
      # 需向下滚动直到列表进入语义树。
      for i in 1 2 3 4 5; do
        dump ui_17_cfg
        if has ui_17_cfg "已保存的配置"; then break; fi
        swipe_up
        sleep 1
      done
      dump ui_17_cfg
      if has ui_17_cfg "已保存的配置"; then
        shot 17_cfg_hidden
        if has ui_17_cfg "地址已隐藏" && has ui_17_cfg "显示完整地址" && ! has ui_17_cfg "$PORT"; then
          ok "配置列表默认隐藏地址（无端口 $PORT 明文，提供眼睛按钮）"
        else
          bad "配置列表地址默认未隐藏（见 ui_17_cfg.xml）"
        fi
        tap ui_17_cfg "显示完整地址"
        sleep 1
        dump ui_17_cfg_shown
        shot 17_cfg_shown
        if has ui_17_cfg_shown "隐藏地址" && has ui_17_cfg_shown "$PORT"; then
          ok "点眼睛后临时明文显示完整地址（含端口 $PORT）"
        else
          bad "点眼睛后未显示完整地址（见 ui_17_cfg_shown.xml）"
        fi
        tap ui_17_cfg_shown "隐藏地址"
        sleep 1
        dump ui_17_cfg_hidden2
        if has ui_17_cfg_hidden2 "地址已隐藏" && ! has ui_17_cfg_hidden2 "$PORT"; then
          ok "再次点击眼睛后恢复隐藏"
        else
          bad "再次点击后未恢复隐藏（见 ui_17_cfg_hidden2.xml）"
        fi
        crash_clean 10 && ok "配置地址隐藏流程无崩溃/ANR" || bad "配置地址隐藏流程有崩溃/ANR"
      else
        bad "点播配置页未显示已保存配置列表（滚动后仍无，见 ui_17_cfg.xml）"
      fi
    else
      bad "点播配置页未打开（见 ui_17_cfg.xml）"
    fi
  else
    bad "设置页未找到「点播配置」入口"
  fi
fi

echo "--- 阶段 11：手动暂停 → 切后台 → 回前台保持暂停 ---"
adb shell am force-stop "$PKG" >/dev/null 2>&1 || true
sleep 1
adb shell am start -n "$PKG/.IconBlue" >/dev/null 2>&1
sleep 5
dump ui_18_home
tap ui_18_home "Tab 3 of 5"
if wait_for ui_18_vod_entry "本地测试源" 8; then tap ui_18_vod_entry "本地测试源"; fi
if wait_for ui_18_vod_list "测试视频A" 25; then
  tap ui_18_vod_list "测试视频A"
  sleep 8
  # 控制栏 3s 自动收起与 dump 耗时（~1.5-2.5s）存在竞态：show_ctrl 后 dump 完再点「暂停」
  # 往往已越过 3s 边界，点击落在画面上变成唤出/收起控制栏，重试 3 次也总在同一位置落空
  # （v5.0.142 两次容器运行均在此 FAIL）。改为：
  # 1) 先 dump 学到「暂停」按钮坐标（PAUSE_XY，同一布局内不变）；
  # 2) 等 4s 确认控制栏已收起（播放中 3s 自动收起），再「点中心唤出 → 0.5s 后按坐标点暂停」，
  #    整个窗口约 0.7s，稳稳落在 3s 可见期内，不再依赖 dump 耗时；
  # 3) 点后 1s 复核是否出现「播放」，失败则再等 4s 重复。
  PAUSE_XY=""
  for i in 1 2 3; do
    show_ctrl ui_18_pre "暂停"
    if has ui_18_pre "暂停"; then
      PAUSE_XY=$(python3 dev-tools/ui_helper.py tap "$OUT/ui_18_pre.xml" "暂停" 2>/dev/null || true)
      [ -n "$PAUSE_XY" ] && break
    fi
    sleep 1
  done
  paused_ok=0
  if [ -n "$PAUSE_XY" ]; then
    sleep 4
    for i in 1 2 3; do
      adb shell input tap $(screen_center) >/dev/null 2>&1
      sleep 0.5
      adb shell input tap $PAUSE_XY >/dev/null 2>&1
      sleep 1
      dump ui_18_ctrl_chk
      if has ui_18_ctrl_chk "播放"; then paused_ok=1; break; fi
      sleep 4
    done
  fi
  if [ "$paused_ok" = "1" ]; then
    sleep 2
    TP1=""
    for i in 1 2 3; do
      show_ctrl ui_18_p1 "播放"
      TP1=$(time_first ui_18_p1)
      [ -n "$TP1" ] && break
      sleep 1
    done
    sleep 3
    TP2=""
    for i in 1 2 3; do
      dump ui_18_p2
      TP2=$(time_first ui_18_p2)
      [ -n "$TP2" ] && break
      sleep 1
    done
    if has ui_18_p2 "播放" && [ -n "$TP1" ] && [ "$TP1" = "$TP2" ]; then
      ok "阶段11 手动暂停生效（进度冻结 $TP1）"
      adb shell input keyevent 3 >/dev/null 2>&1
      sleep 4
      adb shell dumpsys audio > "$OUT/11_audio_bg.txt" 2>/dev/null || true
      if [ -n "${APPUID:-}" ] && grep -iE "u/pid:?${APPUID}/|uid/?pid[ :=]+${APPUID}/|uid=${APPUID}\b|\(${APPUID}\)" "$OUT/11_audio_bg.txt" 2>/dev/null | grep -qiE "state[:=](started|3)|started"; then
        bad "阶段11 手动暂停后切后台仍有 started 音频"
      else
        ok "阶段11 手动暂停后切后台无 started 音频"
      fi
      adb shell am start -n "$PKG/.IconBlue" >/dev/null 2>&1
      sleep 5
      T3=""
      for i in 1 2 3; do
        show_ctrl ui_18_fg "播放"
        T3=$(time_first ui_18_fg)
        [ -n "$T3" ] && break
        sleep 1
      done
      sleep 3
      T4=""
      for i in 1 2 3; do
        dump ui_18_fg2
        T4=$(time_first ui_18_fg2)
        [ -n "$T4" ] && break
        sleep 1
      done
      if has ui_18_fg2 "播放" && [ -n "$T3" ] && [ "$T3" = "$T4" ]; then
        ok "阶段11 回前台保持暂停（按钮为「播放」且进度冻结 $T3 = $T4）"
      else
        bad "阶段11 回前台未保持暂停（按钮/进度 $T3 → $T4）"
      fi
      tap ui_18_fg2 "播放"
      sleep 2
      shot 11_resume_a
      sleep 3
      shot 11_resume_b
      RDIFF2=$(python3 dev-tools/img_diff.py "$OUT/11_resume_a.png" "$OUT/11_resume_b.png" 2>/dev/null | tr -d '\r')
      if [ -n "$RDIFF2" ] && awk -v d="$RDIFF2" 'BEGIN{exit !(d>1.0)}'; then
        ok "阶段11 手动恢复播放生效（像素差 $RDIFF2 > 1.0）"
      else
        bad "阶段11 手动恢复播放未生效（像素差 ${RDIFF2:-NA}）"
      fi
    else
      bad "阶段11 手动暂停未生效（进度 $TP1 → $TP2）"
    fi
  else
    bad "阶段11 手动暂停未生效（3 次重试后仍未出现「播放」按钮）"
  fi
else
  bad "阶段11 点播列表未加载"
fi
crash_clean 11 && ok "阶段11 无崩溃/ANR" || bad "阶段11 有崩溃/ANR"

echo "--- 阶段 12：直播页 EPG 时钟驱动自动切档 ---"
# 注入第二套直播配置（url-tvg=/epg-fast.xml，每 10 秒一档），停留直播页不手动刷新，
# 断言底部「正在播出」在分钟 tick 后自动切到下一档，且未重新拉取 XMLTV。
if [ "$ROOTED" = "1" ] && [ -f "$OUT/prefs.json" ]; then
  python3 - "$HOST_IP" "$PORT" "$OUT" "$FIX" <<'PY'
import json, sys, time
host, port, out, fix = sys.argv[1:5]
prefs = json.load(open(out + "/prefs.json", encoding="utf-8"))
live_fast = open(fix + "/live-fast.m3u", encoding="utf-8").read().replace("HOSTPLACEHOLDER", host)
now = int(time.time() * 1000)
fid = f"http://{host}:{port}/live-fast.m3u"
# 只保留这一套直播配置：多套会在首页点「直播」时先进配置选择页而不是频道列表
prefs["tvConfigs"] = [c for c in prefs.get("tvConfigs", []) if c.get("kind") != "live"]
prefs["tvConfigs"].append({
    "id": fid, "name": "密集EPG直播", "url": fid, "cache": live_fast,
    "lastSiteKey": "", "kind": "live", "addedAt": now, "lastUsed": now + 2,
})
prefs["activeLiveConfigId"] = fid
prefs["liveLayout"] = 0
open(out + "/prefs_fast.json", "w", encoding="utf-8").write(json.dumps(prefs, ensure_ascii=False))
print("prefs_fast.json 生成")
PY
  adb shell am force-stop "$PKG" >/dev/null 2>&1
  sleep 1
  adb push "$OUT/prefs_fast.json" /data/local/tmp/smart_player_prefs_fast.json >/dev/null 2>&1
  adb shell "cat /data/local/tmp/smart_player_prefs_fast.json > /data/user/0/$PKG/app_flutter/smart_player_prefs.json"
  adb shell "chown $APPUID:$APPGID /data/user/0/$PKG/app_flutter/smart_player_prefs.json; chmod 600 /data/user/0/$PKG/app_flutter/smart_player_prefs.json; restorecon /data/user/0/$PKG/app_flutter/smart_player_prefs.json 2>/dev/null || true"
  adb logcat -c 2>/dev/null || true
  adb logcat -c -b crash 2>/dev/null || true
  adb shell am start -n "$PKG/.IconBlue" >/dev/null 2>&1
  sleep 6
  dump ui_12_home
  tap ui_12_home "Tab 4 of 5"
  if wait_for ui_12_live "密集EPG直播" 15; then
    tap ui_12_live "密集EPG直播"
    if wait_for ui_12_channels "密集自测" 15; then
      ok "阶段12 密集 EPG 配置生效（频道列表出现密集自测）"
      if wait_for ui_12_epg "EPG时钟档" 15; then
      ok "阶段12 密集 EPG 加载成功（底部节目单出现 EPG时钟档）"
      EPG12_PARSE='import re, sys, xml.etree.ElementTree as ET
root = ET.parse(sys.argv[1]).getroot()
texts = []
for n in root.iter("node"):
    for a in ("text", "content-desc"):
        v = (n.get(a) or "").strip()
        if v: texts.append(v)
cur = ""
for i, t in enumerate(texts):
    if "正在播出" in t:
        for cand in texts[i:i + 6]:
            mm = re.search(r"EPG时钟档\d{2}", cand)
            if mm:
                cur = mm.group(0)
                break
    if cur: break
print(cur)'
      EPG12_A=$(python3 -c "$EPG12_PARSE" "$OUT/ui_12_epg.xml")
      H12_0=0
      if [ -n "$HTTP_LOG" ] && [ -f "$HTTP_LOG" ]; then
        H12_0=$(grep -c 'GET /epg-fast.xml' "$HTTP_LOG" || true)
      fi
      sleep 78
      dump ui_12_epg2
      EPG12_B=$(python3 -c "$EPG12_PARSE" "$OUT/ui_12_epg2.xml")
      if [ -n "$EPG12_A" ] && [ -n "$EPG12_B" ] && [ "$EPG12_A" != "$EPG12_B" ]; then
        ok "阶段12 停留直播页自动切档（$EPG12_A → $EPG12_B，无手动刷新）"
      else
        bad "阶段12 节目未自动切档（$EPG12_A → $EPG12_B，见 ui_12_epg*.xml）"
      fi
      if [ -n "$HTTP_LOG" ] && [ -f "$HTTP_LOG" ]; then
        H12_1=$(grep -c 'GET /epg-fast.xml' "$HTTP_LOG" || true)
        if [ "${H12_1:-0}" = "${H12_0:-0}" ]; then
          ok "阶段12 自动切档未重复拉取 XMLTV（请求数 $H12_0 → $H12_1）"
        else
          bad "阶段12 自动切档伴随重复拉取 XMLTV（请求数 $H12_0 → $H12_1）"
        fi
      else
        note "未提供 HTTP_LOG，跳过 EPG 请求计数"
      fi
      else
        bad "阶段12 密集 EPG 未加载（见 ui_12_epg.xml）"
      fi
    else
      bad "阶段12 频道列表未出现密集自测（见 ui_12_channels.xml）"
    fi
  else
    bad "阶段12 直播入口未显示密集EPG直播（见 ui_12_live.xml）"
  fi
  crash_clean 12 && ok "阶段12 无崩溃/ANR" || bad "阶段12 有崩溃/ANR"
else
  note "未 root 或缺少 prefs.json，跳过阶段12"
fi

echo "--- 阶段 13：长按画面临时 2x 倍速（松手恢复 → 进度倍率实测）---"
# 点播起播后长按画面 8s 应临时 2x：以「进度推进量 / 墙钟秒数」倍率做机器判定（>=1.25）。
# 注意：长按期间不跑 uiautomator dump——其连接 UiAutomation 会切换系统无障碍状态，
# 可能打断注入手势；只在中途 screencap 留证（不触碰无障碍），肉眼可复核浮层气泡。
read -r SCX SCY <<< "$(screen_center)"
adb shell am force-stop "$PKG" >/dev/null 2>&1 || true
sleep 1
adb shell am start -n "$PKG/.IconBlue" >/dev/null 2>&1
sleep 5
dump ui_13_home
tap ui_13_home "Tab 3 of 5"
if wait_for ui_13_vod_entry "本地测试源" 8; then tap ui_13_vod_entry "本地测试源"; fi
if wait_for ui_13_vod_list "测试视频A" 25; then
  tap ui_13_vod_list "测试视频A"
  sleep 8
  show_ctrl ui_13_ctrl "暂停"
  if has ui_13_ctrl "暂停"; then
    ok "阶段13 点播起播成功（可长按）"
    TP13_0=$(time_first ui_13_ctrl)
    T13_0=$(adb shell date +%s | tr -d '\r')
    ( adb shell input swipe $SCX $SCY $SCX $SCY 8000 >/dev/null 2>&1 ) &
    LP13_PID=$!
    sleep 2.5
    shot 13_longpress_hold
    wait $LP13_PID 2>/dev/null || true
    sleep 0.5
    show_ctrl ui_13_after "暂停"
    T13_1=$(adb shell date +%s | tr -d '\r')
    if has ui_13_after "暂停" && ! has ui_13_after "倍速播放中"; then
      ok "阶段13 松手恢复原倍速（浮层消失、仍在播放未误暂停）"
    else
      bad "阶段13 松手后状态异常（见 ui_13_after.xml）"
    fi
    TP13_1=$(time_first ui_13_after)
    if [ -n "$TP13_0" ] && [ -n "$TP13_1" ] && [ -n "$T13_0" ] && [ -n "$T13_1" ] && [ "$T13_1" -gt "$T13_0" ]; then
      ADV=$(python3 -c "import sys; t=sys.argv[1].split(':'); print(int(t[0])*60+int(t[1]))" "$TP13_1")
      ADV0=$(python3 -c "import sys; t=sys.argv[1].split(':'); print(int(t[0])*60+int(t[1]))" "$TP13_0")
      ADV_D=$((ADV - ADV0))
      WALL=$((T13_1 - T13_0))
      # 期望：~1s@1x + 8s@2x + ~2.5s@1x ≈ 19.5s / ~12.5s ≈ 1.56；无加速≈1.0。
      if awk -v a="$ADV_D" -v w="$WALL" 'BEGIN{exit !(w>0 && a/w>=1.25)}'; then
        ok "阶段13 长按期间进度倍率 $ADV_D/${WALL}s（≥1.25，2x 临时倍速生效）"
      else
        bad "阶段13 长按未加速（进度 $ADV_D/${WALL}s，见 13_longpress_hold.png / ui_13_after.xml）"
      fi
    else
      bad "阶段13 进度或时间未取到（TP $TP13_0→$TP13_1, T $T13_0→$T13_1）"
    fi
  else
    bad "阶段13 点播起播后未出现暂停按钮"
  fi
else
  bad "阶段13 点播列表未加载"
fi
crash_clean 13 && ok "阶段13 无崩溃/ANR" || bad "阶段13 有崩溃/ANR"

echo "--- 结果：PASS=$PASS FAIL=$FAIL；证据目录 $OUT ---"
echo "--- 结果：PASS=$PASS FAIL=$FAIL ---" >> "$OUT/summary.txt"
[ "$FAIL" = "0" ]
