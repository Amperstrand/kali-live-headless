#!/usr/bin/env bash
# ci-manual.sh — run a repository's CI jobs BY HAND on the HP's just-in-time
# job VMs, report on the pull request, publish the artifacts to Blossom, and
# keep them on the scratch. For when GitHub Actions will not run them
# (owner direction 2026-12-27: OpenTollGate has Actions disabled for the whole
# organization).
#
#   tools/ci-manual.sh run --repo OWNER/NAME (--pr N | --ref REF)
#                  [--kind K] [--jobs 'name=command']... [--jobs-file FILE]
#                  [--time-limit S]
#                  [--no-publish] [--dry-run]
#                      --dry-run: the VM runs and a pass is published; the
#                      comment is printed and nothing is posted
#   tools/ci-manual.sh run --repo OWNER/NAME --all-prs       # the queue
#   tools/ci-manual.sh republish --run DIR    # publish (again) what a run kept
#   tools/ci-manual.sh render --run DIR       # the comment as it would be posted
#   tools/ci-manual.sh post --repo OWNER/NAME --run DIR       # re-post a PASS
#   tools/ci-manual.sh post-held --repo OWNER/NAME --run DIR  # post a reviewed held run
#   tools/ci-manual.sh post-missing --repo OWNER/NAME  # the PASSes of the queue that have no comment yet
#   tools/ci-manual.sh status --repo OWNER/NAME
#   tools/ci-manual.sh prune [--repo OWNER/NAME]
#   tools/ci-manual.sh --self-test
#
# Posting is ASYMMETRIC (owner ruling 2026-12-27, Amperstrand/ops
# state/decisions.tsv: an automated harness posts only a positive result with
# positive evidence; a FAIL is never posted automatically). A run PASSES only
# when every job exited 0, the VM exited 0, every job the VM was started with
# has its result and the script reached its own last line, and every artifact
# and the logs were published with their sha256 recorded (step 5, a pass
# only). Anything else — a failing job, a non-zero VM exit, no results, a
# results list that is not whole, a publish that did not complete, a timeout,
# a transport
# failure — is HELD: nothing is posted and nothing is published; the comment
# text is kept as HELD.md in the run directory, a queue row says `held`, and
# $ROOT/HELD.tsv has one line per held run for review; `post-held --run DIR`
# posts one by hand. And the poster refuses outright unless the kill switch
# exists: ~/.config/ci-jobvm/POSTING_ENABLED (inside the build root:
# /root/.config/ci-jobvm/POSTING_ENABLED; CI_MANUAL_POSTING_ENABLED names
# another path). Without it a passing run is held too, unpublished.
#
# And only our own projects (owner's ruling 2026-12-27: "we only do automated
# verdicts on opentollgate and amperstrand projects. never other repos"):
# every command that names a repository refuses one outside
# tools/ci-jobvm-orgs.txt — one line, naming the repository and the list —
# before anything is fetched, booted, published or posted.
#
# What one run does, in order:
#   1. resolves the pull request's head (or the ref): sha, title, draft;
#   2. fetches the code at that sha into a worktree of a mirror under
#      $ROOT/<owner>-<name>.git — never the branch, the sha;
#   3. boots ONE job VM (ci-jobvm.sh shell: the kind's image, or the
#      repository's own layer when it serves the kind; the scratch for the
#      layer; --artifacts to hand outputs out) and runs the jobs in it, one
#      after the other, each with its log, its exit code and its seconds;
#   4. reads the results back from the VM's console (CI_MANUAL: job … lines)
#      and the artifacts back over the second serial port — bytes, checked as
#      a tar before anything is extracted;
#   5. publishes — a pass only: every artifact (parts of at most 90 MiB) and
#      one archive of the logs to Blossom with OUR key (nak, from the build
#      root; the key read from a file, passed in the environment, never
#      printed), at least one server per file, every part's sha256 and URL
#      recorded;
#   6. reports on the pull request — a commit status on the head sha
#      (context ci-hp/<repo>) and ONE comment from a fixed template — a PASS
#      only, and only with posting armed (see "Posting is ASYMMETRIC" above);
#      --dry-run prints the comment instead and posts nothing (a pass is
#      published all the same);
#   7. keeps everything under $ROOT/<owner>-<name>/<sha>/<timestamp>/ until
#      prune.
#
# The queue (--all-prs): every open pull request, newest first, one after
# the other, one VM at a time; the state is checkpointed after each
# (queue.tsv). A stop loses nothing: the pull request in flight keeps its
# `running` row and the next call takes it again. A pull request whose run
# was held is recorded as held — not retried, and never posted; it waits in
# $ROOT/HELD.tsv for review. One the queue itself dies on (it will not
# resolve, its sha will not fetch) is held the same way, with the reason —
# not taken again, to die again, at the top of every later list.
#
# Jobs: --jobs 'name=command' (repeatable) or a file of `name<TAB>command`
# lines; without either, the repository's own (jobs_builtin): for
# OpenTollGate/tollgate-module-basic-go, test.yml's go-test matrix and
# main-test as its CI runs them, and the release lane's five targets
# (build-package.yml compile-binaries: arm64, armv7, mipsle-softfloat,
# mips-softfloat, amd64) with the repository's own flags. Whatever a job
# writes to .ci-out/ in the checkout is an artifact.
#
# Environment:
#   CI_MANUAL_ROOT          /scratch/ci-manual
#   CI_MANUAL_BLOSSOM_SERVERS  /toolchain/ops-ci/blossom-servers.txt   one URL per line
#   CI_MANUAL_BLOSSOM_KEY      /toolchain/ops-ci/secrets/blossom-nsec   never printed, never in a VM
#   CI_MANUAL_NAK              /usr/local/bin/nak
#   CI_JOBVM_GH_TOKEN_FILE (or _GH_TOKEN)   as ci-jobvm.sh: for the GitHub API
#   the rest as ci-jobvm.sh (CI_JOBVM_STORE, CI_JOBVM_WG_*, …): this runs
#   inside the build root, through /toolchain/ops-ci/enter.sh.
#
# Exit codes: 0 a run PASSED and (unless --dry-run or the kill switch is
# off) its report went out; 1 a run was held — a failing job, a non-zero VM
# exit, no results, an incomplete publish — with nothing posted; 2 usage;
# 3 prerequisite missing.

set -euo pipefail

HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
die() { printf 'ci-manual: %s\n' "$*" >&2; DIE_WHY=$*; exit 1; }
log() { printf 'ci-manual: [%s] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }
usage() { sed -n '2,/^# Exit codes/p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
usage_die() { printf 'ci-manual: %s\n\n' "$*" >&2; usage; }

CI_JOBVM=${CI_JOBVM:-$HERE/ci-jobvm.sh}
KINDS_TSV=${CI_JOBVM_KINDS_TSV:-$HERE/ci-jobvm-kinds.tsv}
ROOT=${CI_MANUAL_ROOT:-/scratch/ci-manual}
SERVERS_FILE=${CI_MANUAL_BLOSSOM_SERVERS:-/toolchain/ops-ci/blossom-servers.txt}
KEY_FILE=${CI_MANUAL_BLOSSOM_KEY:-/toolchain/ops-ci/secrets/blossom-nsec}
NAK=${CI_MANUAL_NAK:-/usr/local/bin/nak}
STORE=${CI_JOBVM_STORE:-/var/lib/ci-jobvm/store}
SCRATCH_DIR=/scratch/ci-jobvm
SCRATCH_GB=120
DISK_GB=100
PART_MB=90                     # a part is at most this; the server's maximum is 100 MiB per file
KEEP_DAYS=14
KEEP_RUNS=10
SCRATCH_HIGH_PCT=60
CONTEXT_PREFIX=ci-hp
# The kill switch: unless this file exists, nothing is posted — ever — and a
# passing run is held for it (owner ruling 2026-12-27).
POSTING_SWITCH=${CI_MANUAL_POSTING_ENABLED:-${HOME:-/root}/.config/ci-jobvm/POSTING_ENABLED}
HELD_TSV=$ROOT/HELD.tsv             # one line per held run: when, what, why, where — for review
ORGS_FILE=$HERE/ci-jobvm-orgs.txt   # the organisations automated verdicts may touch (owner's ruling 2026-12-27): nothing runs or posts for any other

# --- where automated verdicts may go ---------------------------------------------

org_allowed() {
    # $1 = OWNER/NAME. Status 0 when OWNER is in tools/ci-jobvm-orgs.txt
    # (one organisation per line, compared without case). The list must be
    # readable: without it nothing may run.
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
    printf '%s is outside the organisations automated verdicts may touch — %s names: %s (owner ruling 2026-12-27) — nothing was fetched, booted, published or posted\n' \
        "$1" "$ORGS_FILE" "$(grep -vE '^[[:space:]]*(#|$)' "$ORGS_FILE" 2>/dev/null | tr '\n' ' ' | sed 's/ *$//')"
}

REPO='' PR='' REF='' ALL_PRS='' KIND='' KIND_QUEUE='' DRY_RUN='' NO_PUBLISH='' TIME_LIMIT=2700 RUN_DIR_OPT='' REPO_SET=''
VERDICT=held HELD_WHY=''            # of the run at hand: pass only on positive evidence (run_verdict); else why it is held
JOBS=() JOBS_FILE=''
declare -a JOB_NAME=() JOB_CMD=()

has_word() { case " $1 " in *" $2 "*) return 0 ;; esac; return 1; }
tsv_lines() {
    # $1 = a TSV file; prints it with a record separator (US, \036) for every
    # tab, so `IFS=$'\036' read` keeps an EMPTY field where it is — a tab is
    # IFS whitespace, and `IFS=$'\t' read` collapses the empty field and
    # shifts every column after it (2026-12-27: a queue row written with an
    # empty sha lost its run directory that way).
    tr '\t' '\036' < "$1"
}
man_get() { awk -v k="$2" -F= '$1 == k { print substr($0, index($0, "=") + 1); exit }' "$1"; }
kind_list() { awk -F'\t' '!/^[[:space:]]*#/ && NF >= 2 { print $1 }' "$KINDS_TSV" 2>/dev/null | tr '\n' ' ' | sed 's/ $//'; }
kind_profile() { awk -F'\t' -v k="$1" '!/^[[:space:]]*#/ && $1 == k { print $2; exit }' "$KINDS_TSV" 2>/dev/null; }
manifest_kinds() {
    local k; k=$(man_get "$1" kinds)
    if [ -n "$k" ]; then printf '%s\n' "$k"; return 0; fi
    has_word "$(man_get "$1" features)" rust && printf 'rust '
    has_word "$(man_get "$1" features)" go && printf 'go '
    grep -qs '^python3=' "$STORE/golden-core.packages" 2>/dev/null && printf 'python'
    printf '\n'
}
need_cmds() { local c; for c in "$@"; do command -v "$c" >/dev/null 2>&1 || { printf 'ci-manual: missing command: %s\n' "$c" >&2; exit 3; }; done; }

# --- GitHub -------------------------------------------------------------------

TOK=
credential() {
    # As ci-jobvm.sh: the credential is handed to each gh call in that call's
    # environment — never exported, never an argument, never printed.
    if [ -n "${CI_JOBVM_GH_TOKEN:-}" ]; then TOK=$CI_JOBVM_GH_TOKEN
    elif [ -n "${CI_JOBVM_GH_TOKEN_FILE:-}" ]; then
        [ -r "$CI_JOBVM_GH_TOKEN_FILE" ] || die "no registration credential: CI_JOBVM_GH_TOKEN_FILE is not readable: $CI_JOBVM_GH_TOKEN_FILE"
        TOK=$(head -n 1 "$CI_JOBVM_GH_TOKEN_FILE")
    fi
    [ -n "$TOK" ] || { printf 'ci-manual: no GitHub credential — CI_JOBVM_GH_TOKEN_FILE; nothing to resolve or report with\n' >&2; exit 3; }
}
gh_() { local -r a=(gh "$@"); GH_TOKEN="$TOK" "${a[@]}"; }

resolve_pr() {
    # $1 = number. Sets PR_SHA, PR_TITLE, PR_DRAFT, PR_HEAD, PR_URL.
    local j; j=$(gh_ pr view "$1" --repo "$REPO" --json number,title,headRefOid,headRefName,isDraft,url) || die "could not read pull request #$1 of $REPO"
    PR_SHA=$(printf '%s' "$j" | python3 -c 'import json,sys; print(json.load(sys.stdin)["headRefOid"])')
    PR_TITLE=$(printf '%s' "$j" | python3 -c 'import json,sys; print(json.load(sys.stdin)["title"])')
    PR_HEAD=$(printf '%s' "$j" | python3 -c 'import json,sys; print(json.load(sys.stdin)["headRefName"])')
    PR_DRAFT=$(printf '%s' "$j" | python3 -c 'import json,sys; print("draft" if json.load(sys.stdin)["isDraft"] else "")')
    PR_URL=$(printf '%s' "$j" | python3 -c 'import json,sys; print(json.load(sys.stdin)["url"])')
}

resolve_ref() {
    # $1 = a ref. Sets PR_SHA, PR_TITLE (the commit's first line), PR_HEAD.
    local j; j=$(gh_ api "repos/$REPO/commits/$1") || die "could not resolve $1 in $REPO"
    PR_SHA=$(printf '%s' "$j" | python3 -c 'import json,sys; print(json.load(sys.stdin)["sha"])')
    PR_TITLE=$(printf '%s' "$j" | python3 -c 'import json,sys; print(json.load(sys.stdin)["commit"]["message"].splitlines()[0])')
    PR_HEAD=$1; PR_DRAFT=; PR_URL=
}

# --- the code -----------------------------------------------------------------

mirror_of() { printf '%s/%s.git' "$ROOT" "${REPO//\//-}"; }

ensure_mirror() {
    # A bare mirror of the repository, fetched at the sha we build: the code
    # that is built is the code that was reviewed, never a branch tip that
    # moved. A private repository is read with gh's credential helper — the
    # token in that one command's environment, never in the URL.
    local m; m=$(mirror_of)
    mkdir -p "$ROOT"
    if [ ! -d "$m" ]; then
        log "cloning the mirror of $REPO"
        # a partial clone (blob:none): the history's bytes come when a checkout needs them
        GH_TOKEN=$TOK git -c credential.helper= -c 'credential.helper=!gh auth git-credential' clone -q --bare --filter=blob:none "https://github.com/$REPO.git" "$m" 2>/dev/null \
            || die "could not clone $REPO"
        # lazy fetches of blobs need the credential too, for a private repository
        git -C "$m" config remote.origin.promisor true
        git -C "$m" config credential.helper '!gh auth git-credential'
    else
        git -C "$m" config remote.origin.promisor true
        git -C "$m" config credential.helper '!gh auth git-credential'
    fi
    GH_TOKEN=$TOK git -C "$m" -c credential.helper= -c 'credential.helper=!gh auth git-credential' fetch -q origin "+refs/heads/*:refs/heads/*" "+refs/pull/*/head:refs/remotes/pull/*/head" 2>/dev/null \
        || log "note: a fetch of the mirror did not succeed in full — building what is there, if the sha is"
    git -C "$m" cat-file -e "$PR_SHA^{commit}" 2>/dev/null \
        || GH_TOKEN=$TOK git -C "$m" -c credential.helper= -c 'credential.helper=!gh auth git-credential' fetch -q origin "$PR_SHA" 2>/dev/null \
        || die "the sha $PR_SHA is not in $REPO"
}

checkout_at() {
    # $1 = a directory; a worktree of the mirror at the sha. A partial clone
    # fetches the blobs it needs here — with the credential, for a private one.
    GH_TOKEN=$TOK git -C "$(mirror_of)" worktree add -q --detach "$1" "$PR_SHA" 2>/dev/null || die "could not check out $PR_SHA into $1"
    GH_TOKEN=$TOK git -C "$1" checkout -q --detach "$PR_SHA"
}

# --- the image for the kind ----------------------------------------------------

image_profile_for() {
    # $1 = repo, $2 = kind. The profile FILE whose image the VM boots: the
    # repository's own layer when exactly one serves the kind, else the kind's
    # own image. Prints the path; dies when there is none to boot.
    local m n=0 found='' kp; kp=$(kind_profile "$2")
    for m in "$STORE"/golden-*.manifest; do
        [ -r "$m" ] || continue
        [ "$(man_get "$m" layer)" = project ] && [ "$(man_get "$m" project_repo)" = "$1" ] || continue
        has_word "$(manifest_kinds "$m")" "$2" || continue
        found=$(man_get "$m" profile); n=$((n + 1))
    done
    [ "$n" -le 1 ] || die "$n layers of $1 serve the kind $2 and this tool cannot choose between them — give the jobs a kind only one of them serves, or remove a layer (its golden-<profile>.manifest in the store)"
    [ -n "$found" ] || found=$kp
    [ -r "$HERE/ci-jobvm-profiles/$found.sh" ] && [ -r "$STORE/golden-$found.qcow2" ] \
        || die "no image serves the kind $2 here (profile $found) — build it: ci-jobvm.sh image build --profile tools/ci-jobvm-profiles/$found.sh"
    printf '%s\n' "$HERE/ci-jobvm-profiles/$found.sh"
}

# --- the jobs -------------------------------------------------------------------

add_job() {
    # $1 = name, $2 = command
    # a name may carry spaces and parentheses ("go-test (src/valve)"); not a
    # tab (the results file), a quote or a backslash (the script it goes into)
    case "$1" in ''|*$'\t'*|*$'\n'*|*"'"*|*'\\'*) die "not a job name: $1" ;; esac
    JOB_NAME+=("$1"); JOB_CMD+=("$2")
}

jobs_builtin() {
    # What the repository's own CI runs for the kind, by name — the same
    # commands its workflows run. Anything else: --jobs.
    local m
    case "$REPO" in
        OpenTollGate/tollgate-module-basic-go)
            # test.yml go-test: one job per module of its matrix, its flags.
            # Two modules are not run: their tests talk to live Cashu mints
            # (tollwallet, merchant) — the VM leaves only through an
            # allowlisted proxy, and the mints are not on it (owner's call).
            for m in src/config_manager src/utils src/cmd/tollgate-cli src/lightning \
                     src/tollgate_protocol src/valve src/wireless_gateway_manager; do
                add_job "go-test ($m)" "cd '$m' && go test ./... -v -count=1 -race"
            done
            add_job 'main-test' 'cd src && go test -v -count=1 -race -tags testenv .'
            add_job 'build (5 targets)' 'build_targets'
            ;;
        Amperstrand/amperstrand-ops)
            add_job 'tests/test_session_queue.py' 'python3 tests/test_session_queue.py'
            add_job 'tests/test_session_runner.py' 'python3 tests/test_session_runner.py' ;;
        Amperstrand/tollgate-s3-rs)
            add_job 'fmt' 'cargo fmt --all -- --check'
            add_job 'clippy' 'cargo clippy --workspace -- -D warnings'
            add_job 'test' 'cargo test --workspace'
            add_job 'deny' 'cargo deny check' ;;
        Amperstrand/cdk-walletd)
            add_job 'build (x86_64-unknown-linux-musl)' 'cargo build --release --target x86_64-unknown-linux-musl && cp -a target/x86_64-unknown-linux-musl/release/cdk-walletd .ci-out/'
            add_job 'deny' 'cargo deny check' ;;
        Amperstrand/signer)
            add_job 'fmt' 'cargo fmt --all -- --check'
            add_job 'clippy' 'cargo clippy --workspace --all-targets -- -D warnings'
            add_job 'build (module + simulator)' 'cargo build --locked -p trusted-sim -p signer-cli -p trusted-pkcs11'
            add_job 'test (without the stories)' 'cargo test --workspace --locked --exclude signer-stories'
            add_job 'firmware (thumbv7em-none-eabihf)' 'cargo build --locked -p signer-firmware --target thumbv7em-none-eabihf --bins' ;;
        *) die "no built-in jobs for $REPO — give --jobs 'name=command' (one per --jobs) or --jobs-file FILE" ;;
    esac
}

not_run_note() {
    # The fixed line for what the VM does not run, per repository.
    case "$REPO" in
        OpenTollGate/tollgate-module-basic-go)
            printf '%s\n' 'go-test (src/tollwallet), go-test (src/merchant): not run — their tests talk to live Cashu mints, which the job VM cannot reach (egress allowlist).' ;;
    esac
}

# --- one run ---------------------------------------------------------------------

# The script the VM runs: every job in turn, each logged, timed and summed up
# on the console; the logs and the results travel out with the artifacts.
guest_script() {
    # The two addresses the isolation probe tries come from the host, written
    # first so the script has them before it uses them.
    # … so are the sha and the commit's time: the workflow's own step "Derive
    # SOURCE_DATE_EPOCH from source commit" — local mode carries no .git, so
    # build-env.sh cannot derive it in the VM (2026-12-27, first run).
    printf 'CI_MANUAL_HOST_IP=%s\nCI_MANUAL_LAN_IP=%s\nCI_MANUAL_SHA=%s\nSOURCE_DATE_EPOCH=%s\nexport CI_MANUAL_SHA SOURCE_DATE_EPOCH\n' \
        "$(ip route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')" \
        "$(ip route show default | awk '{print $3; exit}')" \
        "$PR_SHA" "$(git -C "$(mirror_of)" show -s --format=%ct "$PR_SHA" 2>/dev/null || date +%s)"
    cat <<'GUEST'
set -u
cd "$HOME/work" 2>/dev/null || cd /home/runner/work
mkdir -p .ci-out/ci-manual/logs .ci-manual
i=0
run_job() {
    i=$((i + 1))
    name=$1; cmd=$2
    # the log's name: the job's, with what a path cannot carry replaced
    log=$(printf '%02d-%s' "$i" "$(printf '%s' "$name" | tr -c 'A-Za-z0-9._-' '-')").log
    printf 'CI_MANUAL: job %s begin\n' "$name"
    s=$(date +%s)
    ( cd "$PWD" && eval "$cmd" ) > ".ci-out/ci-manual/logs/$log" 2>&1
    rc=$?
    e=$(date +%s)
    printf '%s\t%s\t%s\t%s\n' "$name" "$rc" "$((e - s))" "$log" >> .ci-out/ci-manual/results.tsv
    printf 'CI_MANUAL: job %s rc=%s seconds=%s\n' "$name" "$rc" "$((e - s))"
    if [ "$rc" != 0 ]; then echo "----- last lines of $name -----"; tail -n 30 ".ci-out/ci-manual/logs/$log"; echo "-----"; fi
}
# isolation, probed first and said on the console: the host, the LAN gateway
# and the direct internet are unreachable; only the proxy is a way out
host_ip="${CI_MANUAL_HOST_IP:-}"; gw_ip="${CI_MANUAL_LAN_IP:-}"
[ -n "$host_ip" ] && { curl -s -o /dev/null -m 5 --noproxy '*' "http://$host_ip/" ; echo "CI_MANUAL: isolation host rc=$?"; }
[ -n "$gw_ip" ] && { curl -s -o /dev/null -m 5 --noproxy '*' "http://$gw_ip/" ; echo "CI_MANUAL: isolation lan rc=$?"; }
curl -s -o /dev/null -m 8 --noproxy '*' https://github.com/ ; echo "CI_MANUAL: isolation direct rc=$?"
curl -s -o /dev/null -m 15 -x "$https_proxy" https://api.github.com/ ; echo "CI_MANUAL: isolation proxy rc=$?"
build_targets() {
    # The release lane's five targets (build-package.yml compile-binaries), with
    # the repository's own flags from packaging/build-env.sh and its version
    # fence; the binaries land in .ci-out/tg/<key>/.
    TG_ROOT="$PWD"; export TG_ROOT
    BUILD_VERSION="$(tr -d '[:space:]' < VERSION)-$(printf '%s' "$CI_MANUAL_SHA" | cut -c1-7)"; export BUILD_VERSION
    . packaging/build-env.sh
    LDFLAGS="$(go_ldflags "$BUILD_VERSION")"; CLI_LDFLAGS="$(cli_ldflags "$BUILD_VERSION")"
    export TG_REQUIRE_VERSION_CONSISTENCY=1
    for t in arm64 armv7 mipsle-softfloat mips-softfloat amd64; do
        case "$t" in
            arm64) goarch=arm64; goarm=; gomips= ;;
            armv7) goarch=arm; goarm=7; gomips= ;;
            mipsle-softfloat) goarch=mipsle; goarm=; gomips=softfloat ;;
            mips-softfloat) goarch=mips; goarm=; gomips=softfloat ;;
            amd64) goarch=amd64; goarm=; gomips= ;;
        esac
        echo "=== building $t (GOARCH=$goarch GOARM=${goarm:-} GOMIPS=${gomips:-}) ==="
        mkdir -p ".ci-out/tg/$t"
        GOOS=linux GOARCH=$goarch GOARM=${goarm:-} GOMIPS=${gomips:-} go build -C src -o "$TG_ROOT/.ci-out/tg/$t/tollgate-wrt" -trimpath -buildvcs=false -ldflags="$LDFLAGS" .
        GOOS=linux GOARCH=$goarch GOARM=${goarm:-} GOMIPS=${gomips:-} go build -C src/cmd/tollgate-cli -o "$TG_ROOT/.ci-out/tg/$t/tollgate" -trimpath -buildvcs=false -ldflags="$CLI_LDFLAGS"
        tg_assert_version_consistency "$TG_ROOT/.ci-out/tg/$t/tollgate-wrt" "$BUILD_VERSION"
        tg_assert_version_consistency "$TG_ROOT/.ci-out/tg/$t/tollgate" "$BUILD_VERSION"
        ( cd .ci-out/tg && sha256sum "$t"/tollgate-wrt "$t"/tollgate > "$t"/SHA256SUMS )
    done
}
GUEST
}

guest_script_lines() {
    local i
    for i in "${!JOB_NAME[@]}"; do printf 'run_job %s %s\n' "$(printf '%q' "${JOB_NAME[$i]}")" "$(printf '%q' "${JOB_CMD[$i]}")"; done
}

need_root() { [ "$(id -u)" = 0 ] || die "needs root (the factory does)"; }

load_run_dir() {
    # From a run's own record (run.conf) and its files: the repository, the
    # sha, the pull request, the kind; the results, the verdict, the logs' URL.
    RUN_DIR=${RUN_DIR%/}; RUN_DIR=$(readlink -f "$RUN_DIR")
    while IFS='=' read -r k v || [ -n "$k" ]; do      # a record without a final newline keeps its last line (AGENTS.md #29)
        case "$k" in repo) REPO=$v ;; sha) PR_SHA=$v ;; head) PR_HEAD=$v ;; draft) PR_DRAFT=$v ;; url) PR_URL=$v ;; pr) PR=$v ;; title) PR_TITLE=$v ;; kind) KIND=$v ;; profile) PROFILE=$v ;; esac
    done < "$RUN_DIR/run.conf"
    RESULTS=$RUN_DIR/results.tsv; PASS_N=$(awk -F'\t' '$2 == 0' "$RESULTS" | wc -l); FAIL_N=$(awk -F'\t' '$2 != 0' "$RESULTS" | wc -l)
    VM_RC=0; grep -q 'CI_JOBVM_SHELL: exit 0' "$RUN_DIR/console.log" 2>/dev/null || VM_RC=125
    mkdir -p "$RUN_DIR/out/.ci-manual"
    [ -r "$RUN_DIR/out/.ci-out/ci-manual/results.tsv" ] || cp "$RESULTS" "$RUN_DIR/out/.ci-out/ci-manual/results.tsv"
    [ -r "$RUN_DIR/published.tsv" ] || : > "$RUN_DIR/published.tsv"
    LOG_URL=$(awk -F'\t' '$1 == "ci-manual/logs.tgz" {print $5}' "$RUN_DIR/published.tsv")
}

# --- the verdict and the posting (asymmetric) --------------------------------------
#
# Owner ruling 2026-12-27 (Amperstrand/ops state/decisions.tsv): an automated
# harness may post ONLY a positive result with positive evidence; a FAIL is
# never posted automatically. Before it, this tool computed a FAIL from the
# results and posted the comment and a `failure` commit status like a PASS —
# good luck, not a safeguard, kept five harness FAILs off this repository.

posting_enabled() {
    # The kill switch. Its path is said wherever it refuses.
    [ -e "$POSTING_SWITCH" ]
}

publish_complete() {
    # Status 0 when everything the run tried to publish was published with
    # its sha256 and URL recorded: publish_run's own count, and no row
    # marked `-` (a file no server took).
    local ok total
    [ -s "$RUN_DIR/published.tsv" ] || return 1
    # a row whose sha256 or URL is "-": a file no server took (the old test
    # for it, grep -E $'\t-$\t', never matched: a "$" mid-pattern is an anchor)
    awk -F'\t' '$4 == "-" || $5 == "-"' "$RUN_DIR/published.tsv" | grep -q . && return 1
    [ -r "$RUN_DIR/publish.state" ] || return 1
    read -r _ ok _ total < "$RUN_DIR/publish.state" || return 1
    [ "${ok:-}" = "${total:-}" ] && [ -n "$ok" ] && [ "$ok" != 0 ]
}

jobs_all_reported() {
    # Positive evidence that the results list is WHOLE: every job the VM was
    # started with has a result, and the script reached its own last line
    # (guest_script ends with "CI_MANUAL: done jobs=N"). A run cut short — a
    # script that stopped after some jobs, a line lost on the console —
    # reads as "the rest passed" unless the list is held against what was
    # started: a verdict from an incomplete run is the incident of
    # 2026-12-27. Sets JOB_WHY when it is not whole; status 0 when it is.
    local want got last
    JOB_WHY=
    want=$(grep -c '^run_job ' "$RUN_DIR/vm-jobs.sh" 2>/dev/null || true); want=${want:-0}
    [ "$want" -gt 0 ] || { JOB_WHY="no job list to hold the results against ($RUN_DIR/vm-jobs.sh)"; return 1; }
    got=$(wc -l < "$RESULTS" 2>/dev/null || echo 0)
    [ "$got" = "$want" ] || { JOB_WHY="only $got of $want job(s) have a result"; return 1; }
    last=$(tr -d '\r' < "$RUN_DIR/console.log" 2>/dev/null | grep -aoE 'CI_MANUAL: done jobs=[0-9]+' | tail -n 1)
    [ "$last" = "CI_MANUAL: done jobs=$want" ] || { JOB_WHY="the VM's script did not reach its last line (want 'done jobs=$want' on the console, found '${last:-nothing}')"; return 1; }
    return 0
}

run_verdict() {
    # $1 = the run's own exit, if it had one (run_one's; empty for a run read
    # back from its directory). Sets VERDICT and HELD_WHY. `pass` only on
    # positive evidence — every job exited 0, the VM exited 0, every job
    # started has a result and the script reached its last line
    # (jobs_all_reported), and everything was published with its sha256
    # recorded; anything else is held, and HELD_WHY says everything that was
    # missing, joined by "; ".
    VERDICT=held HELD_WHY=
    _held_why() { HELD_WHY=${HELD_WHY:+$HELD_WHY; }$1; }
    [ -z "${1:-}" ] || [ "$1" = 0 ] || _held_why "the run did not finish (exit $1)"
    [ -s "$RESULTS" ] || _held_why "no job result"
    [ "$FAIL_N" = 0 ] || _held_why "$FAIL_N of $(wc -l < "$RESULTS" 2>/dev/null || echo '?') job(s) failed"
    [ "$VM_RC" = 0 ] || _held_why "the job VM exited $VM_RC"
    jobs_all_reported || _held_why "$JOB_WHY"
    publish_complete || _held_why "not everything was published with its sha256 recorded"
    [ -n "$HELD_WHY" ] || VERDICT=pass
}

hold_run() {
    # $1 = the pull request for HELD.tsv when the run's record has none.
    # Records a held run and posts NOTHING: the comment as it would have been
    # is kept as HELD.md beside the run (for review; where there is nothing
    # to render, the reason), and $HELD_TSV gets one line. The last column,
    # `posted`, stays `-` until post-held puts a timestamp there.
    local why=$HELD_WHY
    if [ -s "$RESULTS" ] && [ -r "$RUN_DIR/out/.ci-out/ci-manual/results.tsv" ] && comment_text >/dev/null 2>&1 && [ -s "$RUN_DIR/comment.md" ]; then
        mv -f "$RUN_DIR/comment.md" "$RUN_DIR/HELD.md"
    else
        rm -f "$RUN_DIR/comment.md"
        printf '## ci-manual on the HP: HELD\n\n- repository: %s\n- commit: %s\n- pull request: %s\n- why held: %s\n- run kept on the HP: `%s`\n' \
            "${REPO:-?}" "${PR_SHA:-?}" "${1:-${PR:-—}}" "$why" "$RUN_DIR" > "$RUN_DIR/HELD.md"
    fi
    printf 'HELD\t%s\n' "$why" > "$RUN_DIR/held.state"
    printf '%s\t%s\t%s\t%s\t%s\t%s\t-\n' "$(date -u +%FT%TZ)" "${REPO:-?}" "${1:-${PR:--}}" "${PR_SHA:-?}" "$why" "$RUN_DIR" >> "$HELD_TSV"
    log "HELD — nothing posted, nothing published for pull request ${1:-${PR:-—}}: $why; $RUN_DIR/HELD.md; the line is in $HELD_TSV"
}

held_mark_posted() {
    # $1 = a run directory: its HELD.tsv line says when it was posted by hand.
    local f=$HELD_TSV.tmp.$$
    awk -F'\t' -v d="$1" -v at="$(date -u +%FT%TZ)" 'BEGIN{OFS="\t"} $6 == d { $7 = at } { print }' "$HELD_TSV" > "$f" && mv -f "$f" "$HELD_TSV"
}

post_run_dir() {
    # `post`: the report of a finished run that PASSED, from what it keeps —
    # for a pass whose report did not go out. A run that did not pass is not
    # posted by this (post-held is the by-hand way, after review).
    load_run_dir
    run_verdict
    [ "$VERDICT" = pass ] || die "that run did not pass ($HELD_WHY) — nothing is posted automatically; review $RUN_DIR/HELD.md and use post-held"
    comment_text </dev/null >/dev/null
    post_report </dev/null
}

run_one() {
    # One run at the resolved sha. Sets RUN_DIR, RESULTS, PASS_N, FAIL_N,
    # VM_RC (the VM's own exit: 125 is a VM that never ran its script).
    local run_id console artifacts profile rc
    need_root
    need_cmds gh git python3 tar gzip split sha256sum flock jq curl "$NAK"
    credential
    [ -n "$REPO" ] || usage_die "--repo OWNER/NAME"
    { [ -n "$PR" ] && [ -z "$REF" ]; } || [ -n "$REF" ] || usage_die "--pr N or --ref REF"
    if [ -n "$PR" ]; then resolve_pr "$PR"; else resolve_ref "$REF"; fi
    if [ ${#JOB_NAME[@]} -eq 0 ] && [ -z "$JOBS_FILE" ]; then jobs_builtin; fi
    run_id=$(date -u +%Y%m%dT%H%M%SZ)
    RUN_DIR=$ROOT/${REPO//\//-}/$PR_SHA/$run_id
    mkdir -p "$RUN_DIR" || die "could not make $RUN_DIR"
    log "run $run_id: $REPO @ ${PR_SHA:0:12} — ${PR_TITLE:0:80}${PR_DRAFT:+ (DRAFT)}; ${#JOB_NAME[@]} job(s); $RUN_DIR"
    ensure_mirror
    checkout_at "$RUN_DIR/src"
    # the kind: given, else what the repository's workflows ask ci-jobvm for, else its code
    [ -n "$KIND" ] || KIND=$(default_kind)
    has_word "$(kind_list)" "$KIND" || die "unknown kind '$KIND' (known: $(kind_list))"
    log "kind $KIND"
    profile=$(image_profile_for "$REPO" "$KIND")
    PROFILE=$profile
    # the run's record: what render needs to speak of this run again
    printf 'repo=%s\nsha=%s\nhead=%s\ndraft=%s\nurl=%s\npr=%s\ntitle=%s\nkind=%s\nprofile=%s\n' "$REPO" "$PR_SHA" "${PR_HEAD:-}" "${PR_DRAFT:-}" "${PR_URL:-}" "${PR:-}" "$PR_TITLE" "$KIND" "$(basename "$profile")" > "$RUN_DIR/run.conf"
    log "image: $(basename "$profile") (the $( [ "$(man_get "$STORE/golden-$(basename "$profile" .sh).manifest" project_repo)" = "$REPO" ] && printf "repository's own layer" || printf "kind's own image"))"
    artifacts=$RUN_DIR/artifacts.tgz
    console=$RUN_DIR/console.log
    {
        guest_script
        guest_script_lines
        printf 'echo "CI_MANUAL: done jobs=%s"\n' "${#JOB_NAME[@]}"
    } > "$RUN_DIR/vm-jobs.sh"
    # The VM sees the checkout and nothing of the host's: the script travels
    # IN the checkout — an untracked file, which local mode copies — and is
    # removed from it afterwards, so the run's tree is the commit's.
    cp "$RUN_DIR/vm-jobs.sh" "$RUN_DIR/src/.ci-manual-jobs.sh"
    # The VM: the kind's image, the layer on the scratch, the artifacts over
    # the second serial port, a hard limit on its life.
    rc=0
    bash "$CI_JOBVM" shell --profile "$profile" --dir "$RUN_DIR/src" \
        --scratch-dir "$SCRATCH_DIR" --scratch-gb "$SCRATCH_GB" --disk-gb "$DISK_GB" \
        --artifacts "$artifacts" --max-lifetime "$TIME_LIMIT" \
        -- bash .ci-manual-jobs.sh > "$console" 2>&1 || rc=$?
    rm -f "$RUN_DIR/src/.ci-manual-jobs.sh"
    sed -i 's/\x1b\[[0-9;]*m//g' "$console"
    # the results, from the console: one line per job
    RESULTS=$RUN_DIR/results.tsv
    : > "$RESULTS"
    python3 - "$console" "$RESULTS" <<'PY'
import re, sys
text = open(sys.argv[1], errors="replace").read()
seen = {}
for m in re.finditer(r"CI_MANUAL: job (.+?) rc=(\d+) seconds=(\d+)", text):
    seen[m.group(1)] = (int(m.group(2)), int(m.group(3)))
with open(sys.argv[2], "w") as f:
    for name, (rc, s) in seen.items():
        f.write(f"{name}\t{rc}\t{s}\n")
PY
    PASS_N=$(awk -F'\t' '$2 == 0' "$RESULTS" | wc -l)
    FAIL_N=$(awk -F'\t' '$2 != 0' "$RESULTS" | wc -l)
    VM_RC=$rc
    # a VM that reported no job at all never ran the script (its own exit says why): a failure
    if [ ! -s "$RESULTS" ]; then VM_RC=125; FAIL_N=1; printf 'VM (no job ran)\t%s\t0\n' "${rc:-125}" > "$RESULTS"; fi
    # artifacts: bytes over the serial port, checked as a tar before anything is extracted
    out=$RUN_DIR/out
    mkdir -p "$out"
    if [ -s "$artifacts" ]; then
        if artifact_archive_ok "$artifacts" "$RUN_DIR"; then
            tar -xzf "$artifacts" -C "$out" || log "note: the artifact archive could not be extracted: $(head -1 "$RUN_DIR/artifacts.err")"
        else
            log "note: what the VM handed out is not a tar of plain files under .ci-out/ ($(cat "$RUN_DIR/artifacts.why" 2>/dev/null)) — not extracted"
        fi
    fi
    log "jobs: $PASS_N passed, $FAIL_N failed (vm exit $rc); logs in $out/.ci-out/ci-manual/logs/; artifacts: $(cd "$out" 2>/dev/null && find .ci-out -type f ! -path '.ci-out/ci-manual/*' | wc -l) file(s)"
    return 0
}

artifact_archive_ok() {
    # $1 = the archive the VM handed out, $2 = the run directory (the listing
    # and the refusal are kept there). Status 0 when it may be extracted —
    # as root, on the host: it reads as a tar, every entry lies under
    # .ci-out/, no path is absolute or climbs with "..", and every entry is
    # a regular file or a directory. A symlink or a hardlink member is a way
    # out of the extraction root; a device or a fifo is none of a build's.
    # The archive is written by code from a pull request — on a public
    # repository, a stranger's.
    local arc=$1 rdir=$2 why
    if ! tar -tzf "$arc" > "$rdir/artifacts.list" 2>"$rdir/artifacts.err"; then
        printf '%s\n' 'not a gzip'"'"'d tar' > "$rdir/artifacts.why"; return 1
    fi
    # the types are read into a file and grepped there — never piped into
    # grep -q: it leaves on the first bad entry, tar dies of SIGPIPE, and
    # under pipefail that reads as "no bad entry" (the archive passed,
    # intermittently: AGENTS.md #45's class)
    tar -tvzf "$arc" > "$rdir/artifacts.types" 2>>"$rdir/artifacts.err" || true
    if grep -qE '(^/|(^|/)\.\.(/|$))' "$rdir/artifacts.list"; then why='an absolute path, or one that climbs with ..'
    elif grep -qvE '^\.ci-out/' "$rdir/artifacts.list"; then why='an entry outside .ci-out/'
    elif [ ! -s "$rdir/artifacts.types" ] && [ -s "$rdir/artifacts.list" ]; then why='a tar whose entries cannot be read a second time'
    elif grep -qvE '^[-d]' "$rdir/artifacts.types"; then why='an entry that is not a plain file or a directory: a link, a device or a fifo'
    else return 0
    fi
    printf '%s\n' "$why" > "$rdir/artifacts.why"
    return 1
}

default_kind() {
    # The kind a repository's jobs ask for, by its own workflows' runs-on
    # lines; else by its code: go.mod → go, Cargo.toml → rust, else python.
    local k
    k=$(grep -rhoE 'ci-jobvm,[ ]*[a-z0-9-]+' "$RUN_DIR/src/.github/workflows" 2>/dev/null | sed -E 's/ci-jobvm,[ ]*//' | sort -u | head -1)
    [ -n "$k" ] && { printf '%s\n' "$k"; return 0; }
    if [ -e "$RUN_DIR/src/src/go.mod" ] || [ -e "$RUN_DIR/src/go.mod" ]; then printf 'go\n'
    elif ls "$RUN_DIR"/src/Cargo.toml >/dev/null 2>&1; then printf 'rust\n'
    else printf 'python\n'; fi
}

# --- Blossom ------------------------------------------------------------------------

publish_file() {
    # $1 = a file. Prints "url<TAB>sha256" per server that took it — DATA
    # ONLY: this function's output is captured by its caller, so a server
    # that did not take the file, or that names another sha256, is said on
    # standard error, never here (a log line is never data: one captured as
    # the URL was 2026-12-27's reading of a two-server list). The
    # minimum-success rule is the caller's. The sha256 recorded is the
    # file's own, held against what the server names before it is printed.
    # The key is read here, passed in the environment of one sh, and never
    # printed; stdin is /dev/null (nak refuses to take a file with piped
    # stdin).
    local f=$1 server k out n=0 got want
    [ -r "$KEY_FILE" ] || die "no Blossom key at $KEY_FILE"
    k=$(tr -d '[:space:]' < "$KEY_FILE")
    case "$k" in nsec*) k=$(nak_nostr_hex "$k") ;; esac
    want=$(sha256sum "$f" | cut -d' ' -f1)
    while IFS= read -r server || [ -n "$server" ]; do
        [ -n "$server" ] || continue
        # $0 is the binary: nothing of the key is an argument of the shell
        out=$(env K="$k" PATH="$(dirname "$NAK"):/usr/bin:/bin" sh -c '"$0" blossom upload --server "$1" --sec "$K" "$2" </dev/null' "$NAK" "$server" "$f" 2>>"$RUN_DIR/publish.err" | tail -n 1) || true
        got=$(printf '%s' "$out" | python3 -c 'import json,sys; j=json.loads(sys.stdin.read()); print(j["sha256"]) if j.get("url") and j.get("sha256") else sys.exit(1)' 2>/dev/null) || got=
        if [ -z "$got" ]; then
            log "note: $server did not take $(basename "$f"): $(printf '%s' "$out" | cut -c1-120)" >&2
        elif [ "$got" != "$want" ]; then
            log "note: $server took $(basename "$f") but names sha256 $got, not the file's $want — not counted" >&2
        else
            printf '%s\t%s\n' "$(printf '%s' "$out" | python3 -c 'import json,sys; print(json.load(sys.stdin)["url"])')" "$got"
            n=$((n + 1))
        fi
    done < "$SERVERS_FILE"
    [ "$n" -ge 1 ]
}
published_jobs_script() {
    # $1 = a run directory. The job script as it ran, with the two addresses
    # the isolation probe needs in the VM withheld — the host's own LAN
    # address and its default gateway (guest_script writes them first). They
    # are the machine's, not the public's: the logs archive goes to Blossom
    # and its URL to a pull request. The run directory keeps the script as
    # it ran; only the archive carries this copy.
    sed -E 's/^(CI_MANUAL_HOST_IP|CI_MANUAL_LAN_IP)=.*/\1=<withheld: the host'"'"'s own address>/' "$1/vm-jobs.sh" 2>/dev/null
}
first_upload() {
    # $1 = a file. The first "url<TAB>sha256" publish_file prints, or
    # nothing (status 1). The WHOLE output is read first: piped to
    # `head -n 1`, a second line met a closed pipe — SIGPIPE, and under
    # pipefail a file that two servers had taken was marked FAILED.
    local out
    out=$(publish_file "$1") || return 1
    [ -n "$out" ] || return 1
    printf '%s\n' "${out%%$'\n'*}"
}

nak_nostr_hex() { python3 - "$1" <<'PY'
import sys
s = sys.argv[1]
try:
    import base64
    alphabet = 'qpzry9x8gf2tvdw0s3jn54khce6mua7l'
    def bech32_polymod(values):
        GEN = [0x3b6a57b2, 0x26508e6d, 0x1ea119fa, 0x3d4233dd, 0x2a1462b3]
        chk = 1
        for v in values:
            b = chk >> 25
            chk = (chk & 0x1ffffff) << 5 ^ v
            for i in range(5):
                chk ^= GEN[i] if ((b >> i) & 1) else 0
        return chk
    def bech32_hrp_expand(hrp): return [ord(x) >> 5 for x in hrp] + [0] + [ord(x) & 31 for x in hrp]
    def bech32_decode(addr):
        if addr != addr.lower() and addr != addr.upper(): return None
        addr = addr.lower() if addr == addr.lower() else addr
        pos = addr.rfind('1'); hrp = addr[:pos]
        data = [alphabet.find(x) for x in addr[pos+1:]]
        if bech32_polymod(bech32_hrp_expand(hrp) + data) != 1: return None
        return hrp, data[:-6]
    def convertbits(data, frombits, tobits, pad=True):
        acc = 0; bits = 0; ret = []
        maxv = (1 << tobits) - 1
        for value in data:
            acc = (acc << frombits) | value; bits += frombits
            while bits >= tobits:
                bits -= tobits; ret.append((acc >> bits) & maxv)
        if pad and bits: ret.append((acc << (tobits - bits)) & maxv)
        return ret
    hrp, data = bech32_decode(s)
    print(bytes(convertbits(data, 5, 8, False)).hex())
except Exception:
    print(s)
PY
}

publish_run() {
    # Publishes every artifact (parts of at most PART_MB) and one archive of
    # the logs; records url and sha256 per part in $RUN_DIR/published.tsv.
    # A local run whose upload did not succeed is kept and marked (publish.state).
    local f mb name total=0 ok=0 line
    : > "$RUN_DIR/published.tsv"; : > "$RUN_DIR/publish.err"
    # the order of the table: the targets in the repository's order, then the binaries
    sort_parts() { awk -F'\t' '{ k = ($1 ~ /^tg\//) ? $1 : "zz/" $1; sub(/^tg\//, "", k); split(k, p, "/"); order["arm64"]=1; order["armv7"]=2; order["mipsle-softfloat"]=3; order["mips-softfloat"]=4; order["amd64"]=5; bo["tollgate-wrt"]=1; bo["tollgate"]=2; bo["SHA256SUMS"]=3; printf "%d\t%d\t%s\n", order[p[1]], bo[p[2]], $0 }' | sort -n -k1,1 -k2,2 | cut -f3-; }
    if [ ! -r "$SERVERS_FILE" ] || [ ! -s "$SERVERS_FILE" ]; then log "no Blossom server list at $SERVERS_FILE — nothing published; kept on the scratch"; printf 'unpublished: no server list\n' > "$RUN_DIR/publish.state"; return 0; fi
    mkdir -p "$RUN_DIR/parts"
    while IFS= read -r f || [ -n "$f" ]; do
        f=$RUN_DIR/out/$f
        name=$(basename "$f"); mb=$(( ( $(stat -c %s "$f") + 1048575 ) / 1048576 ))
        if [ "$mb" -le "$PART_MB" ]; then
            if line=$(first_upload "$f") && [ -n "$line" ]; then
                printf '%s\t%s\t%s\t%s\t%s\n' "${f#"$RUN_DIR/out/.ci-out/"}" "$name" "$(stat -c %s "$f")" "${line#*$'\t'}" "${line%%$'\t'*}" >> "$RUN_DIR/published.tsv"; ok=$((ok + 1))
            else
                printf '%s\t%s\t%s\t-\t-\n' "${f#"$RUN_DIR/out/.ci-out/"}" "$name" "$(stat -c %s "$f")" >> "$RUN_DIR/published.tsv"; log "FAILED to publish $name — kept on the scratch, marked"
            fi
            total=$((total + 1))
        else
            # too big for one upload: parts of PART_MB, each its own sha256 and URL
            rm -f "$RUN_DIR/parts/$name.part"*; split -b "${PART_MB}M" -d "$f" "$RUN_DIR/parts/$name.part"
            for part in "$RUN_DIR/parts/$name.part"*; do
                total=$((total + 1))
                if line=$(first_upload "$part") && [ -n "$line" ]; then
                    printf '%s\t%s\t%s\t%s\t%s\n' "${f#"$RUN_DIR/out/.ci-out/"}" "$(basename "$part")" "$(stat -c %s "$part")" "${line#*$'\t'}" "${line%%$'\t'*}" >> "$RUN_DIR/published.tsv"; ok=$((ok + 1))
                else
                    printf '%s\t%s\t%s\t-\t-\n' "${f#"$RUN_DIR/out/.ci-out/"}" "$(basename "$part")" "$(stat -c %s "$part")" >> "$RUN_DIR/published.tsv"; log "FAILED to publish $(basename "$part") of $name — kept on the scratch, marked"
                fi
            done
        fi
    # relative to out/: an absolute pattern would match the root (/scratch/ci-manual) itself
    done < <(cd "$RUN_DIR/out" 2>/dev/null && find .ci-out -type f ! -path '.ci-out/ci-manual/*' | sort)
    # the logs: one archive — the job logs, the results, the console, and
    # the job script with its two probe addresses withheld
    # (published_jobs_script): the host's own LAN address and its gateway
    # go into the VM for the isolation probe, and are not the public's
    published_jobs_script "$RUN_DIR" > "$RUN_DIR/vm-jobs.published.sh" 2>/dev/null || true
    # shellcheck disable=SC2046
    tar -czf "$RUN_DIR/logs.tgz" -C "$RUN_DIR" results.tsv vm-jobs.published.sh console.log $(cd "$RUN_DIR" 2>/dev/null && ls -d out/.ci-out/ci-manual/logs 2>/dev/null) 2>/dev/null || true
    total=$((total + 1))
    if line=$(first_upload "$RUN_DIR/logs.tgz") && [ -n "$line" ]; then
        printf 'ci-manual/logs.tgz\t%s\t%s\t%s\t%s\n' "$(basename "$RUN_DIR/logs.tgz")" "$(stat -c %s "$RUN_DIR/logs.tgz")" "${line#*$'\t'}" "${line%%$'\t'*}" >> "$RUN_DIR/published.tsv"; ok=$((ok + 1))
        LOG_URL=${line%%$'\t'*}
    else
        printf 'ci-manual/logs.tgz\t%s\t%s\t-\t-\n' "logs.tgz" "$(stat -c %s "$RUN_DIR/logs.tgz")" >> "$RUN_DIR/published.tsv"; log "FAILED to publish the logs archive — kept on the scratch, marked"
    fi
    sort_parts < "$RUN_DIR/published.tsv" > "$RUN_DIR/published.sorted" && mv -f "$RUN_DIR/published.sorted" "$RUN_DIR/published.tsv"
    printf 'published %s of %s\n' "$ok" "$total" > "$RUN_DIR/publish.state"
    log "published $ok of $total file(s) to Blossom — $RUN_DIR/published.tsv"
    [ "$ok" = "$total" ] || return 1
}

# --- the report -----------------------------------------------------------------------

device_of() {
    # The target device(s) an artifact's key serves — by evidence from the
    # bench registry (conwrt-bench/registry/devices/*.yaml) and the
    # repository's own matrix.
    case "$1" in
        arm64) printf 'mt3000 (GL.iNet Flint 2: filogic, aarch64), ex5700 (ZyXEL EX5700-Telenor: MT7986A, aarch64_cortex-a53)' ;;
        armv7) printf 'ws3915i (Extreme WS-AP3915i: IPQ4019, arm_cortex-a7_neon-vfpv4)' ;;
        mipsle-softfloat) printf 'x1860 (D-Link COVR-X1860 A1: MT7621A, mipsel), nr7101 (Zyxel NR7101: MT7621, ramips/mt7621)' ;;
        mips-softfloat) printf 'mips (big-endian: no device on the bench; the repository builds it)' ;;
        amd64) printf 'amd64 (the repository builds it)' ;;
        *) printf '%s' "${1%%/*}" ;;
    esac
}

md_escape() {
    # $1 = text. Every markdown-active character escaped with a backslash, so
    # it renders as itself and acts as nothing: no mention, no link, no
    # emphasis, no table break. For what the comment did not write — on a
    # public repository the pull request's title is a stranger's text, and
    # the artifact names are the pull request's own files — posted under
    # OUR account.
    printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/[][`*_@<>~|]/\\&/g'
}
comment_text() {
    # The fixed template, filled from the run: printed with --dry-run, posted
    # otherwise. Factual; no prose of its own. What it did not write, it
    # quotes (md_escape).
    local state
    state=PASS; [ "$FAIL_N" = 0 ] && [ "$VM_RC" = 0 ] || state=FAIL
    {
        printf '## ci-manual on the HP: %s%s\n' "$state" "${PR_DRAFT:+ — draft pull request}"
        printf -- '- commit: [`%s`](%s) (`%s`) — %s\n' "$PR_SHA" "https://github.com/$REPO/commit/$PR_SHA" "${PR_HEAD:-?}" "$(md_escape "${PR_TITLE:-}")"
        printf -- '- pull request: #%s — %s\n' "${PR:-—}" "${PR_URL:-https://github.com/$REPO}"
        printf -- '- built and tested on the HP TG01 (`%s` image, one throwaway job VM per run) **outside GitHub Actions** — %s, %s job(s)\n' "$(basename "$PROFILE" .sh)" "$(date -u +%FT%TZ)" "$(wc -l < "$RESULTS")"
        printf '| job | result | seconds |\n|---|---|---|\n'
        sort -t$'\t' -k4,4 "$RUN_DIR/out/.ci-out/ci-manual/results.tsv" 2>/dev/null | while IFS=$'\t' read -r name rc s _log || [ -n "$name" ]; do
            printf '| %s | %s | %s |\n' "$(md_escape "$name")" "$( [ "$rc" = 0 ] && printf 'pass' || printf '**fail**' )" "$s"
        done
        if [ -s "$RUN_DIR/out/.ci-out/ci-manual/results.tsv" ] && awk -F'\t' '$2 != 0' "$RUN_DIR/out/.ci-out/ci-manual/results.tsv" | grep -q .; then
            printf '\nFailed step — last lines:\n'
            while IFS=$'\t' read -r j_name j_rc _j_s j_log || [ -n "$j_name" ]; do
                [ "$j_rc" = 0 ] || { printf '\n**%s** (exit %s):\n```\n%s\n```\n' "$j_name" "$j_rc" "$(tail -n 15 "$RUN_DIR/out/.ci-out/ci-manual/logs/$j_log" | sed 's/```/` ` `/g')"; }
            done < "$RUN_DIR/out/.ci-out/ci-manual/results.tsv"
        fi
        if [ -s "$RUN_DIR/published.tsv" ]; then
            printf '\nArtifacts (Blossom, sha256 is the URL and the checksum):\n'
            printf '| artifact | target device / architecture | size | sha256 | URL |\n|---|---|---|---|---|\n'
            while IFS=$'\t' read -r c_path c_name c_size c_sha c_url || [ -n "$c_path" ]; do
                case "$c_path" in ci-manual/*) continue ;; esac
                key=$(printf '%s' "$c_path" | sed -nE 's#^tg/([^/]+)/.*#\1#p'); [ -n "$key" ] || key='—'
                printf '| %s | %s | %s | `%s` | %s |\n' "$(md_escape "$c_name")" "$(device_of "$key")" "$c_size" "$c_sha" "${c_url:-—}"
            done < "$RUN_DIR/published.tsv"
            printf '\nFetch and verify (per artifact; parts of a split file are joined with `cat`):\n'
            while IFS=$'\t' read -r c_path c_name c_size c_sha c_url || [ -n "$c_path" ]; do
                case "$c_path" in ci-manual/*) continue ;; esac
                # a fetch line only for a name a shell line can carry: another is listed above, not put in a fence
                case "$c_name" in
                    *[!A-Za-z0-9._+-]*) printf '%s\n' "$(md_escape "$c_name"): not named in a shell line here — its name has a character one cannot carry; fetch it by hand from ${c_url:-the run directory}" ;;
                    *) printf '```sh\ncurl -fsSL -o %s %s && echo "%s  %s" | sha256sum -c -\n```\n' "$c_name" "${c_url:-<not published>}" "$c_sha" "$c_name" ;;
                esac
            done < "$RUN_DIR/published.tsv"
            awk -F'\t' '$4 == "-" || $5 == "-"' "$RUN_DIR/published.tsv" | grep -q . && printf '\nNot published (kept on the HP scratch): %s\n' "$(awk -F'\t' '$4 == "-"{print $2}' "$RUN_DIR/published.tsv" | tr '\n' ' ')"
        fi
        [ -n "${LOG_URL:-}" ] && printf -- '- logs: %s\n' "$LOG_URL"
        not_run_note | sed 's/^/- /'
        printf -- '- run kept on the HP: `%s`\n' "$RUN_DIR"
    } > "$RUN_DIR/comment.md"
    cat "$RUN_DIR/comment.md"
}

post_report() {
    # The commit status on the head sha, then ONE comment on the pull request.
    # The ONE place anything is posted, and it refuses outright without the
    # kill switch — whatever called it, with whatever verdict (status 2).
    # Its status says what went out: 0 both, 1 one or neither, 2 nothing —
    # refused. It returned 0 with the comment not sent (the `|| log` took
    # the failure), so post-held marked a run posted in HELD.tsv that was
    # not (2026-12-27).
    local state desc rc=0 url
    posting_enabled || { log "REFUSED: posting is disabled — $POSTING_SWITCH does not exist; nothing was posted"; return 2; }
    state=success; { [ "$FAIL_N" = 0 ] && [ "$VM_RC" = 0 ]; } || state=failure
    desc="$(wc -l < "$RESULTS") jobs: $PASS_N pass, $FAIL_N fail — ci-manual on the HP (${KIND})"
    if gh_ api -X POST "repos/$REPO/statuses/$PR_SHA" -f state="$state" -f context="$CONTEXT_PREFIX/$REPO" -f description="$desc" -f target_url="${LOG_URL:-file://$RUN_DIR}" >/dev/null; then
        log "commit status on ${PR_SHA:0:12}: $state ($CONTEXT_PREFIX/$REPO)"
    else
        log "note: the commit status on ${PR_SHA:0:12} did not go out"; rc=1
    fi
    if [ -n "$PR" ]; then
        if url=$(gh_ api -X POST "repos/$REPO/issues/$PR/comments" -F body=@"$RUN_DIR/comment.md" --jq .html_url); then
            printf '%s\n' "$url" > "$RUN_DIR/comment.posted"; log "comment on #$PR: $url"
        else
            log "note: the comment on #$PR did not go out"; rc=1
        fi
    fi
    return "$rc"
}

# --- the queue -----------------------------------------------------------------------

queue_file() { printf '%s/%s/queue.tsv' "$ROOT" "${REPO//\//-}"; }

queue_on_exit() {
    # The queue's exit path. A run the tool itself could not finish — it
    # died on that pull request: one that will not resolve, a sha that will
    # not fetch — is recorded HELD with its reason, in HELD.tsv and in the
    # queue, exactly as a run that failed is: it waits for review and the
    # queue does not run it again. Before, the queue's own exit left the row
    # "running", so the next call — and every one after it — took the same
    # pull request and died on it, and the older ones were never reached. A
    # queue that is STOPPED (a signal) leaves the row running: the next call
    # takes that pull request again, as before. $1 = the exit status when
    # the EXIT trap does not supply it (the self-test).
    local rc=${1:-$?} qn qsha qdraft
    trap - EXIT
    [ -n "${Q_INFLIGHT:-}" ] || return 0
    IFS=$'\t' read -r qn qsha qdraft <<< "$Q_INFLIGHT"
    if [ -n "${Q_SIGNALED:-}" ]; then
        log "queue: stopped with PR #$qn in flight — its row stays running; the next call takes it again"
        return 0
    fi
    # a run that died before it had a directory gets one to be reviewed in
    [ -n "${RUN_DIR:-}" ] && [ -d "$RUN_DIR" ] || { RUN_DIR=$ROOT/${REPO//\//-}/held/$(date -u +%Y%m%dT%H%M%SZ)-pr$qn; mkdir -p "$RUN_DIR"; }
    [ -n "${RESULTS:-}" ] && [ "$RESULTS" != /dev/null ] || RESULTS=$RUN_DIR/results.tsv
    [ -e "$RESULTS" ] || : > "$RESULTS"
    VERDICT=held; HELD_WHY="the run did not finish: ${DIE_WHY:-the queue exited with status $rc on it}"
    hold_run "$qn"
    printf '%s\t%s\t%s\theld\theld\t%s\n' "$qn" "$qsha" "$qdraft" "$RUN_DIR" >> "$(queue_file)"
    log "queue: PR #$qn held — $RUN_DIR (the queue will not run it again; it waits in $HELD_TSV)"
    return 0
}

queue_run() {
    # Every open pull request, newest first, one after the other; the state
    # after each in queue.tsv, under a lock so two queues never overlap.
    local q lock; q=$(queue_file); lock=$ROOT/${REPO//\//-}/queue.lock
    mkdir -p "$ROOT/${REPO//\//-}"
    credential
    KIND_QUEUE=${KIND:-}
    exec 9>"$lock"; flock -n 9 || die "another queue is running for $REPO"
    gh_ pr list --repo "$REPO" --state open --limit 200 --json number,title,headRefOid,isDraft,updatedAt \
        --jq 'sort_by(.updatedAt) | reverse | .[] | [.number, .headRefOid, (.isDraft|tostring), .updatedAt, .title] | @tsv' > "$ROOT/${REPO//\//-}/prs.tsv"
    [ -s "$ROOT/${REPO//\//-}/prs.tsv" ] || { log "no open pull request in $REPO"; return 0; }
    [ -e "$q" ] || printf 'number\tsha\tdraft\tstate\tresult\trun\n' > "$q"
    local qn qsha qdraft qtitle state rcode
    # the pull request whose run is in flight, and whether the queue is being
    # stopped: for the exit path (queue_on_exit)
    Q_INFLIGHT='' Q_SIGNALED='' DIE_WHY=''
    trap queue_on_exit EXIT
    trap 'Q_SIGNALED=1; exit 130' INT
    trap 'Q_SIGNALED=1; exit 143' TERM
    while IFS=$'\036' read -r qn qsha qdraft _updated qtitle || [ -n "$qn" ]; do
        # a done row of that pull request decides, whatever running rows came
        # after it (a running row with no live queue is a stale one: a queue
        # that was stopped); a row the first version wrote with an empty sha
        # counts too. A held row counts the same: it waits in HELD.tsv for
        # review and is never run again by the queue, nor posted.
        state=$(awk -F'\t' -v n="$qn" -v s="$qsha" '$1 == n && ($2 == s || $2 == "") && ($4 == "done" || $4 == "held") { d = 1 } END { print d ? "done" : "" }' "$q")
        case "$state" in done) continue ;; esac
        log "queue: PR #$qn ${qsha:0:7} — $qtitle"
        printf '%s\t%s\t%s\trunning\t-\t-\n' "$qn" "$qsha" "$qdraft" >> "$q"
        Q_INFLIGHT=$qn$'\t'$qsha$'\t'$qdraft
        rcode=0
        PR=$qn; REF=''; KIND=${KIND_QUEUE:-}
        # stdin is the queue's own list (a process substitution, below):
        # nothing inside a run, a publish or a post may read it
        run_one </dev/null || rcode=$?
        # Asymmetric (owner ruling 2026-12-27): the verdict comes before
        # anything leaves the machine. A run that did not pass is held here —
        # not published, not posted. A pass is published, and the publish
        # decides the rest of the verdict (every sha256 recorded).
        run_verdict "$rcode"
        if ! posting_enabled; then
            VERDICT=held; HELD_WHY="posting is disabled ($POSTING_SWITCH does not exist); the run was neither published nor posted"
        fi
        if [ "$VERDICT" = pass ]; then
            publish_run </dev/null || true
            run_verdict "$rcode"
        fi
        if [ "$VERDICT" = pass ]; then
            if [ -n "$DRY_RUN" ]; then log "dry run: the comment as it would be posted:"; comment_text </dev/null >/dev/null; cat "$RUN_DIR/comment.md"
            else comment_text </dev/null >/dev/null; post_report </dev/null || log "note: the report did not go out for #$qn (post or post-missing, by hand)"; fi
            printf '%s\t%s\t%s\tdone\tpass\t%s\n' "$qn" "$qsha" "$qdraft" "$RUN_DIR" >> "$q"
            log "queue: PR #$qn pass — $RUN_DIR"
        else
            hold_run "$qn" </dev/null
            printf '%s\t%s\t%s\theld\theld\t%s\n' "$qn" "$qsha" "$qdraft" "$RUN_DIR" >> "$q"
            log "queue: PR #$qn held — $RUN_DIR"
        fi
        Q_INFLIGHT=''   # its row is written: nothing of it is in flight any more
    done < <(tsv_lines "$ROOT/${REPO//\//-}/prs.tsv")
    flock -u 9
    trap - EXIT INT TERM
    queue_status
}

queue_status() {
    local q; q=$(queue_file)
    [ -e "$q" ] || { log "no queue for $REPO"; return 0; }
    awk -F'\t' 'NR == 1 || ($4 != "done" && $4 != "held") || NR <= 12 {print}' "$q" | column -t -s$'\t' 2>/dev/null || cat "$q"
    log "$(awk -F'\t' '$4 == "done"' "$q" | wc -l) done, $(awk -F'\t' '$4 == "running"' "$q" | wc -l) running, $(awk -F'\t' '$4 == "pending"' "$q" | wc -l) pending, $(awk -F'\t' '$4 == "held"' "$q" | wc -l) held — $q"
    # held runs of this repository, by HELD.tsv: every one not yet posted by hand
    if [ -r "$HELD_TSV" ] && awk -F'\t' '$2 == r && $7 == "-"' r="$REPO" "$HELD_TSV" | grep -q .; then
        log "held, not yet posted (review HELD.md in the run directory; post-held --run DIR):"
        awk -F'\t' '$2 == r && $7 == "-" { print "  " $1 "  #" $3 " " substr($4, 1, 7) "  " $5 "  " $6 }' r="$REPO" "$HELD_TSV"
    fi
}

oldest_run_dir() {
    # The oldest run directory under $ROOT — a run directory is
    # <owner>-<name>/<sha>/<timestamp>/ under a repository's directory, and
    # never anything under a mirror (<owner>-<name>.git/). The glob this
    # replaces, $ROOT/*/*/*/, reached into the mirrors: with a mirror older
    # than every run, prune's scratch-full loop took `rm -rf` to its
    # objects/pack (verified on a fixture) — the mirror's packs, gone.
    local repo_dir d best='' bt=0 t
    for repo_dir in "$ROOT"/*/; do
        [ -d "$repo_dir" ] || continue
        case "$(basename "$repo_dir")" in *.git) continue ;; esac
        repo_dir=${repo_dir%/}
        for d in "$repo_dir"/*/*/; do
            [ -d "$d" ] || continue
            t=$(stat -c %Y "$d" 2>/dev/null) || continue
            if [ -z "$best" ] || [ "$t" -lt "$bt" ]; then best=$d bt=$t; fi
        done
    done
    [ -n "$best" ] && printf '%s\n' "$best"
    return 0
}

prune_runs() {
    # Older than KEEP_DAYS, or beyond the newest KEEP_RUNS per repository; and
    # the oldest first, always, while the scratch is SCRATCH_HIGH_PCT full
    # (oldest_run_dir: run directories only, never a mirror's).
    local repo_dir d now used_pct
    for repo_dir in "$ROOT"/*/; do
        [ -d "$repo_dir" ] || continue
        case "$(basename "$repo_dir")" in *.git) continue ;; esac
        now=$(date +%s)
        for d in "$repo_dir"/*/*/; do
            [ -d "$d" ] || continue
            age=$(( (now - $(stat -c %Y "$d")) / 86400 ))
            if [ "$age" -gt "$KEEP_DAYS" ]; then log "prune: $d (${age} days)"; rm -rf "$d"; fi
        done
        ls -1dt "$repo_dir"/*/*/ 2>/dev/null | tail -n +"$((KEEP_RUNS + 1))" | while read -r d || [ -n "$d" ]; do log "prune: $d (beyond the newest $KEEP_RUNS)"; rm -rf "$d"; done
    done
    used_pct=$(df -P /scratch | awk 'NR==2{gsub(/%/,""); print $5}')
    while [ "${used_pct:-0}" -gt "$SCRATCH_HIGH_PCT" ]; do
        d=$(oldest_run_dir); [ -n "$d" ] || break
        log "prune: $d (the scratch is ${used_pct}% full, over $SCRATCH_HIGH_PCT%)"; rm -rf "$d"
        used_pct=$(df -P /scratch | awk 'NR==2{gsub(/%/,""); print $5}')
    done
    for repo_dir in "$ROOT"/*.git; do [ -d "$repo_dir" ] && git -C "$repo_dir" worktree prune; done
    log "scratch: $(df -h /scratch | awk 'NR==2{print $3 " used of " $2 ", " $5}') — $ROOT holds $(du -sh "$ROOT" 2>/dev/null | cut -f1)"
}

# --- self-test -----------------------------------------------------------------------

cmd_self_test() {
    # No root, no network, no VM.
    local tmp r
    tmp=$(mktemp -d) || die "no temporary directory"
    [ "$(printf 'a\nb\n' | has_word "$(printf 'x\na\n' | tr '\n' ' ')" a; echo $?)" = 0 ] || die "self-test: has_word"
    r=$(printf 'nsec1qqqq' | { read -r x; nak_nostr_hex "$x"; })   # not a valid key: comes back as given
    [ -n "$r" ] || die "self-test: nak_nostr_hex printed nothing"
    r=$(echo "CI_MANUAL: job a rc=0 seconds=3
CI_MANUAL: job b rc=1 seconds=4" | python3 -c 'import re,sys
seen={}
for m in re.finditer(r"CI_MANUAL: job (.+?) rc=(\d+) seconds=(\d+)", sys.stdin.read()): seen[m.group(1)]=(int(m.group(2)),int(m.group(3)))
print(len(seen), seen.get("b")[0])')
    [ "$r" = "2 1" ] || die "self-test: the results parser ($r)"
    [ "$(device_of arm64)" != "" ] || die "self-test: device_of"
    REPO=OpenTollGate/tollgate-module-basic-go; JOB_NAME=(); JOB_CMD=(); jobs_builtin
    [ "${#JOB_NAME[@]}" = 9 ] || die "self-test: the tollgate builtin jobs (${#JOB_NAME[@]}, want 9)"
    # publish_file prints DATA only — a server's refusal or a wrong sha256
    # is said on stderr — the sha256 is the file's own, and the caller reads
    # the whole output (a second line used to meet `head -n 1`'s closed
    # pipe: under pipefail a file two servers had taken was marked FAILED).
    # A stand-in nak, no network; a value that is not a key.
    local save_run=${RUN_DIR:-} save_key=$KEY_FILE save_nak=$NAK save_servers=$SERVERS_FILE pf=$tmp/publish.bin
    mkdir -p "$tmp/nakbin"
    cat > "$tmp/nakbin/nak" <<'N'
#!/bin/sh
# a stand-in for `nak blossom upload --server S --sec K FILE`: no network, no key (skipped, never printed)
srv= f=
while [ $# -gt 0 ]; do
    case "$1" in blossom|upload) shift ;; --server) srv=$2; shift 2 ;; --sec) shift 2 ;; *) f=$1; shift ;; esac
done
case "$srv" in
    https://refuses.invalid) echo 'refused by the stand-in' >&2; exit 1 ;;
    https://lies.invalid) printf '{"sha256":"%s","url":"%s/x"}\n' 0000000000000000000000000000000000000000000000000000000000000000 "$srv" ;;
    *) sleep 0.2; sha=$(sha256sum "$f" | cut -d' ' -f1); printf '{"sha256":"%s","url":"%s/%s"}\n' "$sha" "$srv" "$sha" ;;
esac
N
    chmod +x "$tmp/nakbin/nak"
    printf 'artifact bytes\n' > "$pf"
    RUN_DIR=$tmp/publish.run KEY_FILE=$tmp/publish.key NAK=$tmp/nakbin/nak SERVERS_FILE=$tmp/publish.servers
    mkdir -p "$RUN_DIR"; printf '%s\n' 'not-a-key-stand-in' > "$KEY_FILE"
    want=$(sha256sum "$pf" | cut -d' ' -f1); want_line="https://takes.invalid/$want"$'\t'"$want"
    for servers in 'https://refuses.invalid https://takes.invalid' 'https://lies.invalid https://takes.invalid' 'https://takes.invalid https://takes2.invalid'; do
        printf '%s\n' "$servers" | tr ' ' '\n' > "$SERVERS_FILE"
        rc=0; out=$(first_upload "$pf" 2>"$tmp/publish.err") || rc=$?
        { [ "$rc" = 0 ] && [ "$out" = "$want_line" ]; } || die "self-test: with servers [$servers] the file is not published once with its own sha256 (rc=$rc: $out)"
        case "$servers" in *refuses*) grep -q 'refuses.invalid did not take' "$tmp/publish.err" || die "self-test: a server that refused is not said on stderr" ;; esac
        case "$servers" in *lies*) grep -q 'names sha256' "$tmp/publish.err" || die "self-test: a server naming another sha256 is not said on stderr" ;; esac
    done
    printf '%s\n' https://refuses.invalid > "$SERVERS_FILE"
    out=$(first_upload "$pf" 2>/dev/null) && die "self-test: a file no server took was published"
    [ -z "$out" ] || die "self-test: a refusal came back as data ($out)"
    # a server list whose last line has no newline keeps that server (AGENTS.md #29)
    printf '%s' https://takes.invalid > "$SERVERS_FILE"
    rc=0; out=$(first_upload "$pf" 2>/dev/null) || rc=$?
    { [ "$rc" = 0 ] && [ "$out" = "$want_line" ]; } || die "self-test: a server list without a final newline lost its only server (rc=$rc: $out)"
    RUN_DIR=$save_run KEY_FILE=$save_key NAK=$save_nak SERVERS_FILE=$save_servers
    echo "ci-manual: self-test: publish_file prints data only — a refusal or a wrong sha256 is said on stderr, never read as a URL; the sha256 is the file's own; a file two servers took is published"
    # the logs archive: the job script with the host's own two probe addresses withheld, nothing else changed
    mkdir -p "$tmp/redact"
    printf '%s\n' 'CI_MANUAL_HOST_IP=192.0.2.10' 'CI_MANUAL_LAN_IP=192.0.2.1' 'export CI_MANUAL_SHA SOURCE_DATE_EPOCH' 'run_job a b' > "$tmp/redact/vm-jobs.sh"
    out=$(published_jobs_script "$tmp/redact")
    withheld='<withheld: the host'"'"'s own address>'
    [ "$(printf '%s\n' "$out" | sed -n '1,2p')" = "CI_MANUAL_HOST_IP=$withheld"$'\n'"CI_MANUAL_LAN_IP=$withheld" ] || die "self-test: the probe addresses are not withheld from the published script ($out)"
    printf '%s' "$out" | grep -q '192[.]0[.]2[.]' && die "self-test: a probe address survived in the published script"
    [ "$(printf '%s\n' "$out" | sed -n '3,4p')" = "$(printf '%s\n' 'export CI_MANUAL_SHA SOURCE_DATE_EPOCH' 'run_job a b')" ] || die "self-test: the published script differs beyond the two addresses"
    [ "$(sed -n '1p' "$tmp/redact/vm-jobs.sh")" = 'CI_MANUAL_HOST_IP=192.0.2.10' ] || die "self-test: the run directory's script was changed"
    echo "ci-manual: self-test: the logs archive carries the job script with the host's own two probe addresses withheld, and nothing else changed"
    # The artifact archive is extracted as root on the host: plain files and
    # directories under .ci-out/ only. A link member is a way out of the
    # extraction root; a member that climbs is made by hand (tar refuses to).
    local aa=$tmp/artifacts; rm -rf "$aa"; mkdir -p "$aa/w/.ci-out/dir" "$aa/keep"
    printf 'bin\n' > "$aa/w/.ci-out/bin"; printf 'x\n' > "$aa/w/.ci-out/dir/x"
    ( cd "$aa/w" && tar -czf "$aa/plain.tgz" .ci-out  || die "self-test: could not make the fixture archive {name}.tgz" )
    artifact_archive_ok "$aa/plain.tgz" "$aa/keep" || die "self-test: an archive of plain files and directories under .ci-out/ is refused ($(cat "$aa/keep/artifacts.why"))"
    ln -s /etc/passwd "$aa/w/.ci-out/link"
    ( cd "$aa/w" && tar -czf "$aa/link.tgz" .ci-out  || die "self-test: could not make the fixture archive {name}.tgz" ); rm -f "$aa/w/.ci-out/link"
    artifact_archive_ok "$aa/link.tgz" "$aa/keep" && die "self-test: an archive holding a symlink is accepted"
    grep -q 'not a plain file' "$aa/keep/artifacts.why" || die "self-test: a symlink is refused without saying it ($(cat "$aa/keep/artifacts.why"))"
    ln "$aa/w/.ci-out/bin" "$aa/w/.ci-out/hard"
    ( cd "$aa/w" && tar -czf "$aa/hard.tgz" .ci-out  || die "self-test: could not make the fixture archive {name}.tgz" ); rm -f "$aa/w/.ci-out/hard"
    artifact_archive_ok "$aa/hard.tgz" "$aa/keep" && die "self-test: an archive holding a hardlink is accepted"
    # ... and the types are never read through a pipe. A large archive with its
    # bad entry early: piped into grep -q, grep left first, tar died of
    # SIGPIPE, and pipefail read that as "no bad entry" — intermittently on
    # the small fixtures above (5 of 12 runs, 2026-12-27), every time here.
    mkdir -p "$aa/big/.ci-out"; ln -s /etc/x "$aa/big/.ci-out/000link"
    for i in $(seq 3000); do : > "$aa/big/.ci-out/f$i"; done
    ( cd "$aa/big" && tar -czf "$aa/big.tgz" .ci-out ) || die "self-test: could not make the large fixture archive"
    artifact_archive_ok "$aa/big.tgz" "$aa/keep" && die "self-test: a large archive holding a symlink early is accepted"
    grep -q 'not a plain file' "$aa/keep/artifacts.why" || die "self-test: the large archive is refused as something else ($(cat "$aa/keep/artifacts.why"))"
    mkdir -p "$aa/w2/.ci-out"; printf 'x\n' > "$aa/w2/outside"
    ( cd "$aa/w2" && tar -czf "$aa/outside.tgz" .ci-out outside  || die "self-test: could not make the fixture archive outside.tgz" )
    artifact_archive_ok "$aa/outside.tgz" "$aa/keep" && die "self-test: an entry outside .ci-out/ is accepted"
    python3 - "$aa/climb.tgz" "$aa/absolute.tgz" <<'PY'
import io, sys, tarfile
for path, name in ((sys.argv[1], '.ci-out/../../x'), (sys.argv[2], '/etc/x')):
    t = tarfile.open(path, 'w:gz'); m = tarfile.TarInfo(name); m.size = 0
    t.addfile(m, io.BytesIO(b'')); t.close()
PY
    artifact_archive_ok "$aa/climb.tgz" "$aa/keep" && die "self-test: a member that climbs with .. is accepted"
    grep -q 'climbs' "$aa/keep/artifacts.why" || die "self-test: a climbing member is refused as something else ($(cat "$aa/keep/artifacts.why"))"
    artifact_archive_ok "$aa/absolute.tgz" "$aa/keep" && die "self-test: an absolute member is accepted"
    printf 'not a tar at all\n' > "$aa/no.tgz"
    artifact_archive_ok "$aa/no.tgz" "$aa/keep" && die "self-test: something that is not a tar is accepted"
    echo "ci-manual: self-test: an artifact archive is extracted only when it is a tar of plain files and directories under .ci-out/ — a symlink, a hardlink, an entry outside, a climbing or absolute member, a non-tar are each refused saying why"
    # The queue's exit path: a run the tool died on is held — HELD.tsv, a
    # HELD.md to review, a held row — and the queue does not take that pull
    # request again; a queue that is stopped leaves the row running.
    local save_root=$ROOT save_repo=${REPO:-} save_held=$HELD_TSV d
    ROOT=$tmp/q; REPO=owner/name; HELD_TSV=$ROOT/HELD.tsv
    mkdir -p "$ROOT/owner-name"; printf 'number\tsha\tdraft\tstate\tresult\trun\n' > "$ROOT/owner-name/queue.tsv"
    Q_INFLIGHT=$'7\tabc123\tfalse' Q_SIGNALED='' RUN_DIR='' RESULTS=/dev/null PR='' PR_SHA='' DIE_WHY='could not read pull request #7 of owner/name'
    queue_on_exit 1 >"$tmp/q.out" 2>&1
    [ "$(awk -F'\t' '$1 == 7 && $4 == "held"' "$ROOT/owner-name/queue.tsv" | wc -l)" = 1 ] || die "self-test: a run the tool died on is not recorded held in the queue ($(cat "$tmp/q.out"))"
    awk -F'\t' '$3 == 7 && index($5, "could not read pull request #7") && $7 == "-"' "$HELD_TSV" | grep -q . || die "self-test: HELD.tsv has no line for the run the tool died on ($(cat "$HELD_TSV" 2>/dev/null))"
    d=$(awk -F'\t' '$1 == 7 && $4 == "held" { print $6 }' "$ROOT/owner-name/queue.tsv")
    [ -r "$d/HELD.md" ] && grep -q 'could not read pull request #7' "$d/HELD.md" || die "self-test: the held run has no HELD.md saying why ($d)"
    Q_INFLIGHT=$'8\tdef456\tfalse' Q_SIGNALED=1 RUN_DIR='' RESULTS=/dev/null
    queue_on_exit 143 >/dev/null 2>&1
    [ "$(wc -l < "$ROOT/owner-name/queue.tsv")" = 2 ] || die "self-test: a queue that was stopped wrote a row for the pull request in flight"
    Q_INFLIGHT='' Q_SIGNALED=''; queue_on_exit 1 >/dev/null 2>&1 || die "self-test: the exit path failed with nothing in flight"
    [ "$(wc -l < "$ROOT/owner-name/queue.tsv")" = 2 ] || die "self-test: the exit path wrote a row with nothing in flight"
    trap - EXIT; Q_INFLIGHT='' Q_SIGNALED='' DIE_WHY=''
    ROOT=$save_root REPO=$save_repo HELD_TSV=$save_held
    echo "ci-manual: self-test: a run the queue dies on is held with its reason in HELD.tsv, in HELD.md and in the queue, and is not run again; a stopped queue leaves the row running"
    # a run record whose last line has no newline keeps that line (AGENTS.md #29)
    mkdir -p "$tmp/ld/out/.ci-out/ci-manual"
    printf 'repo=owner/name\nsha=abc123\nkind=go' > "$tmp/ld/run.conf"
    printf 'job\t0\t3\tlog\n' > "$tmp/ld/results.tsv"; printf 'CI_JOBVM_SHELL: exit 0\n' > "$tmp/ld/console.log"
    ( RUN_DIR=$tmp/ld load_run_dir; [ "$REPO" = owner/name ] && [ "$PR_SHA" = abc123 ] && [ "$KIND" = go ] ) || die "self-test: a run record without a final newline lost its last line"
    echo "ci-manual: self-test: a list whose last line has no newline keeps that line — a run record, a server list"
    # prune's scratch-full loop takes the oldest RUN directory, never a mirror's own — a mirror older than every run is left alone
    local save_root2=$ROOT; ROOT=$tmp/proot
    rm -rf "$ROOT"; mkdir -p "$ROOT/owner-name.git/objects/pack" "$ROOT/owner-name/abc123/20261227T010203Z" "$ROOT/other-name/def456/20261220T000000Z"
    touch -d '2026-11-01 00:00' "$ROOT/owner-name.git/objects/pack"; touch -d '2026-12-20 00:00' "$ROOT/other-name/def456/20261220T000000Z"; touch -d '2026-12-27 00:00' "$ROOT/owner-name/abc123/20261227T010203Z"
    out=$(oldest_run_dir)
    [ "$out" = "$ROOT/other-name/def456/20261220T000000Z/" ] || die "self-test: the oldest run directory is not the older of the two runs ($out)"
    case "$out" in *.git/*) die "self-test: prune would remove a mirror's directory ($out)" ;; esac
    [ -z "$(ROOT=$tmp/no-such-root oldest_run_dir)" ] || die "self-test: an empty root names a run directory"
    ROOT=$save_root2
    echo "ci-manual: self-test: prune's scratch-full loop names the oldest run directory and never a mirror's own, however old the mirror"
    # the comment QUOTES what it did not write: the pull request's title (a
    # stranger's text, posted under our account) and the artifact names (the
    # pull request's own files). A fetch line only for a name a shell line
    # can carry.
    mkdir -p "$tmp/c/out/.ci-out/ci-manual"
    printf '%s\n' 'x	a`b|c	10	deadbeef	https://takes.invalid/deadbeef' 'y	ok-bin	20	feedface	https://takes.invalid/feedface' 'y	sp ace	5	cafe	-' > "$tmp/c/published.tsv"
    title='Fix @everyone [x](http://evil) <b>`t`*e*|p'
    ( REPO=owner/name PR=7 PR_SHA=abc123 PR_HEAD=br PR_TITLE=$title PR_URL='' PR_DRAFT='' PROFILE=/x/y.sh FAIL_N=0 PASS_N=1 VM_RC=0 KIND=go RESULTS=$tmp/c/r.tsv RUN_DIR=$tmp/c LOG_URL=''
      printf 'job\t0\t3\tlog\n' > "$RESULTS"; comment_text >/dev/null ) || die "self-test: the comment could not be rendered"
    cmd=$tmp/c/comment.md
    want='Fix \@everyone \[x\](http://evil) \<b\>\`t\`\*e\*\|p'
    grep -qF -- "$want" "$cmd" || die "self-test: the pull request's title is not quoted in the comment ($(grep -- '- commit:' "$cmd" | cut -c1-160))"
    grep -qF -- '[x](http://evil)' "$cmd" && die "self-test: a link in the pull request's title acts in the comment"
    grep -qF -- '| a\`b\|c |' "$cmd" || die "self-test: an artifact name is not quoted in the table"
    grep -qF -- '| `a`b|c` |' "$cmd" && die "self-test: an artifact name is rendered raw inside a code span"
    grep -qF -- '| sp ace |' "$cmd" || die "self-test: an artifact name with a space is not in the table"
    grep -qF -- '-o ok-bin https://takes.invalid/feedface' "$cmd" || die "self-test: a plain artifact name has no fetch line"
    grep -qF -- '-o a`b|c ' "$cmd" && die "self-test: a fetch line carries a name a shell line cannot"
    grep -qF -- 'a\`b\|c: not named in a shell line here' "$cmd" || die "self-test: an artifact without a fetch line is not said to be"
    echo "ci-manual: self-test: the comment quotes the pull request's title and the artifact names — a mention, a link, HTML, emphasis, a table break act as nothing; a fetch line only for a name a shell line can carry"
    # The verdict is asymmetric, and the poster has a kill switch: a pass
    # only on positive evidence — one missing piece holds the run — and
    # nothing is posted without the switch, whatever the verdict. A stand-in
    # for gh counts the calls (no network here).
    local hd; hd=$tmp/held; mkdir -p "$hd/out/.ci-out/ci-manual"
    REPO=owner/name; PR=7; PR_SHA=abc; KIND=go; RUN_DIR=$hd; RESULTS=$hd/results.tsv; VM_RC=0; PASS_N=1; FAIL_N=0
    PR_TITLE='a pull request'; PR_HEAD=def; PROFILE=/x/y.sh
    passed_run() {   # a run that passed: one job rc 0, the VM exit 0, the script's last line, everything published
        VM_RC=0; PASS_N=1; FAIL_N=0
        printf 'job\t0\t3\tlog\n' > "$RESULTS"; printf 'job\t0\t3\tlog\n' > "$hd/out/.ci-out/ci-manual/results.tsv"
        printf 'CI_MANUAL: done jobs=1\nCI_JOBVM_SHELL: exit 0\n' > "$hd/console.log"
        printf "run_job job 'true'\n" > "$hd/vm-jobs.sh"
        printf 'x\tf\t10\t%s\t%s\n' "$1" url > "$hd/published.tsv"; printf 'published %s of %s\n' "$2" "$2" > "$hd/publish.state"
    }
    v() { run_verdict "$@"; printf '%s:%s' "$VERDICT" "$HELD_WHY"; }
    held() { # $1 = what the reason must say, then the run's own exit if any
        local want=$1 out; shift; out=$(v "$@")
        case "$out" in held:*"$want"*) ;; *) die "self-test: the run was not held saying '$want' ($out)" ;; esac
    }
    passed_run sha 1; [ "$(v)" = pass: ] || die "self-test: a run with every piece of evidence did not pass ($(v))"
    printf 'job\t1\t3\tlog\n' > "$RESULTS"; FAIL_N=1; PASS_N=0; held '1 of 1 job(s) failed'
    passed_run sha 1; VM_RC=125; held 'the job VM exited 125'
    passed_run sha 1; : > "$RESULTS"; FAIL_N=0; held 'no job result'
    passed_run sha 1; printf 'published 0 of 1\n' > "$hd/publish.state"; held 'not everything was published'
    passed_run sha 1; printf 'x\tf\t10\t-\t-\n' > "$hd/published.tsv"; held 'not everything was published'
    passed_run sha 1; [ -r "$hd/publish.state" ] && rm -f "$hd/publish.state"; held 'not everything was published'
    passed_run sha 1; held 'the run did not finish (exit 3)' 3
    # a pass needs the results list WHOLE (a verdict from an incomplete run is the incident behind the ruling)
    passed_run sha 1; printf "run_job job 'true'\nrun_job other 'true'\n" > "$hd/vm-jobs.sh"; held 'only 1 of 2 job(s) have a result'
    passed_run sha 1; printf 'CI_JOBVM_SHELL: exit 0\n' > "$hd/console.log"; held "did not reach its last line"
    passed_run sha 1; printf 'CI_MANUAL: done jobs=2\nCI_JOBVM_SHELL: exit 0\n' > "$hd/console.log"; held "want 'done jobs=1'"
    passed_run sha 1; rm -f "$hd/vm-jobs.sh"; held 'no job list to hold the results against'
    passed_run sha 1
    cat > "$tmp/gh" <<'G'
#!/bin/sh
echo "$1 $2" >> "$GH_STUB_CALLS"
exit 0
G
    chmod +x "$tmp/gh"
    printf 'a comment\n' > "$hd/comment.md"
    rm -f "$tmp/calls"
    ( PATH="$tmp:$PATH" GH_STUB_CALLS=$tmp/calls POSTING_SWITCH=$tmp/no-such-switch post_report ) >/dev/null 2>&1 && die "self-test: the poster posted without the kill switch"
    [ ! -e "$tmp/calls" ] || die "self-test: the poster called gh without the kill switch: $(cat "$tmp/calls" | tr '\n' ';')"
    : > "$tmp/on"
    rm -f "$tmp/calls"
    rc=0; out=$( PATH="$tmp:$PATH" GH_STUB_CALLS=$tmp/calls POSTING_SWITCH=$tmp/on post_report ) || rc=$?
    { [ "$rc" = 0 ] && [ "$(wc -l < "$tmp/calls")" = 2 ] && grep -q '^api -X' "$tmp/calls"; } || die "self-test: with the kill switch the status and the comment are not both posted (rc=$rc: $out)"
    # ... and its status says what went out: a comment, or a status, GitHub did not take is not a success (post-held marks a run posted on it)
    mkdir -p "$tmp/failbin"
    printf '%s\n' '#!/bin/sh' 'case "$*" in *comments*) exit 1 ;; esac' 'echo "$1 $2" >> "$GH_STUB_CALLS"' 'exit 0' > "$tmp/failbin/gh"; chmod +x "$tmp/failbin/gh"
    rm -f "$hd/comment.posted"
    rc=0; out=$( PATH="$tmp/failbin:$PATH" GH_STUB_CALLS=$tmp/calls3 POSTING_SWITCH=$tmp/on post_report ) || rc=$?
    { [ "$rc" = 1 ] && [ ! -e "$hd/comment.posted" ] && [ "$(wc -l < "$tmp/calls3" 2>/dev/null || echo 9)" = 1 ]; } || die "self-test: a comment that did not go out is reported as posted (rc=$rc)"
    printf '%s\n' '#!/bin/sh' 'case "$*" in *statuses*) exit 1 ;; esac' 'echo "$1 $2" >> "$GH_STUB_CALLS"' 'exit 0' > "$tmp/failbin/gh"
    rc=0; out=$( PATH="$tmp/failbin:$PATH" GH_STUB_CALLS=$tmp/calls4 POSTING_SWITCH=$tmp/on post_report ) || rc=$?
    { [ "$rc" = 1 ] && [ -e "$hd/comment.posted" ] && [ "$(wc -l < "$tmp/calls4" 2>/dev/null || echo 9)" = 1 ]; } || die "self-test: a status that did not go out is reported as posted (rc=$rc)"
    rm -f "$hd/comment.posted"
    ( PATH="$tmp:$PATH" GH_STUB_CALLS=$tmp/calls2 POSTING_SWITCH=$tmp/no-such-switch REPO=owner/name RUN_DIR=$hd RESULTS=$hd/results.tsv post_run_dir ) >/dev/null 2>&1 && die "self-test: post posted a run without the kill switch"
    printf 'job\t1\t3\tlog\n' > "$RESULTS"
    ( POSTING_SWITCH=$tmp/on post_run_dir ) >/dev/null 2>&1 && die "self-test: post posted a run that did not pass"
    echo "ci-manual: self-test: a run passes only on positive evidence — a failing job, a VM that did not exit 0, no results, a results list that is not whole (a job without a result, a script that did not reach its last line), an incomplete publish, a run that did not finish are each held saying why; nothing is posted without the kill switch; post refuses a run that did not pass"
    # The organisations automated verdicts may touch: listed ones (either
    # case), and no other; the refusal names the repository and the list.
    org_allowed Amperstrand/x && org_allowed OpenTollGate/y && org_allowed opentollgate/y || die "self-test: a listed organisation was refused"
    out=$(org_refusal torvalds/linux)
    { ! org_allowed torvalds/linux && case "$out" in *torvalds/linux*"$ORGS_FILE"*OpenTollGate*Amperstrand*) ;; *) false ;; esac; } \
        || die "self-test: a repository outside the list was not refused naming it and the list ($out)"
    echo "ci-manual: self-test: a repository outside tools/ci-jobvm-orgs.txt is refused naming itself and the list; a listed organisation passes in either case"
    # ... on every path that leaves the machine: republish names no repository
    # on its command line, so the run's own record is held to the list. The
    # second call goes past the check into a stand-in nak and an absent server
    # list — nothing is published here either.
    mkdir -p "$tmp/rp/out"; printf 'repo=torvalds/linux\n' > "$tmp/rp/run.conf"
    printf '#!/bin/sh\nexit 1\n' > "$tmp/nak-none"; chmod +x "$tmp/nak-none"
    rc=0; out=$("$0" republish --run "$tmp/rp" 2>&1 >/dev/null) || rc=$?
    { [ "$rc" = 1 ] && case "$out" in *'torvalds/linux is outside the organisations'*OpenTollGate*Amperstrand*) true ;; *) false ;; esac; } \
        || die "self-test: republish of a run of a repository outside the list was not refused (rc=$rc: $(printf '%s\n' "$out" | head -1 | cut -c1-160))"
    printf 'repo=Amperstrand/x\n' > "$tmp/rp/run.conf"
    rc=0; out=$(CI_MANUAL_NAK=$tmp/nak-none CI_MANUAL_BLOSSOM_SERVERS=$tmp/no-such-servers "$0" republish --run "$tmp/rp" 2>&1 >/dev/null) || rc=$?
    { [ "$rc" = 0 ] && case "$out" in *'is outside the organisations'*) false ;; *) true ;; esac; } || die "self-test: republish of a run of a listed repository was refused (rc=$rc: $(printf '%s\n' "$out" | head -1 | cut -c1-160))"
    echo "ci-manual: self-test: republish holds the run's own repository to tools/ci-jobvm-orgs.txt before anything is uploaded"
    rm -rf "$tmp"
    echo "ci-manual: self-test: the results parser, the device table, the built-in jobs; finished"
}

# --- arguments ---------------------------------------------------------------------

CMD=${1:-}
[ -n "$CMD" ] || usage
shift
case "$CMD" in
    -h|--help) usage ;;
    --self-test) cmd_self_test; exit $? ;;
    run|status|prune|republish|render|post|post-held|post-missing) ;;
    *) usage_die "unknown command: $CMD" ;;
esac
while [ $# -gt 0 ]; do
    case "$1" in
        --repo) REPO=${2:?}; REPO_SET=1; shift 2 ;;
        --pr) PR=${2:?}; shift 2 ;;
        --ref) REF=${2:?}; shift 2 ;;
        --all-prs) ALL_PRS=1; shift ;;
        --kind) KIND=${2:?}; shift 2 ;;
        --jobs) JOBS+=("${2:?}"); shift 2 ;;
        --jobs-file) JOBS_FILE=${2:?}; shift 2 ;;
        --time-limit) TIME_LIMIT=${2:?}; shift 2 ;;
        --dry-run) DRY_RUN=1; shift ;;
        --run) RUN_DIR_OPT=${2:?}; shift 2 ;;
        --no-publish) NO_PUBLISH=1; shift ;;
        *) usage_die "unknown option: $1" ;;
    esac
done
if [ "$CMD" != republish ] && [ "$CMD" != render ] && [ "$CMD" != post-missing ]; then [[ $REPO =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || usage_die "--repo must be OWNER/NAME"; fi
# The organisations automated verdicts may touch (owner's ruling 2026-12-27):
# checked here for every command that names a repository — before anything is
# fetched, booted, published or posted.
if [ -n "$REPO" ]; then org_allowed "$REPO" || die "$(org_refusal "$REPO")"; fi
[[ $TIME_LIMIT =~ ^[0-9]+$ ]] && [ "$TIME_LIMIT" -ge 60 ] || usage_die "--time-limit must be a whole number of seconds, at least 60"
for j in ${JOBS[@]+"${JOBS[@]}"}; do
    case "$j" in *=*) add_job "${j%%=*}" "${j#*=}" ;; *) usage_die "--jobs must be name=command" ;; esac
done
if [ -n "$JOBS_FILE" ]; then
    [ -r "$JOBS_FILE" ] || die "--jobs-file is not readable: $JOBS_FILE"
    while IFS=$'\t' read -r n c || [ -n "$n" ]; do [ -n "$n" ] && add_job "$n" "$c"; done < <(grep -vE '^[[:space:]]*(#|$)' "$JOBS_FILE")
fi
RUN_DIR=''; LOG_URL=''; VM_RC=0; PROFILE=''; PASS_N=0; FAIL_N=0; RESULTS=/dev/null
case "$CMD" in
    republish)
        # A run whose upload did not succeed, or made before the server was
        # there: publish what it kept — the same parts, the same rule.
        RUN_DIR=${RUN_DIR_OPT:-}
        [ -n "$RUN_DIR" ] && [ -d "$RUN_DIR/out" ] || usage_die "republish needs --run DIR (a run directory)"
        RUN_DIR=${RUN_DIR%/}; RUN_DIR=$(readlink -f "$RUN_DIR")
        # The run's repository is held to the list like any other's —
        # republish names none on its command line, and it uploads (owner's
        # ruling 2026-12-27: nothing of a repository outside the list leaves
        # the machine).
        REPO=$(man_get "$RUN_DIR/run.conf" repo)
        [ -n "$REPO" ] || die "$RUN_DIR/run.conf names no repository — nothing is published"
        org_allowed "$REPO" || die "$(org_refusal "$REPO")"
        need_cmds python3 tar split sha256sum "$NAK"
        publish_run || true
        ;;
    post|post-held|post-missing)
        # post --repo R --run DIR: the report of a finished run that PASSED
        # (its status and its one comment), from what it keeps — for a pass
        # made before the comment worked, or whose report did not go out. A
        # run that did not pass is refused: nothing is posted automatically.
        # post-held --repo R --run DIR: a HELD run, by hand, after review of
        # its HELD.md — the one way a failure ever reaches GitHub from here;
        # it publishes what the run kept first when nothing was.
        # post-missing --repo R: the same as post for every passed run of the
        # queue without a comment. All three refuse without the kill switch.
        credential
        posting_enabled || die "posting is disabled — $POSTING_SWITCH does not exist; nothing was posted (create the file to arm posting)"
        if [ "$CMD" = post ]; then
            RUN_DIR=${RUN_DIR_OPT:-}
            [ -n "$RUN_DIR" ] && [ -r "$RUN_DIR/results.tsv" ] && [ -n "$REPO_SET" ] || usage_die "post needs --repo R --run DIR"
            post_run_dir
        elif [ "$CMD" = post-held ]; then
            RUN_DIR=${RUN_DIR_OPT:-}
            [ -n "$RUN_DIR" ] && [ -r "$RUN_DIR/results.tsv" ] && [ -n "$REPO_SET" ] || usage_die "post-held needs --repo R --run DIR"
            load_run_dir
            run_verdict
            [ "$VERDICT" = pass ] || log "posting a run that did NOT pass, by hand: $HELD_WHY"
            publish_complete || { [ -n "$NO_PUBLISH" ] || publish_run </dev/null || true; }
            comment_text </dev/null >/dev/null
            post_report </dev/null || die "the report did not go out"
            held_mark_posted "$RUN_DIR"
        else
            q=$(queue_file); [ -e "$q" ] || die "no queue for $REPO"
            while IFS=$'\036' read -r qn qsha _qd qstate _qres qdir || [ -n "$qn" ]; do
                [ "$qstate" = "done" ] && [ -d "$qdir" ] && [ ! -e "$qdir/comment.posted" ] || continue
                # the queue row knows the pull request even where an old run's record does not
                RUN_DIR=$qdir
                load_run_dir
                PR=$qn
                run_verdict
                [ "$VERDICT" = pass ] || { log "note: the run of #$qn did not pass ($HELD_WHY) — not posted; post-held by hand after review"; continue; }
                comment_text </dev/null >/dev/null
                post_report </dev/null || true
            done < <(tsv_lines "$q")
        fi
        ;;
    render)
        # The comment, from what a run keeps — for reading before anything goes out.
        RUN_DIR=${RUN_DIR_OPT:-}
        [ -n "$RUN_DIR" ] && [ -r "$RUN_DIR/results.tsv" ] || usage_die "render needs --run DIR (a run directory)"
        load_run_dir
        comment_text
        ;;
    status) queue_status ;;
    prune) prune_runs ;;
    run)
        if [ -n "$ALL_PRS" ]; then queue_run; exit $?; fi
        run_one </dev/null
        # Asymmetric: a pass is published and posted (and only with the kill
        # switch); anything else is held and nothing leaves the machine. The
        # exit status says which: 0 a pass that was posted, 1 held.
        run_verdict
        if ! posting_enabled; then VERDICT=held; HELD_WHY="posting is disabled ($POSTING_SWITCH does not exist); the run was neither published nor posted"; fi
        if [ "$VERDICT" = pass ] && [ -n "$NO_PUBLISH" ]; then VERDICT=held; HELD_WHY="--no-publish: the artifacts were not published, so the report has no evidence to carry"; fi
        if [ "$VERDICT" = pass ]; then publish_run </dev/null || true; run_verdict; fi
        if [ "$VERDICT" != pass ]; then hold_run </dev/null; exit 1; fi
        if [ -n "$DRY_RUN" ]; then comment_text </dev/null; exit 0; fi
        comment_text </dev/null >/dev/null
        post_report </dev/null
        ;;
esac
