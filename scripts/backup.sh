#!/usr/bin/env bash
# Mirror every repo the token can see (bare clones) to Google Drive via rclone.
#
# Required env:
#   GH_TOKEN               token able to list + read (clone) the repos
#   RCLONE_CONFIG_CONTENT  full contents of an rclone.conf file (GitHub secret)
# Optional env:
#   DRIVE_REMOTE           rclone remote name        (default: gdrive)
#   DRIVE_ROOT             folder on Drive           (default: Github Backups)
#   REPO_AFFILIATION       GitHub API affiliation    (default: owner)
#                          e.g. owner,collaborator,organization_member
set -euo pipefail
IFS=$'\n\t'

: "${GH_TOKEN:?GH_TOKEN is required (map it from the BACKUP_GITHUB_TOKEN secret)}"
DRIVE_REMOTE="${DRIVE_REMOTE:-gdrive}"
DRIVE_ROOT="${DRIVE_ROOT:-Github Backups}"
REPO_AFFILIATION="${REPO_AFFILIATION:-owner}"

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

# --- rclone config -----------------------------------------------------------
if [[ -n "${RCLONE_CONFIG_CONTENT:-}" ]]; then
  printf '%s\n' "$RCLONE_CONFIG_CONTENT" >"$WORK_DIR/rclone.conf"
  chmod 600 "$WORK_DIR/rclone.conf"
  export RCLONE_CONFIG="$WORK_DIR/rclone.conf"
elif [[ -z "${RCLONE_CONFIG:-}" ]]; then
  echo "ERROR: set RCLONE_CONFIG_CONTENT (secret) or RCLONE_CONFIG (local path)." >&2
  exit 1
fi

# --- git auth that is never persisted ----------------------------------------
# Passing the token as an http.extraHeader means it never lands in a mirror's
# .git/config, so it can never be uploaded to Drive inside a backup.
export GIT_TERMINAL_PROMPT=0
_b64="$(printf 'x-access-token:%s' "$GH_TOKEN" | tr -d '\n' | base64 -w0 2>/dev/null || printf 'x-access-token:%s' "$GH_TOKEN" | base64 | tr -d '\n')"
AUTH_HEADER="Authorization: Basic ${_b64}"
export AUTH_HEADER
unset _b64

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# --- list every repo (including private ones the token can access) ----------
# Entries are "<private-flag><TAB><full_name>". The flag exists so private
# repo names are NEVER printed: this workflow's log is public, so a private
# repo appears only as a "private repository N" placeholder.
# (plain while-read instead of mapfile, so this also works on macOS bash 3.2)
ENTRIES=()
while IFS=$'\t' read -r is_private repo; do
  [[ -n "$repo" ]] && ENTRIES+=("${is_private}"$'\t'"${repo}")
done < <(
  gh api --paginate \
    "user/repos?affiliation=${REPO_AFFILIATION}&visibility=all&per_page=100" \
    --jq '.[] | [.private, .full_name] | @tsv'
)

if [[ ${#ENTRIES[@]} -eq 0 ]]; then
  echo "ERROR: no repos found. Check the token scopes / affiliation." >&2
  exit 1
fi
total=${#ENTRIES[@]}
echo "Found ${total} repositories; backing up to ${DRIVE_REMOTE}:${DRIVE_ROOT}"

# Clone + sync one repo with ALL tool output captured to a per-repo log file.
# On success that log is discarded (the public log shows only the label).
# On failure a sanitized tail is printed instead: the full name, the bare
# repo name, and the auth header are replaced before anything is shown.
backup_one() {
  local repo="$1" dest="$2"
  if [[ -d "$dest" ]]; then
    # Reused local checkout (when run on your own machine): update in place.
    git -C "$dest" -c "http.extraHeader=${AUTH_HEADER}" fetch --prune origin
  else
    git -c "http.extraHeader=${AUTH_HEADER}" clone --mirror \
      "https://github.com/${repo}.git" "$dest"
  fi

  # LFS objects live outside a plain mirror clone; fetch them if present.
  # Soft-fail: most repos have no LFS, and we still want the git history.
  git -C "$dest" lfs fetch --all || true

  # Belt-and-braces: the remote URL stored in the backup must be token-free.
  git -C "$dest" remote set-url origin "https://github.com/${repo}.git"

  # rclone sync uploads only what changed since last week. A repo deleted on
  # GitHub is NOT deleted here, so its last backup survives on Drive.
  rclone sync "$dest" "${DRIVE_REMOTE}:${DRIVE_ROOT}/${repo}.git" \
    --create-empty-src-dirs --transfers 8 --checkers 8 --retries 3 || return 1

  # Browsable source snapshot: a zip of the default branch's working tree
  # (git archive of HEAD; export-ignore files excluded, LFS files remain
  # pointer files). Sits next to the mirror as <repo>.src.zip.
  if git -C "$dest" rev-parse --verify HEAD >/dev/null 2>&1; then
    zip_tmp="$WORK_DIR/zips/${repo}.zip"
    mkdir -p "$(dirname "$zip_tmp")"
    git -C "$dest" archive --format=zip --output="$zip_tmp" HEAD || return 1
    rclone copyto "$zip_tmp" "${DRIVE_REMOTE}:${DRIVE_ROOT}/${repo}.src.zip" || return 1
  fi

  # API metadata the mirror cannot contain: issues, PRs/reviews/comments,
  # releases (+asset binaries), labels, milestones, collaborators,
  # rulesets/branch protection, wiki mirror, recent Actions runs, and
  # security alerts where the token permits. See scripts/metadata.sh.
  meta_dir="$WORK_DIR/metadata/${repo}"
  mkdir -p "$(dirname "$meta_dir")"
  "$SCRIPT_DIR/scripts/metadata.sh" "$repo" "$meta_dir" || return 1
  rclone sync "$meta_dir" "${DRIVE_REMOTE}:${DRIVE_ROOT}/${repo}-metadata" \
    --create-empty-src-dirs --transfers 8 --checkers 8 --retries 3 || return 1
}

failures=0
for ((i = 0; i < total; i++)); do
  IFS=$'\t' read -r is_private repo <<<"${ENTRIES[i]}"
  n=$((i + 1))

  # Defensive: full_name must look like owner/repo (no path traversal).
  if [[ ! "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
    echo "SKIP malformed entry ${n}/${total}" >&2
    failures=$((failures + 1))
    continue
  fi

  if [[ "$is_private" == "true" ]]; then
    label="private repository ${n}"
  else
    label="$repo"
  fi
  bare="${repo##*/}"
  dest="$WORK_DIR/mirrors/${repo}.git"
  mkdir -p "$(dirname "$dest")" "$WORK_DIR/logs"
  log_file="$WORK_DIR/logs/${n}.log"

  if backup_one "$repo" "$dest" >"$log_file" 2>&1; then
    echo "done [${n}/${total}] ${label}"
  else
    echo "FAILED [${n}/${total}] ${label}" >&2
    sed -e "s|${repo}|${label}|g" -e "s|${bare}|${label}|g" \
      -e "s|${AUTH_HEADER}|<redacted>|g" "$log_file" | tail -20 >&2
    failures=$((failures + 1))
  fi
done

if [[ $failures -gt 0 ]]; then
  echo "Finished with ${failures} failure(s)." >&2
  exit 1
fi
echo "Backup complete: all ${total} repositories synced."
