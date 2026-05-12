#!/usr/bin/env bash
#
# archive_logs.sh - Safe log archival for TB-scale log and data files.
#
# Guarantees:
#   1. Source files are NEVER deleted until the archive is verified.
#   2. Every operation (success or failure) is recorded in a manifest.
#   3. Handles files of any size via streaming compression.
#
# Usage:
#   archive_logs.sh [OPTIONS] <source_dir> <archive_dir>
#
# Options:
#   -p, --pattern     Glob pattern for files to archive (default: "*.log")
#   -c, --compress    Compression: gzip|zstd|none (default: gzip)
#   -r, --retain      Days to keep source after verified archive (default: 0 = delete immediately)
#   -n, --dry-run     Show what would be archived without doing it
#   -j, --jobs        Parallel compression jobs (default: 1)
#   -m, --min-age     Only archive files older than N days (default: 0)
#   --manifest-dir    Directory for manifest files (default: <archive_dir>/.manifests)
#   --no-delete       Archive only; never delete source files
#   --max-retries     Max retries on failure (default: 3)
#   -h, --help        Show this help message

set -euo pipefail

readonly VERSION="1.0.0"
SCRIPT_NAME=""
SCRIPT_NAME="$(basename "$0")"
readonly SCRIPT_NAME
RUN_ID=""
RUN_ID="$(date -u +%Y%m%dT%H%M%SZ)-$$"
readonly RUN_ID

# Defaults
PATTERN="*.log"
COMPRESS="gzip"
RETAIN_DAYS=0
DRY_RUN=false
JOBS=1
MIN_AGE_DAYS=0
MANIFEST_DIR=""
NO_DELETE=false
MAX_RETRIES=3
SOURCE_DIR=""
ARCHIVE_DIR=""

# Counters
COUNT_SUCCESS=0
COUNT_FAIL=0
COUNT_SKIP=0
TOTAL_BYTES_ARCHIVED=0

# --- Logging ---

log() {
    local level="$1"; shift
    printf '%s [%s] [%s] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$level" "$RUN_ID" "$*" >&2
}

log_info()  { log "INFO"  "$@"; }
log_warn()  { log "WARN"  "$@"; }
log_error() { log "ERROR" "$@"; }

# --- Usage ---

usage() {
    sed -n '/^# Usage:/,/^$/p' "$0" | sed 's/^# \?//'
    echo ""
    sed -n '/^# Options:/,/^[^#]/p' "$0" | sed 's/^# \?//'
    exit 0
}

# --- Argument parsing ---

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -p|--pattern)      PATTERN="$2";       shift 2 ;;
            -c|--compress)     COMPRESS="$2";       shift 2 ;;
            -r|--retain)       RETAIN_DAYS="$2";    shift 2 ;;
            -n|--dry-run)      DRY_RUN=true;        shift   ;;
            -j|--jobs)         JOBS="$2";           shift 2 ;;
            -m|--min-age)      MIN_AGE_DAYS="$2";   shift 2 ;;
            --manifest-dir)    MANIFEST_DIR="$2";   shift 2 ;;
            --no-delete)       NO_DELETE=true;       shift   ;;
            --max-retries)     MAX_RETRIES="$2";    shift 2 ;;
            -h|--help)         usage ;;
            -*)                log_error "Unknown option: $1"; exit 1 ;;
            *)
                if [[ -z "$SOURCE_DIR" ]]; then
                    SOURCE_DIR="$1"
                elif [[ -z "$ARCHIVE_DIR" ]]; then
                    ARCHIVE_DIR="$1"
                else
                    log_error "Unexpected argument: $1"; exit 1
                fi
                shift ;;
        esac
    done

    if [[ -z "$SOURCE_DIR" || -z "$ARCHIVE_DIR" ]]; then
        log_error "Both <source_dir> and <archive_dir> are required."
        echo "Run '$SCRIPT_NAME --help' for usage." >&2
        exit 1
    fi
}

# --- Validation ---

validate_environment() {
    if [[ ! -d "$SOURCE_DIR" ]]; then
        log_error "Source directory does not exist: $SOURCE_DIR"
        exit 1
    fi

    mkdir -p "$ARCHIVE_DIR"
    [[ -z "$MANIFEST_DIR" ]] && MANIFEST_DIR="$ARCHIVE_DIR/.manifests"
    mkdir -p "$MANIFEST_DIR"

    case "$COMPRESS" in
        gzip)
            if command -v pigz &>/dev/null; then
                COMPRESS_CMD="pigz"
                COMPRESS_EXT=".gz"
            elif command -v gzip &>/dev/null; then
                COMPRESS_CMD="gzip"
                COMPRESS_EXT=".gz"
            else
                log_error "No gzip or pigz found"; exit 1
            fi
            DECOMPRESS_CMD="${COMPRESS_CMD} -d"
            ;;
        zstd)
            if ! command -v zstd &>/dev/null; then
                log_error "zstd not found"; exit 1
            fi
            COMPRESS_CMD="zstd -T0 --long"
            COMPRESS_EXT=".zst"
            DECOMPRESS_CMD="zstd -d"
            ;;
        none)
            COMPRESS_CMD="cat"
            COMPRESS_EXT=""
            DECOMPRESS_CMD="cat"
            ;;
        *)
            log_error "Unknown compression: $COMPRESS (use gzip, zstd, or none)"
            exit 1
            ;;
    esac

    if ! command -v sha256sum &>/dev/null; then
        log_error "sha256sum is required but not found"
        exit 1
    fi
}

# --- Manifest ---

readonly MANIFEST_FILE_PATH_PLACEHOLDER="__PLACEHOLDER__"
MANIFEST_FILE="$MANIFEST_FILE_PATH_PLACEHOLDER"

init_manifest() {
    MANIFEST_FILE="$MANIFEST_DIR/manifest-${RUN_ID}.jsonl"
    cat > "$MANIFEST_FILE" <<EOF
{"event":"run_start","run_id":"${RUN_ID}","version":"${VERSION}","timestamp":"$(date -u +%Y-%m-%dT%H:%M:%SZ)","source_dir":"${SOURCE_DIR}","archive_dir":"${ARCHIVE_DIR}","pattern":"${PATTERN}","compress":"${COMPRESS}","retain_days":${RETAIN_DAYS},"no_delete":${NO_DELETE},"min_age_days":${MIN_AGE_DAYS},"dry_run":${DRY_RUN}}
EOF
    log_info "Manifest: $MANIFEST_FILE"
}

append_manifest() {
    local status="$1"
    local src_file="$2"
    local archive_file="${3:-}"
    local src_sha="${4:-}"
    local archive_sha="${5:-}"
    local src_size="${6:-0}"
    local archive_size="${7:-0}"
    local error_msg="${8:-}"
    local duration="${9:-0}"

    printf '{"event":"file_archive","timestamp":"%s","run_id":"%s","status":"%s","source":"%s","archive":"%s","source_sha256":"%s","archive_sha256":"%s","source_bytes":%s,"archive_bytes":%s,"error":"%s","duration_seconds":%s}\n' \
        "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        "$RUN_ID" \
        "$status" \
        "$src_file" \
        "$archive_file" \
        "$src_sha" \
        "$archive_sha" \
        "$src_size" \
        "$archive_size" \
        "$error_msg" \
        "$duration" \
        >> "$MANIFEST_FILE"
}

finalize_manifest() {
    printf '{"event":"run_end","timestamp":"%s","run_id":"%s","success":%d,"failed":%d,"skipped":%d,"total_bytes_archived":%s}\n' \
        "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        "$RUN_ID" \
        "$COUNT_SUCCESS" \
        "$COUNT_FAIL" \
        "$COUNT_SKIP" \
        "$TOTAL_BYTES_ARCHIVED" \
        >> "$MANIFEST_FILE"
}

# --- Core archival ---

compute_sha256() {
    sha256sum "$1" | awk '{print $1}'
}

archive_single_file() {
    local src_file="$1"
    local rel_path="${src_file#"$SOURCE_DIR"/}"
    local dest_subdir
    dest_subdir="$ARCHIVE_DIR/$(dirname "$rel_path")"
    local base_name
    base_name="$(basename "$rel_path")"
    local archive_name="${base_name}${COMPRESS_EXT}"
    local dest_file="$dest_subdir/$archive_name"
    local tmp_file="$dest_subdir/.tmp.${archive_name}.${RUN_ID}"

    local start_ts
    start_ts=$(date +%s)

    # Skip if source is empty
    local src_size
    src_size=$(stat --format="%s" "$src_file" 2>/dev/null || stat -f "%z" "$src_file" 2>/dev/null)
    if [[ "$src_size" -eq 0 ]]; then
        log_info "Skipping empty file: $src_file"
        append_manifest "skipped" "$src_file" "" "" "" "$src_size" "0" "empty file" "0"
        ((COUNT_SKIP++)) || true
        return 0
    fi

    mkdir -p "$dest_subdir"

    # Checksum source BEFORE compression
    log_info "Checksumming source: $src_file ($src_size bytes)"
    local src_sha
    src_sha=$(compute_sha256 "$src_file")

    # Compress to temp file (atomic: write temp, rename on success)
    log_info "Compressing: $src_file -> $dest_file"
    local attempt=0
    local compress_ok=false
    while [[ $attempt -lt $MAX_RETRIES ]]; do
        ((attempt++)) || true
        if $COMPRESS_CMD < "$src_file" > "$tmp_file" 2>/dev/null; then
            compress_ok=true
            break
        fi
        log_warn "Compression attempt $attempt/$MAX_RETRIES failed for $src_file"
        rm -f "$tmp_file"
        sleep 1
    done

    if [[ "$compress_ok" != "true" ]]; then
        local end_ts
        end_ts=$(date +%s)
        local duration=$((end_ts - start_ts))
        log_error "Compression failed after $MAX_RETRIES attempts: $src_file"
        append_manifest "failed" "$src_file" "$dest_file" "$src_sha" "" "$src_size" "0" "compression failed after ${MAX_RETRIES} attempts" "$duration"
        ((COUNT_FAIL++)) || true
        rm -f "$tmp_file"
        return 1
    fi

    # Verify archive by decompressing and comparing checksum
    log_info "Verifying archive integrity: $tmp_file"
    local verify_sha
    verify_sha=$($DECOMPRESS_CMD < "$tmp_file" 2>/dev/null | sha256sum | awk '{print $1}')

    if [[ "$src_sha" != "$verify_sha" ]]; then
        local end_ts
        end_ts=$(date +%s)
        local duration=$((end_ts - start_ts))
        log_error "INTEGRITY CHECK FAILED: $src_file (source=$src_sha, archive=$verify_sha)"
        append_manifest "failed" "$src_file" "$dest_file" "$src_sha" "$verify_sha" "$src_size" "0" "integrity check failed" "$duration"
        ((COUNT_FAIL++)) || true
        rm -f "$tmp_file"
        return 1
    fi

    # Atomic rename: temp -> final destination
    mv "$tmp_file" "$dest_file"

    local archive_size
    archive_size=$(stat --format="%s" "$dest_file" 2>/dev/null || stat -f "%z" "$dest_file" 2>/dev/null)
    local archive_sha
    archive_sha=$(compute_sha256 "$dest_file")

    local end_ts
    end_ts=$(date +%s)
    local duration=$((end_ts - start_ts))

    log_info "Archived: $src_file -> $dest_file (${src_size} -> ${archive_size} bytes, ${duration}s)"
    append_manifest "success" "$src_file" "$dest_file" "$src_sha" "$archive_sha" "$src_size" "$archive_size" "" "$duration"
    ((COUNT_SUCCESS++)) || true
    TOTAL_BYTES_ARCHIVED=$((TOTAL_BYTES_ARCHIVED + src_size))

    # Delete source only if verified and allowed
    if [[ "$NO_DELETE" == "true" ]]; then
        log_info "Source retained (--no-delete): $src_file"
        return 0
    fi

    if [[ "$RETAIN_DAYS" -gt 0 ]]; then
        log_info "Source retained for $RETAIN_DAYS days: $src_file"
        return 0
    fi

    log_info "Removing verified source: $src_file"
    rm -f "$src_file"
}

# --- File discovery ---

find_files() {
    local find_args=()
    find_args+=("$SOURCE_DIR")
    find_args+=(-type f -name "$PATTERN")

    if [[ "$MIN_AGE_DAYS" -gt 0 ]]; then
        find_args+=(-mtime "+${MIN_AGE_DAYS}")
    fi

    find_args+=(-print0)
    find "${find_args[@]}" 2>/dev/null | sort -z
}

# --- Retention cleanup ---

cleanup_retained_sources() {
    if [[ "$RETAIN_DAYS" -le 0 || "$NO_DELETE" == "true" ]]; then
        return 0
    fi

    log_info "Cleaning up sources older than $RETAIN_DAYS days that have verified archives..."

    local cleaned=0
    while IFS= read -r -d '' manifest; do
        while IFS= read -r line; do
            local status source_file archive_file
            status=$(echo "$line" | grep -o '"status":"[^"]*"' | cut -d'"' -f4)
            source_file=$(echo "$line" | grep -o '"source":"[^"]*"' | cut -d'"' -f4)
            archive_file=$(echo "$line" | grep -o '"archive":"[^"]*"' | cut -d'"' -f4)

            if [[ "$status" == "success" && -f "$source_file" && -f "$archive_file" ]]; then
                local file_age_days
                file_age_days=$(( ($(date +%s) - $(stat --format="%Y" "$source_file" 2>/dev/null || stat -f "%m" "$source_file" 2>/dev/null)) / 86400 ))
                if [[ "$file_age_days" -ge "$RETAIN_DAYS" ]]; then
                    log_info "Retention expired, removing: $source_file"
                    rm -f "$source_file"
                    ((cleaned++)) || true
                fi
            fi
        done < <(grep '"event":"file_archive"' "$manifest")
    done < <(find "$MANIFEST_DIR" -name 'manifest-*.jsonl' -print0 2>/dev/null)

    log_info "Retention cleanup removed $cleaned files"
}

# --- Parallel execution ---

run_parallel() {
    local file_list
    file_list=$(mktemp)
    find_files > "$file_list"

    local file_count
    file_count=$(tr -cd '\0' < "$file_list" | wc -c)

    if [[ "$file_count" -eq 0 ]]; then
        log_info "No files matching pattern '$PATTERN' found in $SOURCE_DIR"
        rm -f "$file_list"
        return 0
    fi

    log_info "Found $file_count file(s) to process"

    if [[ "$DRY_RUN" == "true" ]]; then
        log_info "[DRY RUN] Would archive the following files:"
        while IFS= read -r -d '' f; do
            local fsize
            fsize=$(stat --format="%s" "$f" 2>/dev/null || stat -f "%z" "$f" 2>/dev/null)
            log_info "  $f ($fsize bytes)"
        done < "$file_list"
        rm -f "$file_list"
        return 0
    fi

    if [[ "$JOBS" -le 1 ]]; then
        while IFS= read -r -d '' f; do
            archive_single_file "$f" || true
        done < "$file_list"
    else
        export -f archive_single_file compute_sha256 log log_info log_warn log_error append_manifest
        export COMPRESS_CMD COMPRESS_EXT DECOMPRESS_CMD SOURCE_DIR ARCHIVE_DIR
        export MANIFEST_FILE RUN_ID MAX_RETRIES NO_DELETE RETAIN_DAYS

        xargs -0 -P "$JOBS" -I{} bash -c 'archive_single_file "$@"' _ {} < "$file_list" || true
    fi

    rm -f "$file_list"
}

# --- Summary ---

print_summary() {
    local total=$((COUNT_SUCCESS + COUNT_FAIL + COUNT_SKIP))

    echo ""
    echo "=========================================="
    echo " Archive Run Summary"
    echo "=========================================="
    echo " Run ID:          $RUN_ID"
    echo " Source:          $SOURCE_DIR"
    echo " Archive:         $ARCHIVE_DIR"
    echo " Pattern:         $PATTERN"
    echo " Compression:     $COMPRESS"
    echo "------------------------------------------"
    echo " Total files:     $total"
    echo " Succeeded:       $COUNT_SUCCESS"
    echo " Failed:          $COUNT_FAIL"
    echo " Skipped:         $COUNT_SKIP"
    echo " Bytes archived:  $TOTAL_BYTES_ARCHIVED"
    echo "------------------------------------------"
    echo " Manifest:        $MANIFEST_FILE"
    echo "=========================================="
    echo ""

    if [[ "$COUNT_FAIL" -gt 0 ]]; then
        log_warn "$COUNT_FAIL file(s) failed to archive. Review manifest for details."
        echo "Failed files:"
        grep '"status":"failed"' "$MANIFEST_FILE" | while IFS= read -r line; do
            local src err
            src=$(echo "$line" | grep -o '"source":"[^"]*"' | cut -d'"' -f4)
            err=$(echo "$line" | grep -o '"error":"[^"]*"' | cut -d'"' -f4)
            echo "  - $src: $err"
        done
        echo ""
    fi
}

# --- Main ---

main() {
    parse_args "$@"
    validate_environment
    init_manifest

    log_info "Starting log archival run $RUN_ID"
    log_info "Source: $SOURCE_DIR | Archive: $ARCHIVE_DIR | Pattern: $PATTERN"

    run_parallel
    cleanup_retained_sources
    finalize_manifest
    print_summary

    if [[ "$COUNT_FAIL" -gt 0 ]]; then
        exit 2
    fi
}

main "$@"
