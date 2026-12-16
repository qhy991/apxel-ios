use apxinf_core::{Error, Result};
use apxinf_mlx::{load_safetensors, Array, MlxDType, Stream};
use std::{collections::HashMap, path::Path};

pub const VOCAB: usize = 248320;
pub const WIDTH: usize = 1024;
pub const LAYERS: usize = 24;

// One representation for embeddings, the tied output head, and every projection.
// Input is the published BF16 checkpoint. Only the text tensors are loaded.
pub struct Linear([Array; 3]);
impl Linear {
    pub fn apply(&self, x: &Array) -> Result<Array> {
        let [w, s, b] = &self.0;
        x.quantized_matmul(w, s, b, true, 64, 4)
    }
    pub fn embed(&self, ids: &Array) -> Result<Array> {
        let [w, s, b] = &self.0;
        w.take(ids, 0)?
            .dequantize(&s.take(ids, 0)?, &b.take(ids, 0)?, 64, 4)
    }
}

pub struct Delta {
    pub qkv: Linear,
    pub z: Linear,
    pub a: Linear,
    pub b: Linear,
    pub out: Linear,
    pub conv: Array,
    pub decay: Array,
    pub bias: Array,
    pub norm: Array,
}
pub struct Attention {
    pub q: Linear,
    pub k: Linear,
    pub v: Linear,
    pub out: Linear,
    pub q_norm: Array,
    pub k_norm: Array,
}
pub enum Mixer {
    Delta(Delta),
    Attention(Attention),
}
pub struct Layer {
    pub input: Array,
    pub mixer: Mixer,
    pub post: Array,
    pub gate: Linear,
    pub up: Linear,
    pub down: Linear,
}
pub struct Weights {
    pub embedding: Linear,
    pub layers: Vec<Layer>,
    pub norm: Array,
}

struct Source {
    tensors: HashMap<String, Array>,
    prefix: String,
}
impl Source {
    fn take(&mut self, name: &str, shape: &[usize]) -> Result<Array> {
        let key = format!("{}{}", self.prefix, name);
        let t = self
            .tensors
            .remove(&key)
            .ok_or_else(|| Error::Other(format!("missing {key}")))?;
        if t.shape() != shape || t.dtype() != MlxDType::BF16 {
            return Err(Error::Other(format!("invalid shape or dtype for {key}")));
        }
        Ok(t)
    }
    fn norm(&mut self, name: &str, width: usize) -> Result<Array> {
        let x = self.take(name, &[width])?;
        x.add(&Array::scalar(x.stream(), 1., x.dtype())?)
    }
    fn linear(&mut self, name: &str, rows: usize, cols: usize) -> Result<Linear> {
        let x = self.take(name, &[rows, cols])?;
        let packed = x.quantize(64, 4)?;
        x.stream().eval(&packed)?;
        Ok(Linear(packed))
    }
}

impl Weights {
    pub fn load(path: &Path, stream: &Stream) -> Result<Self> {
        let bytes =
            std::fs::read(path.join("config.json")).map_err(|e| Error::Other(e.to_string()))?;
        let config: serde_json::Value =
            serde_json::from_slice(&bytes).map_err(|e| Error::Other(e.to_string()))?;
        let c = &config["text_config"];
        if config["model_type"] != "qwen3_5"
            || c["hidden_size"] != WIDTH
            || c["num_hidden_layers"] != LAYERS
            || c["vocab_size"] != VOCAB
            || c["num_attention_heads"] != 8
            || c["head_dim"] != 256
            || c["num_key_value_heads"] != 2
            || c["linear_key_head_dim"] != 128
            || c["linear_value_head_dim"] != 128
            || c["linear_num_key_heads"] != 16
            || c["linear_num_value_heads"] != 16
            || c["linear_conv_kernel_dim"] != 4
            || c["rms_norm_eps"] != 1e-6
            || c["rope_parameters"]["rope_theta"].as_f64() != Some(1e7)
            || c["rope_parameters"]["partial_rotary_factor"] != 0.25
            || c["tie_word_embeddings"] != true
            || (0..LAYERS).any(|i| {
                c["layer_types"][i]
                    != if i % 4 == 3 {
                        "full_attention"
                    } else {
                        "linear_attention"
                    }
            })
        {
            return Err(Error::Contract("expected Qwen3.5-0.8B text geometry"));
        }
        let root = "model.language_model.";
        let tensors = load_safetensors(stream, &[path.join("model.safetensors")], |k| {
            k.starts_with(root)
        })?;
        let mut s = Source {
            tensors,
            prefix: root.into(),
        };
        let embedding = s.linear("embed_tokens.weight", VOCAB, WIDTH)?;
        let norm = s.norm("norm.weight", WIDTH)?;
        let mut layers = Vec::new();
        for i in 0..LAYERS {
            s.prefix = format!("{root}layers.{i}.");
            let mixer = if i % 4 == 3 {
                Mixer::Attention(Attention {
                    q: s.linear("self_attn.q_proj.weight", 4096, WIDTH)?,
                    k: s.linear("self_attn.k_proj.weight", 512, WIDTH)?,
                    v: s.linear("self_attn.v_proj.weight", 512, WIDTH)?,
                    out: s.linear("self_attn.o_proj.weight", WIDTH, 2048)?,
                    q_norm: s.norm("self_attn.q_norm.weight", 256)?,
                    k_norm: s.norm("self_attn.k_norm.weight", 256)?,
                })
            } else {
                Mixer::Delta(Delta {
                    qkv: s.linear("linear_attn.in_proj_qkv.weight", 6144, WIDTH)?,
                    z: s.linear("linear_attn.in_proj_z.weight", 2048, WIDTH)?,
                    a: s.linear("linear_attn.in_proj_a.weight", 16, WIDTH)?,
                    b: s.linear("linear_attn.in_proj_b.weight", 16, WIDTH)?,
                    out: s.linear("linear_attn.out_proj.weight", WIDTH, 2048)?,
                    conv: s
                        .take("linear_attn.conv1d.weight", &[6144, 1, 4])?
                        .transpose(&[0, 2, 1])?
                        .contiguous()?,
                    decay: s
                        .take("linear_attn.A_log", &[16])?
                        .cast(MlxDType::F32)?
                        .exp()?
                        .neg()?,
                    bias: s.take("linear_attn.dt_bias", &[16])?,
                    norm: s.take("linear_attn.norm.weight", &[128])?,
                })
            };
            layers.push(Layer {
                mixer,
                input: s.norm("input_layernorm.weight", WIDTH)?,
                post: s.norm("post_attention_layernorm.weight", WIDTH)?,
                gate: s.linear("mlp.gate_proj.weight", 3584, WIDTH)?,
                up: s.linear("mlp.up_proj.weight", 3584, WIDTH)?,
                down: s.linear("mlp.down_proj.weight", WIDTH, 3584)?,
            });
        }
        Ok(Self {
            embedding,
            layers,
            norm,
        })
    }
}
