# Evidence and reproducibility — `radoxv/embedded`

`tools/drift/run-drift.sh` allocates a fresh `.drift-work/run.*` directory per
invocation after validating the CLI and vendored bridge
(`tools/drift/bridges/drift_v/PROVENANCE.sha256`). Resolved views, the mutant
plan, proof shards, native output, toolchain/commit metadata, and exit code
remain there on success or failure. Do not mix shards across invocations.

For authenticated DRIFT CLI installation, use upstream release verification
(signature/provenance and trust root), then write the verified **executable**
SHA-256 as one hexadecimal digest in `tools/drift/cli.sha256`. This digest is
platform-specific; a trusted multi-platform runner needs an owner-managed
per-platform policy. Never derive the trusted digest from an unverified
download.

`bash tools/drift/run-drift.sh pilot` uses the ordinary local gate.
`bash tools/drift/run-drift.sh release` requests the explicit upstream release
phase. Neither establishes trusted workflow provenance or independently
observed acceptance by itself. Required domain receipts must be configured and
provided through upstream interfaces; missing evidence is a blocker, not a
waiver.

Contract approval status for `.drift/config.toml` and all 8 contracts in
`.drift/contracts/embedded-*.toml` (64 cases) is tracked via
`drift status .drift`. Never self-approve on the owner's behalf; run
`make drift-gate` locally only after owner review and explicit approval, and
verify `make bridge-provenance` before claiming gate validity. Protected
upstream CI workflows and owner-authenticated CLI digests
(`tools/drift/cli.sha256`) remain governed by [docs/governance.md](governance.md).
