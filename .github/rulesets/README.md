# Org ruleset snapshot

What the SteerSpec org rulesets and the strspc-gate variables should be. `ruleset-drift.yml` compares the live settings with these files every week, and opens a `ruleset-drift` issue when they differ.

Every file here is written by `.github/scripts/rulesets-snapshot.sh`. Don't edit them by hand. After an intended change in the org settings, run the script with an org owner's `gh` login and open a PR with the result:

```sh
.github/scripts/rulesets-snapshot.sh
```

| File | Content |
|------|---------|
| `org/<name>.json` | Each org-sourced ruleset, with ids, links, timestamps and `current_user_can_bypass` dropped, and condition lists and bypass actors sorted |
| `enterprise.json` | The enterprise rulesets as the org's list shows them (name, target, enforcement); their bodies can't be read through the org endpoint |
| `variables.json` | The realm variables `strspc-required.yml` reads, set on the org or on a repo in `strspc-gate`'s `repository_name.include` |

Some checks are absolute, so they are reported even when this snapshot agrees with live:
- every ruleset's enforcement is `active`;
- `strspc-gate` runs `.github/workflows/strspc-required.yml` at `refs/tags/v1`.

Explicit `STRSPC_LINT`/`STRSPC_CHECK=false` opt-outs are reported as drift when they are new. The ones recorded here are listed in every drift issue, under "Opt-outs in force".
