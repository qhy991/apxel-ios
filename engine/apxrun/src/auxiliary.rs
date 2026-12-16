//! Optional, single-entry reuse for short runs on one engine thread.
//! The caller owns the lifetime. A request takes the entry out of the slot,
//! so failure or unwinding discards the entire model.
use apxinf_core::Device;
use apxinf_model::{AutoModel, LoadOptions, LoadedModel};
use apxinf_tokenizer::Tokenizer;
use std::cell::{Cell, RefCell};
use std::os::unix::fs::MetadataExt;

#[derive(PartialEq)]
struct Placement {
    path: String,
    device: u64,
    inode: u64,
    modified: (i64, i64),
}

impl Placement {
    // ModelStore atomically replaces the whole verified directory on import.
    fn at(path: &str) -> Option<Self> {
        let meta = std::fs::metadata(path).ok()?;
        Some(Self {
            path: path.into(),
            device: meta.dev(),
            inode: meta.ino(),
            modified: (meta.mtime(), meta.mtime_nsec()),
        })
    }
}

pub struct Auxiliary {
    placement: Option<Placement>,
    pub model: LoadedModel,
    pub tokenizer: Option<Tokenizer>,
}

thread_local! {
    static ENABLED: Cell<bool> = const { Cell::new(false) };
    static WARM: RefCell<Option<Auxiliary>> = const { RefCell::new(None) };
}

#[no_mangle]
pub extern "C" fn apx_set_aux_reuse(enabled: i32) {
    ENABLED.set(enabled != 0);
    if enabled == 0 {
        WARM.take();
    }
}

impl Auxiliary {
    pub fn load(path: &str) -> Result<Self, String> {
        let placement = if ENABLED.get() {
            Placement::at(path)
        } else {
            None
        };
        if let Some(warm) = WARM.take() {
            if placement.is_some() && warm.placement == placement {
                return Ok(warm);
            }
        }
        let model = AutoModel::load_model(Device::Metal(0), path, &LoadOptions::default())
            .map_err(|e| e.to_string())?;
        Ok(Self {
            placement,
            model,
            tokenizer: None,
        })
    }

    pub fn recycle(self) {
        if ENABLED.get() && self.placement.is_some() {
            WARM.set(Some(self));
        }
    }
}

/// Same placement check as load. Only query from the serialized owner thread.
#[no_mangle]
pub extern "C" fn apx_aux_is_warm(path: *const std::ffi::c_char) -> i32 {
    if path.is_null() || !ENABLED.get() {
        return 0;
    }
    let Ok(path) = (unsafe { std::ffi::CStr::from_ptr(path) }).to_str() else {
        return 0;
    };
    WARM.with_borrow(|slot| {
        slot.as_ref().is_some_and(|item| item.placement == Placement::at(path)) as i32
    })
}
