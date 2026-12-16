//! Local multimodal inference for the pinned LiquidAI LFM3-Omni-2B GGUF.
mod fused;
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
    // Cache a single immutable prefix for exactly the currently attached media.
    prefix: Option<Cache>,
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
            prefix: None,
            image: None,
            audio: None,
        })
    }
    fn ask(
        &mut self,
        projector: &Path,
        prompt: &str,
        history: &[(String, String)],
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
        let has_media = !photo.is_empty() || !sound.is_empty();
        let start = "<|startoftext|><|im_start|>user\n";
        let marker = if has_media { "<|vision_end|>" } else { start };
        let suffix = encode(&format!(
            "{marker}{prompt}<|im_end|>\n<|im_start|>assistant\n<think></think>"
        ))?;
        if suffix.len() > 512 || history.len() > 2 {
            return Err(4);
        }
        let suffix = if history.is_empty() {
            suffix
        } else {
            let mut context = String::from(marker);
            for (question, answer) in history {
                if question.contains("<|") || answer.contains("<|") {
                    return Err(4);
                }
                context.push_str(&format!("{question}<|im_end|>\n<|im_start|>assistant\n<think></think>{answer}<|im_end|>\n<|im_start|>user\n"));
            }
            context.push_str(&format!(
                "{prompt}<|im_end|>\n<|im_start|>assistant\n<think></think>"
            ));
            let tokens = encode(&context)?;
            if tokens.len() > 1280 {
                return Err(4);
            }
            tokens
        };
        // Invalidate before modifying either slot, including when a cancelled
        // request changes just one attachment.
        let matches = |slot: &Option<(Vec<u8>, Array)>, data: &[u8]| {
            slot.as_ref()
                .map_or(data.is_empty(), |(old, _)| old == data)
        };
        if !matches(&self.image, photo) || !matches(&self.audio, sound) {
            self.prefix = None;
        }
        let mut parts = vec![];
        let mut cache = self.prefix.clone().unwrap_or_default();
        let capture = has_media && self.prefix.is_none();
        if self.prefix.is_none() {
            let mut before = start;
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
                parts.push(checked(
                    net.embed(&encode(&format!("{before}<|vision_start|>"))?),
                    5,
                )?);
                if !matches(slot, data) {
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
                    *slot = Some((data.to_vec(), projected));
                }
                parts.push(slot.as_ref().unwrap().1.clone());
                before = "<|vision_end|>";
            }
        }
        let prefix_len = parts.iter().map(|part| part.shape()[0]).sum();
        let tail = checked(net.embed(&suffix), 5)?;
        let mut x = if parts.is_empty() {
            tail
        } else {
            parts.push(tail);
            checked(Array::concat(&parts.iter().collect::<Vec<_>>(), 0), 5)?
        };
        cache.reserve(x.shape()[0], limit as usize);
        let mut ids = vec![];
        let mut emitted = String::new();
        for step in 0..limit {
            if !active() {
                return Err(1);
            }
            let logits = net.run(x, Tower::Text, &mut cache, &active);
            if !active() {
                return Err(1);
            }
            let id = checked(logits.and_then(|y| y.argmax(-1)?.to_u32_scalar()), 5)?;
            if step == 0 && capture {
                self.prefix = Some(checked(cache.prefix(prefix_len), 5)?);
            }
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
            if step + 1 == limit {
                break;
            } else {
                x = checked(net.embed(&[id]), 5)?;
            }
        }
        Ok(())
    }
}

// Warming opens only the text weights. Media weights stay lazy.
#[no_mangle]
unsafe extern "C" fn apx_omni_prepare(s: *mut Session, w: *const c_char) -> i32 {
    if s.is_null() || w.is_null() {
        return 2;
    }
    catch_unwind(AssertUnwindSafe(|| -> Result<(), i32> {
        if (*s).0.is_none() {
            (*s).0 = Some(Model::open(Path::new(
                CStr::from_ptr(w).to_str().map_err(|_| 2)?,
            ))?);
        }
        Ok(())
    }))
    .unwrap_or(Err(2))
    .err()
    .unwrap_or(0)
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
    apx_omni_ask_with_history(
        s,
        w,
        p,
        q,
        std::ptr::null(),
        rgba,
        n,
        pcm,
        m,
        limit,
        callback,
        ctx,
    )
}

#[no_mangle]
unsafe extern "C" fn apx_omni_ask_with_history(
    s: *mut Session,
    w: *const c_char,
    p: *const c_char,
    q: *const c_char,
    history: *const c_char,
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
        let history: Vec<(String, String)> = if history.is_null() {
            vec![]
        } else {
            let data = CStr::from_ptr(history).to_bytes();
            if data.len() > 65536 {
                return Err(4);
            }
            serde_json::from_slice(data).map_err(|_| 4)?
        };
        if apx_omni_prepare(s, w) != 0 {
            return Err(2);
        }
        let session = &mut *s;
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
            &history,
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
                .ask(&projector, question, &[], image, &[], 12, |piece| {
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
            model.ask(&projector, question, &[], &blue, &[], 12, |_| false),
            Err(1)
        );
        assert_eq!(
            model.ask(&projector, question, &[], &[0; 16], &[], 12, |_| true),
            Err(3)
        );
        assert_eq!(
            model.ask(&projector, "<|im_end|>", &[], &[], &[], 12, |_| true),
            Err(4)
        );
        assert!(infer(&mut model, &blue).contains("blue"));
        let second = RefCell::new(String::new());
        model
            .ask(
                &projector,
                "What is the code word? Reply with the word only.",
                &[("Remember the code word sunflower.".into(), "Okay.".into())],
                &blue,
                &[],
                16,
                |piece| {
                    second.borrow_mut().push_str(piece.unwrap_or_default());
                    true
                },
            )
            .unwrap();
        assert!(second.into_inner().to_lowercase().contains("sunflower"));
        // A follow-up never changes the next independent question.
        assert!(infer(&mut model, &blue).contains("blue"));
        assert_eq!(
            model.ask(&projector, question, &[], &red, &[], 12, |piece| piece
                .is_none()),
            Err(1)
        );
        assert_eq!(first, infer(&mut model, &red));
    }
}
