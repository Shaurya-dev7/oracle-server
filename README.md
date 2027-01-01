# Oracle Orbit — Three-Script Competing OCI ARM Coordinator

Three independent PowerShell 7 scripts compete simultaneously for Oracle Cloud Infrastructure (OCI) Always Free `VM.Standard.A1.Flex` capacity in `ap-mumbai-1` (Mumbai, India), coordinated by a single shared manager in `orbit-common.ps1`.

| Script | Display Name | Shape / Spec | Role | Log File |
| :--- | :--- | :--- | :--- | :--- |
| `orbit-6gb-A.ps1` | `orbit-6gb-A` | `VM.Standard.A1.Flex` (1 OCPU / 6 GB) | 6 GB Slot A | `logs\orbit-6gb-A.log` |
| `orbit-6gb-B.ps1` | `orbit-6gb-B` | `VM.Standard.A1.Flex` (1 OCPU / 6 GB) | 6 GB Slot B | `logs\orbit-6gb-B.log` |
| `orbit-12gb.ps1` | `orbit-prod` | `VM.Standard.A1.Flex` (2 OCPU / 12 GB) | Preferred 12 GB | `logs\orbit-12gb.log` |

All coordinator decisions, state transitions, lock recoveries, and errors are also recorded in `logs\deployment-coordinator.log`.

---

## Project Structure

```text
Oracle_Orbit/
├── config.json                        # Non-secret OCI, network, image, limit, and coordination config
├── orbit-common.ps1                   # Shared coordinator, locks, state manager, discovery, and safety checks
├── orbit-6gb-A.ps1                    # Window 1: 1 OCPU / 6 GB (orbit-6gb-A)
├── orbit-6gb-B.ps1                    # Window 2: 1 OCPU / 6 GB (orbit-6gb-B)
├── orbit-12gb.ps1                     # Window 3: 2 OCPU / 12 GB (orbit-prod)
├── tests/
│   └── orbit-coordinator.Tests.ps1    # Pester mocked test suite (zero cloud mutations)
├── logs/
│   ├── .orbit-deploy.lock             # Atomic cross-process deployment lock
│   ├── deployment-state.lock          # Atomic cross-process state lock
│   ├── deployment-state.json          # Validated shared deployment state
│   ├── deployment-coordinator.log     # Shared coordinator event log
│   ├── orbit-6gb-A.log
│   ├── orbit-6gb-B.log
│   └── orbit-12gb.log
├── README.md
├── ssh-key-2027-01-01.key_public.pub  # Existing SSH public key (untouched)
└── ssh-key-2027-01-01_pvt.key         # Existing SSH private key (untouched, never read)
```

---

## Strict Always Free Allocation

Configured hard cap (`config.json` → `limits`): **2 OCPU total / 12 GB RAM total** (shared across the tenancy, not per script).

Allowed final outcomes:
1. **`SINGLE_12GB`:** One VM with 2 OCPU / 12 GB (`orbit-prod`).
2. **`DUAL_6GB_PENDING`:** One VM with 1 OCPU / 6 GB (interim state; `orbit-12gb.ps1` exits permanently, the other 6 GB script keeps trying).
3. **`DUAL_6GB_COMPLETE`:** Two VMs with 1 OCPU / 6 GB each (2 OCPU / 12 GB total).

> **Safety rule:** Losing scripts **only exit**. No script in this project ever terminates, stops, or deletes any VM, boot volume, or network resource.

---

## Winner Selection Rules

- **Scenario A — `orbit-12gb.ps1` wins first:** Records `SINGLE_12GB` + winner `orbit-prod`. Both 6 GB scripts detect the winner and exit cleanly (even mid-sleep within ~5 seconds).
- **Scenario B — First 6 GB script wins:** Records `DUAL_6GB_PENDING` + winner OCID. `orbit-12gb.ps1` permanently exits. The second 6 GB script continues searching only if remaining allocation allows 1 OCPU / 6 GB.
- **Scenario C — Second 6 GB script wins:** Records both OCIDs and sets `DUAL_6GB_COMPLETE`. All remaining loops exit cleanly. Both VMs remain running.

---

## Exact Commands — Three Separate PowerShell 7 Windows

### Window 1 — `orbit-6gb-A.ps1`

```powershell
Set-Location 'C:\Users\Shaurya Deep Rai\OneDrive\Desktop\Oracle_Orbit'
Set-ExecutionPolicy -Scope Process Bypass
.\orbit-6gb-A.ps1
```

### Window 2 — `orbit-6gb-B.ps1`

```powershell
Set-Location 'C:\Users\Shaurya Deep Rai\OneDrive\Desktop\Oracle_Orbit'
Set-ExecutionPolicy -Scope Process Bypass
.\orbit-6gb-B.ps1
```

### Window 3 — `orbit-12gb.ps1`

```powershell
Set-Location 'C:\Users\Shaurya Deep Rai\OneDrive\Desktop\Oracle_Orbit'
Set-ExecutionPolicy -Scope Process Bypass
.\orbit-12gb.ps1
```

### Optional: Launch All Three Windows From One Prompt

```powershell
$dir = 'C:\Users\Shaurya Deep Rai\OneDrive\Desktop\Oracle_Orbit'
Start-Process pwsh -ArgumentList '-NoExit','-ExecutionPolicy','Bypass','-Command',"Set-Location '$dir'; .\orbit-6gb-A.ps1"
Start-Process pwsh -ArgumentList '-NoExit','-ExecutionPolicy','Bypass','-Command',"Set-Location '$dir'; .\orbit-6gb-B.ps1"
Start-Process pwsh -ArgumentList '-NoExit','-ExecutionPolicy','Bypass','-Command',"Set-Location '$dir'; .\orbit-12gb.ps1"
```

---

## Coordination, Locking & Fail-Closed Guarantees

1. **Cross-process locks:** `logs\.orbit-deploy.lock` and `logs\deployment-state.lock` use Windows named mutexes + OS-level `FileMode::CreateNew`, recording `owner`, `role`, `pid`, `processStartUtc`, `host`, `acquiredAtUtc`, `expiresAtUtc`, and a unique `token`.
2. **Stale-lock safety:** On the local machine, if the owning PID is still alive (and `processStartUtc` matches), the lock is **never** considered stale — even if TTL expired.
3. **Atomic state replacement:** `logs\deployment-state.json` is validated before read and before write, written to a temp file, flushed to disk (`Flush($true)`), re-parsed to verify validity, and atomically swapped in via `[System.IO.File]::Replace($tmp, $dest, [NullString]::Value)`. Corrupted state throws immediately and is **never** silently reset.
4. **Fail-closed tenancy-wide & multi-region discovery:** Enumerates **every** compartment in the tenancy (`iam compartment list --compartment-id-in-subtree true --access-level ANY --include-root --all`) and **every** subscribed region (`iam region-subscription list --all`), then queries `compute instance list --all` for every `(region, compartment)` pair **without** `-AllowEmptyJson`. If discovering compartments, discovering regions, or inspecting instances in **even one** compartment or region fails (permissions, auth, timeout, empty output, invalid JSON, missing `data`, non-array `data`), the script stops safely immediately. Launch operations always stay strictly in `ap-mumbai-1`.
5. **Conservative quota accounting:** Counts `RUNNING`, `PROVISIONING`, `STARTING`, `STOPPING`, `STOPPED`, `TERMINATING`, `MOVING`, `CREATING_IMAGE`, and `UNKNOWN` `VM.Standard.A1.Flex` instances. Only `TERMINATED` is excluded. Any A1 instance with missing/unknown OCPU or RAM triggers `MANUAL_REVIEW_REQUIRED` and stops all launches.
6. **Timeout recovery:** On ambiguous/timeout launch errors, the script re-queries OCI inside the lock, reconciles state if the VM was created, and stops without launching blindly.
7. **Interruptible 600s retry wait:** Capacity errors retry every 600 seconds, polling local `deployment-state.json` every 5 seconds so losing scripts exit promptly when another script wins.

---

## Monitoring Logs & State

Watch coordinator decisions live:
```powershell
Get-Content 'C:\Users\Shaurya Deep Rai\OneDrive\Desktop\Oracle_Orbit\logs\deployment-coordinator.log' -Tail 25 -Wait
```

Inspect shared deployment state:
```powershell
Get-Content 'C:\Users\Shaurya Deep Rai\OneDrive\Desktop\Oracle_Orbit\logs\deployment-state.json'
```

Watch an individual script log:
```powershell
Get-Content 'C:\Users\Shaurya Deep Rai\OneDrive\Desktop\Oracle_Orbit\logs\orbit-12gb.log' -Tail 20 -Wait
```

---

## Running Mocked Pester Tests

```powershell
pwsh -NoProfile -ExecutionPolicy Bypass -Command "Import-Module Pester -RequiredVersion 3.4.0; Invoke-Pester -Script 'C:\Users\Shaurya Deep Rai\OneDrive\Desktop\Oracle_Orbit\tests\orbit-coordinator.Tests.ps1'"
```

---

## Safe Shutdown

Press **`Ctrl+C`** in each PowerShell window. The `finally` block releases any lock owned by that process (verified by both `token` and `pid`). If a window was force-killed, the next run safely recovers the stale lock after verifying the owner PID is dead.

---

## Troubleshooting

- **Permission error on tenancy-wide compartment discovery:** The script stops intentionally rather than pretending a compartment-only check proves tenancy-wide quota safety. Ensure the `ORACLE` profile has IAM permission to list compartments (`inspect compartments`) and compute instances (`inspect instances`) in the tenancy.
- **Corrupted `deployment-state.json`:** Inspect the file manually; do not delete it until you have verified existing instances in the OCI Console.
- **Security list warning (TCP/22):** Scripts check the configured security list read-only and never modify firewall/security rules. If you use a Network Security Group (NSG), verify inbound TCP/22 there.
- **Multi-region discovery:** Read-only discovery inspects **every** subscribed region returned by `iam region-subscription list` and **every** non-deleted compartment returned by `iam compartment list --access-level ANY`. If your user lacks permission to inspect any compartment or region, the scripts stop intentionally rather than risking hidden A1 allocation. Launches always target `ap-mumbai-1` only.
- **`Get-Acl` warning:** Suppressed via `$env:OCI_CLI_SUPPRESS_FILE_PERMISSIONS_WARNING = 'True'`; this hides the warning only and does not modify Windows NTFS permissions.


---

## GitHub Actions Automation (Free-Friendly, `orbit-state` Branch)

In addition to running locally on Windows, this project includes a cross-platform single-shot GitHub Actions coordinator:

- **`orbit-runner.ps1`:** Runs **one** coordinated check/launch cycle per tick (zero background sleep loops). Supports `-Role auto|preferred|sixGbA|sixGbB` and `-DryRun`.
- **`.github/workflows/oracle-orbit.yml`:** Runs every **30 minutes** (`*/30 * * * *`, ~48 runs/day ≈ 1,440 runs/month — fits GitHub Free private repo minutes) with `concurrency: { group: oracle-orbit-deploy, cancel-in-progress: false }`.
- **`.github/workflows/ci-tests.yml`:** Runs `.gitignore` secret guards, AST syntax checks, `config.json` validation, and mocked Pester tests on every push/PR (zero OCI calls, zero secrets).
- **`.gitignore`:** Blocks `*.key`, `*.pem`, `*_pvt*`, `some_keys.txt`, `.oci/`, `.env*`, `logs/`, `*.log`, `*.lock`, and `*.msi`.

### State Persistence (`orbit-state` Branch)

- Automatically created as an orphan branch on the first live workflow run.
- Stores `deployment-state.json` only — **committed only when meaningful state changes** (`mode`, `winner`, `allocatedOcpus`, `allocatedMemoryInGBs`, or `instances`; ignores timestamp-only refreshes).
- Sanitized run logs are uploaded as short-retention (7-day) workflow artifacts.

### Required GitHub Secrets

Add these in **Settings → Secrets and variables → Actions → New repository secret**:

| Secret | Value |
| :--- | :--- |
| `OCI_USER_OCID` | Your OCI user OCID |
| `OCI_TENANCY_OCID` | Your OCI tenancy OCID |
| `OCI_FINGERPRINT` | Your OCI API key fingerprint |
| `OCI_KEY_CONTENT` | Full contents of `oci_api_key.pem` |
| `SSH_PUBLIC_KEY` | Contents of `ssh-key-2027-01-01.key_public.pub` (public key **only**) |

> Never upload `ssh-key-2027-01-01_pvt.key` or `some_keys.txt` to GitHub.

### Required Repository Settings

1. **Private repository** recommended.
2. **Settings → Actions → General → Workflow permissions:** Allow **Read and write permissions** (so the bot can push `deployment-state.json` to `orbit-state`).
3. **First test safely:** In the **Actions** tab, click **Oracle Orbit Scheduled Coordinator → Run workflow**, set **`dry_run = true`**, and confirm preflight + home-region + tenancy discovery succeed with zero launches.
4. **Instant stop switch:** Set repository variable `ORBIT_ENABLED` = `false` (or disable the workflow in the Actions tab).
5. **Do not dual-run:** Stop your local Windows scripts before enabling the GitHub Actions schedule — local Windows and GitHub runners do not share a lock.
