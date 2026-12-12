#!/usr/bin/env bash
# Export one repo's GitHub API metadata (the data that lives outside git)
# as JSON files, plus release asset binaries and a wiki mirror when enabled.
#
# Usage: metadata.sh <owner/repo> <output-dir>
# Required env: GH_TOKEN (used by gh), AUTH_HEADER (git auth for the wiki)
# Optional env: PREV_META_DIR, REUSE_REVIEWS (see the reviews section)
#
# Soft-fail policy: an endpoint a token cannot read (e.g. security alerts
# on a plan without them) writes its fallback ([] or {}) instead of
# failing the whole backup. Downloads of release assets likewise skip
# individual failures.
set -euo pipefail
IFS=$'\n\t'

REPO="${1:?usage: metadata.sh <owner/repo> <output-dir>}"
OUT="${2:?usage: metadata.sh <owner/repo> <output-dir>}"
mkdir -p "$OUT/release-assets"

# gh api --paginate prints one JSON value per page; jq -s 'add' merges
# page arrays into a single array (and passes a lone object through).
# Pass "single" as a 4th argument to read only the first (newest) page.
fetch() {
  local file="$1" endpoint="$2" fallback="$3" pages="${4:-all}"
  local tmp="$OUT/.tmp-$file"
  local paginate=(--paginate)
  [[ "$pages" == "single" ]] && paginate=()
  if gh api ${paginate[@]+"${paginate[@]}"} "$endpoint" 2>/dev/null | jq -s 'add // []' >"$tmp" 2>/dev/null && [[ -s "$tmp" ]]; then
    mv "$tmp" "$OUT/$file"
  else
    rm -f "$tmp"
    printf '%s\n' "$fallback" >"$OUT/$file"
  fi
}

fetch repo.json "repos/${REPO}" '{}'
# Core-endpoint guard: if even the basic repo fetch failed (auth/network
# outage), abort instead of syncing a folder of [] fallbacks over the
# last good metadata snapshot on Drive.
if [[ "$(cat "$OUT/repo.json")" == "{}" ]]; then
  echo "metadata: core repo fetch failed for ${REPO}; aborting to preserve last good snapshot" >&2
  exit 1
fi
# The remaining endpoints are independent, so fetch them in parallel:
# most of a quiet repo's time is spent waiting on these API calls.
fetch labels.json "repos/${REPO}/labels?per_page=100" '[]' &
fetch milestones.json "repos/${REPO}/milestones?state=all&per_page=100" '[]' &
fetch issues.json "repos/${REPO}/issues?state=all&per_page=100" '[]' &
fetch pulls.json "repos/${REPO}/pulls?state=all&per_page=100" '[]' &
fetch issue-comments.json "repos/${REPO}/issues/comments?per_page=100" '[]' &
fetch pull-comments.json "repos/${REPO}/pulls/comments?per_page=100" '[]' &
fetch releases.json "repos/${REPO}/releases?per_page=100" '[]' &
fetch collaborators.json "repos/${REPO}/collaborators?per_page=100" '[]' &
fetch rulesets.json "repos/${REPO}/rulesets?per_page=100" '[]' &
# Newest 100 runs only: this endpoint returns an object, so merging pages
# would keep just the last (oldest) page, and the run list grows forever.
fetch actions-runs.json "repos/${REPO}/actions/runs?per_page=100" '{}' single &
fetch dependabot-alerts.json "repos/${REPO}/dependabot/alerts?state=all&per_page=100" '[]' &
fetch code-scanning-alerts.json "repos/${REPO}/code-scanning/alerts?per_page=100" '[]' &
fetch secret-scanning-alerts.json "repos/${REPO}/secret-scanning/alerts?per_page=100" '[]' &
wait

# The raw run list is about 15 KB per run and changes every hour on any
# repo with CI, and Drive keeps up to 100 old versions of a changed file
# for 30 days. Keep only the fields that describe each run (~1-2% of it).
if jq '{total_count, workflow_runs: [(.workflow_runs // [])[] | {id, name, display_title,
      event, status, conclusion, head_branch, head_sha, run_number, run_attempt,
      created_at, updated_at, run_started_at, html_url, path,
      actor: .actor.login, triggering_actor: .triggering_actor.login}]}' \
    "$OUT/actions-runs.json" >"$OUT/.tmp-runs" 2>/dev/null; then
  mv "$OUT/.tmp-runs" "$OUT/actions-runs.json"
else
  rm -f "$OUT/.tmp-runs"
fi

# Branch protection detail for the default branch ({} when unprotected).
default_branch="$(jq -r '.default_branch // empty' "$OUT/repo.json" 2>/dev/null || true)"
if [[ -n "$default_branch" ]]; then
  fetch branch-protection.json "repos/${REPO}/branches/${default_branch}" '{}'
else
  printf '{}\n' >"$OUT/branch-protection.json"
fi

# Reviews (approval bodies/states) aggregated across every PR. That is one
# request per PR, so the count grows with the repo's history. When the
# caller allows it (REUSE_REVIEWS=1, PREV_META_DIR holding the previous
# export), the reviews of closed PRs whose updated_at is unchanged are
# copied from it instead; open PRs are always fetched. The caller turns
# this off for one run a day, so every review is still refetched daily.
printf '[]\n' >"$OUT/reviews.json"
reviews_tmp="$(mktemp)"
reuse_nums='[]'
prev="${PREV_META_DIR:-}"
if [[ "${REUSE_REVIEWS:-0}" == "1" && -n "$prev" && -s "$prev/pulls.json" && -s "$prev/reviews.json" ]]; then
  reuse_nums="$(jq -c --slurpfile old "$prev/pulls.json" '
    (INDEX($old[0][]?; .number | tostring)) as $o
    | [.[] | select(.state == "closed" and .updated_at != null
        and ($o[.number | tostring].updated_at // "") == .updated_at) | .number]' \
    "$OUT/pulls.json" 2>/dev/null || echo '[]')"
  jq -c --argjson nums "$reuse_nums" '.[]
    | select((.pull_request_url // "" | split("/") | last | tonumber?) as $n
        | $n != null and ($nums | index($n)) != null)' \
    "$prev/reviews.json" >>"$reviews_tmp" 2>/dev/null || true
fi
for num in $(jq -r --argjson nums "$reuse_nums" '.[].number // empty | select(. as $n | ($nums | index($n)) == null)' "$OUT/pulls.json" 2>/dev/null || true); do
  gh api --paginate "repos/${REPO}/pulls/${num}/reviews?per_page=100" 2>/dev/null \
    | jq -c '.[]' >>"$reviews_tmp" 2>/dev/null || true
done
if [[ -s "$reviews_tmp" ]]; then
  jq -s 'sort_by(.pull_request_url, .id)' "$reviews_tmp" >"$OUT/reviews.json" 2>/dev/null || printf '[]\n' >"$OUT/reviews.json"
fi
rm -f "$reviews_tmp"

# Latest release's asset binaries only. releases.json above carries
# metadata for every release, but downloading every historical asset on
# each run would grow storage without bound. "Latest" follows GitHub
# semantics: the newest non-prerelease, non-draft release. Asset folders
# from older releases are pruned by the rclone sync of this directory.
# When DRIVE_REMOTE/DRIVE_ROOT are exported (by backup.sh), the existing
# Drive copy for that exact tag is verified by name+size first and the
# (potentially multi-GB) download is skipped when already complete.
latest_tag="$(jq -r 'map(select(.prerelease == false and .draft == false)) | first | .tag_name // empty' "$OUT/releases.json" 2>/dev/null || true)"
if [[ -n "$latest_tag" ]]; then
  mkdir -p "$OUT/release-assets/$latest_tag"
  skip_download=0
  if [[ -n "${DRIVE_REMOTE:-}" && -n "${DRIVE_ROOT:-}" ]]; then
    remote_assets="${DRIVE_REMOTE}:${DRIVE_ROOT}/${REPO}-metadata/release-assets/${latest_tag}"
    expected="$(jq -c --arg t "$latest_tag" 'map(select(.tag_name == $t)) | first | .assets | map({name: .name, size: .size}) | sort_by(.name)' "$OUT/releases.json" 2>/dev/null || true)"
    actual="$(rclone lsjson "$remote_assets" 2>/dev/null | jq -c 'map(select(.IsDir == false) | {name: .Name, size: .Size}) | sort_by(.name)' 2>/dev/null || true)"
    if [[ -n "$expected" && "$expected" != "[]" && "$expected" == "$actual" ]]; then
      skip_download=1
      echo "latest release assets already complete on Drive for ${latest_tag}; skipping download"
    fi
  fi
  if [[ "$skip_download" -eq 0 ]]; then
    gh release download "$latest_tag" --repo "$REPO" \
      --dir "$OUT/release-assets/$latest_tag" >/dev/null 2>&1 || true
  fi
fi

# Wiki: a separate <repo>.wiki.git mirror, only when the wiki is enabled.
if [[ "$(jq -r '.has_wiki // false' "$OUT/repo.json" 2>/dev/null || true)" == "true" ]]; then
  wiki_dest="$OUT/wiki.git"
  rm -rf "$wiki_dest"
  if git -c "http.extraHeader=${AUTH_HEADER:-}" clone --mirror \
      "https://github.com/${REPO}.wiki.git" "$wiki_dest" >/dev/null 2>&1; then
    # Keep the stored remote token-free, like the main mirror.
    git -C "$wiki_dest" remote set-url origin "https://github.com/${REPO}.wiki.git"
  else
    rm -rf "$wiki_dest"
  fi
fi
