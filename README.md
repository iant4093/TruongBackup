<div align="center">

<img src="public/app-icon.svg" width="96" alt="TruongBackup app icon">

# TruongBackup

Hourly mirror backups of every GitHub repository, public and private, to Google Drive.

[![Backup](https://github.com/iant4093/TruongBackup/actions/workflows/backup.yml/badge.svg)](https://github.com/iant4093/TruongBackup/actions/workflows/backup.yml)

</div>

TruongBackup keeps a full bare mirror of every repository the backup token can see (all branches, tags and history) in the `Github Backups` folder on Google Drive. It runs every hour on GitHub-hosted runners and uploads only what changed. This repo is public so the runs cost no private Actions minutes; it holds only the workflow and scripts, never backed-up code.

## Features

- **Full mirrors:** `git clone --mirror` with Git LFS, plus a `<repo>.src.zip` of the default branch for quick browsing.
- **What git can't hold:** issues, pull requests and reviews, releases, labels, milestones, rulesets and more, exported per repo.
- **Incremental:** unchanged repos are skipped with one `git ls-remote`; changed ones are updated in place from their Drive copy.
- **Nothing lost:** deleted or renamed repos stay on Drive, and a force-push or deleted branch first snapshots the old copy into `.snapshots/`.
- **Private stays private:** private repos show only as `private repository N` in public logs, tokens never end up in a backed-up `.git/config`, and an optional rclone `crypt` remote encrypts names and contents.
- **Watched:** a failed run opens one generic `Backup failed` issue that closes itself on the next success; `HEALTHCHECK_URL` can ping an outside monitor.

## Configuration

| Kind | Name | Purpose |
|---|---|---|
| Secret | `BACKUP_GITHUB_TOKEN` | Read access to every repository, private ones included |
| Secret | `RCLONE_CONFIG` | Full `rclone.conf` for the Google Drive remote |
| Variable | `DRIVE_REMOTE` | rclone remote name (default `gdrive`; `crypt` for encryption) |
| Variable | `DRIVE_ROOT` | Drive folder (default `Github Backups`) |
| Variable | `REPO_AFFILIATION` | Which repos to include (default `owner`) |

## Restore a repository

```bash
rclone copy --create-empty-src-dirs "gdrive:Github Backups/<owner>/<repo>.git" ./<repo>.git
mkdir -p ./<repo>.git/refs/heads ./<repo>.git/refs/tags   # git needs these folders
git clone ./<repo>.git <repo>-work
```

Older copies are under `Github Backups/.snapshots/<owner>/<repo>/<timestamp>/mirror`. For Git LFS, run `git lfs fetch --all && git lfs checkout` in the clone.

## Tech

| Area | Stack |
|---|---|
| Automation | GitHub Actions on `ubuntu-latest`, hourly self-dispatch with cron as a backup, six-hour cap, no overlapping runs |
| Mirroring | `gh api` for the repo list and metadata, `git clone --mirror` / `git fetch --prune`, `git lfs` |
| Transfer | rclone to Google Drive, optional `crypt` layer |

The same `scripts/backup.sh` runs on any machine with `GH_TOKEN` and `RCLONE_CONFIG` set. TruongBackup is licensed under the [MIT License](LICENSE).
