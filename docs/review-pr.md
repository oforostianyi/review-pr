# review-pr configuration

For installation, prerequisites, agent CLI setup, and upgrades, see the repository
[`README.md`](../README.md).

## Development test suite

From the source repository, run the complete deterministic suite with:

```bash
./tests/review-pr/run.sh
```

The suite creates disposable repositories and output directories under the system temporary
directory. It uses a fake GitHub CLI and mock agent runners, so it does not contact GitHub, run a
real PR review, consume model quota, or read/update the user's `config.json`. Covered paths include
parallel and sequential phases, retry, resume, artifact-only final reruns, process termination,
atomic artifact publication, configuration backup, usage summaries, and comparison-schema
regressions. The integration suite also verifies authoritative repository facts, stacked-PR
detection, exact filenames with shell metacharacters, unresolved references, and failure before an
agent starts. Changed-line fixtures cover renamed, added, deleted, deletion-only, binary, context,
range, and newline-containing paths, plus bounded anchor repair. The install lifecycle suite stages
the package into an empty HOME with a prefix containing a space, performs a clean install, runs
`--version` and `--show-config` through the installed launcher, reinstalls twice to check
idempotency and same-second backup naming, and uninstalls with and without `--purge-config` while
verifying that backups, portable skills, published reviews, and the review checkout are never touched.
The package suite builds the release archive into a temporary directory (`REVIEW_PR_DIST_DIR`
overrides the default `dist/`), verifies the checksum with `sha256sum` or `shasum`, compares the
archive against `packaging/package-manifest.txt` in both directions, checks file modes and the
absence of symlinks or development files, and installs from the extracted archive.

To run the static syntax check separately:

```bash
bash -n bin/review-pr runners/review-pr-agy install.sh uninstall.sh packaging/*.sh \
    tests/review-pr/*.sh tests/review-pr/lib/*.sh
```

Run `shellcheck -S warning` over the same shell sources when it is installed.

The same checks run in GitHub Actions (`.github/workflows/ci.yml`) on every push and pull request:
syntax check, `shellcheck -S warning`, the private-data audit, and the full suite on `ubuntu-latest`,
plus a second Linux leg pinned to jq 1.6 (the documented minimum), followed by a package build
whose checksum and contents are verified and uploaded as a workflow artifact. `macos-latest` (Homebrew Bash 5, jq, shellcheck) joins the matrix for pushes to `main`,
`v*` release tags, and manual runs, because macOS minutes are billed at a multiple of Linux minutes on private
repositories. Superseded runs of the same branch are cancelled. No agent CLI or credential is
required: the suite uses the fake GitHub CLI and mock runners.

The default configuration is `${XDG_CONFIG_HOME:-$HOME/.config}/review-pr/config.json`. It maps a GitHub repository alias to its own dedicated checkout. A bare PR number uses `default_repository`:

```json
{
  "agents": {
    "claude": {"enabled": true},
    "codex": {"enabled": true}
  },
  "reviewers": ["claude", "codex"],
  "synthesizer": "codex",
  "default_repository": "repository",
  "repositories": {
    "repository": {
      "github": "owner/repository",
      "checkout": "/absolute/path/to/dedicated/review-checkout",
      "profile": "default"
    }
  },
  "profiles": {
    "default": {
      "skills": {}
    }
  },
  "reviews_directory": "/absolute/path/to/review-pr-output"
}
```

`reviews_directory` is intentionally separate from every configured checkout: reports are user-generated artifacts and should not be accidentally picked up by `git add .`. When omitted, it defaults to `$HOME/review-pr`; it must be outside the selected review checkout. `REVIEW_PR_OUTPUT_DIR` temporarily overrides the artifact root, while `REVIEW_PR_REPO` overrides the selected checkout for an invocation. `REVIEW_PR_SCRATCH_DIR` chooses where a run keeps its intermediate files (see [Maintenance and storage](#maintenance-and-storage)). Use another configuration file with `--config`, or with `REVIEW_PR_CONFIG`; `--config` wins when both are given:

```bash
review-pr --config /path/to/config.json 123
REVIEW_PR_CONFIG=/path/to/config.json review-pr 123
```

## Repository targets, aliases, and profiles

The following forms identify the same configured PR. Matching aliases and GitHub slugs is case-insensitive; only configured repositories are accepted.

```bash
review-pr 123                                        # default_repository
review-pr repository#123                             # repository alias
review-pr owner/repository#123                       # configured GitHub slug
review-pr owner/repository/pull/123                  # GitHub path without scheme
review-pr https://github.com/owner/repository/pull/123
```

Add repositories later without creating another utility. Each entry needs a separate dedicated checkout because the command locks and detaches that checkout while reviewing:

```json
{
  "repositories": {
    "backend": {
      "github": "example/backend",
      "checkout": "/Users/example/Reviews/backend-review",
      "profile": "php"
    },
    "service": {
      "github": "example/service",
      "checkout": "/Users/example/Reviews/service-review",
      "skills": {
        "codex": "php-code-review"
      }
    }
  }
}
```

`profiles.<name>.skills` is an optional reusable agent-to-skill-name map. `repositories.<alias>.skills` is optional and overrides the profile entry for that repository. A value such as `"php-code-review"` is a name, not a required filesystem path. Use `""` to explicitly disable a skill inherited from a profile. Pi is never given a hardcoded or configured `--skill` path.

`agents.<agent>.instructions` is free text that replaces the built-in "use any applicable code-review skill" sentence for that agent. It is used only when neither the profile nor the repository has a skill entry for the agent, including an empty one; a skill entry always wins.

The installer puts portable skill copies under `<config-dir>/skills/<agent>/<skill-name>/SKILL.md`. When that file exists and the matching skill name is configured, its content is appended to the agent prompt as review methodology, followed by every `checklists/*.md` file beside it; it is not executed, and it cannot override orchestrated-mode safety or persistence rules, the output format, or the scope of a phase. How much a cross-review or a final synthesis checks again is the prompt's decision, even where the skill says that every one of its steps runs. This lets a team share reviewed methodology without requiring each agent to have separately installed skills. A config file kept outside the default configuration directory (an experiment beside the main config, say) has no skills directory of its own, so the copies installed in `${XDG_CONFIG_HOME:-$HOME/.config}/review-pr/skills` are looked up next, and the log says which agents took theirs from there. If no copy is found in either place, the log warns that the agent gets the skill name only, and the agent tries to discover the named skill in its own installation; the review still starts either way. The embedded skill and checklist texts are part of the methodology hash that decides whether a head may be reviewed again (see [Refused runs](#refused-runs)).

On a repeat installation, the installer preserves `config.json` and writes a timestamped pre-upgrade copy to `<config-dir>/backups/config-YYYYMMDD-HHMMSS.json` before applying any explicit `--repo` or `--reviews-dir` migration. It never prunes these backups. Existing portable `SKILL.md` files are preserved as well; only missing bundled copies are added.

Existing single-repository configuration using `review_repository` remains supported as a backward-compatible legacy format, but cannot resolve aliases, slugs, or URLs until migrated to `repositories`.

Inspect the resolved configuration without starting a review:

```bash
review-pr --show-config
```

## Versioning and release notes

`review-pr` follows Semantic Versioning. Print the installed version without reading configuration or touching a repository:

```bash
review-pr --version
```

Each new full-run and final-rerun manifest records the exact `review_pr_version` used to create it. Release notes are maintained in the root `CHANGELOG.md` and are included in the portable release archive.

Pushing a `v*` tag publishes the release. CI runs the full suite first, then refuses the tag if it disagrees with `VERSION`, builds the archive, and attaches `review-pr-<version>.tar.gz` and its `.sha256` to the GitHub release, with the notes taken from that version's `CHANGELOG.md` section by `packaging/release-notes.sh`. Re-pushing the same tag replaces the attached files rather than failing, so a corrected build can be published without deleting the release.


Before tagging a release, run the release-candidate dry run from the source repository:

```bash
packaging/release-dry-run.sh --agent claude --agent codex
```

It builds the archive into a throwaway directory, verifies the checksum and
`packaging/package-manifest.txt`, extracts and installs the archive into an isolated HOME, runs
`--version` and `--show-config` through the installed launcher, runs `review-pr contract-test` for the
named agents with the user's configuration (omit `--agent` to skip it, for example in CI), uninstalls
with and without `--purge-config`, and writes a machine-readable checklist to
`dist/release-dry-run-<version>.json` (`--output` overrides the path). Step details never contain
the throwaway or home directory, so the checklist can be attached to release notes. The exit status
is non-zero when any step fails.

## Timezone

Every timestamp the orchestrator writes comes from one setting: the run identifier that names a run's directory and is passed back to `--run`, the times recorded in manifests and the run history, the prefix on each log line, and the dashboard clock.

```json
{
  "timezone": "Europe/Warsaw"
}
```

The value is an IANA zone name that must be installed in the system timezone database. Omit the key, and every timestamp follows the machine's own zone, which is the default. A name that is not installed is refused when the configuration loads and is quoted back: `TZ` never reports an unknown zone, it silently falls back to UTC, so a typo would otherwise rename every run without a word.

A run identifier ends in whatever `date` prints for that zone. That is an abbreviation in most zones — `20260922-092256-CEST`, `20260922-100754-EDT` — but a zone without one prints a numeric offset instead, and some of those carry no minutes, so `America/Sao_Paulo` produces `20260922-110754--03` and `Asia/Kathmandu` produces `20260922-195254-+0545`. All three forms are valid identifiers and may be passed to `--run`. Changing the setting does not invalidate existing runs: an identifier written under the previous zone still resolves.

Selecting the newest run does not depend on the identifier. A zone abbreviation does not order chronologically — `GMT` follows `IST` but sorts before it — so the largest identifier is not the newest run, and after a westward journey a later run carries an earlier clock time. Manifests record `created_at` with a numeric offset, which names an instant exactly, and that is what `--rerun-final` and the `findings` command compare when no run is given. Runs recorded before that field existed fall back to comparing identifiers.

## Execution concurrency and retry

Primary reviews and cross-reviews run concurrently by default. Limit the number of reviewer processes that may run at once with:

```json
{
  "execution": {
    "max_concurrency": 1,
    "quorum": 2,
    "retry": {
      "max_attempts": 2,
      "delay_seconds": 5
    }
  }
}
```

`1` makes both reviewer phases sequential in the order listed in `reviewers`; `2` allows at most two reviewer processes at once. The final synthesis is always a single process. Omit `execution.max_concurrency` to retain unlimited concurrency within each phase.

`retry.max_attempts` includes the initial attempt, so `2` means one initial run plus one retry. It accepts 1–10; the default is `1`, which disables retry. A failed or empty-output agent goes back on the queue and starts its next attempt as soon as a slot is free, while its peers are still running; completed agents keep their published artifacts and are never launched again. `retry.delay_seconds` (0–3600, default `0`) is the pause before that retry starts; the retry spends it in its own process, so the phase goes on starting and finishing its other reviewers meanwhile. This applies independently to primary and cross-review. Final synthesis uses the same setting, with one extra condition: an attempt is repeated only when the synthesizer actually produced something. The orchestrator reads that from the attempt's own artifacts rather than from each CLI's error text, so an attempt that wrote no output and recorded no output tokens, which is what a usage limit, an authentication failure, or a timeout leaves behind, ends the synthesizer's attempts instead of being repeated; the [fallback synthesizer](#fallback-synthesizer), when one is configured, then takes over. An attempt stopped by the output token limit is not repeated either, because an identical request meets the same ceiling. A Codex attempt that the provider cut short -- its event stream ends in `turn.failed` or an `error` event, such as "Selected model is at capacity" -- is not started over: the retry runs `codex exec resume` on the same session, which keeps the commands it ran and what they returned, with the read-only sandbox pinned again through `-c sandbox_mode="read-only"`, and asks it to finish and deliver the whole output. For that, Codex records its sessions under `~/.codex/sessions` whenever a retry is configured (`--ephemeral` is passed only with `max_attempts` 1). An attempt that ran to its end and wrote an invalid stream is retried from the start, and a session Codex cannot open is followed by a fresh attempt in the same retry. Failed final attempts keep attempt-scoped diagnostics (`*-final-error-attempt-N-*`) when more than one attempt is configured. A draft that fails the contract is retried and then handed to the fallback synthesizer before any of it is salvaged. The dedicated `--rerun-final` workflow is unchanged and still available for reruns from preserved artifacts.

Every attempt starts with a truncated temporary output and log. A report becomes the canonical Markdown artifact only after a successful non-empty result. Failed-attempt diagnostics use distinct `*-attempt-N.log` filenames. The full-run manifest records per-agent attempt counts, final agent statuses, and all failed attempts. When an agent exhausts its attempts, the phase first lets all other active or queued agents settle, then applies the reviewer quorum.

### Reviewer quorum

`execution.quorum` decides whether a primary or cross-review phase may go on without the reviewers that failed it. The phase goes on while at least that many reviewers finished it; otherwise the run stops after the phase and later phases are not started. The value is a whole number of at least `2`, or `"all"`; the default is `2`. `1` is refused: with one reviewer left, its findings would have nobody to check them. `"all"`, or a number larger than the reviewers in the phase, stops the run on any failure. With the usual two reviewers, the default therefore stops on any failure too.

The cross-review phase counts against the reviewers that finished primary review. A reviewer that failed its primary review takes no part in cross-review, and its report is not handed to anyone. One that failed only its cross-review stays a primary source. Each loss is logged, appended to `agent_losses` in the manifest, and, with a structured final, listed in the final report's verification limitations as `reviewer_dropped`. A resumed run does not retry a reviewer the quorum set aside. A Codex reviewer that is not started because of the [Codex quota](#codex-quota) counts as a lost reviewer as well. `review-pr --show-config` prints the resolved quorum.

Each agent may also have an independent wall-clock limit:

```json
{
  "agents": {
    "pi": {
      "timeout_seconds": 2700
    }
  }
}
```

The default value is `0`, meaning no timeout; the maximum is 604800 (seven days). A positive value
applies to each individual primary, cross-review, final, comparison, repair, amendment, or
continuation invocation run by that agent. When the limit is
reached, the orchestrator sends `TERM`, allows a short shutdown grace period, then uses `KILL` if
needed. The attempt fails with status `124`; its partial output, usage data, and diagnostics follow
the normal failure-preservation and failed-only retry flow. Completed peer reports are retained.
This is particularly useful for tool-using local models: Pi has no native maximum-turn option, so a
model that repeats repository inspection after context compaction otherwise has no hard wall-clock
bound. Choose a value above the agent's observed healthy runtime rather than treating the timeout as
a progress estimate.

Pi can additionally run under an enforceable tool-call guard:

```json
{
  "agents": {
    "pi": {
      "timeout_seconds": 2700,
      "max_tool_calls": 400
    }
  }
}
```

When `max_tool_calls` is present, tool-enabled Pi phases load the bundled extension
`review-pr-pi-guard.js` (installed beside the implementation under `libexec/review-pr`, or under
`runners/` in a source checkout). The extension blocks any tool call whose tool and arguments are
identical to one already executed in that attempt and tells the model that the result is already in
its context. After the configured number of executed calls it blocks every further call and asks
for the final output; if the model keeps calling tools regardless, the guard terminates the agent
after a short allowance so the attempt fails within minutes rather than at the wall-clock timeout.
The same allowance ends a model that loops on one call: more than ten blocked duplicates in a row
terminate the agent, while an occasional repeat between new calls resets the count. The budget
accepts 0–1000000; `0` keeps the duplicate guard, and its termination, without a budget. Omitting
the key runs Pi without the extension. The attempt log receives one summary line, for example
`Pi tool guard: 118 tool calls executed, 41 duplicate calls blocked, budget of 400 not reached, not terminated.`
Only `pi` accepts this key; other agents cannot enforce it and configuration validation rejects it
for them. The guard does not apply to bounded repair, comparison, or contract-test runs because those
already run with tools disabled.

## Codex quota

`review-pr quota` reads the Codex subscription limits as Codex itself reports them, through `codex app-server` with Codex's own login. Each window is named by its length; a value Codex did not send is printed as `?` and kept as `null` in `--json` output. A reading is cached for a minute under `${XDG_CACHE_HOME:-$HOME/.cache}/review-pr/`. The command exits 0 when the quota was read, 1 when it is unavailable, and 2 when Codex answered in a shape review-pr does not know.

```bash
review-pr quota
review-pr quota codex --json
```

To keep runs from spending the last of a window, set a threshold:

```json
{
  "quota": {"codex": {"minimum_remaining_percent": 15}}
}
```

A number from 0 to 100 is the minimum of every window. Windows differ in what a run costs them, though: one review spends 20-35% of the five-hour window and 2-3% of the weekly one, so a minimum that guards the first would idle Codex for days on the second. An object gives each window its own minimum:

```json
{
  "quota": {"codex": {"minimum_remaining_percent": {"5h": 15, "weekly": 3}}}
}
```

A key is a window's name as `review-pr quota` prints it: `5h`, `weekly`, another length such as `1d`, `2h` or `90m`, `primary` or `secondary` for a window Codex sent without a length, or `spend control`. A window the object does not name has no minimum, so a window Codex starts reporting later is not checked until it is added. A name review-pr never gives a window (`week`, `7d`, `24h`) is refused when the configuration loads, and so is an empty object. Windows of a model bucket are matched by the same names. `quota.codex` requires the key, and `review-pr --show-config` prints the minimum in force. Every window that has a minimum counts:

- A run that would start a Codex agent -- new, resumed, or `--rerun-final` -- is refused while any window has less left than its minimum, naming the window, its minimum and its reset time. The reviewers, the synthesizer, and the fallback synthesizer count; for a `--rerun-final`, only the two synthesizers.
- The quota is read again before every phase. A Codex reviewer short of quota is not started for that phase and counts as a reviewer the phase lost, so the [quorum](#reviewer-quorum) decides whether the run goes on. A Codex synthesizer short of quota fails the final or the standalone comparison before it starts, without handing it to the fallback; the inputs stay for `--run` to resume.
- A quota that cannot be read is not treated as exhausted: the run goes on and the log says the check could not be made.

An agent counts as Codex when its `type`, or its key when it has no `type`, is `codex`. Without `quota.codex`, nothing is checked.

## Claude quota

The Claude check is off until `quota.claude` is set; without it review-pr starts no probe and writes no log line about it.

```json
{
  "quota": {"claude": {"minimum_remaining_percent": {"5h": 15, "weekly": 3, "fable": 3}}}
}
```

Claude Code reports the plan's limits with every call, in a `rate_limit_event` line of its `stream-json` output. To read them, review-pr runs `claude -p` with nothing loaded -- no tools, MCP servers, settings, hooks or slash commands, in an empty directory -- and asks for one word: about a thousand tokens and a few seconds. It cannot use `--bare`, which reads no plan login. Each distinct model is probed once, and a reading is cached for a minute under `${XDG_CACHE_HOME:-$HOME/.cache}/review-pr/quota-claude-<model>.json`; nothing older is used, since every other Claude Code session on the account draws on the same limits.

Every call reports the `5h` and `weekly` windows. A call to a model with a weekly limit of its own adds that window: `fable` (Claude Code's `seven_day_overage_included`, which it labels "Fable limit"), `opus` or `sonnet`. A minimum for such a window is checked only when a model that reports it is used. What is left is 100 minus the utilization in whole percent; a window Claude Code marks `rejected`, or used to its limit or past it, has nothing left. A number instead of an object is the minimum of every window; a key outside `5h`, `weekly`, `fable`, `opus` and `sonnet` is refused when the configuration loads, and so is an empty object.

The checks run at the four points the Codex ones do:

- A run -- new, resumed, or `--rerun-final` -- that would start a Claude model with a window below its minimum is refused, naming the model, the window, what is left, the minimum and its reset. The synthesizer (on `finalization.model` when one is set), the fallback synthesizer (on `finalization.fallback_model` when one is set) and the enabled reviewers count; for a `--rerun-final`, only the two synthesizers.
- Before the primary review and the cross-review, a Claude reviewer whose model is short of quota is not started for that phase and counts as a reviewer the phase lost, so the [quorum](#reviewer-quorum) decides whether the run goes on. Two reviewers on one model share one probe.
- Before the final synthesis and the standalone comparison, a Claude synthesizer short of quota fails that step before it starts; the inputs stay for `--run` to resume.
- A quota that cannot be read -- Claude Code missing or logged out, a probe that fails, prints no `rate_limit_event`, or outlives `REVIEW_PR_QUOTA_TIMEOUT_SECONDS` -- is not treated as exhausted: the run goes on and the log says the check could not be made.

A model's own weekly window is read only when the agent names its model: an agent without `model` runs on the default its Claude Code settings pick, while the probe loads no settings and reads the CLI's built-in default, so a minimum for `fable`, `opus` or `sonnet` may not be checked for it, and the log says so.

An agent counts as Claude when its `type`, or its key when it has no `type`, is `claude` and review-pr runs it through its own Claude Code invocation. An agent with a `runner` or `command` of its own is not checked: it may use another account or a gateway that the probe, with the default login, would not see.

`review-pr quota claude` prints the readings for the models a run of the configuration would use, one block per model, and `--json` prints them as one array. It exits 0 when every model was read, 1 when one was unavailable, and 2 when one answered in a shape review-pr does not know. `review-pr quota` without a provider, and `review-pr quota codex`, never probe Claude.

## Copilot quota

The Copilot check is off until `quota.copilot` is set:

```json
{
  "quota": {"copilot": {"minimum_remaining_percent": 20, "minimum_remaining": 50}}
}
```

GitHub reports a Copilot seat's monthly premium requests at `copilot_internal/user`, the endpoint Copilot's own editors read. review-pr calls it as `gh api copilot_internal/user` with gh's own login and reads no token file; the reading is that of the account gh is logged in with, which may differ from the account Pi uses. What is left is `quota_snapshots.premium_interactions.percent_remaining` rounded down, with `remaining` and `entitlement` as counts; the reset comes from `quota_reset_date_utc`. A reading is cached for a minute under `${XDG_CACHE_HOME:-$HOME/.cache}/review-pr/quota-copilot.json`.

`quota.copilot` holds `minimum_remaining_percent` (0 to 100), `minimum_remaining` (a whole number of premium requests), or both; an empty object, another key or a value out of range is refused when the configuration loads. Undercutting either minimum is short. A seat with unlimited premium requests is never short.

An agent counts as Copilot when its `type`, or its key when it has no `type`, is `pi` and its model starts with `github-copilot/`; for the synthesizer the model is `finalization.model` when one is set, and for the fallback `finalization.fallback_model`. The checks:

- A run -- new, resumed, or `--rerun-final` -- whose synthesizer or fallback synthesizer is a Copilot agent is refused when the premium requests are short. Copilot reviewers do not refuse a run.
- Before the primary review and the cross-review, Copilot reviewers share one reading; when it is short they are not started for that phase and count as reviewers the phase lost, so the [quorum](#reviewer-quorum) decides whether the run goes on.
- Before the final synthesis and the standalone comparison, a Copilot synthesizer short of quota fails that step before it starts; the inputs stay for `--run` to resume.
- Copilot bills premium requests past the entitlement instead of refusing them, so a quota that cannot be read -- gh missing or logged out, a failing call, an answer without `premium_interactions`, or no answer within `REVIEW_PR_QUOTA_TIMEOUT_SECONDS` -- counts as short, and the log says it could not be read. The Codex and Claude checks go on in that case.

`review-pr quota copilot` prints the premium requests left, as a share and a count, with the reset; `--json` prints the reading. It exits 0 when the quota was read, 1 when it is unavailable, and 2 when GitHub answered in a shape review-pr does not know. `review-pr quota` without a provider never asks GitHub for Copilot.

## Built-in agents, models, and reasoning effort

`effort` may also be `auto`, which means the same as leaving it empty: no effort flag is sent and the CLI uses its own default. It is a name for that, not a value forwarded to the provider — neither CLI accepts `auto` as a level. `claude --effort auto` warns that the value is unknown and falls back to its default, and Codex answers the request with HTTP 400.

`claude`, `codex`, and `pi` are built-in adapters. The agent key names the agent; `type` names the adapter that runs it and defaults to the key, so a configuration that calls its agents `claude`, `codex`, and `pi` needs no `type` and behaves exactly as before. Naming the adapter explicitly lets several agents share one CLI with different models:

```json
{
  "agents": {
    "pi-local": {"label": "Pi local", "type": "pi", "model": "dirk-qwen3.8-27b@iq3_s", "max_tool_calls": 300},
    "pi-coder": {"label": "Pi coder", "type": "pi", "model": "qwen3.8-27b-coder", "max_tool_calls": 120},
    "opus": {"label": "Opus", "type": "claude", "model": "claude-opus-5", "effort": "high"}
  },
  "reviewers": ["pi-local", "pi-coder", "opus"]
}
```

The adapter decides which executable is required, how reasoning effort is spelled, whether `max_tool_calls` is accepted, and whether an event stream is preserved for diagnosis. The key keeps owning everything else: artifacts are named after it, so agents sharing an adapter never collide. A review skill is looked up by key first and by type second, so a new agent inherits its adapter's skill until it is given its own — an explicit empty entry still means "no skill". `runner` and `command` take precedence over `type`. An empty or omitted `model` uses that CLI's current default. In particular, Pi receives neither `--model` nor `--provider` unless a model is explicitly configured. A Pi model may include its provider prefix, such as `<provider>/<model>`; it is passed to `--model` as written. When two providers Pi knows serve a model of the same name, the model is written with its provider prefix, as in `qwen-token-plan/qwen3.8-flash`. Other agents can use a declarative `command` configuration without a custom script, or a `runner` for non-standard CLI protocols.

For Pi review phases, the orchestration control prompt also prohibits repeating identical tool
calls or restarting the same inspection after context compaction. It tells the model to stop tool
use and emit the best contract-compliant result once work begins to repeat. That instruction alone
is not reliable for a local model that loops after compaction; `max_tool_calls` enforces the same
rule mechanically, and the configured timeout remains the final wall-clock boundary.

`agents.<agent>.effort` applies to that agent's primary and cross-review runs:

- Claude receives `--effort`. Supported configuration values are `low`, `medium`, `high`, `xhigh`, and `max`; its default is determined by Claude Code when the field is empty or omitted.
- Codex receives `-c model_reasoning_effort="…"`. Supported configuration values are `none`, `low`, `medium`, `high`, `xhigh`, `max`, and `ultra`; model availability determines which values the selected model accepts.
- Pi receives `--thinking`. Supported configuration values are `off`, `minimal`, `low`, `medium`, `high`, `xhigh`, and `max`; an empty value keeps the current default of the configured provider/model. A bounded level matters for reasoning models behind a local server: a finalizer that spends most of its output budget thinking can hit the output token limit before it prints the contract.

The exact model still decides whether an effort is available. For example, Claude Haiku 4.5 rejects effort, and older Claude models may support only a subset. Leave the field empty for the CLI default, or set `finalization.effort` to `""` to explicitly disable inherited agent effort for final synthesis.

JSON does not support comments. The JSON Schema descriptions and this reference are the authoritative list of options. The example config pins a model and `high` effort for both of its agents and keeps `finalization.model` visible as an empty string, which means "the synthesizer's own model". It leaves `finalization.effort` out on purpose: an empty `finalization.effort` is not neutral, it disables the synthesizer's effort for the final phases.

Keep an agent's configuration while temporarily excluding it from primary and cross-review with `enabled: false`. It can remain in `reviewers`; the command filters disabled reviewers before checking the minimum of two active agents. The configured synthesizer must be enabled.

`--reviewers <agent>,<agent>...` picks the reviewers of one new run from the agents the config file defines, in place of `reviewers` and the `enabled` flags: a disabled agent it names takes part, a configured reviewer it leaves out sits the run out, and the config file is not changed. It needs at least two distinct agents, each with an entry under `agents`; the synthesizer and fallback stay as configured, and the Codex quota check applies only when Codex is still among the agents that run. `--rerun-final` and `--run` refuse it, because they continue a run whose reviewers are already fixed.

```json
{
  "reviewers": ["claude", "codex"],
  "synthesizer": "codex",
  "agents": {
    "claude": {"enabled": true, "model": "claude-opus-5", "effort": "xhigh"},
    "codex": {"model": "gpt-5.6-sol", "effort": "max"},
    "pi": {"enabled": false, "model": "local-model-kept-for-later"}
  }
}
```

The synthesizer does not have to be a reviewer. It must be a built-in agent or define either a generic `command` or custom `runner`.

### Google Antigravity (`agy`) custom runner

The portable package includes `<prefix>/libexec/review-pr/review-pr-agy`. Configure `agy` as a custom agent using that absolute path. The runner sends the prompt through Antigravity's documented streaming JSON mode and runs it in a disposable workspace: a copy of the checkout at the exact PR head, made with `git clone --local --no-hardlinks --dissociate` into `repo/` of a private (`0700`) directory `review-pr-agy.XXXXXX` under `$TMPDIR` (default `/tmp`), which also holds the prompt, the event stream and the response. It removes that directory after the response, so the dedicated review checkout is never used as Antigravity's writable workspace. It is a full copy rather than a worktree because a worktree's `.git` points into the review checkout, outside the workspace, where AGY's terminal sandbox does not let `git` read (`fatal: not a git repository: (null)`). The copy has its own objects, so it costs the size of the checkout's `.git` and a few seconds per AGY call: about 1.3 GB and 5 s for a large monorepo. Point `TMPDIR` at a disk with room when `/tmp` is a small tmpfs. A shallow checkout works; the runner copies the PR base into the workspace as well. LFS files appear as their pointer files, and submodules are not checked out. The runner appends the actual workspace path to the prompt, because `Repository:` is logical PR metadata and may name the runner's source checkout. The directory names the runner that owns it, with the runner's start time read in the C locale and UTC, in an `owner` file; a later AGY call removes the directory of a runner that is no longer running (or whose PID another program has since taken: a start time that differs and a command line that does not name `review-pr-agy`, since a clock step on Linux moves the start time a live runner reports; a start time or command line that cannot be read keeps the directory), however recently it worked, and never that of a live one, however old. The copy is made in the background, so a runner stopped during a long clone stops git at once.

AGY 1.4 can keep running after it has written its result, and it ignores `TERM` and `INT`. The runner starts AGY in a process group of its own, with `TTIN` and `TTOU` ignored so the background group is never stopped for touching the terminal. It reads AGY's events as they complete, checking every 5 seconds on a single `sleep` rather than polling the whole file each second, and once a complete result event has arrived it waits 30 seconds, then kills the group (`KILL`, since `TERM` has no effect) and uses the result; a step that merely mentions a result, or a result line still being written, does not start the wait, and an event cut short by the kill is dropped. A successful result is used even when AGY then exits with a non-zero status. Set `REVIEW_PR_AGY_RESULT_GRACE_SECONDS` (0 to 3600) in the runner's environment to change the wait. A runner stopped by the orchestrator kills AGY's group at once, within the 5 seconds the orchestrator allows after `TERM`, and finishes deleting the workspace in the background. An AGY result with status `ERROR`, such as `The stream was interrupted`, fails the attempt with that error in the console. Give `agents.agy.timeout_seconds` a value as well, for example `2700`: without it a call that hangs before any result is never stopped.

```json
{
  "agents": {
    "agy": {
      "label": "Antigravity",
      "model": "gemini-3.8-flash-high",
      "runner": "/home/example/.local/libexec/review-pr/review-pr-agy"
    }
  },
  "profiles": {
    "php-project": {
      "skills": {"agy": "php-code-review"}
    }
  },
  "reviewers": ["claude", "codex", "pi", "agy"]
}
```

Antigravity documents `low`, `medium`, and `high` effort values, but a model can reject the `--effort` flag even though the CLI accepts it. Leave `agents.agy.effort` empty when the selected model slug already includes its effort. In the current AGY model list, `claude-sonnet-4-6` is labelled `Claude Sonnet 4.6 (Thinking)` and rejects `--effort`; configure it as `"model": "claude-sonnet-4-6", "effort": ""`. Run `agy models` to see the account's current available model slugs; availability and effort support are provider- and account-specific. The bundled runner normalizes Antigravity's JSON `usage` result into the same `work/*-usage.json` format and dashboard token total used by built-in agents. Review methodology is not bundled with the public core; configure an optional native or team-provided skill name when needed.

### AGY headless sandbox permissions

AGY's terminal sandbox is a preview feature. In headless mode it cannot display an approval card: an action not covered by an allow rule is denied and AGY may return an empty final response. The runner then continues the same conversation, as described below, but each denial still costs a turn. Configure the allow rules through AGY's `/permissions` UI at **Global** scope (the allowlist tab), or in `permissions.allow` of `~/.gemini/antigravity-cli/settings.json`. The runner creates a new workspace directory for every call, so rules saved for a project tied to the review checkout do not reach it; this was observed with AGY 1.3.5 on macOS. Grants in AGY's default CLI project (`~/.gemini/config/projects/default-cli-project.json`) did reach it with AGY 1.4.2 on Linux, but Global scope works in both cases. Global rules apply to every AGY session on the machine, so keep them to the read-only list below.

The runner starts AGY with `--sandbox`, supplies the actual workspace path in the prompt, and asks the model to use only that workspace. The workspace protects the dedicated review checkout from accidental edits, but it is not a replacement for AGY permissions: AGY can still attempt terminal commands or its own file tools. Use a narrow read-only allowlist that matches the commands the runner names to the model:

```text
command(git diff)
command(git show)
command(git log)
command(git status)
command(git grep)
command(rg)
command(grep)
command(sed)
command(find)
command(ls)
```

Rules match on the leading words, so `command(find)` and `command(sed)` also allow `find -delete`, `find -exec` and `sed -i`. The sandbox and the disposable workspace are what keep those away from the review checkout. Inside the workspace copy `git` runs in the sandbox, so `unsandboxed(...)` rules are not needed; add one only for a command the terminal sandbox itself cannot execute, limited to that same read-only command. Do **not** allow `unsandboxed(*)`, `command(*)`, `write_file(*)`, shell redirection, package installation, `sudo`, or destructive Git operations. In particular, never put `--dangerously-skip-permissions` into the runner or `agents.agy` configuration.

The runner instructs AGY to make one read-only command per tool call — no `>`, `>>`, `&&`, `||`, `;`, pipes, command substitution, `/tmp`, or `scratch/` files — to use only the commands above, and not to run tests, builds, linters, interpreters, package managers or network commands. Command permissions use token-prefix matching, so compound shell expressions are both unnecessary and likely to be denied in headless mode.

When a turn ends with an empty response after a denial, the runner does not fail the attempt and start over. It continues the same conversation with `agy --conversation <id>` and the same flags, in the same workspace, sending a fixed message: a command or tool call was denied, the denial is final, do not retry it or a substitute, continue with the allowed read-only commands and return the complete result. The message never quotes the denied command, because that text is chosen by the model and can be steered by the PR. The conversation id comes from AGY's `init` or `result` event (AGY 1.4) or its steps (AGY 1.3), and only a plain identifier is used. There are at most two follow-ups; a turn that still ends empty after them, an empty response without a denial, a non-zero exit, or an `ERROR` result fails the attempt as before. The follow-ups run within the same attempt, so `agents.agy.timeout_seconds` covers all turns together. Every turn keeps the 30-second post-result stop and its own event stream, and a failed attempt's error log holds all of them, each under `review-pr-agy: event stream of turn N of M`. AGY 1.4.2 reports the usage of a resumed conversation cumulatively, so the runner records the last result whose `num_turns` has grown, which already includes the earlier turns; results that carry no growing turn count are added up instead.

Troubleshooting:

- `AGY denied …; continuing the conversation (follow-up N of 2)` in the error log: a turn ended empty after a denial and the runner continued the conversation. Nothing to do unless it is a read-only command from the list above, in which case add its rule.
- `AGY denied a command that no allow rule covers: <command>` in the console after `exit 1`: the runner found the denial in AGY's event stream of the last turn, after the two follow-ups or when the stream named no conversation to continue. AGY 1.4 does not name the command in the denial; it records the denied call as a `run_command` step without output and ends the turn there, so the runner names the last command of the turn; another denied tool shows as `AGY denied a tool call that no allow rule covers: <action>`. If it is a read-only command from the list above, add that rule; if it is a test, build or other command the review must not run, the denial is correct and the attempt is simply retried. Do not use a wildcard as a workaround.
- `headless mode cannot prompt` / `permission check failed` in the error log: the same denial, as AGY itself reports it.
- `fatal: not a git repository: (null)` in the event stream: AGY ran `git` in a workspace whose Git metadata is outside its sandbox. The bundled runner no longer creates one; verify that `agents.agy.runner` points at the current runner.
- `read_file` denied for the logical `Repository:` path: verify that the AGY runner is current. It appends the disposable runtime workspace path to the prompt; the logical repository path must not be used for file tools.
- `connecting to sandbox server ... connection reset by peer`: this is a terminal-sandbox failure, not evidence that the command should receive a broader permission. Retry after confirming the narrow allowlist and retain the orchestrator error log for diagnosis.
- `AGY returned an empty final response; a denied tool call is the usual cause`: the runner preserves stream-event diagnostics in the agent's error log under `work/<timestamp>/`: `<review-id>-<timestamp>-primary-agy-error.log`, `-cross-agy-error.log`, or `-final-error.log` when AGY is the synthesizer, or an `-attempt-N.log` sibling (`.log.gz` once `review-pr prune` has compressed it; read it with `gzip -dc`). Resolve the earliest denied tool call, then resume the same run with `review-pr <repository>#<pr> --run <timestamp>`.
- `AGY ended with an error: The stream was interrupted…`: the provider cut the turn short. The attempt is retried; the partial response is not used.
- `Antigravity did not exit 30 s after its result; stopping it.` in the error log: AGY kept running after its result, and the runner stopped it and used the result.
- `Antigravity CLI failed` immediately after workspace preparation: inspect the CLI log under `~/.gemini/antigravity-cli/log/`. A frequent model-selection cause is `--effort is not supported for model "claude-sonnet-4-6"`; set `agents.agy.effort` to `""`, then resume the same run.

## Finalization model and reasoning effort

`agents.<agent>.model` and `agents.<agent>.effort` apply when that agent runs primary and cross-review. Override either value for the synthesizer's final phases with `finalization.model` and `finalization.effort`. The final phases are the final synthesis itself, its field amendment, continuation, schema repair and anchor repair, and the standalone comparison with its format repair:

```json
{
  "synthesizer": "claude",
  "agents": {
    "claude": {
      "model": "claude-opus-5",
      "effort": "xhigh"
    }
  },
  "finalization": {
    "model": "claude-haiku-4-5",
    "effort": ""
  }
}
```

When `finalization.model` is empty or omitted, the synthesizer uses its normal agent model; if that is empty too, it uses the CLI default. Omitted and empty mean different things for `finalization.effort`:

- left out, the final phases inherit the synthesizer agent's effort;
- `""` disables that effort, so no effort flag is sent, as in the Haiku example above;
- a supported non-empty value overrides it; it is validated against the synthesizer's adapter.

`review-pr --show-config` prints `Final effort: (disabled) (finalization)` for the empty string. For Pi, an empty model continues to omit `--model` and uses its configured current default, and a non-empty effort is passed as `--thinking`.

### Fallback synthesizer

Final synthesis is the one phase no other reviewer can stand in for. `finalization.fallback_synthesizer` names an agent that takes the same inputs when the configured synthesizer has used up its attempts, whatever the reason:

```json
{
  "synthesizer": "sonnet",
  "finalization": {
    "fallback_synthesizer": "opus",
    "fallback_model": "",
    "fallback_effort": "high"
  }
}
```

The fallback must have an entry under `agents` and be enabled. It must be a different agent, or the same agent on a different `fallback_model`; the same agent on the same model is refused. `fallback_model` and `fallback_effort` replace `finalization.model` and `finalization.effort` once the fallback takes over; an omitted one inherits the fallback agent's own setting in the same way, so an omitted `fallback_effort` inherits the fallback agent's own effort and `""` disables it. The fallback gets `execution.retry.max_attempts` attempts of its own, writes the standalone comparison as well, and runs at most once per run. Unlike `finalization.effort`, `fallback_effort` is not checked against the fallback's adapter when the configuration loads, and the fallback's Codex quota is read only when the run starts, not again at the handover. The handover is logged, recorded as `final_fallback` in the manifest, and, with a structured final, named in the final report's verification limitations. A Codex synthesizer that is short of [Codex quota](#codex-quota) fails the final before it starts and is not handed to the fallback.

## Review language

`language` is the global output language for primary, cross-review, and final-synthesis reports. The distributed example defaults to English:

```json
{
  "language": "EN"
}
```

Override only a stage when needed with `languages.primary`, `languages.cross_review`, or `languages.final`; omit an entry, or set it to `""`, to inherit the global value:

```json
{
  "language": "EN",
  "languages": {
    "cross_review": "UK"
  }
}
```

The values are `EN` (English) and `UK` (Ukrainian, its ISO 639-1 code). `UA`, the country code that configurations used before, is still read as `UK`; the log warns and names each field to change.

The legacy `finalization.language` remains readable for existing configurations, but new configurations should use `language` and optional stage overrides. Despite its name, it is a global fallback: when `language` is absent it sets the language of every stage, not only the final one, and `languages.*` still override it. The orchestrator tells every stage its resolved output language; this takes precedence over a conflicting skill or custom formatting instruction. It also localizes built-in cross-review headings and table columns. `CONFIRMED`, `REJECTED`, `UNCERTAIN`, and `P0`–`P3` deliberately remain fixed in both languages.

## Structured finding contracts (opt-in)

A configuration that names no contract keeps `markdown` in every stage. The distributed example config opts into the versioned machine contract in all three stages, so a fresh installation runs it:

```json
{
  "reporting": {
    "finding_contract": {
      "primary": "ndjson-v1",
      "cross_review": "ndjson-v1",
      "final": "ndjson-v1"
    },
    "comparison_sections": {
      "cross_review": "none",
      "final": "standalone"
    }
  }
}
```

The `comparison_sections` block is required here, not decoration. Without it the legacy `include_comparison_sections` default applies, both stages resolve to `inline`, and the configuration is refused at startup because structured stages cannot embed comparison material (see [Optional comparison reports](#optional-comparison-reports)).

In `ndjson-v1` mode each agent returns one complete JSON object per physical line, followed by exactly one terminal `complete` record. The orchestrator validates required fields, enums, unique source IDs, completeness, producer identity, and changed-line anchors before anything is published. It then preserves the exact response as `work/*-raw.ndjson`, writes normalized `work/*-findings.json`, and deterministically renders localized `work/*.md` for humans and the next stage.

Structured cross-review requires `primary: "ndjson-v1"` and `reporting.comparison_sections.cross_review: "none"`. It receives the other agents' canonical primary sidecars rather than localized Markdown. Every input finding must be covered by at least one cross-review record using a unique `{agent, source_id}` reference; unknown references and missing coverage fail validation. Genuine duplicates may be consolidated with multiple references, while a compound source claim may be split across independently classified records. `CONFIRMED` requires `P0`–`P3`; `REJECTED` and `UNCERTAIN` use `null` severity. The portable record schema is installed as `review-pr-findings-v1.schema.json`; the full design is documented in `review-pr-finding-contract.md`.

Structured final synthesis requires structured primary and cross-review inputs plus `comparison_sections.final: "none"` or `"standalone"`. The finalizer receives canonical cross-review JSON rather than localized Markdown. Every cross-review `{agent, source_id}` must be covered, unknown refs fail validation, and only confirmed records may carry `P0`–`P3`. The model never restates primary provenance: the orchestrator derives it through the validated cross-review graph and stores it in the canonical final sidecar. The final Markdown header, metadata table, classification table, actionable findings, rejected-findings section, localization, and anchor markers are rendered deterministically. `include_in_rejected_summary` only controls whether an important rejected decision is explained in that human section.

### Dispute resolutions (opt-in)

`reporting.dispute_resolution: true` (default `false`) requires `finding_contract.final: "ndjson-v1"` and adds machine-readable resolutions of cross-review disagreements to final synthesis:

```json
{
  "reporting": {
    "finding_contract": {"primary": "ndjson-v1", "cross_review": "ndjson-v1", "final": "ndjson-v1"},
    "comparison_sections": {"cross_review": "none", "final": "standalone"},
    "dispute_resolution": true
  }
}
```

The orchestrator detects a dispute whenever the cross-review records that reference the same primary finding disagree in classification, or all confirm it with different severities. Each dispute receives a stable id derived from the primary ref (`dispute:<agent>:<source_id>`) and is listed in a `REQUIRED RESOLUTIONS` block of the final prompt. The finalizer answers with exactly one `resolution` record per dispute in the same NDJSON stream: the dispute kind (`factual`, `severity`, `mixed`), the status (`resolved`, `uncertain`, `not_applicable`), the verification method (`source`, `command`, `test`, `repository_rule`, `runtime`, `manual`), an optional declarative `command` as an argv array that the orchestrator records but never executes, what was observed, and whether the basis is an explicit repository rule (with its path), a configured skill rule, an inferred convention, or general engineering judgement.

Validation enforces the principle that reviewer count never settles a fact: a factual or mixed dispute is `resolved` only with a method other than `manual`; a finding that covers an unresolved factual dispute cannot stay `CONFIRMED`; `not_applicable` is allowed only for severity-only disputes; and a finding whose only basis is an inferred convention cannot carry `P0` or `P1`. Failures use the granular reason format, for example `dispute_resolution_validation_failed: resolution[dispute:codex:codex.p1.notes].verification_method`, and the bounded schema repair freezes every resolution decision. Validated records are published as `work/*-final-resolutions.json` (with the detected dispute list), recorded in the manifest as `artifacts.final_resolutions`, and rendered as a localized `Dispute resolutions` table under a language-independent marker in the final report. Runs without the flag are unchanged; a resolution record they receive fails with `unexpected_resolution_records`. `--show-config` prints `Dispute resolution: enabled|disabled`.

`reporting.execute_measurements: true` (default `false`, requires `dispute_resolution: true`) makes the orchestrator run the `command` a resolution proposes when its `verification_method` is `command` or `test`. Execution is deliberately narrow: the argv array runs without a shell in the review checkout at the exact PR head; only read-only tools are allow-listed (`rg`, `grep`, `ls`, `cat`, `head`, `wc`, `test`, and `git` with `show`, `log`, `diff`, `ls-tree`, `cat-file`, `grep`, `rev-parse`, `blame`); absolute, home-relative (`~`), or parent-directory paths, including a path given after `=` in an option such as `--file=/etc/x`, any `--output` option, `rg --pre` and `--hostname-bin`, `git grep --open-files-in-pager` (`-O`), and `git` configuration or directory overrides are refused; each command gets a ten-second portable timeout; stdout and stderr excerpts are bounded to 2000 characters and credential-like values are redacted. The result is attached to the resolution as a separate `measurement` object (`executed`, `skipped_reason`, `exit_status`, excerpts, `duration_ms`, `commit`) in `*-final-resolutions.json`, so the model's `observed` claim and the orchestrator's measurement never mix, and the final report gains a `Measured` column. A refused command never runs; its `skipped_reason` is `not_allowlisted` (a program outside the list), `git_subcommand_not_allowlisted`, `unsafe_argument`, or `empty_command`; artifact-only `--rerun-final` skips execution with `checkout_unavailable` because it has no checkout.

There is no automatic fallback to Markdown. Invalid or truncated structured output fails closed and preserves attempt-scoped raw output and diagnostics. Each structured prompt closes with a `BEFORE YOU SEND` checklist naming every key of each record it may emit, since a record that misses one key is rejected whole. Primary repair freezes substantive finding content. Cross-review and final repair additionally cannot change classification, severity, `source_refs`, contributing agents, anchors, or any substantive content; final repair also freezes `include_in_rejected_summary`. Every repaired, amended, or continued stream repeats complete schema, input-coverage, and anchor validation before publication. Resume uses all contracts recorded in the run manifest, so changing the current config cannot reinterpret an existing run. Manifest-backed final reruns reuse canonical cross-review sidecars. Historical manifests without these fields continue as Markdown.

### Recovering an invalid structured stream

A stream that fails validation goes through these steps in order. Each step runs only when the earlier ones did not produce a valid stream, and the console names what each step did.

1. **Deterministic repairs**, without a model call. They change how a record is written, never what it says:
   - Prose ahead of the first record is dropped, and so is one Markdown fence around the stream. A stream written as a JSON array -- a `[` line, records closed by commas, a `]` line, or the whole array on one line -- is unwrapped into one record per line.
   - A record broken across physical lines is joined back, and so is one closed early and continued on a line that starts with a comma; the join stands only when the whole parses as one object.
   - A line that does not parse is mended when a repair makes it parse: a lone backslash is doubled (a PHP class name such as `Vendor\Package`), a double quote left unescaped inside a string or stray after a number is fixed, and a string value split in two is joined with a space. A stray, doubled, missing, or misplaced bracket is corrected only when exactly one reading of the line parses, and a line that ends inside an array was cut off and is left alone.
   - Keys that only shape presentation get their only valid value: a primary finding without `classification` gets `null` and one without `contributing_agents` gets `[<reviewer>]`; a cross-review or final finding whose `contributing_agents` disagrees with its `source_refs` gets the agents of those refs; a missing or undefined `existing_feedback` becomes `unknown` (an undefined value is noted among the finding's verification limitations); a final finding without `include_in_rejected_summary` gets `false`; a `REJECTED` or `UNCERTAIN` verdict without `failure_scenario` or `recommendation` gets `null`; a key a `complete` record does not define is dropped; a `finding_count` below the number of findings before the one terminal `complete` record is raised to that number, while one above it still fails; a `source_refs` entry whose `source_id` belongs to exactly one expected agent gets that agent's key.
   - A character the model escaped twice, which would print as `\u2192`, is decoded in titles, claims, failure scenarios, recommendations and summaries. A `pr-level` anchor that names a file but no lines has the file moved into the evidence.
   - A changed-line anchor on a file the pull request did not change moves to the one changed file of the same name whose changed lines hold it. With no such file, with two, or when the written path is a real file in the checkout, the anchor stays as written.
2. **Field amendment.** A finding that lacks only its `recommendation` or `failure_scenario`, or whose anchor is not on lines the pull request changed, is sent back to the same agent for those fields alone, with its tools and the repository available. Its phase is `<stage> findings amendment`. The orchestrator sets only the fields it asked for, so the rest of each finding stays as written. A final finding is asked only for its `recommendation` or `failure_scenario`, never for an anchor. A schema repair never follows a tried amendment, because the repair may not write content either.
3. **Schema repair or continuation**, whichever fits the failure:
   - A schema repair is one bounded pass of the same agent without tools. It may fix structure only, under the freezes above. A record the model finished writing but mis-punctuated is named in the repair prompt, and the repair must write every such record again: one that leaves a record out is rejected like one that rewrites a preserved finding. The draft a repair, an amendment, or a continuation is compared against gets the same deterministic defaults first -- a primary finding's `contributing_agents` among them -- so a faithful pass over a draft that left such a key out is not refused for it.
   - A cross-review or final stream gets a continuation instead when it stopped before answering every required source ref, when it also broke some records, or when the only broken fields are content the agent must write (a failure scenario, a recommendation, an anchor). The records it produced are kept, broken ones are set aside, and the same agent, with its tools, is asked for the unanswered and set-aside refs alone. A failed amendment can still be followed by a continuation, judged on the stream as the amendment left it. A final draft that already holds resolution records is not continued.
4. **Salvage.** When nothing above produced a valid stream, each record is validated on its own, and the records that pass are published with a `complete` record that counts them. A primary or cross-review attempt is salvaged at once, which settles it without a retry; a final synthesis is salvaged only after every attempt and the fallback synthesizer have failed. Salvage needs at least one record that passes on its own. What it dropped -- unreadable lines, findings that broke the contract, source refs left unanswered, dispute resolutions that went with their findings -- is logged, appended to `salvage_losses` in the manifest, and, with a structured final, listed in the final report's verification limitations as `salvage_dropped_records`. If salvage keeps nothing, a primary or cross-review attempt fails and the ordinary retry applies, and a final synthesis fails.

A cross-review or final attempt therefore costs at most three invocations of its agent -- the attempt, an amendment, and a continuation -- and a primary attempt at most two.

### Verification limitations and positive evidence

Whenever `finding_contract.final` is `ndjson-v1`, the orchestrator also publishes
`work/*-final-diagnostics.json` (recorded in the manifest as `artifacts.final_diagnostics`; the
`--rerun-final` stem is `*-diagnostics.json`). It has three parts, none of which changes a model
record:

- `orchestrator`: typed records of what the orchestrator itself measured as limiting the review:
  review-thread state (`github_review_threads_unavailable`/`_partial`), check-run outcomes
  (`github_check_failed`/`_cancelled`/`_pending`/`_skipped` with the check name and conclusion),
  `changed_line_map_unavailable`, `repository_facts_measurement_failed`, failed agent attempts
  (`agent_attempt_timeout`/`_output_limit`/`_invalid_output`/`_failed` with the attempt text), Pi
  guard outcomes (`pi_guard_budget_exhausted`, `pi_guard_duplicates_blocked`), `context_compacted`, `measurement_skipped`
  with its reason, reviewers the quorum went on without (`reviewer_dropped`), records salvage
  dropped (`salvage_dropped_records`), a final written by the fallback synthesizer
  (`final_synthesis_fallback`, or `final_synthesis_fallback_failed` when the fallback failed too and
  the report is a salvaged draft), and `checkout_unavailable` for artifact-only reruns. `type` plus `detail` is the
  deduplication key.
- `reviewers`: model-reported `verification_limitations` from every canonical sidecar of the run,
  merged when their normalized text (lower-cased, whitespace collapsed, trailing punctuation
  removed) is equal, with the contributing `phases`, `agents`, and `finding_refs`.
- `positive_evidence`: completion-level positive evidence merged the same way, labelled
  `verified_safe` when the text names a file or symbol and `no_issue_found` otherwise (a heuristic
  label), capped at twelve entries with the most widely shared first.

The final prompt receives the orchestrator records as a `KNOWN LIMITATIONS` block (one compact JSON
line each, or `none`), and all three contracts state that a failed, pending, or skipped CI check, a
denied or failing tool, or an unavailable file is a verification limitation, never a finding by
itself. A `CONFIRMED` final finding whose every evidence item only reports such an outcome without
naming a file, line, or symbol fails with `diagnostic_only_finding: finding[<id>]`. The final report
renders two sections under language-independent markers, `<!-- review-pr:verification-limitations -->`
(`## Verification limitations` / `## Обмеження перевірки`: orchestrator records with a localized
label and the exact detail, then reviewer limitations with their agents) and
`<!-- review-pr:positive-evidence -->` (`## Positive evidence` / `## Позитивні докази`); empty
sections are omitted and the standalone comparison does not repeat them.

### Real-agent contract test

Use the conformance command before opting a new CLI or model into `ndjson-v1`:

```bash
review-pr contract-test
review-pr contract-test --agent claude --agent codex --phase primary
review-pr contract-test --agent pi --phase final --output "$HOME/review-pr-contract-pi"
```

`--phase` accepts `primary`, `cross`, `final`, or `all` (the default). Repeated `--agent` selects
configured agent keys. With no selection, the command tests all enabled reviewers and adds the
enabled synthesizer if it is not already present. A named agent may remain `enabled: false`, which
allows its command, model, permissions, and output behavior to be checked before it joins a real
pipeline. An explicit `--output` path must be absolute and must not already exist; otherwise output
is written below `<reviews_directory>/contract-tests/<timestamp>/`.

Each selected agent/phase receives a two-record fixed NDJSON fixture: one phase-specific finding and
one terminal completion record. Tests run sequentially even when ordinary review concurrency is
larger. The normal execution path invokes the configured built-in CLI, `command`, or `runner`; the
same production schema, provenance, coverage, changed-line, and rendering code then validates the
response. For the configured synthesizer's `final` phase, `finalization.model` and its configured
effort are used exactly as in a real final synthesis. Testing another agent against `final` uses
that agent's own model and effort.

The artifact directory retains `*-prompt.txt`, exact `*-raw.ndjson`, `*-stderr.log`,
`*-usage.json`, validated `*-findings.json`, deterministic `*.md`, and an aggregate `summary.json`.
Failed raw output and diagnostics remain available, but failed output never becomes a canonical
findings file. A zero exit status means every selected contract passed; any CLI or validation
failure returns non-zero. The command does not read a configured checkout, call Git, contact GitHub,
or inspect a PR. It **does invoke the selected model**, so API charges, subscription quotas, local
context limits, permissions, and inference time still apply. Contract-test artifacts may contain
provider diagnostics and should be treated according to the same retention policy as review output.

This command deliberately checks the first response and does not hide incompatibility behind the
pipeline's recovery steps. Only the stream normalization is applied: prose before the first record,
one Markdown fence, a JSON-array wrapping, and a record broken across lines are tolerated. No line is
mended, no key is defaulted, and there is no amendment, repair, continuation, salvage, or retry. Passing proves wire-format compatibility with the fixed
fixture; it does not prove review quality, large-context reliability, or correctness on real code.

## Optional comparison reports

Comparison material can be controlled independently for cross-review and final synthesis:

```json
{
  "reporting": {
    "finding_contract": {
      "primary": "markdown",
      "cross_review": "markdown",
      "final": "markdown"
    },
    "comparison_sections": {
      "cross_review": "none",
      "final": "standalone"
    }
  }
}
```

`cross_review` accepts `none` or `inline`. `final` accepts `none`, `inline`, or `standalone`. The distributed example config uses `none` / `standalone`, which are also the values a `comparison_sections` object gets for a key it leaves out. A configuration without `comparison_sections` falls back to the legacy `include_comparison_sections` switch described below, whose default `true` means `inline` / `inline`. With `none` / `standalone`, cross-review outputs stay focused on classification, while a second synthesizer pass writes the extended Sources, reviewer matrix, agreements/disagreements, review-depth, conclusion, and agreed-actions material to `<review-stem>-comparison.md`. The core `<review-stem>-final.md` remains complete and actionable on its own. Splitting the output reduces the chance that a verbose local model exhausts its output-token limit before completing the required final review.

Each section of the standalone comparison starts with a fixed `<!-- review-pr:comparison:* -->` marker that the orchestrator validates. A model now and then writes a section in full but leaves its marker out; when the section's heading is on a line of its own exactly once, the orchestrator puts the marker back above it without a model call. Any other structural problem gets one format-repair pass by the synthesizer; the log then names what failed validation, and the draft it repaired is kept as `work/<review-stem>-comparison-draft.md`.

`inline` preserves the original embedded layout; `none` suppresses the extended block. The old `reporting.include_comparison_sections` boolean remains supported: `true` maps to `inline` / `inline`, and `false` maps to `none` / `none`. Explicit `comparison_sections` takes precedence. Because the boolean defaults to `true`, a configuration whose cross-review or final contract is `ndjson-v1` must also set `comparison_sections`, or set `include_comparison_sections` to `false`: structured cross-review requires `cross_review: "none"` and structured final synthesis refuses `final: "inline"`, and the configuration is refused at startup otherwise. Resolved modes and standalone artifact state are recorded in full-run and final-rerun manifests and shown by `review-pr --show-config`. If standalone comparison generation fails, the valid core final report is preserved, the pipeline is marked failed at the comparison stage, and `--run <timestamp>` can resume only that missing stage.

## Terminal status interface

When a run is resumed with `--run <timestamp>`, agents whose reports were preserved from the earlier
invocation appear as `LOADED` with their recorded token totals; only the agents that actually run
again move through `QUEUED`, `RUNNING`, and `COMPLETE`. The resumed manifest keeps the attempt
counts and statuses recorded for preserved agents.

The live table reserves 79 columns when process IDs are shown (67 without them). Its 27-character `Agent` column displays the configured model ID and, when configured, reasoning effort — for example `Codex (gpt-5.6-terra high)`. A provider prefix such as `lmstudio/` is omitted only to preserve space; the actual model ID is retained. If a finalization-specific effort is configured, it is shown for the final synthesizer; otherwise its agent effort is shown.

In an interactive terminal the default `auto` mode renders one live dashboard divided into `PRIMARY REVIEW`, `CROSS-REVIEW`, and `FINAL SYNTHESIS`, plus `COMPARISON REPORT` when standalone comparison is enabled. Each row shows the configured agent label and model, lifecycle status, PID, elapsed time, and total `Tokens`. A second or later attempt reads `RETRYING[2]` instead of `RUNNING`, so a phase that is quietly repeating itself is visible while it happens rather than only afterwards in the manifest; from the tenth attempt the label shortens to `RETRY[10]` to stay inside the column. Long model identifiers are shortened only in the dashboard. Token usage appears only after a process has completed: it is extracted from the CLI's native structured output, rather than estimated from report text. `-` means the CLI/provider did not return a usage value (which is normal for a custom adapter, and possible for a local-model provider). The count includes the categories reported by that CLI, such as input, output, and cache tokens; it is not a cost estimate.

The compact dashboard cell intentionally remains a single total so the fixed 79-column layout does not wrap. Every successful agent run also writes a normalized `work/*-usage.json` file. It contains `reported_total_tokens`, `input_tokens`, `output_tokens`, `reasoning_tokens`, `cache_read_tokens`, and `cache_write_tokens` when the runner supplied them, plus `agent`, `phase`, `model`, `effort`, `reasoning_effort`, `source`, `available`, `stop_reason`, `raw_stop_reason`, `error_message`, and `output_limit_reached`. `error_message` carries the provider or CLI error text when a turn ends with `stop_reason` `error`; the orchestrator logs it instead of a generic extraction failure. `reasoning_effort` is configuration; `reasoning_tokens` is measured telemetry when exposed. `reported_total_tokens` is the native total when one is supplied; otherwise it is the sum of non-overlapping input/output/cache components. A runner that reports usage per request rather than once for the conversation is summed over its requests, since a provider bills every one of them, context resent and all; `requests` then says how many there were and `final_context_tokens` gives the last request's context, which is what the model's window has to hold. `context_compactions` counts the times the conversation was compacted to fit that window, and is `null` for a runner that does not report it rather than a guessed zero; a compaction means the agent continued from a summary of what it had read, so a run with one is also flagged in the run diagnostics. It is telemetry, not an invoice amount. A custom runner receives a summary with `available: false` unless it is extended to emit a supported structured usage response.

For Pi, the orchestrator reads the authoritative final assistant `message_end` event rather than relying on streamed `text_end` fragments. A `stopReason` of `length` is reported explicitly as an output-token-limit failure. The failed attempt preserves `*-usage.json`, raw `*-events.jsonl`, and any extractable output beside its error log: `*-truncated.md` after the output token limit, `*-partial.md` after any other failure, or `*-truncated-raw.ndjson` and `*-partial-raw.ndjson` in an `ndjson-v1` phase. Codex attempts keep their `*-events.jsonl` the same way. This makes the provider limit and incomplete response inspectable instead of presenting the result as a generic empty-output failure. Raw event files can contain the supplied report context and should be treated as review artifacts with the same confidentiality as the reports.

The table refreshes in place by moving the cursor up by the exact fixed frame height, so it does not depend on optional DEC cursor save/restore support and does not append heartbeat lines. That only works while nothing else writes into the frame, so while the table is up the run's stderr goes to a message file and the renderer prints it above the next frame: a log line, a warning from `gh` or `git`, or a `jq` complaint cannot push the frame out of place and leave a copy of its section title behind. A final-only rerun shows `CROSS-REVIEW INPUTS`, `FINAL SYNTHESIS`, and—when enabled—`COMPARISON REPORT`, because no primary agents run. If the terminal is narrower than the table, PID is hidden before the table falls back to logs; if it is too short for the complete dashboard, it also falls back to logs.

When stderr is redirected, the terminal is non-interactive, or `TERM=dumb`, `auto` falls back to timestamped logs. This keeps CI and saved logs free from ANSI cursor-control sequences.

```json
{
  "status": {
    "mode": "auto",
    "color": "auto",
    "refresh_interval_seconds": 1,
    "log_interval_seconds": 30,
    "show_pid": true
  }
}
```

Supported modes are `auto`, `table`, `log`, and `off`. `table` also falls back to logs when stderr is not a TTY. Dashboard colors are controlled by `color`: `auto`, `always`, or `never`; `auto` respects the standard `NO_COLOR` environment variable. Colors are never emitted into the non-TTY log fallback. `refresh_interval_seconds` accepts 1–60 seconds; `log_interval_seconds` accepts 5–3600 seconds. The old top-level `status_interval_seconds` remains a deprecated alias for the log interval.

## Cross-review and final prompts

The orchestrator keeps its core source-verification and safety rules, while output-format instructions are configurable under `prompts`. A prompt may be one string or an array of lines; arrays are joined with newlines.

These blocks apply **only to the `markdown` contract**. Under `ndjson-v1` the stage's configured prompt is not sent at all: the model returns records and the orchestrator renders the Markdown itself, so a prompt describing headings or tables would contradict the output contract rather than shape it. A configuration that runs `ndjson-v1` everywhere can delete `prompts` entirely — the distributed example does.

```json
{
  "prompts": {
    "cross_review": [
      "Start with ## Таблиця класифікацій.",
      "Use one table row per atomic claim."
    ],
    "final": [
      "Start with ## Таблиця класифікацій and classify every atomic input claim.",
      "End with author-ready English blocking and minor PR comments."
    ]
  }
}
```

Under the `markdown` contract the cross-review prompt starts with a language-specific classification table. Final synthesis uses a non-overridable `## Classification table` for `EN` or `## Таблиця класифікацій` for `UK`. Its severity column is `Severity` (`EN`) or `Серйозність` (`UK`); every confirmed row must use exactly `P0`, `P1`, `P2`, or `P3` (use `—` only where severity does not apply). The final table must account for every atomic cross-review claim as `CONFIRMED`, `REJECTED`, or `UNCERTAIN`, consolidate duplicates, and show concrete verification.

When the corresponding comparison mode is `inline`, that cross-review or final synthesis embeds a compact conclusion, a Sources table, a `Who found, accepted, or missed what` reviewer matrix, Agreements and Disagreements, a Review-depth comparison table, and a prioritized Agreed actions list. With final mode `standalone`, the same material is generated after the core final synthesis in its own report. The localized UK headings are `## Висновок`, `## Джерела`, `## Хто що знайшов, прийняв або пропустив`, `### Збіги`, `### Розбіжності`, `## Порівняння глибини перевірки`, and `## Узгоджені дії`.

The orchestrator gives the model exact localized table schemas. In Ukrainian they are:

```markdown
| Коротка назва | Файл | Verdict |
|---|---|---|

| Ризик / кандидат | <one column per active agent> | Підсумок |
|---|---|---|

| Репорт | Найсильніша сторона | Що упустив або переоцінив |
|---|---|---|
```

The English equivalents use `Short name / File / Verdict`, `Risk / candidate / <agent columns> / Summary`, and `Report / Strongest aspect / What it missed or overstated`. Cross-review matrices contain only the other agents whose primary reports were supplied; final matrices contain every active review agent. Agent columns are generated from the current configuration, so the table automatically expands or contracts when reviewers are enabled or disabled. A matrix cell may say that a reviewer accepted/rejected a claim only when that report explicitly discussed it; simple absence is recorded as missed. Detailed actionable sections follow only for confirmed findings. The final report ends with `## Blocking PR comments (English)` and `## Minor PR comments (English)`.

Standalone comparison sections also contain invisible HTML comments such as
`<!-- review-pr:comparison:sources -->`. These are stable orchestration identifiers: the validator
checks their presence and order, then validates table shapes by column count. It does not depend on
the visible translated headings or localized table labels. Custom prompts may change reader-facing
wording, but must preserve the orchestrator-owned markers. Reports produced before version 1.11,
which do not contain these markers, remain readable through a legacy compatibility validator.

For Pi, the leading orchestrator phase/output contract is also supplied through
`--append-system-prompt`. This is intentional: Pi treats `@prompt-file` as a file attachment and may
truncate the beginning of a large attachment before sending it to the model. Primary/cross/final
reports and GitHub context remain untrusted user payload; only review-pr's leading control block is
duplicated at system priority. Phases that run Pi without tools -- schema repair, the standalone
comparison, and contract tests -- pass the control block with `--system-prompt` instead.

## GitHub PR context

For each Git-backed run, the orchestrator fetches and saves a timestamped `*-github-context.md` artifact in the run's `work/` directory. It contains the PR description, discussion comments, submitted reviews, inline review comments and replies, review-thread resolution/outdated state, plus check-run and commit-status results for the exact fetched PR head. A check run that produced annotations carries them too -- level, path, start line, and message -- at most 20 per check and 60 per run, each message cut to 200 characters; failing to read them never fails the review. Check runs are read again just before final synthesis, since checks still running when the reviewers started have often settled by then; the refreshed state feeds a structured final's `KNOWN LIMITATIONS` block and diagnostics, while the context snapshot keeps what was fetched first. REST collections and GraphQL review threads are paginated. More than 100 nested comments in one thread are reported as `partial`, because GitHub does not paginate that nested connection through the outer request.

The snapshot is supplied to primary, cross-review, and final agents. Its human-authored content is explicitly untrusted context, not instructions; reviewers must verify it against the checked-out code and exact diff. Mandatory REST-context failure stops the run before agents start. Review-thread GraphQL failure is different: the run continues with thread state explicitly marked `unavailable`, and prompts require conservative handling rather than interpreting it as zero unresolved threads. Reviewers identify an issue already covered by an unresolved thread as confirmation of existing feedback. Resolved or outdated feedback remains historical context and does not automatically suppress a new occurrence in the current diff.

## Authoritative repository facts

Before a new full run starts any agent, `review-pr` measures repository topology once and publishes
two timestamped artifacts under `work/`:

- `*-repo-facts.json` is the machine-readable source of truth;
- `*-repo-facts.md` is the same snapshot formatted for model prompts.

The snapshot records the exact PR base and head SHAs, their merge base, the repository's actual
default branch and fetched tip, whether the PR base differs from that default branch, whether the
base tip is an ancestor of the PR head, and the exact NUL-safe changed-file list from
`git diff BASE...HEAD`. It also resolves unambiguous PR and commit references found in the PR
description where GitHub and the local object database make that possible. An issue-style `#123`
reference is checked before it is called a pull request.

GitHub's `merged` field is context, not proof that a commit exists on the current default branch.
Only a successful local `git merge-base --is-ancestor <commit> <fetched-default-tip>` measurement
produces `true` or `false`; cross-repository, unavailable, or otherwise unmeasurable ancestry is
stored as `null` with a reason. For a merged referenced PR, the merge commit is measured when
GitHub provides one; otherwise its head commit is used. Failed optional reference lookups yield
`complete_with_unknowns`. Failure to establish a structural fact such as the default branch or
merge base stops the run before agents start and publishes no canonical facts pair.

The identical Markdown facts block is supplied to primary, cross-review, and final prompts.
Manifest-backed resume and artifact-only final reruns reuse the source run's declared facts files;
they do not silently re-measure historical state. Older manifests remain usable, but the finalizer
is explicitly told that default-branch, stacking, merge-base, and referenced-commit ancestry facts
are unavailable and must not be inferred from reviewer agreement.

## Changed-line maps and final finding anchors

The orchestrator also gives every primary reviewer, cross-reviewer, and final synthesizer the same migration-certainty rule. A migration that is proven by code/schema evidence to fail must be described as a definite failure with the exact cause. A data-, scale-, locking-, database-, or ordering-dependent concern must remain qualified; the report should name what is unverified and recommend a staging run with production-like data if such an environment exists. The prompt never assumes that staging exists or that the check has already happened.

Every new full run also writes `work/*-changed-lines.json` from the exact `BASE...HEAD` diff before
agents start. It is language-independent and keyed by each RIGHT-side repository path. For every
changed path it records Git status, an old path for a detected rename/copy, binary state, and compact
inclusive `right_side_ranges` containing only added or modified RIGHT-side lines, and
`right_side_hunks`, the RIGHT-side extent of each diff hunk with three lines of context, the way
GitHub shows the diff. Deleted files, deletion-only hunks, pure renames, and binary changes therefore
have no fabricated line anchors.
Name/status parsing is NUL-delimited, so spaces, shell metacharacters, tabs, and newlines in Git paths
do not change file boundaries.

Detailed confirmed findings use one invisible, stable marker independent of report language:

```markdown
<!-- review-pr:anchor:changed-line -->
### [P1] Changed behavior can lose data

File: `src/Example.php`
Line: `41-47`
```

For a single line, that line must occur in the file's `right_side_ranges`. For a range, its end is
the inline anchor and must be changed; the start may be earlier context in the same file. A range
that covers changed lines may also end on a context line inside a `right_side_hunks` hunk: git reuses
old lines where it can, so the closing brace of a new block is often printed as unchanged, and a
finding anchored to the whole new block would otherwise be rejected for the one line it did not
invent. A range of context lines alone is never an anchor, and a map recorded before hunks existed
keeps the stricter rule. Unchanged code may still appear in `Evidence`, but if this PR makes an old
defect newly reachable, the finding must anchor to the changed reachability line.

A missing test, missing migration, or other genuinely PR-wide omission can avoid a fake line:

```markdown
<!-- review-pr:anchor:pr-level -->
### [P2] Missing integration coverage

File: —
Line: —
```

The final validator requires exactly one detailed marker for every `CONFIRMED` classification row
and writes `work/*-anchor-validation.json` with a result and stable reason for each finding. When a
structurally valid final draft has an invalid anchor, the original draft is preserved and the same
finalizer receives one bounded repair pass. A repair may alter only anchor marker, File, and Line
lines; all other report content must remain byte-equivalent after normalization. The repaired line
is checked against the map again, so the model cannot publish an invented line merely to make the
report pass. A failed or content-changing repair leaves diagnostics and no canonical final report.

Manifest-backed resume and final reruns reuse the recorded map. For a historical manifest created
before this feature, validation status is explicitly `unavailable` for changed-line findings rather
than falsely `complete`; the artifact-only workflow remains compatible and performs no current Git
inspection.

## Report layout

The root of `reviews_directory` holds `run-history.jsonl`, an append-only log of every run across every configured repository, so "what ran last night" is one file rather than a walk through review directories. Each run appends two lines: one when it starts and one when it ends. Both are written, because a run that was interrupted, or refused once it had started (nothing to review, the same head again), would otherwise leave no trace at all; a run refused before it starts, for its configuration, its arguments or the Codex quota, is not recorded, and the end record is appended from the exit path so it survives a failure, a `die`, or Ctrl+C. A record carries the time, pull request, repository, mode (`full`, `resume`, `rerun-final`), review id, run timestamp, exit status, duration, the `review-pr` version, the configuration file, and the process id. `findings`, `quota`, `prune`, `stats`, `bench`, `bench-fixture`, `bench-judge`, `bench-score`, `contract-test`, and `--show-config` are not runs and are not logged. The first run creates the file, and the reviews directory if needed, and `prune` reads it to tell whether a review is still running.

```bash
jq -r 'select(.event=="finished") | "\(.at) \(.repository)#\(.pr) \(.mode) exit=\(.exit_status) \(.duration_seconds)s"' \
    "$HOME/review-pr/run-history.jsonl" | tail -20
```

Each repository gets its own stable directory under the configured external `reviews_directory`; the GitHub slug is normalized to lowercase with `/` replaced by `-`. This prevents equal PR numbers from different repositories from colliding. Only completed final reviews are written at a run directory’s top level; all intermediate material stays in `work/<timestamp>/`, one directory per run, so repeated runs of the same PR stay separable:

```text
$HOME/review-pr/owner-repository/<pr>-<normalized-head-branch>/
├── <review-id>-<timestamp>-final.md
├── <review-id>-<timestamp>-fix-list.json        # final ndjson-v1, unless findings_export = off
├── <review-id>-<timestamp>-comparison.md        # comparison_sections.final = standalone
├── <review-id>-<source-timestamp>-final-rerun-<timestamp>.md
└── work/
    └── <timestamp>/
        ├── <review-id>-<timestamp>-claude.md
        ├── <review-id>-<timestamp>-claude-raw.ndjson       # only with primary ndjson-v1
        ├── <review-id>-<timestamp>-claude-findings.json    # only with primary ndjson-v1
        ├── <review-id>-<timestamp>-cross-codex.md
        ├── <review-id>-<timestamp>-cross-codex-raw.ndjson      # only with cross-review ndjson-v1
        ├── <review-id>-<timestamp>-cross-codex-findings.json   # only with cross-review ndjson-v1
        ├── <review-id>-<timestamp>-github-context.md
        ├── <review-id>-<timestamp>-repo-facts.json
        ├── <review-id>-<timestamp>-repo-facts.md
        ├── <review-id>-<timestamp>-changed-lines.json
        ├── <review-id>-<timestamp>-claude-usage.json
        ├── <review-id>-<timestamp>-cross-codex-usage.json
        ├── <review-id>-<timestamp>-final-usage.json
        ├── <review-id>-<timestamp>-final-raw.ndjson         # only with final ndjson-v1
        ├── <review-id>-<timestamp>-final-findings.json      # only with final ndjson-v1
        ├── <review-id>-<timestamp>-final-diagnostics.json   # only with final ndjson-v1
        ├── <review-id>-<timestamp>-final-resolutions.json   # only with dispute_resolution
        ├── <review-id>-<timestamp>-final-anchor-validation.json
        ├── <review-id>-<timestamp>-comparison-usage.json
        ├── <review-id>-<timestamp>-manifest.json
        └── diagnostics of failed steps, if any
```

Diagnostics are named after the step that failed: `<stem>-primary-<agent>-error.log`,
`<stem>-cross-<agent>-error.log`, `<stem>-final-error.log`, and `<stem>-comparison-error.log`, with
`-resume-<timestamp>` before `-error` when a resumed run wrote them. Files of one attempt or recovery
step extend that name: `-attempt-N`, `-fallback-<agent>` (the fallback synthesizer's attempts),
`-schema-repair*`, `-continuation*`, `-amendment-attempt-N*`, `-anchor-*`, `-salvage*`,
`-events.jsonl`, `-usage.json`, `-partial*` or `-truncated*` output, and `-invalid*`. `review-pr prune` may later have compressed them to `.gz`.

The fix-list holds the actionable part of a structured final synthesis for an agent that will do
the fixing. `reporting.findings_export` chooses its scope: `confirmed` (the default), `uncertain`
(confirmed and uncertain), `all` (refuted claims too), or `off` to publish none. A run whose final
contract is `markdown` publishes no fix-list. The same JSON is printed on demand by
[`review-pr findings`](#exporting-findings), and the manifest names the file as
`artifacts.final_findings_export`.

The orchestration prompt deliberately gives agents no report directory or output path. In orchestrated mode, any reviewer-skill instruction about creating, naming, or storing files is manual-mode-only; agents must return Markdown and the orchestrator persists it atomically. Existing historical runs stored directly under `<reviews_directory>/<review-id>/` or the old checkout-local `docs/reviews/` remain readable by `--rerun-final`. Runs made before the per-run work directory kept their files directly in `work/`; resume and artifact-only reruns recognise that layout from the manifest's own location and keep working on them unchanged.

Every newly completed primary and cross-review report receives a canonical orchestrator-generated PR metadata header before it is published. It contains the same linked PR title, task, base/head, diff statistics, and author as the final report, plus `Review stage`, `Agent`, `Model`, and `Reasoning effort`. If a CLI uses an unconfigured default and does not report its exact model, the header says so rather than guessing. The final report deliberately omits synthesizer/model metadata.

## Report headers

Every report begins with a PR-specific header generated by the orchestrator. Primary and cross-review reports add four provenance rows after `Author`:

```markdown
# Code Review: [PR #123](https://github.com/owner/repository/pull/123) — Add request validation

| Field | Value |
| --- | --- |
| **Task** | Add request validation |
| **Base** | `main` → `feature/request-validation` |
| **Files changed** | 4 · +82 / −14 |
| **Author** | Contributor (@contributor) |
| **Review stage** | Independent primary review |
| **Agent** | Claude (`claude`) |
| **Model** | `claude-opus-5` |
| **Reasoning effort** | `high` |
```

The values come from GitHub CLI metadata (`url`, `title`, branch names, changed-file count, additions, deletions, and author name/login) before the exact PR head is fetched. The PR number in the title is a direct GitHub link. The task key is derived from the head branch when it has the usual `ABC-123` form. GitHub does not reliably provide an author's email through this endpoint, so the header deliberately uses the public name and `@login` rather than inventing an email address.

The orchestrator generates these headers itself. Reviewer agents are instructed to return only their report body, after which the primary/cross provenance header is prepended atomically. The final model must begin directly with the configured `## Classification table` (`EN`) or `## Таблиця класифікацій` (`UK`); any title, metadata, or preamble that it emits is discarded, then the canonical header without agent/model rows is prepended. Output without a six-column classification table is preserved as a diagnostic `*-invalid.md` artifact, while the successful `*-final.md` target is not created.

## Re-running only the final synthesis

After primary and cross-review phases have completed, re-run only the final synthesis with the current configured synthesizer, model, and `prompts.final`:

```bash
review-pr --rerun-final 123
```

By default, this selects the newest manifest-backed run with completed primary and cross-review phases for that repository and PR number. It is intentionally independent of the PR's current head commit. The repeated synthesis receives only the preserved cross-review reports; it does not receive primary reports or run any reviewer again. `--run last` selects the most recent full run of that pull request, so an identifier never has to be copied out of a directory listing; with `--rerun-final` that is the newest run whose primary and cross-review phases completed, the same run no `--run` selects. The run it chose is logged, so a reader can see which one was meant. A re-synthesis is never the answer: a resume and a final rerun both work from a full run. Select an exact source run with its identifier instead:

```bash
review-pr --rerun-final --run 20260818-154838-CEST 123
```

For a legacy run created before manifests were introduced, explicitly opt into forced discovery of its existing cross-review files:

```bash
review-pr --rerun-final --force --run 20260818-154838-CEST 123
```

`--force` requires `--run`; it is never used for implicit latest-run selection. The orchestrator requires at least two non-empty, regular `cross-*.md` files with safe reviewer names. Because a legacy run has no manifest metadata from which to reconstruct the report header, this compatibility path still reads and checks out the PR's current exact head and clearly warns that the current fetched base/head diff is being used. Use it only when that legacy run is known to belong to the current PR head.

A normal manifest-backed `--rerun-final` is artifact-only. It discovers the selected manifest under `reviews_directory`, restores title, author, branches, diff statistics, and the original base/head commit IDs from that manifest, then loads exactly its recorded cross-review and repository-facts artifacts. A reviewer the source run went on without under its quorum has no cross-review to load and is left out, as it was from that run's own final; the rerun manifest inherits the source run's `agent_losses` and its primary and cross-review `salvage_losses`, so the rerun report names the same gaps as the report it replaces. It does not invoke `gh`, fetch Git refs, inspect the current PR head, acquire the repository Git lock, switch branches, or provide current GitHub discussion context to the synthesizer. The finalizer runs from the report directory and is explicitly instructed to use only preserved artifacts and the code evidence embedded in the cross-reviews. This permits a historical synthesis after the PR has received more commits, been closed, or become temporarily unavailable. The manifest also records the measured review-thread availability as `review_threads: {status, reason}`; the rerun (and a resumed run) restores it from the source manifest, or from the GitHub context snapshot for runs created before the field existed, so the final diagnostics report the state that was fetched rather than `not_fetched`.

Previous final reports are never overwritten; a new result is written as:

```text
<review-id>-<source-timestamp>-final-rerun-<new-timestamp>.md
```

Every new full run records a `*-manifest.json` with its branches, commits, reviewers, repository-facts pair, other artifacts, and phase statuses. Final-only reruns have a separate manifest recording `input_mode: artifact_only_cross_reviews`, the source manifest, and exact cross-review/facts inputs. Prefer manifest-backed reruns; `--force` exists only as an explicit compatibility path for older artifacts.

A completed rerun is also recorded on the run it was made from, as one entry appended to `final_reruns` with the rerun's timestamp, synthesizer, model, published report, manifest, and completion time. Without it a run whose final phase failed and was rescued afterwards read as a dead end: the rerun manifest named its source, and nothing pointed the other way. The source run's own `status` is never rewritten — that run did fail, and the entry says where the report that replaced it went, not that the failure did not happen. Entries accumulate, so re-synthesising the same inputs with two models leaves both. A `--force` rerun records nothing, because it deliberately works without a source manifest.

## Resume an interrupted run

Resume a failed full run by supplying its timestamp without `--rerun-final`:

```bash
review-pr repository#123 --run 20260901-154503-CEST
```

The command verifies the manifest and exact PR head, then resumes from the first incomplete phase. It runs only agents whose canonical report is missing, empty, or unsafe; completed reports are reused unchanged. A reviewer the run went on without under its [quorum](#reviewer-quorum) is not run again, because that would cost another review and change the inputs of the synthesis. A resumed cross-review therefore reruns only its failed reviewer and then continues to final synthesis. A complete run is refused; use `--rerun-final` to create another final report. `--run last` resumes the newest full run of the pull request and logs which one it chose.

The reviewers come from the run's manifest, and each of them must still have an enabled entry under `agents` in the current configuration; otherwise the resume stops with `Reviewer <agent> from the selected run is disabled or missing in the current configuration`. `--run` does not accept `--reviewers`, so a run started with `--reviewers` that named an agent with `enabled: false` can be resumed only after that agent is enabled in the configuration.

## Refused runs

Two checks run before a new full run starts any reviewer. Neither applies to `--run` or `--rerun-final`.

- **Nothing to review.** When `git diff BASE...HEAD` is empty, the run is refused. The message says whether the head is already contained in the base -- typically a pull request stacked on a branch that has merged it through another pull request -- or whether its commits cancel out.
- **Same head, same methodology.** The run is refused when a complete full run of the pull request already reviewed the same head SHA and base SHA, and the newest such run recorded the same methodology hash. The hash covers the review-pr version, the configured `prompts`, and the skill and checklist texts embedded for every reviewer, the synthesizer, and the fallback synthesizer. A changed head, base, or methodology lets the run go ahead and the log says why; so does a matching run that recorded no methodology. Pass `--same-head` to repeat the review on purpose:

```bash
review-pr --same-head repository#123
```

The fix-list and the manifest record what produced them: head and base SHAs and refs, the review-pr version, the methodology hash, the kind of run, and the seconds each phase took.

## Exporting findings

`review-pr findings` prints the actionable part of the newest structured final synthesis of a pull request as JSON on standard output, in the same shape as the fix-list:

```bash
review-pr findings repository#123
review-pr findings --include uncertain repository#123
review-pr findings --run last repository#123
```

`--include` takes `confirmed` (the default), `uncertain`, or `all`; it does not read `reporting.findings_export`. Without `--run`, or with `--run last`, the newest structured final synthesis is used, a `--rerun-final` included, judged by the time its manifest recorded; runs whose final contract is `markdown` have nothing to export and are skipped. The command is refused when no structured final synthesis exists, or when `--run <timestamp>` names a run without one. The command only reads published artifacts: it starts no agent, writes nothing, and is not recorded in the run history. Each entry carries the id, classification, severity, category, anchor, title, claim, failure scenario, recommendation, and verification limitations; findings without a changed-line anchor are listed last. A `review` object names the head, base, version, methodology hash, run kind (`full` or `final-rerun`), and phase durations; a field the run's manifest did not record is `null`. `--run <timestamp>` selects that run, or the newest `--rerun-final` made from it.

## Reviewer statistics

`review-pr stats` says, for every reviewer, what became of the findings it raised: how many the final synthesis confirmed, how many of those nobody else had found, and how many it left uncertain or rejected. It answers "is this reviewer worth its tokens" from the artifacts finished runs already keep, without reading a single Markdown report:

```bash
review-pr stats
review-pr stats --since 2026-11-01 --until 2026-11-30
review-pr stats --repo owner/name --json
```

```text
review-pr stats   2026-11-01..2026-11-17   42 runs

                        |       P1       |       P2       |       P3        |
Reviewer Eff   Runs   T |  T So Sh Un Rj |  T So Sh Un Rj |   T So Sh Un Rj | Prec Tok/run
model-a  high    42 190 | 14  3  8  1  2 | 61 12 33  5 11 | 115 26 57 11 21 |  73%    6.7M
model-b  xhigh   42 164 | 11  2  7  0  2 | 55 10 31  4 10 |  98 21 52  9 16 |  75%    3.4M
model-c  high     5  31 |  4  0  1  0  3 | 11  2  4  1  4 |  16  6  3  3  4 |  52%    2.1M

T total   So confirmed, only this reviewer   Sh confirmed, shared
Un uncertain   Rj rejected   Prec (So+Sh)/T   Tok/run avg tokens per run
3 runs skipped (unfinished, unreadable, or without structured final findings)
```

A reviewer is a model with a reasoning effort, read from the usage file of its primary review, not an agent name: an agent that was switched to another model becomes another row, and two agents that ran the same model with the same effort share one. The table shows the model without a provider prefix, except where two models differ only in it. When a run recorded no model for a reviewer, the agent name stands in for it. Each reviewer is measured only on the runs it took part in, which is what `Runs` counts.

What is counted is a final finding for a reviewer whose primary review contributed to it, so two primary records the final synthesis merged into one finding count once:

| Column | Meaning | Severity group |
|---|---|---|
| `So` | confirmed, and no other reviewer raised it | the final severity |
| `Sh` | confirmed, and another reviewer raised it too | the final severity |
| `Un` | left uncertain | the severity the reviewer claimed |
| `Rj` | rejected | the severity the reviewer claimed |

A confirmed finding sits in the group of its final severity, so `P1 So 1` means the reviewer alone found a real P1, not that it called something P1. An uncertain or rejected finding has no final severity and sits in the group the reviewer claimed, so `P1 Rj 3` reads as three false P1 alarms. The first `T` is everything the reviewer raised, `Prec` is the confirmed share of it, and `Tok/run` is the tokens its primary review and its cross-review reported, averaged over its runs; tokens of failed attempts are not included. The P0 group appears only when someone has a P0 figure.

A run counts when it has a complete structured final synthesis whose findings name the primary records behind them, which needs `reporting.finding_contract.final` set to `ndjson-v1`; after a `--rerun-final` the latest complete synthesis is the one read. Any other run is skipped, and the last line says how many were: one that failed or is still running, one whose final synthesis is Markdown or older than those references, and one whose manifest or findings do not parse. Three rare cases are part of a reviewer's total without belonging to a severity group, and the table names each in a line of its own when it occurs: an uncertain or rejected finding whose reviewer claimed no severity, a finding that fits no group (a confirmed one without a severity, or an uncertain or rejected one whose reference names no primary record; a confirmed finding with such a reference keeps the group of its final severity), and a primary record no final finding refers to.

`--since` and `--until` take a date as `YYYY-MM-DD`, are inclusive, and compare with the date in the run's own timestamp. `--repo` takes a GitHub repository as `owner/name` and keeps the runs stored in that repository's folder whose manifest does not name another one. `--json` prints the same figures as one object: `schema_version`, the `filters` in force, `runs` (`counted`, `skipped`), the `period` of the counted runs, and `reviewers`, each with `model`, `effort`, `agents`, `runs`, `by_severity` (`P0` to `P3` with `total`, `sole`, `shared`, `uncertain`, `rejected`, and `none` with `uncertain` and `rejected`), `total`, `unresolved`, `unaccounted`, `precision` (a whole percentage, `null` when nothing was raised), and `tokens` (`total`, `per_run`, `runs_without_usage`).

The command only reads: it starts no agent, needs neither `gh` nor a checkout, writes nothing, is not recorded in the run history, and can run while a review is running. It reads each run with one `jq` process, several runs at a time (one per processor, eight at most), so a history of several hundred runs takes a second or two, and a period given with `--since` proportionally less. `prune` does not remove anything it reads. `stats` takes no pull-request target and cannot be combined with another subcommand or with `--show-config`, `--run`, `--rerun-final`, `--force`, `--same-head` or `--reviewers`; `--since`, `--until` and `--repo` are accepted only with `stats`, and `--json` only with `stats` and `quota`.

## Offline benchmark

Comparing a new reviewer -- another model, a quantization, a LoRA -- used to take a full run: GitHub reads, the partner reviewers and a final synthesis, all paid for, and noisy, because the partners reviewed differently every time. `bench` measures only the candidate, against frozen inputs, with no GitHub call (but the quota reading described under [Copilot quota](#copilot-quota) when the candidate is a Copilot model and `quota.copilot` is set):

```bash
review-pr bench-fixture ~/review-pr-bench/repository-123 \
    --from ~/review-pr/owner-repository/123-<branch>/work/20261030-164847-CET \
    --from ~/review-pr-experiments/owner-repository/123-<branch>/work/20261102-224856-CET=pi-candidate
review-pr bench ~/review-pr-bench/repository-123 --agent pi-local --dry-run
review-pr bench ~/review-pr-bench/repository-123 --agent pi-local --golden claude,codex,pi --repeat 3
```

**A fixture** is one pull-request state, built by `bench-fixture` from finished runs. The first `--from` run gives the state: the head and base commits and the PR metadata from its manifest, its GitHub snapshot, repository facts and changed-line map, and the confirmed findings of its final synthesis as the first draft of the gold list. Every `--from` run is a source of its own (`s1`, `s2`, ...) and adds the primary and cross-review artifacts of its reviewers as the golden reviews: by default every reviewer whose primary report and canonical findings are on disk, judged as the pipeline judges them, and with `<run directory>=<agent>,<agent>` only the named ones. A later run must have reviewed the same pull request, the same head and the same merge base, so the same diff even when its base commit differs, and a golden reviewer may come from one run only. The runs need structured primary and cross-review findings (`reporting.finding_contract` `ndjson-v1`) and must have finished, completely or not; a run still in progress is refused.

A later `--from` may also be a repetition directory of an earlier bench, `<output>/<agent>/rep-<n>`: its candidate becomes a golden reviewer, so the next candidates are measured against it as well -- a strong model as a reference, say. Its bench must not have been a dry run, its primary review must have completed, and its head and merge base must match; a repetition cannot be the first source, which has to give the pull-request state. Its source is of `kind` `bench`, its manifest is the bench's `bench.json` (with its `bench-result.json` beside it), its handle map is the bench's `handles.json` with the sources renumbered as this fixture numbers them (`?` for a record it does not hold), and its cross-review, when there is one, names under `reviewed` the golden reviewers that bench gave it. A run directory is searched for its one manifest of `run_type` `full`, so a final rerun beside it does not count. The fixture is built aside and moved into place whole, an existing one is never overwritten, and one inside `reviews_directory` is refused, because `prune` compresses what lies there.

```text
<fixture>/
├── fixture.json            # PR state, languages, golden reviewers, sources
├── gold.json               # the findings the PR really has (draft until curated)
├── github-context.md
├── repo-facts.json
├── repo-facts.md
├── changed-lines.json
├── golden/primary/<agent>.md, <agent>-findings.json, <agent>-usage.json
├── golden/cross/<agent>.md, <agent>-findings.json, <agent>-usage.json
├── sources/<source>-<run>-manifest.json
├── sources/<source>-<run>-handles.json   # "<agent> r07" -> that run's own record
└── runs/<timestamp>/       # bench output, by default
```

`gold.json` lists one finding per entry with an `id` (`G01`, ...), `severity`, `title`, `claim`, `category`, `anchor`, the `origin` final finding, and `found_by`: the primary records of the first source it came from, each with its `source`, `agent`, the reviewer's own `source_id`, and `in_fixture`, false when that reviewer is golden from another source and so the fixture holds another record of its. A `found_by` entry may also be `{"key": "<ledger key>"}`, which is how a bench candidate's record is named. It starts with `"curated": false`; edit it to the findings the pull request really has and set `curated` to `true`. `bench-score` and `bench-judge` refuse a list with a repeated or missing `id`, a `severity` other than `P0` to `P3`, or a `found_by` that is not a list of such entries; an entry that names a primary record there is not counts for no reviewer and is named in a warning. Every golden reviewer in `fixture.json` names its `source` and `run`. A golden cross-review judged the primaries of its own run, which its entry names under `reviewed`, by that run's handles, which its `handles` file maps back to the records; it is kept to compare with, never given to a candidate.

**A bench** runs, for each `--agent` and each repetition, the candidate's own primary review and its cross-review of the golden primaries, with no partner and no final synthesis. The prompts are the ones a run would build, from the fixture instead of GitHub: the PR metadata, the GitHub snapshot, the repository facts and the changed-line map, in the fixture's review languages. The cross-review gets the golden primaries in fixture order, so their handles (`r01`, `r02`, ...) are the same for every candidate and every repetition with the same `--golden` selection; it never sees the candidate's own primary, so a failed primary does not stop it. `--golden <agent>,<agent>` narrows the golden primaries, which keeps the cross-review prompt within a local model's context. `--phase primary` or `--phase cross` runs one phase only, `--repeat <n>` (1 to 99) runs the same thing again to measure the spread, and `--output <directory>` replaces the default `<fixture>/runs/<timestamp>`. An existing output directory is never overwritten.

The candidate must be an agent configured under `agents`, enabled or not, and must not be one of the fixture's golden reviewers: configure the model under another agent key. The agents review the repository's dedicated checkout, as in a run, so dependencies and local instructions around the diff are the ones a real review sees: `bench` takes the same lock, refuses tracked changes, and switches the checkout to the fixture head without fetching, all before it creates its output directory, so a refusal leaves nothing behind. When the head or the base is not in the checkout, it says which `git fetch` to run. The repository is the one the fixture names, or the one configured for its GitHub repository; a configuration with a single `review_repository` takes the GitHub repository from the fixture. Quota checks, retries, recovery of an invalid stream, timeouts and the status display work as in a run.

`--dry-run` writes the prompts and the result files without starting an agent or touching the checkout; use it to see what a candidate will be given and how large it is.

```text
<output>/
├── bench.json              # the summary: fixture, PR, merge base, golden set and the runs it came from, phase, every repetition
├── handles.json            # "<agent> r01" -> {agent, source_id, source} of the golden primary record
└── <agent>/rep-<n>/
    ├── bench-result.json   # per phase: status, seconds, coverage, diagnostics, findings by severity or classification, model, tokens
    ├── bench-primary-<agent>-prompt.txt
    ├── bench-<agent>.md, bench-<agent>-raw.ndjson, bench-<agent>-findings.json, bench-<agent>-usage.json
    ├── bench-cross-<agent>-prompt.txt
    ├── bench-cross-<agent>.md, -raw.ndjson, -findings.json, -usage.json
    └── diagnostics of failed attempts, named as in a run
```

A phase's `status` is `complete`, `failed`, or `partial` for a cross-review that left some golden records unanswered (a salvaged stream can); `coverage` gives the records answered and expected, `diagnostics` names the files of failed attempts and repairs the phase left, and `salvage` says what a salvaged stream lost: unreadable lines, dropped findings and unanswered records. A usage summary that is missing or does not parse leaves the model and tokens `null`. To score a repetition, match its primary findings against `gold.json`, and resolve its cross-review's `source_refs` through `handles.json`, by `"<agent> <source_id>"`, to the golden primary records; a `found_by` entry in `gold.json` with the same `source`, `agent` and `source_id` says which gold finding one is. `bench` exits with status 1 when a repetition failed or was partial, after writing everything else. Neither subcommand is a run: they are not recorded in the run history, take no pull-request target, and cannot be combined with another subcommand or with `--show-config`, `--run`, `--rerun-final`, `--force`, `--same-head` or `--reviewers`. `--from` is accepted only with `bench-fixture`; `--golden`, `--repeat` and `--dry-run` only with `bench`; `--agent`, `--phase` and `--output` with `bench` and `contract-test`.

### Scoring a bench: ledger, judge and score

How many gold findings a candidate finds is half of how it reviews. The other half is how it judges the findings of others: whether it confirms the real ones, rejects the false ones, and moves their severity up or down -- and whether, beside stronger reviewers, it still adds something they miss. `bench-score` compares every reviewer of a fixture on all of these at once:

```bash
review-pr bench-judge ~/review-pr-bench/repository-123 --agent claude-fable   # place the unplaced records
review-pr bench-score ~/review-pr-bench/repository-123                         # compare
review-pr bench-score ~/review-pr-bench/repository-123 --json
```

**The ledger** (`ledger.json` in the fixture) says what every primary record is -- a golden reviewer's, keyed `<source> <agent> <source_id>`, or a candidate's, keyed `<run>/<agent>/rep-<n> <source_id>` (a repetition that became a golden source goes by its golden key): `gold` with the gold ids it covers, `true` (a real defect the gold list does not hold yet, with its `severity`), `false`, or `uncertain`. Each entry says `by` whom (`gold`, `final`, `judge:<agent>`, or a person) and whether it was `reviewed`. Most of it needs no judge: a record a gold finding names in `found_by` is that gold finding, and a record of the first source that its final synthesis rejected or left uncertain is `false` or `uncertain` (`bench-fixture` keeps that synthesis as `sources/s1-<run>-final-findings.json`). The gold list wins over the ledger, and the ledger over the final synthesis; entries by `gold` are worked out from `found_by` every time, so correcting it takes effect even after `bench-judge` wrote the earlier ones down; `bench-score` merges the seeds in memory and writes nothing. An entry whose gold ids are all gone from the gold list is dropped, so its record is judged again. A ledger that does not parse, or has an entry with another verdict, is refused by both subcommands and left as it is.

**bench-judge** has one strong agent place every record without an entry: the golden reviewers' and those of every bench repetition kept in `<fixture>/runs/`. It reads the code at the fixture head in the dedicated checkout, under the run lock, and returns one line per record: the gold ids it matches, or whether it is real, false or uncertain, with a short note. Its entries go into the ledger marked `reviewed: false`, for a person to read and correct -- set `reviewed` to `true`, or change the verdict -- and its prompt, answer and usage stay in `<fixture>/judge/<timestamp>-XXXX/`. A line that does not place a listed record is left out, and that record waits for the next run. One judge works on a fixture at a time. Entries written to the ledger while the judge works are kept; a match with a gold finding whose text changed before the ledger is written is left out, to be judged again, and all its placements stay in `entries.json` beside the answer. With nothing to place, an existing ledger is not written. The judge is held to the `quota` minimums like a reviewer: short of one, it is not started. `--dry-run` writes the prompt only. A real defect the judge found outside the gold list is a candidate for the gold list itself: add it there with the ledger key of each record that reports it, as `"found_by": [{"key": "<ledger key>"}]`, and it becomes a gold finding for every reviewer.

**bench-score** prints three tables for the golden reviewers and for every bench repetition in `<fixture>/runs/` (a bench written elsewhere with `--output` is not read). A bench of another change or of other golden reviews, and one whose summary cannot be read, are left out with a warning; an older summary is checked by what it records. Two copies of one run are refused. Findings that lack what the score reads, or whose handle map does, are marked `unreadable`. A phase that failed keeps its row, marked `failed`, a promoted reviewer's cross-review included, so a model that fails some repetitions does not look better than it is:

- *Primary review:* recall per severity (a P0 column appears when the gold list has a P0) and of the whole gold list; severity against the gold one (`=` exact, `^` over, `v` under); records outside the gold list (`T` real, `F` false, `U` uncertain, `?` not yet placed); and the gold findings no other golden reviewer found (sole) or only one did (rare) -- what this reviewer adds to the others.
- *Cross-review:* of the golden records it judged, how many real (gold) ones it confirmed, left uncertain or rejected, and with what severity; how many false ones it rejected, left uncertain or confirmed; and how it judged real records outside the gold list and uncertain ones. `?` counts records not yet placed; `Out` counts records a golden cross-review judged that the fixture does not hold, and `Answered` the records answered out of those given. A record split into claims judged differently counts once, by its strongest part: confirmed, then uncertain, then rejected.
- *Cost:* minutes and tokens of each bench repetition, those of its failed attempts included and named.

`--json` prints the same figures with every list behind them (the gold ids missed, sole and rare, the per-severity counts).

## Add an agent without writing code

For the common CLI contract, no adapter script is needed. Configure `agents.<name>.command` as a JSON array: the first element is the executable and the rest are literal arguments. The orchestrator invokes it directly (never through a shell), supplies the full prompt on standard input, captures Markdown from standard output, and captures diagnostics from standard error.

```json
{
  "reviewers": ["claude", "codex", "cursor"],
  "synthesizer": "codex",
  "agents": {
    "claude": {},
    "codex": {},
    "cursor": {
      "label": "Cursor",
      "model": "",
      "command": ["cursor-agent", "--print"],
      "instructions": "Use the PHP review skill configured for this CLI."
    }
  }
}
```

This is the recommended path for a new CLI that can accept a prompt via stdin and write its final Markdown answer to stdout. Each invocation that works on the checkout runs in a disposable detached worktree at the exact checked-out PR head; the worktree is removed when it settles, so accidental source edits cannot change the dedicated review checkout. The final phases of an artifact-only `--rerun-final` run in the report directory instead, and a contract test in its output directory, without a worktree. In a review the command receives the same environment variables as a runner (see [Custom agent adapters](#custom-agent-adapters)), with `REVIEW_PR_REPO` naming the worktree; in a contract test it receives only the agent, phase, contract, model, effort, attempt and usage-file variables, `REVIEW_PR_REPO`, `REVIEW_PR_NUMBER=0` and `REVIEW_PR_CONTRACT_TEST`, and no other pull-request fields. Configure the agent's own read-only/non-interactive mode as well when it offers one.

Arguments are never interpreted by a shell. Exact placeholder arguments can be used when a CLI needs a prompt-file path or PR context rather than stdin:

```json
"command": ["other-agent", "--prompt-file", "{{prompt_file}}", "--model", "{{model}}"]
```

Supported placeholders are `{{prompt_file}}`, `{{repository}}`, `{{model}}`, `{{effort}}`, `{{phase}}`, `{{pr_number}}`, `{{base_ref}}`, `{{head_ref}}`, `{{base_sha}}`, and `{{head_sha}}`. Placeholders must occupy a complete array item. If the CLI requires a model flag, configure a non-empty `agents.<name>.model`; the command array deliberately does not invent or remove CLI-specific flags. A generic command does not have structured token telemetry, so its dashboard `Tokens` value is `-` unless the command itself writes the usage files described under [Custom agent adapters](#custom-agent-adapters).

## Custom agent adapters

Use an executable `runner` only when the CLI cannot use the standard input/Markdown-output contract — for example, it needs a JSON event protocol, requires parsing structured output, or needs additional isolation:

```json
{
  "reviewers": ["claude", "codex", "gemini"],
  "synthesizer": "codex",
  "agents": {
    "claude": {},
    "codex": {},
    "gemini": {
      "label": "Gemini",
      "model": "<model-id>",
      "runner": "/absolute/path/to/review-pr-gemini-adapter",
      "instructions": "Use the PHP review skill configured for this CLI."
    }
  }
}
```

`runner` and `command` are mutually exclusive. A runner:

- runs in the review checkout; the final phases of an artifact-only `--rerun-final` run it in the report directory, and a contract test in its output directory (`REVIEW_PR_REPO` names the directory in each case);
- reads the complete orchestration prompt from stdin;
- writes only the phase payload to stdout: Markdown by default, or NDJSON when `REVIEW_PR_OUTPUT_CONTRACT` is `ndjson-v1`;
- writes diagnostics to stderr, which become the attempt's error log on failure; a line starting with `review-pr-failure: ` names the cause, and the console line of the failed attempt shows the last such line after the exit status, with control and invisible formatting characters blanked and cut to 200 characters; it is not part of the failure reason recorded in the manifest and the report;
- exits non-zero on failure; an exit status of 0 with empty stdout fails the attempt as well, and an attempt the orchestrator stopped at `timeout_seconds` fails with status 124;
- must not switch branches or modify repository files. Unlike a `command`, a runner gets no disposable worktree from the orchestrator; the bundled `review-pr-agy` makes its own disposable copy of the checkout.

The orchestrator exports these variables to it:

```text
REVIEW_PR_AGENT            agent key
REVIEW_PR_PHASE            phase name, listed below
REVIEW_PR_OUTPUT_CONTRACT  markdown or ndjson-v1
REVIEW_PR_MODEL            resolved model, empty for the CLI default
REVIEW_PR_EFFORT           resolved effort, empty for none
REVIEW_PR_ATTEMPT          attempt number, from 1
REVIEW_PR_MAX_ATTEMPTS     execution.retry.max_attempts (1 in a contract test)
REVIEW_PR_REPO             working directory, as above
REVIEW_PR_NUMBER           PR number (0 in a contract test)
REVIEW_PR_BASE_SHA
REVIEW_PR_HEAD_SHA
REVIEW_PR_BASE_REF
REVIEW_PR_HEAD_REF
REVIEW_PR_TITLE
REVIEW_PR_TASK
REVIEW_PR_AUTHOR
REVIEW_PR_CHANGED_FILES
REVIEW_PR_ADDITIONS
REVIEW_PR_DELETIONS
REVIEW_PR_ARTIFACT_ONLY    true when there is no checkout to read: artifact-only rerun, contract test
REVIEW_PR_CONTRACT_TEST    true in a contract test
REVIEW_PR_USAGE_FILE       file for the total token count
REVIEW_PR_USAGE_JSON       file for the normalized usage summary
```

In a contract test a runner's PR fields describe a fixture; a `command` agent gets none of them but `REVIEW_PR_NUMBER=0`. A `command` agent receives `REVIEW_PR_ARTIFACT_ONLY` only when it is `true`, and `REVIEW_PR_CONTRACT_TEST` only in a contract test.

Token usage is the adapter's to report. Before it starts, `REVIEW_PR_USAGE_JSON` holds a summary with `available: false`. An adapter that knows its usage overwrites that file with the normalized summary described under [Terminal status interface](#terminal-status-interface) and writes the total as one integer on the first line of `REVIEW_PR_USAGE_FILE`, which the dashboard shows as `Tokens`. A `stop_reason` of `length` in the summary marks the attempt as stopped by the output token limit. The bundled `review-pr-agy` does both. An adapter that writes neither keeps `-`; this is intentional rather than an estimate.

`REVIEW_PR_OUTPUT_CONTRACT` is `ndjson-v1` for an opted-in primary, cross-review, or final-synthesis phase and its recovery passes and for `bench judge`, and `markdown` for legacy phases and comparison synthesis. A runner should still treat the prompt as authoritative for the complete phase-specific schema and rules. `REVIEW_PR_PHASE` is one of:

| Phase | When |
| --- | --- |
| `primary review`, `cross-review`, `final synthesis` | the three stages; the final anchor repair of a `markdown` final also runs as `final synthesis` |
| `comparison synthesis` | the standalone comparison and its format repair |
| `primary findings amendment`, `cross-review findings amendment`, `final findings amendment` | the field amendment |
| `primary findings repair`, `cross-review findings repair`, `final findings repair` | the schema repair |
| `cross-review findings continuation`, `final findings continuation` | the continuation |
| `bench judge` | `bench-judge` placing records in the ledger |

The recovery passes follow the order in [Recovering an invalid structured stream](#recovering-an-invalid-structured-stream). What an adapter needs to know about each:

- A **field amendment** asks for named fields of named findings. The reply is one JSON object per listed finding, and the orchestrator copies only the requested fields into the draft.
- A **schema repair** is formatting and schema work only: it must not inspect source or change, add, remove, split, merge, translate, or reorder findings. The orchestrator compares all substantive fields against a parsed baseline and rejects the repair on any difference. Cross-review and final repair also freeze classification, severity, source provenance, and contributing agents, and final repair freezes `include_in_rejected_summary`. Primary provenance is still derived by the orchestrator and must not be emitted by the model.
- A **continuation** is not a repair. The agent keeps its tools and receives the original prompt again, followed by a continuation block that names the records it already produced and a `PENDING SOURCE REFS` block that replaces `REQUIRED SOURCE REFS` for that pass. The model answers only the listed refs and ends with one `complete` record counting the kept and the new findings together; a final continuation also emits the complete set of resolution records when the prompt requires them. The orchestrator appends the reply to the kept records, validates the merged stream as an ordinary stage, and compares the leading findings against the kept ones field by field. Rewriting, reordering, or dropping a kept finding rejects the continuation.

Each pass repeats the complete schema, input-coverage, and changed-line validation. A failed or content-changing final pass publishes no canonical final NDJSON, sidecar, or Markdown report.

Every canonical record supplied to a reviewer carries `record_ref`, the exact
`{"agent":…,"source_id":…}` object to copy when citing it: the primary records handed to a
cross-reviewer, and the cross-review records handed to the finalizer. Without it a reviewer has to
pair an id from the record with an agent key from the block header, and a mis-paired citation fails
validation as a missing plus unknown source ref. The finalizer's copy also keeps `primary_provenance`,
the upstream primary refs, which is never the pair to cite.

Every reviewer runs primary review and then cross-review, each up to `execution.retry.max_attempts` times; a reviewer that still fails is left out under the [quorum](#reviewer-quorum). A cross-reviewer receives every other surviving primary report but never its own. The configured synthesizer then receives the surviving cross-reviews: under the `markdown` final contract it also receives the primary reports, while under `ndjson-v1` it receives only the canonical cross-review findings, which carry their primary provenance. This is the core `N -> N -> 1` pipeline. When final comparison mode is `standalone`, one additional, bounded synthesis pass produces the optional companion comparison report without changing the core final verdict.

## Maintenance and storage

### Scratch directory

A run keeps its intermediate files -- prompts, agent streams and logs while they are written, the steps between a stream and its records, the dashboard state -- in a private scratch directory, and moves only finished artifacts into the work directory. Endpoint scanners that check every file write often leave `/dev/shm` alone, so this spares them thousands of checks.

- By default the directory is `/dev/shm/review-pr-<uid>/run-<pid>-<n>` (mode 700), used when `/dev/shm` is writable and has at least 256 MiB free. Otherwise, on macOS for one, the work directory is used as before, without a message.
- `REVIEW_PR_SCRATCH_DIR=<path>` names another root; a relative path is taken from the directory `review-pr` was started in. A root that cannot be created, is not a directory owned by the user, or cannot be made private is reported in the log, and the work directory is used.
- `REVIEW_PR_SCRATCH_DIR=work` keeps every intermediate file in the run's work directory.

The directory is removed when the run ends. One left by a killed run is removed by the next run that uses the same root, once its process is gone. A file published from the scratch directory to another file system is copied next to its target under a hidden name and renamed into place, so an artifact is never seen half-written.

### Pruning the reviews directory

Most of a reviews directory is what agents streamed and logged, kept only to look into a run that went wrong. `prune` compresses those files for pull requests that are finished and removes temporary files killed runs left behind:

```bash
review-pr prune           # says what it would do, changes nothing
review-pr prune --apply   # does it
```

- **Compressed with gzip:** agent event streams (`*-events.jsonl`), logs (`*.log`), and the files of failed attempts and recovery steps (amendments, schema repairs, continuations, the fallback synthesizer and salvage) in the work directories of pull requests GitHub reports as merged or closed.
- **Removed:** hidden temporary files (`.*.tmp.*`, staged `.*.publish.*` and `.*.update.*` files, measurement scratch files) left in any review, open or not.
- **Never touched:** reports, fix-lists, manifests, findings, usage files, prompts, and every file a manifest names; the streams and logs of an open pull request, or of one whose state or repository is not certain; any file changed in the last day; and agent worktrees a killed run left, which are counted and can be removed with `git worktree remove --force <path>` in the review checkout.

Only reviews under `<reviews_directory>/<owner>-<repository>/` are considered, and a review counts only when the folder it sits in matches exactly one repository known from its manifests, the run history, or the configuration. PR states are read from GitHub in batches, so `prune` needs `gh`. Without `--apply` it prints, per pull request, its state and how many files it would compress and remove, then the total size of each. `--apply` refuses to start while the run history shows a review still running, and checks again just before it changes anything. A file gzip could not compress is left as it was and counted; run `prune` again to retry. A resume, `--rerun-final`, `findings`, and `--same-head` keep working on a pruned review. Read a compressed log with `gzip -dc`.

`prune` takes no pull-request target and cannot be combined with another subcommand or with `--show-config`, `--run`, `--rerun-final`, `--force`, `--same-head` or `--reviewers`; `--apply` is accepted only with `prune`.

## Parallel pull requests and Git worktrees

`execution.max_concurrency` controls reviewers within one PR only. The current command intentionally takes a repository-wide lock and detaches the dedicated checkout at the exact PR head, so two separate `review-pr <PR>` processes cannot use the same review repository concurrently. It does not currently create Git worktrees automatically. This prevents one PR from changing the checked-out source while another PR’s agents inspect it.

Running distinct PR reviews in parallel requires separate dedicated clones today. Automatic disposable worktrees are a separate future feature: it needs per-run worktree creation, cleanup/recovery rules, and an output/report identity independent of the shared checkout.
