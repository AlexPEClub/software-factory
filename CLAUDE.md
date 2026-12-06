# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this repo is

A self-hosted "software factory": a long-running runner on a Linux VPS polls GitHub issues labelled `factory`, and for each issue starts a Docker container running the Claude Code CLI headless (`claude -p`) to check, build and independently accept the work, ending in a pull request that a human merges. Everything user-facing (README, docs, playbooks, skills, issue comments, log messages, code comments) is written in **German**; keep it that way when editing.

This fork has the optional Matt Pocock workflow (`workflows/pocock/`) applied on top of upstream `AlexPEClub/software-factory`. The default workflow stays `starter-kit`; don't change defaults in `factory.config.example.json`.

## Commands

```bash
node --test runner/main.test.ts                      # all runner tests (Node 22.6+, no GitHub/Docker/tokens needed)
node --test --test-name-pattern "factory-verify" runner/main.test.ts   # single test by name
bash -n image/entrypoint.sh                          # syntax-check shell scripts after editing
```

There is no package.json, build step or linter. The runner is executed in production with **Bun** (`bun run runner/main.ts`, see `deploy/software-factory.service`), but tests run under **Node's** native TypeScript stripping. Consequences:
- Only use erasable TS syntax (no enums, namespaces, parameter properties).
- Bun APIs (`Bun.spawn`, `Bun.sleep`) may only be used inside functions; the tests stub `globalThis.Bun.spawn` to fake `gh`/`docker` calls (see the `finish` tests in `runner/main.test.ts`).
- `factory-verify` is tested by executing the real script from `image/bin/` against temp git repos.

Server-side (not runnable here): `./setup.sh` installs everything and builds the job image (`docker build -t software-factory-job:latest -f image/Dockerfile .`, build context is the repo root); `factory-rollout` pulls, rebuilds the image and restarts the service; `factory-stats` (`scripts/factory-stats.ts`, run with Bun) reads `/var/lib/software-factory/metrics.jsonl`; `factory-improve` requests an improvement run.

## Architecture

Three layers that communicate only through files, env vars, GitHub labels and HTML comment markers:

1. **Runner** (`runner/main.ts`, single file). Every `pollSeconds` it runs `tick()`:
   - evaluates finished containers via `finish()` (reads `status.json`, `verify.json`, `claude.jsonl` from the job dir, writes `metrics.jsonl` and `runs/*.json`, posts a failure comment if the result is invalid), kills timed-out ones;
   - per repo, `tickRepo()` derives the next **phase** (`check` | `build` | `accept`) and **mode** (`new` | `answer` | `change-request` | `retry` | `rework`) from the issue's `factory:<status>` label, the last factory marker comment and whether a trusted human commented since; then `launch()` starts a container if a slot in the shared `maxParallel` pool is free;
   - syncs the GitHub Project board, password-protected per-PR previews (Caddy + `image/preview.sh`), and the optional improvement run (`image/improve.sh` + `playbooks/improve.md`, opens a PR against `factoryRepo`).
   The runner never writes code. All state lives in GitHub (labels, comments) plus `/var/lib/software-factory/{jobs,scenarios,state,runs}`; config at `/etc/software-factory/config.json` (`FACTORY_CONFIG`), defaults in `loadConfig()`.

2. **Job image** (`image/`). `entrypoint.sh` clones the repo into `/work/repo`, checks out `factory/<issue>`, runs `.factory/setup.json` → `install`, and calls `claude -p` with the playbook appended as system prompt. For `WORKFLOW=pocock` + `PHASE=build` it instead chains several `claude -p` calls (`/to-tickets` → `/implement-spec` → finish, or `/implement` for rework/change requests), each prompted by `workflows/pocock/steps/*.md`, and appends a synthetic combined `result` line to `claude.jsonl`. Agent tools in `image/bin/`:
   - `factory-report <stage>`: the agent's only way to report progress. Swaps the issue label, posts a comment with a `<!-- software-factory:<status>:<phase> -->` marker and writes `/work/status.json`. Stage → status mapping lives here and must stay consistent with `STATUS`/`endStates` in the runner and `reported_end()` in `entrypoint.sh`.
   - `factory-verify`: runs `.factory/setup.json` → `checks` on HEAD, writes `/work/verify.json` + `verify.md`.
   - `factory-screenshot`: Playwright screenshots for PRs.

3. **Prompts** (no code): `playbooks/factory.md` (copied to `/factory/playbook.md`, used for starter-kit) or `workflows/<name>/playbook.md` if present; `workflows/<name>/workflow.md` + `skills/` (installed as user skills in the container); stack packs in `workflows/starter-kit/stacks/`. `local-skills/` (`init`, `write-spec`, `to-factory`) run on the user's own machine, symlinked by `scripts/install-local-skills.sh`.

### Invariants enforced by the runner (security-relevant, covered by tests)

- A build only counts if `verify.json` is green **on exactly the pushed commit** of `factory/<n>` and the PR does not touch `features/*/spec.md` (`checkBuild`). The spec is a human-owned contract.
- Test scenarios are written by the check phase to a dir outside the repo, mounted rw only for `check`, ro for `accept`, never for `build`.
- Only marker comments from the factory's own GitHub login count as state; comments from users not in `allowedUsers` (plus own login) are hidden from the agent in `buildPrompt` and don't trigger resumes.
- The runner runs as root but job dirs are container-writable: read/write them only via `readJobFile`/`writeJobFile`/`readJobJson` (no symlink following, no FIFOs). Pass text destined for GitHub through `redact()`.
- Agents never merge; after `maxReworks` failed acceptance rounds the PR goes to review marked unresolved, never as passed. A lost job is auto-restarted once (`lostJob`).

### Adding a workflow

A workflow is `workflows/<name>/` with `workflow.md`, optional `skills/`, optional `playbook.md` and (if it needs custom build steps) `steps/*.md` plus a branch in `entrypoint.sh` and `buildPrompt`. Selected via `workflow` in the config.

### Target repos

Each target repo needs `.factory/setup.json` (`install`, `dev` with `$PORT`, `checks` map) and may provide `.factory/Dockerfile` building on the factory image (runner builds and caches it per Dockerfile sha + base image id in `imageFor`). Specs live in `features/<PROJ-ID>-<slug>/spec.md` (starter-kit) or in the issue body itself (pocock; sub-issues are ignored by the runner).
