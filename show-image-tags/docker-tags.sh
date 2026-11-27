#!/usr/bin/env bash
# Docker Hub public tag query. Compatible with macOS Bash 3.2 / Linux Bash.
set -Eeuo pipefail
export LC_ALL=C

usage() {
  cat <<'HELP'
Usage: docker-tags.sh [OPTIONS] IMAGE
List current tags of a public Docker Hub repository.
Default: show the 20 most recently updated matching tags.
IMAGE: nginx | library/nginx | docker.io/library/nginx | namespace/repository

Options:
  -n, --limit N         Show the latest N tags (positive integer; default: 20)
  -a, --all             Show all matching tags; mutually exclusive with --limit
  -f, --format FORMAT   table (default) | json | names | tsv
      --prefix TEXT     Filter tag names by a literal, case-sensitive prefix
      --platform VALUE  Filter by platform, e.g. linux/amd64 or linux/arm64/v8
      --timeout SEC     Timeout per request in seconds (default: 60)
      --retries N       Retry transient request failures (default: 3; max: 10)
      --max-pages N     Maximum number of pages (default: 10000); fail if exceeded
  -q, --quiet           Hide progress and summary; errors/warnings stay on stderr
  -h, --help            Show this help message

Examples:
  bash docker-tags.sh nginx -n 10
  bash docker-tags.sh redis --prefix 7. --platform linux/amd64 -n 5
  bash docker-tags.sh ubuntu --all --format names
  bash docker-tags.sh grafana/grafana -n 10 --format json > tags.json

Requires: Bash >= 3.2, curl >= 7.66, jq >= 1.6, and awk. No Docker daemon needed.
Latest means last_updated, not the highest semantic version; filters apply first.
Read pages in update-time descending order and stop after enough matches.
--all reads every page. Anonymous deep pagination may require authentication.
The API does not provide a snapshot; concurrent updates can affect pagination.
HELP
}
die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
info() { if [[ "$quiet" == false ]]; then printf '%s\n' "$*" >&2; fi; }
need_value() { [[ $# -ge 2 && -n "$2" ]] || die "Missing value for option $1"; }
positive() { [[ "$2" =~ ^[1-9][0-9]{0,5}$ ]] || die "$1 must be an integer between 1 and 999999"; }

image='' limit=20 explicit_limit=false all=false format=table prefix='' platform=''
timeout=60 retries=3 max_pages=10000 quiet=false scratch=''
cleanup() { if [[ -n "$scratch" ]]; then rm -rf -- "$scratch"; fi; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'printf "Error: script failed at line %s\n" "$LINENO" >&2' ERR
while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    -n|--limit) need_value "$@"; positive "$1" "$2"; limit=$2; explicit_limit=true; shift 2 ;;
    -a|--all) all=true; shift ;;
    -f|--format) need_value "$@"; format=$2; shift 2 ;;
    --prefix) need_value "$@"; prefix=$2; shift 2 ;;
    --platform) need_value "$@"; platform=$2; shift 2 ;;
    --timeout) need_value "$@"; positive "$1" "$2"; timeout=$2; shift 2 ;;
    --retries) need_value "$@"; [[ "$2" =~ ^([0-9]|10)$ ]] || die '--retries must be an integer between 0 and 10'; retries=$2; shift 2 ;;
    --max-pages) need_value "$@"; positive "$1" "$2"; max_pages=$2; shift 2 ;;
    -q|--quiet) quiet=true; shift ;;
    --) shift; [[ $# -eq 1 && -z "$image" ]] || die 'Specify exactly one image'; image=$1; shift ;;
    -*) die "Unknown option: $1 (use --help for usage)" ;;
    *) [[ -z "$image" ]] || die 'Specify exactly one image'; image=$1; shift ;;
  esac
done
[[ -n "$image" ]] || die 'Specify an image, e.g. docker-tags.sh nginx'
[[ "$all" == false || "$explicit_limit" == false ]] || die '--all and --limit are mutually exclusive'
case "$format" in table|json|names|tsv) ;; *) die "Unsupported output format: $format" ;; esac
[[ -z "$platform" || "$platform" =~ ^[a-z0-9_-]+/[a-z0-9_-]+(/[a-zA-Z0-9_.-]+)?$ ]] || die 'Platform must use os/architecture[/variant]'
image=${image#docker.io/}
[[ "$image" == */* ]] || image="library/$image"
[[ "$image" =~ ^[a-z0-9]+([._-][a-z0-9]+)*/[a-z0-9]+([._-]+[a-z0-9]+)*$ ]] || die 'Invalid image: use a Docker Hub repository name without a tag, digest, or URL'
for dependency in curl jq awk mktemp; do
  command -v "$dependency" >/dev/null 2>&1 || die "Missing dependency: $dependency"
done
umask 077
scratch=$(mktemp -d "${TMPDIR:-/tmp}/docker-tags.XXXXXXXX")
: > "$scratch/tags.ndjson"
: > "$scratch/visited"
base="https://registry.hub.docker.com/v2/repositories/$image/tags"
url="$base?page_size=100&ordering=last_updated"
pages=0 first_count='' last_count=''
select_tags() {
jq -s --arg prefix "$prefix" --arg platform "$platform" \
  --argjson limit "$limit" --argjson all "$all" '
  def updated:
    (.last_updated // "") as $t |
    if $t == "" then -1 else
      ($t | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) +
      ((try ($t | capture("\\.(?<f>[0-9]+)Z$").f | "0." + . | tonumber) catch 0) // 0)
    end;
  def platforms: [.images[]? |
    select(.os != null and .architecture != null and .os != "unknown" and .architecture != "unknown") |
    .os + "/" + .architecture + (if (.variant // "") != "" then "/" + .variant else "" end)] | unique;
  if $all or ((map(updated)) as $times | $times == ($times | sort | reverse))
  then . else error("API results are not ordered by update time descending; refusing to return incorrect latest-N results") end |
  map(. + {_updated: updated}) |
  group_by(.name) | map(max_by(._updated)) |
  sort_by([-._updated, .name]) |
  map(. + {platforms: platforms} | select(.name | startswith($prefix)) |
    select($platform == "" or any(.platforms[]; . == $platform or startswith($platform + "/")))) |
  {matched: length, tags: ((if $all then . else .[:$limit] end) | map(del(._updated)))}
' "$scratch/tags.ndjson" > "$scratch/selected.json"
}

while [[ -n "$url" ]]; do
  # Only follow this repository on the fixed HTTPS origin. No redirects to other hosts.
  case "$url" in "$base"\?*) ;; *) die 'API returned an unexpected pagination URL; query stopped' ;; esac
  if grep -Fqx -- "$url" "$scratch/visited"; then die 'API returned a pagination URL loop'; fi
  printf '%s\n' "$url" >> "$scratch/visited"
  pages=$((pages + 1))
  [[ "$pages" -le "$max_pages" ]] || die "Page limit ($max_pages) exceeded; no partial results were emitted"
  info "Fetching $image, page $pages..."
  # -q must be first: ignore ~/.curlrc to keep request behavior predictable.
  # curl handles Retry-After / exponential backoff for transient HTTP failures.
  if ! http_code=$(curl -q --silent --show-error --proto '=https' \
    --connect-timeout 10 --max-time "$timeout" \
    --retry "$retries" --retry-max-time "$((timeout * (retries + 1)))" \
    --header 'Accept: application/json' --user-agent 'docker-tags/1.1' \
    --output "$scratch/page.json" --write-out '%{http_code}' "$url"); then
    die 'Request failed or retries exhausted; no partial results were emitted'
  fi
  case "$http_code" in
    200) ;;
    401) die "HTTP 401: authentication required; this script supports public repositories only" ;;
    403)
      if jq -e '(.message // "") | contains("pagination offset too large for anonymous requests")' "$scratch/page.json" >/dev/null 2>&1; then
        die "HTTP 403 (page $pages): Docker Hub anonymous pagination depth limit reached; authentication is required to continue. Reduce -n or relax filters. Authentication is not supported by this script; no partial results were emitted"
      fi
      die "HTTP 403 (page $pages): access denied; check your proxy or Docker Hub access policy" ;;
    404) die "HTTP 404: repository $image does not exist or is not publicly accessible" ;;
    429) die 'HTTP 429: Docker Hub rate limit reached and retries exhausted; try again later' ;;
    *) die "Docker Hub returned HTTP $http_code; query stopped" ;;
  esac
  if ! jq -e '
    type == "object" and (.results | type == "array") and
    (.count | type == "number" and . >= 0) and
    (.next == null or (.next | type == "string")) and
    all(.results[]; type == "object" and
      (.name | type == "string" and test("^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$")) and
      (.last_updated == null or (.last_updated | type == "string")) and
      (.images == null or (.images | type == "array")))
  ' "$scratch/page.json" >/dev/null; then die 'API returned invalid JSON or an unexpected response structure'; fi
  last_count=$(jq -r '.count' "$scratch/page.json")
  [[ -n "$first_count" ]] || first_count=$last_count
  jq -c '.results[]' "$scratch/page.json" >> "$scratch/tags.ndjson"
  url=$(jq -r '.next // empty' "$scratch/page.json")
  if [[ "$all" == false ]]; then
    select_tags
    matched=$(jq '.matched' "$scratch/selected.json")
    if [[ "$matched" -ge "$limit" ]]; then break; fi
  fi
done

# Deduplicate tags across pages, retaining the newest observation for each name.
# Parse timestamps as UTC seconds + fractional seconds; missing dates sort last.
select_tags
raw_count=$(jq -s 'length' "$scratch/tags.ndjson")
unique_count=$(jq -s 'map(.name) | unique | length' "$scratch/tags.ndjson")
if [[ "$first_count" != "$last_count" || ( -z "$url" && "$unique_count" != "$last_count" ) || "$raw_count" != "$unique_count" ]]; then
  printf 'Warning: the tag list may have changed during pagination (initial total=%s, final total=%s, fetched=%s, unique=%s); consider retrying.\n' \
    "$first_count" "$last_count" "$raw_count" "$unique_count" >&2
fi
info "Done: fetched $pages page(s), $unique_count unique tag(s) (repository reports $last_count total); matched $(jq '.matched' "$scratch/selected.json") tag(s), displaying $(jq '.tags | length' "$scratch/selected.json") tag(s). All timestamps are UTC."
case "$format" in
  json) jq '.tags' "$scratch/selected.json" ;;
  names) jq -r '.tags[].name' "$scratch/selected.json" ;;
  table|tsv)
    jq -r '
      ["TAG", "UPDATE_DATE", "SIZE_MiB", "PLATFORMS"],
      (.tags[] | [.name, ((.last_updated // "-") | split("T")[0]),
        (if (.full_size | type) == "number" then ((.full_size / 1048576 * 10 | round) / 10 | tostring) else "-" end),
        (if (.platforms | length) > 0 then (.platforms | join(",")) else "-" end)]) | @tsv
    ' "$scratch/selected.json" > "$scratch/table.tsv"
    if [[ "$format" == tsv ]]; then cat "$scratch/table.tsv"; else
      awk -F '\t' '
        { for (i=1; i<=NF; i++) { cell[NR,i]=$i; if(length($i)>width[i]) width[i]=length($i) }; cols=NF }
        END { for(r=1;r<=NR;r++) { for(i=1;i<=cols;i++) printf "%-*s%s",width[i],cell[r,i],(i==cols?"\n":"  ") } }
      ' "$scratch/table.tsv"
    fi ;;
esac
