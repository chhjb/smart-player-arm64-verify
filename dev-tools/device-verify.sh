#!/usr/bin/env bash
# 【v5.0.124】一键真机自检（把 L1 真机项从「人工逐条点」变成「机器自动判定 + 留证」）
#
# 用法：
#   bash dev-tools/device-verify.sh [APK路径]        # 全流程：覆盖安装 + 权限 + 启动 + 崩溃 + 留证
#   bash dev-tools/device-verify.sh --background     # 用户先点开一个视频播放，再跑此命令：
#                                                    # 自动按 Home 并判读后台是否外放/残留唤醒锁
#
# 判定分级（不虚报）：
#   [自动判定] 机器给出 PASS/FAIL，失败即退出码 1
#   [留证待看] 自动导出截图/logcat/dumpsys，需人眼确认，脚本不替你宣称通过
#
# 前置：电脑装好 adb，手机开「USB 调试」并插上，首次连接需在手机上点「允许」。
set -u
export PATH=/opt/android-sdk/platform-tools:$PATH

PKG="com.workbuddy.smart_player"
APK="${1:-publish-download/智能播放器.apk}"
OUT="device-verify-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$OUT"
PASS=0; FAIL=0

ok()   { echo "  [PASS] $*"; PASS=$((PASS+1)); }
bad()  { echo "  [FAIL] $*"; FAIL=$((FAIL+1)); }
info() { echo "  [留证] $*"; }

echo "=== 智能播放器一键真机自检 → $OUT ==="

# ---------- 前置：adb 与设备 ----------
if ! command -v adb >/dev/null 2>&1; then
  echo "  [FAIL] 未找到 adb，请先安装 Android Platform Tools"; exit 1
fi
DEVICES=$(adb devices | awk 'NR>1 && $2=="device" {print $1}')
if [ -n "${ADB_DEVICE:-}" ]; then
  DEV="$ADB_DEVICE"
  if ! echo "$DEVICES" | grep -qx "$DEV"; then
    echo "  [FAIL] 指定的设备不在线：$DEV"; adb devices; exit 1
  fi
else
  COUNT=$(echo "$DEVICES" | grep -c . )
  if [ "$COUNT" != "1" ]; then
    echo "  [FAIL] 需要恰好 1 台已授权设备（多设备请用 ADB_DEVICE=xxx 指定），当前检测到 $COUNT 台："
    adb devices; exit 1
  fi
  DEV=$(echo "$DEVICES" | head -1)
fi
echo "  设备：$DEV"
# 后续所有 adb 调用定向到选定设备（多设备/CI 场景避免误操作到别的设备）
adb() { command adb -s "$DEV" "$@"; }

# ---------- 子命令：后台不外放判定 ----------
if [ "${1:-}" = "--background" ]; then
  echo "--- 后台不外放 / 唤醒锁复位（先手动点开视频播放，再运行本命令）---"
  adb logcat -c -b crash 2>/dev/null || true
  adb shell input keyevent 3   # HOME
  sleep 3
  adb shell dumpsys media_session > "$OUT/media_session.txt"
  adb shell dumpsys power       > "$OUT/power.txt"
  adb shell dumpsys audio       > "$OUT/audio.txt"
  adb logcat -d -b crash -t 200 > "$OUT/crash.log"

  # 判定 1：后台不应有本包处于 PLAYING 的媒体会话
  if grep -qi "state=PlaybackState.*STATE_PLAYING" "$OUT/media_session.txt" \
     && grep -qi "$PKG" "$OUT/media_session.txt"; then
    bad "后台仍有播放中的媒体会话（可能后台外放）"
  else
    ok "后台无播放中的媒体会话"
  fi
  # 判定 2：后台不应残留本包的唤醒锁
  if grep -i "WakeLock" "$OUT/power.txt" | grep -qi "$PKG"; then
    bad "后台仍持有本包唤醒锁（耗电）"
  else
    ok "后台无本包唤醒锁残留"
  fi
  # 判定 3：切后台过程无崩溃
  if grep -qiE "FATAL EXCEPTION|ANR in $PKG" "$OUT/crash.log"; then
    bad "切后台期间有崩溃/ANR（见 $OUT/crash.log）"
  else
    ok "切后台无崩溃/ANR"
  fi
  echo "--- 结果：PASS=$PASS FAIL=$FAIL；证据在 $OUT/ ---"
  [ "$FAIL" = "0" ]
  exit $?
fi

# ---------- 全流程 ----------
echo "--- 1. 覆盖安装 ---"
if [ ! -f "$APK" ]; then
  echo "  [FAIL] APK 不存在：$APK"; exit 1
fi
BEFORE=$(adb shell dumpsys package "$PKG" 2>/dev/null | grep -m1 versionName || echo "(未安装)")
echo "  安装前：$BEFORE"
adb install -r "$APK" > "$OUT/install.log" 2>&1
if grep -qi "Success" "$OUT/install.log"; then
  ok "覆盖安装成功（配置目录由系统保留）"
else
  bad "覆盖安装失败：$(tail -3 "$OUT/install.log" | tr '\n' ' ')"; exit 1
fi
AFTER=$(adb shell dumpsys package "$PKG" | grep -m1 versionName)
echo "  安装后：$AFTER"

echo "--- 2. 权限最小化（硬断言）---"
adb shell dumpsys package "$PKG" > "$OUT/package.txt"
# 全包扫描 android.permission.*，不局限于 requested 段（install/runtime 段也要抓，防漏）
PERMS=$(grep -oE 'android\.permission\.[A-Z_]+' "$OUT/package.txt")
for p in INTERNET ACCESS_NETWORK_STATE WAKE_LOCK; do
  echo "$PERMS" | grep -qx "android.permission.$p" && ok "含 $p" || bad "缺少 $p"
done
for p in READ_EXTERNAL_STORAGE WRITE_EXTERNAL_STORAGE MANAGE_EXTERNAL_STORAGE; do
  echo "$PERMS" | grep -qx "android.permission.$p" && bad "不应有存储权限 $p" || ok "无 $p"
done

echo "--- 3. 启动无崩溃 / 无 ANR + 前台 Activity 硬断言 ---"
# 实测教训：monkey 退出码 -5 时可能压根没拉起 Activity，仅看 crash 日志会假阳性 PASS。
# 改为显式解析主 Activity + am start，并硬性校验 mResumedActivity 属于本包。
adb logcat -c -b crash 2>/dev/null || true
ACT=$(adb shell cmd package resolve-activity --brief -c android.intent.category.LAUNCHER "$PKG" 2>/dev/null | tail -1 | tr -d '\r')
echo "  主 Activity：$ACT"
if [ -n "$ACT" ] && echo "$ACT" | grep -q "^$PKG/"; then
  adb shell am start -n "$ACT" > "$OUT/launch.log" 2>&1
else
  bad "解析不到本包主 Activity（见 $OUT/launch.log）"
fi
sleep 5
adb shell dumpsys activity activities > "$OUT/activities.txt"
adb logcat -d -b crash -t 300 > "$OUT/crash.log"
RESUMED=$(grep -iE 'mResumedActivity|topResumedActivity' "$OUT/activities.txt" | head -3)
echo "  前台：$RESUMED"
if echo "$RESUMED" | grep -qi "$PKG"; then
  ok "前台 Activity 确为本包"
else
  bad "前台 Activity 不是本包（未真正拉起，见 $OUT/activities.txt / $OUT/launch.log）"
fi
if grep -qiE "FATAL EXCEPTION|ANR in $PKG" "$OUT/crash.log"; then
  bad "启动后有崩溃/ANR（见 $OUT/crash.log）"
else
  ok "启动无崩溃/ANR"
fi

echo "--- 4. 留证（需人眼确认，脚本不替你宣称通过）---"
adb shell screencap -p > "$OUT/home.png"
adb shell dumpsys package "$PKG" | grep -E "versionName|versionCode" > "$OUT/version.txt"
info "首页截图 $OUT/home.png：确认覆盖安装后你的自填配置/站点仍在（配置在私有目录，非 root 不可机读）"
info "如需验「Home 切后台不外放」：先点开一个视频播放，再跑 bash dev-tools/device-verify.sh --background"

echo "--- 结果：PASS=$PASS FAIL=$FAIL；证据目录 $OUT/ ---"
[ "$FAIL" = "0" ]
