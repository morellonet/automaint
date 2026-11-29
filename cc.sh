#!/bin/bash

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
TIMESTAMP=$(date "+%Y-%m-%d %H:%M:%S")
START_SECONDS=$SECONDS
DOCKERHUB_USER="${REGISTRY_USER:-${DOCKERHUB_USER:-}}"

# Run counters for end-of-run summary.
DIRS_PROCESSED=0
DIRS_SKIPPED=0
IMAGES_UPDATED=0
IMAGES_UP_TO_DATE=0
IMAGES_BUILT=0
IMAGES_PUSHED=0
BUILDER_PUSH_RUNS=0
BACKUPS_DONE=0
BACKUP_BYTES=0
BACKUP_SIZE_BYTES=0
CLEANUP_RECLAIMED_BYTES=0
CLEANUP_RAN=0
ERRORS=0
UPDATED_SERVICES=()
BUILT_IMAGES=()
PUSHED_IMAGES=()
BUILD_RECORDS=()
UPDATE_RECORDS=()
FAILED_BUILDS=()
FAILED_UPDATES=()
FAILED_BACKUPS=()
BACKUP_SIZES=()
# -buildupdate runs two passes; the build pass's directory counts are kept here.
BUILD_DIRS_PROCESSED=0
BUILD_DIRS_SKIPPED=0
# shellcheck disable=SC2034
DOCKERHUB_LOGGED_IN_USER=""
# shellcheck disable=SC2034
DHI_LOGGED_IN_USER=""
DHI_REGISTRY="dhi.io"

# Defaults; populated by parse_args.
BASE_PATH=""
ACTION=""
PUSH_FLAG=""
PUSH_ONLY=()        # -pushonly <name>...: with -push, only these stacks' builds are pushed
BACKUP_PATH_OVERRIDE=""
BACKUP_STACKS=()    # -backup -stacks <name>...: only these subdirs of BASE_PATH
KEEP_DAYS=""        # -backup -keep <days>: dated snapshots under <destination>/daily/
SELF_STACK=""       # -self <name>: the stack running this cc.sh (never stopped or restarted)
STATUS_PATH=""      # -status <file>: write the run's results as JSON
BACKED_UP=()        # stacks mirrored in this run (for -keep)
SNAPSHOT_DIR=""
SNAPSHOTS_PRUNED=()
ROLLBACK=1          # -norollback: keep a failed update instead of restoring the old image
HEALTH_WAIT=180     # -healthwait <s>: how long an updated container has to become healthy
ROLLED_BACK=()
declare -A FAILED_IMAGE_REFS=() # image refs whose update failed healthcheck in this run
TAGS_KEEP=3         # -keeptags <n>: dated (YYYYMMDD) tags kept per image after builds
TAGS_PRUNED=()
RETRIES=3           # -retries <n>: attempts for pull, build and push (1 = no retry)
LOG_KEEP_DAYS=14    # -logkeep <days>: rotate the log daily, keep this many days (0 = never prune)
LOG_ROTATED=""
LOG_MODE="append"
LOG_PATH_OVERRIDE=""
LOG_PATH="$SCRIPT_DIR/logs/cc-$(hostname -s).log"   # one log per node (the NAS is shared)
ALL_NODES=0         # -all / -fleet: also run the update/action on all other nodes over SSH

print_help() {
    cat <<'HELP'
cc.sh — container controller
A batch controller for docker-compose projects living in sibling directories.

USAGE
  cc.sh <path> <action> [options]
  cc.sh <path> -backup [-stacks <name>...] [-destination <path>] [-keep <days>] [options]

ARGUMENTS
  <path>    Parent directory containing one or more project subdirectories.
            Each subdirectory should contain a docker-compose.yml (and
            optionally an image-builder script or a Dockerfile, for
            -build and -buildupdate).

ACTIONS  (choose one)
  -down     docker compose down in each subdir.
  -up       docker compose up -d in each subdir, then report image digests.
  -rebind   docker compose up -d --force-recreate in each subdir whose
            docker-compose.yml mounts docker.sock (e.g. automaint, vulnscan),
            leaving other stacks untouched. Run this on the host after apt
            updates Docker Engine: live-restore keeps containers running across
            the daemon restart, which leaves them attached to the old unlinked
            /var/run/docker.sock inode until recreated.
  -update   docker compose pull, then up -d. Reports which images changed
            digest versus which were already current.
  -backup [-stacks <name>...] [-destination <path>]
            For each subdir: docker compose down, mirror the directory to
            <destination>/<dirname>/ (rsync --delete if available, cp -a
            otherwise), restart with docker compose up -d. A stack that
            keeps data outside its directory lists those host paths in a
            file named backup-paths (one per line; lines starting with !
            are rsync exclude patterns, # starts a comment): they are
            mirrored, at their full path, into <dirname>/_paths/ while
            the stack is stopped (e.g. a database path outside the stack dir). File modes and
            owners are kept (rsync -a), and the backup root is made 0700,
            because stacks hold secrets (.env files, certificate keys).
            A backup root inside <path> is never treated as a project.
            Both options are optional; -backup alone backs up every
            subdir to BACKUP_ROOT (default: <script_dir>/backups).
  -build    For each subdir: if an executable script named
            'image-builder' exists, run it; it builds and tags the image
            the stack's docker-compose.yml names, locally. Otherwise, if a
            Dockerfile exists, run:
            docker build --pull -t <dirname>:latest .
            Subdirs with neither image-builder nor Dockerfile are
            skipped. Nothing is pushed unless -push is given.
            After all subdirs are processed, a cleanup pass reclaims
            build leftovers: stopped containers, dangling images,
            unused build cache, unused volumes, and unused networks.
            The reclaimed size is reported in the run summary.
  -buildupdate
            -build followed by -update, in one run. Same as giving
            -build -update together. Runs in this order:
              1. Build pass: -build in every subdir (with -push if
                 given). All builds finish before any stack is
                 touched, so the update pass starts stacks on the
                 images just built. (Stacks with locally built images
                 set pull_policy: never, so the pull skips them.)
              2. Update pass: -update in every subdir. For subdirs
                 built in Pass 1, external sidecar services (without
                 pull_policy: never) are still pulled. A subdir whose
                 build failed is still updated, from the image
                 currently in its registry, and the failure is noted.
              3. Cleanup: the -build cleanup, run once at the end, so
                 it also reclaims the old images that the update just
                 replaced.

OPTIONS
  -push                     Publish to Docker Hub as well as building
                            locally. Without it, every build stays local.
                            Combine with -build, or with -build -update
                            (same as -buildupdate); -update alone builds
                            nothing, so -update -push is refused.
                            For subdirs with an image-builder, the script
                            is run with --push and publishes its own tags
                            (local-only builders ignore it).
                            For Dockerfile-only subdirs, <dirname>:latest
                            is retagged <registry_user>/<dirname>:latest and
                            pushed. Before any work runs, the script inspects
                            ~/.docker/config.json (or DOCKER_CONFIG) to detect
                            the logged-in Docker Hub user (or verifies
                            REGISTRY_USER if set); if not logged in and
                            interactive, it prompts for docker login.

  -pushonly <name>...       With -push: push only these stacks' images
                            (names of subdirs of <path>); every other
                            image-builder runs without --push and
                            Dockerfile-only images aren't retagged.

  -stacks <name>...         With -backup: back up only these subdirs of
                            <path>, in the order given (names, not paths;
                            a trailing '/' is ignored, and a name given
                            twice counts once). It takes every word up to
                            the next option, so give <path> first. The
                            other stacks keep running. An unknown name
                            stops the run before any stack is touched.

  -destination <path>       With -backup: mirror to <path>/<dirname>/
                            instead of BACKUP_ROOT, for this run only;
                            no config file is modified.

  -keep <days>              With -backup: after mirroring, also keep a
                            dated snapshot of each stack backed up, in
                            <destination>/daily/YYYY-MM-DD/<dirname>/, and
                            delete snapshots older than <days> days.
                            Snapshots are hard-linked copies of the mirror
                            (cp -al), so unchanged files take no extra space;
                            rsync replaces a changed file rather than
                            editing it, so older snapshots keep their copy.
                            A second run on the same day replaces that
                            day's snapshot of the stacks it backs up.

  -self <name>              The stack (subdir of <path>) whose container is
                            running this cc.sh, e.g. the nightly automaint
                            job. It is never stopped or restarted: -backup
                            copies it without compose down/up, -update
                            pulls its images but doesn't run up -d, and
                            -down/-up skip it. -build builds it as usual.
                            The caller restarts it afterwards.

  -healthwait <seconds>     With -update/-buildupdate: after up -d, every
                            container whose image changed must be healthy
                            within this time (default 180): running, not
                            restarting, and "healthy" if the image has a
                            HEALTHCHECK. If not, the last 30 log lines of
                            failing containers are logged and the stack is
                            rolled back: each changed service's tag is
                            pointed at the image it ran before and up -d
                            runs again. The stack is reported under
                            "Rolled back" (an error), and subsequent stacks
                            in the same run skip re-pulling the failed
                            image ref; the next run tries the update again.

  -norollback               Don't roll back; leave a failed update as is.

  -keeptags <n>             After -build/-buildupdate, keep only the <n>
                            newest dated tags (:YYYYMMDD, as image-builders
                            tag each build) of every image, and remove the
                            older ones (default 3; 0 keeps them all). Tags
                            still used by a container are left alone.

  -retries <n>              Attempts for network-bound steps (compose pull,
                            image-builder / docker build, and docker push)
                            before counting an error, with a short backoff
                            between tries (default 3; 1 disables retries).

  -all                      After finishing on this host, SSH to every other
                            node discovered in logs/automaint-<node>.json, run
                            the corresponding update/action there (-update for
                            build/update runs, or -rebind/-up/-down), and verify
                            that shared container image IDs (automaint, vulnscan)
                            match across all nodes. (Alias: -fleet.) Also syncs
                            non-secret deploy kit files from KIT_ROOT/<stack>/.

  -status <file>            Also write the run's results as JSON to <file>
                            (action, errors, counts, failed builds, updated
                            services, snapshot), for automation.

  -log <mode>               Controls how the log file is opened.
                            mode = append     (default) keep existing log,
                                              append this run
                                  overwrite   truncate the log at start

  -logpath <path>           Set the log file location.
                            Default: <directory of cc.sh>/logs/cc-<host>.log
                            (one log per node: the NAS is shared)
                            The parent directory is created if missing.

  -logkeep <days>           Rotate the log daily and keep <days> days of
                            it (default 14; 0 keeps everything). When a run
                            starts and the log was last written on an
                            earlier day, it is renamed <log>.YYYY-MM-DD
                            (that day) and a new log begins; rotated logs
                            older than <days> days are deleted.

  -help                     Show this help and exit.

OUTPUT
  All log output (commands run, docker output, errors, summary) goes to a
  single log file at -logpath (default: logs/cc-<host>.log next to cc.sh) AND to
  stdout, via tee. The log is rotated daily (see -logkeep). The exit
  status is 0 when the run had no errors, 1 otherwise. Every run ends with a summary block: start/end timestamps,
  run time, directories processed/skipped, action-specific counts (images
  updated, built, pushed, backup destination, stacks named with -stacks,
  backups, bytes transferred), and total errors. -buildupdate reports the
  build and update passes separately, and lists any failed builds.

EXAMPLES
  # Bring every stack under ~/stacks up
  cc.sh ~/stacks -up

  # Pull new images for every stack, then restart
  cc.sh ~/stacks -update

  # Stop each stack, mirror to BACKUP_ROOT, restart
  cc.sh ~/stacks -backup

  # Same, but mirror to a custom destination for this run only
  cc.sh ~/stacks -backup -destination /mnt/backup/stacks

  # Back up only the web and db stacks; the rest keep running
  cc.sh ~/stacks -backup -stacks web db

  # Nightly (automaint): per-host mirror plus 14 days of dated snapshots
  cc.sh ~/stacks -backup -destination /mnt/backup/node1 -keep 14

  # Same, to a custom destination
  cc.sh ~/stacks -backup -stacks web db -destination /mnt/backup/stacks

  # Build a fresh image for every Dockerfile under ~/stacks
  cc.sh ~/stacks -build

  # Build, then publish each image to Docker Hub
  cc.sh ~/stacks -build -push

  # Rebuild every image locally, then pull + restart every stack, in one run
  cc.sh ~/stacks -buildupdate

  # Same, also publishing the built images to Docker Hub
  cc.sh ~/stacks -build -update -push

  # Start a fresh log at a custom path
  cc.sh ~/stacks -update -log overwrite -logpath /var/log/cc.log

  # Recreate stacks that mount docker.sock after a Docker Engine upgrade
  cc.sh ~/stacks -rebind

  # Show this help
  cc.sh -help
HELP
}

# Record the requested action. -build and -update together mean
# -buildupdate; any other second action is an error rather than silently
# replacing the first.
set_action() {
    local new="$1"
    if [ -z "$ACTION" ] || [ "$ACTION" = "$new" ]; then
        ACTION="$new"
        return
    fi
    case "$ACTION:$new" in
        -build:-update|-update:-build|-buildupdate:-build|-buildupdate:-update|-build:-buildupdate|-update:-buildupdate)
            ACTION="-buildupdate"
            ;;
        *)
            echo "Only one action can be given (got $ACTION and $new). -build and -update together mean -buildupdate." >&2
            exit 1
            ;;
    esac
}

parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            -help|-h|--help)
                print_help
                exit 0
                ;;
            -down|-up|-update|-build|-buildupdate)
                set_action "$1"
                ;;
            -rebind|-resocket|-fixsocket)
                set_action "-rebind"
                ;;
            -backup)
                set_action "$1"
                ;;
            -pushonly)
                if [ $# -lt 2 ] || [[ "$2" == -* ]]; then
                    echo "Missing value for -pushonly (expected one or more stack names)" >&2
                    exit 1
                fi
                while [ $# -gt 1 ] && [[ "$2" != -* ]]; do PUSH_ONLY+=("${2%/}"); shift; done
                ;;
            -stacks)
                if [ $# -lt 2 ] || [[ "$2" == -* ]]; then
                    echo "Missing value for -stacks (expected one or more stack names)" >&2
                    exit 1
                fi
                # Every following word up to the next flag is a stack name.
                # A tab-completed "app/" is still the name "app".
                local word
                while [ $# -gt 1 ] && [[ "$2" != -* ]]; do
                    word="$2"
                    while [[ "$word" == ?*/ ]]; do word="${word%/}"; done
                    if [[ "$word" == */* ]]; then
                        echo "-stacks takes stack names (subdirs of <path>), not paths: $2" >&2
                        exit 1
                    fi
                    if [[ " ${BACKUP_STACKS[*]} " != *" $word "* ]]; then
                        BACKUP_STACKS+=("$word")    # a name given twice is backed up once
                    fi
                    shift
                done
                ;;
            -destination)
                shift
                if [ -z "$1" ] || [[ "$1" == -* ]]; then
                    echo "Missing value for -destination" >&2
                    exit 1
                fi
                if [ -n "$BACKUP_PATH_OVERRIDE" ]; then
                    echo "Only one -destination can be given (got $BACKUP_PATH_OVERRIDE and $1)" >&2
                    exit 1
                fi
                BACKUP_PATH_OVERRIDE="$1"
                ;;
            -push)
                PUSH_FLAG="-push"
                ;;
            -norollback)
                ROLLBACK=0
                ;;
            -all|-fleet)
                ALL_NODES=1
                ;;
            -keep|-logkeep|-keeptags|-healthwait|-retries)
                if [ $# -lt 2 ] || ! [[ "$2" =~ ^[0-9]+$ ]]; then
                    echo "$1 needs a numeric value" >&2
                    exit 1
                fi
                case "$1" in
                    -keep)
                        if [ "$2" -lt 1 ]; then echo "-keep needs at least 1 day" >&2; exit 1; fi
                        KEEP_DAYS="$2" ;;
                    -logkeep) LOG_KEEP_DAYS="$2" ;;
                    -keeptags) TAGS_KEEP="$2" ;;
                    -healthwait) HEALTH_WAIT="$2" ;;
                    -retries)
                        if [ "$2" -lt 1 ]; then echo "-retries needs at least 1 attempt" >&2; exit 1; fi
                        RETRIES="$2" ;;
                esac
                shift
                ;;
            -self|-status)
                if [ $# -lt 2 ] || [ -z "$2" ] || [[ "$2" == -* ]]; then
                    echo "Missing value for $1" >&2
                    exit 1
                fi
                if [ "$1" = "-self" ]; then SELF_STACK="${2%/}"; else STATUS_PATH="$2"; fi
                shift
                ;;
            -log)
                shift
                if [ -z "$1" ] || [[ "$1" == -* ]]; then
                    echo "Missing value for -log (expected 'append' or 'overwrite')" >&2
                    exit 1
                fi
                LOG_MODE="$1"
                ;;
            -logpath)
                shift
                if [ -z "$1" ] || [[ "$1" == -* ]]; then
                    echo "Missing value for -logpath" >&2
                    exit 1
                fi
                LOG_PATH_OVERRIDE="$1"
                ;;
            -*)
                echo "Unknown flag: $1" >&2
                exit 1
                ;;
            *)
                if [ -z "$BASE_PATH" ]; then
                    BASE_PATH="$1"
                elif [ "$ACTION" = "-backup" ]; then
                    echo "Unexpected argument after -backup: $1 (use -stacks <name>... or -destination <path>)" >&2
                    exit 1
                else
                    echo "Unexpected argument: $1" >&2
                    exit 1
                fi
                ;;
        esac
        shift
    done

    if [[ "$LOG_MODE" != "append" && "$LOG_MODE" != "overwrite" ]]; then
        echo "Invalid -log mode: '$LOG_MODE' (must be 'append' or 'overwrite')" >&2
        exit 1
    fi

    if [ -n "$LOG_PATH_OVERRIDE" ]; then
        LOG_PATH="$LOG_PATH_OVERRIDE"
    fi

    mkdir -p "$(dirname "$LOG_PATH")" 2>/dev/null

    if [ "$LOG_MODE" = "overwrite" ]; then
        : > "$LOG_PATH"
    fi
    rotate_log
}

# Daily log rotation: a log last written on an earlier day becomes
# <log>.YYYY-MM-DD (that day; appended to if it exists), and rotated logs
# older than LOG_KEEP_DAYS days are deleted. Runs before anything is logged.
rotate_log() {
    local today day cutoff f
    today=$(date +%F)
    if [ -s "$LOG_PATH" ]; then
        day=$(date -r "$LOG_PATH" +%F 2>/dev/null)
        if [ -n "$day" ] && [ "$day" != "$today" ]; then
            cat "$LOG_PATH" >> "$LOG_PATH.$day" && : > "$LOG_PATH" && LOG_ROTATED="$LOG_PATH.$day"
        fi
    fi
    [ "$LOG_KEEP_DAYS" -gt 0 ] || return 0
    cutoff=$(date -d "-$((LOG_KEEP_DAYS - 1)) days" +%F)
    for f in "$LOG_PATH".????-??-??; do
        [ -f "$f" ] || continue
        [[ "${f##*.}" < "$cutoff" ]] && rm -f "$f"
    done
}

RED=$(tput setaf 1)
GREEN=$(tput setaf 2)
YELLOW=$(tput setaf 3)
CYAN=$(tput setaf 6)
RESET=$(tput sgr0)

# If running as root via sudo, try to use the invoking user's docker config
if [ "$EUID" -eq 0 ] && [ -n "$SUDO_USER" ]; then
    SUDO_HOME=$(eval echo "~$SUDO_USER")
    if [ -f "$SUDO_HOME/.docker/config.json" ]; then
        export DOCKER_CONFIG="$SUDO_HOME/.docker"
    fi
fi

log() {
    echo -e "$1" | tee -a "$LOG_PATH"
}

# Run a command, teeing its output to LOG_PATH, up to RETRIES times with a
# short backoff (5s, 15s, 30s…) on transient network, registry or CDN errors.
run_logged_retry() {
    local label="$1"; shift
    local attempt=1 rc delay
    while :; do
        "$@" 2>&1 | tee -a "$LOG_PATH"
        rc="${PIPESTATUS[0]}"
        [ "$rc" -eq 0 ] && return 0
        [ "$attempt" -ge "$RETRIES" ] && return "$rc"
        delay=$(( attempt == 1 ? 5 : attempt * 15 - 15 ))
        log "${YELLOW}${label} failed (exit $rc, attempt $attempt/$RETRIES); retrying in ${delay}s…${RESET}"
        sleep "$delay"
        attempt=$((attempt + 1))
    done
}

format_bytes() {
    local bytes="${1:-0}"
    awk -v b="$bytes" 'BEGIN {
        if (b >= 1099511627776) printf "%.2f TB", b/1099511627776;
        else if (b >= 1073741824) printf "%.2f GB", b/1073741824;
        else if (b >= 1048576) printf "%.2f MB", b/1048576;
        else if (b >= 1024) printf "%.2f KB", b/1024;
        else printf "%d B", b;
    }'
}

format_duration() {
    local total="$1"
    local h=$((total / 3600))
    local m=$(( (total % 3600) / 60 ))
    local s=$((total % 60))
    if [ "$h" -gt 0 ]; then
        printf "%dh %dm %ds" "$h" "$m" "$s"
    elif [ "$m" -gt 0 ]; then
        printf "%dm %ds" "$m" "$s"
    else
        printf "%ds" "$s"
    fi
}

print_summary() {
    local duration=$((SECONDS - START_SECONDS))
    local end_timestamp
    end_timestamp=$(date "+%Y-%m-%d %H:%M:%S")
    log ""
    log "${CYAN}════════════════════════════════════════════════${RESET}"
    log "${CYAN}Run summary${RESET}"
    log "${CYAN}════════════════════════════════════════════════${RESET}"
    log "  Started:          $TIMESTAMP"
    log "  Completed:        $end_timestamp"
    log "  Run time:         $(format_duration "$duration")"
    log "  Action:           $ACTION${PUSH_FLAG:+ $PUSH_FLAG}"
    case "$ACTION" in
        -build|-buildupdate) log "  Push:             $([ -n "$PUSH_FLAG" ] && echo "on (Docker Hub)${PUSH_ONLY[*]:+, only ${PUSH_ONLY[*]}}" || echo "off (local images only)")" ;;
    esac
    log "  Path:             $BASE_PATH"
    log "  Log file:         $LOG_PATH ($LOG_MODE; ${LOG_KEEP_DAYS:-0} days kept)"
    [ -n "$SELF_STACK" ] && log "  Self:             $SELF_STACK (not stopped or restarted)"
    if [ "$ACTION" != "-buildupdate" ]; then
        log "  Directories:      $DIRS_PROCESSED processed, $DIRS_SKIPPED skipped"
    fi

    case "$ACTION" in
        -update)
            log "  Images checked:   $((IMAGES_UPDATED + IMAGES_UP_TO_DATE))"
            log "  Images updated:   $IMAGES_UPDATED"
            if [ "${#UPDATED_SERVICES[@]}" -gt 0 ]; then
                for svc in "${UPDATED_SERVICES[@]}"; do
                    log "                      - $svc"
                done
            fi
            log "  Already current:  $IMAGES_UP_TO_DATE"
            ;;
        -up|-rebind)
            log "  Images checked:   $IMAGES_UP_TO_DATE"
            ;;
        -build)
            log "  Images built:     $IMAGES_BUILT"
            if [ "$PUSH_FLAG" = "-push" ]; then
                log "  Images pushed:    $IMAGES_PUSHED by cc.sh (${DOCKERHUB_USER:-registry}/*), $BUILDER_PUSH_RUNS image-builders run with --push"
            fi
            if [ "$CLEANUP_RAN" -eq 1 ]; then
                log "  Cleanup:          reclaimed $(format_bytes "$CLEANUP_RECLAIMED_BYTES"), ${#TAGS_PRUNED[@]} old dated tags removed"
            fi
            ;;
        -buildupdate)
            log "  Build pass:       $BUILD_DIRS_PROCESSED directories, $BUILD_DIRS_SKIPPED skipped (no image-builder or Dockerfile)"
            log "  Images built:     $IMAGES_BUILT"
            if [ "${#FAILED_BUILDS[@]}" -gt 0 ]; then
                log "  ${RED}Builds failed:    ${#FAILED_BUILDS[@]}${RESET}"
                for d in "${FAILED_BUILDS[@]}"; do
                    log "                      - $d"
                done
            fi
            if [ "$PUSH_FLAG" = "-push" ]; then
                log "  Images pushed:    $IMAGES_PUSHED by cc.sh (${DOCKERHUB_USER:-registry}/*), $BUILDER_PUSH_RUNS image-builders run with --push"
            fi
            log "  Update pass:      $DIRS_PROCESSED updated, $DIRS_SKIPPED skipped (no docker-compose.yml)"
            log "  Images checked:   $((IMAGES_UPDATED + IMAGES_UP_TO_DATE))"
            log "  Images updated:   $IMAGES_UPDATED"
            if [ "${#UPDATED_SERVICES[@]}" -gt 0 ]; then
                for svc in "${UPDATED_SERVICES[@]}"; do
                    log "                      - $svc"
                done
            fi
            log "  Already current:  $IMAGES_UP_TO_DATE"
            if [ "$CLEANUP_RAN" -eq 1 ]; then
                log "  Cleanup:          reclaimed $(format_bytes "$CLEANUP_RECLAIMED_BYTES"), ${#TAGS_PRUNED[@]} old dated tags removed"
            fi
            ;;
        -backup)
            log "  Backup dest:      $BACKUP_ROOT"
            if [ "${#BACKUP_STACKS[@]}" -gt 0 ]; then
                log "  Stacks:           ${BACKUP_STACKS[*]}"
            fi
            log "  Backups copied:   $BACKUPS_DONE"
            log "  Backup size:      $(format_bytes "$BACKUP_SIZE_BYTES")"
            log "  Data transferred: $(format_bytes "$BACKUP_BYTES")"
            if [ -n "$SNAPSHOT_DIR" ]; then
                log "  Snapshot:         $SNAPSHOT_DIR (keeping $KEEP_DAYS days)"
                [ "${#SNAPSHOTS_PRUNED[@]}" -gt 0 ] && log "  Snapshots removed: ${SNAPSHOTS_PRUNED[*]}"
            fi
            ;;
    esac

    if [ "${#ROLLED_BACK[@]}" -gt 0 ]; then
        log "  ${RED}Rolled back:      ${ROLLED_BACK[*]} (update not healthy; previous images restored)${RESET}"
    fi
    if [ "${#FAILED_UPDATES[@]}" -gt 0 ]; then
        log "  ${RED}Stacks not started: ${#FAILED_UPDATES[@]}${RESET}"
        for d in "${FAILED_UPDATES[@]}"; do
            log "                      - $d"
        done
    fi
    if [ "$ERRORS" -gt 0 ]; then
        log "  ${RED}Errors:           $ERRORS${RESET}"
    else
        log "  ${GREEN}Errors:           0${RESET}"
    fi
    log "${CYAN}════════════════════════════════════════════════${RESET}"
    [ -n "$STATUS_PATH" ] && write_status
}

# -status: the run's results as JSON (names are directory/service names,
# which need no escaping beyond quotes and backslashes).
json_list() {
    local out="" x
    for x in "$@"; do
        x=${x//\\/\\\\}; x=${x//\"/\\\"}
        out+="${out:+,}\"$x\""
    done
    printf '[%s]' "$out"
}

json_raw_list() {
    local out="" x
    for x in "$@"; do
        out+="${out:+,}$x"
    done
    printf '[%s]' "$out"
}

json_kv_int() {
    local out="" x k v
    for x in "$@"; do
        k="${x%:*}"; v="${x##*:}"
        k=${k//\\/\\\\}; k=${k//\"/\\\"}
        out+="${out:+,}\"$k\":$v"
    done
    printf '{%s}' "$out"
}

write_status() {
    mkdir -p "$(dirname "$STATUS_PATH")" 2>/dev/null
    cat > "$STATUS_PATH.tmp" <<JSON && mv "$STATUS_PATH.tmp" "$STATUS_PATH"
{
  "action": "$ACTION",
  "push": $([ -n "$PUSH_FLAG" ] && echo true || echo false),
  "path": "$BASE_PATH",
  "started": "$TIMESTAMP",
  "finished": "$(date "+%Y-%m-%d %H:%M:%S")",
  "seconds": $((SECONDS - START_SECONDS)),
  "errors": $ERRORS,
  "dirs_processed": $DIRS_PROCESSED,
  "dirs_skipped": $DIRS_SKIPPED,
  "build_dirs": $BUILD_DIRS_PROCESSED,
  "images_built": $IMAGES_BUILT,
  "built_images": $(json_list "${BUILT_IMAGES[@]}"),
  "pushed_images": $(json_list "${PUSHED_IMAGES[@]}"),
  "builds": $(json_raw_list "${BUILD_RECORDS[@]}"),
  "images_pushed": $IMAGES_PUSHED,
  "builder_push_runs": $BUILDER_PUSH_RUNS,
  "failed_builds": $(json_list "${FAILED_BUILDS[@]}"),
  "images_updated": $IMAGES_UPDATED,
  "images_current": $IMAGES_UP_TO_DATE,
  "updated_services": $(json_list "${UPDATED_SERVICES[@]}"),
  "updates": $(json_raw_list "${UPDATE_RECORDS[@]}"),
  "stacks_not_started": $(json_list "${FAILED_UPDATES[@]}"),
  "rolled_back": $(json_list "${ROLLED_BACK[@]}"),
  "backups_done": $BACKUPS_DONE,
  "backup_bytes": $BACKUP_BYTES,
  "backup_size_bytes": $BACKUP_SIZE_BYTES,
  "backup_sizes": $(json_kv_int "${BACKUP_SIZES[@]}"),
  "failed_backups": $(json_list "${FAILED_BACKUPS[@]}"),
  "backup_root": "$BACKUP_ROOT",
  "backed_up": $(json_list "${BACKED_UP[@]}"),
  "snapshot": "$SNAPSHOT_DIR",
  "snapshots_removed": $(json_list "${SNAPSHOTS_PRUNED[@]}"),
  "cleanup_bytes": $CLEANUP_RECLAIMED_BYTES,
  "tags_removed": $(json_list "${TAGS_PRUNED[@]}"),
  "log": "$LOG_PATH"
}
JSON
}

print_header() {
    log "${CYAN}cc.sh - container controller${RESET}"
    log "${YELLOW}Started at $TIMESTAMP${RESET}\n"
    [ -n "$LOG_ROTATED" ] && log "${CYAN}Earlier log moved to $LOG_ROTATED (keeping $LOG_KEEP_DAYS days)${RESET}\n"
}

print_image_info() {
    local service="$1"
    local img_id tag digest
    img_id=$(docker compose images -q "$service" 2>/dev/null | head -n 1)
    if [ -z "$img_id" ]; then
        log "${RED}[!] No image found for service: $service${RESET}"
        return
    fi
    tag=$(docker inspect --format='{{if .RepoTags}}{{index .RepoTags 0}}{{end}}' "$img_id" 2>/dev/null)
    digest=$(docker inspect --format='{{if .RepoDigests}}{{index .RepoDigests 0}}{{end}}' "$img_id" 2>/dev/null)
    log "${GREEN}Service: $service${RESET}"
    [ -n "$tag" ]    && log "  Tag: $tag"
    [ -n "$digest" ] && log "  Digest: $digest"
    IMAGES_UP_TO_DATE=$((IMAGES_UP_TO_DATE + 1))
}

BACKUP_ROOT="${BACKUP_ROOT:-$SCRIPT_DIR/backups}"

# Return the username currently authenticated to the registry whose
# auths-key contains the given hostname substring (e.g. "docker.io",
# "dhi.io"). Prints the user and exits 0 on hit; exits 1 otherwise.
get_registry_user() {
    local host="$1"
    local config_file="${DOCKER_CONFIG:-$HOME/.docker}/config.json"
    [ -f "$config_file" ] || return 1
    python3 - "$config_file" "$host" <<'PYEOF'
import json, base64, sys
config_path, host = sys.argv[1], sys.argv[2]
try:
    cfg = json.load(open(config_path))
    for k, v in cfg.get("auths", {}).items():
        if host in k:
            a = v.get("auth", "")
            if a:
                print(base64.b64decode(a).decode().split(":", 1)[0])
                sys.exit(0)
except Exception:
    pass
sys.exit(1)
PYEOF
}

get_docker_hub_user() {
    get_registry_user "docker.io"
}

ensure_dockerhub_login() {
    local user
    user=$(get_docker_hub_user 2>/dev/null || true)
    if [ -z "$DOCKERHUB_USER" ] && [ -n "$user" ]; then
        DOCKERHUB_USER="$user"
    fi
    if [ -n "$DOCKERHUB_USER" ] && [ "$user" = "$DOCKERHUB_USER" ]; then
        log "${GREEN}Authenticated to Docker Hub as $DOCKERHUB_USER.${RESET}"
        return 0
    fi
    if [ ! -t 0 ]; then
        log "${RED}Docker Hub login required for -push (run 'docker login' or set REGISTRY_USER).${RESET}"
        return 1
    fi
    if [ -z "$DOCKERHUB_USER" ]; then
        read -rp "Docker Hub username: " DOCKERHUB_USER
        [ -n "$DOCKERHUB_USER" ] || { log "${RED}No Docker Hub username entered.${RESET}"; return 1; }
    elif [ -n "$user" ]; then
        log "${YELLOW}Currently logged in to Docker Hub as '$user', need to switch to '$DOCKERHUB_USER'.${RESET}"
    else
        log "${YELLOW}Not logged in to Docker Hub.${RESET}"
    fi
    local pw
    read -rsp "Docker Hub password for $DOCKERHUB_USER: " pw
    echo
    if echo "$pw" | docker login -u "$DOCKERHUB_USER" --password-stdin 2>&1 | tee -a "$LOG_PATH"; then
        log "${GREEN}Logged in to Docker Hub as $DOCKERHUB_USER.${RESET}"
        # shellcheck disable=SC2034
        DOCKERHUB_LOGGED_IN_USER="$DOCKERHUB_USER"
        return 0
    else
        log "${RED}Docker Hub login failed.${RESET}"
        return 1
    fi
}

# Silent runtime login check for a single registry.
#   $1 = auths-key host substring used to detect an existing login
#        (e.g. "docker.io", "dhi.io")
#   $2 = human-friendly label (e.g. "Docker Hub", "DHI (dhi.io)")
#   $3 = docker-login endpoint. Empty means default (Docker Hub);
#        otherwise the registry hostname (e.g. "dhi.io")
#   $4 = name of the global variable to store the logged-in user in
# If logged in, notes the account. If not, offers an interactive login
# or a "continue without login" option. Never blocks the run.
check_registry_login_state() {
    local host="$1" label="$2" endpoint="$3" var_name="$4"
    local user
    user=$(get_registry_user "$host" 2>/dev/null)
    if [ -n "$user" ]; then
        log "${GREEN}${label}: authenticated as '$user'.${RESET}"
        printf -v "$var_name" '%s' "$user"
        return 0
    fi

    log "${YELLOW}${label}: not logged in.${RESET}"

    # No TTY? Can't prompt — carry on unauthenticated.
    if [ ! -t 0 ]; then
        log "${YELLOW}No interactive terminal; continuing without ${label} login.${RESET}"
        printf -v "$var_name" '%s' ""
        return 0
    fi

    local choice
    read -rp "Log in to ${label} now? [y]es / [n]o (continue without login): " choice
    case "$choice" in
        y|Y|yes|YES)
            local login_user login_pw
            read -rp "${label} username: " login_user
            if [ -z "$login_user" ]; then
                log "${YELLOW}No username entered; continuing without ${label} login.${RESET}"
                printf -v "$var_name" '%s' ""
                return 0
            fi
            read -rsp "${label} password for $login_user: " login_pw
            echo
            if echo "$login_pw" | docker login ${endpoint:+"$endpoint"} -u "$login_user" --password-stdin 2>&1 | tee -a "$LOG_PATH"; then
                log "${GREEN}${label}: logged in as '$login_user'.${RESET}"
                printf -v "$var_name" '%s' "$login_user"
                return 0
            else
                log "${RED}${label} login failed; continuing without ${label} login.${RESET}"
                printf -v "$var_name" '%s' ""
                return 0
            fi
            ;;
        *)
            log "${YELLOW}Continuing without ${label} login.${RESET}"
            printf -v "$var_name" '%s' ""
            return 0
            ;;
    esac
}

check_dockerhub_login_state() {
    check_registry_login_state "docker.io" "Docker Hub" "" "DOCKERHUB_LOGGED_IN_USER"
}

check_dhi_login_state() {
    check_registry_login_state "$DHI_REGISTRY" "DHI ($DHI_REGISTRY)" "$DHI_REGISTRY" "DHI_LOGGED_IN_USER"
}

push_to_registry() {
    local src_tag="$1"
    [ -z "$src_tag" ] || [ "$src_tag" = "<none>:<none>" ] && return 0
    [ -n "$DOCKERHUB_USER" ] || { log "${RED}Cannot push $src_tag: DOCKERHUB_USER is empty${RESET}"; ERRORS=$((ERRORS + 1)); return 1; }
    local name_tag="${src_tag##*/}"
    local remote_tag="$DOCKERHUB_USER/$name_tag"
    log "${CYAN}Tagging $src_tag as $remote_tag${RESET}"
    docker tag "$src_tag" "$remote_tag" 2>&1 | tee -a "$LOG_PATH"
    log "${CYAN}Pushing $remote_tag${RESET}"
    if run_logged_retry "docker push $remote_tag" docker push "$remote_tag"; then
        IMAGES_PUSHED=$((IMAGES_PUSHED + 1))
    else
        ERRORS=$((ERRORS + 1))
    fi
}

# Extract bytes from docker prune "Total reclaimed space: 1.23GB" /
# builder prune "Total:  456MB" style lines. Prints 0 when nothing matches.
parse_reclaimed_bytes() {
    awk '
        BEGIN { total = 0 }
        /^Total( reclaimed space)?:/ {
            # Grab the size token — either "1.23GB" or "1.23 GB".
            line = $0
            sub(/^[^:]*:[[:space:]]*/, "", line)
            if (match(line, /[0-9]+(\.[0-9]+)?[[:space:]]*[KMGT]?B/)) {
                token = substr(line, RSTART, RLENGTH)
                gsub(/[[:space:]]/, "", token)
                if (match(token, /[0-9.]+/)) {
                    num = substr(token, RSTART, RLENGTH) + 0
                    unit = substr(token, RSTART + RLENGTH)
                    mult = 1
                    if (unit == "KB") mult = 1024
                    else if (unit == "MB") mult = 1048576
                    else if (unit == "GB") mult = 1073741824
                    else if (unit == "TB") mult = 1099511627776
                    total += num * mult
                }
            }
        }
        END { printf "%.0f", total }
    '
}

# Reclaim build leftovers after a -build run: stopped containers, dangling
# images, unused build cache, unused volumes, and unused networks. Each
# prune is run separately so the log clearly shows what was removed.
# Each build adds a dated tag (:YYYYMMDD) that's never dangling, so without
# this they pile up: keep the TAGS_KEEP newest per repository, untag the rest.
# A tag a container still uses can't be removed, and is left (rmi refuses).
prune_dated_tags() {
    [ "$TAGS_KEEP" -gt 0 ] || return 0
    local repo tag
    log "${CYAN}Removing dated image tags beyond the newest $TAGS_KEEP per image…${RESET}"
    while read -r repo; do
        while read -r tag; do
            if docker rmi "$repo:$tag" >/dev/null 2>&1; then
                TAGS_PRUNED+=("$repo:$tag")
                log "  untagged $repo:$tag"
            else
                log "${YELLOW}  kept $repo:$tag (in use)${RESET}"
            fi
        done < <(docker image ls --format '{{.Tag}}' "$repo" | grep -E '^[0-9]{8}$' | sort -r | tail -n +$((TAGS_KEEP + 1)))
    done < <(docker image ls --format '{{.Repository}} {{.Tag}}' | awk '$2 ~ /^[0-9]{8}$/ { print $1 }' | sort -u)
}

build_cleanup() {
    log ""
    log "${CYAN}Cleaning up build remnants…${RESET}"
    CLEANUP_RAN=1
    prune_dated_tags

    local step out bytes
    local -a step_args
    for step in \
        "container prune -f" \
        "image prune -f" \
        "builder prune -f" \
        "volume prune -f" \
        "network prune -f"
    do
        log "${CYAN}Running: docker $step${RESET}"
        read -r -a step_args <<< "$step"
        out=$(docker "${step_args[@]}" 2>&1)
        echo "$out" | tee -a "$LOG_PATH"
        bytes=$(echo "$out" | parse_reclaimed_bytes)
        [ -n "$bytes" ] && CLEANUP_RECLAIMED_BYTES=$((CLEANUP_RECLAIMED_BYTES + bytes))
    done
}

backup_directory() {
    local src="$1"
    local name
    name=$(basename "$src")
    local dest="$BACKUP_ROOT/$name"

    log "${CYAN}Backing up $src to $dest${RESET}"
    # Stacks hold secrets (.env, certificate keys): keep the backup root
    # private to its owner; rsync -a keeps each file's own mode.
    mkdir -p "$BACKUP_ROOT" && chmod 700 "$BACKUP_ROOT" 2>/dev/null
    mkdir -p "$dest" || { log "${RED}Could not create $dest${RESET}"; ERRORS=$((ERRORS + 1)); return 1; }

    local rc=0
    if command -v rsync >/dev/null 2>&1; then
        local rsync_out
        rsync_out=$(rsync -a --delete --exclude=/_paths --info=stats2 "$src"/ "$dest"/ 2>&1)
        rc=$?
        echo "$rsync_out" | tee -a "$LOG_PATH"
        local bytes
        bytes=$(echo "$rsync_out" | grep -i "Total transferred file size" | grep -oE '[0-9,]+' | head -1 | tr -d ',')
        if [ -n "$bytes" ]; then
            BACKUP_BYTES=$((BACKUP_BYTES + bytes))
        fi
    else
        cp -a "$src"/. "$dest"/ 2>&1 | tee -a "$LOG_PATH"
        rc="${PIPESTATUS[0]}"
        if [ "$rc" -eq 0 ]; then
            local du_bytes
            du_bytes=$(du -sb "$dest" 2>/dev/null | awk '{print $1}')
            [ -n "$du_bytes" ] && BACKUP_BYTES=$((BACKUP_BYTES + du_bytes))
        fi
    fi

    [ "$rc" -eq 0 ] && [ -f "$src/backup-paths" ] && { backup_extra_paths "$src/backup-paths" "$dest/_paths" || rc=1; }

    if [ "$rc" -eq 0 ]; then
        BACKUPS_DONE=$((BACKUPS_DONE + 1))
        BACKED_UP+=("$name")
        local stack_bytes
        stack_bytes=$(du -sb "$dest" 2>/dev/null | awk '{print $1}')
        if [ -n "$stack_bytes" ]; then
            BACKUP_SIZE_BYTES=$((BACKUP_SIZE_BYTES + stack_bytes))
            BACKUP_SIZES+=("$name:$stack_bytes")
        fi
    else
        ERRORS=$((ERRORS + 1))
        FAILED_BACKUPS+=("$name")
    fi
}

# backup-paths: host paths outside the stack dir, mirrored at their full
# path under <dest>/_paths/ (rsync -R). Inside the automaint container the
# host's / is mounted read-only at CC_HOST_ROOT, so the paths are read there.
backup_extra_paths() {
    local list="$1" out="$2" line rc=0 excludes=() paths=() p
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%%#*}"; line="${line%"${line##*[![:space:]]}"}"
        [ -z "$line" ] && continue
        if [[ "$line" == '!'* ]]; then excludes+=(--exclude="${line#!}"); else paths+=("$line"); fi
    done < "$list"
    mkdir -p "$out"
    for p in "${paths[@]}"; do
        log "${CYAN}  extra path (backup-paths): $p${RESET}"
        if [ -n "${CC_HOST_ROOT:-}" ]; then
            # /host/./var/app/...: -R keeps the part after /./ as the path.
            rsync -aR --delete "${excludes[@]}" "$CC_HOST_ROOT/.$p" "$out/" 2>&1 | tee -a "$LOG_PATH"
        else
            rsync -aR --delete "${excludes[@]}" "$p" "$out/" 2>&1 | tee -a "$LOG_PATH"
        fi
        [ "${PIPESTATUS[0]}" -eq 0 ] || { log "${RED}  could not copy $p${RESET}"; rc=1; }
    done
    return $rc
}

# -keep: snapshot today's mirrors of the stacks backed up in this run into
# <destination>/daily/YYYY-MM-DD/, then delete snapshot days older than
# KEEP_DAYS. Hard links (cp -al) cost no space for unchanged files; where
# the filesystem can't hard-link, a full copy is made instead.
snapshot_backups() {
    local today cutoff name d
    today=$(date +%F)
    cutoff=$(date -d "-$((KEEP_DAYS - 1)) days" +%F)
    SNAPSHOT_DIR="$BACKUP_ROOT/daily/$today"
    log ""
    log "${CYAN}Snapshot of today's backups: $SNAPSHOT_DIR (keeping $KEEP_DAYS days)${RESET}"
    mkdir -p "$SNAPSHOT_DIR" || { log "${RED}Could not create $SNAPSHOT_DIR${RESET}"; ERRORS=$((ERRORS + 1)); return 1; }
    for name in "${BACKED_UP[@]}"; do
        rm -rf "${SNAPSHOT_DIR:?}/$name"
        if ! cp -al "$BACKUP_ROOT/$name" "$SNAPSHOT_DIR/$name" 2>/dev/null; then
            rm -rf "${SNAPSHOT_DIR:?}/$name"
            log "${YELLOW}Hard links failed for $name; making a full copy${RESET}"
            cp -a "$BACKUP_ROOT/$name" "$SNAPSHOT_DIR/$name" 2>&1 | tee -a "$LOG_PATH"
            if [ "${PIPESTATUS[0]}" -ne 0 ]; then ERRORS=$((ERRORS + 1)); continue; fi
        fi
        log "  $name"
    done
    for d in "$BACKUP_ROOT"/daily/????-??-??; do
        [ -d "$d" ] || continue
        if [[ "$(basename "$d")" < "$cutoff" ]]; then
            if rm -rf "$d"; then
                SNAPSHOTS_PRUNED+=("$(basename "$d")")
                log "${CYAN}Removed snapshot older than $KEEP_DAYS days: $d${RESET}"
            else
                log "${RED}Could not remove $d${RESET}"; ERRORS=$((ERRORS + 1))
            fi
        fi
    done
}

# Wait until every container of the stack in $PWD is up: running, not
# restarting, and healthy where the image has a HEALTHCHECK. Containers get
# 15 s to settle first (a crash loop shows up as restarting or exited).
# Returns 1, after logging which container failed, if they aren't within
# HEALTH_WAIT seconds.
wait_healthy() {
    local deadline=$((SECONDS + HEALTH_WAIT)) c state pending
    sleep 15
    while :; do
        pending=0
        for c in $(docker compose ps -a -q 2>/dev/null); do
            state=$(docker inspect -f '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}} {{.Name}}' "$c" 2>/dev/null)
            case "$state" in
                "running healthy "*|"running none "*) ;;
                "running starting "*) pending=1 ;;
                *)
                    log "${RED}  not healthy: ${state##* /} (${state% *})${RESET}"
                    log "${YELLOW}  last 30 log lines from ${state##* /}:${RESET}"
                    docker logs --tail 30 "$c" 2>&1 | sed 's/^/    /' | tee -a "$LOG_PATH"
                    return 1
                    ;;
            esac
        done
        [ "$pending" -eq 0 ] && return 0
        if [ "$SECONDS" -ge "$deadline" ]; then
            log "${RED}  still starting after ${HEALTH_WAIT}s${RESET}"
            for c in $(docker compose ps -a -q 2>/dev/null); do
                state=$(docker inspect -f '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}} {{.Name}}' "$c" 2>/dev/null)
                case "$state" in
                    "running healthy "*|"running none "*) ;;
                    *)
                        log "${YELLOW}  last 30 log lines from ${state##* /} (${state% *}):${RESET}"
                        docker logs --tail 30 "$c" 2>&1 | sed 's/^/    /' | tee -a "$LOG_PATH"
                        ;;
                esac
            done
            return 1
        fi
        sleep 5
    done
}

# Sync non-secret deploy kit files between KIT_ROOT/<stack> (defaulting to
# $SCRIPT_DIR/<stack>) and $PWD: on the build host (where ./image-builder exists),
# newer local kit files refresh the kit dir; on follower nodes (no ./image-builder),
# differing kit files update the node's local stack dir before compose runs.
sync_kit_files() {
    local stack kit f
    stack=$(basename "$PWD")
    kit="${KIT_ROOT:-$SCRIPT_DIR}/$stack"
    [ -d "$kit" ] && [ -f "$kit/docker-compose.yml" ] || return 0
    for f in docker-compose.yml docker-compose.blkio.yml env.example install install.sh README.md nginx.conf nginx.default.conf; do
        [ -f "$kit/$f" ] || continue
        if [ -x "image-builder" ]; then
            if [ -f "$f" ] && [ "$f" -nt "$kit/$f" ] && ! cmp -s "$f" "$kit/$f"; then
                cp -f "$f" "$kit/$f" 2>/dev/null && log "${CYAN}Refreshed deploy kit: $kit/$f${RESET}"
            fi
        else
            if [ ! -f "$f" ] || ! cmp -s "$kit/$f" "$f"; then
                cp -f "$kit/$f" "$f" 2>/dev/null && log "${CYAN}Synced $stack/$f from deploy kit ($kit/$f)${RESET}"
            fi
        fi
    done
    [ -f "docker-compose.yml" ] && chmod 644 "docker-compose.yml" 2>/dev/null
    [ -f "docker-compose.blkio.yml" ] && chmod 644 "docker-compose.blkio.yml" 2>/dev/null
    [ -f "nginx.conf" ] && chmod 644 "nginx.conf" 2>/dev/null
    [ -f "nginx.default.conf" ] && chmod 644 "nginx.default.conf" 2>/dev/null
    [ -f "install" ] && chmod 755 "install" 2>/dev/null
    [ -f "install.sh" ] && chmod 755 "install.sh" 2>/dev/null
    [ -f ".env" ] && chmod 600 ".env" 2>/dev/null
}

# Snapshot per-service digests before pull, compare after. Doing the diff
# after `docker compose pull` would see only the new digest on both sides.
update_directory() {
    local nostart="${1:-}"    # "nostart": pull only (the -self stack)
    local built_img="${2:-}"  # image name built locally in Pass 1 of -buildupdate
    local services svc img_id tag digest old_digest cfg
    local -A pre_digests pre_ids svc_imgs svc_pull_policies svc_built_pass1

    sync_kit_files

    services=$(docker compose config --services)
    cfg=$(docker compose config --format json 2>/dev/null)
    while IFS='|' read -r svc svc_img svc_pp; do
        [ -n "$svc" ] || continue
        svc_imgs[$svc]="$svc_img"
        svc_pull_policies[$svc]="$svc_pp"
    done < <(printf '%s' "$cfg" | python3 -c '
import json, sys
try:
    svcs = json.load(sys.stdin).get("services", {})
except Exception:
    svcs = {}
for name, obj in svcs.items():
    img = obj.get("image", "")
    pp = obj.get("pull_policy", "")
    print(f"{name}|{img}|{pp}")
' 2>/dev/null)

    local pull_services=()
    for svc in $services; do
        img_id=$(docker compose images -q "$svc" 2>/dev/null | head -n 1)
        [ -n "$img_id" ] && pre_digests[$svc]=$(docker inspect --format='{{if .RepoDigests}}{{index .RepoDigests 0}}{{end}}' "$img_id" 2>/dev/null)
        # The full ID of the image each service runs now: what a rollback restores.
        [ -n "$img_id" ] && pre_ids[$svc]=$(docker image inspect -f '{{.Id}}' "$img_id" 2>/dev/null)

        if [ -n "$built_img" ] && {
            [ "${svc_pull_policies[$svc]:-}" = "never" ] ||
            [ "${svc_imgs[$svc]:-}" = "${built_img}:latest" ] ||
            [ "${svc_imgs[$svc]:-}" = "${DOCKERHUB_USER}/${built_img}:latest" ];
        }; then
            svc_built_pass1[$svc]=1
        fi

        if [ "${svc_pull_policies[$svc]:-}" = "never" ] || [ -n "${svc_built_pass1[$svc]:-}" ]; then
            continue
        elif [ -n "${svc_imgs[$svc]:-}" ] && [ -n "${FAILED_IMAGE_REFS[${svc_imgs[$svc]}]:-}" ]; then
            log "${YELLOW}Skipping pull for $svc (${svc_imgs[$svc]}): image failed healthcheck earlier in this run${RESET}"
            continue
        fi
        pull_services+=("$svc")
    done

    if [ "${#pull_services[@]}" -gt 0 ]; then
        log "${CYAN}Running: docker compose pull ${pull_services[*]}${RESET}"
        if ! run_logged_retry "docker compose pull" docker compose pull "${pull_services[@]}"; then
            log "${RED}docker compose pull failed in $PWD${RESET}"
            ERRORS=$((ERRORS + 1))
        fi
    fi

    local stack_rolled_back=0
    if [ "$nostart" = "nostart" ]; then
        log "${YELLOW}$(basename "$PWD") is the stack running this cc.sh (-self): pulled, not restarted.${RESET}"
    else
        log "${CYAN}Running: docker compose up -d${RESET}"
        docker compose up -d 2>&1 | tee -a "$LOG_PATH"
        local up_rc="${PIPESTATUS[0]}"
        # Services now running a different image than before the update.
        local changed=() now
        for svc in $services; do
            now=$(docker compose images -q "$svc" 2>/dev/null | head -n 1)
            now=$(docker image inspect -f '{{.Id}}' "$now" 2>/dev/null)
            [ -n "${pre_ids[$svc]:-}" ] && [ "$now" != "${pre_ids[$svc]}" ] && changed+=("$svc")
        done
        if [ "${#changed[@]}" -gt 0 ] && [ "$ROLLBACK" -eq 1 ]; then
            log "${CYAN}New image for ${changed[*]}: waiting up to ${HEALTH_WAIT}s for the stack to be healthy${RESET}"
            if [ "$up_rc" -eq 0 ] && wait_healthy; then
                log "${GREEN}  healthy${RESET}"
            else
                rollback_stack "${changed[@]}"
                stack_rolled_back=1
                up_rc=0    # reported as rolled back instead
            fi
        fi
        if [ "$up_rc" -ne 0 ]; then
            log "${RED}docker compose up -d failed in $PWD${RESET}"
            ERRORS=$((ERRORS + 1))
            FAILED_UPDATES+=("$(basename "$PWD")")
        fi
    fi

    for svc in $services; do
        img_id=$(docker compose images -q "$svc" 2>/dev/null | head -n 1)
        # -self: the running container still has the old image; compare the pulled tag.
        if [ "$nostart" = "nostart" ]; then
            local ref="${svc_imgs[$svc]:-}"
            [ -n "$ref" ] && img_id=$(docker image inspect --format '{{.Id}}' "$ref" 2>/dev/null || echo "$img_id")
        fi
        if [ -z "$img_id" ]; then
            log "${RED}[!] No image found for service: $svc${RESET}"
            continue
        fi
        tag=$(docker inspect --format='{{if .RepoTags}}{{index .RepoTags 0}}{{end}}' "$img_id" 2>/dev/null)
        digest=$(docker inspect --format='{{if .RepoDigests}}{{index .RepoDigests 0}}{{end}}' "$img_id" 2>/dev/null)
        old_digest="${pre_digests[$svc]:-}"
        local post_id="$img_id"
        [[ "$post_id" != sha256:* ]] && post_id=$(docker image inspect -f '{{.Id}}' "$img_id" 2>/dev/null || true)

        log "${GREEN}Service: $svc${RESET}"
        [ -n "$tag" ] && log "  Tag: $tag"

        if [ -n "${svc_built_pass1[$svc]:-}" ]; then
            log "  ${CYAN}Built locally in Pass 1${RESET}"
            IMAGES_UP_TO_DATE=$((IMAGES_UP_TO_DATE + 1))
        elif [ "$stack_rolled_back" -eq 1 ]; then
            log "  Current Digest: ${digest:-$old_digest}"
            log "  ${YELLOW}Rolled back to previous image${RESET}"
            IMAGES_UP_TO_DATE=$((IMAGES_UP_TO_DATE + 1))
        elif [ -n "$digest" ] && [ "$old_digest" != "$digest" ] && { [ -z "${pre_ids[$svc]:-}" ] || [ "$post_id" != "${pre_ids[$svc]}" ]; }; then
            [ -n "$old_digest" ] && log "  Previous Digest: $old_digest"
            log "  ${YELLOW}Updated Digest:${RESET} $digest"
            IMAGES_UPDATED=$((IMAGES_UPDATED + 1))
            UPDATED_SERVICES+=("$(basename "$PWD")/$svc")
            local svc_img="${svc_imgs[$svc]:-$tag}"
            UPDATE_RECORDS+=("{\"stack\":\"$(basename "$PWD")\",\"service\":\"$svc\",\"image\":\"$svc_img\",\"old_id\":\"${pre_ids[$svc]:-}\",\"new_id\":\"$post_id\"}")
        else
            log "  Current Digest: ${digest:-$old_digest}"
            log "  ${CYAN}No new image pulled${RESET}"
            IMAGES_UP_TO_DATE=$((IMAGES_UP_TO_DATE + 1))
        fi
    done
}

# Put each named service of the stack in $PWD back on the image it ran
# before this update (pre_ids, from update_directory): point its compose
# image tag at that image and run up -d again. The new image stays pulled,
# untagged, until the cleanup; the next run tries the update again.
rollback_stack() {
    local stack svc ref cfg
    stack=$(basename "$PWD")
    log "${RED}Rolling back $stack ($*): the update didn't come up healthy${RESET}"
    cfg=$(docker compose config --format json 2>/dev/null)
    for svc in "$@"; do
        ref=$(printf '%s' "$cfg" | python3 -c 'import json,sys; print(json.load(sys.stdin)["services"][sys.argv[1]].get("image",""))' "$svc" 2>/dev/null)
        if [ -z "$ref" ]; then
            log "${RED}  $svc has no image: in its compose file; can't roll it back${RESET}"
            continue
        fi
        FAILED_IMAGE_REFS["$ref"]=1
        docker tag "${pre_ids[$svc]}" "$ref" 2>&1 | tee -a "$LOG_PATH"
        log "  $svc: $ref → ${pre_ids[$svc]:7:12} (the image it ran before)"
    done
    docker compose up -d 2>&1 | tee -a "$LOG_PATH"
    if wait_healthy; then
        log "${YELLOW}  $stack is back on its previous images${RESET}"
    else
        log "${RED}  $stack is still unhealthy after the rollback: needs a look${RESET}"
        FAILED_UPDATES+=("$stack")
    fi
    ROLLED_BACK+=("$stack")
    ERRORS=$((ERRORS + 1))
}

# -push, narrowed by -pushonly: does the stack in $PWD get pushed?
stack_pushes() {
    [ "$PUSH_FLAG" = "-push" ] || return 1
    [ "${#PUSH_ONLY[@]}" -eq 0 ] && return 0
    [[ " ${PUSH_ONLY[*]} " == *" $(basename "$PWD") "* ]]
}

run_in_dirs() {
    local root="$1"
    local mode="$2"

    local backup_real
    backup_real=$(readlink -f "$BACKUP_ROOT" 2>/dev/null)
    local dirs=() name
    if [ "${#BACKUP_STACKS[@]}" -gt 0 ]; then
        for name in "${BACKUP_STACKS[@]}"; do
            dirs+=("$root/$name/")
        done
    else
        dirs=("$root"/*/)
    fi
    for dir in "${dirs[@]}" ; do
        [ -d "$dir" ] || continue
        # A backup root given inside <path> is not a project.
        if [ -n "$backup_real" ] && [ "$(readlink -f "$dir")" = "$backup_real" ]; then
            continue
        fi
        cd "$dir" || continue

        log "\n${YELLOW}Processing directory: $dir${RESET}"

        if [ "$mode" = "-build" ]; then
            if [ ! -x "image-builder" ] && [ ! -f "Dockerfile" ]; then
                log "${CYAN}No image-builder script or Dockerfile in $dir, skipping.${RESET}"
                DIRS_SKIPPED=$((DIRS_SKIPPED + 1))
                cd - >/dev/null || continue
                continue
            fi
        elif [ "$mode" = "-rebind" ]; then
            if [ ! -f "docker-compose.yml" ] || ! grep -q 'docker\.sock' docker-compose.yml 2>/dev/null; then
                log "${CYAN}Does not mount docker.sock in $dir, skipping.${RESET}"
                DIRS_SKIPPED=$((DIRS_SKIPPED + 1))
                cd - >/dev/null || continue
                continue
            fi
        else
            if [ ! -f "docker-compose.yml" ]; then
                log "${RED}No docker-compose.yml in $dir, skipping.${RESET}"
                DIRS_SKIPPED=$((DIRS_SKIPPED + 1))
                cd - >/dev/null || continue
                continue
            fi
        fi

        DIRS_PROCESSED=$((DIRS_PROCESSED + 1))

        local is_self=""
        [ -n "$SELF_STACK" ] && [ "$(basename "${dir%/}")" = "$SELF_STACK" ] && is_self=1
        if [ -n "$is_self" ] && { [ "$mode" = "-down" ] || [ "$mode" = "-up" ] || [ "$mode" = "-rebind" ]; }; then
            log "${YELLOW}$SELF_STACK is the stack running this cc.sh (-self); skipping $mode.${RESET}"
            cd - >/dev/null || continue
            continue
        fi

        case "$mode" in
            -down)
                log "${CYAN}Running: docker compose down${RESET}"
                docker compose down 2>&1 | tee -a "$LOG_PATH"
                ;;
            -up)
                sync_kit_files
                log "${CYAN}Running: docker compose up -d${RESET}"
                docker compose up -d 2>&1 | tee -a "$LOG_PATH"
                services=$(docker compose config --services)
                for svc in $services; do
                    print_image_info "$svc"
                done
                ;;
            -rebind)
                sync_kit_files
                log "${CYAN}Running: docker compose up -d --force-recreate (re-binding docker.sock)${RESET}"
                docker compose up -d --force-recreate 2>&1 | tee -a "$LOG_PATH"
                if [ "${PIPESTATUS[0]}" -ne 0 ]; then
                    log "${RED}docker compose up -d --force-recreate failed in $PWD${RESET}"
                    ERRORS=$((ERRORS + 1))
                    FAILED_UPDATES+=("$(basename "$PWD")")
                else
                    services=$(docker compose config --services)
                    for svc in $services; do
                        print_image_info "$svc"
                    done
                fi
                ;;
            -update)
                local name failed build_failed="" built_img_name=""
                name=$(basename "${dir%/}")
                for failed in "${FAILED_BUILDS[@]}"; do
                    if [ "$failed" = "$name" ]; then
                        build_failed=1
                        log "${YELLOW}The build for $name failed earlier in this run; updating from the image currently in its registry.${RESET}"
                    fi
                done
                if [ "$ACTION" = "-buildupdate" ] && [ -z "$build_failed" ] && { [ -x "image-builder" ] || [ -f "Dockerfile" ]; }; then
                    if [ -x "image-builder" ]; then
                        built_img_name=$(grep -oE 'IMAGE:?="?[a-zA-Z0-9._-]+' image-builder | head -1 | sed -E 's/IMAGE:?="?//')
                    fi
                    [ -z "$built_img_name" ] && built_img_name="$name"
                fi
                update_directory "${is_self:+nostart}" "$built_img_name"
                ;;
            -backup)
                if [ -n "$is_self" ]; then
                    log "${YELLOW}$SELF_STACK is the stack running this cc.sh (-self): copying it without stopping it.${RESET}"
                    backup_directory "$PWD"
                else
                    log "${CYAN}Running: docker compose down${RESET}"
                    docker compose down 2>&1 | tee -a "$LOG_PATH"
                    if [ "${PIPESTATUS[0]}" -ne 0 ]; then
                        log "${RED}docker compose down failed in $PWD — skipping backup of running stack${RESET}"
                        ERRORS=$((ERRORS + 1))
                        FAILED_BACKUPS+=("$(basename "$PWD")")
                    else
                        backup_directory "$PWD"
                    fi
                    log "${CYAN}Running: docker compose up -d${RESET}"
                    docker compose up -d 2>&1 | tee -a "$LOG_PATH"
                    if [ "${PIPESTATUS[0]}" -ne 0 ]; then
                        log "${RED}docker compose up -d failed in $PWD${RESET}"
                        ERRORS=$((ERRORS + 1))
                        FAILED_UPDATES+=("$(basename "$PWD")")
                    fi
                fi
                ;;
            -build)
                local tag rc builder_mode img_name="" pre_build_id post_build_id
                if [ -x "image-builder" ]; then
                    img_name=$(grep -oE 'IMAGE:?="?[a-zA-Z0-9._-]+' image-builder | head -1 | sed -E 's/IMAGE:?="?//')
                fi
                [ -z "$img_name" ] && img_name=$(basename "${dir%/}")
                tag="${img_name}:latest"
                pre_build_id=$(docker image inspect -f '{{.Id}}' "$tag" 2>/dev/null || true)
                if [ -x "image-builder" ]; then
                    builder_mode="image-builder"
                    local builder_args=()
                    stack_pushes && builder_args=(--push)
                    log "${GREEN}image-builder script found in $dir — using it instead of direct docker build.${RESET}"
                    log "${CYAN}Running: ./image-builder${builder_args[*]:+ ${builder_args[*]}}${RESET}"
                    run_logged_retry "./image-builder" ./image-builder "${builder_args[@]}"
                    rc=$?
                elif [ -f "image-builder" ]; then
                    builder_mode="docker"
                    log "${YELLOW}image-builder file present in $dir but not executable — ignoring it.${RESET}"
                    log "${CYAN}Falling back to direct docker build.${RESET}"
                    log "${CYAN}Running: docker build --pull -t $tag .${RESET}"
                    run_logged_retry "docker build" docker build --pull -t "$tag" .
                    rc=$?
                else
                    builder_mode="docker"
                    log "${CYAN}No image-builder script in $dir — proceeding with direct docker build.${RESET}"
                    log "${CYAN}Running: docker build --pull -t $tag .${RESET}"
                    run_logged_retry "docker build" docker build --pull -t "$tag" .
                    rc=$?
                fi
                if [ "$rc" -eq 0 ]; then
                    if [ "$builder_mode" = "image-builder" ]; then
                        log "${GREEN}image-builder completed successfully (exit 0).${RESET}"
                    else
                        log "${GREEN}docker build completed successfully (exit 0).${RESET}"
                    fi
                    IMAGES_BUILT=$((IMAGES_BUILT + 1))
                    BUILT_IMAGES+=("$tag")
                    post_build_id=$(docker image inspect -f '{{.Id}}' "$tag" 2>/dev/null || true)
                    local pushed_json=false
                    # An image-builder publishes its own tags when given --push.
                    if stack_pushes; then
                        pushed_json=true
                        PUSHED_IMAGES+=("$tag")
                        if [ "$builder_mode" = "image-builder" ]; then
                            BUILDER_PUSH_RUNS=$((BUILDER_PUSH_RUNS + 1))
                        else
                            push_to_registry "$tag"
                        fi
                    fi
                    BUILD_RECORDS+=("{\"stack\":\"$(basename "${dir%/}")\",\"image\":\"$tag\",\"pushed\":$pushed_json,\"old_id\":\"$pre_build_id\",\"new_id\":\"$post_build_id\"}")
                else
                    if [ "$builder_mode" = "image-builder" ]; then
                        log "${RED}image-builder failed (exit $rc).${RESET}"
                    else
                        log "${RED}docker build failed (exit $rc).${RESET}"
                    fi
                    ERRORS=$((ERRORS + 1))
                    FAILED_BUILDS+=("$(basename "${dir%/}")")
                fi
                ;;
            *)
                log "${RED}Unknown action: $mode${RESET}"
                ;;
        esac

        cd - >/dev/null || continue
    done
}

# Discover follower nodes from $SCRIPT_DIR/logs/automaint-<node>.json
# (excluding this host), run the corresponding action over SSH, and verify
# that shared images (automaint, vulnscan) run the same image ID.
run_all_nodes() {
    local this_host node f remote_action
    this_host=$(hostname -s)
    case "$ACTION" in
        -build|-buildupdate|-update) remote_action="-update" ;;
        -rebind|-up|-down) remote_action="$ACTION" ;;
        *)
            log "${YELLOW}-all: skipping remote nodes for action $ACTION${RESET}"
            return 0
            ;;
    esac
    for f in "$SCRIPT_DIR"/logs/automaint-*.json; do
        [ -f "$f" ] || continue
        node="${f##*/automaint-}"
        node="${node%.json}"
        [ -n "$node" ] && [ "$node" != "$this_host" ] || continue
        log "\n${CYAN}════ Remote node: $node ($remote_action) ════${RESET}"
        if ! ssh -o BatchMode=yes -o ConnectTimeout=10 "$node" "'$SCRIPT_DIR/cc.sh' '$BASE_PATH' '$remote_action'" 2>&1 | tee -a "$LOG_PATH"; then
            log "${RED}Remote run ($remote_action) failed on $node${RESET}"
            ERRORS=$((ERRORS + 1))
            continue
        fi
        if [ "$remote_action" = "-update" ] || [ "$remote_action" = "-rebind" ] || [ "$remote_action" = "-up" ]; then
            local cname local_img local_dig remote_dig
            for cname in automaint vulnscan; do
                local_img=$(docker inspect -f '{{.Image}}' "$cname" 2>/dev/null || true)
                [ -n "$local_img" ] || continue
                local_dig=$(docker image inspect -f '{{if .RepoDigests}}{{index .RepoDigests 0}}{{else}}{{.Id}}{{end}}' "$local_img" 2>/dev/null || true)
                remote_dig=$(ssh -o BatchMode=yes -o ConnectTimeout=10 "$node" "img=\$(docker inspect -f '{{.Image}}' '$cname' 2>/dev/null) && [ -n \"\$img\" ] && docker image inspect -f '{{if .RepoDigests}}{{index .RepoDigests 0}}{{else}}{{.Id}}{{end}}' \"\$img\" 2>/dev/null" || true)
                if [ -n "$remote_dig" ] && [ "$local_dig" != "$remote_dig" ]; then
                    log "${RED}Digest mismatch on $node for $cname: local $local_dig vs $node $remote_dig${RESET}"
                    ERRORS=$((ERRORS + 1))
                elif [ -n "$remote_dig" ]; then
                    log "${GREEN}Verified $node/$cname matches $this_host ($remote_dig)${RESET}"
                fi
            done
        fi
    done
}

main() {
    parse_args "$@"
    print_header

    if [[ -z "$BASE_PATH" || -z "$ACTION" ]]; then
        log "${RED}Usage: $0 <path> [-down | -up | -rebind | -update | -backup [-stacks <name>...] [-destination <path>] [-keep <days>] | -build [-update] [-push] | -buildupdate [-push]] [-pushonly <name>...] [-self <name>] [-healthwait <s>] [-norollback] [-keeptags <n>] [-retries <n>] [-status <file>] [-log <append|overwrite>] [-logpath <path>] [-logkeep <days>]${RESET}"
        log "${RED}Run '$0 -help' for full usage and examples.${RESET}"
        exit 1
    fi

    if [ -n "$BACKUP_PATH_OVERRIDE" ]; then
        if [ "$ACTION" != "-backup" ]; then
            log "${RED}-destination is only valid alongside -backup${RESET}"
            exit 1
        fi
        BACKUP_ROOT="$BACKUP_PATH_OVERRIDE"
    fi

    if [ "${#BACKUP_STACKS[@]}" -gt 0 ] && [ "$ACTION" != "-backup" ]; then
        log "${RED}-stacks is only valid alongside -backup${RESET}"
        exit 1
    fi
    if [ -n "$KEEP_DAYS" ] && [ "$ACTION" != "-backup" ]; then
        log "${RED}-keep is only valid alongside -backup${RESET}"
        exit 1
    fi
    if [ -n "$SELF_STACK" ] && [ ! -d "$BASE_PATH/$SELF_STACK" ]; then
        log "${RED}-self: no such stack directory: $BASE_PATH/$SELF_STACK${RESET}"
        exit 1
    fi

    # Check every named stack before any is stopped.
    local name
    for name in "${BACKUP_STACKS[@]}"; do
        if [ "$name" = "." ] || [ "$name" = ".." ] || [ ! -d "$BASE_PATH/$name" ]; then
            log "${RED}No such stack directory: $BASE_PATH/$name${RESET}"
            exit 1
        fi
    done

    if ! docker info >/dev/null 2>&1; then
        log "${RED}Cannot connect to the Docker daemon at /var/run/docker.sock (is dockerd running, or was docker.sock recreated by a Docker upgrade while this container stayed up via live-restore?). Run '$0 $BASE_PATH -rebind' on the host.${RESET}"
        ERRORS=$((ERRORS + 1))
        print_summary
        exit 1
    fi

    check_dockerhub_login_state
    check_dhi_login_state

    if [ -n "$PUSH_FLAG" ]; then
        if [ "$ACTION" != "-build" ] && [ "$ACTION" != "-buildupdate" ]; then
            log "${RED}-push needs a build: use -build -push, or -build -update -push (-update alone builds nothing)${RESET}"
            exit 1
        fi
        if [ "${#PUSH_ONLY[@]}" -gt 0 ]; then
            log "${CYAN}Pushing only: ${PUSH_ONLY[*]}${RESET}"
        fi
        if ! ensure_dockerhub_login; then
            log "${RED}Cannot continue without Docker Hub login.${RESET}"
            exit 1
        fi
    fi

    if [ "$ACTION" = "-buildupdate" ]; then
        log "\n${CYAN}════ Pass 1 of 2: build ════${RESET}"
        run_in_dirs "$BASE_PATH" "-build"
        BUILD_DIRS_PROCESSED=$DIRS_PROCESSED
        BUILD_DIRS_SKIPPED=$DIRS_SKIPPED
        DIRS_PROCESSED=0
        DIRS_SKIPPED=0
        log "\n${CYAN}════ Pass 2 of 2: update ════${RESET}"
        run_in_dirs "$BASE_PATH" "-update"
        # One cleanup after both passes also reclaims the images the update replaced.
        build_cleanup
    else
        run_in_dirs "$BASE_PATH" "$ACTION"

        if [ "$ACTION" = "-build" ]; then
            build_cleanup
        fi
        if [ "$ACTION" = "-backup" ] && [ -n "$KEEP_DAYS" ]; then
            snapshot_backups
        fi
    fi

    if [ "$ALL_NODES" -eq 1 ]; then
        run_all_nodes
    fi

    print_summary
    [ "$ERRORS" -eq 0 ]
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
