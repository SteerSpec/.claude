#!/usr/bin/env bash
# Writes a normalized snapshot of the SteerSpec org rulesets and the strspc-gate
# variables, so that a diff of two snapshots shows only real changes.
#
#   .github/scripts/rulesets-snapshot.sh [OUT_DIR]   (default: .github/rulesets)
#
# Run it by hand after an intended change to a ruleset or a gate variable, and
# open a PR with the result: the committed snapshot is what ruleset-drift.yml
# compares the live settings with. rulesets-drift.sh runs this same script into
# a temporary directory, so both sides of the comparison are normalized alike.
#
# Needs GH_TOKEN (or a gh login) that can read the org rulesets (organization
# administration: read) and the Actions variables of the gated repos and the
# org (variables: read, organization variables: read). An org owner's gh login
# can; in CI the steerspec-sync App token does.
#
# Writes:
#   org/<name>.json   each ruleset whose source is the org, from
#                     GET /orgs/{org}/rulesets/{id}
#   enterprise.json   the enterprise rulesets as the org's list shows them
#                     (name, target, enforcement): their bodies are not
#                     readable through the org endpoint, which returns 404
#   variables.json    the gate variables of the org and of every repo in the
#                     strspc-gate ruleset's repository_name.include

set -euo pipefail

ORG="${ORG:-SteerSpec}"
GATE="strspc-gate"

# The realm variables strspc-required.yml reads, as listed in its header in
# SteerSpec/.github. Only these decide what the gate runs; other STRSPC_*
# variables (STRSPC_PR_AUTO_APPROVE_*, ...) configure other workflows and are
# left out so that changes to them do not read as gate drift.
GATE_VARS='["STRSPC_RULES_PATH","STRSPC_CORE","STRSPC_REFS","STRSPC_REFS_ALLOW_STATE","STRSPC_REFS_EXCLUDE","STRSPC_CLI_VERSION","STRSPC_LINT","STRSPC_CHECK","STRSPC_REQUIRE_EVALUATOR","STRSPC_RELEASE_BRANCH"]'

root="$(git -C "$(dirname "$0")" rev-parse --show-toplevel)"
out="${1:-$root/.github/rulesets}"
mkdir -p "$out"

# Drops what changes without a change to the ruleset (ids, links, timestamps,
# the caller's own bypass right) and sorts the lists GitHub returns in no
# stable order. A missing bypass_actors key is an error, not an empty list:
# GitHub leaves it out for callers that cannot see it, and treating that as
# "no bypass actors" would hide exactly the change this check exists for.
normalize='
  def sorted: (. // []) | sort;
  if has("bypass_actors") | not then
    error("ruleset \(.name): no bypass_actors in the response; the token cannot read them")
  else . end
  | del(.id, .node_id, ._links, .created_at, .updated_at, .current_user_can_bypass)
  | if .conditions.ref_name then
      .conditions.ref_name.include |= sorted
      | .conditions.ref_name.exclude |= sorted
    else . end
  | if .conditions.repository_name then
      .conditions.repository_name.include |= sorted
      | .conditions.repository_name.exclude |= sorted
    else . end
  | .bypass_actors |= sort_by(.actor_type, (.actor_id // 0), .bypass_mode)
'

list="$(gh api --paginate "orgs/$ORG/rulesets" --jq '.[]' | jq -s '.')"
if [ "$(jq 'map(select(.source_type == "Organization")) | length' <<<"$list")" -eq 0 ]; then
  echo "error: no organization rulesets listed for $ORG; is the token allowed to read them?" >&2
  exit 1
fi

# Rebuild org/ from scratch, so a ruleset deleted in the org disappears here.
rm -rf "$out/org"
mkdir -p "$out/org"
jq -r '.[] | select(.source_type == "Organization") | "\(.id)\t\(.name)"' <<<"$list" |
  while IFS=$'\t' read -r id name; do
    case "$name" in
      */* | .* | "") echo "error: ruleset name not usable as a file name: '$name'" >&2; exit 1 ;;
    esac
    gh api "orgs/$ORG/rulesets/$id" | jq -S "$normalize" >"$out/org/$name.json"
  done

jq -S '[.[] | select(.source_type != "Organization")
        | {name, source_type, source, target, enforcement}] | sort_by(.name)' \
  <<<"$list" >"$out/enterprise.json"

gate_file="$out/org/$GATE.json"
if [ ! -f "$gate_file" ]; then
  echo "error: no $GATE ruleset in $ORG" >&2
  exit 1
fi
# The gate must list its repos by name; a pattern such as ~ALL cannot be turned
# into the repo list whose variables are read.
repos="$(jq -r '.conditions.repository_name.include // [] | .[]' "$gate_file")"
if grep -qE '^~|[*?]' <<<"$repos"; then
  echo "error: $GATE includes repos by pattern; list them by name" >&2
  exit 1
fi

repo_vars='{}'
repo_vis='{}'
while IFS= read -r repo; do
  [ -n "$repo" ] || continue
  # Which org variables reach a repo depends on its visibility (see below).
  vis="$(gh api "repos/$ORG/$repo" --jq .visibility)"
  repo_vis="$(jq --arg r "$repo" --arg v "$vis" '. + {($r): $v}' <<<"$repo_vis")"
  vars="$(gh api --paginate "repos/$ORG/$repo/actions/variables" --jq '.variables[]' |
    jq -s --argjson names "$GATE_VARS" \
      'map(select(.name as $n | $names | index($n))) | map({(.name): .value}) | add // {}')"
  repo_vars="$(jq --arg r "$repo" --argjson v "$vars" '. + {($r): $v}' <<<"$repo_vars")"
done <<<"$repos"

# Org-level gate variables apply to every repo in their scope that does not set
# its own, so an org-wide STRSPC_LINT=false would turn the gate off everywhere at
# once. Scope: visibility "all" reaches every repo, "private" the private and
# internal ones, "selected" the repos listed in selected_repositories.
org_vars="$(gh api --paginate "orgs/$ORG/actions/variables" --jq '.variables[]' |
  jq -s --argjson names "$GATE_VARS" 'map(select(.name as $n | $names | index($n)))')"
org_out="$(jq 'map({(.name): {value, visibility}}) | add // {}' <<<"$org_vars")"
for name in $(jq -r '.[] | select(.visibility == "selected") | .name' <<<"$org_vars"); do
  sel="$(gh api --paginate "orgs/$ORG/actions/variables/$name/repositories" --jq '.repositories[].name' |
    jq -R . | jq -s 'sort')"
  org_out="$(jq --arg n "$name" --argjson s "$sel" '.[$n].selected_repositories = $s' <<<"$org_out")"
done

jq -S -n --argjson org "$org_out" --argjson repos "$repo_vars" --argjson vis "$repo_vis" \
  '{org: $org, repos: $repos, repo_visibility: $vis}' >"$out/variables.json"

echo "snapshot written to $out" >&2
