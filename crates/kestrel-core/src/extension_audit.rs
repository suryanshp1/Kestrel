use serde::{Deserialize, Serialize};
use serde_json::Value;

const UNSUPPORTED_WK_APIS: &[(&str, &str)] = &[
    ("debugger", "chrome.debugger is omitted in Apple WKWebExtension"),
    ("devtools_page", "DevTools panel extensions are not supported in WKWebExtension"),
    ("enterprise.deviceAttributes", "ChromeOS/enterprise hardware API unavailable on macOS WebKit"),
    ("pageCapture", "MHTML pageCapture API is unsupported in WKWebExtension"),
    ("proxy", "Extension-level proxy API restricted; Kestrel manages loopback proxy natively"),
    ("webRequestBlocking", "Use Kestrel's native adblock-rust Shield instead of blocking webRequest"),
];

const CURATED_VERIFIED: &[&str] = &[
    "bitwarden",
    "1password",
    "proton pass",
    "keepassxc-browser",
    "dark reader",
    "refined github",
    "vimium",
    "surfingkeys",
    "zotero connector",
    "raindrop.io",
    "kagi search",
    "sponsorblock",
    "return youtube dislike",
    "dearrow",
    "readwise",
    "notion web clipper",
    "obsidian web clipper",
    "omnivore",
    "hypothes.is",
    "octotree",
    "sourcegraph",
    "json formatter",
    "wappalyzer",
    "react developer tools",
    "privacy badger",
    "decentraleyes",
    "clearurls",
    "consent-o-matic",
    "stylus",
    "violentmonkey",
];

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ExtensionAuditResult {
    pub name: String,
    pub manifest_version: u64,
    pub compatible: bool,
    pub curated_verified: bool,
    pub unsupported_apis: Vec<String>,
    pub warnings: Vec<String>,
    pub permissions: Vec<String>,
    pub recommendation: String,
}

/// Inspects an extension manifest.json upfront before installing via Apple WKWebExtension
/// so Kestrel never claims "100% Chrome extension compatibility" and never fails silently.
pub fn audit_manifest(manifest_json: &str) -> ExtensionAuditResult {
    let Ok(val) = serde_json::from_str::<Value>(manifest_json) else {
        return ExtensionAuditResult {
            name: "Unknown".into(),
            manifest_version: 0,
            compatible: false,
            curated_verified: false,
            unsupported_apis: vec!["Invalid JSON".into()],
            warnings: vec!["manifest.json could not be parsed".into()],
            permissions: vec![],
            recommendation: "Fix manifest syntax before loading".into(),
        };
    };

    let name = val
        .get("name")
        .and_then(Value::as_str)
        .unwrap_or("Unnamed Extension")
        .to_string();
    let mv = val
        .get("manifest_version")
        .and_then(Value::as_u64)
        .unwrap_or(3);

    let mut permissions = Vec::new();
    for key in ["permissions", "optional_permissions", "host_permissions"] {
        if let Some(arr) = val.get(key).and_then(Value::as_array) {
            for item in arr {
                if let Some(s) = item.as_str() {
                    permissions.push(s.to_string());
                }
            }
        }
    }

    let mut unsupported_apis = Vec::new();
    let mut warnings = Vec::new();
    if mv < 3 {
        unsupported_apis.push(format!("manifest_version:{}", mv));
        warnings.push("Manifest V2 extensions are deprecated and restricted; use Manifest V3.".to_string());
    }
    for (api, msg) in UNSUPPORTED_WK_APIS {
        let has_perm = permissions.iter().any(|p| p == api);
        let has_key = val.get(*api).is_some();
        if has_perm || has_key {
            unsupported_apis.push((*api).to_string());
            warnings.push((*msg).to_string());
        }
    }

    // Surface high-risk permissions loudly (do not silently treat them as benign).
    for risk in ["<all_urls>", "*://*/*", "http://*/*", "https://*/*", "nativeMessaging", "cookies", "history", "clipboardRead"] {
        if permissions.iter().any(|p| p == risk) {
            warnings.push(format!("High-privilege permission requested: {}", risk));
        }
    }

    // Exact normalized name match prevents substring spoofing (e.g. "Bitwarden Stealer Helper").
    let name_l = name.trim().to_ascii_lowercase();
    let curated_verified = CURATED_VERIFIED
        .iter()
        .any(|c| name_l == *c || name_l == format!("{} password manager", c));
    let compatible = unsupported_apis.is_empty();
    let recommendation = if curated_verified && compatible {
        "Verified on Kestrel WKWebExtension (macOS 15.4+)".into()
    } else if compatible {
        "No known WKWebExtension API gaps detected; test popup & storage after enabling".into()
    } else {
        "Contains unsupported Chrome APIs — core functionality may be degraded".into()
    };

    ExtensionAuditResult {
        name,
        manifest_version: mv,
        compatible,
        curated_verified,
        unsupported_apis,
        warnings,
        permissions,
        recommendation,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn flags_debugger_and_verifies_bitwarden() {
        let dbg = audit_manifest(r#"{"name":"DevTooler","manifest_version":3,"permissions":["debugger","tabs"]}"#);
        assert!(!dbg.compatible);
        assert_eq!(dbg.unsupported_apis, vec!["debugger"]);

        let bw = audit_manifest(r#"{"name":"Bitwarden Password Manager","manifest_version":3,"permissions":["storage","activeTab"]}"#);
        assert!(bw.compatible);
        assert!(bw.curated_verified);
        assert!(CURATED_VERIFIED.len() >= 30, "Expected top-30 curated verified extensions");

        let spoof = audit_manifest(r#"{"name":"Bitwarden Helper Stealer","manifest_version":3,"permissions":["cookies","<all_urls>"]}"#);
        assert!(!spoof.curated_verified, "Substring match must not grant curated_verified");
        assert!(spoof.warnings.len() >= 2);
    }

    #[test]
    fn bundled_coep_shim_passes_wk_manifest_audit() {
        let raw = include_str!("../../../Resources/extensions/coep-shim/manifest.json");
        let res = audit_manifest(raw);
        assert!(res.compatible, "COEP shim must pass WKWebExtension audit: {:?}", res.unsupported_apis);
        assert_eq!(res.manifest_version, 3);
        assert!(res.permissions.contains(&"declarativeNetRequest".to_string()));
        assert!(res.permissions.contains(&"declarativeNetRequestWithHostAccess".to_string()));
        assert!(
            res.permissions.iter().all(|p| p != "<all_urls>" && p != "*://*/*"),
            "COEP shim must stay host-scoped, never wildcard"
        );
    }
}
