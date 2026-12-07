# Umbrel Encrypted Offsite Backup (Kopia + Rclone)

A lightweight, zero-knowledge encrypted offsite backup solution for **UmbrelOS** using **Kopia** and **Rclone**.

Back up your Umbrel apps and live databases to **Google Drive** (or any Rclone-supported cloud storage like Backblaze B2, OneDrive, S3, or Dropbox) with full **client-side encryption and deduplication**—your cloud provider only ever sees opaque encrypted blobs, never your filenames, photos, or database contents.

---

## Features

- **Zero-knowledge client-side encryption:** Kopia encrypts and compresses all data locally before Rclone uploads anything to Google Drive.
- **Safe live database backups (zero downtime):**
  - Automatically discovers running **PostgreSQL** (`postgres`, `pgvecto.rs`, `VectorChord`, `PostGIS`, `TimescaleDB`, `pgautoupgrade`) and **MySQL / MariaDB** containers and dumps them cleanly using each container's own internal environment variables (no hardcoded credentials).
  - Automatically discovers **SQLite 3** databases (verifying the SQLite 3 file header so BoltDB/other `.db` files are untouched) and snapshots them safely with `sqlite3 .backup`.
- **Smart automatic exclusions:** Dynamically detects live PostgreSQL (`PG_VERSION`) and MySQL/MariaDB (`ibdata1`) directories so raw live database files aren't copied inconsistently alongside the clean dumps, and excludes Redis, caches, transcodes, and temp files.
- **No extra containers or daemons:** Runs natively via a lightweight `systemd` timer (`03:30` daily with `Persistent=true` catch-up).
- **OTA-friendly:** One command (`sudo ./install.sh`) re-installs dependencies and re-enables the timer after any UmbrelOS system upgrade.

---

## How It Works

```text
systemd timer (daily at 03:30)
  └── scripts/umbrel-backup.sh
        ├── 1. Dumps running PostgreSQL & MySQL/MariaDB containers -> ~/backup-staging/
        ├── 2. Dumps SQLite 3 databases via sqlite3 .backup        -> ~/backup-staging/
        ├── 3. Auto-excludes live DB dirs, Redis, caches & tmp files
        ├── 4. Encrypts & deduplicates via Kopia -> uploads via Rclone to Google Drive
        └── 5. Writes timestamped PASS/FAIL log -> backup.log
```

---

## Quick Start (Google Drive)

### 1. Clone and install dependencies + daily timer

SSH into your Umbrel server and run:

```bash
git clone https://github.com/jack2000-dev/umbrel-encrypted-backup.git ~/umbrel-encrypted-backup
cd ~/umbrel-encrypted-backup
sudo ./install.sh
```

This installs `sqlite3`, `rclone`, and `kopia` (if not already present) and enables the daily `umbrel-backup.timer`.

### 2. Connect Google Drive with Rclone

Run the interactive Rclone wizard as the `umbrel` user (not `sudo`):

```bash
rclone config
```

1. Choose `n` (**New remote**), name it `gdrive`.
2. Select **Google Drive** (`drive`).
3. Leave `client_id` and `client_secret` blank (or use your own Google Cloud OAuth credentials for higher API limits).
4. Choose scope `1` (**Full access** or `3` for `drive.file` app-created files only).
5. Because Umbrel is headless, choose `n` for **Use web browser to automatically authenticate**, then run the `rclone authorize "drive"` command it prints on your laptop/desktop and paste the token back into Umbrel.
6. Confirm and quit (`q`).

Verify your remote works:
```bash
rclone lsd gdrive:
```

### 3. Save your Kopia encryption password (`chmod 600`)

Choose a **strong, unique password** and **save a copy in your password manager** (if you lose this password, your encrypted backups cannot be decrypted):

```bash
umask 077
read -rsp "Enter Kopia repository password: " KOPIA_PASS && echo
printf '%s\n' "$KOPIA_PASS" > /home/umbrel/.kopia-pass
unset KOPIA_PASS
chmod 600 /home/umbrel/.kopia-pass
```

### 4. Create the encrypted Kopia repository on Google Drive

```bash
KOPIA_PASSWORD="$(cat /home/umbrel/.kopia-pass)" \
  kopia repository create rclone \
  --remote-path="gdrive:umbrel-kopia-backup"
```

*(You can replace `gdrive:umbrel-kopia-backup` with any Rclone remote and folder path.)*

### 5. Run your first manual backup and check the log

```bash
sudo ~/umbrel-encrypted-backup/scripts/umbrel-backup.sh
tail -n 50 ~/umbrel-encrypted-backup/backup.log
```

The first backup uploads everything and may take a while depending on your app data size and upload speed. Subsequent runs are fast and incremental thanks to Kopia deduplication.

---

## Optional Configuration

- **Custom paths:** Copy `config.env.example` to `config.env` and uncomment any paths you want to override.
- **Custom exclusions:** Copy `custom-excludes.txt.example` to `custom-excludes.txt` and add one Kopia ignore pattern per line (relative to `/home/umbrel/umbrel/app-data`).
- **Change schedule:** Edit `systemd/umbrel-backup.timer` (default `03:30:00`) and re-run `sudo ./install.sh`.

---

## Checking Snapshots & Restoring

### List snapshots
```bash
KOPIA_PASSWORD="$(cat /home/umbrel/.kopia-pass)" kopia snapshot list
```

### Restore onto a fresh Umbrel server
1. Install `rclone` and `kopia` (`sudo ./install.sh`).
2. Reconfigure your `gdrive` remote via `rclone config`.
3. Reconnect Kopia to your existing repository:
   ```bash
   KOPIA_PASSWORD="$(cat /home/umbrel/.kopia-pass)" \
     kopia repository connect rclone \
     --remote-path="gdrive:umbrel-kopia-backup"
   ```
4. List snapshots and restore a snapshot ID into a temporary directory:
   ```bash
   KOPIA_PASSWORD="$(cat /home/umbrel/.kopia-pass)" kopia snapshot list
   KOPIA_PASSWORD="$(cat /home/umbrel/.kopia-pass)" \
     kopia snapshot restore <SNAPSHOT_ID> /home/umbrel/restore-tmp
   ```
5. Restore app files from `restore-tmp` into `/home/umbrel/umbrel/app-data/<app>`, and restore PostgreSQL/MySQL/SQLite dumps from `backup-staging/{postgres,mysql,sqlite}` using `gunzip < dump.sql.gz | docker exec -i <db_container> psql -U postgres` (or `mysql` / copying `.sqlite` files while the target app is stopped).

---

## After an UmbrelOS OTA System Update

UmbrelOS updates preserve `/home/umbrel` (your repo, `~/.kopia-pass`, and `~/.config/{rclone,kopia}`), but reset root packages and `/etc/systemd/system/`. After an OS update, simply run:

```bash
sudo ~/umbrel-encrypted-backup/install.sh
```

---

## Security & Privacy Notes

- Never commit `.kopia-pass`, `config.env`, `rclone.conf`, `repository.config`, or `backup.log` to Git (all are excluded by `.gitignore`).
- Back up your Kopia repository password in a separate password manager—without it, your encrypted Google Drive backups are unrecoverable.
- All database credentials stay inside their running Docker containers; this script never extracts or writes database passwords to disk.

---

## License

MIT — see [LICENSE](LICENSE).
