#!/bin/bash
# ClipVerse: makes the free ARM AI server by itself. Run it in ORACLE CLOUD SHELL (Oracle console > >_ icon at the top):
#   curl -fsSL https://raw.githubusercontent.com/shehzadsumro11112-source/ClipVerse-/main/tools/ai-server/oracle-create.sh | bash
# It copies the network + SSH key of your existing server, makes "clipverse-ai" (Ampere A1, 2 OCPU, 12 GB = Always Free),
# and the new server installs the AI tools itself. No keys or passwords are needed (Cloud Shell is already logged in).
NAME="clipverse-ai"
DOMAIN="${CV_DOMAIN:-clipverse-ai.duckdns.org}"
RAW="${CV_RAW:-https://raw.githubusercontent.com/shehzadsumro11112-source/ClipVerse-/main/tools/ai-server}"
C="${OCI_TENANCY:-$OCI_CS_TENANCY}"
echo "== ClipVerse: free ARM AI server =="
command -v oci >/dev/null && command -v jq >/dev/null || { echo "Run this in Oracle Cloud Shell."; exit 1; }
[ -n "$C" ] || C=$(oci iam compartment list --all --compartment-id-in-subtree true --access-level ACCESSIBLE --include-root --query 'data[?"lifecycle-state"==`ACTIVE`] | [0].id' --raw-output 2>/dev/null)
[ -n "$C" ] || { echo "Tenancy not found."; exit 1; }

# every compartment (the old server may not be in the root one)
COMPS=$(oci iam compartment list --all --compartment-id-in-subtree true --access-level ACCESSIBLE --include-root -c "$C" 2>/dev/null | jq -r '.data[] | select(."lifecycle-state"=="ACTIVE") | .id')
[ -n "$COMPS" ] || COMPS="$C"

# already made?
for CP in $COMPS; do
  EX=$(oci compute instance list -c "$CP" --all 2>/dev/null | jq -r --arg n "$NAME" '.data[] | select(."display-name"==$n and (."lifecycle-state"=="RUNNING" or ."lifecycle-state"=="PROVISIONING" or ."lifecycle-state"=="STARTING")) | .id' | head -1)
  if [ -n "$EX" ]; then
    IP=$(oci compute instance list-vnics --instance-id "$EX" 2>/dev/null | jq -r '.data[0]."public-ip"')
    echo "Already there: $NAME  IP = $IP"; echo "Put this IP in DuckDNS for: $DOMAIN"; exit 0
  fi
done

# the existing server: its compartment, subnet, network security groups and SSH key
OLD="${CV_OLD:-}"; OC="${CV_OLD_COMP:-}"
[ -n "$OLD" ] && COMPS_SEARCH="" || COMPS_SEARCH="$COMPS"
for CP in $COMPS_SEARCH; do
  OLD=$(oci compute instance list -c "$CP" --all --lifecycle-state RUNNING 2>/dev/null | jq -r --arg n "$NAME" '[.data[] | select(."display-name"!=$n)] | .[0].id // empty')
  [ -n "$OLD" ] && { OC="$CP"; break; }
done
[ -n "$OLD" ] || { echo "Your existing server was not found (is it running?)."; exit 1; }
ONAME=$(oci compute instance get --instance-id "$OLD" | jq -r '.data."display-name"')
KEYS=$(oci compute instance get --instance-id "$OLD" | jq -r '.data.metadata.ssh_authorized_keys // empty')
[ -n "$KEYS" ] || { echo "SSH key of $ONAME not found."; exit 1; }
VNIC=$(oci compute vnic-attachment list -c "$OC" --instance-id "$OLD" | jq -r '.data[0]."vnic-id"')
SUB=$(oci network vnic get --vnic-id "$VNIC" | jq -r '.data."subnet-id"')
NSG=$(oci network vnic get --vnic-id "$VNIC" | jq -c '.data."nsg-ids" // []')
NSGARG=""; [ "$NSG" != "[]" ] && NSGARG="--nsg-ids $NSG"
echo "[1/5] copying network + SSH key of: $ONAME"

# ports 80 / 443 open in the subnet (needed for HTTPS); added only when missing
for SL in $(oci network subnet get --subnet-id "$SUB" | jq -r '.data."security-list-ids"[]'); do
  RULES=$(oci network security-list get --security-list-id "$SL" | jq -c '.data."ingress-security-rules"')
  NEW="$RULES"
  for P in 80 443; do
    HAS=$(echo "$NEW" | jq --argjson p $P '[.[] | select((.protocol=="6" or .protocol=="all") and (."tcp-options"==null or (."tcp-options"."destination-port-range".min<=$p and ."tcp-options"."destination-port-range".max>=$p)) and .source=="0.0.0.0/0")] | length')
    [ "$HAS" -gt 0 ] || NEW=$(echo "$NEW" | jq -c --argjson p $P '. + [{"source":"0.0.0.0/0","protocol":"6","is-stateless":false,"tcp-options":{"destination-port-range":{"min":$p,"max":$p}}}]')
  done
  if [ "$NEW" != "$RULES" ]; then
    # the CLI wants camelCase keys
    FIXED=$(echo "$NEW" | jq -c 'def camel: gsub("-(?<a>[a-z])"; .a | ascii_upcase); walk(if type == "object" then with_entries(select(.value != null) | .key |= camel) else . end)')
    oci network security-list update --security-list-id "$SL" --ingress-security-rules "$FIXED" --force >/dev/null && echo "      ports 80/443 opened"
  fi
done
echo "[2/5] network ready"

IMG=$(oci compute image list -c "$OC" --operating-system "Oracle Linux" --operating-system-version 9 --shape VM.Standard.A1.Flex --sort-by TIMECREATED --sort-order DESC --limit 1 | jq -r '.data[0].id')
[ -n "$IMG" ] && [ "$IMG" != "null" ] || { echo "Oracle Linux 9 ARM image not found."; exit 1; }

# what the new server does at its first start: Node.js, then the AI tools setup (as user opc)
cat > /tmp/cv-init.sh <<INIT
#!/bin/bash
(dnf -y module enable nodejs:20 && dnf -y install nodejs) || dnf -y install nodejs
dnf -y install cronie tar xz >/dev/null 2>&1; systemctl enable --now crond
su - opc -c "curl -fsSL $RAW/setup.sh | CV_RAW=$RAW CV_DOMAIN=$DOMAIN bash > /home/opc/cv-setup.log 2>&1"
INIT
echo "$KEYS" > /tmp/cv-keys.pub
echo "[3/5] making $NAME (Ampere A1, 2 OCPU, 12 GB = Always Free)..."

ADS=$(oci iam availability-domain list -c "$C" | jq -r '.data[].name')
NEWID=""
TRIES="${CV_TRIES:-12}"
for TRY in $(seq 1 $TRIES); do
  for AD in $ADS; do
   for SC in '{"ocpus":2,"memoryInGBs":12}' '{"ocpus":1,"memoryInGBs":6}'; do
    OUT=$(oci compute instance launch -c "$OC" --availability-domain "$AD" --display-name "$NAME" \
      --shape VM.Standard.A1.Flex --shape-config "$SC" --image-id "$IMG" \
      --subnet-id "$SUB" --assign-public-ip true $NSGARG \
      --ssh-authorized-keys-file /tmp/cv-keys.pub --user-data-file /tmp/cv-init.sh 2>&1)
    NEWID=$(echo "$OUT" | jq -r '.data.id // empty' 2>/dev/null)
    [ -n "$NEWID" ] && break 3
    MSG=$(echo "$OUT" | grep -o '"message": "[^"]*"' | head -1)
    echo "      $(date +%H:%M) $AD $SC: ${MSG:-failed}"
    echo "$OUT" | grep -qiE "LimitExceeded|QuotaExceeded" && { echo "Free ARM limit is already used (another A1 server exists?)."; exit 3; }
    echo "$OUT" | grep -qiE "NotAuthorized" && { echo "No permission (check the Oracle policy)."; exit 4; }
   done
  done
  [ "$TRY" -lt "$TRIES" ] || break
  echo "      no free ARM space right now, trying again in 60 s ($TRY/$TRIES)..."
  sleep 60
done
[ -n "$NEWID" ] || { echo "Oracle has no free ARM space now. Run the same command again later (night time works best)."; exit 2; }

echo "[4/5] starting..."
for i in $(seq 1 60); do
  ST=$(oci compute instance get --instance-id "$NEWID" | jq -r '.data."lifecycle-state"')
  [ "$ST" = "RUNNING" ] && break; sleep 10
done
IP=""
for i in $(seq 1 30); do
  IP=$(oci compute instance list-vnics --instance-id "$NEWID" 2>/dev/null | jq -r '.data[0]."public-ip" // empty')
  [ -n "$IP" ] && break; sleep 5
done
echo "[5/5] DONE: $NAME is running."
echo ""
echo "   NEW SERVER IP:  $IP"
echo ""
echo "Now: duckdns.org -> add domain 'clipverse-ai' -> put this IP -> update ip."
echo "The server installs the AI tools by itself (15-25 minutes). Then the app's voice tools work."
