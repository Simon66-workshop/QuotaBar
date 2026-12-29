#!/bin/bash
# Double-click this file. Do not open the .xcodeproj.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="$HERE/QuotaBar"
APP="$HOME/Applications/QuotaBar.app"
BIN="$APP/Contents/MacOS/QuotaBar"
STAMP="$APP/Contents/Resources/.sourcesha"
LOG="$HOME/Library/Logs/QuotaBar-build.log"

mkdir -p "$(dirname "$LOG")"
exec > >(tee -a "$LOG") 2>&1

need_tools() {
  if command -v swiftc >/dev/null 2>&1; then
    return 1
  fi
  return 0
}

if need_tools; then
  osascript -e 'display dialog "第一次需要安装 Apple Command Line Tools（不是 Xcode 应用，大约几分钟）。点确定后按系统提示安装，装完再双击本文件。" buttons {"好"} default button 1 with title "QuotaBar"'
  xcode-select --install || true
  exit 0
fi

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key>
  <string>app.quotabar.mac</string>
  <key>CFBundleName</key>
  <string>QuotaBar</string>
  <key>CFBundleExecutable</key>
  <string>QuotaBar</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleVersion</key>
  <string>47</string>
  <key>CFBundleShortVersionString</key>
  <string>1.8.35</string>
  <key>LSUIElement</key>
  <true/>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSUserNotificationAlertStyle</key>
  <string>alert</string>
</dict>
</plist>
PLIST
echo -n 'APPL????' > "$APP/Contents/PkgInfo"

SHA="$(cat "$SRC"/*.swift | shasum -a 256 | awk '{print $1}')"
OLD="$(cat "$STAMP" 2>/dev/null || true)"
if [[ ! -f "$BIN" || ! -x "$BIN" || "$SHA" != "$OLD" ]]; then
  osascript -e 'display notification "正在编译 QuotaBar 1.8.35…" with title "QuotaBar"'
  SDK="${QUOTABAR_SDK:-$(xcrun --sdk macosx --show-sdk-path)}"
  STAGING="$(mktemp -d "$(dirname "$BIN")/.quotabar-build.XXXXXXXX")"
  trap 'rm -rf -- "$STAGING"' EXIT
  TMPDIR=/tmp swiftc -parse-as-library -O -target arm64-apple-macos14.0 -sdk "$SDK" \
    "$SRC"/*.swift \
    -o "$STAGING/QuotaBar" \
    -framework AppKit \
    -framework SwiftUI \
    -framework Combine \
    -framework UserNotifications \
    -framework Security \
    -framework CryptoKit \
    -framework IOKit \
    -framework DiskArbitration \
    -lsqlite3
  chmod +x "$STAGING/QuotaBar"
  if [[ -d "$BIN" && ! -L "$BIN" ]]; then
    printf 'Executable path is a directory: %s\n' "$BIN" >&2
    exit 1
  fi
  mv -fh -- "$STAGING/QuotaBar" "$BIN"
  echo "$SHA" > "$STAMP"
fi

xattr -dr com.apple.quarantine "$APP" "$HERE" 2>/dev/null || true
/usr/bin/python3 - "$BIN" <<'PY'
import ctypes
import os
import signal
import subprocess
import sys

libproc = ctypes.CDLL("/usr/lib/libproc.dylib")
proc_pidpath = libproc.proc_pidpath
proc_pidpath.argtypes = (ctypes.c_int, ctypes.c_void_p, ctypes.c_uint32)
proc_pidpath.restype = ctypes.c_int

expected_path = os.fsencode(os.path.realpath(sys.argv[1]))
path = ctypes.create_string_buffer(4096)  # PROC_PIDPATHINFO_MAXSIZE
for pid_text in subprocess.check_output(["/bin/ps", "-ax", "-o", "pid="]).split():
    pid = int(pid_text)
    if proc_pidpath(pid, path, len(path)) > 0 and path.value == expected_path:
        try:
            os.kill(pid, signal.SIGTERM)
        except OSError:
            pass
PY
sleep 0.2
open "$APP"

osascript -e 'display notification "已出现在屏幕右上角 · G 为共享池 · Codex / GO / 磁盘" with title "QuotaBar 1.8.35"' || true
exit 0
