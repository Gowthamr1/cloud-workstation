# cloud-workstation

Private **Windows RDP cloud workstation** powered by GitHub Actions, secured strictly over **Tailscale**, with optional **Google Drive persistence (`rclone` + `WinFsp`)**.

> **About Windows 11 vs. Windows Server 2025:** GitHub-hosted runners do not provide a native Windows 11 client image. This workflow uses **`windows-2025`** (Windows Server 2025 Datacenter, OS Build `10.0.26100`), which shares the **Windows 11 24H2 kernel and desktop shell**, boots natively in ~2 minutes with no nested virtualization needed, and supports hardware-speed RDP out of the box.

## What's included

- **Workflow:** [.github/workflows/workstation.yml](.github/workflows/workstation.yml)
  - Runs on `windows-2025` (up to ~5.5 hours / `330` min timeout)
  - Uses `tailscale/github-action@v4`
  - Hardens Windows Firewall so port `3389` (TCP & UDP) is **only** reachable on the Tailscale interface, Tailscale IPv4, and `100.64.0.0/10`
  - Restores your files from Google Drive on boot (when `RCLONE_CONF` is configured)
  - Auto-syncs every `sync_interval_minutes` (default `10` min) while running, plus runs a final save when exiting or stopping cleanly
  - Cleans up `rclone.conf` from the runner when the job finishes
- **Setup script:** [scripts/setup.ps1](scripts/setup.ps1)
  - Creates/updates the local `workstation` administrator account from `WORKSTATION_PASSWORD`
  - Enables RDP with **NLA** (`UserAuthentication=1`) and **TLS** (`SecurityLayer=2`) required
  - Disables built-in broad `Remote Desktop` firewall rules until Tailscale connects
  - Optionally installs **Google Chrome** and **VS Code** via Chocolatey
  - Installs **rclone** and **WinFsp** when Google Drive persistence is active
- **Persistence helper:** [scripts/sync.ps1](scripts/sync.ps1) + [scripts/rclone-exclude.txt](scripts/rclone-exclude.txt) + [scripts/profile-exclude.txt](scripts/profile-exclude.txt)
  - **`C:\Workstation`** (fast local SSD, auto-synced with versioned archiving): `Workspace`, `Documents`, and `VSCodeUser` settings
  - **`C:\Users\workstation`** (optional, enabled by default via `backup_user_profile`): backs up Desktop, Documents, Downloads, dotfiles (`.ssh`, `.config`, `.gitconfig`, `.vscode`, etc.), and app configs/sessions using non-destructive `rclone copy --update`, while skipping OS hives (`NTUSER.DAT*`), Windows junctions, `rclone-cache`, and rebuildable browser/app caches. Staged into `C:\Workstation\UserProfile` on boot and restored cleanly on first RDP login.
  - **`Z:\` drive** (on-demand Google Drive mount via WinFsp): put huge files, datasets, videos, ISOs, or backups here with **0s** download time on boot
  - **Versioned archive (`archive/<run-id>/`)**: overwritten or deleted files during sync are moved to an archive folder in Google Drive instead of being permanently deleted
  - **Safety guard**: backups refuse to run unless the initial boot restore succeeded
  - **Desktop shortcuts**:
    - `Workstation Folder` — opens `C:\Workstation`
    - `Sync Now` — manually saves everything to Google Drive right away
    - `Save & Shut Down Workstation` — runs a final save and cleanly shuts down the GitHub Actions run
    - `Mount Google Drive (Z)` — mounts/remounts your Google Drive folder as `Z:\`

## Required repository secrets

Configure these under **Settings → Secrets and variables → Actions**:

| Secret | Required | Description |
| --- | --- | --- |
| `TAILSCALE_AUTHKEY` | Yes | Reusable, **ephemeral** Tailscale auth key from the Tailscale Admin Console |
| `WORKSTATION_PASSWORD` | Yes | Strong password for the `workstation` Windows account (Windows Server complexity rules apply: 12+ chars, upper/lower/digits/symbols, must not contain `workstation`) |
| `RCLONE_CONF` | Optional | Raw contents of your local `rclone.conf` for Google Drive persistence (works great with 5 TB Google One / Jio Pro plans). If omitted, the workstation still runs without persistence. |

## One-time Google Drive setup (`RCLONE_CONF`)

Run this once on your **local computer** (never inside a public repo or chat):

1. Install rclone locally (`winget install Rclone.Rclone` or download from https://rclone.org/downloads/).
2. Run:
   ```powershell
   rclone config
   ```
   - Press `n` → name it **`gdrive`** (if you pick another name, the workflow auto-detects the first section).
   - Storage type: choose **Google Drive** (`drive`).
   - Scope: choose **`drive.file`** (usually option **`3`** — *"Access to files created by rclone only"*). **This isolates your workstation completely**: Google blocks rclone from seeing, reading, modifying, or deleting any of your personal files/photos/folders in Google Drive.
   - Leave `root_folder_id` **blank** (do not pre-create the folder in the browser when using `drive.file` — let rclone create `cloud-workstation/` itself on the first run; you can still view it in the Google Drive web UI afterwards).
   - Leave Client ID/Secret blank for quick setup (or create your own free Google Cloud OAuth Client ID for faster, rate-limit-free syncing).
   - Complete the browser sign-in with your Google account (e.g., your 5 TB plan).

> **Alternative (lock to a manually created folder):** If you specifically want to lock rclone to a folder you created manually in the Google Drive web UI, create a Google Cloud **Service Account**, share only that one folder with the service account email, and set `root_folder_id` to that folder's ID in `rclone.conf`.
3. Find your config file path:
   ```powershell
   rclone config file
   ```
4. Copy the entire text contents of that `rclone.conf` file and save it as a GitHub Actions secret named **`RCLONE_CONF`** under **Settings → Secrets and variables → Actions**.

Your Google Drive folder structure will be created automatically under `cloud-workstation/` (or whatever you enter in `remote_folder`):

```text
Google Drive/cloud-workstation/
├── sync/
│   ├── Workspace/     <-> C:\Workstation\Workspace
│   ├── Documents/     <-> C:\Workstation\Documents
│   ├── VSCodeUser/    <-> VS Code settings/keybindings/snippets
│   └── UserProfile/   <-> C:\Users\workstation (staged on boot, restored on login)
├── drive/             <-> Mounted live as Z:\ inside RDP
└── archive/<run-id>/  <-- Automatic backups of overwritten/deleted files
```

*(Note on Chrome/Edge sessions: bookmarks, extensions, settings, history, and non-DPAPI app configs/tokens like SSH, Git, and CLI tools restore directly. Windows DPAPI encrypts browser **cookies/saved passwords** per-machine, so Chrome/Edge may still ask you to sign in again on a brand-new runner. Close Chrome/VS Code before clicking **Save & Shut Down Workstation** so locked session files flush cleanly.)*

*(By default, rebuildable caches like `node_modules`, `.venv`, `__pycache__`, and `.tmp` files are skipped via [scripts/rclone-exclude.txt](scripts/rclone-exclude.txt) and [scripts/profile-exclude.txt](scripts/profile-exclude.txt).)*

## Usage

1. Open the **Actions** tab → **Cloud Workstation** → **Run workflow**.
2. Optional inputs:
   - `duration_minutes` — `15` to `320` (default `300`)
   - `install_apps` — install Google Chrome and VS Code (default `true`)
   - `hostname` — custom Tailscale hostname (blank uses `cloud-workstation-<run_id>`)
   - `enable_persistence` — enable Google Drive sync & `Z:\` mount if `RCLONE_CONF` is set (default `true`)
   - `sync_interval_minutes` — background auto-sync interval `5`–`60` (default `10`)
   - `remote_folder` — Google Drive folder name (default `cloud-workstation`)
3. Copy the **Tailscale IPv4** (`100.x.y.z`) from the **Restrict RDP strictly to Tailscale and start service** step logs.
4. Connect with Remote Desktop (`mstsc` on Windows, Windows App on macOS/iOS/Android, or FreeRDP on Linux):
   - **Address:** `<tailscale-ip>:3389`
   - **Username:** `workstation`
   - **Password:** your `WORKSTATION_PASSWORD` secret
5. When done, double-click **`Save & Shut Down Workstation`** on the Desktop (best — guarantees a clean final sync and stops the runner) or cancel the workflow run in GitHub Actions.

## Security & limits

- Port `3389` is never opened to the public internet — all default inbound `Remote Desktop` firewall rules are disabled, and custom rules restrict traffic to the Tailscale interface, Tailscale IP, and `100.64.0.0/10`.
- **Isolated Google Drive access:** Using `scope = drive.file` guarantees Google's API blocks the workstation from touching any personal files outside the files/folders created by rclone, and `Z:\` mounts only `cloud-workstation/drive/` (not your Drive root).
- `WORKSTATION_PASSWORD` and `RCLONE_CONF` are never printed to logs. `rclone.conf` is ACL-restricted while running and deleted in the `if: always()` cleanup step.
- Google Drive's daily upload limit is ~750 GB/day. Keep giant media/archives directly on **`Z:\`** instead of inside `C:\Workstation\Workspace` so boot/shutdown stays fast.
- Using a **private repository** is strongly recommended for cloud workstation workflows (and keeps usage cleaner under GitHub Actions ToS).
