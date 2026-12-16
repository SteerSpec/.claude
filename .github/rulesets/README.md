# Org ruleset snapshot

What the SteerSpec org and enterprise rulesets, the repos they apply to, and the strspc-gate variables should be. `ruleset-drift.yml` compares the live settings with these files every week, and opens a `ruleset-drift` issue when they differ.

Every file here is written by `.github/scripts/rulesets-snapshot.sh`. Don't edit them by hand. After an intended change in the org settings, run the script with a `gh` login that can read every repo of the org and its Actions variables, and open a PR with the result:

```sh
.github/scripts/rulesets-snapshot.sh
```

| File | Content |
|------|---------|
| `org/<name>.json` | Each org-sourced ruleset as a repo it applies to shows it (`GET /repos/{org}/{repo}/rulesets/{id}`), with ids, links, timestamps, `current_user_can_bypass` and `bypass_actors` dropped, and ref lists sorted |
| `enterprise/<name>.json` | The same for each enterprise-sourced ruleset |
| `membership.json` | For each org and enterprise ruleset, the repos it applies to; this stands in for the `repository_name` condition, which the repo view leaves out |
| `variables.json` | The realm variables `strspc-required.yml` reads, set on the org or on a repo `strspc-gate` applies to |

**Not covered: bypass actors.** The rulesets are read through repo endpoints, because the org endpoints accept only Organization administration write (or an org Rulesets permission that can't be granted read-only). The repo endpoints return `bypass_actors` as null, so a new bypass actor does not show up here. Check the bypass list of each org ruleset by hand in the org settings.

Some checks are absolute, so they are reported even when this snapshot agrees with live:
- every ruleset's enforcement is `active`;
- `strspc-gate` runs `.github/workflows/strspc-required.yml` at `refs/tags/v1`, from SteerSpec/.github.

Explicit `STRSPC_LINT`/`STRSPC_CHECK=false` opt-outs are reported as drift when they are new. The ones recorded here are listed in every drift issue, under "Opt-outs in force".
