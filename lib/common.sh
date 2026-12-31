#!/usr/bin/env bash
# Shared helpers for kali-live-headless scripts.
# This file is sourced by ./configure.sh, ./build.sh, ./flash.sh, ./test.sh
# — it is not executable on its own.

# Pinned default upstream revision (kali-live.git). Overridable via config.
KLH_DEFAULT_KALI_LIVE_REF="adb2e38941662f105b57134e0155ec468da294ad"
# FIPS mesh: pinned upstream release shipped as a local .deb (not in Kali
# repos); sha256 pins the exact artifact the build installs.
# shellcheck disable=SC2034  # consumed by build.sh (which sources this)
FIPS_VERSION="0.5.3"
# shellcheck disable=SC2034
FIPS_SHA256="6edd18e67c4f4c47d9d8c7366aacc6505d11df79c1c4b1b1d63246fa66e3e8a3"
# shellcheck disable=SC2034  # consumed by build.sh after sourcing
KLH_UPSTREAM_URL="https://gitlab.com/kalilinux/build-scripts/kali-live.git"

klh_die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
klh_warn() { printf 'WARNING: %s\n' "$*" >&2; }
klh_info() { printf ' * %s\n' "$*"; }
klh_ok()   { printf ' ✓ %s\n' "$*"; }

# The canonical KLHCONFIG-partition + salt helpers live in ONE POSIX file
# that also ships in the image (overlay/.../klh-lib.sh); bash-side scripts
# get them by sourcing it here. flash.sh and tools/stick-registry.sh both
# consumed their own diverging copies of this lookup before the 2026-10-25
# dedup — same drift class as the in-image empty-salt incident.
_klh_repo_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=overlay/kali-config/common/includes.chroot/usr/local/lib/kali-live-headless/klh-lib.sh
. "$_klh_repo_dir/overlay/kali-config/common/includes.chroot/usr/local/lib/kali-live-headless/klh-lib.sh"
unset _klh_repo_dir

klh_require_cmd() {
  command -v "$1" >/dev/null 2>&1 || klh_die "'$1' is required but not found in PATH"
}

# Load the BASE=<adapter> distro adapter (lib/distro/<base>.sh). The
# adapter defines KLH_BASE/DISTRO_NAME/OS_ID/BRANCHES/DEFAULT_BRANCH/
# DEFAULT_MIRROR/KEYRING*/ownership properties plus the klh_distro_*
# hooks build.sh and the test stages call. Adapters are DISCOVERED from
# lib/distro/*.sh — adding a base is dropping a file there, no loader
# edit. BASE=kali's adapter is all no-ops — the pre-spike behavior.
klh_load_distro() {
  _klh_repo_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
  _klh_known=$(cd "$_klh_repo_dir/lib/distro" 2>/dev/null && ls -- *.sh 2>/dev/null | sed 's/\.sh$//' | paste -sd' ' -)
  case "${1:-}" in
    # path-safety first: the name is used in a source path
    ''|*[!a-z0-9-]*)
      klh_die "BASE must be one of: ${_klh_known:-<none found>} (got '${1:-<empty>}')" ;;
  esac
  # shellcheck source=distro/kali.sh
  [ -f "$_klh_repo_dir/lib/distro/$1.sh" ] \
    || klh_die "BASE must be one of: ${_klh_known:-<none found>} (got '$1')"
  # shellcheck disable=SC1090  # the adapter file is chosen by BASE at runtime
  . "$_klh_repo_dir/lib/distro/$1.sh"
  unset _klh_repo_dir _klh_known
  [ "${KLH_BASE:-}" = "$1" ] || klh_die "adapter lib/distro/$1.sh set KLH_BASE='${KLH_BASE:-<unset>}' — contract violation"
  return 0
}

# Expand a leading ~ in a user-supplied path (safe, no eval).
klh_expand_tilde() {
  local p="$1"
  # shellcheck disable=SC2088  # patterns intentionally match literal '~/' prefixes
  case "$p" in
    '~')      printf '%s\n' "$HOME" ;;
    '~/'*)    printf '%s%s\n' "$HOME" "${p#~/}" ;;
    *)        printf '%s\n' "$p" ;;
  esac
}

# hostname(7)-style validation, same rules as upstream kali-live build.sh
klh_validate_hostname() {
  local n="$1"
  [[ "$n" =~ ^[A-Za-z0-9-]+$ ]] || return 1
  [[ "$n" == -* || "$n" == *- ]] && return 1
  [ "${#n}" -le 63 ] || return 1
  return 0
}

klh_validate_ssid() {
  local s="$1"
  [ "${#s}" -ge 1 ] && [ "${#s}" -le 32 ] || return 1
  # control characters and leading/trailing whitespace break keyfile values
  [[ "$s" =~ [[:cntrl:]] ]] && return 1
  [[ "$s" != "${s#"${s%%[![:space:]]*}"}" ]] && return 1   # leading ws
  [[ "$s" != "${s%"${s##*[![:space:]]}"}" ]] && return 1   # trailing ws
  return 0
}

klh_validate_psk() {
  local p="$1"
  [ "${#p}" -ge 8 ] && [ "${#p}" -le 63 ] || return 1
  [[ "$p" =~ [[:cntrl:]] ]] && return 1
  [[ "$p" != "${p#"${p%%[![:space:]]*}"}" ]] && return 1
  [[ "$p" != "${p%"${p##*[![:space:]]}"}" ]] && return 1
  return 0
}

klh_validate_keymgmt() {
  case "$1" in wpa-psk|sae) return 0 ;; *) return 1 ;; esac
}

klh_validate_regdom() {
  # empty (skip) or ISO 3166-1 alpha-2
  [ -z "$1" ] && return 0
  [[ "$1" =~ ^[A-Z]{2}$ ]]
}

klh_validate_boot_default() {
  case "$1" in live|forensic) return 0 ;; *) return 1 ;; esac
}

klh_validate_password_mode() {
  case "$1" in random|derived|kali) return 0 ;; *) return 1 ;; esac
}

klh_validate_bool() {
  case "$1" in true|false) return 0 ;; *) return 1 ;; esac
}

# ---------------------------------------------------------- authorized keys
# The key list an image bakes is an explicit build input (kali-live-headless#104).
# ONE knob: AUTHORIZED_KEYS_FILE names an authorized_keys-format file — one
# public key per line, blank lines and '#' comments allowed — that is baked
# VERBATIM (comments included; provision counts key lines itself). Unset, the
# build keeps the historical list: SSH_PUBKEY_PATH + SSH_EXTRA_PUBKEYS
# concatenated byte for byte, so every existing ./config builds the image it
# always built. keys/authorized_keys is the committed fleet list. Whichever
# source is used, every line must parse as a public key before it ships.

# Resolve an operator-given key-list path: a leading ~, then a relative path
# against the repo root — so ./config, tools/remote-build.sh and the suite all
# agree on `keys/authorized_keys` wherever they are started from.
klh_resolve_keys_path() {
  local p
  p=$(klh_expand_tilde "$1")
  case "$p" in
    /*) printf '%s\n' "$p" ;;
    *)  printf '%s/%s\n' "${REPO_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}" "$p" ;;
  esac
}

# klh_authorized_keys_check FILE — every line must parse as a public key.
# Prints one fingerprint line per key ("SHA256:… comment (TYPE)"); dies, naming
# FILE:LINE, on anything else. LINE BY LINE on purpose: on a whole file
# `ssh-keygen -lf` prints the keys it recognises, exits 0 and silently SKIPS a
# bad line (measured 2026-12-27, OpenSSH 9.6) — a whole-file check passes
# garbage. A private key file is refused too (its first line is a marker, not a
# key), and nothing but fingerprints is ever printed.
klh_authorized_keys_check() {
  local f="$1" n=0 keys=0 line fp bad
  [ -f "$f" ] || klh_die "authorized keys file not found: $f"
  [ -s "$f" ] || klh_die "authorized keys file is empty: $f — want at least one public key line"
  klh_require_cmd ssh-keygen
  # `|| [ -n "$line" ]`: read returns non-zero at EOF even when it filled the
  # variable — without it the last line of an unterminated list is never seen.
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    case "$line" in
      *$'\r'*) klh_die "$f:$n: carriage return inside the line (a CRLF file?) — sshd may not parse it; convert it with dos2unix" ;;
    esac
    line=${line#"${line%%[![:space:]]*}"}
    case "$line" in ''|'#'*) continue ;; esac
    if ! fp=$(printf '%s\n' "$line" | ssh-keygen -lf /dev/stdin 2>/dev/null | sed 's/^ *[0-9]* //') || [ -z "$fp" ]; then
      # echo the first WORD only when it is a key type; anything else may be
      # private material (a private key file pointed at by mistake)
      bad=${line%% *}
      case "$bad" in
        ssh-*|ecdsa-*|sk-*) bad="type '$bad'" ;;
        *)                 bad="$(printf '%s' "$line" | wc -w) words, none a key type" ;;
      esac
      klh_die "$f:$n: not a public key line ($bad) — want one key per line, 'ssh-ed25519 AAAA… comment'; a PRIVATE key file is refused as well (point at the .pub)"
    fi
    keys=$((keys + 1))
    printf '%s\n' "$fp"
  done < "$f"
  [ "$keys" -gt 0 ] || klh_die "authorized keys file has no key line: $f (only comments and blank lines)"
}

# klh_stage_authorized_keys DEST — write the list the build bakes, from the
# selected source, and print one fingerprint line per key on STDOUT, nothing
# else (the info line goes to stderr): the build log and the manifest carry
# exactly these lines — public data only. build.sh calls it; the suite calls
# the same function with fixtures.
klh_stage_authorized_keys() {
  local dest="$1" k want=0 got fps
  # Every source is checked BY NAME before it is copied, so a refusal names
  # the operator's file, not the staged copy under build/.
  if [ -n "${AUTHORIZED_KEYS_FILE:-}" ]; then
    AUTHORIZED_KEYS_FILE=$(klh_resolve_keys_path "$AUTHORIZED_KEYS_FILE")
    [ -f "$AUTHORIZED_KEYS_FILE" ] || klh_die "AUTHORIZED_KEYS_FILE not found: $AUTHORIZED_KEYS_FILE (a relative path resolves against the repo root)"
    # `|| exit 1`: the check has already printed its message; this only
    # propagates the refusal in shells without `set -e` (the suite)
    fps=$(klh_authorized_keys_check "$AUTHORIZED_KEYS_FILE") || exit 1
    want=$(printf '%s\n' "$fps" | wc -l)
    klh_info "authorized_keys: $AUTHORIZED_KEYS_FILE (AUTHORIZED_KEYS_FILE — baked verbatim)" >&2
    install -m 0600 "$AUTHORIZED_KEYS_FILE" "$dest"
  else
    [ -n "${SSH_PUBKEY_PATH:-}" ] || klh_die "SSH_PUBKEY_PATH not set — run ./configure.sh, or bake a key list with AUTHORIZED_KEYS_FILE=<file>"
    SSH_PUBKEY_PATH=$(klh_resolve_keys_path "$SSH_PUBKEY_PATH")
    [ -f "$SSH_PUBKEY_PATH" ] || klh_die "SSH public key not found: $SSH_PUBKEY_PATH (re-run ./configure.sh)"
    fps=$(klh_authorized_keys_check "$SSH_PUBKEY_PATH") || exit 1
    want=$(printf '%s\n' "$fps" | wc -l)
    install -m 0644 "$SSH_PUBKEY_PATH" "$dest"
    for k in ${SSH_EXTRA_PUBKEYS:-}; do
      k=$(klh_resolve_keys_path "$k")
      [ -f "$k" ] || klh_die "extra public key not found: $k"
      fps=$(klh_authorized_keys_check "$k") || exit 1
      want=$((want + $(printf '%s\n' "$fps" | wc -l)))
      cat "$k" >> "$dest"
    done
    chmod 0600 "$dest"
    klh_info "authorized_keys: $SSH_PUBKEY_PATH${SSH_EXTRA_PUBKEYS:+ + $(printf '%s\n' $SSH_EXTRA_PUBKEYS | wc -w) extra key file(s)} (SSH_PUBKEY_PATH + SSH_EXTRA_PUBKEYS)" >&2
  fi
  # The file that ships, as a whole. In the legacy concatenation a source
  # without its trailing newline glues the next key onto its line — the
  # second key then becomes part of the first one's COMMENT, which ssh-keygen
  # and sshd both accept, so the key count is the only thing that sees it.
  fps=$(klh_authorized_keys_check "$dest") || exit 1
  got=$(printf '%s\n' "$fps" | wc -l)
  [ "$got" -eq "$want" ] || klh_die "authorized_keys: $want key(s) in the source files became $got on the shipped lines — a source file lacks its trailing newline (two keys glued on one line); fix the file"
  printf '%s\n' "$fps"
}

# Source the config file and apply defaults. Call as: klh_load_config ./config
klh_load_config() {
  local f="$1"
  [ -r "$f" ] || klh_die "config file '$f' not found — run ./configure.sh first"

  # shellcheck disable=SC1090
  source "$f"

  : "${HOSTNAME:=kali-live}"
  # hardware = boot-time self-describing name derived from DMI/CPU/RAM/disk
  # (x280-8c16r256d), with an mDNS probe that appends -2 for identical
  # machines; static = the HOSTNAME above, verbatim.
  : "${HOSTNAME_SCHEME:=hardware}"
  : "${WIFI_SSID:=}"
  : "${WIFI_PSK:=}"
  : "${WIFI_KEYMGMT:=wpa-psk}"
  : "${WIFI_HIDDEN:=false}"
  : "${WIFI_REGDOM:=}"
  : "${SSH_EXTRA_PUBKEYS:=}"
  # unset = the historical SSH_PUBKEY_PATH + SSH_EXTRA_PUBKEYS list (see the
  # authorized-keys block above); set = the file baked verbatim
  : "${AUTHORIZED_KEYS_FILE:=}"
  : "${KALI_LIVE_REF:=$KLH_DEFAULT_KALI_LIVE_REF}"
  : "${VARIANT:=minimal}"
  : "${ARCH:=amd64}"
  : "${BRANCH:=kali-rolling}"
  : "${BUILD_MIRROR:=}"
  : "${OUT_DIR:=}"
  : "${BOOT_DEFAULT:=live}"
  : "${LIVE_PASSWORD_MODE:=random}"
  : "${WITH_KVM:=true}"
  : "${WG_ENDPOINT:=}"
  : "${WG_PEER_PUBKEY:=}"
  : "${WG_TUNNET:=10.66}"
  : "${WG_HUB_ADDR:=}"
  : "${WG_PORT:=51820}"
  : "${VMSTORE_BITLOCKER:=off}"
  : "${VMSTORE_ENABLED:=false}"
  : "${VMSTORE_PARTITION:=auto}"
  : "${VMSTORE_DIR:=vms}"
  : "${VMSTORE_RESERVED_MB:=20480}"
  : "${TORAM_ENTRY:=true}"
  : "${TORAM_DEFAULT:=true}"   # FR-6: default entry copies the squashfs to RAM when memory allows (toram=auto semantics via our patched 9990-toram-todisk.sh: refuses below 4G headroom and boots from the medium)
  : "${SSHD_WG_ONLY:=false}"
  # FIPS_ENABLED=false ships the mesh dormant (no wg0, no enrollment, no
  # daemon peering) — overridable per stick via KLHCONFIG:/fips.conf.
  : "${FIPS_ENABLED:=true}"
  # Rescue channel (v20): cloudflared quick-tunnel binary shipped in the
  # DEFAULT flavour only; the service is opt-in via KLHCONFIG:/rescue.conf.
  # Pin + sha verified against the release's own checksum list at pin time.
  : "${WITH_RESCUE:=true}"
  # LEAN profile: slim firmware set (no kali-linux-firmware whale), no
  # KVM stack, pruned headless list (see headless-lean.list.chroot).
  : "${LEAN:=false}"
  case "$LEAN" in true|false) ;; *) klh_die "LEAN must be true or false";; esac
# shellcheck disable=SC2034
  CLOUDFLARED_VERSION="2026.10.3"
# shellcheck disable=SC2034
# shellcheck disable=SC2034
  CLOUDFLARED_SHA256="053b80b0a23031a038fdbf3c073f59f82b8f1f152aa67971d7383ffafc0dbab0"
  case "$FIPS_ENABLED" in true|false) ;; *) klh_die "FIPS_ENABLED must be true or false";; esac
  # Peer address is ./config-ONLY (public repo: never bake the real hub
  # here — empty means the whole feature stays dormant until configured).
  : "${FIPS_PEER_ADDR:=}"
  : "${FIPS_PEER_NPUB:=}"

  klh_validate_hostname "$HOSTNAME"     || klh_die "invalid HOSTNAME '$HOSTNAME' in $f"
  case "${HOSTNAME_SCHEME:-}" in
    hardware|static) ;;
    *) klh_die "invalid HOSTNAME_SCHEME '${HOSTNAME_SCHEME:-}' in $f (hardware|static)" ;;
  esac
  klh_validate_ssid "$WIFI_SSID"        || klh_die "invalid WIFI_SSID in $f (1-32 chars, no control chars, no leading/trailing whitespace)"
  klh_validate_psk "$WIFI_PSK"          || klh_die "invalid WIFI_PSK in $f (8-63 chars, no control chars, no leading/trailing whitespace)"
  klh_validate_keymgmt "$WIFI_KEYMGMT"  || klh_die "invalid WIFI_KEYMGMT '$WIFI_KEYMGMT' (must be wpa-psk or sae)"
  klh_validate_bool "$WIFI_HIDDEN"      || klh_die "invalid WIFI_HIDDEN '$WIFI_HIDDEN' (true|false)"
  klh_validate_regdom "$WIFI_REGDOM"    || klh_die "invalid WIFI_REGDOM '$WIFI_REGDOM' (empty or two uppercase letters, e.g. US)"
  klh_validate_boot_default "$BOOT_DEFAULT" || klh_die "invalid BOOT_DEFAULT '$BOOT_DEFAULT' (live|forensic)"
  klh_validate_password_mode "$LIVE_PASSWORD_MODE" || klh_die "invalid LIVE_PASSWORD_MODE '$LIVE_PASSWORD_MODE' (random|derived|kali)"
  klh_validate_bool "$WITH_KVM"         || klh_die "invalid WITH_KVM '$WITH_KVM' (true|false)"
  # WireGuard M1 (all non-secret; the private key is generated on the stick):
  #   WG_ENDPOINT    hub, e.g. inr2.example.com (no port) — empty = feature off
  #   WG_PEER_PUBKEY hub's PUBLIC key (base64, 44 chars, '=' last)
  #   WG_TUNNET      tunnel /16 first two octets (default 10.66)
  #   WG_PORT        hub UDP port (default 51820)
  [ -n "$WG_ENDPOINT" ] || [ -z "$WG_PEER_PUBKEY" ] \
    || klh_die "WG_PEER_PUBKEY set but WG_ENDPOINT empty in $f — configure both or neither"
  if [ -n "$WG_ENDPOINT" ]; then
    printf '%s' "$WG_ENDPOINT" | grep -Eq '^[A-Za-z0-9._-]+(:[0-9]{1,5})?$' \
      || klh_die "invalid WG_ENDPOINT '$WG_ENDPOINT' (host or host:port)"
    printf '%s' "$WG_PEER_PUBKEY" | grep -Eq '^[A-Za-z0-9+/]{43}=$' \
      || klh_die "invalid WG_PEER_PUBKEY (want the hub's 44-char base64 public key from 'wg pubkey')"
    printf '%s' "$WG_TUNNET" | grep -Eq '^(10|172\.(1[6-9]|2[0-9]|3[01])|192\.168)\.[0-9]{1,3}$' \
      || klh_die "invalid WG_TUNNET '$WG_TUNNET' (want the first TWO octets of an RFC1918 /16, like 10.66)"
    printf '%s' "$WG_PORT" | grep -Eq '^[0-9]{1,5}$' || klh_die "invalid WG_PORT '$WG_PORT'"
    # optional: the hub's own tunnel address when it lives outside WG_TUNNET
    [ -z "$WG_HUB_ADDR" ] || printf '%s' "$WG_HUB_ADDR" | grep -Eq '^(10\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}|172\.(1[6-9]|2[0-9]|3[01])\.[0-9]{1,3}\.[0-9]{1,3}|192\.168\.[0-9]{1,3}\.[0-9]{1,3})(/32)?$' \
      || klh_die "invalid WG_HUB_ADDR '$WG_HUB_ADDR' (want an RFC1918 address like 10.99.0.1, optionally /32)"
  fi
  printf '%s' "$VMSTORE_BITLOCKER" | grep -Eq '^(off|try)$' \
    || klh_die "invalid VMSTORE_BITLOCKER '$VMSTORE_BITLOCKER' (off|try)"
  # TollGate mint fallback (non-secret; testnet mint by default): used when
  # a TollGate's advertisement carries no mints (found live 2026-10-24: the
  # house gateway's TollGate advertises no-reachable-mints while degraded —
  # the client refuses without a mint).
  : "${TG_MINT_URL:=https://testnut.cashu.space}"
  printf '%s' "$TG_MINT_URL" | grep -Eq '^https?://[A-Za-z0-9._:-]+(/[A-Za-z0-9._/-]*)?$' \
    || klh_die "invalid TG_MINT_URL '$TG_MINT_URL' (want http(s)://host[:port][/path])"
  # VM store on the stick's KLHCONFIG partition (runtime feature; nothing
  # is baked into the ISO by these — stick-conf.sh renders vm-store.conf
  # at flash time and flash.sh writes it next to headless-wifi.conf):
  klh_validate_bool "$VMSTORE_ENABLED"  || klh_die "invalid VMSTORE_ENABLED '$VMSTORE_ENABLED' (true|false)"
  case "$VMSTORE_PARTITION" in
    auto) ;;
    LABEL:*|PARTUUID:*) [ -n "${VMSTORE_PARTITION#*:}" ] || klh_die "invalid VMSTORE_PARTITION '$VMSTORE_PARTITION' (empty selector)" ;;
    /dev/*) ;;
    *) klh_die "invalid VMSTORE_PARTITION '$VMSTORE_PARTITION' (auto | LABEL:x | PARTUUID:x | /dev/sdXN)" ;;
  esac
  printf '%s' "$VMSTORE_DIR" | grep -Eq '^[A-Za-z0-9._-]{1,32}$' \
    || klh_die "invalid VMSTORE_DIR '$VMSTORE_DIR' (one Windows-legal path component, e.g. vms)"
  case "$VMSTORE_RESERVED_MB" in
    ''|*[!0-9]*) klh_die "invalid VMSTORE_RESERVED_MB '$VMSTORE_RESERVED_MB' (positive integer MB)" ;;
  esac
  printf '%s' "$VARIANT" | grep -Eq '^(minimal|default|light)$' \
    || klh_die "invalid VARIANT '$VARIANT' (minimal | default | light)"
  klh_validate_bool "$TORAM_ENTRY" || klh_die "invalid TORAM_ENTRY (true|false)"
  klh_validate_bool "$SSHD_WG_ONLY" || klh_die "invalid SSHD_WG_ONLY (true|false)"
  [ -n "${WIFI_PSK:-}" ] || klh_die "WIFI_PSK not set in $f"
}

# Warn (not fail) if the config file is readable by others.
klh_check_config_perms() {
  local f="$1"
  [ "$(stat -c '%a' "$f")" = "600" ] || \
    klh_warn "$f is mode $(stat -c '%a' "$f"); recommended: chmod 600 $f (it contains the Wi-Fi passphrase)"
}

# fetch_fips_deb — stage the pinned third-party payloads into live-build's
# config tree just before `lb build` runs (call site: build.sh, after the
# overlay staging step). Extracted verbatim from the inline block that
# commit b9edeed ("build.sh FIPS extraction") replaced with a call but
# never shipped — build #26 died rc=127 at the call site. Semantics kept:
#   - FIPS mesh daemon .deb ALWAYS stages (runtime stays dormant without
#     peer config; FIPS_ENABLED gates the wire, not the package).
#   - Rescue-channel cloudflared stages for the DEFAULT flavour only
#     (WITH_RESCUE; minimal keeps it out — docs/fips-optionality-and-rescue-channel.md).
#   - Both sha256-verified against the pins above; mismatch = deliberate
#     repin required, never a silent pass.
# POSIX-safe: build.sh is bash but common.sh stays sh-clean (SC30xx).
fetch_fips_deb() {
  _fde_deb="fips_${FIPS_VERSION}_amd64.deb"
  mkdir -p "$KLH_COMMON/packages.chroot"
  if [ -f "$REPO_DIR/build/pkg/$_fde_deb" ]; then
    install -m 0644 "$REPO_DIR/build/pkg/$_fde_deb" "$KLH_COMMON/packages.chroot/$_fde_deb"
  else
    klh_info "fetching FIPS $FIPS_VERSION (github release)"
    curl -fsSL "https://github.com/jmcorgan/fips/releases/download/v${FIPS_VERSION}/${_fde_deb}" \
        -o "$KLH_COMMON/packages.chroot/$_fde_deb" \
        || klh_die "FIPS $FIPS_VERSION download failed (pin in lib/common.sh)"
  fi
  _fde_sha=$(sha256sum "$KLH_COMMON/packages.chroot/$_fde_deb" | cut -d' ' -f1)
  [ "$_fde_sha" = "$FIPS_SHA256" ] \
    || klh_die "FIPS deb sha256 mismatch (got $_fde_sha, want $FIPS_SHA256) — update the pin deliberately"
  klh_ok "FIPS $FIPS_VERSION staged (sha256 verified)"

  if [ "$WITH_RESCUE" = true ]; then
    _fde_bin="$KLH_COMMON/includes.chroot/usr/local/bin/cloudflared"
    mkdir -p "$(dirname "$_fde_bin")"
    if curl -fsSL "https://github.com/cloudflare/cloudflared/releases/download/${CLOUDFLARED_VERSION}/cloudflared-linux-amd64" \
            -o "$_fde_bin"; then
      echo "$CLOUDFLARED_SHA256  $_fde_bin" | sha256sum --check --quiet \
          || klh_die "cloudflared $CLOUDFLARED_VERSION sha256 mismatch — repin in lib/common.sh"
      chmod 0755 "$_fde_bin"
      klh_ok "rescue channel: cloudflared $CLOUDFLARED_VERSION verified+installed"
    else
      klh_die "cloudflared $CLOUDFLARED_VERSION download failed — check network or pin"
    fi
  fi
}
