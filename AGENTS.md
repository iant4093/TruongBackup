# Repository Hygiene & Agent Rules

Copy this file into a new repository as `AGENTS.md` (or add to your project instructions) to keep every repo clean and consistent.

## Documentation Rule — `README.md` Only

- **`README.md` is the only tracked Markdown documentation file** in the repository (alongside `docs/screenshots/*.webp` images embedded in the README).
- **Do not commit** architecture guides, product plans, design-system specs, review notes, changelogs, migration guides, or scratch writeups (e.g., `PLAN.md`, `ARCHITECTURE.md`, `DESIGN.md`, `docs/*.md`).
- Keep `README.md` concise and aligned with `TruongTemplate/readme/README-TEMPLATE.md`.

## Keep Local-Only Work Out of Git

Never commit any of the following to a repository — keep them local and untracked (see `gitignore.template`):

- **Local agent artifacts & planning files:** `PLAN.md`, `TODO.md`, `NOTES.md`, `START_HERE.md`, `.gemini/`, `.claude/`, `.cursor/`, `Evidence/`, `TestWork/`, `scratch/`.
- **Non-CI test, debug, and spike scripts:** one-off reproduction scripts, manual benchmarks, local smoke harnesses, prototypes, or ad-hoc data fixtures not run by CI.
- **Temporary work & build outputs:** `tmp/`, `temp/`, `*.log`, `*.part`, `dist/`, `build/`, `target/`, `node_modules/`, downloaded sidecar binaries, and local SQLite/state files.
- **Secrets & credentials:** `.env*`, signing keys (`*.key`, `*.p12`, `*.pem`), OAuth tokens, and `rclone.conf`.

## Pre-Commit Check

Before every commit or push:

1. Run `git status` and inspect every untracked and modified file.
2. Verify no extra `.md` docs, agent artifacts, non-CI scripts, or temp files are staged.
3. Run the repo's CI checks locally (lint, typecheck, unit tests, build).
