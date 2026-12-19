#!/usr/bin/env bash
# Calibre-Web Automated (CWA) - Proxmox VE LXC installer
# Run on the Proxmox HOST shell (as root).
# Creates an unprivileged Debian LXC, installs Docker, deploys CWA (latest image).
#
# Every setting below can be overridden with an env var, e.g.:
#   CTID=150 RAM=4096 LIBRARY_PATH=/tank/books bash cwa-lxc.sh
set -euo pipefail

# ---------- colours / helpers ----------
G='\e[32m'; Y='\e[33m'; R='\e[31m'; B='\e[36m'; N='\e[0m'
msg()  { echo -e "${B}[*]${N} $*"; }
ok()   { echo -e "${G}[✓]${N} $*"; }
warn() { echo -e "${Y}[!]${N} $*"; }
die()  { echo -e "${R}[✗]${N} $*" >&2; exit 1; }

# ---------- sanity checks ----------
[[ $EUID -eq 0 ]] || die "Run as root on the Proxmox host."
command -v pct >/dev/null && command -v pveversion >/dev/null || die "This must run on a Proxmox VE host."
msg "Proxmox: $(pveversion | head -1)"

# ---------- defaults ----------
CTID="${CTID:-$(pvesh get /cluster/nextid)}"
CT_HOSTNAME="${CT_HOSTNAME:-calibre-web-automated}"
CORES="${CORES:-2}"
RAM="${RAM:-2048}"            # MB
SWAP="${SWAP:-512}"           # MB
DISK="${DISK:-16}"            # GB (library lives here unless LIBRARY_PATH is set)
BRIDGE="${BRIDGE:-vmbr0}"
IP="${IP:-dhcp}"              # or CIDR e.g. 192.168.1.50/24
GW="${GW:-}"                  # required if IP is static
VLAN="${VLAN:-}"
PORT="${PORT:-8083}"
ARCH="$(dpkg --print-architecture)"   # amd64 / arm64 — template must match the host
pick_rootfs() {
  local all; all="$(pvesm status -content rootdir | awk 'NR>1 && $3=="active"{print $1}')"
  for pref in local-lvm local-zfs; do grep -qx "$pref" <<<"$all" && { echo "$pref"; return; }; done
  head -1 <<<"$all"
}
ROOTFS_STORAGE="${ROOTFS_STORAGE:-$(pick_rootfs)}"
TMPL_STORAGE="${TMPL_STORAGE:-$(pvesm status -content vztmpl | awk 'NR>1 && $3=="active"{print $1; exit}')}"
LIBRARY_PATH="${LIBRARY_PATH:-}"   # optional host dir to bind-mount as the Calibre library
INGEST_PATH="${INGEST_PATH:-}"     # optional host dir to bind-mount as the ingest folder
NETWORK_SHARE_MODE="${NETWORK_SHARE_MODE:-false}"  # set true if LIBRARY_PATH is NFS/SMB
CT_TZ="${CT_TZ:-$(timedatectl show -p Timezone --value 2>/dev/null || cat /etc/timezone 2>/dev/null || echo UTC)}"

[[ -n "$ROOTFS_STORAGE" ]] || die "No storage with 'rootdir' content found. Set ROOTFS_STORAGE."
[[ -n "$TMPL_STORAGE" ]]   || die "No storage with 'vztmpl' content found. Set TMPL_STORAGE."
pct status "$CTID" &>/dev/null && die "CT $CTID already exists. Set CTID to a free ID."
if [[ "$IP" != "dhcp" && -z "$GW" ]]; then die "Static IP set but GW is empty."; fi
for p in "$LIBRARY_PATH" "$INGEST_PATH"; do
  [[ -z "$p" || -d "$p" ]] || die "Host path '$p' does not exist."
done

# ---------- confirm ----------
cat <<EOF

  Calibre-Web Automated LXC
  -------------------------
  CT ID        : $CTID
  Hostname     : $CT_HOSTNAME
  CPU / RAM    : $CORES cores / ${RAM} MB (+${SWAP} MB swap)
  Disk         : ${DISK} GB on $ROOTFS_STORAGE
  Network      : $BRIDGE, IP=$IP${GW:+, GW=$GW}${VLAN:+, VLAN=$VLAN}
  Web port     : $PORT
  Timezone     : $CT_TZ
  Library      : ${LIBRARY_PATH:-inside container (/opt/cwa/library)}
  Ingest       : ${INGEST_PATH:-inside container (/opt/cwa/ingest)}

EOF
if [[ -t 0 && "${YES:-}" != "1" ]]; then
  read -rp "Proceed? [Y/n] " a; [[ "${a:-Y}" =~ ^[Yy]$ ]] || exit 0
fi

# ---------- template ----------
msg "Updating template list..."
pveam update >/dev/null
find_tmpl() { pveam available --section system | awk '{print $2}' | grep -E "^debian-$1-standard_.*_${ARCH}\.tar" | sort -V | tail -1 || true; }
TEMPLATE="$(find_tmpl 13)"
[[ -n "$TEMPLATE" ]] || TEMPLATE="$(find_tmpl 12)"
[[ -n "$TEMPLATE" ]] || die "Could not find a Debian template for $ARCH."
if ! pveam list "$TMPL_STORAGE" | grep -q "$TEMPLATE"; then
  msg "Downloading $TEMPLATE..."
  pveam download "$TMPL_STORAGE" "$TEMPLATE" >/dev/null
fi
ok "Template: $TEMPLATE"

# ---------- create container ----------
NET="name=eth0,bridge=$BRIDGE,ip=$IP${GW:+,gw=$GW}${VLAN:+,tag=$VLAN}"
[[ "$IP" == "dhcp" ]] && NET="$NET,ip6=auto"

msg "Creating CT $CTID..."
pct create "$CTID" "$TMPL_STORAGE:vztmpl/$TEMPLATE" \
  --hostname "$CT_HOSTNAME" \
  --cores "$CORES" --memory "$RAM" --swap "$SWAP" \
  --rootfs "$ROOTFS_STORAGE:$DISK" \
  --net0 "$NET" \
  --unprivileged 1 \
  --features nesting=1,keyctl=1 \
  --onboot 1 \
  --timezone "$CT_TZ" \
  --tags "ebooks;docker;cwa" \
  --description "Calibre-Web Automated — http://<ip>:$PORT  (update: run 'update-cwa' inside the CT)" \
  >/dev/null

# Remove the half-built CT if anything below fails (set KEEP_ON_FAIL=1 to keep it for debugging)
cleanup() {
  local rc=$?
  if [[ $rc -ne 0 && "${KEEP_ON_FAIL:-}" != "1" ]]; then
    warn "Install failed — removing CT $CTID (set KEEP_ON_FAIL=1 to keep it)."
    pct stop "$CTID" &>/dev/null || true
    pct destroy "$CTID" --purge &>/dev/null || true
  fi
}
trap cleanup EXIT

# Optional bind mounts. Unprivileged CT: container uid 1000 == host uid 101000.
MPI=0
add_mount() {
  local host="$1" ct="$2"
  pct set "$CTID" -mp$MPI "$host,mp=$ct" >/dev/null
  MPI=$((MPI+1))
  if [[ "$NETWORK_SHARE_MODE" != "true" ]]; then
    chown 101000:101000 "$host" 2>/dev/null || warn "Could not chown $host to 101000:101000 — fix permissions manually."
  fi
  ok "Bind mount: $host -> $ct"
}
[[ -n "$LIBRARY_PATH" ]] && add_mount "$LIBRARY_PATH" /opt/cwa/library
[[ -n "$INGEST_PATH"  ]] && add_mount "$INGEST_PATH"  /opt/cwa/ingest

msg "Starting CT..."
pct start "$CTID" || die "CT failed to start. Debug with: KEEP_ON_FAIL=1 <script>, then 'pct start $CTID --debug'."

msg "Waiting for network..."
for i in {1..30}; do
  pct exec "$CTID" -- getent hosts deb.debian.org &>/dev/null && break
  sleep 2
  [[ $i -eq 30 ]] && die "Container has no network/DNS after 60s."
done
ok "Network up"

# ---------- inside-container installer ----------
INNER="$(mktemp)"
cat >"$INNER" <<EOF
#!/usr/bin/env bash
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

apt-get update -qq
apt-get -y -qq upgrade
apt-get -y -qq install curl ca-certificates gnupg >/dev/null

# Docker (official repo)
install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc
chmod a+r /etc/apt/keyrings/docker.asc
. /etc/os-release
echo "deb [arch=\$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian \$VERSION_CODENAME stable" \
  > /etc/apt/sources.list.d/docker.list
apt-get update -qq
apt-get -y -qq install docker-ce docker-ce-cli containerd.io docker-compose-plugin >/dev/null
systemctl enable --now docker >/dev/null

# CWA
mkdir -p /opt/cwa/{config,ingest,library}
[ "$NETWORK_SHARE_MODE" = "true" ] || chown -R 1000:1000 /opt/cwa

cat >/opt/cwa/docker-compose.yml <<'YML'
services:
  calibre-web-automated:
    image: crocodilestick/calibre-web-automated:latest
    container_name: calibre-web-automated
    environment:
      - PUID=1000
      - PGID=1000
      - TZ=$CT_TZ
      - NETWORK_SHARE_MODE=$NETWORK_SHARE_MODE
      # - HARDCOVER_TOKEN=your_token_here
    volumes:
      - /opt/cwa/config:/config
      - /opt/cwa/ingest:/cwa-book-ingest
      - /opt/cwa/library:/calibre-library
      # - /opt/cwa/plugins:/config/.config/calibre/plugins
    ports:
      - $PORT:8083
    restart: unless-stopped
YML

# Update helper
cat >/usr/local/bin/update-cwa <<'UPD'
#!/usr/bin/env bash
set -e
echo "Updating OS packages..."
apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get -y -qq upgrade
echo "Pulling latest Calibre-Web Automated..."
cd /opt/cwa && docker compose pull && docker compose up -d
docker image prune -f >/dev/null
echo "Done."
UPD
chmod +x /usr/local/bin/update-cwa

cd /opt/cwa
docker compose pull -q
docker compose up -d

# Clean MOTD hint
echo "Calibre-Web Automated: http://\$(hostname -I | awk '{print \$1}'):$PORT  |  update: update-cwa  |  files: /opt/cwa" > /etc/motd
EOF

msg "Installing Docker + CWA inside CT (a few minutes)..."
pct push "$CTID" "$INNER" /root/install-cwa.sh --perms 0755
rm -f "$INNER"
pct exec "$CTID" -- bash /root/install-cwa.sh
pct exec "$CTID" -- rm -f /root/install-cwa.sh

CT_IP="$(pct exec "$CTID" -- hostname -I | awk '{print $1}')"

echo
ok "Calibre-Web Automated is running!"
echo -e "   URL      : ${G}http://${CT_IP}:${PORT}${N}"
echo -e "   Login    : admin / admin123  ${Y}(change it now)${N}"
echo -e "   Ingest   : drop books in ${INGEST_PATH:-/opt/cwa/ingest (inside CT $CTID)}"
echo -e "   Update   : pct exec $CTID -- update-cwa"
echo -e "   First run can take a minute while CWA builds its library."
