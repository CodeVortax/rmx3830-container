# Minimal Makefile. Every target runs on a phone in Termux and on a Linux
# runner; anything that cannot is marked "(needs device)" and does not run
# from `make check`.

SHELL := /bin/sh

SCRIPTS := $(wildcard bin/*.sh)
PY      := $(wildcard bin/*.py)
PROFILES := $(wildcard config/devices/*.yml)

.PHONY: help check syntax shellcheck pycompile yaml validate selftest links \
        audit device-check clean audittest reporttest guardtest keytest

help:
	@echo "targets:"
	@echo "  check        everything CI runs (syntax, lint, schemas, self-tests, links)"
	@echo "  syntax       sh -n on every script"
	@echo "  shellcheck   shellcheck -s sh (skipped if not installed)"
	@echo "  pycompile    python -m compileall"
	@echo "  yaml         parse every .yml"
	@echo "  validate     validate profiles against their schema"
	@echo "  selftest     prove the validator can reject bad input"
	@echo "  audittest    prove the audit cannot emit malformed/misleading JSON"
	@echo "  reporttest   prove committed device reports are checked for lies"
	@echo "  guardtest    prove the /data bind guards refuse what they must"
	@echo "  keytest      prove the volume-key hold fires exactly once"
	@echo "  links        check relative doc links and anchors"
	@echo "  audit        (needs device) run the audit on the phone, emit JSON"
	@echo "  device-check (needs device) confirm the phone still has a running framework"
	@echo "  clean        remove build/test scratch"

check: syntax pycompile yaml shellcheck selftest audittest reporttest guardtest keytest validate links buildcheck
	@echo
	@echo "check: PASS"

links:
	@python3 bin/checklinks.py

buildcheck:
	@bin/build.sh --check

audittest:
	@python3 bin/test_audit.py

reporttest:
	@python3 bin/test_audit_report.py

guardtest:
	@sh bin/test_guards.sh

keytest:
	@python3 bin/test_keywatcher.py

syntax:
	@for f in $(SCRIPTS); do sh -n "$$f" && echo "  syntax ok: $$f"; done

shellcheck:
	@if command -v shellcheck >/dev/null 2>&1; then \
	    shellcheck -s sh -x $(SCRIPTS) && echo "  shellcheck ok"; \
	else \
	    echo "  shellcheck: not installed (CI runs it; skipping locally)"; \
	fi

pycompile:
	@python3 -m compileall -q bin/ && echo "  python ok"
	@rm -rf bin/__pycache__

yaml:
	@python3 bin/yamlcheck.py

selftest:
	@python3 bin/test_validate.py

validate:
	@python3 bin/validate.py config/profile.schema.json $(PROFILES)

# (needs device) - run from a host with adb, or copy the script to the phone.
audit:
	@echo "pushing audit script..."
	@adb push bin/check_kernel.sh /data/local/tmp/ >/dev/null
	@echo "running (read-only)..."
	@adb shell su -c 'OUT=/data/local/tmp/oneos-audit sh /data/local/tmp/check_kernel.sh --json' \
	    > audit.txt 2>&1 || true
	@sed -n '/>>>JSON-BEGIN/,/>>>JSON-END/p' audit.txt \
	    | sed '1d;$$d' > audit.json
	@python3 bin/validate.py config/audit.schema.json audit.json
	@echo "wrote audit.txt and audit.json"

# (needs device) - one-line health check that the phone is still sane.
device-check:
	@adb shell 'getprop init.svc.zygote; getprop init.svc.surfaceflinger; \
	            df -h /data | tail -1'

clean:
	@rm -rf .tmp bin/__pycache__
	@echo "  cleaned"
