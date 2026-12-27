#!/usr/bin/env bash
# ci-jobvm-watch.sh — the just-in-time watcher: polls GitHub for queued jobs
# that name this machine's standing label, and starts one ci-jobvm factory per
# repository for them — one VM per job, as ever.
#
# Owner decision 2026-12-27 (Amperstrand/ops state/decisions.tsv): on an
# always-on private CI machine the factory is no longer started by hand. This
# AMENDS the trigger policy of 2026-12-04 (docs/ci-jobvm.md section 7, "CI on
# our hardware is never automatic") for Amperstrand's PRIVATE repositories
# only: there, CI on our hardware IS automatic, through this watcher. Nothing
# else of that policy moves. The walls around a job are the factory's and are
# not touched here — one VM per job, the one-time registration, the tunnel as
# the only way out, the allowlist, the bounded layer. Every VM of a run still
# carries its one-time session label; the standing label is what a job names
# to ask for the MACHINE, and what this watcher keys on.
#
# Every --interval seconds, for each --repo:
#   1. list the repository's workflow runs that are queued or in progress,
#      and each such run's queued jobs, with their labels (gh api);
#   2. count the queued jobs whose labels include the standing label;
#   3. if that count is over 0 and no factory is running for the repository,
#      start ONE, detached:
#         ci-jobvm.sh run --repo R --jobs <count> --standing-label L
#                        --idle-timeout S --max-lifetime S
#      and never a second while one runs. "Running" is a lock the factory
#      itself holds (flock, for its whole life — a watcher that dies and
#      comes back finds it) or a `ci-jobvm.sh run` process for the repository
#      started by hand. Every decision is logged.
#
# It fails closed. Without a registration credential it says so and exits. An
# API error is logged and the repository is left alone until the next tick —
# nothing is started on partial data or on a guess. And a factory that is
# started refuses by itself without the tunnel and the hub's address
# (ci-jobvm.sh need_tunnel): the watcher bypasses nothing. The count is the
# number of jobs to run, capped at --max-jobs; a factory runs that many jobs,
# one VM at a time, then exits — the next tick decides again.
#
# Usage:
#   tools/ci-jobvm-watch.sh [--repo OWNER/NAME]... [--standing-label L]
#                    [--interval S] [--idle-timeout S] [--max-lifetime S]
#                    [--max-jobs N] [--scratch-dir DIR --scratch-gb N
#                    [--disk-gb N]] [--once] [--dry-run]
#   tools/ci-jobvm-watch.sh status
#   tools/ci-jobvm-watch.sh stop
#
#   --repo          a private repository of ours (repeatable); default:
#                   Amperstrand/ops
#   --standing-label  the machine's runner label — the one the factory
#                   registers every VM with, and the one a job names:
#                   runs-on: [self-hosted, Linux, X64, hp-tg01]. Required:
#                   a watcher without one starts nothing. Same rule as
#                   ci-jobvm.sh --standing-label, checked here first.
#   --interval      seconds between polls (default 15). Two REST calls per
#                   repository per poll, plus one per run queued or in
#                   progress (at most --max-runs): the budget is the
#                   account's, shared with every lane.
#   --idle-timeout  / --max-lifetime: the factory's own (defaults 600 / 7200 —
#                   short: a VM nobody dispatches to is replaced at the
#                   first, the whole run ends at the second)
#   --max-jobs      the most jobs one factory is started for (default 10)
#   --max-runs      the most runs looked into per poll (default 10)
#   --scratch-dir DIR, --scratch-gb N, --disk-gb N   passed to every factory
#                   the watcher starts, as they are: the job VMs' layers on a
#                   capped scratch on a disk instead of the RAM mount (for jobs
#                   that build large things — Docker images, SDKs). The two
#                   scratch options go together; raise --disk-gb with them, the
#                   VM's own disk is 24 GB whatever the cap allows. ci-jobvm.sh
#                   validates them where they are used.
#   --once          poll once, log the decision, exit — for a look
#   --dry-run       log every decision, start nothing
#   status          the watcher (alive? since when?), each repository's
#                   factory (lock, pid, the tail of its log), and what GitHub
#                   still knows (ci-jobvm.sh status --repo R)
#   stop            SIGTERM the watcher; it tears down the factories it
#                   started (the factory's own teardown: VM, layer, runner)
#                   and waits for them, then exits
#
# Environment (as ci-jobvm.sh): CI_JOBVM_GH_TOKEN_FILE (or _GH_TOKEN) is the
# registration credential — read from the file and handed to each gh call in
# that call's environment, never exported; CI_JOBVM_WG_ADDR, CI_JOBVM_WG_KEY
# for the tunnel; CI_JOBVM_STORE for the store. The watcher runs as root, in
# the same place the factory does (the chroot, on the HP), and passes its
# environment on to it.
#   CI_JOBVM_WATCH_STATE  /run/ci-jobvm-watch   the watcher's pid file, one lock per repository
#   CI_JOBVM_WATCH_LOGS   $CI_JOBVM_STORE/logs/watch   the factory log per repository
#
# Exit codes: 0 ok (status: 0 whether or not anything runs; stop: 0 when
# everything is down); 1 a step failed; 2 usage; 3 prerequisite missing —
# no credential, no gh, GitHub refusing the credential at start.

set -euo pipefail

HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
die() { printf 'ci-jobvm-watch: %s\n' "$*" >&2; exit 1; }
usage() { sed -n '2,/^# Exit codes/p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
# To standard error: a log line is never data. Parts of a tick run inside a
# command substitution (the queued jobs are captured), and a log line printed
# to standard output there would be captured with them and lost (2026-12-27,
# first run: an API error was logged into a variable and the tick said only
# "an API call failed"). The watcher runs with both streams on one log file.
log() { printf 'ci-jobvm-watch: [%s] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >&2; }
usage_die() { printf 'ci-jobvm-watch: %s\n\n' "$*" >&2; usage; }

STORE=${CI_JOBVM_STORE:-/var/lib/ci-jobvm/store}
STATE_DIR=${CI_JOBVM_WATCH_STATE:-/run/ci-jobvm-watch}
LOG_DIR=${CI_JOBVM_WATCH_LOGS:-$STORE/logs/watch}
CI_JOBVM=${CI_JOBVM:-$HERE/ci-jobvm.sh}
PID_FILE=$STATE_DIR/watch.pid
MAX_RUNS=10
RATE_PAUSE=60

REPOS=()
STANDING_LABEL=
INTERVAL=15
IDLE_TIMEOUT=600
MAX_LIFETIME=7200
MAX_JOBS=10
SCRATCH_DIR=${CI_JOBVM_SCRATCH_DIR:-}
SCRATCH_GB=${CI_JOBVM_SCRATCH_GB:-}
DISK_GB=${CI_JOBVM_DISK_GB:-}
ONCE=
DRY_RUN=
CMD=${1:-}
TOK=
API_ERR=$STATE_DIR/last-api-error
RATE_PAUSED=
declare -A FACTORY_PID=()   # per repository: the lock holder this watcher started (flock's pid)
STARTED=                    # the repositories this watcher started a factory for, still to be torn down at stop

standing_label_ok() {
    # The same rule as ci-jobvm.sh's, so a watcher never names a machine the
    # factory would refuse. Character lists, not ranges.
    local why=
    case "$1" in
        '') why='it is empty' ;;
        *[!abcdefghijklmnopqrstuvwxyz0123456789-]*) why='it has a character other than a lower-case letter, a digit or "-"' ;;
        [!abcdefghijklmnopqrstuvwxyz0123456789]*) why='it does not start with a letter or a digit' ;;
        ?) why='it has one character' ;;
        ?????????????????????????????????????????*) why='it has more than 40 characters' ;;
    esac
    [ -z "$why" ] || { printf 'ci-jobvm-watch: --standing-label must be a runner label of the machine — [a-z0-9][a-z0-9-]{1,39} — %s: %q\n' "$why" "$1" >&2; return 1; }
    case "$1" in
        self-hosted|linux|x64|ci-jobvm) printf 'ci-jobvm-watch: --standing-label is a label every job VM carries anyway: %q\n' "$1" >&2; return 1 ;;
        ci-[0123456789abcdef][0123456789abcdef][0123456789abcdef][0123456789abcdef][0123456789abcdef][0123456789abcdef][0123456789abcdef][0123456789abcdef])
            printf 'ci-jobvm-watch: --standing-label has the shape of a one-time session label (ci- and 8 hex digits), which names ONE run — a machine must not: %q\n' "$1" >&2; return 1 ;;
    esac
    return 0
}

repo_ok() { [[ $1 =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; }
lock_of() { printf '%s/%s.lock' "$STATE_DIR" "${1//\//-}"; }
log_of() { printf '%s/factory-%s.log' "$LOG_DIR" "${1//\//-}"; }

need_root() { [ "$(id -u)" = 0 ] || die "needs root — the factory does (KVM, netns, tmpfs), and this starts it"; }
need_cmds() { local c; for c in "$@"; do command -v "$c" >/dev/null 2>&1 || { printf 'ci-jobvm-watch: needs %s\n' "$c" >&2; exit 3; }; done; }

credential() {
    # Sets TOK. The credential is read once and handed to each gh call in that
    # call's environment — never exported, never an argument. Without one:
    # said and exit 3. Refused by GitHub at the start: said and exit 3 — the
    # watcher must not run for hours against a dead credential.
    if [ -n "${CI_JOBVM_GH_TOKEN:-}" ]; then
        TOK=$CI_JOBVM_GH_TOKEN
    elif [ -n "${CI_JOBVM_GH_TOKEN_FILE:-}" ]; then
        [ -r "$CI_JOBVM_GH_TOKEN_FILE" ] || die "no registration credential: CI_JOBVM_GH_TOKEN_FILE is not readable: $CI_JOBVM_GH_TOKEN_FILE"
        TOK=$(head -n 1 "$CI_JOBVM_GH_TOKEN_FILE")
    fi
    [ -n "$TOK" ] || { printf 'ci-jobvm-watch: no registration credential — CI_JOBVM_GH_TOKEN_FILE (a file with a token for the repositories, Administration write) or CI_JOBVM_GH_TOKEN; not watching, starting nothing\n' >&2; exit 3; }
    mkdir -p "$STATE_DIR"
    local who
    if ! who=$(GH_TOKEN="$TOK" gh api user --jq .login 2>"$API_ERR"); then
        printf 'ci-jobvm-watch: GitHub does not accept the registration credential: %s — not watching\n' "$(head -n 1 "$API_ERR" | tr -d '\r')" >&2
        exit 3
    fi
    log "registration credential accepted by GitHub, as $who"
}

gh_api() {
    # $1 = the path, $2 = a jq expression (optional). gh with the credential
    # in its environment for this one call. A refused call's words go to the
    # caller through $API_ERR and the status is the call's.
    local -a a=(gh api "$1")
    [ $# -ge 2 ] && a+=(--jq "$2")
    GH_TOKEN="$TOK" "${a[@]}"
}

api_error() {
    # $1 = repo, $2 = what was asked. Logs the call's first line (or that it
    # printed nothing) and whether the hour's budget is the cause.
    local why
    why=$(grep -a -m1 -v '^[[:space:]]*$' "$API_ERR" 2>/dev/null | tr -d '\r') || true
    [ -n "$why" ] || why='it printed nothing'
    log "API error for $1 ($2): $why — nothing started; retrying next tick"
    if grep -qiE 'rate limit|secondary rate' "$API_ERR" 2>/dev/null; then
        log "GitHub's rate limit: pausing for ${RATE_PAUSE} s"
        RATE_PAUSED=1
    fi
}

queued_jobs() {
    # $1 = repo. Prints the queued jobs whose labels include the standing
    # label — one per line: run id, job id, job name, run name. Every call is
    # checked: one that fails makes the whole look fail (status 1), and the
    # caller leaves the repository alone — nothing is decided on part of the
    # picture.
    local r=$1 runs more id run jobs jid name labels x found seen=0
    runs=$(gh_api "repos/$r/actions/runs?status=queued&per_page=100" '.workflow_runs[] | [.id, .name] | @tsv' 2>"$API_ERR") || { api_error "$r" "runs?status=queued"; return 1; }
    more=$(gh_api "repos/$r/actions/runs?status=in_progress&per_page=100" '.workflow_runs[] | [.id, .name] | @tsv' 2>"$API_ERR") || { api_error "$r" "runs?status=in_progress"; return 1; }
    [ -z "$more" ] || runs+="${runs:+$'\n'}$more"
    while IFS=$'\t' read -r id run || [ -n "$id" ]; do
        [ -n "$id" ] || continue
        seen=$((seen + 1))
        if [ "$seen" -gt "$MAX_RUNS" ]; then
            log "note: more than $MAX_RUNS runs queued or in progress for $r — the first $MAX_RUNS were looked into this tick"
            break
        fi
        jobs=$(gh_api "repos/$r/actions/runs/$id/jobs?per_page=100" '.jobs[] | select(.status == "queued") | [.id, .name, (.labels | join(","))] | @tsv' 2>"$API_ERR") || { api_error "$r" "runs/$id/jobs"; return 1; }
        while IFS=$'\t' read -r jid name labels || [ -n "$jid" ]; do
            [ -n "$jid" ] || continue
            found=
            IFS=, read -r -a l <<< "$labels"
            for x in "${l[@]}"; do [ "$x" = "$STANDING_LABEL" ] && found=1; done
            [ -n "$found" ] || continue
            printf '%s\t%s\t%s\t%s\n' "$id" "$jid" "$name" "$run"
        done <<< "$jobs"
    done <<< "$runs"
}

factory_busy() {
    # $1 = repo. Status 0 and a reason if a factory is running for it: the
    # lock (held by the factory itself, through flock, for its whole life) or
    # a `ci-jobvm.sh run` process for the repository that holds no lock —
    # started by hand. The pattern is matched against the factory's own
    # command line; this watcher's never contains "ci-jobvm.sh run ".
    local lock pid
    mkdir -p "$STATE_DIR"
    lock=$(lock_of "$1")
    if [ -e "$lock" ] && ! flock -n "$lock" true 2>/dev/null; then
        pid=$(head -n 1 "$lock.pid" 2>/dev/null || printf '?')
        printf 'a factory holds the lock (pid %s)' "$pid"
        return 0
    fi
    pid=$(pgrep -f -- "ci-jobvm\.sh run .*--repo $1( |\$)" | head -n 1) || true
    if [ -n "$pid" ]; then
        printf 'a factory started by hand is running (pid %s)' "$pid"
        return 0
    fi
    return 1
}

start_factory() {
    # $1 = repo, $2 = jobs. Detached: its own session, no terminal, its
    # output appended to the repository's factory log; flock holds the lock
    # for the factory's whole life, so it is found after this watcher dies.
    # The factory's own teardown (and ci-jobvm.sh's EXIT trap) does the rest.
    local r=$1 n=$2 lock plog holder pass=()
    lock=$(lock_of "$r")
    plog=$(log_of "$r")
    # the scratch, as given (ci-jobvm.sh validates and makes it)
    [ -z "$SCRATCH_DIR$SCRATCH_GB" ] || pass=(--scratch-dir "$SCRATCH_DIR" --scratch-gb "$SCRATCH_GB")
    [ -z "$DISK_GB" ] || pass+=(--disk-gb "$DISK_GB")
    mkdir -p "$LOG_DIR" "$STATE_DIR"
    if [ -n "$DRY_RUN" ]; then
        log "dry run: would start a factory for $r — jobs $n, --standing-label $STANDING_LABEL, --idle-timeout $IDLE_TIMEOUT, --max-lifetime $MAX_LIFETIME${pass:+ (${pass[*]})}, log $plog"
        return 0
    fi
    rm -f "$lock.pid"
    setsid nohup flock -n "$lock" sh -c 'echo $$ > "$1.pid"; shift; exec "$@"' _ "$lock" \
        bash "$CI_JOBVM" run --repo "$r" --jobs "$n" --standing-label "$STANDING_LABEL" \
            --idle-timeout "$IDLE_TIMEOUT" --max-lifetime "$MAX_LIFETIME" ${pass[@]+"${pass[@]}"} >> "$plog" 2>&1 < /dev/null &
    holder=$!
    FACTORY_PID[$r]=$holder
    STARTED="${STARTED:+$STARTED }$r"
    log "started a factory for $r — jobs $n, --standing-label $STANDING_LABEL, --idle-timeout $IDLE_TIMEOUT, --max-lifetime $MAX_LIFETIME${pass:+ (${pass[*]})}; lock holder pid $holder; factory log $plog"
    sleep 2
    if ! kill -0 "$holder" 2>/dev/null; then
        log "note: the lock holder for $r is gone 2 s after starting — the factory exited at once; its log says why: $(tail -n 2 "$plog" 2>/dev/null | tr '\n' ' ')"
    fi
}

poll_repo() {
    # $1 = repo. One tick for one repository: look, decide, log.
    local r=$1 jobs n why
    if ! jobs=$(queued_jobs "$r"); then
        log "$r: left alone this tick (an API call failed)"
        return 0
    fi
    n=$(printf '%s' "$jobs" | grep -c . || true)
    if [ "$n" = 0 ]; then
        log "$r: no queued job names $STANDING_LABEL — nothing to start"
        return 0
    fi
    log "$r: $n queued job(s) name $STANDING_LABEL — $(printf '%s\n' "$jobs" | awk -F'\t' '{printf "%s%s (run %s, job %s)", sep, $3, $1, $2; sep="; "}')"
    if why=$(factory_busy "$r"); then
        log "$r: not starting a second factory — $why"
        return 0
    fi
    if [ "$n" -gt "$MAX_JOBS" ]; then
        log "$r: capping $n jobs at --max-jobs $MAX_JOBS for this factory; the next tick decides again"
        n=$MAX_JOBS
    fi
    start_factory "$r" "$n"
}

watcher_alive() { local pid; pid=$(head -n 1 "$PID_FILE" 2>/dev/null) || return 1; [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; }

on_term() {
    # The factories this watcher started are torn down by their own teardown:
    # SIGTERM to the factory is what ci-jobvm.sh handles (VM, layer, runner,
    # deregister). Waited for, with a bound; what remains is named.
    trap - TERM INT
    log "stopping: tearing down the factories this watcher started ($(printf '%s\n' $STARTED | grep -c . || true))"
    # The signal goes to the FACTORY's own pid (the one it wrote beside its
    # lock), never to the flock holder: flock(1) forwards no signal — killed,
    # it would release the lock and leave the factory running, orphaned and
    # unlocked (a second factory could then start beside it). The factory's
    # SIGTERM path is ci-jobvm.sh's own teardown (VM, layer, runner,
    # deregister); when it exits, flock exits and the lock is free — after
    # the teardown, not before it. Waited for on the holder, with a bound.
    local r fpid holder alive
    for r in $STARTED; do
        fpid=$(head -n 1 "$(lock_of "$r").pid" 2>/dev/null) || fpid=
        [ -n "$fpid" ] && kill -0 "$fpid" 2>/dev/null && kill -TERM "$fpid" || true
    done
    for _ in $(seq 1 90); do
        alive=
        for r in $STARTED; do holder=${FACTORY_PID[$r]:-}; [ -n "$holder" ] && kill -0 "$holder" 2>/dev/null && alive=1; done
        [ -n "$alive" ] || break
        sleep 1
    done
    for r in $STARTED; do
        holder=${FACTORY_PID[$r]:-}
        [ -n "$holder" ] && kill -0 "$holder" 2>/dev/null && log "the factory for $r (lock holder $holder) is still running after 90 s — its log says why: $(log_of "$r")"
    done
    rm -f "$PID_FILE"
    log "watcher stopped"
    exit 0
}

cmd_watch() {
    need_root
    need_cmds gh flock pgrep setsid nohup ip date
    [ -r "$CI_JOBVM" ] || die "no ci-jobvm.sh at $CI_JOBVM"
    [ -n "$STANDING_LABEL" ] || usage_die "a watcher needs --standing-label — the machine's runner label, the one a job names to ask for it"
    [ ${#REPOS[@]} -gt 0 ] || REPOS=(Amperstrand/ops)
    credential
    mkdir -p "$STATE_DIR" "$LOG_DIR"
    : > "$API_ERR"
    if watcher_alive; then
        die "a watcher is already running (pid $(head -n 1 "$PID_FILE")) — one per machine: status, or stop it first"
    fi
    # A tunnel that is down makes every factory refuse at once; said here,
    # once, rather than as a factory log line every tick.
    if ! ip netns list 2>/dev/null | grep -qw ci-jobvm; then
        log "note: the CI network is not up (ci-jobvm.sh net-up) — a factory started now refuses by itself; this watcher does not bring it up"
    fi
    log "watching ${REPOS[*]} every $INTERVAL s for queued jobs naming $STANDING_LABEL (idle timeout $IDLE_TIMEOUT s, max lifetime $MAX_LIFETIME s, at most $MAX_JOBS jobs and $MAX_RUNS runs looked into per tick${SCRATCH_DIR:+; layers on the scratch $SCRATCH_DIR capped at $SCRATCH_GB GiB, disk-gb ${DISK_GB:-24}})${DRY_RUN:+ — DRY RUN: nothing is started}${ONCE:+ — once}; pid $$; state $STATE_DIR; factory logs $LOG_DIR"
    printf '%s\n' "$$" > "$PID_FILE"
    trap on_term TERM INT
    local r
    while :; do
        RATE_PAUSED=
        for r in "${REPOS[@]}"; do
            poll_repo "$r" || { log "$r: the tick failed — nothing started"; continue; }
        done
        [ -n "$ONCE" ] && break
        if [ -n "$RATE_PAUSED" ]; then sleep "$RATE_PAUSE"; else sleep "$INTERVAL"; fi
    done
    rm -f "$PID_FILE"
}

cmd_status() {
    local r why pid
    if pid=$(head -n 1 "$PID_FILE" 2>/dev/null) && [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
        log "watcher: running — pid $pid, since $(ps -o lstart= -p "$pid" 2>/dev/null | sed 's/^ *//')"
    else
        log "watcher: not running${pid:+ (a stale pid file names $pid)}"
    fi
    for r in "${REPOS[@]}"; do
        if why=$(factory_busy "$r"); then
            log "$r: factory busy — $why; last log line: $(tail -n 1 "$(log_of "$r")" 2>/dev/null | cut -c1-160)"
        else
            log "$r: no factory running"
        fi
        bash "$CI_JOBVM" status --repo "$r" || true
    done
}

cmd_stop() {
    need_root
    local pid left
    if ! pid=$(head -n 1 "$PID_FILE" 2>/dev/null) || [ -z "$pid" ] || ! kill -0 "$pid" 2>/dev/null; then
        log "watcher: not running"
        rm -f "$PID_FILE"
    else
        log "stopping the watcher (pid $pid): it tears down the factories it started"
        kill -TERM "$pid"
        for _ in $(seq 1 120); do kill -0 "$pid" 2>/dev/null || break; sleep 1; done
        kill -0 "$pid" 2>/dev/null && die "the watcher (pid $pid) is still running after 120 s"
    fi
    # What is left of this machine's factories — the watcher's own, or by hand.
    left=$(pgrep -af 'ci-jobvm\.sh run ' || true)
    if [ -n "$left" ]; then
        log "factories still running (not this watcher's, or it could not stop them):"
        printf '%s\n' "$left" | sed 's/^/  /'
        exit 1
    fi
    log "no factory running"
}

# --- argument parsing ----------------------------------------------------------

case "$CMD" in
    -h|--help) usage ;;
    '') usage ;;
    status|stop) shift ;;
    watch) shift ;;
    --*) CMD=watch ;;
    *) usage_die "unknown command: $CMD" ;;
esac

while [ $# -gt 0 ]; do
    case "$1" in
        --repo) repo_ok "${2:-}" || usage_die "--repo must be OWNER/NAME, not $(printf '%q' "${2:-}")"; REPOS+=("$2"); shift 2 ;;
        --standing-label) standing_label_ok "${2:-}" || usage; STANDING_LABEL=$2; shift 2 ;;
        --interval) [[ ${2:-} =~ ^[0-9]+$ ]] && [ "$2" -ge 1 ] || usage_die "--interval must be a whole number of seconds, at least 1"; INTERVAL=$2; shift 2 ;;
        --idle-timeout) [[ ${2:-} =~ ^[0-9]+$ ]] && [ "$2" -ge 1 ] || usage_die "--idle-timeout must be a whole number of seconds, at least 1"; IDLE_TIMEOUT=$2; shift 2 ;;
        --max-lifetime) [ $# -ge 2 ] && [[ $2 =~ ^[0-9]+$ ]] && [ "$2" -ge 60 ] || usage_die "--max-lifetime must be a whole number of seconds, at least 60"; MAX_LIFETIME=$2; shift 2 ;;
        --max-jobs) [ $# -ge 2 ] && [[ $2 =~ ^[1-9][0-9]*$ ]] || usage_die "--max-jobs must be a whole number, at least 1"; MAX_JOBS=$2; shift 2 ;;
        --max-runs) [ $# -ge 2 ] && [[ $2 =~ ^[1-9][0-9]*$ ]] || usage_die "--max-runs must be a whole number, at least 1"; MAX_RUNS=$2; shift 2 ;;
        --scratch-dir) SCRATCH_DIR=${2:?}; shift 2 ;;
        --scratch-gb) [ $# -ge 2 ] && [[ $2 =~ ^[1-9][0-9]*$ ]] || usage_die "--scratch-gb must be a whole number of GiB, at least 1"; SCRATCH_GB=$2; shift 2 ;;
        --disk-gb) [ $# -ge 2 ] && [[ $2 =~ ^[1-9][0-9]*$ ]] || usage_die "--disk-gb must be a whole number of GB, at least 1"; DISK_GB=$2; shift 2 ;;
        --once) ONCE=1; shift ;;
        --dry-run) DRY_RUN=1; shift ;;
        *) usage_die "unknown option: $1" ;;
    esac
done
[ ${#REPOS[@]} -gt 0 ] || REPOS=(Amperstrand/ops)
{ [ -n "$SCRATCH_DIR" ] && [ -n "$SCRATCH_GB" ]; } || [ -z "$SCRATCH_DIR$SCRATCH_GB" ] || usage_die "--scratch-dir and --scratch-gb go together"
if [ "$CMD" = status ] || [ "$CMD" = stop ]; then
    [ -z "$STANDING_LABEL$ONCE$DRY_RUN$SCRATCH_DIR$SCRATCH_GB$DISK_GB" ] && [ "$INTERVAL" = 15 ] && [ "$IDLE_TIMEOUT" = 600 ] && [ "$MAX_LIFETIME" = 7200 ] || usage_die "status and stop take --repo only"
fi
case "$CMD" in
    watch) cmd_watch ;;
    status) cmd_status ;;
    stop) cmd_stop ;;
esac
