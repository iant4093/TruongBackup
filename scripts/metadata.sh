#!/usr/bin/env bash
# Export one repo's GitHub API metadata (the data that lives outside git)
# as JSON files, plus release asset binaries and a wiki mirror when enabled.
#
# Usage: metadata.sh <owner/repo> <output-dir>
# Required env: GH_TOKEN (used by gh), AUTH_HEADER (git auth for the wiki)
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
fetch labels.json "repos/${REPO}/labels?per_page=100" '[]'
fetch milestones.json "repos/${REPO}/milestones?state=all&per_page=100" '[]'
fetch issues.json "repos/${REPO}/issues?state=all&per_page=100" '[]'
fetch pulls.json "repos/${REPO}/pulls?state=all&per_page=100" '[]'
fetch issue-comments.json "repos/${REPO}/issues/comments?per_page=100" '[]'
fetch pull-comments.json "repos/${REPO}/pulls/comments?per_page=100" '[]'
fetch releases.json "repos/${REPO}/releases?per_page=100" '[]'
fetch collaborators.json "repos/${REPO}/collaborators?per_page=100" '[]'
fetch rulesets.json "repos/${REPO}/rulesets?per_page=100" '[]'
# Newest 100 runs only: this endpoint returns an object, so merging pages
# would keep just the last (oldest) page, and the run list grows forever.
fetch actions-runs.json "repos/${REPO}/actions/runs?per_page=100" '{}' single
fetch dependabot-alerts.json "repos/${REPO}/dependabot/alerts?state=all&per_page=100" '[]'
fetch code-scanning-alerts.json "repos/${REPO}/code-scanning/alerts?per_page=100" '[]'
fetch secret-scanning-alerts.json "repos/${REPO}/secret-scanning/alerts?per_page=100" '[]'

# Branch protection detail for the default branch ({} when unprotected).
default_branch="$(jq -r '.default_branch // empty' "$OUT/repo.json" 2>/dev/null || true)"
if [[ -n "$default_branch" ]]; then
  fetch branch-protection.json "repos/${REPO}/branches/${default_branch}" '{}'
else
  printf '{}\n' >"$OUT/branch-protection.json"
fi

# Reviews (approval bodies/states) aggregated across every PR.
printf '[]\n' >"$OUT/reviews.json"
reviews_tmp="$(mktemp)"
for num in $(jq -r '.[].number // empty' "$OUT/pulls.json" 2>/dev/null || true); do
  gh api --paginate "repos/${REPO}/pulls/${num}/reviews?per_page=100" 2>/dev/null \
    | jq -c '.[]' >>"$reviews_tmp" 2>/dev/null || true
done
if [[ -s "$reviews_tmp" ]]; then
  jq -s '.' "$reviews_tmp" >"$OUT/reviews.json" 2>/dev/null || printf '[]\n' >"$OUT/reviews.json"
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
