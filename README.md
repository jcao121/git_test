# Log Archival Script

Safe, failure-tracked archival for TB-scale log and data files.

## Guarantees

1. **No data loss** — source files are never deleted until the archive has been written, decompressed, and verified against the original SHA-256 checksum.
2. **Failure tracking** — every operation is recorded in a JSONL manifest with status (`success`, `failed`, `skipped`), checksums, sizes, and error details.
3. **TB-scale** — uses streaming compression (pigz/gzip/zstd) with no in-memory buffering of entire files. Supports parallel jobs for multi-file workloads.

## Quick Start

```bash
# Archive all .log files from /var/log/app into /mnt/archive
./archive_logs.sh /var/log/app /mnt/archive

# Archive .csv data files, keep source for 7 days, use zstd compression
./archive_logs.sh -p "*.csv" -c zstd -r 7 /data/exports /mnt/archive

# Dry run to see what would be archived
./archive_logs.sh -n -p "*.log" /var/log/app /mnt/archive

# Archive without deleting source files
./archive_logs.sh --no-delete /var/log/app /mnt/archive

# Parallel compression with 4 workers, files older than 3 days
./archive_logs.sh -j 4 -m 3 /var/log/app /mnt/archive
```

## Options

| Flag | Default | Description |
|------|---------|-------------|
| `-p, --pattern` | `*.log` | Glob pattern for files to archive |
| `-c, --compress` | `gzip` | Compression: `gzip`, `zstd`, or `none` |
| `-r, --retain` | `0` | Days to keep source after verified archive (0 = delete immediately) |
| `-n, --dry-run` | off | Show what would be archived |
| `-j, --jobs` | `1` | Parallel compression jobs |
| `-m, --min-age` | `0` | Only archive files older than N days |
| `--manifest-dir` | `<archive_dir>/.manifests` | Directory for manifest files |
| `--no-delete` | off | Archive only; never delete source files |
| `--max-retries` | `3` | Max retries on compression failure |

## How It Works

```
For each matching file:
  1. Compute SHA-256 of the source file
  2. Compress source → temporary file in archive dir
  3. Decompress temporary file and verify SHA-256 matches source
  4. Atomic rename: temp → final archive path
  5. Only then: delete source (if retention allows)
```

If any step fails, the source file is left untouched and the failure is logged in the manifest.

## Manifest Format

Each run produces a JSONL manifest at `<archive_dir>/.manifests/manifest-<run_id>.jsonl`.

**Run start event:**
```json
{"event":"run_start","run_id":"20250512T120000Z-12345","version":"1.0.0","timestamp":"2025-05-12T12:00:00Z","source_dir":"/var/log/app","archive_dir":"/mnt/archive","pattern":"*.log","compress":"gzip","retain_days":0,"no_delete":false,"min_age_days":0,"dry_run":false}
```

**File archive event:**
```json
{"event":"file_archive","timestamp":"2025-05-12T12:00:05Z","run_id":"20250512T120000Z-12345","status":"success","source":"/var/log/app/server.log","archive":"/mnt/archive/server.log.gz","source_sha256":"abc123...","archive_sha256":"def456...","source_bytes":1073741824,"archive_bytes":214748365,"error":"","duration_seconds":45}
```

**Run end event:**
```json
{"event":"run_end","timestamp":"2025-05-12T12:05:00Z","run_id":"20250512T120000Z-12345","success":10,"failed":1,"skipped":2,"total_bytes_archived":10737418240}
```

## Monitoring Failures

```bash
# Find all failed archives across all runs
grep '"status":"failed"' /mnt/archive/.manifests/manifest-*.jsonl

# Get summary of latest run
tail -1 /mnt/archive/.manifests/manifest-*.jsonl | grep run_end

# Count failures by error type
grep '"status":"failed"' /mnt/archive/.manifests/*.jsonl | \
  grep -o '"error":"[^"]*"' | sort | uniq -c | sort -rn
```

## Exit Codes

| Code | Meaning |
|------|---------|
| `0` | All files archived successfully |
| `1` | Configuration or environment error |
| `2` | One or more files failed to archive |

## Requirements

- Bash 4+
- `sha256sum` (coreutils)
- `gzip` or `pigz` (for gzip compression)
- `zstd` (for zstd compression, optional)
- `xargs` (for parallel mode)
