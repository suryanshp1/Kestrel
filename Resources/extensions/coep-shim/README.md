# Kestrel COEP Require-CORP Shim (WKWebExtension MV3)

Workaround for macOS 15.x `WKWebView` / Safari builds that do not yet ship
`Cross-Origin-Embedder-Policy: credentialless` (WebKit Bug 334693).

## Usage

1. Launch Kestrel (with Adblock Shield enabled so third-party ad tags lacking
   CORP headers are blocked before COEP rejects them).
2. Open **Extensions** → **Load Unpacked** and select this folder
   (`Resources/extensions/coep-shim`).
3. Approve the host permissions for `https://wasmarcade.com/*` and
   `https://*.wasmplay.com/*`.
4. Reload `https://wasmarcade.com/vice-city` and verify in DevTools Console:
   `window.crossOriginIsolated === true && typeof SharedArrayBuffer === "function"`.

## Why not `customUserAgent` or TLS-MITM?

- `revc-support` checks runtime `window.crossOriginIsolated` and
  `SharedArrayBuffer`, not the `User-Agent` string.
- Modifying headers via `declarativeNetRequest` keeps Kestrel's TLS boundary
  intact (no local root CA / MITM proxy).

## Caveat

Some WebKit builds on macOS 15.x have edge cases with `declarativeNetRequest`
`modifyHeaders` on isolation response headers. Remove this shim once Apple
ships WebKit Bug 334693 (`COEP: credentialless` enabled by default).
