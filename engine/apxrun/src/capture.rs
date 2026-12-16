//! What the engine's loader printed while the model opened.
//!
//! The loader counts mapped and copied bytes and prints them on stderr. Its
//! counter is the only place those numbers exist, and it is private to the
//! engine crate, so the bridge reads the line it prints. The line carries GiB
//! with two decimals, so the byte counts here are that value times 2^30 and
//! carry the print's rounding.

use std::ffi::c_char;
use std::fs::{self, File, OpenOptions};
use std::io::Read;
use std::os::unix::io::AsRawFd;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Mutex;

static CAPTURE: Mutex<()> = Mutex::new(());
static NEXT_FILE: AtomicU64 = AtomicU64::new(0);

/// Runs `f` with file descriptor 2 pointing at a scratch file and returns what
/// was written there. `None` when no scratch file could be opened, in which
/// case `f` still runs and stderr is left alone.
pub fn capture<T>(f: impl FnOnce() -> T) -> (T, Option<String>) {
    let _serialized = CAPTURE.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
    let path = std::env::temp_dir().join(format!(
        "apxrun-open-{}-{}.stderr",
        std::process::id(),
        NEXT_FILE.fetch_add(1, Ordering::Relaxed)
    ));
    let Ok(scratch) = OpenOptions::new().create(true).truncate(true).write(true).open(&path) else {
        return (f(), None);
    };
    // SAFETY: the lock keeps other captures out, and the guard restores fd 2 on
    // every exit path including a panic inside `f`.
    let saved = unsafe { libc::dup(2) };
    if saved < 0 {
        let _ = fs::remove_file(&path);
        return (f(), None);
    }
    let _restore = Restore { saved };
    unsafe { libc::dup2(scratch.as_raw_fd(), 2) };
    let value = f();
    drop(_restore);
    let mut text = String::new();
    let printed = File::open(&path)
        .and_then(|mut file| file.read_to_string(&mut text))
        .ok()
        .map(|_| text);
    let _ = fs::remove_file(&path);
    (value, printed)
}

struct Restore {
    saved: std::os::raw::c_int,
}

impl Drop for Restore {
    fn drop(&mut self) {
        // SAFETY: `saved` is a descriptor this guard owns and nobody else uses.
        unsafe {
            libc::dup2(self.saved, 2);
            libc::close(self.saved);
        }
    }
}

thread_local! {
    static LAST_MAPPING_LINE: std::cell::RefCell<Option<std::ffi::CString>> = const { std::cell::RefCell::new(None) };
}

/// Keeps the loader's mapping line from the open that just ran on this thread,
/// so a caller can show the exact text the byte counts came from.
pub fn remember_mapping_line(printed: Option<&str>) {
    let line = printed
        .and_then(|text| text.lines().find(|line| line.contains("mapped from the GGUF")))
        .and_then(|line| std::ffi::CString::new(line).ok());
    LAST_MAPPING_LINE.with(|slot| *slot.borrow_mut() = line);
}

/// The line `remember_mapping_line` kept, or null when the open printed none.
pub fn last_mapping_line() -> Option<*const c_char> {
    LAST_MAPPING_LINE.with(|slot| slot.borrow().as_ref().map(|line| line.as_ptr()))
}

/// The loader's `(mapped, copied)` bytes, from
/// `minicpm5_moe: 6.25 GiB of K-quant weights mapped from the GGUF, 0.00 GiB copied`.
pub fn mapping_line(printed: &str) -> Option<(f64, f64)> {
    let words: Vec<&str> = printed
        .lines()
        .find(|line| line.contains("mapped from the GGUF"))?
        .split_whitespace()
        .collect();
    let mapped_at = words.iter().position(|word| *word == "mapped")?;
    let copied_at = words.iter().position(|word| *word == "copied")?;
    let gib = (1u64 << 30) as f64;
    let mapped: f64 = words.get(mapped_at.checked_sub(5)?)?.parse().ok()?;
    let copied: f64 = words.get(copied_at.checked_sub(2)?)?.parse().ok()?;
    Some((mapped * gib, copied * gib))
}

#[cfg(test)]
mod tests {
    use super::capture;
    use super::mapping_line;
    use std::fs::File;

    #[test]
    fn reads_the_loader_line() {
        let line = "minicpm5_moe: 6.25 GiB of K-quant weights mapped from the GGUF, 0.00 GiB copied";
        assert_eq!(mapping_line(line), Some((6_710_886_400.0, 0.0)));
    }

    #[test]
    fn ignores_anything_else() {
        assert_eq!(mapping_line("Metal 0: Apple M5 Ultra"), None);
        assert_eq!(mapping_line("6.25 GiB of weights mapped from the GGUF"), None);
    }

    fn fd2_identity() -> Option<(u64, u64)> {
        use std::os::unix::fs::MetadataExt;
        use std::os::unix::io::FromRawFd;
        let file = std::mem::ManuallyDrop::new(unsafe { File::from_raw_fd(2) });
        file.metadata().ok().map(|meta| (meta.dev(), meta.ino()))
    }

    // Writes straight to the descriptor, the way `eprintln!` does in the app and
    // in the probe. Under `cargo test` the harness takes `eprintln!` for itself
    // and nothing reaches fd 2, which would make this test pass for the wrong
    // reason.
    fn write_to_fd2(text: &str) {
        let written = unsafe { libc::write(2, text.as_ptr().cast(), text.len()) };
        assert_eq!(written as usize, text.len());
    }

    #[test]
    fn stderr_comes_back_and_fd_2_is_restored() {
        let before = fd2_identity();
        let (value, printed) = capture(|| {
            write_to_fd2("first\n");
            write_to_fd2("second\n");
            7
        });
        assert_eq!(value, 7);
        assert_eq!(printed.as_deref(), Some("first\nsecond\n"));
        assert_eq!(fd2_identity(), before);
    }
}
