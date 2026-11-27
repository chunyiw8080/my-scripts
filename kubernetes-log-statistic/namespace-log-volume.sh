#!/usr/bin/env bash
# Read-only log volume estimate for all regular containers in a namespace.
# Compatible with Bash 3.2+ on macOS and Linux. Requires kubectl and awk.
set -Eeuo pipefail
export LC_ALL=C

usage() {
  cat <<'EOF'
Usage: namespace-log-volume.sh NAMESPACE [WINDOW_SECONDS]

Estimate recent stdout/stderr log volume for every regular container.
WINDOW_SECONDS defaults to 300 (5 minutes).
Uses the current kubectl context. No cluster resources are modified.

Examples:
  ./namespace-log-volume.sh my-app
  ./namespace-log-volume.sh my-app 600

Exit codes: 0 = complete, 1 = setup error, 2 = incomplete container reads.
EOF
}

fail() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
trap 'printf "ERROR: Unexpected failure at line %s.\n" "$LINENO" >&2' ERR

if [[ ${1:-} == '-h' || ${1:-} == '--help' ]]; then
  usage
  exit 0
fi
if [[ $# -lt 1 || $# -gt 2 ]]; then
  usage >&2
  exit 1
fi
namespace=$1
window=${2:-300}
[[ -n "$namespace" && "$namespace" != -* ]] || fail 'Invalid namespace.'
[[ "$window" =~ ^[1-9][0-9]*$ && ${#window} -le 6 ]] ||
  fail 'WINDOW_SECONDS must be an integer between 1 and 999999.'
for dependency in kubectl awk mktemp; do
  command -v "$dependency" >/dev/null 2>&1 || fail "Missing command: $dependency"
done

work_dir=$(mktemp -d "${TMPDIR:-/tmp}/namespace-log-volume.XXXXXX")
trap 'rm -rf -- "$work_dir"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

context=$(kubectl config current-context) || fail 'Cannot determine the current kubectl context.'
printf 'Context: %s\nNamespace: %s\nWindow: %s seconds per container\n' \
  "$context" "$namespace" "$window"
printf 'Collecting current container logs. Requests are sequential.\n\n'

# Repeat the Pod name for each regular container. Init containers are excluded.
if ! kubectl -n "$namespace" get pods --request-timeout=30s \
  -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{range .spec.containers[*]}{.name}{" "}{end}{"\n"}{end}' \
  > "$work_dir/pods"; then
  fail 'Cannot list Pods. Check the namespace, connectivity and permissions.'
fi

: > "$work_dir/stats"
printf '%-55s %-25s %10s %12s %s\n' 'POD' 'CONTAINER' 'LINES' 'BYTES' 'STATUS'
failed=0
while IFS=$'\t' read -r pod container_names; do
  [[ -n "$pod" ]] || continue
  # Kubernetes container names cannot contain whitespace.
  read -r -a containers <<< "$container_names"
  for container in "${containers[@]}"; do
    if kubectl -n "$namespace" logs "$pod" -c "$container" \
      --since="${window}s" --tail=-1 --request-timeout=30s \
      > "$work_dir/log" 2> "$work_dir/error"; then
      read -r lines bytes < <(awk '
        { lines++; bytes += length($0) + 1 }
        END { printf "%.0f %.0f\n", lines, bytes }
      ' "$work_dir/log")
      printf '%-55s %-25s %10s %12s %s\n' "$pod" "$container" "$lines" "$bytes" 'OK'
      printf '%s\t%s\t%s\t%s\n' "$pod" "$container" "$lines" "$bytes" >> "$work_dir/stats"
      if [[ -s "$work_dir/error" ]]; then
        printf 'kubectl message for %s/%s:\n' "$pod" "$container" >&2
        cat "$work_dir/error" >&2
      fi
    else
      failed=$((failed + 1))
      printf '%-55s %-25s %10s %12s %s\n' "$pod" "$container" '-' '-' 'ERROR'
      printf 'Failed to read %s/%s:\n' "$pod" "$container" >&2
      cat "$work_dir/error" >&2
    fi
  done
done < "$work_dir/pods"

awk -F '\t' -v seconds="$window" -v failed="$failed" '
  { lines += $3; bytes += $4; successful++ }
  END {
    printf "\nNamespace summary (successful reads only)\n"
    printf "  Successful containers: %d\n  Failed containers:     %d\n", successful, failed
    printf "  Total lines:           %.0f\n  Total bytes:           %.0f\n", lines, bytes
    printf "  Total KiB:             %.2f\n", bytes / 1024
    printf "  Average lines/second:  %.3f\n", lines / seconds
    printf "  Average KiB/second:    %.3f\n", bytes / 1024 / seconds
    if (successful == 0 && failed == 0) print "  No regular containers found."
  }
' "$work_dir/stats"

cat <<'EOF'

Interpretation:
  - Each container has a slightly different lookback window due to sequential reads.
  - Rates are window averages, not live throughput or delivery latency.
  - Only retained logs from current regular container instances are included.
  - Restarts, rotation and deleted Pods may cause missing historical logs.
  - File-only application logs and init container logs are excluded.
  - Lines are not necessarily Vector events (for example, multiline stack traces).
  - Bytes are estimated from returned text, including line endings; not wire bytes.
EOF
if [[ "$failed" -gt 0 ]]; then
  printf '\nWARNING: Results are incomplete. Failed reads are not zero-log containers.\n' >&2
  exit 2
fi
