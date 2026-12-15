#!/usr/bin/env bash
# shellcheck disable=SC2034,SC2154 # Tests assign the sourced orchestrator's globals.
# The Copilot quota: GitHub reports a seat's monthly premium requests at
# copilot_internal/user, which review-pr reads through gh's own login, caches
# for a minute and, when quota.copilot asks for it, holds to a minimum. Copilot
# bills overage instead of stopping, so a quota that cannot be read counts as
# short.

set -euo pipefail

test_dir=$(cd -P -- "${BASH_SOURCE[0]%/*}" && pwd -P)
repo_root=$(cd -P -- "$test_dir/../.." && pwd -P)
source "$test_dir/lib/assert.sh"

export REVIEW_PR_LIBRARY_MODE=true
# shellcheck source=/dev/null
source "$repo_root/bin/review-pr" --
unset REVIEW_PR_LIBRARY_MODE

suite_root=$(portable_mktemp_dir review-pr-quota-copilot)
trap 'rm -rf -- "$suite_root"' EXIT
export XDG_CACHE_HOME="$suite_root/cache"
fake_bin="$suite_root/bin"
mkdir -p -- "$fake_bin"
original_path=$PATH

# A stand-in for gh: it records its arguments, one call per line, and prints
# the recorded answer to `gh api copilot_internal/user`. FAKE_GH_SLEEP makes it
# hang first, FAKE_GH_EXIT fail.
cat >"$fake_bin/gh" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$FAKE_GH_CALLS"
[[ -z "${FAKE_GH_SLEEP:-}" ]] || sleep "$FAKE_GH_SLEEP"
if [[ "$1 $2" == "api copilot_internal/user" && -f "$FAKE_GH_ANSWER" ]]; then
    cat "$FAKE_GH_ANSWER"
fi
exit "${FAKE_GH_EXIT:-0}"
FAKE
chmod +x "$fake_bin/gh"
export FAKE_GH_CALLS="$suite_root/calls"
export FAKE_GH_ANSWER="$suite_root/answer.json"
PATH="$fake_bin:$original_path"

# Writes the answer: a business seat with the given premium-request snapshot,
# or with none when it is empty.
answer() {
    local premium=$1
    jq -n --argjson premium "${premium:-null}" '{
        copilot_plan: "business", quota_reset_date: "2026-12-01",
        quota_reset_date_utc: "2026-12-01T00:00:00.000Z",
        quota_snapshots: ({chat: {unlimited: true, quota_id: "chat"}}
            + (if $premium == null then {} else {premium_interactions: $premium} end))}' >"$FAKE_GH_ANSWER"
}
premium() {
    local remaining=$1 entitlement=$2 percent=$3
    printf '{"quota_id":"premium_interactions","entitlement":%s,"remaining":%s,"quota_remaining":%s.4,"percent_remaining":%s,"unlimited":false,"overage_permitted":true,"overage_count":0}' \
        "$entitlement" "$remaining" "$remaining" "$percent"
}

fresh() {
    : >"$FAKE_GH_CALLS"
    rm -rf -- "$XDG_CACHE_HOME/review-pr"
}

calls() { grep -c . "$FAKE_GH_CALLS" || :; }

# Made-up figures in the shape GitHub answers with.
roomy=$(premium 120 300 40.0)
short=$(premium 21 300 7.3)

fresh
answer "$roomy"
quota=$(read_copilot_quota)
assert_eq 'premium|40|120|300|false|true' \
    "$(jq -r '.windows[0] | "\(.name)|\(.remaining_percent)|\(.remaining)|\(.entitlement)|\(.unlimited)|\(.overage_permitted)"' <<<"$quota")" \
    'the premium requests are read with their share and count left'
assert_eq 'copilot|business|true|1' "$(jq -r '"\(.provider)|\(.plan)|\(.available)|\(.windows | length)"' <<<"$quota")" \
    'with the plan, and only the premium requests as a window'
assert_eq '2026-12-01T00:00:00Z' "$(jq -r '.windows[0].reset_at' <<<"$quota")" 'and the reset as an instant'
assert_eq 'api copilot_internal/user' "$(head -n 1 "$FAKE_GH_CALLS")" 'through gh api, with gh'"'"'s own login'
read_copilot_quota >/dev/null
assert_eq 1 "$(calls)" 'a second reading within a minute comes from the cache'

fresh
answer "$short"
assert_eq 7 "$(read_copilot_quota | jq -r '.windows[0].remaining_percent')" 'a fractional share is rounded down'

fresh
answer '{"quota_id":"premium_interactions","unlimited":true,"overage_permitted":false}'
assert_eq 'true|null' "$(read_copilot_quota | jq -r '.windows[0] | "\(.unlimited)|\(.remaining_percent)"')" \
    'an unlimited seat has no share left to count'

fresh
answer ''
status=0; quota=$(read_copilot_quota) || status=$?
assert_eq '2|false' "${status}|$(jq -r '.available' <<<"$quota")" 'an answer without premium requests has a shape review-pr does not know'
assert_file_not_exists "$XDG_CACHE_HOME/review-pr/quota-copilot.json" 'and is not cached'

fresh
answer "$roomy"
status=0; quota=$(FAKE_GH_EXIT=1 read_copilot_quota) || status=$?
assert_eq '1|false' "${status}|$(jq -r '.available' <<<"$quota")" 'a failing gh call is unavailable'
assert_true 'and says so' grep -q 'gh' <<<"$(jq -r '.error' <<<"$quota")"

fresh
printf 'not json\n' >"$FAKE_GH_ANSWER"
status=0; read_copilot_quota >/dev/null || status=$?
assert_eq 2 "$status" 'an answer that is not JSON has an unknown shape'

fresh
answer "$roomy"
started=$EPOCHSECONDS
status=0; FAKE_GH_SLEEP=5 REVIEW_PR_QUOTA_TIMEOUT_SECONDS=1 read_copilot_quota >/dev/null || status=$?
assert_eq 1 "$status" 'a gh call that hangs is unavailable'
assert_true 'and is given up after the quota timeout' test "$((EPOCHSECONDS - started))" -le 3

# The policy. Off until quota.copilot asks for it; then a Copilot agent -- one
# whose model starts with github-copilot/ -- is held to the minimum. Unlike
# Codex and Claude, a quota that cannot be read is treated as short.
declare -A AGENT_TYPES=([pi-c]=pi [pi-d]=pi [pi-q]=pi [codex]=codex)
declare -A AGENT_MODELS=([pi-c]=github-copilot/mock-large [pi-d]=github-copilot/mock-small [pi-q]=other/mock-model [codex]=mock-codex)
declare -A AGENT_RUNNERS=()
declare -A AGENT_COMMANDS=()
REVIEW_AGENTS=(pi-c codex)
FINAL_SYNTHESIZER=codex
FALLBACK_SYNTHESIZER=""
FINALIZATION_MODEL=""
FALLBACK_MODEL=""
QUOTA_CODEX_MINIMUM=""
QUOTA_CLAUDE_MINIMUM=""

fresh
answer "$short"
QUOTA_COPILOT_MINIMUM=""
assert_true 'with no Copilot minimum configured the run is not checked' check_copilot_quota_before_run all
copilot_agents_short_of_quota cross-review pi-c codex 2>/dev/null
assert_eq '' "${COPILOT_QUOTA_SKIPPED_AGENTS[*]}" 'and nothing is set aside for a phase'
assert_eq 0 "$(calls)" 'and GitHub is not even asked'

QUOTA_COPILOT_MINIMUM='{"minimum_remaining_percent":10}'
assert_true 'a run with only a Copilot reviewer short of quota is not refused' check_copilot_quota_before_run all
skip_log=$(copilot_agents_short_of_quota cross-review pi-c pi-d pi-q codex 2>&1)
copilot_agents_short_of_quota cross-review pi-c pi-d pi-q codex 2>/dev/null
assert_eq 'pi-c pi-d' "${COPILOT_QUOTA_SKIPPED_AGENTS[*]}" \
    'Copilot reviewers are set aside for the phase, and an agent on another provider is not'
assert_true 'and the log says what is left, the minimum and that they are not started' \
    grep -q 'before the cross-review (premium requests: 7% left (21 of 300), below the 10% minimum, until 2026-12-01T00:00:00Z); not starting pi-c pi-d for it' <<<"$skip_log"
assert_eq 1 "$(calls)" 'the agents of a phase share one reading'

FINAL_SYNTHESIZER=pi-c
set +e
refusal=$( (check_copilot_quota_before_run all) 2>&1 )
refusal_status=$?
set -e
assert_eq 1 "$refusal_status" 'a run whose synthesizer is a Copilot agent short of quota is refused'
assert_true 'and the refusal says why' \
    grep -q 'Copilot quota is below quota.copilot: premium requests: 7% left (21 of 300), below the 10% minimum' <<<"$refusal"
FINAL_SYNTHESIZER=codex
FALLBACK_SYNTHESIZER=pi-d
set +e
( check_copilot_quota_before_run synthesizers ) >/dev/null 2>&1
refusal_status=$?
set -e
assert_eq 1 "$refusal_status" 'so is one whose fallback synthesizer is'
FALLBACK_MODEL=other/mock-model
assert_true 'unless the fallback runs on a model of another provider' check_copilot_quota_before_run synthesizers
FALLBACK_SYNTHESIZER=""
FALLBACK_MODEL=""

FINAL_SYNTHESIZER=codex
FINALIZATION_MODEL=github-copilot/mock-large
set +e
( check_copilot_quota_before_run synthesizers ) >/dev/null 2>&1
refusal_status=$?
set -e
assert_eq 0 "$refusal_status" 'finalization.model of a Codex synthesizer does not make it a Copilot agent'
FINALIZATION_MODEL=""

fresh
answer "$roomy"
QUOTA_COPILOT_MINIMUM='{"minimum_remaining_percent":10,"minimum_remaining":150}'
copilot_agents_short_of_quota primary pi-c 2>/dev/null
assert_eq 'pi-c' "${COPILOT_QUOTA_SKIPPED_AGENTS[*]}" 'a count below minimum_remaining is short even with the share above its minimum'
assert_true 'naming the count minimum' grep -q '120 premium requests left, below the minimum of 150' <<<"$COPILOT_QUOTA_SHORTFALL"
QUOTA_COPILOT_MINIMUM='{"minimum_remaining":100}'
copilot_agents_short_of_quota primary pi-c 2>/dev/null
assert_eq '' "${COPILOT_QUOTA_SKIPPED_AGENTS[*]}" 'a count above its minimum is enough'

fresh
answer '{"quota_id":"premium_interactions","unlimited":true}'
QUOTA_COPILOT_MINIMUM='{"minimum_remaining_percent":99,"minimum_remaining":1000}'
copilot_agents_short_of_quota primary pi-c 2>/dev/null
assert_eq '' "${COPILOT_QUOTA_SKIPPED_AGENTS[*]}" 'an unlimited seat is never short'

fresh
answer ''
QUOTA_COPILOT_MINIMUM='{"minimum_remaining_percent":10}'
skip_log=$(copilot_agents_short_of_quota primary pi-c codex 2>&1)
copilot_agents_short_of_quota primary pi-c codex 2>/dev/null
assert_eq 'pi-c' "${COPILOT_QUOTA_SKIPPED_AGENTS[*]}" 'a Copilot quota that cannot be read sets the Copilot reviewers aside'
assert_true 'and the log says it could not be read' grep -q 'quota could not be read' <<<"$skip_log"
FINAL_SYNTHESIZER=pi-c
set +e
refusal=$( (check_copilot_quota_before_run all) 2>&1 )
refusal_status=$?
set -e
assert_eq 1 "$refusal_status" 'and refuses a run with a Copilot synthesizer'
assert_true 'saying the quota could not be read' grep -q 'Copilot quota is below quota.copilot: quota could not be read' <<<"$refusal"

fresh
answer "$short"
final_status=0; run_final_synthesis "$suite_root/final-error.log" 2>/dev/null || final_status=$?
assert_eq 1 "$final_status" 'a Copilot synthesizer short of quota does not start the final'
assert_true 'and the failure reason says why' \
    grep -q '^Copilot quota below its minimum before the final synthesis: premium requests: 7% left' <<<"$FINAL_FAILURE_REASON"
comparison_status=0; run_comparison_synthesis "$suite_root/comparison-error.log" 2>/dev/null || comparison_status=$?
assert_eq 1 "$comparison_status" 'nor the standalone comparison'
assert_true 'whose failure reason says the same' \
    grep -q '^Copilot quota below its minimum before the standalone comparison: premium requests' <<<"$COMPARISON_FAILURE_REASON"
FINAL_SYNTHESIZER=codex

# `review-pr quota copilot` reads the seat of the gh login; `review-pr quota`
# stays Codex only.
checkout="$suite_root/checkout"
mkdir -p -- "$checkout"
config="$suite_root/config.json"
jq -n --arg checkout "$checkout" --arg reviews "$suite_root/reviews" '{
    agents: {
        "pi-c": {type: "pi", enabled: true, model: "github-copilot/mock-large"},
        "codex": {type: "codex", enabled: true}
    },
    reviewers: ["pi-c", "codex"],
    synthesizer: "codex",
    default_repository: "fixture",
    repositories: {fixture: {github: "Example/Repository", checkout: $checkout}},
    reviews_directory: $reviews,
    language: "EN"
}' >"$config"
quota_cli() { TZ=UTC "$repo_root/bin/review-pr" --config "$config" quota "$@"; }

fresh
answer "$roomy"
cli_status=0; table=$(quota_cli copilot) || cli_status=$?
assert_eq 0 "$cli_status" 'review-pr quota copilot exits 0 when the quota was read'
assert_eq $'Copilot (business)\n  premium        40% left (120 of 300)   resets Tue 01 Dec 00:00' "$table" \
    'and prints the premium requests with the count and the reset'
assert_eq 'copilot|40' "$(quota_cli copilot --json | jq -r '"\(.provider)|\(.windows[0].remaining_percent)"')" \
    'review-pr quota copilot --json prints the reading'

fresh
answer '{"quota_id":"premium_interactions","unlimited":true}'
assert_eq $'Copilot (business)\n  premium        unlimited' "$(quota_cli copilot)" 'an unlimited seat says so'

fresh
answer "$roomy"
cli_status=0; table=$(FAKE_GH_EXIT=1 quota_cli copilot) || cli_status=$?
assert_eq 1 "$cli_status" 'a quota that cannot be read makes it exit 1'
assert_true 'and says why' grep -q '^Copilot: quota unavailable (' <<<"$table"

fresh
quota_cli >/dev/null 2>&1 || :
quota_cli codex >/dev/null 2>&1 || :
assert_eq 0 "$(calls)" 'review-pr quota and quota codex never ask GitHub for Copilot'
assert_true 'a provider review-pr cannot read is refused, naming the three it can' \
    grep -q 'codex, claude or copilot' <<<"$(quota_cli gemini 2>&1 || :)"

PATH=$original_path

printf '%s assertions passed.\n' "$TEST_ASSERTIONS"
