# Release checklist — `radoxv/embedded`

1. Verify pinned compiler baseline (`.v-version`, `tools/v-commit`), pinned
   runtime dependencies in `.github/workflows/ci.yml` (`v_deps`), and DRIFT
   pins (`tools/drift/cli-version`, `tools/drift/revision`). Run
   `V_C_ERROR_BUG_REPORT_DISABLED=1 make check` and confirm native CI passes on
   both Linux and Windows (`ci / ci-gate`).
2. Confirm explicit owner approval on `.drift/config.toml` and all 8 contracts
   in `.drift/contracts/embedded-*.toml` (`drift status .drift`), then verify
   `make drift-gate` and `make drift-sweep` (and
   `bash tools/drift/run-drift.sh release` where authenticated CLI digest
   `tools/drift/cli.sha256` is provisioned).
3. Review API compatibility, `v.mod` / `embedded.v` `pub const version` parity,
   and `CHANGELOG.md`. Confirm documentation honestly states non-hard-RT,
   non-safety-supervisor, non-atomic-flash, and host-vs-MCU allocation limits.
4. Apply repository hardening:
   `tools/harden-github-repo.sh --repo radoxv/embedded --ci-check "ci / ci-gate" --topics "vlang,library,gc-none,embedded,hal,rtos" --discussions`.
5. Run `make package` and verify the archive with `sha256sum -c SHA256SUMS`
   from `.build/dist`, run an [Assertide](https://github.com/rad-ox/assertide)
   evidence-bound check over HEAD CI/DRIFT/Countergreen receipts, then create
   the annotated release tag (`vX.Y.Z`) and verify that
   [`.github/workflows/release.yml`](../.github/workflows/release.yml)
   publishes the GitHub Release assets and SLSA provenance attestation.
