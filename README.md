# cloud-workstation

Private **Windows RDP cloud workstation** powered by GitHub Actions and secured strictly over **Tailscale**.

> **About Windows 11 vs. Windows Server 2025:** GitHub-hosted runners do not provide a native Windows 11 client image. This workflow uses **`windows-2025`** (Windows Server 2025 Datacenter, OS Build `10.0.26100`), which shares the **Windows 11 24H2 kernel and desktop shell**, boots natively in ~2 minutes with no nested virtualization needed, and supports hardware-speed RDP out of the box.

## What's included

- **Workflow:** [.github/workflows/workstation.yml](.github/workflows/workstation.yml)
  - Runs on `windows-2025` (up to ~5.5 hours / `330` min timeout)
  - Uses `tailscale/github-action@v4`
  - Configurable `workflow_dispatch` inputs (`duration_minutes`, `install_apps`, `hostname`)
  - Hardens Windows Firewall so port `3389` (TCP & UDP) is **only** reachable on the Tailscale interface, Tailscale IPv4, and `100.64.0.0/10`
  - Verifies `TermService`, port `3389`, and active firewall rules before waiting
  - Prints active RDP session changes (`qwinsta`) while running
- **Setup script:** [scripts/setup.ps1](scripts/setup.ps1)
  - Creates/updates the local `workstation` administrator account from `WORKSTATION_PASSWORD`
  - Enables RDP with **NLA** (`UserAuthentication=1`) and **TLS** (`SecurityLayer=2`) required
  - Disables built-in broad `Remote Desktop` firewall rules until Tailscale connects
  - Disables idle RDP disconnects and sleep timers
  - Shows file extensions by default for new logins
  - Optionally installs **Google Chrome** and **VS Code** via Chocolatey

## Required repository secrets

Configure these under **Settings → Secrets and variables → Actions**:

| Secret | Description |
| --- | --- |
| `TAILSCALE_AUTHKEY` | Reusable, **ephemeral** Tailscale auth key from the Tailscale Admin Console |
| `WORKSTATION_PASSWORD` | Password for the local `workstation` Windows account. Must meet Windows Server complexity rules (length + mix of uppercase, lowercase, digits, and/or symbols). |

## Usage

1. Open the **Actions** tab in this repository.
2. Select **Cloud Workstation** → **Run workflow**.
3. Optional inputs:
   - `duration_minutes` — `15` to `320` (default `300`)
   - `install_apps` — install Google Chrome and VS Code (default `true`)
   - `hostname` — custom Tailscale hostname (blank uses `cloud-workstation-<run_id>`)
4. Wait for the **Restrict RDP strictly to Tailscale and start service** step and copy the **Tailscale IPv4** (`100.x.y.z`) from the logs.
5. Make sure your local device is connected to the same Tailscale network, then connect via RDP:
   - **Address:** `<tailscale-ip>:3389`
   - **Username:** `workstation`
   - **Password:** your `WORKSTATION_PASSWORD` secret
   - **Clients:** Remote Desktop Connection (`mstsc`) on Windows, Windows App on macOS/iOS/Android, or FreeRDP (`xfreerdp`) on Linux.
6. **Cancel the workflow run** in GitHub Actions when you are done.

## Security & limits

- Port `3389` is never opened to the public internet — all default inbound `Remote Desktop` firewall rules are disabled, and custom rules restrict traffic to the Tailscale interface, Tailscale IP, and `100.64.0.0/10`.
- `WORKSTATION_PASSWORD` is never printed to logs and is cleared from the process environment immediately after creating the account.
- Everything on the runner is **ephemeral** — all files are wiped when the job ends (GitHub Actions hard limit is 6 hours).
- Keep usage within GitHub Actions terms of service; using a **private repository** is recommended for cloud workstation workflows.
