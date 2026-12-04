{
  lib,
  stdenvNoCC,
  cudaPackages,
  autoAddDriverRunpath,
  cmake,
  ninja,
  makeWrapper,
  python3,
  zstd,
  version,
  src,
}:

let
  # Build the distinct engine geometries separately: both CMake targets are
  # named `strata`, and Python-only packaging changes need not recompile either.
  native =
    name: source: target: flags:
    cudaPackages.backendStdenv.mkDerivation (
      {
        pname = name;
        inherit version src;
        strictDeps = true;
        nativeBuildInputs = [
          autoAddDriverRunpath
          cmake
          ninja
          cudaPackages.cuda_nvcc
        ];
        buildInputs = [
          zstd
          cudaPackages.cccl
          cudaPackages.cuda_cudart
          cudaPackages.libcublas
        ];
        cmakeDir = "../${source}";
        cmakeFlags = [
          "-DCMAKE_C_FLAGS=-march=znver2"
          "-DCMAKE_CXX_FLAGS=-march=znver2"
          "-DCMAKE_CUDA_FLAGS=-Xcompiler=-march=znver2"
          "-DCMAKE_CUDA_ARCHITECTURES=86-real"
          "-DCMAKE_CUDA_RUNTIME_LIBRARY=Shared"
        ]
        ++ flags;
        ninjaFlags = [ target ];
        installPhase = ''
          runHook preInstall
          install -Dm755 ${lib.optionalString (target == "strata-vision") "bin/"}${target} "$out/bin/${name}"
          runHook postInstall
        '';
      }
      // lib.optionalAttrs (source == "engine") {
        postPatch = ''
          # v0.2.26 passes help text as an fprintf format string; this unescaped
          # percent crashes both geometries before --help completes.
          substituteInPlace engine/src/program/generate.cpp \
            --replace-fail 'Decode about 3% slower' 'Decode about 3%% slower'
        '';
      }
    );
  engine =
    name: flags:
    native name "engine" "strata" (
      [
        "-DSTRATA_ENABLE_CUDA=ON"
        "-DSTRATA_BUILD_TESTS=OFF"
        "-DSTRATA_NATIVE_EXPERTS=ON"
        "-DSTRATA_Q6K_EXPERTS=ON"
        "-DSTRATA_BUILD_INKLING=OFF"
      ]
      ++ flags
    );
  defaultEngine = engine "strata-engine" [ ];
  ggufEngine = engine "strata-q4-lite-engine" [ "-DSTRATA_GEOMETRY=q4_lite" ];
  standalone = native "strata-q4-lite" "engine/src/q4lite" "strata-q4-lite" [
    "-DQ4LITE_CUDA_ARCH=86-real"
  ];
  vision = native "strata-vision" "terminal/tools/vision" "strata-vision" [
    "-DSTRATA_VISION_CUDA=ON"
  ];
  python = python3.withPackages (
    ps: with ps; [
      jinja2
      numpy
      pillow
      psutil
      pyyaml
      regex
      requests
      tqdm
      truststore
      zstandard
    ]
  );
in
stdenvNoCC.mkDerivation {
  pname = "strata";
  inherit version src;
  nativeBuildInputs = [ makeWrapper ];
  dontBuild = true;

  postPatch = ''
    # setup's quant catalog does not list UD-Q5_K_XL. A custom --native
    # Qwen4 GGUF still uses the GGUF (rather than standalone .strata) flags.
    substituteInPlace terminal/serve/qwen4_kind.py \
      --replace-fail '    be = str(cfg.get("backend") or "cuda").lower()' \
        $'    if build is None and "--native" in args:\n        build = qwen4_family.GGUF_BUILD\n    be = str(cfg.get("backend") or "cuda").lower()' \
      --replace-fail 'gguf = qwen4_family.is_gguf_build(qwen4_family.build_of_model_name(cfg.get("model_name")))' \
        'gguf = qwen4_family.is_gguf_build(build)'

    # The proxy accepts untrusted image references. Guard both entry points:
    # request preparation can call download() directly, bypassing load().
    inlineOnlyGuard=$'        if os.environ.get("STRATA_INLINE_IMAGES_ONLY") == "1":\n            raise ValueError("only inline data: image URLs are allowed")\n'
    substituteInPlace terminal/serve/server.py \
      --replace-fail '        if source.startswith(("http://", "https://")):' \
        "$inlineOnlyGuard"'        if source.startswith(("http://", "https://")):' \
      --replace-fail '        too_big = f"the image URL' \
        "$inlineOnlyGuard"'        too_big = f"the image URL'
  '';

  installPhase = ''
    runHook preInstall
    share="$out/share/strata"
    mkdir -p "$out/bin" "$share/engine/third_party"
    cp -r terminal tools "$share/"
    cp -r engine/third_party/strata-gguf-py "$share/engine/third_party/"
    install -m644 ${./strata-prepare-qwen4.py} "$share/terminal/tools/prepare_pc_qwen4.py"

    ln -s ${defaultEngine}/bin/strata-engine "$out/bin/strata"
    # The server reserves the strata-q4-lite prefix for the standalone
    # engine and selects a different wire protocol based on that prefix.
    ln -s ${ggufEngine}/bin/strata-q4-lite-engine "$out/bin/strata-qwen4-gguf"
    ln -s ${standalone}/bin/strata-q4-lite "$out/bin/strata-q4-lite"
    ln -s ${vision}/bin/strata-vision "$out/bin/strata-vision"
    makeWrapper ${python}/bin/python3 "$out/bin/strata-server" \
      --add-flags "$share/terminal/serve/server.py"
    makeWrapper ${python}/bin/python3 "$out/bin/strata-prepare-qwen4" \
      --add-flags "$share/terminal/tools/prepare_pc_qwen4.py"
    runHook postInstall
  '';

  meta = {
    description = "Strata CUDA model runtime and OpenAI-compatible server (Zen 2, sm_86)";
    homepage = "https://github.com/Niko1221/Strata";
    license = lib.licenses.mit;
    platforms = [ "x86_64-linux" ];
  };
}
