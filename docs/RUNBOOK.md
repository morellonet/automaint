# automaint Operations Runbook

Operational guide for deploying, validating, restoring, and troubleshooting `automaint` on a single Docker host.

---

## 1. Deployment & Validation

### One-Liner Install
```bash
# Standalone
curl -fsSL https://raw.githubusercontent.com/morellonet/automaint/main/install.sh | bash

# Combined with vulnscan (recommended)
curl -fsSL https://raw.githubusercontent.com/morellonet/automaint/main/install.sh | bash -s -- --with-vulnscan
```

### Validate Configuration
After editing `.env` or `config/automaint.conf`:
```bash
docker exec automaint automaint check-config
```

### Enable External Dead-Man's-Switch Alerting (`PING_URL`)
1. Create a daily check (e.g., on healthchecks.io with period `1 day` and grace `3 hours`).
2. Set `PING_URL=https://hc-ping.com/<uuid>` in `.env` (mode `600`) or `config/automaint.conf`.
3. Recreate `automaint`: `docker compose up -d`.
4. Verify delivery:
   ```bash
   docker exec automaint automaint ping-test
   ```

### Running Without Backups (`BACKUP_ENABLED=0`)
If snapshots are handled externally (e.g., VM/SAN snapshots), set `BACKUP_ENABLED=0` in `.env` or `config/automaint.conf`. Step 1 and weekly restore tests are skipped cleanly while builds, updates, rollbacks, and `vulnscan` handoffs still run.

---

## 2. Routine Operations

| Operation | Command |
|---|---|
| Run full nightly maintenance immediately | `docker exec automaint automaint run` |
| Inspect last run status & step summary | `docker exec automaint automaint status` |
| Run restore verification on today's snapshot | `docker exec automaint automaint restore-test` |
| Validate config & paths | `docker exec automaint automaint check-config` |
| Watch live container logs | `docker logs -f automaint` |
| Tail full `cc.sh` execution log | `tail -f logs/cc-$(hostname -s).log` |

---

## 3. Restoring a Stack from Backup

Dated hard-linked snapshots live in `<BACKUP_DIR>/daily/YYYY-MM-DD/<stack>/`.

```bash
cd <STACKS_DIR>/<stack>
docker compose down
rsync -a --delete <BACKUP_DIR>/daily/<YYYY-MM-DD>/<stack>/ ./
# If the stack uses backup-paths, restore <BACKUP_DIR>/daily/<YYYY-MM-DD>/<stack>/_paths/ as well
docker compose up -d
```

---

## 4. Troubleshooting

| Symptom | Likely Cause | Resolution |
|---|---|---|
| `automaint` cannot reach `docker.sock` after OS upgrade | Docker Engine upgraded with `live-restore: true`; container holds old unlinked socket inode | Run `docker compose up -d --force-recreate` in the `automaint` directory (or `cc.sh <STACKS_DIR> -rebind` on the host). |
| Update failed & `Rolled back` reported | New image failed `HEALTHCHECK` within 180 s | Inspect the last 30 container log lines captured in `cc-<node>.log`; fix the stack before the next nightly run. |
| `automaint: pushing is disabled on this node (PUSH=0)` | An `image-builder` attempted `docker push` on a `PUSH=0` host | Set `PUSH=1` only on a designated publishing host, or remove `--push` from that stack's build. |
| `restore-test` failed on SQLite DB | Database corrupted or truncated in backup | Check disk space and ensure the stack stops cleanly during `docker compose down` before `rsync`. |
| `vulnscan` step skipped | `vulnscan` container stopped or `VULNSCAN_CONTAINER=off` | Start `vulnscan` or verify `VULNSCAN_CONTAINER=auto`. |
