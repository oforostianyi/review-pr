#!/usr/bin/env bash
# The offline benchmark: a fixture built from a finished run, and a candidate
# reviewer measured against it without GitHub, partners or a final synthesis.

set -euo pipefail

test_dir=$(cd -P -- "${BASH_SOURCE[0]%/*}" && pwd -P)
repo_root=$(cd -P -- "$test_dir/../.." && pwd -P)
source "$test_dir/lib/assert.sh"

suite_root=$(portable_mktemp_dir review-pr-bench)
cleanup_suite() {
    if [[ "${REVIEW_PR_TEST_PRESERVE_TMP:-false}" == true ]]; then
        printf 'Preserved bench fixture: %s\n' "$suite_root" >&2
        return
    fi
    rm -rf -- "$suite_root" 2>/dev/null || { sleep 1; rm -rf -- "$suite_root"; }
}
trap cleanup_suite EXIT

origin="$suite_root/origin.git"
seed="$suite_root/seed"
checkout="$suite_root/review"
reviews="$suite_root/reviews"
fake_bin="$suite_root/bin"
offline_bin="$suite_root/offline-bin"
config="$suite_root/config.json"
gh_log="$suite_root/gh.log"
capture="$suite_root/captured-prompts"

git init --bare --quiet "$origin"
git init --quiet "$seed"
git -C "$seed" switch --quiet -c main
git -C "$seed" config user.name 'Review PR Tests'
git -C "$seed" config user.email 'review-pr-tests@example.test'
cp -- "$test_dir/fixtures/repository-base.txt" "$seed/fixture odd [name].txt"
git -C "$seed" add -- 'fixture odd [name].txt'
git -C "$seed" commit --quiet -m 'base fixture'
git -C "$seed" remote add origin "$origin"
git -C "$seed" push --quiet origin main
git -C "$seed" switch --quiet -c fixture/test
cp -- "$test_dir/fixtures/repository-head.txt" "$seed/fixture odd [name].txt"
git -C "$seed" add -- 'fixture odd [name].txt'
git -C "$seed" commit --quiet -m 'head fixture'
git -C "$seed" push --quiet origin HEAD:refs/pull/123/head
git -C "$seed" push --quiet origin HEAD:refs/pull/122/head
git --git-dir="$origin" symbolic-ref HEAD refs/heads/main
git clone --quiet --branch main "$origin" "$checkout"

mkdir -p -- "$reviews" "$fake_bin" "$offline_bin" "$capture"
ln -s "$test_dir/fake-gh.sh" "$fake_bin/gh"
# The bench must never reach GitHub: this gh records the call and fails.
cat >"$offline_bin/gh" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$suite_root/offline-gh.log"
exit 97
EOF
chmod +x "$offline_bin/gh"

jq -n --arg checkout "$checkout" --arg reviews "$reviews" --arg runner "$test_dir/mock-agent-runner.sh" '{
    agents: {
        alpha: {label: "Alpha", enabled: true, model: "mock-alpha", effort: "low", runner: $runner},
        beta: {label: "Beta", enabled: true, model: "mock-beta", effort: "medium", runner: $runner},
        gamma: {label: "Gamma", enabled: false, model: "mock-gamma", effort: "high", runner: $runner}
    },
    reviewers: ["alpha", "beta"],
    synthesizer: "alpha",
    default_repository: "fixture",
    repositories: {fixture: {github: "example/repository", checkout: $checkout}},
    reviews_directory: $reviews,
    language: "EN",
    finalization: {model: "mock-final", effort: "low"},
    reporting: {finding_contract: {primary: "ndjson-v1", cross_review: "ndjson-v1", final: "ndjson-v1"},
                comparison_sections: {cross_review: "none", final: "none"}},
    status: {mode: "log", color: "never", refresh_interval_seconds: 1, log_interval_seconds: 30, show_pid: false},
    execution: {max_concurrency: 2, retry: {max_attempts: 1, delay_seconds: 0}}
}' >"$config"

export REVIEW_PR_FAKE_REFERENCE_SHA REVIEW_PR_FAKE_PULL_HEAD_SHA
REVIEW_PR_FAKE_REFERENCE_SHA=$(git -C "$checkout" rev-parse main)
REVIEW_PR_FAKE_PULL_HEAD_SHA=$(git --git-dir="$origin" rev-parse refs/pull/122/head)
export REVIEW_PR_FAKE_BASE_REF=main REVIEW_PR_FAKE_DEFAULT_BRANCH=main
export REVIEW_PR_FAKE_PR_BODY='Fixture bench pull request.'
export REVIEW_PR_MOCK_BEHAVIOR=valid-ndjson
export REVIEW_PR_SCRATCH_DIR=work

# A finished run to build the fixture from.
PATH="$fake_bin:$PATH" REVIEW_PR_FAKE_GH_LOG="$gh_log" \
    "$repo_root/bin/review-pr" --config "$config" 123 >"$suite_root/run.out" 2>"$suite_root/run.err"
manifest=$(find "$reviews" -type f -name '*-manifest.json' | sort | tail -n 1)
assert_eq complete "$(jq -r '.status.pipeline' "$manifest")" 'the source run completes'
run_dir=${manifest%/*}
head_sha=$(jq -r '.head_sha' "$manifest")

# --- bench-fixture -----------------------------------------------------------
fixture="$suite_root/fixtures/fixture-123"
"$repo_root/bin/review-pr" --config "$config" bench-fixture "$fixture" --from "$run_dir" \
    >"$suite_root/fixture.out" 2>"$suite_root/fixture.err"
assert_file_exists "$fixture/fixture.json" 'bench-fixture writes the fixture manifest'
assert_eq 'review-pr-bench-fixture' "$(jq -r '.kind' "$fixture/fixture.json")" 'the manifest says what it is'
assert_eq "$head_sha" "$(jq -r '.head_sha' "$fixture/fixture.json")" 'it records the head the run reviewed'
assert_eq 'alpha,beta' "$(jq -r '[.golden[].agent] | join(",")' "$fixture/fixture.json")" \
    'every reviewer of the run becomes a golden reviewer, in reviewer order'
assert_eq 'mock-alpha' "$(jq -r '.golden[0].model' "$fixture/fixture.json")" 'with the model its usage reported'
for file in github-context.md repo-facts.json repo-facts.md changed-lines.json gold.json \
    golden/primary/alpha.md golden/primary/alpha-findings.json golden/cross/beta-findings.json; do
    assert_file_exists "$fixture/$file" "the fixture keeps ${file}"
done
assert_eq 600 "$(stat -c '%a' "$fixture/github-context.md" 2>/dev/null || stat -f '%Lp' "$fixture/github-context.md")" \
    'fixture files are private, as run artifacts are'
assert_eq 'false' "$(jq -r '.curated' "$fixture/gold.json")" 'the gold list starts as an uncurated draft'
assert_true 'seeded from the confirmed findings of the final synthesis' \
    test "$(jq -r '.findings | length' "$fixture/gold.json")" -ge 1
assert_eq 'alpha:alpha:F-001' "$(jq -r '.findings[0].found_by | map(.agent + ":" + .source_id) | sort | first' "$fixture/gold.json")" \
    'each gold finding names the golden primary records it came from by their own ids, not by run handles'
assert_eq '' "$(find "$suite_root/fixtures" -maxdepth 1 -name '.*partial*')" 'no staging directory is left behind'

set +e
"$repo_root/bin/review-pr" --config "$config" bench-fixture "$fixture" --from "$run_dir" >/dev/null 2>"$suite_root/err"
status=$?
set -e
assert_eq 1 "$status" 'an existing fixture is never overwritten'
set +e
"$repo_root/bin/review-pr" --config "$config" bench-fixture "$reviews/fixture" --from "$run_dir" >/dev/null 2>"$suite_root/err"
status=$?
set -e
assert_eq 1 "$status" 'a fixture inside the reviews directory is refused'
assert_file_contains "$suite_root/err" 'prune' 'because prune compresses what lies there'
set +e
"$repo_root/bin/review-pr" --config "$config" bench-fixture "$suite_root/fixtures/twice" --from "$run_dir" --from "$run_dir" \
    >/dev/null 2>"$suite_root/err"
status=$?
set -e
assert_eq 1 "$status" 'a golden reviewer taken from two runs is refused'
assert_file_contains "$suite_root/err" '=<agent>' 'and the refusal says how to pick one'
assert_eq '' "$(find "$suite_root/fixtures" -maxdepth 1 \( -name '.*partial*' -o -name twice \))" \
    'a failed build leaves neither the fixture nor its staging directory'
other_run="$suite_root/other-run"
cp -R -p -- "$run_dir" "$other_run"
other_manifest=$(find "$other_run" -name '*-manifest.json')
jq '.head_sha = "1111111111111111111111111111111111111111"' "$other_manifest" >"$other_manifest.tmp" && mv -- "$other_manifest.tmp" "$other_manifest"
set +e
"$repo_root/bin/review-pr" --config "$config" bench-fixture "$suite_root/fixtures/mixed" --from "$run_dir=alpha" --from "$other_run=beta" \
    >/dev/null 2>"$suite_root/err"
status=$?
set -e
assert_eq 1 "$status" 'a second run of another head is refused'
"$repo_root/bin/review-pr" --config "$config" bench-fixture "$suite_root/fixtures/alpha-only" --from "$run_dir=alpha" >/dev/null 2>&1
assert_eq alpha "$(jq -r '[.golden[].agent] | join(",")' "$suite_root/fixtures/alpha-only/fixture.json")" \
    '<run>=<agent> takes only the named reviewers'

# A second run of the same head and merge base, made to differ from the first:
# its own timestamp collides with the first's, its alpha was preserved by a resume
# (status unknown), and its manifest file name carries "-final-rerun-" as a branch
# could. The first run's final synthesis credits beta too, but beta is golden from
# this second run, whose records are not the first run's.
second_run="$suite_root/second-run"
cp -R -p -- "$run_dir" "$second_run"
second_manifest=$(find "$second_run" -name '*-manifest.json')
jq '.base_sha = "3333333333333333333333333333333333333333" | .agent_status.primary.alpha = "unknown"' \
    "$second_manifest" >"$second_manifest.tmp"
rm -f -- "$second_manifest"
mv -- "$second_manifest.tmp" "${second_run}/123-feature-final-rerun-lock-$(jq -r '.timestamp' "$manifest")-manifest.json"
mixed="$suite_root/fixtures/mixed"
"$repo_root/bin/review-pr" --config "$config" bench-fixture "$mixed" --from "$run_dir=alpha" --from "$second_run=beta" \
    >/dev/null 2>"$suite_root/err" || { cat "$suite_root/err" >&2; fail 'a fixture from two runs of the same diff builds'; }
assert_eq 'alpha:s1,beta:s2' "$(jq -r '[.golden[] | .agent + ":" + .source] | join(",")' "$mixed/fixture.json")" \
    'each golden reviewer names its source run; a manifest whose name holds -final-rerun- is still found by its run_type'
assert_eq 2 "$(find "$mixed/sources" -name '*-manifest.json' | wc -l | tr -d ' ')" \
    'two sources with the same timestamp keep a manifest each'
assert_eq 'false' "$(jq -r '[.findings[].found_by[] | select(.agent == "beta")] | first | .in_fixture' "$mixed/gold.json")" \
    'a gold reference to a reviewer that is golden from another run says the fixture does not hold that record'
assert_eq 'true' "$(jq -r '[.findings[].found_by[] | select(.agent == "alpha")] | first | .in_fixture' "$mixed/gold.json")" \
    'and one to a golden record of its own run says it does'
assert_eq 's1' "$(jq -r '.findings[0].found_by[0].source' "$mixed/gold.json")" 'every gold reference names its source'
assert_eq 'alpha:F-001' "$(jq -r '."alpha r01".source_id' "$mixed/$(jq -r '.golden[] | select(.agent == "beta") | .cross_review.handles' "$mixed/fixture.json")")" \
    "a golden cross-review keeps the handle map of the run it judged"
assert_eq 'alpha' "$(jq -r '.golden[] | select(.agent == "beta") | .cross_review.reviewed | join(",")' "$mixed/fixture.json")" \
    'and names the primaries it really judged'
"$repo_root/bin/review-pr" --config "$config" bench-fixture "$suite_root/fixtures/resumed" --from "$second_run" >/dev/null 2>&1
assert_eq 'alpha,beta' "$(jq -r '[.golden[].agent] | join(",")' "$suite_root/fixtures/resumed/fixture.json")" \
    'a reviewer a resume left with status unknown is golden by the artifacts it has, as the pipeline judges it'

other_diff="$suite_root/other-diff"
cp -R -p -- "$run_dir" "$other_diff"
facts=$(find "$other_diff" -name '*-repo-facts.json')
jq '.pull_request.merge_base_sha = "4444444444444444444444444444444444444444"' "$facts" >"$facts.tmp" && mv -- "$facts.tmp" "$facts"
set +e
"$repo_root/bin/review-pr" --config "$config" bench-fixture "$suite_root/fixtures/other-diff" --from "$run_dir=alpha" --from "$other_diff=beta" \
    >/dev/null 2>"$suite_root/err"
status=$?
set -e
assert_eq 1 "$status" 'a run of the same head on another merge base is refused, however alike its changed lines look'
assert_file_contains "$suite_root/err" 'different diff' 'because it reviewed a different diff'

unfinished="$suite_root/unfinished"
cp -R -p -- "$run_dir" "$unfinished"
unfinished_manifest=$(find "$unfinished" -name '*-manifest.json')
jq '.status.pipeline = "in_progress"' "$unfinished_manifest" >"$unfinished_manifest.tmp" && mv -- "$unfinished_manifest.tmp" "$unfinished_manifest"
set +e
"$repo_root/bin/review-pr" --config "$config" bench-fixture "$suite_root/fixtures/unfinished" --from "$unfinished" \
    >/dev/null 2>"$suite_root/err"
status=$?
set -e
assert_eq 1 "$status" 'a run still in progress is refused'
assert_file_contains "$suite_root/err" 'has not finished' 'and the message says so'

# --- bench -------------------------------------------------------------------
git -C "$checkout" switch --quiet main
output="$suite_root/bench-1"
PATH="$offline_bin:$PATH" REVIEW_PR_MOCK_CAPTURE_DIR="$capture" \
    "$repo_root/bin/review-pr" --config "$config" bench "$fixture" --agent gamma --output "$output" \
    >"$suite_root/bench.out" 2>"$suite_root/bench.err"
assert_file_not_exists "$suite_root/offline-gh.log" 'bench never calls GitHub'
assert_eq "$output/bench.json" "$(tail -n 1 "$suite_root/bench.out")" 'bench prints the path of its summary'
assert_eq "$head_sha" "$(git -C "$checkout" rev-parse HEAD)" 'the checkout is at the fixture head, as for a run'
rep="$output/gamma/rep-1"
assert_file_exists "$rep/bench-gamma-findings.json" 'the candidate primary review is kept with canonical findings'
assert_eq "# Code Review: [PR #123](https://github.com/example/repository/pull/123) — $(jq -r '.pull_request.title' "$fixture/fixture.json")" \
    "$(head -n 1 "$rep/bench-gamma.md")" 'with the PR header a run gives its reports'
assert_file_exists "$rep/bench-cross-gamma-findings.json" 'and its cross-review of the golden primaries'
assert_file_exists "$rep/bench-primary-gamma-prompt.txt" 'with the prompts it was given'
assert_eq 'complete,complete' "$(jq -r '[.primary.status, .cross_review.status] | join(",")' "$rep/bench-result.json")" \
    'the result records both phases as complete'
assert_eq 1 "$(jq -r '.primary.finding_count' "$rep/bench-result.json")" 'and counts the primary findings'
assert_eq 'mock-gamma' "$(jq -r '.primary.model' "$rep/bench-result.json")" 'and the model that answered'
assert_eq 'alpha r01|beta r02' \
    "$(jq -r '[.input_refs[] | .agent + " " + .source_id] | join("|")' "$rep/bench-cross-gamma-findings.json")" \
    'the cross-review judged every golden primary record, by its handle'
assert_eq 'alpha:F-001' "$(jq -r '."alpha r01".source_id' "$output/handles.json")" \
    'handles.json turns a cited "<agent> <handle>" back into its record'
assert_eq 's1' "$(jq -r '."alpha r01".source' "$output/handles.json")" 'and says which source run it is from'
assert_eq 600 "$(stat -c '%a' "$output/handles.json" 2>/dev/null || stat -f '%Lp' "$output/handles.json")" 'handles.json is private'
assert_eq '' "$(find "$output" -name '*.tmp*')" 'and no temporary file is left beside it'
assert_eq '2/2' "$(jq -r '.cross_review.coverage | "\(.answered)/\(.expected)"' "$rep/bench-result.json")" \
    'the result says how many golden records the cross-review answered'
assert_eq 'alpha,beta' "$(jq -r '.golden | join(",")' "$output/bench.json")" 'the summary names the golden reviewers'
assert_eq 'gamma/rep-1' "$(jq -r '.results[0].directory' "$output/bench.json")" 'and where each repetition is'
assert_true 'the cross-review prompt carries the golden primaries' \
    grep -Fq '===== BEGIN CANONICAL PRIMARY FINDINGS: beta =====' "$capture/cross-review-gamma-attempt-1.prompt"
assert_false 'never a final synthesis' test -e "$capture/final-synthesis-alpha-attempt-1.prompt"
assert_eq 0 "$(find "$reviews" -path '*gamma*' | wc -l | tr -d ' ')" 'and nothing is written to the reviews directory'

# Repetitions, one phase, a narrower golden set.
PATH="$offline_bin:$PATH" "$repo_root/bin/review-pr" --config "$config" bench "$fixture" --agent gamma \
    --phase cross --golden beta --repeat 2 --output "$suite_root/bench-2" >/dev/null 2>"$suite_root/bench2.err"
assert_file_exists "$suite_root/bench-2/gamma/rep-2/bench-cross-gamma-findings.json" '--repeat runs each repetition in its own directory'
assert_file_not_exists "$suite_root/bench-2/gamma/rep-1/bench-gamma-findings.json" '--phase cross runs no primary review'
assert_eq 'null' "$(jq -r '.primary' "$suite_root/bench-2/gamma/rep-1/bench-result.json")" 'and records none'
assert_eq 'beta r01' "$(jq -r '[.input_refs[] | .agent + " " + .source_id] | join("|")' "$suite_root/bench-2/gamma/rep-1/bench-cross-gamma-findings.json")" \
    '--golden limits the cross-review to the named golden primaries'

# A candidate that fails its primary review is still measured on its cross-review.
scenarios="$suite_root/scenarios"
mkdir -p -- "$scenarios"
printf '%s\n' nonzero >"$scenarios/gamma-primary-review"
set +e
PATH="$offline_bin:$PATH" REVIEW_PR_MOCK_SCENARIO_DIR="$scenarios" "$repo_root/bin/review-pr" --config "$config" bench "$fixture" \
    --agent gamma --output "$suite_root/bench-failed" >/dev/null 2>"$suite_root/bench-failed.err"
status=$?
set -e
assert_eq 1 "$status" 'bench fails when a repetition did not complete'
assert_eq 'failed,complete' "$(jq -r '[.primary.status, .cross_review.status] | join(",")' "$suite_root/bench-failed/gamma/rep-1/bench-result.json")" \
    'a failed primary review does not stop the cross-review'
assert_file_exists "$suite_root/bench-failed/bench.json" 'and the summary is written all the same'
assert_true 'with the failed attempt kept for diagnosis' \
    test -n "$(compgen -G "$suite_root/bench-failed/gamma/rep-1/bench-primary-gamma-error*.log")"

# A runner that answers well but leaves a truncated usage summary is measured all
# the same: the summary reads as absent.
{
    printf '#!/usr/bin/env bash\n'
    printf '"%s/mock-agent-runner.sh"\n' "$test_dir"
    printf 'status=$?\n'
    printf '[[ -z "${REVIEW_PR_USAGE_JSON:-}" ]] || printf %s >"$REVIEW_PR_USAGE_JSON"\n' "'{\"model\": \"mock-epsilon\", \"reported'"
    printf 'exit "$status"\n'
} >"$suite_root/truncating-runner.sh"
chmod +x "$suite_root/truncating-runner.sh"
jq --arg runner "$suite_root/truncating-runner.sh" \
    '.agents.epsilon = {label: "Epsilon", enabled: false, model: "mock-epsilon", runner: $runner}' "$config" >"$config.tmp"
mv -- "$config.tmp" "$config"
PATH="$offline_bin:$PATH" "$repo_root/bin/review-pr" --config "$config" bench "$fixture" --agent epsilon \
    --output "$suite_root/bench-usage" >/dev/null 2>"$suite_root/bench-usage.err" \
    || { cat "$suite_root/bench-usage.err" >&2; fail 'a malformed usage summary does not stop the bench'; }
assert_eq 'complete,complete,null' \
    "$(jq -r '[.primary.status, .cross_review.status, (.primary.tokens | tojson)] | join(",")' "$suite_root/bench-usage/epsilon/rep-1/bench-result.json")" \
    'a malformed usage summary does not stop the bench; its figures read as absent'

# A cross-review that answered only some golden records is partial, not complete.
jq -n '{input_refs: [{agent: "alpha", source_id: "r01"}, {agent: "beta", source_id: "r02"}],
        findings: [{source_refs: [{agent: "alpha", source_id: "r01"}], classification: "CONFIRMED", severity: "P1"}]}' \
    >"$suite_root/partial-findings.json"
# shellcheck disable=SC2016 # The inner script expands its own positional arguments.
partial=$(bash -c 'findings=$2; export REVIEW_PR_LIBRARY_MODE=true; source "$1" --; bench_phase_result cross-review complete 5 "$findings" "" "" "[\"bench-cross-x-error-salvage.ndjson\"]"' \
    _ "$repo_root/bin/review-pr" "$suite_root/partial-findings.json")
assert_eq 'partial 1/2' "$(jq -r '"\(.status) \(.coverage.answered)/\(.coverage.expected)"' <<<"$partial")" \
    'a cross-review that left golden records unanswered is partial, with its coverage'
assert_eq 'bench-cross-x-error-salvage.ndjson' "$(jq -r '.diagnostics[0]' <<<"$partial")" \
    'and the result names the recovery files the phase left'

# A configuration with a single review_repository names no GitHub repository.
legacy_config="$suite_root/legacy-config.json"
jq --arg checkout "$checkout" 'del(.repositories, .default_repository) | .review_repository = $checkout' "$config" >"$legacy_config"
PATH="$offline_bin:$PATH" "$repo_root/bin/review-pr" --config "$legacy_config" bench "$fixture" --agent gamma --dry-run \
    --output "$suite_root/bench-legacy" >/dev/null 2>"$suite_root/bench-legacy.err" \
    || { cat "$suite_root/bench-legacy.err" >&2; fail 'a single-repository configuration runs the fixture'; }
assert_eq 'example/repository' "$(jq -r '.github_repository' "$suite_root/bench-legacy/bench.json")" \
    'a single-repository configuration runs the fixture, taking its GitHub repository from it'

# A checkout another review holds is refused before anything is written, so the
# same command works once the review is over.
mkdir -- "$checkout/.git/review-pr.lock"
printf '%s\n' "$$" >"$checkout/.git/review-pr.lock/pid"
set +e
PATH="$offline_bin:$PATH" "$repo_root/bin/review-pr" --config "$config" bench "$fixture" --agent gamma --phase cross \
    --output "$suite_root/bench-locked" >/dev/null 2>"$suite_root/err"
status=$?
set -e
assert_eq 1 "$status" 'a checkout another review holds is refused'
assert_file_not_exists "$suite_root/bench-locked" 'and the refusal leaves no output directory behind'
rm -rf -- "$checkout/.git/review-pr.lock"
PATH="$offline_bin:$PATH" "$repo_root/bin/review-pr" --config "$config" bench "$fixture" --agent gamma --phase cross \
    --output "$suite_root/bench-locked" >/dev/null 2>&1
assert_file_exists "$suite_root/bench-locked/bench.json" 'so the same command runs once the checkout is free'

# A dry run writes the prompts and leaves the checkout alone.
git -C "$checkout" switch --quiet main
PATH="$offline_bin:$PATH" "$repo_root/bin/review-pr" --config "$config" bench "$fixture" --agent gamma --dry-run \
    --output "$suite_root/bench-dry" >/dev/null 2>&1
assert_file_exists "$suite_root/bench-dry/gamma/rep-1/bench-cross-gamma-prompt.txt" '--dry-run writes the prompts'
assert_file_not_exists "$suite_root/bench-dry/gamma/rep-1/bench-gamma.md" 'and starts no agent'
assert_eq 'prompt-only' "$(jq -r '.results[0].primary.status' "$suite_root/bench-dry/bench.json")" 'and says so'
assert_eq "$(git -C "$checkout" rev-parse main)" "$(git -C "$checkout" rev-parse HEAD)" 'and does not switch the checkout'

# A bench repetition can be a source too: its candidate becomes a golden reviewer
# that later candidates are measured against.
with_gamma="$suite_root/fixtures/with-gamma"
"$repo_root/bin/review-pr" --config "$config" bench-fixture "$with_gamma" --from "$run_dir" --from "$output/gamma/rep-1" \
    >/dev/null 2>"$suite_root/err" || { cat "$suite_root/err" >&2; fail 'a bench repetition is accepted as a source'; }
assert_eq 'alpha:s1,beta:s1,gamma:s2' "$(jq -r '[.golden[] | .agent + ":" + .source] | join(",")' "$with_gamma/fixture.json")" \
    'a bench repetition adds its candidate as a golden reviewer of its own source'
assert_eq 'bench' "$(jq -r '.sources[1].kind' "$with_gamma/fixture.json")" 'and the source says it is a bench result'
assert_eq 'Gamma' "$(jq -r '.golden[2].label' "$with_gamma/fixture.json")" 'with the label the bench recorded'
assert_eq 'alpha,beta' "$(jq -r '.golden[2].cross_review.reviewed | join(",")' "$with_gamma/fixture.json")" \
    'its cross-review names the golden primaries the bench gave it'
assert_eq 'alpha:F-001' \
    "$(jq -r '."alpha r01".source_id' "$with_gamma/$(jq -r '.golden[2].cross_review.handles' "$with_gamma/fixture.json")")" \
    "and keeps that bench's handle map"
assert_file_exists "$with_gamma/golden/primary/gamma-findings.json" 'the candidate primary findings are copied as golden'
PATH="$offline_bin:$PATH" "$repo_root/bin/review-pr" --config "$config" bench "$with_gamma" --agent epsilon --dry-run \
    --output "$suite_root/bench-with-gamma" >/dev/null 2>&1
assert_true 'the next candidate cross-reviews the bench-made golden primary as well' \
    grep -Fq '===== BEGIN CANONICAL PRIMARY FINDINGS: gamma =====' "$suite_root/bench-with-gamma/epsilon/rep-1/bench-cross-epsilon-prompt.txt"
assert_eq "$(jq -r '.merge_base_sha' "$fixture/fixture.json")" "$(jq -r '.merge_base_sha' "$output/bench.json")" \
    'bench.json records the merge base it reviewed on'

set +e
"$repo_root/bin/review-pr" --config "$config" bench-fixture "$suite_root/fixtures/bench-first" --from "$output/gamma/rep-1" \
    >/dev/null 2>"$suite_root/err"
status=$?
set -e
assert_eq 1 "$status" 'a bench repetition cannot be the first source'
assert_file_contains "$suite_root/err" 'pull-request state' 'because it lacks the pull-request state'
set +e
"$repo_root/bin/review-pr" --config "$config" bench-fixture "$suite_root/fixtures/from-dry" --from "$run_dir" \
    --from "$suite_root/bench-dry/gamma/rep-1" >/dev/null 2>"$suite_root/err"
status=$?
set -e
assert_eq 1 "$status" 'a dry-run repetition is refused as a source'
set +e
"$repo_root/bin/review-pr" --config "$config" bench-fixture "$suite_root/fixtures/gamma-twice" --from "$run_dir=alpha" \
    --from "$output/gamma/rep-1" --from "$suite_root/bench-2/gamma/rep-1" >/dev/null 2>"$suite_root/err"
status=$?
set -e
assert_eq 1 "$status" 'a cross-only repetition has no primary review to give'

# --- bench-score and bench-judge ----------------------------------------------
# The ledger is seeded from the gold list and the first source's final synthesis,
# so the golden reviewers are scored before any judge has run. bench-score reads
# the benches kept in the fixture, the default output.
PATH="$offline_bin:$PATH" "$repo_root/bin/review-pr" --config "$config" bench "$fixture" --agent gamma \
    >"$suite_root/bench-default.out" 2>/dev/null
scored_run=$(jq -r '.timestamp' "$(tail -n 1 "$suite_root/bench-default.out")")
assert_eq "$fixture/runs/$scored_run/bench.json" "$(tail -n 1 "$suite_root/bench-default.out")" 'bench keeps its output in the fixture by default'
score_json="$suite_root/score.json"
"$repo_root/bin/review-pr" --config "$config" bench-score "$fixture" --json >"$score_json" 2>"$suite_root/err" \
    || { cat "$suite_root/err" >&2; fail 'bench-score reads a fixture'; }
assert_file_exists "$fixture/sources/s1-$(jq -r '.timestamp' "$manifest")-final-findings.json" \
    "the fixture keeps the first source's final synthesis to seed the ledger"
assert_eq "$(jq -r '.findings | length' "$fixture/gold.json")" "$(jq -r '.gold.total' "$score_json")" 'bench-score counts the gold list'
assert_eq '1' "$(jq -r '[.reviewers[] | select(.name == "alpha" and .kind == "golden")][0].primary.gold_found' "$score_json")" \
    "a golden reviewer's primary record named in found_by counts as the gold finding it is"
assert_eq '1' "$(jq -r '[.reviewers[] | select(.name == "gamma" and .kind == "bench")][0].primary.extra.unjudged' "$score_json")" \
    "a candidate's record nobody judged is counted as unjudged, not as a miss or a false finding"
assert_eq 'alpha' "$(jq -r '[.reviewers[] | select(.name == "gamma" and .kind == "bench")][0].primary.missed | length | if . >= 1 then "alpha" else "none" end' "$score_json")" \
    'and the gold it did not reach is listed as missed'
assert_eq '2' "$(jq -r '[.reviewers[] | select(.name == "gamma" and .kind == "bench")][0].cross_review.gold.CONFIRMED' "$score_json")" \
    "a candidate's confirmations of the golden records of a gold finding are counted by the ledger, one per record"
"$repo_root/bin/review-pr" --config "$config" bench-score "$fixture" >"$suite_root/score.txt" 2>&1
assert_file_contains "$suite_root/score.txt" 'Cross-review: how it judges the golden records' 'bench-score prints a table by default'
assert_file_not_exists "$fixture/ledger.json" 'and writes nothing: the ledger is seeded in memory'

# A judge that places every item it is given as the first gold finding, and adds
# one line that is not a valid placement, which is left out.
{
    printf '#!/usr/bin/env bash\n'
    printf '[[ "$REVIEW_PR_OUTPUT_CONTRACT" == ndjson-v1 ]] || { echo wrong contract >&2; exit 65; }\n'
    printf 'prompt=$(cat)\n'
    printf 'gold=$(awk %s <<<"$prompt" | head -n 1)\n' "'/^===== BEGIN GOLD FINDINGS =====\$/{getline; print; exit}'"
    printf 'gold_id=$(jq -r .id <<<"$gold")\n'
    printf 'awk %s <<<"$prompt" | jq -c --arg g "$gold_id" %s\n' \
        "'/^===== BEGIN ITEMS =====\$/{inside=1; next} /^===== END ITEMS =====\$/{inside=0} inside'" \
        "'{key, verdict: \"gold\", gold: [\$g], severity: null, note: \"same defect\"}'"
    printf 'printf %s\n' "'{\"key\": \"nobody\", \"verdict\": \"gold\", \"gold\": [\"G99\"]}\\n'"
    printf '[[ -z "${REVIEW_PR_USAGE_JSON:-}" ]] || printf %s >"$REVIEW_PR_USAGE_JSON"\n' "'{\"model\": \"mock-judge\"}\\n'"
} >"$suite_root/judge-runner.sh"
chmod +x "$suite_root/judge-runner.sh"
jq --arg runner "$suite_root/judge-runner.sh" '.agents.judge = {label: "Judge", enabled: false, model: "mock-judge", runner: $runner}' \
    "$config" >"$config.tmp"
mv -- "$config.tmp" "$config"

PATH="$offline_bin:$PATH" "$repo_root/bin/review-pr" --config "$config" bench-judge "$fixture" --agent judge --dry-run \
    >"$suite_root/judge-dry.out" 2>&1 || { cat "$suite_root/judge-dry.out" >&2; fail 'bench-judge --dry-run writes the prompt'; }
judge_prompt=$(tail -n 1 "$suite_root/judge-dry.out")
assert_file_contains "$judge_prompt" '===== BEGIN ITEMS =====' 'bench-judge --dry-run writes the prompt with the records to place'
assert_true 'the items are the records without a ledger entry, the candidates among them' \
    grep -Fq "\"key\":\"${scored_run}/gamma/rep-1" "$judge_prompt"
assert_file_not_exists "$fixture/ledger.json" 'and does not touch the ledger'

PATH="$offline_bin:$PATH" "$repo_root/bin/review-pr" --config "$config" bench-judge "$fixture" --agent judge \
    >"$suite_root/judge.out" 2>"$suite_root/judge.err" || { cat "$suite_root/judge.err" >&2; fail 'bench-judge runs the judge'; }
assert_file_exists "$fixture/ledger.json" 'bench-judge writes the ledger'
assert_eq 600 "$(stat -c '%a' "$fixture/ledger.json" 2>/dev/null || stat -f '%Lp' "$fixture/ledger.json")" 'which is private'
assert_eq 'judge:judge false' \
    "$(jq -r --arg k "${scored_run}/gamma/rep-1 gamma:F-001" '.entries[$k] | "\(.by) \(.reviewed)"' "$fixture/ledger.json")" \
    "a judged record says who placed it and that nobody has reviewed it yet"
assert_eq 'null' "$(jq -r '.entries.nobody' "$fixture/ledger.json")" 'a placement of an item that was not asked for is left out'
assert_eq 'gold true' "$(jq -r '[.entries[] | select(.by == "gold")][0] | "\(.verdict) \(.reviewed)"' "$fixture/ledger.json")" \
    'the seeded entries from the gold list are kept as reviewed'
"$repo_root/bin/review-pr" --config "$config" bench-score "$fixture" --json >"$score_json" 2>/dev/null
assert_eq '0' "$(jq -r '[.reviewers[] | select(.name == "gamma" and .kind == "bench")][0].primary.extra.unjudged' "$score_json")" \
    'after the judge the candidate record is placed'
assert_eq '1' "$(jq -r '[.reviewers[] | select(.name == "gamma" and .kind == "bench")][0].primary.gold_found' "$score_json")" \
    'and counts as the gold finding the judge matched'
PATH="$offline_bin:$PATH" "$repo_root/bin/review-pr" --config "$config" bench-judge "$fixture" --agent judge >/dev/null 2>"$suite_root/err"
assert_file_contains "$suite_root/err" 'nothing to judge' 'a second judge run finds nothing left to place'

expect_judge_refusal() {
    local description=$1 pattern=$2 status
    shift 2
    set +e
    "$repo_root/bin/review-pr" --config "$config" "$@" >/dev/null 2>"$suite_root/err"
    status=$?
    set -e
    assert_eq 1 "$status" "$description"
    assert_file_contains "$suite_root/err" "$pattern" "${description}: the message says why"
}
expect_judge_refusal 'bench-judge takes exactly one judge' 'exactly one judge' bench-judge "$fixture" --agent judge --agent gamma
expect_judge_refusal 'bench-score takes no agent' 'only valid with contract-test, bench or bench-judge' bench-score "$fixture" --agent judge
expect_judge_refusal '--json belongs to the reading subcommands' 'only valid for the quota, stats and bench-score' bench-judge "$fixture" --agent judge --json

# The ledger is edited by hand, so what a person put there is never lost.
score_fixture() { "$repo_root/bin/review-pr" --config "$config" bench-score "$@"; }
judge_fixture() { PATH="$offline_bin:$PATH" "$repo_root/bin/review-pr" --config "$config" bench-judge "$@"; }
edited="$suite_root/fixtures/edited"
candidate_key="${scored_run}/gamma/rep-1 gamma:F-001"
cp -R -p -- "$fixture" "$edited"
jq -c . "$fixture/ledger.json" >"$edited/ledger.json"
before=$(cksum <"$edited/ledger.json")
judge_fixture "$edited" --agent judge --dry-run >/dev/null 2>&1
assert_eq "$before" "$(cksum <"$edited/ledger.json")" 'a dry run with nothing to judge leaves the ledger alone'

printf '{"entries": {"broken"' >"$edited/ledger.json"
expect_judge_refusal 'bench-score refuses a ledger that does not parse' 'ledger is not valid' bench-score "$edited"
expect_judge_refusal 'and so does bench-judge' 'ledger is not valid' bench-judge "$edited" --agent judge
assert_eq '{"entries": {"broken"' "$(cat -- "$edited/ledger.json")" 'which does not write over it'
jq --arg k "$candidate_key" '.entries[$k].verdict = "maybe"' "$fixture/ledger.json" >"$edited/ledger.json"
expect_judge_refusal 'an unknown verdict in the ledger is refused' 'ledger is not valid' bench-score "$edited"

# The judge works for minutes; an entry a person writes meanwhile is kept.
jq --arg k "$candidate_key" 'del(.entries[$k])' "$fixture/ledger.json" >"$edited/ledger.json"
{
    printf '#!/usr/bin/env bash\n'
    printf 'jq %s %q >%q && mv -- %q %q\n' "'.entries[\"by hand\"] = {verdict: \"false\", gold: [], by: \"person\", reviewed: true}'" \
        "$edited/ledger.json" "$suite_root/edited.tmp" "$suite_root/edited.tmp" "$edited/ledger.json"
    printf 'exec %q "$@"\n' "$suite_root/judge-runner.sh"
} >"$suite_root/slow-judge.sh"
chmod +x "$suite_root/slow-judge.sh"
jq --arg runner "$suite_root/slow-judge.sh" \
    '.agents["slow-judge"] = (.agents.judge + {runner: $runner})
     | .agents["copilot-judge"] = {type: "pi", enabled: false, model: "github-copilot/mock"}
     | .quota = {copilot: {minimum_remaining_percent: 20}}' "$config" >"$config.tmp"
mv -- "$config.tmp" "$config"
judge_fixture "$edited" --agent slow-judge >/dev/null 2>"$suite_root/err" || { cat "$suite_root/err" >&2; fail 'the slow judge runs'; }
assert_eq 'person|judge:slow-judge' \
    "$(jq -r --arg k "$candidate_key" '"\(.entries["by hand"].by)|\(.entries[$k].by)"' "$edited/ledger.json")" \
    'an entry written while the judge worked is kept beside those it placed'

# The judge is held to the quota minimums; an unreadable Copilot quota is short.
printf '#!/usr/bin/env bash\nexit 1\n' >"$suite_root/no-gh"
chmod +x "$suite_root/no-gh"
mkdir -p -- "$suite_root/quota-bin"
cp -- "$suite_root/no-gh" "$suite_root/quota-bin/gh"
printf '#!/usr/bin/env bash\n[[ "$*" != *--help* ]] || { echo --append-system-prompt; exit 0; }\n: >%q\nexit 1\n' \
    "$suite_root/pi-called" >"$suite_root/quota-bin/pi"
chmod +x "$suite_root/quota-bin/pi"
jq --arg k "$candidate_key" 'del(.entries[$k])' "$fixture/ledger.json" >"$edited/ledger.json"
quota_status=0
XDG_CACHE_HOME="$suite_root/quota-cache" PATH="$suite_root/quota-bin:$offline_bin:$PATH" \
    "$repo_root/bin/review-pr" --config "$config" bench-judge "$edited" --agent copilot-judge >/dev/null 2>"$suite_root/err" || quota_status=$?
assert_eq 1 "$quota_status" 'a judge short of its quota is not started'
assert_file_contains "$suite_root/err" 'short of its configured quota minimum' 'and the message says so'
assert_file_not_exists "$suite_root/pi-called" 'its model is never called'

# A finding taken out of the gold list no longer counts for anyone.
jq '.findings = []' "$fixture/gold.json" >"$edited/gold.json"
cp -- "$fixture/ledger.json" "$edited/ledger.json"
assert_eq '0/0' "$(score_fixture "$edited" --json 2>/dev/null \
    | jq -r '[.reviewers[] | select(.name == "gamma")][0].primary | "\(.gold_found)/\(.gold_total)"')" \
    'a ledger entry naming a finding no longer in the gold list is not a hit'

# The table: a run directory under any name, a P0 column when there is a P0, a
# summary larger than one command-line argument, and no cut reviewer name.
cp -- "$fixture/gold.json" "$edited/gold.json"
assert_false 'the table has no P0 column without a P0 finding' grep -q '^Reviewer.* P0 ' "$suite_root/score.txt"
jq '.findings[0].severity = "P0"' "$fixture/gold.json" >"$edited/gold.json"
mv -- "$edited/runs/$scored_run" "$edited/runs/renamed"
long_name=gamma-with-a-reviewer-name-longer-than-any-column
jq --arg name "$long_name" '.results += [.results[0] + {agent: $name, padding: ("x" * 200000)}]' \
    "$edited/runs/renamed/bench.json" >"$suite_root/bench.tmp"
mv -- "$suite_root/bench.tmp" "$edited/runs/renamed/bench.json"
score_fixture "$edited" >"$suite_root/score-edited.txt" 2>"$suite_root/err" || { cat "$suite_root/err" >&2; fail 'a large bench summary is scored'; }
assert_true 'a P0 gold finding gets its column' grep -q '^Reviewer.* P0 ' "$suite_root/score-edited.txt"
assert_true 'a renamed run directory is still read' grep -Eq '^gamma [0-9]{4}-[0-9]{4}/rep-1 .*1/1' "$suite_root/score-edited.txt"
assert_true 'a summary naming findings that are not there says so' \
    grep -Eq "^${long_name} .*unreadable, nothing to score" "$suite_root/score-edited.txt"
assert_true 'and a long reviewer name keeps its run and repetition' \
    grep -Eq "^${long_name} [0-9]{4}-[0-9]{4}/rep-1 " "$suite_root/score-edited.txt"

# What a person corrects in the gold list takes effect, whatever bench-judge wrote
# into the ledger from the earlier list.
curated="$suite_root/fixtures/curated"
cp -R -p -- "$fixture" "$curated"
primary_of() { score_fixture "$curated" --json 2>/dev/null | jq -r --arg name "$1" "[.reviewers[] | select(.name == \$name)][0].primary | $2"; }
assert_eq 1 "$(primary_of alpha .gold_found)" 'a reviewer named in found_by has the gold finding'
jq '.findings[].found_by |= map(select(.agent != "alpha"))' "$fixture/gold.json" >"$curated/gold.json"
assert_eq '0 1' "$(primary_of alpha '"\(.gold_found) \(.extra.unjudged)"')" \
    'taken out of found_by, it no longer has it, though the ledger still holds the seed'

# A candidate record the ledger calls real becomes a gold finding by its key.
jq --arg k "$candidate_key" '.entries[$k] = {verdict: "true", gold: [], by: "person", reviewed: true}' \
    "$fixture/ledger.json" >"$curated/ledger.json"
for reference in "$(jq -nc --arg k "$candidate_key" '{key: $k}')" \
    "$(jq -nc --arg run "$scored_run" '{source: ($run + "/gamma/rep-1"), agent: "gamma", source_id: "gamma:F-001"}')"; do
    jq --argjson ref "$reference" '.findings += [{id: "G77", severity: "P2", title: "new", claim: "new", found_by: [$ref]}]' \
        "$fixture/gold.json" >"$curated/gold.json"
    assert_eq '["G77"]' "$(primary_of gamma '.sole | tojson')" 'a found_by entry may name a candidate record, which then counts as that finding'
done

# A gold list whose figures would contradict each other is refused.
while IFS='|' read -r filter pattern; do
    jq "$filter" "$fixture/gold.json" >"$curated/gold.json"
    expect_judge_refusal "a gold list changed by ${filter} is refused" "$pattern" bench-score "$curated"
done <<'EOF'
.findings += [.findings[0]]|repeated id
.findings[0].severity = "HIGH"|severity must be
.findings[0].found_by = [{"agent": "alpha"}]|found_by entry needs
del(.findings)|findings array
.findings[0].found_by = false|found_by entry needs
EOF
# A mistyped record credits nobody, and the score says which one it is.
jq --arg k "$candidate_key" '.findings += [{id: "G77", severity: "P2", title: "new", claim: "new", found_by: [{key: $k}, {key: "s1 alpha F-999"}]}]' \
    "$fixture/gold.json" >"$curated/gold.json"
assert_eq '["G77"]' "$(primary_of gamma '.sole | tojson')" 'a found_by naming a record that is not there credits no reviewer'
score_fixture "$curated" >/dev/null 2>"$suite_root/err"
assert_file_contains "$suite_root/err" 'G77: s1 alpha F-999' 'and is named in a warning'
score_fixture "$fixture" >/dev/null 2>"$suite_root/err"
assert_false 'which a sound gold list does not raise' grep -q 'WARNING' "$suite_root/err"
score_fixture "$mixed" >/dev/null 2>"$suite_root/err"
assert_false 'nor one seeded with a record it says is elsewhere' grep -q 'WARNING' "$suite_root/err"
cp -- "$fixture/gold.json" "$curated/gold.json"

# With nothing to judge the ledger is not written at all, dry run or not.
jq -c . "$fixture/ledger.json" >"$curated/ledger.json"
before=$(cksum <"$curated/ledger.json")
judge_fixture "$curated" --agent judge >/dev/null 2>&1
assert_eq "$before" "$(cksum <"$curated/ledger.json")" 'a judge with nothing to judge leaves the ledger as a person saved it'

# The gold list is renumbered while the judge works: its match names another
# defect now, so it is not taken over, and its answer is kept.
jq --arg k "$candidate_key" 'del(.entries[$k])' "$fixture/ledger.json" >"$curated/ledger.json"
{
    printf '#!/usr/bin/env bash\n'
    printf 'jq %s %q >%q && mv -- %q %q\n' "'.findings[0] |= (.title = \"another defect\" | .claim = \"another\")'" \
        "$fixture/gold.json" "$suite_root/gold.tmp" "$suite_root/gold.tmp" "$curated/gold.json"
    printf 'exec %q "$@"\n' "$suite_root/judge-runner.sh"
} >"$suite_root/renumbering-judge.sh"
printf '#!/usr/bin/env bash\n[[ "$*" != *--help* ]] || { echo --append-system-prompt; exit 0; }\nprintf "%%s\\n" "${@: -1}" >%q\nexit 1\n' \
    "$suite_root/pi-control" >"$suite_root/offline-bin/pi"
chmod +x "$suite_root/renumbering-judge.sh" "$suite_root/offline-bin/pi"
jq --arg runner "$suite_root/renumbering-judge.sh" '.agents["renumbering-judge"] = (.agents.judge + {runner: $runner})
    | .agents["pi-judge"] = {type: "pi", enabled: false, model: "local/mock"}' "$config" >"$config.tmp"
mv -- "$config.tmp" "$config"
find "$curated/judge" -mindepth 1 -maxdepth 1 | LC_ALL=C sort >"$suite_root/judges-before"
judge_fixture "$curated" --agent renumbering-judge >/dev/null 2>"$suite_root/err" || { cat "$suite_root/err" >&2; fail 'the renumbering judge runs'; }
assert_eq null "$(jq -c --arg k "$candidate_key" '.entries[$k]' "$curated/ledger.json")" \
    'a match with a gold finding that changed while the judge worked is not taken over'
assert_file_contains "$suite_root/err" 'gold list changed' 'and the run says so'
assert_true 'with the placements kept beside the answer' \
    grep -qF "$candidate_key" "$(find "$curated/judge" -mindepth 1 -maxdepth 1 | LC_ALL=C sort | comm -13 "$suite_root/judges-before" -)/entries.json"

# Pi is told to return placements, not Markdown.
judge_fixture "$curated" --agent pi-judge >/dev/null 2>&1 || true
assert_file_contains "$suite_root/pi-control" 'placements as newline-delimited JSON' 'the last instruction to a Pi judge asks for placements'

# What failed or was only half answered shows in the score, with what it cost.
cp -- "$fixture/gold.json" "$curated/gold.json"
cp -R -p -- "$suite_root/bench-failed" "$curated/runs/failed"
printf '{"reported_total_tokens": 50000}\n' >"$curated/runs/failed/gamma/rep-1/bench-primary-gamma-error-attempt-1-usage.json"
cross_file="$curated/runs/$scored_run/gamma/rep-1/bench-cross-gamma-findings.json"
jq '.findings[0] as $f | .findings = [($f | .source_refs = [{agent: "alpha", source_id: "r01"}] | .classification = "REJECTED"),
    ($f | .source_refs = [{agent: "alpha", source_id: "r01"}] | .classification = "CONFIRMED")]' "$cross_file" >"$suite_root/split.json"
cp -- "$suite_root/split.json" "$cross_file"
mv -- "$curated/runs/failed/gamma" "$curated/runs/failed/x-error"
for file in "$curated"/runs/failed/x-error/rep-1/*gamma*; do mv -- "$file" "${file//gamma/x-error}"; done
printf '{"reported_total_tokens": 7000}\n' | tee "$curated/runs/failed/x-error/rep-1/bench-x-error-usage.json" \
    >"$curated/runs/failed/x-error/rep-1/bench-cross-x-error-usage.json"
jq '.results[] |= (.agent = "x-error" | .cross_review.tokens = {total: 7000})' "$curated/runs/failed/bench.json" >"$suite_root/bench.tmp"
mv -- "$suite_root/bench.tmp" "$curated/runs/failed/bench.json"
assert_eq '7000 50' "$(score_fixture "$curated" --json 2>/dev/null | jq -r '.reviewers[] | select(.name == "x-error") | "\(.tokens - .tokens_failed) \(.tokens_failed / 1000 | floor)"')" \
    'the usage of a reviewer named x-error is not taken for that of a failed attempt'
score_fixture "$curated" >"$suite_root/score-failed.txt" 2>/dev/null
assert_true 'a failed primary review has its row' grep -Eq '^x-error .*failed, nothing to score' "$suite_root/score-failed.txt"
assert_true 'and the tokens of its failed attempts are counted' grep -Eq '^x-error .*50k of it in failed attempts' "$suite_root/score-failed.txt"
assert_true 'a cross-review says how many records it answered' grep -Eq '^gamma .* 1/2$' "$suite_root/score-failed.txt"
cross_of() { score_fixture "$curated" --json 2>/dev/null | jq -c --arg run "$scored_run" '.reviewers[] | select(.name == "gamma" and .run == $run) | .cross_review | [.gold.CONFIRMED, .gold.REJECTED, .split]'; }
assert_eq '[1,0,1]' "$(cross_of)" 'a record split into a confirmed and a rejected claim counts once, as confirmed'
jq '.findings |= reverse' "$suite_root/split.json" >"$cross_file"
assert_eq '[1,0,1]' "$(cross_of)" 'whichever claim comes first'

# A reviewer promoted from a bench of another fixture is scored and judged, and
# its cross-review is read by this fixture's source numbers.
promoted="$suite_root/fixtures/promoted"
"$repo_root/bin/review-pr" --config "$config" bench-fixture "$promoted" --from "$run_dir=alpha" --from "$output/gamma/rep-1" \
    --from "$second_run=beta" >/dev/null 2>"$suite_root/err" || { cat "$suite_root/err" >&2; fail 'the promoted fixture builds'; }
assert_eq 's1 s3' "$(jq -r '"\(.["alpha r01"].source) \(.["beta r02"].source)"' "$promoted"/sources/s2-*-handles.json)" \
    'its handles name the sources as this fixture numbers them'
score_fixture "$promoted" --json 2>/dev/null >"$score_json"
assert_eq 'alpha,gamma,beta' "$(jq -r '[.reviewers[].name] | join(",")' "$score_json")" 'a promoted reviewer is scored in a new fixture'
assert_eq '2 0' "$(jq -r '.reviewers[1].cross_review | "\(.records) \(.outside)"' "$score_json")" 'with its cross-review of the records held here'
judge_fixture "$promoted" --agent judge --dry-run >"$suite_root/judge-dry.out" 2>&1
assert_true 'and its records go to the judge' grep -Fq '"key":"s2 gamma ' "$(tail -n 1 "$suite_root/judge-dry.out")"

"$repo_root/bin/review-pr" --config "$config" bench-fixture "$suite_root/fixtures/without-beta" --from "$run_dir=alpha" \
    --from "$output/gamma/rep-1" >/dev/null 2>&1
assert_eq '1 1' "$(score_fixture "$suite_root/fixtures/without-beta" --json 2>/dev/null \
    | jq -r '.reviewers[1].cross_review | "\(.records) \(.outside)"')" 'a record of a reviewer the new fixture does not hold is outside it'

# The bench itself, copied beside its promoted repetition, names the sources as
# the fixture it ran on did; its records are found all the same.
gamma_cross() { score_fixture "$1" --json 2>"$suite_root/err" | jq -r '.reviewers[] | select(.name == "gamma") | "\(.cross_review_status) \(.cross_review.records) \(.cross_review.outside)"'; }
mkdir -- "$promoted/runs"
cp -R -p -- "$output" "$promoted/runs/copied"
assert_eq 'complete 2 0' "$(gamma_cross "$promoted")" 'a copied bench is read by the source numbers of the fixture it is in'
jq '.golden_runs.beta.repetition = "rep-2"' "$output/bench.json" >"$promoted/runs/copied/bench.json"
gamma_cross "$promoted" >/dev/null
assert_file_contains "$suite_root/err" 'another fixture' 'a bench of another repetition of a golden reviewer is left out'

# A bench whose fixture is gone still says where its golden reviewers came from;
# an older one does not, and the build warns.
moved="$suite_root/moved"
cp -R -p -- "$output" "$moved"
jq '.fixture = "/nowhere"' "$output/bench.json" >"$moved/bench.json"
"$repo_root/bin/review-pr" --config "$config" bench-fixture "$suite_root/fixtures/moved-1" --from "$run_dir=alpha" --from "$moved/gamma/rep-1" \
    --from "$second_run=beta" >/dev/null 2>"$suite_root/err"
assert_eq 'complete 2 0' "$(gamma_cross "$suite_root/fixtures/moved-1")" 'a repetition is promoted without the fixture it ran on'
jq '.fixture = "/nowhere" | del(.golden_runs)' "$output/bench.json" >"$moved/bench.json"
"$repo_root/bin/review-pr" --config "$config" bench-fixture "$suite_root/fixtures/moved-2" --from "$run_dir" --from "$moved/gamma/rep-1" \
    >/dev/null 2>"$suite_root/err"
assert_file_contains "$suite_root/err" 'the fixture it ran on is gone' 'one that cannot be tied to its golden reviewers is promoted with a warning'

# How a promoted reviewer's cross-review ended is not lost with its artifact.
cp -- "$output/bench.json" "$moved/bench.json"
jq '.cross_review.status = "failed"' "$output/gamma/rep-1/bench-result.json" >"$moved/gamma/rep-1/bench-result.json"
mv -- "$moved/gamma/rep-1/bench-cross-gamma-findings.json" "$suite_root/moved-cross.json"
"$repo_root/bin/review-pr" --config "$config" bench-fixture "$suite_root/fixtures/moved-3" --from "$run_dir" --from "$moved/gamma/rep-1" >/dev/null 2>&1
assert_eq 'failed null null' "$(gamma_cross "$suite_root/fixtures/moved-3")" 'a promoted reviewer keeps its failed cross-review'
jq '.findings |= map(.source_refs |= map(select(.agent == "alpha")) | select(.source_refs != []))' "$suite_root/moved-cross.json" \
    >"$moved/gamma/rep-1/bench-cross-gamma-findings.json"
"$repo_root/bin/review-pr" --config "$config" bench-fixture "$suite_root/fixtures/moved-4" --from "$run_dir" --from "$moved/gamma/rep-1" >/dev/null 2>&1
assert_eq 'partial 1 0' "$(gamma_cross "$suite_root/fixtures/moved-4")" 'and a partial one stays partial'
failed_cross="$suite_root/failed-cross"
cp -R -p -- "$run_dir" "$failed_cross"
failed_manifest=$(find "$failed_cross" -name '*-manifest.json')
jq '.agent_status.cross_review.beta = "failed"' "$failed_manifest" >"$failed_manifest.tmp" && mv -- "$failed_manifest.tmp" "$failed_manifest"
mv -- "$(find "$failed_cross" -maxdepth 1 -name '*-cross-beta-findings.json')" "$suite_root/failed-cross.json"
"$repo_root/bin/review-pr" --config "$config" bench-fixture "$suite_root/fixtures/failed-cross" --from "$failed_cross" >/dev/null 2>&1
assert_eq 'failed' "$(score_fixture "$suite_root/fixtures/failed-cross" --json 2>/dev/null | jq -r '.reviewers[] | select(.name == "beta") | .cross_review_status')" \
    'as does one of a run'

# A salvage drops what it cannot read; the bench result says what.
{
    printf '#!/usr/bin/env bash\n'
    printf '"%s/mock-agent-runner.sh" >%q || exit\n' "$test_dir" "$suite_root/whole.ndjson"
    printf 'head -n 1 %q\nprintf %s\n' "$suite_root/whole.ndjson" "'{\"record\": \"finding\", \"source_id\": \"torn'"
} >"$suite_root/torn-runner.sh"
chmod +x "$suite_root/torn-runner.sh"
jq --arg runner "$suite_root/torn-runner.sh" '.agents.zeta = {label: "Zeta", enabled: false, model: "mock-zeta", runner: $runner}' \
    "$config" >"$config.tmp"
mv -- "$config.tmp" "$config"
PATH="$offline_bin:$PATH" "$repo_root/bin/review-pr" --config "$config" bench "$fixture" --agent zeta --phase primary \
    --output "$suite_root/bench-torn" >/dev/null 2>"$suite_root/err" || { cat "$suite_root/err" >&2; fail 'a torn stream is salvaged'; }
assert_eq 'complete 1' "$(jq -r '.primary | "\(.status) \(.salvage[0].unparseable_lines)"' "$suite_root/bench-torn/zeta/rep-1/bench-result.json")" \
    'a salvaged primary review says in its result what was dropped'

assert_eq '["-F1","--x"]' "$(bash -c 'export REVIEW_PR_LIBRARY_MODE=true; source "$1" --; json_string_array -F1 --x' _ "$repo_root/bin/review-pr")" \
    'a dropped id that looks like an option is still named'

# A failed run that is being resumed is still being written.
resuming="$suite_root/resuming"
cp -R -p -- "$run_dir" "$resuming"
resuming_manifest=$(find "$resuming" -name '*-manifest.json')
jq '.status.pipeline = "failed"' "$resuming_manifest" >"$resuming_manifest.tmp" && mv -- "$resuming_manifest.tmp" "$resuming_manifest"
printf '#!/usr/bin/env bash\nsleep 60\n:\n' >"$suite_root/review-pr-running"
bash "$suite_root/review-pr-running" &
running_pid=$!
jq -c '{event: "started", at: (now | todate), pr: .pr_number, run: .timestamp, mode: "resume"}' "$resuming_manifest" \
    | jq -c --argjson pid "$running_pid" --arg at "$(date '+%Y-%m-%dT%H:%M:%S%z')" '. + {pid: $pid, at: $at}' >>"$reviews/run-history.jsonl"
expect_judge_refusal 'a run being resumed is refused as a source' 'being resumed' \
    bench-fixture "$suite_root/fixtures/resuming" --from "$resuming"
jq -c '{event: "started", pr: .pr_number, run: "last", mode: "resume", repository: "Example/Repository"}' "$resuming_manifest" \
    | jq -c --argjson pid "$running_pid" --arg at "$(date '+%Y-%m-%dT%H:%M:%S%z')" '. + {pid: $pid, at: $at}' >>"$reviews/run-history.jsonl"
expect_judge_refusal 'and so is one resumed with --run last' 'being resumed' \
    bench-fixture "$suite_root/fixtures/resuming" --from "$resuming"
"$repo_root/bin/review-pr" --config "$config" bench-fixture "$suite_root/fixtures/not-resuming" --from "$run_dir" >/dev/null 2>"$suite_root/err" \
    || { cat "$suite_root/err" >&2; fail 'a complete run of that pull request is not the one being resumed'; }
jq -c '{event: "started", pr: .pr_number, run: .timestamp, mode: "resume", repository: "example/elsewhere"}' "$resuming_manifest" \
    | jq -c --argjson pid "$running_pid" --arg at "$(date '+%Y-%m-%dT%H:%M:%S%z')" '. + {pid: $pid, at: $at}' >>"$reviews/run-history.jsonl"
"$repo_root/bin/review-pr" --config "$config" bench-fixture "$suite_root/fixtures/elsewhere" --from "$resuming" >/dev/null 2>"$suite_root/err" \
    || { cat "$suite_root/err" >&2; fail 'nor is a run of another repository'; }
pkill -P "$running_pid" 2>/dev/null || true
kill "$running_pid" 2>/dev/null || true
wait "$running_pid" 2>/dev/null || true
"$repo_root/bin/review-pr" --config "$config" bench-fixture "$suite_root/fixtures/resuming" --from "$resuming" >/dev/null 2>"$suite_root/err" \
    || { cat "$suite_root/err" >&2; fail 'and accepted once the resume is over'; }

# One judge at a time on a fixture, wherever its checkout is.
jq --arg k "$candidate_key" 'del(.entries[$k])' "$fixture/ledger.json" >"$edited/ledger.json"
cp -- "$fixture/gold.json" "$edited/gold.json"
printf '%s\n' "$$" >"$edited/.judge.lock"
expect_judge_refusal 'a second judge on the same fixture is refused' 'Another bench-judge' bench-judge "$edited" --agent judge
assert_eq "$$" "$(cat -- "$edited/.judge.lock")" 'and leaves the lock of the first'
# The PID of a judge that is gone may belong to another program by now.
sleep 60 &
other_pid=$!
printf '%s\n' "$other_pid" >"$edited/.judge.lock"
printf 'half a ledger' >"$edited/.ledger.json.tmp.abc123"
judge_fixture "$edited" --agent judge >/dev/null 2>"$suite_root/err" || { cat "$suite_root/err" >&2; fail 'a stale fixture lock is cleared'; }
kill "$other_pid" 2>/dev/null || true
wait "$other_pid" 2>/dev/null || true
assert_eq '' "$(find "$edited" -maxdepth 1 -name '.?*')" 'a judge leaves neither its lock nor a temporary file, those of a killed judge included'
mkdir -- "$suite_root/lock"
# shellcheck disable=SC2016 # The inner script expands its own positional arguments.
bash -c 'export REVIEW_PR_LIBRARY_MODE=true; fixture=$2; source "$1" --; BENCH_FIXTURE_DIR=$fixture
    bench_take_fixture; printf "1\n" >"$fixture/.judge.lock"; bench_release_fixture' _ "$repo_root/bin/review-pr" "$suite_root/lock" || true
assert_eq 1 "$(cat -- "$suite_root/lock/.judge.lock")" 'a judge removes no lock but its own'

# An edit saved between reading the ledger and replacing it starts the merge over.
race="$suite_root/race"
mkdir -p -- "$race/sources"
cp -- "$fixture/gold.json" "$race/gold.json"
printf '{"entries": {}}\n' >"$race/ledger.json"
printf '{"judged": {"verdict": "false", "gold": [], "by": "judge:x"}}\n' >"$suite_root/race-entries.json"
cat >"$suite_root/race.sh" <<'EOF'
export REVIEW_PR_LIBRARY_MODE=true
race=$2 entries=$3
source "$1" --
BENCH_FIXTURE_DIR=$race WORK_DIR=$race REPORT_STEM=race
bench_load_gold
mktemp() {
    if [[ "$1" == *ledger.json.tmp* && ! -e "$race/edited" ]]; then
        : >"$race/edited"
        printf '{"entries": {"hand": {"verdict": "true", "gold": [], "by": "person"}}}\n' >"$race/ledger.json"
    fi
    command mktemp "$@"
}
cp -- "$BENCH_GOLD_FILE" "$race/judged-gold"
bench_publish_ledger "$entries" "$race/judged-gold" "$race/merged"
EOF
bash "$suite_root/race.sh" "$repo_root/bin/review-pr" "$race" "$suite_root/race-entries.json" 2>/dev/null
assert_eq 'judge:x person' "$(jq -r '"\(.entries.judged.by) \(.entries.hand.by)"' "$race/ledger.json")" \
    'an edit saved while the ledger is merged is kept'

# So does an edit of the gold list: the match would name another defect.
race_gold="$suite_root/race-gold"
mkdir -p -- "$race_gold/sources"
cp -- "$fixture/gold.json" "$race_gold/gold.json"
jq '.findings[0] |= (.title = "another defect" | .claim = "another")' "$fixture/gold.json" >"$race_gold/next-gold"
printf '{"entries": {"taken": {"verdict": "true", "gold": [], "by": "person"}}}\n' >"$race_gold/ledger.json"
jq '{judged: {verdict: "gold", gold: [.findings[0].id], by: "judge:x"}, other: {verdict: "false", gold: [], by: "judge:x"},
     taken: {verdict: "false", gold: [], by: "judge:x"}}' "$fixture/gold.json" >"$suite_root/race-entries.json"
sed "s|printf '{\"entries.*|cp -- \"\$race/next-gold\" \"\$race/gold.json\"|" "$suite_root/race.sh" >"$suite_root/race-gold.sh"
bash "$suite_root/race-gold.sh" "$repo_root/bin/review-pr" "$race_gold" "$suite_root/race-entries.json" 2>"$suite_root/err"
assert_file_exists "$race_gold/edited" 'the gold list was edited during the merge'
assert_eq 'null judge:x person' "$(jq -r '"\(.entries.judged) \(.entries.other.by) \(.entries.taken.by)"' "$race_gold/ledger.json")" \
    'a match with a gold finding edited while the ledger is merged is left out'
assert_file_contains "$suite_root/err" 'Added 1 record(s)' 'and only what was really added is counted'

# Usage of a shape nobody expects, or none at all, does not stop the bench.
case_number=0
for usage in '[]' '' '{"model": "mock-eta", "reported_total_tokens": "120"}'; do
    case_number=$((case_number + 1))
    {
        printf '#!/usr/bin/env bash\n"%s/mock-agent-runner.sh" || exit\n' "$test_dir"
        printf 'printf %%s %q >"$REVIEW_PR_USAGE_JSON"\n' "$usage"
    } >"$suite_root/usage-runner.sh"
    chmod +x "$suite_root/usage-runner.sh"
    jq --arg runner "$suite_root/usage-runner.sh" '.agents.eta = {label: "Eta", enabled: false, model: "mock-eta", runner: $runner}' \
        "$config" >"$config.tmp"
    mv -- "$config.tmp" "$config"
    PATH="$offline_bin:$PATH" "$repo_root/bin/review-pr" --config "$config" bench "$fixture" --agent eta --phase primary \
        --output "$suite_root/bench-eta-$case_number" >/dev/null 2>"$suite_root/err" \
        || { cat "$suite_root/err" >&2; fail "usage ${usage:-(empty)} does not stop the bench"; }
    assert_eq 'complete null' \
        "$(jq -r '.primary | "\(.status) \(.tokens.total)"' "$suite_root/bench-eta-$case_number/eta/rep-1/bench-result.json")" \
        "usage ${usage:-(empty)} reads as no token count"
done

# Runs the score cannot read, or that are not this fixture's, say so.
new_odd() { case_number=$((case_number + 1)); odd="$suite_root/fixtures/odd-$case_number"; cp -R -p -- "$fixture" "$odd"; }
new_odd
printf '{"alpha r01"' >"$odd/runs/$scored_run/handles.json"
assert_eq 'complete unreadable null' "$(score_fixture "$odd" --json 2>"$suite_root/err" \
    | jq -r '.reviewers[] | select(.name == "gamma") | "\(.primary_status) \(.cross_review_status) \(.cross_review)"')" \
    'a cross-review without a readable handle map is unreadable, not one that judged nothing'
assert_file_contains "$suite_root/err" 'handle map' 'and the warning names the map'
printf '{"kind"' >"$odd/runs/$scored_run/bench.json"
score_fixture "$odd" >/dev/null 2>"$suite_root/err"
assert_file_contains "$suite_root/err" 'cannot be read' 'a damaged bench summary is left out with a warning'
for foreign in '.head_sha = "2222222222222222222222222222222222222222"' '.golden_runs.alpha.run = "20200101-000000-UTC"' \
    '.merge_base_sha = "4444444444444444444444444444444444444444"' 'del(.golden_runs) | .golden = ["alpha", "omega"]'; do
    new_odd
    jq "$foreign" "$fixture/runs/$scored_run/bench.json" >"$odd/runs/$scored_run/bench.json"
    assert_eq 0 "$(score_fixture "$odd" --json 2>"$suite_root/err" | jq '[.reviewers[] | select(.name == "gamma")] | length')" \
        "a bench with ${foreign%% =*} of another fixture is not scored"
    assert_file_contains "$suite_root/err" 'another fixture' 'and the warning says why'
done
new_odd
jq 'del(.golden_runs, .merge_base_sha)' "$fixture/runs/$scored_run/bench.json" >"$odd/runs/$scored_run/bench.json"
assert_eq 1 "$(score_fixture "$odd" --json 2>/dev/null | jq '[.reviewers[] | select(.name == "gamma")] | length')" \
    'an older summary without its golden runs and merge base is still read'
jq 'del(.results)' "$fixture/runs/$scored_run/bench.json" >"$odd/runs/$scored_run/bench.json"
score_fixture "$odd" >/dev/null 2>"$suite_root/err" || fail 'a summary without results does not stop the score'
assert_file_contains "$suite_root/err" 'is damaged' 'a summary without results is left out with a warning'
new_odd
rep_files="$odd/runs/$scored_run/gamma/rep-1"
printf '{}\n' >"$rep_files/bench-gamma-findings.json"
printf '{"findings": [{}]}\n' >"$rep_files/bench-cross-gamma-findings.json"
assert_eq 'unreadable unreadable' "$(score_fixture "$odd" --json 2>/dev/null \
    | jq -r '.reviewers[] | select(.name == "gamma") | "\(.primary_status) \(.cross_review_status)"')" \
    'findings that lack what the score reads are unreadable, and the rest is scored'
new_odd
printf '{}\n' >"$odd/runs/$scored_run/handles.json"
assert_eq unreadable "$(score_fixture "$odd" --json 2>/dev/null | jq -r '.reviewers[] | select(.name == "gamma") | .cross_review_status')" \
    'an emptied handle map does not turn every judgment into one outside the fixture'
new_odd
cp -R -p -- "$odd/runs/$scored_run" "$odd/runs/copy"
expect_judge_refusal 'two runs the ledger cannot tell apart are refused' 'cannot tell their records apart' bench-score "$odd"
new_odd
same_minute="${scored_run:0:13}$(printf '%02d' $(( (10#${scored_run:13:2} + 1) % 60 )))${scored_run:15}"
cp -R -p -- "$odd/runs/$scored_run" "$odd/runs/$same_minute"
jq --arg timestamp "$same_minute" '.timestamp = $timestamp' "$fixture/runs/$scored_run/bench.json" >"$odd/runs/$same_minute/bench.json"
score_fixture "$odd" >"$suite_root/score-odd.txt" 2>/dev/null
assert_eq 2 "$(grep -Eo '^gamma [0-9]{4}-[0-9]{6}/rep-1' "$suite_root/score-odd.txt" | sort -u | wc -l | tr -d ' ')" \
    'two runs of one minute are told apart by the seconds'

# The reviews directory is recognised however the path to it is written.
ln -s "$reviews" "$suite_root/reviews-link"
for path in "$suite_root/./reviews/fixture" "$suite_root/reviews-link/fixture" "$suite_root/fixtures/../reviews/new/fixture" "/$reviews/fixture"; do
    expect_judge_refusal "${path#"$suite_root/"} is refused as inside the reviews directory" 'prune' bench-fixture "$path" --from "$run_dir"
done
assert_file_not_exists "$reviews/new" 'and no empty directory is left there'

# A source that lost a report numbers its records differently from its reviews.
lossy="$suite_root/lossy"
cp -R -p -- "$run_dir" "$lossy"
mv -- "$(find "$lossy" -maxdepth 1 -name '*-alpha.md' ! -name '*-cross-*')" "$suite_root/lost-report.md"
expect_judge_refusal 'a source without a primary review its cross-reviews were given is refused' 'cannot be told apart' \
    bench-fixture "$suite_root/fixtures/lossy" --from "$lossy"
lossy_manifest=$(find "$lossy" -name '*-manifest.json')
jq '.reporting.source_handles = false' "$lossy_manifest" >"$lossy_manifest.tmp" && mv -- "$lossy_manifest.tmp" "$lossy_manifest"
"$repo_root/bin/review-pr" --config "$config" bench-fixture "$suite_root/fixtures/lossy" --from "$lossy" >/dev/null 2>"$suite_root/err" \
    || { cat "$suite_root/err" >&2; fail 'one whose records go by their own ids still builds'; }

# Reviewers that together outgrow one command-line argument still build a fixture.
long="$suite_root/long"
cp -R -p -- "$run_dir" "$long"
long_manifest=$(find "$long" -name '*-manifest.json')
jq '.reviewer_labels = {alpha: ("a" * 80000), beta: ("b" * 80000)}' "$long_manifest" >"$long_manifest.tmp" && mv -- "$long_manifest.tmp" "$long_manifest"
"$repo_root/bin/review-pr" --config "$config" bench-fixture "$suite_root/fixtures/long/" --from "$long" >/dev/null 2>"$suite_root/err" \
    || { cat "$suite_root/err" >&2; fail 'reviewers larger together than one argument build a fixture'; }
assert_eq '80000 80000' "$(jq -r '[.golden[].label | length | tostring] | join(" ")' "$suite_root/fixtures/long/fixture.json")" \
    'reviewers larger together than one argument build a fixture'
assert_eq '' "$(find "$suite_root/fixtures/long" -name '.*.ndjson')" 'without the working files'

# Refusals.
expect_refusal() {
    local description=$1 pattern=$2 status
    shift 2
    set +e
    PATH="$offline_bin:$PATH" "$repo_root/bin/review-pr" --config "$config" "$@" >/dev/null 2>"$suite_root/err"
    status=$?
    set -e
    assert_eq 1 "$status" "$description"
    assert_file_contains "$suite_root/err" "$pattern" "${description}: the message says why"
}
expect_refusal 'bench needs a candidate' '--agent' bench "$fixture"
expect_refusal 'a golden reviewer is not its own candidate' 'golden reviewer' bench "$fixture" --agent alpha --dry-run
expect_refusal 'nor when --golden leaves it out' 'golden reviewer' bench "$fixture" --agent alpha --golden beta --dry-run
expect_refusal 'an unconfigured agent is refused' 'not configured' bench "$fixture" --agent delta --dry-run
expect_refusal 'an unknown golden reviewer is refused' 'no golden reviewer' bench "$fixture" --agent gamma --golden zeta --dry-run
expect_refusal 'existing output is never overwritten' 'overwrite' bench "$fixture" --agent gamma --output "$suite_root/bench-1"
expect_refusal 'bench takes no final phase' 'primary, cross, or all' bench "$fixture" --agent gamma --phase final
expect_refusal '--repeat belongs to bench' 'only valid for the bench' stats --repeat 2
expect_refusal '--repeat 1 is refused outside bench too' 'only valid for the bench' stats --repeat 1
expect_refusal '--from belongs to bench-fixture' 'only valid for the bench-fixture' bench "$fixture" --agent gamma --from "$run_dir"
missing_head="$suite_root/fixtures/missing-head"
cp -R -p -- "$fixture" "$missing_head"
for file in fixture.json repo-facts.json changed-lines.json; do
    jq '(.. | objects | select(has("head_sha")) | .head_sha) = "2222222222222222222222222222222222222222"' \
        "$fixture/$file" >"$missing_head/$file"
done
expect_refusal 'a head that is not in the checkout is refused, with the fetch to run' 'fetch origin 2222' \
    bench "$missing_head" --agent gamma --dry-run

printf 'Bench tests passed.\n'
