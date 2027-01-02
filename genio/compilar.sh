#!/bin/sh
# Compila o génio para ../Resources, de onde o Xcode o copia para a aplicação.
# As bibliotecas do llama.cpp (1.3.0) estão em ../tocaTintas.xcodeproj/Frameworks:
#   cmake -B constr -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF -DGGML_OPENMP=OFF -DGGML_METAL_EMBED_LIBRARY=ON
#   -DLLAMA_BUILD_COMMON=OFF -DLLAMA_BUILD_TOOLS=OFF -DLLAMA_BUILD_TESTS=OFF -DLLAMA_BUILD_EXAMPLES=OFF -DCMAKE_OSX_DEPLOYMENT_TARGET=27.0
cd "$(dirname "$0")" || exit 1
F=../tocaTintas.xcodeproj/Frameworks
T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT
cp genio.swift "$T/main.swift"
for m in ZPEncefalo ZPOuvido; do
    env -u SDKROOT xcrun clang -c -fobjc-arc -O3 -Wall -mmacosx-version-min=27.0 -o "$T/$m.o" $m.m || exit 1
done
env -u SDKROOT xcrun swiftc -O -swift-version 5 -target arm64-apple-macos27.0 -import-objc-header genio.h -Xcc -I/usr/local/include -o ../Resources/genio \
    "$T/main.swift" cerebro.swift livros.swift letras.swift adjectivos.swift ilacoes.swift estacoes.swift corpus.swift conselho.swift wikipedia.swift estudo.swift "$T/ZPEncefalo.o" "$T/ZPOuvido.o" \
    $F/libchromaprint.a $F/libllama.a $F/libggml.a $F/libggml-metal.a $F/libggml-blas.a $F/libggml-cpu.a $F/libggml-base.a $F/libvendor-hash.a \
    -L"$(env -u SDKROOT xcrun --show-sdk-path)/usr/lib" -lc++ -framework Metal -framework MetalKit -framework Accelerate && echo "feito: $(cd ../Resources && pwd)/genio"
