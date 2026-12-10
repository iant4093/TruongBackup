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
# Exported so scripts/metadata.sh can verify existing Drive release assets
# instead of re-downloading them on every hourly run.
export DRIVE_REMOTE DRIVE_ROOT

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT
RUN_TS="$(date -u +%Y%m%dT%H%M%SZ)"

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

# --- ref listing / divergence snapshots --------------------------------------
# A rolling mirror overwrites whatever Drive had. To protect against
# accidental loss (deleted branch/tag, force-push rewrite, emptied repo),
# the previous Drive artifacts are snapshotted before sync IF upstream
# history diverged from what Drive holds: a stored ref missing upstream,
# or a changed ref whose old commit is not an ancestor of the new one.
# Ordinary fast-forward pushes (old commit still an ancestor) trigger no
# snapshot. Snapshots live at .snapshots/<repo>/<timestamp>/ and the
# newest 3 per repo are kept. refs/pull/* are excluded from detection:
# PR merge refs legitimately change on every PR update.
refs_from_packed_file() {
  awk '!/^#/ && !/^\^/ && NF == 2 {print $2" "$1}' "$1" 2>/dev/null | sort
}

list_local_refs() {
  local dest="$1" out="$2"
  local tmp="$WORK_DIR/.refs-raw"
  : >"$tmp"
  if [[ -f "$dest/packed-refs" ]]; then
    refs_from_packed_file "$dest/packed-refs" >>"$tmp"
  fi
  if [[ -d "$dest/refs" ]]; then
    find "$dest/refs" -type f | sort | while IFS= read -r f; do
      rel="${f#"$dest"/}"
      h="$(tr -d ' \r\n' <"$f")"
      if [[ -n "$h" ]]; then
        printf '%s %s\n' "$rel" "$h"
      fi
    done >>"$tmp"
  fi
  awk '{m[$1] = $2} END {for (k in m) print k" "m[k]}' "$tmp" | sort >"$out"
}

list_remote_refs() {
  local repo="$1" out="$2"
  local root="${DRIVE_REMOTE}:${DRIVE_ROOT}/${repo}.git"
  local tmp="$WORK_DIR/.refs-raw" packed="$WORK_DIR/.remote-packed"
  : >"$tmp"
  : >"$packed"
  rclone cat "${root}/packed-refs" >"$packed" 2>/dev/null || true
  if [[ -s "$packed" ]]; then
    refs_from_packed_file "$packed" >>"$tmp"
  fi
  rclone lsf --recursive "${root}/refs" 2>/dev/null | while IFS= read -r p; do
    case "$p" in
      */) continue ;;
      "") continue ;;
    esac
    h="$(rclone cat "${root}/refs/${p}" 2>/dev/null | tr -d ' \r\n')"
    if [[ -n "$h" ]]; then
      printf 'refs/%s %s\n' "$p" "$h"
    fi
  done >>"$tmp"
  awk '{m[$1] = $2} END {for (k in m) print k" "m[k]}' "$tmp" | sort >"$out"
}

# True when the commit an old ref pointed at is still contained in some
# current upstream ref, i.e. nothing would be lost by following upstream.
still_reachable() {
  local dest="$1" hash="$2" commit
  commit="$(git -C "$dest" rev-parse -q --verify "${hash}^{commit}" 2>/dev/null)" || return 1
  [[ -n "$(git -C "$dest" for-each-ref --count=1 --contains "$commit" 2>/dev/null)" ]]
}

# Copy the current Drive artifacts for one repo into a timestamped snapshot
# (mirror + metadata JSONs + source zip; release-asset binaries excluded —
# they are latest-only by policy and re-downloadable from the release).
# Prunes to the newest 3 snapshots for that repo.
# Scope "all" (default) copies mirror+metadata+zip; scope "metadata"
# copies only the metadata JSONs (used when only API data diverged, by
# which point the mirror on Drive is already the new one).
snapshot_current() {
  local repo="$1"
  local scope="${2:-all}"
  local bare="${repo##*/}"
  local root="${DRIVE_REMOTE}:${DRIVE_ROOT}"
  local snap="${root}/.snapshots/${repo}/${RUN_TS}"
  echo "snapshot: upstream diverged or was emptied; preserving current Drive backup under .snapshots/${repo}/${RUN_TS}"
  if [[ "$scope" != "metadata" ]]; then
    rclone copy "${root}/${repo}.git" "${snap}/mirror" || return 1
  fi
  if rclone lsl "${root}/${repo}-metadata/repo.json" >/dev/null 2>&1; then
    rclone copy "${root}/${repo}-metadata" "${snap}/metadata" \
      --exclude "release-assets/**" || true
  fi
  if [[ "$scope" != "metadata" ]] && rclone lsl "${root}/${repo}.src.zip" >/dev/null 2>&1; then
    rclone copyto "${root}/${repo}.src.zip" "${snap}/${bare}.src.zip" || true
  fi
  local names count oldest
  names="$(rclone lsd "${root}/.snapshots/${repo}" 2>/dev/null | awk '{print $NF}' | sort)"
  count="$(printf '%s\n' "$names" | grep -c . || true)"
  while [[ "$count" -gt 3 ]]; do
    oldest="$(printf '%s\n' "$names" | head -1)"
    rclone purge "${root}/.snapshots/${repo}/${oldest}" || break
    names="$(printf '%s\n' "$names" | tail -n +2)"
    count=$((count - 1))
  done
}

# Clone + sync one repo with ALL tool output captured to a per-repo log file.
# On success that log is discarded (the public log shows only the label).
# On failure a sanitized tail is printed instead: the full name, the bare
# repo name, and the auth header are replaced before anything is shown.
backup_one() {
  local repo="$1" dest="$2"
  local local_refs="$WORK_DIR/current.refs" remote_refs="$WORK_DIR/remote.refs"
  local skip_mirror=0 diverged=0 ref old_hash new_hash
  local meta_diverged=0 remote_latest="" local_latest="" remote_meta="" missing="" asset_files=()
  local spec="" kind="" key=""
  if [[ -d "$dest" ]]; then
    # Reused local checkout (when run on your own machine): update in place.
    git -C "$dest" -c "http.extraHeader=${AUTH_HEADER}" fetch --prune origin
  else
    git -c "http.extraHeader=${AUTH_HEADER}" clone --mirror \
      "https://github.com/${repo}.git" "$dest"
  fi

  # LFS objects live outside a plain mirror clone. Seed them from the copy
  # already on Drive so only new objects are downloaded from GitHub (a full
  # LFS re-download every hour would use up the LFS bandwidth allowance).
  # The auth header is scoped to github.com so it is never sent to the LFS
  # storage host. A failure fails this repo's backup instead of hiding it;
  # repos without LFS make this a no-op.
  rclone copy "${DRIVE_REMOTE}:${DRIVE_ROOT}/${repo}.git/lfs/objects" "$dest/lfs/objects" \
    --transfers 8 --checkers 8 --retries 3 2>/dev/null || true
  git -C "$dest" -c "http.https://github.com/.extraHeader=${AUTH_HEADER}" lfs fetch --all

  # Belt-and-braces: the remote URL stored in the backup must be token-free.
  git -C "$dest" remote set-url origin "https://github.com/${repo}.git"

  # Divergence / zero-ref guard, evaluated against the refs currently
  # stored on Drive BEFORE overwriting the mirror:
  #  - zero upstream refs while Drive holds refs: snapshot, then SKIP the
  #    mirror sync so an emptied repo cannot wipe its own backup.
  #  - a Drive ref whose commit no longer exists in any upstream ref
  #    (force-push, or an unmerged branch deleted), or a deleted tag:
  #    snapshot first, then sync (the mirror follows upstream, but the
  #    previous state remains recoverable under .snapshots/). Deleting a
  #    branch that was already merged loses nothing, so it takes no
  #    snapshot and cannot push a real one out of the newest three.
  list_local_refs "$dest" "$local_refs"
  list_remote_refs "$repo" "$remote_refs"
  if [[ ! -s "$local_refs" && -s "$remote_refs" ]]; then
    echo "warning: upstream has zero refs while Drive holds a backup; preserving it"
    snapshot_current "$repo" || return 1
    skip_mirror=1
  else
    while IFS=' ' read -r ref old_hash; do
      case "$ref" in
        refs/pull/*) continue ;;
      esac
      new_hash="$(awk -v r="$ref" '$1 == r {v = $2} END {print v}' "$local_refs")"
      if [[ "$new_hash" == "$old_hash" ]]; then
        continue
      fi
      if [[ -z "$new_hash" && "$ref" == refs/tags/* ]]; then
        diverged=1
        break
      fi
      if ! still_reachable "$dest" "$old_hash"; then
        diverged=1
        break
      fi
    done <"$remote_refs"
    if [[ "$diverged" -eq 1 ]]; then
      snapshot_current "$repo" || return 1
    fi
  fi

  # rclone sync uploads only what changed since last run. A repo that has
  # disappeared from the GitHub listing is never visited, so its last
  # backup on Drive survives untouched (see the orphan check below).
  if [[ "$skip_mirror" -eq 0 ]]; then
    rclone sync "$dest" "${DRIVE_REMOTE}:${DRIVE_ROOT}/${repo}.git" \
      --create-empty-src-dirs --transfers 8 --checkers 8 --retries 3 || return 1
  fi

  # Browsable source snapshot: a zip of the default branch's working tree
  # (git archive of HEAD; export-ignore files excluded, LFS files remain
  # pointer files). Sits next to the mirror as <repo>.src.zip.
  if git -C "$dest" rev-parse --verify HEAD >/dev/null 2>&1; then
    zip_tmp="$WORK_DIR/zips/${repo}.zip"
    mkdir -p "$(dirname "$zip_tmp")"
    git -C "$dest" archive --format=zip --output="$zip_tmp" HEAD || return 1
    # Replace any LFS pointer entries with the real objects from the
    # mirror's LFS store so the zip is genuinely browsable/runnable.
    python3 "$SCRIPT_DIR/scripts/expand_lfs_zip.py" "$zip_tmp" "$dest/lfs/objects" || return 1
    rclone copyto "$zip_tmp" "${DRIVE_REMOTE}:${DRIVE_ROOT}/${repo}.src.zip" || return 1
  fi

  # API metadata the mirror cannot contain: issues, PRs/reviews/comments,
  # releases (+asset binaries), labels, milestones, collaborators,
  # rulesets/branch protection, wiki mirror, recent Actions runs, and
  # security alerts where the token permits. See scripts/metadata.sh.
  meta_dir="$WORK_DIR/metadata/${repo}"
  mkdir -p "$(dirname "$meta_dir")"
  "$SCRIPT_DIR/scripts/metadata.sh" "$repo" "$meta_dir" || return 1

  # Metadata-divergence guard: the git-ref snapshot above cannot see
  # API-only deletions. If an issue/PR/comment present in Drive's last
  # metadata snapshot is gone from the fresh export, or the latest stable
  # release changed/vanished, snapshot the OLD metadata JSONs before sync.
  meta_diverged=0
  for spec in "issues:number" "pulls:number" "issue-comments:id" "pull-comments:id"; do
    kind="${spec%%:*}"
    key="${spec##*:}"
    remote_meta="$WORK_DIR/remote-$kind.json"
    if rclone cat "${DRIVE_REMOTE}:${DRIVE_ROOT}/${repo}-metadata/$kind.json" \
      >"$remote_meta" 2>/dev/null && [[ -s "$remote_meta" && -f "$meta_dir/$kind.json" ]]; then
      missing="$(jq -r ".[].${key}" "$remote_meta" 2>/dev/null | while IFS= read -r num; do
        jq -e --argjson n "$num" --arg k "$key" 'map(.[$k]) | index($n) == null' "$meta_dir/$kind.json" >/dev/null 2>&1 && echo x
      done | wc -l | tr -d ' ')"
      if [[ "$missing" -gt 0 ]]; then
        meta_diverged=1
      fi
    fi
  done
  remote_latest="$(rclone cat "${DRIVE_REMOTE}:${DRIVE_ROOT}/${repo}-metadata/releases.json" 2>/dev/null \
    | jq -r 'map(select(.prerelease == false and .draft == false)) | first | .tag_name // empty' 2>/dev/null || true)"
  local_latest="$(jq -r 'map(select(.prerelease == false and .draft == false)) | first | .tag_name // empty' "$meta_dir/releases.json" 2>/dev/null || true)"
  if [[ -n "$remote_latest" && "$remote_latest" != "$local_latest" ]]; then
    meta_diverged=1
  fi
  if [[ "$meta_diverged" -eq 1 ]]; then
    snapshot_current "$repo" metadata || return 1
  fi

  # Sync metadata JSON/wiki with release assets EXCLUDED, then sync the
  # assets separately ONLY if this run actually downloaded files. When
  # metadata.sh skipped the download (Drive copy already complete), the
  # local release-assets dir is empty/absent — syncing it wholesale would
  # delete the good Drive copies, so it must not run in that case.
  rclone sync "$meta_dir" "${DRIVE_REMOTE}:${DRIVE_ROOT}/${repo}-metadata" \
    --create-empty-src-dirs --exclude "release-assets/**" \
    --transfers 8 --checkers 8 --retries 3 || return 1
  asset_files=("$meta_dir"/release-assets/*/*)
  if [[ -e "${asset_files[0]}" ]]; then
    rclone sync "$meta_dir/release-assets" \
      "${DRIVE_REMOTE}:${DRIVE_ROOT}/${repo}-metadata/release-assets" \
      --create-empty-src-dirs --transfers 8 --checkers 8 --retries 3 || return 1
  fi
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

# --- orphan check (count only, names never printed) -------------------------
# A mirror on Drive whose repo is absent from the current GitHub listing
# (deleted, renamed, transferred, or token lost access) is left untouched
# as a frozen last backup. This reports how many exist so growth of
# orphaned storage is visible in the (public) log without naming any repo.
existing=0
orphans=0
while IFS= read -r owner; do
  [[ -n "$owner" ]] || continue
  while IFS= read -r d; do
    case "$d" in
      *.git) ;;
      *) continue ;;
    esac
    existing=$((existing + 1))
    key="${owner}/${d%.git}"
    found=0
    for e in "${ENTRIES[@]}"; do
      IFS=$'\t' read -r _ip rp <<<"$e"
      if [[ "$rp" == "$key" ]]; then
        found=1
        break
      fi
    done
    if [[ "$found" -eq 0 ]]; then
      orphans=$((orphans + 1))
    fi
  done < <(rclone lsd "${DRIVE_REMOTE}:${DRIVE_ROOT}/${owner}" 2>/dev/null | awk '{print $NF}')
done < <(rclone lsd "${DRIVE_REMOTE}:${DRIVE_ROOT}" 2>/dev/null | awk '{print $NF}' | grep -v '^\.snapshots$')
echo "Drive orphan check: ${existing} mirror folder(s) on Drive, ${orphans} orphaned (not in current GitHub listing; left untouched)."

if [[ $failures -gt 0 ]]; then
  echo "Finished with ${failures} failure(s)." >&2
  exit 1
fi
echo "Backup complete: all ${total} repositories synced."
