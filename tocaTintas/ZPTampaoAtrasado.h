//
//  ZPTampaoAtrasado.h
//  tocaTintas
//
//  O som atrasado no BlackHole. O BlackHole é um tampão circular de 16384
//  tramas: quem toca escreve, quem grava lê. Se quem toca se atrasar, lê-se o
//  que lá estava da volta anterior: as amostras de há 16384 tramas, exactas. O
//  relógio não salta e a grelha está certa (são amostras do master, só que
//  noutro sítio), por isso nenhum dos outros vigias dá por isso. Aconteceu no
//  «Com que voz» da Amália (2026-12-31): 156 tramas, 3,5 ms, aos 53:15.509, só
//  descobertas porque a faixa não coincidia com o CD. Em 128 minutos de
//  gravação foi a única sequência de 16 tramas ou mais iguais às de há 16384.
//
//  Usam-no a gravação (o ⏺ fica amarelo) e o processamento (o relatório).
//

#ifndef ZPTampaoAtrasado_h
#define ZPTampaoAtrasado_h

#include <stdint.h>
#include <string.h>

enum { kZPTampaoDoBlackHole = 16384, kZPRepetidasMinimo = 16, kZPMudancasMinimo = 8 };   // em tramas

typedef struct {
    uint64_t volta[kZPTampaoDoBlackHole];   // as últimas tramas, pelo índice módulo o tampão
    uint64_t indice;                        // tramas já vistas
    uint64_t seguidas;                      // iguais às da volta anterior, a acabar na última
    uint64_t mudancas;                      // destas, as que diferem da trama anterior
    uint64_t anterior;                      // a última trama
} ZPTampaoAtrasado;

// Uma trama (dois floats). Devolve o comprimento de uma sequência repetida que
// tenha acabado na trama anterior, ou 0; durante a sequência, vai em
// `seguidas`. O silêncio não conta. Nem o que também seja igual a meia volta
// atrás: uma onda sintética com um período que caiba no tampão um número
// certo de vezes repete-se sozinha. Nem um valor parado: no fim de uma faixa
// quase muda, «-1, -1, -1…» é igual a si próprio a qualquer distância, e deu
// quatro falsos alarmes («A Ver as Vistas», 2026-12-31). Por isso a sequência
// tem de mudar de valor pelo menos kZPMudancasMinimo vezes.
static inline uint64_t ZPVerRepetida(ZPTampaoAtrasado *t, const float *trama) {
    uint64_t x;
    memcpy(&x, trama, sizeof x);
    const uint64_t i = t->indice % kZPTampaoDoBlackHole;
    const uint64_t meia = t->volta[(i + kZPTampaoDoBlackHole / 2) % kZPTampaoDoBlackHole];
    const int repetida = t->indice >= kZPTampaoDoBlackHole && x == t->volta[i] && x != meia
                      && (x & 0x7fffffff7fffffffULL) != 0;
    t->volta[i] = x;
    t->indice++;
    const int mudou = x != t->anterior;
    t->anterior = x;
    if (repetida) { t->seguidas++; t->mudancas += mudou; return 0; }
    const uint64_t n = t->seguidas, m = t->mudancas;
    t->seguidas = t->mudancas = 0;
    return n >= kZPRepetidasMinimo && m >= kZPMudancasMinimo ? n : 0;
}

#endif
