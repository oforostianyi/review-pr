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
expect_refusal 'an unconfigured agent is refused' 'not configured' bench "$fixture" --agent delta --dry-run
expect_refusal 'an unknown golden reviewer is refused' 'no golden reviewer' bench "$fixture" --agent gamma --golden zeta --dry-run
expect_refusal 'existing output is never overwritten' 'overwrite' bench "$fixture" --agent gamma --output "$suite_root/bench-1"
expect_refusal 'bench takes no final phase' 'primary, cross, or all' bench "$fixture" --agent gamma --phase final
expect_refusal '--repeat belongs to bench' 'only valid for the bench' stats --repeat 2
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
