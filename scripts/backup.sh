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
unset _b64

# --- list every repo (including private ones the token can access) ----------
# (plain while-read instead of mapfile, so this also works on macOS bash 3.2)
REPOS=()
while IFS= read -r repo; do
  [[ -n "$repo" ]] && REPOS+=("$repo")
done < <(
  gh api --paginate \
    "user/repos?affiliation=${REPO_AFFILIATION}&visibility=all&per_page=100" \
    --jq '.[].full_name'
)

if [[ ${#REPOS[@]} -eq 0 ]]; then
  echo "ERROR: no repos found. Check the token scopes / affiliation." >&2
  exit 1
fi
echo "Found ${#REPOS[@]} repositories; backing up to ${DRIVE_REMOTE}:${DRIVE_ROOT}"

failures=0
for repo in "${REPOS[@]}"; do
  # Defensive: full_name must look like owner/repo (no path traversal, no surprises)
  if [[ ! "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
    echo "SKIP malformed repo name: $repo" >&2
    failures=$((failures + 1))
    continue
  fi

  dest="$WORK_DIR/mirrors/${repo}.git"
  mkdir -p "$(dirname "$dest")"
  echo "==> $repo"

  if [[ -d "$dest" ]]; then
    # Reused local checkout (when run on your own machine): update in place.
    git -C "$dest" -c "http.extraHeader=${AUTH_HEADER}" fetch --prune origin
  else
    git -c "http.extraHeader=${AUTH_HEADER}" clone --mirror \
      "https://github.com/${repo}.git" "$dest"
  fi

  # LFS objects live outside a plain mirror clone; fetch them if present.
  # Soft-fail: most repos have no LFS, and we still want the git history.
  git -C "$dest" lfs fetch --all >/dev/null 2>&1 || true

  # Belt-and-braces: the remote URL stored in the backup must be token-free.
  git -C "$dest" remote set-url origin "https://github.com/${repo}.git"

  # rclone sync uploads only what changed since last week. A repo deleted on
  # GitHub is NOT deleted here, so its last backup survives on Drive.
  if ! rclone sync "$dest" "${DRIVE_REMOTE}:${DRIVE_ROOT}/${repo}.git" \
      --create-empty-src-dirs --transfers 8 --checkers 8 --retries 3; then
    echo "FAILED: $repo" >&2
    failures=$((failures + 1))
  fi
done

if [[ $failures -gt 0 ]]; then
  echo "Finished with ${failures} failure(s)." >&2
  exit 1
fi
echo "Backup complete: all ${#REPOS[@]} repositories synced."
