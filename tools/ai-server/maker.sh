#!/bin/bash
# ClipVerse: AUTOMATIC maker for the free ARM AI server. Run on the existing Oracle server (Termius):
#   curl -fsSL https://raw.githubusercontent.com/shehzadsumro11112-source/ClipVerse-/main/tools/ai-server/maker.sh | bash
# 1st run: installs the Oracle tool and shows 2 texts to add in the Oracle website (permission for THIS server only).
# 2nd run (after adding them): every 5 minutes it tries to make "clipverse-ai" until Oracle has free space, then stops itself.
#   Status any time:  cat ~/cv-maker/RESULT.txt ; tail ~/cv-maker/maker.log
RAW="${CV_RAW:-https://raw.githubusercontent.com/shehzadsumro11112-source/ClipVerse-/main/tools/ai-server}"
DIR="$HOME/cv-maker"
mkdir -p "$DIR" && cd "$DIR" || exit 1
echo "== ClipVerse automatic ARM server maker =="

MD=$(curl -fsS -H "Authorization: Bearer Oracle" http://169.254.169.254/opc/v2/instance/) || { echo "Run this on your Oracle server."; exit 1; }
ME=$(echo "$MD" | python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])')
COMP=$(echo "$MD" | python3 -c 'import json,sys; print(json.load(sys.stdin)["compartmentId"])')
REGION=$(echo "$MD" | python3 -c 'import json,sys; print(json.load(sys.stdin)["canonicalRegionName"])')

# ---- the Oracle command line tool (once)
command -v jq >/dev/null || sudo dnf -y install jq >/dev/null 2>&1 || sudo yum -y install jq >/dev/null 2>&1
if [ ! -x "$DIR/venv/bin/oci" ]; then
  echo "[1/3] installing the Oracle tool (2-5 minutes)..."
  PY=""
  for v in python3.12 python3.11 python3.10 python3.9 python3.8; do command -v $v >/dev/null && { PY=$(command -v $v); break; }; done
  [ -n "$PY" ] || { sudo dnf -y install python39 >/dev/null 2>&1 || sudo dnf -y install python3.11 >/dev/null 2>&1; PY=$(command -v python3.11 || command -v python3.9 || true); }
  [ -n "$PY" ] || { echo "Python 3.8+ could not be installed."; exit 1; }
  "$PY" -m venv venv && venv/bin/pip install -q --upgrade pip >/dev/null 2>&1 && venv/bin/pip install -q oci-cli 2>&1 | tail -2
  [ -x venv/bin/oci ] || { echo "Oracle tool install failed."; exit 1; }
fi
command -v jq >/dev/null || { echo "jq missing."; exit 1; }
echo "[1/3] Oracle tool ready"
curl -fsSL "$RAW/oracle-create.sh" -o oracle-create.sh || { echo "Download failed."; exit 1; }

cat > env.sh <<ENV
export PATH="$DIR/venv/bin:\$PATH" OCI_CLI_AUTH=instance_principal OCI_CLI_REGION=$REGION OCI_TENANCY=$COMP
export CV_OLD=$ME CV_OLD_COMP=$COMP CV_RAW=$RAW CV_DOMAIN=\${CV_DOMAIN:-clipverse-ai.duckdns.org} SUPPRESS_LABEL_WARNING=True
ENV
. ./env.sh

# ---- permission check
if ! oci compute instance get --instance-id "$ME" >/dev/null 2>&1; then
  echo ""
  echo "[2/3] Oracle permission is needed ONE time. In the Oracle website:"
  echo ""
  echo " A) Menu > Identity & Security > Domains > Default > Dynamic groups > Create dynamic group"
  echo "    Name:  clipverse-maker"
  echo "    Rule (copy this line):"
  echo ""
  echo "instance.id = '$ME'"
  echo ""
  echo " B) Menu > Identity & Security > Policies > (compartment: root) > Create Policy"
  echo "    Name: clipverse-maker   Description: clipverse   > Show manual editor > paste these 3 lines:"
  echo ""
  echo "Allow dynamic-group clipverse-maker to manage instance-family in tenancy"
  echo "Allow dynamic-group clipverse-maker to use virtual-network-family in tenancy"
  echo "Allow dynamic-group clipverse-maker to read all-resources in tenancy"
  echo ""
  echo " Then wait 2 minutes and run THIS SAME command again."
  exit 0
fi
echo "[2/3] permission OK"

# ---- the job: try every 5 minutes, stop when the server is made
cat > run.sh <<'RUN'
#!/bin/bash
cd "$(dirname "$0")" || exit 0
exec 9>lock; flock -n 9 || exit 0
[ -f RESULT.txt ] && grep -q "IP" RESULT.txt && { crontab -l 2>/dev/null | grep -v cv-maker/run.sh | crontab -; exit 0; }
. ./env.sh
OUT=$(CV_TRIES=1 bash oracle-create.sh 2>&1); CODE=$?
echo "$OUT" | grep -E "^\s+[0-9]{2}:[0-9]{2} |DONE|Already|IP|permission|limit" | tail -6 | sed "s/^/$(date '+%m-%d %H:%M') /" >> maker.log
[ "$(stat -c %s maker.log)" -gt 300000 ] && tail -200 maker.log > maker.tmp && mv maker.tmp maker.log
if echo "$OUT" | grep -qE "NEW SERVER IP|Already there"; then
  IP=$(echo "$OUT" | grep -oE "([0-9]{1,3}\.){3}[0-9]{1,3}" | tail -1)
  printf "clipverse-ai is MADE.\nNEW SERVER IP: %s\nNow put this IP in duckdns.org for clipverse-ai. The AI tools install themselves (15-25 min).\n" "$IP" > RESULT.txt
  crontab -l 2>/dev/null | grep -v cv-maker/run.sh | crontab -
elif [ $CODE -eq 3 ] || [ $CODE -eq 4 ]; then
  echo "$OUT" | tail -3 > RESULT.txt
  crontab -l 2>/dev/null | grep -v cv-maker/run.sh | crontab -
else
  echo "Still trying (Oracle has no free ARM space yet). Last try: $(date '+%d %b %H:%M')" > RESULT.txt
fi
RUN
chmod +x run.sh
rm -f RESULT.txt
{ crontab -l 2>/dev/null | grep -v 'cv-maker/run.sh' || true; echo "*/5 * * * * $DIR/run.sh"; } | crontab -
echo "[3/3] automatic tries started (every 5 minutes). First try now..."
./run.sh
echo ""
cat RESULT.txt
echo ""
echo "Check any time with:  cat ~/cv-maker/RESULT.txt"
