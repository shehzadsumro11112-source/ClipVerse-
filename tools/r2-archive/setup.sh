#!/bin/bash
# ClipVerse: R2 -> Oracle auto-archive. Run on the Oracle server (no questions, no keys here):
#   curl -fsSL https://raw.githubusercontent.com/shehzadsumro11112-source/ClipVerse-/main/tools/r2-archive/setup.sh | bash
# Needs website V101+ (it has /api/r2-archive). Every hour: when R2 is over 9 GB the oldest videos move here.
RAW="https://raw.githubusercontent.com/shehzadsumro11112-source/ClipVerse-/b405c6ffe0aa1f3d613e92daea4e62cba12c7592/tools/r2-archive"
DIR="$HOME/r2-archive"
echo "== ClipVerse R2 -> Oracle archive setup =="
NODE=$(command -v node || true)
[ -n "$NODE" ] || { echo "Node.js not found."; exit 1; }
[ "$("$NODE" -p 'process.versions.node.split(".")[0]')" -ge 18 ] || { echo "Node 18+ needed."; exit 1; }
mkdir -p "$DIR" && cd "$DIR" || exit 1
rm -f service-account.json   # old version kept keys here; not needed any more
curl -fsSL "$RAW/archive.js" -o archive.js || { echo "Download failed."; exit 1; }
echo "[1/3] script downloaded to $DIR"

VD=""
for PID in $(pgrep -f "server.js" 2>/dev/null); do
  CWD=$(readlink "/proc/$PID/cwd" 2>/dev/null || sudo readlink "/proc/$PID/cwd" 2>/dev/null)
  if [ -n "$CWD" ] && [ -d "$CWD/uploads/videos" ]; then VD="$CWD/uploads/videos"; break; fi
done
[ -n "$VD" ] || VD=$(find "$HOME" -maxdepth 7 -type d -path "*/uploads/videos" -not -path "*/node_modules/*" 2>/dev/null | head -1)
[ -d "$VD" ] || { echo "Videos folder not found (is server.js running?)."; exit 1; }
printf "VIDEOS_DIR=%s\nLIMIT_GB=9\nTARGET_GB=7\n" "$VD" > .env
echo "[2/3] videos folder: $VD"

if ! "$NODE" archive.js --status; then
  echo "TEST FAILED. Is website V101 deployed on Vercel? Send me a screenshot."; exit 1
fi

LINE="17 * * * * cd $DIR && $NODE archive.js >> $DIR/archive.log 2>&1"
if ! command -v crontab >/dev/null 2>&1; then
  (sudo dnf -y install cronie || sudo yum -y install cronie) >/dev/null 2>&1
  sudo systemctl enable --now crond >/dev/null 2>&1
fi
if [ -w "$VD" ]; then
  { crontab -l 2>/dev/null | grep -v 'r2-archive' || true; echo "$LINE"; } | crontab -
  crontab -l 2>/dev/null | grep -q r2-archive || { echo "Could not add the hourly job."; exit 1; }
else
  { sudo crontab -l 2>/dev/null | grep -v 'r2-archive' || true; echo "$LINE"; } | sudo crontab -
  sudo crontab -l 2>/dev/null | grep -q r2-archive || { echo "Could not add the hourly job."; exit 1; }
fi
echo "[3/3] hourly job added"
echo "DONE. When R2 passes 9 GB, the oldest videos move here until R2 is under 7 GB."
