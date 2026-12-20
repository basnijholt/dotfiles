# AI and machine learning services (Ollama, llama-swap)
{
  config,
  lib,
  pkgs,
  ...
}:

let
  vllmSwap = "/var/lib/vllm-swap/current/bin/vllm-swap";
  glimmerTurbo = pkgs.writeShellApplication {
    name = "glimmer-turbo";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.socat
      pkgs.util-linux
    ];
    text = builtins.readFile ./glimmer-turbo.sh;
  };

  # Strata holds ~30–36 GiB of host RAM and llama-swap reloads it on demand.
  # User units at adj 200 otherwise outrank even a 30 GiB Strata process at adj 0.
  # Prefer Strata for host-wide OOM kills (earlyoom or kernel), not the proxy
  # or small always-on models.
  strataOomFirst = "${pkgs.util-linux.bin}/bin/choom -n 1000 --";
  strataSwap = "${strataOomFirst} /var/lib/strata/current/bin/strata-qwen4-server";
  strataSwapUncensored = "${strataOomFirst} /var/lib/strata/current/bin/strata-qwen4-uncensored-server";

  atomicInkling = "/home/basnijholt/.cache/huggingface/hub/models--AtomicChat--Inkling-2-Mini-GGUF/snapshots/309509848b3151419aa26d069eb03db57fd29a00";
  atomicQwen4Uncensored = "/home/basnijholt/.cache/huggingface/hub/models--AtomicChat--Qwen4-35B-A3B-Uncensored-GGUF/snapshots/220263cd4e7087d6f95292b1facd6445b2326a07";
  museGlimmer = "/home/basnijholt/.cache/huggingface/hub/models--unsloth--Muse-Glimmer-1.5-30B-GGUF/snapshots/2dd5a0f81302c37277e463196ef0f0fe71d331ee";
  # Indent interpolated lines to match the rendered YAML command block.
  museGlimmerCmd =
    contextFlags:
    builtins.replaceStrings [ "\n" ] [ "\n      " ] ''
      ${pkgs.llama-cpp}/bin/llama-server
      --model ${museGlimmer}/Muse-Glimmer-1.5-30B-UD-Q4_K_XL.gguf
      --mmproj ${museGlimmer}/mmproj-Muse-Glimmer-1.5-30B-BF16.gguf
      --port ''${PORT}
      ${contextFlags}
      --fit on
      --fit-target 3072,4096
      --parallel 1
      --batch-size 2048
      --ubatch-size 512
      --flash-attn on
      --split-mode layer
      --temp 1.0
      --top-p 0.95
      --top-k 64
      --min-p 0.0
      --jinja'';
in
{
  imports = [
    ./strata.nix
    ./vllm-swap.nix
  ];

  # --- Ollama ---
  services.ollama = {
    enable = true;
    # The pinned sm_86 build from package-overrides.nix; it has CUDA because
    # cudaSupport is set globally, unlike the separate ollama-cuda attribute.
    package = pkgs.ollama;
    host = "0.0.0.0";
    openFirewall = true;
    environmentVariables = {
      OLLAMA_KEEP_ALIVE = "1h";
      # Restrict Ollama to GPU 0 only, leaving GPU 1 for llama-swap
      CUDA_VISIBLE_DEVICES = "0";
    };
  };

  # --- llama-swap Service ---
  # Transparent proxy for automatic model swapping with llama.cpp
  # GPT-OSS chat template directly from HuggingFace
  environment.etc."llama-templates/openai-gpt-oss-20b.jinja".source = pkgs.fetchurl {
    url = "https://huggingface.co/unsloth/gpt-oss-20b-GGUF/resolve/main/template";
    sha256 = "sha256-UUaKD9kBuoWITv/AV6Nh9t0z5LPJnq1F8mc9L9eaiUM=";
  };

  # Harness-friendly fork of Qwen's Qwen3.6 chat template, tuned for agentic
  # coding harnesses (preserve_thinking + unwrap_tool_envelope defaults flipped).
  # Source: https://gist.github.com/jscott3201/e4b155885cc68c038d6ac8909a3bd9fe
  environment.etc."llama-templates/qwen36-custom.jinja".source = pkgs.fetchurl {
    url = "https://gist.githubusercontent.com/jscott3201/e4b155885cc68c038d6ac8909a3bd9fe/raw/a9c457e1c0c9d91f11babff2164ac8c9f9ea8476/custom_pub_chat_template_qwen36.jinja";
    sha256 = "sha256-JT+jJ8Uk3ZtFOaYUVFZyTeR9+o969x7C6KL0Leth9Uk=";
  };

  environment.etc."llama-swap/config.yaml".text = ''
    # llama-swap configuration
    # This config serves models on demand

    models:  # Ordered from newest to oldest

      # Optional local model: download both files into the Hugging Face cache first.
      #   hf download unsloth/Muse-Glimmer-1.5-30B-GGUF Muse-Glimmer-1.5-30B-UD-Q4_K_XL.gguf \
      #     mmproj-Muse-Glimmer-1.5-30B-BF16.gguf --revision 2dd5a0f81302c37277e463196ef0f0fe71d331ee
      # Vision requires ggml-org/llama.cpp#35153 or later.
      "muse-glimmer:1.5-30b":
        name: "Muse Glimmer 1.5 30B · llama.cpp"
        description: "UD-Q4_K_XL GGUF with vision and 256K context."
        cmd: |
          ${museGlimmerCmd "--ctx-size 262144"}

      # Also download dflash-Muse-Glimmer-1.5-30B-Q4_K_M.gguf at the same revision.
      "muse-glimmer:1.5-30b-dflash2":
        name: "Muse Glimmer 1.5 30B · llama.cpp DFlash2 (experimental)"
        description: "Opt-in DFlash2 variant with 1M context and Q8_0 target KV cache for A/B testing."
        cmd: |
          ${museGlimmerCmd "--ctx-size 1048576\n--cache-type-k q8_0\n--cache-type-v q8_0"}
          --spec-draft-model ${museGlimmer}/dflash-Muse-Glimmer-1.5-30B-Q4_K_M.gguf
          --spec-type draft-dflash2
          --spec-draft-n-max 7

      "muse-glimmer:1.5-30b-turbo":
        name: "Muse Glimmer 1.5 30B · Turbo (Docker)"
        description: "Opt-in text-only DFlash profile with 256K context on GPU 0."
        cmd: "${lib.getExe glimmerTurbo} ''${PORT}"
        proxy: "http://127.0.0.1:''${PORT}"
        capabilities:
          in: [text]
          out: [text]
          context: 262144
        concurrencyLimit: 1

      # Released 2026-12-03. Qwen4 35B-A3B MoE (3B active, 1M native context,
      # vision, 20B n-gram engram, embedded MTP).
      # UD-Q5_K_XL: 27.84 GB GPU weights (with embedded Q6_K MTP head) +
      # 15.36 GB Q5_1 engram split. llama.cpp auto-discovers the 0.90 GB
      # mmproj-BF16.gguf from the same Hugging Face repo and runs it on GPU 0
      # with --image-min-tokens 1024. All 42/42 layers offload to GPU at 256K
      # context with --batch-size 4096 and --ubatch-size 512. Compared with
      # 2048/1024, this saves ~1.6 GiB of VRAM across both RTX 3090s
      # (~1 GiB on GPU 1) and improves long-prompt prefill.
      # Needs mainline llama.cpp with ggml-org/llama.cpp#33626 or later.
      # Source: https://huggingface.co/unsloth/Qwen4-35B-A3B-GGUF
      # llama.cpp marks per_layer_token_embd TENSOR_READ_LAZY, so --load-mode mmap
      # and --lazy-mode on keep the engram lazily mmap'd on CPU without -ot,
      # which would abort --fit.
      # Sampling follows Unsloth's thinking-mode recommendation. The chat
      # template defaults to reasoning_effort=high with preserve_thinking enabled.
      # Omit --chat-template-kwargs so callers can pass reasoning_effort=off.
      # 2026-12-07: Qwen MTP update (e45bb952) + updated Unsloth GGUF raised 3rd-token draft acceptance 0.16 -> ~0.55.
      # Mean accepted length 2.51 -> 3.07, decode 192 -> 221 tok/s; --spec-draft-n-max 3 matches Unsloth's updated MTP default.
      "qwen4:35b-a3b":
        name: "Qwen4 35B-A3B · llama.cpp"
        description: "UD-Q5_K_XL GGUF with Q5_1 engram (SSD mmap), vision, and MTP."
        cmd: |
          ${pkgs.llama-cpp}/bin/llama-server
          --hf-repo unsloth/Qwen4-35B-A3B-GGUF
          --hf-file UD-Q5_K_XL/Qwen4-35B-A3B-UD-Q5_K_XL-00001-of-00002.gguf
          --image-min-tokens 1024
          --port ''${PORT}
          --ctx-size 262144
          --fit on
          --fit-target 1024,1024
          --parallel 1
          --batch-size 4096
          --ubatch-size 512
          --flash-attn on
          --cache-type-k q8_0
          --cache-type-v q8_0
          --split-mode layer
          --load-mode mmap
          --lazy-mode on
          --spec-type draft-mtp
          --spec-draft-n-max 3
          --temp 1.0
          --top-p 0.95
          --top-k 20
          --min-p 0.0
          --presence-penalty 0.0
          --repeat-penalty 1.0
          --jinja

      # Deploy basnijholt/ai-lab strata/ to /var/lib/strata/current, then run
      # /var/lib/strata/current/bin/strata-prepare-qwen4 once as basnijholt.
      "qwen4:35b-a3b-strata":
        name: "Qwen4 35B-A3B · Strata"
        description: "Packed UD-Q5_K_XL GGUF with Q5_1 engram (SSD mmap), vision, and MTP."
        cmd: "${strataSwap} --port ''${PORT}"
        proxy: "http://127.0.0.1:''${PORT}"
        checkEndpoint: /health
        capabilities:
          in: [text, image]
          out: [text]
          tools: true
          context: 262144
        unloadTimeout: 120
        concurrencyLimit: 100

      # Source: https://huggingface.co/AtomicChat/Qwen4-35B-A3B-Uncensored-GGUF
      # AD-Q5_K_M: 28.29 GB GPU weights + 15.36 GB Q5_1 engram split + 0.90 GB BF16 vision projector.
      #   hf download AtomicChat/Qwen4-35B-A3B-Uncensored-GGUF Qwen4-35B-A3B-Uncensored-AD-Q5_K_M-00001-of-00002.gguf \
      #     Qwen4-35B-A3B-Uncensored-AD-Q5_K_M-00002-of-00002.gguf \
      #     mmproj-Qwen4-35B-A3B-BF16.gguf --revision 220263cd4e7087d6f95292b1facd6445b2326a07
      # Keep --spec-draft-n-max 2: AtomicChat used the Dec 3 base checkpoint (849378c8), before the Dec 7 MTP update.
      "qwen4:35b-a3b-uncensored":
        name: "Qwen4 35B-A3B · llama.cpp · Uncensored"
        description: "AtomicChat AD-Q5_K_M GGUF with Q5_1 engram (SSD mmap), vision, and MTP."
        cmd: |
          ${pkgs.llama-cpp}/bin/llama-server
          --model ${atomicQwen4Uncensored}/Qwen4-35B-A3B-Uncensored-AD-Q5_K_M-00001-of-00002.gguf
          --mmproj ${atomicQwen4Uncensored}/mmproj-Qwen4-35B-A3B-BF16.gguf
          --image-min-tokens 1024
          --port ''${PORT}
          --ctx-size 262144
          --fit on
          --fit-target 1024,1024
          --parallel 1
          --batch-size 4096
          --ubatch-size 512
          --flash-attn on
          --cache-type-k q8_0
          --cache-type-v q8_0
          --split-mode layer
          --load-mode mmap
          --lazy-mode on
          --spec-type draft-mtp
          --spec-draft-n-max 2
          --temp 1.0
          --top-p 0.95
          --top-k 20
          --min-p 0.0
          --presence-penalty 0.0
          --repeat-penalty 1.0
          --jinja

      # Deploy basnijholt/ai-lab strata/ to /var/lib/strata/current, then run
      # /var/lib/strata/current/bin/strata-prepare-qwen4 --uncensored once as basnijholt.
      "qwen4:35b-a3b-uncensored-strata":
        name: "Qwen4 35B-A3B · Strata · Uncensored"
        description: "Packed AtomicChat AD-Q5_K_M GGUF with Q5_1 engram (SSD mmap), vision, and MTP."
        cmd: "${strataSwapUncensored} --port ''${PORT}"
        proxy: "http://127.0.0.1:''${PORT}"
        checkEndpoint: /health
        capabilities:
          in: [text, image]
          out: [text]
          tools: true
          context: 262144
        unloadTimeout: 120
        concurrencyLimit: 100

      # HyperInkling, a vLLM sm86 port; the recipe lives in the vllm-swap component
      # (stacks: club-3090-vllm/swap). Source: https://github.com/Pento95/HyperInkling
      "inkling-2:mini-vllm":
        name: "Inkling 2 Mini · vLLM (HyperInkling)"
        description: "INT4 GPTQ, DSpark, 128K context, GPU 0 only."
        cmd: "${vllmSwap} start inkling ''${PORT}"
        proxy: "http://127.0.0.1:''${PORT}"
        useModelName: "inkling-2-mini"
        capabilities:
          context: 131072
        ttl: 0
        unloadTimeout: 120

      # Released 2026-11-20. Thinking Machines' looped MoE: 26.4B total, 5.4B
      # active, 1M context, image input. UD-Q8_K_XL keeps the original
      # NVFP4/MXFP8 expert weights (lossless); size 22.9 GB.
      # Mainline llama.cpp reads only the Mainline_Support layout (the root
      # GGUFs need Unsloth's fork) and needs ggml-org/llama.cpp#32704.
      # Source: https://huggingface.co/unsloth/Inkling-2-Mini-GGUF/tree/main/Mainline_Support
      # Sampling follows Unsloth's recommendation (temp 1.0, no truncation).
      # Reasoning depth is the request's reasoning_effort (default high).
      # AtomicChat's per-tensor "Atomic Dynamic" quant: AD-Q6_K matches Q8_0 quality
      # (97.6% top-1 vs BF16) at 23.8 GB, so with --fit it sits fully on the two GPUs
      # with no experts on the CPU. Pinned to a repo revision; download it by hand:
      #   hf download AtomicChat/Inkling-2-Mini-GGUF Inkling-2-Mini-AD-Q6_K.gguf \
      #     mmproj-Inkling-2-Mini-F16.gguf --revision <rev>
      # Source: https://huggingface.co/AtomicChat/Inkling-2-Mini-GGUF
      "inkling-2:mini-atomic":
        name: "Inkling 2 Mini · llama.cpp (AtomicChat AD-Q6_K)"
        description: "AD-Q6_K GGUF, 128K context, vision, both GPUs."
        cmd: |
          ${pkgs.llama-cpp}/bin/llama-server
          --model ${atomicInkling}/Inkling-2-Mini-AD-Q6_K.gguf
          --mmproj ${atomicInkling}/mmproj-Inkling-2-Mini-F16.gguf
          --port ''${PORT}
          --ctx-size 131072
          --fit on
          --fit-target 2048,2048
          --parallel 1
          --batch-size 2048
          --ubatch-size 512
          --flash-attn on
          --cache-type-k q8_0
          --cache-type-v q8_0
          --split-mode layer
          --temp 1.0
          --top-p 1.0
          --top-k 0
          --min-p 0.0
          --jinja

      "inkling-2:mini":
        name: "Inkling 2 Mini · llama.cpp"
        description: "UD-Q8_K_XL GGUF with vision support."
        cmd: |
          ${pkgs.llama-cpp}/bin/llama-server
          --hf-repo unsloth/Inkling-2-Mini-GGUF
          --hf-file Mainline_Support/Inkling-2-Mini-UD-Q8_K_XL.gguf_file
          --mmproj-url https://huggingface.co/unsloth/Inkling-2-Mini-GGUF/resolve/main/mmproj-F16.gguf
          --port ''${PORT}
          --ctx-size 131072
          --fit on
          --fit-target 2048,2048
          --fit-ctx 16384
          --parallel 1
          --batch-size 2048
          --ubatch-size 512
          --flash-attn on
          --cache-type-k q8_0
          --cache-type-v q8_0
          --split-mode layer
          --temp 1.0
          --top-p 1.0
          --top-k 0
          --min-p 0.0
          --jinja

      "qwen38-vllm:27b-uncensored":
        name: "Qwen3.8 27B · vLLM · Uncensored"
        description: "AutoRound INT4, DFlash2, 256K context."
        cmd: "${vllmSwap} start uncensored ''${PORT}"
        proxy: "http://127.0.0.1:''${PORT}"
        useModelName: "qwen3.8-27b-uncensored"
        capabilities:
          context: 262144
        ttl: 0
        unloadTimeout: 120

      "qwen38-vllm:27b":
        name: "Qwen3.8 27B · vLLM"
        description: "AutoRound INT4, DFlash2, 256K context."
        cmd: "${vllmSwap} start normal ''${PORT}"
        proxy: "http://127.0.0.1:''${PORT}"
        useModelName: "qwen3.8-27b"
        capabilities:
          context: 262144
        ttl: 0
        unloadTimeout: 120

      # Abliterated Qwen3.8 27B with embedded MTP weights; size 20.7 GB.
      # Source: https://huggingface.co/huihui-ai/Huihui-Qwen3.8-27B-abliterated-GGUF
      "qwen38:27b-uncensored":
        name: "Qwen3.8 27B · llama.cpp · Uncensored"
        description: "Abliterated UD-Q5_K_XL GGUF with MTP drafting; text only."
        cmd: |
          ${pkgs.llama-cpp}/bin/llama-server
          --hf-repo huihui-ai/Huihui-Qwen3.8-27B-abliterated-GGUF
          --hf-file Huihui-Qwen3.8-27B-abliterated-UD-Q5_K_XL.gguf
          --no-mmproj
          --port ''${PORT}
          --ctx-size 0
          --fit on
          --fit-target 2048,2048
          --fit-ctx 16384
          --parallel 1
          --batch-size 2048
          --ubatch-size 512
          --flash-attn on
          --cache-type-k q8_0
          --cache-type-v q8_0
          --split-mode layer
          --temp 1.0
          --top-p 0.95
          --top-k 20
          --min-p 0.0
          --presence-penalty 0.0
          --repeat-penalty 1.0
          --spec-type draft-mtp
          --spec-draft-n-max 3
          --threads 1
          --chat-template-kwargs '{"enable_thinking":true}'
          --jinja

      # Uploaded 2026-08-14, size 20.2 GB, max ctx: 262144, layers: 64
      # Source: https://huggingface.co/unsloth/Qwen3.8-27B-GGUF
      # Thinking-mode sampling follows Unsloth's recommended settings.
      "qwen38:27b":
        name: "Qwen3.8 27B · llama.cpp"
        description: "UD-Q5_K_XL GGUF with vision support."
        cmd: |
          ${pkgs.llama-cpp}/bin/llama-server
          --hf-repo unsloth/Qwen3.8-27B-GGUF
          --hf-file Qwen3.8-27B-UD-Q5_K_XL.gguf
          --mmproj-url https://huggingface.co/unsloth/Qwen3.8-27B-GGUF/resolve/main/mmproj-F16.gguf
          --port ''${PORT}
          --ctx-size 0
          --fit on
          --fit-target 2048,2048
          --fit-ctx 16384
          --parallel 1
          --batch-size 2048
          --ubatch-size 512
          --flash-attn on
          --cache-type-k q8_0
          --cache-type-v q8_0
          --split-mode layer
          --temp 1.0
          --top-p 0.95
          --top-k 20
          --min-p 0.0
          --presence-penalty 0.0
          --repeat-penalty 1.0
          --threads 1
          --chat-template-kwargs '{"enable_thinking":true}'
          --jinja

      # QAT GGUF. Source: https://huggingface.co/unsloth/gemma-4-31B-it-qat-GGUF
      # Unsloth recommends UD-Q4_K_XL with temp=1.0, top_p=0.95, top_k=64.
      # Gemma 4 31B supports a 262144-token context window.
      "gemma-4:31b-q4":
        cmd: |
          ${pkgs.llama-cpp}/bin/llama-server
          --hf-repo unsloth/gemma-4-31B-it-qat-GGUF
          --hf-file gemma-4-31B-it-qat-UD-Q4_K_XL.gguf
          --mmproj-url https://huggingface.co/unsloth/gemma-4-31B-it-qat-GGUF/resolve/main/mmproj-F16.gguf
          --port ''${PORT}
          --ctx-size 0
          --fit on
          --fit-target 2048,2048
          --fit-ctx 262144
          --parallel 1
          --batch-size 2048
          --ubatch-size 512
          --flash-attn on
          --cache-type-k q8_0
          --cache-type-v q8_0
          --split-mode layer
          --temp 1.0
          --top-p 0.95
          --top-k 64
          --threads 1
          --chat-template-kwargs '{"enable_thinking": true}'
          --jinja

      # Legacy alias for the same Gemma 4 31B QAT model; thinking stays enabled.
      "gemma-4:31b-q4-nothink":
        cmd: |
          ${pkgs.llama-cpp}/bin/llama-server
          --hf-repo unsloth/gemma-4-31B-it-qat-GGUF
          --hf-file gemma-4-31B-it-qat-UD-Q4_K_XL.gguf
          --mmproj-url https://huggingface.co/unsloth/gemma-4-31B-it-qat-GGUF/resolve/main/mmproj-F16.gguf
          --port ''${PORT}
          --ctx-size 0
          --fit on
          --fit-target 2048,2048
          --fit-ctx 262144
          --parallel 1
          --batch-size 2048
          --ubatch-size 512
          --flash-attn on
          --cache-type-k q8_0
          --cache-type-v q8_0
          --split-mode layer
          --temp 1.0
          --top-p 0.95
          --top-k 64
          --threads 1
          --chat-template-kwargs '{"enable_thinking": true}'
          --jinja

      # QAT Heretic i1 GGUF. Source: https://huggingface.co/mradermacher/gemma-4-31B-it-qat-q4_0-unquantized-heretic-i1-GGUF
      "gemma-4:31b-q4-uncensored":
        cmd: |
          ${pkgs.llama-cpp}/bin/llama-server
          --hf-repo mradermacher/gemma-4-31B-it-qat-q4_0-unquantized-heretic-i1-GGUF
          --hf-file gemma-4-31B-it-qat-q4_0-unquantized-heretic.i1-Q4_K_M.gguf
          --no-mmproj
          --port ''${PORT}
          --ctx-size 0
          --fit on
          --fit-target 2048,2048
          --fit-ctx 262144
          --parallel 1
          --batch-size 2048
          --ubatch-size 512
          --flash-attn on
          --cache-type-k q8_0
          --cache-type-v q8_0
          --split-mode layer
          --temp 1.0
          --top-p 0.95
          --top-k 64
          --threads 1
          --chat-template-kwargs '{"enable_thinking":true}'
          --jinja

      # Uploaded 2026-05-29, size 6.9 GB, max ctx: 131072, layers: 48
      # Source: https://huggingface.co/unsloth/gemma-4-12b-it-GGUF/blob/main/gemma-4-12b-it-UD-Q4_K_XL.gguf
      "gemma-4:12b-q4":
        cmd: |
          ${pkgs.llama-cpp}/bin/llama-server
          --model-url https://huggingface.co/unsloth/gemma-4-12b-it-GGUF/resolve/main/gemma-4-12b-it-UD-Q4_K_XL.gguf
          --mmproj-url https://huggingface.co/unsloth/gemma-4-12b-it-GGUF/resolve/main/mmproj-F16.gguf
          --port ''${PORT}
          --ctx-size 65536
          --batch-size 2048
          --ubatch-size 512
          --threads 1
          --jinja

      # Uploaded 2026-06-13, size 7.5 GB, max ctx: 131072
      # Source: https://huggingface.co/mradermacher/gemma-4-12B-it-uncensored-heretic-GGUF
      "gemma-4:12b-q4-uncensored":
        cmd: |
          ${pkgs.llama-cpp}/bin/llama-server
          --hf-repo mradermacher/gemma-4-12B-it-uncensored-heretic-GGUF
          --hf-file gemma-4-12B-it-uncensored-heretic.Q4_K_M.gguf
          --mmproj-url https://huggingface.co/mradermacher/gemma-4-12B-it-uncensored-heretic-GGUF/resolve/main/gemma-4-12B-it-uncensored-heretic.mmproj-f16.gguf
          --port ''${PORT}
          --ctx-size 65536
          --batch-size 2048
          --ubatch-size 512
          --threads 1
          --jinja

      # Uploaded 2026-05-11, size 16.7 GB, max ctx: 262144, layers: 65
      # Qwen3.6 aliases keep mmproj enabled and speculative MTP disabled
      "qwen3.6:27b-q4":
        cmd: |
          ${pkgs.llama-cpp}/bin/llama-server
          --hf-repo unsloth/Qwen3.6-27B-MTP-GGUF
          --hf-file Qwen3.6-27B-UD-Q4_K_XL.gguf
          --mmproj-url https://huggingface.co/unsloth/Qwen3.6-27B-MTP-GGUF/resolve/main/mmproj-F16.gguf
          --chat-template-file /etc/llama-templates/qwen36-custom.jinja
          --port ''${PORT}
          --ctx-size 0
          --fit on
          --fit-target 2048,2048
          --fit-ctx 16384
          --parallel 1
          --batch-size 2048
          --ubatch-size 512
          --flash-attn on
          --cache-type-k q8_0
          --cache-type-v q8_0
          --split-mode layer
          --threads 1
          --jinja

      # Uploaded 2026-05-11, size 19.0 GB, max ctx: 262144, layers: 65
      "qwen3.6:27b-q5":
        cmd: |
          ${pkgs.llama-cpp}/bin/llama-server
          --hf-repo unsloth/Qwen3.6-27B-MTP-GGUF
          --hf-file Qwen3.6-27B-UD-Q5_K_XL.gguf
          --mmproj-url https://huggingface.co/unsloth/Qwen3.6-27B-MTP-GGUF/resolve/main/mmproj-F16.gguf
          --chat-template-file /etc/llama-templates/qwen36-custom.jinja
          --port ''${PORT}
          --ctx-size 0
          --fit on
          --fit-target 2048,2048
          --fit-ctx 16384
          --parallel 1
          --batch-size 2048
          --ubatch-size 512
          --flash-attn on
          --cache-type-k q8_0
          --cache-type-v q8_0
          --split-mode layer
          --threads 1
          --jinja

      # Uploaded 2026-05-11, size 16.7 GB, max ctx: 262144, layers: 65
      # Same Qwen3.6-27B MTP model with smaller UD-Q4_K_XL quant
      "qwen3.6:27b-q4-mtp":
        cmd: |
          ${pkgs.llama-cpp}/bin/llama-server
          --hf-repo unsloth/Qwen3.6-27B-MTP-GGUF
          --hf-file Qwen3.6-27B-UD-Q4_K_XL.gguf
          --no-mmproj
          --chat-template-file /etc/llama-templates/qwen36-custom.jinja
          --port ''${PORT}
          --ctx-size 0
          --fit on
          --fit-target 2048,2048
          --fit-ctx 16384
          --parallel 1
          --batch-size 2048
          --ubatch-size 512
          --flash-attn on
          --cache-type-k q8_0
          --cache-type-v q8_0
          --split-mode layer
          --spec-type draft-mtp
          --spec-draft-n-max 3
          --threads 1
          --jinja

      # Uploaded 2026-05-11, size 19.0 GB, max ctx: 262144, layers: 65
      # Qwen3.6-27B MTP model with UD-Q5_K_XL quant
      "qwen3.6:27b-q5-mtp":
        cmd: |
          ${pkgs.llama-cpp}/bin/llama-server
          --hf-repo unsloth/Qwen3.6-27B-MTP-GGUF
          --hf-file Qwen3.6-27B-UD-Q5_K_XL.gguf
          --no-mmproj
          --chat-template-file /etc/llama-templates/qwen36-custom.jinja
          --port ''${PORT}
          --ctx-size 200000
          --parallel 1
          --batch-size 2048
          --ubatch-size 512
          --flash-attn on
          --cache-type-k q8_0
          --cache-type-v q8_0
          --split-mode layer
          --spec-type draft-mtp
          --spec-draft-n-max 2
          --threads 1
          --jinja

      # Uploaded 2026-04-29, size 18.2 GB, max ctx: 262144, layers: 64
      # Qwen3.6-27B Heretic NEO-CODE fine-tune with Q5_K_M quant
      "qwen3.6:27b-q5-uncensored":
        cmd: |
          ${pkgs.llama-cpp}/bin/llama-server
          --hf-repo DavidAU/Qwen3.6-27B-Heretic-Uncensored-FINETUNE-NEO-CODE-Di-IMatrix-MAX-GGUF
          --hf-file Qwen3.6-27B-NEO-CODE-HERE-2T-OT-Q5_K_M.gguf
          --mmproj-url https://huggingface.co/DavidAU/Qwen3.6-27B-Heretic-Uncensored-FINETUNE-NEO-CODE-Di-IMatrix-MAX-GGUF/resolve/main/mmproj-BF16.gguf
          --chat-template-file /etc/llama-templates/qwen36-custom.jinja
          --port ''${PORT}
          --ctx-size 0
          --fit on
          --fit-target 2048,2048
          --fit-ctx 16384
          --parallel 1
          --batch-size 2048
          --ubatch-size 512
          --flash-attn on
          --cache-type-k q8_0
          --cache-type-v q8_0
          --split-mode layer
          --threads 1
          --jinja

      # Local Qwen3.6-27B style adapter for prose generation.
      "qwen36:27b-style":
        name: "Qwen3.6 27B · llama.cpp · Style"
        description: "Q5_K_M GGUF with the local style LoRA and custom chat template; text only."
        cmd: |
          ${pkgs.llama-cpp}/bin/llama-server
          --hf-repo DavidAU/Qwen3.6-27B-Heretic-Uncensored-FINETUNE-NEO-CODE-Di-IMatrix-MAX-GGUF
          --hf-file Qwen3.6-27B-NEO-CODE-HERE-2T-OT-Q5_K_M.gguf
          --no-mmproj
          --lora /home/basnijholt/.local/share/llama-adapters/qwen36-style-v1.gguf
          --chat-template-file /etc/llama-templates/qwen36-custom.jinja
          --port ''${PORT}
          --ctx-size 0
          --fit on
          --fit-target 2048,2048
          --fit-ctx 16384
          --parallel 1
          --batch-size 2048
          --ubatch-size 512
          --flash-attn on
          --cache-type-k q8_0
          --cache-type-v q8_0
          --split-mode layer
          --threads 1
          --chat-template-kwargs '{"enable_thinking":true}'
          --jinja

      # Uploaded 2026-05-11, size 21.3 GB, max ctx: 262144, layers: 41
      "qwen3.6:35b-a3b-q4":
        cmd: |
          ${pkgs.llama-cpp}/bin/llama-server
          --hf-repo unsloth/Qwen3.6-35B-A3B-MTP-GGUF
          --hf-file Qwen3.6-35B-A3B-UD-Q4_K_XL.gguf
          --mmproj-url https://huggingface.co/unsloth/Qwen3.6-35B-A3B-MTP-GGUF/resolve/main/mmproj-F16.gguf
          --chat-template-file /etc/llama-templates/qwen36-custom.jinja
          --port ''${PORT}
          --ctx-size 0
          --fit on
          --fit-target 2048,2048
          --fit-ctx 16384
          --parallel 1
          --batch-size 2048
          --ubatch-size 512
          --flash-attn on
          --cache-type-k q8_0
          --cache-type-v q8_0
          --split-mode layer
          --threads 1
          --jinja

      # Uploaded 2026-05-11, size 25.3 GB, max ctx: 262144, layers: 41
      "qwen3.6:35b-a3b-q5":
        cmd: |
          ${pkgs.llama-cpp}/bin/llama-server
          --hf-repo unsloth/Qwen3.6-35B-A3B-MTP-GGUF
          --hf-file Qwen3.6-35B-A3B-UD-Q5_K_XL.gguf
          --mmproj-url https://huggingface.co/unsloth/Qwen3.6-35B-A3B-MTP-GGUF/resolve/main/mmproj-F16.gguf
          --chat-template-file /etc/llama-templates/qwen36-custom.jinja
          --port ''${PORT}
          --ctx-size 0
          --fit on
          --fit-target 2048,2048
          --fit-ctx 16384
          --parallel 1
          --batch-size 2048
          --ubatch-size 512
          --flash-attn on
          --cache-type-k q8_0
          --cache-type-v q8_0
          --split-mode layer
          --threads 1
          --jinja

      # Uploaded 2026-05-11, size 21.3 GB, max ctx: 262144, layers: 41
      # Same Qwen3.6-35B-A3B MTP model with smaller UD-Q4_K_XL quant
      "qwen3.6:35b-a3b-q4-mtp":
        cmd: |
          ${pkgs.llama-cpp}/bin/llama-server
          --hf-repo unsloth/Qwen3.6-35B-A3B-MTP-GGUF
          --hf-file Qwen3.6-35B-A3B-UD-Q4_K_XL.gguf
          --no-mmproj
          --chat-template-file /etc/llama-templates/qwen36-custom.jinja
          --port ''${PORT}
          --ctx-size 0
          --fit on
          --fit-target 2048,2048
          --fit-ctx 16384
          --parallel 1
          --batch-size 2048
          --ubatch-size 512
          --flash-attn on
          --cache-type-k q8_0
          --cache-type-v q8_0
          --split-mode layer
          --spec-type draft-mtp
          --spec-draft-n-max 3
          --threads 1
          --jinja

      # Uploaded 2026-05-11, size 25.3 GB, max ctx: 262144, layers: 41
      # Qwen3.6-35B-A3B MTP MoE model with UD-Q5_K_XL quant, split across both 3090s
      "qwen3.6:35b-a3b-q5-mtp":
        cmd: |
          ${pkgs.llama-cpp}/bin/llama-server
          --hf-repo unsloth/Qwen3.6-35B-A3B-MTP-GGUF
          --hf-file Qwen3.6-35B-A3B-UD-Q5_K_XL.gguf
          --no-mmproj
          --chat-template-file /etc/llama-templates/qwen36-custom.jinja
          --port ''${PORT}
          --ctx-size 0
          --fit on
          --fit-target 2048,2048
          --fit-ctx 16384
          --parallel 1
          --batch-size 2048
          --ubatch-size 512
          --flash-attn on
          --cache-type-k q8_0
          --cache-type-v q8_0
          --split-mode layer
          --spec-type draft-mtp
          --spec-draft-n-max 3
          --threads 1
          --jinja

      # Uploaded 2026-04-17, size 19.7 GB, max ctx: 262144, layers: 40
      # HauhauCS uncensored Qwen3.6-35B-A3B model with Q4_K_M quant
      "qwen3.6:35b-a3b-q4-uncensored":
        cmd: |
          ${pkgs.llama-cpp}/bin/llama-server
          -hf HauhauCS/Qwen3.6-35B-A3B-Uncensored-HauhauCS-Aggressive:Q4_K_M
          --mmproj-url https://huggingface.co/HauhauCS/Qwen3.6-35B-A3B-Uncensored-HauhauCS-Aggressive/resolve/main/mmproj-Qwen3.6-35B-A3B-Uncensored-HauhauCS-Aggressive-f16.gguf
          --chat-template-file /etc/llama-templates/qwen36-custom.jinja
          --port ''${PORT}
          --ctx-size 0
          --fit on
          --fit-target 2048,2048
          --fit-ctx 16384
          --parallel 1
          --batch-size 2048
          --ubatch-size 512
          --flash-attn on
          --cache-type-k q8_0
          --cache-type-v q8_0
          --split-mode layer
          --threads 1
          --jinja

      # Uploaded 2026-01-20, size 16.3 GB, max ctx: 202752, layers: 47
      # GLM-4.7-Flash - Fixed with scoring_func sigmoid metadata
      # General use: --temp 1.0 --top-p 0.95, Tool-calling: --temp 0.7 --top-p 1.0
      "glm-4.7-flash:q4":
        cmd: |
          ${pkgs.llama-cpp}/bin/llama-server
          -hf unsloth/GLM-4.7-Flash-GGUF:UD-Q4_K_XL
          --port ''${PORT}
          --ctx-size 200000
          --batch-size 2048
          --ubatch-size 512
          --temp 1.0
          --top-p 0.95
          --min-p 0.01
          --threads 1
          --jinja

      # Uploaded 2025-12-15, size 21.3 GB, max ctx: 1048576, layers: 52
      "nemotron-3-nano:30b-q4":
        cmd: |
          ${pkgs.llama-cpp}/bin/llama-server
          -hf unsloth/Nemotron-3-Nano-30B-A3B-GGUF:UD-Q4_K_XL
          --port ''${PORT}
          --ctx-size 65536
          --batch-size 2048
          --ubatch-size 512
          --threads 1
          --jinja

      # Uploaded 2025-12-10, size 13.5 GB, max ctx: 393216, layers: 40
      "devstral-2:24b-q4":
        cmd: |
          ${pkgs.llama-cpp}/bin/llama-server
          -hf unsloth/Devstral-Small-2-24B-Instruct-2512-GGUF:UD-Q4_K_XL
          --port ''${PORT}
          --ctx-size 65536
          --jinja

      # Uploaded 2025-12-10, size 57.7 GB, max ctx: 262144, layers: 88
      "devstral-2:123b":
        cmd: |
          ${pkgs.llama-cpp}/bin/llama-server
          -hf unsloth/Devstral-2-123B-Instruct-2512-GGUF:UD-Q3_K_XL
          --port ''${PORT}
          --ctx-size 65536
          --batch-size 512
          --ubatch-size 512
          --split-mode layer
          --tensor-split 1.3,3
          --threads 8
          --jinja

      # Uploaded 2026-10-06, size 0.3 GB, max ctx: 8192
      # Text only: --no-mmproj skips the 0.6 GB vision/audio projector. Needs
      # gemma-embedding2 support (ggml-org/llama.cpp#30054). A non-causal model
      # needs its whole input in one ubatch, so inputs are capped at 4K tokens:
      # the 8K ubatch's 1 GB compute buffer does not fit beside vLLM, while
      # 4K uses about 1 GB in total. It runs on GPU 0, which has more room
      # than GPU 1: Qwen3-ASR on GPU 1 needs headroom for activations, and
      # transcribing clips over ~10 s ran out of CUDA memory there.
      # Clients add the query/document prompts themselves.
      "embeddinggemma-2":
        cmd: |
          ${pkgs.llama-cpp}/bin/llama-server
          -hf ggml-org/embeddinggemma-2-GGUF:Q8_0
          --no-mmproj
          --port ''${PORT}
          --embeddings
          --ctx-size 16384
          --parallel 4
          --batch-size 4096
          --ubatch-size 4096
        env:
          - "CUDA_VISIBLE_DEVICES=0"
        ttl: 0

      # settings: https://www.reddit.com/r/LocalLLaMA/comments/1oo7kqy/comment/nn2dn8l/
      # settings: https://www.reddit.com/r/LocalLLaMA/comments/1n61mm7/comment/nc99fji/
      # question: https://www.reddit.com/r/LocalLLaMA/comments/1ow1v5i/help_whats_the_absolute_cheapest_build_to_run_oss/

      # Uploaded 2025-08-05, size 68.0 GB, max ctx: 131072, layers: 47
      "glm-4.5-air:ud-q4_k_xl":
        cmd: |
          ${pkgs.llama-cpp}/bin/llama-server
          -hf unsloth/GLM-4.5-Air-GGUF
          --hf-file UD-Q4_K_XL/GLM-4.5-Air-UD-Q4_K_XL-00001-of-00002.gguf
          --port ''${PORT}
          --ctx-size 131072
          --batch-size 2048
          --ubatch-size 512
          --tensor-split 28,20
          --n-cpu-moe 20
          --no-mmap
          --no-context-shift
          --swa-full
          --threads 8
          --jinja

      # Uploaded 2025-08-02, size 11.3 GB, max ctx: 131072, layers: 24
      "gpt-oss-low:20b":
        cmd: |
          ${pkgs.llama-cpp}/bin/llama-server
          -hf ggml-org/gpt-oss-20b-GGUF
          --port ''${PORT}
          --ctx-size 0
          --batch-size 4096
          --ubatch-size 2048
          --threads 1
          --chat-template-kwargs '{"reasoning_effort": "low"}'
          --jinja

      # Uploaded 2025-08-02, size 11.3 GB, max ctx: 131072, layers: 24
      "gpt-oss-medium:20b":
        cmd: |
          ${pkgs.llama-cpp}/bin/llama-server
          -hf ggml-org/gpt-oss-20b-GGUF
          --port ''${PORT}
          --ctx-size 0
          --batch-size 4096
          --ubatch-size 2048
          --threads 1
          --chat-template-kwargs '{"reasoning_effort": "medium"}'
          --jinja

      # Uploaded 2025-08-02, size 11.3 GB, max ctx: 131072, layers: 24
      "gpt-oss-high:20b":
        cmd: |
          ${pkgs.llama-cpp}/bin/llama-server
          -hf ggml-org/gpt-oss-20b-GGUF
          --port ''${PORT}
          --ctx-size 0
          --batch-size 4096
          --ubatch-size 2048
          --threads 1
          --chat-template-kwargs '{"reasoning_effort": "high"}'
          --jinja

      # Uploaded 2025-08-02, size 59.0 GB, max ctx: 131072, layers: 36
      "gpt-oss:120b":
        cmd: |
          ${pkgs.llama-cpp}/bin/llama-server
          -hf ggml-org/gpt-oss-120b-GGUF
          --port ''${PORT}
          --ctx-size 65536
          --batch-size 512
          --ubatch-size 512
          --split-mode layer
          --tensor-split 1.3,3
          --n-cpu-moe 15
          --threads 8
          --chat-template-kwargs '{"reasoning_effort": "high"}'
          --jinja

      # Uploaded 2025-07-07, size 13.3 GB, max ctx: 131072, layers: 40
      "devstral:24b":
        cmd: |
          ${pkgs.llama-cpp}/bin/llama-server
          --hf-repo mistralai/Devstral-Small-2507_gguf:Q4_K_M
          --port ''${PORT}
          --ctx-size 65536
          --jinja

      # Uploaded 2025-05-09, size 13.3 GB, max ctx: 32768, layers: 40
      "dolphin-mistral:24b":
        cmd: |
          ${pkgs.llama-cpp}/bin/llama-server
          --hf-repo bartowski/cognitivecomputations_Dolphin-Mistral-24B-Venice-Edition-GGUF:Q4_K_M
          --port ''${PORT}
          --ctx-size 65536
          --jinja

      # Uploaded 2024-10-31, size 0.1 GB, max ctx: 8192, layers: 30
      "smollm2:135m":
        cmd: |
          ${pkgs.llama-cpp}/bin/llama-server
          --hf-repo unsloth/SmolLM2-135M-Instruct-GGUF:Q8_0
          --port ''${PORT}
          --ctx-size 0

    healthCheckTimeout: 28800  # 8 hours for large model download + loading

    # TTL keeps models in memory for specified seconds after last use
    globalTTL: 3600  # Keep models loaded for 1 hour (like OLLAMA_KEEP_ALIVE)

    # Groups allow running multiple models simultaneously
    groups:
      embedding:
        # Keep embedding model always loaded alongside any other model
        persistent: true  # Prevents other groups from unloading this
        swap: false       # Don't swap models within this group
        exclusive: false  # Don't unload other groups when loading this
        members:
          - "embeddinggemma-2"
  '';

  # Keep the locally built Turbo image even when the model is unloaded.
  virtualisation.docker.autoPrune.flags = [
    "--all"
    "--filter=label!=turbo.sha=3e5dfe8808c09177b22c5d15e392531f2af3c576"
  ];

  systemd.services.llama-swap = {
    description = "llama-swap - OpenAI compatible proxy with automatic model swapping";
    after = [ "network.target" ];
    wantedBy = [ "multi-user.target" ];
    reloadTriggers = [ config.environment.etc."llama-swap/config.yaml".source ];
    serviceConfig = {
      Type = "simple";
      User = "basnijholt";
      Group = "users";
      ExecStart = "${pkgs.llama-swap}/bin/llama-swap --config /etc/llama-swap/config.yaml --listen 0.0.0.0:9292";
      ExecReload = "${pkgs.coreutils}/bin/kill -HUP $MAINPID";
      ExecStopPost = lib.mkBefore [ "-${lib.getExe glimmerTurbo} cleanup" ];
      Restart = "always";
      RestartSec = 10;
      # Environment for CUDA support
      Environment = [
        "PATH=/run/current-system/sw/bin"
        "LD_LIBRARY_PATH=/run/opengl-driver/lib:/run/opengl-driver-32/lib"
        # llama-swap can use both GPUs (0,1), but Ollama is restricted to GPU 0
      ];
      # Environment needs access to cache directories for model downloads
      # Simplified security settings to avoid namespace issues
      PrivateTmp = true;
      NoNewPrivileges = true;
    };
  };
}
