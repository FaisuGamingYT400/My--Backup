#!/data/data/com.termux/files/usr/bin/bash
# My Backup 1.0 - first public release. Backup format 1: newer app versions must keep reading it.
set -Eeuo pipefail

OLD="$HOME/MyBackup"
NEW="$HOME/MyBackup_v1"
SDK_DIR="$HOME/android-sdk"
GRADLE="$HOME/gradle-8.9/bin/gradle"
AAPT2="$(command -v aapt2 || true)"
DEST="/sdcard/Download/My_Backup-v1.0.apk"
die() { echo "[ERROR] $*"; exit 1; }

# ============================================================
# GOOGLE DRIVE FINAL RELEASE BACKUP
# Secrets are NOT stored in this script. They live in:
#   signing password : $HOME/.mybackup-keys/signing.env   (chmod 600)
#   signing key      : $HOME/.mybackup-keys/mybackup-release.p12
#   Drive token      : rclone's private config (rclone config file)
#
# RECOVERY (new phone / Termux reset):
#   1. mkdir -p ~/.mybackup-keys && chmod 700 ~/.mybackup-keys
#   2. Copy your OFFLINE copy of mybackup-release.p12, signing.env and
#      mybackup-release.sha256 into ~/.mybackup-keys/
#   3. Restore the $HOME/MyBackup base project (this script needs it).
#   4. pkg install rclone && rclone config   (remote name: gdrive), then
#      rclone copy gdrive:My_Backup/FINAL ~/MyBackup_Download
#   Without the original .p12 AND its password, updates cannot be signed.
# ============================================================
SECRETS="$HOME/.mybackup-keys/signing.env"
DRIVE_REMOTE="${MB_DRIVE_REMOTE:-gdrive}"
DRIVE_DIR="${MB_DRIVE_DIR:-My_Backup}"
ROLLBACK_KEEP="${MB_ROLLBACK_KEEP:-3}"      # dated old releases kept on Drive (0 = none)
FINAL_SCRIPT_NAME="My_Backup_Build.sh"
FINAL_APK_NAME="My_Backup_FINAL.apk"
EXPECTED_PKG="com.faisu.mybackup"
SELF="$(readlink -f "${BASH_SOURCE[0]}")"
RC_OPTS=(--retries 3 --low-level-retries 5 --contimeout 30s --timeout 120s)

WORK=""
STAGE=""          # Drive staging folder of the current attempt
ROLLED=""         # Drive folder holding the previous FINAL while we swap

cleanup() {
  local rc=$?
  trap - EXIT INT TERM
  set +e
  restore_previous
  [ -n "$STAGE" ] && rclone purge "$STAGE" >/dev/null 2>&1
  [ -n "$WORK" ] && rm -rf "${WORK:?}"
  exit "$rc"
}
# If a swap was interrupted, put the previous FINAL folder back
restore_previous() {
  [ -n "$ROLLED" ] || return 0
  if rclone moveto "$ROLLED" "$DRIVE_REMOTE:$DRIVE_DIR/FINAL" >/dev/null 2>&1; then
    echo "[INFO] Previous FINAL release restored on Drive."
  else
    echo "[ERROR] Could not restore FINAL automatically. If FINAL is missing, your previous release is in: $ROLLED"
  fi
  ROLLED=""
}

ask_release_mode() {
  local answer
  echo
  echo "MY BACKUP — RELEASE BACKUP"
  echo
  echo "Do you want to save this build as the FINAL backup"
  echo "on your Google Drive?"
  echo
  echo "[ YES ] Upload and replace existing FINAL files"
  echo "[ NO  ] Testing build — do not modify Google Drive"
  echo
  if [ ! -t 0 ]; then
    echo "[INFO] No interactive terminal: treating this as NO (testing build)."
    RELEASE=NO; return 0
  fi
  while true; do
    read -rp "Select YES or NO: " answer || die "No answer given"
    case "${answer,,}" in
      yes) RELEASE=YES; return 0 ;;
      no|n) RELEASE=NO; return 0 ;;
      *) echo "Please type YES or NO." ;;
    esac
  done
}

drive_ready() {
  if ! command -v rclone >/dev/null 2>&1; then
    echo "[ERROR] rclone is not installed. Run:  pkg install rclone   then:  rclone config"
    return 1
  fi
  if ! rclone listremotes 2>/dev/null | grep -Fxq "$DRIVE_REMOTE:"; then
    echo "[ERROR] Google Drive is not connected: no rclone remote named '$DRIVE_REMOTE'."
    echo "        Run:  rclone config   (New remote, name '$DRIVE_REMOTE', type 'drive')"
    return 1
  fi
  local conf; conf="$(rclone config file 2>/dev/null | tail -n1)"
  case "$conf" in
    /sdcard/*|/storage/*) echo "[ERROR] rclone config is in public storage ($conf). Move it into Termux private storage."; return 1 ;;
  esac
  if [ -f "$conf" ]; then chmod 600 "$conf"; fi
  return 0
}

# Refuse to upload a script that carries a password, private key or token
script_is_clean() {
  local file="$1"
  if [ -n "${MB_PW:-}" ] && grep -qF -f <(printf '%s\n' "$MB_PW") "$file"; then
    echo "[ERROR] The build script contains the signing password. Upload blocked."; return 1
  fi
  if grep -qE "^[[:space:]]*(export[[:space:]]+)?MB_(OLD_)?PW=[\"']?[A-Za-z0-9]" "$file"; then
    echo "[ERROR] The build script assigns a plaintext password. Upload blocked."; return 1
  fi
  if grep -qE -e '-----BEGIN [A-Z ]*PRIVATE KEY' -e 'ghp_[A-Za-z0-9]{36}' -e 'github_pat_[A-Za-z0-9_]{40}' \
       -e '"refresh_token"[[:space:]]*:[[:space:]]*"[^"]{20}' "$file"; then
    echo "[ERROR] The build script contains a private key or access token. Upload blocked."; return 1
  fi
  return 0
}

local_sha()  { sha256sum "$1" | cut -d' ' -f1; }
# Downloads the Drive copy and hashes it, so the check covers the real content
remote_sha() { rclone cat "$1" "${RC_OPTS[@]}" | sha256sum | cut -d' ' -f1; }

verify_folder() {
  local folder="$1" name got
  for name in "$FINAL_APK_NAME" "$FINAL_SCRIPT_NAME"; do
    got="$(remote_sha "$folder/$name")" || { echo "[ERROR] Could not read back $name from Drive"; return 1; }
    [ "$got" = "$(local_sha "$WORK/$name")" ] || { echo "[ERROR] Checksum mismatch: $name"; return 1; }
    echo "[OK] SHA-256 verified: $name"
  done
}

# Called inside "if", where set -e is off: every step checks its own result
publish_once() {
  local root="$DRIVE_REMOTE:$DRIVE_DIR" stamp listing finals name old
  stamp="$(date +%Y%m%d-%H%M%S)-$$"
  rclone mkdir "$root" "${RC_OPTS[@]}" || { echo "[ERROR] Cannot reach Google Drive (network or authorization). Try: rclone config reconnect $DRIVE_REMOTE:"; return 1; }

  STAGE="$root/STAGING/$stamp"
  for name in "$FINAL_APK_NAME" "$FINAL_SCRIPT_NAME"; do
    echo "[INFO] Uploading to staging: $name"
    rclone copyto "$WORK/$name" "$STAGE/$name" "${RC_OPTS[@]}" || { echo "[ERROR] Upload failed: $name"; return 1; }
  done
  verify_folder "$STAGE" || return 1

  listing="$(rclone lsf --dirs-only "$root" "${RC_OPTS[@]}")" || { echo "[ERROR] Cannot list the Drive folder"; return 1; }
  finals="$(printf '%s\n' "$listing" | grep -cx 'FINAL/')"
  if [ "$finals" -gt 1 ]; then
    echo "[ERROR] Drive has $finals folders named FINAL inside $DRIVE_DIR. Keep one, then retry."; return 1
  fi
  if [ "$finals" -eq 1 ]; then
    ROLLED="$root/ROLLBACK/$stamp"
    rclone moveto "$root/FINAL" "$ROLLED" "${RC_OPTS[@]}" || { echo "[ERROR] Could not set the previous FINAL aside"; restore_previous; return 1; }
  fi
  if ! rclone moveto "$STAGE" "$root/FINAL" "${RC_OPTS[@]}" || ! verify_folder "$root/FINAL"; then
    echo "[ERROR] Promotion to FINAL failed."
    rclone moveto "$root/FINAL" "$root/STAGING/$stamp-failed" >/dev/null 2>&1
    restore_previous
    return 1
  fi
  old="$ROLLED"; ROLLED=""; STAGE=""

  # Housekeeping: failures here do not affect the new release
  if [ -n "$old" ] && [ "$ROLLBACK_KEEP" -eq 0 ]; then
    rclone purge "$old" >/dev/null 2>&1 || echo "[WARN] Could not remove $old"
  elif [ "$ROLLBACK_KEEP" -gt 0 ]; then
    rclone lsf --dirs-only "$root/ROLLBACK" 2>/dev/null \
      | grep -E '^[0-9]{8}-[0-9]{6}-[0-9]+/$' | sort -r | tail -n +$((ROLLBACK_KEEP + 1)) \
      | while IFS= read -r name; do rclone purge "$root/ROLLBACK/${name%/}" >/dev/null 2>&1; done
  fi
  return 0
}

publish_release() {
  local answer
  script_is_clean "$WORK/$FINAL_SCRIPT_NAME" || return 1
  bash -n "$WORK/$FINAL_SCRIPT_NAME" || { echo "[ERROR] Build script failed the syntax check"; return 1; }
  cp -f "$APK" "$WORK/$FINAL_APK_NAME" || return 1
  [ -s "$WORK/$FINAL_APK_NAME" ] || return 1
  while true; do
    if drive_ready && publish_once; then return 0; fi
    if [ -n "$STAGE" ]; then rclone purge "$STAGE" >/dev/null 2>&1; STAGE=""; fi
    echo "[ERROR] Google Drive backup did not complete."
    [ -t 0 ] || return 1
    read -rp "Retry upload? (YES/NO): " answer || return 1
    [ "${answer,,}" = "yes" ] || return 1
  done
}

# bash My_Backup_Build.sh download   -> fetch the FINAL files, no build
download_final() {
  local out="$HOME/MyBackup_Download/$(date +%Y%m%d-%H%M%S)" name
  drive_ready || die "Cannot download without Google Drive"
  mkdir -p "$out"
  for name in "$FINAL_APK_NAME" "$FINAL_SCRIPT_NAME"; do
    rclone copyto "$DRIVE_REMOTE:$DRIVE_DIR/FINAL/$name" "$out/$name" "${RC_OPTS[@]}" && [ -s "$out/$name" ] \
      || die "Download failed: $name"
    echo "[OK] Downloaded: $out/$name"
  done
  if cp -f "$out/$FINAL_APK_NAME" "/sdcard/Download/$FINAL_APK_NAME" 2>/dev/null; then
    echo "[OK] APK copy for install: /sdcard/Download/$FINAL_APK_NAME"
  fi
  echo "[INFO] Your current script and signing key were not changed."
}

case "${1:-}" in
  "") ;;
  download) download_final; exit 0 ;;
  *) die "Unknown option '$1'. Use no option to build, or: download" ;;
esac

ask_release_mode
if [ "$RELEASE" = YES ]; then
  [[ "$ROLLBACK_KEEP" =~ ^[0-9]+$ ]] || die "MB_ROLLBACK_KEEP must be a number"
  [ -f "$SELF" ] || die "Build script file not found: run it as  bash /path/to/My_Backup_Build.sh"
  WORK="$(mktemp -d)"
  chmod 700 "$WORK"
  trap cleanup EXIT
  trap 'exit 130' INT TERM
  # Snapshot now, so the uploaded script is exactly the one that built the APK
  cp "$SELF" "$WORK/$FINAL_SCRIPT_NAME"
  echo "[INFO] FINAL release selected. Upload happens only after all checks pass."
  drive_ready || echo "[WARN] Build will continue, but fix Drive before the upload step."
else
  echo "[INFO] Testing build: Google Drive will not be touched."
fi

[ -d "$OLD/app/src/main" ] || die "Old project not found: $OLD"
[ -x "$GRADLE" ] || die "Gradle 8.9 missing"
[ -n "$AAPT2" ] || die "Run: pkg install aapt2"

rm -rf "$NEW"
cp -r "$OLD" "$NEW"
rm -rf "$NEW/app/build" "$NEW/app/src/main"

G="$NEW/app/build.gradle"
[ -f "$G" ] || G="$NEW/app/build.gradle.kts"
[ -f "$G" ] || die "app/build.gradle not found"
OLDMAN="$OLD/app/src/main/AndroidManifest.xml"
printf '\nandroid { defaultConfig { versionCode = 100; versionName = "1.0" } }\n' >> "$G"

PKG="$(sed -nE "s/^[[:space:]]*namespace[[:space:]=(]*[\"']([A-Za-z0-9_.]+)[\"'].*/\1/p" "$G" | head -n1)"
if [ -z "$PKG" ]; then
  PKG="$(sed -nE 's/.*package="([A-Za-z0-9_.]+)".*/\1/p' "$OLDMAN" | head -n1)"
  [ -n "$PKG" ] || die "Package name not found"
  printf '\nandroid { namespace = "%s" }\n' "$PKG" >> "$G"
fi
echo "[INFO] Package: $PKG"

# ---------- signing with our own release key ----------
if [[ "$G" == *.kts ]]; then
cat >> "$G" <<'KTS'

android {
  signingConfigs { create("mb") { storeFile = file(System.getenv("MB_KS")); storePassword = System.getenv("MB_PW"); keyAlias = "mybackup"; keyPassword = System.getenv("MB_PW") } }
  buildTypes { getByName("release") { signingConfig = signingConfigs.getByName("mb"); isDebuggable = false; isMinifyEnabled = false } }
}
KTS
else
cat >> "$G" <<'GRADLE'

android {
  signingConfigs { mb { storeFile file(System.getenv("MB_KS")); storePassword System.getenv("MB_PW"); keyAlias "mybackup"; keyPassword System.getenv("MB_PW") } }
  buildTypes { release { signingConfig signingConfigs.mb; debuggable false; minifyEnabled false } }
}
GRADLE
fi

# ---------- security: build must not be debuggable ----------
if [[ "$G" == *.kts ]]; then
  printf '\nandroid { buildTypes { getByName("release") { isDebuggable = false; isJniDebuggable = false } } }\n' >> "$G"
else
  printf '\nandroid { buildTypes { release { debuggable false; jniDebuggable false } } }\n' >> "$G"
fi

M="$NEW/app/src/main"
J="$M/java/$(echo "$PKG" | tr . /)"
R="$M/res"
mkdir -p "$J" "$R/drawable" "$R/drawable-nodpi" "$R/values"

# ---------- app icon ----------
ICON="@drawable/app_icon"
mkdir -p "$R/drawable-anydpi-v26" "$R/anim"
base64 -d > "$R/drawable-nodpi/app_logo.png" <<'B64'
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
122p9v/lP/8fEyVu18wchQMAAAAASUVORK5CYII=
B64
cat > "$R/drawable/app_icon.xml" <<'EOF'
<bitmap xmlns:android="http://schemas.android.com/apk/res/android" android:src="@drawable/app_logo"/>
EOF
cat > "$R/drawable-anydpi-v26/app_icon.xml" <<'EOF'
<adaptive-icon xmlns:android="http://schemas.android.com/apk/res/android">
  <background android:drawable="@color/icon_back"/>
  <foreground><inset android:drawable="@drawable/app_logo" android:inset="14%"/></foreground>
</adaptive-icon>
EOF
base64 -d > "$R/drawable-nodpi/dp.png" <<'B64'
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
B64
# ---------- screen slide animations ----------
slide() { # name from to
  printf '<translate xmlns:android="http://schemas.android.com/apk/res/android" android:fromXDelta="%s" android:toXDelta="%s" android:duration="260" android:interpolator="@android:interpolator/decelerate_cubic"/>\n' "$2" "$3" > "$R/anim/$1.xml"
}
slide in_right 100% 0
slide out_left 0 -30%
slide in_left -30% 0
slide out_right 0 100%

# ---------- icons ----------
icon() {
cat > "$R/drawable/$1.xml" <<EOF
<vector xmlns:android="http://schemas.android.com/apk/res/android" android:width="24dp" android:height="24dp" android:viewportWidth="24" android:viewportHeight="24">
  <path android:fillColor="#FFFFFFFF" android:pathData="$2"/>
</vector>
EOF
}
icon ic_home "M10,20v-6h4v6h5v-8h3L12,3 2,12h3v8z"
icon ic_backup "M19.35,10.04C18.67,6.59 15.64,4 12,4 9.11,4 6.6,5.64 5.35,8.04 2.34,8.36 0,10.91 0,14c0,3.31 2.69,6 6,6h13c2.76,0 5,-2.24 5,-5 0,-2.64 -2.05,-4.78 -4.65,-4.96zM14,13v4h-4v-4H7l5,-5 5,5h-3z"
icon ic_history "M13,3c-4.97,0 -9,4.03 -9,9H1l4,4 4,-4H6c0,-3.87 3.13,-7 7,-7s7,3.13 7,7 -3.13,7 -7,7c-1.93,0 -3.68,-0.79 -4.94,-2.06l-1.42,1.42C8.27,19.99 10.51,21 13,21c4.97,0 9,-4.03 9,-9s-4.03,-9 -9,-9zM12,8v5l4.3,2.5 0.7,-1.2 -3.5,-2.1V8z"
icon ic_settings "M3,17v2h6v-2H3zM3,5v2h10V5H3zM13,21v-2h8v-2h-8v-2h-2v6h2zM7,9v2H3v2h4v2h2V9H7zM21,13v-2H11v2h10zM15,9h2V7h4V5h-4V3h-2v6z"
icon ic_apps "M4,8h4V4H4zM10,20h4v-4h-4zM4,20h4v-4H4zM4,14h4v-4H4zM10,14h4v-4h-4zM16,4v4h4V4zM10,8h4V4h-4zM16,14h4v-4h-4zM16,20h4v-4h-4z"
icon ic_sms "M20,2H4c-1.1,0 -2,0.9 -2,2v18l4,-4h14c1.1,0 2,-0.9 2,-2V4c0,-1.1 -0.9,-2 -2,-2z"
icon ic_contact "M12,12c2.21,0 4,-1.79 4,-4s-1.79,-4 -4,-4 -4,1.79 -4,4 1.79,4 4,4zM12,14c-2.67,0 -8,1.34 -8,4v2h16v-2c0,-2.66 -5.33,-4 -8,-4z"
icon ic_call "M6.62,10.79c1.44,2.83 3.76,5.14 6.59,6.59l2.2,-2.2c0.27,-0.27 0.67,-0.36 1.02,-0.24 1.12,0.37 2.33,0.57 3.57,0.57 0.55,0 1,0.45 1,1V20c0,0.55 -0.45,1 -1,1C10.61,21 3,13.39 3,4c0,-0.55 0.45,-1 1,-1h3.5c0.55,0 1,0.45 1,1 0,1.25 0.2,2.45 0.57,3.57 0.11,0.35 0.03,0.74 -0.25,1.02z"

icon ic_back "M20,11H7.83l5.59,-5.59L12,4l-8,8 8,8 1.41,-1.41L7.83,13H20v-2z"
icon ic_search "M15.5,14h-0.79l-0.28,-0.27C15.41,12.59 16,11.11 16,9.5 16,5.91 13.09,3 9.5,3S3,5.91 3,9.5 5.91,16 9.5,16c1.61,0 3.09,-0.59 4.23,-1.57l0.27,0.28v0.79l5,4.99L20.49,19l-4.99,-5zM9.5,14C7.01,14 5,11.99 5,9.5S7.01,5 9.5,5 14,7.01 14,9.5 11.99,14 9.5,14z"
icon ic_filter "M10,18h4v-2h-4v2zM3,6v2h18V6H3zM6,13h12v-2H6v2z"
icon ic_select "M3,5h11v2H3zM3,9h11v2H3zM3,13h7v2H3zM21,11.5l-1.5,-1.5 -4.5,4.5 -2,-2 -1.5,1.5 3.5,3.5z"
icon ic_more "M12,8c1.1,0 2,-0.9 2,-2s-0.9,-2 -2,-2 -2,0.9 -2,2 0.9,2 2,2zM12,10c-1.1,0 -2,0.9 -2,2s0.9,2 2,2 2,-0.9 2,-2 -0.9,-2 -2,-2zM12,16c-1.1,0 -2,0.9 -2,2s0.9,2 2,2 2,-0.9 2,-2 -0.9,-2 -2,-2z"
icon ic_refresh "M17.65,6.35C16.2,4.9 14.21,4 12,4c-4.42,0 -7.99,3.58 -7.99,8s3.57,8 7.99,8c3.73,0 6.84,-2.55 7.73,-6h-2.08c-0.82,2.33 -3.04,4 -5.65,4 -3.31,0 -6,-2.69 -6,-6s2.69,-6 6,-6c1.66,0 3.14,0.69 4.22,1.78L13,11h7V4l-2.35,2.35z"
icon ic_folder "M10,4H4c-1.1,0 -2,0.9 -2,2v12c0,1.1 0.9,2 2,2h16c1.1,0 2,-0.9 2,-2V8c0,-1.1 -0.9,-2 -2,-2h-8z"

icon ic_restore "M19.35,10.04C18.67,6.59 15.64,4 12,4 9.11,4 6.6,5.64 5.35,8.04 2.34,8.36 0,10.91 0,14c0,3.31 2.69,6 6,6h13c2.76,0 5,-2.24 5,-5 0,-2.64 -2.05,-4.78 -4.65,-4.96zM17,13l-5,5 -5,-5h3V9h4v4h3z"

icon ic_wifi "M1,9l2,2c4.97,-4.97 13.03,-4.97 18,0l2,-2C16.93,2.93 7.08,2.93 1,9zM9,17l3,3 3,-3c-1.65,-1.66 -4.34,-1.66 -6,0zM5,13l2,2c2.76,-2.76 7.24,-2.76 10,0l2,-2C15.14,9.14 8.87,9.14 5,13z"

{
  echo '<resources>'
  echo '<style name="AppTheme" parent="android:Theme.Material.NoActionBar"><item name="android:windowBackground">@android:color/black</item><item name="android:windowAnimationStyle">@style/Slide</item></style>'
  echo '<style name="Slide" parent="@android:style/Animation.Activity"><item name="android:activityOpenEnterAnimation">@anim/in_right</item><item name="android:activityOpenExitAnimation">@anim/out_left</item><item name="android:activityCloseEnterAnimation">@anim/in_left</item><item name="android:activityCloseExitAnimation">@anim/out_right</item></style>'
  echo '<color name="icon_back">#020F2E</color>'
  style() { # name parent accent background light
    echo "<style name=\"$1\" parent=\"android:$2\"><item name=\"android:colorAccent\">$3</item><item name=\"android:windowBackground\">@color/$4</item><item name=\"android:statusBarColor\">@color/$4</item><item name=\"android:navigationBarColor\">@color/$4</item><item name=\"android:windowLightStatusBar\">$5</item><item name=\"android:windowLightNavigationBar\">$5</item></style>"
  }
  i=0; for c in '#3B82F6' '#FBBF24' '#A78BFA' '#FB7185'; do style D$i Theme.Material.NoActionBar "$c" bg_dark false; i=$((i+1)); done
  i=0; for c in '#0F766E' '#92600A' '#6D28D9' '#BE123C'; do style L$i Theme.Material.Light.NoActionBar "$c" bg_light true; i=$((i+1)); done
  style BW Theme.Material.Light.NoActionBar '#111111' bg_light true
  echo '<color name="bg_dark">#050D1C</color><color name="bg_light">#F3F6F5</color>'
  echo '</resources>'
} > "$R/values/styles.xml"

cat > "$M/AndroidManifest.xml" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<manifest xmlns:android="http://schemas.android.com/apk/res/android">
  <uses-permission android:name="android.permission.QUERY_ALL_PACKAGES"/>
  <uses-permission android:name="android.permission.INTERNET"/>
  <uses-permission android:name="android.permission.ACCESS_NETWORK_STATE"/>
  <uses-permission android:name="android.permission.REQUEST_INSTALL_PACKAGES"/>
  <uses-permission android:name="android.permission.RECEIVE_BOOT_COMPLETED"/>
  <uses-permission android:name="android.permission.FOREGROUND_SERVICE"/>
  <uses-permission android:name="android.permission.FOREGROUND_SERVICE_DATA_SYNC"/>
  <uses-permission android:name="android.permission.POST_NOTIFICATIONS"/>
  <uses-permission android:name="android.permission.WAKE_LOCK"/>
  <uses-permission android:name="android.permission.READ_SMS"/>
  <uses-permission android:name="android.permission.WRITE_SMS"/>
  <uses-permission android:name="android.permission.WRITE_CALL_LOG"/>
  <uses-permission android:name="android.permission.READ_CONTACTS"/>
  <uses-permission android:name="android.permission.READ_CALL_LOG"/>
  <uses-permission android:name="android.permission.WRITE_EXTERNAL_STORAGE" android:maxSdkVersion="28"/>
  <application android:enableOnBackInvokedCallback="false" android:label="My Backup" android:icon="$ICON" android:theme="@style/AppTheme" android:allowBackup="false">
    <activity android:name="$PKG.MainActivity" android:exported="true"
      android:configChanges="orientation|screenSize|smallestScreenSize|screenLayout|uiMode|keyboardHidden">
      <intent-filter>
        <action android:name="android.intent.action.MAIN"/>
        <category android:name="android.intent.category.LAUNCHER"/>
      </intent-filter>
    </activity>
    <activity android:name="$PKG.SetupActivity" android:launchMode="singleTop"/>
    <activity android:name="$PKG.LockActivity" android:exported="false"/>
    <activity android:name="$PKG.WifiActivity" android:configChanges="orientation|screenSize|smallestScreenSize|screenLayout|uiMode|keyboardHidden"/>
    <activity android:name="$PKG.PickActivity" android:configChanges="orientation|screenSize|smallestScreenSize|screenLayout|uiMode|keyboardHidden"/>
    <activity android:name="$PKG.AppsActivity" android:configChanges="orientation|screenSize|smallestScreenSize|screenLayout|uiMode|keyboardHidden"/>
    <activity android:name="$PKG.DetailActivity" android:configChanges="orientation|screenSize|smallestScreenSize|screenLayout|uiMode|keyboardHidden"/>
    <activity android:name="$PKG.ProgressActivity" android:launchMode="singleTop" android:configChanges="orientation|screenSize|smallestScreenSize|screenLayout|uiMode|keyboardHidden"/>
    <service android:name="$PKG.TaskService" android:exported="false" android:foregroundServiceType="dataSync"/>
    <activity android:name="$PKG.PasswordActivity" android:exported="false" android:excludeFromRecents="true" android:theme="@android:style/Theme.Material.Dialog.NoActionBar"/>
    <service android:name="$PKG.UpdateJob" android:exported="false" android:permission="android.permission.BIND_JOB_SERVICE"/>
  </application>
</manifest>
EOF

cat > "$J/MainActivity.java" <<'EOF'
package __PKG__;

import android.Manifest;
import android.app.*;
import android.content.*;
import android.content.pm.*;
import android.content.res.AssetFileDescriptor;
import android.content.res.ColorStateList;
import android.database.Cursor;
import android.graphics.Color;
import android.graphics.Canvas;
import android.graphics.Paint;
import android.graphics.RectF;
import android.graphics.Typeface;
import android.graphics.drawable.*;
import android.net.Uri;
import android.text.TextUtils;
import android.os.*;
import android.provider.*;
import android.view.*;
import android.widget.*;
import java.io.*;
import java.text.SimpleDateFormat;
import java.util.*;
import java.util.zip.*;
import org.json.*;

public class MainActivity extends Activity {
    static int BG, CARD, GREEN, TEXT, MUTED;
    static final String[] TITLES = {"Installed apps", "Messages", "Contacts", "Call logs"};
    static final String[] SUBS = {"APK and app data", "SMS saved as JSON", "Saved as VCF file", "Call history as JSON"};
    static final int[] ICONS = {R.drawable.ic_apps, R.drawable.ic_sms, R.drawable.ic_contact, R.drawable.ic_call};
    static final int[] TINTS = {0xFF4DA3FF, 0xFF4DA3FF, 0xFFB388FF, 0xFFFFB74D};
    static final String[] PERMS = {null, Manifest.permission.READ_SMS, Manifest.permission.READ_CONTACTS, Manifest.permission.READ_CALL_LOG};

    final boolean[] selected = Core.on;
    LinearLayout page, nav;
    SharedPreferences prefs;
    int tab = 0;
    boolean running = false, wifi = false, forceData = false;

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        Core.init(this);
        BG = Core.BG; CARD = Core.CARD; GREEN = Core.BLUE; TEXT = Core.TEXT; MUTED = Core.MUTED;
        if (state != null) tab = state.getInt("tab");
        prefs = getSharedPreferences("mybackup", MODE_PRIVATE);
        Lock.watch(this, state == null);
        final LinearLayout root = column();
        root.setBackgroundColor(BG);
        ScrollView scroll = new ScrollView(this);
        page = column();
        page.setPadding(dp(20), dp(20), dp(20), dp(20));
        scroll.addView(page);
        root.addView(scroll, new LinearLayout.LayoutParams(-1, 0, 1));
        nav = new LinearLayout(this);
                nav.setPadding(dp(6), dp(8), dp(6), dp(8));
        LinearLayout.LayoutParams np = new LinearLayout.LayoutParams(-1, -2);
        np.setMargins(0, 0, 0, 0);
        root.addView(nav, np);
        root.setOnApplyWindowInsetsListener((v, i) -> {
            v.setPadding(i.getSystemWindowInsetLeft(), i.getSystemWindowInsetTop(),
                    i.getSystemWindowInsetRight(), i.getSystemWindowInsetBottom());
            return i;
        });
        setContentView(root);
        // Verify root once at launch. Auto Detect falls back to No Root when access is denied.
        new Thread(() -> {
            String selectedMethod = getSharedPreferences("mybackup", 0).getString("method", "auto");
            boolean granted = !"noroot".equals(selectedMethod) && Core.detectRoot();
            runOnUiThread(() -> {
                Core.rootGranted = granted;
                String method = selectedMethod;
                if ("auto".equals(method)) Core.noRoot = !granted;
                else Core.noRoot = "noroot".equals(method);
                if (Core.noRoot) Core.useNoRootStorage(this);
                show(tab);
                if ("root".equals(method) && !granted) {
                    new AlertDialog.Builder(this, Core.dialogTheme())
                            .setTitle("Root access required")
                            .setMessage("Please allow root access in your root manager to use root features.")
                            .setNegativeButton("Change method", (d, w) -> Method.choose(this))
                            .setPositiveButton("Retry", (d, w) -> verifyRootAccess()).show();
                }
            });
        }).start();
    }

    void verifyRootAccess() {
        new Thread(() -> {
            boolean granted = Core.detectRoot();
            runOnUiThread(() -> {
                Core.rootGranted = granted;
                String method = getSharedPreferences("mybackup", 0).getString("method", "auto");
                if ("auto".equals(method)) Core.noRoot = !granted;
                if (Core.noRoot) Core.useNoRootStorage(this);
                show(tab);
                if (!granted) message("Root access not allowed", "Please allow root access in your root manager, then tap Retry.");
                else Toast.makeText(this, "Root access verified. Root features are unlocked.", Toast.LENGTH_LONG).show();
            });
        }).start();
    }

    View locked;

    @Override
    protected void onActivityResult(int code, int result, Intent data) {
        super.onActivityResult(code, result, data);
        if (code != 9) return;
        if (result == RESULT_OK) locked.setVisibility(View.VISIBLE);
        else finish();
    }

    @Override
    protected void onResume() {
        super.onResume();
        show(tab);
        if (Core.solo > 0 && !Core.busy) run();
    }

    // ---------- UI helpers ----------
    int dp(int v) { return Math.round(v * getResources().getDisplayMetrics().density); }

    LinearLayout column() {
        LinearLayout l = new LinearLayout(this);
        l.setOrientation(LinearLayout.VERTICAL);
        return l;
    }

    GradientDrawable round(int color, int radius) {
        GradientDrawable g = new GradientDrawable();
        g.setColor(color);
        g.setCornerRadius(dp(radius));
        return g;
    }

    TextView text(String s, int size, int color, boolean bold) {
        TextView t = new TextView(this);
        t.setText(s);
        t.setTextSize(size);
        t.setTextColor(color);
        if (bold) t.setTypeface(Typeface.DEFAULT_BOLD);
        return t;
    }

    ImageView icon(int res, int tint) {
        ImageView i = new ImageView(this);
        i.setImageResource(res);
        i.setImageTintList(ColorStateList.valueOf(tint));
        return i;
    }

    void add(View v, int top) {
        LinearLayout.LayoutParams p = new LinearLayout.LayoutParams(-1, -2);
        p.topMargin = dp(top);
        page.addView(v, p);
    }

    LinearLayout card(int res, int tint, String title, String sub, View end) {
        if (Core.look == 2) tint = TEXT;
        LinearLayout row = new LinearLayout(this);
        row.setGravity(Gravity.CENTER_VERTICAL);
        row.setPadding(dp(16), dp(16), dp(16), dp(16));
        row.setBackground(round(CARD, 22));
        ImageView i = new ImageView(this);
        i.setImageDrawable(Art.tile(this, res, tint));
        row.addView(i, new LinearLayout.LayoutParams(dp(42), dp(42)));
        LinearLayout texts = column();
        texts.setPadding(dp(14), 0, dp(8), 0);
        texts.addView(text(title, 17, TEXT, true));
        texts.addView(text(sub, 13, MUTED, false));
        row.addView(texts, new LinearLayout.LayoutParams(0, -2, 1));
        if (end != null) row.addView(end);
        return row;
    }

    TextView button(String label) {
        TextView b = text(label, 16, 0xFFFFFFFF, true);
        b.setGravity(Gravity.CENTER);
        b.setPadding(dp(16), dp(16), dp(16), dp(16));
        b.setTextColor(Core.INK);
        b.setBackground(new RippleDrawable(ColorStateList.valueOf(0x55FFFFFF), round(GREEN, 30), null));
        return b;
    }

    // ---------- screens ----------
    int shown = -1;

    void show(int which) {
        tab = which;
        if (shown != which) {
            shown = which;
            page.setAlpha(0f);
            page.setTranslationY(dp(14));
            page.animate().alpha(1f).translationY(0).setDuration(220).start();
        }
        page.removeAllViews();
        String[] names = {"My Backup", "Backup", "History", "Settings", "Restore"};
        String[] subs = {"Your data, safe on your phone", "Choose what to back up", "Your previous backups", "Options and permissions", "Bring your data back"};
        int side = tab == 0 ? u(23) : dp(20);
        page.setPadding(side, tab == 0 ? u(30) : dp(20), side, dp(16));
        if (tab != 0) {
            add(text(names[tab], 30, TEXT, true), 4);
            add(text(subs[tab], 14, MUTED, false), 2);
            String[] how = {"", "Turn on the items you want, then tap Start backup. You will see a summary first.",
                    "Tap an entry to read what was saved and what failed.",
                    "Change the look, lock the app or pick where backups are saved.",
                    "Pick a type, choose a backup by date, then confirm. Restoring an app replaces its data."};
            TextView note = text(how[tab], 13, MUTED, false);
            note.setPadding(dp(14), dp(10), dp(14), dp(10));
            note.setBackground(round(CARD, 14));
            add(note, 10);
        }
        if (tab == 0) home();
        else if (tab == 1) backupScreen();
        else if (tab == 2) historyScreen();
        else if (tab == 3) settingsScreen();
        else restoreScreen();
        drawNav();
        if (tab != lastTab) { enter(lastTab, tab); lastTab = tab; }
    }

    void drawNav() {
        nav.removeAllViews();
        nav.setBackground(round(Core.NAV, 32));
        String[] names = {"Home", "Backup", "History", "Settings", "Restore"};
        int[] res = {R.drawable.ic_home, R.drawable.ic_backup, R.drawable.ic_history, R.drawable.ic_settings, R.drawable.ic_restore};
        ((LinearLayout.LayoutParams) nav.getLayoutParams()).setMargins(u(16), 0, u(16), u(16));
        for (int n : new int[]{0, 2, 3}) {
            final int index = n;
            LinearLayout item = column();
            item.setGravity(Gravity.CENTER_HORIZONTAL);
            ImageView i = icon(res[n], n == tab ? TEXT : MUTED);
            i.setPadding(dp(16), dp(4), dp(16), dp(4));
                        item.addView(i, new LinearLayout.LayoutParams(dp(56), dp(32)));
            TextView t = text(names[n], 12, n == tab ? TEXT : MUTED, n == tab);
            t.setGravity(Gravity.CENTER);
            t.setSingleLine(true);
            item.addView(t, new LinearLayout.LayoutParams(-1, -2));
            item.setPadding(0, u(8), 0, u(8));
            if (n == tab) item.setBackground(round(Core.CHIP, 28));
            if (Core.look == 3) {
                GradientDrawable box = round(n == tab ? 0xFFF1F5F9 : CARD, 18);
                box.setStroke(dp(1), Core.LINE);
                item.setBackground(box);
                i.setImageTintList(ColorStateList.valueOf(n == tab ? BG : TEXT));
                t.setTextColor(n == tab ? BG : TEXT);
                ((LinearLayout.LayoutParams) nav.getLayoutParams()).setMargins(u(16), 0, u(16), u(8));
            }
            item.setOnClickListener(v -> show(index));
            LinearLayout.LayoutParams np = new LinearLayout.LayoutParams(0, -2, 1);
            np.setMargins(dp(4), 0, dp(4), 0);
            nav.addView(item, np);
        }
    }

    @Override
    protected void onSaveInstanceState(Bundle out) {
        super.onSaveInstanceState(out);
        out.putInt("tab", tab);
    }

    JSONArray history() {
        try { return new JSONArray(prefs.getString("history", "[]")); }
        catch (JSONException e) { return new JSONArray(); }
    }

    void section(String name) {
        TextView t = text(name.toUpperCase(), 13, MUTED, true);
        t.setLetterSpacing(0.12f);
        add(t, 24);
    }

    View link(int res, int tint, String title, String sub, Runnable action) {
        View c = card(res, tint, title, sub, text("›", 26, MUTED, false));
        c.setOnClickListener(v -> action.run());
        add(c, 10);
        return c;
    }

    void openApps(boolean restore) {
        startActivity(new Intent(this, AppsActivity.class).putExtra("restore", restore));
    }

    void press(View v) {
        v.setOnTouchListener((x, e) -> {
            boolean down = e.getAction() == MotionEvent.ACTION_DOWN;
            if (down || e.getAction() == MotionEvent.ACTION_UP || e.getAction() == MotionEvent.ACTION_CANCEL)
                x.animate().scaleX(down ? 0.95f : 1f).scaleY(down ? 0.95f : 1f).setDuration(90).start();
            return false;
        });
    }

    int u(int px) { return Math.round(px * getResources().getDisplayMetrics().widthPixels / 852f); }

    TextView lab(String s, int px, int color, boolean bold) {
        TextView t = text(s, 14, color, bold);
        t.setTextSize(android.util.TypedValue.COMPLEX_UNIT_PX, u(px));
        t.setIncludeFontPadding(false);
        return t;
    }

    int mono(int c) {
        if (Core.look != 2) return c;
        int y = (Color.red(c) * 3 + Color.green(c) * 6 + Color.blue(c)) / 10;
        return Color.argb(Color.alpha(c), y, y, y);
    }

    void gray(ImageView i) {
        if (Core.look != 2) return;
        android.graphics.ColorMatrix m = new android.graphics.ColorMatrix();
        m.setSaturation(0);
        i.setColorFilter(new android.graphics.ColorMatrixColorFilter(m));
    }

    GradientDrawable grad(int radius, int stroke, int... colors) {
        for (int n = 0; n < colors.length; n++) colors[n] = mono(colors[n]);
        stroke = mono(stroke);
        if (Core.look == 3 && stroke != 0) {
            for (int n = 0; n < colors.length; n++) colors[n] = CARD;
            stroke = Core.LINE;
        }
        GradientDrawable g = new GradientDrawable(GradientDrawable.Orientation.TL_BR, colors);
        g.setCornerRadius(u(radius));
        if (stroke != 0) g.setStroke(Math.max(1, u(2)), stroke);
        return g;
    }

    void place(FrameLayout f, View v, int x, int y, int w, int h) {
        FrameLayout.LayoutParams p = new FrameLayout.LayoutParams(w < 0 ? w : u(w), h < 0 ? h : u(h));
        p.leftMargin = u(x);
        p.topMargin = u(y);
        f.addView(v, p);
    }

    void pic(FrameLayout f, int res, int x, int y, int w, int h) {
        ImageView i = new ImageView(this);
        i.setImageResource(res);
        gray(i);
        place(f, i, x, y, w, h);
    }

    void tap(View v, Runnable run) {
        v.setOnClickListener(x -> run.run());
        press(v);
    }

    void block(View v, int h, int top) {
        LinearLayout.LayoutParams p = new LinearLayout.LayoutParams(-1, u(h));
        p.topMargin = u(top);
        page.addView(v, p);
    }

    void heading(int res, String title, Runnable more, int top) {
        FrameLayout f = new FrameLayout(this);
        pic(f, res, 3, 0, 52, 49);
        place(f, lab(title, 33, TEXT, true), 81, 8, -2, -2);
        if (more != null) {
            TextView m = lab("See All  \u203a", 24, Core.look == 2 ? TEXT : 0xFF1EA0FF, true);
            tap(m, more);
            place(f, m, 697, 12, -2, -2);
        }
        block(f, 50, top);
    }

    View card2(int res, int ix, int iy, int iw, int ih, String title, String sub, int h, int from, int to, Runnable run) {
        FrameLayout f = new FrameLayout(this);
        f.setBackground(grad(38, (to & 0x00FFFFFF) | 0x77000000, from, from, to));
        pic(f, res, ix, iy, iw, ih);
        int y = h - 93;
        place(f, lab(title, 29, -1, true), 50, y, -2, -2);
        place(f, lab(sub, 22, 0xFFC5CBE8, false), 50, y + 38, -2, -2);
        TextView go = lab("\u203a", 44, -1, true);
        go.setGravity(Gravity.CENTER);
        go.setBackground(grad(30, 0, 0x2EFFFFFF, 0x22FFFFFF));
        place(f, go, 319, h == 209 ? 74 : 65, 58, 58);
        tap(f, run);
        return f;
    }

    void pair(View a, View b, int h, int top) {
        LinearLayout row = new LinearLayout(this);
        row.addView(a, new LinearLayout.LayoutParams(0, -1, 1));
        LinearLayout.LayoutParams p = new LinearLayout.LayoutParams(0, -1, 1);
        p.leftMargin = u(20);
        row.addView(b, p);
        block(row, h, top);
    }

    String space(File dir) {
        StatFs f = new StatFs(dir.getPath());
        return String.format(Locale.US, "%.1f GB free / %.1f GB", f.getAvailableBytes() / 1073741824.0, f.getTotalBytes() / 1073741824.0);
    }

    void soon(String name) { message(name, "This feature is not available yet."); }

    void home() {
        FrameLayout top = new FrameLayout(this);
        ImageView bars = new ImageView(this);
        bars.setImageResource(R.drawable.m_menu);
        bars.setImageTintList(ColorStateList.valueOf(TEXT));
        tap(bars, () -> menu());
        place(top, bars, 13, 10, 50, 40);
        TextView title = lab("", 50, TEXT, true);
        android.text.SpannableString name = new android.text.SpannableString("My Backup");
        name.setSpan(new android.text.style.ForegroundColorSpan(Core.look >= 2 ? GREEN : 0xFF5BE38F), 3, 9, 0);
        title.setText(name);
        place(top, title, 138, 0, -2, -2);
        place(top, lab("Your data, safe on your phone", 24, MUTED, false), 138, 66, -2, -2);
        ImageView dp = new ImageView(this);
        dp.setImageResource(R.drawable.dp);
        dp.setAlpha(0.65f);
        tap(dp, () -> openChannel());
        place(top, dp, 700, 0, 84, 84);
        TextView subscribe = lab("Subscribe", 24, -1, true);
        subscribe.setGravity(Gravity.CENTER);
        subscribe.setBackground(round(0x998A120C, 24));
        subscribe.setAlpha(0.8f);
        tap(subscribe, () -> openChannel());
        place(top, subscribe, 672, 92, 140 - 6, 42);
        block(top, 138, 0);

        FrameLayout hero = new FrameLayout(this);
        hero.setBackground(grad(56, (GREEN & 0x00FFFFFF) | 0x88000000, Core.PAL[Core.look][6], 0xFF0A1830, Core.PAL[Core.look][7]));
        pic(hero, R.drawable.m_art, 17, 66, 330, 295);
        View div = new View(this);
        div.setBackgroundColor(0x556B86B8);
        place(hero, div, 364, 88, 2, 228);
        final TextView badge = lab("Checking...", 18, -1, true);
        badge.setGravity(Gravity.CENTER);
        badge.setBackground(grad(30, 0x6634D399, 0xFF0B3B34, 0xFF0A2B2C));
        place(hero, badge, 578, 24, 202, 56);
        final ImageView refresh = icon(R.drawable.ic_refresh, -1);
        refresh.setPadding(u(11), u(11), u(11), u(11));
        refresh.setBackground(round(0x33FFFFFF, 40));
        refresh.setContentDescription("Refresh");
        refresh.setOnClickListener(v -> {
            v.setEnabled(false);
            v.animate().rotationBy(360).setDuration(600).withEndAction(() -> {
                show(tab);
                Toast.makeText(this, "Storage and status updated", Toast.LENGTH_SHORT).show();
            });
        });
        place(hero, refresh, 506, 24, 56, 56);
        final TextView num = lab("0%", 100, -1, true);
        place(hero, num, 417, 78, -2, -2);
        place(hero, lab("Backed Up", 31, 0xFFB9C3E0, true), 417, 176, -2, -2);
        final ProgressBar line = new ProgressBar(this, null, android.R.attr.progressBarStyleHorizontal);
        line.setMax(100);
        line.setProgressTintList(ColorStateList.valueOf(Core.look == 3 ? GREEN : mono(0xFF2EE89B)));
        place(hero, line, 417, 224, 351, 22);
        final TextView count = lab("", 24, 0xFFC5CBE8, false);
        place(hero, count, 417, 266, -2, -2);
        TextView start = lab("\u25b6   Start Backup   \u203a", 30, 0xFF04131F, true);
        start.setGravity(Gravity.CENTER);
        start.setBackground((Core.look == 3 ? grad(40, 0, 0xFF5BC5F8, 0xFFF59E0B) : grad(40, 0, 0xFF1FDDB0, 0xFF7CF08E)));
        tap(start, () -> smartScreen());
        place(hero, start, 417, 312, 357, 78);
        View rule = new View(this);
        rule.setBackgroundColor(0x445E7FB0);
        place(hero, rule, 32, 407, 742, 2);
        View mid = new View(this);
        mid.setBackgroundColor(0x445E7FB0);
        place(hero, mid, 410, 434, 2, 60);
        pic(hero, R.drawable.m_db, 44, 436, 53, 56);
        place(hero, lab("Internal Storage", 21, -1, true), 124, 437, -2, -2);
        place(hero, lab(space(Environment.getExternalStorageDirectory()), 20, 0xFFB9C3E0, false), 124, 469, -2, -2);
        File[] ext = getExternalFilesDirs(null);
        pic(hero, R.drawable.m_sd, 460, 435, 50, 57);
        place(hero, lab("SD Card", 21, -1, true), 537, 437, -2, -2);
        place(hero, lab(ext.length > 1 && ext[1] != null ? space(ext[1]) : "Not inserted", 20, 0xFFB9C3E0, false), 537, 469, -2, -2);
        block(hero, 526, 28);

        heading(R.drawable.m_layers, "Backup Options", () -> show(1), 37);
        pair(card2(R.drawable.m_smart, 48, 23, 85, 83, "Smart Backup", "All apps + data", 209, 0xFF092247, 0xFF0870C4, () -> smartScreen()),
             card2(R.drawable.m_custom, 51, 25, 74, 76, "Custom Backup", "Apps, data, Wi-Fi", 209, 0xFF15184C, 0xFF52269E, () -> show(1)), 209, 21);
        heading(R.drawable.m_hist, "Restore", () -> show(4), 37);
        pair(card2(R.drawable.m_center, 58, 22, 70, 67, "Restore All", "All apps + data", 188, 0xFF152C24, 0xFF23834A, () -> askRestoreAll()),
             card2(R.drawable.m_full, 48, 22, 72, 66, "Custom Restore", "Pick what you need", 188, 0xFF221D1C, 0xFF89601F, () -> show(4)), 188, 10);
        heading(R.drawable.m_wrench, "Tools", null, 23);

        LinearLayout tools = new LinearLayout(this);
        int[] res = {R.drawable.m_trash, R.drawable.m_log, R.drawable.m_hist};
        int[] tint = {0xFF12234A, 0xFF0B2E33, 0xFF1D1A45};
        String[] names = {"Delete\nBackup", "Backup\nLog", "Backup\nFolder"};
        Runnable[] runs = {() -> deleteScreen(), () -> show(2), () -> browse("/data/media/0")};
        for (int n = 0; n < 3; n++) {
            FrameLayout f = new FrameLayout(this);
            f.setBackground(grad(32, 0x444F7BD0, tint[n], 0xFF0A1530));
            pic(f, res[n], 101, 15, 54, 51);
            TextView t = lab(names[n], 20, -1, true);
            t.setGravity(Gravity.CENTER);
            place(f, t, 0, 76, -1, -2);
            tap(f, runs[n]);
            LinearLayout.LayoutParams p = new LinearLayout.LayoutParams(0, -1, 1);
            if (n > 0) p.leftMargin = u(19);
            tools.addView(f, p);
        }
        block(tools, 134, 8);
        setupCheckCard();
        Community.attach(new LinearLayout(this), this);   // not shown on Home

        new Thread(() -> {
            int total = 0, done = 0;
            boolean ok = true;
            try {
                Map<String, List<String>> saved = Core.backups();
                for (ApplicationInfo a : apps())
                    if ((a.flags & ApplicationInfo.FLAG_SYSTEM) == 0) {
                        total++;
                        if (saved.containsKey(a.packageName)) done++;
                    }
            } catch (Exception e) { ok = false; }
            final boolean good = ok;
            final int t = total, d = done;
            runOnUiThread(() -> {
                int pct = t == 0 ? 0 : d * 100 / t;
                num.setText(pct + "%");
                line.setProgress(pct);
                badge.setText(!good ? "!  Root Needed" : pct >= 80 ? "\u2713  Protected" : "!  Needs Attention");
                count.setText(good ? d + " of " + t + " apps saved" : "Allow root access");
            });
        }).start();
    }

    void setupCheckCard() {
        section("Setup Check");
        LinearLayout box = column();
        box.setPadding(dp(14), dp(12), dp(14), dp(12));
        box.setBackground(round(CARD, 18));
        LinearLayout top = new LinearLayout(this);
        top.setGravity(Gravity.CENTER_VERTICAL);
        TextView dot = text("●", 12, 0xFF39BDF8, true);
        top.addView(dot);
        TextView state = text("  Checking access…", 14, TEXT, true);
        top.addView(state, new LinearLayout.LayoutParams(0, -2, 1));
        TextView methodTag = text("AUTO", 10, 0xFF8EDBFF, true);
        methodTag.setPadding(dp(9), dp(5), dp(9), dp(5));
        methodTag.setBackground(round(0x2239BDF8, 20));
        top.addView(methodTag);
        box.addView(top);
        TextView detail = text("Checking root permission and available features.", 12, MUTED, false);
        LinearLayout.LayoutParams dl = new LinearLayout.LayoutParams(-1, -2);
        dl.topMargin = dp(5); box.addView(detail, dl);
        TextView change = text("Change method  ›", 13, 0xFF55C7F5, true);
        LinearLayout.LayoutParams cl = new LinearLayout.LayoutParams(-1, -2);
        cl.topMargin = dp(9); box.addView(change, cl);
        Runnable update = () -> {
            String method = prefs.getString("method", "auto");
            String mode = Core.noRoot ? "WITHOUT ROOT" : (Core.rootGranted ? "ROOT VERIFIED" : "ROOT ACCESS NEEDED");
            state.setText("  " + mode);
            methodTag.setText("auto".equals(method) ? "AUTO" : "root".equals(method) ? "ROOT" : "NO ROOT");
            methodTag.setTextColor(Core.noRoot ? 0xFFB8D8E8 : Core.rootGranted ? 0xFF8BE3B1 : 0xFFFFC58A);
            methodTag.setBackground(round(Core.noRoot ? 0x2239BDF8 : Core.rootGranted ? 0x2222C55E : 0x22F59E0B, 20));
            detail.setText(Core.noRoot
                    ? "APK backup and non-root tools are available. App data and protected features need root."
                    : Core.rootGranted ? "Root permission verified. Root-supported features are unlocked."
                    : "Please allow root access in your root manager to unlock protected features.");
            change.setText(!Core.noRoot && !Core.rootGranted ? "Retry root access  ·  Change method  ›" : "Change method  ›");
        };
        update.run();
        change.setOnClickListener(v -> {
            if (!Core.noRoot && !Core.rootGranted) {
                new AlertDialog.Builder(this, Core.dialogTheme()).setTitle("Root permission needed")
                        .setMessage("Allow My Backup in your root manager. Then tap Retry to verify access.")
                        .setNegativeButton("Change method", (d, w) -> Method.choose(this))
                        .setPositiveButton("Retry", (d, w) -> verifyRootAccess()).show();
            } else Method.choose(this);
        });
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(-1, -2);
        lp.topMargin = dp(8); page.addView(box, lp);
    }

    Dialog sheet(LinearLayout body, boolean side) {
        final Swipe closeSwipe = new Swipe();
        final ScrollView sc = new ScrollView(this);
        Dialog d = new Dialog(this, Core.dark ? android.R.style.Theme_Material_NoActionBar : android.R.style.Theme_Material_Light_NoActionBar) {
            private boolean closing;

            @Override
            public void dismiss() {
                if (!side || closing || !isShowing()) { if (!closing) super.dismiss(); return; }
                closing = true;
                dim(getWindow(), 0.6f, 0f);
                sc.animate().translationX(-u(620)).setDuration(anim() == 3 ? 0 : 380)
                        .setInterpolator(new android.view.animation.PathInterpolator(0.4f, 0f, 0.2f, 1f))
                        .withEndAction(() -> { try { super.dismiss(); } catch (Exception ignored) { } });
            }

            @Override
            public boolean dispatchTouchEvent(MotionEvent e) {
                if (side && closeSwipe.hit(getContext(), e, -1)) { dismiss(); return true; }
                return super.dispatchTouchEvent(e);
            }
        };
        sc.setFillViewport(true);
        sc.setFitsSystemWindows(true);
        sc.setBackgroundColor(BG);
        body.setPadding(dp(18), dp(18), dp(18), dp(18));
        sc.addView(body);
        d.setContentView(sc);
        d.show();
        if (side) {
            d.getWindow().setLayout(u(620), -1);
            d.getWindow().setGravity(Gravity.LEFT);
            d.getWindow().addFlags(WindowManager.LayoutParams.FLAG_DIM_BEHIND);
            d.getWindow().setWindowAnimations(0);
            dim(d.getWindow(), 0f, 0.6f);
            sc.setTranslationX(-u(620));
            sc.animate().translationX(0).setDuration(anim() == 3 ? 0 : 480)
                    .setInterpolator(new android.view.animation.PathInterpolator(0.2f, 0f, 0f, 1f));
        } else {
            rise(body);
        }
        return d;
    }

    void dim(final Window w, float from, float to) {
        android.animation.ValueAnimator a = android.animation.ValueAnimator.ofFloat(from, to);
        a.addUpdateListener(x -> w.setDimAmount((Float) x.getAnimatedValue()));
        a.setDuration(anim() == 3 ? 0 : 420);
        a.start();
    }

    /** items move up into place one after another (movement only, no fading) */
    void rise(ViewGroup box) {
        if (anim() == 3) return;
        for (int n = 0; n < box.getChildCount(); n++) {
            View v = box.getChildAt(n);
            v.setTranslationY(dp(70));
            v.animate().translationY(0).setStartDelay(Math.min(n, 8) * 55L).setDuration(420)
                    .setInterpolator(new android.view.animation.DecelerateInterpolator(1.8f));
        }
    }

    int lastTab = -1;
    static final String[] ANIMS = {"Slide", "Rise", "Zoom", "None"};

    int anim() { return getSharedPreferences("mybackup", 0).getInt("anim", 0); }

    /** movement when the tab changes, in the style picked in Settings */
    void enter(int from, int to) {
        int style = anim();
        if (style == 3) return;
        android.view.animation.Interpolator smooth = new android.view.animation.PathInterpolator(0.2f, 0f, 0f, 1f);
        if (style == 0) {
            int[] order = {0, 1, 3, 4, 2};   // Home, Backup, History, Settings, Restore
            int side = from < 0 || order[to] > order[from] ? 1 : -1;
            page.setTranslationX(side * getResources().getDisplayMetrics().widthPixels * 0.6f);
            page.animate().translationX(0).setDuration(480).setInterpolator(smooth);
        } else if (style == 1) {
            rise(page);
        } else {
            page.setPivotX(getResources().getDisplayMetrics().widthPixels / 2f);
            page.setPivotY(dp(200));
            page.setScaleX(0.85f);
            page.setScaleY(0.85f);
            page.animate().scaleX(1).scaleY(1).setDuration(420)
                    .setInterpolator(new android.view.animation.OvershootInterpolator(1.4f));
        }
    }

    void gap(LinearLayout box, View v, int top) {
        LinearLayout.LayoutParams p = new LinearLayout.LayoutParams(-1, -2);
        p.topMargin = dp(top);
        box.addView(v, p);
    }

    View banner(String title, String sub) {
        LinearLayout b = column();
        b.setPadding(dp(22), dp(24), dp(22), dp(24));
        b.setBackground(grad(48, 0x8838D6C8, 0xFF067068, 0xFF0A3A70, 0xFF322680));
        ImageView i = new ImageView(this);
        i.setImageResource(R.drawable.m_art);
        gray(i);
        b.addView(i, new LinearLayout.LayoutParams(-1, dp(140)));
        TextView t = text(title, 26, -1, true);
        t.setGravity(Gravity.CENTER);
        b.addView(t);
        TextView x = text(sub, 14, 0xFFD5E6FF, false);
        x.setGravity(Gravity.CENTER);
        b.addView(x);
        return b;
    }

    void smartScreen() {
        if (!rootReady()) { rootRequired(); return; }
        final List<String> list = new ArrayList<>();
        long bytes = 0;
        for (ApplicationInfo a : apps())
            if ((a.flags & ApplicationInfo.FLAG_SYSTEM) == 0 && !a.packageName.equals(getPackageName())) {
                list.add(a.packageName);
                bytes += new File(a.sourceDir).length();
                if (a.splitSourceDirs != null) for (String f : a.splitSourceDirs) bytes += new File(f).length();
            }
        LinearLayout box = column();
        gap(box, banner("Smart Backup", "Everything below will be backed up"), 0);
        gap(box, card(R.drawable.ic_apps, 0xFF4DA3FF, list.size() + " apps", "APK " + Core.size(bytes) + " + app data", null), 14);
        gap(box, card(R.drawable.ic_sms, 0xFF22B573, "Messages", "All SMS", null), 8);
        gap(box, card(R.drawable.ic_contact, 0xFFC084FC, "Contacts", "Phone contacts", null), 8);
        gap(box, card(R.drawable.ic_call, 0xFFFFB74D, "Call logs", "Call history", null), 8);
        gap(box, card(R.drawable.ic_wifi, 0xFF22D3EE, "Wi-Fi", "Saved networks and passwords", null), 8);
        gap(box, text("Saved to: " + Core.nice(Core.base), 13, MUTED, false), 14);
        TextView go = button("Start Backup");
        gap(box, go, 14);
        final Dialog d = sheet(box, false);
        go.setOnClickListener(v -> {
            d.dismiss();
            Core.picked.clear();
            Core.picked.addAll(list);
            selected[1] = selected[2] = selected[3] = true;
            Core.only[1] = Core.only[2] = Core.only[3] = null;
            pickAllWifi();
            forceData = true;
            start();
        });
    }

    void askRestoreAll() {
        if (!rootReady()) { rootRequired(); return; }
        new AlertDialog.Builder(this, Core.dialogTheme())
                .setTitle("Restore everything?")
                .setMessage("All backed up apps and data will be restored. Current data of those apps will be replaced.")
                .setNegativeButton("Cancel", null)
                .setPositiveButton("Restore All", (d, w) -> restorePermission(5, Core.base)).show();
    }

    // ---------- themes ----------
    void themeScreen() {
        LinearLayout box = column();
        gap(box, text("Themes", 26, TEXT, true), 0);
        final Dialog[] d = new Dialog[1];
        for (int n = 0; n < 4; n++) {
            final int k = n;
            int[] x = Core.PAL[n];
            LinearLayout c = column();
            c.setPadding(dp(16), dp(14), dp(16), dp(14));
            GradientDrawable bg = round(x[0], 18);
            bg.setStroke(dp(n == Core.look ? 3 : 1), n == Core.look ? GREEN : x[3]);
            c.setBackground(bg);
            c.addView(text(Core.THEMES[n] + (n == Core.look ? "  \u2713" : ""), 17, x[4], true));
            View strip = new View(this);
            strip.setBackground(grad(20, 0, x[6], x[7]));
            gap(c, strip, 8);
            strip.getLayoutParams().height = dp(34);
            TextView sample = text("Sample card", 13, x[5], false);
            sample.setPadding(dp(10), dp(8), dp(10), dp(8));
            sample.setBackground(round(x[1], 10));
            gap(c, sample, 8);
            c.setOnClickListener(v -> { prefs.edit().putInt("look", k).apply(); d[0].dismiss(); recreate(); });
            gap(box, c, 12);
        }
        if (Core.look < 2) gap(box, text("Button colour", 16, TEXT, true), 20);
        int[] shown = {0xFF4C9BFF, 0xFF3DDC84, 0xFFB69CFF, 0xFFF5B942};
        for (int n = 0; n < 4 && Core.look < 2; n++) {
            final int k = n;
            TextView b = text(Core.ACCENTS[n] + (n == prefs.getInt("accent", 0) ? "  \u2713" : ""), 15, 0xFF07101F, true);
            b.setGravity(Gravity.CENTER);
            b.setPadding(0, dp(12), 0, dp(12));
            b.setBackground(round(shown[n], 24));
            b.setOnClickListener(v -> { prefs.edit().putInt("accent", k).apply(); d[0].dismiss(); recreate(); });
            gap(box, b, 8);
        }
        d[0] = sheet(box, false);
    }

    // ---------- verify and update ----------
    void verify() {
        Core.work(this, "Verify backup", status -> {
            String bad = Core.su("cd " + Core.q(Core.apps()) + " || exit 0\n"
                    + "for f in */*/*.tar.gz; do [ -f \"$f\" ] && [ \"$(head -c 6 \"$f\")\" != MBENC1 ] && ! tar -tzf \"$f\" >/dev/null 2>&1 && echo \"$f\"; done\n"
                    + "for f in */*/*.tar; do [ -f \"$f\" ] && [ \"$(head -c 6 \"$f\")\" != MBENC1 ] && ! tar -tf \"$f\" >/dev/null 2>&1 && echo \"$f\"; done\n"
                    + "for f in */*/*.apk; do [ -f \"$f\" ] && ! unzip -l \"$f\" >/dev/null 2>&1 && echo \"$f\"; done; true");
            return bad.isEmpty() ? "No damaged files found." : "Damaged files:\n" + bad;
        }, () -> { });
    }

    void updateBackup() {
        new Thread(() -> {
            try {
                Map<String, List<String>> saved = Core.backups();
                final List<String> changed = new ArrayList<>();
                SimpleDateFormat f = new SimpleDateFormat("yyyy-MM-dd_HH-mm-ss", Locale.US);
                for (ApplicationInfo a : apps()) {
                    List<String> l = saved.get(a.packageName);
                    if (l != null && !a.packageName.equals(getPackageName())
                            && getPackageManager().getPackageInfo(a.packageName, 0).lastUpdateTime > f.parse(l.get(0)).getTime())
                        changed.add(a.packageName);
                }
                runOnUiThread(() -> {
                    if (changed.isEmpty()) { message("Up to date", "No backed up app has been updated."); return; }
                    new AlertDialog.Builder(this, Core.dialogTheme())
                            .setTitle(changed.size() + " apps updated")
                            .setMessage("Back up these apps again with their data?")
                            .setNegativeButton("Cancel", null)
                            .setPositiveButton("Back up", (d, w) -> {
                                Core.picked.clear();
                                Core.picked.addAll(changed);
                                Core.wifiPicked.clear();
                                selected[1] = selected[2] = selected[3] = false;
                                forceData = true;
                                start();
                                selected[1] = selected[2] = selected[3] = true;
                            }).show();
                });
            } catch (Exception e) { runOnUiThread(() -> message("Could not check", e.getMessage())); }
        }).start();
    }

    // ---------- delete manager ----------
    Drawable appIcon(String pkg) {
        try { return getPackageManager().getApplicationIcon(pkg); }
        catch (PackageManager.NameNotFoundException e) { }
        try {
            File out = new File(getCacheDir(), "del_" + pkg + ".png");
            Core.su("cp \"$(ls " + Core.q(Core.apps() + "/" + pkg) + "/*/icon.png | tail -n1)\" " + Core.q(out.getPath()) + " && chmod 644 " + Core.q(out.getPath()));
            Drawable d = Drawable.createFromPath(out.getPath());
            if (d != null) return d;
        } catch (Exception e) { }
        return getDrawable(R.drawable.ic_apps);
    }

    String when(String stamp) {
        return stamp.length() < 19 ? stamp : stamp.substring(0, 10) + " " + stamp.substring(11, 19).replace('-', ':');
    }

    CheckBox entry(LinearLayout box, Drawable icon, String title, String sub) {
        LinearLayout row = new LinearLayout(this);
        row.setGravity(Gravity.CENTER_VERTICAL);
        row.setPadding(dp(12), dp(10), dp(8), dp(10));
        row.setBackground(round(CARD, 16));
        ImageView i = new ImageView(this);
        i.setImageDrawable(icon);
        row.addView(i, new LinearLayout.LayoutParams(dp(40), dp(40)));
        LinearLayout texts = column();
        texts.setPadding(dp(12), 0, dp(8), 0);
        texts.addView(text(title, 16, TEXT, true));
        texts.addView(text(sub, 12, MUTED, false));
        row.addView(texts, new LinearLayout.LayoutParams(0, -2, 1));
        CheckBox c = new CheckBox(this);
        row.addView(c);
        row.setOnClickListener(v -> c.toggle());
        gap(box, row, 8);
        return c;
    }

    interface Remove { void run() throws Exception; }

    /** every item on the open tab: tick box -> paths or keys */
    final Map<CheckBox, List<String>> marks = new LinkedHashMap<>();
    int kind = 0;

    List<String> found(String name) throws Exception {
        List<String> out = new ArrayList<>();
        for (String f : Core.su("cd " + Core.q(Core.base) + " 2>/dev/null && ls -d 2*/" + name + " 2>/dev/null; true").split("\n"))
            if (f.contains("/")) out.add(f);
        return out;
    }

    String slurp(File f) throws IOException {
        ByteArrayOutputStream o = new ByteArrayOutputStream();
        try (InputStream in = new FileInputStream(f)) { copy(in, o); }
        f.delete();
        return o.toString("UTF-8");
    }

    String vname(String card) {
        for (String l : card.split("\r?\n")) if (l.startsWith("FN")) return l.substring(l.indexOf(':') + 1);
        return "No name";
    }

    void deleteScreen() {
        final LinearLayout box = column();
        gap(box, text("Delete backup", 26, TEXT, true), 0);
        gap(box, text("Open a tab, tick items, then tap Delete selected.", 13, MUTED, false), 2);
        final LinearLayout bar = new LinearLayout(this);
        final LinearLayout list = column();
        String[] tabs = {"Apps", "Wi-Fi", "SMS", "Contacts", "Calls"};
        for (int n = 0; n < 5; n++) {
            final int k = n;
            TextView t = text(tabs[n], 12, TEXT, true);
            t.setGravity(Gravity.CENTER);
            t.setPadding(0, dp(10), 0, dp(10));
            t.setOnClickListener(v -> { kind = k; fill(bar, list); });
            bar.addView(t, new LinearLayout.LayoutParams(0, -2, 1));
        }
        gap(box, bar, 12);
        TextView all = text("Select all", 14, GREEN, true);
        all.setPadding(0, dp(8), 0, dp(4));
        all.setOnClickListener(v -> { for (CheckBox c : marks.keySet()) c.setChecked(true); });
        gap(box, all, 6);
        gap(box, list, 0);
        TextView del = button("Delete selected");
        gap(box, del, 16);
        kind = 0;
        fill(bar, list);
        sheet(box, false);
        del.setOnClickListener(v -> {
            final List<String> picks = new ArrayList<>();
            for (Map.Entry<CheckBox, List<String>> m : marks.entrySet()) if (m.getKey().isChecked()) picks.addAll(m.getValue());
            if (picks.isEmpty()) return;
            new AlertDialog.Builder(this, Core.dialogTheme())
                    .setTitle("Delete selected items?")
                    .setMessage("This cannot be undone.")
                    .setNegativeButton("Cancel", null)
                    .setPositiveButton("Delete", (d, w) -> Core.work(this, "Delete", status -> {
                        erase(kind, new HashSet<>(picks));
                        return "Deleted";
                    }, () -> fill(bar, list))).show();
        });
    }

    void fill(LinearLayout bar, LinearLayout list) {
        for (int n = 0; n < 5; n++) bar.getChildAt(n).setBackground(round(n == kind ? Core.CHIP : 0, 20));
        list.removeAllViews();
        marks.clear();
        try {
            if (kind == 0) {
                for (Map.Entry<String, List<String>> app : new TreeMap<>(Core.backups()).entrySet()) {
                    String pkg = app.getKey(), dir = Core.apps() + "/" + pkg;
                    String[] info = Core.su("du -sk " + Core.q(dir) + " | cut -f1; cat " + Core.q(dir) + "/*/label.txt 2>/dev/null | head -n1; true").split("\n");
                    CheckBox c = entry(list, appIcon(pkg), info.length > 1 ? info[1] : pkg,
                            app.getValue().size() + " backup(s), " + Core.size(Long.parseLong(info[0].trim()) * 1024) + ", last " + when(app.getValue().get(0)));
                    marks.put(c, Collections.singletonList(pkg));
                }
            } else {
                String[] names = {"", "wifi.*", "messages.json", "contacts.vcf", "call_logs.json"};
                Map<String, String> titles = new LinkedHashMap<>();
                Map<String, Integer> count = new HashMap<>();
                for (String f : found(names[kind])) {
                    String path = Core.base + "/" + f;
                    if (Vault.locked(path)) continue;
                    List<String[]> items = new ArrayList<>();
                    if (kind == 1) for (String[] n : Restore.read(this, path)) items.add(new String[]{Restore.key(n), n[0]});
                    else if (kind == 3) {
                        for (String card : slurp(Restore.fetch(this, path)).split("(?=BEGIN:VCARD)"))
                            if (card.startsWith("BEGIN")) items.add(new String[]{vname(card), vname(card)});
                    } else {
                        JSONArray a = Restore.json(Restore.fetch(this, path));
                        for (int n = 0; n < a.length(); n++) {
                            JSONObject o = a.getJSONObject(n);
                            String id = o.optString(kind == 2 ? "address" : "number");
                            items.add(new String[]{id, o.optString("name").isEmpty() ? id : o.optString("name") + "  " + id});
                        }
                    }
                    for (String[] it : items) {
                        titles.put(it[0], it[1]);
                        count.put(it[0], count.containsKey(it[0]) ? count.get(it[0]) + 1 : 1);
                    }
                }
                int[] icons = {0, R.drawable.ic_wifi, R.drawable.ic_sms, R.drawable.ic_contact, R.drawable.ic_call};
                for (Map.Entry<String, String> t : titles.entrySet()) {
                    CheckBox c = entry(list, Art.tile(this, icons[kind], GREEN), t.getValue(), count.get(t.getKey()) + " saved record(s)");
                    marks.put(c, Collections.singletonList(t.getKey()));
                }
            }
        } catch (Exception e) { message("Could not read backup", e.getMessage()); }
        if (marks.isEmpty()) gap(list, text("Nothing saved here.", 14, MUTED, false), 16);
    }

    /** removes the ticked items from every dated backup */
    void erase(int type, Set<String> gone) throws Exception {
        if (type == 0) {
            for (String pkg : gone) {
                if (pkg.isEmpty()) continue;
                Core.su("rm -rf " + Core.q(Core.apps() + "/" + pkg) + "; cd " + Core.q(Core.base) + "; for f in 2*/apps.txt; do [ -f \"$f\" ] && sed -i "
                        + Core.q("/^" + pkg.replace(".", "\\.") + " /d") + " \"$f\"; [ -f \"$f\" ] && [ ! -s \"$f\" ] && rm \"$f\"; done; rmdir 2*/ 2>/dev/null; true");
            }
            return;
        }
        String[] names = {"", "wifi.*", "messages.json", "contacts.vcf", "call_logs.json"};
        for (String f : found(names[type])) {
            String path = Core.base + "/" + f;
            if (Vault.locked(path)) continue;
            String text = null;
            int left = 0;
            if (type == 1) {
                List<String[]> keep = new ArrayList<>();
                List<String[]> old = Restore.read(this, path);
                for (String[] n : old) if (!gone.contains(Restore.key(n))) keep.add(n);
                if (keep.size() == old.size()) continue;
                if (!keep.isEmpty()) Restore.writeJson(this, path.substring(0, path.lastIndexOf('/')), keep);
                if (keep.isEmpty() || !f.endsWith(".json")) Core.su("rm -f " + Core.q(path));
                continue;
            } else if (type == 3) {
                StringBuilder keep = new StringBuilder();
                for (String card : slurp(Restore.fetch(this, path)).split("(?=BEGIN:VCARD)"))
                    if (card.startsWith("BEGIN") && !gone.contains(vname(card))) { keep.append(card); left++; }
                text = keep.toString();
            } else {
                JSONArray a = Restore.json(Restore.fetch(this, path)), keep = new JSONArray();
                for (int n = 0; n < a.length(); n++) {
                    JSONObject o = a.getJSONObject(n);
                    if (!gone.contains(o.optString(type == 2 ? "address" : "number"))) keep.put(o);
                }
                left = keep.length();
                text = keep.toString(2);
            }
            if (left == 0) { Core.su("rm -f " + Core.q(path) + "; rmdir " + Core.q(path.substring(0, path.lastIndexOf('/'))) + " 2>/dev/null; true"); continue; }
            File temp = new File(getCacheDir(), "edit.tmp");
            try (OutputStream o = new FileOutputStream(temp)) { o.write(text.getBytes("UTF-8")); }
            try { Core.su("cp " + Core.q(temp.getPath()) + " " + Core.q(path)); }
            finally { temp.delete(); }
        }
    }

    // ---------- side menu ----------
    void menu() {
        LinearLayout box = column();
        gap(box, text("My Backup", 28, TEXT, true), 6);
        gap(box, text("Your data, safe on your phone", 13, MUTED, false), 0);
        final Dialog[] d = new Dialog[1];
        Object[][] items = {
            {R.drawable.ic_apps, "Update Apps", (Runnable) () -> updateApps()},
            {R.drawable.ic_backup, "Update Backup", (Runnable) () -> updateBackup()},
            {R.drawable.ic_select, "Verify Backup", (Runnable) () -> verify()},
            {R.drawable.ic_search, "Search Backup", (Runnable) () -> deleteScreen()},
            {R.drawable.ic_filter, "Themes", (Runnable) () -> themeScreen()},
            {R.drawable.ic_more, "Share Report", (Runnable) () -> shareReport()},
            {R.drawable.ic_contact, "About", (Runnable) () -> about()}};
        for (Object[] it : items) {
            View row = card((Integer) it[0], GREEN, (String) it[1], help((String) it[1]), null);
            row.setOnClickListener(v -> { d[0].dismiss(); ((Runnable) it[2]).run(); });
            gap(box, row, 8);
        }
        d[0] = sheet(box, true);
    }

    void openChannel() {
        try { startActivity(new Intent(Intent.ACTION_VIEW, Uri.parse("https://youtube.com/@faisugaming69"))); }
        catch (Exception e) { message("Could not open", "youtube.com/@faisugaming69"); }
    }

    void updateApps() {
        final PackageManager pm = getPackageManager();
        final Set<String> restored = prefs.getStringSet("restored", new HashSet<String>());
        List<ApplicationInfo> list = new ArrayList<>();
        for (ApplicationInfo a : apps())
            if ((a.flags & ApplicationInfo.FLAG_SYSTEM) == 0 && !a.packageName.equals(getPackageName())) list.add(a);
        Collections.sort(list, (x, y) -> Boolean.compare(!restored.contains(x.packageName), !restored.contains(y.packageName)));
        LinearLayout box = column();
        gap(box, text("Update Apps", 26, TEXT, true), 6);
        gap(box, text("Tap an app. If Play Store shows Update, press it. Restored apps are listed first.", 13, MUTED, false), 4);
        for (ApplicationInfo a : list) {
            final String pkg = a.packageName;
            String version = "";
            try { version = pm.getPackageInfo(pkg, 0).versionName; } catch (Exception ignored) { }
            View row = card(R.drawable.ic_apps, GREEN, a.loadLabel(pm).toString(),
                    "Version " + version + (restored.contains(pkg) ? "  \u2022  restored" : ""), text("\u203a", 26, MUTED, false));
            row.setOnClickListener(v -> {
                try { startActivity(new Intent(Intent.ACTION_VIEW, Uri.parse("market://details?id=" + pkg))); }
                catch (Exception e) { message("Play Store not found", "Install or enable Play Store, then try again."); }
            });
            gap(box, row, 8);
        }
        sheet(box, false);
    }

    private final Swipe openSwipe = new Swipe();

    @Override
    public boolean dispatchTouchEvent(MotionEvent e) {
        if (tab == 0 && openSwipe.hit(this, e, 1)) {
            MotionEvent stop = MotionEvent.obtain(e);
            stop.setAction(MotionEvent.ACTION_CANCEL);
            super.dispatchTouchEvent(stop);
            stop.recycle();
            menu();
            return true;
        }
        return super.dispatchTouchEvent(e);
    }

    String help(String name) {
        switch (name) {
            case "Smart Backup": return "Saves all apps with data, SMS, contacts, calls and Wi-Fi";
            case "Custom Backup": return "You tick the apps and items to save";
            case "Restore All": return "Brings back the newest copy of everything; replaces app data";
            case "Custom Restore": return "Choose a type, then a backup to bring back";
            case "Delete Backup": return "Tick APK, data or files to remove them for good";
            case "Update Apps": return "Open any app in Play Store to update it";
            case "Update Backup": return "Finds apps updated since their last backup";
            case "Verify Backup": return "Checks APK and data files for damage";
            case "Search Backup": return "Type an app name in the backup list";
            case "Themes": return "Change the background and button colour";
            case "Backup Log": return "Shows the report of each full backup";
            case "Backup Folder": return "Internal or SD card: open a folder, tap Use this folder";
            case "Share Report": return "Sends the last backup report as text";
            case "Settings": return "Themes, app lock, permissions and location";
            default: return "What this app does";
        }
    }

    void about() {
        LinearLayout box = column();
        gap(box, banner("My Backup", "Version 20"), 0);
        gap(box, text("Back up and restore apps, app data, messages, contacts, call logs and Wi-Fi. Root is required.\n\nBackups stay on your phone or SD card. They are not encrypted, so do not share the folder.\n\nApp data, Android/data, OBB and media of each app are included. Some apps may still ask you to log in again.", 15, TEXT, false), 18);
        sheet(box, false);
    }

    void shareReport() {
        JSONArray h = history();
        JSONObject o = h.optJSONObject(h.length() - 1);
        if (o == null) { message("No report yet", "Run a backup first."); return; }
        startActivity(Intent.createChooser(new Intent(Intent.ACTION_SEND).setType("text/plain")
                .putExtra(Intent.EXTRA_TEXT, o.optString("time") + "\n" + o.optString("report")), "Share report"));
    }

    @Override
    public void onBackPressed() {
        if (tab != 0) show(0);
        else super.onBackPressed();
    }

    boolean rootReady() { return !Core.noRoot && Core.rootGranted; }

    void rootRequired() {
        new AlertDialog.Builder(this, Core.dialogTheme())
                .setTitle("Root access needed")
                .setMessage(Core.noRoot ? "This option uses protected Android app data and needs root. APK backup is available without root. You can switch the method from Setup Check." :
                        "My Backup has not received root permission yet. Allow it in your root manager, then retry the check.")
                .setNegativeButton("Not now", null)
                .setPositiveButton("Setup Check", (d, w) -> {
                    if (!Core.noRoot && !Core.rootGranted) verifyRootAccess();
                    else Method.choose(this);
                }).show();
    }

    void backupScreen() {
        section("1. Apps");
        int n0 = Core.picked.size();
        link(R.drawable.ic_apps, GREEN, "Apps",
                n0 == 0 ? "Select apps to back up APK files" : n0 + " apps selected · APK backup available", () -> openApps(false));
        Switch data = new Switch(this);
        data.setChecked(prefs.getBoolean("data", true));
        data.setEnabled(rootReady());
        data.setChecked(rootReady() && prefs.getBoolean("data", true));
        data.setOnCheckedChangeListener((v, on) -> prefs.edit().putBoolean("data", on).apply());
        add(card(R.drawable.ic_folder, GREEN, "Include app data" + (rootReady() ? "" : " · ROOT ONLY"),
                rootReady() ? "Optional · APK files are included separately" : "APK backup works without root; app data needs root", data), 10);

        section("2. Personal data");
        for (int n = 1; n < 4; n++) {
            final int index = n;
            Switch s = new Switch(this);
            s.setChecked(selected[n]);
            s.setOnCheckedChangeListener((v, on) -> {
                selected[index] = on;
                Core.only[index] = null;
                show(1);
            });
            String sub = Core.only[n] != null ? Core.only[n].size() + " selected ›"
                    : n == 2 ? "Phone contacts • tap to choose ›" : "All • tap to choose ›";
            View c = card(ICONS[n], TINTS[n], TITLES[n], sub, s);
            c.setOnClickListener(v -> startActivity(new Intent(this, PickActivity.class).putExtra("type", index)));
            add(c, 10);
        }
        section("3. Network");
        Switch w = new Switch(this);
        int nets = Core.wifiPicked.size();
        w.setChecked(nets > 0);
        w.setEnabled(rootReady());
        w.setOnCheckedChangeListener((v, on) -> {
            if (on) pickAllWifi();
            else Core.wifiPicked.clear();
            show(1);
        });
        View wc = card(R.drawable.ic_wifi, 0xFF0E9F6E, "Wi-Fi passwords" + (rootReady() ? "" : " · ROOT"),
                rootReady() ? (nets == 0 ? "Tap to choose networks ›" : nets + " networks selected ›") : "Root access required", w);
        wc.setOnClickListener(v -> { if (!rootReady()) rootRequired(); else startActivity(new Intent(this, WifiActivity.class)); });
        add(wc, 10);

        TextView all = text("Select all personal data and Wi-Fi", 15, GREEN, true);
        all.setGravity(Gravity.CENTER);
        all.setPadding(0, dp(14), 0, dp(4));
        all.setOnClickListener(v -> {
            selected[1] = selected[2] = selected[3] = true;
            Core.only[1] = Core.only[2] = Core.only[3] = null;
            if (rootReady()) pickAllWifi();
            show(1);
        });
        add(all, 6);
        TextView b = button("Start backup");
        b.setOnClickListener(v -> summary());
        add(b, 10);
    }

    void pickAllWifi() {
        try {
            for (String[] n : Restore.wifiList(Restore.wifiStore())) if ("true".equals(n[4])) Core.wifiPicked.add(Restore.key(n));
        } catch (Exception e) { message("Root needed", e.getMessage()); }
    }

    void summary() {
        StringBuilder t = new StringBuilder();
        long bytes = 0;
        for (String pkg : Core.picked) {
            try {
                ApplicationInfo a = getPackageManager().getApplicationInfo(pkg, 0);
                bytes += Sizes.apk(a);
                if (prefs.getBoolean("data", true)) bytes += Sizes.get(Sizes.data, pkg) + Sizes.get(Sizes.resources, pkg);
            } catch (PackageManager.NameNotFoundException e) { }
        }
        if (!Core.picked.isEmpty())
            t.append("• ").append(Core.picked.size()).append(" apps (about ").append(Core.size(bytes))
             .append(prefs.getBoolean("data", true) ? ", APK + full data" : ", APK only").append(")\n");
        for (int n = 1; n < 4; n++) if (selected[n]) t.append("• ").append(TITLES[n]).append(Core.only[n] != null
                ? " (" + Core.only[n].size() + " selected)" : n == 2 ? " (phone only)" : "").append('\n');
        if (!Core.wifiPicked.isEmpty()) t.append("• ").append(Core.wifiPicked.size()).append(" Wi-Fi passwords\n");
        if (t.length() == 0) {
            message("Nothing selected", "Select apps or turn on at least one item.");
            return;
        }
        if (bytes > Environment.getExternalStorageDirectory().getUsableSpace())
            t.append("\n\u26A0 Not enough free space for this backup.");
        if (!Core.picked.isEmpty() && prefs.getBoolean("data", true))
            t.append("\n\u26A0 Online games: restoring game data may carry a ban risk.");
        if (!Core.picked.isEmpty() && !Sizes.ready) t.append("\n(Data sizes are still being calculated.)");
        t.append("\nFree space: ").append(Core.size(Environment.getExternalStorageDirectory().getUsableSpace()));
        t.append("\nSaved to: ").append(Core.nice(Core.base));
        new AlertDialog.Builder(this, Core.dialogTheme())
                .setTitle("Ready to back up").setMessage(t.toString())
                .setNegativeButton("Cancel", null)
                .setPositiveButton("Start", (d, w) -> Vault.choose(this, () -> start())).show();
    }

    void historyScreen() {
        JSONArray h = history();
        if (h.length() == 0) add(card(R.drawable.ic_history, MUTED, "Nothing here yet", "Finished backups appear here", null), 22);
        for (int n = h.length() - 1; n >= 0; n--) {
            JSONObject o = h.optJSONObject(n);
            if (o == null) continue;
            View c = card(R.drawable.ic_history, GREEN, o.optString("time"), o.optString("folder"), null);
            c.setOnClickListener(v -> message(o.optString("time"), o.optString("report")));
            add(c, n == h.length() - 1 ? 22 : 10);
        }
    }

    void settingsScreen() {
        section("Appearance");
        View look = card(R.drawable.ic_filter, GREEN, "Themes", Core.THEMES[Core.look] + " theme, " + Core.ACCENTS[prefs.getInt("accent", 0)], text("\u203a", 26, MUTED, false));
        look.setOnClickListener(v -> themeScreen());
        add(look, 10);
        View motion = card(R.drawable.ic_more, GREEN, "Animations", ANIMS[anim()], text("\u203a", 26, MUTED, false));
        motion.setOnClickListener(v -> Core.dialog(this).setTitle("Animations")
                .setSingleChoiceItems(ANIMS, anim(), (d, i) -> {
                    prefs.edit().putInt("anim", i).apply();
                    d.dismiss();
                    lastTab = -1;
                    show(tab);
                }).show());
        add(motion, 10);

        section("Security");
        Switch lock = new Switch(this);
        lock.setChecked(prefs.getBoolean("lock", false));
        lock.setOnCheckedChangeListener((v, on) -> {
            if (on && !((KeyguardManager) getSystemService(KEYGUARD_SERVICE)).isDeviceSecure()) {
                v.setChecked(false);
                message("No screen lock", "Set a PIN or fingerprint on your phone first.");
            } else prefs.edit().putBoolean("lock", on).apply();
        });
        add(card(R.drawable.ic_settings, GREEN, "App lock", "Ask phone PIN or fingerprint", lock), 10);
        final String[] when = {"Immediately (every time you leave the app)", "Professional (after closing from Recents)"};
        TextView timing = Core.pill(this, "Lock: " + when[prefs.getInt("lock_mode", 0)], Core.CHIP, Core.TEXT);
        timing.setOnClickListener(v -> Core.dialog(this).setTitle("When to lock").setSingleChoiceItems(when, prefs.getInt("lock_mode", 0), (d, i) -> {
            prefs.edit().putInt("lock_mode", i).apply();
            d.dismiss();
            show(tab);
        }).show());
        add(timing, 8);

        section("Access");
        View p = card(R.drawable.ic_settings, 0xFF4DA3FF, "Permissions", "Open app info", null);
        p.setOnClickListener(v -> startActivity(new Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                Uri.fromParts("package", getPackageName(), null))));
        add(p, 10);
        section("Storage");
        View loc = card(R.drawable.ic_folder, 0xFFFFB74D, "Backup location", Core.nice(Core.base), text("Change", 14, GREEN, true));
        loc.setOnClickListener(v -> browse("/data/media/0"));
        add(loc, 10);

        section("Help");
        View fb = card(R.drawable.ic_sms, GREEN, "Send feedback", "Report a bug or suggest an improvement", null);
        fb.setOnClickListener(v -> Community.feedback(this));
        add(fb, 10);
        View up = card(R.drawable.ic_refresh, GREEN, "Check for updates", "Version " + Community.VERSION, null);
        up.setOnClickListener(v -> Community.check(this, true));
        add(up, 10);
        Community.attach(page, this);
    }

    // ---------- folder chooser ----------
    void browse(final String dir) {
        final List<String> items = new ArrayList<>();
        final List<String> paths = new ArrayList<>();
        try {
            if (dir.equals("/data/media/0") || dir.equals("/mnt/media_rw")) {
                String other = dir.equals("/data/media/0") ? "/mnt/media_rw" : "/data/media/0";
                items.add("Switch to " + (other.equals("/mnt/media_rw") ? "SD card" : "Internal storage"));
                paths.add(other);
            } else {
                items.add(".. (back)");
                paths.add(new File(dir).getParent());
            }
            for (String line : Core.su("cd " + Core.q(dir) + " && for x in */; do [ -d \"$x\" ] && echo \"$x\"; done; true").split("\n")) {
                if (line.isEmpty()) continue;
                String name = line.substring(0, line.length() - 1);
                items.add("📁  " + name);
                paths.add(dir + "/" + name);
            }
        } catch (Exception e) {
            message("Root needed", e.getMessage());
            return;
        }
        AlertDialog.Builder b = new AlertDialog.Builder(this, Core.dialogTheme())
                .setTitle(Core.nice(dir))
                .setItems(items.toArray(new String[0]), (x, i) -> browse(paths.get(i)))
                .setNegativeButton("Cancel", null)
                .setNeutralButton("Default", (x, w) -> setBase(Core.DEFAULT_BASE));
        if (!dir.equals("/mnt/media_rw")) b.setPositiveButton("Use this folder", (x, w) -> setBase(hasApps(dir) || dir.endsWith("/MyBackup") || new File(dir).getName().startsWith("MyBackup") ? dir : dir + "/MyBackup"));
        b.show();
    }

    boolean hasApps(String dir) {
        try { return Core.su("[ -d " + Core.q(dir + "/apps") + " ] && echo yes; true").equals("yes"); }
        catch (Exception e) { return false; }
    }

    void setBase(String path) {
        prefs.edit().putString("base", path).apply();
        Core.base = path;
        show(tab);
    }

    // ---------- restore ----------
    void restoreScreen() {
        add(card(R.drawable.ic_folder, 0xFFFFB74D, "Restoring from", Core.nice(Core.base), null), 22);
        View apps = card(R.drawable.ic_apps, TINTS[0], "Apps" + (rootReady() ? "" : " · ROOT"),
                rootReady() ? "APK and data, one or many" : "Root access required", text("›", 26, MUTED, false));
        apps.setOnClickListener(v -> { if (!rootReady()) rootRequired(); else startActivity(new Intent(this, AppsActivity.class).putExtra("restore", true)); });
        TextView every = button(rootReady() ? "Restore all from one backup" : "Restore all · ROOT");
        every.setOnClickListener(v -> { if (!rootReady()) rootRequired(); else pickAll(); });
        add(every, 14);
        section("1. Apps");
        add(apps, 10);
        section("2. Personal data");
        String[] files = {null, "messages.json", "contacts.vcf", "call_logs.json"};
        String[] how = {null, "Adds missing SMS (needs root)", "Opens Contacts import", "Adds missing calls"};
        for (int n = 1; n < 4; n++) {
            final int type = n;
            final String file = files[n];
            boolean needsRoot = type == 1 && !rootReady();
            View c = card(ICONS[n], TINTS[n], TITLES[n] + (needsRoot ? " · ROOT" : ""),
                    needsRoot ? "Root access required" : how[n], text("›", 26, MUTED, false));
            c.setOnClickListener(v -> { if (needsRoot) rootRequired(); else pickRestore(type, file); });
            add(c, 10);
        }
        section("3. Network");
        View net = card(R.drawable.ic_wifi, 0xFF0E9F6E, "Wi-Fi passwords" + (rootReady() ? "" : " · ROOT"),
                rootReady() ? "Choose which networks to add" : "Root access required", text("›", 26, MUTED, false));
        net.setOnClickListener(v -> { if (!rootReady()) rootRequired(); else pickRestore(4, "wifi.*"); });
        add(net, 10);
    }

    void pickAll() {
        final List<String> found = new ArrayList<>();
        try {
            for (String line : Core.su("cd " + Core.q(Core.base) + " 2>/dev/null && for d in 2*/; do [ -d \"$d\" ] && echo \"$d\"; done; true").split("\n"))
                if (line.endsWith("/")) found.add(line.substring(0, line.length() - 1));
        } catch (Exception e) {
            message("Root needed", e.getMessage());
            return;
        }
        Collections.sort(found, Collections.reverseOrder());
        found.add(0, "Everything (one click)");
        new AlertDialog.Builder(this, Core.dialogTheme())
                .setTitle("Restore everything from")
                .setItems(found.toArray(new String[0]), (d, i) ->
                        new AlertDialog.Builder(this, Core.dialogTheme())
                                .setTitle("Restore all?")
                                .setMessage("Apps in this backup will be installed and their current data erased and replaced.")
                                .setNegativeButton("Cancel", null)
                                .setPositiveButton("Restore", (x, y) -> restorePermission(5, i == 0 ? Core.base : Core.base + "/" + found.get(i))).show())
                .show();
    }

    String restoreEverything(TextView status) throws Exception {
        StringBuilder report = new StringBuilder();
        Map<String, String> latest = new TreeMap<>();
        for (String line : Core.su("cd " + Core.q(Core.apps()) + " 2>/dev/null && ls -d */*/base.apk 2>/dev/null; true").split("\n")) {
            String[] x = line.split("/");
            if (x.length < 3 || x[1].endsWith(".partial") || x[0].equals(getPackageName())) continue;
            if (!latest.containsKey(x[0]) || latest.get(x[0]).compareTo(x[1]) < 0) latest.put(x[0], x[1]);
        }
        int ok = 0, n = 0;
        for (Map.Entry<String, String> app : latest.entrySet()) {
            if (Core.cancel) break;
            String pkg = app.getKey(), stamp = app.getValue();
            Core.progress(this, status, ++n, latest.size(), pkg);
            try {
                Core.restoreApk(this, pkg, stamp);
                String has = Core.su("[ -f " + Core.q(Core.apps() + "/" + pkg + "/" + stamp + "/data.tar.gz") + " ] && echo yes; true");
                if (has.equals("yes")) Core.restoreData(this, pkg, stamp);
                ok++;
            } catch (Exception e) { report.append(pkg).append(": ").append(e.getMessage()).append('\n'); }
        }
        report.append("Apps: ").append(ok).append(" of ").append(latest.size()).append(" restored\n");
        String[] names = {"wifi.json", "wifi.xml", "messages.json", "call_logs.json", "contacts.vcf"};
        for (int k = 0; k < names.length; k++) {
            String out = Core.su("cd " + Core.q(Core.base) + " 2>/dev/null && ls -d 2*/" + names[k] + " 2>/dev/null; true");
            if (out.isEmpty() || Core.cancel) continue;
            String[] files = out.split("\n");
            Arrays.sort(files);
            // every file adds what is missing; contacts opens an import screen, so newest only
            for (int f = k == 4 ? files.length - 1 : 0; f < files.length; f++) {
                String path = Core.base + "/" + files[f];
                try {
                    if (k < 2) report.append(Restore.wifi(this, path));
                    else if (k == 2) report.append(Restore.sms(this, path));
                    else if (k == 3) report.append(Restore.calls(this, path));
                    else { openContacts(Restore.contacts(this, path)); report.append("Contacts: confirm the import"); }
                } catch (Exception e) { report.append(files[f]).append(": FAILED - ").append(e.getMessage()); }
                report.append('\n');
            }
        }
        return report.toString();
    }

    String restoreAll(String dir, TextView status) throws Exception {
        if (dir.equals(Core.base)) return restoreEverything(status);
        StringBuilder report = new StringBuilder();
        String[] files = Core.su("ls " + Core.q(dir)).split("\n");
        List<String> have = Arrays.asList(files);
        if (have.contains("apps.txt")) {
            String[] lines = Core.su("cat " + Core.q(dir + "/apps.txt")).split("\n");
            int ok = 0, n = 0;
            for (String line : lines) {
                if (Core.cancel) break;
                String[] x = line.split(" ");
                if (x.length < 2 || x[0].equals(getPackageName())) continue;
                Core.progress(this, status, ++n, lines.length, x[0]);
                try {
                    Core.restoreApk(this, x[0], x[1]);
                    String has = Core.su("[ -f " + Core.q(Core.apps() + "/" + x[0] + "/" + x[1] + "/data.tar.gz") + " ] && echo yes; true");
                    if (has.equals("yes")) Core.restoreData(this, x[0], x[1]);
                    ok++;
                } catch (Exception e) { report.append(x[0]).append(": ").append(e.getMessage()).append('\n'); }
            }
            report.append("Apps: ").append(ok).append(" restored\n");
        }
        String[] names = {have.contains("wifi.json") ? "wifi.json" : "wifi.xml", "messages.json", "call_logs.json", "contacts.vcf"};
        String[] titles = {"Wi-Fi", "Messages", "Call logs", "Contacts"};
        for (int n = 0; n < 4; n++) {
            if (Core.cancel || !have.contains(names[n])) continue;
            final String step = titles[n];
            runOnUiThread(() -> status.setText(step + "..."));
            try {
                String path = dir + "/" + names[n];
                if (n == 0) report.append(step).append(": ").append(Restore.wifi(this, path));
                else if (n == 1) report.append(step).append(": ").append(Restore.sms(this, path));
                else if (n == 2) report.append(step).append(": ").append(Restore.calls(this, path));
                else { openContacts(Restore.contacts(this, path)); report.append("Contacts: confirm the import"); }
                report.append('\n');
            } catch (Exception e) { report.append(step).append(": FAILED - ").append(e.getMessage()).append('\n'); }
        }
        return report.toString();
    }

    void openContacts(final Uri uri) {
        if (Task.active) { Task.contacts = uri; return; }   // import is offered when the restore is finished
        runOnUiThread(() -> {
            try {
                startActivity(new Intent(Intent.ACTION_VIEW).setDataAndType(uri, "text/x-vcard")
                        .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION));
            } catch (Exception e) { message("Contacts", "Import the VCF from your Download folder."); }
        });
    }

    void pickRestore(int type, String file) {
        final List<String> found = new ArrayList<>();
        try {
            for (String line : Core.su("cd " + Core.q(Core.base) + " 2>/dev/null && ls -d */" + file + " 2>/dev/null; true").split("\n"))
                if (line.contains("/")) found.add(line.substring(0, line.indexOf('/')));
        } catch (Exception e) {
            message("Root needed", e.getMessage());
            return;
        }
        if (found.isEmpty()) {
            message("No backup found", "Back up " + (type == 4 ? "Wi-Fi" : TITLES[type]) + " first, or check the backup location in Settings.");
            return;
        }
        Collections.sort(found, Collections.reverseOrder());
        new AlertDialog.Builder(this, Core.dialogTheme())
                .setTitle("Choose backup")
                .setItems(found.toArray(new String[0]), (d, i) -> {
                    if (type == 4) startActivity(new Intent(this, WifiActivity.class).putExtra("dir", Core.base + "/" + found.get(i)));
                    else restorePermission(type, Core.base + "/" + found.get(i) + "/" + file);
                })
                .show();
    }

    int pendingType;
    String pendingPath;

    void restorePermission(int type, String path) {
        pendingType = type;
        pendingPath = path;
        String[] need = type == 1 ? new String[]{Manifest.permission.READ_SMS}
                : type == 3 ? new String[]{Manifest.permission.READ_CALL_LOG, Manifest.permission.WRITE_CALL_LOG}
                : type == 5 ? new String[]{Manifest.permission.READ_SMS, Manifest.permission.READ_CALL_LOG, Manifest.permission.WRITE_CALL_LOG} : new String[0];
        for (String p : need)
            if (checkSelfPermission(p) != PackageManager.PERMISSION_GRANTED) {
                requestPermissions(need, 2);
                return;
            }
        doRestore();
    }

    void doRestore() {
        final int type = pendingType;
        final String path = pendingPath;
        Core.work(this, "Restore", status -> {
            if (type == 5) return restoreAll(path, status);
            if (type == 4) return Restore.wifi(this, path);
            if (type == 1) return Restore.sms(this, path);
            if (type == 3) return Restore.calls(this, path);
            openContacts(Restore.contacts(this, path));
            return "Contacts file ready. Confirm the import in your Contacts app.";
        }, () -> { });
    }

    void message(String title, String body) {
        new AlertDialog.Builder(this, Core.dialogTheme())
                .setTitle(title).setMessage(body).setPositiveButton("OK", null).show();
    }

    List<ApplicationInfo> apps() {
        final PackageManager pm = getPackageManager();
        boolean system = prefs.getBoolean("system", false);
        List<ApplicationInfo> out = new ArrayList<>();
        for (ApplicationInfo a : pm.getInstalledApplications(0))
            if (system || (a.flags & ApplicationInfo.FLAG_SYSTEM) == 0) out.add(a);
        Collections.sort(out, (x, y) -> x.loadLabel(pm).toString().compareToIgnoreCase(y.loadLabel(pm).toString()));
        return out;
    }

    // ---------- backup engine ----------
    void start() {
        selected[0] = !Core.picked.isEmpty();
        List<String> need = new ArrayList<>();
        for (int n = 1; n < 4; n++)
            if (selected[n] && checkSelfPermission(PERMS[n]) != PackageManager.PERMISSION_GRANTED) need.add(PERMS[n]);
        if (need.isEmpty()) run();
        else requestPermissions(need.toArray(new String[0]), 1);
    }

    @Override
    public void onRequestPermissionsResult(int code, String[] p, int[] results) {
        if (code == 1 && results.length > 0) run();
        if (code == 2 && results.length > 0) {
            for (int result : results)
                if (result != PackageManager.PERMISSION_GRANTED) { message("Permission denied", "Allow it in app info, then try again."); return; }
            doRestore();
        }
    }

    void run() {
        final int solo = Core.solo;
        Core.solo = 0;
        final boolean[] want = solo > 0 ? new boolean[4] : selected.clone();
        if (solo > 0) want[solo] = true;
        final Set<String> nets = solo > 0 ? new HashSet<String>() : new HashSet<>(Core.wifiPicked);
        final boolean net = !nets.isEmpty(), data = forceData || prefs.getBoolean("data", true);
        forceData = false;
        if (solo > 0) want[0] = false;
        final List<String> chosen = new ArrayList<>(Core.picked);
        final char[] pass = Vault.pending;
        Vault.pending = null;
        Core.work(this, "Backup", status -> {
            Date now = new Date();
            String folder = new SimpleDateFormat("yyyy-MM-dd_HH-mm-ss", Locale.US).format(now);
            StringBuilder report = new StringBuilder();
            final StringBuilder list = new StringBuilder();
            if (want[0]) {
                int ok = 0, n = 0;
                for (String pkg : chosen) {
                    if (Core.cancel) break;
                    Core.progress(this, status, ++n, chosen.size(), pkg);
                    try {
                        list.append(pkg).append(' ').append(Core.backup(this, pkg, true, data)).append('\n');
                        ok++;
                    } catch (Exception e) { report.append(pkg).append(": FAILED - ").append(e.getMessage()).append('\n'); }
                }
                if (ok > 0) save(folder, "apps.txt", "text/plain", out -> out.write(list.toString().getBytes("UTF-8")));
                report.append("Apps: ").append(ok).append(" of ").append(chosen.size()).append(" saved\n");
            }
            for (int n = 1; n < 5; n++) {
                if (Core.cancel) break;
                if (n < 4 ? !want[n] : !net) continue;
                final String step = n < 4 ? TITLES[n] : "Wi-Fi passwords";
                runOnUiThread(() -> status.setText(step + "..."));
                try {
                    if (n < 4 && checkSelfPermission(PERMS[n]) != PackageManager.PERMISSION_GRANTED)
                        throw new Exception("permission denied");
                    String result;
                    if (n == 1) result = saveTable(folder, "messages.json", Telephony.Sms.CONTENT_URI,
                            new String[]{"address", "body", "date", "type", "read"});
                    else if (n == 2) result = saveContacts(folder);
                    else if (n == 3) result = saveTable(folder, "call_logs.json", CallLog.Calls.CONTENT_URI,
                            new String[]{"number", "name", "date", "duration", "type"});
                    else {
                        List<String[]> saved = new ArrayList<>();
                        for (String[] x : Restore.wifiList(Restore.wifiStore())) if (nets.contains(Restore.key(x))) saved.add(x);
                        Core.newFolder(Core.base + "/" + folder);
                        Restore.writeJson(this, Core.base + "/" + folder, saved);
                        result = saved.size() + " networks saved";
                    }
                    report.append(step).append(": ").append(result).append('\n');
                } catch (Exception e) {
                    report.append(step).append(": FAILED - ").append(e.getMessage()).append('\n');
                }
            }
            if (pass != null && !Core.cancel) {
                runOnUiThread(() -> status.setText("Locking with password..."));
                try {
                    Vault.lockBackup(list.toString(), folder, pass);
                    report.append("Locked with your password\n");
                } catch (Exception e) {
                    Vault.removeBackup(list.toString(), folder);
                    return "FAILED: could not lock the backup, so nothing was kept. " + e.getMessage();
                }
            }
            if (Core.cancel) report.append("Stopped by you\n");
            final JSONObject entry = new JSONObject()
                    .put("time", new SimpleDateFormat("dd MMM yyyy, hh:mm a", Locale.US).format(now))
                    .put("folder", Core.nice(Core.base) + "/" + folder)
                    .put("report", report.toString());
            Task.onCommit = () -> {
                JSONArray h = history();
                h.put(entry);
                prefs.edit().putString("history", h.toString()).apply();
            };
            return report.toString();
        }, () -> {
            if (solo == 0) { Core.picked.clear(); Core.wifiPicked.clear(); Core.only[1] = Core.only[2] = Core.only[3] = null; }
            show(tab);
        });
    }

    interface Body { void write(OutputStream out) throws Exception; }

    void save(String folder, String name, String mime, Body body) throws Exception {
        File temp = new File(getCacheDir(), name);
        try {
            try (OutputStream out = new FileOutputStream(temp)) { body.write(out); }
            String dir = Core.base + "/" + folder;
            Core.newFolder(dir);
            if (Core.noRoot) {
                File targetDir = new File(dir);
                if (!targetDir.exists() && !targetDir.mkdirs()) throw new IOException("cannot create backup folder");
                try (InputStream in = new FileInputStream(temp); OutputStream out = new FileOutputStream(new File(targetDir, name))) { copy(in, out); }
            } else {
                Core.su("set -e; mkdir -p " + Core.q(dir) + " && cp " + Core.q(temp.getAbsolutePath()) + " " + Core.q(dir + "/" + name));
            }
        } finally { temp.delete(); }
    }

    static void copy(InputStream in, OutputStream out) throws IOException {
        byte[] buf = new byte[65536];
        int n;
        while ((n = in.read(buf)) > 0) out.write(buf, 0, n);
    }

    String saveTable(String folder, String name, Uri uri, String[] cols) throws Exception {
        final JSONArray rows = new JSONArray();
        try (Cursor c = getContentResolver().query(uri, cols, null, null, "date DESC")) {
            if (c == null) throw new IOException("no data access");
            Set<String> only = Core.only[cols[0].equals("address") ? 1 : 3];
            while (c.moveToNext()) {
                if (only != null && !only.contains(c.getString(0))) continue;
                JSONObject o = new JSONObject();
                for (int i = 0; i < cols.length; i++) o.put(cols[i], c.getString(i));
                rows.put(o);
            }
        }
        save(folder, name, "application/json", out -> out.write(rows.toString(2).getBytes("UTF-8")));
        return rows.length() + " saved";
    }

    String saveContacts(String folder) throws Exception {
        final int[] count = {0, 0};
        save(folder, "contacts.vcf", "text/x-vcard", out -> {
            try (Cursor c = getContentResolver().query(ContactsContract.Contacts.CONTENT_URI,
                    new String[]{ContactsContract.Contacts.LOOKUP_KEY, ContactsContract.Contacts._ID}, null, null, null)) {
                Set<Long> onPhone = Core.phoneContacts(this);
                if (c == null) throw new IOException("no data access");
                while (c.moveToNext()) {
                    if (Core.only[2] != null ? !Core.only[2].contains(c.getString(0)) : !onPhone.contains(c.getLong(1))) continue;
                    Uri uri = Uri.withAppendedPath(ContactsContract.Contacts.CONTENT_VCARD_URI, c.getString(0));
                    try (AssetFileDescriptor fd = getContentResolver().openAssetFileDescriptor(uri, "r");
                         InputStream in = fd.createInputStream()) {
                        copy(in, out);
                        count[0]++;
                    } catch (Exception e) { count[1]++; }
                }
            }
        });
        return count[0] + " saved" + (count[1] > 0 ? ", " + count[1] + " failed" : "");
    }
}
EOF
cat > "$J/Core.java" <<'EOF'
package __PKG__;

import android.app.*;
import android.content.*;
import android.content.res.ColorStateList;
import android.graphics.Typeface;
import android.graphics.drawable.*;
import android.view.*;
import android.widget.*;
import java.io.*;
import java.text.SimpleDateFormat;
import java.util.*;

/** Shared UI helpers and the root backup/restore engine. */
public class Core {
    static int BG, CARD, CHIP, BLUE, GREEN, TEXT, MUTED, INK, NAV, LINE;
    static boolean dark = true;
    static final String[] ACCENTS = {"Blue", "Green", "Purple", "Orange"};

    static final String[] THEMES = {"Navy", "Black", "Black & White", "Booster"};
    static final int[][] PAL = { // background, card, nav, line, text, muted, hero 1, hero 2
        {0xFF050D1C, 0xFF0F1B33, 0xFF0C1730, 0xFF243454, 0xFFF2F5FF, 0xFFAAB6D3, 0xFF065A60, 0xFF241F55},
        {0xFF000000, 0xFF151515, 0xFF101010, 0xFF2C2C2C, 0xFFF5F5F5, 0xFFA6A6A6, 0xFF0B4A32, 0xFF141414},
        {0xFFFFFFFF, 0xFFF2F2F2, 0xFFF2F2F2, 0xFFD6D6D6, 0xFF0A0A0A, 0xFF5C5C5C, 0xFF1C1C1C, 0xFF3A3A3A},
        {0xFF1A2533, 0xFF273647, 0xFF222F3F, 0xFF3A4A5C, 0xFFF1F5F9, 0xFF94A3B8, 0xFF273647, 0xFF273647}};
    static int look = 0;

    static void theme(Context c) {
        SharedPreferences p = c.getSharedPreferences("mybackup", 0);
        look = p.getInt("look", 0);
        if (look > 3) look = 0;
        dark = look != 2;
        int a = p.getInt("accent", 0);
        int[] on = dark ? new int[]{0xFF4C9BFF, 0xFF3DDC84, 0xFFB69CFF, 0xFFF5B942}
                        : new int[]{0xFF1D63D8, 0xFF087F5B, 0xFF6D28D9, 0xFF92600A};
        int[] x = PAL[look];
        BLUE = on[a]; BG = x[0]; CARD = x[1]; NAV = x[2]; LINE = x[3]; TEXT = x[4]; MUTED = x[5];
        if (look == 2) BLUE = 0xFF111111;
        if (look == 3) BLUE = 0xFF38BDF8;
        CHIP = (BLUE & 0x00FFFFFF) | 0x2E000000;
        GREEN = BLUE;
        INK = dark ? 0xFF07101F : 0xFFFFFFFF;
        int[] styles = dark ? new int[]{R.style.D0, R.style.D1, R.style.D2, R.style.D3}
                            : new int[]{R.style.L0, R.style.L1, R.style.L2, R.style.L3};
        c.setTheme(look == 2 ? R.style.BW : styles[a]);
        if (c instanceof Activity) {
            android.view.Window w = ((Activity) c).getWindow();
            w.setStatusBarColor(look == 3 ? 0xFF05080D : BG);
            w.setNavigationBarColor(look == 3 ? 0xFF05080D : BG);
            w.setBackgroundDrawable(new android.graphics.drawable.ColorDrawable(BG));
        }
    }

    static int dialogTheme() {
        return dark ? android.R.style.Theme_Material_Dialog_Alert : android.R.style.Theme_Material_Light_Dialog_Alert;
    }

    static final String DEFAULT_BASE = "/data/media/0/Download/MyBackup";
    static String base = DEFAULT_BASE;

    static boolean noRoot = true;
    static volatile boolean rootGranted = false;
    static void init(Context c) {
        theme(c);
        String method = c.getSharedPreferences("mybackup", 0).getString("method", "auto");
        noRoot = "noroot".equals(method) || "auto".equals(method);
        base = c.getSharedPreferences("mybackup", 0).getString("base", DEFAULT_BASE);
        if ("noroot".equals(method)) useNoRootStorage(c);
    }
    static void useNoRootStorage(Context c) {
        File dir = c.getExternalFilesDir("MyBackup");
        if (dir == null) dir = new File(c.getFilesDir(), "MyBackup");
        base = dir.getAbsolutePath();
        new File(base).mkdirs();
    }
    static boolean detectRoot() {
        Process p = null;
        try {
            p = new ProcessBuilder("su", "-c", "id -u").redirectErrorStream(true).start();
            StringBuilder out = new StringBuilder();
            try (BufferedReader r = new BufferedReader(new InputStreamReader(p.getInputStream(), "UTF-8"))) {
                String line; while ((line = r.readLine()) != null) out.append(line.trim());
            }
            return p.waitFor() == 0 && "0".equals(out.toString().trim());
        } catch (Exception e) { if (p != null) p.destroy(); return false; }
    }
    static String apps() { return base + "/apps"; }
    static String q(String p) { return "'" + p.replace("'", "'\\''") + "'"; }
    static String nice(String p) { return p.replace("/data/media/0", "Internal storage").replace("/mnt/media_rw", "SD card"); }
    static boolean busy = false;
    static final Set<String> picked = new HashSet<>();   // apps ticked for backup
    static final Set<String> wifiPicked = new HashSet<>();
    static final boolean[] on = {false, true, true, true};
    static final Set<String>[] only = new Set[4];   // null = default (everything on the phone)
    static int solo = 0;                            // back up one category only

    static boolean phoneAccount(String type) {
        if (type == null) return true;
        String t = type.toLowerCase();
        return t.contains("local") || t.contains("phone") || t.contains("sim");
    }

    static Set<Long> phoneContacts(Context c) {
        Set<Long> ids = new HashSet<>();
        try (android.database.Cursor x = c.getContentResolver().query(android.provider.ContactsContract.RawContacts.CONTENT_URI,
                new String[]{"contact_id", "account_type"}, "deleted=0", null, null)) {
            while (x != null && x.moveToNext()) if (phoneAccount(x.getString(1))) ids.add(x.getLong(0));
        }
        return ids;
    }
    static volatile boolean cancel = false;

    static void progress(Activity a, final TextView status, final int i, final int total, final String name) {
        Task.hold();   // wait while the "stop?" question is open
        Task.item(a, i, total, name);
    }

    static void checkCancel() throws IOException {
        Task.hold();
        if (Task.active && cancel) throw new IOException("cancelled");
    }

    /** remember a new backup folder, so Cancel can delete it (old folders are never touched) */
    static void newFolder(final String dir) throws Exception {
        if (noRoot) {
            File f = new File(dir);
            if (f.exists()) return;
            if (!f.mkdirs()) throw new IOException("cannot create backup folder");
            if (Task.active) Task.undo(() -> Vault.deleteLocal(f));
            return;
        }
        if (!Task.active || !su("[ -e " + q(dir) + " ] && echo yes; true").isEmpty()) return;
        Task.undo(() -> su("rm -rf " + q(dir)));
    }

    /** before a restore changes an app, keep a copy of how it is now */
    static void snapshot(Context c, final String pkg) throws Exception {
        if (!Task.active || Task.seen.contains(pkg)) return;
        android.content.pm.ApplicationInfo a;
        try { a = c.getPackageManager().getApplicationInfo(pkg, 0); }
        catch (android.content.pm.PackageManager.NameNotFoundException e) {
            Task.seen.add(pkg);
            Task.undo(() -> {
                su("if pm path " + pkg + " >/dev/null 2>&1; then pm uninstall --user 0 " + pkg + "; fi");
                Extra.undo(pkg);
            });
            return;
        }
        final boolean system = (a.flags & android.content.pm.ApplicationInfo.FLAG_SYSTEM) != 0;
        final boolean factory = system && (a.flags & android.content.pm.ApplicationInfo.FLAG_UPDATED_SYSTEM_APP) == 0;
        final boolean data = !system && !pkg.equals(c.getPackageName());
        final String dir = Task.safety + "/" + pkg;
        StringBuilder s = new StringBuilder("set -e\numask 077\nmkdir -p " + q(dir) + "\n");
        s.append("cp ").append(q(a.sourceDir)).append(' ').append(q(dir + "/base.apk")).append('\n');
        if (a.splitSourceDirs != null)
            for (String f : a.splitSourceDirs)
                s.append("cp ").append(q(f)).append(' ').append(q(dir + "/" + new File(f).getName())).append('\n');
        if (data) s.append("am force-stop ").append(pkg).append('\n')
                .append("tar -czf ").append(q(dir + "/data.tar.gz"))
                .append(" --exclude=").append(pkg).append("/cache --exclude=").append(pkg).append("/code_cache --exclude=")
                .append(pkg).append("/lib -C /data/data ").append(pkg).append('\n');
        su(s.toString());   // if this fails, the app is not restored at all
        Task.seen.add(pkg);
        Task.undo(() -> {
            StringBuilder u = new StringBuilder("set -e\nam force-stop " + pkg + "\n");
            u.append("NOW=$(pm path ").append(pkg).append(" | grep '/base.apk$' | cut -d: -f2)\n");
            u.append("if ! cmp -s \"$NOW\" ").append(q(dir + "/base.apk")).append("; then\n");
            if (factory) u.append("pm uninstall-system-updates ").append(pkg).append('\n');
            else u.append("ID=$(pm install-create -r -d | sed 's/.*\\[\\([0-9]*\\)\\].*/\\1/')\n")
                    .append("for f in ").append(q(dir)).append("/*.apk; do pm install-write $ID $(basename $f) $f >/dev/null; done\n")
                    .append("pm install-commit $ID\n");
            u.append("fi\n");
            if (data && Task.dataTouched.contains(pkg)) {
                String tar = q(dir + "/data.tar.gz");
                u.append("O=$(stat -c %u:%g /data/data/").append(pkg).append(")\n")
                 .append(Extra.wipe(pkg)).append('\n')
                 .append("tar -xzf ").append(tar).append(" -C /data/data\n")
                 .append("chown -R $O /data/data/").append(pkg).append('\n')
                 .append("restorecon -RF /data/data/").append(pkg).append('\n');
            }
            su(u.toString());
            Extra.undo(pkg);
        });
    }

    static int dp(Context c, int v) { return Math.round(v * c.getResources().getDisplayMetrics().density); }

    static GradientDrawable round(Context c, int color, int radius) {
        GradientDrawable g = new GradientDrawable();
        g.setColor(color);
        g.setCornerRadius(dp(c, radius));
        return g;
    }

    static TextView text(Context c, String s, int size, int color) {
        TextView t = new TextView(c);
        t.setText(s);
        t.setTextSize(size);
        t.setTextColor(color);
        return t;
    }

    static LinearLayout column(Context c) {
        LinearLayout l = new LinearLayout(c);
        l.setOrientation(LinearLayout.VERTICAL);
        return l;
    }

    static ImageView button(Context c, int res, int tint) {
        ImageView i = new ImageView(c);
        i.setImageResource(res);
        i.setImageTintList(ColorStateList.valueOf(tint));
        int p = dp(c, 10);
        i.setPadding(p, p, p, p);
        i.setBackground(round(c, CHIP, 30));
        return i;
    }

    static TextView pill(Context c, String label, int bg, int fg) {
        TextView t = text(c, label, 15, fg);
        t.setTypeface(Typeface.DEFAULT_BOLD);
        t.setGravity(Gravity.CENTER);
        t.setPadding(dp(c, 20), dp(c, 13), dp(c, 20), dp(c, 13));
        t.setBackground(new RippleDrawable(ColorStateList.valueOf(0x44FFFFFF), round(c, bg, 30), null));
        return t;
    }

    static void insets(View root) {
        root.setBackgroundColor(BG);
        root.setOnApplyWindowInsetsListener((v, i) -> {
            v.setPadding(i.getSystemWindowInsetLeft(), i.getSystemWindowInsetTop(),
                    i.getSystemWindowInsetRight(), i.getSystemWindowInsetBottom());
            return i;
        });
    }

    static AlertDialog.Builder dialog(Context c) {
        return new AlertDialog.Builder(c, Core.dialogTheme());
    }

    static void message(Activity a, String title, String body) {
        if (!a.isFinishing() && !a.isDestroyed())
            dialog(a).setTitle(title).setMessage(body).setPositiveButton("OK", null).show();
    }

    static String size(long bytes) {
        if (bytes < 1024 * 1024) return (bytes / 1024) + " KB";
        return String.format(Locale.US, "%.2f MB", bytes / 1048576.0);
    }

    // ---------- safety checks: backup files on shared storage are not trusted ----------
    static void safe(String pkg, String stamp) throws IOException {
        if (!pkg.matches("[A-Za-z0-9_]+(\\.[A-Za-z0-9_]+)*") || stamp.startsWith(".") || stamp.contains("/"))
            throw new IOException("unsafe backup name, not restored");
    }

    /** shell lines: stop if an archive holds anything outside this app's own folder */
    static String checkTar(String file, String z, String pkg) {
        String f = q(file), own = "^" + pkg.replace(".", "\\.") + "(/|$)";
        return "\nif tar -t" + z + "f " + f + " | grep -qvE " + q(own) + "; then echo 'unsafe backup: foreign files'; exit 1; fi"
             + "\nif tar -t" + z + "f " + f + " | grep -qE '(^|/)\\.\\.(/|$)'; then echo 'unsafe backup: bad path'; exit 1; fi"
             + "\nL=/data/local/tmp/mybackup_links"
             + "\ntar -tv" + z + "f " + f + " | sed -n " + q("/^l/{s/ -> .*//;s|^.* \\(" + pkg + "/\\)|\\1|;s|$|/|;p;}") + " > $L"
             + "\nif [ -s $L ] && tar -t" + z + "f " + f + " | grep -qFf $L; then rm -f $L; echo 'unsafe backup: bad link'; exit 1; fi"
             + "\nrm -f $L";
    }

    /** the saved APK must really be the app it claims to be */
    static void checkApk(Context c, String pkg, String dir) throws Exception {
        File t = Core.noRoot ? new File(dir, "base.apk") : new File(c.getCacheDir(), "check.apk");
        try {
            if (!Core.noRoot) {
                new FileOutputStream(t).close();
                su("cat " + q(dir + "/base.apk") + " > " + q(t.getAbsolutePath()));
            }
            android.content.pm.PackageInfo i = c.getPackageManager().getPackageArchiveInfo(t.getPath(), 0);
            if (i == null || !pkg.equals(i.packageName)) throw new IOException("APK does not match " + pkg + "; restore was stopped");
        } finally { if (!Core.noRoot) t.delete(); }
    }

    /** keeps a copy of the running app inside the backup folder, so it can be reinstalled from there */
    static String saveSelf(Context c) {
        try {
            String dir = base + "/My Backup APK", file = dir + "/My_Backup.apk", tmp = file + ".tmp";
            su("set -e\nmkdir -p " + q(dir) + "\ncp " + q(c.getApplicationInfo().sourceDir) + " " + q(tmp)
                    + "\nmv -f " + q(tmp) + " " + q(file));
            return "\n\nOur app (v" + Community.VERSION + ") is also backed up in:\n" + nice(file);
        } catch (Exception e) {
            return "\n\nWarning: the app APK could not be saved: " + e.getMessage();
        }
    }

    /** raise only when the layout changes, and always keep the code that reads the older numbers */
    static final int FORMAT = 1;

    /** backups without info.txt are from the testing builds and are read as format 1 */
    static void checkFormat(String dir) throws Exception {
        String v;
        if (noRoot) {
            File info = new File(dir, "info.txt");
            if (!info.isFile()) v = "";
            else {
                v = "";
                try (BufferedReader reader = new BufferedReader(new InputStreamReader(new FileInputStream(info), "UTF-8"))) {
                    String line;
                    while ((line = reader.readLine()) != null) if (line.matches("format=[0-9]{1,6}")) { v = line.substring(7); break; }
                }
            }
        } else v = su("cat " + q(dir + "/info.txt") + " 2>/dev/null | sed -n 's/^format=//p'; true");
        if (v.matches("[0-9]{1,6}") && Integer.parseInt(v) > FORMAT)
            throw new IOException("this backup was made by a newer My Backup, please update the app");
    }

    // ---------- root shell ----------
    static String su(String script) throws Exception {
        if (noRoot) throw new IOException("This feature needs root. Change to With Root and allow root access.");
        if (!rootGranted) throw new IOException("Please allow root access in your root manager, then tap Retry in Setup Check.");
        Process p = new ProcessBuilder("su", "-c", "nsenter -t 1 -m /system/bin/sh").redirectErrorStream(true).start();
        try (OutputStream out = p.getOutputStream()) {
            out.write((script + "\nexit $?\n").getBytes("UTF-8"));
        }
        StringBuilder sb = new StringBuilder();
        try (BufferedReader r = new BufferedReader(new InputStreamReader(p.getInputStream(), "UTF-8"))) {
            String line;
            while ((line = r.readLine()) != null) sb.append(line).append('\n');
        }
        if (p.waitFor() != 0) throw new IOException(sb.length() == 0 ? "root command failed" : sb.toString().trim());
        return sb.toString().trim();
    }

    /** package -> backup folder names, newest first */
    static Map<String, List<String>> backups() throws Exception {
        Map<String, List<String>> map = new HashMap<>();
        if (noRoot) {
            File root = new File(apps());
            if (!root.exists()) root.mkdirs();
            File[] packages = root.listFiles();
            if (packages != null) for (File pkg : packages) if (pkg.isDirectory()) {
                File[] stamps = pkg.listFiles();
                if (stamps == null) continue;
                for (File stamp : stamps) if (stamp.isDirectory() && !stamp.getName().endsWith(".partial") && new File(stamp, "base.apk").isFile()) {
                    if (!map.containsKey(pkg.getName())) map.put(pkg.getName(), new ArrayList<String>());
                    map.get(pkg.getName()).add(stamp.getName());
                }
            }
        } else {
            String out = su("mkdir -p " + q(apps()) + "; cd " + q(apps()) + " && for d in */*/; do [ -d \"$d\" ] && echo \"$d\"; done; true");
            for (String line : out.split("\n")) {
                String[] x = line.split("/");
                if (x.length < 2 || x[1].endsWith(".partial")) continue;
                if (!map.containsKey(x[0])) map.put(x[0], new ArrayList<String>());
                map.get(x[0]).add(x[1]);
            }
        }
        for (List<String> l : map.values()) Collections.sort(l, Collections.reverseOrder());
        return map;
    }

    /** dated folder with apps.txt, so Full restore can see this backup */
    static void record(String lines) throws Exception {
        if (lines.isEmpty()) return;
        String dir = base + "/" + new SimpleDateFormat("yyyy-MM-dd_HH-mm-ss", Locale.US).format(new Date()) + "_apps";
        if (noRoot) {
            File folder = new File(dir);
            if (!folder.exists() && !folder.mkdirs()) throw new IOException("Cannot create APK backup index");
            try (FileOutputStream out = new FileOutputStream(new File(folder, "apps.txt"))) {
                out.write(lines.getBytes("UTF-8"));
            }
        } else {
            newFolder(dir);
            su("mkdir -p " + q(dir) + " && printf '%s' " + q(lines) + " > " + q(dir + "/apps.txt"));
        }
    }

    static String ago(String stamp) {
        try {
            long t = new SimpleDateFormat("yyyy-MM-dd_HH-mm-ss", Locale.US).parse(stamp.substring(0, 19)).getTime();
            return android.text.format.DateUtils.getRelativeTimeSpanString(t).toString();
        } catch (Exception e) { return stamp; }
    }

    static void copyFile(File source, File target) throws IOException {
        if (source == null || !source.isFile()) throw new IOException("APK file is not accessible: " + source);
        try (InputStream in = new FileInputStream(source); OutputStream out = new FileOutputStream(target)) {
            byte[] buffer = new byte[65536]; int n;
            while ((n = in.read(buffer)) > 0) out.write(buffer, 0, n);
        }
    }
    static void deleteTree(File file) {
        if (file == null || !file.exists()) return;
        File[] children = file.listFiles();
        if (children != null) for (File child : children) deleteTree(child);
        file.delete();
    }

    static String backup(Context c, String pkg, boolean apk, boolean data) throws Exception {
        if (data && !apk && pkg.equals(c.getPackageName())) throw new IOException("cannot back up own data");
        String stamp = new SimpleDateFormat("yyyy-MM-dd_HH-mm-ss", Locale.US).format(new Date());
        final String done = apps() + "/" + pkg + "/" + stamp;
        final String tmp = done + ".partial";
        checkCancel();
        if (noRoot) {
            if (data) throw new IOException("App data backup requires root. Choose APK only.");
            if (!apk) throw new IOException("Select APK backup.");
            File folder = new File(tmp);
            if (!folder.mkdirs()) throw new IOException("Cannot create APK backup folder: " + folder);
            try {
                android.content.pm.ApplicationInfo info = c.getPackageManager().getApplicationInfo(pkg, 0);
                copyFile(new File(info.sourceDir), new File(folder, "base.apk"));
                if (info.splitSourceDirs != null) for (String split : info.splitSourceDirs)
                    copyFile(new File(split), new File(folder, new File(split).getName()));
                String label = info.loadLabel(c.getPackageManager()).toString();
                try (FileOutputStream out = new FileOutputStream(new File(folder, "label.txt"))) { out.write(label.getBytes("UTF-8")); }
                try {
                    android.graphics.drawable.Drawable icon = c.getPackageManager().getApplicationIcon(pkg);
                    android.graphics.Bitmap bitmap = android.graphics.Bitmap.createBitmap(96, 96, android.graphics.Bitmap.Config.ARGB_8888);
                    icon.setBounds(0, 0, 96, 96); icon.draw(new android.graphics.Canvas(bitmap));
                    try (FileOutputStream out = new FileOutputStream(new File(folder, "icon.png"))) { bitmap.compress(android.graphics.Bitmap.CompressFormat.PNG, 100, out); }
                    bitmap.recycle();
                } catch (Exception ignored) { }
                File doneDir = new File(done);
                if (!folder.renameTo(doneDir)) throw new IOException("Could not finish APK backup");
                return stamp;
            } catch (Exception e) { deleteTree(folder); throw e; }
        }
        StringBuilder s = new StringBuilder("set -e\nmkdir -p " + q(tmp) + "\n");
        s.append("printf 'format=" + FORMAT + "\\n' > ").append(q(tmp + "/info.txt")).append('\n');
        if (apk) {
            android.content.pm.ApplicationInfo a = c.getPackageManager().getApplicationInfo(pkg, 0);
            s.append("cp ").append(q(a.sourceDir)).append(' ').append(q(tmp + "/base.apk")).append('\n');
            s.append("echo ").append(q(a.loadLabel(c.getPackageManager()).toString())).append(" > ").append(q(tmp + "/label.txt")).append('\n');
            if (a.splitSourceDirs != null)
                for (String f : a.splitSourceDirs)
                    s.append("cp ").append(q(f)).append(' ').append(q(tmp + "/" + new File(f).getName())).append('\n');
        }
        if (apk) try {
            android.graphics.drawable.Drawable d = c.getPackageManager().getApplicationIcon(pkg);
            android.graphics.Bitmap b = android.graphics.Bitmap.createBitmap(96, 96, android.graphics.Bitmap.Config.ARGB_8888);
            d.setBounds(0, 0, 96, 96);
            d.draw(new android.graphics.Canvas(b));
            File png = new File(c.getCacheDir(), "icon.png");
            try (OutputStream o = new FileOutputStream(png)) { b.compress(android.graphics.Bitmap.CompressFormat.PNG, 100, o); }
            s.append("cp ").append(q(png.getPath())).append(' ').append(q(tmp + "/icon.png")).append('\n');
        } catch (Exception ignored) { }
        if (data && !pkg.equals(c.getPackageName())) {
            s.append("am force-stop ").append(pkg).append('\n');
            s.append("tar -czf ").append(q(tmp + "/data.tar.gz"))
             .append(" --exclude=").append(pkg).append("/cache")
             .append(" --exclude=").append(pkg).append("/code_cache")
             .append(" --exclude=").append(pkg).append("/lib")
             .append(" -C /data/data ").append(pkg).append('\n');
            Extra.backup(c, s, pkg, tmp);
        }
        s.append("mv ").append(q(tmp)).append(' ').append(q(done)).append('\n');
        Task.tar = tmp;
        try {
            checkCancel();
            su(s.toString());
        }
        catch (Exception e) {
            try { su("rm -rf " + q(tmp) + "; rmdir " + q(apps() + "/" + pkg) + " 2>/dev/null; true"); } catch (Exception ignored) { }
            throw e;
        }
        finally { Task.tar = null; }
        Task.undo(() -> su("rm -rf " + q(done) + "; rmdir " + q(apps() + "/" + pkg) + " 2>/dev/null; true"));
        return stamp;
    }

    static void restoreApk(Context c, String pkg, String stamp) throws Exception {
        checkCancel();
        safe(pkg, stamp);
        String sourceDir = apps() + "/" + pkg + "/" + stamp;
        String dir = Vault.openFolder(c, sourceDir);
        try {
            checkFormat(dir);
            checkApk(c, pkg, dir);
            checkCancel();
            if (noRoot) {
                File[] apks = new File(dir).listFiles((d, name) -> name.endsWith(".apk"));
                if (apks == null || apks.length == 0) throw new IOException("no APK files found in this backup");
                Arrays.sort(apks, (a, b) -> a.getName().equals("base.apk") ? -1 : b.getName().equals("base.apk") ? 1 : a.getName().compareTo(b.getName()));
                android.content.pm.PackageInstaller installer = c.getPackageManager().getPackageInstaller();
                int sessionId = installer.createSession(new android.content.pm.PackageInstaller.SessionParams(android.content.pm.PackageInstaller.SessionParams.MODE_FULL_INSTALL));
                try (android.content.pm.PackageInstaller.Session session = installer.openSession(sessionId)) {
                    for (File apk : apks) try (InputStream in = new FileInputStream(apk); OutputStream out = session.openWrite(apk.getName(), 0, apk.length())) { MainActivity.copy(in, out); session.fsync(out); }
                    int flags = android.app.PendingIntent.FLAG_UPDATE_CURRENT | (android.os.Build.VERSION.SDK_INT >= 31 ? 33554432 : 0);
                    android.content.Intent result = new android.content.Intent(c, SetupActivity.class).addFlags(android.content.Intent.FLAG_ACTIVITY_NEW_TASK);
                    session.commit(android.app.PendingIntent.getActivity(c, sessionId, result, flags).getIntentSender());
                } catch (Exception e) { try { installer.abandonSession(sessionId); } catch (Exception ignored) { } throw e; }
            } else {
                snapshot(c, pkg);
                su("set -e\n"
                    + "T=/data/local/tmp/mybackup_restore\nrm -rf $T; mkdir -p $T\ncp " + q(dir) + "/*.apk $T/\n"
                    + "ID=$(pm install-create -r -d | sed 's/.*\\[\\([0-9]*\\)\\].*/\\1/')\n"
                    + "for f in $T/*.apk; do pm install-write $ID $(basename $f) $f >/dev/null; done\n"
                    + "pm install-commit $ID\nrm -rf $T");
            }
        } finally { Vault.close(); }
    }

    static void restoreData(Context c, String pkg, String stamp) throws Exception {
        safe(pkg, stamp);
        if (pkg.equals(c.getPackageName())) throw new IOException("cannot restore own data");
        android.content.pm.ApplicationInfo a = c.getPackageManager().getApplicationInfo(pkg, 0);
        if ((a.flags & android.content.pm.ApplicationInfo.FLAG_SYSTEM) != 0)
            throw new IOException("data restore is blocked for system apps");
        String dir = apps() + "/" + pkg + "/" + stamp;
        checkFormat(dir);
        dir = Vault.openFolder(c, dir);   // asks the password before anything is changed
        try {
        String tar = q(dir + "/data.tar.gz");
        checkCancel();
        snapshot(c, pkg);
        checkCancel();
        List<String> have = Arrays.asList(su("ls " + q(dir)).split("\n"));
        su("set -e\ntar -tzf " + tar + " >/dev/null" + checkTar(dir + "/data.tar.gz", "z", pkg) + Extra.verify(pkg, dir, have));   // check everything before touching data
        Task.dataTouched.add(pkg);
        boolean ok = false;
        try {
            Extra.aside(pkg, have);
            su("set -e\n"
                + "am force-stop " + pkg + "\n"
                + "O=$(stat -c %u:%g /data/data/" + pkg + ")\n"
                + "C=$(ls -dZ /data/data/" + pkg + " | awk '{print $1}')\n"
                + Extra.wipe(pkg) + "\n"
                + "tar -xzf " + tar + " -C /data/data\n"
                + "chown -R $O /data/data/" + pkg + "\n"
                + "restorecon -RF /data/data/" + pkg + "\n"
                + "chcon -R \"$C\" /data/data/" + pkg + "\n"
                + Extra.extract(pkg, dir, have));
            ok = true;
        } finally {
            if (!ok) Extra.undo(pkg);
        }
        Extra.finish(c, pkg, dir, have);
        } finally { Vault.close(); }
    }

    interface Job { String run(TextView status) throws Exception; }

    static void work(final Activity a, String title, final Job job, final Runnable after) {
        if (busy) { a.startActivity(new Intent(a, ProgressActivity.class)); return; }
        busy = true;
        cancel = false;
        if (title.equals("Verify backup") || title.startsWith("Delete")) { quick(a, title, job, after); return; }

        final Context app = a.getApplicationContext();
        Task.begin(title);
        final TextView status = new TextView(app);   // hidden: passes step names to the progress screen
        status.addTextChangedListener(new android.text.TextWatcher() {
            public void beforeTextChanged(CharSequence s, int x, int y, int z) { }
            public void onTextChanged(CharSequence s, int x, int y, int z) { Task.step(s.toString()); }
            public void afterTextChanged(android.text.Editable e) { }
        });
        Intent service = new Intent(app, TaskService.class);
        if (android.os.Build.VERSION.SDK_INT >= 26) app.startForegroundService(service);
        else app.startService(service);
        a.startActivity(new Intent(a, ProgressActivity.class));
        new Thread(() -> {
            String result;
            try { result = job.run(status); }
            catch (Exception e) { result = "FAILED: " + e.getMessage(); }
            Task.seal();   // from here on Cancel is no longer accepted
            final boolean stopped = cancel;
            final String out = stopped ? Task.rollback() : result + Extra.applyIds(app)
                    + (Task.restore || result.startsWith("FAILED") ? "" : saveSelf(app));
            if (!stopped) Task.commit();
            new android.os.Handler(android.os.Looper.getMainLooper()).post(() -> {
                busy = false;
                Task.finish(out, stopped);
                if (!stopped && !Task.restore && !out.startsWith("FAILED")) Community.backupDone(app);
                if (!stopped && !a.isDestroyed()) after.run();
            });
        }).start();
    }

    /** short jobs (delete, verify) keep the small dialog */
    static void quick(final Activity a, String title, final Job job, final Runnable after) {
        LinearLayout box = column(a);
        box.setPadding(dp(a, 24), dp(a, 12), dp(a, 24), dp(a, 12));
        final TextView status = text(a, "Please wait...", 14, TEXT);
        ProgressBar bar = new ProgressBar(a, null, android.R.attr.progressBarStyleHorizontal);
        bar.setIndeterminate(true);
        box.addView(status);
        box.addView(bar);
        final AlertDialog d = dialog(a).setTitle(title).setView(box).setCancelable(false).show();
        new Thread(() -> {
            String result;
            try { result = job.run(status); }
            catch (Exception e) { result = "FAILED: " + e.getMessage(); }
            final String out = result;
            a.runOnUiThread(() -> {
                busy = false;
                if (a.isDestroyed()) return;
                d.dismiss();
                message(a, title, out);
                after.run();
            });
        }).start();
    }
}
EOF

cat > "$J/AppsActivity.java" <<'EOF'
package __PKG__;

import android.app.*;
import android.content.*;
import android.content.pm.*;
import android.graphics.Typeface;
import android.graphics.drawable.Drawable;
import android.os.Bundle;
import android.text.*;
import android.view.*;
import android.widget.*;
import java.util.*;

public class AppsActivity extends Activity {
    static class Item { String pkg, label; boolean system; ApplicationInfo info; }

    final List<Item> all = new ArrayList<>(), shown = new ArrayList<>();
    Set<String> picked;
    final Map<String, Drawable> icons = new HashMap<>();
    Map<String, List<String>> saved = new HashMap<>();
    boolean restore;
    int tab = 0;
    String query = "";
    TextView count, selectAll, action;
    final TextView[] tabs = new TextView[3];
    BaseAdapter adapter;

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        Core.init(this);
        restore = getIntent().getBooleanExtra("restore", false);
        picked = restore ? new HashSet<String>() : Core.picked;
        LinearLayout root = Core.column(this);
        Core.insets(root);

        LinearLayout top = new LinearLayout(this);
        top.setGravity(Gravity.CENTER_VERTICAL);
        top.setPadding(dp(14), dp(12), dp(14), dp(8));
        ImageView back = Core.button(this, R.drawable.ic_back, Core.TEXT);
        back.setOnClickListener(v -> finish());
        top.addView(back, new LinearLayout.LayoutParams(dp(44), dp(44)));
        TextView title = Core.text(this, restore ? "Restore apps" : "Backup apps", 22, Core.TEXT);
        title.setTypeface(Typeface.DEFAULT_BOLD);
        title.setPadding(dp(14), 0, 0, 0);
        top.addView(title);
        root.addView(top);

        EditText search = new EditText(this);
        search.setHint("Search apps");
        search.setSingleLine(true);
        search.setTextColor(Core.TEXT);
        search.setHintTextColor(Core.MUTED);
        search.setBackground(Core.round(this, Core.CARD, 16));
        search.setPadding(dp(16), dp(12), dp(16), dp(12));
        search.addTextChangedListener(new TextWatcher() {
            public void beforeTextChanged(CharSequence s, int a, int b, int c) { }
            public void onTextChanged(CharSequence s, int a, int b, int c) { query = s.toString().toLowerCase(); apply(); }
            public void afterTextChanged(Editable e) { }
        });
        margin(root, search);

        LinearLayout bar = new LinearLayout(this);
        String[] names = restore ? new String[]{"All", "Installed", "Deleted"} : new String[]{"My apps", "System", "Not saved"};
        for (int n = 0; n < 3; n++) {
            final int which = n;
            tabs[n] = Core.pill(this, names[n], Core.CARD, Core.TEXT);
            tabs[n].setOnClickListener(v -> { tab = which; apply(); });
            LinearLayout.LayoutParams p = new LinearLayout.LayoutParams(0, -2, 1);
            p.rightMargin = n < 2 ? dp(8) : 0;
            bar.addView(tabs[n], p);
        }
        margin(root, bar);

        LinearLayout line = new LinearLayout(this);
        line.setGravity(Gravity.CENTER_VERTICAL);
        count = Core.text(this, "Loading...", 14, Core.MUTED);
        line.addView(count, new LinearLayout.LayoutParams(0, -2, 1));
        selectAll = Core.pill(this, "Select all", Core.CHIP, Core.BLUE);
        selectAll.setOnClickListener(v -> {
            if (allPicked()) for (Item it : shown) picked.remove(it.pkg);
            else for (Item it : shown) picked.add(it.pkg);
            apply();
        });
        line.addView(selectAll);
        margin(root, line);

        ListView list = new ListView(this);
        list.setDivider(null);
        list.setDividerHeight(dp(8));
        list.setPadding(dp(14), 0, dp(14), 0);
        adapter = new BaseAdapter() {
            public int getCount() { return shown.size(); }
            public Object getItem(int i) { return shown.get(i); }
            public long getItemId(int i) { return i; }
            public View getView(int i, View old, ViewGroup parent) { return row(shown.get(i), old); }
        };
        list.setAdapter(adapter);
        list.setOnItemClickListener((parent, v, i, id) -> {
            Item it = shown.get(i);
            if (restore) chooseBackup(it.pkg);
            else startActivity(new Intent(this, DetailActivity.class).putExtra("pkg", it.pkg));
        });
        root.addView(list, new LinearLayout.LayoutParams(-1, 0, 1));

        action = Core.pill(this, "", Core.BLUE, Core.INK);
        action.setTextSize(17);
        action.setOnClickListener(v -> {
            if (picked.isEmpty()) Core.message(this, "No apps ticked", "Tap the circle beside an app, or tap Select all.");
            else if (restore) restoreMenu(new ArrayList<>(picked), null);
            else backupMenu(new ArrayList<>(picked));
        });
        if (!restore) {
            TextView done = Core.pill(this, "Done  (add to full backup)", Core.CHIP, Core.BLUE);
            done.setOnClickListener(v -> finish());
            margin(root, done);
        }
        margin(root, action);
        setContentView(root);
    }

    @Override
    protected void onResume() {
        super.onResume();
        load();
    }

    int dp(int v) { return Core.dp(this, v); }

    void margin(LinearLayout root, View v) {
        LinearLayout.LayoutParams p = new LinearLayout.LayoutParams(-1, -2);
        p.setMargins(dp(14), dp(5), dp(14), dp(5));
        root.addView(v, p);
    }

    boolean allPicked() {
        if (shown.isEmpty()) return false;
        for (Item it : shown) if (!picked.contains(it.pkg)) return false;
        return true;
    }

    void load() {
        new Thread(() -> {
            PackageManager pm = getPackageManager();
            Map<String, List<String>> found = new HashMap<>();
            String error = null;
            try { found = Core.backups(); }
            catch (Exception e) { if (!Core.noRoot) error = e.getMessage(); }
            new Thread(() -> {   // sizes arrive a little later, the list does not wait
                try { Sizes.load(null); } catch (Exception e) { Sizes.failed = true; }
                runOnUiThread(() -> adapter.notifyDataSetChanged());
            }).start();
            Map<String, Item> map = new HashMap<>();
            for (ApplicationInfo a : pm.getInstalledApplications(0)) {
                if (restore && !found.containsKey(a.packageName)) continue;
                Item it = new Item();
                it.info = a;
                it.pkg = a.packageName;
                it.label = a.loadLabel(pm).toString();
                it.system = (a.flags & ApplicationInfo.FLAG_SYSTEM) != 0;
                map.put(it.pkg, it);
            }
            if (restore)
                for (String pkg : found.keySet()) {
                    if (map.containsKey(pkg)) continue;
                    Item it = new Item();
                    it.pkg = pkg;
                    try { it.label = Core.su("cat " + Core.q(Core.apps() + "/" + pkg + "/" + found.get(pkg).get(0) + "/label.txt")); }
                    catch (Exception e) { it.label = pkg; }
                    map.put(pkg, it);
                }
            final List<Item> items = new ArrayList<>(map.values());
            Collections.sort(items, (x, y) -> x.label.compareToIgnoreCase(y.label));
            final Map<String, List<String>> result = found;
            final String problem = error;
            runOnUiThread(() -> {
                all.clear();
                all.addAll(items);
                saved = result;
                apply();
                if (problem != null && !Core.noRoot)
                    Core.message(this, "Root access needed", "Allow root for My Backup in your root manager, then reopen.\n\n" + problem);
            });
        }).start();
    }

    void apply() {
        shown.clear();
        for (Item it : all) {
            if (restore) {
                if (tab == 1 && it.info == null) continue;
                if (tab == 2 && it.info != null) continue;
            } else {
                if (tab == 0 && it.system) continue;
                if (tab == 1 && !it.system) continue;
                if (tab == 2 && (it.system || saved.containsKey(it.pkg))) continue;
            }
            if (query.length() > 0 && !it.label.toLowerCase().contains(query) && !it.pkg.toLowerCase().contains(query)) continue;
            shown.add(it);
        }
        for (int n = 0; n < 3; n++) tabs[n].setBackground(Core.round(this, n == tab ? Core.BLUE : Core.CARD, 30));
        count.setText(shown.size() + " shown  •  " + picked.size() + " selected in total");
        selectAll.setText(allPicked() ? "Unselect these" : "Select all");
        for (int n = 0; n < 3; n++) tabs[n].setTextColor(n == tab ? Core.INK : Core.TEXT);
        action.setText((restore ? "Restore" : "Back up apps only") + (picked.isEmpty() ? "" : "  (" + picked.size() + " apps)"));
        action.setAlpha(picked.isEmpty() ? 0.5f : 1f);
        adapter.notifyDataSetChanged();
    }

    View row(Item it, View old) {
        LinearLayout v;
        if (old == null) {
            v = new LinearLayout(this);
            v.setGravity(Gravity.CENTER_VERTICAL);
            v.setPadding(dp(14), dp(12), dp(6), dp(12));
            v.addView(new ImageView(this), new LinearLayout.LayoutParams(dp(48), dp(48)));
            LinearLayout t = Core.column(this);
            t.setPadding(dp(14), 0, dp(6), 0);
            t.addView(Core.text(this, "", 17, Core.TEXT));
            t.addView(Core.text(this, "", 11, Core.MUTED));
            t.addView(Core.text(this, "", 12, Core.MUTED));
            v.addView(t, new LinearLayout.LayoutParams(0, -2, 1));
            TextView tick = Core.text(this, "", 18, Core.INK);
            tick.setGravity(Gravity.CENTER);
            LinearLayout touch = new LinearLayout(this);      // large touch area around the circle
            touch.setGravity(Gravity.CENTER);
            touch.addView(tick, new LinearLayout.LayoutParams(dp(32), dp(32)));
            v.addView(touch, new LinearLayout.LayoutParams(dp(54), dp(54)));
        } else v = (LinearLayout) old;

        boolean on = picked.contains(it.pkg);
        v.setBackground(Core.round(this, on ? Core.CHIP : Core.CARD, 20));
        Drawable d = icons.get(it.pkg);
        if (d == null) {
            d = it.info == null ? getPackageManager().getDefaultActivityIcon() : it.info.loadIcon(getPackageManager());
            icons.put(it.pkg, d);
        }
        ((ImageView) v.getChildAt(0)).setImageDrawable(d);
        LinearLayout t = (LinearLayout) v.getChildAt(1);
        ((TextView) t.getChildAt(0)).setText(it.label);
        ((TextView) t.getChildAt(1)).setText(it.info == null ? it.pkg : Sizes.line(it.info));
        TextView status = (TextView) t.getChildAt(2);
        List<String> list = saved.get(it.pkg);
        status.setText(list == null ? "○ Not backed up" : (old(list.get(0)) ? "● Old backup: " : "● Saved: ") + Core.ago(list.get(0)));
        status.setTextColor(list == null ? Core.MUTED : old(list.get(0)) ? 0xFFC27803 : Core.GREEN);
        LinearLayout touch = (LinearLayout) v.getChildAt(2);
        TextView tick = (TextView) touch.getChildAt(0);
        tick.setText(on ? "✓" : "");
        android.graphics.drawable.GradientDrawable circle = Core.round(this, on ? Core.BLUE : 0x00000000, 16);
        circle.setStroke(dp(2), on ? Core.BLUE : Core.MUTED);
        tick.setBackground(circle);
        touch.setOnClickListener(x -> {
            if (!picked.remove(it.pkg)) picked.add(it.pkg);
            apply();
        });
        touch.setFocusable(false);
        return v;
    }

    /** older than 30 days */
    boolean old(String stamp) {
        try {
            long time = new java.text.SimpleDateFormat("yyyy-MM-dd_HH-mm-ss", Locale.US).parse(stamp).getTime();
            return System.currentTimeMillis() - time > 30L * 24 * 60 * 60 * 1000;
        } catch (Exception e) { return false; }
    }

    void backupMenu(List<String> pkgs) {
        if (Core.noRoot) {
            Core.dialog(this).setTitle("Back up " + pkgs.size() + " app(s)")
                    .setMessage("APK files can be backed up without root. App data is not included.")
                    .setNegativeButton("Cancel", null)
                    .setPositiveButton("Back up APKs", (d, w) -> backupMany(pkgs, true, false)).show();
            return;
        }
        String[] names = {"APK + Data (recommended)", "APK only", "Data only"};
        Core.dialog(this).setTitle("Back up " + pkgs.size() + " app(s)")
                .setItems(names, (d, i) -> {
                    if (i == 1) { Vault.pending = null; backupMany(pkgs, true, false); }   // APK only: nothing to lock
                    else Vault.choose(this, () -> backupMany(pkgs, i != 2, true));
                }).show();
    }

    void backupMany(List<String> pkgs, boolean apk, boolean data) {
        final char[] pass = Vault.pending;
        Vault.pending = null;
        Core.work(this, "Backup", status -> {
            StringBuilder made = new StringBuilder(), all = new StringBuilder();
            int ok = 0, n = 0;
            StringBuilder errors = new StringBuilder();
            for (String pkg : pkgs) {
                if (Core.cancel) break;
                Core.progress(this, status, ++n, pkgs.size(), pkg);
                try { String stamp = Core.backup(this, pkg, apk, data); all.append(pkg).append(' ').append(stamp).append('\n'); if (apk) made.append(pkg).append(' ').append(stamp).append('\n'); ok++; }
                catch (Exception e) { errors.append('\n').append(pkg).append(": ").append(e.getMessage()); }
            }
            Vault.lockApps(all.toString(), pass);
            Core.record(made.toString());
            return ok + " of " + pkgs.size() + " apps backed up" + errors;
        }, () -> { picked.clear(); load(); });
    }

    void chooseBackup(String pkg) {
        List<String> list = saved.get(pkg);
        if (list == null) return;
        String[] labels = new String[list.size()];
        for (int n = 0; n < labels.length; n++) labels[n] = Core.ago(list.get(n)) + "\n" + list.get(n);
        Core.dialog(this).setTitle("Choose backup").setItems(labels, (d, i) ->
                restoreMenu(Collections.singletonList(pkg), list.get(i))).show();
    }

    /** stamp == null means: latest backup of each app */
    void restoreMenu(List<String> pkgs, String stamp) {
        String[] names = {"APK + Data", "APK only", "Data only"};
        Core.dialog(this).setTitle("Restore " + pkgs.size() + " app(s)").setItems(names, (d, i) ->
                Core.dialog(this).setTitle("Restore " + names[i])
                        .setMessage(i == 1 ? "The ticked apps will be installed." : "Current data of these apps will be erased and replaced.")
                        .setNegativeButton("Cancel", null)
                        .setPositiveButton("Restore", (x, y) -> restoreMany(pkgs, stamp, i != 2, i != 1)).show()).show();
    }

    void restoreMany(List<String> pkgs, String stamp, boolean apk, boolean data) {
        Core.work(this, "Restore", status -> {
            int ok = 0, n = 0;
            StringBuilder errors = new StringBuilder();
            for (String pkg : pkgs) {
                if (Core.cancel) break;
                Core.progress(this, status, ++n, pkgs.size(), pkg);
                try {
                    if (pkg.equals(getPackageName())) throw new Exception("cannot restore itself");
                    String use = stamp != null ? stamp : saved.get(pkg).get(0);
                    if (apk) Core.restoreApk(this, pkg, use);
                    if (data) Core.restoreData(this, pkg, use);
                    ok++;
                } catch (Exception e) { errors.append('\n').append(pkg).append(": ").append(e.getMessage()); }
            }
            return ok + " of " + pkgs.size() + " apps restored" + errors;
        }, () -> { picked.clear(); load(); });
    }
}
EOF

cat > "$J/DetailActivity.java" <<'EOF'
package __PKG__;

import android.app.*;
import android.content.*;
import android.content.pm.*;
import android.graphics.Typeface;
import android.net.Uri;
import android.os.Bundle;
import android.view.*;
import android.widget.*;
import java.io.File;
import java.util.*;

public class DetailActivity extends Activity {
    String pkg;
    boolean apk = true, data = true;
    LinearLayout page;

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        Core.init(this);
        pkg = getIntent().getStringExtra("pkg");
        ScrollView scroll = new ScrollView(this);
        Core.insets(scroll);
        page = Core.column(this);
        page.setPadding(dp(12), dp(12), dp(12), dp(20));
        scroll.addView(page);
        setContentView(scroll);
    }

    @Override
    protected void onResume() {
        super.onResume();
        load();
    }

    int dp(int v) { return Core.dp(this, v); }

    void add(LinearLayout parent, View v, int top) {
        LinearLayout.LayoutParams p = new LinearLayout.LayoutParams(-1, -2);
        p.topMargin = dp(top);
        parent.addView(v, p);
    }

    LinearLayout card() {
        LinearLayout c = Core.column(this);
        c.setPadding(dp(18), dp(18), dp(18), dp(18));
        c.setBackground(Core.round(this, Core.CARD, 22));
        return c;
    }

    void load() {
        new Thread(() -> {
            long dataSize = -1;
            List<String> list = new ArrayList<>();
            String error = null;
            try {
                Map<String, List<String>> map = Core.backups();
                if (map.containsKey(pkg)) list = map.get(pkg);
                Sizes.load(pkg);
                dataSize = Sizes.get(Sizes.data, pkg) + Sizes.get(Sizes.resources, pkg);
            } catch (Exception e) { error = e.getMessage(); }
            final long size = dataSize;
            final List<String> found = list;
            final String problem = error;
            runOnUiThread(() -> {
                if (isDestroyed()) return;
                draw(size, found);
                if (problem != null) Core.message(this, "Root needed", problem);
            });
        }).start();
    }

    void draw(long dataSize, List<String> list) {
        PackageManager pm = getPackageManager();
        PackageInfo info = null;
        try { info = pm.getPackageInfo(pkg, 0); }
        catch (PackageManager.NameNotFoundException e) { }
        if (info == null) { finish(); return; }        // app was uninstalled
        ApplicationInfo a = info.applicationInfo;
        String label = a.loadLabel(pm).toString();
        long apkSize = new File(a.sourceDir).length();
        if (a.splitSourceDirs != null) for (String f : a.splitSourceDirs) apkSize += new File(f).length();
        page.removeAllViews();

        LinearLayout head = new LinearLayout(this);
        head.setGravity(Gravity.CENTER_VERTICAL);
        ImageView back = Core.button(this, R.drawable.ic_back, Core.TEXT);
        back.setOnClickListener(v -> finish());
        head.addView(back, new LinearLayout.LayoutParams(dp(44), dp(44)));
        LinearLayout names = Core.column(this);
        names.setPadding(dp(16), 0, 0, 0);
        names.addView(Core.text(this, label, 20, Core.TEXT));
        names.addView(Core.text(this, "Backup and Restore", 14, Core.MUTED));
        head.addView(names);
        page.addView(head);

        LinearLayout main = card();
        LinearLayout top = new LinearLayout(this);
        ImageView icon = new ImageView(this);
        icon.setImageDrawable(a.loadIcon(pm));
        top.addView(icon, new LinearLayout.LayoutParams(dp(52), dp(52)));
        LinearLayout t = Core.column(this);
        t.setPadding(dp(18), 0, 0, 0);
        t.addView(Core.text(this, pkg, 13, Core.MUTED));
        t.addView(Core.text(this, label, 18, Core.TEXT));
        t.addView(Core.text(this, info.versionName + " (" + info.versionCode + ")", 15, Core.TEXT));
        TextView remove = Core.pill(this, "Uninstall", Core.CHIP, Core.BLUE);
        remove.setOnClickListener(v -> startActivity(new Intent(Intent.ACTION_DELETE, Uri.fromParts("package", pkg, null))));
        LinearLayout.LayoutParams rp = new LinearLayout.LayoutParams(-2, -2);
        rp.topMargin = dp(10);
        t.addView(remove, rp);
        top.addView(t, new LinearLayout.LayoutParams(0, -2, 1));
        main.addView(top);
        add(main, Core.text(this, "Installed: " + android.text.format.DateUtils.getRelativeTimeSpanString(info.firstInstallTime)
                + " (" + Core.size(apkSize) + ")", 14, Core.TEXT), 20);

        LinearLayout chips = new LinearLayout(this);
        chips.addView(chip("APKs", Core.size(apkSize), R.drawable.ic_apps, true), new LinearLayout.LayoutParams(0, -2, 1));
        LinearLayout.LayoutParams cp = new LinearLayout.LayoutParams(0, -2, 1);
        cp.leftMargin = dp(10);
        chips.addView(chip("Data + files", dataSize < 0 ? "unknown" : Core.size(dataSize), R.drawable.ic_folder, false), cp);
        add(main, chips, 14);
        add(main, Core.text(this, "Resources (OBB, media, files): " + Core.size(Sizes.get(Sizes.resources, pkg))
                + "\nFull backup: " + Core.size(apkSize + Math.max(0, dataSize)), 14, Core.TEXT), 10);

        TextView go = Core.pill(this, "+  Backup", Core.BLUE, Core.INK);
        go.setOnClickListener(v -> {
            if (!apk && !data) { Core.message(this, "Nothing selected", "Select APKs or Data."); return; }
            final Runnable start = () -> {
                final char[] pass = Vault.pending;
                Vault.pending = null;
                Core.work(this, "Backup", s -> {
                    String stamp = Core.backup(this, pkg, apk, data);
                    Vault.lockApps(pkg + " " + stamp + "\n", pass);
                    if (apk) Core.record(pkg + " " + stamp + "\n");
                    return "Backup complete";
                }, this::load);
            };
            if (data) Vault.choose(this, start);
            else { Vault.pending = null; start.run(); }
        });
        add(main, go, 16);
        add(page, main, 14);

        LinearLayout device = card();
        TextView h = Core.text(this, "Device backups", 20, Core.TEXT);
        h.setGravity(Gravity.CENTER);
        device.addView(h);
        if (list.isEmpty()) {
            ImageView empty = Core.button(this, R.drawable.ic_folder, Core.BLUE);
            LinearLayout.LayoutParams ep = new LinearLayout.LayoutParams(dp(80), dp(80));
            ep.topMargin = dp(18);
            ep.gravity = Gravity.CENTER_HORIZONTAL;
            device.addView(empty, ep);
            TextView none = Core.text(this, "No backup on device", 15, Core.MUTED);
            none.setGravity(Gravity.CENTER);
            add(device, none, 12);
        }
        for (String stamp : list) {
            TextView row = Core.pill(this, Core.ago(stamp) + "\n" + stamp, Core.CHIP, Core.TEXT);
            row.setOnClickListener(v -> backupMenu(stamp));
            add(device, row, 10);
        }
        add(page, device, 14);
    }

    View chip(String name, String size, int res, boolean isApk) {
        LinearLayout c = new LinearLayout(this);
        c.setGravity(Gravity.CENTER_VERTICAL);
        c.setPadding(dp(14), dp(12), dp(10), dp(12));
        ImageView i = new ImageView(this);
        i.setImageDrawable(Art.tile(this, res, isApk ? Core.BLUE : 0xFFFF9F5A));
        c.addView(i, new LinearLayout.LayoutParams(dp(42), dp(44)));
        LinearLayout t = Core.column(this);
        t.setPadding(dp(12), 0, 0, 0);
        TextView n = Core.text(this, name, 16, Core.BLUE);
        n.setTypeface(Typeface.DEFAULT_BOLD);
        t.addView(n);
        t.addView(Core.text(this, size, 12, Core.MUTED));
        c.addView(t);
        c.setBackground(Core.round(this, Core.CHIP, 26));
        c.setAlpha((isApk ? apk : data) ? 1f : 0.4f);
        c.setOnClickListener(v -> {
            if (isApk) apk = !apk;
            else data = !data;
            c.setAlpha((isApk ? apk : data) ? 1f : 0.4f);
        });
        return c;
    }

    void backupMenu(String stamp) {
        String[] names = {"Restore APK", "Restore Data", "Delete this backup"};
        Core.dialog(this).setTitle(stamp).setItems(names, (d, i) -> {
            String warn = i == 0 ? "Install this APK over the current app?"
                    : i == 1 ? "Current app data will be erased and replaced by this backup."
                    : "This backup will be permanently deleted.";
            Core.dialog(this).setTitle(names[i]).setMessage(warn).setNegativeButton("Cancel", null)
                    .setPositiveButton("Continue", (x, y) -> Core.work(this, names[i], s -> {
                        if (i == 0) Core.restoreApk(this, pkg, stamp);
                        else if (i == 1) Core.restoreData(this, pkg, stamp);
                        else Core.su("rm -rf " + Core.q(Core.apps() + "/" + pkg + "/" + stamp));
                        return "Done";
                    }, this::load)).show();
        }).show();
    }
}
EOF
cat > "$J/WifiActivity.java" <<'EOF'
package __PKG__;

import android.app.*;
import android.content.*;
import android.graphics.Typeface;
import android.os.Bundle;
import android.text.*;
import android.view.*;
import android.widget.*;
import java.util.*;

public class WifiActivity extends Activity {
    final List<String[]> all = new ArrayList<>(), shown = new ArrayList<>();
    final Set<String> visible = new HashSet<>();   // rows whose password is shown
    Set<String> picked;
    String dir, query = "";                        // dir != null means restore
    boolean showAll = false;
    TextView filter;
    TextView count, selectAll, action;
    LinearLayout rows;

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        Core.init(this);
        dir = getIntent().getStringExtra("dir");
        picked = dir == null ? Core.wifiPicked : new HashSet<String>();
        LinearLayout root = Core.column(this);
        Core.insets(root);

        LinearLayout top = new LinearLayout(this);
        top.setGravity(Gravity.CENTER_VERTICAL);
        ImageView back = Core.button(this, R.drawable.ic_back, Core.TEXT);
        back.setOnClickListener(v -> finish());
        top.addView(back, new LinearLayout.LayoutParams(dp(44), dp(44)));
        TextView title = Core.text(this, dir == null ? "Wi-Fi passwords" : "Restore Wi-Fi", 22, Core.TEXT);
        title.setTypeface(Typeface.DEFAULT_BOLD);
        title.setPadding(dp(14), 0, 0, 0);
        top.addView(title);
        margin(root, top);

        EditText search = new EditText(this);
        search.setHint("Search network");
        search.setSingleLine(true);
        search.setTextColor(Core.TEXT);
        search.setHintTextColor(Core.MUTED);
        search.setBackground(Core.round(this, Core.CARD, 16));
        search.setPadding(dp(16), dp(12), dp(16), dp(12));
        search.addTextChangedListener(new TextWatcher() {
            public void beforeTextChanged(CharSequence s, int a, int b, int c) { }
            public void onTextChanged(CharSequence s, int a, int b, int c) { query = s.toString().toLowerCase(); draw(); }
            public void afterTextChanged(Editable e) { }
        });
        margin(root, search);
        if (dir == null) {
            filter = Core.pill(this, "", Core.CARD, Core.BLUE);
            filter.setOnClickListener(v -> { showAll = !showAll; draw(); });
            margin(root, filter);
        }

        LinearLayout line = new LinearLayout(this);
        line.setGravity(Gravity.CENTER_VERTICAL);
        count = Core.text(this, "Loading...", 14, Core.MUTED);
        line.addView(count, new LinearLayout.LayoutParams(0, -2, 1));
        selectAll = Core.pill(this, "Select all", Core.CHIP, Core.BLUE);
        selectAll.setOnClickListener(v -> {
            boolean full = allPicked();
            for (String[] n : shown) {
                if (full) picked.remove(Restore.key(n));
                else picked.add(Restore.key(n));
            }
            draw();
        });
        line.addView(selectAll);
        margin(root, line);

        ScrollView scroll = new ScrollView(this);
        rows = Core.column(this);
        rows.setPadding(dp(14), 0, dp(14), 0);
        scroll.addView(rows);
        root.addView(scroll, new LinearLayout.LayoutParams(-1, 0, 1));

        if (dir == null) {
            TextView done = Core.pill(this, "Done  (add to full backup)", Core.CHIP, Core.BLUE);
            done.setOnClickListener(v -> finish());
            margin(root, done);
        }
        action = Core.pill(this, "", Core.BLUE, Core.INK);
        action.setOnClickListener(v -> act());
        margin(root, action);
        setContentView(root);
        load();
    }

    int dp(int v) { return Core.dp(this, v); }

    void margin(LinearLayout root, View v) {
        LinearLayout.LayoutParams p = new LinearLayout.LayoutParams(-1, -2);
        p.setMargins(dp(14), dp(5), dp(14), dp(5));
        root.addView(v, p);
    }

    void load() {
        new Thread(() -> {
            List<String[]> found = new ArrayList<>();
            String error = null;
            try {
                if (dir == null) found = Restore.wifiList(Restore.wifiStore());
                else found = Restore.read(this, Core.su("[ -f " + Core.q(dir + "/wifi.json") + " ] && echo yes; true").equals("yes")
                        ? dir + "/wifi.json" : dir + "/wifi.xml");
            } catch (Exception e) { error = e.getMessage(); }
            final List<String[]> result = found;
            final String problem = error;
            runOnUiThread(() -> {
                if (isDestroyed()) return;
                all.addAll(result);
                Collections.sort(all, (x, y) -> x[0].compareToIgnoreCase(y[0]));
                draw();
                if (problem != null) Core.message(this, "Could not read Wi-Fi", problem);
            });
        }).start();
    }

    boolean allPicked() {
        if (shown.isEmpty()) return false;
        for (String[] n : shown) if (!picked.contains(Restore.key(n))) return false;
        return true;
    }

    void draw() {
        shown.clear();
        rows.removeAllViews();
        for (String[] n : all)
            if (n[0].toLowerCase().contains(query) && (dir != null || showAll || "true".equals(n[4]))) shown.add(n);
        if (filter != null) filter.setText(showAll ? "Showing: all saved  (tap for used only)" : "Showing: used on this phone  (tap for all)");
        for (String[] n : shown) {
            final String key = Restore.key(n);
            boolean on = picked.contains(key);
            LinearLayout card = new LinearLayout(this);
            card.setGravity(Gravity.CENTER_VERTICAL);
            card.setPadding(dp(14), dp(12), dp(12), dp(12));
            card.setBackground(Core.round(this, on ? Core.CHIP : Core.CARD, 20));
            ImageView icon = new ImageView(this);
            icon.setImageDrawable(Art.tile(this, R.drawable.ic_wifi, 0xFF0E9F6E));
            card.addView(icon, new LinearLayout.LayoutParams(dp(36), dp(36)));
            LinearLayout t = Core.column(this);
            t.setPadding(dp(14), 0, dp(8), 0);
            t.addView(Core.text(this, n[0], 17, Core.TEXT));
            String secret = n[2] == null ? "Open network" : n[1].toUpperCase() + "  •  " + (visible.contains(key) ? n[2] : "••••••••");
            t.addView(Core.text(this, secret, 13, Core.MUTED));
            card.addView(t, new LinearLayout.LayoutParams(0, -2, 1));
            CheckBox box = new CheckBox(this);
            box.setChecked(on);
            box.setOnClickListener(v -> {
                if (!picked.remove(key)) picked.add(key);
                draw();
            });
            card.addView(box);
            card.setOnClickListener(v -> details(n, key));
            LinearLayout.LayoutParams p = new LinearLayout.LayoutParams(-1, -2);
            p.bottomMargin = dp(8);
            rows.addView(card, p);
        }
        count.setText(shown.size() + " networks  •  " + picked.size() + " selected");
        selectAll.setText(allPicked() ? "Unselect all" : "Select all");
        action.setText((dir == null ? "Back up Wi-Fi only" : "Restore selected") + (picked.isEmpty() ? "" : "  (" + picked.size() + ")"));
        action.setAlpha(picked.isEmpty() ? 0.5f : 1f);
    }

    void details(String[] n, String key) {
        if (n[2] == null) return;
        String[] options = {visible.contains(key) ? "Hide password" : "Show password", "Copy password"};
        Core.dialog(this).setTitle(n[0]).setItems(options, (d, i) -> {
            if (i == 0) {
                if (!visible.remove(key)) visible.add(key);
                draw();
            } else {
                ((android.content.ClipboardManager) getSystemService(CLIPBOARD_SERVICE)).setPrimaryClip(ClipData.newPlainText("Wi-Fi password", n[2]));
                Toast.makeText(this, "Password copied", Toast.LENGTH_SHORT).show();
            }
        }).show();
    }

    void act() {
        if (picked.isEmpty()) {
            Core.message(this, "Nothing selected", "Tick a network or tap Select all.");
            return;
        }
        final List<String[]> chosen = new ArrayList<>();
        for (String[] n : all) if (picked.contains(Restore.key(n))) chosen.add(n);
        Core.work(this, dir == null ? "Wi-Fi backup" : "Wi-Fi restore", status -> {
            if (dir != null) return Restore.add(chosen);
            String folder = new java.text.SimpleDateFormat("yyyy-MM-dd_HH-mm-ss", Locale.US).format(new Date());
            Core.newFolder(Core.base + "/" + folder);
            Restore.writeJson(this, Core.base + "/" + folder, chosen);
            return chosen.size() + " networks saved to " + Core.nice(Core.base) + "/" + folder;
        }, () -> { picked.clear(); draw(); });
    }
}
EOF
cat > "$J/PickActivity.java" <<'EOF'
package __PKG__;

import android.Manifest;
import android.app.*;
import android.content.pm.PackageManager;
import android.database.Cursor;
import android.graphics.Typeface;
import android.net.Uri;
import android.os.Bundle;
import android.provider.*;
import android.text.*;
import android.view.*;
import android.widget.*;
import java.util.*;

public class PickActivity extends Activity {
    static class Item { String key, title, sub; boolean phone = true; int count; }

    final List<Item> all = new ArrayList<>(), shown = new ArrayList<>();
    final Set<String> picked = new HashSet<>();
    int type;                      // 1 messages, 2 contacts, 3 calls
    boolean showAll = false;
    String query = "", permission;
    TextView count, selectAll, filter, backup;
    BaseAdapter adapter;

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        Core.init(this);
        type = getIntent().getIntExtra("type", 2);
        permission = type == 1 ? Manifest.permission.READ_SMS : type == 2 ? Manifest.permission.READ_CONTACTS : Manifest.permission.READ_CALL_LOG;
        LinearLayout root = Core.column(this);
        Core.insets(root);

        LinearLayout top = new LinearLayout(this);
        top.setGravity(Gravity.CENTER_VERTICAL);
        ImageView back = Core.button(this, R.drawable.ic_back, Core.TEXT);
        back.setOnClickListener(v -> finish());
        top.addView(back, new LinearLayout.LayoutParams(dp(44), dp(44)));
        TextView title = Core.text(this, MainActivity.TITLES[type], 22, Core.TEXT);
        title.setTypeface(Typeface.DEFAULT_BOLD);
        title.setPadding(dp(14), 0, 0, 0);
        top.addView(title);
        margin(root, top);

        EditText search = new EditText(this);
        search.setHint("Search name or number");
        search.setSingleLine(true);
        search.setTextColor(Core.TEXT);
        search.setHintTextColor(Core.MUTED);
        search.setBackground(Core.round(this, Core.CARD, 16));
        search.setPadding(dp(16), dp(12), dp(16), dp(12));
        search.addTextChangedListener(new TextWatcher() {
            public void beforeTextChanged(CharSequence s, int a, int b, int c) { }
            public void onTextChanged(CharSequence s, int a, int b, int c) { query = s.toString().toLowerCase(); apply(); }
            public void afterTextChanged(Editable e) { }
        });
        margin(root, search);

        filter = Core.pill(this, "", Core.CARD, Core.BLUE);
        filter.setOnClickListener(v -> { showAll = !showAll; picked.clear(); apply(); });
        if (type == 2) margin(root, filter);

        LinearLayout line = new LinearLayout(this);
        line.setGravity(Gravity.CENTER_VERTICAL);
        count = Core.text(this, "Loading...", 14, Core.MUTED);
        line.addView(count, new LinearLayout.LayoutParams(0, -2, 1));
        selectAll = Core.pill(this, "Select all", Core.CHIP, Core.BLUE);
        selectAll.setOnClickListener(v -> {
            boolean full = allPicked();
            for (Item it : shown) {
                if (full) picked.remove(it.key);
                else picked.add(it.key);
            }
            apply();
        });
        line.addView(selectAll);
        margin(root, line);

        ListView list = new ListView(this);
        list.setDivider(null);
        list.setDividerHeight(dp(8));
        list.setPadding(dp(14), 0, dp(14), 0);
        adapter = new BaseAdapter() {
            public int getCount() { return shown.size(); }
            public Object getItem(int i) { return shown.get(i); }
            public long getItemId(int i) { return i; }
            public View getView(int i, View old, ViewGroup parent) { return row(shown.get(i)); }
        };
        list.setAdapter(adapter);
        list.setOnItemClickListener((parent, v, i, id) -> {
            String key = shown.get(i).key;
            if (!picked.remove(key)) picked.add(key);
            apply();
        });
        root.addView(list, new LinearLayout.LayoutParams(-1, 0, 1));

        TextView done = Core.pill(this, "Done  (add to full backup)", Core.CHIP, Core.BLUE);
        done.setOnClickListener(v -> { if (keep()) finish(); });
        margin(root, done);
        backup = Core.pill(this, "", Core.BLUE, Core.INK);
        backup.setOnClickListener(v -> {
            if (!keep()) return;
            Core.solo = type;
            finish();
        });
        margin(root, backup);
        setContentView(root);

        if (checkSelfPermission(permission) == PackageManager.PERMISSION_GRANTED) load();
        else requestPermissions(new String[]{permission}, 1);
    }

    @Override
    public void onRequestPermissionsResult(int code, String[] p, int[] results) {
        if (results.length > 0 && results[0] == PackageManager.PERMISSION_GRANTED) load();
        else count.setText("Permission needed. Allow it in app info.");
    }

    boolean keep() {
        if (picked.isEmpty()) {
            Core.message(this, "Nothing selected", "Tick items or tap Select all.");
            return false;
        }
        Core.only[type] = new HashSet<>(picked);
        Core.on[type] = true;
        return true;
    }

    int dp(int v) { return Core.dp(this, v); }

    void margin(LinearLayout root, View v) {
        LinearLayout.LayoutParams p = new LinearLayout.LayoutParams(-1, -2);
        p.setMargins(dp(14), dp(5), dp(14), dp(5));
        root.addView(v, p);
    }

    void load() {
        new Thread(() -> {
            List<Item> items = new ArrayList<>();
            String error = null;
            try {
                if (type == 2) loadContacts(items);
                else loadGrouped(items);
            } catch (Exception e) { error = e.getMessage(); }
            final String problem = error;
            runOnUiThread(() -> {
                if (isDestroyed()) return;
                all.clear();
                all.addAll(items);
                if (Core.only[type] != null) picked.addAll(Core.only[type]);
                apply();
                if (problem != null) Core.message(this, "Could not read", problem);
            });
        }).start();
    }

    void loadContacts(List<Item> items) {
        Set<Long> onPhone = Core.phoneContacts(this);
        try (Cursor c = getContentResolver().query(ContactsContract.Contacts.CONTENT_URI,
                new String[]{ContactsContract.Contacts.LOOKUP_KEY, ContactsContract.Contacts._ID, ContactsContract.Contacts.DISPLAY_NAME},
                null, null, ContactsContract.Contacts.DISPLAY_NAME + " COLLATE NOCASE")) {
            while (c != null && c.moveToNext()) {
                Item it = new Item();
                it.key = c.getString(0);
                it.phone = onPhone.contains(c.getLong(1));
                it.title = c.getString(2) == null ? "(no name)" : c.getString(2);
                it.sub = it.phone ? "Saved on phone" : "Account contact";
                items.add(it);
            }
        }
    }

    /** one row per number, newest first */
    void loadGrouped(List<Item> items) {
        Uri uri = type == 1 ? Telephony.Sms.CONTENT_URI : CallLog.Calls.CONTENT_URI;
        String column = type == 1 ? "address" : "number";
        Map<String, Item> map = new LinkedHashMap<>();
        try (Cursor c = getContentResolver().query(uri, new String[]{column}, null, null, "date DESC")) {
            while (c != null && c.moveToNext()) {
                String key = c.getString(0);
                if (key == null || key.isEmpty()) continue;
                Item it = map.get(key);
                if (it == null) {
                    it = new Item();
                    it.key = key;
                    it.title = name(key);
                    map.put(key, it);
                }
                it.count++;
            }
        }
        for (Item it : map.values()) {
            it.sub = it.key + "  •  " + it.count + (type == 1 ? " messages" : " calls");
            items.add(it);
        }
    }

    String name(String number) {
        if (checkSelfPermission(Manifest.permission.READ_CONTACTS) != PackageManager.PERMISSION_GRANTED) return number;
        try (Cursor c = getContentResolver().query(Uri.withAppendedPath(ContactsContract.PhoneLookup.CONTENT_FILTER_URI, Uri.encode(number)),
                new String[]{ContactsContract.PhoneLookup.DISPLAY_NAME}, null, null, null)) {
            if (c != null && c.moveToFirst() && c.getString(0) != null) return c.getString(0);
        } catch (Exception e) { }
        return number;
    }

    boolean allPicked() {
        if (shown.isEmpty()) return false;
        for (Item it : shown) if (!picked.contains(it.key)) return false;
        return true;
    }

    void apply() {
        shown.clear();
        for (Item it : all) {
            if (type == 2 && !showAll && !it.phone) continue;
            if (!it.title.toLowerCase().contains(query) && !it.sub.toLowerCase().contains(query)) continue;
            shown.add(it);
        }
        filter.setText(showAll ? "Showing: all accounts  (tap for phone only)" : "Showing: phone contacts  (tap for all)");
        count.setText(shown.size() + " shown  •  " + picked.size() + " selected");
        selectAll.setText(allPicked() ? "Unselect all" : "Select all");
        backup.setText("Back up these only" + (picked.isEmpty() ? "" : "  (" + picked.size() + ")"));
        backup.setAlpha(picked.isEmpty() ? 0.5f : 1f);
        adapter.notifyDataSetChanged();
    }

    View row(Item it) {
        boolean on = picked.contains(it.key);
        LinearLayout v = new LinearLayout(this);
        v.setGravity(Gravity.CENTER_VERTICAL);
        v.setPadding(dp(14), dp(12), dp(12), dp(12));
        v.setBackground(Core.round(this, on ? Core.CHIP : Core.CARD, 20));
        TextView letter = Core.text(this, it.title.isEmpty() ? "#" : it.title.substring(0, it.title.offsetByCodePoints(0, 1)).toUpperCase(), 18, 0xFFFFFFFF);
        letter.setGravity(Gravity.CENTER);
        int[] colors = {0xFF2450E6, 0xFF0E9F6E, 0xFF7C3AED, 0xFFEA7A0B, 0xFFDB2777};
        letter.setBackground(Core.round(this, colors[(it.title.hashCode() & 0x7fffffff) % colors.length], 22));
        v.addView(letter, new LinearLayout.LayoutParams(dp(44), dp(44)));
        LinearLayout t = Core.column(this);
        t.setPadding(dp(14), 0, dp(8), 0);
        t.addView(Core.text(this, it.title, 16, Core.TEXT));
        t.addView(Core.text(this, it.sub, 12, Core.MUTED));
        v.addView(t, new LinearLayout.LayoutParams(0, -2, 1));
        CheckBox box = new CheckBox(this);
        box.setChecked(on);
        box.setClickable(false);
        box.setFocusable(false);
        v.addView(box);
        return v;
    }
}
EOF
cat > "$J/Task.java" <<'EOF'
package __PKG__;

import android.content.Context;
import android.net.Uri;
import java.text.SimpleDateFormat;
import java.util.*;

/** State of the running backup / restore. The screen and the notification both read it. */
public class Task {
    interface Undo { void run() throws Exception; }

    static volatile boolean active, finished, stopped, sealed, asking, undoing, restore;
    static volatile String step = "", name = "", pkg = null, result = "", tar = null, safety = "";
    static volatile int index, total;
    static Uri contacts;
    static Runnable onCommit;
    static final List<String> done = Collections.synchronizedList(new ArrayList<String>());
    static final Set<String> seen = new HashSet<>(), dataTouched = new HashSet<>();
    static final Map<String, List<String[]>> aside = new HashMap<>();   // pkg -> {folder, old copy}
    static final Map<String, String> ids = new HashMap<>();            // pkg -> device ID from backup
    static volatile boolean reboot;
    private static final Deque<Undo> steps = new ArrayDeque<>();

    static void begin(String title) {
        restore = title.toLowerCase(Locale.US).contains("restore");
        active = true;
        finished = stopped = sealed = asking = undoing = false;
        step = "Getting ready..."; name = ""; pkg = null; result = ""; tar = null;
        index = total = 0;
        contacts = null; onCommit = null;
        done.clear(); seen.clear(); dataTouched.clear(); steps.clear(); aside.clear(); ids.clear(); reboot = false;
        safety = "/data/local/tmp/mybackup_undo/" + new SimpleDateFormat("yyyyMMdd_HHmmss", Locale.US).format(new Date());
    }

    static void item(Context c, int i, int count, String id) {
        if (!name.isEmpty()) done.add(name);
        String label = id;
        try { label = c.getPackageManager().getApplicationLabel(c.getPackageManager().getApplicationInfo(id, 0)).toString(); }
        catch (Exception ignored) { }
        index = i; total = count; pkg = id; name = label; step = "";
    }

    static void step(String s) {
        if (s.isEmpty()) return;
        if (!name.isEmpty()) done.add(name);
        name = ""; pkg = null; total = 0; step = s;
    }

    static int percent() { return finished ? 100 : total > 0 ? (index - 1) * 100 / total : -1; }

    static synchronized void undo(Undo u) { if (active) steps.push(u); }

    static void cancel() {
        synchronized (Task.class) {
            if (active && !sealed) Core.cancel = true;
            asking = false;
            if (!Core.cancel) return;
        }
        final String running = tar;
        if (running != null) new Thread(() -> {
            try { Core.su("pkill -f " + Core.q(running)); } catch (Exception ignored) { }
        }).start();
    }

    /** the job pauses here while the user is deciding */
    static void hold() {
        while (asking && !Core.cancel) {
            try { Thread.sleep(200); } catch (InterruptedException e) { return; }
        }
    }

    static void seal() {
        hold();
        synchronized (Task.class) { sealed = true; }
    }

    static String rollback() {
        undoing = true;
        StringBuilder bad = new StringBuilder();
        while (true) {
            Undo u;
            synchronized (Task.class) { u = steps.poll(); }
            if (u == null) break;
            try { u.run(); } catch (Exception e) { bad.append('\n').append(e.getMessage()); }
        }
        if (bad.length() == 0) clean();
        if (bad.length() > 0)
            return "Stopped, but some items could not be " + (restore ? "undone. Safety copies are kept in " + safety : "deleted.") + bad;
        return restore ? "Everything this restore changed has been removed or put back as it was."
                : "All files of this backup have been deleted.";
    }

    static void commit() {
        if (onCommit != null) onCommit.run();
        synchronized (Task.class) { steps.clear(); }
        clean();
    }

    private static void clean() {
        if (restore) try {
            aside.clear();
            Core.su("rm -rf " + Core.q(safety) + " " + Core.q(Extra.MEDIA_OLD + "/" + Extra.stamp()) + " " + Core.q(Extra.DE_OLD + "/" + Extra.stamp()));
        } catch (Exception ignored) { }
    }

    static void finish(String text, boolean wasStopped) {
        result = text;
        stopped = wasStopped;
        Vault.known.clear();
        if (stopped) contacts = null;
        undoing = asking = active = false;
        finished = true;
    }

    static String heading() {
        String what = restore ? "Restore" : "Backup";
        if (finished) return what + (stopped ? " cancelled" : result.startsWith("FAILED") ? " failed" : " finished");
        if (undoing) return restore ? "Undoing restore..." : "Deleting backup...";
        if (Core.cancel) return "Stopping...";
        return restore ? "Restoring" : "Backing up";
    }

    static String detail() {
        if (finished) return result.split("\n")[0];
        if (undoing) return "Please wait, do not restart the phone";
        if (name.isEmpty()) return step;
        return name + (total > 1 ? "  \u2022  " + index + " of " + total : "");
    }
}
EOF

cat > "$J/TaskService.java" <<'EOF'
package __PKG__;

import android.app.*;
import android.content.*;
import android.os.*;

/** Keeps the job alive in the background and shows it in the notification panel. */
public class TaskService extends Service {
    static final String LIVE = "live", DONE = "done";
    private final Handler handler = new Handler(Looper.getMainLooper());
    private PowerManager.WakeLock lock;
    private String shown = "";

    private final Runnable tick = new Runnable() {
        public void run() {
            NotificationManager nm = (NotificationManager) getSystemService(NOTIFICATION_SERVICE);
            if (Task.finished) {
                stopForeground(true);
                nm.notify(2, build(DONE));
                stopSelf();
                return;
            }
            String now = Task.heading() + Task.detail() + Task.percent();
            if (!now.equals(shown)) { shown = now; nm.notify(1, build(LIVE)); }
            handler.postDelayed(this, 700);
        }
    };

    private PendingIntent open(int code, boolean ask) {
        Intent i = new Intent(this, ProgressActivity.class).putExtra("ask", ask)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_SINGLE_TOP);
        return PendingIntent.getActivity(this, code, i, PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
    }

    private Notification build(String channel) {
        Notification.Builder b = Build.VERSION.SDK_INT >= 26 ? new Notification.Builder(this, channel) : new Notification.Builder(this);
        int percent = Task.percent();
        boolean live = channel.equals(LIVE);
        b.setSmallIcon(Task.restore ? R.drawable.ic_restore : R.drawable.ic_backup)
                .setContentTitle(Task.heading() + (live && percent >= 0 && !Task.undoing ? "  " + percent + "%" : ""))
                .setContentText(Task.detail())
                .setContentIntent(open(1, false))
                .setOnlyAlertOnce(true)
                .setOngoing(live)
                .setAutoCancel(!live);
        if (live) {
            b.setProgress(100, Math.max(percent, 0), percent < 0 || Task.undoing);
            if (!Task.sealed && !Core.cancel) b.addAction(new Notification.Action.Builder(null, "Cancel", open(2, true)).build());
            if (Build.VERSION.SDK_INT >= 31) b.setForegroundServiceBehavior(Notification.FOREGROUND_SERVICE_IMMEDIATE);
        }
        return b.build();
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int id) {
        NotificationManager nm = (NotificationManager) getSystemService(NOTIFICATION_SERVICE);
        if (Build.VERSION.SDK_INT >= 26) {
            nm.createNotificationChannel(new NotificationChannel(LIVE, "Backup progress", NotificationManager.IMPORTANCE_LOW));
            nm.createNotificationChannel(new NotificationChannel(DONE, "Backup results", NotificationManager.IMPORTANCE_DEFAULT));
        }
        nm.cancel(2);
        startForeground(1, build(LIVE));
        if (lock == null) {
            lock = ((PowerManager) getSystemService(POWER_SERVICE)).newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "mybackup:task");
            lock.acquire(6 * 60 * 60 * 1000L);
        }
        handler.removeCallbacks(tick);
        handler.post(tick);
        return START_NOT_STICKY;
    }

    @Override
    public void onDestroy() {
        handler.removeCallbacks(tick);
        if (lock != null && lock.isHeld()) lock.release();
        super.onDestroy();
    }

    @Override
    public IBinder onBind(Intent intent) { return null; }
}
EOF

cat > "$J/ProgressActivity.java" <<'EOF'
package __PKG__;

import android.app.*;
import android.content.*;
import android.content.pm.PackageManager;
import android.graphics.*;
import android.os.*;
import android.view.*;
import android.widget.*;

/** Full screen live progress with a safe Cancel. */
public class ProgressActivity extends Activity {
    private final Handler handler = new Handler(Looper.getMainLooper());
    private Ring ring;
    private TextView title, name, count, log, stop, hide, contacts, restart;
    private ImageView icon;
    private LinearLayout logCard;
    private AlertDialog question;
    private String iconFor = "";

    private final Runnable tick = new Runnable() {
        public void run() {
            update();
            handler.postDelayed(this, Task.finished ? 500 : 60);
        }
    };

    private int dp(int v) { return Core.dp(this, v); }

    private void put(LinearLayout box, View v, int w, int h, int top) {
        LinearLayout.LayoutParams p = new LinearLayout.LayoutParams(w, h);
        p.topMargin = dp(top);
        p.gravity = Gravity.CENTER_HORIZONTAL;
        box.addView(v, p);
    }

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        Core.init(this);
        if (!Task.active && !Task.finished) { finish(); return; }
        LinearLayout box = Core.column(this);
        box.setPadding(dp(24), dp(28), dp(24), dp(24));
        title = Core.text(this, "", 24, Core.TEXT);
        title.setTypeface(Typeface.DEFAULT_BOLD);
        title.setGravity(Gravity.CENTER);
        put(box, title, -1, -2, 0);
        ring = new Ring(this);
        put(box, ring, dp(230), dp(230), 26);
        icon = new ImageView(this);
        put(box, icon, dp(56), dp(56), 22);
        name = Core.text(this, "", 18, Core.TEXT);
        name.setTypeface(Typeface.DEFAULT_BOLD);
        name.setGravity(Gravity.CENTER);
        put(box, name, -1, -2, 12);
        count = Core.text(this, "", 14, Core.MUTED);
        count.setGravity(Gravity.CENTER);
        put(box, count, -1, -2, 6);
        logCard = Core.column(this);
        logCard.setPadding(dp(18), dp(14), dp(18), dp(14));
        logCard.setBackground(Core.round(this, Core.CARD, 20));
        log = Core.text(this, "", 14, Core.MUTED);
        log.setLineSpacing(dp(4), 1f);
        logCard.addView(log);
        put(box, logCard, -1, -2, 20);
        contacts = Core.pill(this, "Import contacts", Core.CHIP, Core.TEXT);
        contacts.setOnClickListener(v -> {
            try {
                startActivity(new Intent(Intent.ACTION_VIEW).setDataAndType(Task.contacts, "text/x-vcard")
                        .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION));
            } catch (Exception e) { Core.message(this, "Contacts", "Import the VCF from your Download folder."); }
        });
        put(box, contacts, -1, -2, 18);
        restart = Core.pill(this, "Restart phone now", Core.CHIP, Core.TEXT);
        restart.setOnClickListener(v -> Core.dialog(this).setTitle("Restart phone?")
                .setMessage("This finishes the login restore. Save your other work first.")
                .setNegativeButton("Later", null)
                .setPositiveButton("Restart", (d, w) -> new Thread(() -> {
                    try { Core.su("svc power reboot"); } catch (Exception ignored) { }
                }).start()).show());
        put(box, restart, -1, -2, 10);
        hide = Core.pill(this, "", Core.BLUE, Core.INK);
        hide.setOnClickListener(v -> { if (Task.finished) finish(); else moveTaskToBack(true); });
        put(box, hide, -1, -2, 18);
        stop = Core.pill(this, "Cancel", 0x22FF5A5F, 0xFFFF5A5F);
        stop.setOnClickListener(v -> ask());
        put(box, stop, -1, -2, 10);
        ScrollView scroll = new ScrollView(this);
        scroll.setFillViewport(true);
        scroll.addView(box);
        Core.insets(scroll);
        setContentView(scroll);
        if (Build.VERSION.SDK_INT >= 33 && checkSelfPermission("android.permission.POST_NOTIFICATIONS") != PackageManager.PERMISSION_GRANTED)
            requestPermissions(new String[]{"android.permission.POST_NOTIFICATIONS"}, 7);
        if (state == null && getIntent().getBooleanExtra("ask", false)) ask();
    }

    @Override
    protected void onNewIntent(Intent i) {
        super.onNewIntent(i);
        if (i.getBooleanExtra("ask", false)) ask();
    }

    private void ask() {
        if (!Task.active || Task.sealed || Core.cancel || (question != null && question.isShowing())) return;
        Task.asking = true;
        question = Core.dialog(this)
                .setTitle(Task.restore ? "Stop the restore?" : "Stop the backup?")
                .setMessage(Task.restore
                        ? "Do you really want to stop? Everything this restore has changed will be removed and put back as it was."
                        : "Do you really want to stop? All files of this backup will be deleted.")
                .setPositiveButton(Task.restore ? "Stop and undo" : "Stop and delete", (d, w) -> Task.cancel())
                .setNegativeButton("Continue", null)
                .create();
        question.setOnDismissListener(d -> Task.asking = false);
        question.show();
    }

    private void update() {
        if (ring == null) return;
        title.setText(Task.heading());
        ring.percent = Task.undoing ? -1 : Task.percent();
        ring.done = Task.finished;
        ring.failed = Task.stopped || Task.result.startsWith("FAILED");
        ring.invalidate();
        boolean item = !Task.finished && !Task.undoing && Task.pkg != null;
        if (item && !Task.pkg.equals(iconFor)) {
            iconFor = Task.pkg;
            try { icon.setImageDrawable(getPackageManager().getApplicationIcon(iconFor)); }
            catch (Exception e) { icon.setImageResource(R.drawable.ic_apps); }
        }
        icon.setVisibility(item ? View.VISIBLE : View.GONE);
        name.setVisibility(Task.finished ? View.GONE : View.VISIBLE);
        name.setText(Task.undoing ? "Please wait" : Task.name.isEmpty() ? Task.step : Task.name);
        count.setText(Task.finished ? "" : Task.undoing ? "Do not restart the phone"
                : Core.cancel ? "Finishing the current step first"
                : Task.total > 1 ? Task.index + " of " + Task.total + " apps" : "You can leave this screen");
        StringBuilder t = new StringBuilder();
        if (Task.finished) t.append(Task.result.trim());
        else synchronized (Task.done) {
            for (int n = Task.done.size() - 1; n >= Math.max(0, Task.done.size() - 4); n--)
                t.append(t.length() > 0 ? "\n" : "").append("\u2713  ").append(Task.done.get(n));
        }
        log.setText(t);
        logCard.setVisibility(t.length() == 0 ? View.GONE : View.VISIBLE);
        contacts.setVisibility(Task.finished && Task.contacts != null ? View.VISIBLE : View.GONE);
        restart.setVisibility(Task.finished && Task.reboot ? View.VISIBLE : View.GONE);
        hide.setText(Task.finished ? "Done" : "Run in background");
        stop.setVisibility(Task.sealed || Core.cancel ? View.GONE : View.VISIBLE);
        if (Task.sealed && question != null && question.isShowing()) question.dismiss();
    }

    @Override
    protected void onResume() {
        super.onResume();
        handler.removeCallbacks(tick);
        handler.post(tick);
    }

    @Override
    protected void onStop() {
        super.onStop();
        if (question != null && question.isShowing()) question.dismiss();   // never leave the job paused
    }

    @Override
    protected void onPause() {
        super.onPause();
        handler.removeCallbacks(tick);
    }

    /** glowing progress ring */
    static class Ring extends View {
        int percent = -1;
        boolean done, failed;
        private final Paint p = new Paint(Paint.ANTI_ALIAS_FLAG);
        private final RectF r = new RectF();

        Ring(Context c) { super(c); }

        @Override
        protected void onDraw(Canvas c) {
            float w = getWidth(), h = getHeight(), stroke = w * 0.07f, pad = stroke * 1.4f;
            r.set(pad, pad, w - pad, h - pad);
            int color = failed ? 0xFFFF5A5F : Core.BLUE;
            p.setStyle(Paint.Style.STROKE);
            p.setStrokeCap(Paint.Cap.ROUND);
            p.setStrokeWidth(stroke);
            p.setColor(Core.LINE);
            c.drawOval(r, p);
            float start = -90, sweep = 360 * Math.max(percent, 0) / 100f;
            if (percent < 0) { start = (SystemClock.uptimeMillis() % 1400) * 360f / 1400; sweep = 90; }
            p.setColor((color & 0x00FFFFFF) | 0x40000000);   // soft glow
            p.setStrokeWidth(stroke * 2);
            c.drawArc(r, start, sweep, false, p);
            p.setColor(color);
            p.setStrokeWidth(stroke);
            c.drawArc(r, start, sweep, false, p);
            p.setStyle(Paint.Style.FILL);
            p.setTextAlign(Paint.Align.CENTER);
            p.setTypeface(Typeface.DEFAULT_BOLD);
            p.setColor(Core.TEXT);
            p.setTextSize(w * 0.22f);
            String mid = done ? (failed ? "\u2715" : "\u2713") : percent < 0 ? "\u2022\u2022\u2022" : percent + "%";
            c.drawText(mid, w / 2, h / 2 - (p.ascent() + p.descent()) / 2, p);
        }
    }
}
EOF

cat > "$J/Swipe.java" <<'EOF'
package __PKG__;

import android.content.Context;
import android.view.MotionEvent;

/** one sideways swipe: dir 1 = left to right, -1 = right to left */
public class Swipe {
    private float x, y;
    private boolean armed;

    boolean hit(Context c, MotionEvent e, int dir) {
        if (e.getActionMasked() == MotionEvent.ACTION_DOWN) { x = e.getRawX(); y = e.getRawY(); armed = true; }
        if (e.getActionMasked() != MotionEvent.ACTION_MOVE || !armed || e.getPointerCount() > 1) return false;
        float dx = (e.getRawX() - x) * dir, dy = Math.abs(e.getRawY() - y);
        if (dx < Core.dp(c, 70) || dx < dy * 2) return false;
        armed = false;
        return true;
    }
}
EOF

cat > "$J/Extra.java" <<'EOF'
package __PKG__;

import android.content.*;
import android.content.pm.*;
import java.io.*;
import java.util.*;
import java.util.regex.*;

/** Everything an app keeps outside /data/data, its permissions and its device ID. */
public class Extra {
    static final String MEDIA_OLD = "/data/media/0/.mybackup_old", DE_OLD = "/data/user_de/0/.mybackup_old";
    static final String SSAID = "/data/system/users/0/settings_ssaid.xml";
    // archive name, parent folder, owner group (null = same as app)
    static final String[][] PARTS = {
        {"user_de.tar.gz", "/data/user_de/0", null},
        {"ext.tar", "/data/media/0/Android/data", "ext_data_rw"},
        {"obb.tar", "/data/media/0/Android/obb", "ext_obb_rw"},
        {"media.tar", "/data/media/0/Android/media", "media_rw"}};

    /** every restore keeps its old copies in its own folder */
    static String stamp() { return new File(Task.safety).getName(); }

    static String readIds() throws Exception {
        return Core.su("if [ \"$(head -c 3 " + SSAID + ")\" = ABX ]; then abx2xml " + SSAID + " -; else cat " + SSAID + "; fi");
    }

    static void backup(Context c, StringBuilder s, String pkg, String tmp) throws Exception {
        for (String[] p : PARTS) {
            String z = p[0].endsWith(".gz") ? "z" : "";
            s.append("if [ -d ").append(Core.q(p[1] + "/" + pkg)).append(" ]; then tar -c").append(z).append("f ")
             .append(Core.q(tmp + "/" + p[0])).append(" --exclude=").append(pkg).append("/cache --exclude=").append(pkg)
             .append("/code_cache -C ").append(p[1]).append(' ').append(pkg).append("; fi\n");
        }
        PackageInfo info = c.getPackageManager().getPackageInfo(pkg, PackageManager.GET_PERMISSIONS);
        StringBuilder granted = new StringBuilder();
        if (info.requestedPermissions != null)
            for (int i = 0; i < info.requestedPermissions.length; i++)
                if ((info.requestedPermissionsFlags[i] & PackageInfo.REQUESTED_PERMISSION_GRANTED) != 0)
                    granted.append(info.requestedPermissions[i]).append('\n');
        s.append("printf '%s' ").append(Core.q(granted.toString())).append(" > ").append(Core.q(tmp + "/perms.txt")).append('\n');
        try {
            Matcher m = Pattern.compile("<setting [^>]*package=\"" + Pattern.quote(pkg) + "\"[^>]*>").matcher(readIds());
            if (m.find()) {
                Matcher v = Pattern.compile(" value=\"([0-9a-fA-F]+)\"").matcher(m.group());
                if (v.find()) s.append("echo ").append(v.group(1)).append(" > ").append(Core.q(tmp + "/ssaid.txt")).append('\n');
            }
        } catch (Exception ignored) { }   // ID not readable: back up the rest
    }

    static String verify(String pkg, String dir, List<String> have) {
        StringBuilder s = new StringBuilder();
        for (String[] p : PARTS)
            if (have.contains(p[0]))
                s.append("\ntar -t").append(p[0].endsWith(".gz") ? "z" : "").append("f ").append(Core.q(dir + "/" + p[0])).append(" >/dev/null")
                 .append(Core.checkTar(dir + "/" + p[0], p[0].endsWith(".gz") ? "z" : "", pkg));
        return s.toString();
    }

    /** empty the private folder without "pm clear", so keys and permissions stay */
    static String wipe(String pkg) {
        return "find /data/data/" + pkg + " -mindepth 1 -maxdepth 1 ! -name lib -exec rm -rf {} +";
    }

    /** move the current folders out of the way (instant, needs no extra space) */
    static void aside(String pkg, List<String> have) throws Exception {
        List<String[]> list = new ArrayList<>();
        Task.aside.put(pkg, list);
        for (String[] p : PARTS) {
            if (!have.contains(p[0])) continue;
            String now = p[1] + "/" + pkg;
            String box = (p[2] == null ? DE_OLD : MEDIA_OLD) + "/" + stamp() + "/" + p[0];
            String old = box + "/" + pkg;
            Core.su("set -e\nif [ -e " + Core.q(now) + " ]; then mkdir -p " + Core.q(box) + "; rm -rf " + Core.q(old)
                    + "; mv " + Core.q(now) + " " + Core.q(old) + "; echo yes; fi");
            list.add(new String[]{now, old});
        }
    }

    static String extract(String pkg, String dir, List<String> have) {
        StringBuilder s = new StringBuilder("U=${O%:*}\n");
        for (String[] p : PARTS) {
            if (!have.contains(p[0])) continue;
            String now = Core.q(p[1] + "/" + pkg);
            s.append("mkdir -p ").append(p[1]).append("\ntar -x").append(p[0].endsWith(".gz") ? "z" : "").append("f ")
             .append(Core.q(dir + "/" + p[0])).append(" -C ").append(p[1]).append('\n');
            if (p[2] == null) s.append("chown -R $O ").append(now).append("\nrestorecon -RF ").append(now)
                    .append("\nchcon -R \"$C\" ").append(now).append('\n');
            else s.append("chown -R $U:").append(p[2]).append(' ').append(now).append(" || chown -R $U:media_rw ").append(now)
                    .append("\nrestorecon -RF ").append(now).append('\n');
        }
        return s.toString();
    }

    /** put the folders back as they were before this restore */
    static void undo(String pkg) throws Exception {
        List<String[]> list = Task.aside.get(pkg);
        if (list == null) return;
        for (String[] x : list)
            Core.su("rm -rf " + Core.q(x[0]) + "\nif [ -e " + Core.q(x[1]) + " ]; then mv " + Core.q(x[1]) + " " + Core.q(x[0]) + "; fi");
        Task.aside.remove(pkg);
    }

    static void finish(Context c, String pkg, String dir, List<String> have) throws Exception {
        if (have.contains("perms.txt"))
            for (String perm : Core.su("cat " + Core.q(dir + "/perms.txt")).split("\n"))
                if (perm.matches("[A-Za-z0-9_.]+")) Core.su("pm grant " + pkg + " " + perm + " >/dev/null 2>&1; true");
        if (have.contains("ssaid.txt")) {
            String id = Core.su("cat " + Core.q(dir + "/ssaid.txt")).trim();
            if (id.matches("[0-9a-fA-F]+")) Task.ids.put(pkg, id);
        }
        SharedPreferences p = c.getSharedPreferences("mybackup", 0);
        Set<String> restored = new HashSet<>(p.getStringSet("restored", new HashSet<String>()));
        restored.add(pkg);
        p.edit().putStringSet("restored", restored).apply();
    }

    /** write the saved device IDs; Android reads them after a restart */
    static String applyIds(Context c) {
        if (Task.ids.isEmpty()) return "";
        try {
            String xml = readIds();
            if (!xml.contains("</settings>")) throw new IOException("unknown file format");
            int max = 0;
            Matcher m = Pattern.compile(" id=\"(\\d+)\"").matcher(xml);
            while (m.find()) max = Math.max(max, Integer.parseInt(m.group(1)));
            for (Map.Entry<String, String> e : Task.ids.entrySet()) {
                int uid = c.getPackageManager().getApplicationInfo(e.getKey(), 0).uid;
                xml = xml.replaceAll("\\s*<setting [^>]*name=\"" + uid + "\"[^>]*/>", "")
                         .replaceAll("\\s*<setting [^>]*package=\"" + Pattern.quote(e.getKey()) + "\"[^>]*/>", "");
                String line = "<setting id=\"" + (++max) + "\" name=\"" + uid + "\" value=\"" + e.getValue() + "\" package=\"" + e.getKey()
                        + "\" defaultValue=\"" + e.getValue() + "\" defaultSysSet=\"true\" />\n";
                xml = xml.replace("</settings>", line + "</settings>");
            }
            File f = new File(c.getCacheDir(), "ssaid.xml");
            try (OutputStream o = new FileOutputStream(f)) { o.write(xml.getBytes("UTF-8")); }
            String t = "/data/local/tmp/mybackup_ssaid";
            try {
                Core.su("set -e\ncp " + SSAID + " " + SSAID + ".mybackup_bak\n"
                        + "if [ \"$(head -c 3 " + SSAID + ")\" = ABX ]; then xml2abx " + Core.q(f.getPath()) + " " + t
                        + "; else cp " + Core.q(f.getPath()) + " " + t + "; fi\n"
                        + "[ -s " + t + " ]\ncat " + t + " > " + SSAID + "\nrm -f " + t);
            } finally { f.delete(); }
            Task.reboot = true;
            return "\nRestart the phone before opening the restored apps.";
        } catch (Exception e) {
            return "\nDevice ID not restored: " + e.getMessage();
        }
    }
}
EOF

cat > "$J/Restore.java" <<'EOF'
package __PKG__;

import android.content.*;
import android.net.Uri;
import android.os.Environment;
import android.provider.*;
import android.database.Cursor;
import java.io.*;
import org.json.*;
import android.util.Xml;
import java.util.*;
import org.xmlpull.v1.XmlPullParser;

public class Restore {
    /** copy a backup file (readable only by root) into our cache */
    static File fetch(Context c, String path) throws Exception {
        File f = new File(c.getCacheDir(), new File(path).getName());
        new FileOutputStream(f).close();
        Core.su("cat " + Core.q(path) + " > " + Core.q(f.getAbsolutePath()));
        Vault.openCopy(c, f, path);
        return f;
    }

    static JSONArray json(File f) throws Exception {
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        try (InputStream in = new FileInputStream(f)) { MainActivity.copy(in, out); }
        f.delete();
        return new JSONArray(out.toString("UTF-8"));
    }

    static boolean exists(Context c, Uri uri, String where, String[] args) {
        try (Cursor x = c.getContentResolver().query(uri, new String[]{"_id"}, where, args, null)) {
            return x != null && x.moveToFirst();
        }
    }

    static String rows(Context c, String path, Uri uri, String key, String[] cols) throws Exception {
        JSONArray list = json(fetch(c, path));
        int added = 0, skipped = 0;
        final List<Uri> made = new ArrayList<>();
        final Context app = c.getApplicationContext();
        final boolean text = key.equals("address");
        Task.undo(() -> {
            if (made.isEmpty()) return;
            if (text) Core.su("appops set " + app.getPackageName() + " WRITE_SMS allow");
            try { for (Uri u : made) app.getContentResolver().delete(u, null, null); }
            finally { if (text) Core.su("appops set " + app.getPackageName() + " WRITE_SMS default"); }
        });
        for (int n = 0; n < list.length(); n++) {
            Core.checkCancel();
            JSONObject o = list.getJSONObject(n);
            String id = o.optString(key), date = o.optString("date"), type = o.optString("type");
            boolean sms = key.equals("address");
            if ((sms && !(type.equals("1") || type.equals("2"))) || id.isEmpty()
                    || exists(c, uri, key + "=? AND date=? AND type=?", new String[]{id, date, type})) {
                skipped++;
                continue;
            }
            ContentValues v = new ContentValues();
            for (String col : cols) if (o.has(col)) v.put(col, o.getString(col));
            Uri row = c.getContentResolver().insert(uri, v);
            if (row != null) { made.add(row); added++; }
            else skipped++;
        }
        return added + " restored, " + skipped + " skipped";
    }

    static String sms(Context c, String path) throws Exception {
        String pkg = c.getPackageName();
        Core.su("appops set " + pkg + " WRITE_SMS allow");
        try {
            return rows(c, path, Telephony.Sms.CONTENT_URI, "address", new String[]{"address", "body", "date", "type", "read"});
        } finally {
            Core.su("appops set " + pkg + " WRITE_SMS default");
        }
    }

    static String calls(Context c, String path) throws Exception {
        return rows(c, path, CallLog.Calls.CONTENT_URI, "number", new String[]{"number", "name", "date", "duration", "type"});
    }

    static String wifiStore() throws Exception {
        return Core.su("cat /data/misc/apexdata/com.android.wifi/WifiConfigStore.xml 2>/dev/null || cat /data/misc/wifi/WifiConfigStore.xml");
    }

    static String unquote(String v) {
        return v != null && v.length() > 1 && v.startsWith("\"") && v.endsWith("\"") ? v.substring(1, v.length() - 1) : null;
    }

    /** each entry: ssid, type, password (may be null), hidden */
    static List<String[]> wifiList(String xml) throws Exception {
        List<String[]> out = new ArrayList<>();
        XmlPullParser p = Xml.newPullParser();
        p.setInput(new StringReader(xml));
        String ssid = null, pass = null, key = "", hidden = "false", used = "false";
        for (int e = p.next(); e != XmlPullParser.END_DOCUMENT; e = p.next()) {
            if (e == XmlPullParser.START_TAG) {
                String name = p.getAttributeValue(null, "name");
                if (p.getName().equals("WifiConfiguration")) { ssid = null; pass = null; key = ""; hidden = "false"; used = "false"; }
                else if ("HiddenSSID".equals(name)) hidden = p.getAttributeValue(null, "value");
                else if ("HasEverConnected".equals(name)) used = p.getAttributeValue(null, "value");
                else if (p.getName().equals("string")) {
                    if ("SSID".equals(name)) ssid = unquote(p.nextText());
                    else if ("PreSharedKey".equals(name)) pass = unquote(p.nextText());
                    else if ("ConfigKey".equals(name)) key = p.nextText();
                }
            } else if (e == XmlPullParser.END_TAG && p.getName().equals("Network") && ssid != null) {
                String type = pass != null ? (key.endsWith("SAE") ? "wpa3" : "wpa2") : key.endsWith("NONE") ? "open" : null;
                if (type != null) out.add(new String[]{ssid, type, pass, hidden, used});
                ssid = null;
            }
        }
        return out;
    }

    static String key(String[] n) { return n[1] + "|" + n[0]; }

    /** reads wifi.json (new backups) or wifi.xml (older ones) */
    static List<String[]> read(Context c, String path) throws Exception {
        File file = fetch(c, path);
        ByteArrayOutputStream bytes = new ByteArrayOutputStream();
        try (InputStream in = new FileInputStream(file)) { MainActivity.copy(in, bytes); }
        file.delete();
        String text = bytes.toString("UTF-8");
        if (!path.endsWith(".json")) return wifiList(text);
        JSONArray a = new JSONArray(text);
        List<String[]> out = new ArrayList<>();
        for (int i = 0; i < a.length(); i++) {
            JSONObject o = a.getJSONObject(i);
            out.add(new String[]{o.getString("ssid"), o.getString("type"),
                    o.has("password") ? o.getString("password") : null, o.optString("hidden", "false"), "true"});
        }
        return out;
    }

    static void writeJson(Context c, String dir, List<String[]> list) throws Exception {
        JSONArray a = new JSONArray();
        for (String[] n : list) {
            JSONObject o = new JSONObject().put("ssid", n[0]).put("type", n[1]).put("hidden", n[3]);
            if (n[2] != null) o.put("password", n[2]);
            a.put(o);
        }
        File temp = new File(c.getCacheDir(), "wifi.json");
        try {
            try (OutputStream out = new FileOutputStream(temp)) { out.write(a.toString(2).getBytes("UTF-8")); }
            Core.su("mkdir -p " + Core.q(dir) + " && cp " + Core.q(temp.getAbsolutePath()) + " " + Core.q(dir + "/wifi.json"));
        } finally { temp.delete(); }
    }

    static Set<String> ids() throws Exception {
        Set<String> out = new HashSet<>();
        for (String line : Core.su("cmd wifi list-networks").split("\n")) {
            String first = line.trim().split("\\s+")[0];
            if (first.matches("[0-9]+")) out.add(first);
        }
        return out;
    }

    static String add(List<String[]> list) throws Exception {
        if (Task.active) {
            final Set<String> before = ids();
            Task.undo(() -> {
                for (String id : ids()) if (!before.contains(id)) Core.su("cmd wifi forget-network " + id);
            });
        }
        Set<String> have = new HashSet<>();
        for (String[] n : wifiList(wifiStore())) have.add(n[0]);
        int added = 0, skipped = 0;
        for (String[] n : list) {
            Core.checkCancel();
            if (have.contains(n[0])) { skipped++; continue; }
            String cmd = "cmd wifi add-network " + Core.q(n[0]) + " " + n[1];
            if (n[2] != null) cmd += " " + Core.q(n[2]);
            if ("true".equals(n[3])) cmd += " -h";
            try { Core.su(cmd); added++; }
            catch (Exception e) { skipped++; }
        }
        return added + " networks added, " + skipped + " already saved or failed";
    }

    static String wifi(Context c, String path) throws Exception {
        return add(read(c, path));
    }

    /** Contacts: hand the VCF to the phone's Contacts app, which asks where to import. */
    static Uri contacts(Context c, String path) throws Exception {
        File f = fetch(c, path);
        ContentValues v = new ContentValues();
        v.put(MediaStore.MediaColumns.DISPLAY_NAME, "MyBackup_restore_contacts.vcf");
        v.put(MediaStore.MediaColumns.MIME_TYPE, "text/x-vcard");
        v.put(MediaStore.MediaColumns.RELATIVE_PATH, Environment.DIRECTORY_DOWNLOADS);
        final Uri uri = c.getContentResolver().insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, v);
        if (uri == null) throw new IOException("cannot prepare contacts file");
        final Context app = c.getApplicationContext();
        Task.undo(() -> app.getContentResolver().delete(uri, null, null));
        try (InputStream in = new FileInputStream(f); OutputStream out = c.getContentResolver().openOutputStream(uri)) {
            MainActivity.copy(in, out);
        }
        f.delete();
        return uri;
    }
}
EOF
cat > "$J/Art.java" <<'EOF'
package __PKG__;

import android.content.Context;
import android.graphics.*;
import android.graphics.drawable.Drawable;
import android.view.View;

public class Art {
    static int shade(int c, float f) {
        return Color.rgb(Math.min(255, (int) (Color.red(c) * f)), Math.min(255, (int) (Color.green(c) * f)), Math.min(255, (int) (Color.blue(c) * f)));
    }

    /** clean two-tone icon without any background box */
    static Drawable tile(Context c, int glyph, final int color) {
        final Drawable g = c.getDrawable(glyph).mutate();
        return new Drawable() {
            @Override
            public void draw(Canvas canvas) {
                Rect b = getBounds();
                int in = b.width() / 12, off = b.width() / 10;
                g.setTint((color & 0x00FFFFFF) | 0x40000000);
                g.setBounds(b.left + in + off, b.top + in + off, b.right - in + off, b.bottom - in + off);
                g.draw(canvas);
                g.setTint(color);
                g.setBounds(b.left + in, b.top + in, b.right - in, b.bottom - in);
                g.draw(canvas);
            }
            @Override public void setAlpha(int a) { }
            @Override public void setColorFilter(ColorFilter f) { }
            @Override public int getOpacity() { return PixelFormat.TRANSLUCENT; }
        };
    }

    /** dashboard ring: how many apps are protected */
    static class Ring extends View {
        int done = 0, total = 0;
        final Paint p = new Paint(Paint.ANTI_ALIAS_FLAG);

        Ring(Context c) { super(c); }

        @Override
        protected void onDraw(Canvas canvas) {
            float w = getWidth(), stroke = w * 0.11f;
            RectF r = new RectF(stroke, stroke, w - stroke, w - stroke);
            p.setStyle(Paint.Style.STROKE);
            p.setStrokeCap(Paint.Cap.ROUND);
            p.setStrokeWidth(stroke);
            p.setColor(0x55FFFFFF);
            canvas.drawArc(r, 0, 360, false, p);
            p.setColor(0xFF7CF5C4);
            if (total > 0 && done > 0) canvas.drawArc(r, -90, 360f * done / total, false, p);
            p.setStyle(Paint.Style.FILL);
            p.setColor(0xFFFFFFFF);
            p.setTextAlign(Paint.Align.CENTER);
            p.setTextSize(w * 0.22f);
            canvas.drawText(total == 0 ? "--" : (done * 100 / total) + "%", w / 2, w / 2 + w * 0.08f, p);
        }
    }
}
EOF
# ---------- design icons ----------
base64 -d > "$R/drawable-nodpi/m_menu.png" <<'B64'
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
B64
base64 -d > "$R/drawable-nodpi/m_crown.png" <<'B64'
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
AElFTkSuQmCC
B64
base64 -d > "$R/drawable-nodpi/m_gear.png" <<'B64'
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
6ui7Ox1LmgMAAAAASUVORK5CYII=
B64
base64 -d > "$R/drawable-nodpi/m_db.png" <<'B64'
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
hro32uReAAAAAElFTkSuQmCC
B64
base64 -d > "$R/drawable-nodpi/m_sd.png" <<'B64'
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
B64
base64 -d > "$R/drawable-nodpi/m_layers.png" <<'B64'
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
Sivm+/8CP3P3X+PFrFYAAAAASUVORK5CYII=
B64
base64 -d > "$R/drawable-nodpi/m_smart.png" <<'B64'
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
YII=
B64
base64 -d > "$R/drawable-nodpi/m_custom.png" <<'B64'
iVBORw0KGgoAAAANSUhEUgAAAEoAAABMCAYAAADKiSFsAAAmOklEQVR42m18abBlV3Xet9Y+59z7
7pu6X79+/XqUWq2WWmq1JpAlQAKBLWEgxuAKmGAbPOBUcFVIKiaDy2UX2FWJfziVhFRI2ThlUzZO
OVgOEDk2GEWAkIxk0IzUGnpQz93v9fCGe9+95+y9Vn7s4ezbtlSv+g333nPO2mv41re+vena2//p
AQCAagPSBqoNlEpQ/B2VAOB/plIRfqfaUPwbAIV/LxGgivQfIftPZUDQxv/BX0NFG0Z8D5VM3AOo
hAICGQDa+A+RgXOuUQBEFK8JqP8OEKTLphvQ8D2131P7EiLN7pAAIv/Z8XXhcxRAAZWBf2MwEgCC
Npo9qIYbB7RR1SZcFogPLcHI8VOzN/sbohKQgUIbhTewaLPibAOAwcTheQwI2hCZWTXcAxXzULci
YpdJpPGPJIBya6DwQKr+whpujqJt0spJay/I2DJS/EO4YVVt7UT+YYroNf4BAAKVojIg8asefw9Q
qRKMEQ2kVHrDycAvQng9wutVGyLujbkVUdm4euAaCyMFVAmOwi2TQAgDMKBklwlUslDJjkoVNJYE
3AGIFXDBq1QAVQQnA2m7Tu3TSnAOAQXDaDCAZl4G9V7J2XpzWI/ChwxASiXUrSSnJSpJvWdpWCGi
cW9WyMAbOvwsboXIG8iHLPe8Ib0nwRTzjW3OVrY7//Z9dyy9+ZqDKLSAqEVZluiVJZgVCgewA4hg
1KBDjKXLK/jas0988dmLr/180fMPRQpQDDkND508mdLjqvowJVAbmdGw6d/2b+JdEUSAiASPih5C
3mBji4H4uzY3+evLAEIlkTdSDFuiEFop9ELOAgAys6radJvOvp998z9++eP3PYCZAqg3HBgGRsJN
+6eHskIKAOIfdnqmwC27Dnz8s1/7o94zl1/48HSvA7WSQjBlE8rdtzUcpSj1VqIUoxzCUZPBvEl1
zKBFSGpNu/I+QYu4FR8O3PN/T4myAQUjtTfUQKWRENt+DbhhaOMTM5WmNLNXLq0dfv+BB898+J63
wq05HFmyKEqGiEAa8jZhBRuAOSyjUaBxqMwINy9cg5+8810fevmbx3u17Q9KLiHOthmGODNQlsRF
kZsTUMR79eFIwTRtMYjvICKoKNjnm5CgNRgiJHgEo0UjaWYYDYk/hjhFN0wrqoBqo+KT+chq0zFT
+269dj8m3CTWVwVcEZz4MCEGyAAEBjmGOoLUBBkwVAxGGwXWrigObb0eN27Z+6X+xgDGMAD2JlH1
+SoaifKqpymBa/4UIACcQnLsrSH8VBQgBXvDZFWMsnpA2gAyIJKBD00ZZDFdJqOFKkmp4lGeUUti
7lnnVqar2ffNVZtADrDWJ2TXEJpaIUKAY7gacA0BlgHLUAdozRALrK9bbDZz2DO5+AE4DnknVC1i
kEbfYKTCNlbX2jxFoLCmvlImM6pcFbreOEWLIgIkaI0WKqN/BWfGGMNGMSwJKe41VhbVBupWSM2s
uHp5cdP8J7ZOzUFqAI4gRBE/eUNJzBE+WsgnKygEpIyRBXrcwbWzOzFVdFHXQxRcQZ20+Sblqhhy
rZcxyH8WKEvmlII0VatoI2oNxcFFG4mhBGnadBYwh0oINSoF2ihkILGSJe+KRlJwMq+EBM09O7TY
M7dwaK47i+E6oEJQR1DHgBDEKUR8slXV8LN61xcCyHjPGwELEwuYLqbnm2YDBNdipCysKNy7ZmhJ
8PeBqMdMkkBra2jJyiOFAI/YZ6xgKEjjKrShSXkCD8mdQGXr0ByLMgCCISqtNGericnt+/fsw0zR
w2jgvKHEr7qkRfTfawCKEZr4l6k3rAA7N2/DtpmFT9ViA9DhFO4qEkLoqhI+FgaxFEYvouxl4b0a
UbpH8KykjcQSK9Jir2gaEZBKgPseMqj6SubvhXuibZ1pA8/nDDCVtW2Wp6rendtnN4EFsFYgqnAO
VxkDcKL+S7N/VWGdwjpgoxbMFJuwpZr/hBOBEqBMoahQqFLwixARdnAY9lYNadSHtU8X1ObWkLti
/iLyT1QEWDAWr1CAiXwgUUyQ6QIBfbfJPHlXVjZUFUoKZoPGjTBXTd07b6ZBNeCsB9YeIhGE2uQY
FhMsIfXG+xAfGEOxmOrMYPfUru0ddCBwABUt8os2iAutebPSQgZVbWF3MJy/YuaNEearghN6CLkh
llgJL/aRLXAiaGppmoZ7omZWAICpVOaex15UKnEwbMBxDDSqTTOy2De7598tmK0Y9gEXVlmFUh5S
F/4FQZWhYCgILnqbJUAI1vo6e/uO23HD9M2/OlwZ+QzD/t5j/iXxXs1MYGKACE4c1Fm/GC6koQBC
FT7VtAhMWzsBMLMLt7UAK6sEFFIhMWFYjzBZTG2/deeN357rzr5vY8Ot1JZKYSod3IoaiG9ZAlIn
wIlDY0dw1jVv2v2mH/zMHR/YvrtawPqKhYP3IhVv0bxox9Sh2t6wOG9Uv56ExgoW5rZi/87rHtzY
GP7iuZWl/9y4BmwIxJRgA4gg4mCdhRWLejQCXIEZ3oQpnj3QwC0L+2fkYACiq1iHYHnac8vPRmzV
5qQAlsgYjDbWMK2bZn/x7T9/5cfvvhujeohjZ5fw0pmTeOn0ERw+/9qvXWkuf1krGTDZZXFN4+oa
HSHctH3vb9y7/+2/df/+ezGvs1g5bdFYhhQ+//gLcoB+CmUap1Dgc48TBYWCJFCQ843x7AJDp0Z4
7JVn8OdPPvzbR1df/c1yynhPEMBKDWtHMAJs7m7CgYWb/vcd2w994LZdBzA5PYG/ePZRfOWFR8hM
KkhGIadlPSJaVsIbyl8+LaNCQWzQ2A10pcQn7/1X+u79d2HUr+GEMDVvwD3G6lDw6slj+MEbL+D5
089/5ezKyX8BtcvXb7/2j96x774P3bf/LmzuTGP9UoN6jSGW4Jz60KOQpLRt+6ORJMN7KghpIDMg
E8go4BwmJoHZhQrHl8/hob/7Gp44+Tj161WUXGC6M9Xbs2XX796++/ZPvnnHW3D9lh2YqhR134G7
Bc43a/j9b30Zf3P8G1RMCdA0Hi9pYBKyXBUMBd+xhw6ciCEqGKxfwcfu+pj+9K0fhF0pYUlhuoAh
wBQEFmBiGuAJg+PLZ/DSGy+j2+nhzn0HsYW9gYZDhhOG1h4ngf2CiERACSh594+NouT8m7SsAJFH
PKHzAJHCGEBrwfR0AZkc4pHD38VLZ545fO3irgO37bwZ185eg01mBm4AXF4R9Os2rDdtLXB84xQ+
950v/MHh/g9+eWqiC9Sa8VvS4vk9t3y0JQmDFU1ZYXXtMm5euOETn3rbr3xhB+/FaMOCSgOwb1hV
gHKCYAoFNYqqR6i6DFJgY9VhtA6IEkQJ1ql/4Nj/iMQWrOX4mFrSTdsaldq3lHRD+WZNhYMJUKsw
hUMxrSgrRc8YGAJGa4q1K4ShJdQNwAWBCx/sBorpLQaPLT+B33/88zQq1mCogDoPiTTyXVDPHiQ4
Sf7idTMCnOC+fe/6wtZqD4Zrzt9UqCZWfZjUGz5pFhWjXlfoZetbEWWwABIwERmCUEDZGrifrB3U
UPkogcwWLIqoNxy11QmxYoTIdVDAAOIYw0sOhhl9AppaYGuCdQQqCKbyi+eshwYjC/C64E07bsP9
171Lv3r4IZqYKeBbBII6l+AGp04vJC42jMHGCm7Zddt/uHPHIRhbwjkP4n1P5jGNJ7h8mmlqwDaA
KPvqJIBz/m8cusn4nlhuRQMKd9FrKJVtdePdhIimnjB9aSgBCogDnABWCSIGVhgbQ6CxBqgYVBFg
vHc79XYQIXBJ6K9bmP4kfvSGd+LA7KHfGPT7oKLw7Q551hVQmJmFQ6HqEMgUqJsaFbr4mbs+/s0b
Jw5iOGhAxOAIV4m954VV1cRkEMQS1JIv52HhBZSFNrUtmXpPkmCktgXLPhfRkJRhvZZyjddO109t
EWISQ+rklLyBEoak8Heg2bDYPrUFVbd45zMnnv+sGutbN5XEBTIjkm0K5qIc9Ie494YH9M7Fm2Aa
F1w8dkGxac36spBZ1SEYqM0vQtQWNaYEZCVxaRR+3z6wSqg2Qh4GBGAlqimsPTs0Tv+KKJyTYAyC
g8KqwgkCZI6Poek5nPWpxgph2Bfcuu1W3LPjLUsb6xtgw2Ew41siFvUGMGWJQX/Q7J699sH3HLof
M2YTRrULLVFsM7LVUE79tgBwwRviTUnL4kKVAlKKjtWif7ECsT4UlABhwJHCQcPDtkYFeRbUI/jw
fvHX9iFFcEqwAjghCLzBRCg11i4YUqRlMIgI/fUG024O79h77/wW3oZRPQQxe2hCgXENkApuQ/Hu
A+/7+r7pfRgMBC5Af5BCPBvi8SH7VYrtLzIvU229yuN7gqhAYKHkPO1rFdIIyCmMEkzhQOUQI9PH
mlnBoLMKmRyAJmpwVUNVIDXgrMKJwEKDcRRCYWEk4wwp3GtiMT3D2XqUhGa3xUpWGRt9wXUzN+Gu
nffpsF8DJClVFAJBUVTorw1wYNvBL73t+ttQjRijUQNmggqDKOCeNCsb57fahBywjsaADPQIKVgB
dhSGKx40DsTifP8KTqyewen107jQX8KaXR8wm97mag67Zuexc8tW7JrYjdnOpsBfhXAIBoJQyHOh
asbkFrpUPzuIBKFfSI75TTK8pkC/32CGpnHPjrvx7Jnv4uLwDDplF2IdCgIBInAjwltvfNtHd0xu
g11T72vinzbilRQ646MwqGCMmCclb9zwQl88CKwCVMCGs3hx6WU8ceJxvLL06rtWmiuPSmEBQzCF
B2p2nSAXgeKI6e3o7vitN29/y6/+yJ67sHViDq72RgdpCkWKjZCG5M1xiICruPJg2GzhJVZ+IYyG
iu293bhp6x39b556Y7JTTUAJKEAE2zhMFBPYMb8N7BijoQOxzxfe6hryDHKOMAOBWUWDJpfnQHeQ
Yxg4mEnG0dWzePiFv8b3Tz1eDflyU3QNql4FjcBcBUQOpQlcqXGD8/b1T3/19R9++vun/9/H33Pg
I3905+KdHumPwnpSXhVDPo0MJsYpFxobs5Mn+mJBV4KtHXoTPWyd3dKj0yFMATBEw8UanFw6i7qy
MD2ClWyYGMHoVcMgvzKhnOfYqG0pPSYiQTlZ4PmLx/CF7/3xdx8/8wjpdN1MTE+Bi9IPGUWgzoED
IaVKIFXAOhgCulMdnG1e/+If/+A/0V++8jBGhQCloglTnIgKXDYg8AU7GExaYjAWFlH1Ro5oUoBO
p8DpjbN44fwLn+bCQEnhVGBmtt4CMIHLAqfOnDtduc3v37NnG0xJaIbhpmOGvHq0qJTgAvKxFcg3
rkpQJ+jNGDy3dAx/8tRDL5zYePlHutOAioWKn8lRNEqascXPC9xW6GVMRXA0xOvnX/hsbfGZPVsP
oPBrHRY0jTEDcG8TqaRw4Cx/UGIKSwDdyQJHN47ifz79xS8eXvv+v+1MF1DrwCCYma2H/GSLLCy7
Iy+fPPzoxStrP3fNth2YnZqEazxXTTyexHO0jdyQIfCJPGaYnC1wpL+EP3vyqzi+9sM7qkkdiViJ
2V/RzutTmEQeO+OuST0G4NLAcY0TF1/5LFPvM3s2HwCsIDNrGjRQBmlSN62SGE8m30UUAnS6BZ5b
egF/8uzvffiEe/Hfd2ZKqLVRo+EBp6oCjiFutFJPDJ5+5MQ3N/3Xb/zh4ZcvvoHufAHTCSGUIICm
/qxlRjV1+qq+lJsOsCIO33jpMRxZef6motucFbENhf5NNXLr7cSG4HsSSj87qLiQXwzUAoXpouYN
fPfUV+mZ5adQVCVUnG910kSFkDO6ibMhX4WD5AgFATrB+NaZ7+GPn//8TRfo6JfLCQMZObAUYBg/
JJnZektiOH0prQemY+TC4NznXjr9ymiqt+XHrl1cBCzB1n6FJSJpieAzsgNIrg8RTEwVePrMK3jk
1W98rq/n/6SsKACezC0hkQ3LeO0AAcJsjUKOSaVWFMYwVkfLGFm8Y+fMwb2z5RQkdPzJQ6nVHqmL
A6kwpxRCSYymVDx6+lt4+LUv0EaxtFz0DMRK8iQNDTxDQl4IoxBSAppR0ykdlpozv/Olv/3iB588
/ENUPQZHZpKylkM1eHOmBnGKomCsqcOLF57H6ujsbxelgXPivRDjvRspQo5qOewUgdGunIWQKgwV
KIsSJ1effteRy8/As//ix1wRwccvUEtMkoKFYEBYLRr89am/wl+98t+p4Qvg0ncKlAnLEO6NU0Ef
44oFog5VobjQnP7Kw88+/N1Tl86hqgpPl2hoVCNkoNhOhL5LfS452z+Dk1def7Sh/jJIoCqpGsZ8
1naR+fXjBMSHEbEGz/JANeqiClOg7y7h6JWXcWU0BBND1IWqJ1fBg7b6MSmoKvCDpSfxyNHfo9pc
gul2ARWwWC8pgq/EFN7NGsqpqvhWQ/zMzQ+IHTpVgSujU5++MlpODKSLXFPs71zWBolCREAlcGHt
Ai71L3xO23HH+HAyrv6YSC/w54Hc8wlZQnoIpZ8Ct88VQMD59SMfvlSfBpvSdwKAn+Sotu0VtbfA
VOKKXccry997YdCc3d6ZnAzhFhdHwritlRck9iR2ysycSWDCShZUctGGQkKzMaFTRosETGIJWBld
Ri2Dp7kwQTNCaX4mMbxiSokFIpdVUPA+bUOVqOWkmABmRr++9OXV5hLUoM12FKfNetVkWAFDaMw6
RnTpT0W1VHH5E4d55vhwufB9mSYxRHTtSIyJCAwX88xFy+dIO/amMdGp9zRDnnpeG66jtqMTZELP
F67VMpmRnePEObSz0KgvYeSqnBzJxXHXyPUxsKtpzuWcgIlAzIF+bmGIULQAg9TMEqjJSK3kSUSc
PIpUUbSXlzHcwWlsJDCmmDdskutqlP5Fb7pK4UYGIKMQGQGwAQcFqV8Aj56HCiueNJgU+sNxsWmr
swy+ToCSV0X4xtuicaM2VEJIa+jnRPOxjq+GRhmFUkkqvQhVNFPuqbaql6gKbkF3mt8bTwurggVQ
9mJWTqoaylJO4Gti1ZNA+ivBE9mBXghXTIPrsekCtVw4af7r0L3y31NZRKCroSQWVPq3apYawsMm
OitEiLMA2IGoOQvVUnNZWaRoVMZkRIUixFMsisRBShPUbwSA3YqytHmJkdEZ/oNFfciB2bOlAKaq
KRgu0UgNwwyFzW46zj81G8xK62G5ViALUQlUTvJ+UfTKaUx1NyUDUehfU4gGD6PAX/n7Jyi456PD
eVljbPBFE/CNN8uUaRnjjWo+HiKGVbvs0ATAxqmyhDlCer0LIykn3hO3zmxDt5i82zYuGyjq+PfR
lzgI4jXCgVY44asytcRbZkgngpmJhU9u7i5ALFLLE9Q/ARDHwkMgIaiF12WpmXXQUjhUSgnVNhc6
hYTMgVQNSZSC1jqUYHIgA4irT0jjwBoxU+viiR/PvwfDWWBxejvmJxc+JWJ928Boy+9YsyFpwBG4
mTFYpQlXZX8gX/4NGAvTez8/11uEiPXTnzC1aQcJLWcmxBASTBSbsbna+6tMPFB1fgGCDiHIMn2e
CrohjtMR1WylCRASUFVhOOpjobfrd+c62wJNEZAutZqmBA2oVcxtDBw2F1txzeZ9HzVawLqhp19J
M323jO0YGJPTBmyXa5WQhyUDtatR8CQWp3ajyx2MrC8SWVZI9IpmEsRRIyidwe073oLdM7ccGayv
l1RwIAIltWEeskgmzI94hQkSUDkXJdZWh7h14a1f/4X3fOKjWycX0e87kKHUtsTZnuYYRHxZbkRg
yODGxVuwpbt1X12PxnmquOMgrh61WTrO1IizURc048Q1KGYstk3vvnfv3PWAhefQ4mw0DhyQKfYC
7nPwLOvemYP4iZv+pe7oHWj6ly97WUHBUIqAM/aLCjM9d2M7CFAFMQNM2FizeOve+9745Xf/3J2L
vBPDdUVdMxobbzJjEDMRvLZ9K8Qp5qc24fL68qeOX3z1s2ALLkxWejlBAcrAZj4pJm2lQdGaRAzr
HCpM4J7rHnzjju33oRkonFJIytHA+QLEKKC0s0EawY6Z7di7cPNnVjfWumcuHn+EjIMpqqBdbUVo
ZnruhrSihSnQ1DW0rvC+235aP/HgR2Zn6k3oX/J4adT4ifC4mo3aVVZq3ZaBplF0TInNvXmcvnhS
zvWPf6eoCj9QBSf1SlsKNVOAa1iAyEchgEgDMiXqkeDg9rse+/FD798z0QQBbai+CewRspkkZUMG
D22FCI21mKs24caFO+6tzOxnzlx87bMjuwo2QRRHEfZqaqqxsbaKRbNj/lP3/2v9+ft+CuZiB/3L
AiFCfw2e8aQA8wJIi/SqCI3pBUTCvGzNYtfkbjx48B/91rbObgw3Bj7EKeYhTdVsXNGLtB/FA0Dn
jcAGo40Brpm+9kPvvvm99y6Ui+iv2TQNhuZG4WyMHkKPQq/qwiDWGfT7QNn08ODen8LP3PpvdFu1
H3ajBqcJBIEVAsMFRoMN3LDl4IOffs+vL91/3VuwvsRYGxqMhLG66rAxcmgo4BBIgF46tt8k75NE
fVVzTFgdORzcdi/ec/BjupkXMRrUHm8FdB7HuJSPw5USTQwhMBVgrtBsDLGt3LHv/Xd+5H/tX7gd
V64onHrs5nNSy4drLB6KxE9FYW87gVFIwRhqgboxuGXxHfjArf9cF6b3oq4tmEyrMycFRhtD3L33
ga9vq67DudMW62uCeuSwtiqwtkXiThTiMq48aQmz0VVInK7xnmXrAhv9BnfvvB8fvP2XdWu5a89o
bQPCAp4oUFRFJkSlRNfEvMJcQFUxWr2IneW27f/knl96/fbt92DtUgNbsxdpJF7c4yVVhXNR1ujv
RwJ/JjHROwGi3l0Io5qwtipY7N6AGxfuumKbuhf3PhaqCqc1mAkrqyNcudiAUcCyBmAZx+m5kCLQ
MAg6pas7Vo1C1hDfRjFqGM4J3rTjPizO7nrj2y8/vPLCuac2Ddwqim4BLsJc2XiRsziBcxbNsIZa
xVS5CXfv/0D93lt/stw2eS1WVx2aIaMZhVzGBGTiEIr6BGhiNDSHQmi5M4o8uvqBb98NsN5c+lPv
2EHaFDpgKAPHLr366NrOlXfOmHk4K1CjcGLanQ4Ze0BX7UrVbI7WVkPvrc76m68FGK0Ktk/uxcfe
9snZN9Z/TJ97/e9w9Nwrv3Zp4/x/7Nu1ZqgjKBxKABPlBHZM7Tl0w+Kh59983X3Yt/kGoKlw+bJg
OASaWjOduo4tlOTsg0M7HEm+GyNB2o1O1oErwoX1Uzi+/OKvlGUBVedbnMW97wUxUDcjTLhN+IU7
f10PbrkDtYyS0kODjFB0nPL20oRxzidVFcm35oaEzX4Uzk5RdQibthA6PYGlGuujPk4tncTy6jkU
VYnZiTls7s1jttyMnnZBYrDWJww2gAbwC6ntLpeoDGn3CmesgSYVUGtUBZjb+TcJUKlBzSM8cvJL
ePzk/6BqupNEZQXgGcmq28HalQt47PX/85WdW7Z/YLpawGijBlER4j1u5EE7looTmGwKq5RpMwWp
HZKol2ZAmVE7xeUVYGJoUJouJnkCt23fAtodmE0hjAaEtTVgaQCMmghVg7YhaBxysWzKUVHVFzir
OJyInUPCjc4/B4NAjYC6BsdWnseL5/+Siq7JejPyO0AZBBWH7mSFF5Yf/+DNZ+7St13zAApTwLq2
b2q9I5QPgwyrtJRrNiVIs0BtAQyEfNWprcJaRVEqCgZWB603ivXFYDTyI3Myga2JgDEQgBKqZmRK
1VHaFEz5Ph5FEmhE3ss34D639coSS+4Mnjr91d9etefRne7BNUO/vQ0EM7N5f1DtA1x0YO0AK+v9
l27cdfBDs9UchnVwcUky9xTTFFZDEJRz7fbPNndloK+d4scJh682VoDaEmzDsBZoGkZjAevYvydq
rDQwFwmt55uqwqwwGxGlHQlR/JNx4ARKLVJhCFIRnjr7KJ499xf3V10D51zG0QEseX5xDt2pSbyx
/uKXnzv1fTQYgI3AqhfLS/SaOFjw3RGc0hirIBKVdR5QSuCvOQ44dbwIaJCfSBSBKeCE/TWC1yTY
kZTC2lJVSZ8VONmg0Ywg3SvwWr26CoXPBowoqtLgxOBFPHv6/97keAhhTmxKbKaZ2i2dkBDIZZfw
xNFH7jm5egxcmIRFENg/h1bxFrd9pdlgmtMhoXdPdWnQAFAbgq41rhWBFQnqPc8zSa7gywBjEo5J
qzmILA6r/yLVsAmT0o4EAns8FYe9VtGpCvTNGr534ttYGrxyuOxOQqQdpFLa2IlY0SQIxiyqbg9n
hkeffOLYdzDACooOwwU3ljSSbsk7DmpesaFN0Ezlqy21m0I4zABjyyE6PkAN3LIfaErbV8bETLFd
EUoPxJF9dS6Azjhyy3BMooX85l5DBFSEH55/Cq+c/xuqegVEXbvHOCPwODQk7fZ1BZxz6E0WeObM
N+jw6Wf9toywZ64dmQdPCd7WmQAmtzA6mxjcUTQinkkVbvfjCY0fRJJ0C5kBoxGTGpgSN58m05Sp
sJRAzu8gNR1CsYlBU4CpOI3bRPymAMkN7RRFWeBU/yiePPLQPTWWQCZESODBNPvfTG26Lk1AfKce
kiQb1G6AlZVLz+2auekjk915WGdBErdoEIqK0ZkiSMfh1PpxfO/Io3jpzLOoJqcwN7MZ6gSNG99o
2RZnynRCuYQvJm5qcY94SlqzLR6JMHUCUym6cyVONkfx2LGH8PLFJ1bWsdFFOYXSdEEw3kiBZnZD
oFsWGJZr+M6RP2teu/itfzYxMwlr6/GzWSjb8bW494E0wMxjUkBgU8CuruHWLe95+Udv+KUDE9iM
UVOjqgy0I7hYn8ZrZ1/AkQvPfeXC4LUPjrAMcRuYLhZx09a365173ofNnZ2AtSAyvsENjajXbvuO
ADlAjFMUuZoSZu/EojAAODx0Z5LRL9bxgxPfxlOvPkSr7nWY0oFdB5M8h/nuvk9unzn0+cWpOzBf
XIvJYgJTzDBTBt8+8xC+8/p/I5lsT+VIkx1CGqMpFLR43QPJSEmYEBKgkJ+syIrg+um3f/1Ne37i
wW7Rw7nhazi2/MyjJ6+88q51vQhMOHDJMGo8H+4auL7FVLmI23e+Vw9texAzld8mG7fhJ0ly2AMj
kKSOoeRV+XiK2418noiEqxyOXnkRf3vsz3/n9MbTv4ZqBJCA4aDOwUkzC2vnDcqzFc0NNlfX37t7
85se27FpL86uvYTnzv0l1eVlkCmAhrON7mGAkc7KEdC2vQ9kpztgbOgnsclrLHRd0OM5gEvUsoqm
qGGqCmwK390760UNHHOLwLkRmqHD/i33/pd37P/YpxYnrgdGoY5xpHop7cPTENaKdjcD6VWtERRs
GSNdxzPnvo7vn3iIBuUFcFcDHdNuTAKsH4eRQlzdU9tsJ0wcIakAttAKIC78eErIv3ZsU2Ob0M3U
5n3tOQFjspsgdYmseEmwxQi2GABdARUMZg4VLxuVZ8Q+FwamEpxbeek7q8Pl47tmD7x/upqDFRdq
eLaJPoaltsd/xAMf2u27/sVVYXB46Uk8ceoPqV+cRtnrhNwZ+CulNL6PaYXJNFyUl5UVWjjAqE8H
aHMSkV51pkOrHOZ4NkBSzamMl0ZpNQPMaGfUvs/wXTpbCKyX3EQpqTq/nQslqm5vcPTiU39w7NL3
Q24KC8Oh0jo/FBTJjiq6aiRG8OCwFMBqg3OjV7EiZ8GdImC5uI85lGKSNiLi6gmBwTCgVpOlfscr
58xCtvsrejLnB76kLbJp9q/RmsGyinZCr6lnUR1XgojfGBbYRUVZTcEZh8vDE8tW11GaohVEJM1U
qydpNQTaarfC75gNBrqCFTn9ZSnqkpjDDgQvW/oHqLH2wBHS7OEp21kax1Q61n8ldQQp2LcFEnae
BFApmkZYqi6cp+RfpXEz8tjBMF4bSSzpVAsNm4DjrgJWRn9j7dHa9cMkV4K3xq1t0i6+aHjw7FyE
GIIMrNmLWBme+U2om41aqnRGgbb3lLRWcayu41vhCNnusJSj29ci2AKiKHz5G9cfxXMG0gFUQdHF
Ge2Qdm1GIYRka5l2EkjAZQSwgdXmrJANnxkew6XtEdlAxvdaHE7bSYujAArC6voS+qOLh40xZVCz
+SlvOvfJpfARkQSJ/DFuMra9mrNNnf6kMho7KCOKOzjl8azjzjaqtjukYqMbPSlwOzFEiXT8aA/K
jeaNuzq89Kcbdi3ssUFA/G0yUN9Ihi+PtuOKO+evb9Xh8vAU+qMlEHOTCpG24yRiCghfMi2VgMIC
IkAQymeIUfoj2bk02nodtzwcJU3lWOKn/BgTGpu4ZJtsE7+iSZ/gRR9gv23DdAxW7bknV0bnwRym
GoErDkeX+JUL1E3byMbr+/AdNGu42D/+dKNr24uiCIsVJy9h/JWk15RCTwLc0VxboRjbmqv5tlOM
HzLIUTQxphfPT+ZK3G9+kBXGNJmtXFCCO7Q3GofhhakwGF3CiaWXMHJ9mMLAukzrAIWwg5DPlzBe
EuTC8EIaRVGUGLhzuLDy2rs9YCna+bm6QAELVPx+Wz9Wk2yfgKaar5mCJx0CkYvhstNm4n7S9Ov0
vFkoUo7Wx/d3hFymSYWrYV6l2fkJoChctXDG4sjyM9dfsccwOQNUVY3SNGAegaj2Z36pgxgHmAZU
jcBlDeYRpiYseGKA1y89gfODV5fLauJEpH5Arfok1mQJ90JjnpFxYFcdsxblTrFIRZgQtVhmcvO1
icrIhv9ZiIUzSxI8QDpcJkGKfBpOV53HRy2gMGWF9dGly9Loz01VC3MkQG03YMWCIDBGUVQNqBhB
zRCgEVSGgA4x0Mt46tTX8Hcn/4JGpg8uy7AzKlPDJAGtju30SseohO6cYorJbpSoVftRduBWzFE0
f807MmoqPwUVbdxqi0bGLEGUiW3DWS654l/D7namVk4jALsOJmQKFTqBICYQF2CYWa/diIcSck+l
mFd1K0Ppn+jbC3DFAFxwyk1tCMhYaqC0etlWj/GQyVSG8TxOSoZKR56EZyroKmjWpmf9h6S4Y5WN
MvErKJ6eEy8orTJSW40kDODQxxrWUqpt+x5dkWBcj+5pRZXPeoGZA3XUV8zo2bkoNrt7H25Shmdv
KMfWueuPOX5WqLQ92slrOgn/H8wOErWb3M2+AAAAAElFTkSuQmCC
B64
base64 -d > "$R/drawable-nodpi/m_hist.png" <<'B64'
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
AAAASUVORK5CYII=
B64
base64 -d > "$R/drawable-nodpi/m_center.png" <<'B64'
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
RK5CYII=
B64
base64 -d > "$R/drawable-nodpi/m_full.png" <<'B64'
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
B64
base64 -d > "$R/drawable-nodpi/m_wrench.png" <<'B64'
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
SUVORK5CYII=
B64
base64 -d > "$R/drawable-nodpi/m_trash.png" <<'B64'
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
B64
base64 -d > "$R/drawable-nodpi/m_log.png" <<'B64'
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
B64
base64 -d > "$R/drawable-nodpi/m_auto.png" <<'B64'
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
wv8H1XhseLiY+MEAAAAASUVORK5CYII=
B64
base64 -d > "$R/drawable-nodpi/m_cloud.png" <<'B64'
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
AVLnelOLHkQyAAAAAElFTkSuQmCC
B64
base64 -d > "$R/drawable-nodpi/m_prem.png" <<'B64'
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
B64
base64 -d > "$R/drawable-nodpi/m_art.png" <<'B64'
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
AElFTkSuQmCC
B64
cat > "$J/Community.java" <<'JAVAEOF'
package __PKG__;

import android.app.*;
import android.app.job.*;
import android.content.*;
import android.net.Uri;
import android.os.*;
import android.text.InputFilter;
import android.view.*;
import android.widget.*;
import java.io.*;
import java.net.*;
import java.text.SimpleDateFormat;
import java.util.*;
import org.json.*;

/** Update check, downloads, active users, backup users and feedback. Firebase stores only a random ID. */
class Community {
    static final String VERSION = "1.0";
    static final String REPO = "https://api.github.com/repos/FaisuGamingYT400/My-Backup";
    static final String DB = "https://my-booster-by-faisu-default-rtdb.firebaseio.com";
    static final String FEEDBACK = "https://script.google.com/macros/s/AKfycbwabV8ojypk7cW7EZYioWfPFNDBfsIIsQ4oIQxZclWLjjh-wTVkR1mw_WBHu11eJ85c/exec";
    static final String[] TYPES = {"Improvement", "Bug report", "Other"};
    static boolean asked = false;

    static SharedPreferences sp(Context c) { return c.getSharedPreferences("community", 0); }

    static String http(String address, String method, String body) throws Exception {
        HttpURLConnection c = (HttpURLConnection) new URL(address).openConnection();
        try {
            c.setConnectTimeout(12000);
            c.setReadTimeout(15000);
            c.setRequestMethod(method);
            c.setRequestProperty("User-Agent", "My-Backup-Android-App");
            if (body != null) {
                c.setDoOutput(true);
                OutputStream o = c.getOutputStream();
                o.write(body.getBytes("UTF-8"));
                o.close();
            }
            int code = c.getResponseCode();
            if (code < 200 || code >= 300) throw new IOException("HTTP " + code);
            BufferedReader r = new BufferedReader(new InputStreamReader(c.getInputStream(), "UTF-8"));
            StringBuilder b = new StringBuilder();
            String line;
            while ((line = r.readLine()) != null) b.append(line).append('\n');
            r.close();
            return b.toString().trim();
        } finally { c.disconnect(); }
    }

    static String id(Context c) {
        String id = sp(c).getString("id", null);
        if (id == null) {
            id = UUID.randomUUID().toString();
            sp(c).edit().putString("id", id).apply();
        }
        return id;
    }

    static int count(String path) throws Exception {
        String json = http(DB + path + ".json?shallow=true", "GET", null);
        return json.length() == 0 || json.equals("null") ? 0 : new JSONObject(json).length();
    }

    /** called after a backup finishes: each phone is counted once */
    static void backupDone(final Context c) {
        sp(c).edit().putBoolean("made_backup", true).apply();
        new Thread(() -> sendBackup(c)).start();
    }

    static void sendBackup(Context c) {
        if (!allowed(c) || !sp(c).getBoolean("made_backup", false) || sp(c).getBoolean("backup_sent", false)) return;
        try {
            http(DB + "/backup_users/" + id(c) + ".json", "PUT", "true");
            sp(c).edit().putBoolean("backup_sent", true).apply();
        } catch (Exception ignored) { }
    }

    // ---------- stats row on the home screen ----------
    static String[] labels(Context c) {
        String[] names = {"\u2605 ", "\u2193 ", "Backups ", "Active "}, keys = {"stars", "downloads", "backups", "active"};
        for (int i = 0; i < 4; i++) {
            int n = sp(c).getInt(keys[i], -1);
            names[i] += n < 0 ? "--" : String.valueOf(n);
        }
        return names;
    }

    static boolean allowed(Context c) { return sp(c).getBoolean("net", false); }

    private static boolean netDialog = false;

    static void askNet(final Activity a, final Runnable yes) {
        if (netDialog || a.isFinishing()) return;
        netDialog = true;
        new AlertDialog.Builder(a, Core.dialogTheme())
                .setTitle("Allow internet access?")
                .setMessage("Allow internet for checking for updates and other features (app stats, user count and feedback). "
                        + "A random ID is used for counting. Your backups are not uploaded.")
                .setCancelable(false)
                .setPositiveButton("Allow", (x, w) -> {
                    netDialog = false;
                    sp(a).edit().putBoolean("net", true).apply();
                    yes.run();
                })
                .setNegativeButton("Not now", (x, w) -> {
                    netDialog = false;
                    sp(a).edit().putBoolean("net", false).apply();
                })
                .show();
    }

    static void attach(LinearLayout page, final Activity a) {
        LinearLayout row = new LinearLayout(a);
        row.setBackgroundColor(Core.CARD);
        int pad = Core.dp(a, 10);
        row.setPadding(pad, pad, pad, pad);
        final TextView[] v = new TextView[4];
        String[] now = labels(a);
        for (int i = 0; i < 4; i++) {
            v[i] = Core.text(a, now[i], 12, Core.TEXT);
            v[i].setGravity(Gravity.CENTER);
            row.addView(v[i], new LinearLayout.LayoutParams(0, -2, 1));
        }
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(-1, -2);
        lp.topMargin = Core.dp(a, 10);
        page.addView(row, lp);

        final Context c = a.getApplicationContext();
        final Runnable online = () -> {
        new Thread(() -> {
            try {
                String day = new SimpleDateFormat("yyyy-MM-dd", Locale.US).format(new Date());
                String base = "/active_users_backup/" + day;
                try { http(DB + base + "/" + id(c) + ".json", "PUT", "true"); }
                catch (Exception alreadyCounted) { }
                sp(c).edit().putInt("active", count(base)).apply();
            } catch (Exception ignored) { }
            sendBackup(c);
            try { sp(c).edit().putInt("backups", count("/backup_users")).apply(); }
            catch (Exception ignored) { }
            try {
                sp(c).edit().putInt("stars", new JSONObject(http(REPO, "GET", null)).optInt("stargazers_count")).apply();
                JSONArray list = new JSONArray(http(REPO + "/releases?per_page=100", "GET", null));
                int total = 0;
                for (int i = 0; i < list.length(); i++) {
                    JSONArray as = list.getJSONObject(i).optJSONArray("assets");
                    for (int j = 0; as != null && j < as.length(); j++)
                        if (as.getJSONObject(j).optString("name").toLowerCase(Locale.US).endsWith(".apk"))
                            total += as.getJSONObject(j).optInt("download_count");
                }
                sp(c).edit().putInt("downloads", total).apply();
            } catch (Exception ignored) { }
            a.runOnUiThread(() -> {
                String[] s = labels(c);
                for (int i = 0; i < 4; i++) v[i].setText(s[i]);
            });
        }).start();

        schedule(c);
        if (!asked) { asked = true; check(a, false); }
        };
        if (allowed(c)) online.run();
        else if (!sp(c).contains("net")) askNet(a, online);
    }

    // ---------- updates ----------
    static String[] latest() throws Exception {
        JSONObject o = new JSONObject(http(REPO + "/releases/latest", "GET", null));
        JSONArray as = o.optJSONArray("assets");
        String url = "";
        for (int i = 0; as != null && i < as.length() && url.length() == 0; i++)
            if (as.getJSONObject(i).optString("name").toLowerCase(Locale.US).endsWith(".apk"))
                url = as.getJSONObject(i).optString("browser_download_url");
        return new String[]{o.optString("tag_name"), url, o.isNull("body") ? "" : o.optString("body").trim()};
    }

    static boolean newer(String remote) {
        String[] a = remote.replaceAll("[^0-9.]", "").split("\\."), b = VERSION.split("\\.");
        for (int i = 0; i < Math.max(a.length, b.length); i++) {
            int x = 0, y = 0;
            try { if (i < a.length) x = Integer.parseInt(a[i]); } catch (Exception ignored) { }
            if (i < b.length) y = Integer.parseInt(b[i]);
            if (x != y) return x > y;
        }
        return false;
    }

    static void check(final Activity a, final boolean manual) {
        if (!allowed(a)) { if (manual) askNet(a, () -> check(a, true)); return; }
        if (manual) Toast.makeText(a, "Checking...", Toast.LENGTH_SHORT).show();
        new Thread(() -> {
            String[] r = null;
            try { r = latest(); } catch (Exception ignored) { }
            final String[] v = r;
            a.runOnUiThread(() -> {
                if (a.isFinishing()) return;
                boolean found = v != null && v[1].length() > 0 && newer(v[0]);
                if (!manual && (!found || v[0].equals(sp(a).getString("seen", "")))) return;
                String msg = found ? "What's new\n\n" + (v[2].length() > 0 ? v[2] : "Bug fixes and improvements.")
                        : v == null ? "Could not check. Check your internet and try again."
                        : "You have the latest version (v" + VERSION + ").";
                AlertDialog.Builder d = new AlertDialog.Builder(a, Core.dialogTheme())
                        .setTitle(found ? "My Backup update available: " + v[0] : "Update")
                        .setMessage(msg)
                        .setNegativeButton(found ? "Later" : "Close",
                                (x, w) -> { if (found) sp(a).edit().putString("seen", v[0]).apply(); });
                if (found) d.setPositiveButton("Update now", (x, w) -> download(a, v[1], v[0]));
                d.show();
            });
        }).start();
    }

    static void download(Activity a, String url, String tag) {
        try {
            final Context c = a.getApplicationContext();
            final DownloadManager dm = (DownloadManager) c.getSystemService(Context.DOWNLOAD_SERVICE);
            DownloadManager.Request q = new DownloadManager.Request(Uri.parse(url));
            q.setTitle("My Backup " + tag);
            q.setMimeType("application/vnd.android.package-archive");
            q.setNotificationVisibility(DownloadManager.Request.VISIBILITY_VISIBLE_NOTIFY_COMPLETED);
            q.setDestinationInExternalFilesDir(c, Environment.DIRECTORY_DOWNLOADS, "My_Backup_update.apk");
            final long job = dm.enqueue(q);
            BroadcastReceiver done = new BroadcastReceiver() {
                public void onReceive(Context x, Intent i) {
                    if (i.getLongExtra(DownloadManager.EXTRA_DOWNLOAD_ID, -1) != job) return;
                    try {
                        c.startActivity(new Intent(Intent.ACTION_VIEW)
                                .setDataAndType(dm.getUriForDownloadedFile(job), "application/vnd.android.package-archive")
                                .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION | Intent.FLAG_ACTIVITY_NEW_TASK));
                    } catch (Exception e) {
                        Toast.makeText(c, "Update download failed. Please try again.", Toast.LENGTH_LONG).show();
                    }
                    c.unregisterReceiver(this);
                }
            };
            IntentFilter f = new IntentFilter(DownloadManager.ACTION_DOWNLOAD_COMPLETE);
            if (Build.VERSION.SDK_INT >= 33) c.registerReceiver(done, f, 2);   // 2 = exported
            else c.registerReceiver(done, f);
            Toast.makeText(a, "Update download started.", Toast.LENGTH_LONG).show();
        } catch (Exception e) {
            Toast.makeText(a, "Could not start update download.", Toast.LENGTH_LONG).show();
        }
    }

    static void schedule(Context c) {
        JobScheduler s = (JobScheduler) c.getSystemService(Context.JOB_SCHEDULER_SERVICE);
        for (JobInfo j : s.getAllPendingJobs()) if (j.getId() == 71) return;
        s.schedule(new JobInfo.Builder(71, new ComponentName(c, UpdateJob.class)).setPeriodic(43200000L)
                .setRequiredNetworkType(JobInfo.NETWORK_TYPE_ANY).setPersisted(true).build());
    }

    static void notifyIfNew(Context c) {
        if (Build.VERSION.SDK_INT < 26 || !allowed(c)) return;
        try {
            String[] v = latest();
            if (v[1].length() == 0 || !newer(v[0])) return;
            if (System.currentTimeMillis() - sp(c).getLong("noted", 0) < 86400000L) return;
            NotificationManager n = (NotificationManager) c.getSystemService(Context.NOTIFICATION_SERVICE);
            n.createNotificationChannel(new NotificationChannel("upd", "App updates", NotificationManager.IMPORTANCE_DEFAULT));
            PendingIntent open = PendingIntent.getActivity(c, 71, new Intent(Intent.ACTION_VIEW, Uri.parse(v[1])),
                    PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
            n.notify(71, new Notification.Builder(c, "upd").setSmallIcon(R.drawable.ic_backup)
                    .setContentTitle("My Backup " + v[0] + " is available").setContentText("Tap to download")
                    .setContentIntent(open).setAutoCancel(true).build());
            sp(c).edit().putLong("noted", System.currentTimeMillis()).apply();
        } catch (Exception ignored) { }
    }

    // ---------- feedback ----------
    static void feedback(final Activity a) {
        if (!allowed(a)) { askNet(a, () -> feedback(a)); return; }
        LinearLayout box = Core.column(a);
        box.setPadding(Core.dp(a, 20), Core.dp(a, 8), Core.dp(a, 20), 0);
        final RadioGroup g = new RadioGroup(a);
        for (int i = 0; i < TYPES.length; i++) {
            RadioButton b = new RadioButton(a);
            b.setText(TYPES[i]);
            b.setTextColor(Core.TEXT);
            b.setId(i + 1);
            g.addView(b);
        }
        g.check(1);
        box.addView(g);
        final EditText t = new EditText(a);
        t.setHint("Write your feedback here...");
        t.setMinLines(4);
        t.setMaxLines(8);
        t.setGravity(Gravity.TOP);
        t.setTextColor(Core.TEXT);
        t.setHintTextColor(Core.MUTED);
        t.setFilters(new InputFilter[]{new InputFilter.LengthFilter(3000)});
        box.addView(t, new LinearLayout.LayoutParams(-1, -2));
        ScrollView scroll = new ScrollView(a);
        scroll.addView(box);
        final AlertDialog d = new AlertDialog.Builder(a, Core.dialogTheme()).setTitle("Send feedback").setView(scroll)
                .setNegativeButton("Cancel", null).setPositiveButton("Send", null).create();
        d.show();
        final Button send = d.getButton(AlertDialog.BUTTON_POSITIVE);
        send.setOnClickListener(x -> {
            final String msg = t.getText().toString().trim();
            if (msg.length() == 0) { t.setError("Please write something"); return; }
            final String type = TYPES[g.getCheckedRadioButtonId() - 1];
            send.setEnabled(false);
            send.setText("Sending...");
            new Thread(() -> {
                boolean sent = false;
                try {
                    String info = "My Backup v" + VERSION + ", " + Build.MANUFACTURER + " " + Build.MODEL
                            + ", Android " + Build.VERSION.RELEASE;
                    String body = "app=My+Backup&type=" + URLEncoder.encode(type, "UTF-8")
                            + "&message=" + URLEncoder.encode("[My Backup] " + msg, "UTF-8")
                            + "&info=" + URLEncoder.encode(info, "UTF-8");
                    sent = "OK".equals(http(FEEDBACK, "POST", body));
                } catch (Exception ignored) { }
                final boolean ok = sent;
                a.runOnUiThread(() -> {
                    if (a.isFinishing()) return;
                    Toast.makeText(a, ok ? "Thank you! Feedback sent." : "Not sent. Check your internet and try again.",
                            Toast.LENGTH_LONG).show();
                    if (ok) d.dismiss();
                    else { send.setEnabled(true); send.setText("Send"); }
                });
            }).start();
        });
    }
}
JAVAEOF
cat > "$J/UpdateJob.java" <<'JAVAEOF'
package __PKG__;
import android.app.job.*;
public class UpdateJob extends JobService {
    @Override public boolean onStartJob(final JobParameters p) {
        new Thread(() -> { Community.notifyIfNew(UpdateJob.this); jobFinished(p, false); }).start();
        return true;
    }
    @Override public boolean onStopJob(JobParameters p) { return false; }
}
JAVAEOF
cat > "$J/Vault.java" <<'JAVAEOF'
package __PKG__;

import android.app.*;
import android.content.*;
import android.graphics.Typeface;
import android.os.*;
import android.text.InputType;
import android.view.*;
import android.widget.*;
import java.io.*;
import java.security.*;
import java.security.spec.KeySpec;
import java.util.*;
import javax.crypto.*;
import javax.crypto.spec.*;

/** Password lock: AES-256-CTR with HMAC-SHA256. File: MBENC1, salt, iv, password check, data, mac. */
class Vault {
    static final byte[] MAGIC = "MBENC1".getBytes();
    static final String TMP = "/data/local/tmp/mybackup_unlocked";
    static final String[] APP_FILES = {"data.tar.gz", "user_de.tar.gz", "ext.tar", "obb.tar", "media.tar", "ssaid.txt"};
    static final String[] PERSONAL = {"messages.json", "contacts.vcf", "call_logs.json", "wifi.json"};
    static volatile char[] pending;          // chosen for the next backup
    static volatile File localTemp;
    static final List<char[]> known = Collections.synchronizedList(new ArrayList<char[]>());

    // ---------- crypto ----------
    static byte[][] keys(char[] pass, byte[] salt) throws Exception {
        KeySpec spec = new PBEKeySpec(pass, salt, 120000, 512);
        byte[] k = SecretKeyFactory.getInstance("PBKDF2WithHmacSHA256").generateSecret(spec).getEncoded();
        return new byte[][]{Arrays.copyOfRange(k, 0, 32), Arrays.copyOfRange(k, 32, 64)};
    }

    static Mac mac(byte[] key) throws Exception {
        Mac m = Mac.getInstance("HmacSHA256");
        m.init(new SecretKeySpec(key, "HmacSHA256"));
        return m;
    }

    static Cipher cipher(int mode, byte[] key, byte[] iv) throws Exception {
        Cipher c = Cipher.getInstance("AES/CTR/NoPadding");
        c.init(mode, new SecretKeySpec(key, "AES"), new IvParameterSpec(iv));
        return c;
    }

    static void encrypt(InputStream in, OutputStream out, byte[][] k, byte[] salt) throws Exception {
        byte[] iv = new byte[16];
        new SecureRandom().nextBytes(iv);
        Cipher c = cipher(Cipher.ENCRYPT_MODE, k[0], iv);
        Mac m = mac(k[1]);
        byte[] check = mac(k[1]).doFinal(MAGIC);
        for (byte[] part : new byte[][]{MAGIC, salt, iv, check}) { out.write(part); m.update(part); }
        byte[] buf = new byte[65536];
        int n;
        while ((n = in.read(buf)) > 0) {
            Core.checkCancel();
            byte[] e = c.update(buf, 0, n);
            if (e != null) { out.write(e); m.update(e); }
        }
        out.write(m.doFinal());
    }

    /** the last 32 bytes are the mac; throws if the file was damaged */
    static void decrypt(InputStream raw, OutputStream out, char[] pass) throws Exception {
        DataInputStream in = new DataInputStream(raw);
        byte[] magic = new byte[6], salt = new byte[16], iv = new byte[16], check = new byte[32];
        in.readFully(magic); in.readFully(salt); in.readFully(iv); in.readFully(check);
        byte[][] k = keys(pass, salt);
        if (!MessageDigest.isEqual(check, mac(k[1]).doFinal(MAGIC))) throw new IOException("wrong password");
        Cipher c = cipher(Cipher.DECRYPT_MODE, k[0], iv);
        Mac m = mac(k[1]);
        m.update(magic); m.update(salt); m.update(iv); m.update(check);
        byte[] buf = new byte[65536 + 32];
        int have = 0, n;
        while ((n = in.read(buf, have, buf.length - have)) > 0) {
            Core.checkCancel();
            have += n;
            if (have > 32) {
                int ready = have - 32;
                m.update(buf, 0, ready);
                byte[] d = c.update(buf, 0, ready);
                if (d != null) out.write(d);
                System.arraycopy(buf, ready, buf, 0, 32);
                have = 32;
            }
        }
        if (have != 32 || !MessageDigest.isEqual(Arrays.copyOf(buf, 32), m.doFinal()))
            throw new IOException("locked file is damaged");
    }

    // ---------- files (root) ----------
    static boolean exists(String path) throws Exception {
        return Core.su("[ -f " + Core.q(path) + " ] && echo yes; true").equals("yes");
    }

    static boolean locked(String path) throws Exception {
        if (Core.noRoot) {
            File f = new File(path);
            if (!f.isFile()) return false;
            byte[] h = new byte[6];
            try (InputStream in = new FileInputStream(f)) { return in.read(h) == 6 && Arrays.equals(h, MAGIC); }
        }
        return Core.su("head -c 6 " + Core.q(path) + " 2>/dev/null; true").equals("MBENC1");
    }

    static java.lang.Process root(String command) throws Exception {
        return new ProcessBuilder("su", "-c", "nsenter -t 1 -m -- /system/bin/sh -c " + Core.q(command)).start();   // same view as Core.su
    }

    /** Replace a file atomically with its authenticated encrypted copy. */
    static void lock(String path, byte[][] k, byte[] salt) throws Exception {
        if (Core.noRoot) {
            File src = new File(path);
            if (!src.isFile()) return;
            File tmp = new File(path + ".locking");
            try {
                try (InputStream in = new FileInputStream(src); FileOutputStream out = new FileOutputStream(tmp)) {
                    encrypt(in, out, k, salt);
                    out.getFD().sync();
                }
                if (!tmp.renameTo(src)) throw new IOException("cannot safely replace " + src.getName());
            } finally { if (tmp.exists()) tmp.delete(); }
            return;
        }
        if (!exists(path)) return;
        String tmp = path + ".locking";
        java.lang.Process read = root("cat " + Core.q(path)), write = root("cat > " + Core.q(tmp));
        try {
            try (InputStream in = read.getInputStream(); OutputStream out = write.getOutputStream()) { encrypt(in, out, k, salt); }
            if (read.waitFor() != 0 || write.waitFor() != 0) throw new IOException("cannot lock " + new File(path).getName());
            Core.su("set -e; mv " + Core.q(tmp) + " " + Core.q(path));
        } finally { read.destroy(); write.destroy(); Core.su("rm -f " + Core.q(tmp)); }
    }

    /** lock everything this backup wrote; apps has one "package stamp" per line */
    static void lockBackup(String apps, String folder, char[] pass) throws Exception {
        byte[] salt = new byte[16];
        new SecureRandom().nextBytes(salt);
        byte[][] k = keys(pass, salt);
        for (String line : apps.split("\n")) {
            String[] x = line.trim().split(" +");
            if (x.length < 2 || !x[0].matches("[A-Za-z0-9_.]+") || !x[1].matches("[0-9_-]+")) continue;
            String appDir = Core.apps() + "/" + x[0] + "/" + x[1];
            for (String f : APP_FILES) lock(appDir + "/" + f, k, salt);
            if (Core.noRoot) {
                File[] files = new File(appDir).listFiles();
                if (files != null) for (File f : files)
                    if (f.isFile() && f.getName().matches("[A-Za-z0-9_.-]+\\.apk")) lock(f.getAbsolutePath(), k, salt);
            } else {
                String apks = Core.su("find " + Core.q(appDir) + " -maxdepth 1 -type f -name '*.apk' -print 2>/dev/null; true");
                for (String f : apks.split("\n")) if (!f.trim().isEmpty()) lock(f.trim(), k, salt);
            }
        }
        for (String f : PERSONAL) lock(Core.base + "/" + folder + "/" + f, k, salt);
    }

    /** lock app backups made outside Home; if locking fails, nothing unlocked is left behind */
    static void lockApps(String lines, char[] pass) throws Exception {
        if (pass == null || lines.isEmpty() || Core.cancel) return;
        try { lockBackup(lines, "_none", pass); }
        catch (Exception e) {
            removeBackup(lines, "_none");
            throw new IOException("could not lock the backup, so nothing was kept. " + e.getMessage());
        }
    }

    static void removeBackup(String apps, String folder) throws Exception {
        for (String line : apps.split("\n")) {
            String[] x = line.trim().split(" +");
            if (x.length < 2 || !x[0].matches("[A-Za-z0-9_.]+") || !x[1].matches("[0-9_-]+")) continue;
            String path = Core.apps() + "/" + x[0] + "/" + x[1];
            if (Core.noRoot) deleteLocal(new File(path));
            else Core.su("rm -rf " + Core.q(path));
        }
        String personal = Core.base + "/" + folder;
        if (Core.noRoot) deleteLocal(new File(personal));
        else Core.su("rm -rf " + Core.q(personal));
    }

    /** returns the password that opens this file, asking the user when needed */
    static char[] password(Context c, String path) throws Exception {
        byte[] h = new byte[70];
        int got;
        if (Core.noRoot) {
            try (InputStream in = new FileInputStream(path)) { got = 0; while (got < h.length) { int n = in.read(h, got, h.length - got); if (n < 0) break; got += n; } }
        } else {
            String head = Core.su("head -c 70 " + Core.q(path) + " | od -An -v -tx1").replaceAll("\\s", "");
            got = head.length() / 2;
            for (int i = 0; i < got; i++) h[i] = (byte) Integer.parseInt(head.substring(i * 2, i * 2 + 2), 16);
        }
        if (got < 70 || !Arrays.equals(Arrays.copyOfRange(h, 0, 6), MAGIC)) throw new IOException("backup is not a valid encrypted file");
        byte[] salt = Arrays.copyOfRange(h, 6, 22), check = Arrays.copyOfRange(h, 38, 70);
        for (char[] p : new ArrayList<>(known))
            if (MessageDigest.isEqual(check, mac(keys(p, salt)[1]).doFinal(MAGIC))) return p;
        if (Looper.myLooper() == Looper.getMainLooper()) throw new IOException("this backup is locked");
        boolean wrong = false;
        while (true) {
            char[] p = PasswordActivity.ask(c, wrong);
            if (p == null) throw new IOException("password not entered");
            if (MessageDigest.isEqual(check, mac(keys(p, salt)[1]).doFinal(MAGIC))) { known.add(p); return p; }
            wrong = true;
        }
    }

    /** a copy in our cache: unlock it in place */
    static void openCopy(Context c, File f, String original) throws Exception {
        byte[] head = new byte[6];
        try (InputStream in = new FileInputStream(f)) { if (in.read(head) < 6) return; }
        if (!Arrays.equals(head, MAGIC)) return;
        char[] pass = password(c, original);
        File plain = new File(f.getPath() + ".open");
        try {
            try (InputStream in = new FileInputStream(f); OutputStream out = new FileOutputStream(plain)) { decrypt(in, out, pass); }
            if (!plain.renameTo(f)) throw new IOException("cannot unlock file");
        } catch (Exception e) { plain.delete(); throw e; }
    }

    /** app backup folder: returns a root-only unlocked copy, or the folder itself if not locked */
    static String openFolder(Context c, String dir) throws Exception {
        File source = new File(dir);
        if (Core.noRoot) {
            File[] entries = source.listFiles();
            if (entries == null) return dir;
            File marker = null;
            for (File f : entries) if (f.isFile() && locked(f.getAbsolutePath())) { marker = f; break; }
            if (marker == null) return dir;
            char[] pass = password(c, marker.getAbsolutePath());
            close();
            File target = new File(c.getCacheDir(), "mybackup_unlocked");
            deleteLocal(target); if (!target.mkdirs()) throw new IOException("cannot prepare private restore folder");
            localTemp = target;
            boolean ok = false;
            try {
                for (File f : entries) if (f.isFile()) {
                    File outFile = new File(target, f.getName());
                    try (InputStream in = new FileInputStream(f); OutputStream out = new FileOutputStream(outFile)) {
                        if (locked(f.getAbsolutePath())) decrypt(in, out, pass); else MainActivity.copy(in, out);
                    }
                }
                ok = true;
            } finally { if (!ok) { deleteLocal(target); localTemp = null; } }
            return target.getAbsolutePath();
        }
        String[] rootNames = Core.su("ls " + Core.q(dir)).split("\n");
        String marker = null;
        for (String name : rootNames) if (!name.isEmpty() && locked(dir + "/" + name)) { marker = dir + "/" + name; break; }
        if (marker == null) return dir;
        char[] pass = password(c, marker);
        close();
        Core.su("mkdir -p " + TMP + " && chmod 700 " + TMP);
        boolean ok = false;
        try {
            for (String name : rootNames) {
                String from = dir + "/" + name, to = TMP + "/" + name;
                java.lang.Process read = root("cat " + Core.q(from)), write = root("cat > " + Core.q(to));
                try {
                    try (InputStream in = read.getInputStream(); OutputStream out = write.getOutputStream()) {
                        if (locked(from)) decrypt(in, out, pass); else MainActivity.copy(in, out);
                    }
                    if (read.waitFor() != 0 || write.waitFor() != 0) throw new IOException("not enough space to unlock");
                } finally { read.destroy(); write.destroy(); }
            }
            ok = true;
        } finally { if (!ok) close(); }
        return TMP;
    }

    static void deleteLocal(File f) {
        if (f == null || !f.exists()) return;
        File[] children = f.listFiles();
        if (children != null) for (File child : children) deleteLocal(child);
        f.delete();
    }

    static void close() {
        if (Core.noRoot) { deleteLocal(localTemp); localTemp = null; return; }
        try { Core.su("rm -rf " + TMP); } catch (Exception ignored) { }
    }

    // ---------- popups ----------
    static EditText field(Context c, String hint) {
        EditText e = new EditText(c);
        e.setHint(hint);
        e.setSingleLine(true);
        e.setTextColor(Core.TEXT);
        e.setHintTextColor(Core.MUTED);
        e.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_PASSWORD);
        e.setBackground(Core.round(c, Core.BG, 14));
        int p = Core.dp(c, 14);
        e.setPadding(p, p, p, p);
        return e;
    }

    static LinearLayout sheet(Context c, String title, String sub) {
        LinearLayout box = Core.column(c);
        int p = Core.dp(c, 22);
        box.setPadding(p, p, p, p);
        box.setBackground(Core.round(c, Core.CARD, 28));
        TextView icon = Core.text(c, "\uD83D\uDD12", 34, Core.TEXT);
        icon.setGravity(Gravity.CENTER);
        add(c, box, icon, 0);
        TextView t = Core.text(c, title, 21, Core.TEXT);
        t.setTypeface(Typeface.DEFAULT_BOLD);
        t.setGravity(Gravity.CENTER);
        add(c, box, t, 6);
        TextView s = Core.text(c, sub, 13, Core.MUTED);
        s.setGravity(Gravity.CENTER);
        add(c, box, s, 4);
        return box;
    }

    static void add(Context c, LinearLayout box, View v, int top) {
        LinearLayout.LayoutParams p = new LinearLayout.LayoutParams(-1, -2);
        p.topMargin = Core.dp(c, top);
        box.addView(v, p);
    }

    static void eye(Context c, LinearLayout box, final EditText... fields) {
        CheckBox show = new CheckBox(c);
        show.setText("Show password");
        show.setTextColor(Core.MUTED);
        show.setOnCheckedChangeListener((v, on) -> {
            for (EditText e : fields) {
                e.setInputType(InputType.TYPE_CLASS_TEXT | (on ? InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD
                        : InputType.TYPE_TEXT_VARIATION_PASSWORD));
                e.setSelection(e.length());
            }
        });
        add(c, box, show, 8);
    }

    /** shown before a backup starts */
    static void choose(final Activity a, final Runnable start) {
        LinearLayout box = sheet(a, "Protect this backup", "App files, app data, messages, contacts, calls and Wi-Fi will be encrypted");
        final EditText one = field(a, "Password (12 or more)"), two = field(a, "Type it again");
        add(a, box, one, 16);
        add(a, box, two, 8);
        eye(a, box, one, two);
        TextView warn = Core.text(a, "\u26A0  Remember this password. If you forget it, this backup cannot be opened. "
                + "Every backup is encrypted; keep the password safe.", 13, 0xFFF5B942);
        warn.setBackground(Core.round(a, 0x22F5B942, 14));
        int p = Core.dp(a, 12);
        warn.setPadding(p, p, p, p);
        add(a, box, warn, 8);
        TextView lock = Core.pill(a, "Lock and back up", Core.BLUE, Core.INK);
        add(a, box, lock, 16);
        ScrollView scroll = new ScrollView(a);
        scroll.addView(box);
        final Dialog d = new Dialog(a);
        d.requestWindowFeature(Window.FEATURE_NO_TITLE);
        d.setContentView(scroll);
        d.getWindow().setBackgroundDrawable(new android.graphics.drawable.ColorDrawable(0));
        lock.setOnClickListener(v -> {
            String x = one.getText().toString();
            if (x.length() < 12) { one.setError("Use 12 or more characters"); return; }
            if (!x.equals(two.getText().toString())) { two.setError("Passwords do not match"); return; }
            pending = x.toCharArray();
            d.dismiss();
            start.run();
        });
        d.show();
        d.getWindow().setLayout((int) (a.getResources().getDisplayMetrics().widthPixels * 0.92f), -2);
    }
}
JAVAEOF
cat > "$J/PasswordActivity.java" <<'JAVAEOF'
package __PKG__;

import android.app.Activity;
import android.content.*;
import android.os.Bundle;
import android.widget.*;

/** Password popup shown while a restore waits. */
public class PasswordActivity extends Activity {
    private static volatile char[] answer;
    private static volatile boolean waiting, visible;

    static synchronized char[] ask(Context c, boolean wrong) throws InterruptedException {
        answer = null;
        waiting = true;
        visible = false;
        long last = 0;
        while (waiting && !Core.cancel) {
            // Android ignores this while the app is in the background, so try again
            if (!visible && System.currentTimeMillis() - last > 2500) {
                last = System.currentTimeMillis();
                c.getApplicationContext().startActivity(new Intent(c.getApplicationContext(), PasswordActivity.class)
                        .putExtra("wrong", wrong).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_SINGLE_TOP));
            }
            Thread.sleep(200);
        }
        waiting = false;
        return answer;
    }

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        if (!waiting) { finish(); return; }
        visible = true;
        setFinishOnTouchOutside(false);
        boolean wrong = getIntent().getBooleanExtra("wrong", false);
        LinearLayout box = Vault.sheet(this, "Locked backup",
                wrong ? "Wrong password, try again" : "Enter the password you set for this backup");
        final EditText pass = Vault.field(this, "Password");
        Vault.add(this, box, pass, 16);
        Vault.eye(this, box, pass);
        TextView open = Core.pill(this, "Unlock", Core.BLUE, Core.INK);
        Vault.add(this, box, open, 16);
        TextView cancel = Core.pill(this, "Cancel", Core.CHIP, Core.TEXT);
        Vault.add(this, box, cancel, 8);
        open.setOnClickListener(v -> {
            if (pass.length() == 0) return;
            answer = pass.getText().toString().toCharArray();
            waiting = false;
            finish();
        });
        cancel.setOnClickListener(v -> { waiting = false; finish(); });
        setContentView(box);
        getWindow().setBackgroundDrawable(new android.graphics.drawable.ColorDrawable(0));
    }

    @Override
    public void onBackPressed() {
        waiting = false;
        finish();
    }

    @Override
    protected void onDestroy() {
        visible = false;
        super.onDestroy();
    }
}
JAVAEOF
cat > "$J/Sizes.java" <<'JAVAEOF'
package __PKG__;

import android.content.pm.ApplicationInfo;
import java.io.File;
import java.util.*;

/** Full size of each app: APKs, private data, and resources in Android/data, obb and media. Cache is left out. */
class Sizes {
    static final Map<String, Long> data = new HashMap<>(), resources = new HashMap<>();

    static volatile boolean ready, failed;

    static synchronized void load(String only) throws Exception {
        String name = only == null ? "*" : only;
        String m = "/data/media/0/Android/";
        String out = Core.su("du -sk /data/data/" + name + " /data/user_de/0/" + name + " " + m + "data/" + name + " " + m + "obb/" + name
                + " " + m + "media/" + name + " /data/data/" + name + "/cache /data/data/" + name + "/code_cache "
                + m + "data/" + name + "/cache 2>/dev/null; true");
        Map<String, Long> d = new HashMap<>(), r = new HashMap<>();
        for (String line : out.split("\n")) {
            String[] x = line.split("\\s+", 2);
            if (x.length < 2 || !x[0].matches("[0-9]+") || !x[1].startsWith("/")) continue;
            boolean cache = x[1].endsWith("/cache") || x[1].endsWith("/code_cache");
            String[] path = x[1].split("/");
            String pkg = path[path.length - (cache ? 2 : 1)];
            Map<String, Long> to = x[1].startsWith(m) ? r : d;
            long bytes = Long.parseLong(x[0]) * 1024;
            Long had = to.get(pkg);
            to.put(pkg, (had == null ? 0 : had) + (cache ? -bytes : bytes));
        }
        synchronized (data) {
            if (only == null) { data.clear(); resources.clear(); }
            else { data.remove(only); resources.remove(only); }
            data.putAll(d);
            resources.putAll(r);
        }
        if (only == null) { ready = !d.isEmpty(); failed = d.isEmpty(); }
    }

    static long get(Map<String, Long> from, String pkg) {
        synchronized (data) {
            Long n = from.get(pkg);
            return n == null ? 0 : Math.max(0, n);
        }
    }

    static long apk(ApplicationInfo a) {
        long n = new File(a.sourceDir).length();
        if (a.splitSourceDirs != null) for (String f : a.splitSourceDirs) n += new File(f).length();
        return n;
    }

    static String line(ApplicationInfo a) {
        long apk = apk(a), rest = get(data, a.packageName) + get(resources, a.packageName);
        boolean known;
        synchronized (data) { known = ready || data.containsKey(a.packageName); }
        if (!known) return "APK " + Core.size(apk) + (failed ? "  \u2022 data size could not be read" : "  \u2022 calculating data...");
        return "Size " + Core.size(apk + rest) + "  (APK " + Core.size(apk) + " + data " + Core.size(rest) + ")";
    }
}
JAVAEOF
cat > "$J/SetupActivity.java" <<'JAVAEOF'
package __PKG__;

import android.app.*;
import android.app.PendingIntent;
import android.content.*;
import android.content.pm.*;
import android.database.Cursor;
import android.net.Uri;
import android.os.*;
import android.provider.*;
import android.widget.*;
import java.io.*;
import java.util.*;

/** Setup check: what works with and without root, plus the no-root backup tools. */
public class SetupActivity extends Activity {
    LinearLayout box;
    TextView status;

    @Override protected void onCreate(Bundle state) {
        super.onCreate(state);
        Core.init(this);
        box = Core.column(this);
        int p = Core.dp(this, 20);
        box.setPadding(p, p, p, p);
        ScrollView scroll = new ScrollView(this);
        scroll.addView(box);
        Core.insets(scroll);
        setContentView(scroll);
        line("Setup check", 22);
        status = line("Checking root...", 20);
        button("Change method", () -> Method.choose(this));
        line("WITH ROOT: apps + data, messages, contacts, call logs, Wi-Fi, full restore.\n\n"
                + "WITHOUT ROOT: app APKs, contacts, call logs (backup + restore), messages (backup only). App data and Wi-Fi need root.", 14);
        button("Back up apps (APK)", this::chooseApps);
        button("Restore an app (select its APK files)", () -> pick("application/vnd.android.package-archive", 1));
        button("Back up contacts", this::contacts);
        button("Restore contacts (select .vcf)", () -> pick("text/x-vcard", 2));
        button("Back up messages (SMS)", () -> table("android.permission.READ_SMS", Telephony.Sms.CONTENT_URI, "messages.json",
                new String[]{"address", "body", "date", "type", "read"}));
        button("Back up call logs", () -> table("android.permission.READ_CALL_LOG", CallLog.Calls.CONTENT_URI, "call_logs.json",
                new String[]{"number", "name", "date", "duration", "type"}));
        button("Restore call logs (select call_logs.json)", () -> {
            if (checkSelfPermission("android.permission.WRITE_CALL_LOG") != PackageManager.PERMISSION_GRANTED)
                requestPermissions(new String[]{"android.permission.WRITE_CALL_LOG", "android.permission.READ_CALL_LOG"}, 2);
            else pick("*/*", 3);
        });
        new Thread(() -> {
            boolean root = Core.detectRoot();
            Core.rootGranted = root;
            final String t = Core.noRoot ? "● Running WITHOUT ROOT" : root ? "● Running WITH ROOT" : "✗ Please allow root access in your root manager.";
            runOnUiThread(() -> status.setText(t));
        }).start();
    }

    TextView line(String s, int size) {
        TextView t = Core.text(this, s, size, Core.TEXT);
        t.setPadding(0, Core.dp(this, 10), 0, 0);
        box.addView(t);
        return t;
    }

    void button(String label, Runnable r) {
        TextView t = Core.pill(this, label, Core.CHIP, Core.TEXT);
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(-1, -2);
        lp.topMargin = Core.dp(this, 12);
        box.addView(t, lp);
        t.setOnClickListener(v -> r.run());
    }

    void toast(String s) { runOnUiThread(() -> Toast.makeText(this, s, Toast.LENGTH_LONG).show()); }

    /** a new file under Download; stays after the app is uninstalled */
    OutputStream create(String folder, String name, String mime) throws Exception {
        ContentValues v = new ContentValues();
        v.put(MediaStore.MediaColumns.DISPLAY_NAME, name);
        v.put(MediaStore.MediaColumns.MIME_TYPE, mime);
        v.put(MediaStore.MediaColumns.RELATIVE_PATH, "Download/" + folder);
        Uri u = getContentResolver().insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, v);
        if (u == null) throw new IOException("cannot create " + name);
        return getContentResolver().openOutputStream(u);
    }

    void chooseApps() {
        final PackageManager pm = getPackageManager();
        final List<ApplicationInfo> apps = new ArrayList<>();
        for (ApplicationInfo a : pm.getInstalledApplications(0))
            if ((a.flags & ApplicationInfo.FLAG_SYSTEM) == 0) apps.add(a);
        String[] names = new String[apps.size()];
        for (int i = 0; i < names.length; i++) names[i] = apps.get(i).loadLabel(pm) + "\n" + apps.get(i).packageName;
        final boolean[] on = new boolean[names.length];
        Core.dialog(this).setTitle("Choose apps").setMultiChoiceItems(names, on, (d, i, c) -> on[i] = c)
                .setPositiveButton("Back up", (d, w) -> {
                    toast("Saving...");
                    new Thread(() -> {
                        int ok = 0, total = 0;
                        String stamp = String.valueOf(System.currentTimeMillis());
                        for (int i = 0; i < on.length; i++) {
                            if (!on[i]) continue;
                            total++;
                            ApplicationInfo a = apps.get(i);
                            try {
                                List<String> files = new ArrayList<>();
                                files.add(a.sourceDir);
                                if (a.splitSourceDirs != null) files.addAll(Arrays.asList(a.splitSourceDirs));
                                for (String f : files)
                                    try (InputStream in = new FileInputStream(f); OutputStream out = create(
                                            "My Backup APKs/" + a.packageName + "/" + stamp, new File(f).getName(),
                                            "application/vnd.android.package-archive")) { MainActivity.copy(in, out); }
                                ok++;
                            } catch (Exception ignored) { }
                        }
                        toast(ok + " of " + total + " apps saved in Download/My Backup APKs");
                    }).start();
                }).setNegativeButton("Cancel", null).show();
    }

    void contacts() {
        if (checkSelfPermission("android.permission.READ_CONTACTS") != PackageManager.PERMISSION_GRANTED) {
            requestPermissions(new String[]{"android.permission.READ_CONTACTS"}, 1);
            return;
        }
        new Thread(() -> {
            String name = "contacts.vcf";
            int n = 0;
            try (Cursor c = getContentResolver().query(ContactsContract.Contacts.CONTENT_URI,
                    new String[]{ContactsContract.Contacts.LOOKUP_KEY}, null, null, null);
                 OutputStream out = create(folder(), name, "text/x-vcard")) {
                while (c != null && c.moveToNext()) {
                    Uri u = Uri.withAppendedPath(ContactsContract.Contacts.CONTENT_VCARD_URI, c.getString(0));
                    try (InputStream in = getContentResolver().openInputStream(u)) { MainActivity.copy(in, out); n++; }
                }
                toast(n + " contacts saved: " + name);
            } catch (Exception e) { toast("Contacts failed: " + e.getMessage()); }
        }).start();
    }

    /** same folder and file format as root backups, so root mode can restore them too */
    static String folder() {
        return "MyBackup/" + new java.text.SimpleDateFormat("yyyy-MM-dd_HH-mm-ss", Locale.US).format(new Date()) + "_noroot";
    }

    void table(String permission, Uri uri, String name, String[] cols) {
        if (checkSelfPermission(permission) != PackageManager.PERMISSION_GRANTED) {
            requestPermissions(new String[]{permission}, 2);
            return;
        }
        new Thread(() -> {
            try (Cursor c = getContentResolver().query(uri, cols, null, null, null)) {
                org.json.JSONArray list = new org.json.JSONArray();
                while (c != null && c.moveToNext()) {
                    org.json.JSONObject o = new org.json.JSONObject();
                    for (int i = 0; i < cols.length; i++) if (c.getString(i) != null) o.put(cols[i], c.getString(i));
                    list.put(o);
                }
                try (OutputStream out = create(folder(), name, "application/json")) { out.write(list.toString().getBytes("UTF-8")); }
                toast(list.length() + " saved: " + name);
            } catch (Exception e) { toast("Backup failed: " + e.getMessage()); }
        }).start();
    }

    void restoreCalls(Uri file) {
        try (InputStream in = getContentResolver().openInputStream(file)) {
            ByteArrayOutputStream b = new ByteArrayOutputStream();
            MainActivity.copy(in, b);
            org.json.JSONArray list = new org.json.JSONArray(b.toString("UTF-8"));
            int added = 0;
            for (int n = 0; n < list.length(); n++) {
                org.json.JSONObject o = list.getJSONObject(n);
                try (Cursor x = getContentResolver().query(CallLog.Calls.CONTENT_URI, new String[]{"_id"}, "number=? AND date=?",
                        new String[]{o.optString("number"), o.optString("date")}, null)) {
                    if (x == null || x.moveToFirst()) continue;
                }
                ContentValues v = new ContentValues();
                for (String k : new String[]{"number", "name", "date", "duration", "type"}) if (o.has(k)) v.put(k, o.getString(k));
                getContentResolver().insert(CallLog.Calls.CONTENT_URI, v);
                added++;
            }
            toast(added + " call logs restored");
        } catch (Exception e) { toast("Restore failed: " + e.getMessage()); }
    }

    @Override public void onRequestPermissionsResult(int code, String[] p, int[] r) {
        if (r.length == 0) return;
        if (r[0] != PackageManager.PERMISSION_GRANTED) toast("Permission denied. Allow it in phone Settings > Apps > My Backup.");
        else if (code == 1) contacts();
        else toast("Permission allowed. Tap the button again.");
    }

    void pick(String type, int code) {
        startActivityForResult(new Intent(Intent.ACTION_OPEN_DOCUMENT).addCategory(Intent.CATEGORY_OPENABLE)
                .setType(type).putExtra(Intent.EXTRA_ALLOW_MULTIPLE, code == 1), code);
    }

    @Override protected void onActivityResult(int code, int result, Intent data) {
        if (result != RESULT_OK || data == null) return;
        if (code == 3) { new Thread(() -> restoreCalls(data.getData())).start(); return; }
        if (code == 2) {
            try {
                startActivity(new Intent(Intent.ACTION_VIEW).setDataAndType(data.getData(), "text/x-vcard")
                        .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION));
            } catch (Exception e) { toast("No app can import this file"); }
            return;
        }
        final List<Uri> uris = new ArrayList<>();
        if (data.getClipData() != null)
            for (int i = 0; i < data.getClipData().getItemCount(); i++) uris.add(data.getClipData().getItemAt(i).getUri());
        else uris.add(data.getData());
        new Thread(() -> install(uris)).start();
    }

    /** all selected files must belong to one app (base.apk and its splits) */
    void install(List<Uri> uris) {
        try {
            PackageInstaller installer = getPackageManager().getPackageInstaller();
            int id = installer.createSession(new PackageInstaller.SessionParams(PackageInstaller.SessionParams.MODE_FULL_INSTALL));
            try (PackageInstaller.Session s = installer.openSession(id)) {
                for (int i = 0; i < uris.size(); i++)
                    try (InputStream in = getContentResolver().openInputStream(uris.get(i));
                         OutputStream out = s.openWrite("part" + i + ".apk", 0, -1)) {
                        MainActivity.copy(in, out);
                        s.fsync(out);
                    }
                int flags = PendingIntent.FLAG_UPDATE_CURRENT | (Build.VERSION.SDK_INT >= 31 ? 33554432 : 0);   // mutable
                s.commit(PendingIntent.getActivity(this, id, new Intent(this, SetupActivity.class), flags).getIntentSender());
            }
        } catch (Exception e) { toast("Install failed: " + e.getMessage()); }
    }

    @Override protected void onNewIntent(Intent i) {
        super.onNewIntent(i);
        int st = i.getIntExtra(PackageInstaller.EXTRA_STATUS, -999);
        if (st == PackageInstaller.STATUS_PENDING_USER_ACTION) startActivity((Intent) i.getParcelableExtra(Intent.EXTRA_INTENT));
        else if (st == PackageInstaller.STATUS_SUCCESS) toast("App installed");
        else if (st != -999) toast("Install failed: " + i.getStringExtra(PackageInstaller.EXTRA_STATUS_MESSAGE));
    }
}
JAVAEOF
cat > "$J/Method.java" <<'JAVAEOF'
package __PKG__;
import android.app.*;
import android.content.*;

/** Root method selector; the app restarts after a method change. */
class Method {
    static void choose(final Activity a) {
        if (Task.active) { Core.message(a, "Please wait", "A backup or restore is running."); return; }
        final SharedPreferences p = a.getSharedPreferences("mybackup", 0);
        final String current = p.getString("method", "auto");
        int selected = "root".equals(current) ? 1 : "noroot".equals(current) ? 2 : 0;
        Core.dialog(a).setTitle("Setup Check · Select method")
                .setSingleChoiceItems(new String[]{"Auto Detect", "With Root", "Without Root"}, selected, (d, i) -> {
                    d.dismiss();
                    final String method = i == 1 ? "root" : i == 2 ? "noroot" : "auto";
                    new AlertDialog.Builder(a, Core.dialogTheme())
                            .setTitle("Apply new method")
                            .setMessage("My Backup needs to restart to apply this access method. Your existing backups will not be deleted.")
                            .setNegativeButton("Cancel", null)
                            .setPositiveButton("Restart", (x, w) -> {
                                p.edit().putString("method", method).commit();
                                Intent intent = new Intent(a, MainActivity.class).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_CLEAR_TASK);
                                a.startActivity(intent);
                            }).show();
                }).show();
    }
}
JAVAEOF
cat > "$J/Lock.java" <<'JAVAEOF'
package __PKG__;
import android.app.*;
import android.content.*;
import android.os.Bundle;

/** app lock. mode 0: every time the app is left; mode 1: only after a fresh open */
class Lock implements Application.ActivityLifecycleCallbacks {
    static boolean need = true, showing = false;
    private static boolean registered = false;
    private int visible = 0;

    static void watch(Activity a, boolean fresh) {
        if (fresh) need = true;
        if (!registered) { registered = true; a.getApplication().registerActivityLifecycleCallbacks(new Lock()); }
    }

    public void onActivityStarted(Activity a) { visible++; }
    public void onActivityResumed(Activity a) {
        SharedPreferences p = a.getSharedPreferences("mybackup", 0);
        if (need && !showing && !(a instanceof LockActivity) && p.getBoolean("lock", false)) {
            showing = true;
            a.startActivity(new Intent(a, LockActivity.class));
        }
    }
    public void onActivityStopped(Activity a) {
        if (visible > 0) visible--;
        if (visible == 0 && !showing && !a.isChangingConfigurations()
                && a.getSharedPreferences("mybackup", 0).getInt("lock_mode", 0) == 0) need = true;
    }
    public void onActivityCreated(Activity a, Bundle b) { }
    public void onActivityPaused(Activity a) { }
    public void onActivitySaveInstanceState(Activity a, Bundle b) { }
    public void onActivityDestroyed(Activity a) { }
}
JAVAEOF
cat > "$J/LockActivity.java" <<'JAVAEOF'
package __PKG__;
import android.app.*;
import android.content.Intent;
import android.os.Bundle;

public class LockActivity extends Activity {
    @Override protected void onCreate(Bundle state) {
        super.onCreate(state);
        getWindow().setBackgroundDrawable(new android.graphics.drawable.ColorDrawable(0xFF000000));
        if (state != null) return;
        Intent ask = ((KeyguardManager) getSystemService(KEYGUARD_SERVICE)).createConfirmDeviceCredentialIntent("My Backup", "Unlock to continue");
        if (ask == null) done(); else startActivityForResult(ask, 9);
    }
    private void done() { Lock.need = false; Lock.showing = false; finish(); }
    @Override protected void onActivityResult(int code, int result, Intent data) {
        if (result == RESULT_OK) done();
        else { Lock.showing = false; finishAffinity(); }
    }
    @Override public void onBackPressed() { Lock.showing = false; finishAffinity(); }
}
JAVAEOF
sed -i "s/__PKG__/$PKG/" "$J"/*.java

export ANDROID_HOME="$SDK_DIR" ANDROID_SDK_ROOT="$SDK_DIR"
export JAVA_HOME="$PREFIX/lib/jvm/java-21-openjdk"

# ---------- release key: made once, reused for every update ----------
KEY="$HOME/.mybackup-keys/mybackup-release.p12"
KEYCOPY="$HOME/.mybackup-keys/mybackup-release-backup.p12"
LEGACY_KEYCOPY="/sdcard/Download/My_Backup_KEY/mybackup-release.p12"
KEYTOOL="$JAVA_HOME/bin/keytool"
mkdir -p "$(dirname "$KEY")" "$(dirname "$KEYCOPY")"
chmod 700 "$(dirname "$KEY")"
# Termux was reset: bring the key back from the saved copy
if [ ! -f "$KEY" ] && [ -f "$KEYCOPY" ]; then cp "$KEYCOPY" "$KEY"; echo "[INFO] Release key recovered from private backup copy"; fi
if [ ! -f "$KEY" ] && [ -f "$LEGACY_KEYCOPY" ]; then cp "$LEGACY_KEYCOPY" "$KEY"; echo "[INFO] Legacy release key recovered; it will be moved into private Termux storage."; fi
# The signing password is kept in a private file, never in this script.
# First run imports it from your previous script, or asks for it (hidden).
read_old_line() { sed -nE "s/^export $1=\"([A-Za-z0-9._@%+=:,\/-]+)\"[[:space:]]*\$/\1/p" "$2" | head -n1; }
if [ ! -f "$SECRETS" ]; then
  pw=""; oldpw=""
  for legacy in "${MB_LEGACY_SCRIPT:-}" "$HOME/.mybackup-keys/My_Backup_Build.old.sh"; do
    [ -n "$legacy" ] && [ -f "$legacy" ] || continue
    pw="$(read_old_line MB_PW "$legacy")"; oldpw="$(read_old_line MB_OLD_PW "$legacy")"
    if [ -n "$pw" ]; then echo "[INFO] Importing the existing signing password from your old script."; break; fi
  done
  if [ -z "$pw" ]; then
    [ -t 0 ] || die "No $SECRETS and no old script to import from"
    read -rsp "Enter your EXISTING release key password (hidden, stays on this phone): " pw; echo
    [ -n "$pw" ] || die "No password entered"
  fi
  # Save only after it is proven to open the existing key
  if [ -f "$KEY" ]; then
    MB_TRY="$pw" "$KEYTOOL" -list -keystore "$KEY" -storepass:env MB_TRY -alias mybackup >/dev/null 2>&1 \
      || { [ -n "$oldpw" ] && MB_TRY="$oldpw" "$KEYTOOL" -list -keystore "$KEY" -storepass:env MB_TRY -alias mybackup >/dev/null 2>&1; } \
      || die "That password does not open the release key. Nothing was changed."
  fi
  ( umask 077; { printf 'MB_PW=%q\n' "$pw"; printf 'MB_OLD_PW=%q\n' "$oldpw"; } > "$SECRETS" )
  unset pw oldpw
  echo "[INFO] Signing password saved privately: $SECRETS  (keep an offline copy)"
fi
chmod 600 "$SECRETS"
MB_OLD_PW=""
. "$SECRETS"
[ -n "${MB_PW:-}" ] || die "MB_PW is missing in $SECRETS"
export MB_PW MB_OLD_PW
if [ -f "$KEY" ]; then
  if ! "$KEYTOOL" -list -keystore "$KEY" -storepass:env MB_PW -alias mybackup >/dev/null 2>&1; then
    if [ -n "$MB_OLD_PW" ] && "$KEYTOOL" -list -keystore "$KEY" -storepass:env MB_OLD_PW -alias mybackup >/dev/null 2>&1; then
      echo "[INFO] Securing the existing release keystore with the private script password..."
      "$KEYTOOL" -storepasswd -keystore "$KEY" -storepass:env MB_OLD_PW -new:env MB_PW >/dev/null 2>&1 || die "Could not update keystore password; original key has been left in place."
    else
      die "The existing release key password is neither the previous script password nor this script password. Original key preserved; do not delete it."
    fi
  fi
  "$KEYTOOL" -list -keystore "$KEY" -storepass:env MB_PW -alias mybackup >/dev/null 2>&1 || die "Release key verification failed after password protection."
else
  [ ! -f "$HOME/.mybackup-keys/mybackup-release.sha256" ] || die "Release key is missing but a trusted fingerprint exists. Restore the original .p12; a new key will not be created."
  echo "[WARN] No release key found. If this app has ever been released, STOP and restore its original key first."
  read -rp "Type NEW to create the first release key: " answer
  [ "$answer" = "NEW" ] || die "No key created"
  "$KEYTOOL" -genkeypair -keystore "$KEY" -storetype PKCS12 -alias mybackup -keyalg RSA -keysize 4096 -validity 10000 -dname "CN=My Backup" -storepass:env MB_PW || die "Could not create the key"
fi
unset MB_OLD_PW
chmod 600 "$KEY"
cp -f "$KEY" "$KEYCOPY"
chmod 600 "$KEYCOPY" 2>/dev/null || true
export MB_KS="$KEY"
echo "[INFO] Private signing key retained at $KEY; private backup copy at $KEYCOPY. Keep both private."

cd "$NEW"
echo "android { lint { checkReleaseBuilds = false } }" >> "$G"
"$GRADLE" --no-daemon -Pandroid.aapt2FromMavenOverride="$AAPT2" clean assembleRelease
export -n MB_PW MB_OLD_PW   # later programs no longer see the password

APK="$NEW/app/build/outputs/apk/release/app-release.apk"
[ -f "$APK" ] || die "Release APK not found"
[ -s "$APK" ] || die "Release APK is empty"
APKSIGNER=""
for candidate in "$SDK_DIR"/build-tools/*/apksigner; do [ -x "$candidate" ] && APKSIGNER="$candidate"; done
[ -n "$APKSIGNER" ] || die "Android build-tools apksigner missing; install Android SDK build-tools"
VERIFY="$("$APKSIGNER" verify --verbose --print-certs "$APK" 2>&1)" || die "APK signature verification failed: $VERIFY"
FINGERPRINT="$(printf '%s\n' "$VERIFY" | sed -nE 's/.*Signer #1 certificate SHA-256 digest: ([0-9a-fA-F:]+).*/\1/p' | head -n1 | tr '[:upper:]' '[:lower:]')"
[ -n "$FINGERPRINT" ] || die "Could not read APK signing certificate fingerprint"
PIN="$HOME/.mybackup-keys/mybackup-release.sha256"
PIN_EXISTED=NO
if [ -f "$PIN" ]; then
  PIN_EXISTED=YES
  EXPECTED="$(tr -d '[:space:]' < "$PIN" | tr '[:upper:]' '[:lower:]')"
  [ "$FINGERPRINT" = "$EXPECTED" ] || die "Signing certificate changed. Refusing to publish this update. Keep the original key."
else
  printf '%s\n' "$FINGERPRINT" > "$PIN"
  chmod 600 "$PIN"
  echo "[INFO] First verified certificate fingerprint saved privately. Keep your original signing key safe."
fi
cp -f "$APK" "$DEST"
echo "[OK] Release APK signature verified: $FINGERPRINT"
echo "[OK] APK: $DEST"
# ---------- automatic install / update ----------
# pm cannot reliably read /sdcard, so the APK is streamed to it
install_apk() {
  local size; size="$(stat -c %s "$APK")"
  if command -v su >/dev/null 2>&1; then
    echo "[INFO] Installing with root..."
    su -c "pm install -r -d -S $size" < "$APK" && return 0
  fi
  if command -v rish >/dev/null 2>&1; then
    echo "[INFO] Installing with Shizuku..."
    rish -c "pm install -r -d -S $size" < "$APK" && return 0
  fi
  return 1
}

if install_apk; then
  echo "[OK] Updated automatically. APK copy: $DEST"
else
  echo "[WARN] Automatic install failed (see the message above)."
  echo "[WARN] If it says signatures do not match: uninstall the old testing version once, then install."
  echo "[WARN] Allow root for Termux in your root manager, then run again."
  termux-open "$DEST" || echo "[INFO] Install manually: $DEST"
fi

# ---------- FINAL release upload (only if YES was chosen for this run) ----------
if [ "$RELEASE" = YES ]; then
  echo
  echo "[INFO] Checking the release before upload..."
  APK_PKG="$("$AAPT2" dump packagename "$APK")" || die "Could not read the APK package name. Drive unchanged."
  [ "$APK_PKG" = "$EXPECTED_PKG" ] || die "Package is '$APK_PKG', expected '$EXPECTED_PKG'. Drive unchanged."
  [ "$PIN_EXISTED" = YES ] || die "The trusted fingerprint was only created in this run. Check it, then run again. Drive unchanged."
  echo "[OK] Package and signing certificate match."
  if publish_release; then
    echo
    echo "[OK] FINAL release saved to Google Drive: $DRIVE_DIR/FINAL/"
    echo "     $FINAL_APK_NAME"
    echo "     $FINAL_SCRIPT_NAME"
  else
    echo "[ERROR] APK was built at $DEST, but the Drive backup FAILED."
    exit 2
  fi
else
  echo "[OK] Testing build finished. Google Drive was not modified."
fi
