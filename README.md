# automaint

Nightly maintenance orchestrator for Docker Compose stacks:

1. **Backup** — stops each stack briefly, mirrors it to `BACKUP_DIR` with dated hard-linked snapshots (`KEEP_DAYS`), and restarts it cleanly. (Disable with `BACKUP_ENABLED=0`.)
2. **Restore test** — weekly (default `Sun`) verifies a snapshot by copying every stack to scratch space, validating compose files, checking SQLite database integrity, and running any executable `restore-test` hook.
3. **Build & Update** — rebuilds any stack with an executable `image-builder` or `Dockerfile`, pulls external images, restarts changed containers, waits for healthchecks with automatic rollback on failure, and prunes old dangling/dated tags.
4. **Vulnerability Scan** — if [vulnscan](https://github.com/morellonet/vulnscan) is running on the same host, locks a pre-update CVE baseline before updates and pipes maintenance results into `vulnscan` afterwards so the report shows CVEs resolved per image.
5. **Self-Update & Alerting** — recreates itself via a short-lived helper container when a new `automaint` image arrives, and optionally pings a monitoring URL (such as healthchecks.io) on start, success, or failure.

---

## Quickstart (One-Liner)

Install **automaint** standalone:

```bash
curl -fsSL https://raw.githubusercontent.com/morellonet/automaint/main/install.sh | bash
```

Install **automaint + vulnscan** together in one command (recommended for full nightly updates + vulnerability reporting):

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
| `PUSH` | `0` | `1` on a build/publish host, `0` on pull-only hosts (`docker-push-guard` blocks accidental pushes) |
| `PUSH_STACKS` | *(empty)* | Space-separated stack names to pass `--push` to when `PUSH=1` (empty = all built stacks) |
| `VULNSCAN_CONTAINER` | `auto` | Auto-detect running `vulnscan` container, specify a name, or `off` |
| `VULNSCAN_TIMEOUT` | `3h` | Max wait for `vulnscan` step |
| `PING_URL` | *(empty)* | Optional healthchecks.io URL (`/start`, success, `/fail`) |

Validate configuration anytime:

```bash
docker exec automaint automaint check-config
```

---

## Stack Conventions

### Custom Builds (`image-builder`)
If a stack directory contains an executable `image-builder` script, `cc.sh` runs `./image-builder` (passing `--push` when `PUSH=1` and the stack is eligible). Otherwise, if a `Dockerfile` is present, `cc.sh` runs `docker build --pull -t <stack>:latest .`.

### External Host Paths (`backup-paths`)
A stack with data outside its directory can include a `backup-paths` file (one host path per line; `#` comments; `!pattern` rsync excludes). Mount the parent paths read-only under `/host` in `docker-compose.override.yml` so `automaint` can back them up safely.

### Custom Verification (`restore-test`)
An executable `restore-test` script inside a stack directory is invoked during the weekly restore test with the restored scratch directory as `$1`.

---

## Security & Isolation

- Runs as the host user (`PUID:PGID`) + `DOCKER_GID` with `read_only: true`, `cap_drop: [ALL]`, `no-new-privileges:true`, and bounded tmpfs.
- Because `automaint` mounts `/var/run/docker.sock`, keep `docker-compose.yml` mode `644` and `.env` mode `600`.
- `docker-push-guard` wraps `/usr/local/bin/docker` and refuses `push` / `buildx --push` whenever `PUSH=0`.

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
