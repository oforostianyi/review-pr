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
assert_eq 'alpha:F-001' "$(jq -r '.r01.source_id' "$output/handles.json")" 'handles.json turns a handle back into its record'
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

# A dry run writes the prompts and leaves the checkout alone.
git -C "$checkout" switch --quiet main
PATH="$offline_bin:$PATH" "$repo_root/bin/review-pr" --config "$config" bench "$fixture" --agent gamma --dry-run \
    --output "$suite_root/bench-dry" >/dev/null 2>&1
assert_file_exists "$suite_root/bench-dry/gamma/rep-1/bench-cross-gamma-prompt.txt" '--dry-run writes the prompts'
assert_file_not_exists "$suite_root/bench-dry/gamma/rep-1/bench-gamma.md" 'and starts no agent'
assert_eq 'prompt-only' "$(jq -r '.results[0].primary.status' "$suite_root/bench-dry/bench.json")" 'and says so'
assert_eq "$(git -C "$checkout" rev-parse main)" "$(git -C "$checkout" rev-parse HEAD)" 'and does not switch the checkout'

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
