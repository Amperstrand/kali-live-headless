#!/usr/bin/env bash
# ci-jobvm-watch.sh — the just-in-time watcher: polls GitHub for queued jobs
# that ask for a ci-jobvm VM of a KIND, and starts one factory per repository
# per kind for them — one VM per job, as ever.
#
# Labels name the KIND of VM a job needs, never a machine (owner decision
# 2026-12-27). A workflow writes
#     runs-on: [self-hosted, ci-jobvm, rust]        (python, go, ...)
# and this watcher, seeing such a job queued, starts `ci-jobvm.sh run --kind
# rust` for its repository: the kind picks the image and is registered on the
# runner beside the session label. No workflow names a machine. The machine
# may still carry its own label (--standing-label) for debugging.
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
#   2. a job is ours when its labels include ci-jobvm AND exactly one kind
#      this host knows (tools/ci-jobvm-kinds.tsv); count those, by kind;
#   3. for each kind with jobs and no factory running for (repository, kind),
#      start ONE, detached — one factory per repository PER KIND, so jobs of
#      different kinds in one repository never starve each other:
#         ci-jobvm.sh run --repo R --jobs <count> --kind K [--standing-label L]
#                        --idle-timeout S --max-lifetime S
#      and never a second for the same (repository, kind) while one runs.
#      "Running" is a lock the factory itself holds (flock, for its whole
#      life — a watcher that dies and comes back finds it) or a factory for
#      the repository started by hand (one that holds none of this watcher's
#      locks). At most --max-vm job VMs run on the host at once: beyond that
#      a tick defers (the jobs wait in GitHub's queue) — two factories of
#      different kinds may run side by side, within that cap. A factory
#      counts from the moment it is started: its VM takes seconds to appear
#      in ps. Every decision is logged.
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
#                    [--max-jobs N] [--max-vm N]
#                    [--scratch-dir DIR --scratch-gb N [--disk-gb N]]
#                    [--once] [--dry-run]
#   tools/ci-jobvm-watch.sh status
#   tools/ci-jobvm-watch.sh stop
#   tools/ci-jobvm-watch.sh --self-test   no root, no network: the kinds, the
#                   sort of queued jobs by kind, the locks' and logs' names,
#                   which factories are ours and what a pid file may signal,
#                   the rate pause, the gh lane
#   --repo          a private repository of ours (repeatable); default:
#                   Amperstrand/ops. It must be in an organisation that
#                   tools/ci-jobvm-orgs.txt names (owner's ruling 2026-12-27:
#                   "we only do automated verdicts on opentollgate and
#                   amperstrand projects. never other repos") — anything else
#                   is refused in one line before anything is polled.
#   --standing-label  optional: the machine's own runner label, registered on
#                   every VM beside the kind, for debugging — a job can ask
#                   for the machine, but no workflow has to. Same rule as
#                   ci-jobvm.sh --standing-label. The watcher keys on kinds,
#                   never on this.
#   --interval      seconds between polls (default 300 — the owner's word of
#                   2026-12-30; 15 until then). Two REST calls per
#                   repository per poll, plus one per run queued or in
#                   progress (at most --max-runs): the budget is the
#                   account's, shared with every lane.
#   --idle-timeout  / --max-lifetime: the factory's own (defaults 600 / 7200 —
#                   short: a VM nobody dispatches to is replaced at the
#                   first, the whole run ends at the second)
#   --max-jobs      the most jobs one factory is started for (default 10)
#   --max-runs      the most runs looked into per poll (default 10)
#   --max-vm        the most job VMs this host runs for the watcher at once
#                   (default 2): each takes its VM memory (--mem, 4 GB), and
#                   factories of different kinds may run side by side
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
#   tools/ci-jobvm-kinds.tsv (beside this script) names the kinds and the
#   profile whose image serves each; ci-jobvm.sh --kind does the same by hand.
#
# Environment (as ci-jobvm.sh): CI_JOBVM_GH_TOKEN_FILE (or _GH_TOKEN) is the
# registration credential — read from the file and handed to each gh call in
# that call's environment, never exported; CI_JOBVM_WG_ADDR, CI_JOBVM_WG_KEY
# for the tunnel; CI_JOBVM_STORE for the store. The watcher runs as root, in
# the same place the factory does (the chroot, on the HP), and passes its
# environment on to it.
#   CI_JOBVM_WATCH_GUARD_LANE  ci-jobvm-watch   the lane this watcher's own gh
#                   calls carry for a host's gh budget guard (GH_GUARD_LANE) —
#                   its own, not the factory's (CI_JOBVM_GUARD_LANE names that
#                   one, and is passed on untouched): each must keep its budget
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
MAX_VM=2
RATE_PAUSE=60
KINDS_TSV=$HERE/ci-jobvm-kinds.tsv
KINDS=
ORGS_FILE=$HERE/ci-jobvm-orgs.txt   # the organisations automated verdicts may touch (owner's ruling 2026-12-27)

REPOS=()
STANDING_LABEL=
INTERVAL=300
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
declare -A FACTORY_PID=()   # per "repository/kind": the lock holder this watcher started (flock's pid)
STARTED=                    # the "repository/kind" this watcher started a factory for, still to be torn down at stop
VM_USER=${CI_JOBVM_VM_USER:-ci-jobvm}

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

# --- where automated verdicts may go (owner's ruling 2026-12-27) ----------------
#
# "we only do automated verdicts on opentollgate and amperstrand projects.
# never other repos": every --repo is held to tools/ci-jobvm-orgs.txt before
# this watcher polls anything, registers a runner or boots a VM.

org_allowed() {
    # $1 = OWNER/NAME. Status 0 when OWNER is in tools/ci-jobvm-orgs.txt
    # (one organisation per line, compared without case); the list must be
    # readable — without it nothing may run.
    local owner=${1%%/*} o
    [ -r "$ORGS_FILE" ] || die "no list of organisations at $ORGS_FILE — nothing may run or post without it"
    while IFS= read -r o || [ -n "$o" ]; do
        case "$o" in ''|'#'*) continue ;; esac
        [ "${o,,}" = "${owner,,}" ] && return 0
    done < "$ORGS_FILE"
    return 1
}

org_refusal() {
    # $1 = OWNER/NAME. The one-line refusal: the repository, and the list.
    printf '%s is outside the organisations automated verdicts may touch — %s names: %s (owner ruling 2026-12-27) — nothing is polled, registered, booted or posted\n' \
        "$1" "$ORGS_FILE" "$(grep -vE '^[[:space:]]*(#|$)' "$ORGS_FILE" 2>/dev/null | tr '\n' ' ' | sed 's/ *$//')"
}
kind_ok() { has_word "$KINDS" "$1"; }
has_word() { case " $1 " in *" $2 "*) return 0 ;; esac; return 1; }
# Where a process's command line and parent are read: /proc, or a directory
# written by hand for the self-test (CI_JOBVM_PROC_DIR, as ci-jobvm.sh's
# KLH_* fixture hooks).
PROC_DIR=${CI_JOBVM_PROC_DIR:-/proc}
cmdline_of() { # $1 = a pid: its command line, one word per line
    tr '\0' '\n' < "$PROC_DIR/$1/cmdline" 2>/dev/null
}
ppid_of() { # $1 = a pid: its parent's pid, or nothing
    # /proc/<pid>/stat is "pid (comm) state ppid …" and comm may hold spaces
    # and parentheses: what follows the LAST ") " is state, then the parent.
    sed -E 's/^.*\) [A-Za-z] +//' "$PROC_DIR/$1/stat" 2>/dev/null | awk 'NR == 1 && $1 ~ /^[0-9]+$/ { print $1 }'
}
is_factory_pid() {
    # $1 = a pid, $2 = a repository, $3 = a kind: status 0 when that process
    # is a factory for exactly that (repository, kind) — read from its own
    # command line, never from a pid file alone. A pid is recycled: a file
    # that outlived its factory must not make the watcher take another
    # process for its own, or signal it at stop.
    [ -n "${1:-}" ] || return 1
    cmdline_of "$1" | awk -v r="$2" -v k="$3" '
        prev ~ /(^|\/)ci-jobvm[.]sh$/ && $0 == "run" { run = 1 }
        prev == "--repo" && $0 == r { repo = 1 }
        prev == "--kind" && $0 == k { kind = 1 }
        { prev = $0 }
        END { exit !(run && repo && kind) }'
}
is_watcher_pid() {
    # $1 = a pid: status 0 when that process is a ci-jobvm-watch
    [ -n "${1:-}" ] || return 1
    cmdline_of "$1" | awk '$0 ~ /(^|\/)ci-jobvm-watch[.]sh$/ { ok = 1; exit } END { exit ok ? 0 : 1 }'
}
watcher_state() {
    # $1 = the pid a file names: "dead", "alive" (a ci-jobvm-watch, running)
    # or "other" — running, but not a watcher: a recycled pid. A signal goes
    # to "alive" only: the watcher runs as root, and a pid file in /run
    # outlives its watcher.
    kill -0 "$1" 2>/dev/null || { printf 'dead'; return 0; }
    is_watcher_pid "$1" && printf 'alive' || printf 'other'
}
# $1 = repository, $2 = kind: the lock and the log of that (repository, kind)
lock_of() { printf '%s/%s.%s.lock' "$STATE_DIR" "${1//\//-}" "$2"; }
log_of() { printf '%s/factory-%s.%s.log' "$LOG_DIR" "${1//\//-}" "$2"; }
load_kinds() {
    # The kinds this host knows, from the table beside this script — the
    # factory's own. None: the watcher starts nothing and says why.
    KINDS=$(awk -F'\t' '!/^[[:space:]]*#/ && NF >= 2 { print $1 }' "$KINDS_TSV" 2>/dev/null | tr '\n' ' ')
    [ -n "$KINDS" ] || die "no kinds in $KINDS_TSV — the watcher would start nothing; it is the factory's own table (tools/ci-jobvm-kinds.tsv)"
    KINDS=${KINDS% }
}
vm_count() { ps -eo user,comm --no-headers 2>/dev/null | awk -v u="$VM_USER" '$1 == u && $2 ~ /^qemu-system/' | wc -l; }
our_factory_pids() {
    # The pids of the factories this watcher (or an earlier one) started — the
    # pids they wrote beside their locks — and of the flock holders that wait
    # for them, their parents. Only a pid that reads back, from the process
    # itself, as a factory for that (repository, kind) is listed: a pid is
    # recycled. One per line.
    local r k pid p
    for r in "${REPOS[@]}"; do
        for k in $KINDS; do
            pid=$(head -n 1 "$(lock_of "$r" "$k").pid" 2>/dev/null) || continue
            case "$pid" in ''|*[!0-9]*) continue ;; esac
            is_factory_pid "$pid" "$r" "$k" || continue
            printf '%s\n' "$pid"
            # its flock holder, the process that waits for it — never init,
            # which adopts a factory whose holder is gone and is nobody's
            p=$(ppid_of "$pid") || p=
            case "$p" in ''|0|1) ;; *) printf '%s\n' "$p" ;; esac
        done
    done
    return 0
}
pid_is_ours() {
    # $1 = a pid, $2 = our pids as words (" " the pids " ", space-separated).
    # Status 0 when it is one of them or descends from one: a shell a factory
    # forks shares its command line, and pgrep lists it beside the factory.
    # has_word compares words — the list must be space-separated, not the
    # lines our_factory_pids prints (2026-12-27: it was handed the lines, so
    # no pid ever matched, and the watcher's own factory for one kind was
    # taken for one started by hand: a repository's second kind waited for
    # the first kind's factory to exit — the starvation one-factory-per-kind
    # exists to prevent). The walk stops at init: everything descends from it.
    local p=$1 up=0
    while [ "$up" -lt 8 ]; do
        case "$p" in ''|0|1) return 1 ;; esac
        has_word "$2" "$p" && return 0
        p=$(ppid_of "$p") || return 1
        up=$((up + 1))
    done
    return 1
}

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
    if ! who=$(GH_TOKEN="$TOK" GH_GUARD_LANE="${CI_JOBVM_WATCH_GUARD_LANE:-ci-jobvm-watch}" gh api user --jq .login 2>"$API_ERR"); then
        printf 'ci-jobvm-watch: GitHub does not accept the registration credential: %s — not watching\n' "$(head -n 1 "$API_ERR" | tr -d '\r')" >&2
        exit 3
    fi
    log "registration credential accepted by GitHub, as $who"
}

gh_api() {
    # $1 = the path, $2 = a jq expression (optional). gh with the credential
    # in its environment for this one call. A refused call's words go to the
    # caller through $API_ERR and the status is the call's. The call carries
    # a lane of its own for a host's gh budget guard (AGENTS.md #46): two
    # REST calls a tick are 480 an hour for one repository — in no lane, they
    # would be charged to the default one, shared with every agent's; in
    # the factory's lane (ci-jobvm-factory) they would empty it.
    local -a a=(gh api "$1")
    [ $# -ge 2 ] && a+=(--jq "$2")
    GH_TOKEN="$TOK" GH_GUARD_LANE="${CI_JOBVM_WATCH_GUARD_LANE:-ci-jobvm-watch}" "${a[@]}"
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

api_fail() {
    # $1 = repo, $2 = what was asked. Ends the look (it runs inside
    # queued_jobs' subshell) with the status that says what failed: 2 when
    # GitHub's rate limit is the cause, else 1. The pause travels to the
    # caller as that status: RATE_PAUSED, set in api_error, used to die with
    # the subshell (2026-12-27: the watcher logged "pausing for 60 s" and
    # slept its plain interval, into the rate limit).
    api_error "$@"
    [ -n "${RATE_PAUSED:-}" ] && exit 2
    exit 1
}

queued_jobs() {
    # $1 = repo. Prints every queued job of the repository — one per line:
    # run id, job id, job name, run name, labels (comma-joined) — and the
    # caller sorts them by kind. Every call is checked: one that fails makes
    # the whole look fail (status 1; 2 on GitHub's rate limit) and the
    # caller leaves the repository alone — nothing is decided on part of the
    # picture.
    local r=$1 runs more id jobs jid name labels seen=0
    runs=$(gh_api "repos/$r/actions/runs?status=queued&per_page=100" '.workflow_runs[] | [.id, .name] | @tsv' 2>"$API_ERR") || api_fail "$r" "runs?status=queued"
    more=$(gh_api "repos/$r/actions/runs?status=in_progress&per_page=100" '.workflow_runs[] | [.id, .name] | @tsv' 2>"$API_ERR") || api_fail "$r" "runs?status=in_progress"
    [ -z "$more" ] || runs+="${runs:+$'\n'}$more"
    while IFS=$'\t' read -r id _run || [ -n "$id" ]; do
        [ -n "$id" ] || continue
        seen=$((seen + 1))
        if [ "$seen" -gt "$MAX_RUNS" ]; then
            log "note: more than $MAX_RUNS runs queued or in progress for $r — the first $MAX_RUNS were looked into this tick"
            break
        fi
        jobs=$(gh_api "repos/$r/actions/runs/$id/jobs?per_page=100" '.jobs[] | select(.status == "queued") | [.id, .name, (.labels | join(",")), .run_id] | @tsv' 2>"$API_ERR") || api_fail "$r" "runs/$id/jobs"
        while IFS=$'\t' read -r jid name labels _rid || [ -n "$jid" ]; do
            [ -n "$jid" ] || continue
            printf '%s\t%s\t%s\t%s\n' "$id" "$jid" "$name" "$labels"
        done <<< "$jobs"
    done <<< "$runs"
}

factory_busy() {
    # $1 = repo, $2 = kind. Status 0 and a reason if a factory is running for
    # that (repository, kind): the lock — held by the factory itself, through
    # flock, for its whole life — or a factory for the repository started by
    # hand (one that holds none of this watcher's locks). The watcher's own
    # factories for OTHER kinds of the same repository are not "busy" for
    # this one: one factory per repository per kind, and they must not starve
    # each other. The pattern is matched against the factory's own command
    # line; this watcher's never contains "ci-jobvm.sh run ".
    local lock pid ours p
    mkdir -p "$STATE_DIR"
    lock=$(lock_of "$1" "$2")
    if [ -e "$lock" ] && ! flock -n "$lock" true 2>/dev/null; then
        pid=$(head -n 1 "$lock.pid" 2>/dev/null || printf '?')
        printf 'a factory for the kind %s holds the lock (pid %s)' "$2" "$pid"
        return 0
    fi
    # our pids as WORDS (pid_is_ours reads them with has_word)
    ours=" $(our_factory_pids | tr '\n' ' ')"
    for p in $(pgrep -f -- "ci-jobvm\.sh run .*--repo $1( |\$)" || true); do
        pid_is_ours "$p" "$ours" && continue
        printf 'a factory started by hand is running for this repository (pid %s)' "$p"
        return 0
    done
    return 1
}
factory_count() {
    # The factories on this host — ours, or started by hand — one per
    # factory, counted from the moment they exist: a factory's VM takes
    # seconds to appear in ps (two repositories deciding within seconds of
    # each other ran three VMs at once, 2026-12-27; a tick's own starts were
    # counted after that, a factory started one tick earlier was not). The
    # run processes are `ci-jobvm.sh run`; a factory's subshells share its
    # command line, and so does the flock holder that started it, so the
    # count is of those whose parent is none of them.
    local -a pids=() roots=()
    local p
    mapfile -t pids < <(pgrep -f -- 'ci-jobvm\.sh run ' 2>/dev/null || true)
    for p in "${pids[@]}"; do
        has_word " ${pids[*]-} " "$(ppid_of "$p")" || roots+=("$p")
    done
    printf '%s\n' "${#roots[@]}"
}
cap_basis() {
    # What --max-vm is held against: the larger of the job VMs in ps and the
    # factories that will have one.
    local v f
    v=$(vm_count) f=$(factory_count)
    [ "$v" -ge "$f" ] && printf '%s' "$v" || printf '%s' "$f"
}

start_factory() {
    # $1 = repo, $2 = kind, $3 = jobs. Detached: its own session, no terminal,
    # its output appended to the (repository, kind)'s factory log; flock holds
    # the lock for the factory's whole life, so it is found after this watcher
    # dies. The factory's own teardown (and ci-jobvm.sh's EXIT trap) does the
    # rest.
    local r=$1 k=$2 n=$3 key=$1/$2 lock plog holder pass=()
    lock=$(lock_of "$r" "$k")
    plog=$(log_of "$r" "$k")
    # the scratch, as given (ci-jobvm.sh validates and makes it)
    [ -z "$SCRATCH_DIR$SCRATCH_GB" ] || pass=(--scratch-dir "$SCRATCH_DIR" --scratch-gb "$SCRATCH_GB")
    [ -z "$DISK_GB" ] || pass+=(--disk-gb "$DISK_GB")
    mkdir -p "$LOG_DIR" "$STATE_DIR"
    if [ -n "$DRY_RUN" ]; then
        log "dry run: would start a factory for $r, kind $k — jobs $n, ${STANDING_LABEL:+--standing-label $STANDING_LABEL, }--idle-timeout $IDLE_TIMEOUT, --max-lifetime $MAX_LIFETIME${pass:+ (${pass[*]})}, log $plog"
        return 0
    fi
    rm -f "$lock.pid"
    setsid nohup flock -n "$lock" sh -c 'echo $$ > "$1.pid"; shift; exec "$@"' _ "$lock" \
        bash "$CI_JOBVM" run --repo "$r" --jobs "$n" --kind "$k" ${STANDING_LABEL:+--standing-label "$STANDING_LABEL"} \
            --idle-timeout "$IDLE_TIMEOUT" --max-lifetime "$MAX_LIFETIME" ${pass[@]+"${pass[@]}"} >> "$plog" 2>&1 < /dev/null &
    holder=$!
    FACTORY_PID[$key]=$holder
    STARTED="${STARTED:+$STARTED }$key"
    log "started a factory for $r, kind $k — jobs $n${STANDING_LABEL:+, --standing-label $STANDING_LABEL}, --idle-timeout $IDLE_TIMEOUT, --max-lifetime $MAX_LIFETIME${pass:+ (${pass[*]})}; lock holder pid $holder; factory log $plog"
    sleep 2
    if ! kill -0 "$holder" 2>/dev/null; then
        log "note: the lock holder for $r is gone 2 s after starting — the factory exited at once; its log says why: $(tail -n 2 "$plog" 2>/dev/null | tr '\n' ' ')"
    fi
}

sort_jobs() {
    # $1 = repo, $2 = the queued jobs (one per line: run id, job id, job name,
    # labels). Prints, per line, "kind<TAB>count<TAB>the jobs" for every kind
    # the jobs name — ours are those with ci-jobvm and exactly one known kind
    # — and says what was left out on an "odd" line (jobs that name ci-jobvm
    # with no kind this host knows, or two kinds: never started for, always
    # said).
    local k nk kind labels
    printf '%s\n' "$2" | while IFS=$'\t' read -r _rid jid name labels_raw; do
        [ -n "$jid" ] || continue
        labels=$(printf '%s' "$labels_raw" | tr ',' ' ')      # GitHub joins a job's labels with commas
        has_word "$labels" ci-jobvm || continue
        kind=; nk=0
        for k in $KINDS; do has_word "$labels" "$k" && { kind=$k; nk=$((nk + 1)); }; done
        if [ "$nk" != 1 ]; then
            printf 'ci-jobvm-nokind\t%s\t%s\n' "$jid" "$name"
            continue
        fi
        printf '%s\t%s\t%s\n' "$kind" "$jid" "$name"
    done | awk -F'\t' '
        $1 == "ci-jobvm-nokind" { odd = (odd ? odd "; " : "") $3 " (job " $2 ")"; next }
        { n[$1]++; j[$1] = (j[$1] ? j[$1] "; " : "") $3 " (job " $2 ")" }
        END { for (k in n) printf "%s\t%d\t%s\n", k, n[k], j[k]; if (odd) printf "odd\t0\t%s\n", odd }'
}

poll_repo() {
    # $1 = repo. One tick for one repository: look, sort by kind, decide, log.
    local r=$1 jobs n why k count names running rc=0
    # the look's own status says whether GitHub's rate limit is the cause (2):
    # RATE_PAUSED is set inside that subshell and would die with it
    rc=0; jobs=$(queued_jobs "$r") || rc=$?
    if [ "$rc" != 0 ]; then
        log "$r: left alone this tick (an API call failed)"
        [ "$rc" = 2 ] && RATE_PAUSED=1
        return 0
    fi
    n=$(printf '%s' "$jobs" | grep -c . || true)
    if [ "$n" = 0 ]; then
        log "$r: no job queued — nothing to start"
        return 0
    fi
    # the jobs that are ours, by kind, and those that name ci-jobvm but no kind (or two)
    sorted=$(sort_jobs "$r" "$jobs")
    printf '%s\n' "$sorted" | awk -F'\t' '$1 == "odd" { print "  " $3 }' | while IFS= read -r l; do
        [ -n "$l" ] && log "$r: a queued job names ci-jobvm but no one kind this host knows ($(printf '%s' "$KINDS" | tr ' ' ',')) — not started for; its labels: $l"
    done
    # what --max-vm is held against: the VMs on the host now, and the
    # factories that will have one — their VMs are not in ps for seconds
    # (the count is read again for each repository: what an earlier
    # repository of this tick started is in it)
    running=$(cap_basis)
    while IFS=$'\t' read -r k count names; do
        [ -n "$k" ] && [ "$k" != odd ] || continue
        log "$r: $count queued job(s) ask for the kind $k — $names"
        if why=$(factory_busy "$r" "$k"); then
            log "$r: not starting a second factory for the kind $k — $why"
            continue
        fi
        if [ "$running" -ge "$MAX_VM" ]; then
            log "$r: deferring the factory for the kind $k — $running job VM(s) running or starting on this host, at most $MAX_VM (--max-vm); the jobs wait in GitHub's queue"
            continue
        fi
        if [ "$count" -gt "$MAX_JOBS" ]; then
            log "$r: capping $count jobs at --max-jobs $MAX_JOBS for this factory; the next tick decides again"
            count=$MAX_JOBS
        fi
        start_factory "$r" "$k" "$count"
        running=$((running + 1))
    done <<< "$sorted"
    return 0
}

# "alive" only for a process that is a ci-jobvm-watch: a stale pid file may name a live process that is not one
watcher_alive() { local pid; pid=$(head -n 1 "$PID_FILE" 2>/dev/null) || return 1; [ -n "$pid" ] && [ "$(watcher_state "$pid")" = alive ]; }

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
    local key r k fpid holder alive
    for key in $STARTED; do
        r=${key%/*}; k=${key#*/}
        fpid=$(head -n 1 "$(lock_of "$r" "$k").pid" 2>/dev/null) || fpid=
        # only a pid that still is the factory for that (repository, kind):
        # the file beside the lock outlives a factory that exited, and the
        # pid may be another process's by now
        if [ -n "$fpid" ] && is_factory_pid "$fpid" "$r" "$k"; then kill -TERM "$fpid" || true; fi
    done
    for _ in $(seq 1 90); do
        alive=
        for key in $STARTED; do holder=${FACTORY_PID[$key]:-}; [ -n "$holder" ] && kill -0 "$holder" 2>/dev/null && alive=1; done
        [ -n "$alive" ] || break
        sleep 1
    done
    for key in $STARTED; do
        holder=${FACTORY_PID[$key]:-}
        [ -n "$holder" ] && kill -0 "$holder" 2>/dev/null && log "the factory for $key (lock holder $holder) is still running after 90 s — its log says why: $(log_of "${key%/*}" "${key#*/}")"
    done
    rm -f "$PID_FILE"
    log "watcher stopped"
    exit 0
}

cmd_watch() {
    need_root
    need_cmds gh flock pgrep setsid nohup ip date
    [ -r "$CI_JOBVM" ] || die "no ci-jobvm.sh at $CI_JOBVM"
    [ -r "$KINDS_TSV" ] || { printf 'ci-jobvm-watch: no kinds table at %s — tools/ci-jobvm-kinds.tsv belongs beside this script\n' "$KINDS_TSV" >&2; exit 3; }
    load_kinds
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
    log "watching ${REPOS[*]} every $INTERVAL s for queued jobs asking for ci-jobvm and a kind ($(printf '%s' "$KINDS" | tr ' ' ','))${STANDING_LABEL:+; the machine label $STANDING_LABEL on every VM}; one factory per repository per kind, at most $MAX_VM job VMs at once; idle timeout $IDLE_TIMEOUT s, max lifetime $MAX_LIFETIME s, at most $MAX_JOBS jobs and $MAX_RUNS runs looked into per tick${SCRATCH_DIR:+; layers on the scratch $SCRATCH_DIR capped at $SCRATCH_GB GiB, disk-gb ${DISK_GB:-24}}${DRY_RUN:+ — DRY RUN: nothing is started}${ONCE:+ — once}; pid $$; state $STATE_DIR; factory logs $LOG_DIR"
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
    pid=$(head -n 1 "$PID_FILE" 2>/dev/null) || pid=
    if [ -n "$pid" ] && [ "$(watcher_state "$pid")" = alive ]; then
        log "watcher: running — pid $pid, since $(ps -o lstart= -p "$pid" 2>/dev/null | sed 's/^ *//')"
    else
        log "watcher: not running${pid:+ (a stale pid file names $pid)}"
    fi
    local k
    for r in "${REPOS[@]}"; do
        for k in $KINDS; do
            if why=$(factory_busy "$r" "$k"); then
                log "$r, kind $k: factory busy — $why; last log line: $(tail -n 1 "$(log_of "$r" "$k")" 2>/dev/null | cut -c1-160)"
            else
                log "$r, kind $k: no factory running"
            fi
        done
        bash "$CI_JOBVM" status --repo "$r" || true
    done
}

cmd_stop() {
    need_root
    local pid left state
    pid=$(head -n 1 "$PID_FILE" 2>/dev/null) || pid=
    state=dead; [ -n "$pid" ] && state=$(watcher_state "$pid")
    case "$state" in
        alive)
            log "stopping the watcher (pid $pid): it tears down the factories it started"
            kill -TERM "$pid"
            for _ in $(seq 1 120); do [ "$(watcher_state "$pid")" = alive ] || break; sleep 1; done
            [ "$(watcher_state "$pid")" = alive ] && die "the watcher (pid $pid) is still running after 120 s"
            rm -f "$PID_FILE"     # its own stop removes it; one that died on the way may not have
            ;;
        other)
            # the pid was recycled: never a signal — as root — on a file's word alone
            log "watcher: not running — the pid file names $pid, which is not a ci-jobvm-watch ($(cat "$PROC_DIR/$pid/comm" 2>/dev/null || printf 'an unknown process')): nothing was signalled; the stale pid file is removed"
            rm -f "$PID_FILE"
            ;;
        *) log "watcher: not running${pid:+ (a stale pid file names $pid)}"; rm -f "$PID_FILE" ;;
    esac
    # What is left of this machine's factories — the watcher's own, or by hand.
    left=$(pgrep -af 'ci-jobvm\.sh run ' || true)
    if [ -n "$left" ]; then
        log "factories still running (not this watcher's, or it could not stop them):"
        printf '%s\n' "$left" | sed 's/^/  /'
        exit 1
    fi
    log "no factory running"
}

cmd_self_test() {
    # No root, no network, no VM: what can be read, is.
    local tmp out
    tmp=$(mktemp -d) || die "no temporary directory"
    load_kinds
    kind_ok rust && kind_ok python && kind_ok go && ! kind_ok hp-tg01 && ! kind_ok '' || die "self-test: the kinds table does not read as the kinds"
    [ "${KINDS% }" = "$KINDS" ] && [ -n "$KINDS" ] && [ "$(printf '%s\n' "$KINDS" | wc -w)" = "$(awk -F'\t' '!/^[[:space:]]*#/ && NF >= 2' "$KINDS_TSV" | wc -l)" ] \
        || die "self-test: the kinds are not one per table row, space-separated ($KINDS)"
    [ "$(lock_of Amperstrand/ops python)" = "$STATE_DIR/Amperstrand-ops.python.lock" ] || die "self-test: a lock is not per (repository, kind)"
    [ "$(log_of Amperstrand/ops python)" = "$LOG_DIR/factory-Amperstrand-ops.python.log" ] || die "self-test: a factory log is not per (repository, kind)"
    # the sort: a job is ours with ci-jobvm and exactly one known kind; a job
    # with ci-jobvm and no kind, or two kinds, is odd and said; a job without
    # ci-jobvm is nothing of ours; an extra label (the machine's) changes nothing
    out=$(sort_jobs Amperstrand/x "1	11	a	self-hosted,Linux,X64,ci-jobvm,rust
1	12	b	self-hosted,ci-jobvm,python
2	21	c	self-hosted,ubuntu-latest
3	31	d	self-hosted,ci-jobvm,rust,go
4	41	e	self-hosted,ci-jobvm
5	51	f	self-hosted,ci-jobvm,rust,hp-tg01
6	61	g	self-hosted,rust")
    printf '%s\n' "$out" | grep -qx 'rust	2	a (job 11); f (job 51)' || die "self-test: the rust jobs are not counted as two (got: $(printf '%s' "$out" | tr '\n' '|'))"
    printf '%s\n' "$out" | grep -qx 'python	1	b (job 12)' || die "self-test: the python job is not counted"
    printf '%s\n' "$out" | grep -q 'c (job 21)\|g (job 61)' && die "self-test: a job without ci-jobvm was taken for ours"
    printf '%s\n' "$out" | grep -qx 'odd	0	d (job 31); e (job 41)' || die "self-test: the two-kinds and no-kind jobs are not both reported as odd (got: $(printf '%s' "$out" | grep '^odd'))"
    # a repo with nothing of ours sorts to nothing at all
    out=$(sort_jobs Amperstrand/x "1	11	a	self-hosted,ubuntu-latest")
    [ -z "$out" ] || die "self-test: a hosted job sorted to something ($out)"
    # the organisations automated verdicts may touch: listed ones (either case), and no other
    org_allowed Amperstrand/ops && org_allowed OpenTollGate/y && org_allowed opentollgate/y || die "self-test: a listed organisation was refused"
    out=$(org_refusal torvalds/linux)
    { ! org_allowed torvalds/linux && case "$out" in *torvalds/linux*"$ORGS_FILE"*OpenTollGate*Amperstrand*) ;; *) false ;; esac; } \
        || die "self-test: a repository outside the list was not refused naming it and the list ($out)"
    echo "ci-jobvm-watch: self-test: a repository outside tools/ci-jobvm-orgs.txt is refused naming itself and the list; a listed organisation passes in either case"
    # Our own factory, for another kind, is not "one started by hand": the
    # pid list is read as words, and a pid is ours only when the process
    # itself says it is a factory for that (repository, kind) — or descends
    # from one, as a forked subshell does. Stand-ins are sleeps with a
    # factory's command line; the text lives in this script, never in this
    # shell's own command line, so nothing here matches the pattern. No real
    # factory, no root, no network.
    local a b child cb why
    standins=''      # NOT local: the EXIT trap reads it, and a function's locals are gone by then
    standin() {
        # $1 = seconds; then the words that follow ci-jobvm.sh on a factory's
        # command line. A process whose command line is `bash -c … <words>`
        # with one child sharing it (a `read` subshell of a pipeline — a fork
        # that execs nothing, as a factory's forked subshells exec nothing).
        # The words live in this script, never in this shell's own command
        # line, so nothing here matches the watcher's pattern by accident.
        bash -c 'sleep "$0" | read -t "$0"' "$@" &
    }
    stop_standin() { # each stand-in, with the sleep its pipeline holds
        local s kids
        for s in "$@"; do
            read -r -a kids < <(pgrep -P "$s" -x sleep || true) || true
            kill "$s" ${kids[@]+"${kids[@]}"} 2>/dev/null || true
        done
    }
    mkdir -p "$tmp/state"; STATE_DIR=$tmp/state REPOS=(Amperstrand/x)
    n0=$(factory_count)     # what is on this host already (a real factory may be: the counts below are relative to it)
    standin 61 ci-jobvm.sh run --repo Amperstrand/x --jobs 1 --kind rust --idle-timeout 600
    a=$!; standins="$standins $a"
    trap '[ -z "$standins" ] || stop_standin $standins' EXIT
    sleep 0.3      # the fork is not there the instant the parent is
    child=$(pgrep -P "$a" -f -- 'ci-jobvm[.]sh run ' | head -n 1 || true); standins="$standins $child $(pgrep -P "$a" -x sleep || true)"
    [ -n "$child" ] || die "self-test: the stand-in factory forked no subshell"
    # one factory, though two processes carry its command line (the holder and the factory, or a factory and its subshell)
    [ "$(factory_count)" = $((n0 + 1)) ] || die "self-test: a factory whose subshell shares its command line counts as $(factory_count), want $((n0 + 1))"
    echo "$a" > "$STATE_DIR/Amperstrand-x.rust.lock.pid"
    is_factory_pid "$a" Amperstrand/x rust || die "self-test: a factory for (Amperstrand/x, rust) is not read back as one"
    is_factory_pid "$child" Amperstrand/x rust || die "self-test: a subshell of a factory is not read back as a factory"
    is_factory_pid "$a" Amperstrand/x python && die "self-test: a factory is read back as one of another kind"
    is_factory_pid "$a" Amperstrand/y rust && die "self-test: a factory is read back as one of another repository"
    is_factory_pid "$$" Amperstrand/x rust && die "self-test: this shell is read back as a factory"
    is_factory_pid '' Amperstrand/x rust && die "self-test: no pid is read back as a factory"
    [ "$(ppid_of "$a")" = "$$" ] || die "self-test: ppid_of does not read a process's parent (got '$(ppid_of "$a")', want $$)"
    out=$(our_factory_pids)
    printf '%s\n' "$out" | grep -qx "$a" && printf '%s\n' "$out" | grep -qx "$$" || die "self-test: our pids do not hold the factory and its parent ($out)"
    pid_is_ours "$child" " $a $$ " || die "self-test: a subshell of our factory is not ours"
    pid_is_ours "$child" " 999 $a $$ " || die "self-test: our pids as words do not hold a factory that is a whole word in them"
    pid_is_ours "$child" " 9$a " && die "self-test: a pid matched inside a longer number (has_word without its word boundaries)"
    if why=$(factory_busy Amperstrand/x python); then die "self-test: our own factory for rust was taken for one started by hand — python would have waited for it ($why)"; fi
    if why=$(factory_busy Amperstrand/x rust); then die "self-test: our own factory is taken for one started by hand ($why)"; fi
    # one for the same repository started by hand — no pid of ours beside a
    # lock, and not a child of ours: started from a shell of its own, as an
    # operator's is (the subshell that starts it is gone by the time we look)
    ( standin 63 ci-jobvm.sh run --repo Amperstrand/x --jobs 1 --kind python ) &
    sleep 0.5
    b=$(pgrep -f -- 'ci-jobvm[.]sh run .*--kind python' | head -n 1 || true); [ -n "$b" ] || die "self-test: the by-hand stand-in did not start"
    cb=$(pgrep -P "$b" -f -- 'ci-jobvm[.]sh run ' | head -n 1 || true); standins="$standins $b $cb $(pgrep -P "$b" -x sleep || true)"
    [ "$(factory_count)" = $((n0 + 2)) ] || die "self-test: two factories on the host count as $(factory_count), want $((n0 + 2))"
    why=$(factory_busy Amperstrand/x rust) || die "self-test: a factory started by hand for the repository does not block the kind rust"
    case "$why" in *"pid $b"*|*"pid $cb"*) ;; *) die "self-test: the by-hand reason does not name the factory ($why)" ;; esac
    why=$(factory_busy Amperstrand/x go) || die "self-test: a factory started by hand for the repository does not block the kind go"
    stop_standin "$b" "$cb"; sleep 0.2
    [ "$(factory_count)" = $((n0 + 1)) ] || die "self-test: a factory that is gone still counts ($(factory_count), want $((n0 + 1)))"
    # a stale pid file never makes a live process ours: the factory gone, a file naming this shell
    stop_standin "$a" "$child"; wait "$a" 2>/dev/null || true; sleep 0.2      # a waited-for process that was signalled returns 128+signal: not a failure here
    [ "$(factory_count)" = "$n0" ] || die "self-test: with the stand-ins gone the count is $(factory_count), want $n0"
    echo "ci-jobvm-watch: self-test: a factory counts toward --max-vm from the moment it exists — one per factory, whatever processes share its command line, gone when it is"
    echo "$$" > "$STATE_DIR/Amperstrand-x.rust.lock.pid"
    [ -z "$(our_factory_pids)" ] || die "self-test: a stale pid file made this shell one of our factories"
    # A pid file is not an identity: stop and on_term — as root — signal a pid
    # only when the process still is what the file says (a stale file in /run
    # may name a live process that is not a watcher or a factory).
    is_watcher_pid "$$" || die "self-test: this ci-jobvm-watch is not read back as one"
    [ "$(watcher_state "$$")" = alive ] || die "self-test: a running watcher is not 'alive' ($(watcher_state "$$"))"
    sleep 300 & s=$!; standins="$standins $s"; sleep 0.2
    is_watcher_pid "$s" && die "self-test: a sleep is read back as a watcher"
    [ "$(watcher_state "$s")" = other ] || die "self-test: a live process that is not a watcher is not 'other' ($(watcher_state "$s"))"
    kill "$s"; wait "$s" 2>/dev/null || true
    [ "$(watcher_state "$s")" = dead ] || die "self-test: a process that is gone is not 'dead'"
    [ "$(watcher_state '')" = dead ] || die "self-test: no pid is not 'dead'"
    echo "ci-jobvm-watch: self-test: a pid file is not an identity — a signal goes only to a process that still is the watcher, or the factory of that (repository, kind); another live process is 'other' and is never signalled"
    trap - EXIT
    echo "ci-jobvm-watch: self-test: a factory is ours only when its process says so — our own, for another kind, is not one started by hand; a subshell of ours is ours; one started by hand blocks every kind of its repository; a stale pid file names nothing"
    # GitHub's rate limit: the pause must reach the loop. The look runs in a
    # command substitution — a subshell — and a variable set there dies with
    # it: the log said "pausing for 60 s" and the loop slept its plain
    # interval. A stand-in gh, first in PATH, so no real call: GitHub's
    # rate-limit words end the look with status 2, any other failure with 1.
    mkdir -p "$tmp/stub"
    cat > "$tmp/stub/gh" <<'G'
#!/usr/bin/env bash
# A stand-in: answers with an error; when GH_STUB_LANE names a file it records
# the lane it was called in and THAT a credential was handed — never which.
[ -z "${GH_STUB_LANE:-}" ] || printf '%s %s\n' "${GH_GUARD_LANE-<unset>}" "${GH_TOKEN+set}" >> "$GH_STUB_LANE"
printf '%s\n' "${GH_STUB_SAYS:-HTTP 500: Internal Server Error}" >&2
exit 1
G
    chmod +x "$tmp/stub/gh"
    rate_test() {
        : > "$API_ERR"
        # queued_jobs as the caller invokes it: in a command substitution (its api_fail ends that subshell)
        export GH_STUB_SAYS='HTTP 403: API rate limit exceeded for user ID 1. (But here'"'"'s the good news: Authenticated requests get a higher rate limit.)'
        rc=0; jobs=$(queued_jobs Amperstrand/x) || rc=$?
        [ "$rc" = 2 ] || { echo "ci-jobvm-watch: self-test: a rate-limited look ended with $rc, not 2" >&2; exit 1; }
        export GH_STUB_SAYS='HTTP 403: You have exceeded a secondary rate limit.'
        rc=0; jobs=$(queued_jobs Amperstrand/x) || rc=$?
        [ "$rc" = 2 ] || { echo "ci-jobvm-watch: self-test: a secondary rate limit ended the look with $rc, not 2" >&2; exit 1; }
        export GH_STUB_SAYS='HTTP 500: Internal Server Error'
        rc=0; jobs=$(queued_jobs Amperstrand/x) || rc=$?
        [ "$rc" = 1 ] || { echo "ci-jobvm-watch: self-test: a look that failed for another reason ended with $rc, not 1" >&2; exit 1; }
        RATE_PAUSED=
        rc=0; poll_repo Amperstrand/x || rc=$?
        { [ "$rc" = 0 ] && [ -z "$RATE_PAUSED" ]; } || { echo "ci-jobvm-watch: self-test: a look that failed for another reason paused the watcher" >&2; exit 1; }
        export GH_STUB_SAYS='HTTP 403: You have exceeded a secondary rate limit.'
        RATE_PAUSED=
        rc=0; poll_repo Amperstrand/x || rc=$?
        { [ "$rc" = 0 ] && [ "$RATE_PAUSED" = 1 ]; } || { echo "ci-jobvm-watch: self-test: the rate pause did not reach the caller (RATE_PAUSED='${RATE_PAUSED:-}')" >&2; exit 1; }
    }
    out=$(PATH="$tmp/stub:$PATH" TOK=stand-in-not-a-token API_ERR=$tmp/api.err rate_test 2>&1) || die "self-test: the rate-limit pause — $(printf '%s\n' "$out" | tail -1 | cut -c1-200)"
    printf '%s\n' "$out" | grep -q "GitHub's rate limit: pausing for $RATE_PAUSE s" || die "self-test: the log does not say the watcher pauses on GitHub's rate limit"
    echo "ci-jobvm-watch: self-test: a look that fails on GitHub's rate limit (primary or secondary) hands the pause to the loop as its status; any other failure leaves the loop awake"
    # Every gh call carries a lane of its own for a host's gh budget guard
    # (AGENTS.md #46): the watcher's — never none (the default lane is every
    # agent's), never the factory's.
    lane_of() { # $1 = a file; what the stand-in recorded of one call
        : > "$1"
        PATH="$tmp/stub:$PATH" TOK=stand-in-not-a-token API_ERR=$tmp/api.err GH_STUB_LANE="$1" gh_api user --jq .login >/dev/null 2>&1 || true
        cat "$1"
    }
    [ "$(lane_of "$tmp/lane")" = 'ci-jobvm-watch set' ] || die "self-test: a gh call of the watcher does not carry its own lane with the credential in its environment ($(cat "$tmp/lane"))"
    [ "$(CI_JOBVM_WATCH_GUARD_LANE=another-lane lane_of "$tmp/lane")" = 'another-lane set' ] || die "self-test: CI_JOBVM_WATCH_GUARD_LANE does not name the lane ($(cat "$tmp/lane"))"
    # the credential check at start: a credential GitHub refuses is exit 3 — said, not watched against for hours — and its call carries the lane too
    : > "$tmp/lane"; rc=0; out=$(PATH="$tmp/stub:$PATH" CI_JOBVM_GH_TOKEN=stand-in-not-a-token STATE_DIR=$tmp/state API_ERR=$tmp/api.err GH_STUB_LANE=$tmp/lane credential 2>&1) || rc=$?
    { [ "$rc" = 3 ] && [ "$(cat "$tmp/lane")" = 'ci-jobvm-watch set' ] && printf '%s\n' "$out" | grep -q 'GitHub does not accept the registration credential'; } \
        || die "self-test: the credential check at start — rc=$rc, lane '$(cat "$tmp/lane")'"
    echo "ci-jobvm-watch: self-test: every gh call of the watcher carries the lane ci-jobvm-watch (CI_JOBVM_WATCH_GUARD_LANE names another) with the credential in its environment alone"
    # an option that wants a value and has none is a usage error that says so — like every other option
    rc=0; out=$("$0" --scratch-dir 2>&1 >/dev/null) || rc=$?
    { [ "$rc" = 2 ] && case "$out" in *'--scratch-dir must be a directory'*) true ;; *) false ;; esac; } || die "self-test: --scratch-dir without a value did not refuse as usage (rc=$rc: $(printf '%s\n' "$out" | head -1 | cut -c1-120))"
    rm -rf "$tmp"
    echo "ci-jobvm-watch: self-test: the kinds read from the table; a lock and a log per (repository, kind); a job is ours with ci-jobvm and exactly one kind — counted by kind; no kind, or two, is odd and said; a hosted job is nothing"
    echo "ci-jobvm-watch: self-test finished"
    exit 0
}

# --- argument parsing ----------------------------------------------------------

case "$CMD" in
    -h|--help) usage ;;
    --self-test) cmd_self_test ;;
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
        --max-vm) [ $# -ge 2 ] && [[ $2 =~ ^[1-9][0-9]*$ ]] || usage_die "--max-vm must be a whole number, at least 1"; MAX_VM=$2; shift 2 ;;
        --max-runs) [ $# -ge 2 ] && [[ $2 =~ ^[1-9][0-9]*$ ]] || usage_die "--max-runs must be a whole number, at least 1"; MAX_RUNS=$2; shift 2 ;;
        --scratch-dir) [ $# -ge 2 ] || usage_die "--scratch-dir must be a directory — where the job VMs' layers go, with --scratch-gb"; SCRATCH_DIR=$2; shift 2 ;;
        --scratch-gb) [ $# -ge 2 ] && [[ $2 =~ ^[1-9][0-9]*$ ]] || usage_die "--scratch-gb must be a whole number of GiB, at least 1"; SCRATCH_GB=$2; shift 2 ;;
        --disk-gb) [ $# -ge 2 ] && [[ $2 =~ ^[1-9][0-9]*$ ]] || usage_die "--disk-gb must be a whole number of GB, at least 1"; DISK_GB=$2; shift 2 ;;
        --once) ONCE=1; shift ;;
        --dry-run) DRY_RUN=1; shift ;;
        *) usage_die "unknown option: $1" ;;
    esac
done
[ ${#REPOS[@]} -gt 0 ] || REPOS=(Amperstrand/ops)
# The organisations automated verdicts may touch (owner's ruling 2026-12-27):
# every repository here is held to the list before anything is polled,
# registered or booted — refused in one line, naming the repository.
for r in "${REPOS[@]}"; do org_allowed "$r" || die "$(org_refusal "$r")"; done
{ [ -n "$SCRATCH_DIR" ] && [ -n "$SCRATCH_GB" ]; } || [ -z "$SCRATCH_DIR$SCRATCH_GB" ] || usage_die "--scratch-dir and --scratch-gb go together"
if [ "$CMD" = status ] || [ "$CMD" = stop ]; then
    [ -z "$STANDING_LABEL$ONCE$DRY_RUN$SCRATCH_DIR$SCRATCH_GB$DISK_GB" ] && [ "$INTERVAL" = 300 ] && [ "$IDLE_TIMEOUT" = 600 ] && [ "$MAX_LIFETIME" = 7200 ] || usage_die "status and stop take --repo only"
fi
case "$CMD" in
    watch) cmd_watch ;;
    status) cmd_status ;;
    stop) cmd_stop ;;
esac
