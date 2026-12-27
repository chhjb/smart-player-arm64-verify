#!/usr/bin/env bash
# 118 vs 123 同机对照：同一 UA 对照站 + 同一份 prefs，验证 v5.0.119 改动带来的
# 「旧版能进、新版进不去」差异。仅真机自验，不随 App 分发。
set -u
export PATH=/opt/android-sdk/platform-tools:$PATH
PKG="com.workbuddy.smart_player"
HOST_IP="${HOST_IP:-172.17.0.1}"
PORT=8089
OUT="device-compare-ua-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$OUT"
PASS=0; FAIL=0
ok()  { echo "  [PASS] $*"; echo "[PASS] $*" >> "$OUT/summary.txt"; PASS=$((PASS+1)); }
bad() { echo "  [FAIL] $*"; echo "[FAIL] $*" >> "$OUT/summary.txt"; FAIL=$((FAIL+1)); }
note(){ echo "  [留证] $*"; echo "[留证] $*" >> "$OUT/summary.txt"; }
DEV="${ADB_DEVICE:-127.0.0.1:5555}"
adb() { command adb -s "$DEV" "$@"; }
dump() { adb shell 'uiautomator dump /sdcard/ui.xml >/dev/null 2>&1' >/dev/null 2>&1 || true; adb shell 'cat /sdcard/ui.xml 2>/dev/null' > "$OUT/$1.xml" || true; }
has()  { python3 dev-tools/ui_helper.py has "$OUT/$1.xml" "$2"; }
tap()  { local xy; xy=$(python3 dev-tools/ui_helper.py tap "$OUT/$1.xml" "$2" 2>/dev/null) || { bad "UI 找不到：$2(dump=$1)"; return 1; }; adb shell input tap $xy >/dev/null 2>&1; sleep 1; }
wait_for() { local i; for i in $(seq 1 "${3:-12}"); do dump "$1"; if has "$1" "$2"; then return 0; fi; sleep 2; done; return 1; }
shot() { adb exec-out screencap -p > "$OUT/$1.png" 2>/dev/null || true; }

echo "=== 118 vs 123 同机对照 → $OUT ==="

# 生成一份共享 prefs（只放 UA 对照站，避免混淆）
cat > "$OUT/prefs.json" <<PY
import json, time
now=int(time.time()*1000)
cfg=open("dev-tools/arm64-ci/real-script/config.json",encoding="utf-8").read().replace("__HOST__","$HOST_IP")
# 只保留 UA 对照站（uastr）
obj=json.loads(cfg)
obj["sites"]=[s for s in obj["sites"] if s["key"]=="uastr"]
cfg=json.dumps(obj,ensure_ascii=False)
vod_id="http://$HOST_IP:$PORT/config.json"
prefs={"tvConfigs":[{"id":vod_id,"name":"UA对照站","url":vod_id,"cache":cfg,
  "lastSiteKey":"uastr","kind":"vod","addedAt":now,"lastUsed":now+1}],
  "activeVodConfigId":vod_id,"activeLiveConfigId":""}
open("$OUT/prefs_shared.json","w",encoding="utf-8").write(json.dumps(prefs,ensure_ascii=False))
PY
python3 "$OUT/prefs.json"

adb root >/dev/null 2>&1 || true
sleep 2
adb wait-for-device >/dev/null 2>&1 || true
if adb shell id 2>/dev/null | tr -d '\r' | grep -q "uid=0"; then
  ok "adb root 可用（可写入私有配置）"
else
  bad "adb root 不可用，无法注入配置"; exit 1
fi

run_ver() {
  local apk="$1" tag="$2"
  echo "--- 安装并验证 $tag ($apk) ---"
  adb install -r "$apk" >/dev/null 2>&1 || { bad "$tag 安装失败"; return 1; }
  adb root >/dev/null 2>&1 || true
  sleep 1
  # 先冷启动一次让 App 建立 app_flutter 目录（直接注入会被首启覆盖）
  adb shell am start -n "$PKG/.IconBlue" >/dev/null 2>&1
  sleep 4
  adb shell am force-stop "$PKG" >/dev/null 2>&1
  sleep 1
  # 重新注入同一份 prefs
  local DIR="/data/user/0/$PKG/app_flutter"
  adb push "$OUT/prefs_shared.json" /data/local/tmp/sp.json >/dev/null 2>&1
  adb shell "mkdir -p $DIR && cat /data/local/tmp/sp.json > $DIR/smart_player_prefs.json"
  APPUID=$(adb shell stat -c %u "$DIR" 2>/dev/null | tr -d '\r')
  APPGID=$(adb shell stat -c %g "$DIR" 2>/dev/null | tr -d '\r')
  adb shell "chown $APPUID:$APPGID $DIR/smart_player_prefs.json; chmod 600 $DIR/smart_player_prefs.json; restorecon $DIR/smart_player_prefs.json 2>/dev/null || true"
  adb shell "ls -lZ $DIR/smart_player_prefs.json" > "$OUT/${tag}_prefs_ls.txt" 2>&1 || true
  cat "$OUT/${tag}_prefs_ls.txt"
  adb logcat -c 2>/dev/null || true
  adb shell am start -n "$PKG/.IconBlue" >/dev/null 2>&1
  sleep 6
  dump "${tag}_home"
  tap "${tag}_home" "Tab 3 of 5"
  if wait_for "${tag}_entry" "UA对照站" 8; then
    ok "$tag 点播入口显示 UA对照站"
  else
    bad "$tag 点播入口未显示配置"; return 1
  fi
  tap "${tag}_entry" "UA对照站"
  # 最多等 30 秒（py 首次加载）
  if wait_for "${tag}_loaded" "UA浏览器放行" 15; then
    ok "$tag 首页加载出「UA浏览器放行」（站点放行 → 能进）"
  else
    note "$tag 首页未出现「UA浏览器放行」（预期新版 403 场景）"
  fi
  if wait_for "${tag}_err" "站点首页加载失败" 4; then
    note "$tag 出现「站点首页加载失败」错误态"
  fi
  shot "${tag}_vod"
  adb logcat -d -t 800 > "$OUT/${tag}_logcat.txt" 2>/dev/null || true
  grep -iE "HTTP Error 403|站点首页加载失败|pyInvoke|spider|Exception" "$OUT/${tag}_logcat.txt" | tail -12 > "$OUT/${tag}_err.txt" 2>/dev/null || true
}

MODE="${COMPARE_MODE:-fixed}"   # regression=复现123回归；fixed=验证124已修复
VER2="publish-download/智能播放器.apk"
TAG2="${2:-v124}"
run_ver "publish-download/智能播放器_v5.0.118.apk" "v118"
run_ver "$VER2" "$TAG2"

echo "=== 对照结论（模式=$MODE）==="
H118=$(has v118_loaded "UA浏览器放行" && echo YES || echo NO)
H2=$(has ${TAG2}_loaded "UA浏览器放行" && echo YES || echo NO)
echo "v5.0.118 放行=$H118  $TAG2 放行=$H2" | tee "$OUT/compare.txt"
if [ "$MODE" = "regression" ]; then
  if [ "$H118" = "YES" ] && [ "$H2" = "NO" ]; then
    ok "复现「旧版能进、v5.0.123 进不去」：确凿的 v5.0.119 UA 改动回归"
  else
    bad "回归对照未复现预期差异（v118=$H118 $TAG2=$H2）"
  fi
else
  if [ "$H118" = "YES" ] && [ "$H2" = "YES" ]; then
    ok "修复验证通过：v5.0.118 与 $TAG2 均能进「只认浏览器UA」站（回归已修）"
  else
    bad "修复未生效（v118=$H118 $TAG2=$H2），需查日志"
  fi
fi
echo "--- 结果：PASS=$PASS FAIL=$FAIL；证据目录 $OUT ---"
[ "$FAIL" = "0" ]
