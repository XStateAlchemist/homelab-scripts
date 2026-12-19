# homelab-scripts

Proxmox VE helper scripts. Run them in the Proxmox host shell as root.

## Calibre-Web Automated (LXC)

This creates an unprivileged Debian LXC, installs Docker in it and runs
[Calibre-Web Automated](https://github.com/crocodilestick/Calibre-Web-Automated).

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/XStateAlchemist/homelab-scripts/main/ct/calibre-web-automated.sh)"
```

You can override any setting with environment variables:

```bash
CTID=150 RAM=4096 LIBRARY_PATH=/tank/books INGEST_PATH=/tank/ingest \
  bash -c "$(curl -fsSL https://raw.githubusercontent.com/XStateAlchemist/homelab-scripts/main/ct/calibre-web-automated.sh)"
```

| Variable | Default | Notes |
|---|---|---|
| `CTID` | next free ID | |
| `CT_HOSTNAME` | `calibre-web-automated` | |
| `CORES` / `RAM` / `SWAP` / `DISK` | 2 / 2048 / 512 / 16 | RAM and swap in MB, disk in GB |
| `BRIDGE` / `IP` / `GW` / `VLAN` | `vmbr0` / `dhcp` / – / – | `IP` takes CIDR, e.g. `192.168.1.50/24` |
| `PORT` | `8083` | |
| `ROOTFS_STORAGE` / `TMPL_STORAGE` | `local-lvm`/`local-zfs` if present, else the first active one / the first active one | |
| `LIBRARY_PATH` / `INGEST_PATH` | – | Host directories to bind-mount (the script sets their owner to 101000) |
| `NETWORK_SHARE_MODE` | `false` | Set to `true` for NFS/SMB libraries |
| `CT_TZ` | host timezone | |
| `YES` | – | Set to `1` to skip the confirmation prompt |
| `KEEP_ON_FAIL` | – | Set to `1` to keep a failed CT for debugging (by default it is removed) |

After the install:

- Web UI: `http://<ct-ip>:8083`. The default login is `admin` / `admin123`, so change it.
- To update: `pct exec <ctid> -- update-cwa`
