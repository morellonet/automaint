# automaint

**Simple, single-node nightly maintenance orchestrator—backups, restore verification, image rebuilds, rolling updates with automatic rollback, and optional vulnerability scanning—for Docker Compose hosts.**

`automaint` keeps internal line-of-business (LOB) applications and third-party Compose stacks backed up, rebuilt on fresh base images, and up to date every night without a Kubernetes cluster or centralized management server.

---

## Design Philosophy & Scope Boundaries

Small and medium-sized organizations building LOB applications with agentic workflows need reliable day-2 maintenance that any engineer or security architect can audit in ten minutes.

`automaint` is deliberately optimized for **single-node operational simplicity**:

- **What it does:** Automates nightly backups with hard-linked snapshots, verifies restores (Compose validation, SQLite integrity, custom `restore-test` hooks), rebuilds locally built LOB images, pulls upstream updates with healthcheck rollback, self-updates, and sends external dead-man's-switch alerts (`PING_URL`).
- **Explicit non-goals (current scope):** `automaint` does **not** currently aggregate results across multiple nodes or provide centralized fleet management. Each host runs its own independent `automaint` container.
- **Safe by default:** If a nightly backup fails, updates are automatically skipped (build-only) so no stack changes without a fresh backup. If an updated container fails its healthcheck, `automaint` rolls the stack back to its previous image ID.

---

## Complementary Ecosystem (Independent by Design)

`automaint` works completely standalone—and pairs automatically with two complementary open-source projects on the same host:

| Project | Role | Relationship |
|---|---|---|
| **[automaint](https://github.com/morellonet/automaint)** | Nightly backup, restore-test, rebuild, update + rollback, self-update, alerting | Works standalone; auto-detects a running `vulnscan` container (`VULNSCAN_CONTAINER=auto`) to trigger baseline + post-update scans |
| **[vulnscan](https://github.com/morellonet/vulnscan)** | Daily Syft/Grype CVE scanning, registry update checks, HTML report & email digest | Works standalone; receives `automaint`'s `last-run.json` via stdin to render the **Nightly maintenance** card and CVEs resolved |
| **[containerize](https://github.com/morellonet/skills/tree/main/skills/containerize)** | Agent skill for packaging existing LOB repos onto minimal bases with `image-builder` and hardened Compose | Generates stacks conforming to `automaint`'s `image-builder`, `healthcheck`, `backup-paths`, and `restore-test` contracts |

---

## Single-Node Architecture & Nightly Flow

```mermaid
flowchart LR
  Host["Docker Host (Single Node)"]
  Stacks["Sibling Compose Stacks (STACKS_DIR)"]

  subgraph AM["automaint Container (morello/automaint)"]
    Sched["automaint Scheduler"]
    CC["Bundled cc.sh Engine"]
    Guard["docker-push-guard (PUSH=0 blocks push)"]
  end

  Backups["Local Backups & Daily Hard-Linked Snapshots"]
  VS["Optional: vulnscan Container (baseline + daily --maintenance -)"]
  Alert["External Alerting (PING_URL: /start, OK, /fail)"]

  Host --> AM
  Sched -->|"1. Backup + Weekly Restore Test"| CC
  CC <--> Backups
  Sched -->|"1b. Pre-update CVE Baseline"| VS
  Sched -->|"2. Rebuild LOB Images & Pull Updates + Rollback"| CC
  CC <--> Stacks
  CC --> Guard
  Sched -->|"3. Post-update Scan + Maintenance JSON"| VS
  Sched -->|"4. Helper Self-Update & Status Ping"| Alert
```

For full architecture details, trust boundaries, and failure-handling sequence diagrams, see [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md). For operational procedures and recovery steps, see [docs/RUNBOOK.md](docs/RUNBOOK.md).

---

## Quickstart (One-Liner)

Install **automaint** standalone:

```bash
curl -fsSL https://raw.githubusercontent.com/morellonet/automaint/main/install.sh | bash
```

Install **automaint + vulnscan** together in one command (recommended for full nightly updates + CVE reporting):

```bash
curl -fsSL https://raw.githubusercontent.com/morellonet/automaint/main/install.sh | bash -s -- --with-vulnscan
```

### Manual Docker Compose Setup

```bash
git clone https://github.com/morellonet/automaint.git
cd automaint
cp env.example .env && chmod 600 .env
echo '{}' > config/docker-config.json
# Edit .env (STACKS_DIR, PUID, PGID, DOCKER_GID, HOST_HOME)
docker compose up -d
```

---

## Day-to-Day Commands

| Task | Command |
|---|---|
| Run maintenance right now | `docker exec automaint automaint run` |
| Show last run result | `docker exec automaint automaint status` |
| Validate configuration | `docker exec automaint automaint check-config` |
| Run restore test on today's snapshot | `docker exec automaint automaint restore-test` |
| Test alerting ping (`PING_URL`) | `docker exec automaint automaint ping-test` |
| Watch logs | `docker logs -f automaint` |

---

## Configuration

Settings can be configured in `.env` (written by `install.sh`) or in the plain-text `config/automaint.conf` file (see [`config/automaint.conf.example`](config/automaint.conf.example)); `.env` values take precedence.

| Variable | Default | Description |
|---|---|---|
| `STACKS_DIR` | *(required)* | Parent directory containing your compose stacks |
| `NODE` | *(auto-detected)* | Short host name for logs and backups |
| `AUTOMAINT_TIME` | `02:00` | Daily start time (24h, in `TZ`) |
| `BACKUP_ENABLED` | `1` | `1` to back up stacks nightly, `0` to skip |
| `BACKUP_DIR` | `<STACKS_DIR>/automaint/backups` | Backup destination |
| `KEEP_DAYS` | `14` | Days of dated snapshots & rotated logs to keep |
| `RESTORE_TEST_DAY` | `Sun` | `Mon`..`Sun`, `daily`, or `off` |
| `PUSH` | `0` | `1` to allow image pushing, `0` on pull-only nodes (`docker-push-guard` blocks accidental pushes) |
| `PUSH_STACKS` | *(empty)* | Space-separated stack names to pass `--push` to when `PUSH=1` (empty = all built stacks) |
| `VULNSCAN_CONTAINER` | `auto` | Auto-detect running `vulnscan` container, specify a name, or `off` |
| `VULNSCAN_TIMEOUT` | `3h` | Max wait for `vulnscan` step |
| `PING_URL` | *(empty)* | Optional healthchecks.io URL (`/start`, success, `/fail`) |

---

## Stack Contracts for Agent-Built LOB Apps

- **Custom builds (`image-builder`):** If a stack directory has an executable `image-builder`, `cc.sh` executes it (passing `--push` only when `PUSH=1` and eligible). Otherwise, if a `Dockerfile` is present, `cc.sh` runs `docker build --pull -t <stack>:latest .`.
- **Automatic rollback (`healthcheck`):** Stacks with `HEALTHCHECK` definitions are waited on after updates (`-healthwait 180`). Unhealthy updates automatically roll back to the pre-update image ID.
- **External host paths (`backup-paths`):** Lists host paths outside the stack directory to mirror into `_paths/` during backup (mounted read-only under `/host` via `docker-compose.override.yml`).
- **Custom verification (`restore-test`):** Executable `restore-test` scripts inside a stack run on the restored scratch copy during weekly restore verification.

---

## Building from Source & Testing

Official images (`morello/automaint`) use Docker Hardened Images (`dhi.io`). Community contributors without `dhi.io` credentials can build using standard Alpine:

```bash
docker build \
  --build-arg ALPINE_RUNTIME=alpine:3.23 \
  --build-arg ALPINE_BUILD=alpine:3.23 \
  -t automaint:latest .
```

Run the test suite:

```bash
python3 -m unittest discover -s tests -v
```

## License

MIT — see [LICENSE](LICENSE).
