#!/usr/bin/env bash
# Compares the live org rulesets and strspc-gate variables with the committed
# snapshot in .github/rulesets/ and writes a Markdown report of the differences.
#
#   .github/scripts/rulesets-drift.sh [REPORT_FILE]   (default: stdout)
#
# Exit status: 0 when live matches the snapshot, 3 when it does not (the
# report says how), anything else when the check itself failed. A failed fetch
# never reads as "no drift": the live side comes from rulesets-snapshot.sh,
# which stops on the first error.
#
# SNAPSHOT_DIR overrides the snapshot to compare with (default
# .github/rulesets). LIVE_DIR, for tests, replaces the live fetch with a
# directory laid out like a snapshot.

set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
root="$(git -C "$here" rev-parse --show-toplevel)"
snap="${SNAPSHOT_DIR:-$root/.github/rulesets}"
report="${1:-/dev/stdout}"

GATE="strspc-gate"
GATE_PATH=".github/workflows/strspc-required.yml"
GATE_REF="refs/tags/v1"
# SteerSpec/.github, which holds strspc-required.yml. Checked by id because the
# ruleset names the repo only by id.
GATE_REPO_ID=1187818478

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/snapshot" "$work/live"
cp -R "$snap/." "$work/snapshot/"
rm -f "$work/snapshot/README.md"
if [ -n "${LIVE_DIR:-}" ]; then
  # Test hook: compare with a prepared directory instead of the live org.
  cp -R "$LIVE_DIR/." "$work/live/"
else
  "$here/rulesets-snapshot.sh" "$work/live"
fi

# One JSON document per side: {org: {name: ruleset}, enterprise: [...], variables: {...}}.
load() {
  local dir="$1" org='{}' f
  for f in "$dir"/org/*.json; do
    [ -e "$f" ] || continue
    org="$(jq --arg n "$(basename "$f" .json)" --slurpfile r "$f" '. + {($n): $r[0]}' <<<"$org")"
  done
  jq -n --argjson org "$org" \
    --slurpfile ent "$dir/enterprise.json" \
    --slurpfile vars "$dir/variables.json" \
    '{org: $org, enterprise: $ent[0], variables: $vars[0]}'
}
load "$work/snapshot" >"$work/snapshot.json"
load "$work/live" >"$work/live.json"

# Each finding is one Markdown bullet. Absolute rules (enforcement active, the
# gate pinned to v1) are reported even when the snapshot agrees with live, so a
# snapshot that recorded a bad state cannot make it pass.
jq -r -n \
  --slurpfile s "$work/snapshot.json" --slurpfile l "$work/live.json" \
  --arg gate "$GATE" --arg gate_path "$GATE_PATH" --arg gate_ref "$GATE_REF" \
  --argjson gate_repo_id "$GATE_REPO_ID" '
  $s[0] as $s | $l[0] as $l
  | def actors: [.bypass_actors[]? | {actor_type, actor_id, bypass_mode}];
    def actor_str: "\(.actor_type)\(if .actor_id then " \(.actor_id)" else "" end) (\(.bypass_mode))";
    def wfs: [.rules[]? | select(.type == "workflows") | .parameters.workflows[]?];
    def common($a; $b): ($a | keys) - (($a | keys) - ($b | keys));
    def flatvars: [(.org | to_entries[] | {scope: "org", name: .key, value: .value}),
                   (.repos | to_entries[] | .key as $r | .value | to_entries[]
                    | {scope: $r, name: .key, value: .value})];
    def show: if type == "object" then tojson else . end;
    def is_false: (if type == "object" then .value else . end) | ascii_downcase == "false";
    ($s.org) as $so | ($l.org) as $lo
  | [
      # Rulesets added or removed in the org
      ((($lo | keys) - ($so | keys))[] | "Ruleset added: `\(.)`"),
      ((($so | keys) - ($lo | keys))[] | "Ruleset removed: `\(.)`"),

      # Rulesets whose normalized body changed
      (common($so; $lo)[] | select($so[.] != $lo[.]) | "Ruleset changed: `\(.)` (see the diff below)"),

      # Enforcement no longer active
      ($lo | to_entries[] | select(.value.enforcement != "active")
        | "Enforcement of `\(.key)` is `\(.value.enforcement)`, not `active`"),
      ($l.enterprise[] | select(.enforcement != "active")
        | "Enforcement of enterprise ruleset `\(.name)` is `\(.enforcement)`, not `active`"),

      # Enterprise rulesets added, removed or changed
      ((($l.enterprise | map(.name)) - ($s.enterprise | map(.name)))[] | "Enterprise ruleset added: `\(.)`"),
      ((($s.enterprise | map(.name)) - ($l.enterprise | map(.name)))[] | "Enterprise ruleset removed: `\(.)`"),
      ($l.enterprise[] as $e | $s.enterprise[] | select(.name == $e.name and . != $e)
        | "Enterprise ruleset changed: `\(.name)`"),

      # New bypass actors on an existing ruleset
      (common($so; $lo)[] as $n
        | (($lo[$n] | actors) - ($so[$n] | actors))[]
        | "New bypass actor on `\($n)`: \(actor_str)"),

      # Repos entering or leaving the gate
      (if $lo[$gate] == null then "`\($gate)` ruleset is missing" else
        ($lo[$gate].conditions.repository_name // {}) as $lc
        | ($so[$gate].conditions.repository_name // {}) as $sc
        | ((($lc.include // []) - ($sc.include // []))[] | "Repo entered `\($gate)`: `\(.)`"),
          ((($sc.include // []) - ($lc.include // []))[] | "Repo left `\($gate)`: `\(.)`"),
          ((($lc.exclude // []) - ($sc.exclude // []))[] | "Repo excluded from `\($gate)`: `\(.)`"),
          ((($sc.exclude // []) - ($lc.exclude // []))[] | "Repo no longer excluded from `\($gate)`: `\(.)`")
      end),

      # The gate workflow: path and ref are fixed; any other change to it is reported too
      (if $lo[$gate] == null then empty else
        ($lo[$gate] | wfs) as $lw
        | if ($lw | length) == 0 then "`\($gate)` has no `workflows` rule"
          else
            ($lw[] | select(.ref != $gate_ref) | "`\($gate)` runs its workflow at `\(.ref)`, not `\($gate_ref)`"),
            ($lw[] | select(.path != $gate_path) | "`\($gate)` runs `\(.path)`, not `\($gate_path)`"),
            ($lw[] | select(.repository_id != $gate_repo_id)
              | "`\($gate)` runs its workflow from repository id `\(.repository_id)`, not SteerSpec/.github (`\($gate_repo_id)`)"),
            (if $so[$gate] != null and ($so[$gate] | wfs) != $lw
             then "`\($gate)` workflows rule changed: \(($so[$gate] | wfs) | tojson) → \($lw | tojson)"
             else empty end)
          end
      end),

      # Gate variables added, removed or changed
      (($s.variables | flatvars) as $sv | ($l.variables | flatvars) as $lv
        | ($lv[] as $x
            | ([$sv[] | select(.scope == $x.scope and .name == $x.name)] | first) as $y
            | if $y == null then "Variable added: `\($x.scope)` `\($x.name)` = `\($x.value | show)`"
              elif $y.value != $x.value then "Variable changed: `\($x.scope)` `\($x.name)`: `\($y.value | show)` → `\($x.value | show)`"
              else empty end),
          ($sv[] as $y
            | select([$lv[] | select(.scope == $y.scope and .name == $y.name)] | length == 0)
            | "Variable removed: `\($y.scope)` `\($y.name)` (was `\($y.value | show)`)")),

      # Explicit opt-outs that the snapshot does not hold
      (($s.variables | flatvars) as $sv
        | $l.variables | flatvars | .[]
        | select((.name == "STRSPC_LINT" or .name == "STRSPC_CHECK") and (.value | is_false))
        | . as $x
        | select([$sv[] | select(. == $x)] | length == 0)
        | "New opt-out: `\(.scope)` sets `\(.name)=false`")
    ]
  | unique | .[] | "- " + .
' >"$work/findings.md"

# Opt-outs in force, whether or not they are new: listed so the issue shows
# which repos the gate does not actually check. A repo with both jobs off and
# STRSPC_REFS unset is not gated at all (see strspc-required.yml).
jq -r -n --slurpfile l "$work/live.json" --arg gate "$GATE" '
  $l[0] as $l
  | def reaches($r; $v):
      if $v == null then false
      elif $v.visibility == "all" then true
      elif $v.visibility == "private" then ($l.variables.repo_visibility[$r] // "public") != "public"
      elif $v.visibility == "selected" then (($v.selected_repositories // []) | index($r)) != null
      else false end;
    def val($r; $n):
      $l.variables.repos[$r][$n]
      // (if reaches($r; $l.variables.org[$n]) then $l.variables.org[$n].value else null end)
      // "";
    ($l.org[$gate].conditions.repository_name.include // [])[]
  | . as $r
  | [ (if (val($r; "STRSPC_LINT") | ascii_downcase) == "false" then "STRSPC_LINT=false" else empty end),
      (if (val($r; "STRSPC_CHECK") | ascii_downcase) == "false" then "STRSPC_CHECK=false" else empty end) ] as $o
  | select($o | length > 0)
  | "- `\($r)`: \($o | join(", "))"
    + (if ($o | length) == 2 and (val($r; "STRSPC_REFS") | ascii_downcase) != "true"
       then ": not gated at all" else "" end)
' >"$work/optouts.md"

# diff exits 0 when the trees match, 1 when they differ, and more than 1 when
# it could not compare them: that is an error, never a clean result.
diff_rc=0
(cd "$work" && diff -ru snapshot live >diff.txt) || diff_rc=$?
if [ "$diff_rc" -gt 1 ]; then
  echo "error: diff could not compare the snapshot with live (exit $diff_rc)" >&2
  exit 1
fi

if [ ! -s "$work/findings.md" ] && [ "$diff_rc" -eq 0 ]; then
  echo "No drift: live org rulesets and gate variables match the snapshot." >"$report"
  exit 0
fi

# Anything the named checks missed still shows up in the diff; say so rather
# than reporting drift with no finding.
if [ ! -s "$work/findings.md" ]; then
  echo "- Live settings differ from the snapshot in a way no named check covers (see the diff below)" >"$work/findings.md"
fi

# The issue body is limited to 65536 characters. The diff is capped first, as
# the largest part; the whole report is capped below.
max_diff=50000
{
  echo "## Ruleset drift"
  echo
  echo "The live org rulesets or strspc-gate variables differ from the snapshot in \`.github/rulesets/\`."
  echo
  echo "### Findings"
  echo
  cat "$work/findings.md"
  if [ -s "$work/optouts.md" ]; then
    echo
    echo "### Opt-outs in force"
    echo
    cat "$work/optouts.md"
  fi
  echo
  echo "<details><summary>Diff (snapshot → live)</summary>"
  echo
  echo '```diff'
  if [ "$(wc -c <"$work/diff.txt")" -gt "$max_diff" ]; then
    head -c "$max_diff" "$work/diff.txt"
    echo
    echo "... (truncated)"
  else
    cat "$work/diff.txt"
  fi
  echo '```'
  echo
  echo "</details>"
  echo
  echo "If the change was intended, run \`.github/scripts/rulesets-snapshot.sh\` and open a PR with the result. Otherwise undo it in the org settings."
} >"$work/report.md"

# Cap the whole report, cutting at a line boundary so no character is split,
# then close any code fence or <details> block the cut left open. Bytes are
# counted, which is never less than characters, and the budget leaves room for
# the closing lines and the run link the workflow appends.
max_report=60000
if [ "$(wc -c <"$work/report.md")" -gt "$max_report" ]; then
  LC_ALL=C awk -v max="$max_report" '{ n += length($0) + 1; if (n > max) exit; print }' \
    "$work/report.md" >"$work/cut.md"
  {
    cat "$work/cut.md"
    if [ $(( $(grep -c '^```' "$work/cut.md" || true) % 2 )) -eq 1 ]; then echo '```'; fi
    if grep -q '^<details>' "$work/cut.md" && ! grep -q '^</details>' "$work/cut.md"; then
      echo; echo "</details>"
    fi
    echo
    echo "**Report truncated:** it was over $max_report bytes. Run \`.github/scripts/rulesets-drift.sh\` locally for the full report."
  } >"$report"
else
  cat "$work/report.md" >"$report"
fi
exit 3
