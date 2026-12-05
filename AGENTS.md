# Agent Notes

This is a Swift Package macOS app for RepoPrompt CE.

Prefer the coordinated developer daemon (`make dev-*`, see "Developer daemon / coordinated validation" below) for builds, runs, and tests. It runs every job through a lane-serialized queue so concurrent agents do not build, launch, or test over each other, and it returns a ticket for each job so long builds can be detached and checked on later instead of blocking. The plain `make` / `swift` / `./Scripts` commands shown below are the uncoordinated fallback for when the daemon is unavailable.

## RepoPrompt Server

Linux and `REPOPROMPT_SERVER_ONLY=1` builds use the server target graph (no AppKit). Contributor on-ramp: [`docs/server/getting-started.md`](docs/server/getting-started.md).

```bash
make dev-server-build
make dev-server-test
```

First-run boot does not need TLS files or a client certificate. Open `/portal/` and create the operator password. Mutual TLS remains optional for production. Integration HMAC files are optional.

## Sandbox fast path

- Work in an isolated worktree based on `sandbox` and implement a coherent feature slice before integration.
- Run one focused daemon-coordinated batch after the slice is complete and before integration. Record the exact commands/results. Do not automatically run full root/provider suites, `pr-ready`, release lanes, test ledgers, or live app smoke.
- A clean cherry-pick or merge into `sandbox` does not require another test run. Rerun only tests whose covered code changed during conflict resolution or an intentional integration edit.
- Ordinary sandbox work does not require Context Builder, Oracle, a design review, or a review agent. Reserve them for genuine ambiguity, high-risk security/data migration design, or an explicit owner request.
- After successful delivery, remove the completed worktree, prune, and verify the worktree list. Preserve any dirty, unmerged, active, or shared worktree and report the blocker.

### Sandbox contribution safety

Stage only intended files. Sandbox commits and pushes use the lightweight modes:

```bash
.agents/skills/rpce-contribution-check/scripts/preflight.sh sandbox-commit
.agents/skills/rpce-contribution-check/scripts/preflight.sh sandbox-push
```

These retain whitespace checks, redacted staged/outgoing secret scans, a clean push boundary, and exact `sandbox` branch/upstream correctness. They intentionally skip repository guardrails and all lint/test/build lanes because the coherent slice already has one recorded focused batch.

### Upstream, production, and release contribution safety

For upstream pull requests, production/public releases, release candidates, or non-sandbox branches, use the full repository-local contribution modes:

```bash
.agents/skills/rpce-contribution-check/scripts/preflight.sh commit
.agents/skills/rpce-contribution-check/scripts/preflight.sh push
.agents/skills/rpce-contribution-check/scripts/preflight.sh pr-ready   # when PR-ready evidence is required
```

Those modes retain repository guardrails and the validation matrix. Release validation remains explicit through commands such as `make dev-release-preflight` / `make dev-release-artifact`. Obtain explicit approval immediately before force-push, history rewrite, branch/fork deletion, credential rotation, other destructive GitHub mutation, or visible app launch/relaunch/stop.

Local `docs/investigations/*.md` reports remain unignored for RepoPrompt tooling. Do not stage them unless intentionally requested.

## Run

```bash
make doctor     # verify Swift/Xcode command line tool setup, SDK, signing diagnostics, SwiftUI probe, and debug CLI status
make dev-run    # coordinated build, package, stop existing RepoPrompt, and launch the debug app
```

`make dev-run` routes through the developer daemon (see "Developer daemon / coordinated validation") and remains the ordinary FIFO coordinated launch path. For a user-directed newest lifecycle action, use `./conductor app relaunch`; the Finder launcher uses that operation when `python3` is available. The uncoordinated equivalents are `make run` or `./Scripts/run.sh`.

Debug packaging may auto-detect an Apple Development signing identity for a valid local app signature and persistent, team-isolated Keychain storage. Set `DEBUG_SECURE_STORAGE_BACKEND=alternate-in-memory` to opt out of persistence for a signed debug build. If no stable identity is available, set `ALLOW_ADHOC_SIGNING=1` to build an ad-hoc debug app; ad-hoc debug builds use ephemeral in-memory secure storage, so API keys and secure permission changes do not persist across launches. Release packaging requires `SIGN_IDENTITY` and continues to use real Keychain storage.

## Debug

Package without launching:

```bash
make dev-build                  # coordinated debug package (preferred)
make dev-codex-schema-check     # coordinated bounded Codex app-server schema drift check
# uncoordinated equivalents:
make build
./Scripts/package_app.sh debug
```

Use verbose shell tracing when packaging fails or hangs:

```bash
VERBOSE=1 ./Scripts/package_app.sh debug 2>&1 | tee /tmp/repoprompt-build.log
```

The debug app bundle is created through:

```text
.build/debug/RepoPrompt.app
```

SwiftPM’s architecture-specific build output is usually under:

```text
.build/arm64-apple-macosx/debug/
```

## Generated Xcode workspace

The repository-owned workspace is a disposable developer convenience under
`.build/xcode`; `Package.swift`, conductor, and `Scripts/package_app.sh` remain
authoritative.

```bash
make xcode                  # generate and open
make xcode-generate         # generate without opening
make xcode-validate         # explicit full validation with xcodebuild -list
make xcode-clean            # remove generated workspace metadata
```

`make xcode-validate` is the canonical generated-workspace check and runs through local `pr-ready` for Xcode workspace boundary changes or the dedicated `Xcode Workspace Validation` workflow.

Xcode 26.3 exposes the native `RepoPrompt` and `repoprompt-mcp` product schemes.
Use `RepoPrompt CE App` and `RepoPrompt CE MCP` for conductor-coordinated debug
products. `RepoPrompt CE Tests` delegates to conductor, which owns the sandboxed
test environment the root suites require. Do not
edit or commit `.build/xcode`, use these schemes for release/archive work, or
assume canceling Xcode cancels a queued conductor job; inspect
`./conductor job list` after cancellation. See
[`docs/architecture/xcode-workspace.md`](docs/architecture/xcode-workspace.md).

## Debug CLI / MCP

Use the CE-specific debug CLI when testing this app. The production `rp-cli` / `rp-cli-debug` connection is only an analogue and may talk to the non-CE app.

Install or inspect the debug CLI:

```bash
make debug-cli-status
make install-debug-cli     # packages the debug app, then installs /usr/local/bin/rpce-cli-debug
./Scripts/doctor.sh --install-debug-cli
```

The installer links:

```text
/usr/local/bin/rpce-cli-debug
  -> ~/Library/Application Support/RepoPrompt CE/repoprompt_ce_cli_debug
  -> ~/Library/Application Support/RepoPrompt CE/DebugApps/RepoPrompt.app/Contents/MacOS/repoprompt-mcp
```

If `/usr/local/bin` needs administrator privileges, run the install target from an interactive terminal so `sudo` can prompt, or install the CLI from Settings → MCP → CLI Tools. Without the PATH link, use the direct fallback:

```bash
"$HOME/Library/Application Support/RepoPrompt CE/repoprompt_ce_cli_debug" -e 'windows'
```

Live CE MCP smoke flow:

```bash
make run
rpce-cli-debug -e 'windows'
rpce-cli-debug -w 1 -e 'workspace switch repoprompt-ce'
rpce-cli-debug -w 1 -e 'tree --type roots'
rpce-cli-debug -w 1 -c agent_manage -j '{"op":"list_agents","roles_only":true}'
```

Then use `agent_run` for end-to-end Agent Mode behavior:

```bash
rpce-cli-debug -w 1 -c agent_run -j '{"op":"start","model_id":"explore","session_name":"CE debug CLI smoke","message":"Reply exactly with CE_AGENT_RUN_SMOKE_OK and stop. Do not edit files.","detach":true}'
rpce-cli-debug -w 1 -c agent_run -j '{"op":"wait","session_id":"<session_id>","timeout":120}'
```

Before live Agent Mode or Claude investigations, enable debug-only diagnostics through the CE debug app's MCP `app_settings` surface:

```bash
rpce-cli-debug -w 1 -c app_settings -j '{"op":"list","group":"agent_mode","detailed":true}'
rpce-cli-debug -w 1 -c app_settings -j '{"op":"set","key":"agent_mode.claude_raw_event_logging_enabled","value":true}'
rpce-cli-debug -w 1 -c app_settings -j '{"op":"set","key":"agent_mode.claude_raw_event_log_file_path","value":"/tmp/repoprompt-ce-claude-raw-events"}'
rpce-cli-debug -w 1 -c app_settings -j '{"op":"set","key":"agent_mode.perf_diagnostics_enabled","value":true}'
```

These settings are intentionally DEBUG-only. If a key is unavailable, confirm `rpce-cli-debug --version` is resolving to the current CE debug build before falling back to lower-level defaults.

## Developer daemon / coordinated validation

Prefer the developer daemon as the default way to build, run, and validate. Four properties are the whole reason it exists — and the reason to reach for it instead of a bare `swift build` / `swift test`:

- **Lane-serialized job queue** — every job claims named lanes (`build`, `debugArtifact`, `liveApp`, `release`, `style`); the daemon runs jobs that share a lane one at a time while letting unrelated lanes proceed concurrently. That serial queue is what stops multiple agents from building, launching, or running style tooling over each other and corrupting `.build` or the live app.
- **Machine-wide heavy-job slots** — Swift/Xcode-heavy daemon jobs acquire per-user global heavy admission under `/tmp/repoprompt-ce-dev-locks-<uid>/`, independent of daemon socket overrides. The default capacity is 1; set `REPOPROMPT_DEV_HEAVY_SLOTS=N` explicitly to allow more concurrent heavy jobs. If `job status` or `job wait` shows `global-wait` or "waiting for global heavy slot", another checkout/worktree is already running heavy work; wait on the ticket instead of bypassing conductor with direct `swift`/`xcodebuild` commands or starting duplicate jobs. Holder metadata is display-only and identifies the operation/ticket/repo/worktree when available.
- **Machine-wide live-app lock** — debug app stop/launch/relaunch/smoke-launch lifecycle work acquires a separate per-user `live-app.lock`, so worktree-local daemons cannot mutate the singleton debug app at the same time.
- **Tickets + async jobs** — every job gets a ticket and can run detached (`--async`). Fire a build, keep working, and query or wait on it later (`job status` / `job wait`) instead of blocking on a long compile. Jobs survive reconnects and are reusable by `--request-key`.

`conductor` is repo-internal developer tooling for this checkout; the daemon auto-starts on first use.

Happy path — daemon aliases:

```bash
make dev-status
make dev-build
make dev-swift-build PRODUCT=repoprompt-mcp         # focused product build (PRODUCT=RepoPrompt|repoprompt-mcp|all, default all)
make dev-run
make dev-launch-existing                         # launch current DebugApps bundle without building
make dev-test                                       # full coordinated test suite
make dev-test FILTER=WorkspaceFileContextStoreTests # focused coordinated test run
make dev-provider-test                              # RepoPromptAgentProviders package tests (FILTER= also supported)
make dev-smoke          # non-disruptive: requires an already-running CE debug app and installed debug CLI
make dev-smoke-launch   # builds/launches the debug app, then runs the smoke flow
make dev-format-check   # non-mutating coordinated SwiftFormat check
make dev-lint           # non-mutating coordinated format-check + SwiftLint strict
make dev-format         # mutates first-party Swift files; run only when intended
make dev-format-tools-status
make dev-check-format-tools
make dev-install-format-tools
make dev-codex-schema-check                         # unlaned generated-schema contract check
```

Lane detail: the mutating `format` daemon job also claims `build` (it rewrites files the compiler reads); non-mutating `format-check` and `lint` use only `style`; read-only `format-tools-status` is intentionally unlaned so it never queues behind a build.

Conductor retains terminal job artifacts for up to 24 hours, with a target of
200 terminal jobs per daemon after a one-hour grace period. Queued, running,
and actively awaited jobs are not subject to these limits. Each new job log
is capped at 16 MiB; when full it keeps the first 4 MiB and recent output, with
an omission marker. The normal job result and timing receipt remain separate.

An updated daemon checks storage at startup and roughly hourly, including when
idle. `./conductor status` shows what it reclaimed. `./conductor storage report`
is a read-only JSON estimate: it does not start or contact a daemon and does not
purge the real store. It counts only files it can prove safe offline, not all
bytes in the directory. Disk estimates are not guarantees of freed APFS blocks.
State folders are keyed by resolved checkout path, not by job. An idle sibling
bucket must pass its startup-lock and daemon-evidence checks before cleanup.
Legacy buckets without checkout provenance, and buckets for still-existing
checkouts, are eligible only for exact, expired artifacts with a matching terminal
receipt. Missing checkouts with recorded provenance can also lose old incomplete
logs after a clean stop. Evidence of a running daemon, a crash with stale process
markers, unsafe paths, and unknown files is left alone. Tiny lock inodes and
checkout records remain so older clients cannot acquire a different lock inode.
A state-directory override opts out of sibling discovery. Socket overrides do
not determine the storage path or bypass the daemon-evidence checks.

The selected BuildCache store expires known seeds unused for 14 days and targets
4 GiB across legacy and current entries. Set
`REPOPROMPT_DEV_BUILD_CACHE_LIMIT_BYTES` in the daemon's startup environment;
use the same setting for daemons sharing a cache. Active key holders defer
eviction; unknown data is not counted as garbage. A queued build does not reserve
a seed: it may take a cold build if the seed expires before it starts. The sweep
removes known legacy seeds, seeds for missing checkouts, and seeds whose recorded
source commit is missing locally or more than 100 commits behind the checkout's
HEAD. An inconclusive Git probe does not establish obsolescence. Under budget
pressure, prefer the newest seed per active checkout, then keep recently used
seeds within the remaining budget. Seeds larger than the budget are not published.
New seeds live
under `checkout-v2/` (including in custom stores) so older sweepers cannot remove
them; their keys include the resolved checkout path, since SwiftPM products can
contain absolute paths. The eviction rename prevents even an interrupted sweep
from exposing a partial seed. Cache locks and generation metadata are kept;
repo `.build` directories, the debug app, and worktrees are not retention targets.
An existing compatible daemon can keep serving old and new clients; the new
policy takes effect when a daemon running the updated script starts normally.

Daemon lanes coordinate daemon-submitted operations only; they do not freeze source files against editor changes, direct commands, or edits from another agent. Avoid starting a coordinated build or relaunch while another actor is editing the same checkout. If compilation fails because an input file was modified during the build, wait for edits/builds to settle before retrying; for stable compiler errors, fix them and retry. A compile/rebuild failure is not lifecycle supersession.

Async/reconnectable jobs (so work survives reconnects and is shareable by key):

```bash
./conductor build --async --request-key debug-package
./conductor job wait --request-key debug-package
```

`--request-key` is idempotent: a matching queued/running job is reused instead of enqueuing a duplicate. Track and reconnect to jobs with `./conductor job list`, `job status`, `job wait`, and `job cancel`, each addressable by ticket or `--request-key`. `make dev-stop-app` / `./conductor app stop` is an overriding interactive stop: it cancels older active or queued `liveApp` operations before confirming the app is stopped. `make dev-daemon-stop` stops the daemon itself.

Daemon output defaults are intentionally concise for agent use: synchronous `dev-*` commands and `job wait` print progress highlights, a terminal summary, and the full log path instead of replaying raw build/test/style output. Full raw logs are still preserved under the daemon jobs directory and can be rendered with `--full-log`, for example `./conductor build --full-log` or `./conductor job wait --request-key debug-package --full-log`. `--verbose` is separate: it passes `VERBOSE=1` to delegated scripts where supported so more detail is captured in the stored log, but it does not by itself replay raw output. On failures, inspect the concise highlights first, then open the printed log path or rerun/wait with `--full-log` if the summary is insufficient.

Behavior notes:

- `make dev-run` (daemon `run`) builds/packages a unique staged app under heavy admission, releases that heavy slot, then takes the live-app lock for stop/staged-bundle activation/open/confirm against the shared `DebugApps/RepoPrompt.app` bundle. A build/package failure performs no lifecycle action and does not mutate the live bundle.
- `./conductor app launch-existing` / `make dev-launch-existing` requires the shared debug app bundle to already exist, reports bundle provenance, never waits for heavy admission, and never falls back to building.
- `./conductor app relaunch` is the overriding interactive relaunch used by the Finder launcher; like `app stop`, it can cancel older active or queued `liveApp` work. It builds/packages before replacing the visible app, so a failure before lifecycle work begins does not itself stop or reopen an already-running app.
- Do not assume an in-flight `run`, `smoke`, or diagnostics job will complete if another operator issues `app stop` or interactive `app relaunch`.
- `make dev-smoke` is the non-disruptive live-only check: it assumes the CE debug app is already running and the debug CLI is installed/resolvable.
- `make dev-smoke-launch` (or `./conductor smoke --launch`) builds/packages and launches the debug app before smoke validation.
- `./conductor smoke --agent-run` is opt-in, for when provider credentials and model access are available.
- Style checks (`make dev-format-check`, `make dev-lint`) are non-mutating and do not auto-install tools; `make dev-install-format-tools` is the explicit install path.
- Do not run `make dev-format` unless formatting mutation is intended. If a format job is canceled after starting, inspect `git diff` and rerun format or restore files as needed.

Direct / uncoordinated commands — use only when the daemon is unavailable but required tooling, including `python3`, remains available:

```bash
make build
make run
make test
```

These do not claim daemon lanes or lifecycle supersession, so when multiple agents are active they can build, launch, or run style tooling over each other; a direct launch may reopen the app after a coordinated stop. The Finder launcher requires `python3` and does not provide an uncoordinated no-Python fallback because safe lifecycle actions require exact debug-executable identity checks. Prefer the `dev-*` aliases when the daemon is available. The manual `rpce-cli-debug` commands above remain valid for direct live MCP validation.

## Source placement rules

See `docs/architecture/source-layout.md` for the full ownership map and documented exceptions, and `docs/architecture/provider-plugins.md` for the Agent Mode provider plugin seam (Claude-compatible package, bridge/adapter layout, "add a new provider" recipe). Before changing Agent Mode cross-session oversight, read [`docs/architecture/agent-session-oversight-auto-wake.md`](docs/architecture/agent-session-oversight-auto-wake.md): it records the four disjoint owners, why a snooze suppresses admission but never delivery, and why the `.cancelledBeforeDispatch` tombstone is a transport fence whose dependency lives in a different file. In short:

- The shipped `RepoPrompt` executable target lives under `Sources/RepoPromptExecutable` and must remain a one-file entry shell over the internal `RepoPromptApp` target; do not add implementation code there.
- Product-flow code goes under `Sources/RepoPrompt/Features/<FeatureName>`.
- App lifecycle, launch/configuration, command, and composition-root wiring stays under `Sources/RepoPrompt/App` in the `RepoPromptApp` target.
- Cross-cutting service/platform substrate stays under `Sources/RepoPrompt/Infrastructure/<Area>` in the `RepoPromptApp` target.
- App-wide notification names and root app views/view models belong under `Sources/RepoPrompt/App`.
- No first-party target uses an Objective-C bridging header. C declarations live in a C target (for example `Sources/RepoPromptC/include`) and Swift files `import` that module explicitly.
- Reusable UI, diffing, regex, networking, process, security, and utility substrate should use the narrowest `Sources/RepoPrompt/Infrastructure/<Area>` owner.
- App-integrated diagnostics belong under `Sources/RepoPrompt/Features/Diagnostics` and need a documented entry point/purpose.
- App/CLI protocol code shared by both products belongs under `Sources/RepoPromptShared`.
- Test doubles, fixtures, parser inputs, sample projects, and XCTest-only helpers belong under `Tests/RepoPromptTests`, not `Sources/RepoPrompt`.
- Do not recreate legacy top-level `Views`, `ViewModels`, `Services`, `Models`, `Utils`, or `Shared` buckets.
- Do not put directories named `Tests`, `TestSupport`, or `Fixtures` under `Sources/RepoPrompt`.
- Keep `MCPControlMessages.swift` single-sourced in `Sources/RepoPromptShared/MCP`.

## Swift style and test workflow

Prefer conductor-coordinated commands so multiple worktrees do not contend for Swift/Xcode state. For a sandbox slice, choose the smallest commands that cover the completed behavior and run that exact batch once immediately before integration. Examples:

```bash
make dev-format-check                              # only when touched Swift formatting needs checking
make dev-lint                                      # only when lint protects the touched boundary
make dev-test FILTER=WorkspaceFileContextStoreTests
make dev-provider-test FILTER=ProviderSuiteName
make dev-swift-build PRODUCT=RepoPromptServer
```

Do not mutate the entire tree with `make dev-format`; use it only when formatting mutation is intended. Do not install missing format tools merely to satisfy sandbox ceremony unless the touched change actually needs that check.

A sandbox batch does not automatically include full `make dev-test`, full provider tests, both product builds, `make guardrails`, `pr-ready`, release checks, live app launch/smoke, or test-ledger work. Do not rerun the batch after a clean commit/cherry-pick/merge. Conflict resolution or an integration edit requires only the affected test to be rerun.

For upstream, production, release, public-artifact, or broad repository changes, use the full validation matrix and [`docs/testing.md`](docs/testing.md). Direct `swift test` / `swift build` remain uncoordinated fallbacks only when conductor is unavailable. Obtain approval before any command that launches, relaunches, or stops the visible app.

## Cleanup

```bash
make clean    # removes .build
```
