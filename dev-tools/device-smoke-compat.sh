#!/usr/bin/env bash
# 智能播放器 · 兼容性冒烟（多 Android 版本矩阵用，轻量机器判定）
#
# 与 device-verify-deep.sh 的分工：
#   device-verify-deep.sh  = 单版本全量 73 项深度验证（起播/后台/换台/收藏/坏源…）
#   device-smoke-compat.sh = 每个 Android 版本跑一遍的核心链路冒烟：
#                            全新安装与空态 → 版本号一致 → 注入 py 蜘蛛 + M3U 配置 →
#                            点播/直播列表加载 → 横竖屏旋转 → 无崩溃/ANR
#
# 用法（由 compat-matrix.yml 调用）：
#   HOST_IP=<宿主IP> ADB_DEVICE=127.0.0.1:5555 FIX_DIR=/tmp/fixture \
#     bash dev-tools/device-smoke-compat.sh publish-download/智能播放器.apk
# 说明：fixture 仅本地自验用，不随 App 分发；App 本身不内置任何源。
set -u
export PATH=/opt/android-sdk/platform-tools:$PATH

PKG="com.workbuddy.smart_player"
APK="${1:-publish-download/智能播放器.apk}"
HOST_IP="${HOST_IP:-172.17.0.1}"
PORT="${PORT:-8088}"
FIX="${FIX_DIR:-dev-tools/arm64-ci/fixture}"
OUT="device-smoke-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$OUT"
PASS=0; FAIL=0

ok()   { echo "  [PASS] $*"; echo "[PASS] $*" >> "$OUT/summary.txt"; PASS=$((PASS+1)); }
bad()  {
  echo "  [FAIL] $*"; echo "[FAIL] $*" >> "$OUT/summary.txt"; FAIL=$((FAIL+1))
  if [ "$FAIL" = "1" ]; then
    {
      echo "== crash buffer =="; adb logcat -d -b crash -t 200 2>/dev/null || true
      echo "== logcat tail =="; adb logcat -d -t 120 2>/dev/null || true
      dump 99_fail_ui; echo "== ui dump =="; cat "$OUT/99_fail_ui.xml" 2>/dev/null || true
    } > "$OUT/fail_context.txt" 2>&1
  fi
}
note() { echo "  [留证] $*"; echo "[留证] $*" >> "$OUT/summary.txt"; }

echo "=== 智能播放器 · 兼容性冒烟 → $OUT ==="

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

dump() { # $1=证据名（uiautomator 偶发空/半截 XML 时重试）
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
has() { python3 dev-tools/ui_helper.py has "$OUT/$1.xml" "$2"; }
tap() { # $1=证据名 $2=文本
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
crash_clean() { # $1=证据名
  adb logcat -d -b crash -t 400 > "$OUT/$1.crash.txt" 2>/dev/null || true
  if grep -qiE "FATAL EXCEPTION|ANR in $PKG" "$OUT/$1.crash.txt"; then
    return 1
  fi
  return 0
}

if [ ! -f "$APK" ]; then echo "  [FAIL] APK 不存在：$APK"; exit 1; fi

ANDROID_REL=$(adb shell getprop ro.build.version.release 2>/dev/null | tr -d '\r')
ANDROID_SDK=$(adb shell getprop ro.build.version.sdk 2>/dev/null | tr -d '\r')
WM_SIZE=$(adb shell wm size 2>/dev/null | tr -d '\r' | tail -1)
echo "  Android $ANDROID_REL (API $ANDROID_SDK) · $WM_SIZE"
echo "== 环境：Android $ANDROID_REL (API $ANDROID_SDK) · $WM_SIZE ==" >> "$OUT/summary.txt"

# =====================================================================
echo "--- 阶段 1：全新安装 + 首页/空态 + 版本一致 ---"
adb uninstall "$PKG" >/dev/null 2>&1 || true
adb install "$APK" > "$OUT/01_install.log" 2>&1
if grep -qi "Success" "$OUT/01_install.log"; then ok "全新安装成功"; else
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
  bad "adb root 不可用，无法注入配置"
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
    ok "点播入口卡片显示注入的配置"
  else
    bad "点播入口卡片未显示注入的配置"
  fi
  tap ui_06_vod_entry "本地测试源"
  if wait_for ui_06_vod_loaded "测试视频A" 25; then
    ok "点播列表加载出测试视频（远程 py 蜘蛛 + 本地 HTTP 链路通）"
  else
    bad "点播列表未加载出测试视频（见 ui_06_vod_loaded.xml）"
    note "留证: $OUT/ui_06_vod_loaded.xml / 05_vod_loaded.png / 02_logcat_vod.txt"
  fi
  shot 05_vod_loaded
  adb logcat -d -t 800 > "$OUT/02_logcat_vod.txt" 2>/dev/null || true

  # 冷启动回首页再进直播（避免搜索/返回栈影响）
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
  crash_clean 02 && ok "阶段 2 无崩溃/ANR" || bad "阶段 2 有崩溃/ANR"
fi

# =====================================================================
echo "--- 阶段 3：横竖屏旋转 ---"
adb shell settings put system accelerometer_rotation 0 >/dev/null 2>&1 || true
adb shell settings put system user_rotation 1 >/dev/null 2>&1 || true
sleep 4
shot 07_landscape
dump ui_08_landscape
adb shell settings put system user_rotation 0 >/dev/null 2>&1 || true
sleep 3
shot 08_portrait
if crash_clean 03; then ok "旋转横竖屏无崩溃/ANR"; else bad "旋转过程有崩溃/ANR（见 03.crash.txt）"; fi

echo "--- 结果：PASS=$PASS FAIL=$FAIL；证据目录 $OUT ---"
echo "--- 结果：PASS=$PASS FAIL=$FAIL ---" >> "$OUT/summary.txt"
[ "$FAIL" = "0" ]
