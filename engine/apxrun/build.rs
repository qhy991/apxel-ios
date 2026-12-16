//! Records toolchain metadata and an optional engine fingerprint.
use std::env;
use std::fs;
use std::path::Path;
use std::process::Command;
use std::time::{SystemTime, UNIX_EPOCH};

const ENGINE_KEYS: [&str; 7] = [
    "HEAD",
    "BRANCH",
    "MODIFIED",
    "UNTRACKED",
    "DIFF_SHA256",
    "STAGED_SHA256",
    "UNTRACKED_SHA256",
];

fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    println!("cargo:rerun-if-env-changed=APXINF_ENGINE_PIN");
    println!("cargo:rerun-if-env-changed=APXINF_ENGINE_PIN_FILE");
    println!("cargo:rerun-if-env-changed=MLX_ROOT");
    set("APXINF_BUILD_TARGET", env::var("TARGET").unwrap_or_default());
    set("APXINF_BUILD_PROFILE", env::var("PROFILE").unwrap_or_default());
    set("APXINF_BUILD_RUSTC", rustc_version());
    set("APXINF_BUILD_TIME", utc_now());
    set("APXINF_BUILD_MLX", mlx_version());
    engine_pin();
}

fn set(name: &str, value: impl AsRef<str>) {
    println!("cargo:rustc-env={name}={}", value.as_ref());
}

fn engine_pin() {
    let hash = env::var("APXINF_ENGINE_PIN").unwrap_or_default();
    let file = env::var("APXINF_ENGINE_PIN_FILE").unwrap_or_default();
    let parsed: Vec<(String, String)> = fs::read_to_string(&file)
        .unwrap_or_default()
        .lines()
        .filter_map(|line| line.split_once('='))
        .map(|(key, value)| (key.to_ascii_uppercase(), value.to_string()))
        .filter(|(key, _)| ENGINE_KEYS.contains(&key.as_str()))
        .collect();
    // A hash without the file it names, or the file without the hash, would be
    // half a claim; either alone leaves the pin unset.
    let pinned = hash.len() == 64 && parsed.len() == ENGINE_KEYS.len();
    set("APXINF_ENGINE_PIN", if pinned { hash } else { "unset".into() });
    for key in ENGINE_KEYS {
        let value = parsed
            .iter()
            .find(|(name, _)| name == key)
            .map(|(_, value)| value.as_str())
            .unwrap_or("unset");
        set(&format!("APXINF_ENGINE_{key}"), value);
    }
}

fn mlx_version() -> String {
    let Some(root) = env::var_os("MLX_ROOT") else { return "unknown".into() };
    let Ok(text) = fs::read_to_string(Path::new(&root).join("include/mlx/version.h")) else {
        return "unknown".into();
    };
    let part = |name: &str| {
        text.lines().find_map(|line| {
            let mut fields = line.split_whitespace();
            (fields.next() == Some("#define") && fields.next() == Some(name))
                .then(|| fields.next())
                .flatten()
        })
    };
    match (part("MLX_VERSION_MAJOR"), part("MLX_VERSION_MINOR"), part("MLX_VERSION_PATCH")) {
        (Some(major), Some(minor), Some(patch)) => format!("{major}.{minor}.{patch}"),
        _ => "unknown".into(),
    }
}

fn rustc_version() -> String {
    Command::new(env::var("RUSTC").unwrap_or_else(|_| "rustc".into()))
        .arg("--version")
        .output()
        .ok()
        .filter(|out| out.status.success())
        .map(|out| String::from_utf8_lossy(&out.stdout).trim().to_string())
        .unwrap_or_else(|| "unknown".into())
}

fn utc_now() -> String {
    let seconds = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|elapsed| elapsed.as_secs())
        .unwrap_or(0);
    let (days, rest) = ((seconds / 86_400) as i64, seconds % 86_400);
    // Days since the epoch to a civil date, after Howard Hinnant's algorithm.
    let z = days + 719_468;
    let (era, doe) = (z.div_euclid(146_097), z.rem_euclid(146_097));
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let (month, day) = (if mp < 10 { mp + 3 } else { mp - 9 }, doy - (153 * mp + 2) / 5 + 1);
    let year = yoe + era * 400 + i64::from(month <= 2);
    format!(
        "{year:04}-{month:02}-{day:02}T{:02}:{:02}:{:02}Z",
        rest / 3_600,
        rest % 3_600 / 60,
        rest % 60
    )
}
