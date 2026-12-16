#!/usr/bin/env bash
# Writes a normalized snapshot of the SteerSpec org and enterprise rulesets,
# the repos they apply to, and the strspc-gate variables, so that a diff of two
# snapshots shows only real changes.
#
#   .github/scripts/rulesets-snapshot.sh [OUT_DIR]   (default: .github/rulesets)
#
# Run it by hand after an intended change to a ruleset or a gate variable, and
# open a PR with the result: the committed snapshot is what ruleset-drift.yml
# compares the live settings with. rulesets-drift.sh runs this same script into
# a temporary directory, so both sides of the comparison are normalized alike.
#
# Reads everything through repo endpoints, which need only metadata read on
# each repo: GitHub offers no read-only permission for the org rulesets
# endpoints (they accept organization administration write, or an org
# "Rulesets" permission an App can't be granted read-only). The variables need
# variables read and organization variables read. An org owner's gh login can
# read all of it; in CI the steerspec-sync App token does.
#
# Bypass actors are NOT covered: the repo endpoints return bypass_actors as
# null, and no read-only permission exposes them. They are dropped from the
# snapshot whoever runs it, and need a manual check in the org settings.
#
# Writes:
#   org/<name>.json         each ruleset whose source is the org, and
#   enterprise/<name>.json  each one whose source is the enterprise, from
#                           GET /repos/{org}/{repo}/rulesets/{id} on a repo it
#                           applies to (repository_name conditions are not in
#                           that view; membership.json stands in for them)
#   membership.json         for each of those rulesets, the repos it applies
#                           to, from GET /repos/{org}/{repo}/rulesets
#                           ?includes_parents=true on every repo of the org
#   variables.json          the gate variables of the org and of every repo
#                           strspc-gate applies to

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
# the caller's own bypass right) and bypass_actors, which only some callers
# can see, so the snapshot is the same whoever takes it. Sorts the ref lists
# GitHub returns in no stable order.
normalize='
  def sorted: (. // []) | sort;
  del(.id, .node_id, ._links, .created_at, .updated_at, .current_user_can_bypass, .bypass_actors)
  | if .conditions.ref_name then
      .conditions.ref_name.include |= sorted
      | .conditions.ref_name.exclude |= sorted
    else . end
'

# Every repo of the org, archived ones included: rulesets still apply to them.
repo_list="$(gh api --paginate "orgs/$ORG/repos?per_page=100" --jq '.[] | {name, visibility}' | jq -s 'sort_by(.name)')"
if [ "$(jq length <<<"$repo_list")" -eq 0 ]; then
  echo "error: no repos listed for $ORG; is the token allowed to read them?" >&2
  exit 1
fi
# The list holds only the repos the token can see, so a token scoped to some
# repos would quietly narrow the check. Public repos can be counted
# independently; private and internal ones can't without org administration,
# and rely on the App being installed on all repositories.
public_seen="$(jq 'map(select(.visibility == "public")) | length' <<<"$repo_list")"
public_org="$(gh api "orgs/$ORG" --jq .public_repos)"
if [ "$public_seen" -ne "$public_org" ]; then
  echo "error: the token sees $public_seen public repos of $ORG, the org has $public_org; is the App installed on all repositories?" >&2
  exit 1
fi

# Which org and enterprise rulesets apply to which repo. Repo-level rulesets
# are each repo's own business and left out.
applied='[]'
while IFS= read -r repo; do
  rs="$(gh api --paginate "repos/$ORG/$repo/rulesets?includes_parents=true&per_page=100" --jq '.[]' |
    jq -s --arg r "$repo" 'map(select(.source_type == "Organization" or .source_type == "Enterprise")
                               | {id, name, source_type, repo: $r})')"
  applied="$(jq --argjson a "$rs" '. + $a' <<<"$applied")"
done < <(jq -r '.[].name' <<<"$repo_list")

if [ "$(jq 'map(select(.source_type == "Organization")) | length' <<<"$applied")" -eq 0 ]; then
  echo "error: no organization ruleset applies to any repo of $ORG; is the token allowed to read them?" >&2
  exit 1
fi

# Rebuild org/ and enterprise/ from scratch, so a ruleset deleted upstream
# disappears here.
rm -rf "$out/org" "$out/enterprise" "$out/enterprise.json"
mkdir -p "$out/org" "$out/enterprise"
jq -r 'group_by(.id)[] | (map(.repo) | sort | first) as $r | first
       | "\(.id)\t\(.source_type)\t\(.name)\t\($r)"' <<<"$applied" |
  while IFS=$'\t' read -r id type name repo; do
    case "$name" in
      */* | .* | "") echo "error: ruleset name not usable as a file name: '$name'" >&2; exit 1 ;;
    esac
    case "$type" in
      Organization) dir=org ;;
      *) dir=enterprise ;;
    esac
    if [ -e "$out/$dir/$name.json" ]; then
      echo "error: two $type rulesets named '$name'" >&2
      exit 1
    fi
    gh api "repos/$ORG/$repo/rulesets/$id" | jq -S "$normalize" >"$out/$dir/$name.json"
  done

jq -S 'def members($t): map(select(.source_type == $t))
         | group_by(.name) | map({(.[0].name): (map(.repo) | sort)}) | add // {};
       {org: members("Organization"), enterprise: members("Enterprise")}' \
  <<<"$applied" >"$out/membership.json"

# The gate's repos are the ones it applies to. A missing gate is reported by
# rulesets-drift.sh as drift, not as an error here, so a disabled or deleted
# gate opens the issue instead of only failing the run.
repos="$(jq -r --arg g "$GATE" '.org[$g] // [] | .[]' "$out/membership.json")"
if [ -z "$repos" ]; then
  echo "warning: $GATE applies to no repo of $ORG" >&2
fi

repo_vars='{}'
repo_vis='{}'
while IFS= read -r repo; do
  [ -n "$repo" ] || continue
  # Which org variables reach a repo depends on its visibility (see below).
  vis="$(jq -r --arg r "$repo" '.[] | select(.name == $r) | .visibility' <<<"$repo_list")"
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
