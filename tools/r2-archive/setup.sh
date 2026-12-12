#!/bin/bash
# ClipVerse: R2 -> Oracle auto-archive setup. Run on the Oracle server:
#   curl -fsSL https://raw.githubusercontent.com/shehzadsumro11112-source/ClipVerse-/main/tools/r2-archive/setup.sh | bash
# It asks for the R2 keys + Firebase service account once (stored only on this server, in ~/r2-archive/.env),
# then adds an hourly job: when R2 is over 9 GB the oldest videos move to this server.
set -e
RAW="https://raw.githubusercontent.com/shehzadsumro11112-source/ClipVerse-/main/tools/r2-archive"
DIR="$HOME/r2-archive"
exec 3</dev/tty   # answers come from the keyboard even when this script is piped from curl
ask() { local v; printf "%s" "$1" >&2; read -r v <&3; echo "$v"; }
# ask again until the answer looks right: askv "question" "regex" "hint"
askv() { local v; while true; do printf "%s" "$1" >&2; if [ "$4" = hide ]; then read -rs v <&3; echo >&2; else read -r v <&3; fi
  v=$(printf "%s" "$v" | tr -d '\r' | sed 's/^[[:space:]"]*//; s/[[:space:]"]*$//')
  if [ "$(printf "%s" "$v" | tr A-Z a-z)" != enter ] && printf "%s" "$v" | grep -Eq "$2"; then echo "$v"; return; fi; echo "  That does not look right ($3). Paste it again." >&2; done; }
asks() { local v; printf "%s" "$1" >&2; read -rs v <&3; echo >&2; echo "$v"; }

echo "== ClipVerse R2 -> Oracle archive setup =="
NODE=$(command -v node || true)
if [ -z "$NODE" ]; then echo "Node.js not found. Install it first."; exit 1; fi
MAJOR=$("$NODE" -p 'process.versions.node.split(".")[0]')
if [ "$MAJOR" -lt 18 ]; then echo "Node $MAJOR is too old (need 18+)."; exit 1; fi

mkdir -p "$DIR"; cd "$DIR"
curl -fsSL "$RAW/archive.js" -o archive.js
echo "[1/4] script downloaded to $DIR"

if [ -f .env ] && grep -q R2_SECRET_ACCESS_KEY .env && [ -f service-account.json ]; then
  echo "[2/4] keys already saved (to change them: rm ~/r2-archive/.env and run again)"
else
  # where the server keeps its videos: the folder of the RUNNING server.js first, else the folder with the most videos
  FOUND=""
  for PID in $(pgrep -f "server.js" 2>/dev/null); do
    CWD=$(readlink "/proc/$PID/cwd" 2>/dev/null || sudo readlink "/proc/$PID/cwd" 2>/dev/null || true)
    if [ -n "$CWD" ] && [ -d "$CWD/uploads/videos" ]; then FOUND="$CWD/uploads/videos"; echo "Running server found in: $CWD"; break; fi
  done
  if [ -z "$FOUND" ]; then
    BEST=0
    while IFS= read -r D; do
      N=$(ls "$D" 2>/dev/null | grep -ci '\.mp4$' || true)
      echo "  $D  ($N videos)"
      if [ "$N" -ge "$BEST" ]; then BEST=$N; FOUND="$D"; fi
    done < <(find "$HOME" /opt /srv /var/www /home -maxdepth 7 -type d -path "*/uploads/videos" -not -path "*/node_modules/*" 2>/dev/null | sort -u)
  fi
  echo "Videos folder: ${FOUND:-none}"
  VIDEOS_DIR="${VIDEOS_DIR:-$FOUND}"   # no question: the running server's folder is used
  [ -d "$VIDEOS_DIR" ] || { V=$(ask "Videos folder not found. Paste the folder: "); VIDEOS_DIR="$V"; }
  while [ ! -d "$VIDEOS_DIR" ]; do V=$(ask "  Folder not found. Press the Enter KEY for $FOUND or paste a folder: "); VIDEOS_DIR="${V:-$FOUND}"; done
  echo "  Using: $VIDEOS_DIR"
  echo "[2/4] Paste each VALUE from Vercel > Settings > Environment Variables, then press the Enter key:"
  A="${R2_ACCOUNT_ID:-}"; [ -n "$A" ] || A=$(askv "R2_ACCOUNT_ID: " '[0-9a-fA-F]{32}' '32 letters/numbers')
  B="${R2_BUCKET:-}"; [ -n "$B" ] || B=$(askv "R2_BUCKET: " '^[a-z0-9][a-z0-9.-]{2,62}$' 'bucket name, small letters')
  P="${R2_PUBLIC_URL:-}"; [ -n "$P" ] || P=$(askv "R2_PUBLIC_URL: " '^https?://[^ ]+$' 'starts with https://')
  K="${R2_ACCESS_KEY_ID:-}"; [ -n "$K" ] || K=$(askv "R2_ACCESS_KEY_ID: " '[0-9a-fA-F]{32}' '32 letters/numbers')
  S="${R2_SECRET_ACCESS_KEY:-}"; [ -n "$S" ] || S=$(askv "R2_SECRET_ACCESS_KEY (hidden): " '[0-9a-fA-F]{64}' '64 letters/numbers' hide)
  echo "Now paste FIREBASE_SERVICE_ACCOUNT (the whole {...} text), then press Enter on an empty line:"
  : > service-account.json; chmod 600 service-account.json
  while true; do
    : > service-account.json
    while IFS= read -r line <&3; do [ -z "$line" ] && break; printf "%s\n" "$line" >> service-account.json; done
    if grep -q '"private_key"' service-account.json && grep -q '"client_email"' service-account.json; then break; fi
    echo "  That is not the service account text (it must have private_key and client_email). Paste it again, then an empty line:"
  done
  umask 077
  cat > .env <<ENV
R2_ACCOUNT_ID=$A
R2_BUCKET=$B
R2_PUBLIC_URL=$P
R2_ACCESS_KEY_ID=$K
R2_SECRET_ACCESS_KEY=$S
VIDEOS_DIR=$VIDEOS_DIR
ORACLE_URL=https://clipverse.duckdns.org
LIMIT_GB=9
TARGET_GB=7
ENV
  chmod 600 .env
  umask 022
fi

echo "[3/4] testing R2 + Firebase..."
if ! "$NODE" archive.js --check; then echo "TEST FAILED - check the values (rm ~/r2-archive/.env and run again)."; exit 1; fi

# hourly job (as root if the videos folder belongs to root)
VD=$(grep '^VIDEOS_DIR=' .env | cut -d= -f2-)
LINE="17 * * * * cd $DIR && $NODE archive.js >> $DIR/archive.log 2>&1"
if ! command -v crontab >/dev/null 2>&1; then
  (sudo dnf -y install cronie || sudo yum -y install cronie || sudo apt-get -y install cron) >/dev/null 2>&1 || true
  sudo systemctl enable --now crond >/dev/null 2>&1 || sudo systemctl enable --now cron >/dev/null 2>&1 || true
fi
if [ -w "$VD" ]; then
  { crontab -l 2>/dev/null | grep -v 'r2-archive' || true; echo "$LINE"; } | crontab -
  WHO=$(whoami)
else
  { sudo crontab -l 2>/dev/null | grep -v 'r2-archive' || true; echo "$LINE"; } | sudo crontab -
  WHO=root
fi
CHECKCRON=$( [ "$WHO" = root ] && [ "$(whoami)" != root ] && sudo crontab -l || crontab -l ); echo "$CHECKCRON" | grep -q r2-archive || { echo "Could not add the hourly job."; exit 1; }
echo "[4/4] hourly job added (runs as $WHO at minute 17 of every hour)"
echo
echo "DONE. When R2 passes 9 GB, the oldest videos move here until R2 is under 7 GB."
echo "Check any time:   node ~/r2-archive/archive.js --status"
echo "Last runs:        tail ~/r2-archive/archive.log"
