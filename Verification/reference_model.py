# Copyright 2026 Peter Marelas
# SPDX-License-Identifier: Apache-2.0
"""Dory2.0-4B in 32-bit PyTorch, written from NVIDIA's vLLM code (vllm-project/vllm PR 69214) to check the Swift version against.

Slow on purpose: token by token and sub-step by sub-step where NVIDIA's code is. It reads the checkpoint by NVIDIA's own tensor
names and shares no code with the Swift version, so a mistake in either one shows up as a difference.

    python reference_model.py WEIGHTS                   loss on real text for 1 to 4 loops
    python reference_model.py WEIGHTS wrong             the same with one deliberate mistake at a time
    python reference_model.py WEIGHTS scores K OUT.npy  exact scores for eval-text-K.json with K loops, for `dory-check accuracy`.
                                                        A further argument names another text: [{"ids": [tokens], "prompt": how many of them come first}]

WEIGHTS is the folder with NVIDIA's files. Needs torch, numpy, safetensors and tokenizers.
"""
import json, math, pathlib, sys, time

import torch
import torch.nn.functional as F
from safetensors import safe_open

HERE = pathlib.Path(__file__).resolve().parent
WEIGHTS = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else HERE.parent / "weights")


class Checkpoint:
    """Tensors by NVIDIA's names, as 32-bit."""

    def __init__(s, path=WEIGHTS):
        s.cfg = json.loads((path / "config.json").read_text())
        s.map = json.loads((path / "model.safetensors.index.json").read_text())["weight_map"]
        s.files = {f: safe_open(str(path / f), "pt") for f in set(s.map.values())}

    def __getitem__(s, name):
        return s.files[s.map[name]].get_tensor(name).float()


class Reference:
    """`variant` switches in one deliberate mistake, to show that the text would reveal it."""

    def __init__(s, ck, variant=""):
        s.ck, s.c, s.variant, s.w = ck, ck.cfg, variant, {}

    def t(s, name):
        if name not in s.w: s.w[name] = s.ck[name]
        return s.w[name]

    def linear(s, name, x, bias=False):
        return F.linear(x, s.t(name + ".weight"), s.t(name + ".bias") if bias else None)

    def rms(s, x, name):
        return x / torch.sqrt((x * x).mean(-1, keepdim=True) + s.c["rms_norm_eps"]) * s.t(name + ".weight")

    # ---- loop conditioning
    def cond(s, count, step):
        """The conditioning vector of one table row; step == count is the output block's row."""
        top, dim = s.c["loop_conditioning_max_loops"], s.c["loop_conditioning_hidden_size"]
        half = dim // 2
        freqs = torch.exp(-math.log(100.0) * torch.arange(half, dtype=torch.float32) / half)
        emb = lambda v: torch.cat([torch.cos(v * freqs * 100.0), torch.sin(v * freqs * 100.0)])
        x = torch.cat([emb(min((step + 1) / count, 1.0)), emb(min(count, top) / top)])
        return s.linear("model.loop_conditioner.mlp.2", F.silu(s.linear("model.loop_conditioner.mlp.0", x, True)), True)

    # ---- the three layer types; `st` is the layer's memory for this loop
    def linear_attention(s, p, h, st):
        c = s.c; m, H, G = c["linear_num_householder"], c["linear_num_value_heads"], c["linear_num_key_heads"]
        dv, dk, taps = c["linear_value_head_dim"], c["linear_key_head_dim"], c["linear_conv_kernel_dim"]
        z = s.linear(p + ".z_proj", h)
        mix = torch.cat([s.linear(p + f".{n}_proj", h) for n in "vkq"], -1)      # v0 v1 v2 k0 k1 k2 q
        b = torch.sigmoid(s.linear(p + ".b_proj", h)).view(-1, m, H)
        g = -torch.exp(s.t(p + ".A_log")) * F.softplus(s.linear(p + ".a_proj", h) + s.t(p + ".dt_bias"))
        w = s.t(p + ".conv1d.weight")[:, 0]                                      # [channels, taps], oldest tap first
        if "conv" not in st:
            st["conv"] = torch.zeros(taps - 1, mix.shape[1]); st["s"] = torch.zeros(H, dk, dv)
        hist = torch.cat([st["conv"], mix]); st["conv"] = hist[-(taps - 1):]
        if s.variant == "conv taps reversed": w = w.flip(1)
        conv = F.silu(sum(hist[j:j + len(h)] * w[:, j] for j in range(taps)))
        unit = lambda x: x / torch.sqrt((x * x).sum(-1, keepdim=True) + 1e-6)
        vals = conv[:, :m * H * dv].view(-1, m, H, dv)
        keys = unit(conv[:, m * H * dv:m * H * dv + m * G * dk].view(-1, m, G, dk)).repeat_interleave(H // G, 2)
        q = unit(conv[:, m * H * dv + m * G * dk:].view(-1, G, dk)).repeat_interleave(H // G, 1) * dk ** -0.5
        S, out = st["s"], []
        for t in range(len(h)):
            S = S * torch.exp(g[t])[:, None, None]                               # decays once per token, before the first update
            for j in (reversed(range(m)) if s.variant == "sub-steps reversed" else range(m)):
                k = keys[t, j]
                err = b[t, j][:, None] * (vals[t, j] - (k[:, None] @ S)[:, 0])
                S = S + k[:, :, None] * err[:, None]
            out.append((q[t][:, None] @ S)[:, 0])
        st["s"] = S
        y = (torch.stack(out).reshape(len(h), -1) * F.silu(z)).view(len(h), G, -1)
        y = y / torch.sqrt((y * y).mean(-1, keepdim=True) + c["rms_norm_eps"])
        return s.linear(p + ".out_proj", y.reshape(len(h), -1) * s.t(p + ".norm.weight"))

    def full_attention(s, p, h, st):
        c = s.c; H, G, d = c["num_attention_heads"], c["num_key_value_heads"], c["head_dim"]; T = len(h)
        q = s.linear(p + ".q_proj", h).view(T, H, d).transpose(0, 1)
        new = [s.linear(p + f".{n}_proj", h).view(T, G, d) for n in "kv"]
        st["kv"] = [torch.cat([a, b]) for a, b in zip(st["kv"], new)] if "kv" in st else new
        k, v = (x.repeat_interleave(H // G, 1).transpose(0, 1) for x in st["kv"])
        w = q @ k.transpose(1, 2) / math.sqrt(d)
        w = w.masked_fill(torch.ones(T, k.shape[1], dtype=torch.bool).triu(k.shape[1] - T + 1), -math.inf)
        return s.linear(p + ".o_proj", (torch.softmax(w, -1) @ v).transpose(0, 1).reshape(T, -1))

    def mlp(s, p, h, st):
        return s.linear(p + ".down_proj", F.relu(s.linear(p + ".up_proj", h)) ** 2)

    def layer(s, i, h, st, cond=None):
        p = f"model.layers.{i}"; y = s.rms(h, p + ".norm"); gate = 1.0
        if cond is not None and s.variant != "no loop conditioning":
            head = lambda n: s.linear(f"{p}.loop_conditioning.{n}", cond, True)
            y = (1 + head("gamma_head")) * y + head("beta_head"); gate = 1 + head("gate_head")
            y = y + s.linear(f"{p}.loop_conditioning.up_proj", head("adapter_gate") * s.linear(f"{p}.loop_conditioning.down_proj", y))
        return h + gate * getattr(s, s.c["layer_types"][i])(p + ".mixer", y, st)

    # ---- the whole model
    @torch.no_grad()
    def __call__(s, ids, loops, memory=None, tap=None):
        """Logits [T, vocab] for the tokens `ids`; `memory` carries on from earlier calls. `tap(name, x)` sees the values
        that pass between the blocks."""
        c = s.c; a, r = c["n_input_layers"], c["n_recurrent_layers"]
        memory = {} if memory is None else memory
        st = lambda i, loop: memory.setdefault((i, loop), {})
        tap = tap or (lambda *_: None)
        h = s.t("model.embed_tokens.weight")[torch.as_tensor(ids)]; tap("embedded", h)
        for i in range(a): h = s.layer(i, h, st(i, 0))
        first = state = h; tap("input block", h)
        for n in range(loops):
            z = s.cond(loops, 0 if s.variant == "every loop conditioned as the first" else n); seam = lambda x: s.linear(f"model.loop_seam.{x}", z, True)
            li = state + first
            h = li if n == 0 else (1 + seam("entry_gamma")) * s.rms(li, "model.loop_seam.entry_norm") + seam("entry_beta") + seam("input_mix") * first
            for i in range(a, a + r): h = s.layer(i, h, st(i, 0 if s.variant == "loops share memory" else n), z)
            beta = torch.sigmoid(s.linear("model.state_update.proj", li, True)) * F.softplus(s.t("model.state_update.base_alpha_raw"))
            new = state + beta * (h - state)
            state = state + (float(n == 0) + seam("exit_gate")) * (new - state); tap(f"loop {n + 1}", state)
        z = s.cond(loops, loops)
        if s.variant == "output block conditioned as the first loop": z = s.cond(loops, 0)
        for i in range(a + r, c["num_hidden_layers"]): state = s.layer(i, state, st(i, 0), z)
        tap("output block", state)
        return s.linear("lm_head", s.rms(state, "model.norm_f"))


def tokenizer(path=WEIGHTS):
    from tokenizers import Tokenizer
    return Tokenizer.from_file(str(path / "tokenizer.json"))


TEXT = """The tide tables on the wall of the harbour office had been wrong for as long as anyone could remember, and nobody had ever
thought to correct them. Visitors would stand in front of the glass, copy the numbers into their notebooks, and then wonder why the
water was still a long way out when they carried their boats down to the slipway. The harbour master, who had grown up two streets
away, simply added forty minutes in her head and said nothing unless she was asked.

In mathematics, a prime number is a natural number greater than 1 that is not a product of two smaller natural numbers. The first few
are 2, 3, 5, 7, 11, 13, 17, 19, 23 and 29. There are infinitely many primes, as Euclid showed around 300 BC.

def factorial(n):
    if n == 0:
        return 1
    return n * factorial(n - 1)
"""


def loss(logits, ids):
    return F.cross_entropy(logits[:-1], torch.as_tensor(ids[1:])).item()


WRONG = ("sub-steps reversed", "conv taps reversed", "no loop conditioning", "every loop conditioned as the first",
         "output block conditioned as the first loop", "loops share memory")


def one_by_one(r, ids, loops):
    """Feeds one token per call, so no variant can see later tokens."""
    memory = {}
    return torch.cat([r([i], loops, memory) for i in ids])


if __name__ == "__main__":
    part = sys.argv[2] if len(sys.argv) > 2 else "loops"
    torch.set_num_threads(8); ck = Checkpoint(); base = Reference(ck)
    if part == "scores":
        import numpy as np
        k, t = int(sys.argv[3]), time.time(); texts = json.loads(pathlib.Path(sys.argv[5] if len(sys.argv) > 5 else HERE / f"eval-text-{4 if k == 4 else 2}.json").read_text())
        out = np.lib.format.open_memmap(sys.argv[4], "w+", np.float16, (sum(len(x["ids"]) for x in texts), ck.cfg["vocab_size"])); at = 0
        for x in texts:
            memory = {}                                                          # in pieces, so that long texts need little memory
            for i in range(0, len(x["ids"]), 256): y = base(x["ids"][i:i + 256], k, memory).numpy(); out[at:at + len(y)] = y; at += len(y)
        out.flush(); print(f"{k} loops: exact scores in {time.time() - t:.0f}s"); sys.exit()
    tok = tokenizer(); ids = [ck.cfg["bos_token_id"]] + tok.encode(TEXT, add_special_tokens=False).ids
    if part == "loops":
        print(f"{len(ids)} tokens; first: {[tok.decode([i]) for i in ids[:9]]}", flush=True)
        for k in (1, 2, 3, 4):
            t = time.time(); y = base(ids, k); print(f"{k} loops: loss {loss(y, ids):.3f}  ({time.time() - t:.0f}s)", flush=True)
    else:
        ids = ids[:96]; whole = base(ids, 2); right = loss(whole, ids); step = one_by_one(base, ids[:24], 2)
        print(f"right: loss {right:.3f} on {len(ids)} tokens; one token at a time gives the same logits to {(step - whole[:24]).norm() / whole[:24].norm():.1e}", flush=True)
        for v in WRONG:
            r = Reference(ck, v); r.w = base.w
            y = one_by_one(r, ids, 2) if v == "loops share memory" else r(ids, 2)
            print(f"  wrong on purpose, {v}: loss {loss(y, ids):.3f}", flush=True)
