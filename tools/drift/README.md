# DRIFT tooling for `radoxv/embedded`

This directory holds the pinned DRIFT metadata (`cli-version`, `revision`),
the vendored MIT V bridge (`bridges/drift_v/` + `PROVENANCE.sha256`), the
bridge test suites (`tests/embedded_*_drift_test.v`), and the local/PR runners
(`run-drift.sh`, `run-pr-tests.sh`).

Normative area configuration, typed profile (`embedded-api@1`), and contracts
live under `.drift/`. Never self-approve `.drift/config.toml` or contracts on
the owner's behalf, and never hand-edit `[approval]` or generated event files.
