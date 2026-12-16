//! Which toolchain and engine state this library was built from.

use std::ffi::{c_char, CString};
use std::sync::OnceLock;

static INFO: OnceLock<CString> = OnceLock::new();

/// `key=value` lines describing the build. The string is static: it lives as
/// long as the process and the caller does not free it.
#[no_mangle]
pub extern "C" fn apx_build_info() -> *const c_char {
    INFO.get_or_init(|| {
        let pinned = env!("APXINF_ENGINE_PIN") != "unset";
        let mut lines = vec![
            format!("bridge=apxrun {}", env!("CARGO_PKG_VERSION")),
            format!("target={}", env!("APXINF_BUILD_TARGET")),
            format!("profile={}", env!("APXINF_BUILD_PROFILE")),
            format!("rustc={}", env!("APXINF_BUILD_RUSTC")),
            format!("built={}", env!("APXINF_BUILD_TIME")),
            format!("mlx={}", env!("APXINF_BUILD_MLX")),
            format!("engine_pin={}", env!("APXINF_ENGINE_PIN")),
        ];
        if pinned {
            for (key, value) in [
                ("head", env!("APXINF_ENGINE_HEAD")),
                ("branch", env!("APXINF_ENGINE_BRANCH")),
                ("modified", env!("APXINF_ENGINE_MODIFIED")),
                ("untracked", env!("APXINF_ENGINE_UNTRACKED")),
                ("diff_sha256", env!("APXINF_ENGINE_DIFF_SHA256")),
                ("staged_sha256", env!("APXINF_ENGINE_STAGED_SHA256")),
                ("untracked_sha256", env!("APXINF_ENGINE_UNTRACKED_SHA256")),
            ] {
                lines.push(format!("engine_{key}={value}"));
            }
        }
        CString::new(lines.join("\n")).unwrap_or_default()
    })
    .as_ptr()
}
