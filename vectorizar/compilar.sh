#!/bin/sh
# Compila o vectorizar para ../Resources, de onde o Xcode o copia para dentro da
# aplicação (como o bs2b_bridge, o raop_play e o cava). O modelo,
# clap_audio.mlmodelc, tem de estar na mesma pasta.
cd "$(dirname "$0")" || exit 1
# As regras dos nomes de álbum estão no tocaTintas (ZPChaveDoAlbum.h) e no
# fonoteca.py: se as duas discordarem, não se compila.
sh ../testes/testar-albuns.sh || { echo "as regras dos álbuns discordam: nada compilado" >&2; exit 1; }
clang -fobjc-arc -O2 -Wall -o ../Resources/vectorizar vectorizar.m -framework Foundation -framework CoreML -framework AudioToolbox -framework Accelerate -lsqlite3 && echo "feito: $(cd ../Resources && pwd)/vectorizar"
