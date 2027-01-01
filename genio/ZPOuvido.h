//
//  ZPOuvido.h
//
//  As contas pesadas do génio: reconhecer uma melodia cantada com outra letra,
//  noutro tom e noutro andamento, e dizer a que estilo soa uma gravação.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// As notas de uma música, 12 por segundo (tabela `medidas`), sem a média dela.
void ZPMelodiaPreparar(const float *notas, int segundos, float *saida);

// Semelhança de −1 a +1, no melhor dos doze tons. A inteira alinha as duas do
// princípio ao fim; a das estrofes procura cada pedaço de A onde quer que caiba
// em B, e serve melhor quando o número de estrofes difere.
float ZPMelodiaInteira(const float *a, int n, const float *b, int m);
float ZPMelodiaPorEstrofes(const float *a, int n, const float *b, int m, int estrofe);

// Quanto cada música soa a um estilo (regressão linear sobre as assinaturas do
// CLAP). `partes[i]`, de 0 a 4, é a mesma para todas as músicas de um artista:
// cada nota é dada por quem nunca ouviu esse artista. NO se as contas falharem.
BOOL ZPSoarA(const float *vectores, int quantas, int dimensao, const BOOL *doEstilo, const int *partes, float *notas);

NS_ASSUME_NONNULL_END
