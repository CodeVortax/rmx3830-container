# Contributing

This is a hardware-adjacent project with one target device. Two rules keep it
usable: **measurements beat assumptions**, and **nothing is marked done until
it has exited cleanly on the phone**.

## Before you change anything

Run the local checks — the same ones CI runs:

```sh
make check
```

That is: `sh -n` on every script, `shellcheck -s sh`, Python compile, YAML
parse, the validator's own negative tests, and profile schema validation.

Termux does not have `shellcheck`; `pkg install shellcheck` works on recent
Termux builds, otherwise skip that step locally and let CI run it.

## Changing the audit script

`bin/check_kernel.sh` is the project's measuring instrument. Treat a change to
it the way you would treat a change to a test harness:

- **A new hard requirement must be measurable.** If you add `hard: true` to a
  capability in the profile, add a matching key to `config/audit.schema.json`
  and to the `--json` writer, and add the mapping to `ci.yml`'s cross-check
  step. CI fails otherwise — that is deliberate: an unmeasurable hard
  requirement silently passes forever.
- **The human output and `--json` must agree.** Both read the same probe.
  Do not compute a value twice with different logic; a disagreement between
  the readable report and the machine report is the worst possible bug here.
- **Never test presence with a bare command substitution.** `if x=$(grep ...)`
  succeeds on empty output and reports a false OK. Use `grep -q` and capture the
  result separately. This bug was actually introduced and caught during
  development; see the comment at the binderfs check.
- **Booleans must be JSON booleans.** `bin/test_audit.py` asserts this,
  because 0/1 integers shipped once.
- **The JSON must stay valid.** Run `bin/validate.py config/audit.schema.json`
  on a real emission before pushing.

`make audittest` proves the harness catches these regressions: each of the bugs
above, reintroduced deliberately, makes it fail.

## Changing the tooling

The repository's checks are themselves tested. A checker that cannot fail is
worse than no checker:

- `bin/test_validate.py` proves the schema validator rejects bad profiles.
- `bin/test_audit.py` proves the audit cannot emit malformed JSON, integer
  booleans, unquoted strings, or a raw SELinux `0`.
- `bin/test_audit_report.py` proves committed device reports are checked for
  contradictions (`result: pass` with a failed requirement, a runner
  simulation presented as a measurement, a pass from a rootless run).
- `bin/checklinks.py` resolves doc links and anchors, so a renamed heading is
  a CI failure rather than a dead reference.
- `bin/yamlcheck.py` walks with `os.walk`, not `glob`: glob's `**` skips
  dot-directories, which is how `.github/workflows/` went unvalidated once.

## Changing a device profile

`config/devices/*.yml` is `expected` vs `measured`. When they disagree, the
measurement wins and `expected` gets corrected. Do not adjust the expected
value to make a test pass — that is how a profile stops describing reality.

Adding a new device means adding a profile that validates against
`config/profile.schema.json`, plus its audit JSON.

## Changing the validator

`bin/validate.py` implements a deliberately small draft-07 subset. It refuses
any keyword it does not implement (`check_keywords`) rather than ignoring it,
because a validator that silently skips half a schema reports false passes.

If you need a new keyword: implement it, add it to `SUPPORTED`, and add a case
to `bin/test_validate.py` proving both that it accepts valid input **and**
rejects invalid input. A keyword with only a positive test is untested.

## Documentation

Docs describe *why*, not just *what*. If you add a mitigation, name the
mechanism it defends against. If you remove a risk from `risks.md`, explain
what changed. "Solved" without a mechanism is not an edit.

## Commit messages

Subject line states the effect. Body states the evidence: what you ran, on
what device, and what it printed. For anything involving a real switch session,
include the phase from `docs/test-plan.md`.

## Safety

Anything that writes to `/data`, mounts, freezes a cgroup, or sends a signal to
a process tree gets reviewed against the invariants in
[architecture.md](docs/architecture.md#the-boot-sequence-phase-1-headless) before
merge. If a change cannot be tested without risking the host's `/data`, say so
in the PR and describe what you did instead.
