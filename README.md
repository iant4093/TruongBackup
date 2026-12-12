<div align="center">

<img src="public/app-icon.svg" width="96" alt="TruongBackup app icon">

# TruongBackup

Automated mirror backups of every GitHub repository — public and private — to Google Drive, orchestrated from a public repo that contains no project code.

[Build status](https://github.com/iant4093/TruongBackup/actions) · [Scheduled backups](https://github.com/iant4093/TruongBackup/actions/workflows/backup.yml) · [Report an issue](https://github.com/iant4093/TruongBackup/issues)

![GitHub Actions](https://img.shields.io/badge/GitHub%20Actions-hourly-2088FF?style=for-the-badge&logo=githubactions&logoColor=white)
![Google Drive](https://img.shields.io/badge/Google%20Drive-Github%20Backups-34A853?style=for-the-badge&logo=googledrive&logoColor=white)
![rclone](https://img.shields.io/badge/rclone-sync-lightgrey?style=for-the-badge)
![Platforms](https://img.shields.io/badge/runners-ubuntu--latest-555555?style=for-the-badge)
[![Backup](https://github.com/iant4093/TruongBackup/actions/workflows/backup.yml/badge.svg)](https://github.com/iant4093/TruongBackup/actions/workflows/backup.yml)

</div>

---

TruongBackup keeps a complete bare mirror of every repository the backup token can access — all branches, tags, and history — in the `Github Backups` folder on Google Drive. Backups run hourly on GitHub-hosted runners and upload only what changed since the previous run, so each repo on Drive is always one working `git clone` away from a full restore.

The orchestrator repo is public on purpose: public repositories receive unlimited minutes on standard GitHub-hosted runners, so recurring backups never consume the free private-repo allowance. Public means the *workflow code* is visible — private code is cloned inside an ephemeral runner, transferred directly to Drive, and never committed, published as an artifact, or written to logs.

## Features

**Complete mirrors**

- Bare `git clone --mirror` backups: every branch, tag, and commit, plus Git LFS objects where present.
- Private repositories included — enumeration uses the token's full repo visibility, not just public listings. Because workflow logs are public, private repositories appear there only as `private repository N` placeholders; per-repo tool output is captured and never printed on success.
- Hourly schedule (at minute 37 every hour, UTC) with manual dispatch from the Actions tab. Because GitHub's cron trigger is best effort (and had never fired for this repo), each run also starts the next one at the following minute 37; cancelling a run stops that chain, and any manual run restarts it.
- Incremental runs: a repo whose branches and tags are unchanged since its last backup is skipped (one `git ls-remote` per repo), and a changed repo is updated in place from its Drive copy, so only the new pack is uploaded instead of the whole repo. Every mirror is still fully refreshed and verified at least once a day. The last backed-up ref state per repo is kept in `.state/` on Drive.
- Repositories deleted or renamed on GitHub are retained on Drive, so the last good backup survives. A count-only orphan check each run reports how many such frozen folders exist (names never printed); they are never auto-deleted.
- A browsable `<repo>.src.zip` snapshot of the default branch's working tree sits next to every mirror — unzip for plain source files, no git required.
- A `<repo>-metadata/` snapshot exports what git cannot contain: issues, pull requests with reviews and comments, releases (metadata for all; asset binaries for the latest release only, to bound storage), labels, milestones, collaborators, rulesets and default-branch protection, a recent Actions runs list, security alerts where the token permits, and a mirror of the wiki when one is enabled.

**Safe by design**

- The public repo holds only the workflow and backup script — no backed-up code is ever stored in git.
- Credentials live exclusively in encrypted Actions secrets. The built-in `GITHUB_TOKEN` is never used to reach backed-up repos and is not saved in git config; it only opens and closes the generic failure issue and starts the next run. A private repo's failure output is cut to its error lines with ref names and paths removed before it reaches the public log.
- Git authentication travels in an HTTP header rather than a credential URL, and every mirror's remote is reset to a clean `https://github.com/...` URL before upload, so no token can be backed up inside a `.git/config`.
- A concurrency guard prevents overlapping runs, and jobs are capped at six hours.
- Failed runs open a single generic `Backup failed` issue (run link only — no repo names or credentials) that auto-closes on the next success; an optional `HEALTHCHECK_URL` secret enables an external dead-man's-switch ping on every run outcome.
- A history-divergence guard snapshots the previous Drive mirror, metadata, and source zip into `.snapshots/<repo>/<timestamp>/` before sync when upstream deletes a branch/tag or force-pushes (ordinary fast-forward pushes trigger nothing); an emptied repo's mirror sync is skipped entirely so its last backup cannot be wiped. Deletions visible only via the API (an issue/PR removed upstream, or the latest stable release changing/vanishing) likewise snapshot the previous metadata JSONs before sync. The newest three snapshots per repo are kept, bounding snapshot storage to roughly three times the mirror+zip+metadata size of any repeatedly rewritten repo.
- An optional rclone `crypt` remote encrypts file names and contents before they reach Drive.

**Recoverable**

- One folder per repository under `Github Backups/<owner>/<repo>.git`, restorable with a standard `git clone` from the bare mirror.
- The same script runs on a local machine with `GH_TOKEN` and `RCLONE_CONFIG` set, with no GitHub-hosted runner involved.

## Where backups live

```text
Google Drive/Github Backups/
└── <owner>/
    ├── <repo>.git/          Bare mirror: all branches, tags, history (+ LFS objects)
    └── <repo>.git/
```

## Configuration

| Kind   | Name                  | Purpose                                                                 |
|--------|-----------------------|-------------------------------------------------------------------------|
| Secret | `BACKUP_GITHUB_TOKEN` | Read access to all repositories, including private ones                 |
| Secret | `RCLONE_CONFIG`       | Full `rclone.conf` for the Google Drive remote                          |
| Var    | `DRIVE_REMOTE`        | rclone remote name (default `gdrive`; `crypt` for the encrypted layer)  |
| Var    | `DRIVE_ROOT`          | Drive folder (default `Github Backups`)                                 |
| Var    | `REPO_AFFILIATION`    | GitHub API affiliation filter (default `owner`)                         |

## Restoring a repository

Download the mirror with rclone, recreate the empty `refs` folders (git needs them, and they are missing when every ref is packed or when a folder is downloaded from the Drive website), then clone it:

```bash
rclone copy --create-empty-src-dirs "gdrive:Github Backups/<owner>/<repo>.git" ./<repo>.git
mkdir -p ./<repo>.git/refs/heads ./<repo>.git/refs/tags
git clone ./<repo>.git <repo>-work
```

To restore a pre-divergence copy from `.snapshots/<owner>/<repo>/<timestamp>/`:

```bash
rclone copy --create-empty-src-dirs "gdrive:Github Backups/.snapshots/<owner>/<repo>/<timestamp>/mirror" ./restored.git
mkdir -p ./restored.git/refs/heads ./restored.git/refs/tags
git clone ./restored.git <repo>-work
```

That snapshot's metadata JSONs are in its `metadata/` folder. For a repo that uses Git LFS, run `git lfs fetch --all` and `git lfs checkout` inside the clone to pull the large files from the restored mirror.

## Tech stack

| Area | Technologies |
|---|---|
| Automation | GitHub Actions on `ubuntu-latest`, hourly self-dispatch chain with cron as a backup, plus manual dispatch, Dependabot for Actions updates |
| Enumeration | GitHub REST API via `gh api --paginate` (`user/repos`, all visibilities) |
| Mirroring | `git clone --mirror` / `git fetch --prune`, `git lfs fetch --all` |
| Transfer | rclone `sync`/`copyto` to Google Drive (`gdrive` remote, optional `crypt` layer); GitHub REST API metadata snapshots via `gh api` |
| Credentials | Encrypted repository secrets only — a read-only repo token and an rclone OAuth config |

## Repository layout

```text
.
├── .github/
│   ├── workflows/backup.yml   Scheduled GitHub → Drive backup workflow
│   └── dependabot.yml         Weekly GitHub Actions updates
├── scripts/backup.sh          Mirror enumeration, cloning, sanitize, zip, and sync
├── scripts/metadata.sh        Per-repo GitHub API metadata export (issues/PRs/releases/wiki)
├── scripts/expand_lfs_zip.py  Replaces LFS pointer files in source zips with real objects
├── public/app-icon.svg        TruongTemplate dark-slate app icon
├── .gitignore                 OS junk, secrets, build outputs, local agent files
└── README.md
```

TruongBackup is licensed under the MIT License.
