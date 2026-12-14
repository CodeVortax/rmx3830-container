## What this changes

<!-- One paragraph. What effect does it have? -->

## Evidence

<!--
This project runs on hardware, so claims need evidence. Fill in what applies.
-->

- [ ] `make check` passes locally
- [ ] Ran on device (model / kernel / root provider):
- [ ] If this touches the audit: pasted a real `--json` emission and validated
      it with `bin/validate.py config/audit.schema.json`
- [ ] If this touches a profile: corrected `expected` from `measured`, not the
      other way round

## Safety review

<!--
Any change that mounts, writes to /data, freezes a cgroup, or signals a
process tree gets checked against the invariants in docs/architecture.md.
-->

- [ ] Does not bind all of `/data` into a guest (must be a subdirectory)
- [ ] Does not `rm` a path that could be a live mountpoint
- [ ] Does not signal a process tree that is not in its own PID namespace
- [ ] N/A — docs / CI / schema only

## Checklist

- [ ] A new hard requirement (if any) has a matching key in
      `config/audit.schema.json` **and** `check_kernel.sh --json` **and** the
      `ci.yml` cross-check mapping
- [ ] A new validator keyword (if any) has both a positive and a negative test
      in `bin/test_validate.py`
- [ ] The human report and the `--json` output still agree
- [ ] `docs/` updated if behaviour changed, not just code
