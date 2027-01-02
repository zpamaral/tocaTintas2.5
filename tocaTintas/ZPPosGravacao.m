//
//  ZPPosGravacao.m
//  tocaTintas
//
//  O processamento automático de uma gravação, depois de fechada: rampas,
//  cortes, FLAC, etiquetas, capa e ReplayGain. Ver ZPPosGravacao.h.
//
//  Feito à mão antes, em Python, nas gravações de 2026-10 (DIIV, Respighi,
//  Low): cada passo aqui é o que lá deu certo, com os números de lá.
//

#import "ZPPosGravacao.h"
#import "ZPCatalogoDaApple.h"
#import "ZPTampaoAtrasado.h"
#import <AppKit/AppKit.h>
#include <FLAC/metadata.h>
#include <FLAC/stream_decoder.h>
#include <FLAC/stream_encoder.h>
#include <math.h>

// A marca do Música e a soma das durações do catálogo discordam até uns 55 ms
// (medido no Low: a latência do Apple Event e o tamanho dos blocos). Acima
// disto, alguma coisa aconteceu entre as duas faixas — pausa, salto, faixa
// tirada a meio — e manda a marca.
static const double kZPToleranciaDaMarca = 0.25;   // s

// As rampas do Música duram uns 25 ms e encostam sempre a silêncio digital;
// procuram-se até esta distância dele (o mesmo número do vigia da grelha).
static const long long kZPTramasDeRampa = 2400;

// O critério para desfazer uma rampa: todas as amostras de volta à grelha com
// erro abaixo disto. No Low, com o grau 5, o erro foi de 0,00003 LSB.
static const double kZPErroMaximoDaRampa = 0.01;   // LSB

static const NSUInteger kZPTamanhoDoCabecalhoWav = 56;

static id ZPOuNada(id v) { return (v && v != [NSNull null]) ? v : nil; }

// Vazio dá 0. Nada de NaN neste ficheiro: compila-se com -Ofast, que liga o
// -ffast-math, e aí o compilador pode tirar os isnan().
static double ZPMediana(NSArray<NSNumber *> *v) {
    if (!v.count) return 0.0;
    NSArray *o = [v sortedArrayUsingSelector:@selector(compare:)];
    return o.count % 2 ? [o[o.count / 2] doubleValue]
                       : ([o[o.count / 2 - 1] doubleValue] + [o[o.count / 2] doubleValue]) / 2.0;
}

#pragma mark - A gravação, com as correcções por cima

typedef struct {
    const float *x;   // intercalado, dois canais
    long long n;      // tramas
    double taxa;
} ZPGravacao;

// Um pedaço de amostras corrigidas (uma rampa desfeita), lido por cima das do
// ficheiro. O ficheiro, mapeado, nunca se altera. Uma rampa que não se
// conseguiu desfazer também fica aqui, sem valores: lê-se como está, mas o
// veredicto da grelha não a conta (como o vigia da gravação).
typedef struct {
    long long inicio, n;
    float *valores;   // 2n, ou NULL se a rampa ficou como está
} ZPCorreccao;

static void ZPLer(const ZPGravacao *g, const ZPCorreccao *cs, int nc, long long inicio, long long n, float *destino) {
    memcpy(destino, g->x + 2 * inicio, (size_t)(2 * n) * sizeof(float));
    for (int k = 0; k < nc; ++k) {
        if (!cs[k].valores) continue;
        long long a = MAX(inicio, cs[k].inicio), b = MIN(inicio + n, cs[k].inicio + cs[k].n);
        if (a < b) {
            memcpy(destino + 2 * (a - inicio), cs[k].valores + 2 * (a - cs[k].inicio),
                   (size_t)(2 * (b - a)) * sizeof(float));
        }
    }
}

// Multiplicar por potências de 2 é exacto em float.
static inline BOOL ZPForaDaGrelha(float v, float unidade) {
    float q = v * unidade;
    return q != rintf(q);
}

static long long ZPPrimeiroSom(const ZPGravacao *g, long long desde, long long ate) {
    for (long long i = MAX(desde, 0); i < MIN(ate, g->n); ++i) {
        if (g->x[2*i] != 0.0f || g->x[2*i+1] != 0.0f) return i;
    }
    return -1;
}

static NSString *ZPTempo(long long trama, double taxa) {
    double s = trama / taxa;
    int m = (int)(s / 60.0);
    return [NSString stringWithFormat:@"%d:%06.3f", m, s - 60.0 * m];
}

#pragma mark - Rampas

// Mínimos quadrados de um polinómio de grau `grau` em t ∈ [0, 1], pelas
// equações normais. Bem condicionado até ao grau 5 neste intervalo.
static BOOL ZPAjustarPolinomio(const double *t, const double *y, long m, int grau, double *coef) {
    int k = grau + 1;
    double A[8][9];
    memset(A, 0, sizeof(A));
    for (long i = 0; i < m; ++i) {
        double p[16];
        p[0] = 1.0;
        for (int j = 1; j < 2 * k; ++j) p[j] = p[j-1] * t[i];
        for (int r = 0; r < k; ++r) {
            for (int c = 0; c < k; ++c) A[r][c] += p[r + c];
            A[r][k] += p[r] * y[i];
        }
    }
    for (int c = 0; c < k; ++c) {
        int piv = c;
        for (int r = c + 1; r < k; ++r) if (fabs(A[r][c]) > fabs(A[piv][c])) piv = r;
        if (fabs(A[piv][c]) < 1e-300) return NO;
        if (piv != c) for (int j = 0; j <= k; ++j) { double tmp = A[c][j]; A[c][j] = A[piv][j]; A[piv][j] = tmp; }
        for (int r = 0; r < k; ++r) {
            if (r == c) continue;
            double f = A[r][c] / A[c][c];
            for (int j = c; j <= k; ++j) A[r][j] -= f * A[c][j];
        }
    }
    for (int c = 0; c < k; ++c) coef[c] = A[c][k] / A[c][c];
    return YES;
}

static inline double ZPPolinomio(const double *coef, int grau, double t) {
    double v = 0.0;
    for (int j = grau; j >= 0; --j) v = v * t + coef[j];
    return v;
}

// Desfaz o ganho de uma rampa. O ganho lê-se nas amostras pequenas: um inteiro
// n de 1 a 4 multiplicado por um ganho entre 0,8 e 1 cai em (0,8n, n], e esses
// intervalos não se tocam — o n é ceil(|x|), e o ganho |x|/n. Um polinómio
// liga esses pontos; dividir por ele tem de devolver inteiros a TODAS as
// amostras, senão a rampa fica como está. Tenta-se a grelha de 16 bits e
// depois a de 24. Devolve as amostras corrigidas (para libertar com free) ou
// NULL; em `erroMax` o erro da melhor tentativa, ou −1 se nenhuma chegou a
// medir. Sem infinitos: o projecto compila com matemática rápida, e com ela o
// compilador supõe que não os há.
//
// Se o polinómio falha, segue-se o ganho (ZPSeguirRampa): é o caso dos masters
// de 24 bits, que têm poucas amostras pequenas. `umNoFim`: o ganho chega a 1
// na última trama (rampa de entrada) e não na primeira (rampa de saída).
static float *ZPSeguirRampa(const float *r, long long n, BOOL umNoFim, double U, double *erroMax);

static float *ZPDesfazerRampa(const float *r, long long n, BOOL umNoFim, double *erroMax, int *bits) {
    static const double unidades[2] = { 32768.0, 8388608.0 };
    static const int bitsDe[2] = { 16, 24 };
    double *ts = malloc(sizeof(double) * (size_t)(2 * n));
    double *gs = malloc(sizeof(double) * (size_t)(2 * n));
    float *saida = NULL;
    *erroMax = -1.0;
    for (int u = 0; u < 2 && !saida; ++u) {
        double U = unidades[u];
        long m = 0;
        double tMin = 1.0, tMax = 0.0;
        for (long long i = 0; i < n; ++i) {
            double t = n > 1 ? (double)i / (double)(n - 1) : 0.0;
            for (int c = 0; c < 2; ++c) {
                double v = fabs((double)r[2*i+c]) * U;
                if (v <= 0.0 || v > 4.0) continue;
                double nn = ceil(v);
                if (v <= 0.8 * nn) continue;
                ts[m] = t; gs[m] = v / nn; ++m;
                tMin = MIN(tMin, t); tMax = MAX(tMax, t);
            }
        }
        if (m < 12 || tMin > 0.34 || tMax < 0.66) continue;
        int grau = m >= 40 ? 5 : 3;
        double coef[8];
        if (!ZPAjustarPolinomio(ts, gs, m, grau, coef)) continue;

        float *c = malloc(sizeof(float) * (size_t)(2 * n));
        double pior = 0.0;
        BOOL valido = YES;
        for (long long i = 0; i < n && valido; ++i) {
            double t = n > 1 ? (double)i / (double)(n - 1) : 0.0;
            double ganho = ZPPolinomio(coef, grau, t);
            if (ganho < 0.05 || ganho > 1.05) { valido = NO; break; }
            for (int k = 0; k < 2; ++k) {
                double v = r[2*i+k];
                if (v == 0.0) { c[2*i+k] = 0.0f; continue; }
                double q = v * U / ganho;
                pior = MAX(pior, fabs(q - rint(q)));
                c[2*i+k] = (float)(rint(q) / U);
            }
        }
        if (valido) *erroMax = *erroMax < 0.0 ? pior : MIN(*erroMax, pior);
        if (valido && pior < kZPErroMaximoDaRampa) {
            saida = c;
            *bits = bitsDe[u];
        } else {
            free(c);
        }
    }
    free(ts);
    free(gs);
    if (!saida) {
        double erro = -1.0;
        saida = ZPSeguirRampa(r, n, umNoFim, 8388608.0, &erro);
        if (saida) *bits = 24;
        if (erro >= 0.0) *erroMax = *erroMax < 0.0 ? erro : MIN(*erroMax, erro);
    }
    return saida;
}

// Seguir o ganho, de onde a rampa chega a 1 para o outro lado, em janelas de
// 16 tramas. Em cada uma procura-se o ganho e a inclinação que põem as
// amostras da janela na grelha, perto do que as janelas anteriores fazem
// prever (uma parábola pelas últimas oito), com a curvatura dessa previsão. O
// polinómio de ZPDesfazerRampa mede o ganho só nas amostras de 1 a 4 degraus, e
// num master de 24 bits são poucas: 25 em 1022 tramas no «All for One» dos
// Stone Roses (2026-11-16), com amostras de até 1471 degraus, que pedem o
// ganho a uns 3e-5. Aí, seguido assim: de 0,834 a 1 em 1022 tramas, com erro
// máximo de 0,0044 LSB. As amostras de até 2 degraus não entram na procura
// (cabem em qualquer ganho), mas entram na verificação final, que é a mesma: todas
// abaixo de kZPErroMaximoDaRampa.
#define kZPJanelaDoSeguimento 16LL

static float *ZPSeguirRampa(const float *r, long long n, BOOL umNoFim, double U, double *erroMax) {
    const long long W = kZPJanelaDoSeguimento;
    long long janelas = (n + W - 1) / W;
    double *pk = malloc(sizeof(double) * (size_t)(janelas + 2));
    double *pg = malloc(sizeof(double) * (size_t)(janelas + 2));
    double *ganho = malloc(sizeof(double) * (size_t)n);
    double xs[2 * kZPJanelaDoSeguimento], us[2 * kZPJanelaDoSeguimento];
    // j = 0 é a trama junto à música, onde o ganho já é 1; para trás dela, 1.
    long np = 0;
    pk[np] = -12.0; pg[np++] = 1.0;
    pk[np] = -4.0;  pg[np++] = 1.0;
    BOOL valido = YES;
    for (long long w0 = 0; w0 < n && valido; w0 += W) {
        long long w1 = MIN(n, w0 + W);
        double meio = 0.5 * (double)(w0 + w1 - 1);

        long q0 = MAX(0, np - 8), m = np - q0;
        double t[8], y[8], coef[3] = { 0.0, 0.0, 0.0 };
        for (long i = 0; i < m; ++i) { t[i] = (pk[q0 + i] - meio) / (double)W; y[i] = pg[q0 + i]; }
        int grau = m >= 3 ? 2 : 1;
        if (!ZPAjustarPolinomio(t, y, m, grau, coef)) { valido = NO; break; }
        double pa = coef[0], pb = coef[1] / (double)W, pc = grau == 2 ? coef[2] / (double)(W * W) : 0.0;

        int ns = 0;
        for (long long j = w0; j < w1; ++j) {
            long long i = umNoFim ? n - 1 - j : j;
            for (int c = 0; c < 2; ++c) {
                double v = (double)r[2*i+c] * U;
                if (fabs(v) <= 2.0) continue;
                xs[ns] = v;
                us[ns] = (double)j - meio;
                ++ns;
            }
        }
        double ma = pa, mb = pb;
        if (ns > 0) {
            double alcance = MAX(2e-4, fabs(pb) * (double)W * 0.5);
            double largura = fabs(pb) + 2e-6;
            double melhor = 1e9;
            for (int ib = 0; ib <= 120; ++ib) {
                double b = pb - 0.5 * largura + ib * largura / 120.0;
                for (int ia = 0; ia <= 2000; ++ia) {
                    double a = pa - alcance + ia * alcance / 1000.0;
                    double pior = 0.0;
                    for (int s = 0; s < ns && pior < melhor; ++s) {
                        double q = xs[s] / (a + b * us[s] + pc * us[s] * us[s]);
                        pior = MAX(pior, fabs(q - rint(q)));
                    }
                    if (pior < melhor) { melhor = pior; ma = a; mb = b; }
                }
            }
        }
        for (long long j = w0; j < w1; ++j) {
            double u = (double)j - meio;
            ganho[j] = ma + mb * u + pc * u * u;
            if (ganho[j] < 0.05 || ganho[j] > 1.05) valido = NO;
        }
        pk[np] = meio; pg[np++] = ma;
    }

    float *saida = NULL;
    if (valido) {
        float *c = malloc(sizeof(float) * (size_t)(2 * n));
        double pior = 0.0;
        for (long long j = 0; j < n; ++j) {
            long long i = umNoFim ? n - 1 - j : j;
            for (int k = 0; k < 2; ++k) {
                double v = r[2*i+k];
                if (v == 0.0) { c[2*i+k] = 0.0f; continue; }
                double q = v * U / ganho[j];
                pior = MAX(pior, fabs(q - rint(q)));
                c[2*i+k] = (float)(rint(q) / U);
            }
        }
        *erroMax = pior;
        if (pior < kZPErroMaximoDaRampa) saida = c;
        else free(c);
    }
    free(pk);
    free(pg);
    free(ganho);
    return saida;
}

// As rampas encostam a silêncio digital: a de entrada logo depois dele, a de
// saída logo antes. Cada uma é a sequência de tramas fora da grelha de 24 bits
// (que contém a de 16) nesse sítio; numa gravação bit-exacta, fora das rampas
// não há nenhuma.
static int ZPProcurarRampas(const ZPGravacao *g, NSArray<NSArray<NSNumber *> *> *silencios,
                            ZPCorreccao **saida, NSMutableArray<NSString *> *notas) {
    int nc = 0, capacidade = 8;
    ZPCorreccao *cs = malloc(sizeof(ZPCorreccao) * (size_t)capacidade);
    for (NSArray<NSNumber *> *s in silencios) {
        if (s.count < 2) continue;
        long long a = s[0].longLongValue, b = s[1].longLongValue;
        for (int lado = 0; lado < 2; ++lado) {
            long long r0 = -1, r1 = -1;
            if (lado == 0 && b < g->n) {               // entrada: depois do silêncio
                for (long long i = b; i < MIN(b + kZPTramasDeRampa, g->n); ++i) {
                    if (ZPForaDaGrelha(g->x[2*i], 8388608.0f) || ZPForaDaGrelha(g->x[2*i+1], 8388608.0f)) r1 = i + 1;
                }
                if (r1 > 0) r0 = b;
            } else if (lado == 1 && a > 0) {           // saída: antes do silêncio
                for (long long i = a - 1; i >= MAX(a - kZPTramasDeRampa, 0); --i) {
                    if (ZPForaDaGrelha(g->x[2*i], 8388608.0f) || ZPForaDaGrelha(g->x[2*i+1], 8388608.0f)) r0 = i;
                }
                if (r0 >= 0) r1 = a;
            }
            if (r0 < 0 || r1 <= r0) continue;

            double erro = -1.0;
            int bits = 0;
            float *c = ZPDesfazerRampa(g->x + 2 * r0, r1 - r0, lado == 0, &erro, &bits);
            NSString *qual = lado == 0 ? @"entrada" : @"saída";
            if (nc == capacidade) {
                capacidade *= 2;
                cs = realloc(cs, sizeof(ZPCorreccao) * (size_t)capacidade);
            }
            cs[nc++] = (ZPCorreccao){ r0, r1 - r0, c };   // sem valores, se ficou como está
            if (c) {
                [notas addObject:[NSString stringWithFormat:@"Rampa de %@ aos %@ (%lld tramas): desfeita na grelha de %d bits, erro máximo %.5f LSB.",
                                  qual, ZPTempo(r0, g->taxa), r1 - r0, bits, erro]];
            } else {
                [notas addObject:[NSString stringWithFormat:@"Rampa de %@ aos %@ (%lld tramas): fica como está (%@).",
                                  qual, ZPTempo(r0, g->taxa), r1 - r0,
                                  erro >= 0.0 ? [NSString stringWithFormat:@"erro máximo %.4f LSB", erro]
                                                 : @"poucos pontos para medir o ganho"]];
            }
        }
    }
    *saida = cs;
    return nc;
}

#pragma mark - Rede: catálogo da Apple e MusicBrainz

// Um GET síncrono. O MusicBrainz responde 503 («server is currently busy»)
// quando está carregado. Em 2026-12-13 foi metade dos pedidos, com
// «x-ratelimit-who: search-shed» ou «global» e «Retry-After: 1»: é o
// servidor a descartar carga, não um limite nosso. Seis tentativas em 60 s
// não chegavam (o «Vs.» dos Pearl Jam ficou sem MusicBrainz). Agora insiste
// durante até 4 minutos, com esperas curtas a crescer devagar (nunca menos do
// que o Retry-After), nos erros passageiros: sem resposta, 429, 500, 502, 503
// e 504. Corre em segundo plano, pode esperar. Em `respondeu`, se chegou
// alguma resposta definitiva (200 ou 404).
//
// Um servidor em baixo não se paga em cada pedido: esgotada a insistência, nos
// dez minutos seguintes cada pedido ao mesmo servidor tenta uma só vez, e a
// verificação da fonoteca, que volta daí a meia hora, nem tenta (2026-12-31: o
// MusicBrainz em baixo, 4 minutos por pedido e vários pedidos por disco). Uma
// resposta limpa a falha. Quem insiste menos não corta a insistência a quem
// insiste mais: a falha guarda o limite com que se deu.
static const double kZPInsistencia = 240.0, kZPInsistenciaCurta = 20.0, kZPServidorEmBaixo = 600.0;
static _Thread_local BOOL ZPInsisteCurto = NO;   // na verificação da fonoteca (ZPVerificarNoAccurateRip)

static NSMutableDictionary<NSString *, NSArray *> *ZPFalhasDosServidores(void) {   // servidor → @[quando, limite]; sob @synchronized
    static NSMutableDictionary *f;
    static dispatch_once_t uma;
    dispatch_once(&uma, ^{ f = [NSMutableDictionary dictionary]; });
    return f;
}
static NSData *ZPPedirUmaVez(NSURL *url, NSInteger *codigo, double *esperaPedida);

static BOOL ZPErroPassageiro(NSInteger codigo) {
    return codigo == 0 || codigo == 429 || codigo == 500 || codigo == 502 || codigo == 503 || codigo == 504;
}

static NSData *ZPPedir(NSURL *url, BOOL *respondeu) {
    if (respondeu) *respondeu = NO;
    if (!url) return nil;
    static const double esperas[] = { 1.0, 2.0, 3.0, 5.0, 8.0, 13.0, 20.0 };
    const int nEsperas = (int)(sizeof esperas / sizeof esperas[0]);
    NSDate *inicio = [NSDate date];
    NSMutableDictionary<NSString *, NSArray *> *falhas = ZPFalhasDosServidores();
    NSString *servidor = url.host ?: @"";
    const double limite = ZPInsisteCurto ? kZPInsistenciaCurta : kZPInsistencia;
    BOOL emBaixo = NO;
    @synchronized (falhas) {
        NSArray *f = falhas[servidor];
        emBaixo = f && -[f[0] timeIntervalSinceNow] < kZPServidorEmBaixo && [f[1] doubleValue] >= limite;
    }
    if (emBaixo && ZPInsisteCurto) return nil;
    for (int tentativa = 0; ; ++tentativa) {
        NSInteger codigo = 0;
        double pedida = 0.0;
        NSData *corpo = ZPPedirUmaVez(url, &codigo, &pedida);
        if (codigo == 200 || codigo == 404) {
            @synchronized (falhas) { [falhas removeObjectForKey:servidor]; }
            if (respondeu) *respondeu = YES;
            return corpo;
        }
        if (!ZPErroPassageiro(codigo)) return nil;   // outro erro: não vale a pena insistir
        double espera = MAX(esperas[MIN(tentativa, nEsperas - 1)], pedida);
        if (emBaixo) return nil;   // já se insistiu há pouco
        if (-inicio.timeIntervalSinceNow + espera > limite) {
            @synchronized (falhas) {
                NSArray *f = falhas[servidor];   // não encurtar a falha, ainda válida, de quem insistiu mais
                double l = f && -[f[0] timeIntervalSinceNow] < kZPServidorEmBaixo ? MAX([f[1] doubleValue], limite) : limite;
                falhas[servidor] = @[ [NSDate date], @(l) ];
            }
            return nil;
        }
        [NSThread sleepForTimeInterval:espera];
    }
}

static NSData *ZPPedirUmaVez(NSURL *url, NSInteger *codigoDevolvido, double *esperaPedida) {
    NSMutableURLRequest *pedido = [NSMutableURLRequest requestWithURL:url
                                                          cachePolicy:NSURLRequestUseProtocolCachePolicy
                                                      timeoutInterval:15.0];
    NSString *versao = [NSBundle mainBundle].infoDictionary[@"CFBundleShortVersionString"] ?: @"0";
    [pedido setValue:[NSString stringWithFormat:@"tocaTintas/%@ ( https://github.com/zpamaral )", versao]
  forHTTPHeaderField:@"User-Agent"];
    __block NSData *corpo = nil;
    __block NSInteger codigo = 0;
    __block double pedida = 0.0;
    dispatch_semaphore_t feito = dispatch_semaphore_create(0);
    [[[NSURLSession sharedSession] dataTaskWithRequest:pedido
                                     completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        if ([r isKindOfClass:[NSHTTPURLResponse class]]) {
            NSHTTPURLResponse *h = (NSHTTPURLResponse *)r;
            codigo = h.statusCode;
            pedida = [[h valueForHTTPHeaderField:@"Retry-After"] doubleValue];   // em segundos; uma data dá 0
        }
        if (!e && codigo == 200) corpo = d;
        dispatch_semaphore_signal(feito);
    }] resume];
    dispatch_semaphore_wait(feito, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(20 * NSEC_PER_SEC)));
    *codigoDevolvido = codigo;
    *esperaPedida = MIN(MAX(pedida, 0.0), 60.0);
    return corpo;
}

static id ZPPedirJSON(NSURL *url, BOOL *respondeu) {
    NSData *d = ZPPedir(url, respondeu);
    return d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:NULL] : nil;
}

static NSURL *ZPEndereco(NSString *base, NSDictionary<NSString *, NSString *> *pergunta) {
    NSURLComponents *c = [NSURLComponents componentsWithString:base];
    NSMutableArray *itens = [NSMutableArray array];
    for (NSString *k in pergunta) [itens addObject:[NSURLQueryItem queryItemWithName:k value:pergunta[k]]];
    c.queryItems = itens;
    return c.URL;
}

// Para comparar nomes: sem maiúsculas, acentos nem pontuação.
static NSString *ZPChave(NSString *s) {
    NSString *f = [s ?: @"" stringByFoldingWithOptions:NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch locale:nil];
    NSMutableString *k = [NSMutableString string];
    NSCharacterSet *alnum = [NSCharacterSet alphanumericCharacterSet];
    for (NSUInteger i = 0; i < f.length; ++i) {
        unichar ch = [f characterAtIndex:i];
        if ([alnum characterIsMember:ch]) [k appendFormat:@"%C", ch];
    }
    return k;
}

// A Apple acrescenta « - EP» e « - Single» ao nome dos álbuns, no catálogo e
// no Música; o MusicBrainz e a fonoteca não («Belly Up - EP» dos Moin, em
// 2026-10-30, não deu com a edição «Belly Up» do MusicBrainz).
static NSString *ZPSemSufixoDaApple(NSString *album) {
    for (NSString *sufixo in @[ @" - EP", @" - Single" ]) {
        if ([album hasSuffix:sufixo]) return [album substringToIndex:album.length - sufixo.length];
    }
    return album;
}

// O álbum no catálogo da Apple (ver ZPCatalogoDaApple), só com o mesmo nome,
// nas lojas americana e portuguesa: a edição que tiver as faixas gravadas, e
// com as durações mais próximas; empatadas, a americana, que dá os géneros em
// inglês, como os da fonoteca (a portuguesa deu «Alternativa» no Low). Se a
// edição só estiver na portuguesa, o género vem do álbum da americana, se o houver. Devolve @{ @"album": …, @"faixas": @[…] } com os campos do iTunes
// Search API, ou nil.
//
// Os nomes, esses, vêm da loja do Mac, a do Música: a americana não é coerente
// consigo própria. No «ОМ» do Grünberg (2026-11-08) deu o álbum em cirílico e
// as faixas em inglês, e o Música mostra tudo em cirílico. O mesmo álbum tem o
// mesmo collectionId e os mesmos trackId em todas as lojas.
static NSDictionary *ZPAlbumNoCatalogo(NSString *artista, NSString *album, NSArray<NSDictionary *> *marcas) {
    NSDictionary *a = [ZPCatalogoDaApple albumDe:artista chamado:album marcas:marcas lojas:@[ @"us", @"pt" ] exacto:YES];
    NSArray *faixas = a ? [ZPCatalogoDaApple faixasDoAlbum:a] : nil;
    if (!faixas.count) return nil;
    NSString *loja = [ZPCatalogoDaApple lojaDoMac];
    if (![a[@"loja"] isEqual:loja]) {
        NSMutableDictionary *daqui = [a mutableCopy];
        daqui[@"loja"] = loja;
        NSMutableDictionary<id, NSDictionary *> *porId = [NSMutableDictionary dictionary];
        for (NSDictionary *t in [ZPCatalogoDaApple faixasDoAlbum:daqui]) if (t[@"trackId"]) porId[t[@"trackId"]] = t;
        NSMutableArray *renomeadas = [NSMutableArray arrayWithCapacity:faixas.count];
        for (NSDictionary *t in faixas) {
            NSDictionary *l = porId[t[@"trackId"]];
            NSMutableDictionary *n = [t mutableCopy];
            for (NSString *k in @[ @"trackName", @"collectionName", @"artistName" ]) if ([l[k] length]) n[k] = l[k];
            [renomeadas addObject:n];
        }
        NSString *nome = [porId.allValues.firstObject objectForKey:@"collectionName"];
        if ([nome isKindOfClass:[NSString class]] && nome.length) {
            NSMutableDictionary *m = [a mutableCopy];
            m[@"collectionName"] = nome;
            a = m;
        }
        faixas = renomeadas;
    }
    return @{ @"album": a, @"faixas": faixas };
}

// A edição no MusicBrainz, só se bater sem ambiguidade: o mesmo número de
// faixas e todas as durações a menos de 1,5 s das que se conhecem. Entre as
// que batem, a digital primeiro (é o que o streaming é). Devolve a edição com
// gravações, ISRC, editoras e grupo, ou nil. O MusicBrainz pede no máximo um
// pedido por segundo. Em `respondeu`, NO se algum pedido ficou sem resposta:
// então «nenhuma bate» pode não ser verdade.
static NSDictionary *ZPEdicaoNoMusicBrainz(NSString *artista, NSString *album, NSArray<NSNumber *> *duracoesMs, BOOL *respondeu) {
    BOOL ok = YES;
    *respondeu = YES;
    NSString *q = [NSString stringWithFormat:@"release:\"%@\" AND artist:\"%@\" AND tracks:%lu",
                   [album stringByReplacingOccurrencesOfString:@"\"" withString:@""],
                   [artista stringByReplacingOccurrencesOfString:@"\"" withString:@""],
                   (unsigned long)duracoesMs.count];
    NSDictionary *r = ZPPedirJSON(ZPEndereco(@"https://musicbrainz.org/ws/2/release/",
                                             @{ @"query": q, @"fmt": @"json", @"limit": @"100" }), &ok);
    // 100 e não 10: o «Is This It» dos Strokes tem 22 edições de 11 faixas, e a
    // digital (a que bate) não vinha nas dez primeiras. A pesquisa já diz o
    // formato de cada uma, por isso as digitais continuam a ir à frente sem
    // pedidos a mais.
    if (!ok) *respondeu = NO;
    NSMutableArray<NSDictionary *> *candidatas = [NSMutableArray array];
    for (NSDictionary *e in r[@"releases"]) {
        if ([e[@"score"] integerValue] < 90) continue;
        BOOL digital = NO;
        for (NSDictionary *m in e[@"media"]) if ([m[@"format"] isEqual:@"Digital Media"]) digital = YES;
        if (digital) [candidatas insertObject:e atIndex:0]; else [candidatas addObject:e];
    }
    NSUInteger pedidos = 0;
    for (NSDictionary *e in candidatas) {
        if (++pedidos > 4) break;
        [NSThread sleepForTimeInterval:1.1];
        NSDictionary *d = ZPPedirJSON(ZPEndereco([NSString stringWithFormat:@"https://musicbrainz.org/ws/2/release/%@", e[@"id"]],
                                                 @{ @"inc": @"recordings+isrcs+labels+release-groups+artist-credits", @"fmt": @"json" }), &ok);
        if (!ok) *respondeu = NO;
        NSMutableArray *faixas = [NSMutableArray array];
        for (NSDictionary *m in d[@"media"]) [faixas addObjectsFromArray:m[@"tracks"] ?: @[]];
        if (faixas.count != duracoesMs.count) continue;
        BOOL bate = YES;
        for (NSUInteger i = 0; i < faixas.count && bate; ++i) {
            id l = faixas[i][@"length"];
            if (![l isKindOfClass:[NSNumber class]] || fabs([l doubleValue] - duracoesMs[i].doubleValue) > 1500.0) bate = NO;
        }
        if (bate) return d;
    }
    return nil;
}

// Um disco erudito é ópera? A Apple não o diz (o Verismo da Netrebko é
// «Clássica» no álbum e em cada faixa); o MusicBrainz diz, nas etiquetas e nos
// géneros do grupo da edição. Procura-se o grupo pelo título e pelo artista,
// mesmo quando nenhuma edição bateu nas durações: o género é do grupo.
static BOOL ZPEOperaNoMusicBrainz(NSString *artista, NSString *album, NSString *grupo) {
    BOOL ok = YES;
    NSArray *grupos = nil;
    [NSThread sleepForTimeInterval:1.1];
    if (grupo.length) {
        NSDictionary *g = ZPPedirJSON(ZPEndereco([NSString stringWithFormat:@"https://musicbrainz.org/ws/2/release-group/%@", grupo],
                                                 @{ @"inc": @"genres+tags", @"fmt": @"json" }), &ok);
        grupos = g ? @[g] : nil;
    } else if (artista.length && album.length) {
        NSString *q = [NSString stringWithFormat:@"releasegroup:\"%@\" AND artist:\"%@\"",
                       [album stringByReplacingOccurrencesOfString:@"\"" withString:@""],
                       [artista stringByReplacingOccurrencesOfString:@"\"" withString:@""]];
        NSDictionary *r = ZPPedirJSON(ZPEndereco(@"https://musicbrainz.org/ws/2/release-group/",
                                                 @{ @"query": q, @"fmt": @"json", @"limit": @"3" }), &ok);
        NSMutableArray *bons = [NSMutableArray array];
        for (NSDictionary *g in r[@"release-groups"]) if ([g[@"score"] integerValue] >= 90) [bons addObject:g];
        grupos = bons.count == 1 ? bons : nil;   // mais do que um: ambíguo, fica erudito
    }
    for (NSDictionary *g in grupos) {
        for (NSString *chave in @[@"genres", @"tags"]) {
            for (NSDictionary *t in g[chave]) {
                if ([[t[@"name"] lowercaseString] isEqualToString:@"opera"]) return YES;
            }
        }
    }
    return NO;
}

#pragma mark - ReplayGain (BS.1770)

// O filtro K da BS.1770 a qualquer frequência: as fórmulas do libebur128, que
// dão os coeficientes da norma (escritos para 48 kHz) a partir dos pólos.
typedef struct { double b0, b1, b2, a1, a2, z1, z2; } ZPBiquad;

static inline double ZPPassar(ZPBiquad *f, double x) {
    double y = f->b0 * x + f->z1;
    f->z1 = f->b1 * x - f->a1 * y + f->z2;
    f->z2 = f->b2 * x - f->a2 * y;
    return y;
}

static void ZPFiltroK(double taxa, ZPBiquad *prefiltro, ZPBiquad *passaAlto) {
    double f0 = 1681.974450955533, G = 3.999843853973347, Q = 0.7071752369554196;
    double K = tan(M_PI * f0 / taxa);
    double Vh = pow(10.0, G / 20.0), Vb = pow(Vh, 0.4996667741545416);
    double a0 = 1.0 + K / Q + K * K;
    *prefiltro = (ZPBiquad){ (Vh + Vb * K / Q + K * K) / a0, 2.0 * (K * K - Vh) / a0, (Vh - Vb * K / Q + K * K) / a0,
                             2.0 * (K * K - 1.0) / a0, (1.0 - K / Q + K * K) / a0, 0, 0 };
    f0 = 38.13547087602444; Q = 0.5003270373238773;
    K = tan(M_PI * f0 / taxa);
    a0 = 1.0 + K / Q + K * K;
    *passaAlto = (ZPBiquad){ 1.0, -2.0, 1.0, 2.0 * (K * K - 1.0) / a0, (1.0 - K / Q + K * K) / a0, 0, 0 };
}

// O pico verdadeiro, como o do libebur128 (o do rsgain com o zp, TruePeak=true):
// sobreamostragem 4× abaixo de 96 kHz e 2× abaixo de 192 kHz, por um FIR de 49
// coeficientes (sinc com janela de Hann) em fases; acima, o pico das amostras.
// Cada fase guarda os seus coeficientes pelo atraso, em tramas.
enum { kZPCoeficientes = 49, kZPFatorMaximo = 4, kZPAtrasoMaximo = 25 };

typedef struct {
    int fator, atraso;
    int quantos[kZPFatorMaximo];
    int indice[kZPFatorMaximo][kZPAtrasoMaximo];
    double coef[kZPFatorMaximo][kZPAtrasoMaximo];
} ZPSobreamostragem;

static ZPSobreamostragem ZPSobreamostragemPara(double taxa) {
    ZPSobreamostragem s = { .fator = taxa < 96000 ? 4 : taxa < 192000 ? 2 : 1 };
    s.atraso = (kZPCoeficientes + s.fator - 1) / s.fator;
    if (s.fator == 1) return s;
    for (int j = 0; j < kZPCoeficientes; ++j) {
        double m = j - (kZPCoeficientes - 1) / 2.0, c = 1.0;
        if (fabs(m) > 1e-6) c = sin(m * M_PI / s.fator) / (m * M_PI / s.fator);
        c *= 0.5 * (1.0 - cos(2.0 * M_PI * j / (kZPCoeficientes - 1)));
        if (fabs(c) > 1e-6) {   // os zeros do sinc ficam de fora, como lá
            int f = j % s.fator;
            s.indice[f][s.quantos[f]] = j / s.fator;
            s.coef[f][s.quantos[f]++] = c;
        }
    }
    return s;
}

// Energia dos blocos de 400 ms, de 100 em 100 ms, de uma faixa; e o pico
// verdadeiro, nunca abaixo do das amostras.
static NSData *ZPBlocosDeEnergia(const ZPGravacao *g, const ZPCorreccao *cs, int nc,
                                 long long inicio, long long fim, double *pico) {
    ZPBiquad pre[2], alto[2];
    ZPFiltroK(g->taxa, &pre[0], &alto[0]);
    pre[1] = pre[0]; alto[1] = alto[0];
    ZPSobreamostragem so = ZPSobreamostragemPara(g->taxa);
    long long seg = llround(g->taxa * 0.1);
    NSMutableData *segmentos = [NSMutableData data];
    double soma = 0.0;
    long long noSegmento = 0;
    *pico = 0.0;
    const long long pedaco = 65536;
    float *buf = malloc(sizeof(float) * 2 * pedaco);
    // Por canal, as atraso − 1 tramas anteriores seguidas do pedaço; a faixa
    // começa sobre zeros, como um ficheiro no rsgain.
    const int antes = so.atraso - 1;
    float *hist[2] = { calloc(antes + pedaco, sizeof(float)), calloc(antes + pedaco, sizeof(float)) };
    for (long long p = inicio; p < fim; p += pedaco) {
        long long n = MIN(pedaco, fim - p);
        ZPLer(g, cs, nc, p, n, buf);
        for (long long i = 0; i < n; ++i) {
            for (int c = 0; c < 2; ++c) {
                double v = buf[2*i+c];
                if (fabs(v) > *pico) *pico = fabs(v);
                double y = ZPPassar(&alto[c], ZPPassar(&pre[c], v));
                soma += y * y;
            }
            if (++noSegmento == seg) {
                [segmentos appendBytes:&soma length:sizeof(double)];
                soma = 0.0; noSegmento = 0;
            }
        }
        if (so.fator == 1) continue;
        for (int c = 0; c < 2; ++c) {
            float *h = hist[c];
            for (long long i = 0; i < n; ++i) h[antes + i] = buf[2*i+c];
            for (long long i = 0; i < n; ++i) {
                const float *x = h + antes + i;   // x[-k] é a trama k atrás
                for (int f = 0; f < so.fator; ++f) {
                    double acc = 0.0;
                    for (int t = 0; t < so.quantos[f]; ++t) acc += x[-so.indice[f][t]] * so.coef[f][t];
                    float y = (float)acc;   // o libebur128 guarda a saída em float
                    if (fabsf(y) > *pico) *pico = fabsf(y);
                }
            }
            memmove(h, h + n, sizeof(float) * antes);
        }
    }
    free(hist[0]); free(hist[1]);
    free(buf);
    const double *s = segmentos.bytes;
    long ns = (long)(segmentos.length / sizeof(double));
    NSMutableData *blocos = [NSMutableData data];
    for (long k = 3; k < ns; ++k) {
        double z = (s[k-3] + s[k-2] + s[k-1] + s[k]) / (4.0 * seg);
        [blocos appendBytes:&z length:sizeof(double)];
    }
    return blocos;
}

// A sonoridade integrada (LUFS), com as duas portas da norma: a absoluta de
// −70 LUFS e a relativa de 10 LU abaixo da média das que passaram a primeira.
// Sem blocos que passem (silêncio, ou menos de 400 ms), kZPSemSonoridade.
static const double kZPSemSonoridade = -1000.0;

static double ZPSonoridade(NSData *blocos) {
    const double *z = blocos.bytes;
    long n = (long)(blocos.length / sizeof(double));
    double soma = 0.0;
    long c = 0;
    for (long i = 0; i < n; ++i) if (z[i] > 0 && -0.691 + 10.0 * log10(z[i]) > -70.0) { soma += z[i]; ++c; }
    if (c == 0) return kZPSemSonoridade;
    double relativa = -0.691 + 10.0 * log10(soma / c) - 10.0;
    soma = 0.0; c = 0;
    for (long i = 0; i < n; ++i) {
        if (z[i] <= 0) continue;
        double l = -0.691 + 10.0 * log10(z[i]);
        if (l > -70.0 && l > relativa) { soma += z[i]; ++c; }
    }
    return c ? -0.691 + 10.0 * log10(soma / c) : kZPSemSonoridade;
}

// O ganho do ReplayGain como o do «rsgain easy -p zp»: alvo de −18 LUFS e
// protecção contra a saturação no modo «p» do rsgain (o de omissão do easy).
// Um ganho positivo não deixa o pico verdadeiro passar de 0 dBFS, mas também
// não desce abaixo de 0 dB. Os ganhos negativos ficam como estão. Sem esta
// limitação, a erudita saía com até 3,7 dB a mais do que o rsgain dá
// (Satie, Ciccolini, faixa 19).
static double ZPGanhoDoReplayGain(double sonoridade, double pico) {
    double ganho = -18.0 - sonoridade;
    if (ganho > 0.0 && pico > 0.0) {
        double maximo = -20.0 * log10(pico);
        if (ganho > maximo) ganho = MAX(maximo, 0.0);
    }
    return ganho;
}

#pragma mark - FLAC

// O formato de uma imagem pelos primeiros bytes: @"jpg", @"png", @"gif",
// @"webp", ou nil se for outro.
static NSString *ZPFormatoDaImagem(NSData *d) {
    const uint8_t *b = d.bytes;
    if (d.length >= 3 && b[0] == 0xFF && b[1] == 0xD8 && b[2] == 0xFF) return @"jpg";
    if (d.length >= 8 && !memcmp(b, "\x89PNG\r\n\x1a\n", 8)) return @"png";
    if (d.length >= 6 && (!memcmp(b, "GIF87a", 6) || !memcmp(b, "GIF89a", 6))) return @"gif";
    if (d.length >= 12 && !memcmp(b, "RIFF", 4) && !memcmp(b + 8, "WEBP", 4)) return @"webp";
    return nil;
}

static const char *ZPTipoMIME(NSString *formato) {
    if ([formato isEqualToString:@"png"]) return "image/png";
    if ([formato isEqualToString:@"gif"]) return "image/gif";
    if ([formato isEqualToString:@"webp"]) return "image/webp";
    return "image/jpeg";
}

static BOOL ZPEscreverFLAC(NSString *caminho, const ZPGravacao *g, const ZPCorreccao *cs, int nc,
                           long long inicio, long long fim, unsigned bits,
                           NSArray<NSArray<NSString *> *> *etiquetas, NSData *capa, NSString **erro) {
    FLAC__StreamEncoder *e = FLAC__stream_encoder_new();
    if (!e) { *erro = @"sem codificador"; return NO; }
    FLAC__stream_encoder_set_verify(e, true);   // descodifica o que escreve e compara
    FLAC__stream_encoder_set_compression_level(e, 8);
    FLAC__stream_encoder_set_channels(e, 2);
    FLAC__stream_encoder_set_bits_per_sample(e, bits);
    FLAC__stream_encoder_set_sample_rate(e, (unsigned)llround(g->taxa));
    FLAC__stream_encoder_set_total_samples_estimate(e, (FLAC__uint64)(fim - inicio));

    FLAC__StreamMetadata *meta[3];
    unsigned nm = 0;
    FLAC__StreamMetadata *vc = FLAC__metadata_object_new(FLAC__METADATA_TYPE_VORBIS_COMMENT);
    for (NSArray<NSString *> *par in etiquetas) {
        FLAC__StreamMetadata_VorbisComment_Entry entrada;
        if (FLAC__metadata_object_vorbiscomment_entry_from_name_value_pair(&entrada, par[0].UTF8String, par[1].UTF8String)) {
            FLAC__metadata_object_vorbiscomment_append_comment(vc, entrada, false);
        }
    }
    meta[nm++] = vc;
    if (capa.length) {
        NSBitmapImageRep *imagem = [NSBitmapImageRep imageRepWithData:capa];
        FLAC__StreamMetadata *p = FLAC__metadata_object_new(FLAC__METADATA_TYPE_PICTURE);
        p->data.picture.type = FLAC__STREAM_METADATA_PICTURE_TYPE_FRONT_COVER;
        FLAC__metadata_object_picture_set_mime_type(p, (char *)ZPTipoMIME(ZPFormatoDaImagem(capa)), true);
        FLAC__metadata_object_picture_set_description(p, (FLAC__byte *)"", true);
        p->data.picture.width = (FLAC__uint32)imagem.pixelsWide;
        p->data.picture.height = (FLAC__uint32)imagem.pixelsHigh;
        p->data.picture.depth = 24;
        FLAC__metadata_object_picture_set_data(p, (FLAC__byte *)capa.bytes, (FLAC__uint32)capa.length, true);
        meta[nm++] = p;
    }
    FLAC__StreamMetadata *enchimento = FLAC__metadata_object_new(FLAC__METADATA_TYPE_PADDING);
    enchimento->length = 4096;
    meta[nm++] = enchimento;
    FLAC__stream_encoder_set_metadata(e, meta, nm);

    BOOL bem = FLAC__stream_encoder_init_file(e, caminho.fileSystemRepresentation, NULL, NULL) == FLAC__STREAM_ENCODER_INIT_STATUS_OK;
    if (!bem) *erro = @"não abriu o ficheiro";
    const double escala = bits == 16 ? 32768.0 : 8388608.0;
    const long long maximo = bits == 16 ? 32767 : 8388607, minimo = -maximo - 1;
    const long long pedaco = 65536;
    float *f = malloc(sizeof(float) * 2 * pedaco);
    FLAC__int32 *q = malloc(sizeof(FLAC__int32) * 2 * pedaco);
    for (long long p = inicio; bem && p < fim; p += pedaco) {
        long long n = MIN(pedaco, fim - p);
        ZPLer(g, cs, nc, p, n, f);
        for (long long i = 0; i < 2 * n; ++i) {
            long long v = llrint((double)f[i] * escala);
            q[i] = (FLAC__int32)MIN(MAX(v, minimo), maximo);
        }
        if (!FLAC__stream_encoder_process_interleaved(e, q, (unsigned)n)) {
            bem = NO;
            *erro = [NSString stringWithUTF8String:FLAC__stream_encoder_get_resolved_state_string(e)];
        }
    }
    if (!FLAC__stream_encoder_finish(e) && bem) {
        bem = NO;
        *erro = [NSString stringWithUTF8String:FLAC__stream_encoder_get_resolved_state_string(e)];
    }
    FLAC__stream_encoder_delete(e);
    for (unsigned i = 0; i < nm; ++i) FLAC__metadata_object_delete(meta[i]);
    free(f);
    free(q);
    if (!bem) [[NSFileManager defaultManager] removeItemAtPath:caminho error:NULL];
    return bem;
}

#pragma mark - AccurateRip

// A Apple serve muitos álbuns com o master do CD, e então a gravação coincide
// amostra a amostra com as cópias de CD na base do AccurateRip. No Geogaddi de
// 2026-11-20 coincidiram 22 de 23 faixas (a «Corsair» da Apple difere do CD;
// regravada, saiu igual à primeira), e as fronteiras certas ficaram 98 ms
// depois do fim do silêncio que as ancorava e 175 ms depois das posições do
// Música: nenhuma das duas âncoras é de fiar à amostra; esta é.
//
// O TOC do CD vem do MusicBrainz, dos lançamentos em CD do mesmo grupo (a
// edição que bate nas durações é quase sempre a digital, sem TOC). Uma faixa
// desliza ±0,5 s à volta do corte que já tinha, à procura da soma v1 de algum
// conjunto da base: a soma é linear, por isso desliza em O(1) por trama.
// Prensagens diferentes desviam o som do TOC (no Geogaddi, de 68 a 98 ms
// depois do silêncio): fica a que somar mais confiança no álbum.

static const long long kZPSectorAR = 588;              // tramas por sector de CD
static const double kZPProcuraAR = 0.5;                // s, para cada lado do corte que havia

// Uma trama de 16 bits como o AccurateRip a lê: o esquerdo em baixo.
static void ZPPalavrasAR(const ZPGravacao *g, const ZPCorreccao *cs, int nc, long long inicio, long long n, uint32_t *destino) {
    const long long pedaco = 65536;
    float *buf = malloc(sizeof(float) * 2 * pedaco);
    for (long long p = 0; p < n; p += pedaco) {
        long long m = MIN(pedaco, n - p);
        ZPLer(g, cs, nc, inicio + p, m, buf);
        for (long long i = 0; i < m; ++i) {
            long l = lrint((double)buf[2*i] * 32768.0), r = lrint((double)buf[2*i+1] * 32768.0);
            l = MIN(MAX(l, -32768L), 32767L);
            r = MIN(MAX(r, -32768L), 32767L);
            destino[p + i] = (uint32_t)(uint16_t)l | (uint32_t)(uint16_t)r << 16;
        }
    }
    free(buf);
}

// Σ_{j=1}^{L} j·x[a+s+j−1], módulo 2^32, para s = 0…n−1. C(s+1) = C(s) − S(s) + L·x[a+s+L],
// com S(s) a soma simples da janela. Lê a janela uma vez e as duas pontas.
static void ZPSomasAR(const ZPGravacao *g, const ZPCorreccao *cs, int nc, long long a, long long L, long long n, uint32_t *saida) {
    if (L <= 0) { memset(saida, 0, (size_t)n * sizeof(uint32_t)); return; }
    const long long pedaco = 65536;
    uint32_t *x = malloc(sizeof(uint32_t) * (size_t)MAX(pedaco, n));
    uint32_t C = 0, S = 0;
    for (long long p = 0; p < L; p += pedaco) {
        long long m = MIN(pedaco, L - p);
        ZPPalavrasAR(g, cs, nc, a + p, m, x);
        for (long long i = 0; i < m; ++i) { C += (uint32_t)(p + i + 1) * x[i]; S += x[i]; }
    }
    uint32_t *cabeca = malloc(sizeof(uint32_t) * (size_t)n), *cauda = x;
    ZPPalavrasAR(g, cs, nc, a, n, cabeca);
    ZPPalavrasAR(g, cs, nc, a + L, n, cauda);
    for (long long s = 0; s < n; ++s) {
        saida[s] = C;
        C = C - S + (uint32_t)L * cauda[s];
        S = S - cabeca[s] + cauda[s];
    }
    free(cabeca);
    free(x);
}

// A soma v1 da faixa a começar em a + s, s = 0…n−1: na primeira do disco não
// contam os multiplicadores abaixo de 5 × 588, na última os 5 sectores do
// fim (medido na base: com 5 × 588 − 1, como se lê por aí, a faixa 1 de um
// disco que comece com som nunca bate; no 13th Floor Elevators bate com 5 × 588).
static void ZPSomasDaFaixaAR(const ZPGravacao *g, const ZPCorreccao *cs, int nc, long long a, long long W,
                             BOOL primeira, BOOL ultima, long long n, uint32_t *saida) {
    long long fim = ultima ? W - 5 * kZPSectorAR : W;
    ZPSomasAR(g, cs, nc, a, fim, n, saida);
    if (primeira) {
        uint32_t *menos = malloc(sizeof(uint32_t) * (size_t)n);
        ZPSomasAR(g, cs, nc, a, 5 * kZPSectorAR - 1, n, menos);
        for (long long s = 0; s < n; ++s) saida[s] -= menos[s];
        free(menos);
    }
}

// A soma v2 da faixa a começar em a: a mesma regra das pontas, mas cada
// produto de 64 bits entra com as duas metades. Não é linear, por isso não
// desliza: calcula-se onde a v1 já encontrou a faixa, ou nas candidatas de
// ZPProcurarPelaV2. A base guarda as duas
// versões em conjuntos separados (no Geogaddi, a prensagem mais comum tinha
// 163 cópias na v1 e 189 na v2).
static uint32_t ZPSomaV2DaFaixaAR(const ZPGravacao *g, const ZPCorreccao *cs, int nc, long long a, long long W, BOOL primeira, BOOL ultima) {
    const long long pedaco = 65536;
    const long long de = primeira ? 5 * kZPSectorAR : 1, ate = ultima ? W - 5 * kZPSectorAR : W;
    uint32_t *x = malloc(sizeof(uint32_t) * pedaco);
    uint32_t soma = 0;
    for (long long p = 0; p < W; p += pedaco) {
        long long m = MIN(pedaco, W - p);
        ZPPalavrasAR(g, cs, nc, a + p, m, x);
        for (long long i = 0; i < m; ++i) {
            long long mult = p + i + 1;
            if (mult < de || mult > ate) continue;
            uint64_t produto = (uint64_t)x[i] * (uint64_t)mult;
            soma += (uint32_t)produto + (uint32_t)(produto >> 32);
        }
    }
    free(x);
    return soma;
}

// A soma v2 de uma faixa de W tramas a começar em x[a], sobre palavras já em
// memória (a mesma conta de ZPSomaV2DaFaixaAR).
static uint32_t ZPSomaV2DasPalavras(const uint32_t *x, long long a, long long W, BOOL primeira, BOOL ultima) {
    const long long de = primeira ? 5 * kZPSectorAR : 1, ate = ultima ? W - 5 * kZPSectorAR : W;
    uint32_t soma = 0;
    for (long long i = 0; i < W; ++i) {
        long long mult = i + 1;
        if (mult < de || mult > ate) continue;
        uint64_t produto = (uint64_t)x[a + i] * (uint64_t)mult;
        soma += (uint32_t)produto + (uint32_t)(produto >> 32);
    }
    return soma;
}

// Σ_{j=1}^{L} j·x[a+s+j−1] exacta, sem módulo, para s = 0…n−1 (a mesma
// janela deslizante da v1, em 128 bits). Lê até x[a+n+L−1].
static void ZPSomasExactasDasPalavras(const uint32_t *x, long long a, long long L, long long n, unsigned __int128 *saida) {
    if (L <= 0) { memset(saida, 0, (size_t)n * sizeof(unsigned __int128)); return; }
    unsigned __int128 C = 0;
    uint64_t S = 0;
    for (long long j = 0; j < L; ++j) { C += (unsigned __int128)(uint64_t)(j + 1) * x[a + j]; S += x[a + j]; }
    for (long long s = 0; s < n; ++s) {
        saida[s] = C;
        C = C - S + (unsigned __int128)(uint64_t)L * x[a + s + L];
        S = S - x[a + s] + x[a + s + L];
    }
}

// A procura pela v2 de uma faixa de W tramas a começar em x[a + s], s = 0…n−1,
// para os discos que a base só tem em v2. A v2 não desliza, mas quase se tira
// da soma exacta T = Σ m·x (que desliza): com N parcelas,
// T = 2^32·(v2 − v1) + R, com R a soma das metades de baixo, 0 ≤ R < N·2^32.
// Logo, para uma soma s2 da base, ⌊T/2^32⌋ − (s2 − v1) tem de cair em [0, N)
// (módulo 2^32): passam umas dezenas de posições em dezenas de milhares (no
// Vini Reilly, 47 a 85 em 44 101), e só nessas se faz a conta inteira.
// `achou` recebe cada posição em que a v2 bate, com a confiança.
static void ZPProcurarPelaV2(const uint32_t *x, long long a, long long W, BOOL primeira, BOOL ultima, long long n,
                             NSDictionary<NSNumber *, NSNumber *> *alvo, void (^achou)(long long s, long confianca)) {
    const long long fim = ultima ? W - 5 * kZPSectorAR : W, de = primeira ? 5 * kZPSectorAR : 1;
    const long long parcelas = fim - de + 1;
    if (parcelas <= 0 || !alvo.count) return;
    unsigned __int128 *T = malloc(sizeof(unsigned __int128) * (size_t)n);
    ZPSomasExactasDasPalavras(x, a, fim, n, T);
    if (primeira) {
        unsigned __int128 *menos = malloc(sizeof(unsigned __int128) * (size_t)n);
        ZPSomasExactasDasPalavras(x, a, 5 * kZPSectorAR - 1, n, menos);
        for (long long s = 0; s < n; ++s) T[s] -= menos[s];
        free(menos);
    }
    NSArray<NSNumber *> *chaves = alvo.allKeys;
    const NSUInteger nc = chaves.count;
    uint32_t *somas = malloc(sizeof(uint32_t) * nc);
    for (NSUInteger i = 0; i < nc; ++i) somas[i] = chaves[i].unsignedIntValue;
    for (long long s = 0; s < n; ++s) {
        const uint32_t v1 = (uint32_t)T[s], alto = (uint32_t)(T[s] >> 32);
        for (NSUInteger i = 0; i < nc; ++i) {
            if ((uint64_t)(uint32_t)(alto - (somas[i] - v1)) >= (uint64_t)parcelas) continue;
            NSNumber *conf = alvo[@(ZPSomaV2DasPalavras(x, a + s, W, primeira, ultima))];
            if (conf) achou(s, conf.longValue);
            break;
        }
    }
    free(somas);
    free(T);
}

static int ZPSomaDosDigitos(long v) { int s = 0; for (; v > 0; v /= 10) s += v % 10; return s; }

// O ficheiro do AccurateRip de um TOC: deslocamentos em sectores, com os 150
// do princípio, e o fim do disco.
static NSString *ZPEnderecoNoAccurateRip(NSArray<NSNumber *> *o, long fimDoDisco) {
    uint32_t id1 = 0, id2 = 0;
    int digitos = 0;
    for (NSUInteger i = 0; i < o.count; ++i) {
        long lba = o[i].longValue - 150;
        id1 += (uint32_t)lba;
        id2 += (uint32_t)(MAX(lba, 1L) * (long)(i + 1));
        digitos += ZPSomaDosDigitos(o[i].longValue / 75);
    }
    id1 += (uint32_t)(fimDoDisco - 150);
    id2 += (uint32_t)((fimDoDisco - 150) * (long)(o.count + 1));
    uint32_t cddb = (uint32_t)(digitos % 255) << 24 | (uint32_t)(fimDoDisco / 75 - o[0].longValue / 75) << 8 | (uint32_t)o.count;
    return [NSString stringWithFormat:@"https://www.accuraterip.com/accuraterip/%x/%x/%x/dBAR-%03lu-%08x-%08x-%08x.bin",
            id1 & 0xF, id1 >> 4 & 0xF, id1 >> 8 & 0xF, (unsigned long)o.count, id1, id2, cddb];
}

// O que o AccurateRip tem desse TOC: por faixa, um dicionário soma (v1 ou v2)
// → confiança somada dos conjuntos. nil se não tem o disco, ou se não
// respondeu (`veio` a NO).
static NSArray<NSDictionary<NSNumber *, NSNumber *> *> *ZPSomasNoAccurateRip(NSArray<NSNumber *> *o, long fimDoDisco, BOOL *veio) {
    *veio = YES;
    NSData *d = ZPPedir([NSURL URLWithString:ZPEnderecoNoAccurateRip(o, fimDoDisco)], veio);
    if (!d.length) return nil;
    NSMutableArray<NSMutableDictionary<NSNumber *, NSNumber *> *> *somas = [NSMutableArray array];
    for (NSUInteger i = 0; i < o.count; ++i) [somas addObject:[NSMutableDictionary dictionary]];
    const uint8_t *b = d.bytes;
    for (NSUInteger p = 0; p + 13 <= d.length; ) {
        NSUInteger nt = b[p];
        p += 13;
        if (nt != o.count || p + 9 * nt > d.length) break;
        for (NSUInteger t = 0; t < nt; ++t, p += 9) {
            uint8_t conf = b[p];
            uint32_t crc = (uint32_t)b[p+1] | (uint32_t)b[p+2] << 8 | (uint32_t)b[p+3] << 16 | (uint32_t)b[p+4] << 24;
            if (!conf || !crc) continue;   // soma 0: faixa muda, nada a verificar
            somas[t][@(crc)] = @([somas[t][@(crc)] longValue] + conf);
        }
    }
    return somas;
}

#pragma mark - CTDB

// O CTDB (a base do CUETools, db.cuetools.net) é a segunda base de cópias de
// CD, e verifica ao lado do AccurateRip, não depois dele: uma faixa está
// verificada se coincidir com uma ou com a outra, e o relatório diz as duas.
// Medido na fonoteca a 2026-12-12: das faixas que o AccurateRip não confirmava
// em discos onde confirmava outras, o CTDB confirmou 36 de 155; três discos em
// que nenhuma coincidia no AccurateRip coincidiram todos no CTDB (outra
// prensagem); e de 22 discos que o AccurateRip não tem, confirmou 277 de 284
// faixas. As 119 que falharam nas duas eram cópias estragadas.
//
// Por faixa, o CTDB guarda um CRC-32 do áudio, como o CUETools o calcula
// (CDRepairEncode.TrackCRC → AccurateRipVerify.CTDBCRC): da faixa ao princípio
// da seguinte, sem as primeiras 10 × 588 tramas do disco (na faixa 1) e sem as
// últimas 10 × 588 + (tramas do disco módulo 10 × 588) (na última). O CRC não
// é linear como as somas do AccurateRip, mas desliza na mesma (ver
// ZPCRCsDeslizantes). Só há HTTP: o certificado do servidor não serve, por
// isso o Info.plist abre uma excepção só para db.cuetools.net.

// O CRC-32 do zlib (polinómio 0xEDB88320, reflectido, com o registo a começar
// em 0xFFFFFFFF e invertido no fim), que é o do CTDB, e o crc32_combine do
// zlib 1.2.12 (multmodp e x2nmodp): a app não liga a libz, e são umas linhas.
static uint32_t gZPTabelaCRC[256], gZPX2N[32];

static void ZPPrepararCRC(void) {
    static dispatch_once_t umaVez;
    dispatch_once(&umaVez, ^{
        for (uint32_t i = 0; i < 256; ++i) {
            uint32_t c = i;
            for (int k = 0; k < 8; ++k) c = c & 1 ? (c >> 1) ^ 0xEDB88320u : c >> 1;
            gZPTabelaCRC[i] = c;
        }
        // x^(2^n) módulo p, para n = 0…31 (o x2n_table do zlib); começa em x^1.
        uint32_t p = 1u << 30;
        gZPX2N[0] = p;
        for (int n = 1; n < 32; ++n) {
            uint32_t a = p, b = p, m = 1u << 31, r = 0;
            for (;;) {
                if (a & m) { r ^= b; if ((a & (m - 1)) == 0) break; }
                m >>= 1;
                b = b & 1 ? (b >> 1) ^ 0xEDB88320u : b >> 1;
            }
            gZPX2N[n] = p = r;
        }
    });
}

static uint32_t ZPCRC32(uint32_t crc, const void *dados, size_t n) {
    const uint8_t *b = dados;
    uint32_t c = ~crc;
    for (size_t i = 0; i < n; ++i) c = (c >> 8) ^ gZPTabelaCRC[(c ^ b[i]) & 0xFF];
    return ~c;
}

// a·b módulo p, os dois polinómios reflectidos.
static uint32_t ZPMultModP(uint32_t a, uint32_t b) {
    uint32_t m = 1u << 31, p = 0;
    for (;;) {
        if (a & m) { p ^= b; if ((a & (m - 1)) == 0) break; }
        m >>= 1;
        b = b & 1 ? (b >> 1) ^ 0xEDB88320u : b >> 1;
    }
    return p;
}

// x^(n·2^k) módulo p.
static uint32_t ZPX2NModP(uint64_t n, unsigned k) {
    uint32_t p = 1u << 31;   // x^0
    while (n) {
        if (n & 1) p = ZPMultModP(gZPX2N[k & 31], p);
        n >>= 1;
        ++k;
    }
    return p;
}

// O CRC de A seguido de B, dos CRC de cada um e do comprimento de B em octetos.
static uint32_t ZPCRC32Juntar(uint32_t crcA, uint32_t crcB, uint64_t octetosB) {
    return ZPMultModP(ZPX2NModP(octetosB, 3), crcA) ^ crcB;
}

// O CRC de n octetos a zero, sem os ler: o registo só é multiplicado por x^(8n).
static uint32_t ZPCRC32DeZeros(uint64_t octetos) {
    return ~ZPMultModP(ZPX2NModP(octetos, 3), 0xFFFFFFFFu);
}

// Lê `n` tramas a partir da trama `de`, já como palavras do CD (o esquerdo em baixo).
typedef void (^ZPLerPalavras)(long long de, long long n, uint32_t *destino);

// O CRC de cada janela de L tramas a começar em a + s, s = 0…n−1, em
// `saida`. Lê a primeira janela aos pedaços, e depois só as duas pontas: o CRC
// desliza um octeto de cada vez, porque sem o registo inicial é linear. Com r
// o registo (o CRC por inverter) de uma janela, a seguinte, sem o octeto o à
// frente e com o octeto e atrás, tem r' = passo(r, e) ^ U[o] ^ K, com U[o] o
// registo de o seguido de L·4 zeros menos o de L·4 + 1 zeros, e K o
// registo de L·4 + 1 zeros menos o de L·4 zeros (o registo inicial).
static void ZPCRCsDeslizantes(ZPLerPalavras ler, long long a, long long L, long long n, uint32_t *saida) {
    ZPPrepararCRC();
    if (n <= 0) return;
    if (L <= 0) { for (long long s = 0; s < n; ++s) saida[s] = 0; return; }
    const long long pedaco = 65536;
    uint32_t *x = malloc(sizeof(uint32_t) * (size_t)MAX(pedaco, n));
    uint32_t crc = 0;
    for (long long p = 0; p < L; p += pedaco) {
        long long m = MIN(pedaco, L - p);
        ler(a + p, m, x);
        crc = ZPCRC32(crc, x, (size_t)m * 4);
    }
    const uint64_t octetos = (uint64_t)L * 4;
    const uint32_t zeros = ZPCRC32DeZeros(octetos), zerosMaisUm = ZPCRC32DeZeros(octetos + 1);
    const uint32_t K = zeros ^ zerosMaisUm;
    uint32_t U[256];
    for (int o = 0; o < 256; ++o) {
        uint8_t b = (uint8_t)o;
        U[o] = ZPCRC32Juntar(ZPCRC32(0, &b, 1), zeros, octetos) ^ zerosMaisUm;
    }
    uint32_t *cabeca = malloc(sizeof(uint32_t) * (size_t)n), *cauda = x;
    ler(a, n, cabeca);
    ler(a + L, n - 1, cauda);   // a última janela não precisa da trama seguinte
    uint32_t r = ~crc;
    for (long long s = 0; s < n; ++s) {
        saida[s] = ~r;
        if (s + 1 == n) break;
        const uint8_t *sai = (const uint8_t *)&cabeca[s], *entra = (const uint8_t *)&cauda[s];
        for (int j = 0; j < 4; ++j) r = ((r >> 8) ^ gZPTabelaCRC[(r ^ entra[j]) & 0xFF]) ^ U[sai[j]] ^ K;
    }
    free(cabeca);
    free(x);
}

static const long long kZPPontaCTDB = 10 * kZPSectorAR;   // tramas fora no princípio e no fim do disco

// A janela da faixa para o CTDB, dentro das W tramas dela: `de` tramas fora no
// princípio e `menos` no fim. `tramasDoDisco`: do princípio da faixa 1 ao fim.
static void ZPJanelaDoCTDB(BOOL primeira, BOOL ultima, long long tramasDoDisco, long long *de, long long *menos) {
    *de = primeira ? kZPPontaCTDB : 0;
    *menos = ultima ? kZPPontaCTDB + tramasDoDisco % kZPPontaCTDB : 0;
}

// O mesmo de ZPCRCsDeslizantes, sobre palavras já em memória.
static void ZPCRCsDasPalavras(const uint32_t *x, long long a, long long L, long long n, uint32_t *saida) {
    ZPCRCsDeslizantes(^(long long de, long long m, uint32_t *destino) {
        if (m > 0) memcpy(destino, x + de, sizeof(uint32_t) * (size_t)m);
    }, a, L, n, saida);
}

// O CRC de uma janela só de zeros: uma faixa muda coincide com ele em qualquer
// desvio, e não verifica nada (como a soma 0 do AccurateRip).
static BOOL ZPCRCDeSilencio(uint32_t crc, long long L) {
    return crc == ZPCRC32DeZeros((uint64_t)L * 4);
}

// O que o CTDB tem desse TOC (deslocamentos com os 150 e o fim): por faixa, um
// dicionário CRC → confiança somada das entradas com este TOC exacto e CRC
// por faixa. nil se não tem o disco, ou se não respondeu (`veio` a NO).
static NSArray<NSDictionary<NSNumber *, NSNumber *> *> *ZPSomasNoCTDB(NSArray<NSNumber *> *o, long fimDoDisco, BOOL *veio) {
    *veio = YES;
    if (!o.count) return nil;
    NSMutableArray<NSString *> *partes = [NSMutableArray array];
    for (NSNumber *x in o) [partes addObject:@(x.longValue - 150).stringValue];
    [partes addObject:@(fimDoDisco - 150).stringValue];
    NSString *toc = [partes componentsJoinedByString:@":"];
    NSData *d = ZPPedir([NSURL URLWithString:[@"http://db.cuetools.net/lookup2.php?version=3&ctdb=1&metadata=none&fuzzy=0&toc="
                                              stringByAppendingString:toc]], veio);
    if (!d.length) return nil;
    NSXMLDocument *xml = [[NSXMLDocument alloc] initWithData:d options:0 error:NULL];
    NSMutableArray<NSMutableDictionary<NSNumber *, NSNumber *> *> *somas = [NSMutableArray array];
    for (NSUInteger i = 0; i < o.count; ++i) [somas addObject:[NSMutableDictionary dictionary]];
    BOOL alguma = NO;
    for (NSXMLElement *e in [xml nodesForXPath:@"//*[local-name()='entry']" error:NULL]) {
        if (![e isKindOfClass:[NSXMLElement class]] || ![[e attributeForName:@"toc"].stringValue isEqualToString:toc]) continue;
        long conf = [e attributeForName:@"confidence"].stringValue.integerValue;
        NSArray<NSString *> *crcs = [[e attributeForName:@"trackcrcs"].stringValue componentsSeparatedByString:@" "];
        if (conf <= 0 || crcs.count != o.count) continue;
        for (NSUInteger t = 0; t < o.count; ++t) {
            NSNumber *crc = @((uint32_t)strtoul(crcs[t].UTF8String, NULL, 16));
            somas[t][crc] = @([somas[t][crc] longValue] + conf);
        }
        alguma = YES;
    }
    return alguma ? somas : nil;
}

// O grupo de edições pelo artista e pelo álbum, só para lhe procurar os CD. O
// «Maldição» da Amália (2026-12-31) ficou por verificar porque o CD de 2008 tem
// a primeira e a última faixas com outra duração: nenhuma edição batia, não se
// sabia o grupo, e as durações davam um TOC que não há. O CD estava nas duas
// bases, e o som coincidia. Aqui o nome chega, porque quem decide é o som. O
// título tem de ser o mesmo; havendo mais de um grupo assim, o do álbum. nil se
// não o houver, for ambíguo ou o MusicBrainz não responder (*respondeu a NO).
static NSString *ZPGrupoPeloNome(NSString *artista, NSString *album, BOOL *respondeu) {
    *respondeu = YES;
    if (!artista.length || !album.length) return nil;
    NSString *(^simples)(NSString *) = ^(NSString *t) {
        NSString *s = [t stringByFoldingWithOptions:NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch | NSWidthInsensitiveSearch locale:nil];
        return [[s componentsSeparatedByCharactersInSet:NSCharacterSet.alphanumericCharacterSet.invertedSet] componentsJoinedByString:@""];
    };
    [NSThread sleepForTimeInterval:1.1];   // um pedido por segundo ao MusicBrainz
    NSString *q = [NSString stringWithFormat:@"releasegroup:\"%@\" AND artist:\"%@\"", [album stringByReplacingOccurrencesOfString:@"\"" withString:@""],
                   [artista stringByReplacingOccurrencesOfString:@"\"" withString:@""]];
    NSDictionary *r = ZPPedirJSON(ZPEndereco(@"https://musicbrainz.org/ws/2/release-group/", @{ @"query": q, @"fmt": @"json", @"limit": @"10" }), respondeu);
    NSMutableArray<NSDictionary *> *iguais = [NSMutableArray array], *albuns = [NSMutableArray array];
    for (NSDictionary *g in r[@"release-groups"]) {
        if (![simples([ZPOuNada(g[@"title"]) description] ?: @"") isEqualToString:simples(album)]) continue;
        [iguais addObject:g];
        if ([ZPOuNada(g[@"primary-type"]) isEqual:@"Album"]) [albuns addObject:g];
    }
    NSArray<NSDictionary *> *bons = iguais.count == 1 ? iguais : albuns;
    return bons.count == 1 ? ZPOuNada(bons[0][@"id"]) : nil;
}

// Os TOC de CD do grupo, sem repetir: cada um com os deslocamentos (em
// sectores, com os 150 do princípio) e o fim, e o que o AccurateRip e o CTDB
// têm dele: em «somas», por faixa, um dicionário soma v1 ou v2 → confiança
// somada dos conjuntos; em «ctdb», CRC → confiança. Fica o TOC que uma das
// bases tiver; o que a outra não tem vem com os dicionários vazios.
static NSArray<NSDictionary *> *ZPDiscosNoAccurateRip(NSString *grupo, long disco, long faixasNoDisco, BOOL *respondeu) {
    *respondeu = YES;
    if (!grupo.length || faixasNoDisco <= 0) return @[];
    [NSThread sleepForTimeInterval:1.1];   // um pedido por segundo ao MusicBrainz
    BOOL ok = YES;
    NSDictionary *r = ZPPedirJSON(ZPEndereco(@"https://musicbrainz.org/ws/2/release",
                                             @{ @"release-group": grupo, @"inc": @"discids+media", @"limit": @"100", @"fmt": @"json" }), &ok);
    if (!ok) *respondeu = NO;
    NSMutableArray<NSDictionary *> *discos = [NSMutableArray array];
    NSMutableSet<NSString *> *vistos = [NSMutableSet set];
    for (NSDictionary *e in r[@"releases"]) {
        for (NSDictionary *m in e[@"media"]) {
            if (![[ZPOuNada(m[@"format"]) description] containsString:@"CD"]) continue;
            if ([ZPOuNada(m[@"position"]) longValue] != disco) continue;
            for (NSDictionary *dc in m[@"discs"]) {
                NSArray<NSNumber *> *o = ZPOuNada(dc[@"offsets"]);
                long fimDoDisco = [ZPOuNada(dc[@"sectors"]) longValue];
                if ((long)o.count != faixasNoDisco || fimDoDisco <= 0) continue;
                NSString *endereco = ZPEnderecoNoAccurateRip(o, fimDoDisco);
                if ([vistos containsObject:endereco]) continue;
                [vistos addObject:endereco];
                BOOL veio = YES, veioDoCTDB = YES;
                NSArray *somas = ZPSomasNoAccurateRip(o, fimDoDisco, &veio);
                NSArray *ctdb = ZPSomasNoCTDB(o, fimDoDisco, &veioDoCTDB);
                if (!veio || !veioDoCTDB) *respondeu = NO;
                if (!somas && !ctdb) continue;
                NSMutableArray *vazias = [NSMutableArray array];
                for (NSUInteger i = 0; i < o.count; ++i) [vazias addObject:@{}];
                [discos addObject:@{ @"offsets": o, @"fim": @(fimDoDisco), @"somas": somas ?: vazias, @"ctdb": ctdb ?: vazias,
                                     @"id": dc[@"id"] ?: @"" }];
            }
        }
    }
    return discos;
}

// Os TOC de CD que as durações das faixas dão, sem o MusicBrainz: `sectores` é
// a duração de cada faixa do disco, da primeira à última, em sectores (com
// casas decimais: as gravações e o catálogo são ao milésimo de segundo). Cada
// faixa arredondada por si, e as somas arredondadas, se derem outra coisa. As
// bases só respondem ao TOC exacto (o fuzzy=1 do CTDB não perdoa um sector), e
// quem decide é o som: um TOC errado não dá coincidências. O «Obsessão» da
// Amália (2026-12-31), de que o MusicBrainz só tem o vinil, coincidiu assim
// inteiro nas duas bases. Os mesmos dicionários de ZPDiscosNoAccurateRip.
static NSArray<NSDictionary *> *ZPDiscosPelasDuracoes(NSArray<NSNumber *> *sectores, BOOL *respondeu) {
    *respondeu = YES;
    NSMutableArray<NSDictionary *> *discos = [NSMutableArray array];
    if (!sectores.count || sectores.count > 99) return discos;
    NSMutableArray<NSNumber *> *porFaixa = [NSMutableArray arrayWithObject:@150], *porSoma = [NSMutableArray arrayWithObject:@150];
    double soma = 0.0;
    for (NSNumber *x in sectores) {
        if (x.doubleValue < 1.0) return discos;
        soma += x.doubleValue;
        [porFaixa addObject:@(porFaixa.lastObject.longValue + lround(x.doubleValue))];
        [porSoma addObject:@(150 + lround(soma))];
    }
    for (NSArray<NSNumber *> *toc in [porFaixa isEqual:porSoma] ? @[ porFaixa ] : @[ porFaixa, porSoma ]) {
        NSArray<NSNumber *> *o = [toc subarrayWithRange:NSMakeRange(0, sectores.count)];
        BOOL veio = YES, veioDoCTDB = YES;
        NSArray *somas = ZPSomasNoAccurateRip(o, toc.lastObject.longValue, &veio);
        NSArray *ctdb = ZPSomasNoCTDB(o, toc.lastObject.longValue, &veioDoCTDB);
        if (!veio || !veioDoCTDB) *respondeu = NO;
        if (!somas && !ctdb) continue;
        NSMutableArray *vazias = [NSMutableArray array];
        for (NSUInteger i = 0; i < o.count; ++i) [vazias addObject:@{}];
        [discos addObject:@{ @"offsets": o, @"fim": toc.lastObject, @"somas": somas ?: vazias, @"ctdb": ctdb ?: vazias, @"id": @"" }];
    }
    return discos;
}

// A faixa da edição digital como princípio da do CD, com a pausa do fim
// reposta a zeros. A Apple encurta as pausas entre faixas: no «Is This It» dos
// Strokes (2026-12-07) cada faixa do CD tem mais 3 a 5 s de zeros no fim, e só
// a última, sem pausa depois, coincidia. Com os zeros repostos coincidiram mais
// oito, todas a começar no princípio da faixa do CD. Os zeros não somam na v1
// nem na v2, por isso a soma é a do som que há, com os multiplicadores do CD.
//
// Procura a janela [a', b') da gravação, com o fim no corte de antes e o
// princípio a ±kZPPausaAR, e depois com o princípio no corte e o fim a
// ±kZPPausaAR, cuja v1 esteja em `alvo`. A v1 é linear: Σ (i−a'+1)·x[i] =
// Σ i·x[i] − (a'−1)·Σ x[i], e as duas somas andam uma tramas de cada vez. A
// faixa do CD (W tramas) tem de caber o som todo. Devolve a confiança (a maior
// entre v1 e v2; 0 se nada coincide), a janela e, em `v2`, a confiança da v2.
static const double kZPPausaAR = 0.05;   // s, para cada lado do corte
static NSString *const kZPNenhumaCoincide = @"NÃO coincide com o AccurateRip nem com o CTDB";

static long ZPComPausaReposta(const ZPGravacao *g, const ZPCorreccao *cs, int nc, long long a, long long b, long long W,
                              BOOL primeira, BOOL ultima, NSDictionary<NSNumber *, NSNumber *> *alvo,
                              long long *achadoA, long long *achadoB, long *v2) {
    const long long D = llround(kZPPausaAR * g->taxa);
    const long long de = primeira ? 5 * kZPSectorAR : 1, ate = ultima ? W - 5 * kZPSectorAR : W;
    *v2 = 0;
    if (!alvo.count || b - a <= 2 * D + de || a - D < 0 || b + D > g->n || b - a + 2 * D > ate) return 0;
    const long long r0 = a - D, n = b + D - r0;
    uint32_t *x = malloc(sizeof(uint32_t) * (size_t)n);
    ZPPalavrasAR(g, cs, nc, r0, n, x);
    long melhor = 0;
    long long melhorDesvio = LLONG_MAX;
    uint32_t S0 = 0, S1 = 0;
    // O princípio a variar (de a+D para a−D), o fim em b.
    for (long long i = a + D + de - 1; i < b; ++i) { S0 += x[i - r0]; S1 += (uint32_t)i * x[i - r0]; }
    for (long long aa = a + D; aa >= a - D; --aa) {
        if (aa < a + D) { long long i = aa + de - 1; S0 += x[i - r0]; S1 += (uint32_t)i * x[i - r0]; }
        NSNumber *c = alvo[@((uint32_t)(S1 - (uint32_t)(aa - 1) * S0))];
        long long d = llabs(aa - a);
        if (c && (c.longValue > melhor || (c.longValue == melhor && d < melhorDesvio))) {
            melhor = c.longValue; melhorDesvio = d; *achadoA = aa; *achadoB = b;
        }
    }
    // O fim a variar (de b−D para b+D), o princípio em a.
    S0 = 0; S1 = 0;
    for (long long i = a + de - 1; i < b - D; ++i) { S0 += x[i - r0]; S1 += (uint32_t)i * x[i - r0]; }
    for (long long bb = b - D; bb <= b + D; ++bb) {
        if (bb > b - D) { long long i = bb - 1; S0 += x[i - r0]; S1 += (uint32_t)i * x[i - r0]; }
        NSNumber *c = alvo[@((uint32_t)(S1 - (uint32_t)(a - 1) * S0))];
        long long d = llabs(bb - b);
        if (c && (c.longValue > melhor || (c.longValue == melhor && d < melhorDesvio))) {
            melhor = c.longValue; melhorDesvio = d; *achadoA = a; *achadoB = bb;
        }
    }
    if (melhor) {
        uint32_t soma = 0;
        for (long long i = *achadoA + de - 1; i < *achadoB; ++i) {
            uint64_t produto = (uint64_t)x[i - r0] * (uint64_t)(i - *achadoA + 1);
            soma += (uint32_t)produto + (uint32_t)(produto >> 32);
        }
        *v2 = [alvo[@(soma)] longValue];
    }
    free(x);
    return MAX(melhor, *v2);
}

// O mesmo pelo CTDB: a janela [a', b') da gravação é o princípio da faixa do
// CD e o resto, até ao fim dela, são zeros. O CRC não é linear, mas junta-se:
// o do som e o dos zeros (ZPCRC32DeZeros), por ZPCRC32Juntar. Com o fim fixo
// e o princípio a recuar, cada trama nova entra à frente do que havia; com o
// princípio fixo e o fim a avançar, entra atrás. `de` e `menos`: as tramas
// que o CTDB deixa fora nas pontas do disco (ZPJanelaDoCTDB). Devolve a
// confiança (0 se nada coincide) e a janela.
static long ZPComPausaRepostaCTDB(const ZPGravacao *g, const ZPCorreccao *cs, int nc, long long a, long long b, long long W,
                                  long long de, long long menos, NSDictionary<NSNumber *, NSNumber *> *alvo,
                                  long long *achadoA, long long *achadoB) {
    const long long D = llround(kZPPausaAR * g->taxa), ate = W - menos;
    if (!alvo.count || b - a <= 2 * D + de || a - D < 0 || b + D > g->n || b - a + 2 * D > ate) return 0;
    ZPPrepararCRC();
    const long long r0 = a - D, n = b + D - r0;
    uint32_t *x = malloc(sizeof(uint32_t) * (size_t)n);
    ZPPalavrasAR(g, cs, nc, r0, n, x);
    __block long melhor = 0;
    __block long long melhorDesvio = LLONG_MAX;
    void (^ver)(uint32_t, long long, long long, long long) = ^(uint32_t crcDoSom, long long somas, long long aa, long long bb) {
        const long long zeros = ate - de - somas;   // tramas a zeros até ao fim da janela
        uint32_t crc = ZPCRC32Juntar(crcDoSom, ZPCRC32DeZeros((uint64_t)zeros * 4), (uint64_t)zeros * 4);
        NSNumber *c = alvo[@(crc)];
        long long d = MAX(llabs(aa - a), llabs(bb - b));
        if (c && !ZPCRCDeSilencio(crc, ate - de) && (c.longValue > melhor || (c.longValue == melhor && d < melhorDesvio))) {
            melhor = c.longValue; melhorDesvio = d; *achadoA = aa; *achadoB = bb;
        }
    };
    // O fim em b, o princípio de a+D para a−D: o som é [aa+de, b).
    long long somas = b - (a + D + de);
    uint32_t crc = ZPCRC32(0, x + (a + D + de - r0), (size_t)somas * 4);
    for (long long aa = a + D; aa >= a - D; --aa) {
        if (aa < a + D) {
            crc = ZPCRC32Juntar(ZPCRC32(0, x + (aa + de - r0), 4), crc, (uint64_t)somas * 4);
            ++somas;
        }
        ver(crc, somas, aa, b);
    }
    // O princípio em a, o fim de b−D para b+D: o som é [a+de, bb).
    somas = b - D - (a + de);
    crc = ZPCRC32(0, x + (a + de - r0), (size_t)somas * 4);
    for (long long bb = b - D; bb <= b + D; ++bb) {
        if (bb > b - D) {
            crc = ZPCRC32(crc, x + (bb - 1 - r0), 4);
            ++somas;
        }
        ver(crc, somas, a, bb);
    }
    free(x);
    return melhor;
}

// Acerta as fronteiras das faixas inteiras de um álbum pelo AccurateRip, se
// houver coincidência. `numeros` e `discos` são, por faixa, o número e o disco
// do catálogo; `totais`, as faixas desse disco. `duracoes`: por disco, as de
// todas as faixas dele, em sectores (ver ZPDiscosPelasDuracoes); os TOC que
// dão juntam-se aos do MusicBrainz, que pode não responder ou não ter o CD
// (`grupo` a nil). Devolve a linha do relatório.
// Muda «inicio», «fim» e «como» de cada faixa e põe «ar» (confiança, 0 se não
// coincide). As faixas mudas (só zeros) não se verificam: seguem as vizinhas.
//
// Uma faixa que não coincide mas está presa a uma que coincide por uma cadeia
// de durações exactas (cortes encostados uns aos outros, cada um com a duração
// do catálogo) anda com ela: o desvio que o AccurateRip mediu na que coincide
// vale para toda a cadeia. É o caso das edições digitais com outras pausas que
// as do CD (o «Is This It» dos Strokes, 2026-12-07: só a última faixa tem a
// mesma duração no CD e coincidiu, +22 ms; as outras ficavam 22 ms ao lado).
// Manda mais do que o TOC do CD, que só serve se a edição for a do CD.
//
// O CTDB conta como o AccurateRip (ver «CTDB»): os CRC deslizam pelas mesmas
// posições, cada coincidência vota no mesmo princípio de disco, e uma faixa
// que coincida só com ele fica presa ali como ficaria pelo AccurateRip. Em
// «ctdb» fica a confiança dele.
static NSString *ZPAlinharPeloAccurateRip(const ZPGravacao *g, const ZPCorreccao *cs, int nc, NSArray<NSMutableDictionary *> *faixas,
                                          NSString *grupo, NSString *artista, NSString *album, NSArray<NSNumber *> *numeros, NSArray<NSNumber *> *discos, NSArray<NSNumber *> *totais,
                                          NSDictionary<NSNumber *, NSArray<NSNumber *> *> *duracoes) {
    const long long M = llround(kZPProcuraAR * g->taxa);
    if (llround(g->taxa) != 44100) return nil;
    // Os TOC de cada disco do álbum.
    NSMutableDictionary<NSNumber *, NSArray<NSDictionary *> *> *tocs = [NSMutableDictionary dictionary];
    BOOL semResposta = NO;
    for (NSUInteger i = 0; i < faixas.count; ++i) {
        if (tocs[discos[i]]) continue;
        BOOL ok = YES, okDuracoes = YES;
        if (!grupo.length) {
            grupo = ZPGrupoPeloNome(artista, album, &ok);
            if (!ok) semResposta = YES;
        }
        NSMutableArray<NSDictionary *> *deste = [ZPDiscosPelasDuracoes(duracoes[discos[i]] ?: @[], &okDuracoes) mutableCopy];
        for (NSDictionary *t in ZPDiscosNoAccurateRip(grupo, discos[i].longValue, totais[i].longValue, &ok)) {
            BOOL repetido = NO;
            for (NSDictionary *u in deste) if ([u[@"offsets"] isEqual:t[@"offsets"]] && [u[@"fim"] isEqual:t[@"fim"]]) repetido = YES;
            if (!repetido) [deste addObject:t];
        }
        tocs[discos[i]] = deste;
        if (!ok || !okDuracoes) semResposta = YES;
    }
    // Cada coincidência diz onde, na gravação, começaria o disco por aquele TOC:
    // a posição da faixa menos o seu deslocamento no TOC. É por aí que se
    // soma, e não pelo desvio ao corte de antes, que não é coerente ao
    // milissegundo de faixa para faixa (no Geogaddi, de +96 a +98 ms).
    // Chave: «índice do TOC:trama do princípio do disco».
    NSMutableArray<NSMutableDictionary<NSString *, NSNumber *> *> *achados = [NSMutableArray array];   // chave → confiança
    NSMutableArray<NSMutableDictionary<NSString *, NSNumber *> *> *achadosCTDB = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSNumber *> *peso = [NSMutableDictionary dictionary];               // chave → confiança no álbum
    NSMutableDictionary<NSString *, NSNumber *> *pesoAR = [NSMutableDictionary dictionary];             // a do AccurateRip só (para a v2)
    NSMutableArray<NSDictionary *> *todosOsTOC = [NSMutableArray array];
    for (NSNumber *d in tocs) [todosOsTOC addObjectsFromArray:tocs[d]];
    long long (^posicaoNoTOC)(NSDictionary *, long, long long *) = ^long long (NSDictionary *t, long k, long long *W) {
        NSArray<NSNumber *> *o = t[@"offsets"];
        *W = ((k < (long)o.count ? o[k].longLongValue : [t[@"fim"] longLongValue]) - o[k-1].longLongValue) * kZPSectorAR;
        return (o[k-1].longLongValue - o[0].longLongValue) * kZPSectorAR;
    };
    uint32_t *somas = malloc(sizeof(uint32_t) * (size_t)(2 * M + 1));
    for (NSUInteger i = 0; i < faixas.count; ++i) {
        NSMutableDictionary<NSString *, NSNumber *> *daqui = [NSMutableDictionary dictionary], *daquiCTDB = [NSMutableDictionary dictionary];
        [achados addObject:daqui];
        [achadosCTDB addObject:daquiCTDB];
        long k = numeros[i].longValue;
        long long a = [faixas[i][@"inicio"] longLongValue] - M;
        for (NSDictionary *t in tocs[discos[i]]) {
            const long total = (long)[t[@"offsets"] count];
            if (k < 1 || k > total) continue;
            long long W = 0, noTOC = posicaoNoTOC(t, k, &W);
            NSDictionary<NSNumber *, NSNumber *> *alvo = t[@"somas"][k-1], *alvoCTDB = t[@"ctdb"][k-1];
            if (a < 0 || a + W + 2 * M + 1 > g->n) continue;
            const unsigned long indice = (unsigned long)[todosOsTOC indexOfObjectIdenticalTo:t];
            if (alvo.count) {
                ZPSomasDaFaixaAR(g, cs, nc, a, W, k == 1, k == total, 2 * M + 1, somas);
                for (long long s = 0; s <= 2 * M; ++s) {
                    NSNumber *conf = alvo[@(somas[s])];
                    if (!conf) continue;
                    NSString *chave = [NSString stringWithFormat:@"%lu:%lld", indice, a + s - noTOC];
                    if (conf.longValue > [daqui[chave] longValue]) daqui[chave] = conf;
                }
            }
            long long de = 0, menos = 0;
            ZPJanelaDoCTDB(k == 1, k == total, ([t[@"fim"] longLongValue] - [t[@"offsets"][0] longLongValue]) * kZPSectorAR, &de, &menos);
            if (alvoCTDB.count && W - de - menos > 0) {
                ZPCRCsDeslizantes(^(long long de2, long long m, uint32_t *destino) { ZPPalavrasAR(g, cs, nc, de2, m, destino); },
                                  a + de, W - de - menos, 2 * M + 1, somas);
                for (long long s = 0; s <= 2 * M; ++s) {
                    NSNumber *conf = alvoCTDB[@(somas[s])];
                    if (!conf || ZPCRCDeSilencio(somas[s], W - de - menos)) continue;
                    NSString *chave = [NSString stringWithFormat:@"%lu:%lld", indice, a + s - noTOC];
                    if (conf.longValue > [daquiCTDB[chave] longValue]) daquiCTDB[chave] = conf;
                }
            }
        }
        for (NSString *c in daqui) {
            peso[c] = @([peso[c] longValue] + daqui[c].longValue);
            pesoAR[c] = @([pesoAR[c] longValue] + daqui[c].longValue);
        }
        for (NSString *c in daquiCTDB) peso[c] = @([peso[c] longValue] + daquiCTDB[c].longValue);
    }
    free(somas);
    // Nenhuma v1 bateu: o disco pode estar na base só em v2. A mesma procura,
    // faixa a faixa e TOC a TOC, pelas candidatas de ZPProcurarPelaV2. Conta
    // só o AccurateRip: o que o CTDB achou já está no peso.
    const BOOL porV2 = !pesoAR.count;
    for (NSUInteger i = 0; porV2 && i < faixas.count; ++i) {
        NSMutableDictionary<NSString *, NSNumber *> *daqui = achados[i];
        long k = numeros[i].longValue;
        long long a = [faixas[i][@"inicio"] longLongValue] - M;
        for (NSDictionary *t in tocs[discos[i]]) {
            if (k < 1 || k > (long)[t[@"offsets"] count]) continue;
            long long W = 0, noTOC = posicaoNoTOC(t, k, &W);
            NSDictionary<NSNumber *, NSNumber *> *alvo = t[@"somas"][k-1];
            if (!alvo.count || a < 0 || a + W + 2 * M + 1 > g->n) continue;
            uint32_t *x = malloc(sizeof(uint32_t) * (size_t)(W + 2 * M + 1));
            ZPPalavrasAR(g, cs, nc, a, W + 2 * M + 1, x);
            const NSUInteger indice = [todosOsTOC indexOfObjectIdenticalTo:t];
            ZPProcurarPelaV2(x, 0, W, k == 1, k == (long)[t[@"offsets"] count], 2 * M + 1, alvo, ^(long long s, long conf) {
                NSString *chave = [NSString stringWithFormat:@"%lu:%lld", (unsigned long)indice, a + s - noTOC];
                if (conf > [daqui[chave] longValue]) daqui[chave] = @(conf);
            });
            free(x);
        }
        for (NSString *c in daqui) peso[c] = @([peso[c] longValue] + daqui[c].longValue);
    }
    NSString *melhor = nil;
    for (NSString *c in peso) if (!melhor || peso[c].longValue > peso[melhor].longValue) melhor = c;
    if (!todosOsTOC.count) {
        return semResposta ? @"AccurateRip e CTDB: o MusicBrainz, o AccurateRip ou o CTDB não responderam; cortes sem verificação."
                           : @"AccurateRip e CTDB: não encontrei o CD, nem pelas durações nem pelos que o MusicBrainz conhece (pode lá estar com outras durações); cortes sem verificação.";
    }
    // As faixas: pelo princípio de disco do álbum; uma que só coincida noutro
    // (uma pausa entre faixas parte a cadeia) fica no seu. As que não coincidem
    // ficam onde o TOC do álbum as põe, encostadas às vizinhas, se isso estiver
    // a menos de ±0,5 s do corte de antes; senão ficam como estavam.
    const NSUInteger nf = faixas.count;
    long long *antesInicio = malloc(sizeof(long long) * nf), *antesFim = malloc(sizeof(long long) * nf), *desvio = malloc(sizeof(long long) * nf);
    BOOL *coincide = calloc(nf, sizeof(BOOL));
    for (NSUInteger i = 0; i < nf; ++i) {
        antesInicio[i] = [faixas[i][@"inicio"] longLongValue];
        antesFim[i] = [faixas[i][@"fim"] longLongValue];
    }
    NSUInteger verificadas = 0, mudas = 0, semVerificar = 0, comPausa = 0, peloAR = 0, peloCTDB = 0;
    long confianca = 0, confiancaCTDB = 0;
    NSMutableArray<NSNumber *> *desvios = [NSMutableArray array];
    if (!melhor) {
        for (NSDictionary *f in faixas) {
            if ([f[@"silencio"] boolValue]) ++mudas; else ++semVerificar;
        }
    }
    NSArray<NSString *> *partes = [melhor componentsSeparatedByString:@":"];
    NSDictionary *tocDoAlbum = melhor ? todosOsTOC[(NSUInteger)partes[0].integerValue] : nil;
    const long long discoDoAlbum = partes[1].longLongValue;
    for (NSUInteger i = 0; melhor && i < faixas.count; ++i) {
        NSMutableDictionary *f = faixas[i];
        NSDictionary<NSString *, NSNumber *> *daqui = achados[i], *daquiCTDB = achadosCTDB[i];
        NSString *c = daqui[melhor] || daquiCTDB[melhor] ? melhor : nil;
        if (!c) for (NSString *x in daqui) if (!c || daqui[x].longValue > [daqui[c] longValue]) c = x;
        if (!c) for (NSString *x in daquiCTDB) if (!c || daquiCTDB[x].longValue > [daquiCTDB[c] longValue]) c = x;
        long k = numeros[i].longValue;
        long long antes = [f[@"inicio"] longLongValue], W = 0, inicio = -1;
        NSDictionary *t = c ? todosOsTOC[(NSUInteger)[[c componentsSeparatedByString:@":"][0] integerValue]] : tocDoAlbum;
        long long disco = c ? [[c componentsSeparatedByString:@":"][1] longLongValue] : discoDoAlbum;
        if (k >= 1 && k <= (long)[t[@"offsets"] count]) inicio = disco + posicaoNoTOC(t, k, &W);
        BOOL muda = [f[@"silencio"] boolValue];
        if (c) {
            NSDictionary<NSNumber *, NSNumber *> *alvo = t[@"somas"][k-1], *alvoCTDB = t[@"ctdb"][k-1];
            // Achada pela v1, confirma-se a v2 ali; achada pela v2, daqui[c] já é a confiança dela; achada
            // só pelo CTDB, vêem-se ali a v1 (que não bateu ali, ou teria voto) e a v2.
            long v1 = porV2 ? 0 : [daqui[c] longValue];
            long v2 = porV2 ? [daqui[c] longValue]
                    : alvo.count ? [alvo[@(ZPSomaV2DaFaixaAR(g, cs, nc, inicio, W, k == 1, k == (long)[t[@"offsets"] count]))] longValue] : 0;
            long c3 = [daquiCTDB[c] longValue];
            f[@"ar"] = @(MAX(v1, v2));
            f[@"ctdb"] = @(c3);
            confianca = MAX(confianca, MAX(v1, v2));
            confiancaCTDB = MAX(confiancaCTDB, c3);
            if (v1 || v2) ++peloAR;
            if (c3) ++peloCTDB;
            [desvios addObject:@((inicio - antes) * 1000.0 / g->taxa)];
            ++verificadas;
            coincide[i] = YES;
            desvio[i] = inicio - antes;
            NSString *peloAccurateRip = v1 ? [NSString stringWithFormat:@"AccurateRip, confiança %ld na v1%@", v1,
                                              v2 ? [NSString stringWithFormat:@" e %ld na v2", v2] : @""]
                                      : v2 ? [NSString stringWithFormat:@"AccurateRip, confiança %ld só na v2", v2]
                                      : alvo.count ? @"NÃO coincide com o AccurateRip" : @"o AccurateRip não tem esta faixa";
            NSString *peloCT = c3 ? [NSString stringWithFormat:@"CTDB, confiança %ld", c3]
                             : alvoCTDB.count ? @"NÃO coincide com o CTDB" : @"o CTDB não tem esta faixa";
            f[@"como"] = [NSString stringWithFormat:@"%@; %@ (%+.0f ms do corte de antes)", peloAccurateRip, peloCT,
                          (inicio - antes) * 1000.0 / g->taxa];
        } else {
            f[@"ar"] = @0;
            f[@"ctdb"] = @0;
            if (muda) ++mudas; else ++semVerificar;
            if (inicio < 0 || llabs(inicio - antes) > M) {
                f[@"como"] = [NSString stringWithFormat:@"%@; %@ (sem verificação)", muda ? @"silêncio digital" : kZPNenhumaCoincide, f[@"como"]];
                continue;
            }
            f[@"como"] = [NSString stringWithFormat:@"%@; onde o TOC do CD a põe (%+.0f ms do corte de antes)",
                          muda ? @"silêncio digital, nada a verificar" : kZPNenhumaCoincide, (inicio - antes) * 1000.0 / g->taxa];
        }
        f[@"inicio"] = @(MAX(inicio, 0LL));
        f[@"fim"] = @(MIN(inicio + W, g->n));
        if (i > 0 && [faixas[i-1][@"fim"] longLongValue] > inicio) faixas[i-1][@"fim"] = @(inicio);   // sem sobreposições
    }
    // As que não coincidiram, com a pausa do CD reposta a zeros (ver
    // ZPComPausaReposta), contra cada TOC do disco, no corte de antes.
    for (NSUInteger i = 0; i < nf; ++i) {
        NSMutableDictionary *f = faixas[i];
        if (coincide[i] || [f[@"silencio"] boolValue]) continue;
        long k = numeros[i].longValue, melhorConf = 0, melhorV2 = 0, melhorCTDB = 0;
        long long ma = 0, mb = 0, ca = 0, cb = 0;
        for (NSDictionary *t in tocs[discos[i]]) {
            long total = (long)[t[@"offsets"] count];
            if (k < 1 || k > total) continue;
            long long W = 0, aa = 0, bb = 0, de = 0, menos = 0;
            posicaoNoTOC(t, k, &W);
            long v2 = 0;
            long conf = ZPComPausaReposta(g, cs, nc, antesInicio[i], antesFim[i], W, k == 1, k == total, t[@"somas"][k-1], &aa, &bb, &v2);
            if (conf > melhorConf) { melhorConf = conf; melhorV2 = v2; ma = aa; mb = bb; }
            ZPJanelaDoCTDB(k == 1, k == total, ([t[@"fim"] longLongValue] - [t[@"offsets"][0] longLongValue]) * kZPSectorAR, &de, &menos);
            conf = ZPComPausaRepostaCTDB(g, cs, nc, antesInicio[i], antesFim[i], W, de, menos, t[@"ctdb"][k-1], &aa, &bb);
            if (conf > melhorCTDB) { melhorCTDB = conf; ca = aa; cb = bb; }
        }
        if (!melhorConf && !melhorCTDB) continue;
        if (!melhorConf) { ma = ca; mb = cb; }   // só o CTDB: a janela dele
        double ms = (ma - antesInicio[i]) * 1000.0 / g->taxa, msFim = (mb - antesFim[i]) * 1000.0 / g->taxa;
        f[@"ar"] = @(melhorConf);
        f[@"ctdb"] = @(melhorCTDB);
        f[@"inicio"] = @(ma);
        f[@"fim"] = @(mb);
        f[@"como"] = [NSString stringWithFormat:@"%@; %@; com a pausa do CD reposta a zeros (princípio %+.1f ms, fim %+.1f ms do corte de antes)",
                      melhorConf ? [NSString stringWithFormat:@"AccurateRip, confiança %ld%@", melhorConf,
                                    melhorV2 ? [NSString stringWithFormat:@", %ld na v2", melhorV2] : @""] : @"NÃO coincide com o AccurateRip",
                      melhorCTDB ? [NSString stringWithFormat:@"CTDB, confiança %ld", melhorCTDB] : @"NÃO coincide com o CTDB",
                      ms, msFim];
        coincide[i] = YES;
        desvio[i] = ma - antesInicio[i];
        confianca = MAX(confianca, melhorConf);
        confiancaCTDB = MAX(confiancaCTDB, melhorCTDB);
        if (melhorConf) ++peloAR;
        if (melhorCTDB) ++peloCTDB;
        [desvios addObject:@(ms)];
        ++verificadas;
        ++comPausa;
        --semVerificar;
    }
    if (!verificadas) {
        free(antesInicio); free(antesFim); free(desvio); free(coincide);
        return @"AccurateRip e CTDB: nenhuma faixa coincide com o CD, nem com as pausas do CD repostas (outro master, ou a gravação não é a do CD); cortes sem verificação.";
    }
    // A cadeia: entre x e x+1, cortes encostados e ambas com a duração exacta
    // do catálogo (a menos de 2 tramas, o arredondamento da soma).
    BOOL (^elo)(NSUInteger) = ^BOOL (NSUInteger x) {
        if (x + 1 >= nf || antesFim[x] != antesInicio[x + 1]) return NO;
        for (NSUInteger y = x; y <= x + 1; ++y) {
            if (![faixas[y][@"duracaoExacta"] boolValue]) return NO;
            if (llabs(antesFim[y] - antesInicio[y] - llround([faixas[y][@"duracao"] doubleValue] * g->taxa)) > 2) return NO;
        }
        return YES;
    };
    NSUInteger pelaCadeia = 0;
    for (NSUInteger i = 0; i < nf; ++i) {
        if (coincide[i]) continue;
        // A que coincide mais perto, para trás ou para a frente, sem elo partido.
        NSInteger ancora = -1;
        for (NSUInteger passo = 1; passo < nf && ancora < 0; ++passo) {
            if (i >= passo && coincide[i - passo]) {
                BOOL inteira = YES;
                for (NSUInteger x = i - passo; x < i && inteira; ++x) inteira = elo(x);
                if (inteira) ancora = (NSInteger)(i - passo);
            }
            if (ancora < 0 && i + passo < nf && coincide[i + passo]) {
                BOOL inteira = YES;
                for (NSUInteger x = i; x < i + passo && inteira; ++x) inteira = elo(x);
                if (inteira) ancora = (NSInteger)(i + passo);
            }
        }
        if (ancora < 0) continue;
        long long d = desvio[ancora], inicio = antesInicio[i] + d;
        NSMutableDictionary *f = faixas[i];
        if (inicio < 0 || antesFim[i] + d > g->n) continue;
        NSString *como = f[@"como"];
        NSRange ponto = [como rangeOfString:@"; "];
        f[@"como"] = [NSString stringWithFormat:@"%@; pela cadeia das durações a partir da faixa %@, que coincide (%+.0f ms do corte de antes)",
                      ponto.location != NSNotFound ? [como substringToIndex:ponto.location] : kZPNenhumaCoincide,
                      numeros[(NSUInteger)ancora], d * 1000.0 / g->taxa];
        f[@"inicio"] = @(inicio);
        f[@"fim"] = @(antesFim[i] + d);
        ++pelaCadeia;
    }
    // Faixas que estavam encostadas continuam encostadas: o que ficar entre o
    // fim de uma e o princípio da seguinte vai para a primeira. O fim de uma
    // que coincide com a pausa reposta cai em zeros, onde qualquer fim dá a
    // mesma soma; e as que andaram pela cadeia podem ficar uns décimos de ms
    // aquém das vizinhas (as durações da Apple são ao milésimo). Sem isto,
    // essas tramas não iam para ficheiro nenhum.
    //
    // Mas uma faixa que coincide fica com as tramas da do CD, nem mais nem
    // menos: se só uma das duas coincide, a folga (ou a sobreposição) é da
    // outra. No Discovery dos Daft Punk (2026-12-12) a Apple dá à Voyager, que
    // coincide, mais 15 tramas do que o CD; a Veridis Quo, pela cadeia, começava
    // 15 tramas depois do fim dela, e a Voyager ficava com elas e deixava de
    // ser a do CD.
    for (NSUInteger i = 0; i + 1 < nf; ++i) {
        if (antesFim[i] != antesInicio[i+1]) continue;
        if ([faixas[i][@"fim"] longLongValue] >= [faixas[i+1][@"inicio"] longLongValue]) continue;
        if (coincide[i] && !coincide[i+1]) faixas[i+1][@"inicio"] = faixas[i][@"fim"];
        else faixas[i][@"fim"] = faixas[i+1][@"inicio"];
    }
    for (NSUInteger i = 1; i < nf; ++i) {   // sem sobreposições
        if ([faixas[i-1][@"fim"] longLongValue] <= [faixas[i][@"inicio"] longLongValue]) continue;
        if (coincide[i-1] && !coincide[i] && [faixas[i-1][@"fim"] longLongValue] < [faixas[i][@"fim"] longLongValue])
            faixas[i][@"inicio"] = faixas[i-1][@"fim"];
        else faixas[i-1][@"fim"] = faixas[i][@"inicio"];
    }
    free(antesInicio); free(antesFim); free(desvio); free(coincide);
    NSUInteger peloTOC = semVerificar + mudas - pelaCadeia;
    return [NSString stringWithFormat:@"AccurateRip e CTDB: %lu de %lu faixas coincidem com o CD (AccurateRip %lu, confiança até %ld; CTDB %lu, confiança até %ld)%@%@%@%@ (%+.0f ms em mediana do corte de antes).",
            (unsigned long)verificadas, (unsigned long)(verificadas + semVerificar),
            (unsigned long)peloAR, confianca, (unsigned long)peloCTDB, confiancaCTDB,
            comPausa ? [NSString stringWithFormat:@", %lu delas com a pausa do CD reposta a zeros", (unsigned long)comPausa] : @"",
            pelaCadeia ? [NSString stringWithFormat:@"; %lu %@ com %@ pela cadeia das durações", (unsigned long)pelaCadeia,
                          pelaCadeia == 1 ? @"anda" : @"andam", verificadas == 1 ? @"ela" : @"elas"] : @"",
            peloTOC ? @"; as outras ficam onde o TOC as põe" : @"",
            mudas ? [NSString stringWithFormat:@"; mais %lu de silêncio digital, sem nada a verificar", (unsigned long)mudas] : @"",
            ZPMediana(desvios)];
}

#pragma mark - As etiquetas do MusicBrainz, mais tarde

// Junta a um FLAC as etiquetas que ele não tenha; as que tem ficam.
static BOOL ZPJuntarEtiquetas(NSString *caminho, NSArray<NSArray<NSString *> *> *novas) {
    FLAC__Metadata_Chain *cadeia = FLAC__metadata_chain_new();
    BOOL bem = NO;
    if (cadeia && FLAC__metadata_chain_read(cadeia, caminho.fileSystemRepresentation)) {
        FLAC__Metadata_Iterator *it = FLAC__metadata_iterator_new();
        FLAC__metadata_iterator_init(it, cadeia);
        do {
            FLAC__StreamMetadata *b = FLAC__metadata_iterator_get_block(it);
            if (b->type != FLAC__METADATA_TYPE_VORBIS_COMMENT) continue;
            bem = YES;
            for (NSArray<NSString *> *e in novas) {
                if (FLAC__metadata_object_vorbiscomment_find_entry_from(b, 0, e[0].UTF8String) >= 0) continue;
                FLAC__StreamMetadata_VorbisComment_Entry c;
                if (!FLAC__metadata_object_vorbiscomment_entry_from_name_value_pair(&c, e[0].UTF8String, e[1].UTF8String)
                    || !FLAC__metadata_object_vorbiscomment_append_comment(b, c, false)) bem = NO;
            }
            break;
        } while (FLAC__metadata_iterator_next(it));
        FLAC__metadata_iterator_delete(it);
        if (bem) {
            FLAC__metadata_chain_sort_padding(cadeia);
            bem = FLAC__metadata_chain_write(cadeia, true, false);
        }
    }
    if (cadeia) FLAC__metadata_chain_delete(cadeia);
    return bem;
}

// As faixas do álbum que a Apple não tem: «; o álbum tem 11 e a Apple não tem a 06»,
// ou nada. O «A Chieftains Celebration» salta da 5 para a 7, e o relatório dizia «10 de
// 10 faixas» como se não faltasse nenhuma (2027-01-02). Procuram-se os números saltados
// e, no fim do disco, o que falta até ao «trackCount», que só conta se for maior do que
// o último número: no Double Negative diz 10, e são 11. Um vídeo também ocupa um número:
// se houver saltos, pergunta-se por eles à Apple, e sem resposta não se afirma nada.
static NSString *ZPFaixasQueAAppleNaoTem(NSArray<NSDictionary *> *doCatalogo, NSDictionary *album) {
    NSMutableDictionary<NSNumber *, NSMutableIndexSet *> *numeros = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSNumber *, NSNumber *> *totais = [NSMutableDictionary dictionary];
    for (NSDictionary *t in doCatalogo) {
        const long n = [ZPOuNada(t[@"trackNumber"]) longValue], anunciadas = [ZPOuNada(t[@"trackCount"]) longValue];
        NSNumber *disco = @([(ZPOuNada(t[@"discNumber"]) ?: @1) longValue]);
        if (n <= 0) continue;
        if (!numeros[disco]) numeros[disco] = [NSMutableIndexSet indexSet];
        [numeros[disco] addIndex:(NSUInteger)n];
        totais[disco] = @(MAX(totais[disco].longValue, MAX(n, anunciadas)));
    }
    BOOL saltos = NO;
    for (NSNumber *disco in totais) if (numeros[disco].count < totais[disco].unsignedIntegerValue) saltos = YES;
    if (!saltos || !album[@"collectionId"]) return @"";
    BOOL respondeu = YES;
    NSDictionary *r = ZPPedirJSON(ZPEndereco(@"https://itunes.apple.com/lookup",
                                             @{ @"id": [album[@"collectionId"] description], @"entity": @"musicVideo",
                                                @"country": album[@"loja"] ?: @"us", @"limit": @"200" }), &respondeu);
    if (![ZPOuNada(r[@"results"]) count]) return @"";
    for (NSDictionary *t in r[@"results"]) {
        const long n = [ZPOuNada(t[@"trackNumber"]) longValue];
        if (n > 0) [numeros[@([(ZPOuNada(t[@"discNumber"]) ?: @1) longValue])] addIndex:(NSUInteger)n];
    }
    NSMutableArray<NSString *> *faltam = [NSMutableArray array];
    long total = 0;
    for (NSNumber *disco in [totais.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        total += totais[disco].longValue;
        for (long n = 1; n <= totais[disco].longValue; ++n) {
            if ([numeros[disco] containsIndex:(NSUInteger)n]) continue;
            [faltam addObject:totais.count > 1 ? [NSString stringWithFormat:@"%02ld do CD%02ld", n, disco.longValue] : [NSString stringWithFormat:@"%02ld", n]];
        }
    }
    if (!faltam.count) return @"";
    NSString *quais = faltam.lastObject;
    if (faltam.count > 1) quais = [NSString stringWithFormat:@"%@ e %@", [[faltam subarrayWithRange:NSMakeRange(0, faltam.count - 1)] componentsJoinedByString:@", "], faltam.lastObject];
    return [NSString stringWithFormat:@"; o álbum tem %ld e a Apple não tem %@ %@", total, faltam.count > 1 ? @"as" : @"a", quais];
}

// O MusicBrainz não respondeu durante o processamento, que não esperou por ele:
// pergunta-se outra vez de 10 em 10 minutos, até 24 horas, e juntam-se aos FLAC
// os identificadores, o ISRC, a editora e o código de barras. Só o que falta:
// os títulos, os nomes dos ficheiros e o resto ficam como estão, e só enquanto
// os ficheiros estiverem onde se escreveram (/var/tmp). Um álbum que já tenha
// ido para a fonoteca não se toca. Se o tocaTintas fechar, desiste-se.
static void ZPCompletarMaisTarde(NSDictionary *a, NSDate *desde) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(600 * NSEC_PER_SEC)), dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool {
            NSFileManager *fm = [NSFileManager defaultManager];
            NSDictionary<NSString *, id> *ficheiros = a[@"porCompletar"];
            BOOL algum = NO;
            for (NSString *c in ficheiros) if ([fm fileExistsAtPath:c]) algum = YES;
            if (!algum) return;
            NSArray<NSDictionary *> *ordenadas = [a[@"faixasDoCatalogo"] sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *x, NSDictionary *y) {
                NSComparisonResult r = [x[@"discNumber"] compare:y[@"discNumber"]];
                return r != NSOrderedSame ? r : [x[@"trackNumber"] compare:y[@"trackNumber"]];
            }];
            BOOL respondeu = YES;
            NSDictionary *mb = ZPEdicaoNoMusicBrainz(a[@"catalogo"][@"artistName"] ?: a[@"artista"],
                                                     ZPSemSufixoDaApple(a[@"catalogo"][@"collectionName"] ?: a[@"nome"]),
                                                     [ordenadas valueForKey:@"trackTimeMillis"], &respondeu);
            if (!mb && !respondeu) {
                if (-desde.timeIntervalSinceNow < 24 * 3600.0) ZPCompletarMaisTarde(a, desde);
                return;
            }
            NSUInteger completas = 0;
            if (mb) {
                NSMutableArray<NSDictionary *> *daEdicao = [NSMutableArray array];
                for (NSDictionary *m in mb[@"media"]) [daEdicao addObjectsFromArray:m[@"tracks"] ?: @[]];
                NSArray *editoras = ZPOuNada(mb[@"label-info"]);
                for (NSString *c in ficheiros) {
                    NSUInteger k = [[ordenadas valueForKey:@"trackId"] indexOfObject:ficheiros[c]];
                    if (k == NSNotFound || k >= daEdicao.count || ![fm fileExistsAtPath:c]) continue;
                    NSDictionary *mt = daEdicao[k], *gravacao = ZPOuNada(mt[@"recording"]);
                    NSMutableArray<NSArray<NSString *> *> *et = [NSMutableArray array];
                    void (^por)(NSString *, id) = ^(NSString *n, id v) {
                        NSString *s = [ZPOuNada(v) description];
                        if (s.length) [et addObject:@[ n, s ]];
                    };
                    por(@"LABEL", editoras.count ? ZPOuNada(ZPOuNada(editoras[0][@"label"])[@"name"]) : nil);
                    por(@"ISRC", [ZPOuNada(gravacao[@"isrcs"]) firstObject]);
                    por(@"BARCODE", mb[@"barcode"]);
                    por(@"MUSICBRAINZ_ALBUMID", mb[@"id"]);
                    por(@"MUSICBRAINZ_RELEASEGROUPID", ZPOuNada(mb[@"release-group"])[@"id"]);
                    por(@"MUSICBRAINZ_TRACKID", gravacao[@"id"]);
                    por(@"MUSICBRAINZ_RELEASETRACKID", mt[@"id"]);
                    if (ZPJuntarEtiquetas(c, et)) ++completas;
                }
            }
            NSLog(@"[Pós-gravação] %@ — %@: o MusicBrainz respondeu mais tarde; %@.", a[@"artista"], a[@"nome"],
                  mb ? [NSString stringWithFormat:@"edição %@, etiquetas em %lu FLAC", mb[@"id"], (unsigned long)completas]
                     : @"sem edição que bata sem ambiguidade");
        }
    });
}

#pragma mark - O processamento

// A capa também solta, em albumart_backup/, como nas pastas da fonoteca: os
// mesmos bytes que vão embutidos, em cover.jpg ou cover.png, que é onde o
// tocaTintas a procura. Só um formato que ele aí não lê (GIF, WebP, HEIC…)
// passa a PNG, que não perde nada. Uma que lá esteja (uma faixa regravada para
// um álbum já feito) fica. Devolve a frase do relatório, com espaço à frente.
static NSString *ZPGuardarCapaSolta(NSURL *pasta, NSData *capa) {
    if (!capa) return @" Sem capa.";
    NSURL *copias = [pasta URLByAppendingPathComponent:@"albumart_backup" isDirectory:YES];
    NSString *formato = ZPFormatoDaImagem(capa);
    NSData *solta = capa;
    if (![formato isEqualToString:@"jpg"] && ![formato isEqualToString:@"png"]) {
        formato = @"png";
        solta = [[NSBitmapImageRep imageRepWithData:capa] representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
    }
    NSString *nome = [@"cover" stringByAppendingPathExtension:formato];
    NSURL *destino = [copias URLByAppendingPathComponent:nome];
    for (NSString *outro in @[ @"cover.jpg", @"cover.png" ]) {
        if ([[NSFileManager defaultManager] fileExistsAtPath:[copias URLByAppendingPathComponent:outro].path]) {
            return @" A capa que já estava em albumart_backup ficou.";
        }
    }
    if (solta && [[NSFileManager defaultManager] createDirectoryAtURL:copias withIntermediateDirectories:YES attributes:nil error:NULL]
        && [solta writeToURL:destino atomically:YES]) {
        return [NSString stringWithFormat:@" Capa em albumart_backup/%@.", nome];
    }
    return [NSString stringWithFormat:@" Não consegui escrever albumart_backup/%@.", nome];
}

// As reticências, «...» ou «. . .» (o catálogo da Apple escreve «. . . XYZ»,
// dos Moose), passam a «…», como na janela, e à cabeça sem o espaço que a
// grafia espaçada deixa («…XYZ», como na capa): um nome começado por ponto fica
// escondido no Finder, e antes tirava-se o primeiro ponto e ficava
// « . . XYZ», a começar por um espaço. Os pontos que ainda sobrem à cabeça
// tiram-se, e os espaços que eles deixem também.
static NSString *ZPNomeDeFicheiro(NSString *s) {
    NSString *n = [[s ?: @"" stringByReplacingOccurrencesOfString:@"/" withString:@"-"]
                   stringByReplacingOccurrencesOfString:@":" withString:@""];
    NSCharacterSet *espacos = [NSCharacterSet whitespaceCharacterSet];
    n = [n stringByTrimmingCharactersInSet:espacos];
    n = [n stringByReplacingOccurrencesOfString:@"^\\. \\. \\. ?" withString:@"…"
                                        options:NSRegularExpressionSearch range:NSMakeRange(0, n.length)];
    n = [[n stringByReplacingOccurrencesOfString:@". . ." withString:@"…"]
         stringByReplacingOccurrencesOfString:@"..." withString:@"…"];
    while ([n hasPrefix:@"."]) n = [[n substringFromIndex:1] stringByTrimmingCharactersInSet:espacos];
    return n.length ? n : @"Sem nome";
}

// A faixa como o Música a mostrava, em JSON, para a etiqueta APPLE_MUSICA. Os
// nomes do ficheiro vêm do MusicBrainz ou do catálogo e podem ser outros (o
// «ОМ» do Grünberg, em 2026-11-08, saiu com os títulos em inglês da loja
// americana, e o Música mostra-os em cirílico). Por esta etiqueta a fonoteca
// liga as audições pelo Música ao ficheiro sem comparar nomes — com os mesmos
// campos que o tocaTintas lhe passa no «ouvir-musica». O persistent ID não
// serve: nas faixas do catálogo muda de cada vez que tocam.
static NSString *ZPDescricaoDoMusica(NSDictionary *m) {
    NSDictionary *d = @{ @"artista": ZPOuNada(m[@"artista"]) ?: @"",
                         @"album":   ZPOuNada(m[@"album"]) ?: @"",
                         @"disco":   ZPOuNada(m[@"disco"]) ?: @0,
                         @"faixa":   ZPOuNada(m[@"faixa"]) ?: @0,
                         @"titulo":  ZPOuNada(m[@"titulo"]) ?: @"",
                         @"duracao": ZPOuNada(m[@"duracao"]) ?: @0 };
    NSData *j = [NSJSONSerialization dataWithJSONObject:d
                                                options:NSJSONWritingSortedKeys | NSJSONWritingWithoutEscapingSlashes
                                                  error:NULL];
    return j ? [[NSString alloc] initWithData:j encoding:NSUTF8StringEncoding] : nil;
}

// O artista como o MusicBrainz o credita: «Moin feat. Sophia Al-Maria & Ben
// Vince». Os convidados vão aqui e não no título, ao contrário da Apple.
static NSString *ZPCreditoDoMusicBrainz(NSArray<NSDictionary *> *credito) {
    NSMutableString *s = [NSMutableString string];
    for (NSDictionary *c in credito) {
        [s appendString:ZPOuNada(c[@"name"]) ?: @""];
        [s appendString:ZPOuNada(c[@"joinphrase"]) ?: @""];
    }
    return s.length ? s : nil;
}

#pragma mark - O corte pela TOC

// As marcas do Música erram dezenas de ms, mas são muitas: a primeira de cada
// faixa e, desde 2026-11, as posições que a gravação pergunta de cinco em cinco
// segundos («posicoes» na TOC). Cada uma diz onde a faixa começou no ficheiro
// (trama − posição × frequência), e as durações do catálogo dizem onde começa
// cada faixa em relação à primeira: a mediana das diferenças põe a cadeia
// inteira no sítio, a uns 20 ms, mesmo que a primeira faixa seja muda. O
// primeiro som deixou de ser a âncora (o «Next Exit» dos Interpol começa com
// 206 ms de zeros, o «Untitled» com 481, e uma faixa só de silêncio dá o
// primeiro som da seguinte); é só um dos silêncios que podem acertar a cadeia
// à amostra: o fim de um silêncio digital a encostar a uma das fronteiras,
// perto de onde as posições a põem.
//
// Uma posição que não anda enquanto as tramas andam é uma pausa ou um
// encravamento do Música (os Dead Kennedys de 2026-10-31): o início que dá
// salta, e a faixa tem um buraco — não sai, e diz-se onde. As faixas seguintes
// começam outra cadeia.
//
// Desde 2026-11-01 as posições trazem a trama pelo relógio do anfitrião, à
// hora a que se fez a pergunta («tramaDepois» na TOC diz que é dessas). Antes
// traziam a trama já escrita quando chegava a resposta, aos saltos de um
// bloco (100 ms) e com a demora da pergunta dentro: os limites largos ficam
// para as TOC antigas.
typedef struct {
    double desvioDaCadeia;     // s: acima disto, outra cadeia (e um salto destes é uma interrupção)
    double silencioAntes;      // s: o silêncio pode estar até isto antes das posições…
    double silencioDepois;     // s: …e até isto depois
    double atrasoDasPosicoes;  // s: o que as posições chegam tarde (< 0: adiantadas), em mediana, sem silêncio que acerte
} ZPLimitesDasPosicoes;
static const ZPLimitesDasPosicoes kZPPeloRelogio = { 0.10, 0.10, 0.10, -0.025 }; // El Pintor, 2026-11-01: −24 a −28 ms, ±5 ms por faixa
static const ZPLimitesDasPosicoes kZPPelaEscrita = { 0.30, 0.15, 0.08, 0.025 }; // Turn On the Bright Lights, 2026-11: 24 ms
static const double kZPSilencioMinimo = 0.01;      // s: os mais curtos são da própria música
static const double kZPDemoraMaxima = 0.25;        // s: perguntas ao Música mais lentas não contam

// Milésimas de trama para tramas, com o meio para longe do zero. As fronteiras
// somam-se em inteiros: com -ffast-math o compilador soma os double pela ordem
// que quer, e uma fronteira a meia trama (ms × 44,1 acaba em ,5 quando o ms
// acaba em 5) caía de um lado ou do outro conforme a compilação.
static long long ZPDeMilesimas(long long v) {
    return v >= 0 ? (v + 500) / 1000 : -((-v + 500) / 1000);
}

static void ZPCortarPelaTOC(const ZPGravacao *g, NSArray<NSMutableDictionary *> *faixas, NSDictionary *toc) {
    const double taxa = g->taxa;
    const long long taxaInteira = llround(taxa);
    NSArray<NSDictionary *> *posicoes = toc[@"posicoes"] ?: @[];
    const BOOL peloRelogio = posicoes.count && posicoes.firstObject[@"tramaDepois"] != nil;
    const ZPLimitesDasPosicoes L = peloRelogio ? kZPPeloRelogio : kZPPelaEscrita;
    // Os inícios que cada faixa dá, por ordem. No primeiro segundo da faixa a
    // posição é do arranque, com o Música ainda sem som (no «Untitled» dava
    // 0,72 s antes do certo; no «All the Rage Back Home», 0,28 s, e com os
    // limites pelo relógio passava por interrupção): as marcas não contam,
    // ficam só as perguntas de cinco em cinco segundos.
    NSMutableArray<NSMutableArray<NSNumber *> *> *inicios = [NSMutableArray array];
    NSMutableArray<NSMutableArray<NSNumber *> *> *tramasDosPontos = [NSMutableArray array];
    NSMutableArray<NSMutableArray<NSNumber *> *> *semAcerto = [NSMutableArray array];   // os mesmos inícios, sem o acerto pela demora
    for (NSUInteger i = 0; i < faixas.count; ++i) {
        [inicios addObject:[NSMutableArray array]];
        [tramasDosPontos addObject:[NSMutableArray array]];
        [semAcerto addObject:[NSMutableArray array]];
    }
    NSMutableArray<NSDictionary *> *pontos = [NSMutableArray array];
    for (NSMutableDictionary *f in faixas) [pontos addObject:f[@"marca"]];
    [pontos addObjectsFromArray:posicoes];
    [pontos sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"trama"] compare:b[@"trama"]];
    }];
    // Pelo relógio, a trama é da hora da pergunta, mas o Música lê a posição
    // perto do fim da ida e volta: uma resposta mais lenta do que o costume traz
    // a posição adiantada nessa diferença. No Geogaddi de 2026-11-20 três
    // perguntas levaram 0,24 s contra 0,12 s, a cinco segundos do princípio do
    // «Dandelion», do «I Saw Drones» e do «You Could Feel the Sky»; o início
    // dessas saltava 0,12–0,13 s (o excesso da demora, a 5 ms) e as três passavam
    // por interrompidas sem buraco nenhum no som. Acerta-se cada pergunta pelo
    // que demorou a mais ou a menos do que a mediana das vizinhas (três para cada
    // lado), não a da gravação toda: a partir dos 59:48 do mesmo Geogaddi o
    // Música passou a responder em 0,208 s certos, e aí as posições não vinham
    // adiantadas (pela mediana geral, o «You Could Feel the Sky» saltava 88 ms).
    // Com as vizinhas, o pior salto foi de 15 ms e nenhum início mexeu mais de 2 ms.
    NSMutableArray<NSDictionary *> *perguntas = [NSMutableArray array];
    if (peloRelogio) for (NSDictionary *p in posicoes) if (p[@"demora"]) [perguntas addObject:p];
    [perguntas sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"trama"] compare:b[@"trama"]];
    }];
    NSMapTable<NSDictionary *, NSNumber *> *acerto = [NSMapTable mapTableWithKeyOptions:NSPointerFunctionsObjectPointerPersonality
                                                                              valueOptions:NSPointerFunctionsStrongMemory];
    for (NSUInteger j = 0; j < perguntas.count; ++j) {
        NSUInteger de = j >= 3 ? j - 3 : 0, ate = MIN(j + 4, perguntas.count);
        NSArray<NSNumber *> *vizinhas = [[perguntas subarrayWithRange:NSMakeRange(de, ate - de)] valueForKey:@"demora"];
        [acerto setObject:@([perguntas[j][@"demora"] doubleValue] - ZPMediana(vizinhas)) forKey:perguntas[j]];
    }
    for (NSDictionary *p in pontos) {
        double posicao = [p[@"posicao"] doubleValue];
        if (![p[@"estado"] isEqualToString:@"playing"] || posicao < 1.0 || ![p[@"pid"] length]) continue;
        if (p[@"demora"] && [p[@"demora"] doubleValue] > kZPDemoraMaxima) continue;
        const long long daPergunta = [p[@"trama"] longLongValue];
        long long trama = daPergunta + llround([[acerto objectForKey:p] doubleValue] * taxa);
        // A faixa: a última com este pid que já tinha começado.
        for (NSInteger i = (NSInteger)faixas.count - 1; i >= 0; --i) {
            NSDictionary *m = faixas[i][@"marca"];
            if ([m[@"pid"] isEqualToString:p[@"pid"]] && [m[@"trama"] longLongValue] <= trama + llround(taxa)) {
                [inicios[i] addObject:@(trama - posicao * taxa)];
                [tramasDosPontos[i] addObject:@(trama)];
                [semAcerto[i] addObject:@(daPergunta - posicao * taxa)];
                break;
            }
        }
    }

    // As interrompidas: o início salta entre dois pontos seguidos, e o salto
    // fica. Um ponto só, fora, a que o seguinte já não dá razão, é da pergunta
    // e não do som: no Mezcal Head de 2026-12-17 uma resposta levou 0,246 s
    // contra 0,126 s das vizinhas, mas o atraso veio depois de o Música ler a
    // posição; o acerto pela demora adiantou-a 0,12 s, e «Girl On a Motorbike»
    // passava por interrompida com a posição a 1–6 ms da cadeia de ponta a
    // ponta e nenhum buraco no som. Esse ponto deita-se fora.
    // Isso não valia ao primeiro ponto da faixa, nem ao último: na «Fria
    // Claridade» (Maldição, 2026-12-31) a resposta lenta, 0,238 s contra
    // 0,116 s, foi a primeira, e era o ponto bom a seguir que parecia o salto.
    // Um buraco de verdade vê-se com o acerto pela demora e sem ele; se sem ele
    // os dois pontos concordam, o salto é do acerto, e deita-se fora o ponto
    // que mais se acertou.
    NSMutableArray *inicioDaFaixa = [NSMutableArray array];   // NSNumber, ou NSNull sem pontos
    for (NSUInteger i = 0; i < faixas.count; ++i) {
        NSArray<NSNumber *> *s = inicios[i];
        NSMutableArray<NSNumber *> *bons = [NSMutableArray array];
        NSMutableArray<NSNumber *> *tramasBoas = [NSMutableArray array];
        NSUInteger ultimo = 0;   // o índice do último ponto bom
        for (NSUInteger k = 0; k < s.count; ++k) {
            if (bons.count) {
                const double antes = bons.lastObject.doubleValue;
                const double salto = s[k].doubleValue - antes;
                if (fabs(salto) > L.desvioDaCadeia * taxa) {
                    if (k + 1 < s.count && fabs(s[k+1].doubleValue - antes) <= L.desvioDaCadeia * taxa) continue;
                    NSArray<NSNumber *> *cru = semAcerto[i];
                    if (fabs(cru[k].doubleValue - cru[ultimo].doubleValue) <= L.desvioDaCadeia * taxa) {
                        if (fabs(s[k].doubleValue - cru[k].doubleValue) >= fabs(antes - cru[ultimo].doubleValue)) continue;
                        [bons removeLastObject];
                        [tramasBoas removeLastObject];
                        [bons addObject:s[k]];
                        [tramasBoas addObject:tramasDosPontos[i][k]];
                        ultimo = k;
                        continue;
                    }
                    faixas[i][@"interrompida"] = [NSString stringWithFormat:
                        @"interrompida: o Música %@ %.2f s entre os %@ e os %@ do ficheiro (pausa ou encravamento), e a faixa tem um buraco",
                        salto > 0 ? @"parou" : @"saltou", fabs(salto) / taxa,
                        ZPTempo(tramasBoas.lastObject.longLongValue, taxa), ZPTempo([tramasDosPontos[i][k] longLongValue], taxa)];
                    break;
                }
            }
            [bons addObject:s[k]];
            [tramasBoas addObject:tramasDosPontos[i][k]];
            ultimo = k;
        }
        // As cadeias só vêem os pontos que contam: os de antes da interrupção,
        // sem os que se deitaram fora.
        inicios[i] = bons;
        tramasDosPontos[i] = tramasBoas;
        [inicioDaFaixa addObject:bons.count ? @(ZPMediana(bons)) : [NSNull null]];
    }

    // As cadeias: faixas seguidas cujos inícios batem com a soma das durações.
    NSArray<NSArray<NSNumber *> *> *silencios = toc[@"silencios"] ?: @[];
    NSUInteger i = 0;
    while (i < faixas.count) {
        NSUInteger inicio = i;
        NSMutableArray<NSNumber *> *somas = [NSMutableArray arrayWithObject:@0.0];   // C_k, em tramas
        NSMutableArray<NSNumber *> *milesimas = [NSMutableArray arrayWithObject:@0LL];   // C_k, exacto, em milésimas de trama
        NSMutableArray<NSNumber *> *desvios = [NSMutableArray array];               // início − C_k, por ponto
        for (NSNumber *s in inicios[i]) [desvios addObject:@(s.doubleValue)];
        while (YES) {
            long long cm = milesimas.lastObject.longLongValue + llround([faixas[i][@"duracao"] doubleValue] * 1000.0) * taxaInteira;
            double c = cm / 1000.0;
            [milesimas addObject:@(cm)];
            [somas addObject:@(c)];
            if (faixas[i][@"interrompida"] || i + 1 >= faixas.count) break;
            NSNumber *s = ZPOuNada(inicioDaFaixa[i + 1]);
            if (s && desvios.count && fabs(s.doubleValue - c - ZPMediana(desvios)) > L.desvioDaCadeia * taxa) break;
            ++i;
            for (NSNumber *x in inicios[i]) [desvios addObject:@(x.doubleValue - c)];
        }
        NSUInteger fimDaCadeia = i;   // inclusive
        ++i;

        // O sítio da cadeia: pelas posições; sem nenhuma, pelo primeiro som.
        double o = ZPMediana(desvios);
        NSString *pelas = [NSString stringWithFormat:@"%lu posições do Música", (unsigned long)desvios.count];
        if (!desvios.count) {
            NSDictionary *m = faixas[inicio][@"marca"];
            long long est = [(m[@"inicioEstimado"] ?: m[@"trama"]) longLongValue];
            long long som = ZPPrimeiroSom(g, MAX(0LL, est - llround(0.5 * taxa)), g->n);
            o = som >= 0 ? (double)som : (double)MAX(0LL, est);
            pelas = @"o primeiro som (sem posições do Música)";
        }
        // À amostra, pelo silêncio que encoste a uma fronteira.
        BOOL achou = NO;
        double melhor = 0.0, melhorDesvio = DBL_MAX;
        long long fimDoMelhor = 0;
        NSUInteger fronteira = 0;
        for (NSArray<NSNumber *> *sil in silencios) {
            double e = sil[1].doubleValue;
            if (e >= g->n || e - sil[0].doubleValue < kZPSilencioMinimo * taxa) continue;
            for (NSUInteger k = 0; k < somas.count; ++k) {
                double d = o - (e - somas[k].doubleValue);   // > 0: as posições põem-na depois
                if (d <= L.silencioAntes * taxa && d >= -L.silencioDepois * taxa && fabs(d) < melhorDesvio) {
                    achou = YES;
                    melhorDesvio = fabs(d);
                    melhor = e - somas[k].doubleValue;
                    fimDoMelhor = sil[1].longLongValue;
                    fronteira = k;
                }
            }
        }
        NSString *ancora;
        long long om;   // o sítio da cadeia, em milésimas de trama
        if (achou) {
            ancora = [NSString stringWithFormat:@"no fim do silêncio aos %@, %@ (%@ a %+.0f ms)",
                      ZPTempo(fimDoMelhor, taxa),
                      fronteira == 0 ? @"o primeiro som" : fronteira + 1 == somas.count ? @"o fim do álbum a encostar ao som seguinte"
                                     : [NSString stringWithFormat:@"no início da %lu.ª faixa", (unsigned long)(inicio + fronteira + 1)],
                      pelas, (o - melhor) * 1000.0 / taxa];
            om = fimDoMelhor * 1000 - milesimas[fronteira].longLongValue;
        } else if (desvios.count) {
            om = llround((o - L.atrasoDasPosicoes * taxa) * 1000.0);
            ancora = peloRelogio
                ? [NSString stringWithFormat:@"pelas %@, mais %.0f ms de adiantamento típico (pelo relógio; nenhum silêncio bate)",
                   pelas, -L.atrasoDasPosicoes * 1000.0]
                : [NSString stringWithFormat:@"pelas %@, menos %.0f ms de atraso típico (±20 ms: nenhum silêncio bate)",
                   pelas, L.atrasoDasPosicoes * 1000.0];
        } else {
            om = llround(o) * 1000;
            ancora = [NSString stringWithFormat:@"pel%@", pelas];   // «pelo primeiro som»
        }

        for (NSUInteger k = inicio; k <= fimDaCadeia; ++k) {
            NSMutableDictionary *f = faixas[k];
            long long xm = om + milesimas[k - inicio].longLongValue;
            double x = xm / 1000.0;
            long long a = ZPDeMilesimas(xm), b = ZPDeMilesimas(om + milesimas[k - inicio + 1].longLongValue);
            [f removeObjectForKey:@"falta"];
            NSNumber *s = ZPOuNada(inicioDaFaixa[k]);
            NSString *daTOC = !s ? @"sem posições do Música"
                            : [NSString stringWithFormat:@"posições a %+.0f ms", (s.doubleValue - x) * 1000.0 / taxa];
            f[@"como"] = k == inicio ? [NSString stringWithFormat:@"cadeia ancorada %@; %@", ancora, daTOC]
                                     : [NSString stringWithFormat:@"soma das durações (%@)", daTOC];
            if (a < 0) { f[@"falta"] = @"o início: a gravação começou com a faixa já a tocar"; a = 0; }
            if (b > g->n) { f[@"falta"] = @"o fim: a gravação parou antes"; b = g->n; }
            if (f[@"interrompida"]) f[@"falta"] = f[@"interrompida"];
            f[@"inicio"] = @(a);
            f[@"exacto"] = @(x);
            f[@"fim"] = @(b);
        }
    }
}

NSString *ZPProcessarGravacaoAgora(NSURL *wav, NSURL *raiz, NSArray<NSURL *> **pastasEscritas) {
    if (pastasEscritas) *pastasEscritas = @[];
    NSMutableArray<NSString *> *rel = [NSMutableArray array];
    NSURL *urlDaTOC = [[wav URLByDeletingPathExtension] URLByAppendingPathExtension:@"toc.json"];
    NSDictionary *toc = [NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfURL:urlDaTOC] ?: [NSData data]
                                                        options:0 error:NULL];
    NSArray<NSDictionary *> *marcas = toc[@"faixas"];
    if (!marcas.count) return @"Sem faixas na TOC: nada a processar.";

    NSError *erro = nil;
    NSData *dados = [NSData dataWithContentsOfURL:wav options:NSDataReadingMappedAlways error:&erro];
    const uint8_t *h = dados.bytes;
    if (dados.length < kZPTamanhoDoCabecalhoWav || memcmp(h, "RIFF", 4) || memcmp(h + 8, "WAVE", 4)
        || h[20] != 3 || h[22] != 2) {
        return [NSString stringWithFormat:@"%@ não é um WAV float de dois canais%@.", wav.lastPathComponent,
                erro ? [@": " stringByAppendingString:erro.localizedDescription] : @""];
    }
    ZPGravacao g = { (const float *)(h + kZPTamanhoDoCabecalhoWav),
                     (long long)((dados.length - kZPTamanhoDoCabecalhoWav) / 8),
                     (double)(h[24] | h[25] << 8 | h[26] << 16 | (uint32_t)h[27] << 24) };
    [rel addObject:[NSString stringWithFormat:@"Gravação: %@, %.1f kHz, %@.", wav.lastPathComponent, g.taxa / 1000.0, ZPTempo(g.n, g.taxa)]];

    // 1. Rampas.
    NSMutableArray<NSString *> *notasDasRampas = [NSMutableArray array];
    ZPCorreccao *cs = NULL;
    int nc = ZPProcurarRampas(&g, toc[@"silencios"] ?: @[], &cs, notasDasRampas);

    // 2. As faixas: uma por marca, sem repetir a mesma seguida.
    NSMutableArray<NSMutableDictionary *> *faixas = [NSMutableArray array];
    for (NSDictionary *m in marcas) {
        if (![m[@"titulo"] length]) continue;
        if (faixas.count && [faixas.lastObject[@"marca"][@"pid"] isEqual:m[@"pid"]] && [m[@"pid"] length]) continue;
        [faixas addObject:[@{ @"marca": m } mutableCopy]];
    }

    // 3. Catálogo e MusicBrainz, por álbum (marcas seguidas do mesmo álbum).
    NSMutableArray<NSMutableDictionary *> *albuns = [NSMutableArray array];
    for (NSMutableDictionary *f in faixas) {
        NSString *album = f[@"marca"][@"album"] ?: @"";
        NSMutableDictionary *a = albuns.lastObject;
        if (!a || ![a[@"nome"] isEqualToString:album]) {
            a = [@{ @"nome": album, @"artista": f[@"marca"][@"artista"] ?: @"", @"faixas": [NSMutableArray array] } mutableCopy];
            [albuns addObject:a];
        }
        [a[@"faixas"] addObject:f];
    }
    for (NSMutableDictionary *a in albuns) {
        // As marcas gravadas desempatam álbuns com o mesmo nome (ver
        // +[ZPCatalogoDaApple albumDe:…]).
        NSMutableArray<NSDictionary *> *dasMarcas = [NSMutableArray array];
        for (NSDictionary *f in a[@"faixas"]) {
            [dasMarcas addObject:@{ @"titulo": f[@"marca"][@"titulo"] ?: @"", @"duracao": f[@"marca"][@"duracao"] ?: @0 }];
        }
        NSDictionary *cat = ZPAlbumNoCatalogo(a[@"artista"], a[@"nome"], dasMarcas);
        NSArray<NSDictionary *> *doCatalogo = cat[@"faixas"];
        if (cat) {
            a[@"catalogo"] = cat[@"album"];
            a[@"faixasDoCatalogo"] = doCatalogo;
        }
        // Cada marca à sua faixa do catálogo: pelo nome; senão pela duração,
        // a menos de 1,5 s da que o Música disse.
        NSMutableSet *usadas = [NSMutableSet set];
        for (NSMutableDictionary *f in a[@"faixas"]) {
            NSString *chave = ZPChave(f[@"marca"][@"titulo"]);
            double d = [f[@"marca"][@"duracao"] doubleValue];
            NSDictionary *melhor = nil;
            for (NSDictionary *t in doCatalogo) {
                if (![usadas containsObject:t[@"trackId"]] && [ZPChave(t[@"trackName"]) isEqualToString:chave]) { melhor = t; break; }
            }
            if (!melhor) {
                double menor = 1.5;
                for (NSDictionary *t in doCatalogo) {
                    double dt = fabs([t[@"trackTimeMillis"] doubleValue] / 1000.0 - d);
                    if (![usadas containsObject:t[@"trackId"]] && dt < menor) { menor = dt; melhor = t; }
                }
            }
            if (melhor) {
                [usadas addObject:melhor[@"trackId"]];
                f[@"catalogo"] = melhor;
            }
        }
        if (!doCatalogo.count) continue;
        NSArray<NSDictionary *> *ordenadas = [doCatalogo sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *x, NSDictionary *y) {
            NSComparisonResult r = [x[@"discNumber"] compare:y[@"discNumber"]];
            return r != NSOrderedSame ? r : [x[@"trackNumber"] compare:y[@"trackNumber"]];
        }];
        NSArray *ms = [ordenadas valueForKey:@"trackTimeMillis"];
        BOOL respondeu = YES;
        NSDictionary *mb = ZPEdicaoNoMusicBrainz(a[@"catalogo"][@"artistName"] ?: a[@"artista"],
                                                 ZPSemSufixoDaApple(a[@"catalogo"][@"collectionName"] ?: a[@"nome"]), ms, &respondeu);
        if (!respondeu) a[@"mbSemResposta"] = @YES;
        if (!mb) continue;
        a[@"mb"] = mb;
        NSMutableArray *dasEdicao = [NSMutableArray array];
        for (NSDictionary *m in mb[@"media"]) [dasEdicao addObjectsFromArray:m[@"tracks"] ?: @[]];
        for (NSMutableDictionary *f in a[@"faixas"]) {
            NSUInteger k = f[@"catalogo"] ? [ordenadas indexOfObject:f[@"catalogo"]] : NSNotFound;
            if (k != NSNotFound && k < dasEdicao.count) f[@"mb"] = dasEdicao[k];
        }
    }

    // 4. Onde começa e acaba cada faixa. Com todas as durações de confiança e
    // sem som perdido, manda o passo 4b, pela TOC; o que se segue fica para os
    // outros casos. A primeira no primeiro som depois da
    // marca; cada uma das seguintes onde a soma das durações a põe, se a marca
    // concordar (num álbum sem pausas, são as fronteiras verdadeiras, ao
    // milissegundo); senão no primeiro som depois da marca. O som perdido pelo
    // caminho desconta-se: as amostras de um lado e do outro estão encostadas.
    for (NSMutableDictionary *f in faixas) {
        NSNumber *ms = ZPOuNada(f[@"catalogo"][@"trackTimeMillis"]) ?: ZPOuNada(f[@"mb"][@"length"]);
        if (ms) {
            f[@"duracao"] = @(ms.doubleValue / 1000.0);
            f[@"origemDaDuracao"] = f[@"catalogo"] ? @"catálogo da Apple" : @"MusicBrainz";
            f[@"duracaoExacta"] = @YES;
        } else {
            f[@"duracao"] = f[@"marca"][@"duracao"] ?: @0;
            f[@"origemDaDuracao"] = @"o Música (pode desviar dezenas de ms)";
        }
    }
    NSArray<NSDictionary *> *perdas = toc[@"perdas"] ?: @[];
    long long (^perdidasEntre)(long long, long long) = ^long long (long long a, long long b) {
        long long soma = 0;
        for (NSDictionary *p in perdas) {
            long long t = [p[@"trama"] longLongValue], q = [p[@"perdidas"] longLongValue];
            if (q > 0 && t >= a && t < b) soma += q;
        }
        return soma;
    };
    const long long meioSegundo = llround(0.5 * g.taxa), tolerancia = llround(kZPToleranciaDaMarca * g.taxa);
    // Um corte perto de `t`: no fim do silêncio digital que acabe a menos de
    // `raio` (o som da faixa seguinte começa aí, exacto); senão em `t`. Nunca
    // antes de `minimo`. O «primeiro som depois de t − 0,5 s» não serve: num
    // álbum sem pausas, é logo t − 0,5 s (visto em 2026-10-30, num teste sem
    // catálogo com o EP dos Moin).
    NSArray<NSArray<NSNumber *> *> *silencios = toc[@"silencios"] ?: @[];
    long long (^ancorar)(long long, long long, long long) = ^long long (long long t, long long raio, long long minimo) {
        long long melhor = -1;
        for (NSArray<NSNumber *> *sil in silencios) {
            long long fimDoSilencio = sil[1].longLongValue;
            if (fimDoSilencio < minimo || fimDoSilencio >= g.n || llabs(fimDoSilencio - t) > raio) continue;
            if (melhor < 0 || llabs(fimDoSilencio - t) < llabs(melhor - t)) melhor = fimDoSilencio;
        }
        return melhor >= 0 ? melhor : MAX(t, minimo);
    };
    for (NSUInteger i = 0; i < faixas.count; ++i) {
        NSMutableDictionary *f = faixas[i];
        NSDictionary *m = f[@"marca"];
        long long est = [(m[@"inicioEstimado"] ?: m[@"trama"]) longLongValue];
        long long inicio;
        double exacto = -1.0;   // a posição sem arredondar, quando vem da soma das durações
        if (i == 0) {
            if (est < -meioSegundo) {
                f[@"falta"] = @"o início: a gravação começou com a faixa já a tocar";
                inicio = 0;
            } else {
                inicio = ZPPrimeiroSom(&g, est - meioSegundo, g.n);
            }
            f[@"como"] = @"primeiro som";
        } else {
            NSMutableDictionary *ant = faixas[i-1];
            // A soma faz-se sem arredondar, e só a fronteira se arredonda: uma
            // duração que dê meia trama (o Dancing and Fire dos Low, 257,305 s
            // a 44,1 kHz) não empurra as faixas seguintes.
            long long a0 = [ant[@"inicio"] longLongValue];
            double x = [ant[@"exacto"] doubleValue] + [ant[@"duracao"] doubleValue] * g.taxa;
            long long p = llround(x);
            long long perdidas = perdidasEntre(a0, p);
            p -= perdidas;
            x -= perdidas;
            if (![ant[@"duracaoExacta"] boolValue]) {
                // Sem duração de confiança (fora do catálogo, o Música
                // arredonda ao segundo: 218,0 s por 218,719), a marca manda.
                inicio = ancorar(est, meioSegundo, a0 + 1);
                ant[@"fim"] = @(inicio);
                f[@"como"] = inicio == est ? @"marca do Música (±0,1 s)" : @"silêncio junto à marca do Música";
            } else if (llabs(p - est) <= tolerancia) {
                inicio = p;
                exacto = x;
                ant[@"fim"] = @(p);
                f[@"como"] = [NSString stringWithFormat:@"soma das durações (marca a %+.0f ms)", (est - p) * 1000.0 / g.taxa];
            } else {
                inicio = ancorar(est, meioSegundo, a0 + 1);
                f[@"como"] = [NSString stringWithFormat:@"%@ (a soma das durações dava %+.3f s)",
                              inicio == est ? @"marca do Música" : @"silêncio junto à marca", (p - est) / g.taxa];
                if (inicio >= 0 && p > inicio) {
                    ant[@"fim"] = @(inicio);
                    if (!ant[@"falta"]) ant[@"falta"] = @"o fim: a faixa seguinte começou antes";
                } else {
                    ant[@"fim"] = @(p);   // pausa: o silêncio que se segue não é da faixa
                }
            }
        }
        if (inicio < 0) {
            f[@"falta"] = @"o som: não há som depois da marca";
            inicio = g.n;
        }
        f[@"inicio"] = @(inicio);
        f[@"exacto"] = @(exacto >= 0.0 ? exacto : (double)inicio);
        if (i + 1 == faixas.count) {
            long long dur = llround([f[@"duracao"] doubleValue] * g.taxa);
            long long fim = inicio + dur - perdidasEntre(inicio, inicio + dur);
            if (![f[@"duracaoExacta"] boolValue]) {
                // Duração ao segundo: o fim no silêncio que houver por perto
                // (o do fim do álbum, antes da folga que traz o seguinte), e
                // só falta o fim se a gravação parar bem antes.
                long long perto = ancorar(fim, llround(1.5 * g.taxa), inicio + 1);
                if (perto != fim) fim = perto;
                else if (fim > g.n && fim - g.n <= llround(1.5 * g.taxa)) fim = g.n;
            }
            if (fim > g.n) {
                if (!f[@"falta"]) f[@"falta"] = @"o fim: a gravação parou antes";
                fim = g.n;
            }
            f[@"fim"] = @(fim);
        }
    }

    // 4b. Pela TOC (ver ZPCortarPelaTOC), quando todas as durações são de
    // confiança e não se perdeu som: as fronteiras de cima ficam só para os
    // outros casos.
    BOOL pelaTOC = faixas.count > 0 && perdas.count == 0;
    for (NSDictionary *f in faixas) pelaTOC = pelaTOC && [f[@"duracaoExacta"] boolValue];
    if (pelaTOC) ZPCortarPelaTOC(&g, faixas, toc);

    // 5. A grelha de cada faixa, já com as rampas desfeitas; a sonoridade.
    // Uma faixa em que nenhuma amostra chegue a meio LSB de 16 bits é silêncio
    // digital com ruído por cima: o Música, quando arranca uma faixa muda do
    // zero (a «Magic Window» do Geogaddi, 2026-11-20, com a rampa de entrada e
    // ruído abaixo de 1 LSB até ao fim), põe-lhe tramas fora de todas as
    // grelhas, e o álbum inteiro saía em 24 bits e «não bit-exacto». No CD é
    // zeros. Não conta para o veredicto e arredonda-se: sai em 16 bits, como
    // qualquer faixa na grelha (ver 6). Uma faixa com som de verdade passa
    // sempre de meio LSB.
    const long long pedaco = 65536;
    float *buf = malloc(sizeof(float) * 2 * pedaco);
    void (^medir)(NSMutableDictionary *) = ^(NSMutableDictionary *f) {
        long long a = [f[@"inicio"] longLongValue], b = [f[@"fim"] longLongValue];
        // As rampas que ficaram como estão não contam para o veredicto, como
        // no vigia da gravação: contam-se à parte, para o relatório.
        long long fora16 = 0, fora24 = 0, naRampa = 0, primeira = -1, ultima = -1;
        float maximo = 0.0f;
        int k = 0;
        for (long long p = a; p < b; p += pedaco) {
            long long n = MIN(pedaco, b - p);
            ZPLer(&g, cs, nc, p, n, buf);
            for (long long i = 0; i < 2 * n; ++i) maximo = MAX(maximo, fabsf(buf[i]));
            for (long long i = 0; i < n; ++i) {
                BOOL f16 = ZPForaDaGrelha(buf[2*i], 32768.0f) || ZPForaDaGrelha(buf[2*i+1], 32768.0f);
                BOOL f24 = ZPForaDaGrelha(buf[2*i], 8388608.0f) || ZPForaDaGrelha(buf[2*i+1], 8388608.0f);
                if (!f16 && !f24) continue;
                long long t = p + i;
                BOOL emRampa = NO;
                for (k = 0; k < nc && !emRampa; ++k) {
                    emRampa = !cs[k].valores && t >= cs[k].inicio && t < cs[k].inicio + cs[k].n;
                }
                if (emRampa) { if (f24) ++naRampa; continue; }
                if (f16) ++fora16;
                if (f24) {
                    ++fora24;
                    if (primeira < 0) primeira = t;
                    ultima = t;
                }
            }
        }
        BOOL silencio = maximo * 32768.0f < 0.5f;
        f[@"silencio"] = @(silencio);
        if (silencio) {
            f[@"ruido"] = @(fora24 + naRampa);
            fora16 = fora24 = naRampa = 0;
        }
        double pico = 0.0;
        NSData *blocos = ZPBlocosDeEnergia(&g, cs, nc, a, b, &pico);
        [f addEntriesFromDictionary:@{ @"fora16": @(fora16), @"fora24": @(fora24), @"naRampa": @(naRampa),
                                       @"foraDesde": @(primeira), @"foraAte": @(ultima), @"pico": @(pico), @"blocos": blocos }];
    };
    for (NSMutableDictionary *f in faixas) if (!f[@"falta"]) medir(f);

    // 5b. AccurateRip, por álbum, quando alguma faixa com som cai na grelha de
    // 16 bits (ver ZPAlinharPeloAccurateRip). Não se exige o álbum inteiro: no
    // Go Plastic de 2026-11-21, 9,5 s de um som alheio somado na faixa 5 (que
    // nem saiu desta gravação) deixaram as 1–4 sem alinhamento, 24 ms fora do
    // CD, e em 24 bits. Uma faixa fora da grelha não coincide e fica onde o TOC
    // a põe. As faixas que mudaram de sítio medem-se outra vez.
    for (NSMutableDictionary *a in albuns) {
        NSMutableArray<NSMutableDictionary *> *inteiras = [NSMutableArray array];
        BOOL dezasseis = NO;
        for (NSMutableDictionary *f in a[@"faixas"]) {
            if (f[@"falta"]) continue;
            [inteiras addObject:f];
            if (![f[@"silencio"] boolValue] && [f[@"fora16"] longLongValue] == 0) dezasseis = YES;
        }
        NSString *grupo = ZPOuNada(ZPOuNada(a[@"mb"][@"release-group"])[@"id"]);
        if (!inteiras.count || !dezasseis) continue;
        NSMutableArray<NSNumber *> *numeros = [NSMutableArray array], *discos = [NSMutableArray array], *totais = [NSMutableArray array];
        BOOL conhecidas = YES;
        for (NSMutableDictionary *f in inteiras) {
            NSDictionary *t = f[@"catalogo"], *mt = f[@"mb"];
            long numero = [(ZPOuNada(t[@"trackNumber"]) ?: ZPOuNada(mt[@"position"]) ?: @0) longValue];
            long disco = [(ZPOuNada(t[@"discNumber"]) ?: @1) longValue], total = 0;
            NSArray *suportes = a[@"mb"][@"media"];
            if (disco >= 1 && (NSUInteger)disco <= suportes.count) total = [suportes[disco - 1][@"track-count"] longValue];
            if (total <= 0) for (NSDictionary *c in a[@"faixasDoCatalogo"]) if ([ZPOuNada(c[@"discNumber"]) longValue] == disco) ++total;
            if (numero <= 0 || total <= 0) conhecidas = NO;
            [numeros addObject:@(numero)];
            [discos addObject:@(disco)];
            [totais addObject:@(total)];
        }
        if (!conhecidas) continue;
        NSMutableArray<NSArray<NSNumber *> *> *antes = [NSMutableArray array];
        for (NSMutableDictionary *f in inteiras) [antes addObject:@[ f[@"inicio"], f[@"fim"] ]];
        // As durações de cada disco, se o catálogo tiver as faixas todas, seguidas.
        NSMutableDictionary<NSNumber *, NSArray<NSNumber *> *> *duracoes = [NSMutableDictionary dictionary];
        for (NSNumber *d in [NSSet setWithArray:discos]) {
            NSMutableDictionary<NSNumber *, NSNumber *> *porNumero = [NSMutableDictionary dictionary];
            for (NSDictionary *c in a[@"faixasDoCatalogo"]) {
                if ([ZPOuNada(c[@"discNumber"]) longValue] != d.longValue || !ZPOuNada(c[@"trackTimeMillis"])) continue;
                porNumero[@([ZPOuNada(c[@"trackNumber"]) longValue])] = @([c[@"trackTimeMillis"] doubleValue] * 75.0 / 1000.0);
            }
            NSMutableArray<NSNumber *> *sectores = [NSMutableArray array];
            for (long k = 1; porNumero[@(k)]; ++k) [sectores addObject:porNumero[@(k)]];
            if (sectores.count == porNumero.count) duracoes[d] = sectores;
        }
        a[@"accuraterip"] = ZPAlinharPeloAccurateRip(&g, cs, nc, inteiras, grupo, a[@"catalogo"][@"artistName"] ?: a[@"artista"],
                                                       ZPSemSufixoDaApple(a[@"catalogo"][@"collectionName"] ?: a[@"nome"]), numeros, discos, totais, duracoes);
        for (NSUInteger i = 0; i < inteiras.count; ++i) {
            if (![antes[i][0] isEqual:inteiras[i][@"inicio"]] || ![antes[i][1] isEqual:inteiras[i][@"fim"]]) medir(inteiras[i]);
        }
    }
    free(buf);

    // 5c. Som atrasado no BlackHole (ver ZPTampaoAtrasado.h). Procura-se no WAV
    // e não na TOC, para servir também às gravações de antes de haver o vigia.
    NSMutableArray<NSArray<NSNumber *> *> *repetidas = [NSMutableArray array];   // @[trama, tramas]
    ZPTampaoAtrasado *tampao = calloc(1, sizeof(ZPTampaoAtrasado));
    for (long long i = 0; tampao && i < g.n; ++i) {
        const uint64_t n = ZPVerRepetida(tampao, g.x + 2*i);
        if (n) [repetidas addObject:@[ @(i - (long long)n), @(n) ]];
    }
    free(tampao);

    // 6. Por álbum: profundidade, ReplayGain, capa, etiquetas, FLAC.
    NSMutableArray<NSURL *> *pastas = [NSMutableArray array];
    NSMutableArray<NSString *> *resumos = [NSMutableArray array];
    NSArray *capas = toc[@"capas"];
    for (NSMutableDictionary *a in albuns) {
        NSDictionary *cat = a[@"catalogo"], *mb = a[@"mb"];
        NSArray<NSMutableDictionary *> *todas = a[@"faixas"];
        NSMutableArray<NSMutableDictionary *> *inteiras = [NSMutableArray array];
        for (NSMutableDictionary *f in todas) if (!f[@"falta"]) [inteiras addObject:f];

        NSString *nomeDoAlbum = ZPOuNada(mb[@"title"]) ?: ZPSemSufixoDaApple(ZPOuNada(cat[@"collectionName"]) ?: a[@"nome"]);
        NSString *artistaDoAlbum = ZPOuNada(cat[@"artistName"]) ?: a[@"artista"];
        [rel addObject:@""];
        [rel addObject:[NSString stringWithFormat:@"%@ — %@", artistaDoAlbum, nomeDoAlbum]];
        [rel addObject:[NSString stringWithFormat:@"Catálogo da Apple: %@. MusicBrainz: %@.",
                        cat ? [NSString stringWithFormat:@"%@ (loja %@)", cat[@"collectionId"], cat[@"loja"]] : @"não encontrado",
                        mb ? mb[@"id"] : a[@"mbSemResposta"] ? @"não respondeu (servidor ocupado); as etiquetas são só as da Apple, e volto a perguntar durante 24 horas"
                                              : @"sem edição que bata sem ambiguidade"]];
        if (!inteiras.count) {
            [rel addObject:@"Nenhuma faixa inteira: nada escrito."];
            for (NSMutableDictionary *f in todas) [rel addObject:[NSString stringWithFormat:@"  «%@»: falta %@.", f[@"marca"][@"titulo"], f[@"falta"]]];
            continue;
        }

        // A profundidade é de cada faixa: uma fora da grelha de 16 bits já não
        // põe as outras em 24 (ver 5b). O álbum é bit-exacto se cada faixa o
        // for na sua grelha.
        long long fora24 = 0, naRampa = 0;
        NSUInteger em24 = 0;
        BOOL exacto = YES;
        NSMutableData *blocosDoAlbum = [NSMutableData data];
        double picoDoAlbum = 0.0;
        for (NSMutableDictionary *f in inteiras) {
            BOOL f24 = [f[@"fora16"] longLongValue] > 0;
            if (f24) {
                ++em24;
                fora24 += [f[@"fora24"] longLongValue];
                if ([f[@"fora24"] longLongValue] > 0) exacto = NO;
            }
            naRampa += [f[@"naRampa"] longLongValue];
            [blocosDoAlbum appendData:f[@"blocos"]];
            picoDoAlbum = MAX(picoDoAlbum, [f[@"pico"] doubleValue]);
        }
        NSString *bits = !em24 ? @"16 bits" : em24 == inteiras.count ? @"24 bits"
                       : [NSString stringWithFormat:@"16 bits (24 em %lu %@)", (unsigned long)em24, em24 == 1 ? @"faixa" : @"faixas"];
        double sonoridadeDoAlbum = ZPSonoridade(blocosDoAlbum);
        double ganhoDoAlbum = ZPGanhoDoReplayGain(sonoridadeDoAlbum, picoDoAlbum);

        NSString *genero = ZPOuNada(cat[@"generoDaPrimeiraLoja"])
                        ?: ZPOuNada(((NSDictionary *)inteiras[0][@"catalogo"])[@"primaryGenreName"]) ?: ZPOuNada(cat[@"primaryGenreName"]);
        BOOL erudita = [genero isEqualToString:@"Classical"] || [genero isEqualToString:@"Clássica"];
        if (erudita) {
            genero = @"Erudite";
            NSString *grupo = ZPOuNada(ZPOuNada(mb[@"release-group"])[@"id"]);
            if (ZPEOperaNoMusicBrainz(artistaDoAlbum, nomeDoAlbum, grupo)) {
                genero = @"Opera";
                [rel addObject:@"Género: Opera (etiqueta «opera» do grupo no MusicBrainz)."];
            }
        }
        NSString *ano = [ZPOuNada(mb[@"date"]) ?: ZPOuNada(cat[@"releaseDate"]) ?: @"" description];
        if (ano.length > 4) ano = [ano substringToIndex:4];
        NSArray *editoras = mb[@"label-info"];
        NSString *editora = editoras.count ? ZPOuNada(ZPOuNada(editoras[0][@"label"])[@"name"]) : nil;

        // A capa: a do catálogo a 600 px, como na fonoteca; senão a que o
        // Música tinha, guardada pela gravação.
        NSData *capa = nil;
        if (cat) capa = [ZPCatalogoDaApple capaDoAlbum:cat lado:600];
        if (!capa) {
            for (NSDictionary *c in capas) {
                if ([c[@"album"] isEqual:a[@"nome"]]) {
                    capa = [NSData dataWithContentsOfURL:[[wav URLByDeletingLastPathComponent] URLByAppendingPathComponent:c[@"ficheiro"]]];
                    break;
                }
            }
        }

        NSURL *pasta = [[raiz URLByAppendingPathComponent:ZPNomeDeFicheiro(artistaDoAlbum) isDirectory:YES]
                        URLByAppendingPathComponent:ZPNomeDeFicheiro(nomeDoAlbum) isDirectory:YES];
        // Uma pasta que já tem FLAC deste álbum (faixas regravadas, como a
        // «Corsair» de 2026-11-21): o ReplayGain de álbum daqui seria só das
        // faixas novas (deu −0,77 dB contra os −5,53 do Geogaddi), por isso não
        // se escreve; calcula-se com o rsgain depois de as juntar.
        BOOL jaTinha = NO;
        for (NSString *nome in [[NSFileManager defaultManager] subpathsOfDirectoryAtPath:pasta.path error:NULL] ?: @[]) {
            if ([nome.pathExtension.lowercaseString isEqualToString:@"flac"] && nome.pathComponents.count <= 2) { jaTinha = YES; break; }
        }
        if (![[NSFileManager defaultManager] createDirectoryAtURL:pasta withIntermediateDirectories:YES attributes:nil error:&erro]) {
            [rel addObject:[NSString stringWithFormat:@"Não consegui criar %@: %@", pasta.path, erro.localizedDescription]];
            continue;
        }
        [pastas addObject:pasta];

        NSString *notaDaCapa = ZPGuardarCapaSolta(pasta, capa);   // e em albumart_backup/
        long long ruido = 0;
        NSUInteger comRuido = 0;
        for (NSMutableDictionary *f in inteiras) if ([f[@"ruido"] longLongValue] > 0) { ruido += [f[@"ruido"] longLongValue]; ++comRuido; }
        NSString *notaDoRuido = !ruido ? @""
            : [NSString stringWithFormat:@" (mais %lld tramas de ruído abaixo de meio LSB em %lu %@ de silêncio, arredondadas para zero)",
               ruido, (unsigned long)comRuido, comRuido == 1 ? @"faixa" : @"faixas"];
        NSString *notaDoGanho = jaTinha
            ? @"ReplayGain de álbum não escrito: a pasta já tinha faixas deste álbum; corre «rsgain easy -p zp» na pasta depois de as juntar"
            : [NSString stringWithFormat:@"ReplayGain do álbum %+.2f dB, pico verdadeiro %.6f", ganhoDoAlbum, picoDoAlbum];
        [rel addObject:[NSString stringWithFormat:@"%@, %@%@. %@.%@", bits,
                        !exacto ? [NSString stringWithFormat:@"NÃO bit-exacto (%lld tramas fora da grelha de 24 bits, arredondadas)", fora24]
                        : naRampa ? [NSString stringWithFormat:@"bit-exacto fora das rampas que ficaram como estão (%lld tramas, arredondadas)", naRampa]
                        : @"bit-exacto",
                        notaDoRuido, notaDoGanho, notaDaCapa]];
        if (a[@"accuraterip"]) [rel addObject:a[@"accuraterip"]];

        NSUInteger escritas = 0, comRepetidas = 0, alteradas = 0;
        for (NSUInteger i = 0; i < todas.count; ++i) {
            NSMutableDictionary *f = todas[i];
            NSDictionary *m = f[@"marca"], *t = f[@"catalogo"], *mt = f[@"mb"];
            if (f[@"falta"]) {
                [rel addObject:[NSString stringWithFormat:@"  -- «%@»: não sai, falta %@.", m[@"titulo"], f[@"falta"]]];
                continue;
            }
            NSString *titulo = ZPOuNada(mt[@"title"]) ?: ZPOuNada(t[@"trackName"]) ?: m[@"titulo"];
            long numero = [(ZPOuNada(t[@"trackNumber"]) ?: ZPOuNada(mt[@"position"]) ?: @0) longValue];
            if (numero <= 0) numero = [m[@"faixa"] longValue];
            if (numero <= 0) numero = (long)i + 1;
            long disco = [(ZPOuNada(t[@"discNumber"]) ?: @1) longValue], discos = [(ZPOuNada(t[@"discCount"]) ?: @1) longValue];
            // O «trackCount» da Apple não é de fiar (10 no Double Negative, que
            // tem 11): conta-se no MusicBrainz, ou nas faixas do catálogo.
            long total = 0;
            NSArray *suportes = mb[@"media"];
            if (disco >= 1 && (NSUInteger)disco <= suportes.count) total = [suportes[disco - 1][@"track-count"] longValue];
            if (total <= 0) {
                for (NSDictionary *c in a[@"faixasDoCatalogo"]) if ([c[@"discNumber"] longValue] == disco) ++total;
            }
            double sonoridade = ZPSonoridade(f[@"blocos"]);
            double ganho = ZPGanhoDoReplayGain(sonoridade, [f[@"pico"] doubleValue]);

            NSMutableArray<NSArray<NSString *> *> *et = [NSMutableArray array];
            void (^por)(NSString *, id) = ^(NSString *k, id v) {
                NSString *s = [ZPOuNada(v) description];
                if (s.length) [et addObject:@[ k, s ]];
            };
            // Com o título do MusicBrainz, o artista também: senão os
            // convidados, que a Apple põe no título, perdiam-se.
            NSString *creditado = mt ? ZPCreditoDoMusicBrainz(ZPOuNada(mt[@"artist-credit"]) ?: ZPOuNada(mt[@"recording"][@"artist-credit"])) : nil;
            por(@"ARTIST", creditado ?: ZPOuNada(t[@"artistName"]) ?: m[@"artista"]);
            por(@"ALBUMARTIST", artistaDoAlbum);
            por(@"ALBUM", nomeDoAlbum);
            por(@"DATE", ano);
            por(@"GENRE", genero);
            por(@"TITLE", titulo);
            por(@"TRACKNUMBER", [NSString stringWithFormat:@"%02ld", numero]);
            if (total > 0) por(@"TRACKTOTAL", [NSString stringWithFormat:@"%02ld", total]);
            por(@"DISCNUMBER", @(disco));
            por(@"DISCTOTAL", @(discos));
            por(@"LABEL", editora);
            NSArray *isrcs = mt[@"recording"][@"isrcs"];
            por(@"ISRC", isrcs.count ? isrcs[0] : nil);
            por(@"BARCODE", mb[@"barcode"]);
            por(@"MUSICBRAINZ_ALBUMID", mb[@"id"]);
            por(@"MUSICBRAINZ_RELEASEGROUPID", mb[@"release-group"][@"id"]);
            por(@"MUSICBRAINZ_TRACKID", mt[@"recording"][@"id"]);
            por(@"MUSICBRAINZ_RELEASETRACKID", mt[@"id"]);
            if ([m[@"titulo"] length]) por(@"APPLE_MUSICA", ZPDescricaoDoMusica(m));
            if (sonoridade > kZPSemSonoridade) {
                por(@"REPLAYGAIN_TRACK_GAIN", [NSString stringWithFormat:@"%.2f dB", ganho]);
                por(@"REPLAYGAIN_TRACK_PEAK", [NSString stringWithFormat:@"%.8f", [f[@"pico"] doubleValue]]);
            }
            if (sonoridadeDoAlbum > kZPSemSonoridade && !jaTinha) {
                por(@"REPLAYGAIN_ALBUM_GAIN", [NSString stringWithFormat:@"%.2f dB", ganhoDoAlbum]);
                por(@"REPLAYGAIN_ALBUM_PEAK", [NSString stringWithFormat:@"%.8f", picoDoAlbum]);
            }

            // Mais de um disco: cada um na sua pasta CD01, CD02…, como na
            // fonoteca, com um albumart_backup que aponta para o do álbum.
            NSString *base = [NSString stringWithFormat:@"%02ld %@", numero, ZPNomeDeFicheiro(titulo)];
            NSString *pastaDoDisco = pasta.path;
            if (discos > 1) {
                pastaDoDisco = [pasta.path stringByAppendingPathComponent:[NSString stringWithFormat:@"CD%02ld", disco]];
                [[NSFileManager defaultManager] createDirectoryAtPath:pastaDoDisco withIntermediateDirectories:YES attributes:nil error:NULL];
                NSString *atalho = [pastaDoDisco stringByAppendingPathComponent:@"albumart_backup"];
                if ([[NSFileManager defaultManager] fileExistsAtPath:[pasta.path stringByAppendingPathComponent:@"albumart_backup"]]
                    && ![[NSFileManager defaultManager] attributesOfItemAtPath:atalho error:NULL]) {
                    [[NSFileManager defaultManager] createSymbolicLinkAtPath:atalho withDestinationPath:@"../albumart_backup" error:NULL];
                }
            }
            NSString *caminho = [pastaDoDisco stringByAppendingPathComponent:[base stringByAppendingPathExtension:@"flac"]];
            for (int k = 2; [[NSFileManager defaultManager] fileExistsAtPath:caminho]; ++k) {
                caminho = [pastaDoDisco stringByAppendingPathComponent:[NSString stringWithFormat:@"%@ (%d).flac", base, k]];
            }
            long long ini = [f[@"inicio"] longLongValue], fim = [f[@"fim"] longLongValue];
            NSString *falha = nil;
            BOOL bem = ZPEscreverFLAC(caminho, &g, cs, nc, ini, fim, [f[@"fora16"] longLongValue] == 0 ? 16 : 24, et, capa, &falha);
            if (bem) ++escritas;
            if (bem && t && !mb && a[@"mbSemResposta"]) {
                if (!a[@"porCompletar"]) a[@"porCompletar"] = [NSMutableDictionary dictionary];
                a[@"porCompletar"][caminho] = t[@"trackId"];
            }
            NSString *grelha = [f[@"silencio"] boolValue]
                                 ? ([f[@"ruido"] longLongValue] > 0 ? [NSString stringWithFormat:@"silêncio digital (%@ tramas de ruído abaixo de meio LSB, arredondadas)", f[@"ruido"]]
                                                                    : @"silêncio digital")
                             : [f[@"fora16"] longLongValue] == 0 ? @"16 bits exactos"
                             : [f[@"fora24"] longLongValue] == 0 ? @"24 bits exactos"
                             : [NSString stringWithFormat:@"%@ tramas fora da grelha", f[@"fora24"]];
            if ([f[@"naRampa"] longLongValue] > 0) {
                grelha = [grelha stringByAppendingFormat:@" (mais %@ numa rampa que ficou como está)", f[@"naRampa"]];
            }
            // Um troço fora da grelha numa faixa que no resto está nela: outro som
            // por cima, ou o volume a mudar. No Maldição de 2026-12-31 foi um
            // telefonema, 6,4 s na «Fado das Tamanquinhas», e o relatório só dava o
            // número de tramas. Se o troço passa de metade da faixa, é o próprio
            // master (ou o caminho) que não está na grelha, e regravar não resolve.
            const long long desde = [f[@"foraDesde"] longLongValue], ate = [f[@"foraAte"] longLongValue];
            if (![f[@"silencio"] boolValue] && [f[@"fora24"] longLongValue] > 0 && desde >= 0 && 2 * (ate - desde) < fim - ini) {
                ++alteradas;
                grelha = [grelha stringByAppendingFormat:@"; ❗ som alterado entre os %@ e os %@ da faixa (outro som por cima, como um telefonema ou um aviso, ou o volume a mudar): convém gravá-la outra vez",
                          ZPTempo(MAX(desde - ini, 0LL), g.taxa), ZPTempo(ate - ini, g.taxa)];
            }
            BOOL falhou = NO;
            for (NSArray<NSNumber *> *r in repetidas) {
                const long long onde = r[0].longLongValue;
                if (onde + r[1].longLongValue <= ini || onde >= fim) continue;
                falhou = YES;
                grelha = [grelha stringByAppendingFormat:@"; ❗ som atrasado no BlackHole aos %@ da faixa, %@ tramas repetidas: convém gravá-la outra vez",
                          ZPTempo(MAX(onde - ini, 0LL), g.taxa), r[1]];
            }
            if (falhou) ++comRepetidas;
            NSString *ganhoDaFaixa = sonoridade > kZPSemSonoridade ? [NSString stringWithFormat:@"%+.2f dB", ganho] : @"sem ReplayGain de faixa";
            [rel addObject:[NSString stringWithFormat:@"  %@  %@ a %@ (%@)  %@; %@; %@%@",
                            [caminho substringFromIndex:pasta.path.length + 1], ZPTempo(ini, g.taxa), ZPTempo(fim, g.taxa), ZPTempo(fim - ini, g.taxa),
                            f[@"como"], grelha, ganhoDaFaixa, bem ? @"" : [NSString stringWithFormat:@"  — FALHOU: %@", falha]]];
        }
        if (erudita) [rel addObject:@"Erudita: os compositores, os intérpretes e os títulos vêm da Apple e têm de ser revistos (convenção da fonoteca)."];
        BOOL duracoesDoMusica = NO;
        for (NSMutableDictionary *f in inteiras) if (!f[@"catalogo"] && !f[@"mb"]) duracoesDoMusica = YES;
        if (duracoesDoMusica) [rel addObject:@"Há faixas sem catálogo nem MusicBrainz: cortadas nas marcas do Música (±0,1 s), ou nos silêncios junto a elas. Convém rever essas fronteiras."];
        [resumos addObject:[NSString stringWithFormat:@"%@ — %@: %lu de %lu faixas%@, %@%@%@", artistaDoAlbum, nomeDoAlbum,
                            (unsigned long)escritas, (unsigned long)todas.count, ZPFaixasQueAAppleNaoTem(a[@"faixasDoCatalogo"], a[@"catalogo"]), bits,
                            alteradas ? [NSString stringWithFormat:@", ❗ %lu com som alterado", (unsigned long)alteradas] : @"",
                            comRepetidas ? [NSString stringWithFormat:@", ❗ %lu com som atrasado no BlackHole", (unsigned long)comRepetidas]
                            : exacto ? @", bit-exacto" : @", não bit-exacto"]];
    }

    if (notasDasRampas.count) {
        [rel addObject:@""];
        [rel addObjectsFromArray:notasDasRampas];
    }
    if (perdas.count) {
        [rel addObject:@""];
        for (NSDictionary *p in perdas) {
            [rel addObject:[NSString stringWithFormat:@"Som perdido aos %@ do ficheiro: %@ tramas (%.3f s), medido pel%@ %@.",
                            ZPTempo([p[@"trama"] longLongValue], g.taxa), p[@"perdidas"], [p[@"segundos"] doubleValue],
                            [p[@"pelo"] isEqual:@"relógio"] ? @"o" : @"as", p[@"pelo"]]];
        }
    }
    for (int k = 0; k < nc; ++k) free(cs[k].valores);
    free(cs);

    if (!resumos.count) [resumos addObject:@"Nenhum álbum processado."];
    [rel insertObject:[resumos componentsJoinedByString:@"; "] atIndex:0];
    NSString *relatorio = [[rel componentsJoinedByString:@"\n"] stringByAppendingString:@"\n"];
    // O relatório não apaga o de outra gravação do mesmo álbum: «Processamento
    // (2).txt», como os FLAC.
    for (NSURL *pasta in [NSOrderedSet orderedSetWithArray:pastas]) {
        NSURL *destino = [pasta URLByAppendingPathComponent:@"Processamento.txt"];
        for (int k = 2; [[NSFileManager defaultManager] fileExistsAtPath:destino.path]; ++k) {
            destino = [pasta URLByAppendingPathComponent:[NSString stringWithFormat:@"Processamento (%d).txt", k]];
        }
        [relatorio writeToURL:destino atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    }
    for (NSMutableDictionary *a in albuns) if ([a[@"porCompletar"] count]) ZPCompletarMaisTarde(a, [NSDate date]);
    if (pastasEscritas) *pastasEscritas = pastas;
    return relatorio;
}

// Uma fila só para as gravações e para os CD: um de cada vez, que cada um
// ocupa o disco e a memória.
static dispatch_queue_t ZPFilaDoProcessamento(void) {
    static dispatch_queue_t fila;
    static dispatch_once_t umaVez;
    dispatch_once(&umaVez, ^{
        // Abaixo da gravação: uma nova pode começar enquanto esta se processa.
        fila = dispatch_queue_create("com.tocaTintas.posGravacao",
                                     dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
    });
    return fila;
}

void ZPProcessarGravacao(NSURL *wav, void (^concluido)(NSArray<NSURL *> *pastas, NSString *relatorio)) {
    dispatch_async(ZPFilaDoProcessamento(), ^{
        @autoreleasepool {
            NSArray<NSURL *> *pastas = nil;
            NSString *relatorio = ZPProcessarGravacaoAgora(wav, [NSURL fileURLWithPath:@"/var/tmp" isDirectory:YES], &pastas);
            NSLog(@"[Pós-gravação] %@", relatorio);
            if (concluido) {
                dispatch_async(dispatch_get_main_queue(), ^{ concluido(pastas, relatorio); });
            }
        }
    });
}

#pragma mark - CD extraído pelo riporinador

// O desvio de leitura procurado para cada lado, em amostras: 5 sectores menos
// uma, como o CUETools. Os leitores da lista do AccurateRip vão de −1164 a
// +1858, mas o desvio é também o da prensagem, e há discos muito mais longe:
// o «Vientos del Pueblo» do Víctor Jara coincide a +2403 nas duas bases e os
// «Nocturnes» da Pires (CD 2) a +2787 no CTDB (2026-12-12); com ±2000 nenhum
// coincidia. Fica abaixo dos 5 sectores das pontas do disco que as somas do
// AccurateRip não contam (2940 tramas; o CTDB deixa 10): o que falta antes da
// faixa 1 e depois do leadout pode ser zeros sem mudar soma nenhuma.
static const long long kZPDesvioMaximoDoLeitor = 5 * kZPSectorAR - 1;
static const long long kZPMargem = kZPDesvioMaximoDoLeitor + 2;

// Σ_{j=1}^{L} j·x[a+s+j−1] para s = 0…n−1, sobre palavras já em memória (a
// mesma conta de ZPSomasAR). Lê até x[a+n+L−1].
static void ZPSomasARDasPalavras(const uint32_t *x, long long a, long long L, long long n, uint32_t *saida) {
    uint32_t C = 0, S = 0;
    for (long long j = 0; j < L; ++j) { C += (uint32_t)(j + 1) * x[a + j]; S += x[a + j]; }
    for (long long s = 0; s < n; ++s) {
        saida[s] = C;
        C = C - S + (uint32_t)L * x[a + s + L];
        S = S - x[a + s] + x[a + s + L];
    }
}

// A soma v1 de uma faixa de W tramas a começar em a + s, s = 0…n−1, com as
// regras das pontas do disco (ver ZPSomasDaFaixaAR).
static void ZPSomasDaFaixaARDasPalavras(const uint32_t *x, long long a, long long W, BOOL primeira, BOOL ultima,
                                        long long n, uint32_t *saida) {
    ZPSomasARDasPalavras(x, a, ultima ? W - 5 * kZPSectorAR : W, n, saida);
    if (!primeira) return;
    uint32_t *menos = malloc(sizeof(uint32_t) * (size_t)n);
    ZPSomasARDasPalavras(x, a, 5 * kZPSectorAR - 1, n, menos);
    for (long long s = 0; s < n; ++s) saida[s] -= menos[s];
    free(menos);
}

// O áudio de um WAV de 16 bits, 44,1 kHz e dois canais, como o riporinador o
// escreve: as tramas são palavras de 32 bits com o esquerdo em baixo (a ordem
// do WAV é a do AccurateRip). Mapeado, sem cópia. nil se não for esse formato.
static NSData *ZPAudioDoWAV(NSURL *wav, const uint32_t **palavras, long long *tramas) {
    NSData *d = [NSData dataWithContentsOfURL:wav options:NSDataReadingMappedAlways error:NULL];
    const uint8_t *b = d.bytes;
    if (d.length < 12 || memcmp(b, "RIFF", 4) || memcmp(b + 8, "WAVE", 4)) return nil;
    BOOL formatoBom = NO;
    for (NSUInteger p = 12; p + 8 <= d.length; ) {
        uint32_t tam = (uint32_t)b[p+4] | (uint32_t)b[p+5] << 8 | (uint32_t)b[p+6] << 16 | (uint32_t)b[p+7] << 24;
        if (!memcmp(b + p, "fmt ", 4) && p + 24 <= d.length) {
            uint16_t tipo = b[p+8] | b[p+9] << 8, canais = b[p+10] | b[p+11] << 8, bits = b[p+22] | b[p+23] << 8;
            uint32_t taxa = (uint32_t)b[p+12] | (uint32_t)b[p+13] << 8 | (uint32_t)b[p+14] << 16 | (uint32_t)b[p+15] << 24;
            formatoBom = tipo == 1 && canais == 2 && bits == 16 && taxa == 44100;
        } else if (!memcmp(b + p, "data", 4)) {
            if (!formatoBom) return nil;
            *palavras = (const uint32_t *)(b + p + 8);
            *tramas = (long long)(MIN((NSUInteger)tam, d.length - p - 8) / 4);
            return d;
        }
        p += 8 + tam + (tam & 1);
    }
    return nil;
}

// As tramas `de` a `de + n` do disco, sem correcção nenhuma, com o que faltar
// (antes da faixa 1, depois do leadout, ou um WAV curto) a zeros. As faixas
// são os WAV seguidos; `inicios` diz onde cada uma começa no disco.
static void ZPLerDoDisco(NSArray<NSData *> *audios, const uint32_t **palavras, const long long *tramas, const long long *inicios,
                         NSUInteger nf, long long de, long long n, uint32_t *destino) {
    memset(destino, 0, (size_t)n * sizeof(uint32_t));
    for (NSUInteger k = 0; k < nf; ++k) {
        if (!audios[k].length) continue;
        long long a = MAX(de, inicios[k]), b = MIN(de + n, inicios[k] + tramas[k]);
        if (a < b) memcpy(destino + (a - de), palavras[k] + (a - inicios[k]), (size_t)(b - a) * sizeof(uint32_t));
    }
}

static void ZPPalavrasParaFloat(const uint32_t *x, long long n, float *f) {
    for (long long i = 0; i < n; ++i) {
        f[2*i]   = (float)(int16_t)(x[i] & 0xFFFF) / 32768.0f;
        f[2*i+1] = (float)(int16_t)(x[i] >> 16) / 32768.0f;
    }
}

NSString *ZPProcessarCDAgora(NSURL *pastaDosWAV, NSDictionary *disco, NSDictionary *edicao, NSURL *raiz, NSArray<NSURL *> **pastasEscritas) {
    if (pastasEscritas) *pastasEscritas = @[];
    NSArray<NSNumber *> *offsets = disco[@"offsets"], *numeros = disco[@"numeros"];
    long leadout = [disco[@"leadout"] longValue];
    const NSUInteger nf = offsets.count;
    if (!nf || numeros.count != nf || leadout <= offsets.lastObject.longValue) return @"TOC sem faixas de áudio: nada a processar.";
    NSString *cddb = disco[@"cddb"] ?: @"", *discid = disco[@"discid"];
    NSMutableArray<NSString *> *rel = [NSMutableArray array];

    // 1. Os WAV, mapeados, e onde cada faixa começa no disco (em tramas,
    // contadas do princípio da faixa 1).
    NSMutableArray<NSData *> *audios = [NSMutableArray array];
    const uint32_t **palavras = calloc(nf, sizeof(uint32_t *));
    long long *tramas = calloc(nf, sizeof(long long)), *inicios = calloc(nf, sizeof(long long)), *larguras = calloc(nf, sizeof(long long));
    NSMutableArray<NSString *> *notasDosWAV = [NSMutableArray array];
    for (NSUInteger k = 0; k < nf; ++k) {
        long fim = k + 1 < nf ? offsets[k+1].longValue : leadout;
        inicios[k] = (offsets[k].longLongValue - offsets[0].longLongValue) * kZPSectorAR;
        larguras[k] = (fim - offsets[k].longValue) * kZPSectorAR;
        NSURL *wav = [pastaDosWAV URLByAppendingPathComponent:[NSString stringWithFormat:@"faixa%02ld.wav", numeros[k].longValue]];
        NSData *d = ZPAudioDoWAV(wav, &palavras[k], &tramas[k]);
        [audios addObject:d ?: [NSData data]];
        if (!d) {
            [notasDosWAV addObject:[NSString stringWithFormat:@"  %@ não existe ou não é WAV de 16 bits, 44,1 kHz, estéreo.", wav.lastPathComponent]];
            tramas[k] = 0;
        } else if (tramas[k] != larguras[k]) {
            [notasDosWAV addObject:[NSString stringWithFormat:@"  %@ tem %lld tramas e o TOC dá-lhe %lld; o que faltar fica a zeros.",
                                    wav.lastPathComponent, tramas[k], larguras[k]]];
            tramas[k] = MIN(tramas[k], larguras[k]);
        }
    }
    void (^libertar)(void) = ^{ free(palavras); free(tramas); free(inicios); free(larguras); };
    NSUInteger faltam = 0;
    for (NSData *d in audios) if (!d.length) ++faltam;
    if (faltam == nf) {
        libertar();
        return [NSString stringWithFormat:@"Nenhum WAV legível em %@: nada a processar.", pastaDosWAV.path];
    }

    // 2. AccurateRip e CTDB pelo TOC do próprio disco, com a procura do
    // desvio de leitura: o riporinador grava o que o leitor dá, e cada leitor
    // lê umas amostras ao lado. Cada faixa desliza ±2939 amostras; o desvio é
    // o que verificar mais faixas, por uma base ou pela outra (no empate, o de
    // mais confiança somada), e fica lembrado por leitor para os discos que
    // nenhuma das duas tem. As faixas escrevem-se já corrigidas, como no EAC e
    // no whipper.
    BOOL arRespondeu = YES, ctdbRespondeu = YES;
    NSArray<NSDictionary<NSNumber *, NSNumber *> *> *somasAR = ZPSomasNoAccurateRip(offsets, leadout, &arRespondeu);
    NSArray<NSDictionary<NSNumber *, NSNumber *> *> *somasCTDB = ZPSomasNoCTDB(offsets, leadout, &ctdbRespondeu);
    const long long tramasDoDisco = (leadout - offsets[0].longLongValue) * kZPSectorAR;
    const long long M = kZPDesvioMaximoDoLeitor, janela = 2 * M + 1;
    NSMutableDictionary<NSNumber *, NSNumber *> *peso = [NSMutableDictionary dictionary];   // desvio → confiança somada
    NSMutableDictionary<NSNumber *, NSNumber *> *pesoAR = [NSMutableDictionary dictionary]; // a do AccurateRip só (para a v2)
    NSMutableDictionary<NSNumber *, NSMutableIndexSet *> *faixasEm = [NSMutableDictionary dictionary];   // desvio → faixas que coincidem
    uint32_t *somas = malloc(sizeof(uint32_t) * (size_t)janela);
    for (NSUInteger k = 0; (somasAR || somasCTDB) && k < nf; ++k) {
        NSDictionary<NSNumber *, NSNumber *> *alvo = somasAR[k], *alvoCTDB = somasCTDB[k];
        if ((!alvo.count && !alvoCTDB.count) || !audios[k].length) continue;
        long long W = larguras[k];
        uint32_t *x = malloc(sizeof(uint32_t) * (size_t)(W + 2 * kZPMargem));
        ZPLerDoDisco(audios, palavras, tramas, inicios, nf, inicios[k] - kZPMargem, W + 2 * kZPMargem, x);
        NSMutableDictionary<NSNumber *, NSNumber *> *daqui = [NSMutableDictionary dictionary], *daquiCTDB = [NSMutableDictionary dictionary];
        if (alvo.count) {
            ZPSomasDaFaixaARDasPalavras(x, kZPMargem - M, W, k == 0, k + 1 == nf, janela, somas);
            for (long long s = 0; s < janela; ++s) {
                NSNumber *conf = alvo[@(somas[s])];
                if (conf && conf.longValue > [daqui[@(s - M)] longValue]) daqui[@(s - M)] = conf;
            }
        }
        long long de = 0, menos = 0;
        ZPJanelaDoCTDB(k == 0, k + 1 == nf, tramasDoDisco, &de, &menos);
        if (alvoCTDB.count && W - de - menos > 0) {
            ZPCRCsDasPalavras(x, kZPMargem - M + de, W - de - menos, janela, somas);
            for (long long s = 0; s < janela; ++s) {
                NSNumber *conf = alvoCTDB[@(somas[s])];
                if (conf && !ZPCRCDeSilencio(somas[s], W - de - menos)) daquiCTDB[@(s - M)] = conf;
            }
        }
        for (NSDictionary<NSNumber *, NSNumber *> *d in @[ daqui, daquiCTDB ]) {
            for (NSNumber *o in d) {
                peso[o] = @([peso[o] longValue] + d[o].longValue);
                if (!faixasEm[o]) faixasEm[o] = [NSMutableIndexSet indexSet];
                [faixasEm[o] addIndex:k];
            }
        }
        for (NSNumber *o in daqui) pesoAR[o] = @([pesoAR[o] longValue] + daqui[o].longValue);
        free(x);
    }
    free(somas);
    NSString *leitor = disco[@"leitor"] ?: @"";
    NSDictionary *guardados = [[NSUserDefaults standardUserDefaults] dictionaryForKey:@"ZPDesvioDosLeitoresCD"] ?: @{};
    // O desvio do leitor é dele, mas um disco pode coincidir também noutro:
    // as prensagens de um mesmo CD têm muitas vezes o som umas dezenas de
    // amostras ao lado, e a mais comum pode ter mais confiança do que a nossa.
    // Por isso cada leitor guarda votos (desvio → discos em que foi o
    // escolhido), e o desvio lembrado, o mais votado, ganha sempre que o disco
    // verifique tantas faixas como o melhor, mesmo com menos confiança.
    // Senão fica o que verifica mais faixas (no empate, o de mais confiança),
    // e o voto só conta se o disco não contradisser o lembrado: um disco em
    // que ele verifica menos faixas é de outra prensagem e não vota.
    NSMutableDictionary<NSString *, NSNumber *> *votos = [NSMutableDictionary dictionary];
    id doLeitor = leitor.length ? guardados[leitor] : nil;
    if ([doLeitor isKindOfClass:[NSDictionary class]]) {
        for (id d in doLeitor) if ([doLeitor[d] isKindOfClass:[NSNumber class]]) votos[[d description]] = doLeitor[d];
    } else if ([doLeitor isKindOfClass:[NSNumber class]]) {
        votos[[doLeitor stringValue]] = @1;
    }
    NSString *maisVotado = nil;
    for (NSString *d in votos) if (!maisVotado || votos[d].longValue > votos[maisVotado].longValue) maisVotado = d;
    NSNumber *lembrado = maisVotado ? @(maisVotado.longLongValue) : nil;
    NSNumber *(^escolher)(void) = ^NSNumber *{
        NSNumber *m = nil;
        for (NSNumber *o in peso) {
            NSUInteger n = faixasEm[o].count, nm = m ? faixasEm[m].count : 0;
            if (!m || n > nm || (n == nm && peso[o].longValue > peso[m].longValue)) m = o;
        }
        if (lembrado && peso[lembrado] && faixasEm[lembrado].count >= faixasEm[m].count) return lembrado;
        return m;
    };
    NSNumber *melhor = escolher();
    // Sem nenhuma v1 a bater, ou sem bater no desvio lembrado: o disco (ou a
    // nossa prensagem) pode ter só somas v2 na base, porque as extracções mais
    // recentes só mandam essas. A mesma procura, faixa a faixa, pelas
    // candidatas de ZPProcurarPelaV2. Conta só o AccurateRip: o CTDB não
    // tem v2, e o que ele achou já está no peso.
    const BOOL procurarPelaV2 = !pesoAR.count || (lembrado && !pesoAR[lembrado]);
    for (NSUInteger k = 0; procurarPelaV2 && somasAR && k < nf; ++k) {
        NSDictionary<NSNumber *, NSNumber *> *alvo = somasAR[k];
        if (!alvo.count || !audios[k].length) continue;
        long long W = larguras[k];
        uint32_t *x = malloc(sizeof(uint32_t) * (size_t)(W + 2 * kZPMargem));
        ZPLerDoDisco(audios, palavras, tramas, inicios, nf, inicios[k] - kZPMargem, W + 2 * kZPMargem, x);
        NSMutableDictionary<NSNumber *, NSNumber *> *daqui = [NSMutableDictionary dictionary];
        ZPProcurarPelaV2(x, kZPMargem - M, W, k == 0, k + 1 == nf, janela, alvo, ^(long long s, long conf) {
            if (conf > [daqui[@(s - M)] longValue]) daqui[@(s - M)] = @(conf);
        });
        for (NSNumber *o in daqui) {
            peso[o] = @([peso[o] longValue] + daqui[o].longValue);
            if (!faixasEm[o]) faixasEm[o] = [NSMutableIndexSet indexSet];
            [faixasEm[o] addIndex:k];
        }
        free(x);
    }
    if (procurarPelaV2) melhor = escolher();
    long long desvio = 0;
    NSString *deOnde;
    if (melhor) {
        desvio = melhor.longLongValue;
        NSMutableArray<NSString *> *outros = [NSMutableArray array];
        for (NSNumber *o in [peso.allKeys sortedArrayUsingSelector:@selector(compare:)])
            if (![o isEqualToNumber:melhor] && !(lembrado && [o isEqualToNumber:lembrado]))
                [outros addObject:[NSString stringWithFormat:@"%+lld", o.longLongValue]];
        const BOOL eOLembrado = lembrado && [melhor isEqualToNumber:lembrado];
        NSString *como = eOLembrado ? @"o deste leitor, confirmado neste disco"
                       : lembrado && peso[lembrado]
                         ? [NSString stringWithFormat:@"medido neste disco; o deste leitor (%+lld) só verifica %lu faixas, e este %lu, por ser outra prensagem",
                            lembrado.longLongValue, (unsigned long)faixasEm[lembrado].count, (unsigned long)faixasEm[melhor].count]
                       : @"medido neste disco";
        deOnde = [NSString stringWithFormat:@"%@%@", como,
                  outros.count ? [NSString stringWithFormat:@"; também coincide a %@, outra prensagem",
                                  [outros componentsJoinedByString:@", "]] : @""];
        if (leitor.length && (eOLembrado || !lembrado || !peso[lembrado])) {
            votos[melhor.stringValue] = @([votos[melhor.stringValue] longValue] + 1);
            NSMutableDictionary *novos = [guardados mutableCopy];
            novos[leitor] = votos;
            [[NSUserDefaults standardUserDefaults] setObject:novos forKey:@"ZPDesvioDosLeitoresCD"];
        }
    } else if (lembrado) {
        desvio = lembrado.longLongValue;
        deOnde = [NSString stringWithFormat:@"o deste leitor, medido em %ld disco%s", votos[maisVotado].longValue,
                  votos[maisVotado].longValue == 1 ? "" : "s"];
    } else {
        deOnde = @"desconhecido: as faixas vão como o leitor as deu, sem correcção";
    }

    // 3. Cada faixa já corrigida: a verificação, a grelha (silêncio digital) e
    // a sonoridade. Fica só o que é pequeno; o áudio volta a ler-se no fim.
    NSMutableArray<NSMutableDictionary *> *faixas = [NSMutableArray array];
    NSMutableData *blocosDoAlbum = [NSMutableData data];
    double picoDoAlbum = 0.0;
    NSUInteger verificadas = 0, mudas = 0, comAR = 0, peloAR = 0, comCTDB = 0, peloCTDB = 0, comAlguma = 0;
    long confianca = 0, confiancaCTDB = 0;
    for (NSUInteger k = 0; k < nf; ++k) {
        NSMutableDictionary *f = [@{ @"numero": numeros[k] } mutableCopy];
        [faixas addObject:f];
        if (!audios[k].length) { f[@"falta"] = @YES; continue; }
        long long W = larguras[k];
        // Uma trama a mais, a zeros: a v1 (ZPSomasARDasPalavras) lê-a.
        uint32_t *x = calloc((size_t)(W + 1), sizeof(uint32_t));
        ZPLerDoDisco(audios, palavras, tramas, inicios, nf, inicios[k] + desvio, W, x);
        BOOL muda = YES;
        for (long long i = 0; i < W && muda; ++i) if (x[i]) muda = NO;
        f[@"silencio"] = @(muda);
        if (muda) ++mudas;
        NSDictionary<NSNumber *, NSNumber *> *alvo = somasAR ? somasAR[k] : nil, *alvoCTDB = somasCTDB ? somasCTDB[k] : nil;
        BOOL coincide = NO;
        if (alvo.count && !muda) {
            ++comAR;
            uint32_t v1 = 0;
            ZPSomasDaFaixaARDasPalavras(x, 0, W, k == 0, k + 1 == nf, 1, &v1);
            uint32_t v2 = ZPSomaV2DasPalavras(x, 0, W, k == 0, k + 1 == nf);
            long c1 = [alvo[@(v1)] longValue], c2 = [alvo[@(v2)] longValue];
            f[@"ar1"] = @(c1);
            f[@"ar2"] = @(c2);
            if (c1 || c2) { ++peloAR; coincide = YES; confianca = MAX(confianca, MAX(c1, c2)); }
        }
        long long de = 0, menos = 0;
        ZPJanelaDoCTDB(k == 0, k + 1 == nf, tramasDoDisco, &de, &menos);
        if (alvoCTDB.count && !muda && W - de - menos > 0) {
            ZPPrepararCRC();
            ++comCTDB;
            long c3 = [alvoCTDB[@(ZPCRC32(0, x + de, (size_t)(W - de - menos) * 4))] longValue];
            f[@"ctdb"] = @(c3);
            if (c3) { ++peloCTDB; coincide = YES; confiancaCTDB = MAX(confiancaCTDB, c3); }
        }
        if ((alvo.count || alvoCTDB.count) && !muda) ++comAlguma;
        if (coincide) ++verificadas;
        float *buf = malloc(sizeof(float) * 2 * (size_t)W);
        ZPPalavrasParaFloat(x, W, buf);
        free(x);
        ZPGravacao g = { buf, W, 44100.0 };
        double pico = 0.0;
        NSData *blocos = ZPBlocosDeEnergia(&g, NULL, 0, 0, W, &pico);
        free(buf);
        f[@"blocos"] = blocos;
        f[@"pico"] = @(pico);
        [blocosDoAlbum appendData:blocos];
        picoDoAlbum = MAX(picoDoAlbum, pico);
    }

    // 4. Os nomes: da edição do MusicBrainz que se escolheu, do disco que
    // tem este TOC; as faixas pela ordem, ou pelo número se faltar alguma.
    NSArray *suportes = ZPOuNada(edicao[@"media"]);
    long posicao = [disco[@"suporte"] longValue];
    NSDictionary *suporte = nil;
    for (NSDictionary *m in suportes) if ([ZPOuNada(m[@"position"]) longValue] == posicao) suporte = m;
    for (NSDictionary *m in suportes) {
        if (suporte) break;
        for (NSDictionary *dc in m[@"discs"]) if ([dc[@"id"] isEqual:discid]) suporte = m;
    }
    if (!suporte && suportes.count == 1) suporte = suportes[0];
    if (suporte) posicao = [ZPOuNada(suporte[@"position"]) longValue] ?: 1;
    if (posicao <= 0) posicao = 1;
    NSArray *dasFaixas = ZPOuNada(suporte[@"tracks"]);
    for (NSUInteger k = 0; k < nf; ++k) {
        NSDictionary *mt = nil;
        if (dasFaixas.count == nf) mt = dasFaixas[k];
        else for (NSDictionary *t in dasFaixas) if ([ZPOuNada(t[@"position"]) longValue] == numeros[k].longValue) mt = t;
        if (mt) faixas[k][@"mb"] = mt;
    }
    BOOL comNomes = edicao && suporte;
    NSString *nomeDoAlbum = comNomes ? (ZPOuNada(edicao[@"title"]) ?: @"Sem nome") : [NSString stringWithFormat:@"CD %@", cddb];
    NSString *artistaDoAlbum = comNomes ? (ZPCreditoDoMusicBrainz(ZPOuNada(edicao[@"artist-credit"])) ?: @"Artista desconhecido")
                                        : @"Artista desconhecido";
    NSString *ano = [ZPOuNada(edicao[@"date"]) ?: @"" description];
    if (ano.length > 4) ano = [ano substringToIndex:4];
    NSArray *editoras = ZPOuNada(edicao[@"label-info"]);
    NSDictionary *primeiraEditora = editoras.count ? editoras[0] : nil;
    NSString *editora = ZPOuNada(ZPOuNada(primeiraEditora[@"label"])[@"name"]);
    NSString *catalogo = ZPOuNada(primeiraEditora[@"catalog-number"]);
    long discos = MAX((long)suportes.count, 1L);
    long total = [ZPOuNada(suporte[@"track-count"]) longValue] ?: (long)nf;

    // O catálogo da Apple dá o género e a capa a 600 px, como na fonoteca;
    // os nomes ficam os do MusicBrainz.
    NSDictionary *cat = nil;
    if (comNomes) {
        NSMutableArray<NSDictionary *> *marcas = [NSMutableArray array];
        for (NSUInteger k = 0; k < nf; ++k) {
            NSString *t = ZPOuNada(faixas[k][@"mb"][@"title"]) ?: @"";
            [marcas addObject:@{ @"titulo": t, @"duracao": @(larguras[k] / 44100.0) }];
        }
        cat = ZPAlbumNoCatalogo(artistaDoAlbum, nomeDoAlbum, marcas);
    }
    NSDictionary *albumDoCatalogo = cat[@"album"];
    NSArray *faixasDoCatalogo = cat[@"faixas"];
    NSString *genero = ZPOuNada(albumDoCatalogo[@"generoDaPrimeiraLoja"]) ?: ZPOuNada(albumDoCatalogo[@"primaryGenreName"])
                    ?: (faixasDoCatalogo.count ? ZPOuNada(((NSDictionary *)faixasDoCatalogo[0])[@"primaryGenreName"]) : nil);
    BOOL erudita = [genero isEqualToString:@"Classical"] || [genero isEqualToString:@"Clássica"];
    NSString *grupo = ZPOuNada(ZPOuNada(edicao[@"release-group"])[@"id"]);
    if (erudita) genero = ZPEOperaNoMusicBrainz(artistaDoAlbum, nomeDoAlbum, grupo) ? @"Opera" : @"Erudite";
    NSData *capa = albumDoCatalogo ? [ZPCatalogoDaApple capaDoAlbum:albumDoCatalogo lado:600] : nil;
    NSString *deOndeACapa = capa ? @"do catálogo da Apple" : nil;
    if (!capa && comNomes) {
        NSMutableArray<NSString *> *enderecos = [NSMutableArray array];
        if ([ZPOuNada(ZPOuNada(edicao[@"cover-art-archive"])[@"front"]) boolValue]) {
            [enderecos addObject:[NSString stringWithFormat:@"https://coverartarchive.org/release/%@/front-500", edicao[@"id"]]];
        }
        if (grupo) [enderecos addObject:[NSString stringWithFormat:@"https://coverartarchive.org/release-group/%@/front-500", grupo]];
        for (NSString *e in enderecos) {
            NSData *d = ZPPedir([NSURL URLWithString:e], NULL);
            if (d.length && ZPFormatoDaImagem(d)) { capa = d; deOndeACapa = @"do Cover Art Archive"; break; }
        }
    }

    // 5. A pasta: <Artista>/<Álbum>, e CD01, CD02… numa edição de vários
    // discos, como nas gravações.
    NSURL *pasta = [[raiz URLByAppendingPathComponent:ZPNomeDeFicheiro(artistaDoAlbum) isDirectory:YES]
                    URLByAppendingPathComponent:ZPNomeDeFicheiro(nomeDoAlbum) isDirectory:YES];
    NSString *pastaDoDisco = discos > 1 ? [pasta.path stringByAppendingPathComponent:[NSString stringWithFormat:@"CD%02ld", posicao]] : pasta.path;
    BOOL jaTinha = NO;
    for (NSString *nome in [[NSFileManager defaultManager] contentsOfDirectoryAtPath:pastaDoDisco error:NULL] ?: @[]) {
        if ([nome.pathExtension.lowercaseString isEqualToString:@"flac"]) { jaTinha = YES; break; }
    }
    NSError *erro = nil;
    if (![[NSFileManager defaultManager] createDirectoryAtPath:pastaDoDisco withIntermediateDirectories:YES attributes:nil error:&erro]) {
        libertar();
        return [NSString stringWithFormat:@"Não consegui criar %@: %@", pastaDoDisco, erro.localizedDescription];
    }
    NSString *notaDaCapa = ZPGuardarCapaSolta(pasta, capa);
    if (capa && deOndeACapa && [notaDaCapa hasSuffix:@"."]) {
        notaDaCapa = [[notaDaCapa substringToIndex:notaDaCapa.length - 1] stringByAppendingFormat:@" (%@).", deOndeACapa];
    }
    if (discos > 1) {
        NSString *atalho = [pastaDoDisco stringByAppendingPathComponent:@"albumart_backup"];
        if ([[NSFileManager defaultManager] fileExistsAtPath:[pasta.path stringByAppendingPathComponent:@"albumart_backup"]]
            && ![[NSFileManager defaultManager] attributesOfItemAtPath:atalho error:NULL]) {
            [[NSFileManager defaultManager] createSymbolicLinkAtPath:atalho withDestinationPath:@"../albumart_backup" error:NULL];
        }
    }

    // 6. As etiquetas e os FLAC, de 16 bits como o disco.
    double sonoridadeDoAlbum = ZPSonoridade(blocosDoAlbum);
    double ganhoDoAlbum = ZPGanhoDoReplayGain(sonoridadeDoAlbum, picoDoAlbum);
    NSMutableArray<NSString *> *linhas = [NSMutableArray array];
    NSUInteger escritas = 0;
    for (NSUInteger k = 0; k < nf; ++k) {
        NSMutableDictionary *f = faixas[k];
        long numero = numeros[k].longValue;
        NSDictionary *mt = f[@"mb"];
        if (f[@"falta"]) {
            [linhas addObject:[NSString stringWithFormat:@"  -- faixa %02ld: sem WAV, não sai.", numero]];
            continue;
        }
        NSString *titulo = ZPOuNada(mt[@"title"]) ?: ZPOuNada(mt[@"recording"][@"title"]) ?: [NSString stringWithFormat:@"Faixa %02ld", numero];
        long numeroNoDisco = [ZPOuNada(mt[@"position"]) longValue] ?: numero;
        double sonoridade = ZPSonoridade(f[@"blocos"]);
        double ganho = ZPGanhoDoReplayGain(sonoridade, [f[@"pico"] doubleValue]);
        NSMutableArray<NSArray<NSString *> *> *et = [NSMutableArray array];
        void (^por)(NSString *, id) = ^(NSString *chave, id v) {
            NSString *s = [ZPOuNada(v) description];
            if (s.length) [et addObject:@[ chave, s ]];
        };
        NSString *creditado = ZPCreditoDoMusicBrainz(ZPOuNada(mt[@"artist-credit"]) ?: ZPOuNada(mt[@"recording"][@"artist-credit"]));
        por(@"ARTIST", creditado ?: artistaDoAlbum);
        por(@"ALBUMARTIST", artistaDoAlbum);
        por(@"ALBUM", nomeDoAlbum);
        por(@"DATE", ano);
        por(@"GENRE", genero);
        por(@"TITLE", titulo);
        por(@"TRACKNUMBER", [NSString stringWithFormat:@"%02ld", numeroNoDisco]);
        por(@"TRACKTOTAL", [NSString stringWithFormat:@"%02ld", total]);
        por(@"DISCNUMBER", @(posicao));
        por(@"DISCTOTAL", @(discos));
        por(@"LABEL", editora);
        por(@"CATALOGNUMBER", catalogo);
        NSArray *isrcs = ZPOuNada(mt[@"recording"][@"isrcs"]);
        por(@"ISRC", isrcs.count ? isrcs[0] : nil);
        por(@"BARCODE", edicao[@"barcode"]);
        por(@"CDDB", cddb);
        por(@"MUSICBRAINZ_DISCID", discid);
        por(@"MUSICBRAINZ_ALBUMID", edicao[@"id"]);
        por(@"MUSICBRAINZ_RELEASEGROUPID", grupo);
        por(@"MUSICBRAINZ_TRACKID", mt[@"recording"][@"id"]);
        por(@"MUSICBRAINZ_RELEASETRACKID", mt[@"id"]);
        if (sonoridade > kZPSemSonoridade) {
            por(@"REPLAYGAIN_TRACK_GAIN", [NSString stringWithFormat:@"%.2f dB", ganho]);
            por(@"REPLAYGAIN_TRACK_PEAK", [NSString stringWithFormat:@"%.8f", [f[@"pico"] doubleValue]]);
        }
        if (sonoridadeDoAlbum > kZPSemSonoridade && !jaTinha) {
            por(@"REPLAYGAIN_ALBUM_GAIN", [NSString stringWithFormat:@"%.2f dB", ganhoDoAlbum]);
            por(@"REPLAYGAIN_ALBUM_PEAK", [NSString stringWithFormat:@"%.8f", picoDoAlbum]);
        }

        NSString *base = [NSString stringWithFormat:@"%02ld %@", numeroNoDisco, ZPNomeDeFicheiro(titulo)];
        NSString *caminho = [pastaDoDisco stringByAppendingPathComponent:[base stringByAppendingPathExtension:@"flac"]];
        for (int n = 2; [[NSFileManager defaultManager] fileExistsAtPath:caminho]; ++n) {
            caminho = [pastaDoDisco stringByAppendingPathComponent:[NSString stringWithFormat:@"%@ (%d).flac", base, n]];
        }
        long long W = larguras[k];
        uint32_t *x = malloc(sizeof(uint32_t) * (size_t)W);
        float *buf = malloc(sizeof(float) * 2 * (size_t)W);
        ZPLerDoDisco(audios, palavras, tramas, inicios, nf, inicios[k] + desvio, W, x);
        ZPPalavrasParaFloat(x, W, buf);
        free(x);
        ZPGravacao g = { buf, W, 44100.0 };
        NSString *falha = nil;
        BOOL bem = ZPEscreverFLAC(caminho, &g, NULL, 0, 0, W, 16, et, capa, &falha);
        free(buf);
        if (bem) ++escritas;
        long c1 = [f[@"ar1"] longValue], c2 = [f[@"ar2"] longValue], c3 = [f[@"ctdb"] longValue];
        NSString *verificacao = [f[@"silencio"] boolValue] ? @"silêncio digital, nada a verificar"
                              : [NSString stringWithFormat:@"%@; %@%@",
                                 !somasAR ? @"sem AccurateRip"
                                 : !somasAR[k].count ? @"o AccurateRip não tem somas desta faixa"
                                 : (c1 && c2) ? [NSString stringWithFormat:@"AccurateRip, confiança %ld na v1 e %ld na v2", c1, c2]
                                 : c1 ? [NSString stringWithFormat:@"AccurateRip, confiança %ld na v1", c1]
                                 : c2 ? [NSString stringWithFormat:@"AccurateRip, confiança %ld só na v2", c2]
                                 : @"NÃO coincide com o AccurateRip",
                                 !somasCTDB ? @"sem CTDB"
                                 : c3 ? [NSString stringWithFormat:@"CTDB, confiança %ld", c3]
                                 : @"NÃO coincide com o CTDB",
                                 (c1 || c2 || c3) || (!somasAR && !somasCTDB) ? @"" : @" ❗"];
        NSString *ganhoDaFaixa = sonoridade > kZPSemSonoridade ? [NSString stringWithFormat:@"%+.2f dB", ganho] : @"sem ReplayGain de faixa";
        [linhas addObject:[NSString stringWithFormat:@"  %@  %@; %@; %@%@", caminho.lastPathComponent, ZPTempo(W, 44100.0),
                           verificacao, ganhoDaFaixa, bem ? @"" : [NSString stringWithFormat:@"  — FALHOU: %@", falha]]];
    }

    // A zona antes da faixa 1, se o disco a tiver e não for silêncio: às vezes
    // esconde uma faixa. Vai como «00», tal como o leitor a deu.
    const uint32_t *antes = NULL;
    long long nAntes = 0;
    NSData *dAntes = ZPAudioDoWAV([pastaDosWAV URLByAppendingPathComponent:@"faixa00.wav"], &antes, &nAntes);
    BOOL comSomAntes = NO;
    for (long long i = 0; dAntes && i < nAntes && !comSomAntes; ++i) if (antes[i]) comSomAntes = YES;
    if (comSomAntes) {
        float *buf = malloc(sizeof(float) * 2 * (size_t)nAntes);
        ZPPalavrasParaFloat(antes, nAntes, buf);
        ZPGravacao g = { buf, nAntes, 44100.0 };
        NSString *caminho = [pastaDoDisco stringByAppendingPathComponent:@"00 Antes da faixa 1.flac"];
        NSArray *et = @[ @[ @"ARTIST", artistaDoAlbum ], @[ @"ALBUMARTIST", artistaDoAlbum ], @[ @"ALBUM", nomeDoAlbum ],
                         @[ @"TITLE", @"Antes da faixa 1" ], @[ @"TRACKNUMBER", @"00" ], @[ @"CDDB", cddb ] ];
        NSString *falha = nil;
        BOOL bem = ZPEscreverFLAC(caminho, &g, NULL, 0, 0, nAntes, 16, et, capa, &falha);
        free(buf);
        [linhas insertObject:[NSString stringWithFormat:@"  %@  %@; tem som: talvez uma faixa escondida; sem correcção do desvio nem verificação%@",
                              caminho.lastPathComponent, ZPTempo(nAntes, 44100.0), bem ? @"" : [NSString stringWithFormat:@"  — FALHOU: %@", falha]]
                     atIndex:0];
    }
    libertar();

    // 7. O relatório.
    NSString *ar, *ctdb;
    if (!somasAR) {
        ar = arRespondeu ? @"AccurateRip: o disco não está na base."
                         : @"AccurateRip: não respondeu.";
    } else {
        ar = [NSString stringWithFormat:@"AccurateRip: %lu de %lu faixas coincidem%@%@.", (unsigned long)peloAR, (unsigned long)comAR,
              confianca ? [NSString stringWithFormat:@" (confiança até %ld)", confianca] : @"",
              mudas ? [NSString stringWithFormat:@"; mais %lu de silêncio digital", (unsigned long)mudas] : @""];
    }
    if (!somasCTDB) {
        ctdb = ctdbRespondeu ? @"CTDB: o disco não está na base."
                             : @"CTDB: não respondeu.";
    } else {
        ctdb = [NSString stringWithFormat:@"CTDB: %lu de %lu faixas coincidem%@.", (unsigned long)peloCTDB, (unsigned long)comCTDB,
                confiancaCTDB ? [NSString stringWithFormat:@" (confiança até %ld)", confiancaCTDB] : @""];
    }
    NSString *verificacaoDoDisco = !somasAR && !somasCTDB
        ? @"Verificação: nem o AccurateRip nem o CTDB têm o disco; nada verificado."
        : [NSString stringWithFormat:@"Verificação: %lu de %lu faixas coincidem com o AccurateRip ou com o CTDB.",
           (unsigned long)verificadas, (unsigned long)comAlguma];
    NSString *notaDoDesvio = [NSString stringWithFormat:@"Desvio de leitura do leitor%@: %+lld amostras, %@.",
                              leitor.length ? [NSString stringWithFormat:@" (%@)", leitor] : @"", desvio, deOnde];
    NSString *notaDoGanho = jaTinha
        ? @"ReplayGain de álbum não escrito: a pasta já tinha FLAC; corre «rsgain easy -p zp» na pasta depois de as juntar"
        : sonoridadeDoAlbum > kZPSemSonoridade ? [NSString stringWithFormat:@"ReplayGain do álbum %+.2f dB, pico verdadeiro %.6f", ganhoDoAlbum, picoDoAlbum]
        : @"Sem ReplayGain de álbum (silêncio)";
    [rel addObject:[NSString stringWithFormat:@"%@ — %@: %lu de %lu faixas, 16 bits, verificadas %lu de %lu (AccurateRip %lu de %lu, CTDB %lu de %lu)%@",
                    artistaDoAlbum, nomeDoAlbum, (unsigned long)escritas, (unsigned long)nf, (unsigned long)verificadas, (unsigned long)comAlguma,
                    (unsigned long)peloAR, (unsigned long)comAR, (unsigned long)peloCTDB, (unsigned long)comCTDB,
                    disco[@"perda"] ? [NSString stringWithFormat:@", %@", disco[@"perda"]] : @""]];
    [rel addObject:@""];
    [rel addObject:[NSString stringWithFormat:@"CD: CDDB %@, MusicBrainz %@.", cddb, discid ?: @"(sem identificador)"]];
    [rel addObject:comNomes && edicao[@"_doMusica"]
        ? [NSString stringWithFormat:@"Edição: nenhuma no MusicBrainz%@; nomes do Música (Gracenote), em maiúsculas de título: rever à mão.",
           disco[@"edicaoSemResposta"] ? [NSString stringWithFormat:@" (escolhida %@, mas não a deu)", disco[@"edicaoSemResposta"]] : @""]
        : comNomes
        ? [NSString stringWithFormat:@"Edição: %@%@%@%@%@, disco %ld de %ld.", edicao[@"id"],
           ZPOuNada(edicao[@"country"]) ? [@", " stringByAppendingString:edicao[@"country"]] : @"",
           ZPOuNada(edicao[@"date"]) ? [@", " stringByAppendingString:edicao[@"date"]] : @"",
           editora ? [@", " stringByAppendingString:editora] : @"", catalogo ? [@" " stringByAppendingString:catalogo] : @"",
           posicao, discos]
        : disco[@"edicaoSemResposta"]
        ? [NSString stringWithFormat:@"Edição: %@, escolhida, mas o MusicBrainz não a deu; nomes por pôr.", disco[@"edicaoSemResposta"]]
        : @"Edição: nenhuma (o MusicBrainz não conhece o disco, ou não se escolheu); nomes por pôr."];
    [rel addObject:[NSString stringWithFormat:@"Catálogo da Apple: %@.", albumDoCatalogo
                    ? [NSString stringWithFormat:@"%@ (loja %@), género %@", albumDoCatalogo[@"collectionId"], albumDoCatalogo[@"loja"], genero ?: @"nenhum"]
                    : @"não encontrado; sem GENRE"]];
    if (disco[@"extraccao"]) [rel addObject:disco[@"extraccao"]];
    [rel addObject:notaDoDesvio];
    [rel addObject:verificacaoDoDisco];
    [rel addObject:ar];
    [rel addObject:ctdb];
    [rel addObject:[NSString stringWithFormat:@"%@.%@", notaDoGanho, notaDaCapa]];
    if (notasDosWAV.count) { [rel addObject:@"Os WAV:"]; [rel addObjectsFromArray:notasDosWAV]; }
    [rel addObjectsFromArray:linhas];
    if (erudita) [rel addObject:@"Erudita: os compositores e intérpretes vêm do MusicBrainz e têm de ser revistos (convenção da fonoteca)."];
    NSString *doRiporinador = [NSString stringWithContentsOfURL:[pastaDosWAV URLByAppendingPathComponent:@"riporinador.txt"]
                                                       encoding:NSUTF8StringEncoding error:NULL];
    if (doRiporinador.length) {
        [rel addObject:@""];
        [rel addObject:@"Relatório do riporinador:"];
        [rel addObject:doRiporinador];
    }
    NSString *relatorio = [[rel componentsJoinedByString:@"\n"] stringByAppendingString:@"\n"];
    NSURL *destino = [NSURL fileURLWithPath:[pastaDoDisco stringByAppendingPathComponent:@"Processamento.txt"]];
    for (int n = 2; [[NSFileManager defaultManager] fileExistsAtPath:destino.path]; ++n) {
        destino = [NSURL fileURLWithPath:[pastaDoDisco stringByAppendingPathComponent:[NSString stringWithFormat:@"Processamento (%d).txt", n]]];
    }
    [relatorio writeToURL:destino atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    if (pastasEscritas) *pastasEscritas = escritas ? @[ pasta ] : @[];
    return relatorio;
}

void ZPProcessarCD(NSURL *pastaDosWAV, NSDictionary *disco, NSDictionary *edicao,
                   void (^concluido)(NSArray<NSURL *> *pastas, NSString *relatorio)) {
    dispatch_async(ZPFilaDoProcessamento(), ^{
        @autoreleasepool {
            NSArray<NSURL *> *pastas = nil;
            NSString *relatorio = ZPProcessarCDAgora(pastaDosWAV, disco, edicao, [NSURL fileURLWithPath:@"/var/tmp" isDirectory:YES], &pastas);
            NSLog(@"[CD] %@", relatorio);
            if (concluido) {
                dispatch_async(dispatch_get_main_queue(), ^{ concluido(pastas, relatorio); });
            }
        }
    });
}

#pragma mark - Verificação da fonoteca pelo AccurateRip

// Um FLAC de 16 bits, 44,1 kHz e estéreo como palavras do AccurateRip, até
// `maximo` tramas (o descodificador pára aí: o princípio da faixa seguinte lê-se
// sem a descodificar toda).
typedef struct { uint32_t *x; long long n, cap, maximo; BOOL mau; } ZPLeituraDoFLAC;

static FLAC__StreamDecoderWriteStatus ZPEscreverDoFLAC(const FLAC__StreamDecoder *d, const FLAC__Frame *f,
                                                       const FLAC__int32 *const buf[], void *dados) {
    ZPLeituraDoFLAC *l = dados;
    if (f->header.channels != 2 || f->header.bits_per_sample != 16) { l->mau = YES; return FLAC__STREAM_DECODER_WRITE_STATUS_ABORT; }
    long long m = MIN((long long)f->header.blocksize, l->maximo - l->n);
    if (l->n + m > l->cap) {
        l->cap = MAX(l->cap * 2, l->n + m);
        l->x = realloc(l->x, sizeof(uint32_t) * (size_t)l->cap);
    }
    for (long long i = 0; i < m; ++i) {
        l->x[l->n + i] = (uint32_t)(uint16_t)(int16_t)buf[0][i] | (uint32_t)(uint16_t)(int16_t)buf[1][i] << 16;
    }
    l->n += m;
    return l->n >= l->maximo ? FLAC__STREAM_DECODER_WRITE_STATUS_ABORT : FLAC__STREAM_DECODER_WRITE_STATUS_CONTINUE;
}

static void ZPErroDoFLAC(const FLAC__StreamDecoder *d, FLAC__StreamDecoderErrorStatus e, void *dados) {
    ((ZPLeituraDoFLAC *)dados)->mau = YES;
}

static uint32_t *ZPPalavrasDoFLAC(NSURL *url, long long esperadas, long long maximo, long long *n) {
    *n = 0;
    ZPLeituraDoFLAC l = { NULL, 0, MIN(MAX(esperadas, 4096LL), maximo), maximo, NO };
    l.x = malloc(sizeof(uint32_t) * (size_t)l.cap);
    FLAC__StreamDecoder *d = FLAC__stream_decoder_new();
    BOOL ok = d && FLAC__stream_decoder_init_file(d, url.path.fileSystemRepresentation, ZPEscreverDoFLAC, NULL,
                                                  ZPErroDoFLAC, &l) == FLAC__STREAM_DECODER_INIT_STATUS_OK;
    if (ok) FLAC__stream_decoder_process_until_end_of_stream(d);
    if (d) { FLAC__stream_decoder_finish(d); FLAC__stream_decoder_delete(d); }
    if (!ok || l.mau) { free(l.x); return NULL; }
    *n = l.n;
    return l.x;
}

static long ZPCDDBDoTOC(NSArray<NSNumber *> *o, long fim) {
    int digitos = 0;
    for (NSNumber *x in o) digitos += ZPSomaDosDigitos(x.longValue / 75);
    return (long)((uint32_t)(digitos % 255) << 24 | (uint32_t)(fim / 75 - o[0].longValue / 75) << 8 | (uint32_t)o.count);
}

// O TOC de um disco de que se têm as faixas inteiras, pela ordem: os
// deslocamentos (com os 150) e o fim. As durações dão as diferenças; falta o
// princípio. Primeiro o normal, a faixa 1 aos 150, que tem de dar o CDDB da
// etiqueta (754 das 1173 pastas da fonoteca em 2026-12-01). Senão, o disc ID do
// MusicBrainz, se o FLAC o tiver, ou a procura aproximada pelo TOC: serve o
// disco que tiver as mesmas durações e dê o CDDB (quase sempre a faixa 1 começa
// mais tarde, com um pregap que o abcde não guardou). nil se nada servir; em
// `semResposta`, se o MusicBrainz não respondeu.
static NSArray<NSNumber *> *ZPTOCDasDuracoes(NSArray<NSNumber *> *sectores, long cddb, NSString *discid, BOOL *semResposta) {
    const NSUInteger n = sectores.count;
    NSMutableArray<NSNumber *> *o = [NSMutableArray arrayWithObject:@150];
    for (NSUInteger k = 0; k + 1 < n; ++k) [o addObject:@(o[k].longValue + sectores[k].longValue)];
    long fim = o[n-1].longValue + sectores[n-1].longValue;
    if (ZPCDDBDoTOC(o, fim) == cddb) return [o arrayByAddingObject:@(fim)];
    // As mesmas durações, desde a faixa 1, e o CDDB.
    NSArray<NSNumber *> *(^serve)(NSArray *, id) = ^NSArray<NSNumber *> *(NSArray *offs, id sectors) {
        if (![offs isKindOfClass:[NSArray class]] || offs.count != n || ![sectors isKindOfClass:[NSNumber class]]) return nil;
        for (NSUInteger k = 0; k < n; ++k) {
            long seguinte = k + 1 < n ? [offs[k+1] longValue] : [sectors longValue];
            if (seguinte - [offs[k] longValue] != sectores[k].longValue) return nil;
        }
        if (ZPCDDBDoTOC(offs, [sectors longValue]) != cddb) return nil;
        return [offs arrayByAddingObject:sectors];
    };
    // Um pedido por segundo ao MusicBrainz, como ele pede.
    static NSDate *ultimo = nil;
    void (^esperarAVez)(void) = ^{
        @synchronized ([NSNull null]) {
            NSTimeInterval falta = ultimo ? 1.1 + ultimo.timeIntervalSinceNow : 0;
            if (falta > 0) [NSThread sleepForTimeInterval:falta];
            ultimo = [NSDate date];
        }
    };
    BOOL respondeu = NO;
    if (discid.length) {
        esperarAVez();
        NSDictionary *r = ZPPedirJSON(ZPEndereco([@"https://musicbrainz.org/ws/2/discid/" stringByAppendingString:discid],
                                                 @{ @"fmt": @"json", @"cdstubs": @"no" }), &respondeu);
        if (!respondeu) *semResposta = YES;
        if ([r isKindOfClass:[NSDictionary class]]) {
            NSArray *t = serve(r[@"offsets"], r[@"sectors"]);
            if (t) return t;
        }
    }
    NSMutableArray *partes = [NSMutableArray arrayWithObjects:@"1", @(n).stringValue, @(fim).stringValue, nil];
    for (NSNumber *x in o) [partes addObject:x.stringValue];
    esperarAVez();
    NSDictionary *r = ZPPedirJSON(ZPEndereco(@"https://musicbrainz.org/ws/2/discid/-",
                                             @{ @"toc": [partes componentsJoinedByString:@"+"], @"fmt": @"json",
                                                @"cdstubs": @"no" }), &respondeu);   // os discos já vêm, com os TOC
    if (!respondeu) { *semResposta = YES; return nil; }
    for (NSDictionary *e in [r isKindOfClass:[NSDictionary class]] && [r[@"releases"] isKindOfClass:[NSArray class]] ? r[@"releases"] : @[]) {
        for (NSDictionary *m in [e isKindOfClass:[NSDictionary class]] ? e[@"media"] : nil) {
            for (NSDictionary *dc in [m isKindOfClass:[NSDictionary class]] ? m[@"discs"] : nil) {
                if (![dc isKindOfClass:[NSDictionary class]]) continue;
                NSArray *t = serve(dc[@"offsets"], dc[@"sectors"]);
                if (t) return t;
            }
        }
    }
    return nil;
}

static NSDictionary<NSString *, NSString *> *ZPEtiquetasDoFLAC(NSURL *url) {
    NSMutableDictionary<NSString *, NSString *> *e = [NSMutableDictionary dictionary];
    FLAC__StreamMetadata *b = NULL;
    if (!FLAC__metadata_get_tags(url.path.fileSystemRepresentation, &b) || !b) return e;
    for (FLAC__uint32 i = 0; i < b->data.vorbis_comment.num_comments; ++i) {
        FLAC__StreamMetadata_VorbisComment_Entry c = b->data.vorbis_comment.comments[i];
        NSString *s = [[NSString alloc] initWithBytes:c.entry length:c.length encoding:NSUTF8StringEncoding];
        NSRange igual = [s rangeOfString:@"="];
        if (igual.location == NSNotFound) continue;
        NSString *k = [s substringToIndex:igual.location].uppercaseString;
        if (!e[k]) e[k] = [s substringFromIndex:NSMaxRange(igual)];
    }
    FLAC__metadata_object_delete(b);
    return e;
}

// Compara um disco inteiro, os FLAC das faixas 1…N encostados, com o que o
// AccurateRip e o CTDB têm do TOC (`offsets`, com os 150, e `fim`): um só
// desvio para o disco todo. Devolve «resultado» (uma entrada por ficheiro),
// «linha» (para o registo) e «coincidem»; nil se um FLAC não se leu inteiro.
// Numa gravação do Música não há «❗»: a Apple pode ter outro master.
static NSDictionary *ZPCompararDisco(NSArray<NSDictionary *> *faixas, NSArray<NSNumber *> *offsets, long fim,
                                     NSArray<NSDictionary<NSNumber *, NSNumber *> *> *somasAR,
                                     NSArray<NSDictionary<NSNumber *, NSNumber *> *> *somasCTDB,
                                     NSString *cddb, NSString *nome, BOOL gravacao) {
    const NSUInteger nf = faixas.count;
    const long long M = kZPDesvioMaximoDoLeitor, janela = 2 * M + 1;
    NSString *textoDoTOC = [[offsets arrayByAddingObject:@(fim)] componentsJoinedByString:@" "];
    NSMutableArray<NSDictionary *> *resultado = [NSMutableArray array];
    const long long tramasDoDisco = (fim - offsets[0].longLongValue) * kZPSectorAR;
    // Faixa a faixa, com as pontas das vizinhas (o desvio desliza para
    // elas): por desvio, as confianças v1 e v2, e a do CTDB.
    NSMutableArray<NSDictionary<NSNumber *, NSArray<NSNumber *> *> *> *porFaixa = [NSMutableArray array];
    NSMutableArray<NSDictionary<NSNumber *, NSNumber *> *> *porFaixaCTDB = [NSMutableArray array];
    NSMutableArray<NSNumber *> *mudas = [NSMutableArray array];
    NSMutableDictionary<NSNumber *, NSNumber *> *peso = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSNumber *, NSMutableIndexSet *> *faixasEm = [NSMutableDictionary dictionary];
    // Os ficheiros encostados são o disco: cada faixa do TOC lê-se daí, com
    // as margens (zeros antes da 1 e depois da última).
    long long *comeca = malloc(sizeof(long long) * (nf + 1));
    uint32_t **abertos = calloc(nf, sizeof(uint32_t *));
    comeca[0] = 0;
    for (NSUInteger i = 0; i < nf; ++i) comeca[i + 1] = comeca[i] + [faixas[i][@"tramas"] longLongValue];
    uint32_t *somas = malloc(sizeof(uint32_t) * (size_t)janela);
    BOOL leu = YES;
    for (NSUInteger k = 0; k < nf && leu; ++k) {
        const long long principio = (offsets[k].longLongValue - offsets[0].longLongValue) * kZPSectorAR;
        const long long W = ((k + 1 < nf ? offsets[k+1].longLongValue : fim) - offsets[k].longLongValue) * kZPSectorAR;
        const long long de0 = principio - kZPMargem, ate0 = principio + W + kZPMargem;
        uint32_t *x = calloc((size_t)(W + 2 * kZPMargem + 1), sizeof(uint32_t));
        for (NSUInteger i = 0; i < nf && leu; ++i) {
            if (comeca[i + 1] <= de0) { free(abertos[i]); abertos[i] = NULL; continue; }
            if (comeca[i] >= ate0) break;
            const long long tramas = comeca[i + 1] - comeca[i];
            if (!abertos[i]) {
                long long n = 0;
                abertos[i] = ZPPalavrasDoFLAC(faixas[i][@"url"], tramas, tramas, &n);
                if (!abertos[i] || n != tramas) { leu = NO; break; }
            }
            const long long d = MAX(comeca[i], de0), a = MIN(comeca[i + 1], ate0);
            memcpy(x + (d - de0), abertos[i] + (d - comeca[i]), sizeof(uint32_t) * (size_t)(a - d));
        }
        if (!leu) { free(x); break; }
        BOOL muda = YES;
        for (long long i = 0; i < W && muda; ++i) if (x[kZPMargem + i]) muda = NO;
        [mudas addObject:@(muda)];
        NSMutableDictionary<NSNumber *, NSArray<NSNumber *> *> *daqui = [NSMutableDictionary dictionary];
        NSMutableDictionary<NSNumber *, NSNumber *> *daquiCTDB = [NSMutableDictionary dictionary];
        NSDictionary<NSNumber *, NSNumber *> *alvo = somasAR[k], *alvoCTDB = somasCTDB[k];
        const BOOL primeira = k == 0, ultima = k + 1 == nf;
        long long de = 0, menos = 0;
        ZPJanelaDoCTDB(primeira, ultima, tramasDoDisco, &de, &menos);
        if (alvoCTDB.count && !muda && W - de - menos > 0) {
            ZPCRCsDasPalavras(x, kZPMargem - M + de, W - de - menos, janela, somas);
            for (long long s = 0; s < janela; ++s) {
                NSNumber *conf = alvoCTDB[@(somas[s])];
                if (conf && !ZPCRCDeSilencio(somas[s], W - de - menos)) daquiCTDB[@(s - M)] = conf;
            }
        }
        if (alvo.count && !muda) {
            ZPSomasDaFaixaARDasPalavras(x, kZPMargem - M, W, primeira, ultima, janela, somas);
            for (long long s = 0; s < janela; ++s) {
                NSNumber *c1 = alvo[@(somas[s])];
                if (!c1) continue;
                NSNumber *c2 = alvo[@(ZPSomaV2DasPalavras(x, kZPMargem + s - M, W, primeira, ultima))];
                daqui[@(s - M)] = @[ c1, c2 ?: @0 ];
            }
            if (!daqui.count) {
                ZPProcurarPelaV2(x, kZPMargem - M, W, primeira, ultima, janela, alvo, ^(long long s, long conf) {
                    daqui[@(s - M)] = @[ @0, @(conf) ];
                });
            }
        }
        free(x);
        for (NSNumber *o in daqui) {
            peso[o] = @([peso[o] longValue] + MAX([daqui[o][0] longValue], [daqui[o][1] longValue]));
            if (!faixasEm[o]) faixasEm[o] = [NSMutableIndexSet indexSet];
            [faixasEm[o] addIndex:k];
        }
        for (NSNumber *o in daquiCTDB) {
            peso[o] = @([peso[o] longValue] + daquiCTDB[o].longValue);
            if (!faixasEm[o]) faixasEm[o] = [NSMutableIndexSet indexSet];
            [faixasEm[o] addIndex:k];
        }
        [porFaixa addObject:daqui];
        [porFaixaCTDB addObject:daquiCTDB];
    }
    for (NSUInteger i = 0; i < nf; ++i) free(abertos[i]);
    free(abertos); free(comeca); free(somas);
    if (!leu) return nil;
    // O desvio: o que verifica mais faixas, por uma base ou pela outra; no
    // empate, o de mais confiança.
    NSNumber *melhor = nil;
    for (NSNumber *o in peso) {
        NSUInteger a = faixasEm[o].count, b = melhor ? faixasEm[melhor].count : 0;
        if (!melhor || a > b || (a == b && peso[o].longValue > peso[melhor].longValue)) melhor = o;
    }
    NSUInteger coincidem = 0, naoCoincidem = 0, peloAR = 0, peloCTDB = 0;
    long confianca = 0, confiancaCTDB = 0;
    for (NSUInteger k = 0; k < nf; ++k) {
        const BOOL muda = [mudas[k] boolValue];
        NSArray<NSNumber *> *c = melhor ? porFaixa[k][melhor] : nil;
        NSNumber *c3 = melhor ? porFaixaCTDB[k][melhor] : nil;
        NSString *estado = !somasAR ? @"sem-disco" : muda ? @"silencio" : c ? @"coincide" : @"nao-coincide";
        NSString *estadoCTDB = !somasCTDB ? @"sem-disco" : muda ? @"silencio" : c3 ? @"coincide" : @"nao-coincide";
        if (c) { ++peloAR; confianca = MAX(confianca, MAX(c[0].longValue, c[1].longValue)); }
        if (c3) { ++peloCTDB; confiancaCTDB = MAX(confiancaCTDB, c3.longValue); }
        if (c || c3) ++coincidem;
        else if (!muda) ++naoCoincidem;
        NSMutableDictionary *r = [@{ @"md5": faixas[k][@"md5"], @"cddb": cddb, @"toc": textoDoTOC, @"faixa": faixas[k][@"numero"],
                                     @"estado": estado, @"estadoCTDB": estadoCTDB } mutableCopy];
        if (melhor) r[@"desvio"] = melhor;
        if (c) { r[@"v1"] = c[0]; r[@"v2"] = c[1]; }
        if (c3) r[@"ctdb"] = c3;
        [resultado addObject:r];
    }
    NSString *linha = [NSString stringWithFormat:@"%@ (%@CDDB %@): %lu de %lu faixas coincidem%@ (AccurateRip %@, CTDB %@).", nome,
                       gravacao ? @"gravação, pelas durações, " : @"", cddb,
                       (unsigned long)coincidem, (unsigned long)(coincidem + naoCoincidem),
                       melhor ? [NSString stringWithFormat:@" a %+lld amostras", melhor.longLongValue] : @"",
                       !somasAR ? @"sem o disco" : [NSString stringWithFormat:@"%lu%@", (unsigned long)peloAR,
                                                    confianca ? [NSString stringWithFormat:@", confiança até %ld", confianca] : @""],
                       !somasCTDB ? @"sem o disco" : [NSString stringWithFormat:@"%lu%@", (unsigned long)peloCTDB,
                                                      confiancaCTDB ? [NSString stringWithFormat:@", confiança até %ld", confiancaCTDB] : @""]];
    if (coincidem && naoCoincidem && !gravacao) linha = [@"❗ " stringByAppendingString:linha];
    return @{ @"resultado": resultado, @"linha": linha, @"coincidem": @(coincidem) };
}

// O mesmo pelos TOC que as durações dão: o melhor deles, ou nil se nenhuma das
// bases tiver o disco. Sem as faixas 1…N seguidas não há disco. O CDDB é o da
// etiqueta (`cddb`) ou, se não a houver, o do TOC. `respondeu` e `leu` a NO se
// uma base não respondeu ou um FLAC não se leu.
static NSDictionary *ZPCompararPelasDuracoes(NSArray<NSDictionary *> *faixas, NSString *cddb, NSString *nome, BOOL gravacao,
                                             BOOL *respondeu, BOOL *leu) {
    *respondeu = *leu = YES;
    NSMutableArray<NSNumber *> *sectores = [NSMutableArray array];
    for (NSUInteger k = 0; k < faixas.count; ++k) {
        if ([faixas[k][@"numero"] integerValue] != (NSInteger)k + 1) return nil;
        [sectores addObject:@([faixas[k][@"tramas"] doubleValue] / kZPSectorAR)];
    }
    NSDictionary *melhor = nil;
    for (NSDictionary *d in ZPDiscosPelasDuracoes(sectores, respondeu)) {
        BOOL temAR = NO, temCTDB = NO;
        for (NSDictionary *x in d[@"somas"]) if (x.count) temAR = YES;
        for (NSDictionary *x in d[@"ctdb"]) if (x.count) temCTDB = YES;
        NSDictionary *r = ZPCompararDisco(faixas, d[@"offsets"], [d[@"fim"] longValue], temAR ? d[@"somas"] : nil, temCTDB ? d[@"ctdb"] : nil,
                                          cddb ?: [NSString stringWithFormat:@"%08lx", ZPCDDBDoTOC(d[@"offsets"], [d[@"fim"] longValue])], nome, gravacao);
        if (!r) { *leu = NO; return nil; }
        if (!melhor || [r[@"coincidem"] longValue] > [melhor[@"coincidem"] longValue]) melhor = r;
    }
    return melhor;
}

// As faixas gravadas do Música (com APPLE_MUSICA). Primeiro pelas durações, que
// não precisam do MusicBrainz (ZPCompararPelasDuracoes); se não coincidirem
// todas, pelos CD do grupo de edições, e fica o que verificar mais. Não têm CDDB nem TOC, mas o
// processamento cortou as que coincidem com o CD na fronteira exacta dele, e
// uma faixa exacta é exacta venha de onde vier (o Discovery dos Daft Punk, de
// 2026-12-12: o CD tem buracos no metal, e oito faixas da gravação coincidem
// com as duas bases). Por pasta, grupo de edições, disco e número de faixas,
// os TOC dos CD do grupo no MusicBrainz, como no processamento
// (ZPDiscosNoAccurateRip). Cada ficheiro é a faixa da sua posição, se tiver as
// tramas dela, e as somas fazem-se sobre ele só, sem desvio. Fica o TOC que
// verifica mais faixas. Sem «❗»: as faixas que a Apple tem de outro master
// não coincidem, e isso não é defeito.
static void ZPVerificarGravacoes(NSDictionary<NSString *, NSArray<NSMutableDictionary *> *> *gravacoes, NSMutableArray<NSDictionary *> *resultado,
                                 NSMutableArray<NSString *> *linhas, BOOL *respondeu) {
    for (NSString *chave in gravacoes) {
        NSArray<NSString *> *partes = [chave componentsSeparatedByString:@"|"];
        NSString *nome = partes[0], *grupo = partes[1];
        long disco = partes[2].integerValue, total = partes[3].integerValue;
        NSArray<NSMutableDictionary *> *fs = [gravacoes[chave] sortedArrayUsingDescriptors:@[[NSSortDescriptor sortDescriptorWithKey:@"numero" ascending:YES]]];
        const NSUInteger nf = fs.count;
        if (total <= 0) total = (long)nf;
        BOOL basesResponderam = YES, leuTudo = YES;
        NSDictionary *dasDuracoes = total == (long)nf ? ZPCompararPelasDuracoes(fs, nil, nome, YES, &basesResponderam, &leuTudo) : nil;
        void (^ficaODasDuracoes)(void) = ^{
            [resultado addObjectsFromArray:dasDuracoes[@"resultado"]];
            [linhas addObject:dasDuracoes[@"linha"]];
        };
        if (!leuTudo) {
            for (NSDictionary *f in fs) [resultado addObject:@{ @"md5": f[@"md5"], @"faixa": f[@"numero"], @"estado": @"ilegivel" }];
            [linhas addObject:[NSString stringWithFormat:@"%@ (gravação): um FLAC não se leu inteiro.", nome]];
            continue;
        }
        const NSUInteger pelasDuracoes = [dasDuracoes[@"coincidem"] unsignedIntegerValue];
        if (dasDuracoes && pelasDuracoes == nf) { ficaODasDuracoes(); continue; }
        BOOL ok = YES;
        BOOL okNome = YES;
        if (!grupo.length) {
            NSDictionary<NSString *, NSString *> *e = ZPEtiquetasDoFLAC(fs[0][@"url"]);
            grupo = ZPGrupoPeloNome(e[@"ALBUMARTIST"] ?: e[@"ARTIST"], e[@"ALBUM"], &okNome);
        }
        NSArray<NSDictionary *> *tocs = ZPDiscosNoAccurateRip(grupo, disco, total, &ok);
        if (!basesResponderam || !okNome) ok = NO;
        if (!ok && pelasDuracoes) { ficaODasDuracoes(); continue; }
        if (ok && !tocs.count && dasDuracoes) { ficaODasDuracoes(); continue; }
        if (!ok) { *respondeu = NO; [linhas addObject:[NSString stringWithFormat:@"%@ (gravação): o MusicBrainz, o AccurateRip ou o CTDB não respondeu.", nome]]; continue; }
        if (!tocs.count) {
            for (NSDictionary *f in fs) [resultado addObject:@{ @"md5": f[@"md5"], @"faixa": f[@"numero"], @"estado": @"sem-disco", @"estadoCTDB": @"sem-disco" }];
            [linhas addObject:[NSString stringWithFormat:@"%@ (gravação): não encontrei o CD no AccurateRip nem no CTDB, nem pelas durações nem pelos que o MusicBrainz conhece.", nome]];
            continue;
        }
        const NSUInteger nt = tocs.count;
        // Por TOC e ficheiro: @[v1, v2, ctdb] (confianças, 0 sem coincidir), ou NSNull se não tem as tramas da faixa.
        NSMutableArray<NSMutableArray *> *achados = [NSMutableArray array];
        for (NSUInteger t = 0; t < nt; ++t) [achados addObject:[NSMutableArray array]];
        NSMutableArray<NSNumber *> *mudas = [NSMutableArray array];
        BOOL leu = YES;
        for (NSUInteger i = 0; i < nf && leu; ++i) {
            const long long n = [fs[i][@"tramas"] longLongValue];
            const long k = [fs[i][@"numero"] longValue] - 1;
            long long lido = 0;
            uint32_t *y = n > 0 ? ZPPalavrasDoFLAC(fs[i][@"url"], n, n, &lido) : NULL;
            if (!y || lido != n) { free(y); leu = NO; break; }
            uint32_t *x = calloc((size_t)n + 2, sizeof(uint32_t));   // as somas deslizantes espreitam uma trama além
            memcpy(x, y, sizeof(uint32_t) * (size_t)n);
            free(y);
            BOOL muda = YES;
            for (long long j = 0; j < n && muda; ++j) if (x[j]) muda = NO;
            [mudas addObject:@(muda)];
            for (NSUInteger t = 0; t < nt; ++t) {
                NSArray<NSNumber *> *o = tocs[t][@"offsets"];
                const long fim = [tocs[t][@"fim"] longValue];
                const long long W = ((k + 1 < (long)o.count ? o[k + 1].longValue : fim) - o[k].longValue) * kZPSectorAR;
                if (W != n || muda) { [achados[t] addObject:[NSNull null]]; continue; }
                const BOOL primeira = k == 0, ultima = k + 1 == (long)o.count;
                NSDictionary<NSNumber *, NSNumber *> *alvo = tocs[t][@"somas"][k], *alvoCTDB = tocs[t][@"ctdb"][k];
                long c1 = 0, c2 = 0, c3 = 0;
                if (alvo.count) {
                    uint32_t v1 = 0;
                    ZPSomasDaFaixaARDasPalavras(x, 0, W, primeira, ultima, 1, &v1);
                    c1 = [alvo[@(v1)] longValue];
                    c2 = [alvo[@(ZPSomaV2DasPalavras(x, 0, W, primeira, ultima))] longValue];
                }
                long long de = 0, menos = 0;
                ZPJanelaDoCTDB(primeira, ultima, (fim - o[0].longLongValue) * kZPSectorAR, &de, &menos);
                if (alvoCTDB.count && W - de - menos > 0) {
                    uint32_t crc = 0;
                    ZPCRCsDasPalavras(x, de, W - de - menos, 1, &crc);
                    if (!ZPCRCDeSilencio(crc, W - de - menos)) c3 = [alvoCTDB[@(crc)] longValue];
                }
                [achados[t] addObject:@[ @(c1), @(c2), @(c3) ]];
            }
            free(x);
        }
        if (!leu) {
            for (NSDictionary *f in fs) [resultado addObject:@{ @"md5": f[@"md5"], @"faixa": f[@"numero"], @"estado": @"ilegivel" }];
            [linhas addObject:[NSString stringWithFormat:@"%@ (gravação): um FLAC não se leu inteiro.", nome]];
            continue;
        }
        // O TOC que verifica mais faixas; no empate, o de mais confiança.
        NSUInteger melhor = 0, maisFaixas = 0; long maisPeso = -1;
        for (NSUInteger t = 0; t < nt; ++t) {
            NSUInteger faixas = 0; long peso = 0;
            for (id c in achados[t]) {
                if (c == [NSNull null]) continue;
                long m = MAX(MAX([c[0] longValue], [c[1] longValue]), [c[2] longValue]);
                if (m) { ++faixas; peso += m; }
            }
            if (faixas > maisFaixas || (faixas == maisFaixas && peso > maisPeso)) { melhor = t; maisFaixas = faixas; maisPeso = peso; }
        }
        if (dasDuracoes && pelasDuracoes >= maisFaixas) { ficaODasDuracoes(); continue; }
        NSDictionary *d = tocs[melhor];
        NSArray<NSNumber *> *o = d[@"offsets"];
        const long fim = [d[@"fim"] longValue];
        BOOL temAR = NO, temCTDB = NO;
        for (NSDictionary *x in d[@"somas"]) if (x.count) temAR = YES;
        for (NSDictionary *x in d[@"ctdb"]) if (x.count) temCTDB = YES;
        NSString *cddb = [NSString stringWithFormat:@"%08lx", ZPCDDBDoTOC(o, fim)];
        NSString *textoDoTOC = [[o arrayByAddingObject:@(fim)] componentsJoinedByString:@" "];
        NSUInteger coincidem = 0, peloAR = 0, peloCTDB = 0;
        long confianca = 0, confiancaCTDB = 0;
        for (NSUInteger i = 0; i < nf; ++i) {
            id c = achados[melhor][i];
            const BOOL muda = [mudas[i] boolValue];
            long c1 = c == [NSNull null] ? 0 : [c[0] longValue], c2 = c == [NSNull null] ? 0 : [c[1] longValue],
                 c3 = c == [NSNull null] ? 0 : [c[2] longValue];
            NSMutableDictionary *r = [@{ @"md5": fs[i][@"md5"], @"cddb": cddb, @"toc": textoDoTOC, @"faixa": fs[i][@"numero"],
                                         @"estado": !temAR ? @"sem-disco" : muda ? @"silencio" : (c1 || c2) ? @"coincide" : @"nao-coincide",
                                         @"estadoCTDB": !temCTDB ? @"sem-disco" : muda ? @"silencio" : c3 ? @"coincide" : @"nao-coincide" } mutableCopy];
            if (c1 || c2) { r[@"desvio"] = @0; r[@"v1"] = @(c1); r[@"v2"] = @(c2); ++peloAR; confianca = MAX(confianca, MAX(c1, c2)); }
            if (c3) { r[@"desvio"] = @0; r[@"ctdb"] = @(c3); ++peloCTDB; confiancaCTDB = MAX(confiancaCTDB, c3); }
            if (c1 || c2 || c3) ++coincidem;
            [resultado addObject:r];
        }
        [linhas addObject:[NSString stringWithFormat:@"%@ (gravação, CD %@ com CDDB %@): %lu de %lu faixas coincidem com o CD (AccurateRip %@, CTDB %@).",
                           nome, d[@"id"], cddb, (unsigned long)coincidem, (unsigned long)nf,
                           !temAR ? @"sem o disco" : [NSString stringWithFormat:@"%lu%@", (unsigned long)peloAR,
                                                      confianca ? [NSString stringWithFormat:@", confiança até %ld", confianca] : @""],
                           !temCTDB ? @"sem o disco" : [NSString stringWithFormat:@"%lu%@", (unsigned long)peloCTDB,
                                                        confiancaCTDB ? [NSString stringWithFormat:@", confiança até %ld", confiancaCTDB] : @""]]];
    }
}

static NSArray<NSDictionary *> *ZPVerificarPasta(NSArray<NSURL *> *flacs, NSArray<NSString *> **resumos, BOOL *respondeu) {
    *respondeu = YES;
    NSMutableArray<NSString *> *linhas = [NSMutableArray array];
    if (resumos) *resumos = linhas;
    NSMutableArray<NSDictionary *> *resultado = [NSMutableArray array];
    // Cada ficheiro: o MD5 do áudio (o da base), o formato, a duração e as etiquetas.
    NSMutableDictionary<NSString *, NSMutableArray<NSMutableDictionary *> *> *discos = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSMutableArray<NSMutableDictionary *> *> *gravacoes = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSMutableArray<NSMutableDictionary *> *> *semCDDB = [NSMutableDictionary dictionary];
    for (NSURL *u in flacs) {
        FLAC__StreamMetadata si;
        if (!FLAC__metadata_get_streaminfo(u.path.fileSystemRepresentation, &si)) continue;
        NSMutableString *md5 = [NSMutableString string];
        for (int i = 0; i < 16; ++i) [md5 appendFormat:@"%02x", si.data.stream_info.md5sum[i]];
        NSDictionary<NSString *, NSString *> *e = ZPEtiquetasDoFLAC(u);
        NSMutableDictionary *f = [@{ @"url": u, @"md5": md5, @"tramas": @(si.data.stream_info.total_samples),
                                     @"numero": @(e[@"TRACKNUMBER"].integerValue) } mutableCopy];
        BOOL cdda = si.data.stream_info.sample_rate == 44100 && si.data.stream_info.bits_per_sample == 16
                 && si.data.stream_info.channels == 2;
        NSString *cddb = e[@"CDDB"].lowercaseString;
        if (!cdda) { [resultado addObject:@{ @"md5": md5, @"estado": @"nao-cd", @"estadoCTDB": @"nao-cd" }]; continue; }
        if (e[@"APPLE_MUSICA"]) {
            // Gravada do Música: pelo grupo de edições, o disco e a posição.
            NSString *grupo = e[@"MUSICBRAINZ_RELEASEGROUPID"].lowercaseString;
            long disco = MAX(e[@"DISCNUMBER"].integerValue, 1), total = e[@"TRACKTOTAL"].integerValue;
            if (grupo.length != 36) grupo = @"";   // vai só pelas durações
            if ([f[@"numero"] longValue] <= 0 || (total > 0 && [f[@"numero"] longValue] > total)) {
                [resultado addObject:@{ @"md5": md5, @"estado": @"sem-toc", @"estadoCTDB": @"sem-disco" }];
                continue;
            }
            NSString *k = [NSString stringWithFormat:@"%@|%@|%ld|%ld", u.URLByDeletingLastPathComponent.path, grupo, disco, total];
            if (!gravacoes[k]) gravacoes[k] = [NSMutableArray array];
            [gravacoes[k] addObject:f];
            continue;
        }
        if (cddb.length != 8) {
            // Uma extracção sem o CDDB na etiqueta: por pasta e disco, só pelas durações.
            NSString *k = [NSString stringWithFormat:@"%@|%ld", u.URLByDeletingLastPathComponent.path, (long)MAX(e[@"DISCNUMBER"].integerValue, 1)];
            if (!semCDDB[k]) semCDDB[k] = [NSMutableArray array];
            [semCDDB[k] addObject:f];
            continue;
        }
        if (e[@"MUSICBRAINZ_DISCID"]) f[@"discid"] = e[@"MUSICBRAINZ_DISCID"];
        if (!discos[cddb]) discos[cddb] = [NSMutableArray array];
        [discos[cddb] addObject:f];
    }
    for (NSString *cddb in discos) {
        NSMutableArray<NSMutableDictionary *> *fs = discos[cddb];
        // A faixa «00» (o que estava antes da faixa 1) fica fora do TOC.
        NSMutableArray<NSMutableDictionary *> *faixas = [NSMutableArray array];
        for (NSMutableDictionary *f in fs) {
            if ([f[@"numero"] integerValue] == 0) [resultado addObject:@{ @"md5": f[@"md5"], @"estado": @"fora-do-toc" }];
            else [faixas addObject:f];
        }
        [faixas sortUsingDescriptors:@[[NSSortDescriptor sortDescriptorWithKey:@"numero" ascending:YES]]];
        const NSUInteger nf = faixas.count;
        void (^todas)(NSString *) = ^(NSString *estado) {
            for (NSDictionary *f in faixas) [resultado addObject:@{ @"md5": f[@"md5"], @"cddb": cddb, @"faixa": f[@"numero"], @"estado": estado }];
        };
        NSString *nome = [[faixas.firstObject[@"url"] URLByDeletingLastPathComponent] path] ?: @"?";
        // O TOC das durações, com a faixa 1 aos 150, se der o CDDB da etiqueta.
        // Senão, experimentam-se as mesmas durações na mesma, que o som é que
        // decide; e só depois se pergunta ao MusicBrainz.
        NSMutableArray<NSNumber *> *sectores = [NSMutableArray array];
        BOOL inteiro = nf > 0;
        for (NSUInteger k = 0; k < nf && inteiro; ++k) {
            long long t = [faixas[k][@"tramas"] longLongValue];
            if ([faixas[k][@"numero"] integerValue] != (NSInteger)k + 1 || t <= 0 || t % kZPSectorAR) inteiro = NO;
            else [sectores addObject:@(t / kZPSectorAR)];
        }
        const long cddbNumero = (long)strtoul(cddb.UTF8String, NULL, 16);
        NSMutableArray<NSNumber *> *toc150 = [NSMutableArray arrayWithObject:@150];
        for (NSNumber *x in sectores) [toc150 addObject:@(toc150.lastObject.longValue + x.longValue)];
        BOOL semResposta = NO;
        NSArray<NSNumber *> *toc = nil;
        if (inteiro && ZPCDDBDoTOC([toc150 subarrayWithRange:NSMakeRange(0, nf)], toc150.lastObject.longValue) == cddbNumero) {
            toc = toc150;
        } else {
            BOOL basesResponderam = YES, leu = YES;
            NSDictionary *r = ZPCompararPelasDuracoes(faixas, cddb, nome, NO, &basesResponderam, &leu);
            if (!leu) {
                todas(@"ilegivel");
                [linhas addObject:[NSString stringWithFormat:@"%@ (CDDB %@): um FLAC não se leu inteiro.", nome, cddb]];
                continue;
            }
            if ([r[@"coincidem"] longValue] > 0) {
                [resultado addObjectsFromArray:r[@"resultado"]];
                [linhas addObject:r[@"linha"]];
                continue;
            }
            if (!basesResponderam) semResposta = YES;
            if (inteiro) toc = ZPTOCDasDuracoes(sectores, cddbNumero, faixas.firstObject[@"discid"], &semResposta);
        }
        if (!toc) {
            if (semResposta) { *respondeu = NO; [linhas addObject:[NSString stringWithFormat:@"%@: o MusicBrainz, o AccurateRip ou o CTDB não respondeu.", nome]]; continue; }
            // «sem-disco» no CTDB: volta a tentar-se ao fim de 60 dias.
            for (NSDictionary *f in faixas) [resultado addObject:@{ @"md5": f[@"md5"], @"cddb": cddb, @"faixa": f[@"numero"], @"estado": @"sem-toc", @"estadoCTDB": @"sem-disco" }];
            [linhas addObject:[NSString stringWithFormat:@"%@ (CDDB %@): %@; sem TOC.", nome, cddb,
                               inteiro ? @"nenhum TOC com estas durações dá o CDDB, nem coincide com um CD das bases"
                                       : @"as faixas não são um disco inteiro que as bases tenham"]];
            continue;
        }
        NSArray<NSNumber *> *offsets = [toc subarrayWithRange:NSMakeRange(0, nf)];
        long fim = toc.lastObject.longValue;
        NSString *textoDoTOC = [toc componentsJoinedByString:@" "];
        BOOL veio = YES, veioDoCTDB = YES;
        NSArray<NSDictionary<NSNumber *, NSNumber *> *> *somasAR = ZPSomasNoAccurateRip(offsets, fim, &veio);
        if (!veio) { *respondeu = NO; [linhas addObject:[NSString stringWithFormat:@"%@: o AccurateRip não respondeu.", nome]]; continue; }
        NSArray<NSDictionary<NSNumber *, NSNumber *> *> *somasCTDB = ZPSomasNoCTDB(offsets, fim, &veioDoCTDB);
        if (!veioDoCTDB) { *respondeu = NO; [linhas addObject:[NSString stringWithFormat:@"%@: o CTDB não respondeu.", nome]]; continue; }
        if (!somasAR && !somasCTDB) {
            for (NSDictionary *f in faixas)
                [resultado addObject:@{ @"md5": f[@"md5"], @"cddb": cddb, @"toc": textoDoTOC, @"faixa": f[@"numero"], @"estado": @"sem-disco",
                                        @"estadoCTDB": @"sem-disco" }];
            [linhas addObject:[NSString stringWithFormat:@"%@ (CDDB %@): o disco não está no AccurateRip nem no CTDB.", nome, cddb]];
            continue;
        }
        NSDictionary *r = ZPCompararDisco(faixas, offsets, fim, somasAR, somasCTDB, cddb, nome, NO);
        if (!r) {
            todas(@"ilegivel");
            [linhas addObject:[NSString stringWithFormat:@"%@ (CDDB %@): um FLAC não se leu inteiro.", nome, cddb]];
            continue;
        }
        [resultado addObjectsFromArray:r[@"resultado"]];
        [linhas addObject:r[@"linha"]];
    }
    for (NSString *k in semCDDB) {
        NSArray<NSMutableDictionary *> *faixas = [semCDDB[k] sortedArrayUsingDescriptors:@[[NSSortDescriptor sortDescriptorWithKey:@"numero" ascending:YES]]];
        NSString *nome = [[(NSURL *)faixas[0][@"url"] URLByDeletingLastPathComponent].path stringByAppendingString:@" [sem CDDB na etiqueta]"];
        BOOL basesResponderam = YES, leu = YES;
        NSDictionary *r = ZPCompararPelasDuracoes(faixas, nil, nome, NO, &basesResponderam, &leu);
        if (leu && !basesResponderam && ![r[@"coincidem"] longValue]) {
            *respondeu = NO;
            [linhas addObject:[NSString stringWithFormat:@"%@: o AccurateRip ou o CTDB não respondeu.", nome]];
            continue;
        }
        if (r) {
            [resultado addObjectsFromArray:r[@"resultado"]];
            [linhas addObject:r[@"linha"]];
            continue;
        }
        // «sem-disco» no CTDB: volta a tentar-se ao fim de 60 dias.
        for (NSDictionary *f in faixas) {
            [resultado addObject:leu ? @{ @"md5": f[@"md5"], @"faixa": f[@"numero"], @"estado": @"sem-cddb", @"estadoCTDB": @"sem-disco" }
                                     : @{ @"md5": f[@"md5"], @"faixa": f[@"numero"], @"estado": @"ilegivel" }];
        }
        [linhas addObject:[NSString stringWithFormat:@"%@: %@.", nome,
                           leu ? @"não encontrei no AccurateRip nem no CTDB um CD com estas durações" : @"um FLAC não se leu inteiro"]];
    }
    ZPVerificarGravacoes(gravacoes, resultado, linhas, respondeu);
    return resultado;
}

// Com a insistência curta: o que ficar sem resposta volta daí a meia hora.
NSArray<NSDictionary *> *ZPVerificarNoAccurateRip(NSArray<NSURL *> *flacs, NSArray<NSString *> **resumos, BOOL *respondeu) {
    ZPInsisteCurto = YES;
    NSArray<NSDictionary *> *r = ZPVerificarPasta(flacs, resumos, respondeu);
    ZPInsisteCurto = NO;
    return r;
}
