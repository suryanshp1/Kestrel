## Summary

<!-- Briefly describe what this PR changes and why. -->

## Type of Change

- [ ] Bug fix
- [ ] Feature
- [ ] Security hardening
- [ ] Performance improvement
- [ ] Documentation / tooling
- [ ] Refactor

## Verification

- [ ] `make test` passes (Rust workspace + Swift Testing + isolated OWASP red-team)
- [ ] No hardcoded local paths, secrets, or outbound telemetry added
- [ ] If `kestrel_core.h` / `ffi.rs` changed, both sides and bridge tests are updated
- [ ] Updated `CHANGELOG.md` under `[Unreleased]` (for user-visible changes)

<!-- Paste relevant test/benchmark output or screenshots for UI changes. -->

## Security Impact

<!-- Note any impact on CaMeL boundaries, url_guard, DLP proxy, Keychain autofill, MCP/BiDi auth, entitlements, or vault format. Write "None" if not applicable. -->
