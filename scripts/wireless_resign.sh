#!/bin/zsh
# 妞妞音乐 (nn-music) 自动无线续签脚本
# 距上次签名 >= 4 天且检测到 iPhone 在同一 Wi-Fi（或已插线）时，自动重签并覆盖安装（不丢任何本地歌曲与设置）。
set -eo pipefail

export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export DEVELOPER_DIR="/Applications/Xcode-26.6.0.app/Contents/Developer"

DEVICE_ID="${NNMUSIC_DEVICE_ID:-57378F0B-55F4-5ED0-A544-B76600730122}"
IOS_DIR="/Users/apple/Documents/freemusic/ios"
APP_PATH="$IOS_DIR/build/Debug-iphoneos/FreeMusic.app"
STATE_DIR="$HOME/.cache/nn-music"
STAMP_FILE="$STATE_DIR/last_resign_epoch"
LOCK_DIR="$STATE_DIR/resign.lock"
MIN_INTERVAL_SECONDS=$((4 * 24 * 3600)) # 4 天自动续签一次（免费证书 7 天有效，留足 3 天余量）
FORCE=0

if [[ "${1:-}" == "--force" ]]; then
  FORCE=1
fi

mkdir -p "$STATE_DIR"

log() {
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"
}

# Prevent overlapping runs
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
  log "Another resign job is already running; skipping."
  exit 0
fi
trap 'rmdir "$LOCK_DIR" 2>/dev/null || true' EXIT

NOW=$(date +%s)
if [[ "$FORCE" -eq 0 && -f "$STAMP_FILE" ]]; then
  LAST=$(cat "$STAMP_FILE" 2>/dev/null || echo 0)
  ELAPSED=$((NOW - LAST))
  if [[ "$ELAPSED" -lt "$MIN_INTERVAL_SECONDS" ]]; then
    REMAINING_HOURS=$(( (MIN_INTERVAL_SECONDS - ELAPSED) / 3600 ))
    log "Skip: last resign was $((ELAPSED / 3600))h ago (~${REMAINING_HOURS}h until next auto-resign)."
    exit 0
  fi
fi

# Check whether the iPhone is currently reachable (USB or same Wi-Fi)
DEVICE_LINE=$(xcrun devicectl list devices 2>/dev/null | grep "$DEVICE_ID" || true)
if [[ -z "$DEVICE_LINE" ]]; then
  log "iPhone ($DEVICE_ID) not visible on USB/Wi-Fi right now; will retry next cycle."
  exit 0
fi

if echo "$DEVICE_LINE" | grep -qi "unavailable"; then
  log "iPhone is currently unavailable (offline/asleep): $DEVICE_LINE"
  exit 0
fi

log "iPhone reachable ($DEVICE_LINE). Rebuilding & re-signing 妞妞音乐..."
cd "$IOS_DIR"
xcodebuild \
  -project FreeMusic.xcodeproj \
  -target FreeMusic \
  -sdk iphoneos \
  -configuration Debug \
  -allowProvisioningUpdates \
  SYMROOT="$IOS_DIR/build" \
  build >/tmp/nn-music-resign-build.log 2>&1

log "Build succeeded. Installing over USB/Wi-Fi to $DEVICE_ID..."
xcrun devicectl device install app --device "$DEVICE_ID" "$APP_PATH"

echo "$NOW" > "$STAMP_FILE"
log "✅ Auto-resign & install succeeded! Valid for another 7 days."

osascript -e 'display notification "妞妞音乐已自动无线续签（有效期重置为 7 天）" with title "妞妞音乐自动续签"' 2>/dev/null || true
