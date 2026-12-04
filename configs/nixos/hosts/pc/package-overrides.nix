# PC-specific package overrides (CUDA, custom packages)
# Note: allowUnfree is set in common/nixpkgs.nix
{ ... }:

{
  nixpkgs.config = {
    cudaSupport = true;
    # Build CUDA kernels only for the RTX 3090 instead of every supported GPU;
    # this trades cache.nixos-cuda.org hits for ~10x faster local CUDA builds.
    cudaCapabilities = [ "8.6" ];
    packageOverrides = pkgs: {
      ollama =
        (pkgs.ollama.override {
          # RTX 3090: sm_86 SASS only, no compute_86 PTX.
          cudaArches = [ "sm_86-real" ];
        }).overrideAttrs
          (
            oldAttrs:
            let
              # Keep this llama.cpp tag aligned with the release's
              # LLAMA_CPP_VERSION; nixpkgs' postPatch checks that they match.
              llamaCppSrc = pkgs.fetchFromGitHub {
                owner = "ggml-org";
                repo = "llama.cpp";
                tag = "b12973";
                hash = "sha256-sgTY3x8G5wCiMdUd33k+OYpYAS4Z6Z3jnHBx0GTHZrc=";
              };
            in
            rec {
              version = "0.40.21";
              src = pkgs.fetchFromGitHub {
                owner = "ollama";
                repo = "ollama";
                rev = "v${version}";
                hash = "sha256-Xz5NVnrMuJIWb5iMhsDB/66d2V4rzuiRJUI7nxVaznk=";
              };
              vendorHash = "sha256-uve9hwFUf+AJC05tu8R5jii6llDGyEe3ZCxnnvede78=";
              # llama.cpp >= b12651 includes nvml.h in ggml-cuda (loaded at
              # runtime via dlopen), which nixpkgs' ollama does not provide yet.
              buildInputs = oldAttrs.buildInputs ++ [ pkgs.cudaPackages.cuda_nvml_dev ];
              doCheck = false;
              # Build one CPU module for the Ryzen 9 3900X (Zen 2).
              cmakeFlags = [
                "-DGGML_CPU_ALL_VARIANTS=OFF"
                "-DGGML_SSE42=ON"
                "-DGGML_AVX=ON"
                "-DGGML_AVX2=ON"
                "-DGGML_FMA=ON"
                "-DGGML_F16C=ON"
                "-DGGML_BMI2=ON"
              ];
              # Stage native payloads only; buildGoModule builds the Go binary.
              preBuild =
                pkgs.lib.replaceString "cmake --build build -j $NIX_BUILD_CORES"
                  "cmake --build build -j $NIX_BUILD_CORES --target ollama-llama-server-local ollama-llama-server-backends"
                  oldAttrs.preBuild;
              passthru = oldAttrs.passthru // {
                inherit llamaCppSrc;
                llamaCppVersion = llamaCppSrc.tag;
              };
            }
          );

      # Override llama-cpp to the latest release with CUDA support.
      llama-cpp =
        (pkgs.llama-cpp.override {
          cudaSupport = true;
          rocmSupport = false;
          metalSupport = false;
          # This package is deployed only on this Ryzen 9 3900X host. Build
          # one Zen 2 backend instead of nixpkgs' portable dispatch bundle.
          cpuArchDynamicDispatch = false;
          # Enable BLAS for optimized CPU layer performance (OpenBLAS)
          # This is crucial for models using split-mode or CPU offloading
          blasSupport = true;
        }).overrideAttrs
          (oldAttrs: rec {
            # Tracks master, not releases: release tags lag master by hours
            # and skip build numbers. version is the build number (commit
            # count) of rev; update-overrides.py updates both.
            version = "12974";
            src = pkgs.fetchFromGitHub {
              owner = "ggml-org";
              repo = "llama.cpp";
              rev = "72a780e6a6b5e64aee96379f67765760003d7948";
              hash = "sha256-0Js19cSv/Msuf4s/1wFANv0hq0c+vSG9fLOOBOiQsjg=";
              leaveDotGit = true;
              postFetch = ''
                git -C "$out" rev-parse --short HEAD > $out/COMMIT
                find "$out" -name .git -print0 | xargs -0 rm -rf
              '';
            };
            # ggml-cuda includes nvml.h (loaded at runtime via dlopen), which
            # nixpkgs' llama-cpp does not provide yet.
            buildInputs = oldAttrs.buildInputs ++ [ pkgs.cudaPackages.cuda_nvml_dev ];
            npmRoot = "ui/apps/chat";
            npmDepsHash = "sha256-ogXf1Ay3TnCLbkMcXVHdZhxL3PzJdlMT+RyXpcy/Qrw=";
            # nixpkgs hardcodes the build number and commit of its own
            # release. Report ours in `llama-server --version`, `/props`,
            # and the web UI; flags appended later win in CMake.
            preConfigure = ''
              pushd ${npmRoot}
              LLAMA_BUILD_NUMBER=${version} npm run build
              popd
              cmakeFlagsArray+=("-DLLAMA_BUILD_COMMIT=$(cat COMMIT)")
            '';
            doCheck = false;
            # Target this host explicitly (Zen 2 CPU, RTX 3090 GPU). Replace
            # the inherited test and CUDA flags rather than relying on flag order.
            cmakeFlags =
              (builtins.filter (
                flag: builtins.match "-D(LLAMA_BUILD_TESTS|CMAKE_CUDA_ARCHITECTURES)(:[^=]+)?=.*" flag == null
              ) (oldAttrs.cmakeFlags or [ ]))
              ++ [
                "-DCMAKE_C_FLAGS=-march=znver2"
                "-DCMAKE_CXX_FLAGS=-march=znver2"
                "-DCMAKE_CUDA_ARCHITECTURES=86-real" # RTX 3090: sm_86 SASS only, no compute_86 PTX
                "-DLLAMA_BUILD_TESTS=OFF"
                "-DLLAMA_BUILD_NUMBER=${version}"
              ];
          });

      # whisper-cpp builds on llama-cpp's ggml. The llama-cpp override above
      # drops GGML_BACKEND_DL, so linking against it needs libcuda.so.1, which
      # the sandbox lacks. Only ffmpeg-full uses whisper-cpp here, so use the
      # cached CPU build on top of the stock llama-cpp.
      whisper-cpp = pkgs.whisper-cpp.override {
        cudaSupport = false;
        llama-cpp = pkgs.llama-cpp;
      };

      # llama-swap from GitHub releases
      llama-swap =
        let
          version = "278";
        in
        pkgs.runCommand "llama-swap" { } ''
          mkdir -p $out/bin
          tar -xzf ${
            pkgs.fetchurl {
              url = "https://github.com/mostlygeek/llama-swap/releases/download/v${version}/llama-swap_${version}_linux_amd64.tar.gz";
              hash = "sha256-wbQl+dOpAmnZ8Vfie/f9KnDxsWV8Ly8SSL3vOTtuGmU=";
            }
          } -C $out/bin
          chmod +x $out/bin/llama-swap
        '';
    };
  };
}
