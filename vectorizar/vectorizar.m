//
//  vectorizar.m
//
//  Um vector de 512 números por faixa, pelo codificador de áudio do CLAP
//  (o de música do LAION, music_audioset_epoch_15_esc_90.14) convertido para Core ML, a correr no Neural
//  Engine. Faz o mesmo que o analisar.py, sem Python nem PyTorch:
//
//    - três excertos de 10 s, aos 25, 50 e 75 % da faixa (um só, no início, se
//      a faixa tiver 30 s ou menos), mono a 48 kHz, lidos com o ExtAudioFile;
//    - cada excerto levado a −18 LUFS (BS.1770, medido no próprio excerto),
//      para que o volume da masterização não conte: o mesmo disco noutra
//      master dava outro vector;
//    - o espectrograma mel de cada excerto, igual ao do ClapFeatureExtractor
//      do transformers (janela de Hann periódica de 1024, salto de 480, margens
//      reflectidas, banco «slaney» de 64 bandas, potência em dB);
//    - o modelo dá um vector por excerto; o da faixa é a média dos três,
//      normalizada.
//
//  As «assinaturas» ficam na base da fonoteca (CDs/.fonoteca.sqlite), tabela
//  assinaturas: uma por música e por modelo, com o md5 do áudio de que se
//  calculou. É daí que sai a estação.
//
//  Uso:
//    vectorizar actualizar BASE
//    vectorizar refinar BASE [--minutos N] [--limpar]
//    vectorizar imprimir BASE [--minutos N] [--par N]
//        As impressões acústicas (Chromaprint) que faltam; o «refinar» também as
//        faz, com o tempo que lhe sobrar.
//    vectorizar reassinar MAPA [--minutos N]
//    vectorizar associar BASE MAPA --artista A [--titulo T] [--semente S] [-n 24]
//    vectorizar descobertas MAPA [BASE [--semente S]] [-n 50]
//    vectorizar esquecer MAPA ID
//        Calcula as assinaturas que faltam: músicas novas, ou cujo ficheiro
//        preferido mudou de áudio.
//    vectorizar estacao BASE (caminho | uuid | musica:PID) [-n 50] [--por-artista 3] [--por-album 2] [--da-semente 0.2] [--ancora-das-listas 0.03] [--listas PASTA] [--mapa MAPA] [--artista A --album B --titulo T]
//        Escreve os caminhos da estação, um por linha, com a semente à cabeça e
//        os vizinhos por ordem de semelhança. Se a semente ainda não tiver
//        assinatura, calcula-a (e guarda-a, se a música for da fonoteca).
//        Sai com 3 se a semente não servir e com 4 se a base não tiver assinaturas.
//    vectorizar ordenar BASE LISTA [--ondas 5] [--mapa MAPA]
//        O aleatório de uma lista: as linhas de LISTA (caminhos ou
//        «musica:PID», a semente na primeira) à maneira de um locutor, todas e
//        uma vez cada, com versões, gravações iguais e artistas afastados.
//        Sai com 3 se a semente não tiver assinatura.
//    vectorizar medir BASE [--minutos N] [--par N]
//        As medidas de cada música (tempo, tom, dinâmica…): ver «Medir».
//    vectorizar escutar PID [calado]
//        As notas do que o processo PID (o Música) está a tocar: ver «Escutar».
//    vectorizar mapear BASE MAPA
//    vectorizar falhou MAPA PID
//    vectorizar importar BASE lista.tsv saída
//        Traz para a base os vectores de saída.f32/saída.ids (ver abaixo).
//    vectorizar [--modelo clap_audio.mlmodelc] [--cpu] [--loja] lista.tsv saída
//        lista.tsv: id <tab> duração <tab> caminho. Escreve saída.f32 (512
//        float32 por faixa) e saída.ids (um id por linha, pela mesma ordem).
//        Retoma de onde ficou.
//    vectorizar --excerto segundos ficheiro pcm.f32
//    vectorizar --mel pcm.f32 mel.f32
//    vectorizar [--modelo …] --vector-do-mel mel.f32 vector.f32
//        Ensaios: o excerto tal como o programa o lê, o mel de um excerto e o
//        vector de um mel, para comparar com o transformers.
//
//  O modelo procura-se ao lado do executável e, dentro de uma aplicação, em
//  Contents/Resources; --modelo manda em ambos.
//
//  Compilar à mão:
//    clang -fobjc-arc -O2 -I/usr/local/include -o vectorizar vectorizar.m ../tocaTintas.xcodeproj/Frameworks/libchromaprint.a -lc++ -framework Foundation \
//        -framework CoreML -framework AudioToolbox -framework Accelerate -lsqlite3
//

#import <CoreAudio/CoreAudio.h>
#import <CoreAudio/AudioHardwareTapping.h>
#import <CoreAudio/CATapDescription.h>
#import <Foundation/Foundation.h>
#import <CoreML/CoreML.h>
#import <AudioToolbox/AudioToolbox.h>
#import <Accelerate/Accelerate.h>
#import <mach/mach_time.h>
#import "../tocaTintas/ZPChaveDoAlbum.h"   // as regras dos nomes de álbum, as mesmas do tocaTintas e do fonoteca.py
#include <sqlite3.h>
#include <chromaprint.h>   // libchromaprint.a, em tocaTintas.xcodeproj/Frameworks
#include <sys/resource.h>
#include <sys/stat.h>
#include "mel_slaney.h"

// O nome com que as assinaturas ficam na base: o modelo e a maneira de tirar
// os excertos. Mudando um ou outra, muda o nome, e as antigas não se misturam.
// Desde 2026-11-17, o modelo de música do LAION (music_audioset_epoch_15_esc_90.14),
// convertido por nós: o «laion/larger_clap_music» do Hugging Face tem pesos
// errados. Antes, «larger_clap_general/…».
// Desde 2026-12-06, «@-18LUFS»: os excertos são normalizados antes do mel
// (ver ZPNivelar). Antes, ao nível do ficheiro.
static const char * const kModelo = "larger_clap_music/3x10s@-18LUFS";
// A assinatura é um processo: primeiro o esboço, com três janelas, que serve
// logo; depois, sem pressa, a fina, com quinze (modo «refinar»). Medido em 346
// faixas: com 3 janelas só 6,4 das 10 vizinhas são as que 31 janelas dariam;
// com 7 são 8,1 e com 15 são 9,1. Acima de 15 já não compensa a leitura.
static const char * const kModeloFino = "larger_clap_music/15x10s@-18LUFS";
static int gJanelas = 3;

enum {
    kFrequencia = 48000,
    kTramasDoExcerto = 480000,   // 10 s
    kJanela = 1024,
    kSalto = 480,
    kQuadros = 1001,             // 1 + 480000 / 480
    kBandas = 64,
    kBins = 513,
    kDimensao = 512,
};

static double ZPAgora(void) {
    static mach_timebase_info_data_t base;
    if (base.denom == 0) mach_timebase_info(&base);
    return (double)mach_absolute_time() * base.numer / base.denom / 1e9;
}

#pragma mark - Leitura do som

// Até 10 s a partir de «inicio» (segundos), em mono a 48 kHz. Devolve o número
// de tramas lidas; menos de 1 s não serve a ninguém e conta como falha.
static UInt32 ZPLerExcerto(ExtAudioFileRef ficheiro, const AudioStreamBasicDescription *doFicheiro,
                           double inicio, float *mono) {
    UInt32 canais = doFicheiro->mChannelsPerFrame;
    if (ExtAudioFileSeek(ficheiro, (SInt64)llround(inicio * doFicheiro->mSampleRate)) != noErr) return 0;
    static float *bloco = NULL;
    static UInt32 canaisDoBloco = 0;
    const UInt32 tramasPorBloco = 16384;
    if (canais > canaisDoBloco) {
        free(bloco);
        bloco = malloc((size_t)tramasPorBloco * canais * sizeof(float));
        canaisDoBloco = canais;
    }
    UInt32 lidas = 0;
    while (lidas < kTramasDoExcerto) {
        UInt32 pedido = MIN(tramasPorBloco, kTramasDoExcerto - lidas);
        AudioBufferList lista = { .mNumberBuffers = 1 };
        lista.mBuffers[0] = (AudioBuffer){ canais, pedido * canais * (UInt32)sizeof(float), bloco };
        UInt32 tramas = pedido;
        if (ExtAudioFileRead(ficheiro, &tramas, &lista) != noErr || tramas == 0) break;
        if (canais == 1) {
            memcpy(mono + lidas, bloco, tramas * sizeof(float));
        } else {
            // A média dos canais: para o estéreo é o que o ffmpeg faz com -ac 1.
            for (UInt32 i = 0; i < tramas; ++i) {
                float soma = 0.0f;
                for (UInt32 c = 0; c < canais; ++c) soma += bloco[i * canais + c];
                mono[lidas + i] = soma / (float)canais;
            }
        }
        lidas += tramas;
    }
    return lidas;
}

// A sonoridade de um excerto mono a 48 kHz pela BS.1770: ponderação K, blocos
// de 400 ms de 100 em 100 ms, porta absoluta a −70 e relativa a −10. Em LUFS,
// ou -INFINITY se não houver som acima da porta.
static double ZPSonoridade(const float *x, UInt32 n) {
    static const double b1[3] = {1.53512485958697, -2.69169618940638, 1.19839281085285}, a1[3] = {1, -1.69065929318241, 0.73248077421585};
    static const double b2[3] = {1, -2, 1}, a2[3] = {1, -1.99004745483398, 0.99007225036621};
    enum { kBloco = 19200, kPasso = 4800 };
    if (n < kBloco) return -INFINITY;
    double *y = malloc(n * sizeof(double));
    double x1 = 0, x2 = 0, y1 = 0, y2 = 0, u1 = 0, u2 = 0, w1 = 0, w2 = 0;
    for (UInt32 i = 0; i < n; ++i) {
        double v = x[i];
        double u = b1[0] * v + b1[1] * x1 + b1[2] * x2 - a1[1] * y1 - a1[2] * y2;
        x2 = x1; x1 = v; y2 = y1; y1 = u;
        double w = b2[0] * u + b2[1] * u1 + b2[2] * u2 - a2[1] * w1 - a2[2] * w2;
        u2 = u1; u1 = u; w2 = w1; w1 = w;
        y[i] = w * w;
    }
    int nb = (int)((n - kBloco) / kPasso) + 1;
    double *z = malloc(nb * sizeof(double));
    for (int k = 0; k < nb; ++k) { double soma = 0; vDSP_sveD(y + (size_t)k * kPasso, 1, &soma, kBloco); z[k] = soma / kBloco; }
    free(y);
    double soma = 0, porta = -70.0;
    for (int volta = 0; volta < 2; ++volta) {
        int m = 0;
        soma = 0;
        for (int k = 0; k < nb; ++k) if (-0.691 + 10.0 * log10(z[k] + 1e-20) > porta) { soma += z[k]; ++m; }
        if (!m) { free(z); return -INFINITY; }
        soma /= m;
        porta = -0.691 + 10.0 * log10(soma) - 10.0;
    }
    free(z);
    return -0.691 + 10.0 * log10(soma);
}

// Leva o excerto a −18 LUFS, o alvo do ReplayGain da fonoteca (rsgain zp). Mede-se
// em mono, onde um som igual nos dois canais fica 3 dB abaixo do estéreo: daí
// −21. O silêncio (abaixo da porta) não se amplifica, e o ganho não passa de
// +24 dB. Ensaio de 2026-12-06 nas 20 095 faixas: a mesma gravação em álbuns
// diferentes passou de 78,6 a 83,5 % de vizinha mais próxima; as listas ficaram
// iguais (AUC média 0,928). Normalizar pelo ReplayGain dava o mesmo, mas o mapa
// (excertos das lojas) não o tem.
static void ZPNivelar(float *mono, UInt32 lidas) {
    double lufs = ZPSonoridade(mono, lidas);
    if (!isfinite(lufs)) return;
    float g = (float)pow(10.0, MIN(-21.0 - lufs, 24.0) / 20.0);
    vDSP_vsmul(mono, 1, &g, mono, 1, lidas);
}

// O «repeatpad» do CLAP: um excerto curto repete-se por inteiro as vezes que
// couberem, e o resto fica a zeros.
static void ZPRepetirEEncher(float *mono, UInt32 lidas) {
    if (lidas >= kTramasDoExcerto) return;
    UInt32 vezes = kTramasDoExcerto / lidas;
    for (UInt32 v = 1; v < vezes; ++v) memcpy(mono + v * lidas, mono, lidas * sizeof(float));
    UInt32 cheio = vezes * lidas;
    memset(mono + cheio, 0, (kTramasDoExcerto - cheio) * sizeof(float));
}

#pragma mark - Espectrograma mel

typedef struct {
    vDSP_DFT_SetupD dft;
    double janela[kJanela];
    double *alargado;            // o excerto com as margens reflectidas
    double re[kJanela], im[kJanela], reS[kJanela], imS[kJanela], potencia[kBins];
} ZPMel;

static ZPMel *ZPMelCriar(void) {
    ZPMel *m = calloc(1, sizeof(ZPMel));
    m->dft = vDSP_DFT_zop_CreateSetupD(NULL, kJanela, vDSP_DFT_FORWARD);
    for (int n = 0; n < kJanela; ++n) m->janela[n] = 0.5 - 0.5 * cos(2.0 * M_PI * n / kJanela);   // Hann periódica
    m->alargado = malloc((kTramasDoExcerto + kJanela) * sizeof(double));
    return m;
}

// mono: 480000 amostras. mel: kQuadros × kBandas, por quadros (como o modelo quer).
static void ZPMelCalcular(ZPMel *m, const float *mono, float *mel) {
    const int margem = kJanela / 2;
    double *x = m->alargado;
    for (int i = 0; i < kTramasDoExcerto; ++i) x[margem + i] = mono[i];
    for (int i = 0; i < margem; ++i) {
        x[i] = mono[margem - i];                                               // reflexo, sem repetir a ponta
        x[margem + kTramasDoExcerto + i] = mono[kTramasDoExcerto - 2 - i];
    }
    memset(m->im, 0, sizeof(m->im));
    for (int q = 0; q < kQuadros; ++q) {
        const double *quadro = x + (size_t)q * kSalto;
        vDSP_vmulD(quadro, 1, m->janela, 1, m->re, 1, kJanela);
        vDSP_DFT_ExecuteD(m->dft, m->re, m->im, m->reS, m->imS);
        for (int k = 0; k < kBins; ++k) m->potencia[k] = m->reS[k] * m->reS[k] + m->imS[k] * m->imS[k];
        const double *pesos = kMelPesos;
        for (int b = 0; b < kBandas; ++b) {
            double soma = 0.0;
            vDSP_dotprD(m->potencia + kMelInicio[b], 1, pesos, 1, &soma, kMelLargura[b]);
            pesos += kMelLargura[b];
            mel[q * kBandas + b] = (float)(10.0 * log10(MAX(soma, 1e-10)));
        }
    }
}

#pragma mark - Modelo

static MLModel *ZPCarregarModelo(NSString *caminho, BOOL soCPU) {
    MLModelConfiguration *config = [MLModelConfiguration new];
    config.computeUnits = soCPU ? MLComputeUnitsCPUOnly : MLComputeUnitsCPUAndNeuralEngine;
    NSError *erro = nil;
    MLModel *modelo = [MLModel modelWithContentsOfURL:[NSURL fileURLWithPath:caminho] configuration:config error:&erro];
    if (!modelo) fprintf(stderr, "Não consegui carregar o modelo «%s»: %s\n", caminho.UTF8String, erro.localizedDescription.UTF8String);
    return modelo;
}

// mel (kQuadros × kBandas) -> vector (kDimensao), já normalizado pelo modelo.
static BOOL ZPVectorDoMel(MLModel *modelo, const float *mel, float *vector) {
    NSError *erro = nil;
    MLMultiArray *entrada = [[MLMultiArray alloc] initWithShape:@[@1, @1, @(kQuadros), @(kBandas)]
                                                       dataType:MLMultiArrayDataTypeFloat16 error:&erro];
    if (!entrada) return NO;
    [entrada getMutableBytesWithHandler:^(void *bytes, NSInteger tamanho, NSArray<NSNumber *> *passos) {
        _Float16 *destino = bytes;
        for (int i = 0; i < kQuadros * kBandas; ++i) destino[i] = (_Float16)mel[i];
    }];
    MLDictionaryFeatureProvider *dados = [[MLDictionaryFeatureProvider alloc] initWithDictionary:@{@"mel": entrada} error:&erro];
    id<MLFeatureProvider> saida = dados ? [modelo predictionFromFeatures:dados error:&erro] : nil;
    MLMultiArray *v = [saida featureValueForName:@"vector"].multiArrayValue;
    if (!v || v.count != kDimensao) {
        fprintf(stderr, "O modelo falhou: %s\n", erro.localizedDescription.UTF8String ?: "saída inesperada");
        return NO;
    }
    for (int i = 0; i < kDimensao; ++i) vector[i] = v[i].floatValue;
    return YES;
}

static void ZPNormalizar(float *v) {
    float norma = 0.0f;
    vDSP_svesq(v, 1, &norma, kDimensao);
    norma = sqrtf(norma);
    if (norma > 0.0f) vDSP_vsdiv(v, 1, &norma, v, 1, kDimensao);
}

#pragma mark - Uma faixa

typedef struct { double ler, mel, modelo; } ZPTempos;

// A semente de uma estação que a base não conhece (nunca uma assinatura que se
// vá guardar): pode ser o excerto de 30 s de uma loja.
static BOOL gSementeSolta = NO;

// O vector da faixa. «duracao» <= 0: usa a do ficheiro.
static BOOL ZPVectorDaFaixa(MLModel *modelo, ZPMel *melador, NSString *caminho, double duracao,
                            float *vector, ZPTempos *tempos) {
    static float *mono = NULL, *mel = NULL;
    if (!mono) {
        mono = malloc(kTramasDoExcerto * sizeof(float));
        mel = malloc(kQuadros * kBandas * sizeof(float));
    }
    ExtAudioFileRef ficheiro = NULL;
    if (ExtAudioFileOpenURL((__bridge CFURLRef)[NSURL fileURLWithPath:caminho], &ficheiro) != noErr) return NO;
    AudioStreamBasicDescription doFicheiro = {0};
    UInt32 tamanho = sizeof(doFicheiro);
    OSStatus s = ExtAudioFileGetProperty(ficheiro, kExtAudioFileProperty_FileDataFormat, &tamanho, &doFicheiro);
    UInt32 canais = MAX(doFicheiro.mChannelsPerFrame, 1u);
    AudioStreamBasicDescription cliente = {
        .mSampleRate = kFrequencia, .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
        .mBytesPerPacket = 4 * canais, .mFramesPerPacket = 1, .mBytesPerFrame = 4 * canais,
        .mChannelsPerFrame = canais, .mBitsPerChannel = 32,
    };
    if (s == noErr) s = ExtAudioFileSetProperty(ficheiro, kExtAudioFileProperty_ClientDataFormat, sizeof(cliente), &cliente);
    if (s == noErr && duracao <= 0.0) {
        SInt64 tramas = 0;
        tamanho = sizeof(tramas);
        if (ExtAudioFileGetProperty(ficheiro, kExtAudioFileProperty_FileLengthFrames, &tamanho, &tramas) == noErr
            && doFicheiro.mSampleRate > 0) duracao = (double)tramas / doFicheiro.mSampleRate;
    }
    if (s != noErr) { ExtAudioFileDispose(ficheiro); return NO; }

    double inicios[15] = { 0.0 };
    int quantos = 1;
    if (gSementeSolta && duracao >= 20.0 && duracao <= 31.0) {
        // O excerto de 30 s de uma loja: três janelas que o cobrem todo. Com uma
        // só, no início, a «Casta diva» dava vizinhas orquestrais (a introdução).
        quantos = 3;
        inicios[1] = (duracao - 10.0) / 2.0;
        inicios[2] = duracao - 10.0;
    } else if (duracao > 30.0) {
        // Um plano que parte os intervalos ao meio: os quartos (25, 50, 75 %),
        // depois os oitavos ímpares, depois os dezasseis-avos ímpares. As três
        // primeiras janelas são as do esboço; as outras só as lê o «refinar».
        quantos = 0;
        for (int den = 4; den <= 16 && quantos < gJanelas; den *= 2)
            for (int num = 1; num < den && quantos < gJanelas; num += (den == 4 ? 1 : 2))
                inicios[quantos++] = MIN(MAX(duracao * num / den - 5.0, 0.0), duracao - 10.0);
    }

    float soma[kDimensao] = {0}, um[kDimensao];
    int validos = 0;
    for (int i = 0; i < quantos; ++i) {
        double t0 = ZPAgora();
        UInt32 lidas = ZPLerExcerto(ficheiro, &doFicheiro, inicios[i], mono);
        double t1 = ZPAgora();
        tempos->ler += t1 - t0;
        if (lidas < kFrequencia) continue;
        ZPNivelar(mono, lidas);
        ZPRepetirEEncher(mono, lidas);
        ZPMelCalcular(melador, mono, mel);
        double t2 = ZPAgora();
        tempos->mel += t2 - t1;
        BOOL ok = ZPVectorDoMel(modelo, mel, um);
        tempos->modelo += ZPAgora() - t2;
        if (!ok) continue;
        ZPNormalizar(um);
        vDSP_vadd(soma, 1, um, 1, soma, 1, kDimensao);
        ++validos;
    }
    ExtAudioFileDispose(ficheiro);
    if (validos == 0) return NO;
    ZPNormalizar(soma);
    memcpy(vector, soma, sizeof(soma));
    return YES;
}

#pragma mark - Modos

static int ZPModoLista(MLModel *modelo, NSString *lista, NSString *saida) {
    NSString *texto = [NSString stringWithContentsOfFile:lista encoding:NSUTF8StringEncoding error:NULL];
    if (!texto) { fprintf(stderr, "Não consegui ler «%s».\n", lista.UTF8String); return 1; }
    NSString *caminhoIds = [saida stringByAppendingString:@".ids"];
    NSString *caminhoVectores = [saida stringByAppendingString:@".f32"];

    // O que já está feito. Se os dois ficheiros não baterem certo (o programa
    // foi abaixo a meio de uma escrita), corta-se pelo mais curto.
    NSMutableSet<NSString *> *feitos = [NSMutableSet set];
    NSString *idsAntigos = [NSString stringWithContentsOfFile:caminhoIds encoding:NSUTF8StringEncoding error:NULL];
    NSArray<NSString *> *linhasAntigas = idsAntigos.length ? [idsAntigos componentsSeparatedByString:@"\n"] : @[];
    NSUInteger completos = 0;
    for (NSString *l in linhasAntigas) if (l.length) ++completos;
    unsigned long long bytes = [[NSFileManager defaultManager] attributesOfItemAtPath:caminhoVectores error:NULL].fileSize;
    NSUInteger vectoresCompletos = (NSUInteger)(bytes / (kDimensao * sizeof(float)));
    NSUInteger validos = MIN(completos, vectoresCompletos);
    if (completos != vectoresCompletos || bytes % (kDimensao * sizeof(float)) != 0) {
        fprintf(stderr, "Saída desacertada (%lu ids, %lu vectores): fico com os primeiros %lu.\n",
                (unsigned long)completos, (unsigned long)vectoresCompletos, (unsigned long)validos);
        truncate(caminhoVectores.fileSystemRepresentation, (off_t)validos * kDimensao * sizeof(float));
        NSMutableString *novo = [NSMutableString string];
        NSUInteger n = 0;
        for (NSString *l in linhasAntigas) { if (!l.length) continue; if (n++ >= validos) break; [novo appendFormat:@"%@\n", l]; }
        [novo writeToFile:caminhoIds atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        linhasAntigas = [novo componentsSeparatedByString:@"\n"];
    }
    for (NSString *l in linhasAntigas) if (l.length) [feitos addObject:l];

    FILE *fIds = fopen(caminhoIds.fileSystemRepresentation, "a");
    FILE *fVec = fopen(caminhoVectores.fileSystemRepresentation, "ab");
    if (!fIds || !fVec) { fprintf(stderr, "Não consegui abrir a saída «%s».\n", saida.UTF8String); return 1; }

    ZPMel *melador = ZPMelCriar();
    NSArray<NSString *> *linhas = [texto componentsSeparatedByString:@"\n"];
    ZPTempos tempos = {0};
    double t0 = ZPAgora();
    NSUInteger novas = 0, falhas = 0, total = 0;
    for (NSString *linha in linhas) if (linha.length) ++total;
    NSUInteger n = 0;
    for (NSString *linha in linhas) {
        if (!linha.length) continue;
        ++n;
        @autoreleasepool {
            NSArray<NSString *> *campos = [linha componentsSeparatedByString:@"\t"];
            if (campos.count < 3) { fprintf(stderr, "Linha %lu sem três campos.\n", (unsigned long)n); ++falhas; continue; }
            NSString *mid = campos[0];
            if ([feitos containsObject:mid]) continue;
            float vector[kDimensao];
            if (!ZPVectorDaFaixa(modelo, melador, campos[2], campos[1].doubleValue, vector, &tempos)) {
                fprintf(stderr, "  sem som: %s\n", campos[2].UTF8String);
                ++falhas;
                continue;
            }
            fwrite(vector, sizeof(float), kDimensao, fVec);
            fflush(fVec);
            fprintf(fIds, "%s\n", mid.UTF8String);
            fflush(fIds);
            ++novas;
            if (novas % 500 == 0) {
                printf("%lu/%lu  %.0f s  (ler %.0f s, mel %.0f s, modelo %.0f s)\n", (unsigned long)n, (unsigned long)total,
                       ZPAgora() - t0, tempos.ler, tempos.mel, tempos.modelo);
                fflush(stdout);
            }
        }
    }
    fclose(fIds);
    fclose(fVec);
    printf("feito: %lu novas em %.0f s (ler %.0f s, mel %.0f s, modelo %.0f s); %lu falhas; total %lu\n",
           (unsigned long)novas, ZPAgora() - t0, tempos.ler, tempos.mel, tempos.modelo,
           (unsigned long)falhas, (unsigned long)(feitos.count + novas));
    return 0;
}

static NSData *ZPLerFloats(NSString *caminho, NSUInteger quantos) {
    NSData *d = [NSData dataWithContentsOfFile:caminho];
    if (d.length != quantos * sizeof(float)) {
        fprintf(stderr, "«%s» devia ter %lu float32 e tem %lu bytes.\n", caminho.UTF8String,
                (unsigned long)quantos, (unsigned long)d.length);
        return nil;
    }
    return d;
}

#pragma mark - Base da fonoteca

// O ficheiro de que se tira a assinatura de uma música (m): o FLAC, havendo-o.
// É a mesma escolha da vista «fonoteca».
#define kFicheiroPreferido "(SELECT f2.id FROM ficheiros f2 WHERE f2.musica = m.id AND f2.caminho IS NOT NULL" \
                           " ORDER BY f2.formato <> 'flac', f2.caminho LIMIT 1)"

static sqlite3 *ZPAbrirBase(NSString *caminho) {
    sqlite3 *db = NULL;
    if (sqlite3_open_v2(caminho.fileSystemRepresentation, &db, SQLITE_OPEN_READWRITE, NULL) != SQLITE_OK) {
        fprintf(stderr, "Não consegui abrir a base «%s»: %s\n", caminho.UTF8String, db ? sqlite3_errmsg(db) : "sem memória");
        sqlite3_close(db);
        return NULL;
    }
    // O tocaTintas e o fonoteca.py têm a base aberta ao mesmo tempo (WAL).
    sqlite3_busy_timeout(db, 60000);
    char *erro = NULL;
    const char *esquema =
        "PRAGMA foreign_keys = ON;"
        "CREATE TABLE IF NOT EXISTS assinaturas ("
        "    musica       TEXT NOT NULL REFERENCES musicas(id) ON DELETE CASCADE,"
        "    modelo       TEXT NOT NULL,"              // modelo e maneira de tirar os excertos
        "    md5_audio    TEXT NOT NULL,"              // o áudio de que se calculou (ficheiros.md5_audio)
        "    vector       BLOB NOT NULL,"              // 512 float16, norma 1
        "    calculada_em TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ','now')),"
        "    PRIMARY KEY (musica, modelo)"
        ");"
        "CREATE TABLE IF NOT EXISTS impressoes ("
        "    musica       TEXT PRIMARY KEY REFERENCES musicas(id) ON DELETE CASCADE,"
        "    md5_audio    TEXT NOT NULL,"              // o áudio de que se calculou (ficheiros.md5_audio)
        "    impressao    BLOB NOT NULL,"              // comprimida pelo chromaprint_encode_fingerprint, sem base64
        "    calculada_em TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ','now'))"
        ");"
        "CREATE TABLE IF NOT EXISTS medidas ("         // ver «Medir»
        "    musica       TEXT PRIMARY KEY REFERENCES musicas(id) ON DELETE CASCADE,"
        "    md5_audio    TEXT NOT NULL,"
        "    versao       INTEGER NOT NULL,"           // kVersaoDasMedidas
        "    tempo        REAL,"                       // pulsações por minuto (pode ser o dobro ou metade)
        "    pulso        REAL,"                       // 0–1: quão marcado é o pulso
        "    rubato       REAL,"                       // %: quanto o pulso anda à volta do tempo da faixa
        "    ataques      REAL,"                       // notas e batidas por segundo
        "    tom          INTEGER,"                    // 0 = dó … 11 = si
        "    menor        INTEGER,"                    // 1 = modo menor
        "    clareza      REAL,"                       // quão seguro é o tom (diferença para o segundo melhor)
        "    dinamica     REAL,"                       // dB entre o forte e o piano
        "    brilho       REAL,"                       // Hz: o centro do espectro
        "    grave        REAL,"                       // 0–1: a parte da energia abaixo de 200 Hz
        "    aspereza     REAL,"                       // 0–1: ruído contra notas
        "    croma        BLOB,"                       // 12 float32: o peso de cada nota
        "    cromas       BLOB,"                       // 12 bytes por segundo: as notas ao longo da música
        "    calculada_em TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ','now'))"
        ");";
    if (sqlite3_exec(db, esquema, NULL, NULL, &erro) != SQLITE_OK) {
        fprintf(stderr, "Não consegui preparar a tabela das assinaturas: %s\n", erro ?: "?");
        sqlite3_free(erro);
        sqlite3_close(db);
        return NULL;
    }
    return db;
}

static NSString *ZPTexto(sqlite3_stmt *s, int coluna) {
    const unsigned char *t = sqlite3_column_text(s, coluna);
    return t ? @((const char *)t) : @"";
}

// Na base os vectores vão em float16, que é a precisão com que o modelo os dá:
// 1024 bytes em vez de 2048. Com 2048 só cabia uma assinatura por página de
// 4096 (80 MB para 19 682 músicas); assim cabem três.
enum { kBytesDaAssinatura = kDimensao * sizeof(_Float16) };

static void ZPAssinaturaParaVector(const void *blob, float *vector) {
    const _Float16 *meio = blob;
    for (int i = 0; i < kDimensao; ++i) vector[i] = (float)meio[i];
}

static BOOL ZPGuardarAssinaturaCom(sqlite3 *db, NSString *musica, NSString *md5, const float *vector, const char *modelo);
static BOOL ZPGuardarAssinatura(sqlite3 *db, NSString *musica, NSString *md5, const float *vector) {
    return ZPGuardarAssinaturaCom(db, musica, md5, vector, kModelo);
}

static BOOL ZPGuardarAssinaturaCom(sqlite3 *db, NSString *musica, NSString *md5, const float *vector, const char *modelo) {
    _Float16 meio[kDimensao];
    for (int i = 0; i < kDimensao; ++i) meio[i] = (_Float16)vector[i];
    sqlite3_stmt *s = NULL;
    if (sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO assinaturas (musica, modelo, md5_audio, vector) VALUES (?, ?, ?, ?)",
                           -1, &s, NULL) != SQLITE_OK) return NO;
    sqlite3_bind_text(s, 1, musica.UTF8String, -1, SQLITE_TRANSIENT);
    sqlite3_bind_text(s, 2, modelo, -1, SQLITE_STATIC);
    sqlite3_bind_text(s, 3, md5.UTF8String, -1, SQLITE_TRANSIENT);
    sqlite3_bind_blob(s, 4, meio, kBytesDaAssinatura, SQLITE_TRANSIENT);
    BOOL ok = sqlite3_step(s) == SQLITE_DONE;
    if (!ok) fprintf(stderr, "Não consegui guardar a assinatura de %s: %s\n", musica.UTF8String, sqlite3_errmsg(db));
    sqlite3_finalize(s);
    return ok;
}

// O modelo só se carrega quando faz falta: uma estação cuja semente já tem
// assinatura não precisa dele, e carregá-lo custa mais do que a estação.
static NSString *gModeloCaminho = nil;
static BOOL gSoCPU = NO;
static MLModel *ZPModeloQuandoPreciso(void) {
    static MLModel *modelo = nil;
    if (!modelo) modelo = ZPCarregarModelo(gModeloCaminho, gSoCPU);
    return modelo;
}

#pragma mark Actualizar

static int ZPModoActualizar(NSString *base) {
    sqlite3 *db = ZPAbrirBase(base);
    if (!db) return 1;
    // Primeiro a lista toda, para não ficar com uma leitura aberta durante os cálculos.
    NSMutableArray<NSArray *> *porFazer = [NSMutableArray array];
    sqlite3_stmt *s = NULL;
    const char *sql =
        "SELECT m.id, COALESCE(m.duracao, 0), f.caminho, f.md5_audio"
        "  FROM musicas m JOIN ficheiros f ON f.id = " kFicheiroPreferido
        "  LEFT JOIN assinaturas a ON a.musica = m.id AND a.modelo = ?"
        " WHERE a.musica IS NULL OR a.md5_audio <> f.md5_audio"
        " ORDER BY f.caminho";
    if (sqlite3_prepare_v2(db, sql, -1, &s, NULL) != SQLITE_OK) {
        fprintf(stderr, "%s\n", sqlite3_errmsg(db)); sqlite3_close(db); return 1;
    }
    sqlite3_bind_text(s, 1, kModelo, -1, SQLITE_STATIC);
    while (sqlite3_step(s) == SQLITE_ROW) {
        [porFazer addObject:@[ZPTexto(s, 0), @(sqlite3_column_double(s, 1)), ZPTexto(s, 2), ZPTexto(s, 3)]];
    }
    sqlite3_finalize(s);
    if (porFazer.count == 0) { printf("nada por fazer\n"); sqlite3_close(db); return 0; }

    MLModel *modelo = ZPModeloQuandoPreciso();
    if (!modelo) { sqlite3_close(db); return 1; }
    ZPMel *melador = ZPMelCriar();
    ZPTempos tempos = {0};
    double t0 = ZPAgora();
    NSUInteger novas = 0, falhas = 0, n = 0;
    for (NSArray *faixa in porFazer) {
        ++n;
        @autoreleasepool {
            float vector[kDimensao];
            if (!ZPVectorDaFaixa(modelo, melador, faixa[2], [faixa[1] doubleValue], vector, &tempos)) {
                fprintf(stderr, "  sem som: %s\n", [faixa[2] UTF8String]);
                ++falhas;
                continue;
            }
            if (ZPGuardarAssinatura(db, faixa[0], faixa[3], vector)) ++novas; else ++falhas;
            // O ficheiro mudou: a assinatura fina que houvesse era do antigo.
            sqlite3_stmt *velha = NULL;
            if (sqlite3_prepare_v2(db, "DELETE FROM assinaturas WHERE musica = ? AND modelo = ? AND md5_audio <> ?", -1, &velha, NULL) == SQLITE_OK) {
                sqlite3_bind_text(velha, 1, [faixa[0] UTF8String], -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(velha, 2, kModeloFino, -1, SQLITE_STATIC);
                sqlite3_bind_text(velha, 3, [faixa[3] UTF8String], -1, SQLITE_TRANSIENT);
                sqlite3_step(velha);
            }
            sqlite3_finalize(velha);
            if (novas % 500 == 0) {
                printf("%lu/%lu  %.0f s  (ler %.0f s, mel %.0f s, modelo %.0f s)\n", (unsigned long)n,
                       (unsigned long)porFazer.count, ZPAgora() - t0, tempos.ler, tempos.mel, tempos.modelo);
                fflush(stdout);
            }
        }
    }
    printf("feito: %lu novas em %.0f s (ler %.0f s, mel %.0f s, modelo %.0f s); %lu falhas\n",
           (unsigned long)novas, ZPAgora() - t0, tempos.ler, tempos.mel, tempos.modelo, (unsigned long)falhas);
    sqlite3_close(db);
    return falhas ? 1 : 0;
}

#pragma mark Refinar

// Passa esboços a assinaturas finas, durante «minutos» no máximo (0: até ao
// fim). É trabalho de fundo: o processo pede ao sistema a prioridade mínima de
// processador e de disco, e cede a quem estiver a tocar. Primeiro as músicas
// mais ouvidas. Cada assinatura é guardada mal fica pronta, por isso pode ser
// interrompido em qualquer altura.
static BOOL gLimpar = NO;   // --limpar no refinar: apagar as assinaturas de modelos antigos

static int ZPModoRefinar(NSString *base, double minutos) {
    setpriority(PRIO_DARWIN_PROCESS, 0, PRIO_DARWIN_BG);
    sqlite3 *db = ZPAbrirBase(base);
    if (!db) return 1;
    NSMutableArray<NSArray *> *porFazer = [NSMutableArray array];
    sqlite3_stmt *s = NULL;
    const char *sql =
        "SELECT m.id, COALESCE(m.duracao, 0), f.caminho, f.md5_audio"
        "  FROM musicas m JOIN ficheiros f ON f.id = " kFicheiroPreferido
        "  LEFT JOIN assinaturas a ON a.musica = m.id AND a.modelo = ?"
        " WHERE a.musica IS NULL OR a.md5_audio <> f.md5_audio"
        " ORDER BY (SELECT COUNT(*) FROM audicoes o WHERE o.musica = m.id) DESC, f.caminho";
    if (sqlite3_prepare_v2(db, sql, -1, &s, NULL) != SQLITE_OK) {
        fprintf(stderr, "%s\n", sqlite3_errmsg(db)); sqlite3_close(db); return 1;
    }
    sqlite3_bind_text(s, 1, kModeloFino, -1, SQLITE_STATIC);
    while (sqlite3_step(s) == SQLITE_ROW) {
        [porFazer addObject:@[ZPTexto(s, 0), @(sqlite3_column_double(s, 1)), ZPTexto(s, 2), ZPTexto(s, 3)]];
    }
    sqlite3_finalize(s);
    // Depois de uma mudança de modelo, as assinaturas antigas já não servem a
    // ninguém. Só com --limpar, que a aplicação passa: quem corre o vectorizar
    // novo à mão, com a aplicação antiga ainda a usar as antigas, não as perde.
    if (gLimpar && sqlite3_prepare_v2(db, "DELETE FROM assinaturas WHERE modelo NOT IN (?, ?)", -1, &s, NULL) == SQLITE_OK) {
        sqlite3_bind_text(s, 1, kModelo, -1, SQLITE_STATIC);
        sqlite3_bind_text(s, 2, kModeloFino, -1, SQLITE_STATIC);
        if (sqlite3_step(s) == SQLITE_DONE && sqlite3_changes(db) > 0) printf("apagadas %d assinaturas de modelos antigos\n", sqlite3_changes(db));
        sqlite3_finalize(s);
    }
    if (porFazer.count == 0) { printf("nada por refinar\n"); sqlite3_close(db); return 0; }

    MLModel *modelo = ZPModeloQuandoPreciso();
    if (!modelo) { sqlite3_close(db); return 1; }
    ZPMel *melador = ZPMelCriar();
    ZPTempos tempos = {0};
    gJanelas = 15;
    double t0 = ZPAgora();
    NSUInteger novas = 0, falhas = 0;
    for (NSArray *faixa in porFazer) {
        if (minutos > 0.0 && ZPAgora() - t0 > minutos * 60.0) break;
        @autoreleasepool {
            float vector[kDimensao];
            if (!ZPVectorDaFaixa(modelo, melador, faixa[2], [faixa[1] doubleValue], vector, &tempos)) { ++falhas; continue; }
            if (ZPGuardarAssinaturaCom(db, faixa[0], faixa[3], vector, kModeloFino)) ++novas; else ++falhas;
        }
    }
    printf("refinadas: %lu de %lu em %.0f s (ler %.0f s, mel %.0f s, modelo %.0f s); %lu falhas\n", (unsigned long)novas,
           (unsigned long)porFazer.count, ZPAgora() - t0, tempos.ler, tempos.mel, tempos.modelo, (unsigned long)falhas);
    sqlite3_close(db);
    return 0;
}

#pragma mark Imprimir

// A impressão acústica de cada música (pedido do ZP a 2026-12-31): a do
// Chromaprint, que reconhece a mesma gravação noutro álbum, noutra masterização
// ou noutro formato. Não diz se duas músicas são parecidas (isso é o CLAP), nem
// reconhece outra versão da mesma canção. Vai sobre os primeiros 120 s, como o
// fpcalc e o AcoustID: 3 KB por música em vez de 6 ou mais.
static const double kSegundosDaImpressao = 120.0;
static NSUInteger gPar = 1;   // --par: quantas ao mesmo tempo no imprimir (1 = trabalho de fundo)

// O AudioToolbox lê aos bocadinhos de 22 KB, que num disco externo e com várias
// músicas ao mesmo tempo dão 35 MB/s em vez de 130. Lê-se antes o ficheiro de
// uma ponta à outra, um de cada vez, para o macOS o ter em memória.
static void ZPAquecer(NSString *caminho, off_t ate) {
    static dispatch_queue_t umDeCadaVez;
    static dispatch_once_t uma;
    dispatch_once(&uma, ^{ umDeCadaVez = dispatch_queue_create("aquecer", DISPATCH_QUEUE_SERIAL); });
    dispatch_sync(umDeCadaVez, ^{
        const int f = open(caminho.fileSystemRepresentation, O_RDONLY);
        if (f < 0) return;
        const size_t bloco = 4 << 20;
        void *x = malloc(bloco);
        ssize_t n = 0;
        for (off_t lidos = 0; x && lidos < ate && (n = read(f, x, bloco)) > 0; lidos += n) {}
        free(x);
        close(f);
    });
}

static NSData *ZPImpressaoDaFaixa(NSString *caminho) {
    ExtAudioFileRef f = NULL;
    if (ExtAudioFileOpenURL((__bridge CFURLRef)[NSURL fileURLWithPath:caminho], &f) != noErr) return nil;
    AudioStreamBasicDescription fmt = {0};
    UInt32 t = sizeof(fmt);
    ExtAudioFileGetProperty(f, kExtAudioFileProperty_FileDataFormat, &t, &fmt);
    const UInt32 canais = MAX(fmt.mChannelsPerFrame, 1u);
    AudioStreamBasicDescription cliente = {
        .mSampleRate = fmt.mSampleRate, .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked,
        .mBytesPerPacket = 2 * canais, .mFramesPerPacket = 1, .mBytesPerFrame = 2 * canais,
        .mChannelsPerFrame = canais, .mBitsPerChannel = 16,
    };
    enum { kBloco = 32768 };
    int16_t *x = malloc(sizeof(int16_t) * kBloco * canais);
    ChromaprintContext *c = chromaprint_new(CHROMAPRINT_ALGORITHM_DEFAULT);
    BOOL ok = x && c && fmt.mSampleRate > 0
        && ExtAudioFileSetProperty(f, kExtAudioFileProperty_ClientDataFormat, sizeof(cliente), &cliente) == noErr
        && chromaprint_start(c, (int)fmt.mSampleRate, (int)canais);
    SInt64 faltam = (SInt64)(kSegundosDaImpressao * fmt.mSampleRate);
    while (ok && faltam > 0) {
        UInt32 n = (UInt32)MIN((SInt64)kBloco, faltam);
        AudioBufferList l = { .mNumberBuffers = 1, .mBuffers = {{ canais, n * 2 * canais, x }} };
        ok = ExtAudioFileRead(f, &n, &l) == noErr;
        if (!ok || n == 0) break;
        ok = chromaprint_feed(c, x, (int)(n * canais));
        faltam -= n;
    }
    NSData *d = nil;
    uint32_t *crua = NULL;
    int quantos = 0;
    if (ok && chromaprint_finish(c) && chromaprint_get_raw_fingerprint(c, &crua, &quantos)) {
        char *comprimida = NULL;
        int bytes = 0;
        // Uma faixa curta de mais dá zero elementos: guarda-se vazia, para não
        // se voltar a ler em cada passagem.
        if (quantos == 0) d = [NSData data];
        else if (chromaprint_encode_fingerprint(crua, quantos, CHROMAPRINT_ALGORITHM_DEFAULT, &comprimida, &bytes, 0)) {
            d = [NSData dataWithBytes:comprimida length:(NSUInteger)bytes];
            chromaprint_dealloc(comprimida);
        }
        chromaprint_dealloc(crua);
    }
    if (c) chromaprint_free(c);
    free(x);
    ExtAudioFileDispose(f);
    return d;
}

static int ZPModoImprimir(NSString *base, double minutos) {
    if (gPar == 1) setpriority(PRIO_DARWIN_PROCESS, 0, PRIO_DARWIN_BG);
    sqlite3 *db = ZPAbrirBase(base);
    if (!db) return 1;
    NSMutableArray<NSArray *> *porFazer = [NSMutableArray array];
    sqlite3_stmt *s = NULL;
    const char *sql =
        "SELECT m.id, f.caminho, f.md5_audio"
        "  FROM musicas m JOIN ficheiros f ON f.id = " kFicheiroPreferido
        "  LEFT JOIN impressoes i ON i.musica = m.id"
        " WHERE i.musica IS NULL OR i.md5_audio <> f.md5_audio"
        " ORDER BY f.caminho";
    if (sqlite3_prepare_v2(db, sql, -1, &s, NULL) != SQLITE_OK) {
        fprintf(stderr, "%s\n", sqlite3_errmsg(db)); sqlite3_close(db); return 1;
    }
    while (sqlite3_step(s) == SQLITE_ROW) [porFazer addObject:@[ZPTexto(s, 0), ZPTexto(s, 1), ZPTexto(s, 2)]];
    sqlite3_finalize(s);
    s = NULL;
    if (!porFazer.count) { printf("nada por imprimir\n"); sqlite3_close(db); return 0; }
    if (sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO impressoes (musica, md5_audio, impressao) VALUES (?, ?, ?)", -1, &s, NULL) != SQLITE_OK) {
        fprintf(stderr, "%s\n", sqlite3_errmsg(db)); sqlite3_close(db); return 1;
    }
    // Aos lotes: calculam-se fora da base e gravam-se juntas numa transacção
    // curta, que não prende o tocaTintas.
    const double t0 = ZPAgora();
    const NSUInteger lote = 16 * gPar;
    NSUInteger novas = 0, falhas = 0;
    for (NSUInteger de = 0; de < porFazer.count; de += lote) {
        if (minutos > 0.0 && ZPAgora() - t0 > minutos * 60.0) break;
        @autoreleasepool {
            NSArray<NSArray *> *faixas = [porFazer subarrayWithRange:NSMakeRange(de, MIN(lote, porFazer.count - de))];
            NSMutableDictionary<NSNumber *, NSData *> *feitas = [NSMutableDictionary dictionary];
            NSOperationQueue *fila = [[NSOperationQueue alloc] init];
            fila.maxConcurrentOperationCount = (NSInteger)gPar;
            fila.qualityOfService = gPar == 1 ? NSQualityOfServiceBackground : NSQualityOfServiceUtility;
            for (NSUInteger k = 0; k < faixas.count; ++k) {
                [fila addOperationWithBlock:^{
                    ZPAquecer(faixas[k][1], 20 << 20);   // chega para os dois minutos
                    NSData *d = ZPImpressaoDaFaixa(faixas[k][1]);
                    if (d) @synchronized (feitas) { feitas[@(k)] = d; }
                }];
            }
            [fila waitUntilAllOperationsAreFinished];
            BOOL aberta = sqlite3_exec(db, "BEGIN IMMEDIATE", NULL, NULL, NULL) == SQLITE_OK;
            NSUInteger gravadas = 0;
            for (NSUInteger k = 0; k < faixas.count; ++k) {
                NSData *d = feitas[@(k)];
                if (!d) { fprintf(stderr, "  sem impressão: %s\n", [faixas[k][1] UTF8String]); ++falhas; continue; }
                sqlite3_reset(s);
                sqlite3_bind_text(s, 1, [faixas[k][0] UTF8String], -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(s, 2, [faixas[k][2] UTF8String], -1, SQLITE_TRANSIENT);
                if (d.length) sqlite3_bind_blob(s, 3, d.bytes, (int)d.length, SQLITE_TRANSIENT);
                else sqlite3_bind_zeroblob(s, 3, 0);
                if (aberta && sqlite3_step(s) == SQLITE_DONE) ++gravadas;
                else { fprintf(stderr, "Não consegui guardar a impressão de %s: %s\n", [faixas[k][1] UTF8String], sqlite3_errmsg(db)); ++falhas; }
            }
            sqlite3_reset(s);
            if (aberta && sqlite3_exec(db, "COMMIT", NULL, NULL, NULL) != SQLITE_OK) {
                fprintf(stderr, "Não consegui guardar um lote: %s\n", sqlite3_errmsg(db));
                sqlite3_exec(db, "ROLLBACK", NULL, NULL, NULL);
                falhas += gravadas;
                gravadas = 0;
            }
            novas += gravadas;
            if (gPar > 1 && (de / lote) % 16 == 15) { printf("%lu/%lu  %.0f s\n", (unsigned long)(de + faixas.count), (unsigned long)porFazer.count, ZPAgora() - t0); fflush(stdout); }
        }
    }
    sqlite3_finalize(s);
    printf("impressões: %lu de %lu em %.0f s; %lu falhas\n", (unsigned long)novas, (unsigned long)porFazer.count, ZPAgora() - t0, (unsigned long)falhas);
    sqlite3_close(db);
    return 0;
}

#pragma mark Medir

// As medidas de cada música: o que se pode dizer dela em palavras (depressa,
// menor, despida, sem pulso certo), ao contrário das assinaturas do CLAP, que
// juntam o que se parece sem dizer porquê. É a primeira camada do idioma dos
// estilos (pedido do ZP a 2026-12-27 para o fado, a 2026-12-31 para tudo): o
// «retrato» compara as de um género, de um intérprete ou de uma lista com as do
// resto da fonoteca. Medem-se sobre a mistura; o que é só da voz (vibrato,
// melisma, o atraso em relação à viola) precisa dela separada, e não está aqui.
enum { kVersaoDasMedidas = 1, kFFTMed = 2048, kPassoMed = 512, kFaixasMed = 36 };
static const double kTaxaMed = 22050.0, kSegundosMed = 300.0;
typedef struct { double tempo, pulso, rubato, ataques, clareza, dinamica, brilho, grave, aspereza; int tom, menor; float croma[12]; int segundos; uint8_t cromas[300 * 12]; } ZPMedidas;

static int ZPPorFloat(const void *a, const void *b) { const float x = *(const float *)a, y = *(const float *)b; return x < y ? -1 : x > y; }
static float ZPPercentil(const float *v, NSUInteger n, double p) {
    if (!n) return 0;
    float *c = malloc(n * sizeof(float));
    memcpy(c, v, n * sizeof(float));
    qsort(c, n, sizeof(float), ZPPorFloat);
    const float r = c[(NSUInteger)(p * (double)(n - 1) + 0.5)];
    free(c);
    return r;
}

// Mono a 22,05 kHz, até cinco minutos a partir do princípio.
static float *ZPLerParaMedir(NSString *caminho, NSUInteger *quantas) {
    ExtAudioFileRef f = NULL;
    if (ExtAudioFileOpenURL((__bridge CFURLRef)[NSURL fileURLWithPath:caminho], &f) != noErr) return NULL;
    AudioStreamBasicDescription fmt = {0};
    UInt32 t = sizeof(fmt);
    ExtAudioFileGetProperty(f, kExtAudioFileProperty_FileDataFormat, &t, &fmt);
    const UInt32 canais = MAX(fmt.mChannelsPerFrame, 1u);
    AudioStreamBasicDescription cliente = {
        .mSampleRate = kTaxaMed, .mFormatID = kAudioFormatLinearPCM, .mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
        .mBytesPerPacket = 4 * canais, .mFramesPerPacket = 1, .mBytesPerFrame = 4 * canais, .mChannelsPerFrame = canais, .mBitsPerChannel = 32,
    };
    enum { kBloco = 32768 };
    const NSUInteger maximo = (NSUInteger)(kSegundosMed * kTaxaMed);
    float *x = malloc(sizeof(float) * kBloco * canais), *mono = malloc(sizeof(float) * maximo);
    BOOL ok = x && mono && ExtAudioFileSetProperty(f, kExtAudioFileProperty_ClientDataFormat, sizeof(cliente), &cliente) == noErr;
    NSUInteger n = 0;
    while (ok && n < maximo) {
        UInt32 k = (UInt32)MIN((NSUInteger)kBloco, maximo - n);
        AudioBufferList l = { .mNumberBuffers = 1, .mBuffers = {{ canais, k * 4 * canais, x }} };
        ok = ExtAudioFileRead(f, &k, &l) == noErr;
        if (!ok || k == 0) break;
        for (UInt32 i = 0; i < k; ++i) { float soma = 0; for (UInt32 c = 0; c < canais; ++c) soma += x[i * canais + c]; mono[n + i] = soma / canais; }
        n += k;
    }
    free(x);
    ExtAudioFileDispose(f);
    if (!ok) { free(mono); return NULL; }
    *quantas = n;
    return mono;
}

// A autocorrelação de e[0..n) no atraso d, por amostra.
static double ZPAutocorrelacao(const float *e, NSInteger n, NSInteger d) {
    if (d >= n) return 0;
    float r = 0;
    vDSP_dotpr(e, 1, e + d, 1, &r, (vDSP_Length)(n - d));
    return (double)r / (double)(n - d);
}

static BOOL ZPMedirMono(const float *x, NSUInteger n, ZPMedidas *m) {
    memset(m, 0, sizeof(*m));
    const NSInteger quadros = n > kFFTMed ? (NSInteger)((n - kFFTMed) / kPassoMed + 1) : 0;
    const double porSegundo = kTaxaMed / kPassoMed;
    if (quadros < (NSInteger)(15 * porSegundo)) return NO;   // menos de 15 s: não há que medir
    enum { kMeia = kFFTMed / 2 };
    const vDSP_Length log2n = 11;
    FFTSetup fft = vDSP_create_fftsetup(log2n, kFFTRadix2);
    float janela[kFFTMed], bloco[kFFTMed], re[kMeia], im[kMeia], mag[kMeia];
    vDSP_hann_window(janela, kFFTMed, vDSP_HANN_NORM);
    // 36 faixas em escala logarítmica, de 60 Hz a 10 kHz, para os ataques.
    int daFaixa[kMeia];
    for (int k = 0; k < kMeia; ++k) {
        const double hz = k * kTaxaMed / kFFTMed;
        daFaixa[k] = hz < 60 ? -1 : MIN((int)(kFaixasMed * log(hz / 60.0) / log(10000.0 / 60.0)), kFaixasMed - 1);
    }
    float *ataque = calloc((size_t)quadros, sizeof(float)), *nivel = calloc((size_t)quadros, sizeof(float));
    float *centro = calloc((size_t)quadros, sizeof(float)), *plano = calloc((size_t)quadros, sizeof(float));
    float antes[kFaixasMed] = {0};
    double graves = 0, energia = 0, fino[120] = {0};   // croma de 10 em 10 cêntimos
    float *porSeg = calloc(300 * 120, sizeof(float));   // o mesmo, segundo a segundo
    NSInteger comSom = 0;
    for (NSInteger q = 0; q < quadros; ++q) {
        const float *a = x + q * kPassoMed;
        float rms = 0;
        vDSP_rmsqv(a, 1, &rms, kFFTMed);
        nivel[q] = 20.0f * log10f(MAX(rms, 1e-7f));
        vDSP_vmul(a, 1, janela, 1, bloco, 1, kFFTMed);
        DSPSplitComplex z = { re, im };
        vDSP_ctoz((const DSPComplex *)bloco, 2, &z, 1, kMeia);
        vDSP_fft_zrip(fft, &z, 1, log2n, FFT_FORWARD);
        im[0] = 0;
        vDSP_zvabs(&z, 1, mag, 1, kMeia);
        float faixas[kFaixasMed] = {0};
        double soma = 0, pesada = 0, logs = 0, lin = 0;
        int nl = 0;
        for (int k = 1; k < kMeia; ++k) {
            const double hz = k * kTaxaMed / kFFTMed, e = (double)mag[k] * mag[k];
            if (daFaixa[k] >= 0) faixas[daFaixa[k]] += mag[k];
            soma += mag[k]; pesada += mag[k] * hz;
            energia += e; if (hz < 200) graves += e;
            if (hz >= 200 && hz <= 8000) { logs += log(e + 1e-12); lin += e + 1e-12; ++nl; }
            // As notas: os picos entre 100 Hz e 2 kHz, com a altura afinada pelos vizinhos.
            if (hz > 100 && hz < 2000 && k + 1 < kMeia && mag[k] > mag[k - 1] && mag[k] >= mag[k + 1]) {
                const double l = log(mag[k - 1] + 1e-9), c = log(mag[k] + 1e-9), d = log(mag[k + 1] + 1e-9), den = l - 2 * c + d;
                const double delta = fabs(den) > 1e-9 ? 0.5 * (l - d) / den : 0.0;
                const double nota = 12.0 * log2((k + delta) * kTaxaMed / kFFTMed / 261.625565) + 120.0;
                const int f = (int)floor(fmod(nota, 12.0) * 10.0 + 0.5) % 120;
                fino[f] += sqrt(mag[k]);
                porSeg[MIN((int)(q / porSegundo), 299) * 120 + f] += sqrtf(mag[k]);
            }
        }
        double fluxo = 0;
        for (int b = 0; b < kFaixasMed; ++b) {
            const float l = log1pf(20.0f * faixas[b]);
            if (q > 0) fluxo += MAX(l - antes[b], 0.0f);
            antes[b] = l;
        }
        ataque[q] = (float)(fluxo / kFaixasMed);
        if (nivel[q] > -60 && nl > 0 && soma > 0) {
            centro[comSom] = (float)(pesada / soma);
            plano[comSom++] = (float)(exp(logs / nl) / (lin / nl));
        }
    }
    vDSP_destroy_fftsetup(fft);
    const BOOL temSom = comSom > quadros / 4;
    if (temSom) {
        m->brilho = ZPPercentil(centro, (NSUInteger)comSom, 0.5);
        m->aspereza = ZPPercentil(plano, (NSUInteger)comSom, 0.5);
        m->grave = energia > 0 ? graves / energia : 0;
        // A dinâmica: entre o piano e o forte, em blocos de 0,4 s, sem as pausas.
        const NSInteger porBloco = (NSInteger)(0.4 * porSegundo);
        float *blocos = malloc(sizeof(float) * (size_t)(quadros / porBloco + 1)), forte = ZPPercentil(nivel, (NSUInteger)quadros, 0.95);
        NSUInteger nb = 0;
        for (NSInteger q = 0; q + porBloco <= quadros; q += porBloco) {
            float media = 0;
            vDSP_meanv(nivel + q, 1, &media, (vDSP_Length)porBloco);
            if (media > forte - 40) blocos[nb++] = media;
        }
        m->dinamica = ZPPercentil(blocos, nb, 0.95) - ZPPercentil(blocos, nb, 0.10);
        free(blocos);

        // Os ataques: máximos locais acima do que vai à volta.
        const NSInteger volta = (NSInteger)(0.5 * porSegundo);
        NSInteger quantos = 0, ultimo = -10;
        float *liso = calloc((size_t)quadros, sizeof(float));
        double corre = 0;
        for (NSInteger q = 0; q < quadros; ++q) {   // média móvel de um segundo
            corre += ataque[q];
            if (q > 2 * volta) corre -= ataque[q - 2 * volta - 1];
            if (q >= volta) liso[q - volta] = (float)(corre / MIN(q + 1, 2 * volta + 1));
        }
        for (NSInteger q = MAX(quadros - volta, 0); q < quadros; ++q) liso[q] = liso[MAX(quadros - volta - 1, 0)];
        for (NSInteger q = 2; q + 2 < quadros; ++q) {
            if (ataque[q] > ataque[q - 1] && ataque[q] >= ataque[q + 1] && ataque[q] >= ataque[q - 2] && ataque[q] >= ataque[q + 2]
                && ataque[q] > 1.4f * liso[q] + 0.02f && q - ultimo >= 3) { ++quantos; ultimo = q; }
        }
        m->ataques = quantos / (quadros / porSegundo);

        // O tempo: o atraso (0,3 a 1,5 s) com que os ataques mais se repetem, com
        // preferência suave por 110 pulsações. Conta também o dobro do atraso.
        for (NSInteger q = 0; q < quadros; ++q) liso[q] = ataque[q] - liso[q];
        const NSInteger d0 = (NSInteger)(0.3 * porSegundo), d1 = (NSInteger)(1.5 * porSegundo);
        const double r0 = ZPAutocorrelacao(liso, quadros, 0);
        double melhor = -1, ac[256] = {0};
        NSInteger dMelhor = d0;
        for (NSInteger d = d0; d <= 2 * d1 + 1; ++d) ac[d] = ZPAutocorrelacao(liso, quadros, d);
        for (NSInteger d = d0; d <= d1; ++d) {
            const double oitavas = log2(d / porSegundo / (60.0 / 110.0));
            const double v = (ac[d] + 0.5 * MAX(ac[2 * d], ac[2 * d + 1])) * exp(-0.5 * oitavas * oitavas / 0.8);
            if (v > melhor) { melhor = v; dMelhor = d; }
        }
        double fina = dMelhor;
        if (dMelhor > d0) {
            const double l = ac[dMelhor - 1], c = ac[dMelhor], d = ac[dMelhor + 1], den = l - 2 * c + d;
            if (den < 0) fina += MIN(MAX(0.5 * (l - d) / den, -0.5), 0.5);
        }
        m->tempo = 60.0 * porSegundo / fina;
        m->pulso = r0 > 0 ? MIN(MAX(ac[dMelhor] / r0, 0.0), 1.0) : 0.0;
        // O rubato: o mesmo atraso procurado em janelas de 8 s, a ±20 %.
        const NSInteger J = (NSInteger)(8 * porSegundo), a0 = MAX((NSInteger)(fina * 0.8), 2), a1 = (NSInteger)(fina * 1.2) + 1;
        double s1 = 0, s2 = 0, sp = 0;
        for (NSInteger q = 0; q + J <= quadros; q += J / 2) {
            double mv = 0, md = 0, bv[256] = {0};
            NSInteger mi = 0;
            for (NSInteger d = a0 - 1; d <= a1 + 1; ++d) bv[d] = ZPAutocorrelacao(liso + q, J, d);
            for (NSInteger d = a0; d <= a1; ++d) if (bv[d] > mv) { mv = bv[d]; mi = d; }
            if (mi == 0) continue;
            const double den = bv[mi - 1] - 2 * bv[mi] + bv[mi + 1];
            md = mi + (den < 0 ? MIN(MAX(0.5 * (bv[mi - 1] - bv[mi + 1]) / den, -0.5), 0.5) : 0);
            s1 += mv * md; s2 += mv * md * md; sp += mv;
        }
        if (sp > 0) { const double me = s1 / sp; m->rubato = 100.0 * sqrt(MAX(s2 / sp - me * me, 0.0)) / me; }
        free(liso);

        // O tom: primeiro a afinação da gravação (os vinis e as fitas não estão a
        // 440), depois os perfis de Krumhansl.
        double cs = 0, sn = 0;
        for (int f = 0; f < 120; ++f) { const double w = 2 * M_PI * (f % 10) / 10.0; cs += fino[f] * cos(w); sn += fino[f] * sin(w); }
        const int desvio = (int)floor(10.0 * atan2(sn, cs) / (2 * M_PI) + 0.5);
        double total = 0, c12[12] = {0};
        for (int f = 0; f < 120; ++f) { const int g = ((f - desvio + 5 + 120) % 120) / 10; c12[g] += fino[f]; total += fino[f]; }
        for (int k = 0; k < 12; ++k) m->croma[k] = total > 0 ? (float)(c12[k] / total) : 0;
        m->segundos = MIN((int)(quadros / porSegundo), 300);
        for (int t = 0; t < m->segundos; ++t) {
            float c[12] = {0}, maior = 0;
            for (int f = 0; f < 120; ++f) c[((f - desvio + 5 + 120) % 120) / 10] += porSeg[t * 120 + f];
            for (int k = 0; k < 12; ++k) maior = MAX(maior, c[k]);
            for (int k = 0; k < 12; ++k) m->cromas[t * 12 + k] = maior > 0 ? (uint8_t)(255.0f * c[k] / maior) : 0;
        }
        static const double perfil[2][12] = { { 6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88 },
                                              { 6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17 } };
        double primeiro = -2, segundo = -2;
        for (int modo = 0; modo < 2; ++modo) for (int t = 0; t < 12; ++t) {
            double ma = 0, mb = 0, ab = 0, aa = 0, bb = 0;
            for (int k = 0; k < 12; ++k) { ma += c12[k] / 12; mb += perfil[modo][k] / 12; }
            for (int k = 0; k < 12; ++k) { const double u = c12[(k + t) % 12] - ma, v = perfil[modo][k] - mb; ab += u * v; aa += u * u; bb += v * v; }
            const double c = aa > 0 ? ab / sqrt(aa * bb) : 0;
            if (c > primeiro) { segundo = primeiro; primeiro = c; m->tom = t; m->menor = modo; } else if (c > segundo) segundo = c;
        }
        m->clareza = primeiro - segundo;
    }
    free(ataque); free(nivel); free(centro); free(plano); free(porSeg);
    return temSom;
}

#pragma mark - Escutar o Música

// As notas do que o Música está a tocar, para as faixas que não têm ficheiro. O
// som fica só na memória, e deita-se fora assim que as notas estão tiradas.
// Acaba quando a entrada diz «fim» (escreve as notas: 12 bytes por segundo, até
// 300 s) ou se fecha sem o dizer (a faixa foi saltada: não escreve nada).
typedef struct { float *mono; NSUInteger maximo, n, mudas; double taxa; _Atomic BOOL cheio; } ZPEscuta;

static OSStatus ZPEscutarBloco(AudioObjectID d, const AudioTimeStamp *t, const AudioBufferList *e, const AudioTimeStamp *te, AudioBufferList *s, const AudioTimeStamp *ts, void *cliente) {
    ZPEscuta *u = cliente;
    if (!e || e->mNumberBuffers == 0 || !e->mBuffers[0].mData || u->cheio) return noErr;
    const AudioBuffer *b = &e->mBuffers[0];
    const UInt32 canais = b->mNumberChannels ?: 1, tramas = b->mDataByteSize / (4 * canais);
    const float *x = b->mData, *y = e->mNumberBuffers > 1 ? e->mBuffers[1].mData : NULL;
    for (UInt32 i = 0; i < tramas; ++i) {
        float v = canais > 1 ? 0.5f * (x[i * canais] + x[i * canais + 1]) : y ? 0.5f * (x[i] + y[i]) : x[i];
        // Os zeros do arranque e das pausas não são música: só se aceitam dois segundos seguidos.
        if (v == 0) { if (u->n == 0 || ++u->mudas > (NSUInteger)(2 * u->taxa)) continue; } else u->mudas = 0;
        if (u->n >= u->maximo) { u->cheio = YES; break; }
        u->mono[u->n++] = v;
    }
    return noErr;
}

typedef struct { const float *x; UInt32 faltam; } ZPPorConverter;
static OSStatus ZPDarAoConversor(AudioConverterRef c, UInt32 *pacotes, AudioBufferList *l, AudioStreamPacketDescription **d, void *cliente) {
    ZPPorConverter *p = cliente;
    *pacotes = MIN(*pacotes, p->faltam);
    l->mBuffers[0] = (AudioBuffer){ 1, *pacotes * 4, (void *)p->x };
    p->x += *pacotes; p->faltam -= *pacotes;
    return noErr;
}

static int ZPModoEscutar(pid_t pid, BOOL calado) {
    AudioObjectID processo = kAudioObjectUnknown, tap = kAudioObjectUnknown, agregado = kAudioObjectUnknown;
    UInt32 t = sizeof(processo);
    AudioObjectPropertyAddress e = { kAudioHardwarePropertyTranslatePIDToProcessObject, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    AudioObjectGetPropertyData(kAudioObjectSystemObject, &e, sizeof(pid), &pid, &t, &processo);
    if (processo == kAudioObjectUnknown) { fprintf(stderr, "escutar: o processo %d não está a tocar\n", pid); return 3; }
    CATapDescription *descricao = [[CATapDescription alloc] initStereoMixdownOfProcesses:@[ @(processo) ]];
    descricao.name = @"tocaTintas — ouvido"; descricao.privateTap = YES;
    if (calado) descricao.muteBehavior = CATapMutedWhenTapped;   // ensaio: escuta sem se ouvir
    OSStatus estado = AudioHardwareCreateProcessTap(descricao, &tap);
    if (estado != noErr) { fprintf(stderr, "escutar: sem acesso ao som (%d)\n", (int)estado); return 4; }
    AudioStreamBasicDescription f = {0};
    t = sizeof(f); e.mSelector = kAudioTapPropertyFormat;
    AudioObjectGetPropertyData(tap, &e, 0, NULL, &t, &f);
    ZPEscuta u = { .taxa = f.mSampleRate > 0 ? f.mSampleRate : 48000.0 };
    u.maximo = (NSUInteger)(kSegundosMed * u.taxa);
    u.mono = malloc(u.maximo * sizeof(float));
    estado = AudioHardwareCreateAggregateDevice((__bridge CFDictionaryRef)@{ @kAudioAggregateDeviceNameKey: @"tocaTintas — ouvido", @kAudioAggregateDeviceUIDKey: NSUUID.UUID.UUIDString,
        @kAudioAggregateDeviceIsPrivateKey: @YES, @kAudioAggregateDeviceTapAutoStartKey: @YES, @kAudioAggregateDeviceTapListKey: @[ @{ @kAudioSubTapUIDKey: descricao.UUID.UUIDString } ] }, &agregado);
    AudioDeviceIOProcID proc = NULL;
    if (estado == noErr) estado = AudioDeviceCreateIOProcID(agregado, ZPEscutarBloco, &u, &proc);
    if (estado == noErr) estado = AudioDeviceStart(agregado, proc);
    char linha[16] = {0};
    const BOOL fim = estado == noErr && fgets(linha, sizeof(linha), stdin) && strncmp(linha, "fim", 3) == 0;
    if (proc) { AudioDeviceStop(agregado, proc); AudioDeviceDestroyIOProcID(agregado, proc); }
    if (agregado != kAudioObjectUnknown) AudioHardwareDestroyAggregateDevice(agregado);
    AudioHardwareDestroyProcessTap(tap);
    int saida = estado == noErr ? 0 : 4;
    if (fim && u.n < (NSUInteger)(20 * u.taxa)) { fprintf(stderr, "escutar: só %.0f s com som\n", u.n / u.taxa); saida = 5; }
    else if (fim) {
        AudioStreamBasicDescription de = { .mSampleRate = u.taxa, .mFormatID = kAudioFormatLinearPCM, .mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            .mBytesPerPacket = 4, .mFramesPerPacket = 1, .mBytesPerFrame = 4, .mChannelsPerFrame = 1, .mBitsPerChannel = 32 }, para = de;
        para.mSampleRate = kTaxaMed;
        AudioConverterRef c = NULL;
        UInt32 n = (UInt32)(u.n * kTaxaMed / u.taxa);
        float *x = malloc(n * sizeof(float));
        ZPPorConverter p = { u.mono, (UInt32)u.n };
        AudioBufferList l = { .mNumberBuffers = 1, .mBuffers = {{ 1, n * 4, x }} };
        ZPMedidas m;
        if (AudioConverterNew(&de, &para, &c) == noErr && AudioConverterFillComplexBuffer(c, ZPDarAoConversor, &p, &n, &l, NULL) == noErr && ZPMedirMono(x, n, &m))
            fwrite(m.cromas, 12, (size_t)m.segundos, stdout);
        else saida = 5;
        if (c) AudioConverterDispose(c);
        free(x);
    }
    free(u.mono);
    return saida;
}

static int ZPModoMedir(NSString *base, double minutos) {
    if (gPar == 1) setpriority(PRIO_DARWIN_PROCESS, 0, PRIO_DARWIN_BG);
    sqlite3 *db = ZPAbrirBase(base);
    if (!db) return 1;
    NSMutableArray<NSArray *> *porFazer = [NSMutableArray array];
    sqlite3_stmt *s = NULL;
    const char *sql =
        "SELECT m.id, f.caminho, f.md5_audio FROM musicas m JOIN ficheiros f ON f.id = " kFicheiroPreferido
        "  LEFT JOIN medidas i ON i.musica = m.id"
        " WHERE i.musica IS NULL OR i.md5_audio <> f.md5_audio OR i.versao <> ?"
        " ORDER BY (SELECT COUNT(*) FROM musicas o WHERE o.artista = m.artista AND o.titulo = m.titulo) > 1 DESC, f.caminho";   // as versões primeiro
    if (sqlite3_prepare_v2(db, sql, -1, &s, NULL) != SQLITE_OK) { fprintf(stderr, "%s\n", sqlite3_errmsg(db)); sqlite3_close(db); return 1; }
    sqlite3_bind_int(s, 1, kVersaoDasMedidas);
    while (sqlite3_step(s) == SQLITE_ROW) [porFazer addObject:@[ZPTexto(s, 0), ZPTexto(s, 1), ZPTexto(s, 2)]];
    sqlite3_finalize(s);
    if (!porFazer.count) { printf("nada por medir\n"); sqlite3_close(db); return 0; }
    s = NULL;
    if (sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO medidas (musica, md5_audio, versao, tempo, pulso, rubato, ataques, tom, menor, clareza,"
                               " dinamica, brilho, grave, aspereza, croma, cromas) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)", -1, &s, NULL) != SQLITE_OK) {
        fprintf(stderr, "%s\n", sqlite3_errmsg(db)); sqlite3_close(db); return 1;
    }
    const double t0 = ZPAgora();
    const NSUInteger lote = 16 * gPar;
    NSUInteger novas = 0, falhas = 0;
    for (NSUInteger de = 0; de < porFazer.count; de += lote) {
        if (minutos > 0.0 && ZPAgora() - t0 > minutos * 60.0) break;
        @autoreleasepool {
            NSArray<NSArray *> *faixas = [porFazer subarrayWithRange:NSMakeRange(de, MIN(lote, porFazer.count - de))];
            NSMutableDictionary<NSNumber *, NSData *> *feitas = [NSMutableDictionary dictionary];
            NSOperationQueue *fila = [[NSOperationQueue alloc] init];
            fila.maxConcurrentOperationCount = (NSInteger)gPar;
            fila.qualityOfService = gPar == 1 ? NSQualityOfServiceBackground : NSQualityOfServiceUtility;
            for (NSUInteger k = 0; k < faixas.count; ++k) {
                [fila addOperationWithBlock:^{
                    NSUInteger n = 0;
                    ZPAquecer(faixas[k][1], 64 << 20);
                    float *x = ZPLerParaMedir(faixas[k][1], &n);
                    if (!x) return;
                    ZPMedidas m;
                    // Curta de mais ou muda: fica vazia, para não se voltar a ler.
                    NSData *d = ZPMedirMono(x, n, &m) ? [NSData dataWithBytes:&m length:sizeof(m)] : [NSData data];
                    free(x);
                    @synchronized (feitas) { feitas[@(k)] = d; }
                }];
            }
            [fila waitUntilAllOperationsAreFinished];
            const BOOL aberta = sqlite3_exec(db, "BEGIN IMMEDIATE", NULL, NULL, NULL) == SQLITE_OK;
            NSUInteger gravadas = 0;
            for (NSUInteger k = 0; k < faixas.count; ++k) {
                NSData *d = feitas[@(k)];
                if (!d) { fprintf(stderr, "  sem medidas: %s\n", [faixas[k][1] UTF8String]); ++falhas; continue; }
                sqlite3_reset(s);
                sqlite3_clear_bindings(s);
                sqlite3_bind_text(s, 1, [faixas[k][0] UTF8String], -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(s, 2, [faixas[k][2] UTF8String], -1, SQLITE_TRANSIENT);
                sqlite3_bind_int(s, 3, kVersaoDasMedidas);
                if (d.length) {
                    const ZPMedidas *m = d.bytes;
                    const double v[] = { m->tempo, m->pulso, m->rubato, m->ataques, m->tom, m->menor, m->clareza, m->dinamica, m->brilho, m->grave, m->aspereza };
                    for (int c = 0; c < 11; ++c) sqlite3_bind_double(s, 4 + c, v[c]);
                    sqlite3_bind_blob(s, 15, m->croma, sizeof(m->croma), SQLITE_TRANSIENT);
                    sqlite3_bind_blob(s, 16, m->cromas, m->segundos * 12, SQLITE_TRANSIENT);
                }
                if (aberta && sqlite3_step(s) == SQLITE_DONE) ++gravadas; else ++falhas;
            }
            sqlite3_reset(s);
            if (aberta && sqlite3_exec(db, "COMMIT", NULL, NULL, NULL) != SQLITE_OK) { sqlite3_exec(db, "ROLLBACK", NULL, NULL, NULL); falhas += gravadas; gravadas = 0; }
            novas += gravadas;
        }
    }
    sqlite3_finalize(s);
    printf("medidas: %lu de %lu em %.0f s; %lu falhas\n", (unsigned long)novas, (unsigned long)porFazer.count, ZPAgora() - t0, (unsigned long)falhas);
    sqlite3_close(db);
    return 0;
}

#pragma mark Importar

// Os vectores do ensaio (saída.f32 + saída.ids, feitos a partir de lista.tsv)
// passam para a base sem se voltar a ler o disco. O md5 é o do ficheiro que a
// lista dizia; uma faixa que a base já não conheça por esse caminho fica de fora
// e o «actualizar» trata dela.
static int ZPModoImportar(NSString *base, NSString *lista, NSString *saida) {
    NSString *texto = [NSString stringWithContentsOfFile:lista encoding:NSUTF8StringEncoding error:NULL];
    NSString *ids = [NSString stringWithContentsOfFile:[saida stringByAppendingString:@".ids"] encoding:NSUTF8StringEncoding error:NULL];
    NSData *vectores = [NSData dataWithContentsOfFile:[saida stringByAppendingString:@".f32"]];
    if (!texto || !ids || !vectores) { fprintf(stderr, "Não consegui ler a lista ou a saída.\n"); return 1; }
    NSMutableDictionary<NSString *, NSString *> *caminhos = [NSMutableDictionary dictionary];
    for (NSString *linha in [texto componentsSeparatedByString:@"\n"]) {
        NSArray<NSString *> *campos = [linha componentsSeparatedByString:@"\t"];
        if (campos.count >= 3) caminhos[campos[0]] = campos[2].precomposedStringWithCanonicalMapping;
    }
    NSMutableArray<NSString *> *ordem = [NSMutableArray array];
    for (NSString *l in [ids componentsSeparatedByString:@"\n"]) if (l.length) [ordem addObject:l];
    if (vectores.length != ordem.count * kDimensao * sizeof(float)) {
        fprintf(stderr, "A saída não bate certo: %lu ids e %lu bytes.\n", (unsigned long)ordem.count, (unsigned long)vectores.length);
        return 1;
    }
    sqlite3 *db = ZPAbrirBase(base);
    if (!db) return 1;
    sqlite3_stmt *s = NULL;
    if (sqlite3_prepare_v2(db, "SELECT md5_audio FROM ficheiros WHERE musica = ? AND caminho = ?", -1, &s, NULL) != SQLITE_OK
        || sqlite3_exec(db, "BEGIN IMMEDIATE", NULL, NULL, NULL) != SQLITE_OK) {
        fprintf(stderr, "%s\n", sqlite3_errmsg(db)); sqlite3_close(db); return 1;
    }
    const float *v = vectores.bytes;
    NSUInteger postas = 0, fora = 0;
    BOOL ok = YES;
    for (NSUInteger i = 0; i < ordem.count && ok; ++i) {
        NSString *mid = ordem[i], *caminho = caminhos[mid];
        NSString *md5 = nil;
        if (caminho) {
            sqlite3_reset(s);
            sqlite3_bind_text(s, 1, mid.UTF8String, -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(s, 2, caminho.UTF8String, -1, SQLITE_TRANSIENT);
            if (sqlite3_step(s) == SQLITE_ROW) md5 = ZPTexto(s, 0);
            sqlite3_reset(s);
        }
        if (!md5.length) { ++fora; continue; }
        ok = ZPGuardarAssinatura(db, mid, md5, v + i * kDimensao);
        if (ok) ++postas;
    }
    sqlite3_finalize(s);
    sqlite3_exec(db, ok ? "COMMIT" : "ROLLBACK", NULL, NULL, NULL);
    sqlite3_close(db);
    if (!ok) { fprintf(stderr, "Nada ficou na base.\n"); return 1; }
    printf("importadas: %lu; de fora (a base já não as conhece por esse caminho): %lu\n", (unsigned long)postas, (unsigned long)fora);
    return 0;
}

#pragma mark Estação

// O título sem o que distingue versões da mesma canção: maiúsculas, acentos, o
// que vem entre parênteses e o « - Remastered 2009» do fim.
// O disco para o limite --por-album, pelas regras de ZPChaveDoAlbum.h: a cópia
// do Música e a do ficheiro são o mesmo disco mesmo que um diga «Faith (2010
// Remastered)» e o outro «Faith», ou «Firewatcher's» e «Firewatcher’s».
static NSString *ZPChaveDoDisco(NSString *artista, NSString *album) {
    return [NSString stringWithFormat:@"%@|%@", ZPChaveComparavel(artista), ZPChaveDoAlbum(album)];
}

static NSString *ZPChaveDoTitulo(NSString *titulo) {
    NSMutableString *t = [[titulo stringByFoldingWithOptions:NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch | NSWidthInsensitiveSearch
                                                      locale:nil] mutableCopy];
    [t replaceOccurrencesOfString:@"[\\(\\[].*?[\\)\\]]" withString:@"" options:NSRegularExpressionSearch range:NSMakeRange(0, t.length)];
    [t replaceOccurrencesOfString:@"\\s+-\\s+.*$" withString:@"" options:NSRegularExpressionSearch range:NSMakeRange(0, t.length)];
    [t replaceOccurrencesOfString:@"[^\\p{L}\\p{N}]+" withString:@"" options:NSRegularExpressionSearch range:NSMakeRange(0, t.length)];
    return t;
}

// A chave do artista (ZPChaveDoArtista) está no ZPChaveDoAlbum.h, com as regras.

static BOOL ZPPareceUUID(NSString *s) {
    return s.length == 36 && [[NSUUID alloc] initWithUUIDString:s] != nil;
}

// O mapa do catálogo (--mapa): um SQLite à parte da fonoteca, com as faixas da
// biblioteca do Música que não têm ficheiro local, assinadas pelo excerto de
// 30 s da loja. Entram na estação como «musica:<persistent ID>», que é o que o
// Música sabe tocar. A semente também pode ser uma delas.
static NSString *gMapa = nil;
static const char * const kModeloDoExcerto = "larger_clap_music/excerto-3x10s@-18LUFS";

static sqlite3 *ZPAbrirMapa(void) {
    sqlite3 *mapa = NULL;
    if (!gMapa.length) return NULL;
    if (sqlite3_open_v2(gMapa.fileSystemRepresentation, &mapa, SQLITE_OPEN_READONLY, NULL) != SQLITE_OK) {
        fprintf(stderr, "Não consegui abrir o mapa «%s»; sigo sem ele.\n", gMapa.UTF8String);
        sqlite3_close(mapa);
        return NULL;
    }
    sqlite3_busy_timeout(mapa, 5000);
    return mapa;
}

static BOOL ZPMapaTemColuna(sqlite3 *db, const char *tabela, const char *coluna);   // definido em «Associar»
static BOOL ZPMapaExecutar(sqlite3 *db, const char *sql, NSArray *valores);           // definido em «Associar»

static float gAncora = 0.08f;   // --ancora: quanto sobe, na semelhança, uma faixa do artista mais vizinho da semente (0 = só o som)
static NSMutableArray<NSString *> *gRumos;   // --rumo: faixas que quem ouve puxou para cima; a estação aproxima-se delas
static NSMutableArray<NSString *> *gLonges;  // --longe: faixas que desmarcou; a estação afasta-se delas
static NSString *gSem;                       // --sem: ficheiro com as faixas que já tocaram, uma por linha, para não voltarem
static NSString *gInfo;                      // --info: onde escrever, para cada linha da estação, artista, título, álbum e semelhança
static NSString *gSementeArtista, *gSementeAlbum, *gSementeTitulo;   // --artista/--album/--titulo no estacao: quem é uma semente que não está na base nem no mapa (o excerto da loja de uma faixa do catálogo)
static NSString *gOrigemDaSemente;           // --origem: dada pela regra desta estação; manda sobre as outras
static NSMutableSet<NSString *> *gSemArtistas;   // --sem-artista: quem não entra nesta estação
static NSString *gOrigens;                   // --origens: o ficheiro das regras de origem (ver «Origens»)
static NSUInteger gOndas = 5;   // --ondas: em quantas voltas à semente se reparte a estação (1 = por ordem de semelhança)
static float gDaSemente = 0.2f;        // --da-semente: que parte da estação é do artista da semente (0 = conta como os outros, até --por-artista)
static float gAncoraDasListas = 0.03f; // --ancora-das-listas: quanto sobe uma faixa que partilhe com a semente a lista mais estreita (0 = nada)
static NSString *gListas;              // --listas: a pasta das M3U8 (omissão: «Listas», ao lado da base)

// A âncora das listas: as M3U8 de quem ouve dizem o que ele junta, e isso o
// som não sabe. Uma faixa que partilhe uma lista com a semente sobe na
// semelhança, tanto mais quanto mais estreita for a lista (Shoegazing (curta)
// diz mais do que Portuguesa): bónus = a × log(n/tamanho) / log(n/10), entre 0
// e 1, e conta a lista mais estreita das que partilham. Ficam de fora as
// «Claude …», as estações gravadas e as de menos de cinco artistas. Lêem-se a
// cada estação: uma lista mudada conta logo. Ensaio de 2026-11-17: com 0,03,
// mais vizinhas da escolha de quem ouve e um pouco menos de descoberta.
static float *ZPBonusDasListas(NSArray<NSArray<NSString *> *> *faixas, NSInteger iSemente, NSString *base) {
    if (gAncoraDasListas <= 0 || iSemente < 0) return NULL;
    NSUInteger n = faixas.count;
    NSString *pasta = gListas.length ? gListas.stringByStandardizingPath
                                     : [base.stringByStandardizingPath.stringByDeletingLastPathComponent stringByAppendingPathComponent:@"Listas"];
    NSArray<NSString *> *nomes = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:pasta error:NULL];
    if (!nomes.count) return NULL;
    // Cada linha de uma M3U8 é um caminho ou «musica:PID».
    NSMutableDictionary<NSString *, NSNumber *> *indice = [NSMutableDictionary dictionaryWithCapacity:n];
    for (NSUInteger i = 0; i < n; ++i) {
        NSString *chave = [faixas[i][0] hasPrefix:@"musica:"] ? faixas[i][0] : faixas[i][4].precomposedStringWithCanonicalMapping;
        indice[chave] = @(i);
    }
    float *bonus = NULL;
    NSMutableArray<NSString *> *daSemente = [NSMutableArray array];
    for (NSString *ficheiro in [nomes sortedArrayUsingSelector:@selector(compare:)]) {
        if (![ficheiro.pathExtension.lowercaseString isEqualToString:@"m3u8"]) continue;
        NSString *nome = ficheiro.stringByDeletingPathExtension.precomposedStringWithCanonicalMapping;
        if ([nome hasPrefix:@"Claude"] || [nome hasPrefix:@"Estação"]) continue;
        NSString *texto = [NSString stringWithContentsOfFile:[pasta stringByAppendingPathComponent:ficheiro] encoding:NSUTF8StringEncoding error:NULL];
        if (!texto) continue;
        NSMutableIndexSet *membros = [NSMutableIndexSet indexSet];
        NSMutableSet<NSString *> *artistas = [NSMutableSet set];
        for (NSString *linha in [texto componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
            NSString *l = [linha stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet].precomposedStringWithCanonicalMapping;
            if (!l.length || [l hasPrefix:@"#"]) continue;
            NSNumber *i = indice[[l componentsSeparatedByString:@"\t"].firstObject];
            if (!i) continue;
            [membros addIndex:i.unsignedIntegerValue];
            [artistas addObject:ZPChaveDoArtista(faixas[i.unsignedIntegerValue][1], faixas[i.unsignedIntegerValue][2])];
        }
        if (![membros containsIndex:(NSUInteger)iSemente] || artistas.count < 5 || membros.count < 10) continue;
        float espec = (float)(log((double)n / membros.count) / log((double)n / 10.0));
        float b = gAncoraDasListas * MIN(MAX(espec, 0.0f), 1.0f);
        if (!bonus) bonus = calloc(n, sizeof(float));
        [membros enumerateIndexesUsingBlock:^(NSUInteger i, BOOL *parar) { if (b > bonus[i]) bonus[i] = b; }];
        [daSemente addObject:[NSString stringWithFormat:@"%@ (%lu, +%.3f)", nome, (unsigned long)membros.count, b]];
    }
    if (daSemente.count) fprintf(stderr, "listas: a semente está em %s\n", [daSemente componentsJoinedByString:@", "].UTF8String);
    return bonus;
}

#pragma mark Origens

// A origem de uma faixa é uma etiqueta GENRE do ficheiro, quando ela diz a
// origem («Fado», «Portuguesa», «Brasileira»…): a primeira que tenha regra,
// senão a primeira de todas. O ficheiro das regras
// (--origens, um JSON) diz o que cada origem admite numa estação, e o que
// admite cada artista que seja excepção:
//     { "origens":  { "Fado": ["Fado", "Fado de Coimbra"], … },
//       "artistas": { "Sérgio Godinho": ["Portuguesa", "Brasileira", "Cabo-verdiana"], … } }
// Uma semente cuja origem (ou artista) não tenha regra dá uma estação sem
// limite, como antes. Numa estação limitada, uma faixa só entra se a origem
// dela estiver na lista; a de uma faixa do Música é a mais frequente entre os
// ficheiros do mesmo artista, e sem ficheiros dele fica de fora.
//
// As etiquetas guardam-se na tabela generos da base, com a data do ficheiro: de
// cada vez só se relêem os que mudaram. «genero» é a primeira GENRE (a que o
// Core Audio dá, e a que a janela das Origens mostra); «todos» são todas, uma
// por linha. Um ficheiro pode ter várias («Rock», «Shoegaze»), e a origem é a
// primeira delas que tenha regra.

// As GENRE de um FLAC, pela ordem do ficheiro, lidas dos comentários Vorbis (o
// Core Audio só dá a primeira). nil se não for um FLAC que se deixe ler.
static NSArray<NSString *> *ZPGenerosDoFLAC(NSString *caminho) {
    FILE *f = fopen(caminho.fileSystemRepresentation, "rb");
    if (!f) return nil;
    NSMutableArray<NSString *> *generos = nil;
    unsigned char cab[4];
    if (fread(cab, 1, 4, f) == 4 && memcmp(cab, "fLaC", 4) == 0) {
        BOOL ultimo = NO;
        while (!ultimo && fread(cab, 1, 4, f) == 4) {
            ultimo = (cab[0] & 0x80) != 0;
            uint32_t tamanho = ((uint32_t)cab[1] << 16) | ((uint32_t)cab[2] << 8) | cab[3];
            if ((cab[0] & 0x7F) != 4) {   // 4: VORBIS_COMMENT
                if (fseeko(f, tamanho, SEEK_CUR) != 0) break;
                continue;
            }
            NSMutableData *dados = [NSMutableData dataWithLength:tamanho];
            if (fread(dados.mutableBytes, 1, tamanho, f) != tamanho) break;
            const unsigned char *p = dados.bytes, *fim = p + tamanho;
            #define ZPLE32(q) ((uint32_t)(q)[0] | ((uint32_t)(q)[1] << 8) | ((uint32_t)(q)[2] << 16) | ((uint32_t)(q)[3] << 24))
            if (fim - p < 4) break;
            uint32_t n = ZPLE32(p); p += 4;
            if ((uint32_t)(fim - p) < n) break;
            p += n;                                    // o vendedor
            if (fim - p < 4) break;
            uint32_t quantos = ZPLE32(p); p += 4;
            generos = [NSMutableArray array];
            for (uint32_t i = 0; i < quantos && fim - p >= 4; ++i) {
                n = ZPLE32(p); p += 4;
                if ((uint32_t)(fim - p) < n) break;
                if (n > 6 && strncasecmp((const char *)p, "GENRE=", 6) == 0) {
                    NSString *g = [[NSString alloc] initWithBytes:p + 6 length:n - 6 encoding:NSUTF8StringEncoding];
                    g = [g stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
                    if (g.length && ![generos containsObject:g]) [generos addObject:g];
                }
                p += n;
            }
            #undef ZPLE32
            break;
        }
    }
    fclose(f);
    return generos;
}

// A primeira GENRE de um ficheiro qualquer, pelo Core Audio (uns 4 ms).
static NSString *ZPGeneroPeloCoreAudio(NSString *caminho) {
    NSString *genero = @"";
    AudioFileID f = NULL;
    if (AudioFileOpenURL((__bridge CFURLRef)[NSURL fileURLWithPath:caminho], kAudioFileReadPermission, 0, &f) == noErr) {
        CFDictionaryRef d = NULL;
        UInt32 tamanho = sizeof(d);
        if (AudioFileGetProperty(f, kAudioFilePropertyInfoDictionary, &tamanho, &d) == noErr && d) {
            NSDictionary *info = (__bridge_transfer NSDictionary *)d;
            id x = info[@kAFInfoDictionary_Genre];
            if ([x isKindOfClass:[NSString class]]) genero = [x stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        }
        AudioFileClose(f);
    }
    return genero;
}

// Caminho → todas as GENRE do ficheiro (vazio se não tiver nenhuma).
static NSDictionary<NSString *, NSArray<NSString *> *> *ZPGenerosDosFicheiros(sqlite3 *db) {
    NSMutableDictionary<NSString *, NSArray<NSString *> *> *generos = [NSMutableDictionary dictionary];
    sqlite3_exec(db, "CREATE TABLE IF NOT EXISTS generos (caminho TEXT PRIMARY KEY, genero TEXT, data REAL NOT NULL, todos TEXT)", NULL, NULL, NULL);
    // A coluna «todos» chegou depois: numa tabela antiga acrescenta-se, e as
    // linhas sem ela relêem-se.
    BOOL temTodos = NO;
    sqlite3_stmt *s = NULL;
    if (sqlite3_prepare_v2(db, "SELECT 1 FROM pragma_table_info('generos') WHERE name = 'todos'", -1, &s, NULL) == SQLITE_OK) {
        temTodos = sqlite3_step(s) == SQLITE_ROW;
    }
    sqlite3_finalize(s);
    if (!temTodos) sqlite3_exec(db, "ALTER TABLE generos ADD COLUMN todos TEXT", NULL, NULL, NULL);
    NSMutableDictionary<NSString *, NSArray *> *guardados = [NSMutableDictionary dictionary];
    if (sqlite3_prepare_v2(db, "SELECT caminho, todos, data FROM generos WHERE todos IS NOT NULL", -1, &s, NULL) == SQLITE_OK) {
        while (sqlite3_step(s) == SQLITE_ROW) guardados[ZPTexto(s, 0)] = @[ZPTexto(s, 1), @(sqlite3_column_double(s, 2))];
    }
    sqlite3_finalize(s);
    NSMutableArray<NSArray *> *novos = [NSMutableArray array];
    if (sqlite3_prepare_v2(db, "SELECT caminho FROM ficheiros WHERE caminho IS NOT NULL", -1, &s, NULL) == SQLITE_OK) {
        while (sqlite3_step(s) == SQLITE_ROW) {
            NSString *caminho = ZPTexto(s, 0);
            struct stat st;
            if (stat(caminho.fileSystemRepresentation, &st) != 0) continue;
            double data = (double)st.st_mtimespec.tv_sec + st.st_mtimespec.tv_nsec / 1e9;
            NSArray *g = guardados[caminho];
            if (g && [g[1] doubleValue] == data) {
                generos[caminho] = [g[0] length] ? [g[0] componentsSeparatedByString:@"\n"] : @[];
                continue;
            }
            NSArray<NSString *> *todos = [caminho.pathExtension.lowercaseString isEqualToString:@"flac"] ? ZPGenerosDoFLAC(caminho) : nil;
            if (!todos) {
                NSString *genero = ZPGeneroPeloCoreAudio(caminho);
                todos = genero.length ? @[genero] : @[];
            }
            generos[caminho] = todos;
            [novos addObject:@[caminho, todos.firstObject ?: @"", [todos componentsJoinedByString:@"\n"], @(data)]];
        }
    }
    sqlite3_finalize(s);
    if (novos.count) {
        sqlite3_exec(db, "BEGIN", NULL, NULL, NULL);
        if (sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO generos (caminho, genero, todos, data) VALUES (?, ?, ?, ?)", -1, &s, NULL) == SQLITE_OK) {
            for (NSArray *g in novos) {
                sqlite3_bind_text(s, 1, [g[0] UTF8String], -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(s, 2, [g[1] UTF8String], -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(s, 3, [g[2] UTF8String], -1, SQLITE_TRANSIENT);
                sqlite3_bind_double(s, 4, [g[3] doubleValue]);
                sqlite3_step(s);
                sqlite3_reset(s);
            }
        }
        sqlite3_finalize(s);
        sqlite3_exec(db, "DELETE FROM generos WHERE caminho NOT IN (SELECT caminho FROM ficheiros WHERE caminho IS NOT NULL)", NULL, NULL, NULL);
        sqlite3_exec(db, "COMMIT", NULL, NULL, NULL);
        fprintf(stderr, "origens: %lu etiquetas lidas de novo\n", (unsigned long)novos.count);
    }
    return generos;
}

// As regras: origem → origens admitidas, e artista (pela chave) → origens admitidas.
static NSDictionary<NSString *, NSString *> *gGenerosDoMusica;    // género do Música → origem
static NSDictionary<NSString *, NSString *> *gArtistasDoMusica;   // chave do artista → origem dada à mão

static BOOL ZPLerRegrasDeOrigem(NSDictionary<NSString *, NSSet<NSString *> *> **origens,
                                NSDictionary<NSString *, NSSet<NSString *> *> **artistas) {
    if (!gOrigens.length) return NO;
    NSData *dados = [NSData dataWithContentsOfFile:gOrigens];
    NSDictionary *j = dados ? [NSJSONSerialization JSONObjectWithData:dados options:0 error:NULL] : nil;
    if (![j isKindOfClass:[NSDictionary class]]) {
        fprintf(stderr, "origens: não consegui ler «%s»; a estação segue sem limite.\n", gOrigens.UTF8String);
        return NO;
    }
    NSMutableDictionary *o = [NSMutableDictionary dictionary], *a = [NSMutableDictionary dictionary];
    for (NSString *grupo in @[@"origens", @"artistas"]) {
        NSDictionary *d = [j[grupo] isKindOfClass:[NSDictionary class]] ? j[grupo] : @{};
        for (NSString *k in d) {
            if (![d[k] isKindOfClass:[NSArray class]]) continue;
            NSMutableSet *admitidas = [NSMutableSet set];
            for (id x in d[k]) if ([x isKindOfClass:[NSString class]]) [admitidas addObject:[x precomposedStringWithCanonicalMapping]];
            if ([grupo isEqualToString:@"origens"]) o[k.precomposedStringWithCanonicalMapping] = admitidas;
            else a[ZPChaveDoArtista(k.precomposedStringWithCanonicalMapping, @"")] = admitidas;
        }
    }
    // A origem das faixas do Música cujo artista não tem ficheiros: dada à mão
    // por artista («artistasDoMusica»), ou pelo género que o Música lhes dá
    // («generosDoMusica»: «MPB» → «Brasileira»).
    NSMutableDictionary *gm = [NSMutableDictionary dictionary], *am = [NSMutableDictionary dictionary];
    NSDictionary *dg = [j[@"generosDoMusica"] isKindOfClass:[NSDictionary class]] ? j[@"generosDoMusica"] : @{};
    for (NSString *k in dg) if ([dg[k] isKindOfClass:[NSString class]] && [dg[k] length]) gm[k.precomposedStringWithCanonicalMapping] = [dg[k] precomposedStringWithCanonicalMapping];
    NSDictionary *da = [j[@"artistasDoMusica"] isKindOfClass:[NSDictionary class]] ? j[@"artistasDoMusica"] : @{};
    for (NSString *k in da) if ([da[k] isKindOfClass:[NSString class]]) am[ZPChaveDoArtista(k.precomposedStringWithCanonicalMapping, @"")] = [da[k] precomposedStringWithCanonicalMapping];
    gGenerosDoMusica = gm;
    gArtistasDoMusica = am;
    *origens = o;
    *artistas = a;
    return YES;
}

static int ZPModoEstacao(NSString *base, NSString *semente, NSUInteger quantas, NSUInteger porArtista, NSUInteger porAlbum) {
    sqlite3 *db = ZPAbrirBase(base);
    if (!db) return 1;
    BOOL sementeDoMusica = [semente hasPrefix:@"musica:"];

    // Quem é a semente: uma música da fonoteca (pelo UUID ou pelo caminho de um
    // dos seus ficheiros) ou um ficheiro qualquer, que a base não conhece.
    NSString *musica = nil, *caminhoDaSemente = nil, *md5 = nil;
    double duracao = 0.0;
    sqlite3_stmt *s = NULL;
    if (ZPPareceUUID(semente)) {
        if (sqlite3_prepare_v2(db, "SELECT m.id, f.caminho, f.md5_audio, COALESCE(m.duracao, 0) FROM musicas m"
                                   " JOIN ficheiros f ON f.id = " kFicheiroPreferido " WHERE m.id = ?", -1, &s, NULL) == SQLITE_OK) {
            sqlite3_bind_text(s, 1, semente.lowercaseString.UTF8String, -1, SQLITE_TRANSIENT);
            if (sqlite3_step(s) == SQLITE_ROW) {
                musica = ZPTexto(s, 0); caminhoDaSemente = ZPTexto(s, 1); md5 = ZPTexto(s, 2); duracao = sqlite3_column_double(s, 3);
            }
        }
        sqlite3_finalize(s);
        if (!musica) { fprintf(stderr, "A fonoteca não tem ficheiro para a música %s.\n", semente.UTF8String); sqlite3_close(db); return 3; }
    } else if (sementeDoMusica) {
        caminhoDaSemente = semente;
    } else {
        caminhoDaSemente = semente.stringByStandardizingPath;
        if (sqlite3_prepare_v2(db, "SELECT f.musica, f.md5_audio, COALESCE(m.duracao, 0) FROM ficheiros f"
                                   " JOIN musicas m ON m.id = f.musica WHERE f.caminho = ?", -1, &s, NULL) == SQLITE_OK) {
            sqlite3_bind_text(s, 1, caminhoDaSemente.precomposedStringWithCanonicalMapping.UTF8String, -1, SQLITE_TRANSIENT);
            if (sqlite3_step(s) == SQLITE_ROW) { musica = ZPTexto(s, 0); md5 = ZPTexto(s, 1); duracao = sqlite3_column_double(s, 2); }
        }
        sqlite3_finalize(s);
    }

    // A assinatura da semente: a da base, ou calculada agora.
    float alvo[kDimensao];
    BOOL temAlvo = NO;
    if (musica) {
        if (sqlite3_prepare_v2(db, "SELECT vector FROM assinaturas WHERE musica = ?1 AND modelo IN (?2, ?3)"
                                   " ORDER BY modelo = ?3 DESC LIMIT 1", -1, &s, NULL) == SQLITE_OK) {
            sqlite3_bind_text(s, 1, musica.UTF8String, -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(s, 2, kModelo, -1, SQLITE_STATIC);
            sqlite3_bind_text(s, 3, kModeloFino, -1, SQLITE_STATIC);
            if (sqlite3_step(s) == SQLITE_ROW && sqlite3_column_bytes(s, 0) == kBytesDaAssinatura) {
                ZPAssinaturaParaVector(sqlite3_column_blob(s, 0), alvo);
                temAlvo = YES;
            }
        }
        sqlite3_finalize(s);
    }
    if (sementeDoMusica) {
        sqlite3 *mapa = ZPAbrirMapa();
        if (mapa && sqlite3_prepare_v2(mapa, "SELECT a.vector FROM assinaturas a JOIN faixas f ON f.id = a.faixa"
                                             " WHERE f.pid = ? AND a.modelo = ?", -1, &s, NULL) == SQLITE_OK) {
            sqlite3_bind_text(s, 1, [semente substringFromIndex:7].UTF8String, -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(s, 2, kModeloDoExcerto, -1, SQLITE_STATIC);
            if (sqlite3_step(s) == SQLITE_ROW && sqlite3_column_bytes(s, 0) == kBytesDaAssinatura) {
                ZPAssinaturaParaVector(sqlite3_column_blob(s, 0), alvo);
                temAlvo = YES;
            }
            sqlite3_finalize(s);
        }
        sqlite3_close(mapa);
        if (!temAlvo) { fprintf(stderr, "O mapa não tem assinatura para «%s».\n", semente.UTF8String); sqlite3_close(db); return 3; }
    }
    if (!temAlvo) {
        gSementeSolta = (musica == nil);
        if (gSementeSolta) duracao = 0.0;   // a do ficheiro
        MLModel *modelo = ZPModeloQuandoPreciso();
        ZPTempos tempos = {0};
        if (!modelo || !ZPVectorDaFaixa(modelo, ZPMelCriar(), caminhoDaSemente, duracao, alvo, &tempos)) {
            fprintf(stderr, "Não consegui tirar a assinatura de «%s».\n", caminhoDaSemente.UTF8String);
            sqlite3_close(db);
            return 3;
        }
        if (musica && md5.length) ZPGuardarAssinatura(db, musica, md5, alvo);
    }

    // Todas as assinaturas, com o que as regras precisam de saber de cada música.
    NSMutableData *vectores = [NSMutableData data];
    NSMutableArray<NSArray<NSString *> *> *faixas = [NSMutableArray array];   // id, artista, álbum, título, caminho
    const char *sql = "SELECT a.musica, a.vector, m.artista, m.album, m.titulo, f.caminho"
                      "  FROM assinaturas a JOIN musicas m ON m.id = a.musica JOIN ficheiros f ON f.id = " kFicheiroPreferido
                      // De cada música a assinatura fina, se já a tiver; senão o esboço.
                      " WHERE a.modelo = ?2 OR (a.modelo = ?1 AND NOT EXISTS"
                      "       (SELECT 1 FROM assinaturas b WHERE b.musica = a.musica AND b.modelo = ?2))";
    if (sqlite3_prepare_v2(db, sql, -1, &s, NULL) != SQLITE_OK) { fprintf(stderr, "%s\n", sqlite3_errmsg(db)); sqlite3_close(db); return 1; }
    sqlite3_bind_text(s, 1, kModelo, -1, SQLITE_STATIC);
    sqlite3_bind_text(s, 2, kModeloFino, -1, SQLITE_STATIC);
    while (sqlite3_step(s) == SQLITE_ROW) {
        if (sqlite3_column_bytes(s, 1) != kBytesDaAssinatura) continue;
        float um[kDimensao];
        ZPAssinaturaParaVector(sqlite3_column_blob(s, 1), um);
        [vectores appendBytes:um length:sizeof(um)];
        [faixas addObject:@[ZPTexto(s, 0), ZPTexto(s, 2), ZPTexto(s, 3), ZPTexto(s, 4), ZPTexto(s, 5)]];
    }
    sqlite3_finalize(s);
    // Uma canção que há em ficheiro não entra pela versão do Música (2026-12-24,
    // 23 dos Blonde Redhead: a do Música concorria com o FLAC e muitas vezes
    // ganhava no filtro dos títulos). Vale a ligação de agora: o mapa guarda a
    // música do dia em que a faixa lá entrou, e um álbum gravado ou comprado
    // depois religa as faixas do Música aos ficheiros sem mudar o mapa. A
    // versão do Música noutro álbum (reedição, colectânea, ao vivo) fica ligada
    // à sua música, por decisão, e continua a entrar.
    NSMutableSet<NSString *> *comFicheiro = [NSMutableSet set];
    if (sqlite3_prepare_v2(db, "SELECT x.pid FROM faixas_musica x WHERE x.pid NOT LIKE 'catalogo:%'"
                               " AND EXISTS (SELECT 1 FROM ficheiros f WHERE f.musica = x.musica AND f.caminho IS NOT NULL)",
                           -1, &s, NULL) == SQLITE_OK) {
        while (sqlite3_step(s) == SQLITE_ROW) [comFicheiro addObject:ZPTexto(s, 0).uppercaseString];
    }
    sqlite3_finalize(s);
    sqlite3_close(db);

    // As do mapa, na mesma lista: o «caminho» delas é «musica:<pid>».
    // Ficam de fora as que o Música não consegue tocar: as que ele próprio dá
    // como já não disponíveis, e as que falharam ao arrancar em dois dias
    // diferentes (ver o modo «falhou»). Um mapa antigo não tem essas colunas.
    sqlite3 *mapa = ZPAbrirMapa();
    BOOL mapaNovo = mapa && ZPMapaTemColuna(mapa, "faixas", "genero");
    const char *doMapa = mapaNovo
        ? "SELECT f.pid, a.vector, f.artista, f.album, f.titulo, COALESCE(f.genero, '') FROM assinaturas a"
          " JOIN faixas f ON f.id = a.faixa WHERE f.pid IS NOT NULL AND a.modelo = ?"
          " AND f.indisponivel_em IS NULL AND COALESCE(f.falhas, 0) < 2"
        : "SELECT f.pid, a.vector, f.artista, f.album, f.titulo, '' FROM assinaturas a"
          " JOIN faixas f ON f.id = a.faixa WHERE f.pid IS NOT NULL AND a.modelo = ?";
    NSMutableDictionary<NSString *, NSString *> *generoNoMusica = [NSMutableDictionary dictionary];   // «musica:PID» → género que o Música lhe dá
    if (mapa && sqlite3_prepare_v2(mapa, doMapa, -1, &s, NULL) == SQLITE_OK) {
        sqlite3_bind_text(s, 1, kModeloDoExcerto, -1, SQLITE_STATIC);
        while (sqlite3_step(s) == SQLITE_ROW) {
            if (sqlite3_column_bytes(s, 1) != kBytesDaAssinatura) continue;
            // «musica:<pid>», e depois de uma tabulação o nome a mostrar. A
            // semente fica, mesmo com ficheiro: é por ela que se sabe quem é.
            NSString *pid = [@"musica:" stringByAppendingString:ZPTexto(s, 0)];
            if ([comFicheiro containsObject:ZPTexto(s, 0).uppercaseString] && ![pid isEqualToString:semente]) continue;
            float um[kDimensao];
            ZPAssinaturaParaVector(sqlite3_column_blob(s, 1), um);
            [vectores appendBytes:um length:sizeof(um)];
            if (ZPTexto(s, 5).length) generoNoMusica[pid] = ZPTexto(s, 5);
            NSString *linha = [NSString stringWithFormat:@"%@\t%@ — %@", pid, ZPTexto(s, 2), ZPTexto(s, 4)];
            [faixas addObject:@[pid, ZPTexto(s, 2), ZPTexto(s, 3), ZPTexto(s, 4), linha]];
        }
        sqlite3_finalize(s);
    }
    NSUInteger n = faixas.count;
    if (n < 2) { sqlite3_close(mapa); fprintf(stderr, "A base não tem assinaturas: falta correr «vectorizar actualizar».\n"); return 4; }

    // O limite por origem (ver «Origens»): o que a semente admite, ou nil.
    NSSet<NSString *> *admitidas = nil;
    NSMutableArray<NSString *> *origemDe = nil;   // a origem de cada faixa, pela ordem de «faixas»
    NSDictionary<NSString *, NSSet<NSString *> *> *regrasDasOrigens = nil, *regrasDosArtistas = nil;
    if (ZPLerRegrasDeOrigem(&regrasDasOrigens, &regrasDosArtistas)) {
        sqlite3 *dbg = ZPAbrirBase(base);
        NSDictionary<NSString *, NSArray<NSString *> *> *generos = dbg ? ZPGenerosDosFicheiros(dbg) : @{};
        if (dbg) sqlite3_close(dbg);
        NSSet<NSString *> *conhecidas = [NSSet setWithArray:regrasDasOrigens.allKeys];
        // A origem de cada artista, pelos ficheiros dele: a mais frequente das que têm regra.
        NSMutableDictionary<NSString *, NSCountedSet *> *porArtistaContadas = [NSMutableDictionary dictionary];
        origemDe = [NSMutableArray arrayWithCapacity:n];
        for (NSArray<NSString *> *f in faixas) {
            // A origem de um ficheiro: a primeira GENRE com regra, senão a primeira.
            NSString *g = @"";
            if (![f[0] hasPrefix:@"musica:"]) {
                NSArray<NSString *> *todos = generos[f[4]] ?: @[];
                g = (todos.firstObject ?: @"").precomposedStringWithCanonicalMapping;
                for (NSString *x in todos) {
                    NSString *y = x.precomposedStringWithCanonicalMapping;
                    if ([conhecidas containsObject:y]) { g = y; break; }
                }
            }
            [origemDe addObject:g];
            if (![conhecidas containsObject:g]) continue;
            NSString *k = ZPChaveDoArtista(f[1], @"");
            if ([k hasPrefix:@"álbum:"]) continue;   // «Vários»: o artista não diz nada
            if (!porArtistaContadas[k]) porArtistaContadas[k] = [NSCountedSet set];
            [porArtistaContadas[k] addObject:g];
        }
        NSMutableDictionary<NSString *, NSString *> *origemDoArtista = [NSMutableDictionary dictionary];
        for (NSString *k in porArtistaContadas) {
            NSCountedSet *c = porArtistaContadas[k];
            NSString *melhor = nil;
            for (NSString *g in c) if (!melhor || [c countForObject:g] > [c countForObject:melhor]) melhor = g;
            origemDoArtista[k] = melhor;
        }
        // A de uma faixa do Música: a dada à mão ao artista (uma cadeia vazia é
        // «nenhuma»), senão a do artista nos ficheiros, senão a do género que o
        // Música lhe dá.
        for (NSUInteger i = 0; i < n; ++i) {
            if (![faixas[i][0] hasPrefix:@"musica:"]) continue;
            NSString *k = ZPChaveDoArtista(faixas[i][1], @"");
            origemDe[i] = gArtistasDoMusica[k] ?: origemDoArtista[k] ?: gGenerosDoMusica[generoNoMusica[faixas[i][0]] ?: @""] ?: @"";
        }
        // A semente: primeiro a regra do artista dela, depois a da origem.
        NSString *artistaDaSemente = nil, *origemDaSemente = nil, *nomeDaSemente = nil;
        for (NSUInteger i = 0; i < n; ++i) {
            NSArray<NSString *> *f = faixas[i];
            if ((musica && [f[0] isEqualToString:musica]) || [f[4] isEqualToString:caminhoDaSemente] || [f[0] isEqualToString:caminhoDaSemente]) {
                nomeDaSemente = f[1];
                artistaDaSemente = ZPChaveDoArtista(f[1], @"");
                origemDaSemente = origemDe[i];
                break;
            }
        }
        // Uma semente que não está na base nem no mapa (o excerto da loja de uma
        // faixa do catálogo) só se conhece pelo --artista. A origem vem dele: a
        // regra à mão, a dos ficheiros dele, senão a mais frequente das faixas
        // dele no mapa. Sem isto a estação de uma fadista saía sem limite.
        if (!artistaDaSemente && gSementeArtista.length) {
            NSString *k = ZPChaveDoArtista(gSementeArtista.precomposedStringWithCanonicalMapping, @"");
            nomeDaSemente = gSementeArtista.precomposedStringWithCanonicalMapping;
            artistaDaSemente = k;
            origemDaSemente = gArtistasDoMusica[k] ?: origemDoArtista[k];
            if (!origemDaSemente) {
                NSCountedSet *doMapa = [NSCountedSet set];
                for (NSUInteger i = 0; i < n; ++i) {
                    if (origemDe[i].length && [ZPChaveDoArtista(faixas[i][1], @"") isEqualToString:k]) [doMapa addObject:origemDe[i]];
                }
                for (NSString *g in doMapa) if (!origemDaSemente || [doMapa countForObject:g] > [doMapa countForObject:origemDaSemente]) origemDaSemente = g;
            }
            fprintf(stderr, "origens: a semente é um excerto de %s; origem %s\n", gSementeArtista.UTF8String,
                    (origemDaSemente.length ? origemDaSemente : @"desconhecida").UTF8String);
        }
        // «Sérgio Godinho com Caetano Veloso» é do Sérgio Godinho: o nome corta-se
        // no primeiro separador, e a chave do que fica tem de ter regra. (A chave
        // inteira já não tem espaços: o corte faz-se no nome.)
        NSSet<NSString *> *doArtista = artistaDaSemente ? regrasDosArtistas[artistaDaSemente] : nil;
        for (NSString *sep in @[@" com ", @" & ", @" e ", @" and ", @" feat"]) {
            if (doArtista || !nomeDaSemente.length) break;
            NSRange r = [nomeDaSemente rangeOfString:sep options:NSCaseInsensitiveSearch];
            if (r.location != NSNotFound && r.location > 0) doArtista = regrasDosArtistas[ZPChaveDoArtista([nomeDaSemente substringToIndex:r.location], @"")];
        }
        if (gOrigemDaSemente.length) {
            origemDaSemente = gOrigemDaSemente;
            admitidas = regrasDasOrigens[gOrigemDaSemente] ?: [NSSet setWithObject:gOrigemDaSemente];
        } else if (doArtista) {
            admitidas = doArtista;
        } else if (origemDaSemente.length && regrasDasOrigens[origemDaSemente]) {
            admitidas = regrasDasOrigens[origemDaSemente];
        }
        if (admitidas) {
            fprintf(stderr, "origens: a semente (%s) admite %s\n", (origemDaSemente.length ? origemDaSemente : @"?").UTF8String,
                    [[admitidas.allObjects sortedArrayUsingSelector:@selector(compare:)] componentsJoinedByString:@", "].UTF8String);
        }
    }

    // A âncora: os artistas que a ListenBrainz dá como vizinhos do artista da
    // semente (quem ouve um ouve os outros), guardados no mapa pela consulta
    // externa. A assinatura só conhece o som; a vizinhança de ouvintes traz a
    // época e o país. Cada vizinho fica com um peso entre 0 e 1.
    NSMutableDictionary<NSString *, NSNumber *> *vizinhos = [NSMutableDictionary dictionary];
    if (mapa && gAncora > 0) {
        NSString *artistaDaSemente = nil;
        for (NSArray<NSString *> *f in faixas) {
            if ((musica && [f[0] isEqualToString:musica]) || [f[4] isEqualToString:caminhoDaSemente] || [f[0] isEqualToString:caminhoDaSemente]) {
                artistaDaSemente = ZPChaveDoArtista(f[1], f[2]);
                break;
            }
        }
        if (artistaDaSemente.length && sqlite3_prepare_v2(mapa, "SELECT v.nome, v.peso FROM vizinhos v JOIN artistas a ON a.mbid = v.artista"
                                                                " WHERE a.chave = ? AND v.peso > 0 ORDER BY v.peso DESC", -1, &s, NULL) == SQLITE_OK) {
            sqlite3_bind_text(s, 1, artistaDaSemente.UTF8String, -1, SQLITE_TRANSIENT);
            double maximo = 0;
            while (sqlite3_step(s) == SQLITE_ROW) {
                double peso = sqlite3_column_double(s, 1);
                if (maximo == 0) maximo = peso;
                NSString *chave = ZPChaveDoArtista(ZPTexto(s, 0), @"");
                if (chave.length && !vizinhos[chave]) vizinhos[chave] = @(sqrt(peso / maximo));
            }
            sqlite3_finalize(s);
        }
    }
    sqlite3_close(mapa);

    // A âncora das listas (ver ZPBonusDasListas).
    NSInteger iSemente = -1;
    for (NSUInteger i = 0; i < n; ++i) {
        NSArray<NSString *> *f = faixas[i];
        if ((musica && [f[0] isEqualToString:musica]) || [f[4] isEqualToString:caminhoDaSemente] || [f[0] isEqualToString:caminhoDaSemente]) { iSemente = (NSInteger)i; break; }
    }
    float *bonusDasListas = ZPBonusDasListas(faixas, iSemente, base);

    // O rumo: o que quem ouve fez na janela «A seguir». As faixas que puxou
    // para cima (--rumo) aproximam o alvo de si, as que desmarcou (--longe)
    // afastam-no, estas com metade do peso: afastar do som de uma faixa leva
    // consigo outras que soam parecido e de que se pode gostar. Conta a média
    // de cada grupo, para a semente mandar sempre mais do que os gestos. As
    // desmarcadas não voltam a sair, tal como as do --sem (as que a estação já
    // tem); as promovidas saem se não estiverem no --sem, e saem cedo.
    NSMutableSet<NSString *> *fora = [NSMutableSet set];
    if (gSem.length) {
        NSString *texto = [NSString stringWithContentsOfFile:gSem encoding:NSUTF8StringEncoding error:NULL] ?: @"";
        for (NSString *linha in [texto componentsSeparatedByString:@"\n"]) if (linha.length) [fora addObject:linha.precomposedStringWithCanonicalMapping];
    }
    if (gRumos.count || gLonges.count) {
        const float *todos = vectores.bytes;
        float soma[kDimensao];
        memcpy(soma, alvo, sizeof(soma));
        NSArray<NSArray *> *grupos = @[@[gRumos ?: @[], @0.6f], @[gLonges ?: @[], @-0.3f]];
        for (NSArray *grupo in grupos) {
            float media[kDimensao] = {0};
            NSUInteger quantas = 0;
            for (NSString *faixa in (NSArray<NSString *> *)grupo[0]) {
                NSString *chave = faixa.precomposedStringWithCanonicalMapping;
                if ([grupo[1] floatValue] < 0) [fora addObject:chave];   // as desmarcadas não voltam; as promovidas podem
                for (NSUInteger i = 0; i < n; ++i) {
                    // Um ficheiro pelo caminho, uma faixa do Música pelo «musica:PID».
                    if ([faixas[i][0] isEqualToString:chave] || [faixas[i][4] isEqualToString:chave]
                        || [[faixas[i][4] componentsSeparatedByString:@"\t"].firstObject isEqualToString:chave]) {
                        vDSP_vadd(media, 1, todos + i * kDimensao, 1, media, 1, kDimensao);
                        ++quantas;
                        break;
                    }
                }
            }
            if (quantas == 0) continue;
            float peso = [grupo[1] floatValue] / (float)quantas;
            vDSP_vsma(media, 1, &peso, soma, 1, soma, 1, kDimensao);
        }
        float norma = 0;
        vDSP_svesq(soma, 1, &norma, kDimensao);
        norma = sqrtf(norma);
        if (norma > 0) vDSP_vsdiv(soma, 1, &norma, alvo, 1, kDimensao);
    }

    // Semelhança (co-seno: os vectores têm norma 1) e ordem decrescente.
    float *semelhanca = malloc(n * sizeof(float));
    vDSP_Length *ordem = malloc(n * sizeof(vDSP_Length));
    vDSP_mmul(vectores.bytes, 1, alvo, 1, semelhanca, 1, n, 1, kDimensao);
    // Com vizinhos, guarda-se também a ordem só pelo som (com as listas, sem a
    // âncora): é por ela que se escolhem as faixas do artista da semente.
    float *semelhancaDoSom = vizinhos.count ? malloc(n * sizeof(float)) : NULL;
    vDSP_Length *ordemDoSom = vizinhos.count ? malloc(n * sizeof(vDSP_Length)) : NULL;
    for (NSUInteger i = 0; i < n; ++i) {
        ordem[i] = i;
        // Uma que partilhe uma lista com a semente sobe, tanto mais quanto mais estreita a lista.
        if (bonusDasListas) semelhanca[i] += bonusDasListas[i];
        if (ordemDoSom) { ordemDoSom[i] = i; semelhancaDoSom[i] = semelhanca[i]; }
        // E uma de um artista vizinho, tanto mais quanto mais vizinho.
        if (vizinhos.count) semelhanca[i] += gAncora * [vizinhos[ZPChaveDoArtista(faixas[i][1], faixas[i][2])] floatValue];
    }
    free(bonusDasListas);
    vDSP_vsorti(semelhanca, ordem, NULL, n, -1);
    if (ordemDoSom) vDSP_vsorti(semelhancaDoSom, ordemDoSom, NULL, n, -1);

    // A semente vai à cabeça e conta para as regras. Se for da fonoteca, sabe-se
    // quem é; se não, só se evita repeti-la pelo caminho.
    NSMutableSet<NSString *> *titulos = [NSMutableSet set];
    NSCountedSet<NSString *> *artistas = [NSCountedSet set], *albuns = [NSCountedSet set];
    BOOL sementeConhecida = NO;
    NSString *artistaDaSemente = nil;
    for (NSArray<NSString *> *f in faixas) {
        if ((musica && [f[0] isEqualToString:musica]) || [f[4] isEqualToString:caminhoDaSemente] || [f[0] isEqualToString:caminhoDaSemente]) {
            if (sementeDoMusica) caminhoDaSemente = f[4];   // com o nome, para quem lê a lista
            NSString *chave = ZPChaveDoTitulo(f[3]);
            if (chave.length) [titulos addObject:chave];
            artistaDaSemente = ZPChaveDoArtista(f[1], f[2]);
            [artistas addObject:artistaDaSemente];
            [albuns addObject:ZPChaveDoDisco(f[1], f[2])];
            sementeConhecida = YES;
            break;
        }
    }
    // Uma semente que não está em lado nenhum (o excerto de uma faixa do
    // catálogo) não se reconhecia, e a versão da mesma canção na biblioteca do
    // Música vinha logo a seguir: a estação repetia a semente (2026-11-15,
    // Beach Fossils). Quem a pediu sabe quem ela é; conta como as outras.
    if (!sementeConhecida && gSementeTitulo.length) {
        NSString *chave = ZPChaveDoTitulo(gSementeTitulo);
        if (chave.length) [titulos addObject:chave];
        if (gSementeArtista.length) {
            NSString *album = gSementeAlbum ?: @"";
            artistaDaSemente = ZPChaveDoArtista(gSementeArtista, album);
            [artistas addObject:artistaDaSemente];
            [albuns addObject:ZPChaveDoDisco(gSementeArtista, album)];
        }
    }
    printf("%s\n", caminhoDaSemente.UTF8String);
    NSMutableArray<NSString *> *porOrdem = [NSMutableArray array];   // as escolhidas, da mais parecida à menos
    // O artista da semente tem quota própria (--da-semente): começar nos Beach
    // Fossils e quase não os ouvir era estranho (2026-11-17). As faixas dele
    // são as mais parecidas com a semente, até 3 por álbum, e espalham-se pela
    // estação em vez de virem juntas. Com 0, conta como os outros.
    NSUInteger quotaDaSemente = artistaDaSemente.length ? (NSUInteger)lroundf(quantas * gDaSemente) : 0;
    NSMutableArray<NSString *> *doArtistaDaSemente = [NSMutableArray array];
    NSMutableString *info = [NSMutableString string];
    __block NSUInteger escolhidas = 1;
    NSMutableArray<NSNumber *> *indicesDaSemente = [NSMutableArray array];   // as do artista da semente, por índice
    // Uma passagem pela ordem dada. Com soOutros, as faixas do artista da
    // semente não entram (já foram escolhidas pelo som).
    void (^escolher)(const vDSP_Length *, const float *, BOOL) = ^(const vDSP_Length *ordem, const float *semelhanca, BOOL soOutros) {
    for (NSUInteger k = 0; k < n && escolhidas < quantas; ++k) {
        NSArray<NSString *> *f = faixas[ordem[k]];
        if (musica && [f[0] isEqualToString:musica]) continue;
        if ([f[4] isEqualToString:caminhoDaSemente] || [f[0] isEqualToString:semente]) continue;
        if (fora.count && ([fora containsObject:f[0]] || [fora containsObject:f[4]])) continue;   // f[0] das do Música é «musica:PID»
        if (admitidas && ![admitidas containsObject:origemDe[ordem[k]]]) continue;   // de outra origem
        if (gSemArtistas && [gSemArtistas containsObject:ZPChaveDoArtista(faixas[ordem[k]][1], @"")]) continue;
        NSString *chave = ZPChaveDoTitulo(f[3]);
        if (chave.length && [titulos containsObject:chave]) continue;          // outra versão da mesma canção
        NSString *artista = ZPChaveDoArtista(f[1], f[2]);
        NSString *album = ZPChaveDoDisco(f[1], f[2]);
        BOOL daSemente = quotaDaSemente && [artista isEqualToString:artistaDaSemente];
        if (daSemente) {
            if (soOutros) continue;
            if (doArtistaDaSemente.count >= quotaDaSemente) continue;
            if ([albuns countForObject:album] >= MAX(porAlbum, 3)) continue;
        } else {
            if ([artistas countForObject:artista] >= porArtista) continue;
            if ([albuns countForObject:album] >= porAlbum) continue;
        }
        if (chave.length) [titulos addObject:chave];
        [artistas addObject:artista];
        [albuns addObject:album];
        [(daSemente ? doArtistaDaSemente : porOrdem) addObject:f[4]];
        if (daSemente) [indicesDaSemente addObject:@(ordem[k])];
        // A chave é o que a linha tem antes da tabulação: o caminho ou «musica:PID».
        [info appendFormat:@"%@\t%@\t%@\t%@\t%.3f\n", [f[4] componentsSeparatedByString:@"\t"].firstObject, f[1], f[3], f[2], semelhanca[ordem[k]]];
        ++escolhidas;
    }
    };
    if (!ordemDoSom || !quotaDaSemente) {
        escolher(ordem, semelhanca, NO);
    } else {
        // Com a âncora, os vizinhos subiam acima das faixas do artista da semente,
        // e ele perdia lugares que o som lhe dava (medido a 2026-12-08 em 62
        // sementes com vizinhos: 5,8 faixas dele por estação só pelo som, 4,6 com
        // a âncora; Bowie 14 → 4, Interpol 13 → 4). Dar-lhe o peso do vizinho mais
        // forte passava para o outro lado (7,6; Weezer 9 → 16). Por isso: as
        // faixas dele escolhem-se numa estação feita só pelo som, e o resto
        // escolhe-se com a âncora, à volta delas. O artista nem perde nem ganha.
        NSSet<NSString *> *titulos0 = [titulos copy];
        NSCountedSet<NSString *> *artistas0 = [artistas copy], *albuns0 = [albuns copy];
        escolher(ordemDoSom, semelhancaDoSom, NO);
        NSArray<NSNumber *> *escolhidasPeloSom = [indicesDaSemente copy];
        [titulos setSet:titulos0];
        [artistas removeAllObjects]; for (NSString *x in artistas0) for (NSUInteger c = [artistas0 countForObject:x]; c; --c) [artistas addObject:x];
        [albuns removeAllObjects]; for (NSString *x in albuns0) for (NSUInteger c = [albuns0 countForObject:x]; c; --c) [albuns addObject:x];
        [porOrdem removeAllObjects];
        [doArtistaDaSemente removeAllObjects];
        [info setString:@""];
        escolhidas = 1;
        for (NSNumber *i in escolhidasPeloSom) {
            NSArray<NSString *> *f = faixas[i.unsignedIntegerValue];
            NSString *chave = ZPChaveDoTitulo(f[3]);
            if (chave.length) [titulos addObject:chave];
            [artistas addObject:ZPChaveDoArtista(f[1], f[2])];
            [albuns addObject:ZPChaveDoDisco(f[1], f[2])];
            [doArtistaDaSemente addObject:f[4]];
            [info appendFormat:@"%@\t%@\t%@\t%@\t%.3f\n", [f[4] componentsSeparatedByString:@"\t"].firstObject, f[1], f[3], f[2], semelhancaDoSom[i.unsignedIntegerValue]];
            ++escolhidas;
        }
        escolher(ordem, semelhanca, YES);
    }
    free(semelhancaDoSom);
    free(ordemDoSom);
    // Tocadas por ordem de semelhança, as faixas iam-se afastando da semente e
    // nunca mais voltavam: a estação derivava. Por isso saem em ondas: cada
    // onda começa perto da semente e afasta-se, e a seguinte volta ao pé dela.
    // Com cinco ondas, a primeira leva a 1.ª, a 6.ª, a 11.ª… mais parecidas, a
    // segunda a 2.ª, a 7.ª, a 12.ª…
    NSUInteger ondas = MAX(MIN(gOndas, porOrdem.count), (NSUInteger)1);
    NSMutableArray<NSString *> *saida = [NSMutableArray arrayWithCapacity:porOrdem.count + doArtistaDaSemente.count];
    for (NSUInteger onda = 0; onda < ondas; ++onda) {
        for (NSUInteger k = onda; k < porOrdem.count; k += ondas) [saida addObject:porOrdem[k]];
    }
    // As do artista da semente, a intervalos iguais (a primeira a meio do primeiro intervalo).
    NSUInteger total = saida.count + doArtistaDaSemente.count;
    for (NSUInteger k = 0; k < doArtistaDaSemente.count; ++k) {
        NSUInteger lugar = MIN((NSUInteger)((k + 0.5) * total / doArtistaDaSemente.count), saida.count);
        [saida insertObject:doArtistaDaSemente[k] atIndex:lugar];
    }
    for (NSString *linha in saida) printf("%s\n", linha.UTF8String);
    if (gInfo.length) [info writeToFile:gInfo atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    free(semelhanca);
    free(ordem);
    return 0;
}

#pragma mark - Ordenar

// O aleatório de uma lista M3U8, como o faria um locutor de rádio (pedidos do
// ZP: a 2026-12-14, encadear por semelhança em ondas; a 2026-12-31, juntar tudo
// o que se sabe das faixas). A primeira sorteia-se no tocaTintas; as outras
// escolhem-se uma a uma, pela que melhor cai a seguir à que está a tocar:
//
//   - as ondas, como na estação: cada uma parte de perto da semente, afasta-se,
//     e a seguinte volta;
//   - a passagem: de entre as que servem à onda, a que soa mais parecida com a
//     que acaba — mas não quase igual;
//   - a mesma gravação (Chromaprint) e o mesmo título (outra versão da mesma
//     canção) ficam longe: tão longe quanto a lista permite, até 60 faixas;
//   - o artista não volta antes de três faixas (menos, se for mais de um quarto
//     da lista), e o ideal são doze; o álbum também se afasta;
//   - o que se ouviu nos últimos três dias fica para mais tarde;
//   - um pouco de acaso, para a mesma semente não dar sempre a mesma ordem.
//
// Não se escolhe o que entra: saem todas as linhas, cada uma uma vez. Por isso
// uma chave com muitas faixas por tocar ganha pressa, para não ficarem todas
// para o fim. Sem assinatura (ficheiros chegados há pouco, linhas do Música sem
// excerto), a faixa conta como de semelhança média e tem um lugar ao acaso na onda.
//
// LISTA é um ficheiro com uma linha por faixa — o caminho (NFC) ou
// «musica:PID» —, a semente na primeira. Escreve as mesmas linhas pela ordem
// nova, a semente à cabeça. Sai com 3 se a semente não tiver assinatura.

typedef struct { uint32_t valor, faixa; } ZPMarcaDaImpressao;
static int ZPPorValor(const void *a, const void *b) {
    const ZPMarcaDaImpressao *x = a, *y = b;
    if (x->valor != y->valor) return x->valor < y->valor ? -1 : 1;
    return x->faixa < y->faixa ? -1 : x->faixa > y->faixa;
}
static int ZPPorPar(const void *a, const void *b) {
    const uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b;
    return x < y ? -1 : x > y;
}

// A menor fracção de bits diferentes entre duas impressões, até 30 s de desvio
// e com pelo menos 30 s em comum (como na janela Ligar faixas do Música).
static double ZPDiferencaDasImpressoes(NSData *x, NSData *y) {
    const uint32_t *a = x.bytes, *b = y.bytes;
    const NSInteger na = (NSInteger)(x.length / 4), nb = (NSInteger)(y.length / 4), janela = 242;   // ~8,08 por segundo
    double melhor = 1.0;
    for (NSInteger d = -janela; d <= janela; ++d) {
        const NSInteger de = MAX(0, -d), ate = MIN(na, nb - d);
        if (ate - de < janela) continue;
        NSInteger bits = 0;
        for (NSInteger i = de; i < ate; ++i) bits += __builtin_popcount(a[i] ^ b[i + d]);
        melhor = MIN(melhor, (double)bits / (32.0 * (ate - de)));
    }
    return melhor;
}

// Que faixas são a mesma gravação: grupo[i] fica com o menor índice do grupo.
// Duas impressões da mesma gravação têm muitos valores exactamente iguais; os
// pares que partilhem alguns comparam-se a sério. Devolve quantas têm par.
static NSUInteger ZPGruposDaMesmaGravacao(NSArray<NSData *> *impressoes, NSUInteger *grupo) {
    const NSUInteger n = impressoes.count;
    size_t total = 0, k = 0;
    for (NSUInteger i = 0; i < n; ++i) { grupo[i] = i; total += impressoes[i].length / 4; }
    ZPMarcaDaImpressao *marcas = malloc(MAX(total, 1) * sizeof(*marcas));
    for (NSUInteger i = 0; i < n; ++i) {
        const uint32_t *v = impressoes[i].bytes;
        for (size_t e = 0; e < impressoes[i].length / 4; ++e) {
            if (e && v[e] == v[e - 1]) continue;   // som parado
            marcas[k++] = (ZPMarcaDaImpressao){ v[e], (uint32_t)i };
        }
    }
    qsort(marcas, k, sizeof(*marcas), ZPPorValor);
    NSMutableData *pares = [NSMutableData data];
    for (size_t de = 0; de < k; ) {
        size_t ate = de + 1;
        while (ate < k && marcas[ate].valor == marcas[de].valor) ++ate;
        if (ate - de <= 24) {   // um valor que anda por todo o lado não distingue nada
            for (size_t a = de; a < ate; ++a) {
                for (size_t b = a + 1; b < ate; ++b) {
                    if (marcas[a].faixa == marcas[b].faixa) continue;
                    const uint64_t par = (uint64_t)marcas[a].faixa << 32 | marcas[b].faixa;
                    [pares appendBytes:&par length:sizeof(par)];
                }
            }
        }
        de = ate;
    }
    free(marcas);
    uint64_t *p = pares.mutableBytes;
    const size_t np = pares.length / sizeof(uint64_t);
    if (np) qsort(p, np, sizeof(*p), ZPPorPar);
    for (size_t de = 0; de < np; ) {
        size_t ate = de + 1;
        while (ate < np && p[ate] == p[de]) ++ate;
        if (ate - de >= 6) {
            const NSUInteger a = (NSUInteger)(p[de] >> 32), b = (NSUInteger)(p[de] & 0xffffffff);
            if (grupo[a] != grupo[b] && ZPDiferencaDasImpressoes(impressoes[a], impressoes[b]) <= 0.15) {
                const NSUInteger fica = MIN(grupo[a], grupo[b]), sai = MAX(grupo[a], grupo[b]);
                for (NSUInteger i = 0; i < n; ++i) if (grupo[i] == sai) grupo[i] = fica;
            }
        }
        de = ate;
    }
    NSUInteger *quantas = calloc(MAX(n, 1), sizeof(NSUInteger)), comPar = 0;
    for (NSUInteger i = 0; i < n; ++i) ++quantas[grupo[i]];
    for (NSUInteger i = 0; i < n; ++i) comPar += quantas[grupo[i]] > 1;
    free(quantas);
    return comPar;
}

// O que se afasta: para cada faixa, a chave (gravação, título, artista, álbum).
enum { kGravacao, kTitulo, kArtista, kAlbum, kAfastamentos };
static const double kPesoDoAfastamento[kAfastamentos]  = { 12.0, 12.0, 1.5, 1.0 };
static const double kMaiorAfastamento[kAfastamentos]   = { 60.0, 60.0, 12.0, 20.0 };
static const double kPesoDaPressa[kAfastamentos]       = { 0.5, 0.5, 12.0, 0.5 };
static const double kPesoDaOnda = 4.0, kPesoDaPassagem = 0.5, kPesoDoOuvido = 2.0, kPesoDoAcaso = 0.4;
static const double kArtistaLogoAseguir = 8.0;   // nas três faixas seguintes
static const float  kQuaseIgual = 0.93f;         // acima disto não é uma boa passagem, é a mesma coisa outra vez
static const double kDiasDoOuvido = 3.0;

static int ZPModoOrdenar(NSString *base, NSString *ficheiroDaLista) {
    NSString *texto = [NSString stringWithContentsOfFile:ficheiroDaLista encoding:NSUTF8StringEncoding error:NULL];
    if (!texto) { fprintf(stderr, "Não consegui ler «%s».\n", ficheiroDaLista.UTF8String); return 1; }
    NSMutableArray<NSString *> *linhas = [NSMutableArray array];
    NSMutableSet<NSString *> *vistas = [NSMutableSet set];
    for (NSString *l in [texto componentsSeparatedByString:@"\n"]) {
        NSString *linha = [l stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (!linha.length || [vistas containsObject:linha]) continue;
        [vistas addObject:linha];
        [linhas addObject:linha];
    }
    const NSUInteger n = linhas.count;
    if (n == 0) return 0;
    if (n <= 2) { for (NSString *l in linhas) printf("%s\n", l.UTF8String); return 0; }

    sqlite3 *db = ZPAbrirBase(base);
    if (!db) return 1;
    sqlite3 *mapa = ZPAbrirMapa();
    // De cada linha: a assinatura (fina, se a música já a tiver), a impressão,
    // quem é, e há quantos dias se ouviu.
    float *vectores = calloc(n * kDimensao, sizeof(float));
    BOOL *temVector = calloc(n, sizeof(BOOL));
    double *dias = malloc(n * sizeof(double));
    NSMutableArray<NSString *> *artistas = [NSMutableArray array], *albuns = [NSMutableArray array], *titulos = [NSMutableArray array];
    NSMutableArray<NSData *> *impressoes = [NSMutableArray array];
    sqlite3_stmt *doFicheiro = NULL, *doMusica = NULL;
    sqlite3_prepare_v2(db, "SELECT m.artista, m.album, (SELECT a.vector FROM assinaturas a WHERE a.musica = m.id"
                           " AND a.modelo IN (?2, ?3) ORDER BY a.modelo = ?3 DESC LIMIT 1), m.titulo,"
                           " (SELECT i.impressao FROM impressoes i WHERE i.musica = m.id),"
                           " julianday('now') - julianday((SELECT MAX(o.quando) FROM audicoes o WHERE o.musica = m.id))"
                           " FROM ficheiros f JOIN musicas m ON m.id = f.musica WHERE f.caminho = ?1", -1, &doFicheiro, NULL);
    if (mapa) sqlite3_prepare_v2(mapa, "SELECT f.artista, f.album, a.vector, f.titulo FROM faixas f"
                                       " LEFT JOIN assinaturas a ON a.faixa = f.id AND a.modelo = ?2 WHERE f.pid = ?1",
                                 -1, &doMusica, NULL);
    for (NSUInteger i = 0; i < n; ++i) {
        NSString *linha = linhas[i];
        BOOL doMapa = [linha hasPrefix:@"musica:"];
        sqlite3_stmt *s = doMapa ? doMusica : doFicheiro;
        NSString *artista = @"", *album = @"", *titulo = @"";
        NSData *impressao = [NSData data];
        dias[i] = DBL_MAX;
        if (s) {
            sqlite3_reset(s);
            sqlite3_bind_text(s, 1, (doMapa ? [linha substringFromIndex:7].uppercaseString : linha.precomposedStringWithCanonicalMapping).UTF8String,
                              -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(s, 2, doMapa ? kModeloDoExcerto : kModelo, -1, SQLITE_STATIC);
            if (!doMapa) sqlite3_bind_text(s, 3, kModeloFino, -1, SQLITE_STATIC);
            if (sqlite3_step(s) == SQLITE_ROW) {
                artista = ZPTexto(s, 0);
                album = ZPTexto(s, 1);
                titulo = ZPTexto(s, 3);
                if (sqlite3_column_bytes(s, 2) == kBytesDaAssinatura) {
                    ZPAssinaturaParaVector(sqlite3_column_blob(s, 2), vectores + i * kDimensao);
                    temVector[i] = YES;
                }
                if (!doMapa) {
                    uint32_t *crua = NULL;
                    int quantos = 0, algoritmo = 0;
                    const int bytes = sqlite3_column_bytes(s, 4);
                    if (bytes > 0 && chromaprint_decode_fingerprint(sqlite3_column_blob(s, 4), bytes, &crua, &quantos, &algoritmo, 0)) {
                        if (quantos > 0) impressao = [NSData dataWithBytes:crua length:(NSUInteger)quantos * 4];
                        chromaprint_dealloc(crua);
                    }
                    if (sqlite3_column_type(s, 5) != SQLITE_NULL) dias[i] = sqlite3_column_double(s, 5);
                }
            }
        }
        // Sem dados, a chave é a própria linha: não se afasta de nada.
        [artistas addObject:artista.length ? ZPChaveDoArtista(artista, album) : linha];
        [albuns addObject:album.length ? ZPChaveDoAlbum(album) : linha];   // sem o artista: uma colectânea é um álbum só
        [titulos addObject:titulo];
        [impressoes addObject:impressao];
    }
    sqlite3_finalize(doFicheiro);
    sqlite3_finalize(doMusica);
    sqlite3_close(mapa);
    sqlite3_close(db);
    if (!temVector[0]) {
        fprintf(stderr, "A semente «%s» não tem assinatura.\n", linhas[0].UTF8String);
        free(vectores); free(temVector); free(dias);
        return 3;
    }

    // As chaves, em números. Um título entre parênteses que seja o de outra
    // faixa da lista é a mesma canção: «Saudades de Ti (Só à Noitinha)».
    NSUInteger *chave[kAfastamentos];
    for (int c = 0; c < kAfastamentos; ++c) chave[c] = malloc(n * sizeof(NSUInteger));
    const NSUInteger comPar = ZPGruposDaMesmaGravacao(impressoes, chave[kGravacao]);
    NSCountedSet<NSString *> *principais = [NSCountedSet set];
    NSMutableArray<NSString *> *chavesDosTitulos = [NSMutableArray arrayWithCapacity:n];
    for (NSUInteger i = 0; i < n; ++i) {
        NSString *k = titulos[i].length ? ZPChaveDoTitulo(titulos[i]) : @"";
        if (!k.length) k = linhas[i];
        [chavesDosTitulos addObject:k];
        [principais addObject:k];
    }
    for (NSUInteger i = 0; i < n; ++i) {
        const NSRange a = [titulos[i] rangeOfString:@"("], b = [titulos[i] rangeOfString:@")" options:NSBackwardsSearch];
        if (a.location == NSNotFound || b.location == NSNotFound || b.location <= a.location + 1) continue;
        NSString *k = ZPChaveDoTitulo([titulos[i] substringWithRange:NSMakeRange(a.location + 1, b.location - a.location - 1)]);
        if (k.length && [principais countForObject:k] && [principais countForObject:chavesDosTitulos[i]] == 1) chavesDosTitulos[i] = k;
    }
    NSArray<NSArray<NSString *> *> *nomes = @[ @[], chavesDosTitulos, artistas, albuns ];
    for (int c = kTitulo; c < kAfastamentos; ++c) {
        NSMutableDictionary<NSString *, NSNumber *> *indice = [NSMutableDictionary dictionary];
        for (NSUInteger i = 0; i < n; ++i) {
            NSNumber *k = indice[nomes[c][i]];
            if (!k) indice[nomes[c][i]] = k = @(indice.count);
            chave[c][i] = k.unsignedIntegerValue;
        }
    }
    // Quantas há de cada chave, por tocar; onde tocou a última; e a distância que
    // se quer entre elas: três quintos da que teriam repartidas por igual.
    double *distancia[kAfastamentos];
    NSUInteger *faltam[kAfastamentos], *quantas[kAfastamentos];
    NSInteger *ultima[kAfastamentos];
    for (int c = 0; c < kAfastamentos; ++c) {
        distancia[c] = calloc(n, sizeof(double));
        faltam[c] = calloc(n, sizeof(NSUInteger));
        quantas[c] = calloc(n, sizeof(NSUInteger));
        ultima[c] = malloc(n * sizeof(NSInteger));
        for (NSUInteger i = 0; i < n; ++i) { ++faltam[c][chave[c][i]]; ++quantas[c][chave[c][i]]; ultima[c][i] = -1; }
        for (NSUInteger i = 0; i < n; ++i) if (faltam[c][i] > 1) distancia[c][i] = MIN(kMaiorAfastamento[c], 0.6 * n / faltam[c][i]);
    }

    // O lugar de cada faixa na ordem de semelhança à semente, de 0 (a mais
    // parecida) a 1.
    double *lugar = malloc(n * sizeof(double));
    float *semelhanca = malloc(n * sizeof(float));
    vDSP_Length *ordem = malloc(n * sizeof(vDSP_Length));
    NSUInteger m = 0;
    vDSP_mmul(vectores, 1, vectores, 1, semelhanca, 1, n, 1, kDimensao);
    for (NSUInteger i = 1; i < n; ++i) if (temVector[i]) ordem[m++] = i;
    if (m) vDSP_vsorti(semelhanca, ordem, NULL, m, -1);
    for (NSUInteger i = 0; i < n; ++i) lugar[i] = arc4random_uniform(1000001) / 1e6;
    for (NSUInteger k = 0; k < m; ++k) lugar[ordem[k]] = m > 1 ? (double)k / (m - 1) : 0.0;
    const NSUInteger sem = n - 1 - m;

    // A média e o desvio da semelhança entre faixas desta lista: o que é uma boa
    // passagem numa lista de fado não é o mesmo que numa de tudo um pouco.
    double soma = 0.0, quadrados = 0.0;
    NSUInteger amostras = 0;
    for (NSUInteger a = 0; a < 2000 && m > 1; ++a) {
        const NSUInteger x = ordem[arc4random_uniform((uint32_t)m)], y = ordem[arc4random_uniform((uint32_t)m)];
        if (x == y) continue;
        float c = 0;
        vDSP_dotpr(vectores + x * kDimensao, 1, vectores + y * kDimensao, 1, &c, kDimensao);
        soma += c; quadrados += (double)c * c; ++amostras;
    }
    const double media = amostras ? soma / amostras : 0.0;
    const double desvio = amostras ? MAX(sqrt(MAX(quadrados / amostras - media * media, 0.0)), 1e-3) : 1.0;

    const NSUInteger ondas = MAX(MIN(gOndas, n - 1), (NSUInteger)1);
    BOOL *tocou = calloc(n, sizeof(BOOL));
    NSUInteger *saida = malloc(n * sizeof(NSUInteger));
    saida[0] = 0;
    for (NSUInteger p = 0; ; ) {
        const NSUInteger agora = saida[p];
        tocou[agora] = YES;
        for (int c = 0; c < kAfastamentos; ++c) { ultima[c][chave[c][agora]] = (NSInteger)p; --faltam[c][chave[c][agora]]; }
        if (++p == n) break;
        vDSP_mmul(vectores, 1, vectores + agora * kDimensao, 1, semelhanca, 1, n, 1, kDimensao);
        double inteira = 0.0;
        const double fase = modf((double)(p - 1) * ondas / (n - 1), &inteira);   // onde se vai na onda
        const double restam = (double)(n - p);
        double melhor = DBL_MAX;
        NSUInteger escolhida = NSNotFound;
        for (NSUInteger i = 0; i < n; ++i) {
            if (tocou[i]) continue;
            double custo = kPesoDaOnda * fabs(lugar[i] - fase) + kPesoDoAcaso * arc4random_uniform(1000001) / 1e6;
            if (temVector[i] && temVector[agora]) {
                custo -= kPesoDaPassagem * MIN(MAX((semelhanca[i] - media) / desvio, -2.0), 1.5);
                if (semelhanca[i] > kQuaseIgual) custo += 1.0;
            }
            if (dias[i] < kDiasDoOuvido) custo += kPesoDoOuvido * (1.0 - dias[i] / kDiasDoOuvido) * MAX(0.0, 1.0 - 2.0 * p / n);
            for (int c = 0; c < kAfastamentos; ++c) {
                const NSUInteger k = chave[c][i];
                const double D = distancia[c][k];
                if (D <= 0.0) continue;
                const NSInteger passaram = ultima[c][k] < 0 ? NSIntegerMax : (NSInteger)p - ultima[c][k];
                if (passaram < D) custo += kPesoDoAfastamento[c] * (1.0 - (passaram - 1) / D);
                // A pressa: a chave que está atrasada (por tocar, uma parte maior
                // do que resta do que a que era da lista) passa à frente, senão
                // o artista com mais faixas ficava todo para o fim.
                else custo -= kPesoDaPressa[c] * MIN(MAX(faltam[c][k] * (double)n / (quantas[c][k] * restam) - 1.0, 0.0), 2.0);
                // Três faixas de outros pelo meio; menos, se o artista tiver mais de
                // um quarto da lista (senão as que sobrassem tocavam-se de seguida).
                if (c == kArtista && passaram <= MIN(3.0, floor((double)n / quantas[c][k]) - 1.0)) custo += kArtistaLogoAseguir;
            }
            if (custo < melhor) { melhor = custo; escolhida = i; }
        }
        saida[p] = escolhida;
    }
    fprintf(stderr, "ordenar: %lu faixas, %lu sem assinatura, %lu ondas, %lu com outra igual na lista (a mesma gravação)\n",
            (unsigned long)n, (unsigned long)sem, (unsigned long)ondas, (unsigned long)comPar);
    for (NSUInteger p = 0; p < n; ++p) printf("%s\n", linhas[saida[p]].UTF8String);
    for (int c = 0; c < kAfastamentos; ++c) { free(chave[c]); free(distancia[c]); free(faltam[c]); free(quantas[c]); free(ultima[c]); }
    free(vectores); free(temVector); free(dias); free(lugar); free(semelhanca); free(ordem); free(tocou); free(saida);
    return 0;
}

#pragma mark - Associar

// A consulta externa. A partir do artista da faixa que toca, pergunta-se à
// ListenBrainz (dados abertos, sem chave) que artistas ouve quem o ouve, e
// quais as gravações mais ouvidas desses; cada candidata procura-se na loja da
// Apple (iTunes Search API), que dá o excerto de 30 s; do excerto tira-se a
// assinatura, e a assinatura diz em que lugar a candidata ficaria entre as
// vizinhas da semente na fonoteca. Tudo o que se apura fica no mapa do
// catálogo, aprovado ou não: uma candidata fraca para esta semente pode servir
// a outra.
//
// Para fora vão só nomes de artistas e títulos. A loja aceita uns 20 pedidos por
// minuto, e é esse o passo estreito: uma passagem leva minuto e meio.

static NSString * const kAgente = @"tocaTintas-vectorizar/1.0";

// O «User token» da ListenBrainz, se o utilizador o guardou no Porta-chaves:
//     security add-generic-password -s tocaTintas-ListenBrainz -a token -w
// Lê-se pelo próprio «security», que é quem o lá pôs: o Porta-chaves não
// pergunta nada, e não volta a perguntar de cada vez que o vectorizar se
// recompila. nil se não houver. Nunca se escreve em registo nenhum.
static NSString *ZPTokenDaListenBrainz(void) {
    static NSString *token = nil;
    static dispatch_once_t uma;
    dispatch_once(&uma, ^{
        NSTask *t = [[NSTask alloc] init];
        t.executableURL = [NSURL fileURLWithPath:@"/usr/bin/security"];
        t.arguments = @[@"find-generic-password", @"-s", @"tocaTintas-ListenBrainz", @"-a", @"token", @"-w"];
        NSPipe *saida = [NSPipe pipe];
        t.standardOutput = saida;
        t.standardError = [NSFileHandle fileHandleWithNullDevice];
        t.standardInput = [NSFileHandle fileHandleWithNullDevice];
        if (![t launchAndReturnError:NULL]) return;
        NSData *d = [saida.fileHandleForReading readDataToEndOfFile];
        [t waitUntilExit];
        NSString *lido = [[[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding]
                          stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (t.terminationStatus == 0 && lido.length >= 16) token = lido;
    });
    return token;
}

static NSData *ZPPedir(NSString *endereco, NSDictionary<NSString *, NSString *> *parametros) {
    NSURLComponents *c = [NSURLComponents componentsWithString:endereco];
    if (parametros.count) {
        NSMutableArray<NSURLQueryItem *> *itens = [NSMutableArray array];
        for (NSString *k in parametros) [itens addObject:[NSURLQueryItem queryItemWithName:k value:parametros[k]]];
        c.queryItems = itens;
    }
    if (!c.URL) return nil;
    NSMutableURLRequest *pedido = [NSMutableURLRequest requestWithURL:c.URL];
    pedido.timeoutInterval = 30;
    [pedido setValue:kAgente forHTTPHeaderField:@"User-Agent"];
    // O token só vai para a ListenBrainz, e só por HTTPS.
    if ([c.scheme isEqualToString:@"https"] && [c.host hasSuffix:@"listenbrainz.org"] && ZPTokenDaListenBrainz()) {
        [pedido setValue:[@"Token " stringByAppendingString:ZPTokenDaListenBrainz()] forHTTPHeaderField:@"Authorization"];
    }
    __block NSData *dados = nil;
    dispatch_semaphore_t feito = dispatch_semaphore_create(0);
    [[[NSURLSession sharedSession] dataTaskWithRequest:pedido completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        if (!e && [(NSHTTPURLResponse *)r statusCode] == 200) dados = d;
        dispatch_semaphore_signal(feito);
    }] resume];
    dispatch_semaphore_wait(feito, dispatch_time(DISPATCH_TIME_NOW, 40 * NSEC_PER_SEC));
    return dados;
}

static id ZPPedirJSON(NSString *endereco, NSDictionary<NSString *, NSString *> *parametros) {
    NSData *dados = ZPPedir(endereco, parametros);
    return dados ? [NSJSONSerialization JSONObjectWithData:dados options:0 error:NULL] : nil;
}

static BOOL ZPMapaTemColuna(sqlite3 *db, const char *tabela, const char *coluna) {
    sqlite3_stmt *s = NULL;
    BOOL tem = NO;
    if (sqlite3_prepare_v2(db, [NSString stringWithFormat:@"PRAGMA table_info(%s)", tabela].UTF8String, -1, &s, NULL) == SQLITE_OK) {
        while (sqlite3_step(s) == SQLITE_ROW) if ([ZPTexto(s, 1) isEqualToString:@(coluna)]) tem = YES;
    }
    sqlite3_finalize(s);
    return tem;
}

// A chave dos artistas mudou a 2026-12-08: era só sem maiúsculas nem acentos,
// passou a ser a ZPChaveDoArtista do ZPChaveDoAlbum.h. A tabela artistas guarda
// a chave de quem já se foi ver ao MusicBrainz e à ListenBrainz: re-escreve-se
// uma vez (user_version 1), para não se voltar a perguntar por todos. Quando
// duas chaves antigas dão a mesma («belle & sebastian», «belle and sebastian»),
// fica a que tem MBID e vizinhos mais recentes.
static void ZPMigrarChavesDosArtistas(sqlite3 *mapa) {
    sqlite3_stmt *s = NULL;
    int versao = 0;
    if (sqlite3_prepare_v2(mapa, "PRAGMA user_version", -1, &s, NULL) == SQLITE_OK && sqlite3_step(s) == SQLITE_ROW) versao = sqlite3_column_int(s, 0);
    sqlite3_finalize(s);
    if (versao >= 1) return;
    NSMutableArray<NSArray<NSString *> *> *linhas = [NSMutableArray array];
    if (sqlite3_prepare_v2(mapa, "SELECT chave, COALESCE(nome, ''), COALESCE(mbid, ''), COALESCE(vizinhos_em, '') FROM artistas", -1, &s, NULL) == SQLITE_OK) {
        while (sqlite3_step(s) == SQLITE_ROW) {
            NSMutableArray<NSString *> *l = [NSMutableArray array];
            for (int c = 0; c < 4; ++c) [l addObject:@((const char *)sqlite3_column_text(s, c) ?: "")];
            [linhas addObject:l];
        }
    }
    sqlite3_finalize(s);
    // A melhor de cada chave nova: com MBID primeiro, depois os vizinhos mais recentes.
    NSMutableDictionary<NSString *, NSArray<NSString *> *> *melhor = [NSMutableDictionary dictionary];
    for (NSArray<NSString *> *l in linhas) {
        NSString *nova = [l[0] hasPrefix:@"álbum:"] ? l[0] : ZPChaveDoArtista(l[1].length ? l[1] : l[0], @"");
        NSArray<NSString *> *a = melhor[nova];
        BOOL ganha = !a || (l[2].length && !a[2].length) || ((l[2].length > 0) == (a[2].length > 0) && [l[3] compare:a[3]] == NSOrderedDescending);
        if (ganha) melhor[nova] = l;
    }
    if (sqlite3_exec(mapa, "BEGIN IMMEDIATE", NULL, NULL, NULL) != SQLITE_OK) return;   // outro a escrever: fica para a próxima
    sqlite3_exec(mapa, "DELETE FROM artistas", NULL, NULL, NULL);
    BOOL bem = YES;
    for (NSString *nova in melhor) {
        NSArray<NSString *> *l = melhor[nova];
        bem &= ZPMapaExecutar(mapa, "INSERT INTO artistas (chave, nome, mbid, vizinhos_em) VALUES (?, ?, ?, NULLIF(?, ''))",
                              @[nova, l[1], l[2], l[3]]);
    }
    if (bem) {
        sqlite3_exec(mapa, "PRAGMA user_version = 1; COMMIT", NULL, NULL, NULL);
        fprintf(stderr, "mapa: chaves dos artistas refeitas (%lu → %lu)\n", (unsigned long)linhas.count, (unsigned long)melhor.count);
    } else {
        sqlite3_exec(mapa, "ROLLBACK", NULL, NULL, NULL);
    }
}

static sqlite3 *ZPAbrirMapaParaEscrever(NSString *caminho) {
    sqlite3 *mapa = NULL;
    if (sqlite3_open_v2(caminho.fileSystemRepresentation, &mapa, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, NULL) != SQLITE_OK) {
        fprintf(stderr, "Não consegui abrir o mapa «%s».\n", caminho.UTF8String);
        sqlite3_close(mapa);
        return NULL;
    }
    sqlite3_busy_timeout(mapa, 20000);
    sqlite3_exec(mapa, "PRAGMA foreign_keys = ON", NULL, NULL, NULL);   // apagar uma faixa leva a assinatura e os juízos
    const char *esquema =
        "CREATE TABLE IF NOT EXISTS faixas ("
        "    id INTEGER PRIMARY KEY, loja INTEGER, pid TEXT UNIQUE, musica TEXT,"
        "    artista TEXT, album TEXT, titulo TEXT, duracao REAL, endereco TEXT,"
        "    origem TEXT NOT NULL, semente TEXT, associacao TEXT, vista_em TEXT NOT NULL);"
        "CREATE INDEX IF NOT EXISTS faixas_loja ON faixas(loja);"
        "CREATE TABLE IF NOT EXISTS assinaturas ("
        "    faixa INTEGER PRIMARY KEY REFERENCES faixas(id) ON DELETE CASCADE,"
        "    modelo TEXT NOT NULL, vector BLOB NOT NULL, calculada_em TEXT NOT NULL);"
        "CREATE TABLE IF NOT EXISTS tentativas (pid TEXT PRIMARY KEY, motivo TEXT, quando TEXT NOT NULL);"
        // Quem é cada artista no MusicBrainz, e quando se lhe pediram os vizinhos.
        "CREATE TABLE IF NOT EXISTS artistas (chave TEXT PRIMARY KEY, nome TEXT, mbid TEXT, vizinhos_em TEXT);"
        // Os vizinhos que a ListenBrainz deu, e quando se foram ver as faixas de cada um.
        "CREATE TABLE IF NOT EXISTS vizinhos (artista TEXT NOT NULL, vizinho TEXT NOT NULL, nome TEXT, peso REAL,"
        "    explorado_em TEXT, PRIMARY KEY (artista, vizinho));"
        // O que se procurou na loja e não havia, para não voltar a perguntar.
        "CREATE TABLE IF NOT EXISTS procuradas (chave TEXT PRIMARY KEY, quando TEXT NOT NULL);"
        // O juízo pelo som: em que lugar a faixa ficaria entre as vizinhas da semente.
        "CREATE TABLE IF NOT EXISTS juizos (faixa INTEGER NOT NULL REFERENCES faixas(id) ON DELETE CASCADE,"
        "    semente TEXT NOT NULL, semelhanca REAL NOT NULL, lugar INTEGER NOT NULL, quando TEXT NOT NULL,"
        "    PRIMARY KEY (faixa, semente));";
    char *erro = NULL;
    if (sqlite3_exec(mapa, esquema, NULL, NULL, &erro) != SQLITE_OK) {
        fprintf(stderr, "Não consegui preparar o mapa: %s\n", erro ?: "?");
        sqlite3_free(erro);
        sqlite3_close(mapa);
        return NULL;
    }
    // Coluna que veio depois: quando o utilizador mandou esquecer a descoberta.
    if (!ZPMapaTemColuna(mapa, "faixas", "esquecida_em")) sqlite3_exec(mapa, "ALTER TABLE faixas ADD COLUMN esquecida_em TEXT", NULL, NULL, NULL);
    // O que o Música não toca: o estado «no longer available» dele (indisponivel_em,
    // posto e tirado pelo mapear), e as falhas ao arrancar que o tocaTintas viu
    // (falhas, uma por dia no máximo; falhou_em é a última).
    if (!ZPMapaTemColuna(mapa, "faixas", "falhas")) {
        sqlite3_exec(mapa, "ALTER TABLE faixas ADD COLUMN indisponivel_em TEXT;"
                           "ALTER TABLE faixas ADD COLUMN falhas INTEGER DEFAULT 0;"
                           "ALTER TABLE faixas ADD COLUMN falhou_em TEXT", NULL, NULL, NULL);
    }
    // O género que o Música dá à faixa: a origem das que não têm artista em ficheiro.
    if (!ZPMapaTemColuna(mapa, "faixas", "genero")) sqlite3_exec(mapa, "ALTER TABLE faixas ADD COLUMN genero TEXT", NULL, NULL, NULL);
    ZPMigrarChavesDosArtistas(mapa);
    return mapa;
}

// Executa com parâmetros (NSString, NSNumber, NSData ou NSNull).
static BOOL ZPMapaExecutar(sqlite3 *db, const char *sql, NSArray *valores) {
    sqlite3_stmt *s = NULL;
    if (sqlite3_prepare_v2(db, sql, -1, &s, NULL) != SQLITE_OK) { fprintf(stderr, "%s\n", sqlite3_errmsg(db)); return NO; }
    int i = 1;
    for (id v in valores) {
        if ([v isKindOfClass:[NSString class]]) sqlite3_bind_text(s, i, [v UTF8String], -1, SQLITE_TRANSIENT);
        else if ([v isKindOfClass:[NSNumber class]]) sqlite3_bind_double(s, i, [v doubleValue]);
        else if ([v isKindOfClass:[NSData class]]) sqlite3_bind_blob(s, i, [v bytes], (int)[v length], SQLITE_TRANSIENT);
        else sqlite3_bind_null(s, i);
        ++i;
    }
    BOOL ok = sqlite3_step(s) == SQLITE_DONE;
    sqlite3_finalize(s);
    return ok;
}

static NSString *ZPMapaTexto(sqlite3 *db, const char *sql, NSArray<NSString *> *valores) {
    sqlite3_stmt *s = NULL;
    NSString *r = nil;
    if (sqlite3_prepare_v2(db, sql, -1, &s, NULL) != SQLITE_OK) return nil;
    int i = 1;
    for (NSString *v in valores) sqlite3_bind_text(s, i++, v.UTF8String, -1, SQLITE_TRANSIENT);
    if (sqlite3_step(s) == SQLITE_ROW && sqlite3_column_type(s, 0) != SQLITE_NULL) r = ZPTexto(s, 0);
    sqlite3_finalize(s);
    return r;
}

static NSString *ZPChaveDaFaixa(NSString *artista, NSString *titulo) {
    return [NSString stringWithFormat:@"%@|%@", ZPChaveDoArtista(artista, @""), ZPChaveDoTitulo(titulo)];
}

// As assinaturas da fonoteca (a fina de cada música, se houver) numa matriz, e
// as chaves artista|título das músicas que têm ficheiro.
static NSUInteger ZPCarregarFonoteca(sqlite3 *db, NSMutableData *vectores, NSMutableSet<NSString *> *chaves) {
    sqlite3_stmt *s = NULL;
    NSUInteger n = 0;
    const char *sql = "SELECT a.vector, m.artista, m.titulo FROM assinaturas a JOIN musicas m ON m.id = a.musica"
                      " WHERE a.modelo = ?2 OR (a.modelo = ?1 AND NOT EXISTS"
                      "       (SELECT 1 FROM assinaturas b WHERE b.musica = a.musica AND b.modelo = ?2))";
    if (sqlite3_prepare_v2(db, sql, -1, &s, NULL) != SQLITE_OK) return 0;
    sqlite3_bind_text(s, 1, kModelo, -1, SQLITE_STATIC);
    sqlite3_bind_text(s, 2, kModeloFino, -1, SQLITE_STATIC);
    while (sqlite3_step(s) == SQLITE_ROW) {
        if (sqlite3_column_bytes(s, 0) != kBytesDaAssinatura) continue;
        float um[kDimensao];
        ZPAssinaturaParaVector(sqlite3_column_blob(s, 0), um);
        [vectores appendBytes:um length:sizeof(um)];
        [chaves addObject:ZPChaveDaFaixa(ZPTexto(s, 1), ZPTexto(s, 2))];
        ++n;
    }
    sqlite3_finalize(s);
    return n;
}

// A assinatura da semente, se já existir: na fonoteca (UUID ou caminho) ou no
// mapa («musica:PID»). Aqui não se calcula nada.
static BOOL ZPAlvoDaSemente(sqlite3 *db, sqlite3 *mapa, NSString *semente, float *alvo) {
    sqlite3_stmt *s = NULL;
    BOOL tem = NO;
    if ([semente hasPrefix:@"musica:"]) {
        if (sqlite3_prepare_v2(mapa, "SELECT a.vector FROM assinaturas a JOIN faixas f ON f.id = a.faixa WHERE f.pid = ? AND a.modelo = ?",
                               -1, &s, NULL) != SQLITE_OK) return NO;
        sqlite3_bind_text(s, 1, [semente substringFromIndex:7].UTF8String, -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(s, 2, kModeloDoExcerto, -1, SQLITE_STATIC);
    } else {
        const char *sql = ZPPareceUUID(semente)
            ? "SELECT vector FROM assinaturas WHERE musica = ?1 AND modelo IN (?2, ?3) ORDER BY modelo = ?3 DESC LIMIT 1"
            : "SELECT a.vector FROM assinaturas a JOIN ficheiros f ON f.musica = a.musica WHERE f.caminho = ?1"
              " AND a.modelo IN (?2, ?3) ORDER BY a.modelo = ?3 DESC LIMIT 1";
        if (sqlite3_prepare_v2(db, sql, -1, &s, NULL) != SQLITE_OK) return NO;
        NSString *valor = ZPPareceUUID(semente) ? semente.lowercaseString
                                                : semente.stringByStandardizingPath.precomposedStringWithCanonicalMapping;
        sqlite3_bind_text(s, 1, valor.UTF8String, -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(s, 2, kModelo, -1, SQLITE_STATIC);
        sqlite3_bind_text(s, 3, kModeloFino, -1, SQLITE_STATIC);
    }
    if (sqlite3_step(s) == SQLITE_ROW && sqlite3_column_bytes(s, 0) == kBytesDaAssinatura) {
        ZPAssinaturaParaVector(sqlite3_column_blob(s, 0), alvo);
        tem = YES;
    }
    sqlite3_finalize(s);
    return tem;
}

static NSString *ZPAgoraISO(void) {
    return [NSISO8601DateFormatter stringFromDate:[NSDate date] timeZone:[NSTimeZone timeZoneWithAbbreviation:@"UTC"]
                                    formatOptions:NSISO8601DateFormatWithInternetDateTime];
}

static int ZPModoAssociar(NSString *base, NSString *caminhoDoMapa, NSString *artista, NSString *titulo, NSString *semente,
                          NSUInteger quantas) {
    setpriority(PRIO_DARWIN_PROCESS, 0, PRIO_DARWIN_BG);
    // «Compositor; Intérpretes»: conta o compositor. Colectâneas não dizem nada.
    NSString *chaveDoArtista = ZPChaveDoArtista(artista, @"");
    if (chaveDoArtista.length == 0 || [chaveDoArtista hasPrefix:@"álbum:"]) { printf("sem artista que se possa associar\n"); return 0; }
    NSString *nomeDoArtista = [[artista componentsSeparatedByString:@";"].firstObject
                               stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    sqlite3 *db = ZPAbrirBase(base);
    sqlite3 *mapa = ZPAbrirMapaParaEscrever(caminhoDoMapa);
    if (!db || !mapa) { sqlite3_close(db); sqlite3_close(mapa); return 1; }

    // 1. Quem é o artista (MusicBrainz), uma vez por artista.
    NSString *mbid = ZPMapaTexto(mapa, "SELECT mbid FROM artistas WHERE chave = ?", @[chaveDoArtista]);
    if (!mbid) {
        // O MusicBrainz responde «ocupado» (503) com frequência a quem não se
        // identifica com contacto: tenta-se duas vezes, e sem resposta fica
        // para a próxima faixa deste artista.
        NSDictionary *r = nil;
        for (int tentativa = 0; tentativa < 2 && ![r[@"artists"] isKindOfClass:[NSArray class]]; ++tentativa) {
            if (tentativa) [NSThread sleepForTimeInterval:2.5];
            id resposta = ZPPedirJSON(@"https://musicbrainz.org/ws/2/artist",
                                      @{ @"fmt": @"json", @"limit": @"1", @"query": [NSString stringWithFormat:@"artist:\"%@\"", nomeDoArtista] });
            r = [resposta isKindOfClass:[NSDictionary class]] ? resposta : nil;
        }
        if (![r[@"artists"] isKindOfClass:[NSArray class]]) {
            printf("o MusicBrainz não respondeu por «%s»; fica para outra vez\n", nomeDoArtista.UTF8String);
            sqlite3_close(db); sqlite3_close(mapa);
            return 0;
        }
        NSDictionary *primeiro = [r[@"artists"] firstObject];
        if (![primeiro[@"id"] isKindOfClass:[NSString class]] || [primeiro[@"score"] integerValue] < 90) {
            printf("o MusicBrainz não conhece «%s»\n", nomeDoArtista.UTF8String);
            ZPMapaExecutar(mapa, "INSERT OR REPLACE INTO artistas (chave, nome, mbid) VALUES (?, ?, '')", @[chaveDoArtista, nomeDoArtista]);
            sqlite3_close(db); sqlite3_close(mapa);
            return 0;
        }
        mbid = primeiro[@"id"];
        ZPMapaExecutar(mapa, "INSERT OR REPLACE INTO artistas (chave, nome, mbid) VALUES (?, ?, ?)", @[chaveDoArtista, nomeDoArtista, mbid]);
    }
    if (mbid.length == 0) { printf("artista sem identificador\n"); sqlite3_close(db); sqlite3_close(mapa); return 0; }

    // 2. Os vizinhos dele (ListenBrainz), renovados de 30 em 30 dias.
    NSString *fresco = ZPMapaTexto(mapa, "SELECT 1 FROM artistas WHERE chave = ? AND vizinhos_em > strftime('%Y-%m-%dT%H:%M:%SZ', 'now', '-30 days')", @[chaveDoArtista]);
    if (!fresco) {
        NSArray *r = ZPPedirJSON(@"https://labs.api.listenbrainz.org/similar-artists/json",
                                 @{ @"artist_mbids": mbid,
                                    @"algorithm": @"session_based_days_7500_session_300_contribution_5_threshold_10_limit_100_filter_True_skip_30" });
        if ([r isKindOfClass:[NSArray class]]) {
            for (NSDictionary *v in r) {
                if (![v isKindOfClass:[NSDictionary class]] || ![v[@"artist_mbid"] isKindOfClass:[NSString class]]) continue;
                ZPMapaExecutar(mapa, "INSERT INTO vizinhos (artista, vizinho, nome, peso) VALUES (?1, ?2, ?3, ?4)"
                                     " ON CONFLICT (artista, vizinho) DO UPDATE SET nome = ?3, peso = ?4",
                               @[mbid, v[@"artist_mbid"], v[@"name"] ?: @"", @([v[@"score"] doubleValue])]);
            }
            ZPMapaExecutar(mapa, "UPDATE artistas SET vizinhos_em = ? WHERE chave = ?", @[ZPAgoraISO(), chaveDoArtista]);
        } else {
            printf("a ListenBrainz não deu vizinhos de «%s»\n", nomeDoArtista.UTF8String);
        }
    }

    // 3. Os vizinhos de maior peso que ainda não se foram ver, e as gravações
    //    mais ouvidas de cada um: três por vizinho.
    NSMutableArray<NSArray<NSString *> *> *vizinhos = [NSMutableArray array];
    sqlite3_stmt *s = NULL;
    if (sqlite3_prepare_v2(mapa, "SELECT vizinho, nome FROM vizinhos WHERE artista = ? AND explorado_em IS NULL ORDER BY peso DESC LIMIT ?",
                           -1, &s, NULL) == SQLITE_OK) {
        sqlite3_bind_text(s, 1, mbid.UTF8String, -1, SQLITE_TRANSIENT);
        // Mais vizinhos do que os precisos: de muitos o utilizador já tem tudo,
        // e esses não dão candidatas. Pára-se quando houver as pedidas.
        sqlite3_bind_int(s, 2, (int)MAX(quantas, 12));
        while (sqlite3_step(s) == SQLITE_ROW) [vizinhos addObject:@[ZPTexto(s, 0), ZPTexto(s, 1)]];
    }
    sqlite3_finalize(s);
    if (vizinhos.count == 0) { printf("os vizinhos de «%s» já foram todos vistos\n", nomeDoArtista.UTF8String); sqlite3_close(db); sqlite3_close(mapa); return 0; }

    NSMutableData *vectores = [NSMutableData data];
    NSMutableSet<NSString *> *locais = [NSMutableSet set];
    NSUInteger n = ZPCarregarFonoteca(db, vectores, locais);
    float alvo[kDimensao];
    BOOL temAlvo = semente.length && n > 0 && ZPAlvoDaSemente(db, mapa, semente, alvo);
    float semelhancaDaCandidata = 0;
    float *semelhancas = temAlvo ? malloc(n * sizeof(float)) : NULL;
    if (temAlvo) vDSP_mmul(vectores.bytes, 1, alvo, 1, semelhancas, 1, n, 1, kDimensao);
    NSString *nomeDaSemente = [NSString stringWithFormat:@"%@ — %@", artista, titulo];

    MLModel *modelo = nil;
    ZPMel *melador = NULL;
    ZPTempos tempos = {0};
    NSUInteger novas = 0, aprovadas = 0, vistas = 0;

    // Uma semente sem assinatura (faixa do Música que o mapa ainda não tem, ou
    // ficheiro por registar): o alvo tira-se do excerto dela na loja, para as
    // candidatas não ficarem sem juízo. Não se guarda; é só para medir.
    if (!temAlvo && n > 0 && titulo.length) {
        [NSThread sleepForTimeInterval:3.1];
        NSDictionary *r = ZPPedirJSON(@"https://itunes.apple.com/search",
                                      @{ @"term": [NSString stringWithFormat:@"%@ %@", artista, titulo], @"country": @"pt",
                                         @"media": @"music", @"entity": @"song", @"limit": @"15" });
        NSString *kt = ZPChaveDoTitulo(titulo), *ka = ZPChaveDoArtista(artista, @"");
        for (NSDictionary *x in ([r isKindOfClass:[NSDictionary class]] && [r[@"results"] isKindOfClass:[NSArray class]] ? r[@"results"] : @[])) {
            if (![x isKindOfClass:[NSDictionary class]] || ![x[@"trackName"] isKindOfClass:[NSString class]]
                || ![x[@"artistName"] isKindOfClass:[NSString class]] || ![x[@"previewUrl"] isKindOfClass:[NSString class]]) continue;
            NSString *kx = ZPChaveDoArtista(x[@"artistName"], @"");
            if (kt.length == 0 || ![ZPChaveDoTitulo(x[@"trackName"]) isEqualToString:kt]
                || !([kx containsString:ka] || [ka containsString:kx])) continue;
            NSData *som = ZPPedir(x[@"previewUrl"], nil);
            if (som.length < 10000) break;
            NSString *temporario = [NSTemporaryDirectory() stringByAppendingPathComponent:
                                    [NSString stringWithFormat:@"vectorizar-excerto-%@.m4a", NSUUID.UUID.UUIDString]];
            [som writeToFile:temporario atomically:NO];
            modelo = ZPModeloQuandoPreciso(); melador = ZPMelCriar();
            gSementeSolta = YES;
            temAlvo = modelo && ZPVectorDaFaixa(modelo, melador, temporario, 0.0, alvo, &tempos);
            [[NSFileManager defaultManager] removeItemAtPath:temporario error:NULL];
            break;
        }
        if (temAlvo) {
            semelhancas = malloc(n * sizeof(float));
            vDSP_mmul(vectores.bytes, 1, alvo, 1, semelhancas, 1, n, 1, kDimensao);
            printf("semente sem assinatura: mede-se pelo excerto da loja\n");
        } else {
            printf("semente sem assinatura nem excerto: as candidatas ficam sem lugar\n");
        }
    }
    for (NSArray<NSString *> *vizinho in vizinhos) {
        // 4. As canções do vizinho que a loja põe à frente, num só pedido (um de
        //    três em três segundos). As «mais ouvidas» da ListenBrainz passaram
        //    a exigir conta; a loja dá-as por ordem de procura, já com o excerto.
        //
        //    Com o token da ListenBrainz no Porta-chaves, as canções são as mais
        //    ouvidas do vizinho, e a loja só serve para as encontrar: um pedido
        //    por canção, cinco no máximo por vizinho. Se isso falhar, ou sem
        //    token, fica a ordem da loja.
        NSDictionary *loja = nil;
        NSArray *ouvidas = ZPTokenDaListenBrainz()
            ? ZPPedirJSON([@"https://api.listenbrainz.org/1/popularity/top-recordings-for-artist/" stringByAppendingString:vizinho[0]], nil) : nil;
        if ([ouvidas isKindOfClass:[NSArray class]] && ouvidas.count) {
            NSMutableArray *achadas = [NSMutableArray array];
            NSMutableSet<NSString *> *jaVistas = [NSMutableSet set];
            NSUInteger pedidos = 0;
            for (NSDictionary *g in ouvidas) {
                if (achadas.count >= 3 || pedidos >= 5) break;
                NSString *t = [g isKindOfClass:[NSDictionary class]] ? g[@"recording_name"] : nil;
                if (![t isKindOfClass:[NSString class]] || t.length == 0) continue;
                NSString *a = [g[@"artist_name"] isKindOfClass:[NSString class]] ? g[@"artist_name"] : vizinho[1];
                NSString *kt = ZPChaveDoTitulo(t);
                if (kt.length == 0 || [jaVistas containsObject:kt] || [locais containsObject:ZPChaveDaFaixa(a, t)]) continue;
                [jaVistas addObject:kt];
                ++pedidos;
                [NSThread sleepForTimeInterval:3.1];
                NSDictionary *r = ZPPedirJSON(@"https://itunes.apple.com/search",
                                              @{ @"term": [NSString stringWithFormat:@"%@ %@", a, t], @"country": @"pt",
                                                 @"media": @"music", @"entity": @"song", @"limit": @"15" });
                for (NSDictionary *x in ([r isKindOfClass:[NSDictionary class]] && [r[@"results"] isKindOfClass:[NSArray class]] ? r[@"results"] : @[])) {
                    if ([x isKindOfClass:[NSDictionary class]] && [x[@"trackName"] isKindOfClass:[NSString class]]
                        && [ZPChaveDoTitulo(x[@"trackName"]) isEqualToString:kt]) { [achadas addObject:x]; break; }
                }
            }
            loja = @{ @"results": achadas };
        } else {
            [NSThread sleepForTimeInterval:3.1];
            loja = ZPPedirJSON(@"https://itunes.apple.com/search",
                               @{ @"term": vizinho[1], @"country": @"pt", @"media": @"music", @"entity": @"song",
                                  @"attribute": @"artistTerm", @"limit": @"25" });
        }
        if (![loja isKindOfClass:[NSDictionary class]]) continue;   // falha passageira: fica para outra vez
        ZPMapaExecutar(mapa, "UPDATE vizinhos SET explorado_em = ? WHERE artista = ? AND vizinho = ?", @[ZPAgoraISO(), mbid, vizinho[0]]);
        NSUInteger deste = 0;
        NSMutableSet<NSString *> *titulosDeste = [NSMutableSet set];
        NSString *chaveDoVizinho = ZPChaveDoArtista(vizinho[1], @"");
        for (NSDictionary *escolhida in ([loja[@"results"] isKindOfClass:[NSArray class]] ? loja[@"results"] : @[])) {
            if (deste >= 3 || vistas >= quantas) break;
            if (![escolhida isKindOfClass:[NSDictionary class]] || ![escolhida[@"previewUrl"] isKindOfClass:[NSString class]]
                || ![escolhida[@"trackName"] isKindOfClass:[NSString class]] || ![escolhida[@"trackId"] isKindOfClass:[NSNumber class]]) continue;
            NSString *a = [escolhida[@"artistName"] isKindOfClass:[NSString class]] ? escolhida[@"artistName"] : vizinho[1];
            NSString *t = escolhida[@"trackName"];
            // Só o próprio artista (não quem o cita no título), uma versão de
            // cada canção, e nada que já haja em ficheiro ou no mapa.
            NSString *ka = ZPChaveDoArtista(a, @"");
            if (![ka containsString:chaveDoVizinho] && ![chaveDoVizinho containsString:ka]) continue;
            NSString *kt = ZPChaveDoTitulo(t);
            if (kt.length == 0 || [titulosDeste containsObject:kt]) continue;
            if ([locais containsObject:ZPChaveDaFaixa(a, t)]) continue;
            [titulosDeste addObject:kt];
            ++deste; ++vistas;
            NSNumber *idDaLoja = escolhida[@"trackId"];
            if (ZPMapaTexto(mapa, "SELECT 1 FROM faixas WHERE loja = ?", @[[idDaLoja stringValue] ?: @""])) continue;

            // 5. O excerto e a assinatura dele.
            NSData *som = ZPPedir(escolhida[@"previewUrl"], nil);
            if (som.length < 10000) continue;
            NSString *temporario = [NSTemporaryDirectory() stringByAppendingPathComponent:
                                    [NSString stringWithFormat:@"vectorizar-excerto-%@.m4a", NSUUID.UUID.UUIDString]];
            [som writeToFile:temporario atomically:NO];
            if (!modelo) { modelo = ZPModeloQuandoPreciso(); melador = ZPMelCriar(); }
            float vector[kDimensao];
            gSementeSolta = YES;
            BOOL ok = modelo && ZPVectorDaFaixa(modelo, melador, temporario, 0.0, vector, &tempos);
            [[NSFileManager defaultManager] removeItemAtPath:temporario error:NULL];
            if (!ok) continue;

            _Float16 meio[kDimensao];
            for (int i = 0; i < kDimensao; ++i) meio[i] = (_Float16)vector[i];
            NSString *endereco = [[escolhida[@"trackViewUrl"] ?: @"" componentsSeparatedByString:@"&uo="] firstObject];
            if (!ZPMapaExecutar(mapa, "INSERT INTO faixas (loja, artista, album, titulo, duracao, endereco, origem, semente, associacao, vista_em)"
                                      " VALUES (?, ?, ?, ?, ?, ?, 'associacao', ?, ?, ?)",
                                @[idDaLoja, escolhida[@"artistName"] ?: a, escolhida[@"collectionName"] ?: @"", escolhida[@"trackName"],
                                  @([escolhida[@"trackTimeMillis"] doubleValue] / 1000.0), endereco, nomeDaSemente,
                                  [@"listenbrainz:" stringByAppendingString:vizinho[1]], ZPAgoraISO()])) continue;
            sqlite3_int64 faixa = sqlite3_last_insert_rowid(mapa);
            ZPMapaExecutar(mapa, "INSERT OR REPLACE INTO assinaturas VALUES (?, ?, ?, ?)",
                           @[@(faixa), @(kModeloDoExcerto), [NSData dataWithBytes:meio length:sizeof(meio)], ZPAgoraISO()]);
            ++novas;

            // 6. O juízo: o lugar que teria entre as vizinhas da semente.
            if (temAlvo) {
                vDSP_dotpr(vector, 1, alvo, 1, &semelhancaDaCandidata, kDimensao);
                NSUInteger lugar = 1;
                for (NSUInteger i = 0; i < n; ++i) if (semelhancas[i] > semelhancaDaCandidata) ++lugar;
                ZPMapaExecutar(mapa, "INSERT OR REPLACE INTO juizos VALUES (?, ?, ?, ?, ?)",
                               @[@(faixa), nomeDaSemente, @(semelhancaDaCandidata), @(lugar), ZPAgoraISO()]);
                if (lugar <= 200) ++aprovadas;
                printf("  %5lu.º  %.3f  %s — %s\n", (unsigned long)lugar, semelhancaDaCandidata,
                       [escolhida[@"artistName"] UTF8String] ?: "", [escolhida[@"trackName"] UTF8String] ?: "");
            } else {
                printf("  %s — %s\n", [escolhida[@"artistName"] UTF8String] ?: "", [escolhida[@"trackName"] UTF8String] ?: "");
            }
            fflush(stdout);
        }
        if (vistas >= quantas) break;
    }
    printf("associar «%s»: %lu candidatas vistas, %lu novas no mapa, %lu nas 200 vizinhas da semente\n", nomeDoArtista.UTF8String,
           (unsigned long)vistas, (unsigned long)novas, (unsigned long)aprovadas);
    free(semelhancas);
    sqlite3_close(db);
    sqlite3_close(mapa);
    return 0;
}

// Uma descoberta que o utilizador juntou à biblioteca do Música passa a ser uma
// faixa como as outras do mapa: ganha o persistent ID e a música da fonoteca, e
// daí em diante entra nas estações. A assinatura já lá está; não se pede nada
// a ninguém.
static void ZPReconciliarMapa(sqlite3 *db, sqlite3 *mapa) {
    NSMutableDictionary<NSString *, NSNumber *> *descobertas = [NSMutableDictionary dictionary];
    sqlite3_stmt *s = NULL;
    if (sqlite3_prepare_v2(mapa, "SELECT id, artista, titulo FROM faixas WHERE origem = 'associacao' AND pid IS NULL", -1, &s, NULL) == SQLITE_OK) {
        while (sqlite3_step(s) == SQLITE_ROW) descobertas[ZPChaveDaFaixa(ZPTexto(s, 1), ZPTexto(s, 2))] = @(sqlite3_column_int64(s, 0));
    }
    sqlite3_finalize(s);
    if (descobertas.count == 0) return;
    if (sqlite3_prepare_v2(db, "SELECT x.pid, x.musica, x.artista, x.titulo FROM faixas_musica x"
                               " WHERE x.tipo = 'streaming' AND x.musica IS NOT NULL", -1, &s, NULL) != SQLITE_OK) return;
    while (sqlite3_step(s) == SQLITE_ROW) {
        NSNumber *faixa = descobertas[ZPChaveDaFaixa(ZPTexto(s, 2), ZPTexto(s, 3))];
        if (!faixa) continue;
        if (ZPMapaTexto(mapa, "SELECT 1 FROM faixas WHERE pid = ?", @[ZPTexto(s, 0)])) continue;
        ZPMapaExecutar(mapa, "UPDATE faixas SET pid = ?, musica = ?, origem = 'biblioteca' WHERE id = ?", @[ZPTexto(s, 0), ZPTexto(s, 1), faixa]);
    }
    sqlite3_finalize(s);
}

// As descobertas: o que a associação trouxe e ainda não está na biblioteca do
// Música nem foi esquecido. Uma linha por canção, com tabulações:
//     id, lugar, semelhança, artista, título, álbum, endereço, semente que a trouxe, vizinho
// Com semente, a ordem é a da semelhança com ela (e o lugar é o que a canção
// teria entre as vizinhas dela na fonoteca): o mapa todo, e não só o que essa
// semente trouxe. Sem semente, o melhor lugar que cada uma já teve.
static int ZPModoDescobertas(NSString *caminhoDoMapa, NSString *base, NSString *semente, NSUInteger quantas) {
    sqlite3 *mapa = ZPAbrirMapaParaEscrever(caminhoDoMapa);
    if (!mapa) return 1;
    sqlite3 *db = base.length ? ZPAbrirBase(base) : NULL;
    if (db) ZPReconciliarMapa(db, mapa);
    sqlite3_stmt *s = NULL;
    float alvo[kDimensao];
    if (db && semente.length && ZPAlvoDaSemente(db, mapa, semente, alvo)) {
        NSMutableData *vectores = [NSMutableData data];
        NSUInteger n = ZPCarregarFonoteca(db, vectores, [NSMutableSet set]);
        float *daFonoteca = malloc(MAX(n, (NSUInteger)1) * sizeof(float));
        if (n) {
            vDSP_mmul(vectores.bytes, 1, alvo, 1, daFonoteca, 1, n, 1, kDimensao);
            vDSP_vsort(daFonoteca, n, 1);   // crescente
        }
        NSMutableArray<NSArray *> *linhas = [NSMutableArray array];
        if (sqlite3_prepare_v2(mapa, "SELECT f.id, a.vector, f.artista, f.titulo, f.album, f.endereco, f.semente, f.associacao"
                                     "  FROM faixas f JOIN assinaturas a ON a.faixa = f.id"
                                     " WHERE f.origem = 'associacao' AND f.esquecida_em IS NULL AND a.modelo = ?", -1, &s, NULL) == SQLITE_OK) {
            sqlite3_bind_text(s, 1, kModeloDoExcerto, -1, SQLITE_STATIC);
            while (sqlite3_step(s) == SQLITE_ROW) {
                if (sqlite3_column_bytes(s, 1) != kBytesDaAssinatura) continue;
                float um[kDimensao], semelhanca = 0;
                ZPAssinaturaParaVector(sqlite3_column_blob(s, 1), um);
                vDSP_dotpr(um, 1, alvo, 1, &semelhanca, kDimensao);
                // Quantas da fonoteca ficam acima: procura binária na lista ordenada.
                NSUInteger baixo = 0, cima = n;
                while (baixo < cima) { NSUInteger meio = (baixo + cima) / 2; if (daFonoteca[meio] > semelhanca) cima = meio; else baixo = meio + 1; }
                [linhas addObject:@[@(semelhanca), [NSString stringWithFormat:@"%lld\t%lu\t%.3f\t%@\t%@\t%@\t%@\t%@\t%@",
                                    sqlite3_column_int64(s, 0), (unsigned long)(n - baixo + 1), semelhanca, ZPTexto(s, 2), ZPTexto(s, 3),
                                    ZPTexto(s, 4), ZPTexto(s, 5), ZPTexto(s, 6), ZPTexto(s, 7)]]];
            }
        }
        sqlite3_finalize(s);
        free(daFonoteca);
        [linhas sortUsingComparator:^NSComparisonResult(NSArray *x, NSArray *y) { return [y[0] compare:x[0]]; }];
        for (NSUInteger i = 0; i < MIN(quantas, linhas.count); ++i) printf("%s\n", [linhas[i][1] UTF8String]);
    } else if (sqlite3_prepare_v2(mapa, "SELECT f.id, IFNULL(MIN(j.lugar), 0), IFNULL(MAX(j.semelhanca), 0), f.artista, f.titulo, f.album, f.endereco, f.semente, f.associacao"
                                        "  FROM faixas f LEFT JOIN juizos j ON j.faixa = f.id"   // as sem juízo (lugar 0) vão no fim
                                        " WHERE f.origem = 'associacao' AND f.esquecida_em IS NULL"
                                        " GROUP BY f.id ORDER BY MIN(j.lugar) IS NULL, 2, f.id LIMIT ?", -1, &s, NULL) == SQLITE_OK) {
        sqlite3_bind_int(s, 1, (int)quantas);
        while (sqlite3_step(s) == SQLITE_ROW) {
            printf("%lld\t%d\t%.3f\t%s\t%s\t%s\t%s\t%s\t%s\n", sqlite3_column_int64(s, 0), sqlite3_column_int(s, 1), sqlite3_column_double(s, 2),
                   ZPTexto(s, 3).UTF8String, ZPTexto(s, 4).UTF8String, ZPTexto(s, 5).UTF8String, ZPTexto(s, 6).UTF8String,
                   ZPTexto(s, 7).UTF8String, ZPTexto(s, 8).UTF8String);
        }
        sqlite3_finalize(s);
    }
    sqlite3_close(db);
    sqlite3_close(mapa);
    return 0;
}

// «Esquecer» uma descoberta: fica no mapa, marcada, para a consulta externa
// não a voltar a trazer; só deixa de aparecer.
static int ZPModoEsquecer(NSString *caminhoDoMapa, NSString *faixa) {
    sqlite3 *mapa = ZPAbrirMapaParaEscrever(caminhoDoMapa);
    if (!mapa) return 1;
    BOOL ok = ZPMapaExecutar(mapa, "UPDATE faixas SET esquecida_em = ? WHERE id = ? AND origem = 'associacao'", @[ZPAgoraISO(), @(faixa.longLongValue)]);
    sqlite3_close(mapa);
    return ok ? 0 : 1;
}

#pragma mark - Mapear

// As faixas da biblioteca do Música que ainda não estão no mapa do catálogo:
// as que a fonoteca conhece («sincronizar-musica»), já ligadas a uma música e
// sem ficheiro local. Procura-se cada álbum na loja da Apple (um pedido; os que
// sobrarem, um por faixa), tira-se a assinatura do excerto de 30 s e guarda-se.
// O que a loja não tem fica nas tentativas e não se volta a pedir. As
// pendentes ficam de fora enquanto não forem ligadas: não têm música.
//
// O tocaTintas corre isto depois de cada sincronização com o Música. Para fora
// vão só nomes de artistas, álbuns e títulos; um pedido de três em três
// segundos, que é o que a loja aceita.

// O melhor resultado da loja para a faixa, e por que critério (do mais certo
// para o menos): os do «remapear.py», que são os das contagens da fonoteca.
static NSDictionary *ZPCasarComALoja(NSDictionary *f, NSArray *resultados, NSString **criterio) {
    static NSArray<NSString *> *nomes;
    if (!nomes) nomes = @[@"artista+título", @"álbum+faixa", @"mesmo álbum", @"título, outra duração"];
    NSString *ka = ZPChaveDoArtista(f[@"artista"], @""), *kt = ZPChaveDoTitulo(f[@"titulo"]), *kb = ZPChaveDoAlbum(f[@"album"]);
    BOOL varios = [ka hasPrefix:@"álbum:"];
    double duracao = [f[@"duracao"] doubleValue];
    NSDictionary *melhor = nil;
    NSInteger melhorC = 99;
    double melhorD = 0.0;
    for (NSDictionary *r in resultados) {
        if (![r isKindOfClass:[NSDictionary class]] || ![r[@"previewUrl"] isKindOfClass:[NSString class]]
            || ![r[@"trackName"] isKindOfClass:[NSString class]] || ![r[@"trackTimeMillis"] isKindOfClass:[NSNumber class]]
            || ![r[@"trackId"] isKindOfClass:[NSNumber class]]) continue;
        double d = fabs([r[@"trackTimeMillis"] doubleValue] / 1000.0 - duracao);
        NSString *rt = ZPChaveDoTitulo(r[@"trackName"]);
        NSString *ra = ZPChaveDoArtista([r[@"artistName"] isKindOfClass:[NSString class]] ? r[@"artistName"] : @"", @"");
        NSString *rb = ZPChaveDoAlbum([r[@"collectionName"] isKindOfClass:[NSString class]] ? r[@"collectionName"] : @"");
        BOOL titulo = kt.length && [kt isEqualToString:rt];
        BOOL album = kb.length && [kb isEqualToString:rb];
        // Numa colectânea o artista da biblioteca não diz nada: vale o álbum.
        BOOL artista = varios ? album : (ka.length && ra.length && ([ka containsString:ra] || [ra containsString:ka]));
        BOOL parecidos = kt.length && rt.length && ([kt containsString:rt] || [rt containsString:kt]);
        NSInteger c;
        if (artista && titulo && d <= 2.0) c = 0;
        else if (album && d <= 2.0 && parecidos && [f[@"faixa"] integerValue] > 0
                 && [r[@"trackNumber"] integerValue] == [f[@"faixa"] integerValue]
                 && MAX([r[@"discNumber"] integerValue], 1) == MAX([f[@"disco"] integerValue], 1)) c = 1;
        else if (artista && album && titulo && d <= 5.0) c = 2;
        else if (artista && titulo && d <= 30.0) c = 3;
        else continue;
        if (c == 0 && !album) d += 1.0;   // prefere o mesmo álbum
        if (c < melhorC || (c == melhorC && d < melhorD)) { melhor = r; melhorC = c; melhorD = d; }
    }
    if (melhor && criterio) *criterio = nomes[melhorC];
    return melhor;
}

// Um pedido à loja, nunca a menos de 3,1 s do anterior. nil se ela não responder.
static NSArray *ZPProcurarNaLoja(NSString *termo, NSUInteger limite) {
    static double ultimo = 0.0;
    for (int tentativa = 0; tentativa < 3; ++tentativa) {
        double espera = 3.1 - (ZPAgora() - ultimo);
        if (espera > 0.0) [NSThread sleepForTimeInterval:espera];
        ultimo = ZPAgora();
        NSDictionary *r = ZPPedirJSON(@"https://itunes.apple.com/search",
                                      @{ @"term": termo, @"country": @"pt", @"media": @"music", @"entity": @"song",
                                         @"limit": [NSString stringWithFormat:@"%lu", (unsigned long)limite] });
        if ([r isKindOfClass:[NSDictionary class]] && [r[@"results"] isKindOfClass:[NSArray class]]) return r[@"results"];
        [NSThread sleepForTimeInterval:20.0 * (tentativa + 1)];
    }
    return nil;
}

// O que o Música sabe de cada faixa da biblioteca, num só pedido pelo
// osascript: as que ele diz já não estarem disponíveis («no longer
// available»: saíram do catálogo; continuam na biblioteca, mas não tocam) e o
// género de cada uma. Se ele não estiver aberto ou não responder, fica tudo
// como estava.
static void ZPLerOMusica(sqlite3 *mapa) {
    NSTask *t = [[NSTask alloc] init];
    t.executableURL = [NSURL fileURLWithPath:@"/usr/bin/osascript"];
    NSString *pergunta = @"function run() { var m = Application('Music'); if (!m.running()) return '';"
                          " var t = m.libraryPlaylists[0].tracks; var p = t.persistentID(), c = t.cloudStatus(), g = t.genre(), o = ['ok'];"
                          " for (var i = 0; i < p.length; i++) o.push(p[i] + '\\t' + (c[i] == 'no longer available' ? 'fora' : '') + '\\t' + (g[i] || ''));"
                          " return o.join('\\n'); }";
    t.arguments = @[@"-l", @"JavaScript", @"-e", pergunta];
    NSPipe *saida = [NSPipe pipe];
    t.standardOutput = saida;
    t.standardError = [NSFileHandle fileHandleWithNullDevice];
    t.standardInput = [NSFileHandle fileHandleWithNullDevice];
    if (![t launchAndReturnError:NULL]) return;
    NSData *d = [saida.fileHandleForReading readDataToEndOfFile];
    [t waitUntilExit];
    NSArray<NSString *> *linhas = [[[[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding]
                                    stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] componentsSeparatedByString:@"\n"];
    if (t.terminationStatus != 0 || ![linhas.firstObject isEqualToString:@"ok"]) return;
    sqlite3_exec(mapa, "BEGIN; CREATE TEMP TABLE IF NOT EXISTS domusica (pid TEXT PRIMARY KEY, fora INTEGER, genero TEXT); DELETE FROM domusica",
                 NULL, NULL, NULL);
    sqlite3_stmt *s = NULL;
    if (sqlite3_prepare_v2(mapa, "INSERT OR IGNORE INTO domusica VALUES (?, ?, ?)", -1, &s, NULL) == SQLITE_OK) {
        for (NSUInteger i = 1; i < linhas.count; ++i) {
            NSArray<NSString *> *c = [linhas[i] componentsSeparatedByString:@"\t"];
            if (c.count < 3) continue;
            sqlite3_bind_text(s, 1, c[0].uppercaseString.UTF8String, -1, SQLITE_TRANSIENT);
            sqlite3_bind_int(s, 2, c[1].length > 0);
            sqlite3_bind_text(s, 3, c[2].precomposedStringWithCanonicalMapping.UTF8String, -1, SQLITE_TRANSIENT);
            sqlite3_step(s);
            sqlite3_reset(s);
        }
    }
    sqlite3_finalize(s);
    ZPMapaExecutar(mapa, "UPDATE faixas SET indisponivel_em = ? WHERE indisponivel_em IS NULL AND pid IN (SELECT pid FROM domusica WHERE fora)",
                   @[ZPAgoraISO()]);
    int postas = sqlite3_changes(mapa);
    sqlite3_exec(mapa, "UPDATE faixas SET indisponivel_em = NULL WHERE indisponivel_em IS NOT NULL"
                       " AND pid NOT IN (SELECT pid FROM domusica WHERE fora)", NULL, NULL, NULL);
    int tiradas = sqlite3_changes(mapa);
    sqlite3_exec(mapa, "UPDATE faixas SET genero = (SELECT d.genero FROM domusica d WHERE d.pid = faixas.pid)"
                       " WHERE pid IN (SELECT pid FROM domusica)"
                       " AND COALESCE(genero, '') <> (SELECT COALESCE(d.genero, '') FROM domusica d WHERE d.pid = faixas.pid)", NULL, NULL, NULL);
    int generos = sqlite3_changes(mapa);
    sqlite3_exec(mapa, "COMMIT", NULL, NULL, NULL);
    if (postas || tiradas) printf("mapear: %d faixas passaram a indisponíveis no Música, %d voltaram\n", postas, tiradas);
    if (generos) printf("mapear: %d géneros do Música acertados\n", generos);
}

// O tocaTintas pediu a faixa ao Música e ele não a tocou. Conta uma falha por
// dia, no máximo: uma tarde sem rede não chega para tirar faixas da estação.
static int ZPModoFalhou(NSString *caminhoDoMapa, NSString *pid) {
    sqlite3 *mapa = ZPAbrirMapaParaEscrever(caminhoDoMapa);
    if (!mapa) return 1;
    NSString *agora = ZPAgoraISO();
    ZPMapaExecutar(mapa, "UPDATE faixas SET falhas = COALESCE(falhas, 0) + 1, falhou_em = ?1"
                         " WHERE pid = ?2 AND (falhou_em IS NULL OR substr(falhou_em, 1, 10) <> substr(?1, 1, 10))", @[agora, pid.uppercaseString]);
    printf("falhou %s: %s\n", pid.UTF8String, sqlite3_changes(mapa) ? "anotada" : "já anotada hoje, ou fora do mapa");
    sqlite3_close(mapa);
    return 0;
}

// Reassinar: as faixas do mapa cuja assinatura é de outro modelo (ou não têm
// nenhuma) voltam a ser assinadas com o actual. O excerto não fica guardado,
// por isso pede-se outra vez à loja: o endereço do excerto, pelo lookup em
// lotes de 150 (loja pt, e a us para as que lá não estiverem), e depois o
// excerto. No mapa há uma assinatura por faixa, e a nova substitui a velha.
// Durante «minutos» no máximo (0: até ao fim); as que falharem ficam para a
// próxima. Devolve quantas ficaram assinadas.
static NSUInteger ZPReassinarMapa(sqlite3 *mapa, double minutos) {
    NSMutableArray<NSArray *> *porFazer = [NSMutableArray array];   // id, loja
    sqlite3_stmt *s = NULL;
    if (sqlite3_prepare_v2(mapa, "SELECT f.id, f.loja FROM faixas f LEFT JOIN assinaturas a ON a.faixa = f.id"
                                 " WHERE (a.faixa IS NULL OR a.modelo <> ?) AND f.loja IS NOT NULL AND f.esquecida_em IS NULL"
                                 " ORDER BY f.origem = 'biblioteca' DESC, f.id", -1, &s, NULL) == SQLITE_OK) {
        sqlite3_bind_text(s, 1, kModeloDoExcerto, -1, SQLITE_STATIC);
        while (sqlite3_step(s) == SQLITE_ROW) [porFazer addObject:@[@(sqlite3_column_int64(s, 0)), @(sqlite3_column_int64(s, 1))]];
    }
    sqlite3_finalize(s);
    if (porFazer.count == 0) return 0;
    printf("reassinar: %lu faixas do mapa com assinatura de outro modelo\n", (unsigned long)porFazer.count);
    fflush(stdout);

    MLModel *modelo = nil;
    ZPMel *melador = NULL;
    ZPTempos tempos = {0};
    double t0 = ZPAgora(), ultimoPedido = 0.0;
    NSUInteger novas = 0, semExcerto = 0, semLoja = 0;
    BOOL calada = NO, fimDoTempo = NO;
    for (NSUInteger i = 0; i < porFazer.count && !calada && !fimDoTempo; i += 150) {
        NSArray<NSArray *> *lote = [porFazer subarrayWithRange:NSMakeRange(i, MIN((NSUInteger)150, porFazer.count - i))];
        NSMutableDictionary<NSNumber *, NSDictionary *> *achadas = [NSMutableDictionary dictionary];
        for (NSString *pais in @[@"pt", @"us"]) {
            NSMutableArray<NSString *> *ids = [NSMutableArray array];
            for (NSArray *f in lote) if (!achadas[f[1]]) [ids addObject:[f[1] stringValue]];
            if (ids.count == 0) break;
            NSDictionary *r = nil;
            for (int tentativa = 0; tentativa < 3 && !r; ++tentativa) {
                double espera = 3.1 - (ZPAgora() - ultimoPedido);
                if (espera > 0.0) [NSThread sleepForTimeInterval:espera];
                ultimoPedido = ZPAgora();
                r = ZPPedirJSON(@"https://itunes.apple.com/lookup",
                                @{ @"id": [ids componentsJoinedByString:@","], @"country": pais, @"entity": @"song" });
                if (![r isKindOfClass:[NSDictionary class]] || ![r[@"results"] isKindOfClass:[NSArray class]]) {
                    r = nil;
                    [NSThread sleepForTimeInterval:20.0 * (tentativa + 1)];
                }
            }
            if (!r) { calada = YES; break; }
            for (NSDictionary *x in r[@"results"]) {
                if ([x isKindOfClass:[NSDictionary class]] && [x[@"trackId"] isKindOfClass:[NSNumber class]]
                    && [x[@"previewUrl"] isKindOfClass:[NSString class]]) achadas[@([x[@"trackId"] longLongValue])] = x;
            }
        }
        if (calada) break;
        for (NSArray *f in lote) {
            if (minutos > 0.0 && ZPAgora() - t0 > minutos * 60.0) { fimDoTempo = YES; break; }
            @autoreleasepool {
                NSDictionary *x = achadas[f[1]];
                if (!x) { ++semLoja; continue; }
                NSData *som = ZPPedir(x[@"previewUrl"], nil);
                if (som.length < 10000) { ++semExcerto; continue; }
                NSString *temporario = [NSTemporaryDirectory() stringByAppendingPathComponent:
                                        [NSString stringWithFormat:@"vectorizar-excerto-%@.m4a", NSUUID.UUID.UUIDString]];
                [som writeToFile:temporario atomically:NO];
                if (!modelo) { modelo = ZPModeloQuandoPreciso(); melador = ZPMelCriar(); }
                gSementeSolta = YES;
                float vector[kDimensao];
                BOOL ok = modelo && ZPVectorDaFaixa(modelo, melador, temporario, 0.0, vector, &tempos);
                [[NSFileManager defaultManager] removeItemAtPath:temporario error:NULL];
                if (!ok) { ++semExcerto; continue; }
                _Float16 meio[kDimensao];
                for (int k = 0; k < kDimensao; ++k) meio[k] = (_Float16)vector[k];
                if (ZPMapaExecutar(mapa, "INSERT OR REPLACE INTO assinaturas VALUES (?, ?, ?, ?)",
                                   @[f[0], @(kModeloDoExcerto), [NSData dataWithBytes:meio length:sizeof(meio)], ZPAgoraISO()])) ++novas;
            }
        }
        if (novas && (i / 150) % 10 == 0) {
            printf("reassinar: %lu de %lu, %.0f s\n", (unsigned long)novas, (unsigned long)porFazer.count, ZPAgora() - t0);
            fflush(stdout);
        }
    }
    if (calada) printf("reassinar: a loja não responde; o resto fica para a próxima vez\n");
    printf("reassinar: %lu reassinadas, %lu fora da loja, %lu sem excerto, %.0f s\n",
           (unsigned long)novas, (unsigned long)semLoja, (unsigned long)semExcerto, ZPAgora() - t0);
    fflush(stdout);
    return novas;
}

static int ZPModoReassinar(NSString *caminhoDoMapa, double minutos) {
    sqlite3 *mapa = ZPAbrirMapaParaEscrever(caminhoDoMapa);
    if (!mapa) return 1;
    ZPReassinarMapa(mapa, minutos);
    sqlite3_close(mapa);
    return 0;
}

static int ZPModoMapear(NSString *base, NSString *caminhoDoMapa) {
    sqlite3 *db = ZPAbrirBase(base);
    if (!db) return 1;
    sqlite3 *mapa = ZPAbrirMapaParaEscrever(caminhoDoMapa);
    if (!mapa) { sqlite3_close(db); return 1; }
    ZPLerOMusica(mapa);
    ZPReconciliarMapa(db, mapa);   // as descobertas que entretanto foram para a biblioteca já têm assinatura
    ZPReassinarMapa(mapa, 20.0);   // depois de uma mudança de modelo, 20 min de cada vez
    ZPMapaExecutar(mapa, "DELETE FROM tentativas WHERE pid IN (SELECT pid FROM faixas WHERE pid IS NOT NULL)", @[]);

    NSMutableSet<NSString *> *feitas = [NSMutableSet set];
    sqlite3_stmt *s = NULL;
    if (sqlite3_prepare_v2(mapa, "SELECT pid FROM faixas WHERE pid IS NOT NULL UNION SELECT pid FROM tentativas", -1, &s, NULL) == SQLITE_OK) {
        while (sqlite3_step(s) == SQLITE_ROW) [feitas addObject:ZPTexto(s, 0)];
    }
    sqlite3_finalize(s);
    NSMutableDictionary<NSString *, NSMutableArray<NSDictionary *> *> *albuns = [NSMutableDictionary dictionary];
    NSUInteger porFazer = 0;
    if (sqlite3_prepare_v2(db, "SELECT x.pid, x.musica, x.artista, x.album, x.disco, x.faixa, x.titulo, x.duracao FROM faixas_musica x"
                               " WHERE x.tipo = 'streaming' AND x.musica IS NOT NULL"
                               " AND NOT EXISTS (SELECT 1 FROM ficheiros f WHERE f.musica = x.musica)", -1, &s, NULL) == SQLITE_OK) {
        while (sqlite3_step(s) == SQLITE_ROW) {
            NSString *pid = ZPTexto(s, 0), *titulo = ZPTexto(s, 6);
            if (pid.length == 0 || titulo.length == 0 || [feitas containsObject:pid]) continue;
            NSDictionary *f = @{ @"pid": pid, @"musica": ZPTexto(s, 1), @"artista": ZPTexto(s, 2), @"album": ZPTexto(s, 3),
                                 @"disco": @(sqlite3_column_int(s, 4)), @"faixa": @(sqlite3_column_int(s, 5)),
                                 @"titulo": titulo, @"duracao": @(sqlite3_column_double(s, 7)) };
            NSString *k = [NSString stringWithFormat:@"%@\t%@", f[@"artista"], f[@"album"]];
            if (!albuns[k]) albuns[k] = [NSMutableArray array];
            [albuns[k] addObject:f];
            ++porFazer;
        }
    }
    sqlite3_finalize(s);
    sqlite3_close(db);
    if (porFazer == 0) { printf("mapear: nada de novo\n"); sqlite3_close(mapa); return 0; }
    printf("mapear: %lu faixas por fazer em %lu álbuns\n", (unsigned long)porFazer, (unsigned long)albuns.count);
    fflush(stdout);

    MLModel *modelo = nil;
    ZPMel *melador = NULL;
    ZPTempos tempos = {0};
    NSUInteger novas = 0, semLoja = 0, semExcerto = 0;
    double t0 = ZPAgora();
    BOOL calada = NO;
    for (NSString *k in [albuns.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        NSArray<NSDictionary *> *faixas = albuns[k];
        NSString *artista = [faixas[0][@"artista"] componentsSeparatedByString:@";"].firstObject;
        NSString *album = faixas[0][@"album"];
        if ([ZPChaveDoArtista(artista, @"") hasPrefix:@"álbum:"]) artista = @"";
        NSArray *doAlbum = @[];
        if (faixas.count > 1 && album.length) {
            doAlbum = ZPProcurarNaLoja([[NSString stringWithFormat:@"%@ %@", artista, album]
                                        stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet], 200);
            if (!doAlbum) { calada = YES; break; }
        }
        for (NSDictionary *f in faixas) {
            @autoreleasepool {
                NSString *criterio = nil;
                NSDictionary *r = ZPCasarComALoja(f, doAlbum, &criterio);
                if (!r) {
                    NSArray *daFaixa = ZPProcurarNaLoja([[NSString stringWithFormat:@"%@ %@", artista, f[@"titulo"]]
                                                         stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet], 50);
                    if (!daFaixa) { calada = YES; break; }
                    r = ZPCasarComALoja(f, daFaixa, &criterio);
                }
                if (!r) {
                    ZPMapaExecutar(mapa, "INSERT OR REPLACE INTO tentativas VALUES (?, 'sem correspondência (2)', ?)", @[f[@"pid"], ZPAgoraISO()]);
                    ++semLoja;
                    continue;
                }
                // O excerto e a assinatura dele. Se falhar, fica para a próxima vez.
                NSData *som = ZPPedir(r[@"previewUrl"], nil);
                BOOL ok = NO;
                float vector[kDimensao];
                if (som.length >= 10000) {
                    NSString *temporario = [NSTemporaryDirectory() stringByAppendingPathComponent:
                                            [NSString stringWithFormat:@"vectorizar-excerto-%@.m4a", NSUUID.UUID.UUIDString]];
                    [som writeToFile:temporario atomically:NO];
                    if (!modelo) { modelo = ZPModeloQuandoPreciso(); melador = ZPMelCriar(); }
                    gSementeSolta = YES;
                    ok = modelo && ZPVectorDaFaixa(modelo, melador, temporario, 0.0, vector, &tempos);
                    [[NSFileManager defaultManager] removeItemAtPath:temporario error:NULL];
                }
                if (!ok) { ++semExcerto; continue; }
                _Float16 meio[kDimensao];
                for (int i = 0; i < kDimensao; ++i) meio[i] = (_Float16)vector[i];
                NSString *endereco = [[([r[@"trackViewUrl"] isKindOfClass:[NSString class]] ? r[@"trackViewUrl"] : @"")
                                       componentsSeparatedByString:@"&uo="] firstObject];
                if (!ZPMapaExecutar(mapa, "INSERT INTO faixas (loja, pid, musica, artista, album, titulo, duracao, endereco, origem, associacao, vista_em)"
                                          " VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'biblioteca', ?, ?)",
                                    @[r[@"trackId"], f[@"pid"], f[@"musica"], f[@"artista"], f[@"album"], f[@"titulo"], f[@"duracao"],
                                      endereco, criterio, ZPAgoraISO()])) continue;
                ZPMapaExecutar(mapa, "INSERT OR REPLACE INTO assinaturas VALUES (?, ?, ?, ?)",
                               @[@(sqlite3_last_insert_rowid(mapa)), @(kModeloDoExcerto), [NSData dataWithBytes:meio length:sizeof(meio)], ZPAgoraISO()]);
                ++novas;
            }
        }
        if (calada) break;
    }
    if (calada) printf("mapear: a loja não responde; o resto fica para a próxima vez\n");
    printf("mapear: %lu assinadas, %lu sem correspondência na loja, %lu sem excerto, %.0f s\n",
           (unsigned long)novas, (unsigned long)semLoja, (unsigned long)semExcerto, ZPAgora() - t0);
    sqlite3_close(mapa);
    return 0;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        NSMutableArray<NSString *> *args = [NSMutableArray array];
        for (int i = 1; i < argc; ++i) [args addObject:@(argv[i])];
        // O modelo: ao lado do executável ou, dentro de uma aplicação, nos Resources.
        NSString *pasta = [(NSBundle.mainBundle.executablePath ?: @(argv[0])) stringByDeletingLastPathComponent];
        NSString *modeloCaminho = [pasta stringByAppendingPathComponent:@"clap_audio.mlmodelc"];
        if (![[NSFileManager defaultManager] fileExistsAtPath:modeloCaminho]) {
            NSString *nosRecursos = [[[pasta stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"Resources"]
                                     stringByAppendingPathComponent:@"clap_audio.mlmodelc"];
            if ([[NSFileManager defaultManager] fileExistsAtPath:nosRecursos]) modeloCaminho = nosRecursos;
        }
        BOOL soCPU = NO;
        NSString *modo = @"lista";
        double inicioDoExcerto = 0.0;
        NSUInteger quantas = 50, porArtista = 3, porAlbum = 2;
        double minutos = 0.0;
        NSString *artista = nil, *titulo = nil, *semente = nil, *album = nil;
        for (NSUInteger i = 0; i < args.count; ) {
            NSString *a = args[i];
            if ([a isEqualToString:@"--modelo"] && i + 1 < args.count) {
                modeloCaminho = args[i + 1];
                [args removeObjectsInRange:NSMakeRange(i, 2)];
            } else if ([a isEqualToString:@"--cpu"]) {
                soCPU = YES;
                [args removeObjectAtIndex:i];
            } else if ([a isEqualToString:@"--limpar"]) {
                gLimpar = YES;
                [args removeObjectAtIndex:i];
            } else if ([@[@"--artista", @"--titulo", @"--album", @"--semente"] containsObject:a] && i + 1 < args.count) {
                if ([a isEqualToString:@"--artista"]) artista = args[i + 1];
                else if ([a isEqualToString:@"--titulo"]) titulo = args[i + 1];
                else if ([a isEqualToString:@"--album"]) album = args[i + 1];
                else semente = args[i + 1];
                [args removeObjectsInRange:NSMakeRange(i, 2)];
            } else if ([a isEqualToString:@"--minutos"] && i + 1 < args.count) {
                minutos = args[i + 1].doubleValue;
                [args removeObjectsInRange:NSMakeRange(i, 2)];
            } else if ([a isEqualToString:@"--par"] && i + 1 < args.count) {
                gPar = (NSUInteger)MIN(MAX(args[i + 1].integerValue, 1), 8);
                [args removeObjectsInRange:NSMakeRange(i, 2)];
            } else if ([a isEqualToString:@"--mapa"] && i + 1 < args.count) {
                gMapa = args[i + 1];
                [args removeObjectsInRange:NSMakeRange(i, 2)];
            } else if ([a isEqualToString:@"--loja"]) {
                // A lista é de excertos de 30 s de uma loja: três janelas a
                // cobrir cada um, como na semente solta de uma estação.
                gSementeSolta = YES;
                [args removeObjectAtIndex:i];
            } else if ([a isEqualToString:@"--origens"] && i + 1 < args.count) {
                gOrigens = args[i + 1];
                [args removeObjectsInRange:NSMakeRange(i, 2)];
            } else if ([a isEqualToString:@"--origem"] && i + 1 < args.count) {
                gOrigemDaSemente = args[i + 1].precomposedStringWithCanonicalMapping;
                [args removeObjectsInRange:NSMakeRange(i, 2)];
            } else if ([a isEqualToString:@"--sem-artista"] && i + 1 < args.count) {
                if (!gSemArtistas) gSemArtistas = [NSMutableSet set];
                [gSemArtistas addObject:ZPChaveDoArtista(args[i + 1].precomposedStringWithCanonicalMapping, @"")];
                [args removeObjectsInRange:NSMakeRange(i, 2)];
            } else if ([@[@"--rumo", @"--longe", @"--sem", @"--info"] containsObject:a] && i + 1 < args.count) {
                if ([a isEqualToString:@"--rumo"]) { if (!gRumos) gRumos = [NSMutableArray array]; [gRumos addObject:args[i + 1]]; }
                else if ([a isEqualToString:@"--longe"]) { if (!gLonges) gLonges = [NSMutableArray array]; [gLonges addObject:args[i + 1]]; }
                else if ([a isEqualToString:@"--sem"]) gSem = args[i + 1]; else gInfo = args[i + 1];
                [args removeObjectsInRange:NSMakeRange(i, 2)];
            } else if ([@[@"--ancora", @"--ancora-das-listas", @"--da-semente"] containsObject:a] && i + 1 < args.count) {
                float v = MAX(args[i + 1].floatValue, 0.0f);
                if ([a isEqualToString:@"--ancora"]) gAncora = v;
                else if ([a isEqualToString:@"--ancora-das-listas"]) gAncoraDasListas = v;
                else gDaSemente = MIN(v, 0.5f);
                [args removeObjectsInRange:NSMakeRange(i, 2)];
            } else if ([a isEqualToString:@"--listas"] && i + 1 < args.count) {
                gListas = args[i + 1];
                [args removeObjectsInRange:NSMakeRange(i, 2)];
            } else if ([@[@"-n", @"--por-artista", @"--por-album", @"--ondas"] containsObject:a] && i + 1 < args.count) {
                NSUInteger v = (NSUInteger)MAX(args[i + 1].integerValue, 1);
                if ([a isEqualToString:@"-n"]) quantas = v; else if ([a isEqualToString:@"--por-artista"]) porArtista = v;
                else if ([a isEqualToString:@"--ondas"]) gOndas = v; else porAlbum = v;
                [args removeObjectsInRange:NSMakeRange(i, 2)];
            } else if ([a isEqualToString:@"--excerto"] && i + 1 < args.count) {
                modo = a;
                inicioDoExcerto = args[i + 1].doubleValue;
                [args removeObjectsInRange:NSMakeRange(i, 2)];
            } else if ([a isEqualToString:@"--mel"] || [a isEqualToString:@"--vector-do-mel"]) {
                modo = a;
                [args removeObjectAtIndex:i];
            } else {
                ++i;
            }
        }
        gModeloCaminho = modeloCaminho;
        gSoCPU = soCPU;
        if (args.count == 2 && [args[0] isEqualToString:@"actualizar"]) return ZPModoActualizar(args[1]);
        if (args.count == 2 && [args[0] isEqualToString:@"refinar"]) {
            // O tempo que sobrar do refinar vai para as impressões das músicas
            // novas: a aplicação não precisa de outro pedido.
            const double t0 = ZPAgora();
            const int estado = ZPModoRefinar(args[1], minutos);
            const double sobram = minutos - (ZPAgora() - t0) / 60.0;
            if (estado != 0 || (minutos > 0.0 && sobram <= 0.0)) return estado;
            const int impressas = ZPModoImprimir(args[1], minutos > 0.0 ? sobram : 0.0);
            const double restam = minutos - (ZPAgora() - t0) / 60.0;
            if (impressas != 0 || (minutos > 0.0 && restam <= 0.0)) return impressas;
            return ZPModoMedir(args[1], minutos > 0.0 ? restam : 0.0);
        }
        if (args.count == 2 && [args[0] isEqualToString:@"imprimir"]) return ZPModoImprimir(args[1], minutos);
        if (args.count == 2 && [args[0] isEqualToString:@"medir"]) return ZPModoMedir(args[1], minutos);
        if (args.count >= 2 && [args[0] isEqualToString:@"escutar"]) return ZPModoEscutar(args[1].intValue, args.count > 2 && [args[2] isEqualToString:@"calado"]);
        if (args.count == 2 && [args[0] isEqualToString:@"medir-ficheiro"]) {   // ensaio: as medidas de um ficheiro só
            NSUInteger n = 0;
            float *x = ZPLerParaMedir(args[1], &n);
            ZPMedidas m;
            if (!x || !ZPMedirMono(x, n, &m)) return 1;
            printf("%.1f\t%.3f\t%.2f\t%.2f\t%d\t%d\t%.3f\t%.1f\t%.0f\t%.3f\t%.4f\n", m.tempo, m.pulso, m.rubato, m.ataques, m.tom, m.menor, m.clareza, m.dinamica, m.brilho, m.grave, m.aspereza);
            if (getenv("ZP_CROMAS")) {   // ensaio: as notas ao longo da música, para comparar melodias fora da base de dados
                FILE *g = fopen(getenv("ZP_CROMAS"), "wb");
                if (g) { fwrite(m.cromas, 12, (size_t)m.segundos, g); fclose(g); }
            }
            return 0;
        }
        if (args.count == 3 && [args[0] isEqualToString:@"associar"] && artista.length) {
            return ZPModoAssociar(args[1], args[2], artista, titulo ?: @"", semente, quantas == 50 ? 24 : quantas);
        }
        if ((args.count == 2 || args.count == 3) && [args[0] isEqualToString:@"descobertas"]) {
            return ZPModoDescobertas(args[1], args.count == 3 ? args[2] : nil, semente, quantas);
        }
        if (args.count == 3 && [args[0] isEqualToString:@"mapear"]) return ZPModoMapear(args[1], args[2]);
        if (args.count == 2 && [args[0] isEqualToString:@"reassinar"]) return ZPModoReassinar(args[1], minutos);
        if (args.count == 3 && [args[0] isEqualToString:@"falhou"]) return ZPModoFalhou(args[1], args[2]);
        if (args.count == 3 && [args[0] isEqualToString:@"esquecer"]) return ZPModoEsquecer(args[1], args[2]);
        if (args.count == 3 && [args[0] isEqualToString:@"estacao"]) {
            gSementeArtista = artista.precomposedStringWithCanonicalMapping;
            gSementeAlbum = album.precomposedStringWithCanonicalMapping;
            gSementeTitulo = titulo.precomposedStringWithCanonicalMapping;
        }
        if (args.count == 3 && [args[0] isEqualToString:@"estacao"]) return ZPModoEstacao(args[1], args[2], quantas, porArtista, porAlbum);
        if (args.count == 3 && [args[0] isEqualToString:@"ordenar"]) return ZPModoOrdenar(args[1], args[2]);
        if (args.count == 4 && [args[0] isEqualToString:@"importar"]) return ZPModoImportar(args[1], args[2], args[3]);
        if (args.count != 2) {
            fprintf(stderr, "uso: vectorizar actualizar BASE\n"
                            "     vectorizar refinar BASE [--minutos N] [--limpar]\n"
                            "     vectorizar imprimir BASE [--minutos N] [--par N]\n"
                            "     vectorizar medir BASE [--minutos N] [--par N]\n"
                            "     vectorizar reassinar MAPA [--minutos N]\n"
                            "     vectorizar associar BASE MAPA --artista A [--titulo T] [--semente (caminho | uuid | musica:PID)] [-n 24]\n"
                            "     vectorizar descobertas MAPA [BASE [--semente S]] [-n 50]\n"
                            "     vectorizar esquecer MAPA ID\n"
                            "     vectorizar mapear BASE MAPA\n"
                            "     vectorizar falhou MAPA PID\n"
                            "     vectorizar estacao BASE (caminho | uuid | musica:PID) [-n 50] [--por-artista 3] [--por-album 2] [--da-semente 0.2] [--ancora-das-listas 0.03] [--listas PASTA] [--mapa MAPA] [--origens REGRAS.json] [--artista A --album B --titulo T]\n"
                            "     vectorizar ordenar BASE LISTA [--ondas 5] [--mapa MAPA]\n"
                            "     vectorizar importar BASE lista.tsv saída\n"
                            "     vectorizar [--modelo M.mlmodelc] [--cpu] [--loja] lista.tsv saída\n"
                            "     vectorizar --excerto segundos ficheiro pcm.f32\n"
                            "     vectorizar --mel pcm.f32 mel.f32\n"
                            "     vectorizar [--modelo M.mlmodelc] [--cpu] --vector-do-mel mel.f32 vector.f32\n");
            return 2;
        }

        if ([modo isEqualToString:@"--excerto"]) {
            // Ensaio: o excerto tal como o programa o lê (mono, 48 kHz, float32).
            ExtAudioFileRef f = NULL;
            if (ExtAudioFileOpenURL((__bridge CFURLRef)[NSURL fileURLWithPath:args[0]], &f) != noErr) return 1;
            AudioStreamBasicDescription fmt = {0};
            UInt32 t = sizeof(fmt);
            ExtAudioFileGetProperty(f, kExtAudioFileProperty_FileDataFormat, &t, &fmt);
            UInt32 canais = MAX(fmt.mChannelsPerFrame, 1u);
            AudioStreamBasicDescription cliente = {
                .mSampleRate = kFrequencia, .mFormatID = kAudioFormatLinearPCM,
                .mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                .mBytesPerPacket = 4 * canais, .mFramesPerPacket = 1, .mBytesPerFrame = 4 * canais,
                .mChannelsPerFrame = canais, .mBitsPerChannel = 32,
            };
            if (ExtAudioFileSetProperty(f, kExtAudioFileProperty_ClientDataFormat, sizeof(cliente), &cliente) != noErr) return 1;
            float *mono = malloc(kTramasDoExcerto * sizeof(float));
            UInt32 lidas = ZPLerExcerto(f, &fmt, inicioDoExcerto, mono);
            ExtAudioFileDispose(f);
            return [[NSData dataWithBytesNoCopy:mono length:lidas * sizeof(float)] writeToFile:args[1] atomically:YES] ? 0 : 1;
        }

        if ([modo isEqualToString:@"--mel"]) {
            NSData *pcm = ZPLerFloats(args[0], kTramasDoExcerto);
            if (!pcm) return 1;
            float *mel = malloc(kQuadros * kBandas * sizeof(float));
            ZPMelCalcular(ZPMelCriar(), pcm.bytes, mel);
            BOOL ok = [[NSData dataWithBytesNoCopy:mel length:kQuadros * kBandas * sizeof(float)] writeToFile:args[1] atomically:YES];
            return ok ? 0 : 1;
        }

        MLModel *modelo = ZPCarregarModelo(modeloCaminho, soCPU);
        if (!modelo) return 1;

        if ([modo isEqualToString:@"--vector-do-mel"]) {
            NSData *mel = ZPLerFloats(args[0], kQuadros * kBandas);
            if (!mel) return 1;
            float vector[kDimensao];
            if (!ZPVectorDoMel(modelo, mel.bytes, vector)) return 1;
            return [[NSData dataWithBytes:vector length:sizeof(vector)] writeToFile:args[1] atomically:YES] ? 0 : 1;
        }

        return ZPModoLista(modelo, args[0], args[1]);
    }
}
