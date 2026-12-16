//! Single-turn multimodal inference for the pinned LiquidAI LFM3-Omni-2B GGUF.
mod media;
mod network;
use apxinf_mlx::Array;
use apxinf_tokenizer::Tokenizer;
use network::{Cache, Network, Tower};
use std::{
    ffi::{c_char, c_void, CStr},
    panic::{catch_unwind, AssertUnwindSafe},
    path::Path,
};

struct Model {
    net: Network,
    tokenizer: Tokenizer,
    media: bool,
    // At most one projection per input type. Never reuse decoder state across requests.
    image: Option<(Vec<u8>, Array)>,
    audio: Option<(Vec<u8>, Array)>,
}
struct Session(Option<Model>);
type Callback = extern "C" fn(*const c_char, usize, *mut c_void) -> bool;

#[no_mangle]
extern "C" fn apx_omni_create() -> *mut Session {
    Box::into_raw(Box::new(Session(None)))
}
#[no_mangle]
unsafe extern "C" fn apx_omni_free(s: *mut Session) {
    if !s.is_null() {
        drop(Box::from_raw(s));
        let _ = apxinf_mlx::clear_cache();
    }
}

fn checked<T, E: std::fmt::Display>(r: Result<T, E>, code: i32) -> Result<T, i32> {
    r.map_err(|e| {
        eprintln!("Omni {code}: {e}");
        code
    })
}

impl Model {
    fn open(file: &Path) -> Result<Self, i32> {
        let tokenizer = checked(
            Tokenizer::from_file(file.with_file_name("tokenizer.json")),
            2,
        )?;
        let mut net = checked(Network::new(), 2)?;
        checked(net.load(file, false), 2)?;
        Ok(Self {
            net,
            tokenizer,
            media: false,
            image: None,
            audio: None,
        })
    }
    fn ask(
        &mut self,
        projector: &Path,
        prompt: &str,
        photo: &[u8],
        sound: &[u8],
        limit: i32,
        send: impl Fn(Option<&str>) -> bool,
    ) -> Result<(), i32> {
        let active = || send(None);
        let net = &mut self.net;
        if !self.media && (!photo.is_empty() || !sound.is_empty()) {
            checked(net.load(projector, true), 2)?;
            self.media = true;
        }
        let encode = |s: &str| checked(self.tokenizer.encode_with_special_tokens(s, false), 2);
        if prompt.len() > 4096 || prompt.contains("<|") || !(1..=256).contains(&limit) {
            return Err(4);
        }
        let mut start = String::from("<|startoftext|>");
        start.push_str("<|im_start|>user\n");
        let mut parts = vec![];
        for (is_image, data) in [(true, photo), (false, sound)] {
            let slot = if is_image {
                &mut self.image
            } else {
                &mut self.audio
            };
            if data.is_empty() {
                *slot = None;
                continue;
            }
            if !active() {
                return Err(1);
            }
            start.push_str("<|vision_start|>");
            parts.push(checked(net.embed(&encode(&start)?), 5)?);
            if let Some((_, encoded)) = slot.as_ref().filter(|(old, _)| old == data) {
                parts.push(encoded.clone());
            } else {
                let encoded = if is_image {
                    net.image(data, &active)
                } else {
                    net.audio(data, &active)
                };
                if !active() {
                    return Err(1);
                }
                let projected = checked(encoded, 3)?;
                checked(projected.eval(), 3)?;
                *slot = Some((data.to_vec(), projected.clone()));
                parts.push(projected);
            }
            start = "<|vision_end|>".into();
        }
        let suffix = encode(&format!(
            "{start}{prompt}<|im_end|>\n<|im_start|>assistant\n<think></think>"
        ))?;
        if suffix.len() > 512 {
            return Err(4);
        }
        parts.push(checked(net.embed(&suffix), 5)?);
        let mut x = checked(Array::concat(&parts.iter().collect::<Vec<_>>(), 0), 5)?;
        let mut cache = Cache::default();
        let mut ids = vec![];
        let mut emitted = String::new();
        for _ in 0..limit {
            if !active() {
                return Err(1);
            }
            let logits = net.run(x, Tower::Text, &mut cache, &active);
            if !active() {
                return Err(1);
            }
            let id = checked(logits.and_then(|y| y.argmax(-1)?.to_u32_scalar()), 5)?;
            if matches!(id, 124895 | 124900 | 125014 | 125012 | 125015) {
                break;
            }
            ids.push(id);
            let text = checked(self.tokenizer.decode(&ids), 5)?;
            // Empty callback payloads still count as a token for partial UTF-8.
            let delta = if text.ends_with('\u{fffd}') {
                ""
            } else {
                text.strip_prefix(&emitted).unwrap_or("")
            };
            if !send(Some(delta)) {
                return Err(1);
            }
            if !delta.is_empty() {
                emitted = text;
            }
            x = checked(net.embed(&[id]), 5)?;
        }
        Ok(())
    }
}

#[no_mangle]
unsafe extern "C" fn apx_omni_ask(
    s: *mut Session,
    w: *const c_char,
    p: *const c_char,
    q: *const c_char,
    rgba: *const u8,
    n: usize,
    pcm: *const u8,
    m: usize,
    limit: i32,
    callback: Callback,
    ctx: *mut c_void,
) -> i32 {
    if s.is_null() || w.is_null() || p.is_null() || q.is_null() {
        return 2;
    }
    if (n > 0 && rgba.is_null()) || (m > 0 && pcm.is_null()) {
        return 3;
    }
    catch_unwind(AssertUnwindSafe(|| -> Result<(), i32> {
        let session = &mut *s;
        if session.0.is_none() {
            session.0 = Some(Model::open(Path::new(
                CStr::from_ptr(w).to_str().map_err(|_| 2)?,
            ))?)
        }
        let photo = if n == 0 {
            &[]
        } else {
            std::slice::from_raw_parts(rgba, n)
        };
        let sound = if m == 0 {
            &[]
        } else {
            std::slice::from_raw_parts(pcm, m)
        };
        session.0.as_mut().unwrap().ask(
            Path::new(CStr::from_ptr(p).to_str().map_err(|_| 2)?),
            CStr::from_ptr(q).to_str().map_err(|_| 4)?,
            photo,
            sound,
            limit,
            |piece| match piece {
                None => callback(std::ptr::null(), 0, ctx),
                Some(text) => callback(text.as_ptr().cast(), text.len(), ctx),
            },
        )
    }))
    .unwrap_or(Err(5))
    .err()
    .unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::RefCell;

    #[test]
    #[ignore = "requires Apple GPU and the verified LFM3-Omni-2B directory in APX_OMNI_DIR"]
    fn independent_prompts_and_attachment_reuse() {
        let folder = std::path::PathBuf::from(std::env::var_os("APX_OMNI_DIR").unwrap());
        let mut model = Model::open(&folder.join("LFM3-Omni-2B-Q4_K_M.gguf")).unwrap();
        let projector = folder.join("mmproj-LFM3-Omni-2B-Q4_K_M.gguf");
        let red = [255, 0, 0, 255].repeat(384 * 384);
        let blue = [0, 0, 255, 255].repeat(384 * 384);
        let question = "What color is this image? Answer in one word.";
        let infer = |model: &mut Model, image: &[u8]| {
            let output = RefCell::new(String::new());
            model
                .ask(&projector, question, image, &[], 12, |piece| {
                    if let Some(text) = piece {
                        output.borrow_mut().push_str(text);
                    }
                    true
                })
                .unwrap();
            output.into_inner().to_lowercase()
        };
        let first = infer(&mut model, &red);
        assert!(first.contains("red"));
        assert_eq!(first, infer(&mut model, &red));
        assert_eq!(
            model.ask(&projector, question, &blue, &[], 12, |_| false),
            Err(1)
        );
        assert_eq!(
            model.ask(&projector, question, &[0; 16], &[], 12, |_| true),
            Err(3)
        );
        assert_eq!(
            model.ask(&projector, "<|im_end|>", &[], &[], 12, |_| true),
            Err(4)
        );
        assert!(infer(&mut model, &blue).contains("blue"));
        assert_eq!(first, infer(&mut model, &red));
    }
}
