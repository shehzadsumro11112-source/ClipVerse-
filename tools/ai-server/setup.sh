#!/bin/bash
# ClipVerse AI tools on the Oracle server: Stabilize, Smooth slow-mo (ffmpeg) and Voice / Remove vocals (demucs).
# Run on the Oracle server (no questions, no keys):
#   curl -fsSL https://raw.githubusercontent.com/shehzadsumro11112-source/ClipVerse-/main/tools/ai-server/setup.sh | bash
# Safe to run again (it updates). The video server (server.js) is not touched.
RAW="${CV_RAW:-https://raw.githubusercontent.com/shehzadsumro11112-source/ClipVerse-/main/tools/ai-server}"
DIR="$HOME/cv-ai"
echo "== ClipVerse AI tools setup =="
NODE=$(command -v node || true)
[ -n "$NODE" ] || { echo "Node.js not found."; exit 1; }
[ "$("$NODE" -p 'process.versions.node.split(".")[0]')" -ge 18 ] || { echo "Node 18+ needed."; exit 1; }
mkdir -p "$DIR/bin" && cd "$DIR" || exit 1
curl -fsSL "$RAW/server.js" -o server.js.new && mv server.js.new server.js || { echo "Download failed."; exit 1; }
echo "[1/6] AI server downloaded to $DIR"

# ---- ffmpeg with vidstab + minterpolate (a ready static build when the server's own ffmpeg lacks them)
ok_ff() { "$1" -hide_banner -filters 2>/dev/null | grep -q vidstabdetect && "$1" -hide_banner -filters 2>/dev/null | grep -q minterpolate; }
if [ -x "$DIR/bin/ffmpeg" ] && ok_ff "$DIR/bin/ffmpeg"; then :
elif command -v ffmpeg >/dev/null && ok_ff ffmpeg && command -v ffprobe >/dev/null; then ln -sf "$(command -v ffmpeg)" bin/ffmpeg; ln -sf "$(command -v ffprobe)" bin/ffprobe
else
  case "$(uname -m)" in aarch64|arm64) A=arm64;; *) A=amd64;; esac
  echo "      downloading ffmpeg ($A)..."
  curl -fsSL "https://johnvansickle.com/ffmpeg/releases/ffmpeg-release-$A-static.tar.xz" -o /tmp/ff.tar.xz || { echo "ffmpeg download failed."; exit 1; }
  rm -rf /tmp/ffx && mkdir -p /tmp/ffx && tar -xJf /tmp/ff.tar.xz -C /tmp/ffx --strip-components=1 || { echo "ffmpeg unpack failed (xz missing?)."; sudo dnf -y install xz >/dev/null 2>&1; tar -xJf /tmp/ff.tar.xz -C /tmp/ffx --strip-components=1 || exit 1; }
  cp /tmp/ffx/ffmpeg /tmp/ffx/ffprobe bin/ && chmod +x bin/ffmpeg bin/ffprobe && rm -rf /tmp/ffx /tmp/ff.tar.xz
fi
ok_ff "$DIR/bin/ffmpeg" || { echo "ffmpeg is not working."; exit 1; }
echo "[2/6] ffmpeg ready (stabilize + slow-mo)"

# ---- demucs (voice / remove vocals). Needs about 5 GB RAM; skipped on small servers.
MEM=$(awk '/MemTotal/ {print int($2/1048576)}' /proc/meminfo)
if [ -x "$DIR/venv/bin/demucs" ] && [ -f "$DIR/.demucs_ok" ]; then
  echo "[3/6] voice tools already installed"
elif [ "${MEM:-0}" -lt 5 ]; then
  echo "[3/6] voice tools skipped (server has ${MEM} GB RAM, needs 5+). Stabilize + slow-mo still work."
else
  echo "[3/6] installing voice tools (demucs). This takes 5-15 minutes, please wait..."
  PY=""
  for v in python3.12 python3.11 python3.10 python3.9; do command -v $v >/dev/null && { PY=$(command -v $v); break; }; done
  if [ -z "$PY" ]; then (sudo dnf -y install python3.11 python3.11-pip || sudo apt-get -y install python3.11 python3.11-venv) >/dev/null 2>&1; PY=$(command -v python3.11 || true); fi
  if [ -z "$PY" ]; then echo "      Python 3.9+ not found: voice tools skipped."
  else
    rm -rf venv && "$PY" -m venv venv && venv/bin/pip install -q --upgrade pip >/dev/null 2>&1
    if [ "$(uname -m)" = "x86_64" ]; then IDX="--index-url https://download.pytorch.org/whl/cpu --extra-index-url https://pypi.org/simple"; else IDX=""; fi
    venv/bin/pip install -q $IDX "torch==2.3.1" "torchaudio==2.3.1" "numpy<2" 2>&1 | tail -2
    venv/bin/pip install -q "demucs==4.0.1" soundfile "numpy<2" 2>&1 | tail -2
    if [ ! -x venv/bin/demucs ]; then   # a helper package (lameenc, only for mp3) may have no build for this CPU: install without it
      venv/bin/pip install -q --no-deps "demucs==4.0.1" && venv/bin/pip install -q dora-search einops julius openunmix pyyaml tqdm soundfile "numpy<2" 2>&1 | tail -2
      venv/bin/python -c "import lameenc" 2>/dev/null || echo "# stub: mp3 output is not used" > "$(venv/bin/python -c 'import site; print(site.getsitepackages()[0])')/lameenc.py"
    fi
    if [ -x venv/bin/demucs ]; then
      echo "      testing demucs (downloads the voice model once)..."
      bin/ffmpeg -v error -y -f lavfi -i "sine=frequency=300:duration=4" -ac 2 -ar 44100 /tmp/cvt.wav
      if PATH="$DIR/bin:$PATH" venv/bin/demucs -n htdemucs --two-stems=vocals -o /tmp/cvt /tmp/cvt.wav >/tmp/cvt.log 2>&1 && [ -f /tmp/cvt/htdemucs/cvt/vocals.wav ]; then
        touch .demucs_ok; echo "      voice tools OK"
      else echo "      demucs test failed: voice tools off. Last lines:"; tail -4 /tmp/cvt.log; rm -f venv/bin/demucs; fi
      rm -rf /tmp/cvt /tmp/cvt.wav
    else echo "      demucs install failed: voice tools off."; fi
  fi
fi

# ---- keep it running (cron: at boot + check every 5 minutes)
cat > run.sh <<RUN
#!/bin/bash
pgrep -f "$DIR/server.js" >/dev/null && exit 0
cd "$DIR" && nohup nice -n 10 "$NODE" "$DIR/server.js" >> "$DIR/ai.log" 2>&1 &
RUN
chmod +x run.sh
pkill -f "$DIR/server.js" 2>/dev/null; sleep 1
[ -f ai.log ] && [ "$(stat -c %s ai.log)" -gt 5000000 ] && mv ai.log ai.log.old
./run.sh; sleep 2
if ! command -v crontab >/dev/null 2>&1; then
  (sudo dnf -y install cronie || sudo yum -y install cronie || sudo apt-get -y install cron) >/dev/null 2>&1
  sudo systemctl enable --now crond >/dev/null 2>&1 || sudo systemctl enable --now cron >/dev/null 2>&1
fi
{ crontab -l 2>/dev/null | grep -v 'cv-ai/run.sh' || true; echo "@reboot $DIR/run.sh"; echo "*/5 * * * * $DIR/run.sh"; } | crontab -
curl -fsS http://127.0.0.1:8790/ai/health || { echo; echo "AI server did not start:"; tail -5 ai.log; exit 1; }
echo; echo "[4/6] AI server running"

# ---- NEW AI-only server (CV_DOMAIN=name.duckdns.org): its own Caddy with free HTTPS, ports 80/443 opened
if [ -n "$CV_DOMAIN" ] && ! command -v caddy >/dev/null 2>&1 && [ ! -f /etc/caddy/Caddyfile ]; then
  case "$(uname -m)" in aarch64|arm64) CA=arm64;; *) CA=amd64;; esac
  echo "      installing Caddy ($CA)..."
  curl -fsSL "https://github.com/caddyserver/caddy/releases/download/v2.8.4/caddy_2.8.4_linux_$CA.tar.gz" -o /tmp/caddy.tgz || { echo "Caddy download failed."; exit 1; }
  rm -rf /tmp/cdx && mkdir -p /tmp/cdx && tar -xzf /tmp/caddy.tgz -C /tmp/cdx && sudo install -m 755 /tmp/cdx/caddy /usr/local/bin/caddy && rm -rf /tmp/cdx /tmp/caddy.tgz
  sudo restorecon -v /usr/local/bin/caddy >/dev/null 2>&1
  sudo mkdir -p /etc/caddy /var/lib/caddy
  printf '%s {\n\thandle /ai/* {\n\t\treverse_proxy 127.0.0.1:8790\n\t}\n\trespond "ClipVerse AI" 200\n}\n' "$CV_DOMAIN" | sudo tee /etc/caddy/Caddyfile >/dev/null
  sudo tee /etc/systemd/system/caddy.service >/dev/null <<UNIT
[Unit]
Description=Caddy (ClipVerse AI)
After=network-online.target
Wants=network-online.target
[Service]
Environment=XDG_DATA_HOME=/var/lib/caddy XDG_CONFIG_HOME=/var/lib/caddy
ExecStart=/usr/local/bin/caddy run --adapter caddyfile --config /etc/caddy/Caddyfile
ExecReload=/usr/local/bin/caddy reload --adapter caddyfile --config /etc/caddy/Caddyfile
Restart=always
[Install]
WantedBy=multi-user.target
UNIT
  sudo systemctl daemon-reload && sudo systemctl enable --now caddy || { echo "Caddy did not start."; exit 1; }
  # open 80 / 443 in the server's own firewall (the Oracle subnet must allow them too)
  if command -v firewall-cmd >/dev/null 2>&1; then
    sudo firewall-cmd --permanent --add-service=http --add-service=https >/dev/null 2>&1; sudo firewall-cmd --reload >/dev/null 2>&1
  else
    for P in 80 443; do sudo iptables -C INPUT -p tcp --dport $P -j ACCEPT 2>/dev/null || sudo iptables -I INPUT 5 -p tcp --dport $P -j ACCEPT; done
    sudo netfilter-persistent save >/dev/null 2>&1
  fi
  MYIP=$(curl -fsS https://api.ipify.org 2>/dev/null)
  echo "[5/6] Caddy installed for $CV_DOMAIN (this server's IP: $MYIP)"
  for i in $(seq 1 40); do curl -fsS "https://$CV_DOMAIN/ai/health" >/dev/null 2>&1 && break; sleep 3; done
  if curl -fsS "https://$CV_DOMAIN/ai/health"; then echo; echo "[6/6] DONE. https://$CV_DOMAIN is ready."; exit 0; fi
  echo "Not reachable yet. Check: 1) DuckDNS $CV_DOMAIN points to $MYIP  2) Oracle subnet allows ports 80 and 443. Then run this command again."
  exit 1
fi

# ---- Caddy: https://clipverse.duckdns.org/ai/* -> this server (the video server keeps everything else)
CF=/etc/caddy/Caddyfile
[ -f "$CF" ] || CF=$(sudo find / -maxdepth 4 -name Caddyfile -not -path "/proc/*" 2>/dev/null | head -1)
[ -n "$CF" ] && sudo test -f "$CF" || { echo "Caddyfile not found. Send me a screenshot."; exit 1; }
if sudo grep -q "127.0.0.1:8790" "$CF"; then echo "[5/6] Caddy already set"
else
  sudo cp "$CF" "$CF.bak-cvai"
  LN=$(sudo grep -n "duckdns.org.*{" "$CF" | head -1 | cut -d: -f1)
  [ -n "$LN" ] || { echo "Site block not found in $CF. Send me a screenshot of: sudo cat $CF"; exit 1; }
  sudo sed -i "${LN}a\\	handle /ai/* {\\n\\t\\treverse_proxy 127.0.0.1:8790\\n\\t}" "$CF"
  CADDY=$(command -v caddy || echo /usr/bin/caddy)
  if ! sudo "$CADDY" validate --adapter caddyfile --config "$CF" >/tmp/cvcaddy.log 2>&1; then
    sudo cp "$CF.bak-cvai" "$CF"; echo "Caddy check failed, nothing changed:"; tail -3 /tmp/cvcaddy.log; exit 1
  fi
  sudo systemctl reload caddy 2>/dev/null || sudo "$CADDY" reload --adapter caddyfile --config "$CF" || { sudo cp "$CF.bak-cvai" "$CF"; echo "Caddy reload failed, nothing changed."; exit 1; }
  echo "[5/6] Caddy: /ai/* added (backup: $CF.bak-cvai)"
fi
sleep 2
HOST=$(sudo grep -o "[a-z0-9.-]*duckdns.org" "$CF" | head -1)
if ! curl -fsS "https://$HOST/ai/health" >/dev/null 2>&1; then
  sudo setsebool -P httpd_can_network_connect 1 >/dev/null 2>&1; sleep 2
fi
curl -fsS "https://$HOST/ai/health" && echo && echo "[6/6] DONE. Open the ClipVerse app: Stabilize / Slow-mo / Voice tools are ready." || { echo "Outside test failed. Send me a screenshot."; exit 1; }
