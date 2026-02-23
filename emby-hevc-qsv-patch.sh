#!/bin/bash
#
# ══════════════════════════════════════════════════════════════════════════════
#  Emby HEVC QSV Bitrate Cap Patch
# ══════════════════════════════════════════════════════════════════════════════
#
#  PROBLEM:
#    Emby misreads the Intel QSV runtime's HEVC encoder capability,
#    interpreting HEVC Level 5.1 as a hard 40,000 kbps (39 Mbps) bitrate cap.
#    When content exceeds this, Emby falls back to software libx265 encoding,
#    which pins all CPU cores — even though the GPU handles 100+ Mbps fine.
#
#    This affects ALL Intel QSV devices (iGPU and Arc dGPU alike).
#    The Intel driver (libmfx-gen / vpl-gpu-rt) actually reports Level 6.2
#    High Tier in its source code, but the MFX runtime returns Level 5.1
#    for the encoding query, and Emby.Media.Model.dll maps that to 39 Mbps.
#
#  FIX:
#    A 2-byte hex patch to Emby.Media.Model.dll that changes the
#    MaxBitRateK attribute on the HevcLevel51 enum from 40,000 to 160,000.
#    This raises the cap from 39 Mbps to 156 Mbps, matching the hardware's
#    actual capability.
#
#  SAFETY:
#    - Backs up the original DLL before every patch
#    - Verifies the match is in the HEVC level enum by checking neighbors
#    - Detects if already patched (safe to re-run)
#    - Can revert any time with --revert
#    - File size is verified unchanged after patching
#    - Works across Emby updates (re-run after updating)
#
#  REQUIREMENTS:
#    - Perl 5.10+ on the Docker host (standard on most Linux distros)
#    - Docker CLI access
#    - Intel QSV hardware (iGPU or Arc GPU)
#
#  USAGE:
#    bash emby-hevc-qsv-patch.sh                          # Apply patch
#    bash emby-hevc-qsv-patch.sh --check                  # Check status
#    bash emby-hevc-qsv-patch.sh --revert                 # Undo patch
#    bash emby-hevc-qsv-patch.sh --container MyEmby       # Custom container name
#
#  TESTED ON:
#    - Emby 4.9.x on Docker (emby/embyserver:latest)
#    - Intel Arc A380 (DG2)
#    - Intel i5-13600K UHD 770 (iGPU)
#    - Unraid 7.x, but should work on any Docker host
#
#  AFTER PATCHING:
#    1. Enable HEVC encoding in Emby:
#       Settings → Transcoding → "Enable HEVC Encoding" → check it
#    2. Restart Emby (the script does this automatically)
#    3. Verify in Emby dashboard → Hardware Detection log:
#       HEVC encoder MaxBitRate should show "156 Mbit/s" instead of "39 Mbit/s"
#
#  BUG REPORT:
#    https://emby.media/community/index.php?/topic/XXXXX
#
# ══════════════════════════════════════════════════════════════════════════════

set -uo pipefail

# ─── Configuration ──────────────────────────────────────────────────────────────
#
# Override these via command-line flags or by editing here.
#
CONTAINER="${EMBY_CONTAINER:-embyserver}"   # Docker container name
DLL_PATH="/system/Emby.Media.Model.dll"    # Path inside the container
WORK_DIR=""                                # Auto-detected below
TEMP_DLL="/tmp/Emby.Media.Model.dll.patching.$$"

# Parse arguments
ACTION="patch"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --check|-c|check|status)   ACTION="check";   shift ;;
        --revert|-r|revert|undo)   ACTION="revert";  shift ;;
        --help|-h|help)            ACTION="help";     shift ;;
        --container)               CONTAINER="$2";    shift 2 ;;
        --patch|-p|patch|apply)    ACTION="patch";    shift ;;
        *)
            echo "Unknown option: $1 (try --help)"
            exit 1
            ;;
    esac
done

# Auto-detect work directory (prefer /mnt/user/appdata, fall back to script dir)
if [ -z "$WORK_DIR" ]; then
    if [ -d "/mnt/user/appdata" ]; then
        WORK_DIR="/mnt/user/appdata/emby-patches"
    else
        WORK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    fi
fi

BACKUP_DLL="${WORK_DIR}/Emby.Media.Model.dll.pre-patch"
VERSION_FILE="${WORK_DIR}/patch-info.txt"

# ─── Output helpers ─────────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; BOLD='\033[1m'; NC='\033[0m'

info()    { echo -e "${BLUE}[INFO]${NC}  $*"; }
ok()      { echo -e "${GREEN}[ OK ]${NC}  $*"; }
warn()    { echo -e "${YELLOW}[WARN]${NC}  $*"; }
fail()    { echo -e "${RED}[FAIL]${NC}  $*"; }
step()    { echo -e "\n${BOLD}── Step $1: $2 ──${NC}"; }
divider() { echo -e "\n${BOLD}$(printf '═%.0s' {1..60})${NC}"; }

# ─── Cleanup on exit ───────────────────────────────────────────────────────────
cleanup() { rm -f "$TEMP_DLL"; }
trap cleanup EXIT

# ─── Pre-flight checks ─────────────────────────────────────────────────────────
preflight() {
    local errors=0

    if ! command -v docker &>/dev/null; then
        fail "Docker not found. Run this on the Docker host (not inside a container)."
        ((errors++))
    fi

    if ! docker inspect "$CONTAINER" &>/dev/null 2>&1; then
        fail "Container '${CONTAINER}' not found."
        echo ""
        echo "     Available containers:"
        docker ps --format '       {{.Names}}' 2>/dev/null | head -10
        echo ""
        echo "     Use: bash $0 --container <name>"
        ((errors++))
        return $errors
    fi

    local state
    state=$(docker inspect --format='{{.State.Status}}' "$CONTAINER" 2>/dev/null)
    if [ "$state" != "running" ]; then
        fail "Container '${CONTAINER}' is '${state}', not running."
        echo "     Start it first: docker start ${CONTAINER}"
        ((errors++))
    fi

    if ! command -v perl &>/dev/null; then
        fail "Perl not found. Install it with your package manager."
        echo "     Ubuntu/Debian: apt install perl"
        echo "     Unraid: installpkg perl (or install Nerd Pack plugin)"
        ((errors++))
    fi

    if [ ! -d "$WORK_DIR" ]; then
        mkdir -p "$WORK_DIR" 2>/dev/null || {
            fail "Cannot create work directory: ${WORK_DIR}"
            ((errors++))
        }
    fi

    return $errors
}

# ─── Perl patcher (shared logic) ──────────────────────────────────────────────
#
# Returns structured output: STATUS:xxx|KEY:val|KEY:val
# Exit codes: 0=success/already patched, 1=error, 2=unpatched (for --check)
#
run_patcher() {
    local file="$1"
    local mode="$2"  # "patch" or "check"

    perl -e '
        use strict;
        use warnings;

        my ($file, $mode) = @ARGV;

        open(my $fh, "<:raw", $file) or die "Cannot open $file: $!";
        my $data = do { local $/; <$fh> };
        close($fh);

        # IEEE 754 doubles computed by Perl (correct on any platform)
        my $original     = pack("d", 40000.0);   # HEVC Level 5.1 default
        my $patched_val  = pack("d", 160000.0);  # Our raised cap
        my $level40      = pack("d", 20000.0);   # Neighbor: HEVC Level 4.0
        my $level50      = pack("d", 25000.0);   # Neighbor: HEVC Level 5.0
        my $level52      = pack("d", 60000.0);   # Neighbor: HEVC Level 5.2

        my $pos_orig = index($data, $original);
        my $pos_patched = index($data, $patched_val);

        # ── Check mode ──
        if ($mode eq "check") {
            if ($pos_patched >= 0) {
                printf "STATUS:PATCHED|OFFSET:0x%x\n", $pos_patched;
                exit 0;
            } elsif ($pos_orig >= 0) {
                printf "STATUS:UNPATCHED|OFFSET:0x%x\n", $pos_orig;
                exit 2;
            } else {
                print "STATUS:UNKNOWN\n";
                exit 1;
            }
        }

        # ── Patch mode ──
        if ($pos_orig == -1) {
            if ($pos_patched >= 0) {
                printf "STATUS:ALREADY_PATCHED|OFFSET:0x%x\n", $pos_patched;
                exit 0;
            }
            print "STATUS:NOT_FOUND\n";
            exit 1;
        }

        # Safety: verify nearby HEVC level values (within 512 bytes)
        my $start = ($pos_orig > 512) ? $pos_orig - 512 : 0;
        my $len = (($pos_orig + 512) > length($data)) ? length($data) - $start : ($pos_orig + 512 - $start);
        my $region = substr($data, $start, $len);

        my $neighbors = 0;
        my @found;
        for (["4.0", $level40], ["5.0", $level50], ["5.2", $level52]) {
            if (index($region, $_->[1]) >= 0) {
                $neighbors++;
                push @found, "Level $_->[0]";
            }
        }

        if ($neighbors < 2) {
            printf "STATUS:CONTEXT_FAIL|NEIGHBORS:%d|FOUND:%s\n",
                $neighbors, join(",", @found) || "none";
            exit 1;
        }

        # Uniqueness check
        my $second = index($data, $original, $pos_orig + 1);
        if ($second >= 0) {
            printf "STATUS:MULTIPLE|POS1:0x%x|POS2:0x%x\n", $pos_orig, $second;
            exit 1;
        }

        # Apply patch
        substr($data, $pos_orig, 8) = $patched_val;

        # Count changed bytes
        my @old = unpack("C8", $original);
        my @new = unpack("C8", $patched_val);
        my $changed = 0;
        $changed += ($old[$_] != $new[$_]) for 0..7;

        open($fh, ">:raw", $file) or die "Cannot write $file: $!";
        print $fh $data;
        close($fh);

        printf "STATUS:PATCHED|OFFSET:0x%x|BYTES:%d|NEIGHBORS:%s\n",
            $pos_orig, $changed, join(",", @found);
        exit 0;
    ' "$file" "$mode" 2>&1
}

# ─── Check status ──────────────────────────────────────────────────────────────
do_check() {
    divider
    echo -e "${BOLD}  Emby HEVC QSV Cap — Status Check${NC}"
    divider

    if ! preflight; then return 1; fi

    info "Container: ${CONTAINER}"
    info "Extracting DLL..."

    if ! docker cp "${CONTAINER}:${DLL_PATH}" "$TEMP_DLL" 2>/dev/null; then
        fail "Could not extract DLL from container."
        return 1
    fi

    local output
    output=$(run_patcher "$TEMP_DLL" "check")
    local rc=$?
    local status
    status=$(echo "$output" | grep -o 'STATUS:[A-Z_]*' | cut -d: -f2)

    case "$status" in
        PATCHED)
            ok "Patch is ACTIVE. HEVC QSV cap = 156 Mbps."
            ;;
        UNPATCHED)
            warn "Patch is NOT active. HEVC QSV cap = 39 Mbps (Emby default)."
            echo "     Run: bash $0 --container ${CONTAINER}"
            ;;
        *)
            fail "Could not determine status. DLL format may have changed."
            ;;
    esac

    if [ -f "$VERSION_FILE" ]; then
        info "Last patch: $(cat "$VERSION_FILE")"
    fi

    if [ -f "$BACKUP_DLL" ]; then
        ok "Backup exists at ${BACKUP_DLL}"
    fi

    return 0
}

# ─── Revert ────────────────────────────────────────────────────────────────────
do_revert() {
    divider
    echo -e "${BOLD}  Emby HEVC QSV Cap — Revert${NC}"
    divider

    if ! preflight; then return 1; fi

    if [ ! -f "$BACKUP_DLL" ]; then
        fail "No backup found at ${BACKUP_DLL}"
        echo ""
        echo "     If the container was updated/recreated since patching,"
        echo "     the original DLL is already restored (it's in the image layer)."
        echo "     You can verify with: bash $0 --check --container ${CONTAINER}"
        return 1
    fi

    step 1 "Validating backup"
    local backup_size
    backup_size=$(stat -c%s "$BACKUP_DLL" 2>/dev/null || stat -f%z "$BACKUP_DLL" 2>/dev/null || echo 0)
    if [ "$backup_size" -lt 50000 ]; then
        fail "Backup is only ${backup_size} bytes — too small. Not restoring."
        return 1
    fi

    # Verify backup is actually unpatched
    local check_output
    check_output=$(run_patcher "$BACKUP_DLL" "check" 2>&1)
    local check_status
    check_status=$(echo "$check_output" | grep -o 'STATUS:[A-Z_]*' | cut -d: -f2)
    if [ "$check_status" = "PATCHED" ]; then
        warn "Backup file appears to ALSO be patched. This shouldn't happen."
        echo "     If you want a clean DLL, recreate the container from the image."
        return 1
    fi
    ok "Backup is valid (${backup_size} bytes, unpatched)"

    step 2 "Restoring original DLL"
    if ! docker cp "$BACKUP_DLL" "${CONTAINER}:${DLL_PATH}"; then
        fail "Could not copy into container. Is it running?"
        return 1
    fi
    ok "Restored"

    step 3 "Restarting container"
    docker restart "$CONTAINER" >/dev/null 2>&1 || {
        fail "Restart failed. Try: docker restart ${CONTAINER}"
        return 1
    }
    ok "Restarting..."

    step 4 "Waiting for Emby"
    sleep 10
    ok "Give Emby 30-60 seconds to fully load."

    divider
    ok "Reverted. HEVC cap is back to 39 Mbps."
    echo "     To re-apply: bash $0 --container ${CONTAINER}"
    divider
}

# ─── Apply patch ───────────────────────────────────────────────────────────────
do_patch() {
    divider
    echo -e "${BOLD}  Emby HEVC QSV Bitrate Cap Patch${NC}"
    echo -e "  Raising HEVC Level 5.1 cap: 39 Mbps → 156 Mbps"
    divider

    # ── Pre-flight ──
    step 1 "Pre-flight checks"
    if ! preflight; then
        fail "Fix the issues above and re-run."
        return 1
    fi
    ok "All checks passed"
    info "Container: ${CONTAINER}"

    # ── Extract ──
    step 2 "Extracting DLL from container"
    if ! docker cp "${CONTAINER}:${DLL_PATH}" "$TEMP_DLL" 2>/dev/null; then
        fail "Could not extract ${DLL_PATH}"
        echo ""
        echo "     Possible causes:"
        echo "     - Container is not running (check: docker ps)"
        echo "     - DLL path changed in a new Emby version"
        echo "     - Permissions issue"
        return 1
    fi
    local dll_size
    dll_size=$(stat -c%s "$TEMP_DLL" 2>/dev/null || stat -f%z "$TEMP_DLL" 2>/dev/null || echo 0)
    if [ "$dll_size" -lt 50000 ]; then
        fail "DLL is only ${dll_size} bytes — too small. Something is wrong."
        return 1
    fi
    ok "Extracted (${dll_size} bytes)"

    # ── Backup ──
    step 3 "Creating backup"
    cp "$TEMP_DLL" "$BACKUP_DLL"
    ok "Saved to ${BACKUP_DLL}"

    # ── Patch ──
    step 4 "Analyzing and patching"
    local output
    output=$(run_patcher "$TEMP_DLL" "patch")
    local rc=$?
    local status
    status=$(echo "$output" | grep -o 'STATUS:[A-Z_]*' | cut -d: -f2)

    case "$status" in
        ALREADY_PATCHED)
            ok "Already patched! Nothing to do."
            info "The DLL in the container already has the 156 Mbps cap."
            return 0
            ;;
        NOT_FOUND)
            fail "Could not find the HEVC Level 5.1 bitrate value (40000.0) in the DLL."
            echo ""
            echo "     This may mean Emby changed their assembly format."
            echo "     No changes were made to the container."
            echo ""
            echo "     Please report this at the gist/issue page with your Emby version."
            return 1
            ;;
        CONTEXT_FAIL)
            local neighbors
            neighbors=$(echo "$output" | grep -o 'NEIGHBORS:[0-9]*' | cut -d: -f2)
            fail "Found a 40000.0 value, but couldn't confirm it's the HEVC level enum."
            echo ""
            echo "     Safety check: expected at least 2 neighboring HEVC level values"
            echo "     (Level 4.0, Level 5.0, Level 5.2) within 512 bytes."
            echo "     Only found ${neighbors:-0}."
            echo ""
            echo "     This is a safety precaution to avoid patching the wrong value."
            echo "     No changes were made."
            return 1
            ;;
        MULTIPLE)
            fail "Found multiple matches for the 40000.0 value."
            echo ""
            echo "     Can't safely determine which one is the HEVC level."
            echo "     No changes were made."
            return 1
            ;;
        PATCHED)
            local offset bytes neighbors
            offset=$(echo "$output" | grep -oP 'OFFSET:\K0x[0-9a-f]+' || echo "?")
            bytes=$(echo "$output" | grep -oP 'BYTES:\K[0-9]+' || echo "?")
            neighbors=$(echo "$output" | grep -oP 'NEIGHBORS:\K[^|]+' || echo "?")
            ok "Patched at offset ${offset}"
            info "Bytes changed: ${bytes}"
            info "Verified neighbors: ${neighbors}"
            ;;
        *)
            fail "Unexpected patcher output: ${output}"
            return 1
            ;;
    esac

    # ── Verify ──
    step 5 "Verifying patch"
    local new_size
    new_size=$(stat -c%s "$TEMP_DLL" 2>/dev/null || stat -f%z "$TEMP_DLL" 2>/dev/null || echo 0)
    if [ "$new_size" != "$dll_size" ]; then
        fail "File size changed (${dll_size} → ${new_size})! Aborting."
        echo "     No changes made to the container."
        return 1
    fi
    ok "File size unchanged"

    local verify
    verify=$(run_patcher "$TEMP_DLL" "check")
    local verify_status
    verify_status=$(echo "$verify" | grep -o 'STATUS:[A-Z_]*' | cut -d: -f2)
    if [ "$verify_status" != "PATCHED" ]; then
        fail "Post-patch verification failed! Not applying."
        return 1
    fi
    ok "Patch verified"

    # ── Apply ──
    step 6 "Applying to container"
    if ! docker cp "$TEMP_DLL" "${CONTAINER}:${DLL_PATH}"; then
        fail "Could not copy patched DLL into container."
        echo "     Try restarting the container and re-running this script."
        return 1
    fi
    ok "Patched DLL applied"

    # Save patch info
    echo "Patched $(date '+%Y-%m-%d %H:%M:%S') | Container: ${CONTAINER}" > "$VERSION_FILE"

    # ── Restart ──
    step 7 "Restarting container"
    docker restart "$CONTAINER" >/dev/null 2>&1 || {
        warn "Auto-restart failed. Restart manually: docker restart ${CONTAINER}"
    }
    ok "Container restarting..."

    step 8 "Waiting for Emby"
    local waited=0
    while [ $waited -lt 90 ]; do
        # Try common Emby ports
        for port in 8096 8920; do
            if curl -sf "http://localhost:${port}/emby/System/Ping" &>/dev/null; then
                ok "Emby is up! (port ${port})"
                waited=999
                break
            fi
        done
        [ $waited -ge 90 ] && break
        sleep 3
        ((waited+=3))
        printf "\r     Waiting... (%d/90s)" "$waited"
    done
    echo ""
    if [ $waited -lt 999 ] && [ $waited -ge 90 ]; then
        warn "Emby didn't respond within 90 seconds."
        echo "     It may still be loading. The patch IS applied."
    fi

    # ── Summary ──
    divider
    echo ""
    ok "HEVC QSV encoder cap: 39 Mbps → 156 Mbps"
    echo ""
    echo -e "  ${BOLD}What this does:${NC}"
    echo "    Changes HEVC Level 5.1 MaxBitRateK from 40,000 to 160,000 in"
    echo "    Emby.Media.Model.dll. This prevents Emby from rejecting the"
    echo "    hevc_qsv hardware encoder for content above 39 Mbps and"
    echo "    falling back to software libx265 (which hammers the CPU)."
    echo ""
    echo -e "  ${BOLD}Don't forget:${NC}"
    echo "    Enable HEVC encoding in Emby if not already:"
    echo "    Settings → Transcoding → Enable HEVC Encoding"
    echo ""
    echo -e "  ${BOLD}Verify it worked:${NC}"
    echo "    Check Hardware Detection log in Emby dashboard."
    echo "    HEVC encoder should show 'MaxBitRate: 156 Mbit/s' (was 39)."
    echo ""
    echo -e "  ${BOLD}After Emby updates:${NC}"
    echo "    Re-run this script. It re-patches the new DLL."
    echo ""
    echo -e "  ${BOLD}Commands:${NC}"
    echo "    Check:  bash $0 --check --container ${CONTAINER}"
    echo "    Revert: bash $0 --revert --container ${CONTAINER}"
    divider
}

# ─── Help ──────────────────────────────────────────────────────────────────────
do_help() {
    echo "Emby HEVC QSV Bitrate Cap Patch"
    echo ""
    echo "Fixes Emby's 39 Mbps cap on Intel QSV HEVC encoding by patching"
    echo "Emby.Media.Model.dll to raise the HEVC Level 5.1 bitrate limit"
    echo "from 40,000 kbps to 160,000 kbps."
    echo ""
    echo "Usage:"
    echo "  bash $0                              Apply the patch"
    echo "  bash $0 --check                      Check if patch is active"
    echo "  bash $0 --revert                     Undo the patch"
    echo "  bash $0 --container <name>           Specify container name"
    echo "  bash $0 --help                       Show this help"
    echo ""
    echo "Examples:"
    echo "  bash $0 --container embyserver       # Default Emby container"
    echo "  bash $0 --container AnsibleMedia     # Custom container name"
    echo ""
    echo "Environment:"
    echo "  EMBY_CONTAINER=<name>                Override default container name"
    echo ""
    echo "After patching, enable HEVC encoding in Emby:"
    echo "  Settings → Transcoding → Enable HEVC Encoding"
}

# ─── Main ──────────────────────────────────────────────────────────────────────
case "$ACTION" in
    patch)   do_patch  ;;
    check)   do_check  ;;
    revert)  do_revert ;;
    help)    do_help   ;;
esac
