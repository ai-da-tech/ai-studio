#!/bin/bash
# Build the CPU training tool from the same upstream project as the inference engine.
set -euo pipefail
target="${1:?destination app bundle}"
cache="${STUDIO_TRAINER_CACHE:-$HOME/Library/Caches/tech.ai-da.studio/trainer}/b12977-26-v1"
mkdir -p "$cache" "$target/Contents/Helpers" "$target/Contents/Resources"
(
    cd "$cache"
    if [ ! -f source.tgz ]; then
        curl --fail --location --retry 3 https://codeload.github.com/ggml-org/llama.cpp/tar.gz/refs/tags/b12977 -o source.tmp
        mv source.tmp source.tgz
    fi
    echo '1c4ba891dd2411e1f09cf1b3c914439a272a0aaffd13f7314a1e1aea1b1e2f8d  source.tgz' | shasum -a 256 -c -
    if [ ! -d src ]; then
        staging="$(mktemp -d ./src.XXXXXX)"
        tar xzf source.tgz -C "$staging" --strip-components=1
        mv "$staging" src
    fi
    cmake -S src -B arm64 -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_DEPLOYMENT_TARGET=26.0 \
        -DCMAKE_OSX_ARCHITECTURES=arm64 -DBUILD_SHARED_LIBS=OFF -DGGML_NATIVE=OFF \
        -DGGML_OPENMP=OFF -DGGML_CCACHE=OFF -DGGML_METAL=OFF -DLLAMA_BUILD_TESTS=OFF -DLLAMA_BUILD_SERVER=OFF -DLLAMA_OPENSSL=OFF
    cmake --build arm64 --target llama-finetune -j 6
)
install -m 755 "$cache/arm64/bin/llama-finetune" "$target/Contents/Helpers/llama-finetune"
cp "$cache/src/LICENSE" "$target/Contents/Resources/llama.cpp-LICENSE.txt"
