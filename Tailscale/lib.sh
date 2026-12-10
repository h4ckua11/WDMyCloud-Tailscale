#!/bin/sh
# Shared helpers for the Tailscale WD MyCloud package.
# Sourced (not executed) by install.sh and daemon.sh.
# Requires $APP_PATH to be set. Written for busybox ash / dash (POSIX sh).

# Overridable (environment) so the update logic can be tested against a local server.
PKG_BASE_URL="${PKG_BASE_URL:-https://pkgs.tailscale.com/stable}"
PKG_INDEX_URL="$PKG_BASE_URL/?mode=json"
# Roughly: downloaded .tgz + extracted binaries (+ the old binaries kept as backup).
MIN_FREE_KB=120000

# Login state and settings live OUTSIDE the app folder, because the WD installer
# deletes the app folder when the app is updated or reinstalled. remove.sh keeps this
# folder (and only purges it when no reinstall follows, i.e. a real uninstall).
DATA_DIR="$(dirname "$APP_PATH")/.Tailscale_data"
# All scratch/cache space lives on the data volume. The firmware root filesystem
# (/, /tmp, /home/root) is tiny and fills up when downloading ~40 MB archives.
STAGE_DIR="$APP_PATH/tmp"
CACHE_DIR="$APP_PATH/cache"
TS_BIN="$APP_PATH/tailscale"
TSD_BIN="$APP_PATH/tailscaled"
LOG_FILE="${LOG_FILE:-$DATA_DIR/tailscale.log}"

# Where this app's releases are published (checked for update notices in the UI).
APP_REPO="${APP_REPO:-h4ckua11/WDMyCloud-Tailscale}"
APP_RELEASE_API="${APP_RELEASE_API:-https://api.github.com/repos/$APP_REPO/releases/latest}"

log() {
    mkdir -p "$DATA_DIR" 2>/dev/null
    printf '%s: %s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$1" >> "$LOG_FILE"
}

# migrate_data -> create the persistent data folder and move the data of older
# versions (which lived inside the app folder) into it.
migrate_data() {
    mkdir -p "$DATA_DIR"
    chmod 755 "$DATA_DIR" 2>/dev/null
    _md_old="$APP_PATH/tailscale_lib"
    if [ -d "$_md_old" ] && [ ! -L "$_md_old" ] && [ ! -e "$DATA_DIR/tailscaled.state" ]; then
        if cp -a "$_md_old/." "$DATA_DIR/" 2>/dev/null; then
            rm -rf "$_md_old"
            log "Moved existing login data and settings to $DATA_DIR."
        fi
    fi
}

# run_with_timeout SECONDS CMD [ARGS...]
# Portable replacement for timeout(1), which is missing on some firmware.
run_with_timeout() {
    _rwt_t=$1
    shift
    "$@" &
    _rwt_p=$!
    ( sleep "$_rwt_t"; kill -9 "$_rwt_p" ) >/dev/null 2>&1 &
    _rwt_k=$!
    wait "$_rwt_p"
    _rwt_rc=$?
    kill "$_rwt_k" >/dev/null 2>&1
    return "$_rwt_rc"
}

# ---------------------------------------------------------------------------
# CPU architecture detection
# ---------------------------------------------------------------------------

# elf_arch FILE -> prints the Tailscale arch name (amd64, arm, arm64, 386, ...)
# the ELF file was built for.
# Return codes: 0 = arch printed, 1 = FILE is definitely not an ELF binary,
# 2 = cannot tell (no od/hexdump on this firmware, or an unknown CPU type).
elf_arch() {
    [ -r "$1" ] || return 1
    _ea_h=""
    if command -v od >/dev/null 2>&1; then
        _ea_h=$(dd if="$1" bs=1 count=20 2>/dev/null | od -An -tx1 2>/dev/null | tr -d ' \n' | tr 'A-F' 'a-f')
    fi
    if [ "${#_ea_h}" -lt 40 ] && command -v hexdump >/dev/null 2>&1; then
        _ea_h=$(dd if="$1" bs=1 count=20 2>/dev/null | hexdump -ve '1/1 "%.2x"' 2>/dev/null)
    fi
    case "$_ea_h" in
        7f454c46*) [ "${#_ea_h}" -ge 40 ] || return 2 ;;
        *)
            # No usable header tool (or unexpected output): a plain magic-number check
            # still tells "not an ELF file" apart from "cannot tell the architecture".
            [ "$(dd if="$1" bs=4 count=1 2>/dev/null)" = "$(printf '\177ELF')" ] && return 2
            return 1
            ;;
    esac
    _ea_class=$(printf '%s' "$_ea_h" | cut -c9-10)    # 01 = 32 bit, 02 = 64 bit
    _ea_data=$(printf '%s' "$_ea_h" | cut -c11-12)     # 01 = little, 02 = big endian
    if [ "$_ea_data" = "02" ]; then
        _ea_m=$(printf '%s' "$_ea_h" | cut -c37-40)
    else
        _ea_m="$(printf '%s' "$_ea_h" | cut -c39-40)$(printf '%s' "$_ea_h" | cut -c37-38)"
    fi
    case "$_ea_m" in
        0003) echo 386 ;;
        003e) [ "$_ea_class" = "02" ] && echo amd64 || echo 386 ;;
        0028) echo arm ;;
        00b7) echo arm64 ;;
        00f3) echo riscv64 ;;
        0008)
            if [ "$_ea_class" = "02" ]; then
                [ "$_ea_data" = "02" ] && echo mips64 || echo mips64le
            else
                [ "$_ea_data" = "02" ] && echo mips || echo mipsle
            fi
            ;;
        *) return 2 ;;
    esac
}

# detect_arch -> architecture of the *userland* (what binaries must be built for).
# Reads the ELF header of the system shell, because several WD models run a
# 32-bit userland on a 64-bit kernel, where `uname -m` would pick the wrong build.
detect_arch() {
    for _da_f in /bin/busybox /bin/sh /bin/ls; do
        _da_a=$(elf_arch "$_da_f") && [ -n "$_da_a" ] && { echo "$_da_a"; return 0; }
    done
    case "$(uname -m)" in
        x86_64|amd64)   echo amd64 ;;
        i?86)           echo 386 ;;
        aarch64|arm64)  echo arm64 ;;
        arm*)           echo arm ;;
        riscv64)        echo riscv64 ;;
        *) return 1 ;;
    esac
}

# binary_ok FILE -> 0 if FILE exists, matches this CPU and actually runs.
# On failure the reason is left in $BIN_ERR.
binary_ok() {
    BIN_ERR=""
    [ -f "$1" ] || { BIN_ERR="file is missing"; return 1; }
    [ -x "$1" ] || chmod 755 "$1" 2>/dev/null
    _bo_host=$(detect_arch)
    _bo_bin=$(elf_arch "$1")
    _bo_rc=$?
    if [ "$_bo_rc" -eq 1 ]; then
        BIN_ERR="not a valid executable (corrupt or incomplete download?)"
        return 1
    fi
    # rc 2 = the header cannot be inspected on this firmware: skip the CPU comparison,
    # the run test below still rejects binaries built for another CPU.
    if [ "$_bo_rc" -eq 0 ] && [ -n "$_bo_host" ] && [ "$_bo_bin" != "$_bo_host" ]; then
        BIN_ERR="built for '$_bo_bin' but this device needs '$_bo_host'"
        return 1
    fi
    run_with_timeout 20 "$1" --version >/dev/null 2>&1 || { BIN_ERR="does not run on this device"; return 1; }
    return 0
}

# ---------------------------------------------------------------------------
# Downloading
# ---------------------------------------------------------------------------

# fetch URL DEST -> download with whichever tool works. Certificate validation is
# tried first; it is only skipped as a last resort because many WD firmwares ship
# outdated CA bundles.
fetch() {
    rm -f "$2"
    if command -v wget >/dev/null 2>&1; then
        wget -q -T 30 -O "$2" "$1" >/dev/null 2>&1 && [ -s "$2" ] && return 0
        rm -f "$2"
    fi
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL --connect-timeout 20 --max-time 1800 -o "$2" "$1" >/dev/null 2>&1 && [ -s "$2" ] && return 0
        rm -f "$2"
    fi
    if command -v wget >/dev/null 2>&1; then
        wget -q -T 30 --no-check-certificate -O "$2" "$1" >/dev/null 2>&1 && [ -s "$2" ] && {
            log "Warning: downloaded $(basename "$2") without certificate validation (outdated CA store?)."
            return 0
        }
        rm -f "$2"
    fi
    if command -v curl >/dev/null 2>&1; then
        curl -fsSLk --connect-timeout 20 --max-time 1800 -o "$2" "$1" >/dev/null 2>&1 && [ -s "$2" ] && {
            log "Warning: downloaded $(basename "$2") without certificate validation (outdated CA store?)."
            return 0
        }
        rm -f "$2"
    fi
    return 1
}

free_kb() {
    df -k "$1" 2>/dev/null | tail -n 1 | awk '{print $(NF-2)}'
}

# Tailscale release used only when the package index cannot be fetched but the
# tarball itself can. The package version in apkg.rc is unrelated to this.
FALLBACK_TS_VERSION="1.106.4"

pinned_version() {
    echo "$FALLBACK_TS_VERSION"
}

# latest_tarball ARCH -> file name of the newest stable tarball for ARCH.
latest_tarball() {
    mkdir -p "$STAGE_DIR"
    fetch "$PKG_INDEX_URL" "$STAGE_DIR/index.json" || return 1
    _lt=$(sed -n 's/.*"'"$1"'": *"\(tailscale_[^"]*\.tgz\)".*/\1/p' "$STAGE_DIR/index.json" | head -n 1)
    rm -f "$STAGE_DIR/index.json"
    [ -n "$_lt" ] && echo "$_lt"
}

tarball_version() {
    printf '%s\n' "$1" | sed 's/^tailscale_\(.*\)_[a-z0-9]*\.tgz$/\1/'
}

current_version() {
    [ -x "$TS_BIN" ] || return 1
    run_with_timeout 20 "$TS_BIN" --version 2>/dev/null | head -n 1 | tr -d '[:space:]'
}

# ---------------------------------------------------------------------------
# Installing / replacing binaries
# ---------------------------------------------------------------------------

# install_binaries TARBALL
# Downloads, verifies and validates the new binaries in $STAGE_DIR and only then
# swaps them in. The previous binaries are kept as *.bak until commit_binaries is
# called, so a bad update can be undone with rollback_binaries.
# Nothing is touched on failure.
install_binaries() {
    _ib_tb=$1
    _ib_arch=$(detect_arch) || { log "Cannot determine the CPU architecture (uname -m: $(uname -m))."; return 1; }

    rm -rf "$STAGE_DIR"
    mkdir -p "$STAGE_DIR" || { log "Cannot create $STAGE_DIR."; return 1; }

    _ib_free=$(free_kb "$STAGE_DIR")
    if [ -n "$_ib_free" ] && [ "$_ib_free" -lt "$MIN_FREE_KB" ] 2>/dev/null; then
        log "Not enough free space on the data volume: $((_ib_free / 1024)) MB free, $((MIN_FREE_KB / 1024)) MB needed."
        rm -rf "$STAGE_DIR"
        return 1
    fi

    log "Downloading $_ib_tb ..."
    if ! fetch "$PKG_BASE_URL/$_ib_tb" "$STAGE_DIR/pkg.tgz"; then
        log "Download of $_ib_tb failed (no internet, DNS problem or file not found)."
        rm -rf "$STAGE_DIR"
        return 1
    fi

    # Integrity check (skipped, with a note, if no checksum tool or no .sha256 available).
    if command -v sha256sum >/dev/null 2>&1 && fetch "$PKG_BASE_URL/$_ib_tb.sha256" "$STAGE_DIR/pkg.sha256"; then
        _ib_want=$(awk '{print $1; exit}' "$STAGE_DIR/pkg.sha256")
        _ib_got=$(sha256sum "$STAGE_DIR/pkg.tgz" | awk '{print $1}')
        if [ -n "$_ib_want" ] && [ "$_ib_want" != "$_ib_got" ]; then
            log "Checksum mismatch for $_ib_tb (corrupt download); aborting."
            rm -rf "$STAGE_DIR"
            return 1
        fi
    else
        log "Note: checksum verification skipped."
    fi

    _ib_list=$(tar tzf "$STAGE_DIR/pkg.tgz" 2>/dev/null)
    _ib_m_ts=$(printf '%s\n' "$_ib_list" | grep -E '(^|/)tailscale$' | head -n 1)
    _ib_m_tsd=$(printf '%s\n' "$_ib_list" | grep -E '(^|/)tailscaled$' | head -n 1)
    if [ -z "$_ib_m_ts" ] || [ -z "$_ib_m_tsd" ]; then
        log "The downloaded archive is unreadable or incomplete."
        rm -rf "$STAGE_DIR"
        return 1
    fi

    # Extract just the two binaries.
    if ! tar xzf "$STAGE_DIR/pkg.tgz" -C "$STAGE_DIR" "$_ib_m_ts" "$_ib_m_tsd" 2>/dev/null; then
        log "Extracting the archive failed (disk full?)."
        rm -rf "$STAGE_DIR"
        return 1
    fi
    rm -f "$STAGE_DIR/pkg.tgz" "$STAGE_DIR/pkg.sha256"

    _ib_new_ts="$STAGE_DIR/$_ib_m_ts"
    _ib_new_tsd="$STAGE_DIR/$_ib_m_tsd"
    chmod 755 "$_ib_new_ts" "$_ib_new_tsd" 2>/dev/null

    for _ib_f in "$_ib_new_ts" "$_ib_new_tsd"; do
        if ! binary_ok "$_ib_f"; then
            log "Downloaded $(basename "$_ib_f") is unusable: $BIN_ERR."
            rm -rf "$STAGE_DIR"
            return 1
        fi
    done

    # Swap in (rename on the same filesystem; works even while tailscaled runs).
    for _ib_n in tailscale tailscaled; do
        rm -f "$APP_PATH/$_ib_n.bak"
        [ -f "$APP_PATH/$_ib_n" ] && mv -f "$APP_PATH/$_ib_n" "$APP_PATH/$_ib_n.bak"
    done
    if mv -f "$_ib_new_ts" "$APP_PATH/tailscale" && mv -f "$_ib_new_tsd" "$APP_PATH/tailscaled"; then
        rm -rf "$STAGE_DIR"
        return 0
    fi
    log "Replacing the binaries failed; restoring the previous ones."
    rollback_binaries
    rm -rf "$STAGE_DIR"
    return 1
}

rollback_binaries() {
    for _rb_n in tailscale tailscaled; do
        if [ -f "$APP_PATH/$_rb_n.bak" ]; then
            mv -f "$APP_PATH/$_rb_n.bak" "$APP_PATH/$_rb_n"
        fi
    done
}

commit_binaries() {
    rm -f "$APP_PATH/tailscale.bak" "$APP_PATH/tailscaled.bak"
}

# ensure_binaries -> 0 if both binaries are present, match this CPU and run.
# Otherwise tries to download the right ones (self-repair).
ensure_binaries() {
    for _eb_n in tailscale tailscaled; do
        [ -f "$APP_PATH/$_eb_n" ] || [ ! -f "$APP_PATH/$_eb_n.bak" ] || mv -f "$APP_PATH/$_eb_n.bak" "$APP_PATH/$_eb_n"
    done

    _eb_bad=0
    for _eb_f in "$TS_BIN" "$TSD_BIN"; do
        if ! binary_ok "$_eb_f"; then
            log "$(basename "$_eb_f"): $BIN_ERR."
            _eb_bad=1
        fi
    done
    [ "$_eb_bad" -eq 0 ] && return 0

    _eb_arch=$(detect_arch) || { log "Unsupported CPU architecture (uname -m: $(uname -m))."; return 1; }
    # If the CPU type came from `uname` (no readable ELF header), a 64-bit kernel may
    # run a 32-bit userland: also try the 32-bit build when the 64-bit one will not run.
    _eb_cands="$_eb_arch"
    case "$_eb_arch" in
        arm64) _eb_cands="arm64 arm" ;;
        amd64) _eb_cands="amd64 386" ;;
    esac
    for _eb_a in $_eb_cands; do
        log "Fetching the Tailscale build for this device ($_eb_a)..."
        _eb_tb=$(latest_tarball "$_eb_a")
        if [ -z "$_eb_tb" ]; then
            _eb_v=$(pinned_version)
            log "Cannot reach the package index; falling back to version $_eb_v."
            _eb_tb="tailscale_${_eb_v}_${_eb_a}.tgz"
        fi
        if install_binaries "$_eb_tb"; then
            commit_binaries
            log "Installed Tailscale $(current_version) for $_eb_a."
            return 0
        fi
    done
    return 1
}

# ---------------------------------------------------------------------------
# Update notice for this app (not Tailscale itself)
# ---------------------------------------------------------------------------

# app_version -> version of this package (from apkg.xml, generated from apkg.rc).
app_version() {
    sed -n 's/.*<version>\(.*\)<\/version>.*/\1/p' "$APP_PATH/apkg.xml" 2>/dev/null | head -n 1 | tr -d '[:space:]'
}

# ver_gt A B -> 0 if version A is newer than B (numeric, up to 4 dotted parts).
ver_gt() {
    _vg_i=1
    while [ "$_vg_i" -le 4 ]; do
        _vg_x=$(printf '%s' "$1" | cut -d. -f"$_vg_i")
        _vg_y=$(printf '%s' "$2" | cut -d. -f"$_vg_i")
        _vg_x=${_vg_x%%[!0-9]*}
        _vg_y=${_vg_y%%[!0-9]*}
        _vg_x=${_vg_x:-0}
        _vg_y=${_vg_y:-0}
        [ "$_vg_x" -gt "$_vg_y" ] && return 0
        [ "$_vg_x" -lt "$_vg_y" ] && return 1
        _vg_i=$((_vg_i + 1))
    done
    return 1
}

# check_app_update -> compares the latest GitHub release with the installed version.
# Writes the new tag to $DATA_DIR/app_update (removes the file when up to date) and
# the time of the check to $DATA_DIR/app_update_checked. Returns 1 if GitHub is unreachable.
check_app_update() {
    mkdir -p "$CACHE_DIR" "$DATA_DIR"
    _cu_file="$CACHE_DIR/release.json"
    if ! fetch "$APP_RELEASE_API" "$_cu_file"; then
        rm -f "$_cu_file"
        return 1
    fi
    _cu_tag=$(sed -n 's/.*"tag_name": *"\([^"]*\)".*/\1/p' "$_cu_file" | head -n 1)
    rm -f "$_cu_file"
    date +%s > "$DATA_DIR/app_update_checked"
    # Only accept tag names that are safe to show and put in a URL.
    if ! printf '%s\n' "$_cu_tag" | grep -Eq '^v?[0-9][0-9A-Za-z._-]{0,30}$'; then
        rm -f "$DATA_DIR/app_update"
        return 1
    fi
    _cu_cur=$(app_version)
    if [ -n "$_cu_cur" ] && ver_gt "${_cu_tag#v}" "$_cu_cur"; then
        if [ "$(cat "$DATA_DIR/app_update" 2>/dev/null)" != "$_cu_tag" ]; then
            log "A new version of this app is available: $_cu_tag (installed: $_cu_cur)."
        fi
        echo "$_cu_tag" > "$DATA_DIR/app_update"
    else
        rm -f "$DATA_DIR/app_update"
    fi
    return 0
}
