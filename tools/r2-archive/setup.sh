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
  # where the server keeps its videos
  FOUND=$(find "$HOME" /opt /srv /var/www /home -maxdepth 7 -type d -path "*/uploads/videos" -not -path "*/node_modules/*" 2>/dev/null | head -1)
  if [ -z "$FOUND" ]; then FOUND=$(sudo find / -maxdepth 7 -type d -path "*/uploads/videos" -not -path "*/node_modules/*" -not -path "/proc/*" 2>/dev/null | head -1 || true); fi
  echo "Videos folder found: ${FOUND:-none}"
  V=$(ask "Press Enter to use it, or type the right folder: ")
  VIDEOS_DIR="${V:-$FOUND}"
  echo "[2/4] Paste the values from Vercel > Settings > Environment Variables:"
  A=$(ask "R2_ACCOUNT_ID: ")
  B=$(ask "R2_BUCKET: ")
  P=$(ask "R2_PUBLIC_URL: ")
  K=$(ask "R2_ACCESS_KEY_ID: ")
  S=$(asks "R2_SECRET_ACCESS_KEY (hidden): ")
  echo "Now paste FIREBASE_SERVICE_ACCOUNT (the whole {...} text), then press Enter on an empty line:"
  : > service-account.json; chmod 600 service-account.json
  while IFS= read -r line <&3; do [ -z "$line" ] && break; printf "%s\n" "$line" >> service-account.json; done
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
