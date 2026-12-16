//! Local multimodal inference for the pinned LiquidAI LFM3-Omni-2B GGUF.
mod fused;
mod media;
mod network;
mod voice;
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
    recording: media::AudioProgress,
    // Cache a single immutable prefix for exactly the currently attached media.
    prefix: Option<network::MediaPrefix>,
    compact_prefix: bool,
    image: Option<(Vec<u8>, Array)>,
    audio: Option<(Vec<u8>, Array)>,
}
struct Session(Option<Model>, bool);
type Callback = extern "C" fn(*const c_char, usize, *mut c_void) -> bool;

#[no_mangle]
extern "C" fn apx_omni_create() -> *mut Session {
    Box::into_raw(Box::new(Session(None, false)))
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
            recording: media::AudioProgress::default(),
            prefix: None,
            compact_prefix: false,
            image: None,
            audio: None,
        })
    }
    // Speculative work on the same engine thread. Only commit a fully evaluated
    // snapshot. A subsequent ask always checks the original bytes before reuse.
    fn stage(
        &mut self,
        projector: &Path,
        photo: &[u8],
        sound: &[u8],
        active: &dyn Fn() -> bool,
    ) -> Result<(), i32> {
        if !self.media {
            checked(self.net.load(projector, true), 2)?;
            self.media = true;
        }
        if photo.is_empty() {
            let result = self.recording.stage(&self.net, sound, active);
            if result.is_err() {
                self.recording = media::AudioProgress::default();
            }
            return checked(result, 3);
        }
        if !sound.is_empty() {
            return Err(3);
        }
        let image = checked(self.net.image(photo, active), 3)?;
        if !active() {
            return Err(1);
        }
        let ids = checked(
            self.tokenizer.encode_with_special_tokens(
                "<|startoftext|><|im_start|>user\n<|vision_start|>",
                false,
            ),
            2,
        )?;
        let start = checked(self.net.embed(&ids), 5)?;
        let x = checked(Array::concat(&[&start, &image], 0), 5)?;
        let mut cache = Cache::default();
        let end = x.shape()[0];
        let last = checked(self.net.hidden(x, Tower::Text, &mut cache, active), 5)?;
        checked(last.eval(), 5)?;
        if !active() {
            return Err(1);
        }
        self.prefix = Some(checked(cache.prefix(end, self.compact_prefix), 5)?);
        self.image = Some((photo.to_vec(), image));
        self.audio = None;
        Ok(())
    }

    #[cfg(test)]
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
        self.request(projector, prompt, history, photo, sound, limit, 0, send)
    }

    fn request(
        &mut self,
        projector: &Path,
        prompt: &str,
        history: &[(String, String)],
        photo: &[u8],
        sound: &[u8],
        limit: i32,
        asr: i32,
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
        if asr != 0
            && (!prompt.is_empty() || !history.is_empty() || !photo.is_empty() || sound.is_empty())
        {
            return Err(4);
        }
        let start = match asr {
            0 => "<|startoftext|><|im_start|>user\n",
            1 => concat!(
                "<|startoftext|><|im_start|>system\nPerform ASR in English.",
                "<|im_end|>\n<|im_start|>user\n"
            ),
            2 => concat!(
                "<|startoftext|><|im_start|>system\nPerform ASR in Chinese.",
                "<|im_end|>\n<|im_start|>user\n"
            ),
            _ => return Err(4),
        };
        let marker = if has_media { "<|vision_end|>" } else { start };
        let suffix = encode(&format!(
            "{marker}{prompt}<|im_end|>\n<|im_start|>assistant\n<think></think>"
        ))?;
        if suffix.len() > 512 || history.len() > 6 {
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
                return Err(6);
            }
            tokens
        };
        // Invalidate before modifying either slot, including when a cancelled
        // request changes just one attachment.
        let matches = |slot: &Option<(Vec<u8>, Array)>, data: &[u8]| {
            slot.as_ref()
                .map_or(data.is_empty(), |(old, _)| old == data)
        };
        if asr != 0 || !matches(&self.image, photo) || !matches(&self.audio, sound) {
            self.prefix = None;
        }
        let mut parts = vec![];
        let mut cache =
            checked(self.prefix.as_ref().map(|p| p.resume()).transpose(), 5)?.unwrap_or_default();
        let capture = asr == 0 && has_media && self.prefix.is_none();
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
                    const FRAME: usize = 256 * 256 * 4;
                    let encoded = if is_image && data.len() == FRAME * 2 {
                        // One previous and one current camera frame. The last
                        // projection is reusable only for identical RGBA bytes.
                        let (previous, now) = data.split_at(FRAME);
                        let first = match slot.as_ref() {
                            Some((old, x))
                                if (old.len() == FRAME || old.len() == FRAME * 2)
                                    && old.ends_with(previous) =>
                            {
                                let n = x.shape()[0];
                                checked(x.slice_axis(0, n - 64, n), 3)?
                            }
                            _ => checked(net.image(previous, &active), 3)?,
                        };
                        if !active() {
                            return Err(1);
                        }
                        let separator =
                            checked(net.embed(&encode("<|vision_end|><|vision_start|>")?), 5)?;
                        let second = checked(net.image(now, &active), 3)?;
                        Array::concat(&[&first, &separator, &second], 0)
                    } else if is_image {
                        net.image(data, &active)
                    } else {
                        net.audio(data, &active, std::mem::take(&mut self.recording))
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
                self.prefix = Some(checked(cache.prefix(prefix_len, self.compact_prefix), 5)?);
            }
            if step == 0 {
                checked(cache.compact_for_decode(), 5)?;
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

#[no_mangle]
unsafe extern "C" fn apx_omni_compact_prefix(s: *mut Session, enabled: bool) {
    if let Some(session) = s.as_mut() {
        session.1 = enabled;
        if let Some(model) = session.0.as_mut() {
            if model.compact_prefix != enabled {
                model.prefix = None;
                model.compact_prefix = enabled;
            }
        }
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
            let mut model = Model::open(Path::new(CStr::from_ptr(w).to_str().map_err(|_| 2)?))?;
            model.compact_prefix = (*s).1;
            (*s).0 = Some(model);
        }
        Ok(())
    }))
    .unwrap_or(Err(2))
    .err()
    .unwrap_or(0)
}

#[no_mangle]
unsafe extern "C" fn apx_omni_stage(
    s: *mut Session,
    p: *const c_char,
    data: *const u8,
    n: usize,
    image: bool,
    callback: Callback,
    ctx: *mut c_void,
) -> i32 {
    if s.is_null() || p.is_null() || data.is_null() || n == 0 || n > 480800 * 4 {
        return 3;
    }
    catch_unwind(AssertUnwindSafe(|| -> Result<(), i32> {
        let model = (*s).0.as_mut().ok_or(2)?;
        let path = Path::new(CStr::from_ptr(p).to_str().map_err(|_| 2)?);
        let bytes = std::slice::from_raw_parts(data, n);
        let active = || callback(std::ptr::null(), 0, ctx);
        if !active() {
            return Err(1);
        }
        if image {
            model.stage(path, bytes, &[], &active)
        } else {
            model.stage(path, &[], bytes, &active)
        }
    }))
    .unwrap_or(Err(5))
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
    apx_omni_request(
        s, w, p, q, history, rgba, n, pcm, m, limit, 0, callback, ctx,
    )
}

#[no_mangle]
unsafe extern "C" fn apx_omni_request(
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
    asr: i32,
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
        session.0.as_mut().unwrap().request(
            Path::new(CStr::from_ptr(p).to_str().map_err(|_| 2)?),
            CStr::from_ptr(q).to_str().map_err(|_| 4)?,
            &history,
            photo,
            sound,
            limit,
            asr,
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
        model.stage(&projector, &red, &[], &|| true).unwrap();
        assert!(model.prefix.is_some());
        let first = infer(&mut model, &red);
        assert!(infer(&mut model, &red[..192 * 192 * 4]).contains("red"));
        assert!(infer(&mut model, &blue[..256 * 256 * 4]).contains("blue"));
        model.prefix = None;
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
        let mut history = vec![(
            "The project name is Meadow.".to_owned(),
            "Understood.".to_owned(),
        )];
        history.extend((1..6).map(|i| (format!("Count {i}."), format!("{i}."))));
        let recall = RefCell::new(String::new());
        model
            .ask(
                &projector,
                "What was the project name? Answer in one word.",
                &history,
                &blue,
                &[],
                12,
                |text| {
                    recall.borrow_mut().push_str(text.unwrap_or_default());
                    true
                },
            )
            .unwrap();
        assert!(recall.into_inner().to_lowercase().contains("meadow"));
        let long = vec![("word ".repeat(350), "okay".into()); 6];
        assert_eq!(
            model.ask(&projector, question, &long, &red, &[], 12, |_| true),
            Err(6)
        );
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

#[test]
#[ignore = "requires verified GGUF weights and Apple GPU"]
fn frame_order_and_reuse() {
    let dir = std::path::PathBuf::from(std::env::var_os("APX_OMNI_DIR").unwrap());
    let mut model = Model::open(&dir.join("LFM3-Omni-2B-Q4_K_M.gguf")).unwrap();
    let proj = dir.join("mmproj-LFM3-Omni-2B-Q4_K_M.gguf");
    let red = [255, 0, 0, 255].repeat(256 * 256);
    let blue = [0, 0, 255, 255].repeat(256 * 256);
    for (a, b, x, y) in [(&red, &blue, "red", "blue"), (&blue, &red, "blue", "red")] {
        let frames = [a.as_slice(), b.as_slice()].concat();
        let answer = std::cell::RefCell::new(String::new());
        model
            .ask(
                &proj,
                "Name the two colors in order, first image then second image.",
                &[],
                &frames,
                &[],
                32,
                |piece| {
                    answer.borrow_mut().push_str(piece.unwrap_or_default());
                    true
                },
            )
            .unwrap();
        let text = answer.into_inner().to_lowercase();
        eprintln!("pair {text}");
        assert!(text.find(x).unwrap() < text.find(y).unwrap());
    }
}
