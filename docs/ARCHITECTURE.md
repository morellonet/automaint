# automaint Architecture

## 1. Purpose & Design Philosophy

`automaint` provides predictable, auditable nightly maintenance for single-node Docker Compose hosts—built specifically for small and medium-sized organizations running internal line-of-business (LOB) applications created with agentic development tools alongside standard infrastructure containers.

- **Single-node simplicity:** All scheduling, backup mirroring, image building, rolling updates, and rollback logic run in one lightweight container using bundled `cc.sh` and standard Docker CLI / Compose primitives.
- **Explicit non-goals:** `automaint` does **not** currently aggregate status across multiple hosts or provide a centralized management plane. Each host operates autonomously.
- **Safety invariants:** Never modify running stacks if backup failed; never leave an unhealthy update running when a rollback target exists; never recreate the `automaint` container mid-run (`-self`).

---

## 2. Single-Node Compose Topology

```mermaid
flowchart LR
  subgraph Host["Single Docker Host"]
    Sock["/var/run/docker.sock"]
    StacksDir["STACKS_DIR (mounted 1:1 at host path)"]
    DockerCfg["DOCKER_CONFIG_FILE (ro)"]
    Backups["backups/&lt;stack&gt; &amp; daily/YYYY-MM-DD/"]
    Logs["logs/cc-&lt;node&gt;.log &amp; state/last-run.json"]
  end

  subgraph Container["automaint Container (PUID:PGID + DOCKER_GID, read_only)"]
    Entry["/usr/local/bin/automaint"]
    CC["/usr/local/lib/automaint/cc.sh"]
    Guard["/usr/local/bin/docker (docker-push-guard)"]
    Tmpfs["tmpfs: /tmp (256m) & HOME (64m)"]
  end

  subgraph Siblings["Managed Stacks on Same Host"]
    LOB["Agent-Built LOB Apps (image-builder + healthcheck + restore-test)"]
    Ext["Third-Party Compose Services"]
    VS["Optional: vulnscan Container"]
  end

  Sock <--> Entry
  StacksDir <--> CC
  DockerCfg --> CC
  Entry --> CC
  CC --> Guard
  CC <--> Backups
  Entry --> Logs
  CC <--> LOB
  CC <--> Ext
  Entry -.->|"baseline & daily --maintenance -"| VS
```

### Why Host Paths Mirror 1:1

`cc.sh` executes `docker compose` for sibling stacks from inside the `automaint` container, while the **host's Docker daemon** resolves bind mounts (`./data`, `${PWD}/...`, `${HOME}/.docker/config.json`) on the host filesystem. Mounting `STACKS_DIR` at the exact same path inside the container and setting `TMPDIR=${STACKS_DIR}/automaint/tmp` guarantees compose relative paths and `image-builder` smoke-test mounts behave identically inside `automaint` and in a host shell.

---

## 3. Nightly Pipeline & Failure-Handling Sequence

```mermaid
sequenceDiagram
  participant Cron as automaint Scheduler
  participant HC as External Ping (PING_URL)
  participant CC as Bundled cc.sh
  participant VS as Optional vulnscan
  participant Helper as automaint-restart Helper

  Cron->>HC: GET /start
  alt BACKUP_ENABLED = 1
    Cron->>CC: cc.sh -backup -destination BACKUP_DIR -keep KEEP_DAYS -self automaint
    CC-->>Cron: backup.json (errors?)
    opt RESTORE_TEST_DAY due
      Cron->>Cron: restore_test() -> compose config + SQLite PRAGMA integrity_check + ./restore-test
    end
  end

  opt vulnscan running
    Cron->>VS: docker exec vulnscan baseline
  end

  alt Backup succeeded (or disabled)
    Cron->>CC: cc.sh -buildupdate [-push] -self automaint
    Note over CC: Pass 1: Build local stacks -> Pass 2: Pull & up -d -> Wait healthy -> Rollback unhealthy -> Prune
  else Backup failed
    Cron->>CC: cc.sh -build [-push] -self automaint
    Note over CC: Updates skipped so no stack changes without a fresh backup
  end

  Cron->>Cron: write_report() -> state/last-run.json
  alt Run OK
    Cron->>HC: POST PING_URL (summary)
  else Run FAILED
    Cron->>HC: POST PING_URL/fail (summary)
  end

  opt vulnscan running
    Cron->>VS: docker exec -i vulnscan daily --maintenance - < last-run.json
  end

  opt Newer automaint image pulled
    Cron->>Helper: docker run --rm automaint-restart (sleep 5 && docker compose up -d)
  end
```

### Key Failure & Safety Controls

1. **Backup gate:** Any non-zero exit from `cc.sh -backup` degrades Step 2 from `-buildupdate` to `-build` only.
2. **Healthcheck rollback & circuit breaker:** After `docker compose up -d`, `cc.sh` waits up to `HEALTH_WAIT` seconds (`180s` default) for changed services to be running and `healthy`. On failure, it logs the container's last 30 lines, re-tags the previous image ID, runs `up -d` again, and skips re-pulling that failed image ref for remaining stacks in the same run.
3. **Self-protection (`-self automaint`):** `cc.sh` builds and backs up `automaint` without stopping it; if a newer image arrived, Step 4 launches a short-lived `automaint-restart` helper container to recreate `automaint` cleanly after the run completes.
4. **Push guard (`docker-push-guard`):** Installed at `/usr/local/bin/docker` ahead of `/usr/bin/docker`. Whenever `PUSH != 1`, `docker push`, `docker image push`, and `docker buildx ... --push` fail immediately.

---

## 4. Security Model & Trust Boundaries

| Control | Purpose |
|---|---|
| `docker-compose.yml` mode `644`, `.env` mode `600` | `automaint` mounts `/var/run/docker.sock`, which is equivalent to host root access; restrict write access to the stack owner only. |
| `read_only: true`, `cap_drop: ALL`, `no-new-privileges:true` | Minimizes container runtime mutability; ephemeral writes are isolated to bounded `tmpfs` (`/tmp` 256 MB, `HOME` 64 MB). |
| `docker-push-guard` | Prevents stray build scripts on `PUSH=0` nodes from overwriting registry tags. |
| `BACKUP_ROOT` `chmod 700` | Stack backups include `.env` secrets and keys; backup root is restricted to owner only. |
| `VULNSCAN_CONTAINER=auto` via OCI label | Discovers `vulnscan` cleanly without sharing credentials or mounting `vulnscan`'s private config. |
