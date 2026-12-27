# Security Policy

Security is a core design constraint of Kestrel — especially at the boundary between untrusted web content, local AI agents, user credentials, and system WebKit.

## Supported Versions

| Version | Supported |
| --- | :---: |
| `0.1.x` | Yes |
| `< 0.1.0` | No |

## Reporting a Vulnerability

**Please do not report security vulnerabilities through public GitHub issues, discussions, or pull requests.**

Report privately using **GitHub Private Vulnerability Reporting** (`Security` → `Report a vulnerability` on this repository).

Please include:

- Affected component (e.g., `kestrel-core::camel`, `kestrel-core::proxy`, `kestrel-cli::mcp`, `kestrel-cli::bidi`, `KestrelApp`)
- Version/commit hash and macOS version
- Minimal reproduction steps or proof of concept
- Impact assessment (e.g., OWASP ASI01–ASI10 category if applicable)

### Response Targets

- **Initial acknowledgment:** within 72 hours
- **Triage & severity assessment:** within 7 days
- **Fix & coordinated disclosure:** best effort based on severity (critical sandbox/auth bypasses prioritized immediately)

Please give maintainers a reasonable window to ship a fix before public disclosure.

## High-Priority Security Scope

Reports targeting any of the following are especially valuable:

- **CaMeL / Prompt Injection Bypasses:** Escaping Privileged/Quarantined dual-LLM boundaries, taint stripping, or deterministic HITL approval gates (`kestrel-core::camel`, `camel_pipeline`, `ApprovalSheet`).
- **SSRF & URL Guard Bypasses:** Reaching loopback/link-local/metadata ranges, `file://`, `javascript:`, or CometJacking encoded payloads without `--allow-private-network` (`kestrel-core::url_guard`).
- **Local Transport Exposure:** Unauthenticated access, DNS rebinding, or `Origin` bypass against `mcp.sock`, `kestrel mcp --http`, or `kestrel bidi` (`kestrel-cli`).
- **DLP Egress Proxy & Vault:** Bypassing `407` auth on the loopback proxy (`kestrel-core::proxy`) or cryptographic flaws in AES-256-GCM / PBKDF2 vault handling (`kestrel-core::vault`).
- **Audit Log Integrity:** Breaking `flock` serialization or forging entries in the SHA-256 hash-chained JSONL audit log.
- **Credential Exposure:** Leaking macOS Keychain passwords into web content, logs, or agent tool outputs (`KeychainAutofill.swift`).
- **Hardened Runtime / Packaging:** Unintended entitlements or signature verification failures in `Kestrel.app`.

## Out of Scope

- Vulnerabilities solely inside upstream Apple `WebKit` / macOS (report directly to Apple Product Security).
- Social engineering or physical access to an unlocked user session.
- Issues requiring `--allow-private-network` or explicitly lowered policy profiles configured by the user.
- Denial-of-service solely through extreme local resource exhaustion without a remote/untrusted trigger.
