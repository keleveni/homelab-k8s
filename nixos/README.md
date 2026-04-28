# NixOS Hosts

This directory manages non-Kubernetes hosts in the homelab.

## NAS

The NAS boots from a SATA SSD in legacy BIOS mode. The NVMe disk is mounted as
NAS data storage.

Copy the generated hardware configuration from the NAS before rebuilding from
this repository:

```bash
scp keleveni@nas:/etc/nixos/hardware-configuration.nix nixos/hosts/nas/
```

Then clone or copy this repository on the NAS and switch from the checkout:

```bash
sudo nixos-rebuild switch -I nixos-config=$PWD/nixos/hosts/nas/configuration.nix
```

This enables pull-based GitOps for the NAS. The `nixos-auto-rebuild.timer`
fetches `main` from this repository every 5 minutes, rebuilds from a temporary
checkout, and advances the local applied checkout only after
`nixos-rebuild switch` succeeds.

Because the repository is private, create a read-only GitHub deploy key on the
NAS before enabling the timer:

```bash
sudo install -d -m 700 /var/lib/nixos-cd
sudo ssh-keygen -t ed25519 -f /var/lib/nixos-cd/github-deploy-key -N '' -C 'nas-nixos-cd'
sudo ssh-keyscan -t ed25519 github.com | sudo tee /var/lib/nixos-cd/known_hosts >/dev/null
sudo chmod 600 /var/lib/nixos-cd/github-deploy-key
sudo cat /var/lib/nixos-cd/github-deploy-key.pub
```

Add the printed public key to GitHub repository settings as a read-only Deploy
key.

Useful operations:

```bash
systemctl list-timers nixos-auto-rebuild.timer
sudo systemctl start nixos-auto-rebuild.service
journalctl -u nixos-auto-rebuild.service -n 100 --no-pager
```

If DNS is not ready yet, use the NAS IP address instead of `nas` for `scp`.

To temporarily copy the repository config into `/etc/nixos`, preserve the
directory layout so relative imports keep working:

```bash
sudo mkdir -p /etc/nixos/repo
sudo cp -r nixos /etc/nixos/repo/
sudo nixos-rebuild switch -I nixos-config=/etc/nixos/repo/nixos/hosts/nas/configuration.nix
```

### Data Disk

The NVMe data disk is mounted by label:

```text
/dev/disk/by-label/nas-data -> /srv/nas
```

Before enabling it on a fresh disk, confirm the target device:

```bash
lsblk -f
```

If the NVMe disk can be wiped, create one ext4 data partition:

```bash
sudo parted /dev/nvme0n1 -- mklabel gpt
sudo parted /dev/nvme0n1 -- mkpart primary ext4 1MiB 100%
sudo mkfs.ext4 -L nas-data /dev/nvme0n1p1
```

Then apply the NixOS configuration:

```bash
sudo nixos-rebuild switch -I nixos-config=$PWD/nixos/hosts/nas/configuration.nix
findmnt /srv/nas
```

### NFS

Immich data is exported to the Kubernetes nodes only:

```text
192.168.1.100:/srv/nas/immich
192.168.1.101:/srv/nas/immich
192.168.1.102:/srv/nas/immich
```

Apply the NixOS configuration, then confirm the export:

```bash
sudo nixos-rebuild switch -I nixos-config=$PWD/nixos/hosts/nas/configuration.nix
sudo exportfs -v
```

Kubernetes workloads should mount:

```text
server: 192.168.1.103
path: /srv/nas/immich
```

### PostgreSQL

PostgreSQL 16 runs on the NAS with the `pgvector` extension available. Data is
stored on the NVMe data disk:

```text
/srv/nas/postgresql/16
```

The `immich` database and role are created by NixOS. The password is not stored
in Git; set it manually after the first rebuild:

```bash
sudo nixos-rebuild switch -I nixos-config=$PWD/nixos/hosts/nas/configuration.nix
read -s IMMICH_DB_PASSWORD
sudo -u postgres psql -v password="$IMMICH_DB_PASSWORD" -c "ALTER USER immich WITH PASSWORD :'password';"
unset IMMICH_DB_PASSWORD
sudo -u postgres psql -d immich -c '\dx vector'
```

Kubernetes workloads should connect with:

```text
host: 192.168.1.103
port: 5432
database: immich
user: immich
```

Only the Kubernetes node IPs are allowed by `pg_hba.conf`.
