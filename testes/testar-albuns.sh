#!/bin/sh
# Compara as duas implementações das regras dos nomes de álbum (ver
# tocaTintas/ZPChaveDoAlbum.h). Sai com 1 se discordarem.
cd "$(dirname "$0")" || exit 1
t=$(mktemp -d) || exit 1
trap 'rm -rf "$t"' EXIT
env -u SDKROOT clang -fobjc-arc -O2 -Wall -o "$t/chaves-de-album" chaves-de-album.m -framework Foundation || exit 1
/usr/local/bin/python3 testar-albuns.py "$t/chaves-de-album"
