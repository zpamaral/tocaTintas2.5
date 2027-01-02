/*
Copyright (c) 2026 Zé Pedro do Amaral <amaral@mac.com>

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
*/
//
//  ZPPrincipal.m
//  tocaTintas
//
//  Created by Zé Pedro do Amaral on 26/08/2026.
//

#include <wavpack/wavpack.h>   // For WAVpack playback
#include <FLAC/metadata.h>   // For FLAC playback
#include <FLAC/stream_decoder.h>   // Also for FLAC playback
#include <opus/opusfile.h>  // For Ogg Opus playback
#include <string.h>
#include <stdatomic.h>   // For the silence-analysis generation counter
#include <sys/mount.h>   // statfs: reconhecer um CD de áudio («cddafs»)
#include <fcntl.h>       // open/read: o aquecimento do leitor de CD
#include <unistd.h>
#include <CommonCrypto/CommonDigest.h>   // SHA-1 do identificador de disco do MusicBrainz
#include <sqlite3.h>     // a base da fonoteca (CDs/.fonoteca.sqlite)

#import <TPCircularBuffer/TPCircularBuffer.h>

#import <Cocoa/Cocoa.h>
#import <QuartzCore/QuartzCore.h>   // cantos arredondados no vidro da lista
#import <CoreServices/CoreServices.h>   // FSEvents, para vigiar a pasta de músicas
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import "ZPPrincipal.h"   // Objective-C header
#import "M3UPlaylist.h"
#import "ZPOpusDecoder.h"   // Class for Ogg Opus metadata extraction and decoding
#import <CoreAudio/CoreAudio.h>
#import <AVKit/AVKit.h>
#import <AVFoundation/AVFoundation.h>   // This might be needed
#import "HistogramView.h"   // Histogram for the frequency sonogram
#import <AudioToolbox/AudioToolbox.h>   // CoreAudio
#import <UserNotifications/UserNotifications.h>
#import "PreferencesWindowController.h"
#import "ZPEtiquetaDeslizante.h"   // Etiquetas que deslizam quando o texto não cabe
#import "ZPBarraDeProgresso.h"   // Barra de progresso que não anima cada mudança de valor
#import "ZPCatalogoDaApple.h"   // Álbuns e capas do catálogo da Apple

#import "ZPAirPlay.h"
#import "ZPAudioCapture.h"
#import "ZPAirPlayStreamer.h"
#import "ZPLigacoesDoMusicaWindowController.h"
#import "ZPConversaWindowController.h"
#import "ZPPerguntasWindowController.h"
#import "ZPAgoraATocar.h"   // O «A tocar» do sistema e os comandos dos AirPods e do teclado
#import "ZPDescobertas.h"   // A janela «A seguir»: a fila da estação
#import "ZPOrigens.h"       // A janela «Origens»: as regras de origem das estações
#import "ZPContagens.h"     // A janela «Contagens»: a vista audicoes_locais da fonoteca
#import "ZPImportarCD.h"    // Reprodução ▸ Processar CD…: o riporinador e os FLAC
#import "ZPPosGravacao.h"   // ZPVerificarNoAccurateRip, para a verificação da fonoteca
#import "ZPLeitorEspacial.h"   // O leitor com áudio espacial, para a saída em Bluetooth

#define NUM_BUFFERS 3  // Three is typically a good number for real-time audio playback
#define ENABLE_BS2B_BRIDGE 1 // Running bs2b_bridge

static NSString * const kBS2BHeadphonesNameSubstring = @"Auscultadores externos";

// A frequência que o BlackHole tinha antes de uma gravação a ter mudado. Fica
// nas preferências enquanto a gravação dura, para que a reposição aconteça
// também depois de a app ir abaixo: no arranque seguinte, se ainda lá estiver,
// é reposta e apagada.
static NSString * const kZPFrequenciaAReporKey = @"ZPLoopbackSampleRateToRestore";
// O volume do BlackHole a repor, em dB, enquanto uma gravação o tem no máximo
// (ver -passarOVolumeDoBlackHoleParaAPonte). Fica nas preferências para o
// arranque seguinte o repor, se a app for abaixo a meio de uma gravação.
static NSString * const kZPVolumeDoBlackHoleAReporKey = @"ZPLoopbackVolumeToRestore";

// Uma linha, com a data, em ~/Library/Application Support/tocaTintas/frequencia.log
// por cada mudança de frequência do BlackHole que o tocaTintas faz ou tenta.
// O registo do sistema não guarda as mensagens do NSLog desta app, e sem isto
// uma reposição falhada não deixava rasto nenhum.
static void ZPRegistarFrequencia(NSString *texto) {
    NSURL *pasta = [[[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory
                                                           inDomains:NSUserDomainMask].firstObject
                    URLByAppendingPathComponent:@"tocaTintas" isDirectory:YES];
    NSURL *ficheiro = [pasta URLByAppendingPathComponent:@"frequencia.log"];
    NSDateFormatter *formato = [[NSDateFormatter alloc] init];
    formato.dateFormat = @"yyyy-MM-dd HH:mm:ss";
    NSString *linha = [NSString stringWithFormat:@"%@  %@\n", [formato stringFromDate:[NSDate date]], texto];
    NSData *dados = [linha dataUsingEncoding:NSUTF8StringEncoding];

    NSFileHandle *f = [NSFileHandle fileHandleForWritingToURL:ficheiro error:NULL];
    if (!f) {
        [[NSFileManager defaultManager] createDirectoryAtURL:pasta withIntermediateDirectories:YES attributes:nil error:NULL];
        [dados writeToURL:ficheiro atomically:NO];
        return;
    }
    [f seekToEndOfFile];
    [f writeData:dados];
    [f closeFile];
}

#pragma mark - Salto automático de silêncios longos (constantes e utilitários)

// Só saltamos silêncios com mais do que esta duração
static const double kZPSilenceMinimumGapDuration    = 10.0;
// Resolução da análise (blocos de 50 ms)
static const double kZPSilenceAnalysisBlockDuration = 0.05;
// Limiar de silêncio: RMS por bloco, ≈ -55 dBFS
static const double kZPSilenceThreshold             = 0.0018;
// Margem deixada antes do reinício da música, para não cortar o ataque
static const double kZPSilenceSkipPreRoll           = 0.25;

// Um intervalo de silêncio dentro da faixa, em segundos desde o início do ficheiro
typedef struct {
    double start;
    double end;
} ZPSilenceGap;

// Cada faixa que arranca incrementa este contador; as análises em curso que já não
// correspondem ao valor actual são abandonadas e os seus resultados descartados.
static _Atomic(uint64_t) gSilenceAnalysisGeneration = 0;

// Geração dos metadados à vista. O caminho dos formatos que não são FLAC nem
// WavPack lê o AVAsset com -loadValuesAsynchronouslyForKeys:, cujo handler
// termina fora da fila principal e num instante imprevisível. Com dois saltos
// seguidos no ⏭, o handler da faixa A pode terminar depois de a B já estar no
// ecrã e escrever por cima dela — a capa, as etiquetas e, pior, o ReplayGain,
// que não é cosmético. Cada pedido leva a geração com que nasceu e desiste se
// entretanto tiver havido outro.
static _Atomic(uint64_t) gMetadataGeneration = 0;

// Fila série onde decorre a análise, fora da thread de reprodução
static dispatch_queue_t ZPSilenceAnalysisQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        dispatch_queue_attr_t attributes = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
        queue = dispatch_queue_create("com.tocatintas.analise-silencio", attributes);
    });
    return queue;
}

// Acumula o resultado de um bloco de análise. Quando um bloco com som fecha uma
// sequência de silêncio suficientemente longa, essa lacuna é registada.
// Passando blockIsSilent = NO com blockStartFrame = total de frames fecha o ficheiro.
static void ZPSilenceAccumulate(BOOL blockIsSilent,
                                int64_t blockStartFrame,
                                double sampleRate,
                                int64_t *silenceStartFrame,
                                NSMutableArray<NSValue *> *gaps) {
    if (blockIsSilent) {
        if (*silenceStartFrame < 0) {
            *silenceStartFrame = blockStartFrame;
        }
        return;
    }

    if (*silenceStartFrame < 0) {
        return;
    }

    ZPSilenceGap gap;
    gap.start = (double)(*silenceStartFrame) / sampleRate;
    gap.end   = (double)blockStartFrame / sampleRate;
    *silenceStartFrame = -1;

    if (gap.end - gap.start > kZPSilenceMinimumGapDuration) {
        [gaps addObject:[NSValue valueWithBytes:&gap objCType:@encode(ZPSilenceGap)]];
    }
}

// Helper structures and callbacks for reading WavPack data from memory
typedef struct {
    const unsigned char *data;
    size_t size;
    size_t pos;
} MemoryBuffer;

// Os quatro números do ReplayGain de uma faixa, tal como saem das etiquetas, e
// nada mais: sem política aplicada, que essa é do ZPResolveReplayGain e pode
// mudar nas preferências a meio de uma faixa.
//
// São dois sinalizadores e não um, porque são duas perguntas diferentes.
//
// O `pronto` diz que a leitura das etiquetas se chegou a fazer. O `lido` diz que
// dela saiu alguma coisa. Uma faixa sem ReplayGain nenhum sai daqui com
// `pronto` e sem `lido`, e é uma resposta boa: sem etiquetas o que se quer é
// mesmo 0 dB — ganho unitário, nada de normalização —, e não «fica o da faixa
// anterior», que era o que acontecia. Com um sinalizador só não se distinguia
// isso de «a leitura ainda vem a caminho», e cada faixa sem etiquetas pagava uma
// ida ao disco à conta da dúvida. Ver «ReplayGain adiantado», mais abaixo.
typedef struct {
    float trackGain;
    float trackPeak;
    float albumGain;
    float albumPeak;
    BOOL  lido;
    BOOL  pronto;
} ZPReplayGainLido;

static int read_bytes(void *id, void *data, int bcount)
{
    if (!id || !data || bcount <= 0) return 0;

    MemoryBuffer *mem = (MemoryBuffer *)id;
    if (!mem->data) return 0;

    // Evitar underflow e leituras fora do fim
    if (mem->pos >= mem->size) return 0;

    size_t remaining = mem->size - mem->pos;
    size_t want = (size_t)bcount;
    if (want > remaining) want = remaining;

    memcpy(data, (const unsigned char *)mem->data + mem->pos, want);
    mem->pos += want;

    return (int)want;
}

static unsigned int get_pos(void *id) {
    MemoryBuffer *mem = (MemoryBuffer *)id;
    return (unsigned int)mem->pos;
}

static int set_pos_abs(void *id, unsigned int pos) {
    MemoryBuffer *mem = (MemoryBuffer *)id;
    if (pos > mem->size) return -1;
    mem->pos = pos;
    return 0;
}

static int set_pos_rel(void *id, int delta, int mode) {
    MemoryBuffer *mem = (MemoryBuffer *)id;
    size_t newpos = mem->pos;
    if (mode == SEEK_CUR) newpos += delta;
    else if (mode == SEEK_END) newpos = mem->size + delta;
    else newpos = delta;
    if (newpos > mem->size) return -1;
    mem->pos = newpos;
    return 0;
}

static int push_back_byte(void *id, int c) {
    MemoryBuffer *mem = (MemoryBuffer *)id;
    if (mem->pos == 0) return -1;
    mem->pos--;
    return c;
}

static unsigned int get_length(void *id) {
    MemoryBuffer *mem = (MemoryBuffer *)id;
    return (unsigned int)mem->size;
}

static int can_seek(void *id) {
    (void)id;
    return 1;
}

static WavpackStreamReader memoryReader = {
    read_bytes,
    get_pos,
    set_pos_abs,
    set_pos_rel,
    push_back_byte,
    get_length,
    can_seek
};
// Definida junto da página «a tocar».
static dispatch_queue_t ZPFilaDaPaginaATocar(void);

@interface ZPPrincipal () <AVAudioPlayerDelegate, AVSpeechSynthesizerDelegate, UNUserNotificationCenterDelegate, NSMenuItemValidation, NSMenuDelegate, ZPFonteDaFila>

@property (nonatomic, strong) NSTextField *playCountLabel;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *trackPlayCounts;   // chave da música → reproduções
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *chavesDeContagem;   // caminho → chave da música (thread principal)
// Audições de ficheiros da fonoteca ainda sem FONOTECA_ID: «caminho», «chave»
// (a das etiquetas) e «quando». Esperam pelo registo (thread principal).
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *audicoesPorRegistar;
@property (nonatomic, assign) sqlite3 *fonoteca;                  // CDs/.fonoteca.sqlite, ou NULL (só na filaDaFonoteca)
@property (nonatomic, strong) dispatch_queue_t filaDaFonoteca;    // todo o acesso à base passa por aqui
@property (nonatomic, copy) NSDictionary<NSString *, NSString *> *codecsDaFonoteca;   // caminho NFC → aac/alac (thread principal)
@property (nonatomic, strong) NSWindow *janelaDoLeitor;          // segura-a depois de fechada, para voltar a abrir

- (void)loadTrackPlayCounts;
- (void)saveTrackPlayCounts;
- (void)schedulePlayCountIncrementForTrack:(NSURL *)trackURL;
- (void)beginPlayCountTrackingForTrack:(NSURL *)trackURL forceNewPlayback:(BOOL)forceNewPlayback;
- (void)suspendPlayCountTracking;
- (void)resumePlayCountTracking;
- (void)resetPlayCountTracking;
- (void)refreshPlayCountLabel;
- (void)comboBoxSelectionChanged:(NSComboBox *)comboBox;
- (void)playButtonPressed;
- (BOOL)resumePlayback;
- (void)updatePauseButtonAppearance:(BOOL)isActive;
- (BOOL)isPlaybackEngaged;
- (NSInteger)randomShuffledStartIndex;
- (NSArray<NSURL *> *)currentPlaybackList;
- (void)prefetchNextTrack;
- (void)prefetchTrackAtURL:(NSURL *)trackURL;
- (void)discardPrefetchedTrack;
- (NSData *)prefetchedDataForTrack:(NSURL *)trackURL;
- (NSData *)takePrefetchedDataForTrack:(NSURL *)trackURL;
- (void)primeReplayGainForTrack:(NSURL *)trackURL;
// Monkey's Audio: o callback da AudioQueue chama o -playApe: para repetir a faixa.
- (void)playApe:(NSURL *)trackURL;
- (void)handleApePlayback:(NSURL *)trackURL;
- (void)extractAndDisplayMetadataForApe:(NSURL *)trackURL;
- (void)closeApeDecoder;
- (void)mostrarMetadadosDaFaixaDoCD:(NSURL *)url;
- (void)tocarCD;
- (void)perguntarSeTocaCD;

@property (nonatomic, strong) NSImageView *coverArtView;

// A capa que roda (ver -mostrarCapa:doAlbum:). albumDaCapa: o álbum da capa à
// vista (ou o caminho da faixa, se não houver álbum); capaEhGenerica: está à
// vista o CD genérico (placeholder.png); capaGiratoria: a vista com a camada
// que roda, por cima da capa, só durante a rotação; capaPassouOMeio: a rotação
// já vai na segunda metade, com a capa nova; flacCapasLidas: imagens PICTURE
// da FLAC em leitura, para pôr o CD genérico se não houver nenhuma.
@property (nonatomic, copy, nullable) NSString *albumDaCapa;
@property (nonatomic) BOOL capaEhGenerica;
@property (nonatomic, strong, nullable) NSView *capaGiratoria;
@property (nonatomic) BOOL capaPassouOMeio;
// A faixa a que o ⏮️ levou: a capa dela roda ao contrário, como quem volta a
// página. Só vale para essa faixa; a seguinte, seja como for, roda para a frente.
@property (nonatomic, strong, nullable) NSURL *capaParaTrasDe;
@property (atomic) NSUInteger flacCapasLidas;
- (void)mostrarCapa:(nullable NSImage *)capa doAlbum:(nullable NSString *)album;

// CD de áudio montado (ver «CD de áudio»). As faixas do disco vão para uma lista
// temporária; o que se mostra de cada uma vem da fonoteca, pelo identificador
// freedb. cdFaixas: caminho da faixa no disco → título, artista, álbum, número e,
// se o disco estiver na fonoteca, o FLAC correspondente.
@property (nonatomic, strong, nullable) NSURL *cdVolumeURL;
@property (nonatomic, copy, nullable) NSDictionary<NSString *, NSDictionary *> *cdFaixas;
@property (nonatomic, strong, nullable) NSData *cdCapa;
@property (nonatomic, copy, nullable) NSString *cdDescricao;
@property (nonatomic) BOOL cdAquecido;              // o leitor já passou a paragem do arranque
@property (nonatomic) BOOL cdTocarQuandoAquecido;   // pediu-se «Tocar» durante o aquecimento
@property (atomic) NSUInteger cdGeracao;            // muda a cada disco: o aquecimento de outro desiste (lida fora do principal)
@property (nonatomic, strong, nullable) NSMenuItem *cdMenuItem;
@property (nonatomic, strong) NSTextField *artistLabel;
@property (nonatomic, strong) NSTextField *albumLabel;
@property (nonatomic, strong) NSTextField *titleLabel;

@property (weak) IBOutlet NSTextField *trackNumberLabel;
@property (weak) IBOutlet NSMenuItem *openRecentMenuItem;

@property (nonatomic, strong) NSButton *playButton;
@property (nonatomic, strong) NSButton *pauseButton;
@property (nonatomic, strong) NSButton *stopButton;
@property (nonatomic, strong) NSButton *forwardButton;
@property (nonatomic, strong) NSButton *backwardButton;
@property (nonatomic, strong) NSButton *repeatButton;
@property (nonatomic, strong) NSButton *recordButton;
@property (nonatomic, strong) NSButton *ejectButton;    // ⏏️: só activo com um CD de áudio no leitor

@property (nonatomic, assign) BOOL isRepeatModeActive;
@property (nonatomic, assign) BOOL isCalledFromPlayNextTrack;

@property (nonatomic, strong) NSButton *shuffleButton;

@property (nonatomic, strong) ZPBarraDeProgresso *progressBar;  // Progress bar
@property (nonatomic, strong) HistogramView *histogramView;

@property (nonatomic, strong) ZPOpusDecoder *opusDecoder;

@property (nonatomic, strong) AVAudioPlayer *audioPlayer;

// A faixa adiantada em memória. Ver «Faixa adiantada em memória», mais abaixo:
// nada disto se lê ou escreve directamente, é tudo pelos métodos de lá.
@property (nonatomic, strong) NSData *prefetchedData;
@property (nonatomic, strong) NSURL *prefetchedTrackURL;
@property (nonatomic, assign) uint64_t prefetchGeneration;
// O ganho da faixa adiantada, lido na mesma ida ao disco que os bytes. É o que
// permite o ganho estar aplicado antes do -play em vez de chegar a meio da
// música — ver «ReplayGain adiantado».
@property (nonatomic, assign) ZPReplayGainLido prefetchedGain;

// Properties to cache the directory modification date and audio files
@property (nonatomic, strong) NSDate *directoryModificationDate;
@property (nonatomic, strong) NSArray<NSURL *> *cachedAudioFiles;

// Vigilância da pasta de músicas. O mtime da raiz só muda quando se cria ou apaga
// algo diretamente dentro dela, pelo que copiar um álbum para uma pasta de artista
// já existente passava despercebido. O FSEvents cobre a árvore toda.
@property (nonatomic, assign) FSEventStreamRef directoryEventStream;
@property (nonatomic, copy) NSString *watchedDirectoryPath;
@property (nonatomic, assign) BOOL audioLibraryNeedsReload;
@property (nonatomic, assign) BOOL hasCompletedInitialScan;
@property (nonatomic, assign) NSUInteger pendingReloadGeneration;
// Registo na fonoteca (fonoteca.py registar) das pastas que o FSEvents viu mudar
// — ver «Registo na fonoteca». Tudo na thread principal.
@property (nonatomic, strong) NSMutableSet<NSString *> *caminhosPorRegistar;
@property (nonatomic, assign) NSUInteger geracaoDoRegisto;
@property (nonatomic, strong) NSTask *registoTask;
// O último evento do FSEvents que chegou; guarda-se (fsEventsUltimoId) quando
// nada do que ele trouxe ficou por registar — ver -startWatchingSongsDirectory.
@property (nonatomic) FSEventStreamEventId ultimoEventoVisto;
// As pastas de um registo que rebentou (o fonoteca.py saiu com outra coisa que
// 0 ou 1). Enquanto houver, o último evento não se guarda — o arranque seguinte
// volta a entregá-las — e entram no próximo registo que corra.
@property (nonatomic, strong) NSMutableSet<NSString *> *caminhosQueFalharam;
- (void)guardarUltimoEventoDoFSEvents;
// A janela das ligações abriu com um registo a correr: sincroniza-se quando
// ele acabar (ver -sincronizarParaAsLigacoes).
@property (nonatomic) BOOL sincronizarDepoisDoRegisto;
- (void)agendarRegistoNaFonoteca:(NSSet<NSString *> *)caminhos tudo:(BOOL)tudo;   // chamado do callback do FSEvents
// As faixas do Música (fonoteca.py sincronizar-musica) — ver «Faixas do Música».
@property (nonatomic, strong) NSTask *sincronizacaoTask;
@property (nonatomic, strong) NSTimer *relogioDaSincronizacao;
// A verificação diária da fonoteca (fonoteca.py consistencia) — ver «Consistência da fonoteca».
@property (nonatomic, strong) NSTask *consistenciaTask;
@property (nonatomic) BOOL aVerificarNoAccurateRip;   // uma volta da verificação a decorrer
@property (nonatomic, strong) ZPLigacoesDoMusicaWindowController *ligacoesDoMusica;
@property (nonatomic, assign) BOOL isPlaylistModeActive; // Indicates if an M3U8 playlist is loaded
// A estação (ver «Estação»): a lista que o vectorizar devolveu, enquanto for ela
// a lista em vigor, e o nome com que se gravará.
@property (nonatomic, strong) NSArray<NSURL *> *estacaoCorrente;
@property (nonatomic, copy) NSString *estacaoNome;
@property (nonatomic, strong) NSURL *estacaoFicheiro;   // onde já foi guardada; nil enquanto não o for
@property (nonatomic, copy) NSString *estacaoSemente;      // a semente dada ao vectorizar, para os gestos; nil se foi um excerto
// Uma estação tirada do excerto de uma faixa do catálogo guarda-o até ser
// trocada por outra lista: é com ele que se prolonga. Antes apagava-se logo,
// a estação ficava sem semente e repetia as primeiras faixas a noite toda
// (2026-11-30, «Future Love» dos Ride: 40 faixas em ciclo das 21:55 às 07:40).
@property (nonatomic, strong) NSURL *estacaoExcerto;
@property (nonatomic, copy) NSArray<NSString *> *estacaoQuemE;   // artista, álbum e título do excerto, para o vectorizar
@property (nonatomic, strong) NSArray<NSURL *> *estacaoFila;              // o que falta tocar, com as desmarcadas (janela «A seguir»)
@property (nonatomic, strong, nullable) NSTimer *esperaDaLimpeza;
@property (nonatomic, strong) NSMutableSet<NSString *> *estacaoDesmarcadas;   // as chaves das que não são para tocar
@property (nonatomic, strong) NSMutableOrderedSet<NSString *> *estacaoPromovidas;   // as que foram arrastadas para cima (o rumo)
@property (nonatomic, strong) NSMutableOrderedSet<NSString *> *estacaoRejeitadas;   // as desmarcadas, desta vez e das anteriores com a mesma semente
@property (nonatomic, assign) BOOL estacaoEsgotada;      // o vectorizar já não tem mais nada para a prolongar
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSArray<NSString *> *> *estacaoInfo;   // chave → artista, título, álbum
@property (nonatomic, assign) BOOL estacaoAPreparar;    // à espera da base, do catálogo ou do vectorizar
// Uma lista M3U ou um CD a tocar (ver «A seguir»): a lista como se abriu, de
// onde cada ciclo recomeça, e os ajustes da janela, que valem até ao fim do ciclo.
@property (nonatomic, copy, nullable) NSArray<NSURL *> *listaDoCiclo;
@property (nonatomic, strong, nullable) NSArray<NSURL *> *listaFila;              // o que falta tocar no ciclo, com as desmarcadas
@property (nonatomic, strong, nullable) NSMutableSet<NSString *> *listaDesmarcadas;
@property (nonatomic, strong, nullable) NSMutableArray<NSURL *> *listaProximoBaralho;   // com o aleatório: o ciclo seguinte, já tirado
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSArray<NSString *> *> *listaInfo;   // chave → artista, título, álbum, lugar
@property (nonatomic) NSUInteger cicloDaFilaActual;     // muda a cada fila nova ou ciclo novo (a janela larga a ordenação)
@property (nonatomic) BOOL listaDeFicheiro;             // a lista do ciclo veio de uma M3U8 (não de um CD): o aleatório encadeia por semelhança
@property (nonatomic) NSUInteger cicloEncadeado;      // o cicloDaFilaActual + 1 do último pedido ao «ordenar» (0: nenhum), para não pedir duas vezes
// Uma estação não baralha: o aleatório que estava ligado fica suspenso (o botão
// em cinzento-claro) e volta quando a estação dá lugar a outra lista.
@property (nonatomic) BOOL aleatorioSuspenso;
@property (nonatomic, strong, nullable) NSArray<NSURL *> *listaDoGenio;   // uma lista feita pela Joana na conversa: tem uma ordem pensada, e também não se baralha
@property (nonatomic, strong) NSTask *assinaturasTask;
@property (nonatomic, strong) NSURL *sementeDoMusicaACabeca;   // a linha «musica:» da semente, quando a estação nasce do excerto dela
@property (nonatomic, copy) NSArray<NSString *> *sementeDoExcerto;   // artista, álbum e título da faixa de que se tirou o excerto (para o vectorizar a reconhecer)
@property (nonatomic) NSInteger caixaDesde;        // a primeira faixa da lista que a caixa das músicas mostra (0 fora de uma estação)
@property (nonatomic, strong) ZPOrigens *janelaDasOrigens;   // Reprodução ▸ Origens…
@property (nonatomic, strong) ZPContagens *janelaDasContagens;   // Reprodução ▸ Contagens…
@property (nonatomic, strong) NSTask *mapearTask;   // o «vectorizar mapear» a correr
@property (nonatomic, copy, nullable) NSString *listaNome;  // o nome da M3U8 a tocar, para a memória do génio
@property (nonatomic, strong) NSTask *genioTask;            // o «genio estudar» em curso
@property (nonatomic, strong, nullable) NSTask *curaTask;   // o «genio curar» em curso
@property (nonatomic) BOOL listaCurada;                     // a lista em vigor volta a ser curada em cada ciclo
@property (nonatomic) BOOL estacaoCurada;                   // e a estação, sempre que se prolonga
@property (nonatomic, strong) NSMenu *menuDoGenio;
@property (nonatomic, strong, nullable) NSTask *ouvidoTask;     // o «vectorizar escutar» da linha do Música que está a tocar
@property (nonatomic, copy, nullable) NSString *ouvidoPid;      // a última linha que se escutou, ou se decidiu não escutar
@property (nonatomic, strong, nullable) ZPJoana *joana;                        // uma só, para as duas janelas
@property (nonatomic, strong, nullable) ZPConversaWindowController *conversa;
@property (nonatomic, strong, nullable) ZPPerguntasWindowController *perguntas;
@property (nonatomic, strong, nullable) NSTask *licaoTask;  // o «genio aprender» em curso
@property (nonatomic, strong, nullable) AVSpeechSynthesizer *vozDoGenio;
@property (nonatomic, strong, nullable) AVAudioPlayer *somDoGenio;
@property (nonatomic, strong, nullable) NSMutableData *tramasDoGenio;
@property (atomic) double frequenciaDoGenio;
@property (nonatomic, strong) NSTask *refinarTask;                // o «vectorizar refinar» em curso
@property (nonatomic, strong) NSTimer *relogioDeRefinar;
@property (nonatomic, strong) NSTask *associarTask;               // o «vectorizar associar» em curso
@property (nonatomic, strong) NSTimer *fimDaLinhaDoMusica;         // a paragem marcada para o fim da linha do Música
@property (nonatomic, strong) ZPDescobertas *descobertas;         // a janela «A seguir», feita quando se pede
@property (nonatomic, strong) NSMenu *menuDaReproducao;

@property (nonatomic, strong) NSArray<NSURL *> *audioFiles;
@property (nonatomic, assign) NSInteger currentTrackIndex;
@property (nonatomic, strong) NSMutableArray<NSURL *> *shuffledAudioFiles; // Shuffled list for shuffle functionality

@property (nonatomic, strong) NSTimer *progressUpdateTimer;  // Timer to update progress bar

@property (strong, nonatomic) NSPanel *aboutPanel; // This makes the panel accessible in your methods
// Contagem de reproduções. Uma faixa conta uma única vez por reprodução, ao fim de
// kPlayCountThreshold segundos de audição efectiva. Avançar antes disso não conta;
// pausar e retomar não volta a contar.
@property (nonatomic, strong) NSTimer *playCountTimer; // Timer to delay play count increment
@property (nonatomic, copy) NSString *playCountTrackPath;   // faixa da sessão de contagem actual
@property (nonatomic, assign) BOOL playCountAlreadyCounted; // já contou nesta reprodução?
@property (nonatomic, strong) NSDate *playCountDeadline;    // instante em que deve contar
@property (nonatomic, assign) NSTimeInterval playCountRemaining; // tempo em falta, enquanto suspenso
// Reprodução suspensa pelo botão ⏸️. É o estado que dá a selecção verde ao botão e
// que permite ao botão ▶️ retomar onde ficou, em vez de recomeçar a faixa.
@property (nonatomic, assign) BOOL isPlaybackPaused;
@property (nonatomic, strong) NSURL *currentTrackURL; // To keep track of the current playing track
@property (nonatomic, strong) NSMutableDictionary<NSURL *, NSURL *> *shuffledToOriginalMap;

@property (strong) NSTask *cavaTask;

@property (nonatomic, strong) ZPAirPlay *airPlayManager;
//@property (nonatomic, strong) NSTimer *refreshTimer;

@property (strong, nonatomic) ZPAudioCapture *audioCapture;
@property (assign, nonatomic) BOOL isRecording;
// Enquanto se grava pelo BlackHole: o observador das mudanças de faixa do
// Música, que acerta a frequência do BlackHole pela do master (ver
// -acertarFrequenciaPeloMusica).
@property (strong, nonatomic) id observadorDoMusica;
// As perguntas repetidas pela frequência (ver -acertarFrequenciaPeloMusica:):
// a geração cancela as de uma faixa anterior; a faixa da gravação e se ela
// ainda é a primeira dizem se o som já gravado se pode deitar fora.
@property (assign, nonatomic) NSUInteger geracaoDaFrequencia;
@property (copy, nonatomic) NSString *faixaDaGravacao;
@property (copy, nonatomic) NSString *faixaMarcadaNaTOC;   // o «pid» de ZPMusicNowPlaying
@property (strong, nonatomic) NSMutableSet<NSString *> *faixasMarcadasNaTOC;   // os «pid» deste ficheiro
@property (strong, nonatomic) NSMutableSet<NSString *> *albunsComCapa;   // os da gravação em curso
@property (assign, nonatomic) BOOL aindaNaPrimeiraFaixa;
// O recomeço automático pela grelha (ver -estadoDaGrelhaMudou:): quantos já
// houve nesta gravação, a geração que cancela uma espera pendente quando a
// gravação pára ou recomeça por outro motivo, e desde quando se espera que a
// grelha volte (o relógio do systemUptime).
@property (assign, nonatomic) NSUInteger recomecosPelaGrelha;
@property (assign, nonatomic) NSUInteger geracaoDoRecomeco;
@property (assign, nonatomic) NSTimeInterval esperaPelaGrelhaDesde;   // 0: não se espera
// O que estava no Música antes de a gravação o pôr no máximo (ver
// -porOMusicaNoMaximoParaGravar): o volume, se houver que o repor, e o equalizador.
// O recomeço pela grelha pára e inicia a gravação sem repor nada pelo meio.
@property (assign, nonatomic) BOOL haVolumeDoMusicaARepor;
@property (assign, nonatomic) NSInteger volumeDoMusicaARepor;
@property (assign, nonatomic) BOOL equalizadorDoMusicaARepor;
@property (assign, nonatomic) BOOL recomecoPelaGrelhaEmCurso;
// O que o cursor do BlackHole atenuava, passado para a ponte enquanto se grava
// (dB, <= 0; 0: nada), e a vigilância do cursor durante a gravação.
@property (assign, nonatomic) double atenuacaoNaPonte;
@property (copy, nonatomic) AudioObjectPropertyListenerBlock vigiaDoVolumeDoBlackHole;
@property (assign, nonatomic) AudioDeviceID blackHoleVigiado;
@property (assign, nonatomic) NSUInteger geracaoDoVolumeDoBlackHole;
// O estado da grelha da gravação em curso, que dá a cor ao ⏺.
@property (assign, nonatomic) ZPEstadoDaGrelha estadoDaGrelha;
// O álbum que se está a gravar, para parar no fim dele (ver
// -terminouOAlbumDaGravacao:).
@property (copy, nonatomic) NSString *albumDaGravacao;
// A janela a mostrar o que o Música toca (ver «O Música na janela»).
@property (strong, nonatomic) id observadorDoMusicaNaJanela;
@property (strong, nonatomic) NSTimer *relogioDoMusica;
@property (assign, nonatomic) BOOL aMostrarOMusica;
// Listas mistas: a linha «musica:» que o Música está a tocar a mando da lista.
@property (copy, nonatomic) NSString *pidDoMusicaDaLista;
@property (assign, nonatomic) BOOL musicaDaListaTocou;       // já se viu a tocar
@property (assign, nonatomic) BOOL musicaDaListaDoCatalogo;  // «URL track»: o Música não lhe marca audições
@property (strong, nonatomic) NSDate *musicaDaListaPedidaEm;
@property (assign, nonatomic) double musicaDaListaPosicaoVista;   // até onde o Música disse que a linha chegou
@property (assign, nonatomic) NSUInteger saltosSeguidos;     // linhas saltadas de seguida
@property (assign, nonatomic) BOOL aAndarParaTras;           // o ⏮️ salta para trás
// A estação acabada de pedir a partir do que o Música toca: quando ficar
// pronta, a lista assume essa faixa como a sua faixa em curso.
@property (copy, nonatomic) NSString *pidAAssumirDoMusica;
// O «A tocar» do sistema (ver «Centro A tocar»): a assinatura do que lá está,
// para só se reescrever quando muda, e a última posição conhecida, porque em
// pausa os motores de AudioQueue não dão relógio.
@property (strong, nonatomic) NSTimer *relogioAgoraATocar;
@property (copy, nonatomic) NSString *assinaturaAgoraATocar;
@property (assign, nonatomic) double posicaoAgoraATocar;
@property (assign, nonatomic) BOOL musicaATocar;
@property (assign, nonatomic) double musicaPosicao;
@property (assign, nonatomic) double musicaDuracao;
@property (strong, nonatomic) NSDate *musicaQuando;
@property (copy, nonatomic) NSString *musicaFaixaMostrada;
// «3/13», a posição da faixa do Música no disco, só durante as gravações (ver
// -escreverTituloDoMusica:chave:); a chave é a da faixa a que se refere.
@property (copy, nonatomic) NSString *posicaoDoMusica;
@property (copy, nonatomic) NSString *posicaoDoMusicaChave;
@property (assign, nonatomic) NSUInteger musicaTiques;
@property (assign, nonatomic) NSUInteger musicaFalhas;
// A faixa do catálogo (fora da biblioteca do Música) que está a tocar, quanto
// já tocou desta vez e se já contou, e a contagem dela na base (nil enquanto
// não se leu).
@property (copy, nonatomic) NSDictionary *faixaDoCatalogo;
@property (assign, nonatomic) double catalogoOuvido;
@property (assign, nonatomic) BOOL catalogoContado;
@property (assign, nonatomic) BOOL catalogoATocar;
@property (strong, nonatomic) NSDate *catalogoDesde;
@property (strong, nonatomic) NSNumber *contagemDoCatalogo;
// A última capa que o Música deu e de que álbum era (ver -actualizarOMusicaNaJanela).
@property (strong, nonatomic) NSData *capaDoMusicaDados;
@property (copy, nonatomic) NSString *capaDoMusicaAlbum;

// AirPlay-related properties
@property (strong) NSButton *airPlayButton;
@property (strong) NSPopover *airPlayPopover;
@property (nonatomic, strong) NSButton *currentlySelectedCheckbox;
@property (nonatomic, strong) NSString *selectedDeviceName; // Store the selected device name
@property (nonatomic, strong) ZPAirPlayStreamer *airPlayStreamer;
@property (nonatomic, assign) BOOL isProgrammaticChange;

// Silêncios longos detectados na faixa actual (NSValue com ZPSilenceGap), por ordem
// crescente de início. Escrita na thread principal, lida pelos temporizadores.
@property (copy) NSArray<NSValue *> *silenceGaps;

// To implement s2b when using headphones (or line out)
@property (strong, nonatomic) NSTask *bs2bTask;
@property (strong, nonatomic) NSTimer *bs2bHeadphonePollTimer;
@property (assign, nonatomic) BOOL bs2bLastHeadphonesConnected;
// Botão que liga e desliga o filtro. O estado que manda é o bs2bUserEnabled;
// o botão é só o espelho dele — desenha-se a partir daí, nunca ao contrário.
@property (strong, nonatomic) NSButton *bs2bToggleButton;
// O utilizador quer o processamento ligado? Só tem significado com
// auscultadores: nas colunas a ponte corre sempre em passagem limpa.
@property (assign, nonatomic) BOOL bs2bUserEnabled;
// Com que configuração é que a ponte que está a correr foi lançada. Serve para
// não a reiniciar à toa: reiniciar corta o som por um instante.
@property (copy,   nonatomic) NSString *bs2bRunningOutputName;
@property (copy,   nonatomic) NSString *bs2bRunningProfile;
@property (copy,   nonatomic) NSString *bs2bRunningEq;
@property (assign, nonatomic) BOOL bs2bRunningProcessing;
@property (assign, nonatomic) double bs2bRunningVolume;   // dB do --volume (0: sem ele)
// Guarda contra reentrância: ver a nota em -stopBs2bIfRunning.
@property (assign, nonatomic) BOOL bs2bAplicando;
- (void)updateBs2bToggleButtonAppearance;
- (void)applyBs2bConfigurationWithOutput:(NSString *)nomeSaida;

@end

#pragma mark - Botões de transporte

// Os nove botões de transporte usam emojis como título, e os emojis da Apple
// Color Emoji não são símbolos soltos: cada um é um ladrilho quadrado com o
// desenho lá dentro. Isso obriga a dois acertos, um por eixo, porque os fundos
// verde e vermelho da selecção têm de assentar centrados nesse ladrilho.

// Eixo horizontal. A fonte não centra a tinta na própria caixa de avanço: a
// 18 pt o avanço mede 24 pt, a tinta 21 pt, e sobram 1,165 pt à esquerda contra
// 1,834 pt à direita. O AppKit centra o avanço no rectângulo do título — que
// nestes botões é exactamente igual aos bounds, medi-o —, e como o avanço é
// simétrico o centramento está certo do lado dele; é a tinta que fica 0,335 pt
// à esquerda do meio. Num parágrafo centrado, o recuo da primeira linha desloca
// o texto metade do seu valor, portanto 1 pt de recuo empurra o glifo meio ponto
// para a direita e o ladrilho passa a assentar simetricamente sobre a grelha de
// pixéis. Confirmei na janela a correr: 2 px de cor de cada lado, nos oito
// botões. Como o «attributedTitle» ignora o «alignment» do botão, o parágrafo
// tem de trazer o centrar consigo.
static NSAttributedString *ZPTituloDeBotaoDeTransporte(NSString *glifo) {
    NSMutableParagraphStyle *estilo = [[NSMutableParagraphStyle alloc] init];
    estilo.alignment = NSTextAlignmentCenter;
    estilo.firstLineHeadIndent = 1.0;

    return [[NSAttributedString alloc] initWithString:glifo attributes:@{
        NSFontAttributeName: [NSFont systemFontOfSize:18 weight:NSFontWeightSemibold],
        NSParagraphStyleAttributeName: estilo
    }];
}

// Eixo vertical. Aqui não há acerto que sirva, porque o problema não é de
// centramento mas de aritmética: a 18 pt o ladrilho rasteriza com 22 colunas
// mas apenas 21 linhas. Num botão de 26×26 sobram 26 − 22 = 4 px na horizontal,
// que se repartem certos, dois de cada lado; na vertical sobram 26 − 21 = 5 px,
// número ímpar que não há como dividir em dois. Medido na janela a correr, nos
// oito botões: duas linhas vazias acima do ícone e três abaixo.
//
// Mexer no glifo não resolve — deslocá-lo só troca 2/3 por 3/2 — e mexer na
// altura do botão também não, porque o título é recentrado na nova caixa e a
// assimetria acompanha-o. O que resolve é encolher o rectângulo pintado: uma
// linha a menos, tirada por baixo, deixa exactamente 2 px de cor a toda a volta.
//
// Por isso o fundo é pintado aqui, na célula, e não na camada do botão: a
// «layer.backgroundColor» está presa aos bounds e não permite este recorte, e
// uma subcamada não serve porque as subcamadas desenham por cima do conteúdo da
// vista, ou seja tapariam o emoji. Desenhado na célula, fica por baixo do
// título, que é onde tem de estar.
@interface ZPCelulaDeBotaoDeTransporte : NSButtonCell
// Cor da selecção, ou nil quando o botão não está seleccionado.
@property (nonatomic, strong) NSColor *corDeFundo;
@end

@implementation ZPCelulaDeBotaoDeTransporte

- (void)drawWithFrame:(NSRect)frame inView:(NSView *)controlView {
    if (self.corDeFundo) {
        // O NSButton é uma vista invertida (y cresce para baixo), portanto a
        // linha a descontar sai simplesmente da altura.
        NSRect fundo = frame;
        fundo.size.height -= 1.0;
        if (!controlView.isFlipped) {
            fundo.origin.y += 1.0;
        }

        [self.corDeFundo setFill];
        [[NSBezierPath bezierPathWithRoundedRect:fundo xRadius:6.0 yRadius:6.0] fill];
    }

    [super drawWithFrame:frame inView:controlView];
}

@end

// Põe o botão a usar a célula acima e assenta-lhe o título já compensado.
static void ZPPreparaBotaoDeTransporte(NSButton *botao, NSString *glifo) {
    ZPCelulaDeBotaoDeTransporte *celula = [[ZPCelulaDeBotaoDeTransporte alloc] init];
    [celula setButtonType:NSButtonTypeMomentaryPushIn];
    celula.bordered = NO;
    celula.controlSize = NSControlSizeLarge;
    botao.cell = celula;

    botao.attributedTitle = ZPTituloDeBotaoDeTransporte(glifo);
}

// Selecciona ou desselecciona um botão de transporte. Passar nil tira a cor.
static void ZPPintaBotaoDeTransporte(NSButton *botao, NSColor *cor) {
    ZPCelulaDeBotaoDeTransporte *celula = (ZPCelulaDeBotaoDeTransporte *)botao.cell;
    if (![celula isKindOfClass:[ZPCelulaDeBotaoDeTransporte class]]) {
        return;
    }

    celula.corDeFundo = cor;
    botao.needsDisplay = YES;
}

#pragma mark - Monkey's Audio (APE)

// Monkey's Audio pela libMAC do SDK oficial (13.27), ligada estaticamente. Usa-se
// a interface C do MACDll.h, mas sem incluir o cabeçalho: é C++ (espaços de
// nomes, argumentos por omissão) e não entra num .m. As funções são exportadas
// sem decoração de C++, portanto chega declará-las aqui com tipos C. A libMAC é
// C++ por dentro: o alvo tem de ligar também a libc++.
//
// Abre-se sempre pela variante «W», com o caminho em wchar_t (UTF-32 em macOS).
// A outra passa o caminho por uma conversão de «ANSI» que não percebe UTF-8, e
// falha com erro -1 em qualquer nome com acentos — que na fonoteca são muitos.
extern void   *c_APEDecompress_CreateW(const wchar_t *ficheiro, int *erro);
extern void    c_APEDecompress_Destroy(void *ape);
extern int     c_APEDecompress_GetData(void *ape, unsigned char *buffer, int64_t blocos, int64_t *obtidos);
extern int     c_APEDecompress_Seek(void *ape, int64_t bloco);
extern int64_t c_APEDecompress_GetInfo(void *ape, int campo, int64_t p1, int64_t p2);

// Valores de APE_INFO_FIELDS / APE_DECOMPRESS_FIELDS, do MACLib.h.
enum {
    kZPApeTaxa            = 1003,   // APE_INFO_SAMPLE_RATE
    kZPApeBits            = 1004,   // APE_INFO_BITS_PER_SAMPLE
    kZPApeCanais          = 1006,   // APE_INFO_CHANNELS
    kZPApeAlinhamento     = 1007,   // APE_INFO_BLOCK_ALIGN (bytes por bloco, todos os canais)
    kZPApeTotalDeBlocos   = 1016,   // APE_INFO_TOTAL_BLOCKS
    kZPApeBlocoActual     = 2000,   // APE_DECOMPRESS_CURRENT_BLOCK
};

static void *ZPAbrirApe(NSURL *url, int *erro) {
    NSMutableData *largo = [[url.path dataUsingEncoding:NSUTF32LittleEndianStringEncoding] mutableCopy];
    if (!largo) return NULL;
    uint32_t terminador = 0;
    [largo appendBytes:&terminador length:sizeof terminador];
    return c_APEDecompress_CreateW((const wchar_t *)largo.bytes, erro);
}

// Uma amostra APE (PCM inteiro little-endian, 8 a 32 bits; 8 bits sem sinal,
// como no WAV) passada a 16 bits com sinal, que é o que a AudioQueue recebe —
// igual ao caminho do WavPack.
static inline int16_t ZPAmostraApeEm16(const unsigned char *p, int bits) {
    switch (bits) {
        case 8:  return (int16_t)(((int)p[0] - 128) << 8);
        case 16: return (int16_t)(p[0] | (p[1] << 8));
        case 24: return (int16_t)(p[1] | (p[2] << 8));
        case 32: return (int16_t)(p[2] | (p[3] << 8));
        default: return 0;
    }
}

// A mesma amostra como número real em [-1, 1), para a análise de silêncio, sem
// perder os bits de baixo que a passagem a 16 bits deita fora.
static inline double ZPAmostraApeEmReal(const unsigned char *p, int bits) {
    switch (bits) {
        case 8:  return ((int)p[0] - 128) / 128.0;
        case 16: return (int16_t)(p[0] | (p[1] << 8)) / 32768.0;
        case 24: return ((int32_t)(((uint32_t)p[0] << 8) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 24)) >> 8) / 8388608.0;
        case 32: return (int32_t)(p[0] | (p[1] << 8) | (p[2] << 16) | ((uint32_t)p[3] << 24)) / 2147483648.0;
        default: return 0.0;
    }
}

// Etiquetas APEv2 do fim do ficheiro (rodapé «APETAGEX», com ou sem uma ID3v1 a
// seguir). É o formato que o abcde e o rsgain escrevem nos .ape. Devolve as
// chaves em minúsculas — o APEv2 não distingue maiúsculas nas chaves — e os
// valores em bruto: texto UTF-8 ou, nos itens binários («cover art (front)»),
// o nome do ficheiro terminado em zero seguido da imagem.
static NSDictionary<NSString *, NSData *> *ZPLerEtiquetasAPEv2(NSURL *url) {
    NSFileHandle *ficheiro = [NSFileHandle fileHandleForReadingFromURL:url error:NULL];
    if (!ficheiro) return @{};

    NSMutableDictionary<NSString *, NSData *> *itens = [NSMutableDictionary dictionary];
    unsigned long long fim = 0;
    if (![ficheiro seekToEndReturningOffset:&fim error:NULL] || fim < 32) {
        [ficheiro closeFile];
        return itens;
    }

    // Uma ID3v1 («TAG», 128 bytes) pode vir depois da APEv2.
    if (fim >= 128 + 32 && [ficheiro seekToOffset:fim - 128 error:NULL]) {
        NSData *id3 = [ficheiro readDataUpToLength:3 error:NULL];
        if (id3.length == 3 && memcmp(id3.bytes, "TAG", 3) == 0) fim -= 128;
    }

    NSData *rodape = nil;
    if ([ficheiro seekToOffset:fim - 32 error:NULL]) rodape = [ficheiro readDataUpToLength:32 error:NULL];
    const uint8_t *r = rodape.bytes;
    if (rodape.length != 32 || memcmp(r, "APETAGEX", 8) != 0) {
        [ficheiro closeFile];
        return itens;
    }

    // Tamanho (itens + rodapé, sem o cabeçalho) e número de itens, little-endian.
    uint32_t tamanho = r[12] | (r[13] << 8) | (r[14] << 16) | ((uint32_t)r[15] << 24);
    uint32_t total   = r[16] | (r[17] << 8) | (r[18] << 16) | ((uint32_t)r[19] << 24);
    if (tamanho < 32 || tamanho > 16 * 1024 * 1024 || tamanho > fim) {
        [ficheiro closeFile];
        return itens;
    }

    NSData *corpo = nil;
    if ([ficheiro seekToOffset:fim - tamanho error:NULL]) corpo = [ficheiro readDataUpToLength:tamanho - 32 error:NULL];
    [ficheiro closeFile];
    const uint8_t *b = corpo.bytes;
    NSUInteger n = corpo.length, pos = 0;

    for (uint32_t i = 0; i < total && pos + 8 < n; i++) {
        uint32_t comprimento = b[pos] | (b[pos + 1] << 8) | (b[pos + 2] << 16) | ((uint32_t)b[pos + 3] << 24);
        pos += 8;                                            // comprimento + flags
        const uint8_t *zero = memchr(b + pos, 0, n - pos);
        if (!zero) break;
        NSString *chave = [[NSString alloc] initWithBytes:b + pos length:(NSUInteger)(zero - (b + pos))
                                                 encoding:NSUTF8StringEncoding];
        pos = (NSUInteger)(zero - b) + 1;
        if (comprimento > n - pos) break;
        if (chave.length > 0) itens[chave.lowercaseString] = [corpo subdataWithRange:NSMakeRange(pos, comprimento)];
        pos += comprimento;
    }
    return itens;
}

static NSString *ZPTextoAPEv2(NSDictionary<NSString *, NSData *> *itens, NSString *chave) {
    NSData *valor = itens[chave];
    return valor ? [[NSString alloc] initWithData:valor encoding:NSUTF8StringEncoding] : nil;
}

#pragma mark - CD de áudio

// Um CD de áudio montado pelo macOS: sistema de ficheiros «cddafs», uma faixa por
// ficheiro («1 Audio Track.aiff»…) e o índice do disco no .TOC.plist escondido.
// Não traz etiquetas nem capa; o que se mostra vem da fonoteca, pelo
// identificador freedb que o abcde grava nos FLAC (CDDB=…) e que se calcula aqui
// a partir do índice, sem rede.
static BOOL ZPEhCDDeAudio(NSURL *volume) {
    struct statfs info;
    if (!volume.isFileURL || statfs(volume.fileSystemRepresentation, &info) != 0) return NO;
    return strcmp(info.f_fstypename, "cddafs") == 0;
}

static NSInteger ZPNumeroDaFaixaDoCD(NSURL *faixa) {
    return faixa.lastPathComponent.integerValue;   // «12 Audio Track.aiff» → 12
}

// As faixas pela ordem do disco (pelo número, e não pela ordem alfabética, que
// poria a 10 antes da 2).
static NSArray<NSURL *> *ZPFaixasDoCD(NSURL *volume) {
    NSArray<NSURL *> *conteudo = [[NSFileManager defaultManager] contentsOfDirectoryAtURL:volume
                                                               includingPropertiesForKeys:nil
                                                                                  options:NSDirectoryEnumerationSkipsHiddenFiles
                                                                                    error:NULL];
    NSMutableArray<NSURL *> *faixas = [NSMutableArray array];
    for (NSURL *f in conteudo) {
        NSString *ext = f.pathExtension.lowercaseString;
        if (([ext isEqualToString:@"aiff"] || [ext isEqualToString:@"aif"]) && ZPNumeroDaFaixaDoCD(f) > 0) {
            [faixas addObject:f];
        }
    }
    [faixas sortUsingComparator:^NSComparisonResult(NSURL *a, NSURL *b) {
        return [@(ZPNumeroDaFaixaDoCD(a)) compare:@(ZPNumeroDaFaixaDoCD(b))];
    }];
    return faixas;
}

// Aquecimento do leitor. Medido com o iostat: uns 3 s depois de começar a ler
// um disco acabado de entrar, o leitor deixa de entregar dados durante uns 6 s
// (muda de rotação) e depois lê estável até ao fim. A reprodução lê à justa,
// sem reserva, e essa paragem ouvia-se: tocava um pouco, calava-se, seguia.
// Aqui lê-se o princípio da faixa à velocidade máxima, deitando os dados fora
// — o cddafs não guarda nada em cache, repetir uma leitura custa o mesmo —, só
// para a paragem acontecer antes de a música começar.
//
// Dá-se por aquecido quando passaram pelo menos 10 s desde a montagem e o
// último MB veio a mais de 4× o ritmo de reprodução; desiste-se aos 25 s, no
// fim da faixa, num erro de leitura (o disco saiu) ou quando `continuar` diz
// que não. Devolve um resumo para o registo. Fora do thread principal.
static NSString *ZPAquecerLeitorDeCD(NSURL *faixa, CFAbsoluteTime montagem, BOOL (^continuar)(void)) {
    static const size_t kBloco = 64 * 1024;
    static const double kRitmo = 44100.0 * 4;          // bytes/s de reprodução (16 bits, estéreo)
    static const double kMinimo = 10.0, kMaximo = 25.0;  // s desde a montagem

    int fd = open(faixa.fileSystemRepresentation, O_RDONLY);
    if (fd < 0) return [NSString stringWithFormat:@"não abriu (%s)", strerror(errno)];
    fcntl(fd, F_NOCACHE, 1);
    void *tampao = malloc(kBloco);

    CFAbsoluteTime inicio = CFAbsoluteTimeGetCurrent(), marcoDoMB = inicio;
    size_t lidos = 0, noMB = 0;
    double maiorEspera = 0, ultimoMB = 0;
    NSString *fim = @"tempo esgotado";
    while (continuar()) {
        CFAbsoluteTime antes = CFAbsoluteTimeGetCurrent();
        ssize_t n = read(fd, tampao, kBloco);
        CFAbsoluteTime depois = CFAbsoluteTimeGetCurrent();
        if (n <= 0) { fim = n == 0 ? @"fim da faixa" : @"erro de leitura"; break; }
        lidos += (size_t)n;
        noMB += (size_t)n;
        maiorEspera = MAX(maiorEspera, depois - antes);
        if (noMB >= 1024 * 1024) {
            ultimoMB = noMB / (depois - marcoDoMB) / kRitmo;   // em múltiplos do ritmo de reprodução
            noMB = 0;
            marcoDoMB = depois;
            if (depois - montagem >= kMinimo && ultimoMB > 4.0) { fim = @"aquecido"; break; }
        }
        if (depois - montagem >= kMaximo) break;
    }
    if (!continuar()) fim = @"interrompido";
    free(tampao);
    close(fd);
    return [NSString stringWithFormat:@"%@: %.1f MB em %.1f s, maior espera %.1f s, último MB a %.1f×",
            fim, lidos / 1048576.0, CFAbsoluteTimeGetCurrent() - inicio, maiorEspera, ultimoMB];
}

// Identificador freedb (o «CDDB» do abcde): soma dos dígitos dos segundos de
// início de cada faixa, duração do disco em segundos e número de faixas. Os
// blocos do .TOC.plist já contam os 150 do pré-intervalo, como pede o algoritmo.
static NSString *ZPIdentificadorFreedbDoCD(NSURL *volume, NSInteger *numeroDeFaixas) {
    NSData *dados = [NSData dataWithContentsOfURL:[volume URLByAppendingPathComponent:@".TOC.plist"]];
    if (!dados) return nil;
    NSDictionary *toc = [NSPropertyListSerialization propertyListWithData:dados options:0 format:NULL error:NULL];
    NSDictionary *sessao = [toc[@"Sessions"] isKindOfClass:[NSArray class]] ? [toc[@"Sessions"] firstObject] : nil;
    NSArray *faixas = sessao[@"Track Array"];
    long leadout = [sessao[@"Leadout Block"] longValue];
    if (![faixas isKindOfClass:[NSArray class]] || faixas.count == 0 || leadout <= 0) return nil;

    long soma = 0, primeiro = -1, n = 0;
    for (NSDictionary *faixa in faixas) {
        if ([faixa[@"Data"] boolValue]) continue;              // faixas de dados não contam
        long inicio = [faixa[@"Start Block"] longValue];
        if (primeiro < 0) primeiro = inicio;
        for (long s = inicio / 75; s > 0; s /= 10) soma += s % 10;
        n++;
    }
    if (n == 0) return nil;
    long duracao = leadout / 75 - primeiro / 75;
    if (numeroDeFaixas) *numeroDeFaixas = n;
    uint32_t id = (uint32_t)(((soma % 0xff) << 24) | (duracao << 8) | n);
    return [NSString stringWithFormat:@"%08x", id];
}

// As etiquetas Vorbis de um FLAC, com as chaves em maiúsculas. Para cada chave
// fica o primeiro valor.
static NSDictionary<NSString *, NSString *> *ZPEtiquetasFlac(NSURL *flac) {
    NSMutableDictionary<NSString *, NSString *> *etiquetas = [NSMutableDictionary dictionary];
    FLAC__StreamMetadata *bloco = NULL;
    if (!FLAC__metadata_get_tags(flac.path.fileSystemRepresentation, &bloco) || !bloco) return etiquetas;
    const FLAC__StreamMetadata_VorbisComment *vc = &bloco->data.vorbis_comment;
    for (FLAC__uint32 i = 0; i < vc->num_comments; i++) {
        NSString *entrada = [[NSString alloc] initWithBytes:vc->comments[i].entry length:vc->comments[i].length
                                                   encoding:NSUTF8StringEncoding];
        NSRange igual = [entrada rangeOfString:@"="];
        if (igual.location == NSNotFound) continue;
        NSString *chave = [entrada substringToIndex:igual.location].uppercaseString;
        if (!etiquetas[chave]) etiquetas[chave] = [entrada substringFromIndex:NSMaxRange(igual)];
    }
    FLAC__metadata_object_delete(bloco);
    return etiquetas;
}

// Identificador de disco do MusicBrainz: SHA-1 do primeiro e último número de
// faixa e dos 100 deslocamentos (o leadout e as 99 faixas possíveis), tudo em
// hexadecimal maiúsculo, e o resultado em base64 com «+/=» trocados por «._-».
static NSString *ZPDiscIDMusicBrainzDoCD(NSURL *volume) {
    NSData *dados = [NSData dataWithContentsOfURL:[volume URLByAppendingPathComponent:@".TOC.plist"]];
    if (!dados) return nil;
    NSDictionary *toc = [NSPropertyListSerialization propertyListWithData:dados options:0 format:NULL error:NULL];
    NSDictionary *sessao = [toc[@"Sessions"] isKindOfClass:[NSArray class]] ? [toc[@"Sessions"] firstObject] : nil;
    NSArray *faixas = sessao[@"Track Array"];
    long leadout = [sessao[@"Leadout Block"] longValue];
    if (![faixas isKindOfClass:[NSArray class]] || leadout <= 0) return nil;

    long deslocamentos[100] = {0};
    deslocamentos[0] = leadout;
    long primeira = 0, ultima = 0;
    for (NSDictionary *faixa in faixas) {
        if ([faixa[@"Data"] boolValue]) continue;
        long n = [faixa[@"Point"] longValue];
        if (n < 1 || n > 99) continue;
        deslocamentos[n] = [faixa[@"Start Block"] longValue];
        if (primeira == 0) primeira = n;
        ultima = n;
    }
    if (primeira == 0) return nil;

    NSMutableString *texto = [NSMutableString stringWithFormat:@"%02lX%02lX", primeira, ultima];
    for (int i = 0; i < 100; i++) [texto appendFormat:@"%08lX", deslocamentos[i]];

    NSData *bytes = [texto dataUsingEncoding:NSASCIIStringEncoding];
    unsigned char resumo[CC_SHA1_DIGEST_LENGTH];
    CC_SHA1(bytes.bytes, (CC_LONG)bytes.length, resumo);
    NSString *b64 = [[NSData dataWithBytes:resumo length:sizeof resumo] base64EncodedStringWithOptions:0];
    b64 = [b64 stringByReplacingOccurrencesOfString:@"+" withString:@"."];
    b64 = [b64 stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
    return [b64 stringByReplacingOccurrencesOfString:@"=" withString:@"-"];
}

// O que a fonoteca guarda de um disco, tirado do .TOC.plist: o TOC — os
// deslocamentos das faixas áudio em blocos (já com os 150 do pré-intervalo) e o
// leadout no fim, separados por espaços, como nas etiquetas iTunes_CDDB_1 —, o
// identificador do MusicBrainz e a duração de cada faixa em segundos, pelo
// número: até ao início da seguinte, ou até ao leadout.
static NSDictionary *ZPDadosDoDiscoParaFonoteca(NSURL *volume) {
    NSData *dados = [NSData dataWithContentsOfURL:[volume URLByAppendingPathComponent:@".TOC.plist"]];
    if (!dados) return nil;
    NSDictionary *toc = [NSPropertyListSerialization propertyListWithData:dados options:0 format:NULL error:NULL];
    NSDictionary *sessao = [toc[@"Sessions"] isKindOfClass:[NSArray class]] ? [toc[@"Sessions"] firstObject] : nil;
    NSArray *faixas = sessao[@"Track Array"];
    long leadout = [sessao[@"Leadout Block"] longValue];
    if (![faixas isKindOfClass:[NSArray class]] || leadout <= 0) return nil;

    NSMutableArray<NSString *> *partes = [NSMutableArray array];
    NSMutableDictionary<NSNumber *, NSNumber *> *duracoes = [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < faixas.count; i++) {
        NSDictionary *faixa = faixas[i];
        if ([faixa[@"Data"] boolValue]) continue;   // como no ZPIdentificadorFreedbDoCD
        long inicio = [faixa[@"Start Block"] longValue];
        long fim = i + 1 < faixas.count ? [faixas[i + 1][@"Start Block"] longValue] : leadout;
        [partes addObject:[NSString stringWithFormat:@"%ld", inicio]];
        long n = [faixa[@"Point"] longValue];
        if (n > 0 && fim > inicio) duracoes[@(n)] = @((double)(fim - inicio) / 75.0);
    }
    if (partes.count == 0) return nil;
    [partes addObject:[NSString stringWithFormat:@"%ld", leadout]];
    NSMutableDictionary *resultado = [@{ @"toc": [partes componentsJoinedByString:@" "], @"duracoes": duracoes } mutableCopy];
    NSString *discid = ZPDiscIDMusicBrainzDoCD(volume);
    if (discid) resultado[@"mb_discid"] = discid;
    return resultado;
}

// Um GET síncrono, para correr só fora do thread principal. O MusicBrainz exige
// um User-Agent que identifique a aplicação e não pede autenticação para ler.
static NSData *ZPPedidoHTTP(NSURL *url, NSInteger *estado) {
    NSMutableURLRequest *pedido = [NSMutableURLRequest requestWithURL:url
                                                          cachePolicy:NSURLRequestUseProtocolCachePolicy
                                                      timeoutInterval:15.0];
    NSString *versao = [NSBundle mainBundle].infoDictionary[@"CFBundleShortVersionString"] ?: @"0";
    [pedido setValue:[NSString stringWithFormat:@"tocaTintas/%@ ( https://github.com/zpamaral )", versao]
  forHTTPHeaderField:@"User-Agent"];
    [pedido setValue:@"application/json" forHTTPHeaderField:@"Accept"];

    __block NSData *corpo = nil;
    __block NSInteger codigo = 0;
    dispatch_semaphore_t feito = dispatch_semaphore_create(0);
    [[[NSURLSession sharedSession] dataTaskWithRequest:pedido
                                     completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        codigo = [r isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)r).statusCode : 0;
        if (!e) corpo = d;
        dispatch_semaphore_signal(feito);
    }] resume];
    dispatch_semaphore_wait(feito, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(20 * NSEC_PER_SEC)));
    if (estado) *estado = codigo;
    return corpo;
}

// As faixas ripadas de uma pasta, por ordem do nome. Num só formato: o
// primeiro desta ordem que lá houver — numa pasta com o FLAC e uma cópia AAC
// do mesmo disco, contar as duas dobrava o número de faixas.
static NSArray<NSURL *> *ZPFaixasDaPasta(NSURL *pasta) {
    static NSArray<NSString *> *preferencia = nil;
    static dispatch_once_t umaVez;
    dispatch_once(&umaVez, ^{
        preferencia = @[@"flac", @"wv", @"ape", @"m4a", @"aiff", @"aif", @"mp3", @"opus"];
    });
    NSArray<NSURL *> *conteudo = [[NSFileManager defaultManager] contentsOfDirectoryAtURL:pasta
                                                               includingPropertiesForKeys:nil
                                                                                  options:NSDirectoryEnumerationSkipsHiddenFiles
                                                                                    error:NULL];
    NSMutableDictionary<NSString *, NSMutableArray<NSURL *> *> *porFormato = [NSMutableDictionary dictionary];
    for (NSURL *f in conteudo) {
        NSString *ext = f.pathExtension.lowercaseString;
        if (![preferencia containsObject:ext]) continue;
        if (!porFormato[ext]) porFormato[ext] = [NSMutableArray array];
        [porFormato[ext] addObject:f];
    }
    NSMutableArray<NSURL *> *faixas = nil;
    for (NSString *ext in preferencia) {
        if ((faixas = porFormato[ext])) break;
    }
    if (!faixas) return @[];
    [faixas sortUsingComparator:^NSComparisonResult(NSURL *a, NSURL *b) {
        return [a.lastPathComponent localizedStandardCompare:b.lastPathComponent];
    }];
    return faixas;
}

// As etiquetas de uma faixa ripada, em qualquer formato, com os nomes do FLAC
// em maiúsculas: TITLE, ARTIST, ALBUM, TRACKNUMBER, DISCNUMBER, CDDB,
// MUSICBRAINZ_ALBUMID, FONOTECA_ID. Só texto; as capas ficam de fora. Lê só as
// etiquetas e corre fora do thread principal.
static NSDictionary<NSString *, NSString *> *ZPEtiquetasDaFaixa(NSURL *url) {
    NSString *ext = url.pathExtension.lowercaseString;
    if ([ext isEqualToString:@"flac"]) return ZPEtiquetasFlac(url);

    NSMutableDictionary<NSString *, NSString *> *e = [NSMutableDictionary dictionary];
    if ([ext isEqualToString:@"wv"] || [ext isEqualToString:@"ape"]) {
        // APEv2: «Track» e «Disc» em vez de TRACKNUMBER e DISCNUMBER; vários
        // valores vêm separados por \0 e fica o primeiro.
        NSDictionary<NSString *, NSData *> *itens = ZPLerEtiquetasAPEv2(url);
        NSDictionary<NSString *, NSString *> *nomes = @{ @"track": @"TRACKNUMBER", @"disc": @"DISCNUMBER" };
        for (NSString *chave in itens) {
            if ([chave hasPrefix:@"cover art"]) continue;
            NSString *texto = [ZPTextoAPEv2(itens, chave) componentsSeparatedByString:@"\0"].firstObject;
            if (texto.length) e[nomes[chave] ?: chave.uppercaseString] = texto;
        }
        return e;
    }

    // MP4, MP3, AIFF: pelo AVFoundation, como em ZPChaveDeContagemDoFicheiro.
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:nil];
    dispatch_semaphore_t pronto = dispatch_semaphore_create(0);
    [asset loadValuesAsynchronouslyForKeys:@[@"commonMetadata", @"metadata"] completionHandler:^{
        dispatch_semaphore_signal(pronto);
    }];
    dispatch_semaphore_wait(pronto, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC)));
    if ([asset statusOfValueForKey:@"commonMetadata" error:NULL] == AVKeyValueStatusLoaded) {
        NSArray<AVMetadataItem *> *comum = asset.commonMetadata;
        NSDictionary<NSString *, AVMetadataIdentifier> *comuns = @{ @"ARTIST": AVMetadataCommonIdentifierArtist,
                                                                    @"ALBUM": AVMetadataCommonIdentifierAlbumName,
                                                                    @"TITLE": AVMetadataCommonIdentifierTitle };
        for (NSString *chave in comuns) {
            NSString *v = [AVMetadataItem metadataItemsFromArray:comum filteredByIdentifier:comuns[chave]].firstObject.stringValue;
            if (v.length) e[chave] = v;
        }
    }
    if ([asset statusOfValueForKey:@"metadata" error:NULL] == AVKeyValueStatusLoaded) {
        // Os átomos «----» do iTunes e os TXXX do ID3, pelo nome.
        NSDictionary<NSString *, NSString *> *livres = @{ @"FONOTECA_ID": @"FONOTECA_ID",
                                                          @"MusicBrainz Album Id": @"MUSICBRAINZ_ALBUMID",
                                                          @"CDDB": @"CDDB", @"iTunes_CDDB_1": @"CDDB" };
        for (AVMetadataItem *item in asset.metadata) {
            NSString *id_ = item.identifier;
            if (([id_ isEqualToString:@"itsk/trkn"] || [id_ isEqualToString:@"itsk/disk"])
                && [item.value isKindOfClass:[NSData class]] && [(NSData *)item.value length] >= 4) {
                uint32_t n = 0;
                [(NSData *)item.value getBytes:&n range:NSMakeRange(0, 4)];
                e[[id_ isEqualToString:@"itsk/trkn"] ? @"TRACKNUMBER" : @"DISCNUMBER"] = [@(CFSwapInt32BigToHost(n)) description];
                continue;
            }
            if ([id_ isEqualToString:@"id3/TRCK"] && item.stringValue) { e[@"TRACKNUMBER"] = item.stringValue; continue; }
            if ([id_ isEqualToString:@"id3/TPOS"] && item.stringValue) { e[@"DISCNUMBER"] = item.stringValue; continue; }
            NSString *nome = nil;
            if ([id_ hasPrefix:@"itlk/com.apple.iTunes."]) nome = [id_ substringFromIndex:@"itlk/com.apple.iTunes.".length];
            else if ([id_ isEqualToString:@"id3/TXXX"]) nome = item.extraAttributes[AVMetadataExtraAttributeInfoKey];
            NSString *chave = nome ? livres[nome] : nil;
            NSString *v = item.stringValue;
            if (!chave || !v.length || e[chave]) continue;
            // iTunes_CDDB_1 é «discid+leadout+n+…»: o identificador é o primeiro.
            if ([nome isEqualToString:@"iTunes_CDDB_1"]) v = [v componentsSeparatedByString:@"+"].firstObject;
            e[chave] = v;
        }
    }
    return e;
}

// O número de uma pasta de disco («CD01», «CD 2»), pela mesma convenção da
// ordenação da biblioteca (extractCDNumberFromString:); 0 se não for uma.
static NSInteger ZPNumeroDaPastaDeDisco(NSString *nome) {
    static NSRegularExpression *padrao = nil;
    static dispatch_once_t umaVez;
    dispatch_once(&umaVez, ^{
        padrao = [NSRegularExpression regularExpressionWithPattern:@"^CD\\s*(\\d+)$"
                                                           options:NSRegularExpressionCaseInsensitive error:nil];
    });
    NSTextCheckingResult *r = [padrao firstMatchInString:nome options:0 range:NSMakeRange(0, nome.length)];
    return r ? [nome substringWithRange:[r rangeAtIndex:1]].integerValue : 0;
}

// As pastas de disco de um álbum de vários discos (Artista/Álbum/CD01, CD02…),
// por ordem do número.
static NSArray<NSURL *> *ZPPastasDeDiscoDoAlbum(NSURL *album) {
    NSArray<NSURL *> *conteudo = [[NSFileManager defaultManager] contentsOfDirectoryAtURL:album
                                                               includingPropertiesForKeys:@[NSURLIsDirectoryKey]
                                                                                  options:NSDirectoryEnumerationSkipsHiddenFiles
                                                                                    error:NULL];
    NSMutableArray<NSURL *> *discos = [NSMutableArray array];
    for (NSURL *item in conteudo) {
        NSNumber *ehPasta = nil;
        [item getResourceValue:&ehPasta forKey:NSURLIsDirectoryKey error:NULL];
        if (ehPasta.boolValue && ZPNumeroDaPastaDeDisco(item.lastPathComponent) > 0) [discos addObject:item];
    }
    [discos sortUsingComparator:^NSComparisonResult(NSURL *a, NSURL *b) {
        return [@(ZPNumeroDaPastaDeDisco(a.lastPathComponent)) compare:@(ZPNumeroDaPastaDeDisco(b.lastPathComponent))];
    }];
    return discos;
}

// A pasta onde estão as «numero» faixas do disco: a própria, se tiver esse
// número de FLAC; num álbum de vários discos, a pasta do disco «disco» — o
// MusicBrainz diz qual é —, ou, sem ele, a única com esse número de faixas.
static NSURL *ZPPastaComFaixas(NSURL *pasta, NSInteger numero, NSInteger disco) {
    if ((NSInteger)ZPFaixasDaPasta(pasta).count == numero) return pasta;
    NSMutableArray<NSURL *> *candidatas = [NSMutableArray array];
    for (NSURL *cd in ZPPastasDeDiscoDoAlbum(pasta)) {
        if ((NSInteger)ZPFaixasDaPasta(cd).count != numero) continue;
        if (disco > 0 && ZPNumeroDaPastaDeDisco(cd.lastPathComponent) == disco) return cd;
        [candidatas addObject:cd];
    }
    return candidatas.count == 1 ? candidatas.firstObject : nil;
}

#pragma mark - Fonoteca: SQLite

// Liga os argumentos (NSString, NSNumber inteiro ou real, NSNull) a ?1, ?2…
static BOOL ZPFonotecaPreparar(sqlite3 *db, const char *sql, NSArray *args, sqlite3_stmt **st) {
    if (sqlite3_prepare_v2(db, sql, -1, st, NULL) != SQLITE_OK) {
        NSLog(@"[Fonoteca] %s: %s", sql, sqlite3_errmsg(db));
        return NO;
    }
    for (NSUInteger i = 0; i < args.count; i++) {
        id a = args[i];
        int k = (int)i + 1;
        if ([a isKindOfClass:[NSString class]]) sqlite3_bind_text(*st, k, [a UTF8String], -1, SQLITE_TRANSIENT);
        else if ([a isKindOfClass:[NSNumber class]]) {
            const char *tipo = [a objCType];
            if (strcmp(tipo, @encode(double)) == 0 || strcmp(tipo, @encode(float)) == 0) sqlite3_bind_double(*st, k, [a doubleValue]);
            else sqlite3_bind_int64(*st, k, [a longLongValue]);
        }
        else sqlite3_bind_null(*st, k);
    }
    return YES;
}

// Executa até ao fim; NO se falhar.
static BOOL ZPFonotecaExecutar(sqlite3 *db, const char *sql, NSArray *args) {
    sqlite3_stmt *st = NULL;
    BOOL ok = ZPFonotecaPreparar(db, sql, args, &st);
    if (ok) {
        int r;
        while ((r = sqlite3_step(st)) == SQLITE_ROW) {}
        ok = r == SQLITE_DONE;
        if (!ok) NSLog(@"[Fonoteca] %s: %s", sql, sqlite3_errmsg(db));
    }
    sqlite3_finalize(st);
    return ok;
}

// A primeira coluna da primeira linha: NSString para texto, NSNumber para
// inteiros; nil se não houver linha.
static id ZPFonotecaValor(sqlite3 *db, const char *sql, NSArray *args) {
    sqlite3_stmt *st = NULL;
    id valor = nil;
    if (ZPFonotecaPreparar(db, sql, args, &st) && sqlite3_step(st) == SQLITE_ROW) {
        if (sqlite3_column_type(st, 0) == SQLITE_INTEGER) valor = @(sqlite3_column_int64(st, 0));
        else if (sqlite3_column_type(st, 0) == SQLITE_TEXT) valor = @((const char *)sqlite3_column_text(st, 0));
    }
    sqlite3_finalize(st);
    return valor;
}

#pragma mark - Contagem de reproduções: a chave da música

// A contagem é da música, não do ficheiro: o FLAC da fonoteca, o m4a convertido
// dele e a faixa do CD que lhe deu origem somam no mesmo sítio. A chave junta
// artista, álbum, disco e número da faixa, e título. O álbum mantém à parte
// versões com o mesmo nome (a ao vivo, o «Intro» de outro disco); o número, as
// faixas com o mesmo título no mesmo disco (as oito «[Untitled]» do «Plux
// Quba»); o disco, a mesma faixa em discos diferentes de uma caixa (o «Start»
// dos dois CD do «Live in Boston 1970»). Sem
// etiquetas que cheguem fica o caminho, como dantes — um caminho começa por «/»
// e não se confunde com «musica:» nem «cd:».
//
// Acima de todas está a chave «fonoteca:<uuid>»: o UUID que a base da fonoteca
// dá a cada música, gravado na etiqueta FONOTECA_ID dos ficheiros e ligado, na
// base, à faixa do CD de onde veio. Não depende de nomes nem de caminhos: corrigir
// um título ou mudar uma pasta já não perde contagens. Essas contam na base, uma
// linha por audição (ver «Fonoteca: contagens pelo UUID da música»).

// Maiúsculas, acentos, larguras, tipografia e espaços não distinguem músicas: o
// replaceSingleQuoteAndSmartQuotes troca ' por ’, e um ficheiro pode vir com uma
// e outro com a outra.
static NSString *ZPNormalizarParaChave(NSString *texto) {
    if (texto.length == 0) return @"";
    static NSDictionary<NSString *, NSString *> *trocas;
    static dispatch_once_t umaVez;
    dispatch_once(&umaVez, ^{
        trocas = @{ @"’": @"'", @"‘": @"'", @"“": @"\"", @"”": @"\"", @"«": @"\"", @"»": @"\"",
                    @"…": @"...", @"–": @"-", @"—": @"-" };
    });
    NSString *t = [texto.precomposedStringWithCanonicalMapping
                   stringByFoldingWithOptions:NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch | NSWidthInsensitiveSearch
                                       locale:[NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"]];
    for (NSString *de in trocas) t = [t stringByReplacingOccurrencesOfString:de withString:trocas[de]];
    NSMutableArray<NSString *> *palavras = [NSMutableArray array];
    for (NSString *p in [t componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]) {
        if (p.length) [palavras addObject:p];
    }
    return [palavras componentsJoinedByString:@" "];
}

// O número de «03», «3/15» ou « 3 »; 0 se não houver.
static NSInteger ZPNumeroDaEtiquetaDeFaixa(NSString *texto) {
    return [[texto stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet]
            componentsSeparatedByString:@"/"].firstObject.integerValue;
}

// nil quando falta o título, ou artista e álbum ao mesmo tempo: uma chave só com
// «Faixa 1» juntaria músicas que nada têm a ver. A posição é «9» no primeiro
// disco — ou sem DISCNUMBER, que é o mesmo e muitas cópias não o têm — e «2.9»
// nos outros; sem número de faixa, fica vazia.
static NSString *ZPChaveDaMusica(NSString *artista, NSString *album, NSInteger disco, NSInteger faixa, NSString *titulo) {
    NSString *a = ZPNormalizarParaChave(artista), *b = ZPNormalizarParaChave(album), *t = ZPNormalizarParaChave(titulo);
    if (t.length == 0 || (a.length == 0 && b.length == 0)) return nil;
    NSString *n = faixa <= 0 ? @""
        : disco > 1 ? [NSString stringWithFormat:@"%ld.%ld", (long)disco, (long)faixa]
        : [NSString stringWithFormat:@"%ld", (long)faixa];
    return [NSString stringWithFormat:@"musica:%@|%@|%@|%@", a, b, n, t];
}

static NSString * const kZPPrefixoFonoteca = @"fonoteca:";

// «fonoteca:<uuid>», com o UUID em minúsculas; nil se não for um UUID.
static NSString *ZPChaveDaFonoteca(NSString *uuid) {
    NSString *u = [uuid stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].lowercaseString;
    return (u.length && [[NSUUID alloc] initWithUUIDString:u]) ? [kZPPrefixoFonoteca stringByAppendingString:u] : nil;
}

// O UUID de uma chave «fonoteca:»; nil para as outras.
static NSString *ZPUUIDDaChave(NSString *chave) {
    return [chave hasPrefix:kZPPrefixoFonoteca] ? [chave substringFromIndex:kZPPrefixoFonoteca.length] : nil;
}

static NSString *ZPTextoUTF8(const char *texto) {
    return texto ? [NSString stringWithUTF8String:texto] : nil;
}

// A chave a partir das etiquetas do ficheiro, conforme o formato. Lê só as
// etiquetas, nunca o áudio; corre fora do thread principal (disco externo).
// Com FONOTECA_ID a chave é a da fonoteca, e em `antiga` fica a que as outras
// etiquetas dariam — a que serve se a base não estiver à mão.
static NSString *ZPChaveDeContagemDoFicheiro(NSURL *url, NSString **antiga) {
    NSString *ext = url.pathExtension.lowercaseString;
    NSString *artista = nil, *album = nil, *titulo = nil, *fonotecaId = nil;
    NSInteger disco = 0, faixa = 0;
    if ([ext isEqualToString:@"flac"]) {
        NSDictionary<NSString *, NSString *> *e = ZPEtiquetasFlac(url);
        artista = e[@"ARTIST"]; album = e[@"ALBUM"]; titulo = e[@"TITLE"];
        disco = ZPNumeroDaEtiquetaDeFaixa(e[@"DISCNUMBER"]);
        faixa = ZPNumeroDaEtiquetaDeFaixa(e[@"TRACKNUMBER"]);
        fonotecaId = e[@"FONOTECA_ID"];
    } else if ([ext isEqualToString:@"ape"] || [ext isEqualToString:@"wv"]) {
        // O WavPack guarda as etiquetas no mesmo APEv2 do fim do ficheiro.
        NSDictionary<NSString *, NSData *> *e = ZPLerEtiquetasAPEv2(url);
        artista = ZPTextoAPEv2(e, @"artist"); album = ZPTextoAPEv2(e, @"album"); titulo = ZPTextoAPEv2(e, @"title");
        disco = ZPNumeroDaEtiquetaDeFaixa(ZPTextoAPEv2(e, @"disc"));
        faixa = ZPNumeroDaEtiquetaDeFaixa(ZPTextoAPEv2(e, @"track"));
        fonotecaId = ZPTextoAPEv2(e, @"fonoteca_id");
    } else if ([ext isEqualToString:@"opus"]) {
        int erro = 0;
        OggOpusFile *of = op_open_file(url.path.fileSystemRepresentation, &erro);
        if (of) {
            const OpusTags *tags = op_tags(of, -1);
            if (tags) {
                artista = ZPTextoUTF8(opus_tags_query(tags, "ARTIST", 0));
                album = ZPTextoUTF8(opus_tags_query(tags, "ALBUM", 0));
                titulo = ZPTextoUTF8(opus_tags_query(tags, "TITLE", 0));
                disco = ZPNumeroDaEtiquetaDeFaixa(ZPTextoUTF8(opus_tags_query(tags, "DISCNUMBER", 0)));
                faixa = ZPNumeroDaEtiquetaDeFaixa(ZPTextoUTF8(opus_tags_query(tags, "TRACKNUMBER", 0)));
                fonotecaId = ZPTextoUTF8(opus_tags_query(tags, "FONOTECA_ID", 0));
            }
            op_free(of);
        }
    } else {
        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:nil];
        dispatch_semaphore_t pronto = dispatch_semaphore_create(0);
        [asset loadValuesAsynchronouslyForKeys:@[@"commonMetadata", @"metadata"] completionHandler:^{
            dispatch_semaphore_signal(pronto);
        }];
        dispatch_semaphore_wait(pronto, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC)));
        if ([asset statusOfValueForKey:@"commonMetadata" error:NULL] == AVKeyValueStatusLoaded) {
            NSArray<AVMetadataItem *> *comum = asset.commonMetadata;
            artista = [AVMetadataItem metadataItemsFromArray:comum filteredByIdentifier:AVMetadataCommonIdentifierArtist].firstObject.stringValue;
            album = [AVMetadataItem metadataItemsFromArray:comum filteredByIdentifier:AVMetadataCommonIdentifierAlbumName].firstObject.stringValue;
            titulo = [AVMetadataItem metadataItemsFromArray:comum filteredByIdentifier:AVMetadataCommonIdentifierTitle].firstObject.stringValue;
        }
        // Faixa e disco, como no extractAndDisplayMetadataFromURL: «trkn» e «disk»
        // do MP4 (dois bytes reservados e o número, em big-endian) ou «TRCK» e
        // «TPOS» do ID3.
        if ([asset statusOfValueForKey:@"metadata" error:NULL] == AVKeyValueStatusLoaded) {
            for (AVMetadataItem *item in asset.metadata) {
                NSString *id_ = item.identifier;
                if (([id_ isEqualToString:@"itsk/trkn"] || [id_ isEqualToString:@"itsk/disk"])
                    && [item.value isKindOfClass:[NSData class]] && [(NSData *)item.value length] >= 4) {
                    uint32_t n = 0;
                    [(NSData *)item.value getBytes:&n range:NSMakeRange(0, 4)];
                    if ([id_ isEqualToString:@"itsk/trkn"]) faixa = CFSwapInt32BigToHost(n);
                    else disco = CFSwapInt32BigToHost(n);
                } else if ([id_ isEqualToString:@"id3/TRCK"]) {
                    faixa = ZPNumeroDaEtiquetaDeFaixa(item.stringValue);
                } else if ([id_ isEqualToString:@"id3/TPOS"]) {
                    disco = ZPNumeroDaEtiquetaDeFaixa(item.stringValue);
                } else if ([id_ isEqualToString:@"itlk/com.apple.iTunes.FONOTECA_ID"]
                           || ([id_ isEqualToString:@"id3/TXXX"]
                               && [item.extraAttributes[AVMetadataExtraAttributeInfoKey] isEqual:@"FONOTECA_ID"])) {
                    // MP4: o átomo «----» do iTunes; ID3 (mp3, aiff): o TXXX com essa descrição.
                    fonotecaId = item.stringValue;
                }
            }
        }
    }
    NSString *pelasEtiquetas = ZPChaveDaMusica(artista, album, disco, faixa, titulo);
    NSString *daFonoteca = ZPChaveDaFonoteca(fonotecaId);
    if (antiga) *antiga = daFonoteca ? pelasEtiquetas : nil;
    return daFonoteca ?: pelasEtiquetas;
}

// Um CD que não se identificou: o disco (freedb) e o número da faixa. O caminho
// não serve — «/Volumes/Audio CD/6 Audio Track.aiff» é a faixa 6 de qualquer
// disco sem nome.
static NSString *ZPChaveDeContagemDoCD(NSString *cddb, NSInteger numero) {
    return (cddb.length && numero > 0) ? [NSString stringWithFormat:@"cd:%@:%ld", cddb, (long)numero] : nil;
}


@implementation ZPPrincipal

// Structure to hold the audio playback state
typedef struct {
    AudioQueueRef audioQueue;
    AudioQueueBufferRef buffers[NUM_BUFFERS];
    WavpackContext *wpc;  // WAVPack file context
    OggOpusFile *opusFile;  // Opus file context (added for Opus playback)
    void *ape;              // Monkey's Audio (libMAC); ver «Monkey's Audio (APE)»
    int apeBits;            // bits por amostra do .ape
    int apeAlinhamento;     // bytes por bloco (todos os canais)
    int32_t *sampleBuffer;
    UInt32 bufferSize;
    BOOL isPlaying;
    int numChannels;  // Store the number of channels
    __unsafe_unretained ZPPrincipal *client_data;
    double totalDuration;  // Track the duration of the current track
    double sampleRate;  // Add sampleRate to track the sample rate of the Opus file
    BOOL didApplyFadeIn;
    // Salto de silêncios: pedido feito pela thread principal (frame de destino na
    // fonte, 0 = sem pedido) e aplicado pelo callback do descodificador.
    volatile int64_t pendingSeekFrame;
    // Total de frames saltadas, para compensar o relógio da AudioQueue
    volatile double skippedFrames;
} CoreAudioPlaybackState;

CoreAudioPlaybackState playbackState;

// As contagens por música (ver «Contagem de reproduções: a chave da música»).
- (NSString *)ficheiroDasContagens {
    NSString *appSupportDirectory = [NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES) firstObject];
    NSString *tocaTintasDirectory = [appSupportDirectory stringByAppendingPathComponent:@"tocaTintas"];
    [[NSFileManager defaultManager] createDirectoryAtPath:tocaTintasDirectory withIntermediateDirectories:YES attributes:nil error:NULL];
    return [tocaTintasDirectory stringByAppendingPathComponent:@"contagens.json"];
}

// Path for storing cached audio file information
- (NSString *)audioCacheFilePath {
    NSString *appSupportDirectory = [NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES) firstObject];
    NSString *tocaTintasDirectory = [appSupportDirectory stringByAppendingPathComponent:@"tocaTintas"];

    if (![[NSFileManager defaultManager] fileExistsAtPath:tocaTintasDirectory]) {
        NSError *error = nil;
        [[NSFileManager defaultManager] createDirectoryAtPath:tocaTintasDirectory withIntermediateDirectories:YES attributes:nil error:&error];
        if (error) {
            #ifdef DEBUG
            NSLog(@"Error creating Application Support directory: %@", error.localizedDescription);
            #endif
        }
    }

    return [tocaTintasDirectory stringByAppendingPathComponent:@"audioFilesCache.json"];
}

// Load cached audio files from disk if available
- (void)loadAudioFilesCache {
    NSString *filePath = [self audioCacheFilePath];
    NSData *data = [NSData dataWithContentsOfFile:filePath];
    if (!data) {
        return;
    }

    NSError *error = nil;
    NSDictionary *cache = [NSJSONSerialization JSONObjectWithData:data options:0 error:&error];
    if (error || ![cache isKindOfClass:[NSDictionary class]]) {
        #ifdef DEBUG
        NSLog(@"Failed to read audio cache: %@", error.localizedDescription);
        #endif
        return;
    }

    NSNumber *timestamp = cache[@"modificationDate"];
    NSArray *paths = cache[@"audioFiles"];
    if (timestamp && paths) {
        NSMutableArray<NSURL *> *urls = [NSMutableArray arrayWithCapacity:paths.count];
        for (NSString *path in paths) {
            [urls addObject:[NSURL fileURLWithPath:path]];
        }

        self.directoryModificationDate = [NSDate dateWithTimeIntervalSince1970:timestamp.doubleValue];
        self.cachedAudioFiles = urls;
        self.audioFiles = urls;
    }
}

// Save the current audio file list to disk for faster subsequent launches
- (void)saveAudioFilesCache {
    if (!self.cachedAudioFiles || !self.directoryModificationDate) {
        return;
    }

    NSString *filePath = [self audioCacheFilePath];
    NSMutableArray *paths = [NSMutableArray arrayWithCapacity:self.cachedAudioFiles.count];
    for (NSURL *url in self.cachedAudioFiles) {
        [paths addObject:url.path];
    }

    NSDictionary *cache = @{@"modificationDate": @([self.directoryModificationDate timeIntervalSince1970]),
                            @"audioFiles": paths};

    NSError *error = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:cache options:NSJSONWritingPrettyPrinted error:&error];
    if (!error) {
        [data writeToFile:filePath atomically:YES];
    } else {
        #ifdef DEBUG
        NSLog(@"Failed to save audio cache: %@", error.localizedDescription);
        #endif
    }
}

- (NSString *)replaceSingleQuoteAndSmartQuotes:(NSString *)input {
    // Replacing single quotes with typographic single quote ’
    NSString *output = [input stringByReplacingOccurrencesOfString:@"'" withString:@"’"];
    
    // Replacing ... with typographic ellipsis …, and also «. . .» (the Apple
    // catalogue spells «...XYZ», by Moose, «. . . XYZ»): at the start, the
    // space after it goes too, as on the cover
    output = [output stringByReplacingOccurrencesOfString:@"^\\. \\. \\. ?" withString:@"…"
                                                  options:NSRegularExpressionSearch range:NSMakeRange(0, output.length)];
    output = [output stringByReplacingOccurrencesOfString:@". . ." withString:@"…"];
    output = [output stringByReplacingOccurrencesOfString:@"..." withString:@"…"];
 
    // Replace each pair of quotes with “ and ”
    NSUInteger quoteCount = 0;
    NSMutableString *mutableOutput = [output mutableCopy];
    NSRange searchRange = NSMakeRange(0, [mutableOutput length]);
    NSRange foundRange;

    while ((foundRange = [mutableOutput rangeOfString:@"\"" options:0 range:searchRange]).location != NSNotFound) {
        quoteCount++;
        
        // Only replace if there's an even number of quotes
        if (quoteCount % 2 == 0) {
            [mutableOutput replaceCharactersInRange:foundRange withString:@"”"];
        } else {
            [mutableOutput replaceCharactersInRange:foundRange withString:@"“"];
        }

        // Update the search range to continue searching after the current replacement
        searchRange = NSMakeRange(NSMaxRange(foundRange), [mutableOutput length] - NSMaxRange(foundRange));
    }
    
    // Replace -- and --- (LaTeX style) with m-dash (—), with or without spaces;
    // four or more hyphens are left alone (separator lines)
    NSRegularExpression *tripleHyphenRegex = [NSRegularExpression regularExpressionWithPattern:@"(?<!-)-{2,3}(?!-)" options:0 error:nil];
    mutableOutput = [[tripleHyphenRegex stringByReplacingMatchesInString:mutableOutput
                                        options:0
                                        range:NSMakeRange(0, mutableOutput.length)
                                        withTemplate:@"—"] mutableCopy];

    // Replace hyphens flanked by spaces with m-dash (—)
    NSRegularExpression *spaceHyphenSpaceRegex = [NSRegularExpression regularExpressionWithPattern:@"\\s-\\s" options:0 error:nil];
    mutableOutput = [[spaceHyphenSpaceRegex stringByReplacingMatchesInString:mutableOutput
                                            options:0
                                            range:NSMakeRange(0, mutableOutput.length)
                                            withTemplate:@" — "] mutableCopy];
    
    // Replace hyphens flanked by digits with n-dash (–)
    NSRegularExpression *digitHyphenDigitRegex = [NSRegularExpression regularExpressionWithPattern:@"(\\d)-(\\d)" options:0 error:nil];
    mutableOutput = [[digitHyphenDigitRegex stringByReplacingMatchesInString:mutableOutput
                                            options:0
                                            range:NSMakeRange(0, mutableOutput.length)
                                            withTemplate:@"$1–$2"] mutableCopy];
    
    // Replace left-double quotes right-adjacent to a digit with inch symbol (“)
    NSRegularExpression *digitQuoteRegex = [NSRegularExpression regularExpressionWithPattern:@"(\\d)\\u201C" options:0 error:nil];
    mutableOutput = [[digitQuoteRegex stringByReplacingMatchesInString:mutableOutput
                                      options:0
                                      range:NSMakeRange(0, mutableOutput.length)
                                      withTemplate:@"$1\""] mutableCopy];

    // Ordinais em expoente, só logo a seguir a um algarismo e no fim da
    // palavra: «21st», «4th», mas não «3rdEyeGirl» (antes trocava-se «1st»,
    // «2nd» e «3rd» em qualquer sítio). Também os franceses: «1er», «1re»,
    // «2e», «2nde», «3es», e, depois de um numeral romano, os de «XXe siècle»,
    // «IIIe République», etc. — só antes destas palavras e só com I, V e X,
    // para não apanhar «Ce siècle». O «3ème» fica: não há è em expoente, e não é a forma correcta.
    // Escrevem-se com as letras modificadoras do Unicode, porque este texto vai
    // também para onde só há texto simples; nas etiquetas, na «A seguir» e na
    // página «a tocar» desenham-se com os superiores da fonte (ver
    // ZPEtiquetaDeslizante.h).
    static NSRegularExpression *ordinais, *romanos;
    static NSDictionary<NSString *, NSString *> *modificadoras;
    static dispatch_once_t umaVez;
    dispatch_once(&umaVez, ^{
        ordinais = [NSRegularExpression regularExpressionWithPattern:
                    @"(?<=\\d)(st|nd|rd|th|ers|res|er|re|ndes|nde|es|e)\\b" options:0 error:nil];
        // Só I, V e X: os séculos vão até ao XXI, e com C e L apanhava-se «Ce siècle».
        romanos = [NSRegularExpression regularExpressionWithPattern:
                   @"(?<=\\b[IVX]{1,5})(er|re|e)(?=\\s+(siècles?|millénaire|République|Empire|arrondissement)\\b)"
                                                            options:0 error:nil];
        modificadoras = @{ @"s": @"ˢ", @"t": @"ᵗ", @"n": @"ⁿ", @"d": @"ᵈ", @"r": @"ʳ", @"h": @"ʰ", @"e": @"ᵉ" };
    });
    for (NSRegularExpression *expressao in @[ordinais, romanos]) {
        for (NSTextCheckingResult *r in [[expressao matchesInString:mutableOutput options:0
                                                              range:NSMakeRange(0, mutableOutput.length)] reverseObjectEnumerator]) {
            NSString *letras = [mutableOutput substringWithRange:r.range];
            NSMutableString *emExpoente = [NSMutableString string];
            for (NSUInteger i = 0; i < letras.length; ++i) {
                [emExpoente appendString:modificadoras[[letras substringWithRange:NSMakeRange(i, 1)]] ?: @""];
            }
            [mutableOutput replaceCharactersInRange:r.range withString:emExpoente];
        }
    }

    return [mutableOutput copy];
}

- (NSString *)decodeMetadataItem:(AVMetadataItem *)metadataItem {
    NSString *decodedString = nil;

    // First, attempt to decode as UTF-8
    decodedString = [NSString stringWithUTF8String:[metadataItem.stringValue UTF8String]];
    
    // If that fails, try ISO-8859-1 (Latin-1)
    if (!decodedString) {
        decodedString = [[NSString alloc] initWithData:[metadataItem.stringValue                               dataUsingEncoding:NSISOLatin1StringEncoding]
            encoding:NSISOLatin1StringEncoding];
    }

    // If necessary, add more fallbacks to other encodings (e.g., UTF-16)
    if (!decodedString) {
        decodedString = [[NSString alloc] initWithData:[metadataItem.stringValue dataUsingEncoding:NSUTF16StringEncoding]
            encoding:NSUTF16StringEncoding];
    }

    // If all attempts fail, return the original string value or a placeholder
    if (!decodedString) {
        decodedString = metadataItem.stringValue ?: @"Unknown";
    }

    return decodedString;
}

- (instancetype)init {
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        // Custom initialization if needed
        [self loadTrackPlayCounts];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];

    // Ignore SIGPIPE signals to prevent termination
    signal(SIGPIPE, SIG_IGN);
    
    // Set the About menu action and target
    NSMenu *appMenu = [[[NSApplication sharedApplication] mainMenu] itemAtIndex:0].submenu;
    NSMenuItem *aboutMenuItem = [appMenu itemAtIndex:0];
    [aboutMenuItem setAction:@selector(showCustomAboutPanel:)];
    [aboutMenuItem setTarget:self];
    [aboutMenuItem setEnabled:YES];
    
    // **[Addition] Initialize the selected device name from User Defaults if available**
    self.selectedDeviceName = [[NSUserDefaults standardUserDefaults] stringForKey:@"SelectedAirPlayDevice"];
    // If no selection was previously saved, you can default to nil
    if (!self.selectedDeviceName) {
        self.selectedDeviceName = nil;
    }

    // Initialize the AirPlay popover
    self.airPlayPopover = [[NSPopover alloc] init];
    self.airPlayPopover.behavior = NSPopoverBehaviorTransient; // Automatically closes when user clicks outside

    // Create the AirPlay button styled like an icon button
    self.airPlayButton = [[NSButton alloc] initWithFrame:NSMakeRect(710, 60, 20, 20)];
    self.airPlayButton.bezelStyle = NSBezelStyleRegularSquare;
    self.airPlayButton.bordered = NO; // No border for a clean look

    // Load the SF Symbol "airplayaudio" icon
    NSImage *airPlayIcon = [NSImage imageWithSystemSymbolName:@"airplay.audio"
                                    accessibilityDescription:@"AirPlay"];

    // **Set the image as a template to allow tinting**
    [airPlayIcon setTemplate:YES];

    self.airPlayButton.image = airPlayIcon;
    self.airPlayButton.imagePosition = NSImageOnly;

    // **Set the contentTintColor based on whether an AirPlay device is selected**
    [self updateAirPlayButtonTint];

    // Set the target and action for the button to show the popover menu
    [self.airPlayButton setTarget:self];
    [self.airPlayButton setAction:@selector(showAirPlayPopover:)];

    // Um gesto escondido que ninguém adivinha é um gesto que não existe.
    self.airPlayButton.toolTip = NSLocalizedString(@"airplay_button_tooltip",
                                                   @"Dica do botão de AirPlay: explica o ⌘+clique");

    // Other initial setup code…
    [self requestNotificationPermission];
    [self loadTrackPlayCounts];
    [self loadAudioFilesCache];
    [self startWatchingSongsDirectory];
    [self loadAudioFiles];
    [self readFifoDirectly];
    [self setupUI];
    [self createComboBox];
    
    // Add the AirPlay button to the view
    [self.view addSubview:self.airPlayButton];
    
    // Set self as the application's delegate
    [NSApp setDelegate:self];
    
    // Set up the 'Open Recent' menu
    [self setupOpenRecentMenu];
    
    // Handling cava
    //[self startCava];
    [self manageCava];
    
    // Initialize and start the AirPlay manager
    self.airPlayManager = [[ZPAirPlay alloc] init];
    [self.airPlayManager startDiscovery];

    // A descoberta anda sempre a correr e avisa quando a lista muda; é isto que
    // mantém o popover certo enquanto está aberto, e que dispensa o antigo
    // «apagar o ficheiro e recomeçar» a cada clique no ícone.
    __weak typeof(self) fraco = self;
    [[NSNotificationCenter defaultCenter] addObserverForName:kZPAirPlayDispositivosMudaram
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(NSNotification *nota) {
        [fraco atualizarPopoverDeAirPlay];
    }];

    // Um aparelho que exige emparelhamento recusou a transmissão, e o streamer
    // desistiu em vez de insistir. Sem este aviso ficava-se sem som e sem saber
    // porquê.
    [[NSNotificationCenter defaultCenter] addObserverForName:kZPAirPlayExigeEmparelhamento
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(NSNotification *nota) {
        [fraco avisarQueExigeEmparelhamento:nota.userInfo[@"nome"]];
    }];

    // E, emparelhado o aparelho que tinha recusado, retomar sozinho.
    [[NSNotificationCenter defaultCenter] addObserverForName:kZPAirPlayEmparelhamentoConcluido
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(NSNotification *nota) {
        [fraco retomarDepoisDeEmparelhar:nota.userInfo[@"identificador"]];
    }];

    // CD de áudio: item do menu, montagem e desmontagem, e um disco já no leitor.
    [self prepararCDDeAudio];
    // O menu Reprodução, com as teclas do tocador e a estação.
    [self prepararMenuDaReproducao];
    [self comecarARefinarAssinaturas];
    
    // Initialize ZPAudioCapture instance
    self.audioCapture = [[ZPAudioCapture alloc] init];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(avisoDaGravacao:)
                                                 name:kZPAudioCaptureWarningNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(estadoDaGrelhaMudou:)
                                                 name:kZPAudioCaptureGridStateNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(gravacaoProcessada:)
                                                 name:kZPAudioCaptureProcessedNotification
                                               object:nil];
    // Uma gravação que mudou a frequência do BlackHole e não chegou ao fim (a
    // app foi abaixo, ou o Xcode parou-a): repõe-se agora.
    [self reporFrequenciaDoLoopbackRelancandoAPonte:YES];
    [self reporVolumeDoBlackHoleDeixadoPorUmaGravacao];

    // Com o tocaTintas parado, a janela mostra o que o Música estiver a tocar.
    [self comecarAMostrarOMusica];

    self.isStreaming = NO; // Initialize as not streaming
}

#pragma mark - ZPAirPlay methods (popover)

//Clean-up when tocaTintas restarts
- (void)initializeAirPlaySettings {
    // Clear selected AirPlay device state
    [[NSUserDefaults standardUserDefaults] removeObjectForKey:@"SelectedAirPlayDevice"];
    [[NSUserDefaults standardUserDefaults] synchronize];
    self.selectedDeviceName = nil;

    // Unmute built-in speakers
    if (![self setMute:NO]) {
        #ifdef DEBUG
        NSLog(@"[Initialization] Failed to unmute built-in speakers.");
        #endif
    } else {
        #ifdef DEBUG
        NSLog(@"[Initialization] Default output unmuted.");
        #endif
    }

    // Clear current AirPlay streamer if it exists
    if (self.airPlayStreamer) {
        #ifdef DEBUG
        NSLog(@"[Initialization] Stopping any active AirPlay streamer.");
        #endif
        [self.airPlayStreamer stopStreaming];
        self.airPlayStreamer = nil;
    }
}

- (void)setSelectedDeviceName:(NSString *)selectedDeviceName {
    _selectedDeviceName = selectedDeviceName;
    [self updateAirPlayButtonTint];
}

- (void)updateAirPlayButtonTint {
    if (self.selectedDeviceName) {
        self.airPlayButton.contentTintColor = [NSColor systemRedColor];
    } else {
        self.airPlayButton.contentTintColor = [NSColor labelColor]; // Default color
    }
}

// Method to show the AirPlay popover when the AirPlay button is clicked
- (void)showAirPlayPopover:(NSButton *)sender {
    // ⌘ + clique reabre a sessão RAOP em vez de abrir a lista.
    NSEventModifierFlags modificadores =
        NSApp.currentEvent.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask;
    if (modificadores & NSEventModifierFlagCommand) {
        [self reabrirSessaoDeAirPlay];
        return;
    }

    self.airPlayPopover.contentViewController = [self createAirPlayPopoverContentController];

    // Force layout update
    [self.airPlayPopover.contentViewController.view layoutSubtreeIfNeeded];

    [self.airPlayPopover showRelativeToRect:sender.bounds ofView:sender preferredEdge:NSRectEdgeMaxY];
}

// A lista é reconstruída em cima quando a descoberta muda: um aparelho que se
// anuncie com o popover aberto aparece na hora. Antes o conteúdo era desenhado
// à abertura e nunca mais mexia — e, pior, um segundo depois a descoberta
// apagava o ficheiro que o tinha alimentado, portanto o que estava à vista já
// não correspondia a nada. Era isso que obrigava a abrir o popover duas e três
// vezes até a selecção pegar.
- (void)atualizarPopoverDeAirPlay {
    if (!self.airPlayPopover.isShown) return;

    NSStackView *pilha = (NSStackView *)self.airPlayPopover.contentViewController.view;
    if (![pilha isKindOfClass:[NSStackView class]]) return;

    for (NSView *filho in [pilha.arrangedSubviews copy]) {
        [pilha removeArrangedSubview:filho];
        [filho removeFromSuperview];
    }

    // As caixas antigas foram-se com as vistas; a referência tem de ser
    // reposta pelo -populate…, senão fica a apontar para um botão órfão.
    self.currentlySelectedCheckbox = nil;

    [self populateAirPlayDevicesInStackView:pilha];
    [pilha layoutSubtreeIfNeeded];
}

// Largura mínima e máxima do popover. O máximo é o que impede um «Apple TV da
// sala de estar do Bruno» de esticar a lista por meio ecrã: a partir daqui o
// nome corta-se com reticências e o nome inteiro fica na dica.
static const CGFloat kZPLarguraMinimaDoPopoverDeAirPlay = 200;
static const CGFloat kZPLarguraMaximaDoPopoverDeAirPlay = 340;

- (NSViewController *)createAirPlayPopoverContentController {
    NSViewController *popoverContentController = [[NSViewController alloc] init];
    NSStackView *stackView = [[NSStackView alloc] init];
    stackView.orientation = NSUserInterfaceLayoutOrientationVertical;
    stackView.spacing = 6;
    stackView.edgeInsets = NSEdgeInsetsMake(12, 14, 12, 14);

    // «Width», e não «Leading»: assim todas as linhas ficam com a largura da
    // mais larga e as caixas alinham numa coluna à direita. Com o alinhamento
    // à esquerda cada linha media-se por si, e as caixas ficavam em escada —
    // quando chegavam a caber, que era o outro problema.
    stackView.alignment = NSLayoutAttributeWidth;

    [self populateAirPlayDevicesInStackView:stackView];

    popoverContentController.view = stackView;

    [stackView.widthAnchor constraintGreaterThanOrEqualToConstant:kZPLarguraMinimaDoPopoverDeAirPlay].active = YES;
    [stackView.widthAnchor constraintLessThanOrEqualToConstant:kZPLarguraMaximaDoPopoverDeAirPlay].active = YES;
    [stackView.heightAnchor constraintGreaterThanOrEqualToConstant:25].active = YES;
    return popoverContentController;
}

- (void)populateAirPlayDevicesInStackView:(NSStackView *)stackView {
    // A lista vem da memória do ZPAirPlay, não de um ficheiro. Tudo o que aqui
    // chega já tem endereço e porta, portanto é seleccionável de imediato — e
    // não há janela nenhuma em que o que está à vista deixe de existir em disco.
    NSArray<ZPAparelhoAirPlay *> *dispositivos = self.airPlayManager.dispositivos;

    if (dispositivos.count == 0) {
        [stackView addArrangedSubview:[self etiquetaDeProcuraDeAirPlay]];
        return;
    }

    for (ZPAparelhoAirPlay *aparelho in dispositivos) {
        [stackView addArrangedSubview:[self linhaDeAparelhoAirPlay:aparelho.nome]];
    }
}

// Uma linha da lista: o nome à esquerda, a caixa à direita, e uma folga fixa
// entre os dois. A distribuição era «FillProportionally», que reparte a largura
// pelo tamanho natural de cada vista — com um nome comprido a caixa ficava com
// uma fatia de poucos pontos e desaparecia da vista. Com «Fill» mais as
// prioridades abaixo, quem cede é sempre o texto, e a caixa mantém o tamanho.
- (NSStackView *)linhaDeAparelhoAirPlay:(NSString *)deviceName {
    NSStackView *deviceStack = [[NSStackView alloc] init];
    deviceStack.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    deviceStack.distribution = NSStackViewDistributionFill;
    deviceStack.alignment = NSLayoutAttributeCenterY;
    deviceStack.spacing = 12;
    deviceStack.edgeInsets = NSEdgeInsetsMake(0, 0, 0, 0);

    // A linha cede à largura da pilha de fora antes de o texto ceder à largura
    // da linha: é esta ordem que põe as caixas todas na mesma coluna.
    [deviceStack setHuggingPriority:NSLayoutPriorityDefaultLow - 2
                     forOrientation:NSLayoutConstraintOrientationHorizontal];

    NSTextField *deviceLabel = [[NSTextField alloc] init];
    deviceLabel.stringValue = deviceName;
    deviceLabel.editable = NO;
    deviceLabel.selectable = NO;
    deviceLabel.bezeled = NO;
    deviceLabel.drawsBackground = NO;
    deviceLabel.alignment = NSTextAlignmentLeft;
    deviceLabel.translatesAutoresizingMaskIntoConstraints = NO;
    deviceLabel.font = [NSFont systemFontOfSize:13];
    deviceLabel.textColor = [NSColor labelColor];

    // Uma só linha, cortada com reticências no fim; o nome por inteiro fica na
    // dica, para o caso de dois aparelhos partilharem o princípio do nome.
    deviceLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    deviceLabel.usesSingleLineMode = YES;
    deviceLabel.maximumNumberOfLines = 1;
    deviceLabel.toolTip = deviceName;

    // O texto estica para a linha toda e é o primeiro a encolher; a caixa não
    // faz nem uma coisa nem outra.
    [deviceLabel setContentHuggingPriority:NSLayoutPriorityDefaultLow - 1
                            forOrientation:NSLayoutConstraintOrientationHorizontal];
    [deviceLabel setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow - 1
                                          forOrientation:NSLayoutConstraintOrientationHorizontal];
    [deviceLabel.widthAnchor constraintGreaterThanOrEqualToConstant:80].active = YES;

    [deviceStack addArrangedSubview:deviceLabel];

    NSButton *deviceCheckbox = [NSButton checkboxWithTitle:@"" target:self action:@selector(selectAirPlayDevice:)];
    deviceCheckbox.identifier = deviceName;
    deviceCheckbox.translatesAutoresizingMaskIntoConstraints = NO;
    [deviceCheckbox setContentHuggingPriority:NSLayoutPriorityRequired
                               forOrientation:NSLayoutConstraintOrientationHorizontal];
    [deviceCheckbox setContentCompressionResistancePriority:NSLayoutPriorityRequired
                                            forOrientation:NSLayoutConstraintOrientationHorizontal];

    if ([deviceName isEqualToString:self.selectedDeviceName]) {
        deviceCheckbox.state = NSControlStateValueOn;
        self.currentlySelectedCheckbox = deviceCheckbox;
    } else {
        deviceCheckbox.state = NSControlStateValueOff;
    }

    [deviceStack addArrangedSubview:deviceCheckbox];
    return deviceStack;
}

// A etiqueta em itálico do «ainda não encontrei nada». Estava escrita duas vezes
// dentro do mesmo método, com um alinhamento diferente em cada cópia.
- (NSTextField *)etiquetaDeProcuraDeAirPlay {
    NSTextField *noDevicesLabel = [[NSTextField alloc] init];

    // O itálico era pedido ao descritor do corpo de sistema mas construído a 10
    // pontos, o que deixava o «à procura» miudinho ao lado dos nomes a 13.
    NSFont *systemFont = [NSFont systemFontOfSize:12];
    NSFontDescriptor *fontDescriptor = [systemFont.fontDescriptor fontDescriptorWithSymbolicTraits:NSFontItalicTrait];
    NSFont *italicFont = [NSFont fontWithDescriptor:fontDescriptor size:12];

    [noDevicesLabel setFont:italicFont];
    noDevicesLabel.stringValue = NSLocalizedString(@"Searching for AirPlay devices", @"Message displayed when no AirPlay devices are found");
    noDevicesLabel.textColor = [NSColor secondaryLabelColor];
    noDevicesLabel.editable = NO;
    noDevicesLabel.selectable = NO;
    noDevicesLabel.bezeled = NO;
    noDevicesLabel.drawsBackground = NO;
    noDevicesLabel.alignment = NSTextAlignmentCenter;
    noDevicesLabel.lineBreakMode = NSLineBreakByWordWrapping;
    noDevicesLabel.translatesAutoresizingMaskIntoConstraints = NO;

    return noDevicesLabel;
}

// Action method for selecting an AirPlay device
// New version
- (void)selectAirPlayDevice:(NSButton *)button {
    // Check if the change is programmatic to prevent recursive calls
    if (self.isProgrammaticChange) {
        #ifdef DEBUG
        NSLog(@"[Popover selection] Ignoring programmatic change to checkbox: %@", button);
        #endif
        return;
    }

    #ifdef DEBUG
    NSLog(@"[Popover selection] selectAirPlayDevice: called with button: %@", button);
    #endif

    // Uncheck the previously selected checkbox if it's different from the current one
    if (self.currentlySelectedCheckbox && self.currentlySelectedCheckbox != button) {
        self.isProgrammaticChange = YES;
        self.currentlySelectedCheckbox.state = NSControlStateValueOff;
        self.isProgrammaticChange = NO;

        #ifdef DEBUG
        NSLog(@"[Popover selection] Unchecking previously selected checkbox: %@", self.currentlySelectedCheckbox);
        #endif
    }

    // Handle device selection
    if (button.state == NSControlStateValueOn) {
        // Update the reference to the currently selected checkbox
        self.currentlySelectedCheckbox = button;

        // Store the selected device name
        self.selectedDeviceName = button.identifier;

        // Persist the selected device name using NSUserDefaults
        [[NSUserDefaults standardUserDefaults] setObject:self.selectedDeviceName forKey:@"SelectedAirPlayDevice"];
        [[NSUserDefaults standardUserDefaults] synchronize];

        // Stop any existing AirPlay streamer
        if (self.airPlayStreamer) {
            #ifdef DEBUG
            NSLog(@"[Popover selection] Stopping existing AirPlay streamer.");
            #endif
            [self.airPlayStreamer stopStreaming];
            self.airPlayStreamer = nil;
        }

        // Retrieve the device name from the button's identifier
        NSString *deviceName = button.identifier;
        #ifdef DEBUG
        NSLog(@"[Popover selection] Retrieved device name: %@", deviceName);
        #endif

        if (deviceName == nil) {
            #ifdef DEBUG
            NSLog(@"[Popover selection] Device name not found for button: %@", button);
            #endif
            [self desfazerSeleccaoDeAirPlay:button];
            return;
        }

        // O aparelho vem da memória da descoberta, que só lá põe o que já tem
        // endereço e porta. Vir nil aqui quer dizer uma coisa só: saiu da rede
        // entre o desenho da lista e o clique.
        ZPAparelhoAirPlay *aparelho = [self.airPlayManager dispositivoComNome:deviceName];
        if (aparelho == nil) {
            #ifdef DEBUG
            NSLog(@"[Popover selection] «%@» já não está na rede; a desfazer a selecção.", deviceName);
            #endif
            [self desfazerSeleccaoDeAirPlay:button];
            return;
        }

        NSString *ipAddress = aparelho.ip;
        NSString *port = aparelho.porta;

        #ifdef DEBUG
        NSLog(@"[Popover selection] Device info: %@, IP: %@, Port: %@", deviceName, ipAddress, port);
        #endif

        // Initialize and start the AirPlay streamer
        #ifdef DEBUG
        NSLog(@"[Popover selection] Initializing AirPlay streamer with IP: %@, Port: %@", ipAddress, port);
        #endif
        self.airPlayStreamer = [[ZPAirPlayStreamer alloc] initWithIPAddress:ipAddress port:port identificador:aparelho.identificador replayGainValue:self.replayGainValue];
        [self.airPlayStreamer startStreaming];
        #ifdef DEBUG
        NSLog(@"[Popover selection] AirPlay streaming started.");
        #endif

        // Colunas ou AirPlay: com a transmissão a começar, a ponte cala as
        // colunas já, sem esperar pelo temporizador de um segundo.
        [self applyBs2bConfiguration];

        // Mute the built-in speakers
        if (![self setMute:YES]) {
            #ifdef DEBUG
            NSLog(@"[Popover selection] Failed to mute built-in speakers.");
            #endif
        }
    }
    // Handle device deselection
    else if (button.state == NSControlStateValueOff) {
        // Remove the selected device from NSUserDefaults first so the
        // termination handler in ZPAirPlayStreamer won't restart streaming.
        [[NSUserDefaults standardUserDefaults] removeObjectForKey:@"SelectedAirPlayDevice"];
        [[NSUserDefaults standardUserDefaults] synchronize];

        // Stop the AirPlay streamer if it exists
        if (self.airPlayStreamer) {
            #ifdef DEBUG
            NSLog(@"[Popover selection] Stopping AirPlay streamer.");
            #endif
            // Set streaming state to NO to prevent restart
            self.isStreaming = NO;
            [self.airPlayStreamer stopStreaming];
            self.airPlayStreamer = nil;

            // Acabada a transmissão, as colunas voltam a ter direito ao som.
            [self applyBs2bConfiguration];
        }

        // Clear the reference to the currently selected checkbox and device name
        self.currentlySelectedCheckbox = nil;
        self.selectedDeviceName = nil;

        // Unmute the built-in speakers
        dispatch_async(dispatch_get_main_queue(), ^{
            if (![self setMute:NO]) {
                #ifdef DEBUG
                NSLog(@"[Popover selection] Failed to unmute built-in speakers.");
                #endif
            } else {
                #ifdef DEBUG
                NSLog(@"[Popover selection] Successfully unmuted built-in speakers.");
                #endif
            }
        });
    }
}

// Reabre a sessão RAOP para o aparelho que já está seleccionado.
//
// Para que serve: por vezes o histograma sai desalinhado do som — no Apple TV 3,
// nunca observado no HomePod. Reabrir a sessão corrige, e depois de corrigido
// **fica** corrigido durante o resto da sessão de escuta.
//
// É esse «fica» que diz o que isto não é. Se fosse o relógio do receptor a
// afastar-se aos poucos, o desalinhamento voltaria ao fim de outra hora; não
// volta. Portanto não é acumulação, é uma sessão que **nasceu** torta. A
// suspeita é o aparelho não estar completamente acordado quando o raop_play
// negoceia com ele — o Apple TV 3 dorme e leva o seu tempo, o HomePod não —, e
// nesse caso o alinhamento fica errado para toda essa sessão.
//
// O que se sabe com certeza é que não é cá dentro: a contabilidade de quadros do
// ZPAirPlayStreamer é escrituração exacta dos mesmos quadros nas duas pontas,
// verificada linha a linha. O que não se sabe é o que o aparelho faz, porque o
// protocolo não no-lo diz.
//
// Daí ser um gesto e não um automatismo: uma reabertura periódica estaria a
// remediar todo o santo dia uma coisa que só acontece à primeira.
- (void)reabrirSessaoDeAirPlay {
    if (!self.airPlayStreamer) {
        #ifdef DEBUG
        NSLog(@"[AirPlay] ⌘+clique sem transmissão a decorrer; não há sessão para reabrir.");
        #endif
        NSBeep();
        return;
    }

    #ifdef DEBUG
    NSLog(@"[AirPlay] ⌘+clique: a reabrir a sessão para repor a sincronização.");
    #endif

    // Um piscar do ícone. A única outra confirmação seria o som ir-se por um
    // segundo, e isso, sem contexto, lê-se como avaria e não como resposta.
    NSColor *corAnterior = self.airPlayButton.contentTintColor;
    self.airPlayButton.contentTintColor = [NSColor systemBlueColor];
    __weak typeof(self) fraco = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        fraco.airPlayButton.contentTintColor = corAnterior;
    });

    [self.airPlayStreamer stopStreaming];
    [self.airPlayStreamer startStreaming];
}

// Desfaz uma selecção que não chegou a pegar. Sem isto ficavam três estados
// desencontrados — a caixa ligada, o SelectedAirPlayDevice já gravado e nenhum
// streamer vivo —, e a única saída era desmarcar e voltar a marcar às cegas até
// calhar. Era metade do ritual dos dois ou três ciclos; a outra metade era a
// lista estar a descrever um ficheiro que a descoberta já tinha apagado.
- (void)desfazerSeleccaoDeAirPlay:(NSButton *)button {
    self.isProgrammaticChange = YES;
    button.state = NSControlStateValueOff;
    self.isProgrammaticChange = NO;

    if (self.currentlySelectedCheckbox == button) {
        self.currentlySelectedCheckbox = nil;
    }

    [[NSUserDefaults standardUserDefaults] removeObjectForKey:@"SelectedAirPlayDevice"];
    [[NSUserDefaults standardUserDefaults] synchronize];

    // O setter do -selectedDeviceName é quem repõe a cor do ícone do AirPlay.
    self.selectedDeviceName = nil;
}

// As colunas do Mac: o aparelho integrado (transporte «built-in») com uma
// saída de terminal «altifalante». O microfone também é integrado, mas não tem
// saída; os auscultadores ligados à ficha aparecem como outro aparelho
// integrado («Auscultadores externos»), com terminal «auscultadores». Antes
// pedia-se a lista ao ListAudioDevices e procurava-se o nome, em inglês ou em
// português; assim não se lança processo nenhum nem se depende da língua.
static AudioObjectID ZPColunasIntegradas(void) {
    AudioObjectPropertyAddress endereco = {
        kAudioHardwarePropertyDevices,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    UInt32 tamanho = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &endereco, 0, NULL, &tamanho) != noErr || tamanho == 0) return 0;
    UInt32 quantos = tamanho / sizeof(AudioObjectID);
    AudioObjectID aparelhos[quantos];
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &endereco, 0, NULL, &tamanho, aparelhos) != noErr) return 0;
    quantos = tamanho / sizeof(AudioObjectID);

    for (UInt32 i = 0; i < quantos; i++) {
        UInt32 transporte = 0, t = sizeof(transporte);
        AudioObjectPropertyAddress enderecoTransporte = {
            kAudioDevicePropertyTransportType,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain
        };
        if (AudioObjectGetPropertyData(aparelhos[i], &enderecoTransporte, 0, NULL, &t, &transporte) != noErr) continue;
        if (transporte != kAudioDeviceTransportTypeBuiltIn) continue;

        AudioObjectPropertyAddress enderecoSaidas = {
            kAudioDevicePropertyStreams,
            kAudioDevicePropertyScopeOutput,
            kAudioObjectPropertyElementMain
        };
        UInt32 tamanhoSaidas = 0;
        if (AudioObjectGetPropertyDataSize(aparelhos[i], &enderecoSaidas, 0, NULL, &tamanhoSaidas) != noErr || tamanhoSaidas == 0) continue;
        UInt32 nSaidas = tamanhoSaidas / sizeof(AudioStreamID);
        AudioStreamID saidas[nSaidas];
        if (AudioObjectGetPropertyData(aparelhos[i], &enderecoSaidas, 0, NULL, &tamanhoSaidas, saidas) != noErr) continue;
        nSaidas = tamanhoSaidas / sizeof(AudioStreamID);

        for (UInt32 j = 0; j < nSaidas; j++) {
            UInt32 terminal = 0, tt = sizeof(terminal);
            AudioObjectPropertyAddress enderecoTerminal = {
                kAudioStreamPropertyTerminalType,
                kAudioObjectPropertyScopeGlobal,
                kAudioObjectPropertyElementMain
            };
            // No macOS 27 o terminal vem com o código USB (0x301 altifalante,
            // 0x302 auscultadores), não com o 'spkr' das constantes.
            if (AudioObjectGetPropertyData(saidas[j], &enderecoTerminal, 0, NULL, &tt, &terminal) == noErr
                && (terminal == kAudioStreamTerminalTypeSpeaker || terminal == 0x301)) {
                return aparelhos[i];
            }
        }
    }
    return 0;
}

- (BOOL)setMute:(BOOL)mute {
    AudioObjectID targetDevice = ZPColunasIntegradas();
    if (targetDevice == 0) {
        #ifdef DEBUG
        NSLog(@"[Mute] Não encontrei as colunas integradas.");
        #endif
        return NO;
    }

    // Define the property address for muting
    AudioObjectPropertyAddress propertyAddress = {
        kAudioDevicePropertyMute,
        kAudioDevicePropertyScopeOutput,
        0 // Use channel 0 for master mute
    };
    
    // Set the mute state: 1 for mute, 0 for unmute
    UInt32 isMuted = mute ? 1 : 0;
    
    // Attempt to set the mute state on the target device
    OSStatus status = AudioObjectSetPropertyData(targetDevice, &propertyAddress, 0, NULL, sizeof(isMuted), &isMuted);
    
    if (status != noErr) {
        #ifdef DEBUG
        NSLog(@"[Mute] Failed to %@ mute device ID %u. OSStatus: %d", mute ? @"mute" : @"unmute", targetDevice, (int)status);
        #endif
        return NO;
    }
    #ifdef DEBUG
    NSLog(@"[Mute] Successfully %@d device ID %u.", mute ? @"mute" : @"unmute", targetDevice);
    #endif
    return YES;
}

#pragma mark - Need organizing:

// Implement the application:openFile: method
- (BOOL)application:(NSApplication *)sender openFile:(NSString *)filename {
    NSURL *fileURL = [NSURL fileURLWithPath:filename];
    [self loadM3UPlaylist:fileURL];
    return YES;
}

- (void)recordAudio {
    // A gravar não se refinam assinaturas: nada disputa o disco nem o processador.
    if (!self.isRecording) {
        [self.refinarTask terminate];
        [self.associarTask terminate];
        [self.genioTask terminate];
        [self.curaTask terminate];
        [self.licaoTask terminate];
        [self acabarDeOuvir:NO];
        [self.joana calar];
        [self calarAJoana];   // senão ficava gravada
    }
    if (self.isRecording) {
        // Stop recording
        self.geracaoDoRecomeco += 1;
        self.esperaPelaGrelhaDesde = 0.0;
        [self deixarDeVigiarOMusica];
        [self.audioCapture stopCapturingAudio];
        #ifdef DEBUG
        NSLog(@"[Audio recording] Audio recording stopped.");
        #endif
        self.isRecording = NO;
        [self reporFrequenciaDoLoopbackRelancandoAPonte:YES];
        if (!self.recomecoPelaGrelhaEmCurso) {
            [self reporOSomDoMusica];
            [self reporOVolumeDoBlackHoleRelancandoAPonte:YES];
        }
    } else {
        // Pelo BlackHole, a frequência acerta-se pela do Música: já agora, se
        // houver faixa escolhida, e depois a cada faixa que comece a tocar.
        // Pela captura do Música não há BlackHole nenhum a acertar.
        BOOL peloLoopback = ![ZPCurrentRecordSource() isEqualToString:@"music"];
        // O Música pode ainda não saber a frequência (responde «missing value»
        // durante uns segundos depois de uma faixa começar, visto em 2026-10 na
        // Carmen a 48 kHz): então grava-se já, e as perguntas repetidas acertam
        // o BlackHole e recomeçam a faixa quando ele a disser.
        double frequenciaDoMusica = peloLoopback ? ZPMusicCurrentTrackSampleRate() : 0.0;
        if (peloLoopback) {
            [self acertarFrequenciaDoLoopbackPara:frequenciaDoMusica];
            [self porOMusicaNoMaximoParaGravar];
            [self passarOVolumeDoBlackHoleParaAPonte];
        }
        self.faixaDaGravacao = nil;
        self.aindaNaPrimeiraFaixa = YES;
        self.recomecosPelaGrelha = 0;
        self.geracaoDoRecomeco += 1;
        self.esperaPelaGrelhaDesde = 0.0;
        self.audioCapture.adiarAvisoDaGrelha = peloLoopback;
        // Start recording. Se não arrancar, o porquê chega pelo aviso da
        // captura, e o botão fica apagado.
        self.estadoDaGrelha = ZPEstadoDaGrelhaBitExacta;
        // O álbum da faixa que o Música já tiver, a tocar ou em pausa: não há
        // aviso nenhum para ela, porque não mudou.
        NSDictionary *doMusica = peloLoopback ? ZPMusicNowPlaying() : nil;
        self.albumDaGravacao = [doMusica[@"album"] length] ? doMusica[@"album"] : nil;
        self.isRecording = [self.audioCapture startCapturingAudio];
        #ifdef DEBUG
        NSLog(@"[Audio recording] Audio recording %@.", self.isRecording ? @"started" : @"did not start");
        #endif
        if (self.isRecording && peloLoopback) {
            // Com o Música já a tocar, não vem aviso «Playing» para esta faixa.
            self.faixaMarcadaNaTOC = nil;
            self.faixasMarcadasNaTOC = [NSMutableSet set];
            self.albunsComCapa = [NSMutableSet set];
            [self marcarFaixaNaTOC:doMusica];
            [self comecarAVigiarOMusica];
            if (frequenciaDoMusica <= 0.0) [self acertarFrequenciaPeloMusica];
        } else if (!self.isRecording) {
            [self reporFrequenciaDoLoopbackRelancandoAPonte:YES];
            [self reporOSomDoMusica];
            [self reporOVolumeDoBlackHoleRelancandoAPonte:YES];
        }
    }
    [self updateRecordButtonAppearance:self.isRecording];
}

// Com o volume do Música abaixo do máximo, ou o equalizador ligado, cada
// amostra sai multiplicada e nada fica na grelha: a 2026-12-17 («Slip and
// Slide», dos Moose) parecia o AAC das entradas da biblioteca, mas a grelha
// nunca voltava, e o recomeço ficava à espera dela. Põe-se tudo no máximo
// antes de abrir o ficheiro, e repõe-se no fim. O que se ouve passa pelo
// BlackHole e pela ponte: o volume que conta é o da saída. Sem som («mute»)
// não se mexe: só fica escrito. O Sound Check não é scriptável; esse, só a
// grelha o apanha.
- (void)porOMusicaNoMaximoParaGravar {
    NSDictionary<NSString *, NSNumber *> *saida = ZPMusicSaidaDoSom();
    if (!saida) return;
    NSInteger volume = saida[@"volume"].integerValue;
    if (volume < 100 && ZPMusicCommand(@"set sound volume to 100")) {
        if (!self.haVolumeDoMusicaARepor) {
            self.haVolumeDoMusicaARepor = YES;
            self.volumeDoMusicaARepor = volume;
        }
        ZPRegistarFrequencia([NSString stringWithFormat:@"gravar: volume do Música a %ld; posto a 100", (long)volume]);
    }
    if (saida[@"equalizador"].boolValue && ZPMusicCommand(@"set EQ enabled to false")) {
        self.equalizadorDoMusicaARepor = YES;
        ZPRegistarFrequencia(@"gravar: equalizador do Música ligado; desligado");
    }
    if (saida[@"mudo"].boolValue) {
        ZPRegistarFrequencia(@"gravar: o Música está sem som («mute»); fica");
    }
}

- (void)reporOSomDoMusica {
    if (self.haVolumeDoMusicaARepor) {
        if (ZPMusicCommand([NSString stringWithFormat:@"set sound volume to %ld", (long)self.volumeDoMusicaARepor])) {
            ZPRegistarFrequencia([NSString stringWithFormat:@"gravar: volume do Música reposto a %ld", (long)self.volumeDoMusicaARepor]);
        }
        self.haVolumeDoMusicaARepor = NO;
    }
    if (self.equalizadorDoMusicaARepor) {
        if (ZPMusicCommand(@"set EQ enabled to true")) ZPRegistarFrequencia(@"gravar: equalizador do Música religado");
        self.equalizadorDoMusicaARepor = NO;
    }
}

// O cursor de volume do Mac, com o BlackHole como saída, é o volume do próprio
// BlackHole, e ele aplica-o antes de o som chegar à captura: a 2026-12-17, a
// 0,875 do cursor (−8 dB), «Slip and Slide» saiu toda fora da grelha, e o
// recomeço ficou à espera de uma grelha que nunca voltava. Enquanto se grava,
// o BlackHole fica a 0 dB e a atenuação passa para o fader da ponte
// (--volume): ouve-se ao mesmo nível, e a gravação é o master. Primeiro a
// ponte, depois o BlackHole, e no fim ao contrário: pelo meio, ouve-se por um
// instante mais baixo, nunca mais alto. O AirPlay compensa o cursor por si
// (ver ZPAirPlayStreamer) e não dá pela troca.
//
// O cursor mexido a meio da gravação atenua outra vez o que se grava (fica
// amarelo): a vigilância soma a mudança ao fader e volta a pôr o BlackHole a
// 0 dB. Para cima não há nada a fazer, porque ele já está no máximo. A ponte
// só aceita até −60 dB; o BlackHole desce até −64.
- (void)passarOVolumeDoBlackHoleParaAPonte {
    if (ZPLoopbackMuted()) {
        ZPRegistarFrequencia(@"gravar: o BlackHole está sem som («mute»); fica");
    }
    Float32 dB = 0.0f;
    if (ZPLoopbackVolumeDB(&dB) && dB < 0.0f) {
        double antes = self.atenuacaoNaPonte;
        self.atenuacaoNaPonte = MAX(antes + dB, -60.0);
        [self applyBs2bConfiguration];
        if (ZPSetLoopbackVolumeDB(0.0f)) {
            [[NSUserDefaults standardUserDefaults] setDouble:self.atenuacaoNaPonte forKey:kZPVolumeDoBlackHoleAReporKey];
            ZPRegistarFrequencia([NSString stringWithFormat:@"gravar: volume do BlackHole a %.2f dB; posto a 0 dB, e a ponte atenua %.2f dB",
                                  dB, self.atenuacaoNaPonte]);
        } else {
            self.atenuacaoNaPonte = antes;
            [self applyBs2bConfiguration];
            ZPRegistarFrequencia([NSString stringWithFormat:@"gravar: volume do BlackHole a %.2f dB; não o consegui pôr a 0 dB", dB]);
        }
    }
    [self vigiarOVolumeDoBlackHole];
}

- (void)vigiarOVolumeDoBlackHole {
    if (self.vigiaDoVolumeDoBlackHole) return;
    AudioDeviceID dispositivo = ZPLoopbackAudioDevice();
    if (dispositivo == kAudioObjectUnknown) return;
    AudioObjectPropertyAddress endereco = { kAudioDevicePropertyVolumeScalar, kAudioDevicePropertyScopeOutput,
                                            kAudioObjectPropertyElementWildcard };
    __weak typeof(self) fraco = self;
    AudioObjectPropertyListenerBlock bloco = ^(UInt32 n, const AudioObjectPropertyAddress *enderecos) {
        __strong typeof(fraco) forte = fraco;
        if (!forte || !forte.isRecording) return;
        // O cursor arrastado dá uma série de avisos: só o último conta, para
        // não relançar a ponte a cada um.
        NSUInteger geracao = ++forte.geracaoDoVolumeDoBlackHole;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (!fraco.isRecording || geracao != fraco.geracaoDoVolumeDoBlackHole) return;
            [fraco passarOVolumeDoBlackHoleParaAPonte];
        });
    };
    if (AudioObjectAddPropertyListenerBlock(dispositivo, &endereco, dispatch_get_main_queue(), bloco) == noErr) {
        self.vigiaDoVolumeDoBlackHole = bloco;
        self.blackHoleVigiado = dispositivo;
    }
}

// No fim da gravação o cursor volta ao nível a que se ouvia (com o que se
// tiver mexido pelo meio), e a ponte deixa de atenuar. No fecho da app a ponte
// não se relança: está a ser parada.
- (void)reporOVolumeDoBlackHoleRelancandoAPonte:(BOOL)relancar {
    if (self.vigiaDoVolumeDoBlackHole) {
        AudioObjectPropertyAddress endereco = { kAudioDevicePropertyVolumeScalar, kAudioDevicePropertyScopeOutput,
                                                kAudioObjectPropertyElementWildcard };
        AudioObjectRemovePropertyListenerBlock(self.blackHoleVigiado, &endereco, dispatch_get_main_queue(),
                                               self.vigiaDoVolumeDoBlackHole);
        self.vigiaDoVolumeDoBlackHole = nil;
    }
    self.geracaoDoVolumeDoBlackHole += 1;
    if (self.atenuacaoNaPonte >= 0.0) return;
    Float32 alvo = (Float32)self.atenuacaoNaPonte;
    BOOL reposto = ZPSetLoopbackVolumeDB(alvo);
    self.atenuacaoNaPonte = 0.0;
    if (relancar) [self applyBs2bConfiguration];
    if (reposto) [[NSUserDefaults standardUserDefaults] removeObjectForKey:kZPVolumeDoBlackHoleAReporKey];
    ZPRegistarFrequencia([NSString stringWithFormat:@"repor: volume do BlackHole a %.2f dB: %@",
                          alvo, reposto ? @"reposto" : @"FALHOU; fica para o próximo arranque"]);
}

// Uma gravação que pôs o BlackHole a 0 dB e não chegou ao fim (a app foi
// abaixo): repõe-se no arranque, como a frequência.
- (void)reporVolumeDoBlackHoleDeixadoPorUmaGravacao {
    NSUserDefaults *preferencias = [NSUserDefaults standardUserDefaults];
    if (![preferencias objectForKey:kZPVolumeDoBlackHoleAReporKey]) return;
    Float32 alvo = (Float32)[preferencias doubleForKey:kZPVolumeDoBlackHoleAReporKey];
    BOOL reposto = alvo < 0.0f && ZPSetLoopbackVolumeDB(alvo);
    if (reposto || alvo >= 0.0f) [preferencias removeObjectForKey:kZPVolumeDoBlackHoleAReporKey];
    ZPRegistarFrequencia([NSString stringWithFormat:@"arranque: volume do BlackHole a %.2f dB, deixado por uma gravação: %@",
                          alvo, reposto ? @"reposto" : @"FALHOU"]);
}

#pragma mark - Frequência do BlackHole durante a gravação

// Para a gravação ser bit-exacta, o BlackHole tem de estar à frequência do
// master: se não estiver, o Música reamostra antes de lá pôr o som, e o que
// fica gravado ouve-se bem mas já não é o master. A preferência de streaming
// do Música só diz o máximo que ele aceita («até 24 bits/48 kHz»); a
// frequência real de cada álbum só ele a sabe, e diz-a por AppleScript.
//
// Muda-se só para gravar. No fim volta a que estava, que é a que serve aos CDs
// e ao resto do Mac.

// Põe o BlackHole a esta frequência, se for outra, guardando a anterior.
// Devolve YES se a mudou.
- (BOOL)acertarFrequenciaDoLoopbackPara:(double)frequencia {
    double actual = ZPLoopbackSampleRate();
    // As desistências também ficam no registo: sem elas, uma gravação à
    // frequência errada (laranja) não deixava rasto nenhum do porquê.
    if (frequencia <= 0.0 || actual <= 0.0) {
        ZPRegistarFrequencia([NSString stringWithFormat:@"gravar: não acertei (Música %.0f Hz, BlackHole %.0f Hz; 0 = não consegui ler)",
                              frequencia, actual]);
        return NO;
    }
    if (frequencia == actual) {
        ZPRegistarFrequencia([NSString stringWithFormat:@"gravar: já a %.0f Hz (a do Música)", actual]);
        return NO;
    }

    // A ponte primeiro: o CamillaDSP força o BlackHole para a frequência da sua
    // configuração, e desfazia a mudança. Relançada a seguir, o bs2b_bridge lê
    // a frequência nova e escreve-a na configuração.
    [self stopBs2bIfRunning];
    BOOL mudou = ZPSetLoopbackSampleRate(frequencia);
    ZPRegistarFrequencia([NSString stringWithFormat:@"gravar: %.0f -> %.0f Hz (a do Música): %@",
                          actual, frequencia, mudou ? @"mudou" : @"FALHOU"]);
    if (mudou) {
        // Só a primeira: numa segunda mudança na mesma gravação, a frequência
        // a repor continua a ser a de antes de tudo.
        NSUserDefaults *preferencias = [NSUserDefaults standardUserDefaults];
        if ([preferencias doubleForKey:kZPFrequenciaAReporKey] <= 0.0) {
            [preferencias setDouble:actual forKey:kZPFrequenciaAReporKey];
        }
        NSLog(@"[Audio recording] BlackHole de %.0f para %.0f Hz, a frequência do Música.", actual, frequencia);
        [self reabrirAirPlayDepoisDeMudarAFrequencia];
    } else {
        NSAlert *alerta = [[NSAlert alloc] init];
        alerta.messageText = NSLocalizedString(@"rec_rate_failed_title", @"Não foi possível mudar a frequência do BlackHole");
        alerta.informativeText = [NSString stringWithFormat:
            NSLocalizedString(@"rec_rate_failed_text", @"O Música toca a %.1f kHz; o BlackHole ficou a %.1f kHz"),
            frequencia / 1000.0, actual / 1000.0];
        [alerta addButtonWithTitle:NSLocalizedString(@"rec_warning_ok", @"Fechar o aviso da gravação")];
        if (self.view.window && !self.view.window.attachedSheet) {
            [alerta beginSheetModalForWindow:self.view.window completionHandler:nil];
        }
    }
    [self applyBs2bConfiguration];
    return mudou;
}

// Volta a pôr a frequência que o BlackHole tinha antes da gravação, se uma
// gravação a mudou. No fecho da app a ponte não se relança: está a ser parada.
//
// A frequência guardada só se apaga depois de o BlackHole a ter de facto. Antes
// apagava-se à cabeça, e uma reposição que falhasse perdia-se sem rasto: em
// 2026-10, ao parar uma gravação, o BlackHole ficou a 48 kHz e já não havia
// nada a dizer que devia voltar a 44,1. Agora tenta-se três vezes, a um segundo
// de intervalo; falhando, avisa-se e a chave fica para o arranque seguinte.
- (void)reporFrequenciaDoLoopbackRelancandoAPonte:(BOOL)relancar {
    NSUserDefaults *preferencias = [NSUserDefaults standardUserDefaults];
    double anterior = [preferencias doubleForKey:kZPFrequenciaAReporKey];
    if (anterior <= 0.0) {
        return;
    }
    double actual = ZPLoopbackSampleRate();
    if (anterior == actual) {
        [preferencias removeObjectForKey:kZPFrequenciaAReporKey];
        ZPRegistarFrequencia([NSString stringWithFormat:@"repor: já estava a %.0f Hz", anterior]);
        return;
    }

    [self stopBs2bIfRunning];
    BOOL reposto = NO;
    for (int tentativa = 0; tentativa < 3 && !reposto; ++tentativa) {
        if (tentativa > 0) usleep(1000 * 1000);
        reposto = ZPSetLoopbackSampleRate(anterior);
    }
    ZPRegistarFrequencia([NSString stringWithFormat:@"repor: %.0f -> %.0f Hz: %@",
                          actual, anterior, reposto ? @"reposto" : @"FALHOU três vezes; fica para o próximo arranque"]);

    if (reposto) {
        [preferencias removeObjectForKey:kZPFrequenciaAReporKey];
        NSLog(@"[Audio recording] BlackHole reposto a %.0f Hz.", anterior);
    } else if (relancar) {
        NSAlert *alerta = [[NSAlert alloc] init];
        alerta.messageText = NSLocalizedString(@"rec_rate_restore_failed_title", @"O BlackHole não voltou à frequência de antes");
        alerta.informativeText = [NSString stringWithFormat:
            NSLocalizedString(@"rec_rate_restore_failed_text", @"Ficou a %.1f kHz em vez de %.1f kHz"),
            ZPLoopbackSampleRate() / 1000.0, anterior / 1000.0];
        [alerta addButtonWithTitle:NSLocalizedString(@"rec_warning_ok", @"Fechar o aviso da gravação")];
        if (self.view.window && !self.view.window.attachedSheet) {
            [alerta beginSheetModalForWindow:self.view.window completionHandler:nil];
        }
    }

    if (relancar) {
        [self applyBs2bConfiguration];
        if (reposto) [self reabrirAirPlayDepoisDeMudarAFrequencia];
    }
}

// Com o AirPlay a transmitir, uma mudança de frequência do BlackHole obriga o
// ZPAirPlayStreamer a reconfigurar a captura, e a transmissão pode ficar a
// soluçar — visto em 2026-10, com duas mudanças seguidas. Reabre-se a sessão,
// que é o que o ⌘-clique faz à mão.
- (void)reabrirAirPlayDepoisDeMudarAFrequencia {
    if (!self.airPlayStreamer) return;
    ZPRegistarFrequencia(@"AirPlay: sessão reaberta depois da mudança");
    [self.airPlayStreamer stopStreaming];
    [self.airPlayStreamer startStreaming];
}

// O Música publica uma notificação distribuída sempre que começa a tocar,
// pára ou muda de faixa. É por ela que se sabe a frequência de uma faixa que só
// começou a tocar depois de se carregar em gravar — o caso normal.
- (void)comecarAVigiarOMusica {
    [self deixarDeVigiarOMusica];
    __weak typeof(self) fraco = self;
    self.observadorDoMusica = [[NSDistributedNotificationCenter defaultCenter]
        addObserverForName:@"com.apple.Music.playerInfo"
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification *nota) {
        __strong typeof(fraco) forte = fraco;
        if (!forte || !forte.isRecording) return;
        NSString *estado = nota.userInfo[@"Player State"];
        if ([forte terminouOAlbumDaGravacao:nota.userInfo]) return;
        if ([estado isEqualToString:@"Playing"]) {
            // Outra faixa, com som já no ficheiro: a primeira ficou gravada e
            // daqui em diante não se recomeça nada.
            NSString *faixa = [nota.userInfo[@"PersistentID"] description] ?: nota.userInfo[@"Name"];
            if (faixa && forte.faixaDaGravacao && ![faixa isEqualToString:forte.faixaDaGravacao]
                && forte.audioCapture.gravouSom) {
                forte.aindaNaPrimeiraFaixa = NO;
            }
            if (faixa) forte.faixaDaGravacao = faixa;
            [forte marcarFaixaNaTOC:ZPMusicNowPlaying()];
            [forte acertarFrequenciaPeloMusica];
        }
    }];
}

// A gravação pára no fim do álbum (preferência «Parar a gravação no fim do
// álbum», ligada por omissão). Em 2026-10 o Música passou, ao acabar a Callas,
// a uma obra ao acaso de outro álbum, a outra frequência, e a gravação seguiu
// por ela dentro — reamostrada, com o ⏺ a laranja.
//
// O álbum da gravação é o da última faixa que começou a tocar antes de haver
// som no ficheiro: escolher outro álbum antes de ele soar não o faz parar.
// Depois disso, uma faixa de outro álbum ou o Música parado acabam a gravação,
// com um segundo de folga para o fim do álbum chegar todo ao ficheiro. Pausa
// não: pode ser só uma pausa. Devolve YES se a gravação vai parar.
- (BOOL)terminouOAlbumDaGravacao:(NSDictionary *)info {
    NSString *estado = info[@"Player State"];
    NSString *album = info[@"Album"];
    // Sem álbum ainda, o primeiro que tocar serve, mesmo com som já gravado. Com
    // o ⏸️ do tocaTintas a pôr o Música a tocar (2026-10, num Respighi), o som
    // chegava à captura antes de o aviso «Playing» chegar ao thread principal,
    // ocupado à espera da resposta do Música: o álbum ficava por saber, e a
    // gravação não parava no fim dele.
    if (!self.audioCapture.gravouSom || !self.albumDaGravacao) {
        if ([estado isEqualToString:@"Playing"] && album.length) self.albumDaGravacao = album;
        return NO;
    }
    if (!ZPRecordStopsAtAlbumEnd() || !self.albumDaGravacao) return NO;

    BOOL outroAlbum = [estado isEqualToString:@"Playing"] && album.length
                      && ![album isEqualToString:self.albumDaGravacao];
    BOOL parado = [estado isEqualToString:@"Stopped"];
    if (!outroAlbum && !parado) return NO;

    NSString *terminado = self.albumDaGravacao;
    self.albumDaGravacao = nil;   // uma vez só
    [self deixarDeVigiarOMusica];
    NSLog(@"[Audio recording] Fim do álbum «%@»%@; a gravação pára.", terminado,
          outroAlbum ? [NSString stringWithFormat:@" (o Música passou a «%@»)", album] : @" (o Música parou)");
    __weak typeof(self) fraco = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(fraco) forte = fraco;
        if (!forte || !forte.isRecording) return;
        [forte recordAudio];   // como carregar no ⏺: fecha o ficheiro e repõe a frequência
        [forte avisarFimDaGravacaoDoAlbum:terminado];
    });
    return YES;
}

// Uma notificação, e não um aviso na janela: a gravação acabou bem, não há
// nada a decidir.
- (void)avisarFimDaGravacaoDoAlbum:(NSString *)album {
    UNMutableNotificationContent *conteudo = [[UNMutableNotificationContent alloc] init];
    conteudo.sound = [UNNotificationSound defaultSound];   // se estiver ligado nos Ajustes do Sistema
    conteudo.title = NSLocalizedString(@"rec_album_end_title", @"Gravação terminada: fim do álbum");
    conteudo.body = album ?: @"";
    UNNotificationRequest *pedido = [UNNotificationRequest requestWithIdentifier:@"GravacaoTerminada"
                                                                         content:conteudo
                                                                         trigger:nil];
    [[UNUserNotificationCenter currentNotificationCenter] addNotificationRequest:pedido withCompletionHandler:nil];
}

// O rascunho da TOC (ver -[ZPAudioCapture marcarFaixa:]): uma marca por faixa,
// e só a tocar. A ficha em pausa daria um início errado (a posição não anda);
// retomar a mesma faixa depois de uma pausa não marca outra vez. Compara-se o
// «pid» do AppleScript, e não o PersistentID do aviso, que vem noutro formato.
- (void)marcarFaixaNaTOC:(NSDictionary *)faixa {
    if (![faixa[@"estado"] isEqualToString:@"playing"]) return;
    NSString *pid = [faixa[@"pid"] length] ? faixa[@"pid"] : nil;
    if (pid && [pid isEqualToString:self.faixaMarcadaNaTOC]) return;
    self.faixaMarcadaNaTOC = pid;
    if (pid) [self.faixasMarcadasNaTOC addObject:pid];
    [self.audioCapture marcarFaixa:faixa];
    // A capa, uma vez por álbum: serve aos FLAC quando o processamento não acha
    // o álbum. Das faixas do catálogo («URL track») o Música dá muitas vezes a
    // da faixa anterior, ou nenhuma (o «Antics» dos Interpol, em 2026-11): a
    // delas vem do catálogo, e chega quando chegar, se ainda se estiver a gravar.
    NSString *album = faixa[@"album"];
    if (album.length && ![self.albunsComCapa containsObject:album]) {
        [self.albunsComCapa addObject:album];
        if ([faixa[@"classe"] isEqualToString:@"URL track"]) {
            ZPAudioCapture *captura = self.audioCapture;
            [ZPCatalogoDaApple capaDe:faixa[@"artista"] album:album titulo:faixa[@"titulo"]
                               duracao:[faixa[@"duracao"] doubleValue] concluido:^(NSData *capa) {
                [captura guardarCapa:capa doAlbum:album];
            }];
        } else {
            [self.audioCapture guardarCapa:ZPMusicCurrentArtworkData() doAlbum:album];
        }
    }
}

// O processamento automático acabou (ver ZPPosGravacao.h): uma notificação
// com o resumo, como a do fim do álbum. O relatório inteiro fica em cada pasta,
// como «Processamento.txt».
- (void)gravacaoProcessada:(NSNotification *)nota {
    NSString *relatorio = nota.userInfo[@"relatorio"] ?: @"";
    UNMutableNotificationContent *conteudo = [[UNMutableNotificationContent alloc] init];
    conteudo.sound = [UNNotificationSound defaultSound];
    conteudo.title = NSLocalizedString(@"rec_processed_title", @"Gravação processada: FLAC em /var/tmp");
    conteudo.body = [relatorio componentsSeparatedByString:@"\n"].firstObject ?: @"";
    NSURL *pasta = [nota.userInfo[@"pastas"] firstObject];
    if (pasta) conteudo.userInfo = @{ @"pasta": pasta.path };
    UNNotificationRequest *pedido = [UNNotificationRequest requestWithIdentifier:@"GravacaoProcessada"
                                                                         content:conteudo
                                                                         trigger:nil];
    [[UNUserNotificationCenter currentNotificationCenter] addNotificationRequest:pedido withCompletionHandler:nil];
}

- (void)deixarDeVigiarOMusica {
    if (self.observadorDoMusica) {
        [[NSDistributedNotificationCenter defaultCenter] removeObserver:self.observadorDoMusica];
        self.observadorDoMusica = nil;
    }
}

// O Música começou a tocar uma faixa. Se a frequência dela não é a do
// BlackHole e ainda não entrou som na gravação, recomeça-se tudo à frequência
// certa: o BlackHole mudado, a gravação recomeçada num ficheiro limpo, e a
// faixa de volta ao início. Não se perde nada — o que havia no ficheiro era o
// silêncio de antes; o Música leva uns segundos a ter som depois de anunciar
// que toca. Com som já gravado (um álbum com faixas a frequências diferentes)
// não se pode mudar a meio, porque um WAV só tem uma frequência: o vigia da
// grelha avisa.
//
// Sem pausa, e de propósito. Retomar de uma pausa faz o Música subir o volume
// em rampa durante uns 7 s, e essa rampa ficava gravada no princípio da faixa:
// fora da grelha e atenuada (medido em 2026-10, na Callas de 1954). Recomeçar a
// faixa com ela a tocar só dá a descida de 25 ms do que estava a soar, que cai
// no silêncio e no ficheiro abandonado.
//
// Logo depois de uma faixa começar, o Música pode responder «missing value» à
// frequência: pergunta-se outra vez de meio em meio segundo, até 10 s. Se o som
// chegar ao ficheiro antes da resposta, e for ainda só o da primeira faixa,
// deita-se fora na mesma — a faixa recomeça do zero.
static const NSUInteger ZPTentativasDaFrequencia = 20;   // × 0,5 s

- (void)acertarFrequenciaPeloMusica {
    self.geracaoDaFrequencia += 1;
    [self acertarFrequenciaPeloMusicaTentativas:ZPTentativasDaFrequencia geracao:self.geracaoDaFrequencia];
}

- (void)acertarFrequenciaPeloMusicaTentativas:(NSUInteger)tentativas geracao:(NSUInteger)geracao {
    if (!self.isRecording || geracao != self.geracaoDaFrequencia) return;
    double doMusica = ZPMusicCurrentTrackSampleRate();
    if (doMusica <= 0.0) {
        if (tentativas > 1) {
            __weak typeof(self) fraco = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [fraco acertarFrequenciaPeloMusicaTentativas:tentativas - 1 geracao:geracao];
            });
        } else {
            ZPRegistarFrequencia(@"gravar: o Música não disse a frequência em 10 s; fica a do BlackHole");
        }
        return;
    }
    if (tentativas < ZPTentativasDaFrequencia) {
        ZPRegistarFrequencia([NSString stringWithFormat:@"gravar: o Música disse %.0f Hz à %lu.ª pergunta",
                              doMusica, (unsigned long)(ZPTentativasDaFrequencia - tentativas + 1)]);
    }
    if (doMusica == ZPLoopbackSampleRate()) return;
    if (self.audioCapture.gravouSom && !self.aindaNaPrimeiraFaixa) {
        NSLog(@"[Audio recording] A faixa nova está a %.0f Hz e a gravação já tem som a %.0f Hz; fica como está.",
              doMusica, ZPLoopbackSampleRate());
        ZPRegistarFrequencia([NSString stringWithFormat:@"gravar: faixa nova a %.0f Hz com som já gravado a %.0f Hz; fica",
                              doMusica, ZPLoopbackSampleRate()]);
        return;
    }

    [self.audioCapture abandonCapturingAudio];
    [self acertarFrequenciaDoLoopbackPara:doMusica];
    [self recomecarACapturaNoPrincipioDaFaixa];
}

// Depois de -abandonCapturingAudio: ficheiro novo, e o Música outra vez no
// princípio da faixa. Serve a mudança de frequência e o recomeço pela grelha.
- (void)recomecarACapturaNoPrincipioDaFaixa {
    self.geracaoDoRecomeco += 1;
    self.esperaPelaGrelhaDesde = 0.0;
    self.estadoDaGrelha = ZPEstadoDaGrelhaBitExacta;
    self.isRecording = [self.audioCapture startCapturingAudio];
    [self updateRecordButtonAppearance:self.isRecording];
    if (self.isRecording) {
        ZPMusicCommand(@"set player position to 0");
        // Ficheiro novo, TOC nova: a faixa marca-se outra vez, já no princípio.
        self.faixaMarcadaNaTOC = nil;
        self.faixasMarcadasNaTOC = [NSMutableSet set];
        self.albunsComCapa = [NSMutableSet set];
        [self marcarFaixaNaTOC:ZPMusicNowPlaying()];
    } else {
        [self deixarDeVigiarOMusica];
        [self reporFrequenciaDoLoopbackRelancandoAPonte:YES];
    }
}

- (void)startCava {
    // Request microphone permissions (macOS)
    [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL granted) {
        if (granted) {
            // Proceed to start cava on the main thread
            dispatch_async(dispatch_get_main_queue(), ^{
                // Initialize the NSTask
                self.cavaTask = [[NSTask alloc] init];

                // Path to the cava executable
                NSString *cavaPath = [[NSBundle mainBundle] pathForResource:@"cava" ofType:@""];

                // Ensure the cava executable exists
                if (![[NSFileManager defaultManager] isExecutableFileAtPath:cavaPath]) {
                    #ifdef DEBUG
                    NSLog(@"cava executable not found at path: %@", cavaPath);
                    #endif
                    return;
                }

                // Get the path to the 'cava' binary directory
                NSString *cavaDirectory = [[[NSBundle mainBundle] pathForResource:@"cava" ofType:@""] stringByDeletingLastPathComponent];

                // Append the config file name to the directory path
                NSString *configPath = [cavaDirectory stringByAppendingPathComponent:@"config_fifo"];

                // Update the arguments array to use the config file path
                NSArray *arguments = @[@"-p", configPath];

                // Log the arguments to verify
                #ifdef DEBUG
                NSLog(@"Launching cava with arguments: %@", arguments);
                #endif

                // Set the launch path and arguments
                self.cavaTask.launchPath = cavaPath;
                self.cavaTask.arguments = arguments;

                // Set environment variables
                self.cavaTask.environment = [[NSProcessInfo processInfo] environment];

                // Set current directory
                self.cavaTask.currentDirectoryPath = @"/var/tmp";

                // Set standard input to null device
                self.cavaTask.standardInput = [NSFileHandle fileHandleWithNullDevice];

                // Capture standard error to log any error messages
                NSPipe *errorPipe = [NSPipe pipe];
                self.cavaTask.standardError = errorPipe;
                [[errorPipe fileHandleForReading] setReadabilityHandler:^(NSFileHandle *fileHandle) {
                    NSData *data = [fileHandle availableData];
                    if (data.length > 0) {
                        #ifdef DEBUG
                        NSString *errorOutput = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
                        NSLog(@"cava error: %@", errorOutput);
                        #endif
                    }
                }];

                // Optionally, capture standard output if needed
                NSPipe *outputPipe = [NSPipe pipe];
                self.cavaTask.standardOutput = outputPipe;
                [[outputPipe fileHandleForReading] setReadabilityHandler:^(NSFileHandle *fileHandle) {
                    NSData *data = [fileHandle availableData];
                    if (data.length > 0) {
                        #ifdef DEBUG
                        NSString *output = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
                        NSLog(@"cava output: %@", output);
                        #endif
                    }
                }];

                // Launch the task
                @try {
                    [self.cavaTask launch];
                    #ifdef DEBUG
                    NSLog(@"cava started with PID: %d", self.cavaTask.processIdentifier);
                    #endif
                } @catch (NSException *exception) {
                    #ifdef DEBUG
                    NSLog(@"Failed to launch cava: %@", exception.reason);
                    #endif
                }
            });
        } else {
            #ifdef DEBUG
            NSLog(@"Microphone access denied.");
            #endif
        }
    }];
}

// O cava desta aplicação, e só ele. O padrão antigo («cava» em qualquer sítio
// da linha de comando) apanhava também outros processos, como uma shell com
// «cava» num argumento ou um cava compilado à mão a partir da fonte.
static NSString *ZPPadraoDoCava(void) {
    NSString *caminho = [[NSBundle mainBundle] pathForResource:@"cava" ofType:@""];
    return caminho.length ? [@"^" stringByAppendingString:caminho] : @"^cava( |$)";
}

/// Corre o pgrep ou o pkill com o padrão do cava; devolve o código de saída
/// (no pgrep, 0 é «há pelo menos um»).
static int ZPPgrepDoCava(NSString *programa, NSArray<NSString *> *antes) {
    NSTask *t = [[NSTask alloc] init];
    t.executableURL = [NSURL fileURLWithPath:programa];
    t.arguments = [antes arrayByAddingObjectsFromArray:@[@"-f", ZPPadraoDoCava()]];
    t.standardOutput = [NSFileHandle fileHandleWithNullDevice];
    t.standardError = [NSFileHandle fileHandleWithNullDevice];
    if (![t launchAndReturnError:NULL]) return -1;
    [t waitUntilExit];
    return t.terminationStatus;
}

static BOOL ZPHaCava(void) { return ZPPgrepDoCava(@"/usr/bin/pgrep", @[]) == 0; }

- (void)manageCava {
    // Os cava de execuções anteriores (o Xcode pára a app com SIGKILL, e o cava
    // fica) saem, e lança-se sempre um novo. Antes, o pgrep corria logo a
    // seguir ao pkill, ainda via o antigo a morrer, concluía «já está a
    // correr» e não lançava nenhum: o histograma ficava vazio até à primeira
    // verificação de saúde, 30 s depois (visto a 2026-11-16: app às 09:12:07,
    // cava às 09:12:38).
    if (ZPHaCava()) {
        ZPPgrepDoCava(@"/usr/bin/pkill", @[]);
        for (int i = 0; i < 20 && ZPHaCava(); ++i) [NSThread sleepForTimeInterval:0.05];
        if (ZPHaCava()) ZPPgrepDoCava(@"/usr/bin/pkill", @[@"-9"]);
    }
    [self startCava];

    // Step 4: Set up periodic health checks
    #ifdef DEBUG
    NSLog(@"Setting up periodic health checks…");
    #endif
    static NSTimer *healthCheckTimer = nil;
    if (healthCheckTimer) {
        [healthCheckTimer invalidate]; // Ensure any existing timer is stopped
    }

    healthCheckTimer = [NSTimer scheduledTimerWithTimeInterval:30.0
                                                        repeats:YES
                                                          block:^(NSTimer * _Nonnull timer) {
        // O pgrep faz fork+exec: corrido no thread principal, bloqueia o runloop
        // uns milissegundos de 30 em 30 segundos, o que se vê como um solavanco
        // periódico no histograma. Vai para uma fila de fundo.
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            #ifdef DEBUG
            NSLog(@"Performing health check for cava…");
            #endif
            BOOL isRunning = ZPHaCava();

            if (!isRunning) {
                #ifdef DEBUG
                NSLog(@"Cava is not running. Restarting…");
                #endif
                [self startCava];
            } else {
                #ifdef DEBUG
                NSLog(@"Cava is running normally.");
                #endif
            }
        });
    }];
}

#pragma mark - Headsets and bs2b:

// Helper method to detect headphones for s2b
- (BOOL)headphonesAreConnected
{
    // 1) Query the list size for all Core Audio devices
    AudioObjectPropertyAddress devicesAddr = (AudioObjectPropertyAddress) {
        .mSelector = kAudioHardwarePropertyDevices,
        .mScope    = kAudioObjectPropertyScopeGlobal,
        .mElement  = kAudioObjectPropertyElementMain
    };

    UInt32 dataSize = 0;
    OSStatus status = AudioObjectGetPropertyDataSize(kAudioObjectSystemObject,
                                                     &devicesAddr,
                                                     0,
                                                     NULL,
                                                     &dataSize);
    if (status != noErr || dataSize == 0) {
        #ifdef DEBUG
        NSLog(@"[bs2b] Failed to get device list size (status = %d).", (int)status);
        #endif
        return NO;
    }

    UInt32 deviceCount = dataSize / sizeof(AudioObjectID);
    AudioObjectID *deviceIDs = (AudioObjectID *)malloc(dataSize);
    if (!deviceIDs) {
        #ifdef DEBUG
        NSLog(@"[bs2b] Failed to allocate memory for %u devices.", (unsigned)deviceCount);
        #endif
        return NO;
    }

    status = AudioObjectGetPropertyData(kAudioObjectSystemObject,
                                        &devicesAddr,
                                        0,
                                        NULL,
                                        &dataSize,
                                        deviceIDs);
    if (status != noErr) {
        #ifdef DEBUG
        NSLog(@"[bs2b] Failed to get device list (status = %d).", (int)status);
        #endif
        free(deviceIDs);
        return NO;
    }

    BOOL foundHeadphones = NO;

    // 2) Iterate over all devices and look for an OUTPUT device
    //    whose name contains our headphones substring
    for (UInt32 i = 0; i < deviceCount; ++i) {
        AudioObjectID devID = deviceIDs[i];

        // 2a) Check if this device actually has output channels
        UInt32 streamsSize = 0;
        AudioObjectPropertyAddress streamAddr = (AudioObjectPropertyAddress) {
            .mSelector = kAudioDevicePropertyStreamConfiguration,
            .mScope    = kAudioDevicePropertyScopeOutput,
            .mElement  = kAudioObjectPropertyElementMain
        };

        status = AudioObjectGetPropertyDataSize(devID,
                                                &streamAddr,
                                                0,
                                                NULL,
                                                &streamsSize);
        if (status != noErr || streamsSize == 0) {
            // No output or error: skip this device
            continue;
        }

        AudioBufferList *bufferList = (AudioBufferList *)malloc(streamsSize);
        if (!bufferList) {
            continue;
        }

        status = AudioObjectGetPropertyData(devID,
                                            &streamAddr,
                                            0,
                                            NULL,
                                            &streamsSize,
                                            bufferList);
        if (status != noErr) {
            free(bufferList);
            continue;
        }

        UInt32 totalOutputChannels = 0;
        for (UInt32 b = 0; b < bufferList->mNumberBuffers; ++b) {
            totalOutputChannels += bufferList->mBuffers[b].mNumberChannels;
        }
        free(bufferList);

        if (totalOutputChannels < 2) {
            // Not enough output channels to be interesting for stereo phones
            continue;
        }

        // 2b) Get the device's output name
        CFStringRef nameRef = NULL;
        UInt32 nameSize = sizeof(nameRef);
        AudioObjectPropertyAddress nameAddr = (AudioObjectPropertyAddress) {
            .mSelector = kAudioDevicePropertyDeviceNameCFString,
            .mScope    = kAudioDevicePropertyScopeOutput,
            .mElement  = kAudioObjectPropertyElementMain
        };

        status = AudioObjectGetPropertyData(devID,
                                            &nameAddr,
                                            0,
                                            NULL,
                                            &nameSize,
                                            &nameRef);
        if (status != noErr || !nameRef) {
            continue;
        }

        NSString *deviceName = CFBridgingRelease(nameRef);

        // 2c) Check if the name contains our headphones substring
        NSRange range = [deviceName rangeOfString:kBS2BHeadphonesNameSubstring
                                          options:NSCaseInsensitiveSearch];
        if (range.location != NSNotFound) {
            foundHeadphones = YES;
            #ifdef DEBUG
            NSLog(@"[bs2b] Found headphones output device: %@", deviceName);
            #endif
            break;
        }
    }

    free(deviceIDs);

    #ifdef DEBUG
    if (!foundHeadphones) {
        NSLog(@"[bs2b] No headphones output device containing \"%@\" found.",
              kBS2BHeadphonesNameSubstring);
    }
    #endif

    return foundHeadphones;
}

// Actualiza o bs2b_bridge em função do estado dos auscultadores
// Versão que não sabe a saída: varre e delega. Fica para quem chama de fora do
// temporizador (o observador de mudança de dispositivo, o arranque).
- (void)updateBs2bForHeadphonesConnected:(BOOL)connected
{
    [self updateBs2bForHeadphonesConnected:connected output:[self bs2bPreferredOutputDeviceName]];
}

- (void)updateBs2bForHeadphonesConnected:(BOOL)connected output:(NSString *)nomeSaida
{
    #if ENABLE_BS2B_BRIDGE
    // Borda ascendente: ligar a cavilha acende o processamento, que é o
    // comportamento de sempre; a partir daí o utilizador desliga-o à mão.
    if (connected && !self.bs2bLastHeadphonesConnected) {
        #ifdef DEBUG
        NSLog(@"[bs2b] Auscultadores ligados.");
        #endif
        self.bs2bUserEnabled = YES;
    }

    // Borda descendente. A ponte NÃO pára: passa a levar o som às colunas, em
    // passagem limpa. Pará-la seria ficar sem som nenhum — com a saída do
    // macOS no BlackHole, é ela o único caminho até um altifalante.
    if (!connected && self.bs2bLastHeadphonesConnected) {
        #ifdef DEBUG
        NSLog(@"[bs2b] Auscultadores desligados.");
        #endif
        self.bs2bUserEnabled = NO;
    }

    self.bs2bLastHeadphonesConnected = connected;
    [self updateBs2bToggleButtonAppearance];
    [self applyBs2bConfigurationWithOutput:nomeSaida];
    #endif
}

// Nome EXACTO do dispositivo CoreAudio para onde a ponte deve tocar: os
// auscultadores se estiverem na cavilha, senão a saída integrada. O CamillaDSP
// não faz correspondência por substring, daí devolver-se o nome tal e qual.
// Devolve nil se não houver saída nenhuma utilizável.
- (NSString *)bs2bPreferredOutputDeviceName
{
    AudioObjectPropertyAddress devicesAddr = (AudioObjectPropertyAddress) {
        .mSelector = kAudioHardwarePropertyDevices,
        .mScope    = kAudioObjectPropertyScopeGlobal,
        .mElement  = kAudioObjectPropertyElementMain
    };

    UInt32 dataSize = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &devicesAddr, 0, NULL, &dataSize) != noErr
        || dataSize == 0) {
        return nil;
    }

    AudioObjectID *deviceIDs = (AudioObjectID *)malloc(dataSize);
    if (!deviceIDs) {
        return nil;
    }
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &devicesAddr, 0, NULL, &dataSize, deviceIDs) != noErr) {
        free(deviceIDs);
        return nil;
    }

    UInt32 deviceCount = dataSize / sizeof(AudioObjectID);
    NSString *auscultadores = nil;
    NSString *integrada = nil;

    for (UInt32 i = 0; i < deviceCount && !auscultadores; ++i) {
        AudioObjectID devID = deviceIDs[i];

        // Tem saída estéreo?
        UInt32 streamsSize = 0;
        AudioObjectPropertyAddress streamAddr = (AudioObjectPropertyAddress) {
            .mSelector = kAudioDevicePropertyStreamConfiguration,
            .mScope    = kAudioDevicePropertyScopeOutput,
            .mElement  = kAudioObjectPropertyElementMain
        };
        if (AudioObjectGetPropertyDataSize(devID, &streamAddr, 0, NULL, &streamsSize) != noErr || streamsSize == 0) {
            continue;
        }
        AudioBufferList *bufferList = (AudioBufferList *)malloc(streamsSize);
        if (!bufferList) {
            continue;
        }
        if (AudioObjectGetPropertyData(devID, &streamAddr, 0, NULL, &streamsSize, bufferList) != noErr) {
            free(bufferList);
            continue;
        }
        UInt32 canais = 0;
        for (UInt32 b = 0; b < bufferList->mNumberBuffers; ++b) {
            canais += bufferList->mBuffers[b].mNumberChannels;
        }
        free(bufferList);
        if (canais < 2) {
            continue;
        }

        // Nome
        CFStringRef nameRef = NULL;
        UInt32 nameSize = sizeof(nameRef);
        AudioObjectPropertyAddress nameAddr = (AudioObjectPropertyAddress) {
            .mSelector = kAudioDevicePropertyDeviceNameCFString,
            .mScope    = kAudioDevicePropertyScopeOutput,
            .mElement  = kAudioObjectPropertyElementMain
        };
        if (AudioObjectGetPropertyData(devID, &nameAddr, 0, NULL, &nameSize, &nameRef) != noErr || !nameRef) {
            continue;
        }
        NSString *nome = CFBridgingRelease(nameRef);

        if ([nome rangeOfString:kBS2BHeadphonesNameSubstring options:NSCaseInsensitiveSearch].location != NSNotFound) {
            auscultadores = nome;
            continue;
        }

        // Saída integrada: escolhida pelo tipo de ligação, não pelo nome, que
        // muda com o idioma do sistema e com o modelo da máquina. O BlackHole é
        // virtual e os agregados são agregados, portanto ficam de fora.
        if (!integrada) {
            UInt32 transporte = 0;
            UInt32 transporteSize = sizeof(transporte);
            AudioObjectPropertyAddress transporteAddr = (AudioObjectPropertyAddress) {
                .mSelector = kAudioDevicePropertyTransportType,
                .mScope    = kAudioObjectPropertyScopeGlobal,
                .mElement  = kAudioObjectPropertyElementMain
            };
            if (AudioObjectGetPropertyData(devID, &transporteAddr, 0, NULL, &transporteSize, &transporte) == noErr
                && transporte == kAudioDeviceTransportTypeBuiltIn) {
                integrada = nome;
            }
        }
    }

    free(deviceIDs);

    // Sem registo aqui: isto é chamado uma vez por segundo pelo temporizador,
    // e o que interessa saber fica no registo de quem lança a ponte.
    return auscultadores ?: integrada;
}

// A ponte só faz sentido enquanto a saída do sistema for o BlackHole: é dela
// que captura. Se o utilizador puser a saída directamente nas colunas ou nuns
// auscultadores, o som já lá vai ter sozinho e a ponte só serviria para
// capturar silêncio e prender um dispositivo.
- (BOOL)systemOutputIsBlackHole
{
    AudioObjectPropertyAddress addr = (AudioObjectPropertyAddress) {
        .mSelector = kAudioHardwarePropertyDefaultOutputDevice,
        .mScope    = kAudioObjectPropertyScopeGlobal,
        .mElement  = kAudioObjectPropertyElementMain
    };

    AudioObjectID devID = kAudioObjectUnknown;
    UInt32 size = sizeof(devID);
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, &size, &devID) != noErr
        || devID == kAudioObjectUnknown) {
        return NO;
    }

    CFStringRef nameRef = NULL;
    UInt32 nameSize = sizeof(nameRef);
    AudioObjectPropertyAddress nameAddr = (AudioObjectPropertyAddress) {
        .mSelector = kAudioDevicePropertyDeviceNameCFString,
        .mScope    = kAudioObjectPropertyScopeGlobal,
        .mElement  = kAudioObjectPropertyElementMain
    };
    if (AudioObjectGetPropertyData(devID, &nameAddr, 0, NULL, &nameSize, &nameRef) != noErr || !nameRef) {
        return NO;
    }

    NSString *nome = CFBridgingRelease(nameRef);
    return [nome rangeOfString:@"BlackHole" options:NSCaseInsensitiveSearch].location != NSNotFound;
}

// Ponto único que põe a ponte de acordo com o estado do mundo. Lança-a, pára-a
// ou relança-a com outra configuração, e só o faz se alguma coisa mudou.
- (void)applyBs2bConfiguration
{
    [self applyBs2bConfigurationWithOutput:[self bs2bPreferredOutputDeviceName]];
}

- (void)applyBs2bConfigurationWithOutput:(NSString *)saida
{
    #if ENABLE_BS2B_BRIDGE
    // Reentrância: este método pára e relança processos, e enquanto o faz não
    // pode ser chamado outra vez — senão a segunda chamada vê um estado a meio
    // e lança uma ponte a mais, que fica órfã. Acontecia mesmo: o temporizador
    // de um segundo entrava pelo meio (ver -stopBs2bIfRunning).
    if (self.bs2bAplicando) {
        return;
    }
    self.bs2bAplicando = YES;

    if (![self systemOutputIsBlackHole]) {
        if (self.bs2bTask && self.bs2bTask.isRunning) {
            #ifdef DEBUG
            NSLog(@"[bs2b] A saída do sistema deixou de ser o BlackHole; a parar a ponte.");
            #endif
            [self stopBs2bIfRunning];
        }
        self.bs2bAplicando = NO;
        return;
    }

    if (!saida) {
        #ifdef DEBUG
        NSLog(@"[bs2b] Sem saída utilizável; a ponte não corre.");
        #endif
        [self stopBs2bIfRunning];
        self.bs2bAplicando = NO;
        return;
    }

    BOOL comAuscultadores =
        [saida rangeOfString:kBS2BHeadphonesNameSubstring options:NSCaseInsensitiveSearch].location != NSNotFound;

    // Colunas OU AirPlay, nunca os dois. Auscultadores com AirPlay pode, porque
    // os auscultadores tiram-se da cabeça; as colunas não se desligam, e a
    // transmissão essa desliga-se aqui mesmo, no tocaTintas.
    //
    // O indicador de transmissão é o próprio objecto: o -isStreaming do
    // controlador nunca chega a ser posto a YES em lado nenhum.
    if (!comAuscultadores && self.airPlayStreamer != nil) {
        if (self.bs2bTask && self.bs2bTask.isRunning) {
            #ifdef DEBUG
            NSLog(@"[bs2b] AirPlay a transmitir e sem auscultadores; a calar as colunas.");
            #endif
            [self stopBs2bIfRunning];
        }
        self.bs2bAplicando = NO;
        return;
    }

    // Processar só com auscultadores: o crossfeed modela a cabeça e a
    // equalização é a dos MDR-7506. Nas colunas a ponte é apenas um fio.
    BOOL processar = comAuscultadores && self.bs2bUserEnabled;

    if (self.bs2bTask && self.bs2bTask.isRunning
        && [self.bs2bRunningOutputName isEqualToString:saida]
        && [self.bs2bRunningProfile isEqualToString:ZPCurrentBS2BProfile()]
        && [self.bs2bRunningEq isEqualToString:ZPCurrentBS2BEq()]
        && self.bs2bRunningProcessing == processar
        && self.bs2bRunningVolume == self.atenuacaoNaPonte) {
        self.bs2bAplicando = NO;
        return;   // já está como deve estar
    }

    [self stopBs2bIfRunning];
    [self startBs2bWithOutputDevice:saida processing:processar];
    self.bs2bAplicando = NO;
    #endif
}

// Repõe o aspecto do botão a partir do bs2bUserEnabled. Símbolo SF sem borda,
// o mesmo molde do botão de AirPlay desta janela: desenha-se sempre. O radio
// sem etiqueta que aqui estava antes não pintava nada aos 16 px.
// Três estados: sem auscultadores nada acontece; com auscultadores, o círculo
// azul é o processamento ligado e o mesmo círculo em branco é a passagem limpa.
//
//   auscultadores fora        -> auscultadores cinzentos, sem círculo
//   dentro, CamillaDSP activo -> círculo cheio azul
//   dentro, CamillaDSP parado -> o mesmo círculo cheio, branco
//
// «Parado» quer dizer sem crossfeed nem equalização — a ponte continua a
// correr, porque é ela que leva o som do BlackHole aos auscultadores.
- (void)updateBs2bToggleButtonAppearance
{
    NSButton *botao = self.bs2bToggleButton;
    if (!botao) {
        return;
    }

    BOOL comAuscultadores = self.bs2bLastHeadphonesConnected;
    BOOL processar = comAuscultadores && self.bs2bUserEnabled;

    NSString *nomeSimbolo;
    NSColor *cor;
    NSString *dica;

    if (!comAuscultadores) {
        nomeSimbolo = @"headphones";
        cor  = [NSColor secondaryLabelColor];
        dica = @"Sem auriculares na cavilha. O filtro só se liga com eles.";
    } else if (processar) {
        nomeSimbolo = @"headphones.circle.fill";
        cor  = [NSColor controlAccentColor];
        dica = @"Filtro de áudio ligado (crossfeed e equalização). Carregar para desligar.";
    } else {
        // O mesmo símbolo cheio do estado azul, só que branco: o que distingue
        // os dois estados é a cor, não o desenho. A variante sem «.fill» dava
        // uma circunferência vazia, que se lê como outra coisa.
        nomeSimbolo = @"headphones.circle.fill";
        cor  = [NSColor whiteColor];
        dica = @"Filtro de áudio desligado; o som passa sem tratamento. Carregar para ligar.";
    }

    NSImage *icone = [NSImage imageWithSystemSymbolName:nomeSimbolo
                                accessibilityDescription:@"Filtro de áudio"];
    if (icone) {
        NSImageSymbolConfiguration *config =
            [NSImageSymbolConfiguration configurationWithPointSize:15
                                                            weight:NSFontWeightRegular];
        icone = [icone imageWithSymbolConfiguration:config];
        [icone setTemplate:YES];
        botao.image = icone;
        botao.imagePosition = NSImageOnly;
        botao.title = @"";
    } else {
        // Sem símbolo não ficamos com um botão invisível: cai-se no texto.
        botao.image = nil;
        botao.imagePosition = NSNoImage;
        botao.title = processar ? @"◉" : @"◎";
    }

    botao.contentTintColor = cor;
    botao.toolTip = dica;
}

// Clique no botão: liga ou desliga o processamento. Não pára a ponte.
- (void)toggleBs2bFilter:(id)sender
{
    #if ENABLE_BS2B_BRIDGE
    // Sem auscultadores não há nada para alternar: o crossfeed e a equalização
    // são para eles. Apita e fica tudo na mesma.
    if (![self headphonesAreConnected]) {
        NSBeep();
        self.bs2bUserEnabled = NO;
        [self updateBs2bToggleButtonAppearance];
        return;
    }

    self.bs2bUserEnabled = !self.bs2bUserEnabled;

    #ifdef DEBUG
    NSLog(@"[bs2b] Processamento %@ pelo utilizador.", self.bs2bUserEnabled ? @"ligado" : @"desligado");
    #endif

    [self updateBs2bToggleButtonAppearance];
    // Relança a ponte com o outro perfil. Há um corte de som de uma fracção de
    // segundo: o CamillaDSP não troca de configuração sem reabrir os
    // dispositivos, e não vale a pena montar-lhe o canal de controlo por isto.
    [self applyBs2bConfiguration];
    #else
    self.bs2bUserEnabled = NO;
    [self updateBs2bToggleButtonAppearance];
    #endif
}

- (void)setupBs2bHeadphoneMonitoring
{
    #if ENABLE_BS2B_BRIDGE
    // Mudar a normalização nas preferências reenvia o ganho de imediato.
    __weak typeof(self) weakSelfNorm = self;
    [[NSNotificationCenter defaultCenter] addObserverForName:kAirPlayNormalizationChangedNotification
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(NSNotification *nota) {
        [weakSelfNorm pushReplayGainToStreamer];
    }];

    // Mudar a equalização nas preferências relança a ponte com ela.
    __weak typeof(self) weakSelfEq = self;
    [[NSNotificationCenter defaultCenter] addObserverForName:kBS2BEqChangedNotification
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(NSNotification *nota) {
        [weakSelfEq applyBs2bConfiguration];
    }];

    // Mudar o perfil nas preferências relança a ponte com ele.
    __weak typeof(self) weakSelfPerfil = self;
    [[NSNotificationCenter defaultCenter] addObserverForName:kBS2BProfileChangedNotification
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(NSNotification *nota) {
        [weakSelfPerfil applyBs2bConfiguration];
    }];

    AudioObjectPropertyAddress addr = (AudioObjectPropertyAddress) {
        .mSelector = kAudioHardwarePropertyDefaultOutputDevice,
        .mScope    = kAudioObjectPropertyScopeGlobal,
        .mElement  = kAudioObjectPropertyElementMain
    };

    __weak typeof(self) weakSelf = self;

    AudioObjectAddPropertyListenerBlock(kAudioObjectSystemObject,
                                        &addr,
                                        dispatch_get_main_queue(),
                                        ^(UInt32 inNumberAddresses,
                                          const AudioObjectPropertyAddress *inAddresses) {

        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;

        #ifdef DEBUG
        NSLog(@"[bs2b] Default output device changed.");
        #endif

        BOOL connected = [strongSelf headphonesAreConnected];
        [strongSelf updateBs2bForHeadphonesConnected:connected];
        [strongSelf acertarMotorASaida];
    });

    // Estado inicial (app arranca já com phones ligados?)
    BOOL connected = [self headphonesAreConnected];
    self.bs2bLastHeadphonesConnected = !connected;  // força tratamento como "borda"
    [self updateBs2bForHeadphonesConnected:connected];
    #endif
}

- (void)teardownBs2bHeadphoneMonitoring
{
    #if ENABLE_BS2B_BRIDGE
    AudioObjectPropertyAddress addr = (AudioObjectPropertyAddress) {
        .mSelector = kAudioHardwarePropertyDefaultOutputDevice,
        .mScope    = kAudioObjectPropertyScopeGlobal,
        .mElement  = kAudioObjectPropertyElementMain
    };

    AudioObjectRemovePropertyListenerBlock(kAudioObjectSystemObject,
                                           &addr,
                                           dispatch_get_main_queue(),
                                           ^(UInt32 inNumberAddresses,
                                             const AudioObjectPropertyAddress *inAddresses) {
                                               // Block must match; in prática o runtime trata disto.
                                           });
    #endif
}

- (void)pollBs2bHeadphones
{
    #if ENABLE_BS2B_BRIDGE
    // UMA varredura de dispositivos por sondagem, e o resultado serve para as
    // duas perguntas: há auscultadores? e para onde deve a ponte tocar?
    //
    // Isto não é micro-optimização. Cada varredura consulta o HAL quatro vezes
    // por dispositivo, e há aqui nove dispositivos (três deles agregados).
    // Estava a correr três varreduras por segundo — a de -headphonesAreConnected,
    // a de -bs2bPreferredOutputDeviceName e a de novo dentro do apply — na
    // thread principal, contra o mesmo coreaudiod de que dependem o camilladsp
    // e a captura do AirPlay. São cerca de 180 consultas por segundo em vez de 60.
    NSString *saida = [self bs2bPreferredOutputDeviceName];
    BOOL connected = (saida != nil) &&
        [saida rangeOfString:kBS2BHeadphonesNameSubstring options:NSCaseInsensitiveSearch].location != NSNotFound;

    [self updateBs2bForHeadphonesConnected:connected output:saida];
    #endif

    // Fora do #if de propósito: o atraso do histograma não depende da ponte, e
    // a sondagem de um segundo é a cadência certa — o raop_play escreve os
    // tempos uma vez por segundo, não há resolução mais fina para aproveitar.
    [self actualizarAtrasoDoHistograma];
}

// Quanto tem o histograma de se atrasar para coincidir com o que se está mesmo
// a ouvir.
//
// Com auscultadores na cavilha ouve-se o som local, sem atraso nenhum, e nesse
// caso o histograma tem de acertar com esse — mesmo que o AirPlay esteja a
// transmitir ao mesmo tempo, que é caso permitido (as colunas é que não, ver
// -applyBs2bConfiguration). Sem auscultadores, o que se ouve é o aparelho
// AirPlay, e aí o histograma atrasa-se o que o ZPAirPlayStreamer medir.
//
// Zero de `remoteAudioLag` significa «não sei», e não «estão sincronizados»:
// por isso a pergunta é feita ao `raopClockIsRunning` primeiro.
- (void)actualizarAtrasoDoHistograma {
    double atraso = 0.0;

    ZPAirPlayStreamer *streamer = self.airPlayStreamer;
    if (streamer && !self.bs2bLastHeadphonesConnected && streamer.raopClockIsRunning) {
        atraso = streamer.remoteAudioLag;
    }

    if (!(atraso > 0.0)) atraso = 0.0;                                  // NaN incluído
    if (atraso > kZPAtrasoMaximoDoHistograma) atraso = kZPAtrasoMaximoDoHistograma;

    atomic_store(&gAtrasoDoHistograma, atraso);
}

// Mata pontes bs2b deixadas por execuções anteriores.
//
// O Xcode pára a app com SIGKILL: o -applicationWillTerminate nunca corre e o
// -stopBs2bIfRunning nunca chega a matar a ponte. Cada ciclo de correr-e-parar
// deixa uma viva, e como cada uma toca para o dispositivo que lhe foi dado no
// arranque, ficam várias a tocar em paralelo — foi assim que ligar os
// auscultadores deixou de calar as colunas: havia duas órfãs a tocar para elas.
//
// O guarda que já existia no -startBs2bWithOutputDevice: só conhece a bs2bTask
// desta instância, portanto não as via.
//
// Só mata o executável que vem dentro deste pacote, e o camilladsp só quando a
// sua configuração é uma das nossas (/tmp/bs2b_camilla_*) — o binário é do
// utilizador e pode estar a servir outra coisa.
- (void)matarPontesOrfas {
    NSString *ponte = [[NSBundle mainBundle] pathForResource:@"bs2b_bridge" ofType:nil];
    if (!ponte) return;

    NSMutableArray<NSNumber *> *orfaos = [NSMutableArray array];
    for (NSString *padrao in @[ponte, @"camilladsp .*/tmp/bs2b_camilla_"]) {
        NSTask *pgrep = [[NSTask alloc] init];
        pgrep.launchPath = @"/usr/bin/pgrep";
        pgrep.arguments = @[@"-f", padrao];
        NSPipe *tubo = [NSPipe pipe];
        pgrep.standardOutput = tubo;
        pgrep.standardError = [NSFileHandle fileHandleWithNullDevice];
        @try {
            [pgrep launch];
            NSData *saida = [tubo.fileHandleForReading readDataToEndOfFile];
            [pgrep waitUntilExit];
            NSString *texto = [[NSString alloc] initWithData:saida encoding:NSUTF8StringEncoding];
            for (NSString *linha in [texto componentsSeparatedByString:@"\n"]) {
                pid_t pid = (pid_t)linha.integerValue;
                if (pid > 0 && pid != getpid()) [orfaos addObject:@(pid)];
            }
        } @catch (NSException *e) {
            #ifdef DEBUG
            NSLog(@"[bs2b] Não consegui procurar pontes órfãs: %@", e.reason);
            #endif
        }
    }

    if (orfaos.count == 0) return;

    #ifdef DEBUG
    NSLog(@"[bs2b] %lu processo(s) de execuções anteriores ainda vivo(s); a terminá-lo(s).",
          (unsigned long)orfaos.count);
    #endif

    for (NSNumber *pid in orfaos) kill(pid.intValue, SIGTERM);
    for (int i = 0; i < 10; i++) {
        BOOL algum = NO;
        for (NSNumber *pid in orfaos) if (kill(pid.intValue, 0) == 0) { algum = YES; break; }
        if (!algum) break;
        [NSThread sleepForTimeInterval:0.05];
    }
    for (NSNumber *pid in orfaos) if (kill(pid.intValue, 0) == 0) kill(pid.intValue, SIGKILL);
}

- (void)startBs2bHeadphoneAutoStart
{
    #if ENABLE_BS2B_BRIDGE
    // Restos de execuções anteriores primeiro; ver -matarPontesOrfas.
    [self matarPontesOrfas];

    if (self.bs2bHeadphonePollTimer) {
        return; // já está activo
    }

    // Estado inicial forçado via poll
    self.bs2bLastHeadphonesConnected = NO;
    [self pollBs2bHeadphones];

    self.bs2bHeadphonePollTimer =
        [NSTimer scheduledTimerWithTimeInterval:1.0
                                         target:self
                                       selector:@selector(pollBs2bHeadphones)
                                       userInfo:nil
                                        repeats:YES];
    #endif
}

- (void)stopBs2bHeadphoneAutoStart
{
    #if ENABLE_BS2B_BRIDGE
    [self.bs2bHeadphonePollTimer invalidate];
    self.bs2bHeadphonePollTimer = nil;
    #endif
}

// Mantido para os sítios que ligam a ponte à reprodução (mudar de faixa,
// carregar em tocar): hoje é só um pedido para pôr tudo de acordo.
- (void)startBs2bIfNeeded {
    [self applyBs2bConfiguration];
}

- (void)startBs2bWithOutputDevice:(NSString *)nomeSaida processing:(BOOL)processar {
    #if ENABLE_BS2B_BRIDGE
    if (self.bs2bTask && self.bs2bTask.isRunning) {
        NSLog(@"[bs2b] ARRANQUE recusado: já há uma ponte viva (pid %d).",
              self.bs2bTask.processIdentifier);
        return;
    }

    NSString *bridgePath = [[NSBundle mainBundle] pathForResource:@"bs2b_bridge" ofType:nil];
    if (!bridgePath) {
        #ifdef DEBUG
        NSLog(@"[bs2b] bs2b_bridge not found in app bundle.");
        #endif
        return;
    }

    NSTask *task = [[NSTask alloc] init];
    task.launchPath = bridgePath;

    // --saida: o destino é sempre dito de fora, porque muda com a cavilha.
    // Note-se que «desligado» não pára a ponte: ela continua a ser o caminho do
    // som. São três casos, não dois:
    //
    //   auscultadores, tratamento ligado  -> crossfeed e equalização
    //   auscultadores, tratamento parado  -> --sem-processamento: passagem
    //       limpa, mas atenuada nos mesmos 7,33 dB que o crossfeed e o «preamp»
    //       da equalização lhe tirariam. O botão passa a comparar o efeito e
    //       não o volume, que é o que engana o ouvido.
    //   colunas                           -> --perfil nenhum: passagem limpa a
    //       0 dB. Aqui não há nada com que igualar o nível.
    BOOL comAuscultadores =
        [nomeSaida rangeOfString:kBS2BHeadphonesNameSubstring options:NSCaseInsensitiveSearch].location != NSNotFound;

    // O perfil e a equalização vêm das preferências. A equalização é vazia
    // (nenhuma), "builtin" (a dos MDR-7506) ou o caminho de um ParametricEQ.txt.
    NSString *perfil = ZPCurrentBS2BProfile();
    NSString *eq     = ZPCurrentBS2BEq();

    NSArray<NSString *> * (^argumentosEq)(void) = ^NSArray<NSString *> *{
        if ([eq isEqualToString:@"builtin"]) return @[@"--eq"];
        if (eq.length > 0)                   return @[@"--eq", eq];
        return @[];
    };

    NSMutableArray<NSString *> *argumentos = [@[@"--saida", nomeSaida] mutableCopy];

    // Dois interruptores escondidos, sem interface, para experimentar com os
    // estalidos de arranque sem recompilar. Nenhum mexe em nada por omissão:
    //
    //   defaults write JPSdA.tocaTintas bs2bSemAjusteRelogio -bool YES
    //   defaults write JPSdA.tocaTintas bs2bNivelAlvo -int 3072
    //
    // O primeiro desliga a correcção de deriva entre relógios; o segundo dá
    // folga ao tampão (tem de ser >= chunksize, que são 1024 tramas).
    NSUserDefaults *prefs = [NSUserDefaults standardUserDefaults];

    // Terceiro interruptor escondido: um caminho de ficheiro onde despejar o
    // que a ponte e o CamillaDSP escrevem. Com ele, tira-se também o
    // --silencioso, e o CamillaDSP sobe de «error» para «warn» — que é o nível
    // onde ele diz «buffer underrun» e «clipping detected».
    //
    //   defaults write JPSdA.tocaTintas bs2bRegisto -string /tmp/bs2b.log
    //
    NSString *caminhoRegisto = [prefs stringForKey:@"bs2bRegisto"];

    if ([prefs boolForKey:@"bs2bSemAjusteRelogio"]) {
        [argumentos addObject:@"--sem-ajuste-relogio"];
    }
    NSInteger nivelAlvo = [prefs integerForKey:@"bs2bNivelAlvo"];
    if (nivelAlvo > 0) {
        [argumentos addObjectsFromArray:@[@"--nivel-alvo", [NSString stringWithFormat:@"%ld", (long)nivelAlvo]]];
    }
    if (processar) {
        [argumentos addObjectsFromArray:@[@"--perfil", perfil]];
        [argumentos addObjectsFromArray:argumentosEq()];
    } else if (comAuscultadores) {
        // A equalização vai na mesma, para o --sem-processamento poder contar
        // com o «preamp» dela ao igualar o nível.
        [argumentos addObjectsFromArray:@[@"--perfil", perfil]];
        [argumentos addObjectsFromArray:argumentosEq()];
        [argumentos addObject:@"--sem-processamento"];
    } else {
        [argumentos addObjectsFromArray:@[@"--perfil", @"nenhum"]];
    }
    // A gravar, o que o cursor do BlackHole atenuava passa para aqui (ver
    // -passarOVolumeDoBlackHoleParaAPonte).
    double volume = self.atenuacaoNaPonte;
    if (volume < 0.0) {
        [argumentos addObject:[NSString stringWithFormat:@"--volume=%.2f", volume]];
    }
    if (!caminhoRegisto.length) {
        [argumentos addObject:@"--silencioso"];
    }
    task.arguments = argumentos;

    // Para onde vai o que a ponte escreve. Isto NÃO pode ser um NSPipe que
    // ninguém leia: o cano tem 64 KB, e quando enche o processo do outro lado
    // BLOQUEIA na escrita — com o CamillaDSP, bloquear é ficar sem áudio.
    // Sem registo pedido, vai tudo para o dispositivo nulo.
    NSFileHandle *destinoRegisto = [NSFileHandle fileHandleWithNullDevice];
    if (caminhoRegisto.length) {
        // Criar só se não existir: truncar a cada relançamento apagava
        // precisamente o que interessa ler.
        if (![[NSFileManager defaultManager] fileExistsAtPath:caminhoRegisto]) {
            [[NSFileManager defaultManager] createFileAtPath:caminhoRegisto contents:nil attributes:nil];
        }
        NSFileHandle *f = [NSFileHandle fileHandleForWritingAtPath:caminhoRegisto];
        if (f) {
            [f seekToEndOfFile];
            destinoRegisto = f;
        }
    }
    task.standardOutput = destinoRegisto;
    task.standardError  = destinoRegisto;

    __weak typeof(self) weakSelf = self;
    task.terminationHandler = ^(NSTask *finishedTask) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (weakSelf.bs2bTask == finishedTask) {
                weakSelf.bs2bTask = nil;
                weakSelf.bs2bRunningOutputName = nil;
            }
            #ifdef DEBUG
            NSLog(@"[bs2b] bs2b_bridge terminated (exitStatus=%d).",
                  finishedTask.terminationStatus);
            #endif
        });
    };

    @try {
        [task launch];
        self.bs2bTask = task;
        self.bs2bRunningOutputName = nomeSaida;
        self.bs2bRunningProfile = perfil;
        self.bs2bRunningEq = eq;
        self.bs2bRunningProcessing = processar;
        self.bs2bRunningVolume = volume;
        NSLog(@"[bs2b] ARRANQUE pid %d: perfil «%@», eq «%@», processamento %@, saída «%@».",
              task.processIdentifier, perfil, eq.length ? eq.lastPathComponent : @"nenhuma",
              processar ? @"ligado" : @"desligado", nomeSaida);
    } @catch (NSException *exception) {
        #ifdef DEBUG
        NSLog(@"[bs2b] Failed to launch bs2b_bridge: %@", exception);
        #endif
        self.bs2bTask = nil;
        self.bs2bRunningOutputName = nil;
    }
    #endif
}

- (void)stopBs2bIfRunning {
        #if ENABLE_BS2B_BRIDGE
    NSLog(@"[bs2b] PARAGEM pedida: task=%@ pid=%d aRcorrer=%d",
          self.bs2bTask ? @"sim" : @"NIL",
          self.bs2bTask ? self.bs2bTask.processIdentifier : -1,
          self.bs2bTask ? self.bs2bTask.isRunning : -1);

    if (self.bs2bTask && self.bs2bTask.isRunning) {
        NSTask *aMorrer = self.bs2bTask;
        [aMorrer terminate];

        // Esperar SEM bombear o run loop.
        //
        // O -waitUntilExit do NSTask não bloqueia: corre o run loop enquanto
        // espera. Isso deixava entrar aqui pelo meio o temporizador de um
        // segundo, que chamava outra vez o -applyBs2bConfiguration, via um
        // -stopBs2bIfRunning aninhado — e no fim ficavam duas pontes vivas por
        // cada mudança de perfil, uma delas órfã. Medido no registo: duas
        // paragens do mesmo pid com 6 ms de intervalo.
        //
        // Esperamos na mesma, porque o CamillaDSP pede acesso exclusivo ao
        // dispositivo e o seguinte falharia se o anterior ainda o tivesse. Mas
        // esperamos a dormir, não a correr o run loop, e com um tecto.
        for (int i = 0; i < 60 && aMorrer.isRunning; ++i) {
            usleep(10 * 1000);
        }
        if (aMorrer.isRunning) {
            NSLog(@"[bs2b] A ponte pid %d não morreu em 600 ms.", aMorrer.processIdentifier);
        }
    }
    self.bs2bTask = nil;
    self.bs2bRunningOutputName = nil;
    self.bs2bRunningProfile = nil;
    self.bs2bRunningEq = nil;
            #endif
}

#pragma mark - Recent Menu and Documents:

- (void)setupOpenRecentMenu {
    // Get the recent documents URLs from NSDocumentController
    NSArray<NSURL *> *recentDocumentsURLs = [[NSDocumentController sharedDocumentController] recentDocumentURLs];

    // Create a new menu for recent documents
    NSMenu *recentDocumentsMenu = [[NSMenu alloc] initWithTitle:@"Open Recent"];

    for (NSURL *documentURL in recentDocumentsURLs) {
        NSString *documentTitle = [documentURL lastPathComponent];
        NSMenuItem *menuItem = [[NSMenuItem alloc] initWithTitle:documentTitle
                                                          action:@selector(openRecentDocument:)
                                                   keyEquivalent:@""];
        [menuItem setRepresentedObject:documentURL];
        [recentDocumentsMenu addItem:menuItem];
    }

    // Set the submenu of the 'Open Recent' menu item
    [self.openRecentMenuItem setSubmenu:recentDocumentsMenu];
}

- (void)openRecentDocument:(NSMenuItem *)menuItem {
    NSURL *documentURL = [menuItem representedObject];
    
    // Ensure documentURL is not nil
    if (documentURL) {
        [[NSDocumentController sharedDocumentController] openDocumentWithContentsOfURL:documentURL
                                                                               display:YES
                                                                     completionHandler:^(NSDocument * _Nullable document, BOOL documentWasAlreadyOpen, NSError * _Nullable error) {
            if (error) {
                // Handle the error, e.g., show an alert to the user
                NSAlert *alert = [[NSAlert alloc] init];
                alert.messageText = @"Unable to Open Document";
                alert.informativeText = [NSString stringWithFormat:@"An error occurred while opening the document: %@", error.localizedDescription];
                [alert addButtonWithTitle:@"OK"];
                [alert runModal];
            } else {
                // Optionally perform additional actions if needed
                #ifdef DEBUG
                NSLog(@"Document opened successfully.");
                #endif
            }
        }];
    } else {
        // Handle the case where the documentURL is nil
        #ifdef DEBUG
        NSLog(@"Error: documentURL is nil.");
        #endif
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"Unable to Open Document";
        alert.informativeText = @"The selected document could not be opened because the file URL is invalid.";
        [alert addButtonWithTitle:@"OK"];
        [alert runModal];
    }
}

- (void)applicationDidFinishLaunching:(NSNotification *)aNotification {
    // Access the Application menu (first menu item in the main menu)
    NSMenu *appMenu = [[[NSApplication sharedApplication] mainMenu] itemAtIndex:0].submenu;
    
    // Find the About menu item within the Application menu
    NSMenuItem *aboutMenuItem = [appMenu itemWithTitle:@"About"];
    
    if (aboutMenuItem) {
        [aboutMenuItem setAction:@selector(showCustomAboutPanel:)];
        [aboutMenuItem setTarget:self];
        [aboutMenuItem setEnabled:YES];
    }
    [self initializeAirPlaySettings];
    [self startBs2bHeadphoneAutoStart];
    [self setupBs2bHeadphoneMonitoring];
    [self configurarAgoraATocar];
    // Para o clique no aviso das faixas do Música abrir a janela delas.
    [UNUserNotificationCenter currentNotificationCenter].delegate = self;
    [self comecarASincronizarComOMusica];
    [self porOLeitorNoMenuJanela];
}

// Fechar a janela do leitor não fecha a app (a gravação e a ponte seguem), mas
// uma janela fechada sai do menu Janela, e numa app sem documentos o AppKit não
// faz nada ao clique no ícone da Dock: fechada por engano, o leitor só voltava
// relançando a app (2026-11, a meio de uma gravação). Voltam as duas vias.
- (void)porOLeitorNoMenuJanela {
    self.janelaDoLeitor = self.view.window;
    NSMenu *janela = NSApp.windowsMenu;
    if (!janela || [janela indexOfItemWithTarget:self andAction:@selector(mostrarOLeitor:)] >= 0) return;
    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:NSLocalizedString(@"menu_show_player", @"Leitor")
                                                  action:@selector(mostrarOLeitor:)
                                           keyEquivalent:@"0"];
    item.target = self;
    [janela addItem:[NSMenuItem separatorItem]];
    [janela addItem:item];
}

- (IBAction)mostrarOLeitor:(id)sender {
    NSWindow *janela = self.view.window ?: self.janelaDoLeitor;
    [janela makeKeyAndOrderFront:sender];
    [NSApp activate];
}

// O clique no ícone da Dock (e o «reopen» do AppleScript) sem janelas à vista.
- (BOOL)applicationShouldHandleReopen:(NSApplication *)sender hasVisibleWindows:(BOOL)flag {
    if (!flag) [self mostrarOLeitor:sender];
    return YES;
}

- (NSString *)localizedVersionStringWithVersion:(NSString *)version {
    NSString *localizedString = NSLocalizedStringFromTable(@"Version %@ is installed.", @"Localizable", @"Version label with version number");
    return [NSString stringWithFormat:localizedString, version];
}

- (IBAction)showCustomAboutPanel:(id)sender {
    if (!self.aboutPanel) {
        NSRect windowFrame = NSMakeRect(0, 0, 250, 300);  // Updated window width to 250, height remains 300
        self.aboutPanel = [[NSPanel alloc] initWithContentRect:windowFrame
                                                     styleMask:(NSWindowStyleMaskTitled |
                                                                NSWindowStyleMaskClosable)
                                                       backing:NSBackingStoreBuffered
                                                         defer:NO];
        NSString *localizedTitle = NSLocalizedStringFromTable(@"About tocaTintas", @"Localizable", @"Window title for the About panel");
        [self.aboutPanel setTitle:localizedTitle];
        [self.aboutPanel center];
        self.aboutPanel.delegate = self; // Set delegate

        // Calculate the center of the window
        CGFloat panelHeight = NSHeight(windowFrame);
        CGFloat totalContentHeight = 300; // Approximate total height of content

        CGFloat yOffset = (panelHeight - totalContentHeight) / 2;

        // 1. App Icon (Centered)
        NSImageView *iconView = [[NSImageView alloc] initWithFrame:NSMakeRect(75, yOffset + 180, 100, 100)]; // Adjusted x-position for smaller width
        NSImage *appIcon = [NSImage imageNamed:NSImageNameApplicationIcon];
        [iconView setImage:appIcon];
        [iconView setImageScaling:NSImageScaleProportionallyUpOrDown];
        [[self.aboutPanel contentView] addSubview:iconView];

        // 2. App Name (Centered)
        NSTextField *appNameLabel = [[NSTextField alloc] initWithFrame:NSMakeRect(0, yOffset + 150, 250, 20)]; // Toda a largura, para caber o commit
        // Commit do Git gravado no Info.plist pela fase de script da compilação
        NSString *commit = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"ZPCommitGit"];
        [appNameLabel setBezeled:NO];
        [appNameLabel setDrawsBackground:NO];
        [appNameLabel setEditable:NO];
        [appNameLabel setSelectable:NO];
        [appNameLabel setFont:[NSFont boldSystemFontOfSize:16]];
        [appNameLabel setAlignment:NSTextAlignmentCenter];
        NSMutableParagraphStyle *centrado = [[NSMutableParagraphStyle alloc] init];
        centrado.alignment = NSTextAlignmentCenter;
        NSMutableAttributedString *nome = [[NSMutableAttributedString alloc] initWithString:@"tocaTintas" attributes:@{NSFontAttributeName: [NSFont boldSystemFontOfSize:16], NSParagraphStyleAttributeName: centrado, NSForegroundColorAttributeName: NSColor.labelColor}];
        if (commit.length) {
            // O commit em letra normal e mais pequena, a seguir ao nome em negrito
            [nome appendAttributedString:[[NSAttributedString alloc] initWithString:[NSString stringWithFormat:@" (%@)", commit] attributes:@{NSFontAttributeName: [NSFont systemFontOfSize:12], NSParagraphStyleAttributeName: centrado, NSForegroundColorAttributeName: NSColor.labelColor}]];
        }
        [appNameLabel setAttributedStringValue:nome];
        [[self.aboutPanel contentView] addSubview:appNameLabel];

        // 3. Version (Centered)
        NSTextField *versionLabel = [[NSTextField alloc] initWithFrame:NSMakeRect(25, yOffset + 120, 200, 20)]; // Adjusted x-position for smaller width
        
        // Localize the version string
        NSString *version = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
        NSString *localizedVersion = [self localizedVersionStringWithVersion:version];
        [versionLabel setStringValue:localizedVersion];
        
        [versionLabel setBezeled:NO];
        [versionLabel setDrawsBackground:NO];
        [versionLabel setEditable:NO];
        [versionLabel setSelectable:NO];
        [versionLabel setFont:[NSFont systemFontOfSize:10]];
        [versionLabel setAlignment:NSTextAlignmentCenter];
        [[self.aboutPanel contentView] addSubview:versionLabel];

        // 4. Copyright / Credits (Centered)
        NSTextField *creditsLabel = [[NSTextField alloc] initWithFrame:NSMakeRect(0, yOffset + 50, 250, 60)]; // Adjusted width to match the window size
        [creditsLabel setStringValue:@"© 2027 Zé Pedro do Amaral"];
        [creditsLabel setBezeled:NO];
        [creditsLabel setDrawsBackground:NO];
        [creditsLabel setEditable:NO];
        [creditsLabel setSelectable:NO];
        [creditsLabel setAlignment:NSTextAlignmentCenter];
        [creditsLabel setFont:[NSFont systemFontOfSize:12]];
        [[self.aboutPanel contentView] addSubview:creditsLabel];

        // 5. Close Button (Centered)
        NSButton *closeButton = [[NSButton alloc] initWithFrame:NSMakeRect(75, yOffset + 20, 100, 30)]; // Adjusted x-position for smaller width

        // Localize the button title
        NSString *localizedCloseTitle = NSLocalizedStringFromTable(@"Close", @"Localizable", @"Close button label");
        [closeButton setTitle:localizedCloseTitle];
        [closeButton setButtonType:NSButtonTypeMomentaryPushIn];
        [closeButton setBezelStyle:NSBezelStyleRounded];
        [closeButton setTarget:self];
        [closeButton setAction:@selector(closeAboutPanel:)];
        [[self.aboutPanel contentView] addSubview:closeButton];
    }

    // Show the About panel
    [self.aboutPanel makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES]; // Bring the app to the foreground
}

- (void)closeAboutPanel:(id)sender {
    [self.aboutPanel orderOut:nil]; // Order the panel out, keeping it in memory
}

- (void)viewDidAppear {
    [super viewDidAppear];

    // Log the current responder chain to check if the ZPPrincipal is in the chain
    NSResponder *responder = [self.view.window firstResponder];
    while (responder) {
        #ifdef DEBUG
        NSLog(@"Responder: %@", responder);
        #endif
        responder = [responder nextResponder];
    }
}

// Avisos da gravação: o Música fechado, falta de permissão, a saída que não é
// a dos AirPods, o seguimento da cabeça. Uma folha sobre a janela, sem
// interromper nada — a gravação, se arrancou, continua.
- (void)avisoDaGravacao:(NSNotification *)nota {
    NSAlert *alerta = [[NSAlert alloc] init];
    alerta.messageText = nota.userInfo[@"titulo"] ?: @"";
    alerta.informativeText = nota.userInfo[@"texto"] ?: @"";
    [alerta addButtonWithTitle:NSLocalizedString(@"rec_warning_ok", @"Fechar o aviso da gravação")];

    NSWindow *janela = self.view.window;
    if (janela && !janela.attachedSheet) {
        [alerta beginSheetModalForWindow:janela completionHandler:nil];
    } else if (!janela) {
        [alerta runModal];
    }
}

- (void)avisarQueExigeEmparelhamento:(NSString *)nome {
    NSAlert *alerta = [[NSAlert alloc] init];
    alerta.messageText = [NSString stringWithFormat:
        NSLocalizedString(@"airplay_pairing_required_title", @"«X» exige emparelhamento"), nome ?: @""];
    alerta.informativeText = NSLocalizedString(@"airplay_pairing_required_text", @"Como emparelhar");
    [alerta addButtonWithTitle:NSLocalizedString(@"airplay_pairing_required_open", @"Abrir as preferências do emparelhamento")];
    [alerta addButtonWithTitle:NSLocalizedString(@"airplay_pairing_required_later", @"Agora não")];

    __weak typeof(self) fraco = self;
    void (^resposta)(NSModalResponse) = ^(NSModalResponse r) {
        if (r != NSAlertFirstButtonReturn) return;
        [fraco openPreferences:nil];
        [fraco.preferencesWindowController mostrarSeparador:@"emparelhar"];
    };

    NSWindow *janela = self.view.window;
    if (janela) {
        [alerta beginSheetModalForWindow:janela completionHandler:resposta];
    } else {
        resposta([alerta runModal]);
    }
}

/// Depois de um emparelhamento: se o aparelho emparelhado é o que está
/// seleccionado, reabre-se a sessão, como no ⌘+clique. O streamer ficou parado
/// mas vivo quando o aparelho recusou, e a selecção também ficou, portanto
/// basta voltar a arrancá-lo.
- (void)retomarDepoisDeEmparelhar:(NSString *)identificador {
    if (!self.airPlayStreamer || identificador.length == 0 || !self.selectedDeviceName) return;

    ZPAparelhoAirPlay *aparelho = [self.airPlayManager dispositivoComNome:self.selectedDeviceName];
    if (![aparelho.identificador isEqualToString:identificador]) return;

    #ifdef DEBUG
    NSLog(@"[AirPlay] «%@» acabou de ser emparelhado; a retomar a transmissão.", self.selectedDeviceName);
    #endif
    [self.airPlayStreamer stopStreaming];
    [self.airPlayStreamer startStreaming];
    [self applyBs2bConfiguration];
}

- (IBAction)openPreferences:(id)sender {
    // Check if the preferences window is already open or created
    if (!self.preferencesWindowController) {
        // Load the Preferences window from the storyboard
        NSStoryboard *storyboard = [NSStoryboard storyboardWithName:@"Main" bundle:nil];
        
        // Instantiate the window controller using the identifier you assigned in the storyboard
        self.preferencesWindowController = [storyboard instantiateControllerWithIdentifier:@"PreferencesWindowController1"];
    }
    
    // Show the Preferences window
    [self.preferencesWindowController showWindow:self];
}

- (void)saveSongsDirectoryPath:(NSString *)path {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setObject:path forKey:@"songsDirectoryPath"];
    [defaults synchronize];  // Save the path to user defaults

    // Debug log to confirm the path is saved correctly
    #ifdef DEBUG
    NSLog(@"Saved songs directory path: %@", path);
    #endif
}

- (NSString *)loadSongsDirectoryPath {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSString *savedPath = [defaults stringForKey:@"songsDirectoryPath"];
    
    // Log to ensure the path is loaded correctly
    #ifdef DEBUG
    NSLog(@"Loaded songs directory path: %@", savedPath);
    #endif
    // If no custom path is set, return the default path
    if (savedPath == nil) {
        savedPath = @"/Users/amaral/Downloads/CDs";  // Default path
    }
    
    return savedPath;
}

- (void)dealloc {
    // O FSEventStream guarda um ponteiro não retido para self; tem de ser parado aqui.
    [self stopWatchingSongsDirectory];

    [[NSNotificationCenter defaultCenter] removeObserver:self
                                                    name:@"SongsDirectoryPathChanged"
                                                  object:nil];
    // Invalidate the refresh timer to stop it from firing after the view controller is deallocated
    //[self.refreshTimer invalidate];
    
    // Remove any observers added by this instance of ZPPrincipal
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

// Method to handle the directory path change notification
- (void)handleDirectoryPathChange:(NSNotification *)notification {
    NSString *newPath = notification.userInfo[@"newPath"];
    #ifdef DEBUG
    NSLog(@"New Path from Notification: %@", newPath);
    #endif

    // Save the new path
    [self saveSongsDirectoryPath:newPath];

    // Preserve the currently playing track's path before updating any state
    NSString *currentTrackPath = nil;
    if (self.currentTrackIndex >= 0) {
        NSURL *currentTrackURL = nil;
        if (self.isShuffleModeActive && self.shuffledTracks.count > self.currentTrackIndex) {
            currentTrackURL = self.shuffledTracks[self.currentTrackIndex];
        } else if (self.audioFiles.count > self.currentTrackIndex) {
            currentTrackURL = self.audioFiles[self.currentTrackIndex];
        }
        if (currentTrackURL) {
            currentTrackPath = [currentTrackURL.path stringByStandardizingPath];
        }
    }

    // Clear cached audio files and modification date
    self.cachedAudioFiles = nil;
    self.directoryModificationDate = nil;
    self.hasCompletedInitialScan = NO;

    // Passar a vigiar a pasta nova
    [self startWatchingSongsDirectory];

    // Exit playlist mode after preserving the current track
    self.isPlaylistModeActive = NO;
    [self largarAListaDoCiclo];
    [self acertarOAleatorioDaEstacao];

    // Reload the audio files from the new directory
    [self loadAudioFiles];  // This will also refresh the combo box

    // Reinitialize shuffled tracks if shuffle mode is active
    if (self.isShuffleModeActive) {
        [self initializeShuffledTrackList];
    }

    // Search for the current track in the new directory. -loadAudioFiles já repõe o
    // índice, mas a baralhação acima cria uma ordem nova, pelo que é preciso voltar
    // a localizar a faixa em reprodução.
    NSInteger newIndex = NSNotFound;
    if (currentTrackPath) {
        NSArray<NSURL *> *searchArray = self.isShuffleModeActive ? self.shuffledTracks : self.audioFiles;
        for (NSInteger i = 0; i < (NSInteger)searchArray.count; i++) {
            NSString *trackPath = [searchArray[i].path stringByStandardizingPath];
            if ([trackPath compare:currentTrackPath options:NSCaseInsensitiveSearch] == NSOrderedSame) {
                newIndex = i;
                break;
            }
        }
    }

    if (newIndex != NSNotFound) {
        // A faixa em reprodução também existe na nova directoria: continua sem
        // interrupção e a faixa seguinte é a que lhe sucede na nova lista.
        self.currentTrackIndex = newIndex;
    } else {
        // A faixa deixou de existir na nova directoria; a reprodução actual não é
        // interrompida, mas a lista recomeça do princípio.
        self.currentTrackIndex = 0;
    }

    #ifdef DEBUG
    NSLog(@"Directory changed: current track %@ (index %ld)",
          (newIndex != NSNotFound) ? @"preserved" : @"not found in the new directory",
          (long)self.currentTrackIndex);
    #endif

    // Update combo box selection
    dispatch_async(dispatch_get_main_queue(), ^{
        [self createComboBox];
        [self.songComboBox selectItemAtIndex:[self comboBoxIndexForCurrentTrack]];
    });
    // Optionally start playback from the first track
    //if (self.audioFiles.count > 0) {
        //[self playAudio];
    //}

    // Um CD no leitor foi identificado contra a biblioteca antiga: volta a
    // procurar-se na nova. O índice muda de raiz, portanto é refeito.
    if (self.cdVolumeURL) {
        [self identificarCD:self.cdVolumeURL perguntar:NO];
    }
}

- (void)validatePlaylistFiles {
    NSMutableArray<NSURL *> *validFiles = [NSMutableArray array];
    for (NSURL *fileURL in self.audioFiles) {
        // Uma linha do Música não é um ficheiro: fica sempre.
        if (ZPPidDaLinha(fileURL) || [[NSFileManager defaultManager] fileExistsAtPath:fileURL.path]) {
            [validFiles addObject:fileURL];
        } else {
            #ifdef DEBUG
            NSLog(@"File not found: %@", fileURL.path);
            #endif
        }
    }

    if (validFiles.count == 0) {
        // All files have been removed, exit playlist mode
        self.audioFiles = @[];
        // Pela porta do costume, para que a lista baralhada e o índice fiquem a
        // contar posições na biblioteca e não na lista que desapareceu.
        [self exitPlaylistMode];
    } else if (validFiles.count < self.audioFiles.count) {
        // Some files have been removed
        BOOL eraEstacao = [self haEstacaoCorrente];
        self.audioFiles = [validFiles copy];
        if (eraEstacao) self.estacaoCorrente = self.audioFiles;   // a estação continua a sê-lo sem os ficheiros que desapareceram
        // Adjust currentTrackIndex if necessary
        if (self.currentTrackIndex >= (NSInteger)self.audioFiles.count) {
            self.currentTrackIndex = (NSInteger)self.audioFiles.count - 1;
        }
    }
}

#pragma mark - Play count

// Segundos de audição a partir dos quais uma faixa conta como tocada.
static const NSTimeInterval kPlayCountThreshold = 5.0;

// Play count methods
// New method to handle play count increment after the timer fires
- (void)handlePlayCountIncrement:(NSTimer *)timer {
    NSString *trackPath = (NSString *)timer.userInfo;

    self.playCountTimer = nil;
    self.playCountDeadline = nil;

    // Só conta se a faixa acompanhada ainda for esta (não se avançou entretanto) e
    // se esta reprodução ainda não tiver sido contada.
    if (![trackPath isKindOfClass:[NSString class]] ||
        ![trackPath isEqualToString:self.playCountTrackPath] ||
        self.playCountAlreadyCounted) {
        #ifdef DEBUG
        NSLog(@"Contagem ignorada para %@ (faixa acompanhada: %@, já contada: %d)",
              trackPath, self.playCountTrackPath, self.playCountAlreadyCounted);
        #endif
        return;
    }

    self.playCountAlreadyCounted = YES;
    self.playCountRemaining = 0.0;

    // Increment the play count and update the label for the original track URL
    [self incrementPlayCountForTrack:[NSURL fileURLWithPath:trackPath]];
}

static void ZPLembrar(NSString *gesto, NSString *faixa, NSString *_Nullable lista, double parte);   // definido em «O génio»
static NSURL *ZPPastaDoGenio(void);
static NSURL *ZPVectorizar(void);
static NSString *ZPChaveDaLinha(NSURL *url);

// Counting playback times
- (void)incrementPlayCountForTrack:(NSURL *)trackURL {
    NSURL *originalTrackURL = self.shuffledToOriginalMap[trackURL] ?: trackURL;
    NSString *trackPath = originalTrackURL.path;

    // Conta na música, não no ficheiro. Normalmente a chave já se sabe: começou
    // a ser resolvida quando a faixa começou a tocar.
    NSURL *volumeDoCD = [self caminhoEhDoCD:trackPath] ? self.cdVolumeURL : nil;
    NSDate *quando = [NSDate date];
    if (!volumeDoCD) ZPLembrar(@"tocou", ZPChaveDaLinha(originalTrackURL), self.listaNome, -1);
    [self resolverChaveDeContagemPara:trackPath depois:^(NSString *chave) {
        // Uma música da fonoteca conta na base, uma linha por audição; as outras,
        // no contagens.json.
        NSString *uuid = ZPUUIDDaChave(chave);

        // Um ficheiro dentro da fonoteca sem FONOTECA_ID está à espera do
        // registo (um álbum acabado de lá pôr e logo tocado): a audição espera
        // por ele, com a hora de agora, em vez de ir para o contagens.json. O
        // «Gemini» do Tomorrow’s Harvest perdeu-se assim a 2026-12-01, tocado
        // 6 s antes de o registo acabar (e o «Blue Bell Knoll» a 2026-11-08).
        if (!uuid && !volumeDoCD && [self caminhoNaFonoteca:trackPath]) {
            if (!self.audicoesPorRegistar) self.audicoesPorRegistar = [NSMutableArray array];
            [self.audicoesPorRegistar addObject:@{ @"caminho": trackPath, @"chave": chave, @"quando": quando }];
            [self refreshPlayCountLabel];
            return;
        }

        self.trackPlayCounts[chave] = @(self.trackPlayCounts[chave].integerValue + 1);
        if (uuid) {
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                NSString *cddb = volumeDoCD ? ZPIdentificadorFreedbDoCD(volumeDoCD, NULL) : nil;
                if (![self registarAudicaoNaFonoteca:uuid doCD:volumeDoCD != nil cddb:cddb
                                             caminho:volumeDoCD ? nil : trackPath quando:nil]) {
                    NSLog(@"[Fonoteca] A audição de %@ não ficou registada.", trackPath);
                }
            });
        }

        // Save play count changes
        [self saveTrackPlayCounts];

        // Always update the play count label, even if repeat is toggled off
        [self refreshPlayCountLabel];

        // Update the “Now Playing” webpage with the new tally
        dispatch_async(ZPFilaDaPaginaATocar(), ^{
            [self generateNowPlayingPage];
        });
    }];
}

// A chave da faixa, se já se souber: a que a identificação do CD deu ou a que
// ficou guardada. Thread principal.
- (nullable NSString *)chaveDeContagemConhecidaPara:(NSString *)caminho {
    if (caminho.length == 0) return nil;
    return self.cdFaixas[caminho][@"chave"] ?: self.chavesDeContagem[caminho];
}

- (BOOL)caminhoEhDoCD:(NSString *)caminho {
    return self.cdVolumeURL && [caminho hasPrefix:[self.cdVolumeURL.path stringByAppendingString:@"/"]];
}

// Resolve a chave — lendo as etiquetas fora do thread principal, se ainda não se
// souber — e chama o bloco no thread principal. Uma faixa de CD sem identificação
// (ainda) conta pelo disco e pelo número; se a identificação chegar depois, a
// chave dela passa à frente.
- (void)resolverChaveDeContagemPara:(NSString *)caminho depois:(nullable void (^)(NSString *chave))depois {
    if (caminho.length == 0) return;
    NSString *conhecida = [self chaveDeContagemConhecidaPara:caminho];
    if (conhecida) {
        if (depois) depois(conhecida);
        return;
    }
    NSURL *volumeDoCD = [self caminhoEhDoCD:caminho] ? self.cdVolumeURL : nil;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSURL *url = [NSURL fileURLWithPath:caminho];
        NSString *chave = nil, *antiga = nil;
        if (volumeDoCD) {
            // O disco e a faixa dão o UUID na fonoteca — que o cria, se o disco
            // for novo; sem base, contam pelo disco e pelo número.
            NSInteger total = 0, n = ZPNumeroDaFaixaDoCD(url);
            NSString *cddb = ZPIdentificadorFreedbDoCD(volumeDoCD, &total);
            NSString *uuid = [self musicaDaFaixa:n doCD:cddb faixas:total uuidDoFlac:nil titulo:nil artista:nil album:nil
                                           extra:ZPExtraDaFaixaParaFonoteca(ZPDadosDoDiscoParaFonoteca(volumeDoCD), n, nil)];
            chave = ZPChaveDaFonoteca(uuid) ?: ZPChaveDeContagemDoCD(cddb, n);
        } else {
            chave = ZPChaveDeContagemDoFicheiro(url, &antiga);
        }
        // A contagem de uma música da fonoteca vem da base. Sem base, fica a
        // chave das etiquetas, a do contagens.json.
        NSNumber *contagem = nil;
        if (ZPUUIDDaChave(chave)) {
            contagem = [self contagemNaFonoteca:ZPUUIDDaChave(chave)];
            if (!contagem && !volumeDoCD) chave = antiga;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            NSString *resolvida = chave ?: caminho;
            if (contagem) self.trackPlayCounts[resolvida] = contagem;
            self.chavesDeContagem[caminho] = resolvida;
            if (depois) depois([self chaveDeContagemConhecidaPara:caminho] ?: resolvida);
        });
    });
}

// Ponto de entrada usado por quem inicia reprodução. Não força uma contagem nova:
// se for a mesma faixa que já está a ser acompanhada, trata-se de uma retoma.
- (void)schedulePlayCountIncrementForTrack:(NSURL *)trackURL {
    [self beginPlayCountTrackingForTrack:trackURL forceNewPlayback:NO];
}

// Inicia — ou retoma — o acompanhamento da contagem de uma faixa.
//
// forceNewPlayback: YES quando a mesma faixa recomeça de facto do início (modo de
// repetição depois de terminar), e por isso deve poder voltar a contar. NO nos
// restantes casos: se a faixa acompanhada não mudou, isto é uma retoma e o estado
// existente é preservado — nem se volta a contar, nem se reinicia o prazo.
- (void)beginPlayCountTrackingForTrack:(NSURL *)trackURL forceNewPlayback:(BOOL)forceNewPlayback {
    // Uma linha «musica:» não é ficheiro: quem a conta é o Música, e a audição
    // chega à fonoteca pelo caminho das faixas da biblioteca dele.
    if (ZPPidDaLinha(trackURL)) return;
    self.saltosSeguidos = 0;   // toca um ficheiro: acabou a série de saltos
    NSURL *originalTrackURL = self.shuffledToOriginalMap[trackURL] ?: trackURL;
    NSString *trackPath = originalTrackURL.path;
    if (trackPath.length == 0) {
        return;
    }

    dispatch_block_t beginBlock = ^{
        if (!forceNewPlayback && [self.playCountTrackPath isEqualToString:trackPath]) {
            // Mesma faixa: retoma. Se o prazo ainda não tinha terminado, continua
            // de onde ficou; se já contou, não conta outra vez.
            #ifdef DEBUG
            NSLog(@"Retoma de %@ — contagem mantida (já contada: %d, faltam %.1f s)",
                  trackPath.lastPathComponent, self.playCountAlreadyCounted, self.playCountRemaining);
            #endif
            [self resumePlayCountTracking];

            // Repor o rótulo: quem chamou pode tê-lo limpado ao reiniciar a
            // reprodução, e esta faixa já tem a contagem feita.
            [self refreshPlayCountLabel];
            return;
        }

        // Faixa nova (ou reprodução genuinamente nova): começar do zero.
        [self resetPlayCountTracking];
        self.playCountTrackPath = trackPath;
        // A chave fica pronta antes de o prazo terminar.
        [self resolverChaveDeContagemPara:trackPath depois:nil];
        self.playCountRemaining = kPlayCountThreshold;
        [self resumePlayCountTracking];

        // Faixa nova ainda não contada: o rótulo fica vazio até o prazo terminar.
        [self refreshPlayCountLabel];
    };

    // Guarantee the timer is always created on the main thread
    if ([NSThread isMainThread]) {
        beginBlock();
    } else {
        dispatch_async(dispatch_get_main_queue(), beginBlock);
    }
}

// Suspende a contagem decrescente sem perder o estado: o prazo é de audição, não
// de relógio, por isso uma pausa longa não pode fazer a faixa contar sozinha.
- (void)suspendPlayCountTracking {
    if (!self.playCountTimer) {
        return;
    }

    // Mínimo positivo: um prazo já esgotado tem de contar assim que se retomar, e
    // não pode ser confundido com "estado por iniciar" em -resumePlayCountTracking.
    self.playCountRemaining = MAX(0.01, self.playCountDeadline.timeIntervalSinceNow);
    [self.playCountTimer invalidate];
    self.playCountTimer = nil;
    self.playCountDeadline = nil;
}

// Volta a armar o temporizador com o tempo que faltava.
- (void)resumePlayCountTracking {
    if (self.playCountTimer || self.playCountAlreadyCounted || self.playCountTrackPath.length == 0) {
        return;
    }

    NSTimeInterval remaining = self.playCountRemaining > 0.0 ? self.playCountRemaining : kPlayCountThreshold;
    self.playCountDeadline = [NSDate dateWithTimeIntervalSinceNow:remaining];
    self.playCountTimer = [NSTimer scheduledTimerWithTimeInterval:remaining
                                                           target:self
                                                         selector:@selector(handlePlayCountIncrement:)
                                                         userInfo:self.playCountTrackPath
                                                          repeats:NO];
}

// Esquece a faixa acompanhada. A reprodução seguinte, mesmo que seja da mesma
// faixa, passa a ser uma reprodução nova e volta a poder contar.
- (void)resetPlayCountTracking {
    [self.playCountTimer invalidate];
    self.playCountTimer = nil;
    self.playCountDeadline = nil;
    self.playCountTrackPath = nil;
    self.playCountAlreadyCounted = NO;
    self.playCountRemaining = kPlayCountThreshold;
}

// O rótulo é sempre derivado do estado do acompanhamento: mostra a contagem da
// faixa acompanhada, e só depois de esta reprodução já ter contado.
//
// Por ser derivado, pode ser chamado em qualquer altura — ao pausar, ao retomar, ao
// reiniciar o descodificador — sem apagar o que já lá estava. É isso que garante
// que o texto, uma vez visível, se mantém enquanto a faixa estiver carregada:
// antes, cada sítio limpava o rótulo à mão com um dispatch_async, e essas limpezas
// chegavam a correr *depois* de o texto ter sido reposto, deixando-o vazio.
- (void)refreshPlayCountLabel {
    dispatch_block_t updateBlock = ^{
        NSString *trackPath = self.playCountTrackPath;

        // Sem faixa acompanhada, ou reprodução ainda por contar: nada a mostrar.
        if (trackPath.length == 0 || !self.playCountAlreadyCounted) {
            [self.playCountLabel setStringValue:@""];
            return;
        }

        // Ler a contagem no momento de a mostrar, e não uma cópia tirada antes.
        // Depois de contar, a chave já se sabe; se não, resolve-se e volta-se cá.
        NSString *chave = [self chaveDeContagemConhecidaPara:trackPath];
        if (!chave) {
            [self resolverChaveDeContagemPara:trackPath depois:^(NSString *c) { [self refreshPlayCountLabel]; }];
            return;
        }
        NSNumber *playCount = self.trackPlayCounts[chave];
        NSUInteger aEsperar = 0;
        for (NSDictionary *a in self.audicoesPorRegistar) if ([a[@"caminho"] isEqualToString:trackPath]) ++aEsperar;
        if (aEsperar) playCount = @(playCount.integerValue + (NSInteger)aEsperar);

        if (!playCount || playCount.integerValue <= 0) {
            [self.playCountLabel setStringValue:@""];
        } else if (playCount.integerValue == 1) {
            [self.playCountLabel setStringValue:NSLocalizedString(@"Played 1 time", @"Play count label when played at least once")];
        } else {
            [self.playCountLabel setStringValue:[NSString stringWithFormat:NSLocalizedString(@"Played %@ times", @"Play count label when played more than once"), playCount]];
        }
    };

    if ([NSThread isMainThread]) {
        updateBlock();
    } else {
        dispatch_async(dispatch_get_main_queue(), updateBlock);
    }
}

// init e viewDidLoad chamam ambos; só a primeira vez carrega.
- (void)loadTrackPlayCounts {
    if (self.trackPlayCounts) return;
    self.chavesDeContagem = [NSMutableDictionary dictionary];
    self.filaDaFonoteca = dispatch_queue_create("tocaTintas.fonoteca", DISPATCH_QUEUE_SERIAL);

    NSData *data = [NSData dataWithContentsOfFile:[self ficheiroDasContagens]];
    NSDictionary *guardado = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
    NSDictionary *contagens = [guardado isKindOfClass:[NSDictionary class]] ? guardado[@"contagens"] : nil;
    self.trackPlayCounts = [contagens isKindOfClass:[NSDictionary class]] ? [contagens mutableCopy] : [NSMutableDictionary dictionary];
}

- (void)saveTrackPlayCounts {
    NSString *filePath = [self ficheiroDasContagens];
    // As músicas da fonoteca contam na base, não aqui.
    NSMutableDictionary *contagens = [NSMutableDictionary dictionary];
    [self.trackPlayCounts enumerateKeysAndObjectsUsingBlock:^(NSString *chave, NSNumber *n, BOOL *parar) {
        if (!ZPUUIDDaChave(chave)) contagens[chave] = n;
    }];
    NSDictionary *guardar = @{ @"versao": @1, @"contagens": contagens };
    NSError *error = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:guardar
                                                   options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys
                                                     error:&error];
    if (error) {
        NSLog(@"[Contagens] Não foi possível serializar: %@", error.localizedDescription);
    } else if (![data writeToFile:filePath atomically:YES]) {
        NSLog(@"[Contagens] Não foi possível gravar %@", filePath);
    }
}

#pragma mark - Fonoteca: contagens pelo UUID da música

// A base da fonoteca (CDs/.fonoteca.sqlite) é mantida pelo verificar_md5V.sh
// e pelo fonoteca.py: cada música tem um UUID, o mesmo na etiqueta FONOTECA_ID
// dos ficheiros e na faixa do CD de onde veio (tabelas discos e faixas_cd). Aqui
// só se acrescenta: audições, e os discos tocados antes de serem ripados.
// Todo o acesso passa pela filaDaFonoteca; os métodos chamam-se de fora dela e
// fora do thread principal (o disco da fonoteca pode estar a dormir).

// Abre a base na primeira vez que for precisa. Se não existir, tenta-se de novo
// da vez seguinte — o disco pode ainda não estar montado. Na fila.
- (BOOL)abrirFonoteca {
    if (self.fonoteca) return YES;
    NSString *caminho = [[self loadSongsDirectoryPath] stringByAppendingPathComponent:@".fonoteca.sqlite"];
    if (![[NSFileManager defaultManager] fileExistsAtPath:caminho]) return NO;
    sqlite3 *db = NULL;
    if (sqlite3_open_v2(caminho.fileSystemRepresentation, &db, SQLITE_OPEN_READWRITE, NULL) != SQLITE_OK) {
        NSLog(@"[Fonoteca] Não abri %@: %s", caminho, db ? sqlite3_errmsg(db) : "sem memória");
        sqlite3_close(db);
        return NO;
    }
    // O verificar_md5V.sh pode estar a escrever ao mesmo tempo.
    sqlite3_busy_timeout(db, 10000);
    ZPFonotecaExecutar(db, "PRAGMA foreign_keys = ON", nil);
    self.fonoteca = db;
    #ifdef DEBUG
    NSLog(@"[Fonoteca] Base aberta: %@", caminho);
    #endif
    return YES;
}

// O codec dos .m4a, que a extensão não diz: a base guarda «aac» ou «alac» no
// formato. Lê-se fora do thread principal e, se mudou, refaz-se a lista.
- (void)carregarCodecsDaFonoteca {
    dispatch_async(self.filaDaFonoteca, ^{
        if (![self abrirFonoteca]) return;
        NSMutableDictionary<NSString *, NSString *> *codecs = [NSMutableDictionary dictionary];
        sqlite3_stmt *st = NULL;
        if (ZPFonotecaPreparar(self.fonoteca, "SELECT caminho, formato FROM ficheiros"
                               " WHERE caminho IS NOT NULL AND formato IN ('aac', 'alac')", nil, &st)) {
            while (sqlite3_step(st) == SQLITE_ROW) {
                codecs[@((const char *)sqlite3_column_text(st, 0))] = @((const char *)sqlite3_column_text(st, 1));
            }
        }
        sqlite3_finalize(st);
        dispatch_async(dispatch_get_main_queue(), ^{
            if ([codecs isEqualToDictionary:self.codecsDaFonoteca ?: @{}]) return;
            self.codecsDaFonoteca = codecs;
            [self createComboBox];
        });
    });
}

// As reproduções de uma música, pela vista contagens da base: as que vieram do
// contagens.json, as que o Música tinha quando as suas faixas foram ligadas a
// ela, e as audições.
// nil sem base.
- (nullable NSNumber *)contagemNaFonoteca:(NSString *)uuid {
    __block NSNumber *n = nil;
    dispatch_sync(self.filaDaFonoteca, ^{
        if (![self abrirFonoteca]) return;
        n = ZPFonotecaValor(self.fonoteca,
                            "SELECT COALESCE((SELECT n FROM contagens WHERE musica = ?1), 0)", @[uuid]);
    });
    return n;
}

// O extra de musicaDaFaixa: do disco (ZPDadosDoDiscoParaFonoteca) o TOC, o disc
// ID e a duração da faixa n; do MusicBrainz, quando respondeu, a gravação, a
// edição e qual dos discos da caixa.
static NSDictionary *ZPExtraDaFaixaParaFonoteca(NSDictionary *disco, NSInteger n, NSDictionary *internet) {
    NSMutableDictionary *extra = [NSMutableDictionary dictionary];
    if (disco[@"toc"]) extra[@"toc"] = disco[@"toc"];
    if (disco[@"mb_discid"]) extra[@"mb_discid"] = disco[@"mb_discid"];
    if (disco[@"duracoes"][@(n)]) extra[@"duracao"] = disco[@"duracoes"][@(n)];
    NSString *gravacao = internet[@"gravacoes"][[@(n) description]];
    if (gravacao.length) extra[@"mb_gravacao"] = gravacao;
    if ([internet[@"mbid"] length]) {   // o gnudb não tem mbid
        extra[@"mb_lancamento"] = internet[@"mbid"];
        if (internet[@"disco"]) extra[@"disco"] = @([internet[@"disco"] integerValue]);
    }
    return extra;
}

// Uma audição. Se a música ainda não estiver na base (um ficheiro com
// FONOTECA_ID que o verificar_md5V.sh ainda não viu), fica uma linha só com o
// id, que o fonoteca.py completa quando o vir. caminho é o do ficheiro tocado
// (nil num CD): liga a audição à cópia que tocou, se a base a conhecer por esse
// caminho (absoluto e em NFC, como o fonoteca.py o guarda). Se não conhecer —
// a pasta mudou de nome e o registo ainda não passou, por exemplo — e a música
// tiver um só ficheiro, é esse: o que identifica é o UUID, não o caminho. Fora
// da fonoteca, ou ainda por registar, fica NULL, e o fonoteca.py liga-a depois.
- (BOOL)registarAudicaoNaFonoteca:(NSString *)uuid doCD:(BOOL)doCD cddb:(nullable NSString *)cddb
                          caminho:(nullable NSString *)caminho quando:(nullable NSDate *)quando {
    // A hora, se vier (uma audição que esperou pelo registo); senão, agora.
    NSString *hora = quando ? [NSISO8601DateFormatter stringFromDate:quando timeZone:[NSTimeZone timeZoneWithAbbreviation:@"UTC"]
                                                       formatOptions:NSISO8601DateFormatWithInternetDateTime] : nil;
    NSString *caminhoNFC = caminho.stringByStandardizingPath.precomposedStringWithCanonicalMapping;
    __block BOOL ok = NO;
    dispatch_sync(self.filaDaFonoteca, ^{
        if (![self abrirFonoteca]) return;
        sqlite3 *db = self.fonoteca;
        if (!ZPFonotecaExecutar(db, "BEGIN IMMEDIATE", nil)) return;
        ok = ZPFonotecaExecutar(db, "INSERT OR IGNORE INTO musicas (id) VALUES (?1)", @[uuid])
          && ZPFonotecaExecutar(db, "INSERT INTO audicoes (musica, quando, origem, disco, ficheiro)"
                                    " VALUES (?1, COALESCE(?5, strftime('%Y-%m-%dT%H:%M:%SZ', 'now')), ?2,"
                                    " (SELECT fc.disco FROM faixas_cd fc JOIN discos d ON d.id = fc.disco"
                                    "  WHERE fc.musica = ?1 AND d.cddb = ?3 ORDER BY fc.disco LIMIT 1),"
                                    " CASE WHEN ?2 = 'ficheiro' THEN COALESCE("
                                    "  (SELECT f.id FROM ficheiros f WHERE f.caminho = ?4 AND f.musica = ?1),"
                                    "  (SELECT CASE WHEN COUNT(*) = 1 THEN MIN(f.id) END FROM ficheiros f"
                                    "   WHERE f.musica = ?1 AND f.caminho IS NOT NULL)) END)",
                                @[uuid, doCD ? @"cd" : @"ficheiro", cddb ?: [NSNull null],
                                  caminhoNFC ?: [NSNull null], hora ?: [NSNull null]]);
        ZPFonotecaExecutar(db, ok ? "COMMIT" : "ROLLBACK", nil);
    });
    return ok;
}

// O UUID da faixa n de um CD. Um disco ou uma faixa que a base ainda não
// conhece entram agora, com os nomes que houver: um CD tocado antes de ser
// ripado já conta, e o FLAC que vier dele herda o UUID (o fonoteca.py procura-o
// pelo CDDB e pela faixa). uuidDoFlac é o FONOTECA_ID do FLAC correspondente,
// quando a fonoteca tem o álbum — mesmo sem CDDB nas etiquetas, fica a ligação
// ao disco para a vez seguinte. extra traz o que se souber além dos nomes
// (ZPExtraDaFaixaParaFonoteca): o TOC e o disc ID do disco, a duração da faixa,
// os IDs do MusicBrainz; tudo só preenche o que falta. nil sem base ou sem CDDB.
- (nullable NSString *)musicaDaFaixa:(NSInteger)n doCD:(nullable NSString *)cddb faixas:(NSInteger)total
                         uuidDoFlac:(nullable NSString *)uuidDoFlac titulo:(nullable NSString *)titulo
                            artista:(nullable NSString *)artista album:(nullable NSString *)album
                              extra:(nullable NSDictionary *)extra {
    if (cddb.length == 0 || n <= 0) return nil;
    NSString *doFlac = ZPUUIDDaChave(ZPChaveDaFonoteca(uuidDoFlac));
    __block NSString *uuid = nil;
    dispatch_sync(self.filaDaFonoteca, ^{
        if (![self abrirFonoteca]) return;
        sqlite3 *db = self.fonoteca;
        if (!ZPFonotecaExecutar(db, "BEGIN IMMEDIATE", nil)) return;
        BOOL ok = YES;
        id nulo = [NSNull null];
        NSString *toc = extra[@"toc"], *discid = extra[@"mb_discid"];
        // O disco com este TOC; senão um ainda sem TOC, que fica com este; senão
        // qualquer um com o mesmo CDDB (outra prensagem do mesmo álbum, quase
        // sempre: o TOC só desempata quando há mais de um).
        NSNumber *disco = toc ? ZPFonotecaValor(db, "SELECT id FROM discos WHERE cddb = ?1 AND toc = ?2", @[cddb, toc]) : nil;
        if (!disco) disco = ZPFonotecaValor(db, "SELECT id FROM discos WHERE cddb = ?1 ORDER BY toc IS NOT NULL, id LIMIT 1", @[cddb]);
        if (!disco) {
            ok = ZPFonotecaExecutar(db, "INSERT INTO discos (cddb, faixas, toc, mb_discid) VALUES (?1, ?2, ?3, ?4)",
                                    @[cddb, @(total), toc ?: nulo, discid ?: nulo]);
            disco = ok ? @(sqlite3_last_insert_rowid(db)) : nil;
        } else if (toc || discid) {
            ok = ZPFonotecaExecutar(db, "UPDATE discos SET toc = COALESCE(toc, ?2), mb_discid = COALESCE(mb_discid, ?3) WHERE id = ?1",
                                    @[disco, toc ?: nulo, discid ?: nulo]);
        }
        NSString *existente = disco ? ZPFonotecaValor(db, "SELECT musica FROM faixas_cd WHERE disco = ?1 AND faixa = ?2", @[disco, @(n)]) : nil;
        if (ok && disco && !existente) {
            NSString *novo = doFlac ?: [NSUUID UUID].UUIDString.lowercaseString;
            ok = ZPFonotecaExecutar(db, "INSERT OR IGNORE INTO musicas (id, faixa) VALUES (?1, ?2)", @[novo, @(n)])
              && ZPFonotecaExecutar(db, "INSERT INTO faixas_cd (disco, faixa, musica) VALUES (?1, ?2, ?3)", @[disco, @(n), novo]);
            existente = ok ? novo : nil;
        } else if (existente && doFlac && ![existente isEqualToString:doFlac]) {
            NSLog(@"[Fonoteca] O CD %@, faixa %ld, é %@ na base, mas o FLAC diz %@; conta a base.",
                  cddb, (long)n, existente, doFlac);
        }
        // Os nomes e o resto só preenchem o que falta: os do ficheiro, quando
        // houver, mandam.
        if (ok && existente) {
            ok = ZPFonotecaExecutar(db, "UPDATE musicas SET titulo = COALESCE(titulo, ?2), artista = COALESCE(artista, ?3),"
                                        " album = COALESCE(album, ?4), disco = COALESCE(disco, ?5), duracao = COALESCE(duracao, ?6),"
                                        " mb_gravacao = COALESCE(mb_gravacao, ?7), mb_lancamento = COALESCE(mb_lancamento, ?8)"
                                        " WHERE id = ?1",
                                    @[existente, titulo.length ? titulo : nulo, artista.length ? artista : nulo,
                                      album.length ? album : nulo, extra[@"disco"] ?: nulo, extra[@"duracao"] ?: nulo,
                                      extra[@"mb_gravacao"] ?: nulo, extra[@"mb_lancamento"] ?: nulo]);
        }
        ZPFonotecaExecutar(db, ok ? "COMMIT" : "ROLLBACK", nil);
        if (ok) uuid = existente;
    });
    return uuid;
}

// «fonoteca.py ligar-disco <cddb>» (ver a identificação do CD), à espera dele:
// fora do thread principal, que é onde o correrNaFonoteca acaba. Uns 1,5 s;
// no máximo 30. YES se acabou bem.
- (BOOL)ligarDiscoNaFonoteca:(NSString *)cddb {
    if (NSThread.isMainThread || cddb.length == 0) return NO;
    dispatch_semaphore_t acabou = dispatch_semaphore_create(0);
    __block int resultado = -1;
    NSTask *task = [self correrNaFonoteca:@[@"ligar-disco", cddb.lowercaseString] depois:^(int estado) {
        resultado = estado;
        dispatch_semaphore_signal(acabou);
    }];
    if (!task) return NO;
    if (dispatch_semaphore_wait(acabou, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC)) != 0) {
        NSLog(@"[Fonoteca] O ligar-disco %@ não acabou em 30 s: o disco conta como estava.", cddb);
        return NO;
    }
    return resultado == 0;
}

#pragma mark - Listas mistas

// Numa lista (uma M3U8 ou uma estação) pode haver linhas que não são
// ficheiros: «musica:<persistent ID>», uma faixa da biblioteca do Música.
// Dentro do tocaTintas é um URL como os outros, para caber nas mesmas filas:
// musica://<pid>/♫ Artista — Título.musica. A extensão inventada leva-o, em
// todos os sítios que escolhem o leitor pela extensão, ao
// -handleStandardAudioPlayback:, que o entrega ao Música; e o último componente
// dá o nome para a caixa das músicas.
static NSURL *ZPURLDaLinha(NSString *linha) {
    if (![linha.lowercaseString hasPrefix:@"musica:"]) return [NSURL fileURLWithPath:linha];
    NSArray<NSString *> *partes = [linha componentsSeparatedByString:@"\t"];
    NSString *pid = [partes[0] substringFromIndex:7].uppercaseString;
    NSString *nome = partes.count > 1 && partes[1].length ? partes[1] : pid;
    nome = [nome stringByReplacingOccurrencesOfString:@"/" withString:@"∕"];
    NSURLComponents *c = [[NSURLComponents alloc] init];
    c.scheme = @"musica";
    c.host = pid;
    c.path = [NSString stringWithFormat:@"/♫ %@.musica", nome];
    return c.URL ?: [NSURL fileURLWithPath:linha];
}

// O persistent ID, ou nil se o URL for um ficheiro.
static NSString *ZPPidDaLinha(NSURL *url) {
    return [url.scheme isEqualToString:@"musica"] ? url.host.uppercaseString : nil;
}

// O que vai para a M3U8: o caminho, ou o #EXTINF com o nome e a linha «musica:».
static NSString *ZPLinhaDoURL(NSURL *url) {
    NSString *pid = ZPPidDaLinha(url);
    if (!pid) return url.path;
    NSString *nome = url.lastPathComponent.stringByDeletingPathExtension;
    if ([nome hasPrefix:@"♫ "]) nome = [nome substringFromIndex:2];
    return [NSString stringWithFormat:@"#EXTINF:-1,%@\nmusica:%@", nome, pid];
}

// O nome do ficheiro das notas: o persistent ID ou, nas do catálogo fora da
// biblioteca («URL track»), em que ele muda a cada reprodução, um resumo do
// artista, do álbum e do título. O genio.swift faz a mesma conta.
static NSString *ZPNomeDasNotas(NSDictionary *m) {
    if (![m[@"classe"] isEqualToString:@"URL track"]) return [m[@"pid"] uppercaseString];
    NSString *t = [NSString stringWithFormat:@"%@\n%@\n%@", m[@"artista"] ?: @"", m[@"album"] ?: @"", m[@"titulo"] ?: @""];
    NSData *bytes = [t.precomposedStringWithCanonicalMapping.lowercaseString dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char resumo[CC_SHA1_DIGEST_LENGTH];
    CC_SHA1(bytes.bytes, (CC_LONG)bytes.length, resumo);
    NSMutableString *r = [NSMutableString stringWithString:@"catalogo-"];
    for (int k = 0; k < 8; k++) [r appendFormat:@"%02x", resumo[k]];
    return r;
}

// A Joana ouve as faixas do Música enquanto tocam: das que não têm ficheiro só
// há o excerto da loja, que não chega para lhes conhecer a melodia. Tiram-se as
// notas de cada segundo e o som deita-se fora, sem passar pelo disco. Ficam em
// genio/ouvidas/<persistent ID>.notas. Só se ouve do princípio, uma vez por
// faixa, e nunca durante uma gravação. Se o tocaTintas morrer, a entrada do
// ajudante fecha-se e ele sai sozinho.
- (void)ouvirALinhaDoMusica:(NSString *)pid posicao:(double)posicao duracao:(double)duracao {
    if ([self.ouvidoPid isEqualToString:pid]) return;
    [self acabarDeOuvir:NO];
    self.ouvidoPid = pid;
    NSURL *pasta = [ZPPastaDoGenio() URLByAppendingPathComponent:@"ouvidas" isDirectory:YES];
    NSURL *notas = [pasta URLByAppendingPathComponent:[pid stringByAppendingPathExtension:@"notas"]];
    NSURL *vectorizar = ZPVectorizar();
    NSRunningApplication *musica = [NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.apple.Music"].firstObject;
    if (self.isRecording || posicao > 5.0 || duracao < 30.0 || !vectorizar || !musica || [notas checkResourceIsReachableAndReturnError:NULL]) return;
    NSTask *task = [[NSTask alloc] init];
    NSPipe *saida = [NSPipe pipe];
    task.executableURL = vectorizar;
    task.arguments = @[ @"escutar", [NSString stringWithFormat:@"%d", musica.processIdentifier] ];
    task.qualityOfService = NSQualityOfServiceUtility;
    task.standardInput = [NSPipe pipe];
    task.standardOutput = saida;
    task.standardError = [NSFileHandle fileHandleWithNullDevice];
    const double esperados = MIN(duracao - posicao, 300.0);
    task.terminationHandler = ^(NSTask *acabou) {   // 3600 bytes no máximo: cabem no cano
        NSData *d = [saida.fileHandleForReading readDataToEndOfFileAndReturnError:NULL];
        const double ouvidos = d.length / 12.0;
        if (acabou.terminationStatus != 0 || ouvidos < 20.0) return;
        // Andou-se para trás ou para diante na faixa: as notas não são as da música.
        if (fabs(ouvidos - esperados) > MAX(8.0, 0.05 * esperados)) { NSLog(@"[Ouvido] %@: ouvi %.0f s de %.0f, não guardo.", pid, ouvidos, esperados); return; }
        [[NSFileManager defaultManager] createDirectoryAtURL:pasta withIntermediateDirectories:YES attributes:nil error:NULL];
        [d writeToURL:notas options:NSDataWritingAtomic error:NULL];
        NSLog(@"[Ouvido] %@: %.0f s de notas.", pid, ouvidos);
    };
    NSError *erro = nil;
    if (![task launchAndReturnError:&erro]) { NSLog(@"[Ouvido] %@", erro.localizedDescription); return; }
    self.ouvidoTask = task;
}

// O mesmo para o que se põe a tocar no próprio Música. Chama-se antes de
// musicaPosicao e musicaDuracao mudarem: ainda dizem onde ia a faixa anterior.
- (void)ouvirOQueOMusicaToca:(NSDictionary *)m {
    NSString *pid = ZPNomeDasNotas(m);
    const BOOL parado = [m[@"estado"] isEqualToString:@"stopped"] || !m[@"titulo"];
    // A última da fila não dá lugar a outra: o Música volta ao princípio dela e
    // pára («Fado das Mágoas», 2027-01-01). A repetida também volta ao princípio.
    const BOOL noFim = self.musicaDuracao > 0.0 && [self posicaoEstimadaDoMusica] >= self.musicaDuracao - 6.0;
    const BOOL voltou = noFim && [m[@"posicao"] doubleValue] < 6.0;
    if (self.ouvidoPid && (parado || voltou || ![pid isEqualToString:self.ouvidoPid])) [self acabarDeOuvir:noFim];
    if (parado || !pid.length || ![m[@"estado"] isEqualToString:@"playing"]) return;
    [self ouvirALinhaDoMusica:pid posicao:[m[@"posicao"] doubleValue] duracao:[m[@"duracao"] doubleValue]];
}

// No fim da faixa as notas aproveitam-se; saltada ou parada, não.
- (void)acabarDeOuvir:(BOOL)inteira {
    NSTask *task = self.ouvidoTask;
    self.ouvidoTask = nil;
    self.ouvidoPid = nil;
    if (!task) return;
    NSFileHandle *entrada = [task.standardInput fileHandleForWriting];
    if (inteira && task.running) [entrada writeData:[@"fim\n" dataUsingEncoding:NSUTF8StringEncoding] error:NULL];
    [entrada closeAndReturnError:NULL];
}

// Larga a faixa que o Música estava a tocar a mando da lista. Primeiro
// esquece-se, depois pára-se: a paragem não pode passar por fim de faixa.
- (void)largarOMusicaDaLista {
    [self acabarDeOuvir:NO];
    [self.fimDaLinhaDoMusica invalidate];
    self.fimDaLinhaDoMusica = nil;
    if (!self.pidDoMusicaDaLista) return;
    self.pidDoMusicaDaLista = nil;
    ZPMusicCommand(@"stop");
}

// A linha não se pode tocar (o Música fechado, a faixa fora da biblioteca):
// passa-se à seguinte, ou à anterior se se vinha para trás, sem aviso. Se
// nenhuma da lista se puder tocar, pára-se ao fim de uma volta.
- (void)saltarLinhaDoMusica {
    NSUInteger total = [self currentPlaybackList].count;
    if (++self.saltosSeguidos >= MAX(total, (NSUInteger)1)) {
        self.saltosSeguidos = 0;
        NSLog(@"[Lista mista] Nenhuma linha da lista se pode tocar.");
        return;
    }
    BOOL paraTras = self.aAndarParaTras;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (paraTras) [self backwardTrack]; else [self playNextTrack];
    });
}

// O Música não tocou a linha que se lhe pediu: fica anotado no mapa do catálogo
// («vectorizar falhou», uma falha por dia no máximo), e à segunda a faixa
// deixa de entrar nas estações.
- (void)anotarQueOMusicaNaoTocou:(NSString *)pid {
    NSLog(@"[Lista mista] O Música não tocou a faixa %@: salta-se.", pid);
    NSURL *vectorizar = ZPVectorizar();
    NSString *mapa = [[self loadSongsDirectoryPath] stringByAppendingPathComponent:@".mapa-do-catalogo.sqlite"];
    if (!vectorizar || pid.length == 0 || ![[NSFileManager defaultManager] fileExistsAtPath:mapa]) return;
    NSTask *task = [[NSTask alloc] init];
    task.executableURL = vectorizar;
    task.arguments = @[@"falhou", mapa, pid];
    task.standardInput = [NSFileHandle fileHandleWithNullDevice];
    task.standardOutput = [NSFileHandle fileHandleWithNullDevice];
    task.standardError = [NSFileHandle fileHandleWithNullDevice];
    [task launchAndReturnError:NULL];
}

// Toca no Música a linha «musica:». O tocaTintas fica parado, e por isso a
// janela passa a mostrar o Música, pelo caminho de sempre.
- (void)tocarLinhaDoMusica:(NSURL *)url {
    [self.progressUpdateTimer invalidate];
    self.progressUpdateTimer = nil;
    [self discardPrefetchedTrack];
    NSString *pid = ZPPidDaLinha(url);
    BOOL aCorrer = [NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.apple.Music"].count > 0;
    if (!aCorrer || !ZPMusicPlayOnce(pid)) {
        #ifdef DEBUG
        NSLog(@"[Lista mista] Salto «%@»: %@.", url.lastPathComponent, aCorrer ? @"o Música não a tocou" : @"o Música não está a correr");
        #endif
        [self saltarLinhaDoMusica];
        return;
    }
    self.saltosSeguidos = 0;
    self.pidDoMusicaDaLista = pid;
    self.musicaDaListaDoCatalogo = NO;   // o «once» só toca faixas da biblioteca
    self.musicaDaListaTocou = NO;
    self.musicaDaListaPosicaoVista = 0.0;
    self.musicaDaListaPedidaEm = [NSDate date];
    [self.progressBar setDoubleValue:0.0];
    dispatch_async(dispatch_get_main_queue(), ^{
        // Quem chamou pode ter armado o temporizador da barra depois disto.
        if (self.pidDoMusicaDaLista) {
            [self.progressUpdateTimer invalidate];
            self.progressUpdateTimer = nil;
            [self actualizarOMusicaNaJanela];
            [self prefetchNextTrack];
        }
    });
    // Se o Música aceitou o pedido e não tocou, não há notícia dele que acorde
    // a lista: pergunta-se-lhe uma vez, passado o prazo de arranque.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(11 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if ([self.pidDoMusicaDaLista isEqualToString:pid] && !self.musicaDaListaTocou) [self actualizarOMusicaNaJanela];
    });
}

// Chamado a cada notícia do Música. Devolve YES se a faixa da lista acabou e
// se passou à seguinte. «m» é o que o Música acaba de dizer; a posição
// estimada vem da notícia anterior e do relógio.
- (BOOL)acompanharALinhaDoMusica:(NSDictionary *)m {
    NSString *pid = self.pidDoMusicaDaLista;
    if (!pid || !m) return NO;
    NSString *estado = m[@"estado"];
    BOOL parado = [estado isEqualToString:@"stopped"] || !m[@"titulo"];
    BOOL aMinha = !parado && [[m[@"pid"] uppercaseString] isEqualToString:pid];
    double estimada = self.musicaPosicao + (self.musicaATocar && self.musicaQuando ? -self.musicaQuando.timeIntervalSinceNow : 0.0);
    BOOL pertoDoFim = self.musicaDaListaTocou && self.musicaDuracao > 0.0 && estimada >= self.musicaDuracao - 4.0;
    BOOL acabou = NO;
    if (aMinha && [estado isEqualToString:@"playing"]) {
        self.musicaDaListaTocou = YES;
        self.musicaDaListaPosicaoVista = MAX(self.musicaDaListaPosicaoVista, [m[@"posicao"] doubleValue]);
        [self marcarOFimDaLinhaDoMusica:pid faltam:[m[@"duracao"] doubleValue] - [m[@"posicao"] doubleValue]];
        [self ouvirALinhaDoMusica:ZPNomeDasNotas(m) posicao:[m[@"posicao"] doubleValue] duracao:[m[@"duracao"] doubleValue]];
        return NO;
    }
    [self.fimDaLinhaDoMusica invalidate];
    self.fimDaLinhaDoMusica = nil;
    if (aMinha) {
        // Em pausa. Depois do «once» pode ficar em pausa no princípio; a meio é
        // pausa de quem ouve.
        if (!(pertoDoFim && [m[@"posicao"] doubleValue] < 2.0)) return NO;
        acabou = YES;
    } else if (parado) {
        if (!self.musicaDaListaTocou) {
            // Ainda a arrancar; se ao fim de dez segundos não tocou, salta-se.
            if (-self.musicaDaListaPedidaEm.timeIntervalSinceNow < 10.0) return NO;
            self.pidDoMusicaDaLista = nil;
            [self anotarQueOMusicaNaoTocou:pid];
            [self saltarLinhaDoMusica];
            return YES;
        }
        // Disse «a tocar» e parou sem sair do princípio: é o que o Música faz
        // com uma faixa da biblioteca que já não consegue ir buscar (visto a
        // 2026-11-15, com as de estado «unknown»). Não é uma paragem de quem
        // ouve: salta-se, como se não tivesse arrancado. Só nos primeiros vinte
        // segundos; depois disso, parado no princípio já é outra coisa.
        if (!pertoDoFim && self.musicaDaListaPosicaoVista < 1.0 && -self.musicaDaListaPedidaEm.timeIntervalSinceNow < 20.0) {
            self.pidDoMusicaDaLista = nil;
            self.musicaATocar = NO;
            [self anotarQueOMusicaNaoTocou:pid];
            [self saltarLinhaDoMusica];
            return YES;
        }
        acabou = pertoDoFim || [self linhaDoMusicaChegouAoFim:pid];
    } else {
        // Ainda a arrancar: a notícia é da faixa anterior. No fim de uma linha,
        // o Música avança pela fila dele (o resto do álbum, a reprodução
        // automática) e essa notícia chega depois de já se lhe ter pedido a
        // linha seguinte. Tomada por «quem ouve escolheu outra coisa», a lista
        // largava o Música, e o -arrumarOMusicaDepoisDaLinha, um segundo
        // depois, via-o no princípio de uma faixa sem dono e parava-o: foi o
        // que encravou a estação a 2026-11-15 (stop às 20:21:38.92, 0,1 s
        // depois de a linha começar a tocar). Como no ramo «parado»: dez
        // segundos para arrancar.
        if (!self.musicaDaListaTocou && -self.musicaDaListaPedidaEm.timeIntervalSinceNow < 10.0) return NO;
        // O Música passou a outra faixa. No fim da nossa, é ele a seguir pela
        // biblioteca: pára-se. A meio, foi quem ouve que escolheu outra coisa.
        acabou = pertoDoFim || [self linhaDoMusicaChegouAoFim:pid];
    }
    [self acabarDeOuvir:acabou];
    self.pidDoMusicaDaLista = nil;
    if (!acabou) {                     // parada ou trocada à mão: a lista larga o Música
        if (!self.musicaDaListaDoCatalogo) [self confirmarMaisTardeOFimDaLinha:pid pedidaEm:self.musicaDaListaPedidaEm];
        return NO;
    }
    // Só se chega aqui se a paragem marcada falhou; fica escrito o que o Música fazia.
    NSLog(@"[Lista mista] Fim da linha visto pelo Música: estado %@, faixa «%@», posição %.2f.", estado, m[@"titulo"] ?: @"", [m[@"posicao"] doubleValue]);
    if (!parado) ZPMusicCommand(@"stop");
    self.musicaATocar = NO;
    if (self.isRepeatModeActive) [self playAudio]; else [self playNextTrack];
    [self arrumarOMusicaDepoisDaLinha];
    return YES;
}

// Uma faixa da biblioteca chegou mesmo ao fim? O Música marca-lhe a audição
// («played date») quando o áudio acaba, e não quando se troca a meio. É o que
// dá a resposta quando a duração anunciada mente: as «matched» tocam o áudio do
// catálogo, que pode ser mais curto (Strokes, «Trying Your Luck»: 207,5 s
// anunciados, acabou aos 203; Dylan, «Subterranean Homesick Blues»: 144,8
// contra 138, 2026-12-07). A troca não chegava aos 4 s do fim e a estação
// largava o Música. A data vem ao segundo, daí a folga de um. As do catálogo
// («URL track») não têm audição no Música: para essas fica a duração, que é a
// do próprio catálogo.
- (BOOL)linhaDoMusicaChegouAoFim:(NSString *)pid {
    if (self.musicaDaListaDoCatalogo || !self.musicaDaListaPedidaEm) return NO;
    NSDate *ouvida = ZPMusicPlayedDate(pid);
    BOOL chegou = ouvida && [ouvida timeIntervalSinceDate:self.musicaDaListaPedidaEm] > -1.0;
    if (chegou) NSLog(@"[Lista mista] A faixa %@ chegou ao fim (audição do Música às %@).", pid, ouvida);
    return chegou;
}

// A audição pode ser marcada um pouco depois da notícia da troca. Se a lista
// largou o Música e, um segundo e meio depois, a faixa afinal tem a audição
// marcada, acabou mesmo: a lista retoma. Só se nada mais aconteceu entretanto
// (outra linha, a lista mudada, o tocaTintas a tocar, uma gravação).
- (void)confirmarMaisTardeOFimDaLinha:(NSString *)pid pedidaEm:(NSDate *)pedida {
    if (!pedida) return;
    NSArray<NSURL *> *lista = [self currentPlaybackList];
    NSInteger indice = self.currentTrackIndex;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (self.pidDoMusicaDaLista || [self isPlaybackEngaged] || self.isRecording) return;
        if ([self currentPlaybackList] != lista || self.currentTrackIndex != indice) return;
        NSDate *ouvida = ZPMusicPlayedDate(pid);
        if (!ouvida || [ouvida timeIntervalSinceDate:pedida] <= -1.0) return;
        NSLog(@"[Lista mista] A faixa %@ chegou ao fim (audição do Música às %@, vista mais tarde): a lista retoma.", pid, ouvida);
        NSDictionary *m = ZPMusicNowPlaying();
        if (m[@"titulo"] && ![m[@"estado"] isEqualToString:@"stopped"]) ZPMusicCommand(@"stop");
        self.musicaATocar = NO;
        if (self.isRepeatModeActive) [self playAudio]; else [self playNextTrack];
        [self arrumarOMusicaDepoisDaLinha];
    });
}

// No fim de uma linha, o Música às vezes já passou para uma faixa da
// reprodução automática dele, e o «stop» deixa-o em pausa no princípio dessa:
// a capa fica no minileitor (visto a 2026-11-15: Oasis aos 0,045 s, com o
// tocaTintas a tocar outra coisa). Um segundo «stop» larga-a. Só se a faixa
// seguinte da lista não for do Música, e só se ele estiver mesmo no princípio
// de uma faixa — a meio é coisa de quem ouve.
- (void)arrumarOMusicaDepoisDaLinha {
    for (NSNumber *espera in @[@1.0, @3.5]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(espera.doubleValue * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (self.pidDoMusicaDaLista || self.isRecording) return;
            NSDictionary *m = ZPMusicNowPlaying();
            if (!m[@"titulo"] || [m[@"estado"] isEqualToString:@"stopped"]) return;
            if ([m[@"posicao"] doubleValue] < 3.0) ZPMusicCommand(@"stop");
        });
    }
}

// O Música, no fim de um «once», chega a soltar um sopro da faixa seguinte da
// biblioteca antes de a notícia cá chegar. Por isso não se espera por ele: a
// dois segundos do fim pergunta-se-lhe a posição certa, e um décimo de segundo
// antes do fim manda-se parar e segue-se a lista. Cada notícia (e a pergunta
// de cinco em cinco segundos) volta a marcar, e a pausa desmarca.
- (void)marcarOFimDaLinhaDoMusica:(NSString *)pid faltam:(double)faltam {
    [self.fimDaLinhaDoMusica invalidate];
    self.fimDaLinhaDoMusica = nil;
    if (faltam <= 0.0 || faltam > 36000.0) return;
    BOOL acertar = faltam > 3.0;
    __weak typeof(self) fraco = self;
    self.fimDaLinhaDoMusica = [NSTimer scheduledTimerWithTimeInterval:acertar ? faltam - 2.0 : MAX(faltam - 0.1, 0.0) repeats:NO block:^(NSTimer *t) {
        __strong typeof(fraco) forte = fraco;
        if (!forte || ![forte.pidDoMusicaDaLista isEqualToString:pid]) return;
        forte.fimDaLinhaDoMusica = nil;
        if (acertar) { [forte actualizarOMusicaNaJanela]; return; }
        ZPLembrar(@"tocou", [@"musica:" stringByAppendingString:pid], forte.listaNome, -1);
        [forte acabarDeOuvir:YES];
        forte.pidDoMusicaDaLista = nil;
        ZPMusicCommand(@"stop");
        forte.musicaATocar = NO;
        if (forte.isRepeatModeActive) [forte playAudio]; else [forte playNextTrack];
        [forte arrumarOMusicaDepoisDaLinha];
    }];
    self.fimDaLinhaDoMusica.tolerance = 0.0;
}

// M3U Support
- (IBAction)openM3UFile:(id)sender {
    // Create an open panel for selecting the M3U file
    NSOpenPanel *openPanel = [NSOpenPanel openPanel];
    
    // Set allowed content types using UTType
    openPanel.allowedContentTypes = @[[UTType typeWithFilenameExtension:@"m3u"]];

    // Present the open panel to the user
    [openPanel beginWithCompletionHandler:^(NSModalResponse result) {
        if (result == NSModalResponseOK) {
            // Get the selected file URL
            NSURL *fileURL = [openPanel URL];
            
            if (fileURL) {
                // Call your loadM3UPlaylist method with the selected file
                [self loadM3UPlaylist:fileURL];
            }
        }
    }];
}

- (void)loadM3UPlaylist:(NSURL *)playlistURL {
    // Load the playlist
    NSArray<NSString *> *playlistTracks = [M3UPlaylist loadFromFile:playlistURL.path];
    if (!playlistTracks || playlistTracks.count == 0) {
        #ifdef DEBUG
        NSLog(@"[M3U Playlist] Failed to load M3U playlist or the playlist is empty.");
        #endif
        return;
    }

    // Convert the string paths to NSURLs
    NSMutableArray<NSURL *> *trackURLs = [NSMutableArray array];
    for (NSString *trackPath in playlistTracks) {
        [trackURLs addObject:ZPURLDaLinha(trackPath)];
    }

    // Register the playlist URL with NSDocumentController
    [[NSDocumentController sharedDocumentController] noteNewRecentDocumentURL:playlistURL];

    [self adoptarLista:trackURLs];
    [self comecarAListaDoCiclo];
    self.listaDeFicheiro = YES;
    self.listaNome = playlistURL.lastPathComponent.stringByDeletingPathExtension;
    self.listaDoGenio = [playlistURL.URLByDeletingLastPathComponent.path.stringByStandardizingPath
                         isEqualToString:ZPPastaDoGenio().path.stringByStandardizingPath] ? self.audioFiles : nil;
    [self acertarOAleatorioDaEstacao];
    [self encadearOAleatorioDaLista:NO];
}

// Passa a tocar por esta lista: a de um ficheiro M3U ou a de uma estação.
- (void)adoptarLista:(NSArray<NSURL *> *)trackURLs {
    [self largarAListaDoCiclo];
    [self largarOExcertoDaEstacao];   // uma estação nova guarda o seu depois disto
    // Abrir uma lista não interrompe o que se está a ouvir: se a faixa em curso
    // também pertencer à lista, a reprodução continua nela. Com o tocador parado
    // não há faixa em curso nenhuma, e era esse o erro de antes — tomava-se o
    // índice à letra, pelo que à cabeça da aplicação a primeira música da
    // biblioteca passava por «a tocar» e a lista arrancava na posição em que ela
    // calhasse aparecer.
    NSString *currentTrackPath = nil;
    if ([self isPlaybackEngaged]) {
        NSURL *currentTrackURL = self.currentTrackURL;
        if (!currentTrackURL && self.currentTrackIndex >= 0) {
            if (self.isPlaylistModeActive && (NSInteger)self.audioFiles.count > self.currentTrackIndex) {
                currentTrackURL = self.audioFiles[self.currentTrackIndex];
            } else if ((NSInteger)self.cachedAudioFiles.count > self.currentTrackIndex) {
                currentTrackURL = self.cachedAudioFiles[self.currentTrackIndex];
            }
        }
        currentTrackPath = [currentTrackURL.path stringByStandardizingPath];
    }

    // Update the audioFiles property to the loaded tracks
    self.audioFiles = [trackURLs copy];

    // Set playlist mode active
    self.isPlaylistModeActive = YES;
    
    // −1 marca «desta lista ainda não se tocou nada», que é diferente de «está-se
    // na primeira faixa». O -playAudio normaliza-o para a primeira faixa, portanto
    // o ▶️ arranca no princípio; e a passagem automática de faixa, que incrementa
    // antes de tocar, passa a entrar na lista pela primeira música. Com 0 entrava
    // pela segunda: a primeira dava-se por tocada sem nunca o ter sido.
    self.currentTrackIndex = -1;

    // Sem faixa em curso também não há faixa seleccionada: a lista de músicas tem
    // de mostrar o marcador, e não a última faixa que se ouviu da biblioteca, que
    // podia por acaso pertencer também a esta lista.
    if (!currentTrackPath) {
        self.currentTrackURL = nil;
    }

    // Reinitialize shuffled tracks if shuffle mode is active
    if (self.isShuffleModeActive) {
        [self initializeShuffledTrackList];
    }

    // Search for the current track in the new audioFiles
    NSInteger newIndex = NSNotFound;
    if (currentTrackPath) {
        NSArray<NSURL *> *searchArray = self.isShuffleModeActive ? self.shuffledTracks : self.audioFiles;
        for (NSInteger i = 0; i < searchArray.count; i++) {
            NSURL *trackURL = searchArray[i];
            NSString *trackPath = [trackURL.path stringByStandardizingPath];
            if ([trackPath compare:currentTrackPath options:NSCaseInsensitiveSearch] == NSOrderedSame) {
                newIndex = i;
                break;
            }
        }
    }

    if (newIndex != NSNotFound) {
        // Current track exists in the new playlist; update the index
        self.currentTrackIndex = newIndex;
        // Continue playback without interruption
    } else {
        // Current track does not exist in the new playlist
        // Decide whether to stop playback or keep playing the current track
        // We'll keep playing the current track for simplicity
    }

    // Reload the combo box to display the new tracks
    dispatch_async(dispatch_get_main_queue(), ^{
        [self createComboBox];
        // Update combo box selection
        [self.songComboBox selectItemAtIndex:[self comboBoxIndexForCurrentTrack]];
        // A fila é outra, e a faixa adiantada quase de certeza também.
        [self prefetchNextTrack];
        // Do not start playing the first track automatically
        //[self playAudio];
    });

        #ifdef DEBUG
        NSLog(@"Loaded M3U playlist with %lu tracks.", (unsigned long)self.audioFiles.count);
        #endif
    [self actualizarMarcaDaEstacao];   // outra lista por cima de uma estação: a marca sai
}

#pragma mark - Estação

static NSFileHandle *ZPRegistoParaAcrescentar(NSString *caminho);   // definido em «Registo na fonoteca»
static NSMutableDictionary<NSString *, NSArray<NSString *> *> *ZPLerInfoDaEstacao(NSString *caminho);   // definido em «A seguir»
static NSDictionary<NSString *, NSDictionary<NSString *, NSArray<NSString *> *> *> *ZPGestosDasEstacoes(void);   // idem

// Uma estação é uma lista feita na hora: a faixa em curso e as que mais se lhe
// assemelham, pelas assinaturas que a base da fonoteca guarda (tabela
// assinaturas). Quem as calcula e quem escolhe as vizinhas é o «vectorizar», um
// executável à parte, dentro da aplicação (fonte em vectorizar/vectorizar.m,
// binário em Resources/, feito pelo vectorizar/compilar.sh); aqui só se
// lhe passa a semente e se toca o que ele devolve, como uma lista M3U.

// O executável: em Contents/Resources, como o bs2b_bridge, o raop_play e o
// cava, com o modelo (clap_audio.mlmodelc) ao lado. nil se a aplicação foi
// montada sem ele.
// As regras de origem das estações (o que cada etiqueta GENRE admite, e as
// excepções por artista): um ficheiro na pasta de dados da aplicação, que
// quem ouve edita à mão. Sem ele, a estação não tem limite de origem.
static NSArray<NSString *> *ZPArgumentosDasOrigens(void) {
    NSString *regras = [[[[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject
                         URLByAppendingPathComponent:@"tocaTintas/origens.json"] path];
    return [[NSFileManager defaultManager] fileExistsAtPath:regras] ? @[@"--origens", regras] : @[];
}

static NSURL *ZPVectorizar(void) {
    NSURL *url = [[NSBundle mainBundle] URLForResource:@"vectorizar" withExtension:nil];
    return url && [[NSFileManager defaultManager] isExecutableFileAtPath:url.path] ? url : nil;
}

// A faixa de que se parte, quando é o tocaTintas que toca (ou está em pausa).
// De um CD, é o FLAC correspondente, se a fonoteca o tiver (a assinatura já
// está feita); senão a própria faixa do disco, que o vectorizar lê na hora.
- (NSString *)sementeDaEstacao {
    if (self.aMostrarOMusica || ![self isPlaybackEngaged]) return nil;
    NSURL *faixa = self.shuffledToOriginalMap[self.currentTrackURL] ?: self.currentTrackURL;
    if (!faixa.isFileURL) return nil;
    NSURL *flac = self.cdFaixas[faixa.path][@"ficheiro"];
    return flac ? flac.path : faixa.path;
}

// Uma estação ou uma lista feita pela Joana: a ordem é parte do que se escolheu.
- (BOOL)haOrdemPropria {
    return [self haEstacaoCorrente] || (self.isPlaylistModeActive && self.listaDoGenio && self.audioFiles == self.listaDoGenio);
}

- (BOOL)haEstacaoCorrente {
    return self.isPlaylistModeActive && self.estacaoCorrente != nil && self.audioFiles == self.estacaoCorrente;
}

// Em modo estação o título leva à frente o sinal de estação do Música (o
// ponto com ondas), como o «♫» das faixas do Música. É a etiqueta que o
// desenha: o texto do título fica limpo para o aviso, o «A tocar», o
// AppleScript e o nome da estação. Com o Música na janela, só a leva a faixa
// que a estação lhe entregou («♫» e marca juntos); o que o Música toque por
// conta própria não é da estação.
- (void)actualizarMarcaDaEstacao {
    if (![self.titleLabel isKindOfClass:[ZPEtiquetaDeslizante class]]) return;
    BOOL deve = [self haEstacaoCorrente] && (!self.aMostrarOMusica || self.pidDoMusicaDaLista != nil);
    ((ZPEtiquetaDeslizante *)self.titleLabel).simboloInicial = deve ? @"dot.radiowaves.right" : nil;
}

// Para pôr à volta do título de cada faixa nova: acerta a marca e devolve-o.
- (NSString *)comMarcaDaEstacao:(NSString *)titulo {
    [self actualizarMarcaDaEstacao];
    return titulo;
}

- (NSString *)tituloSemMarca {
    return self.titleLabel.stringValue ?: @"";
}

- (void)avisarDaEstacao:(NSString *)mensagem pormenor:(NSString *)pormenor {
    NSAlert *alerta = [[NSAlert alloc] init];
    alerta.messageText = mensagem;
    alerta.informativeText = pormenor ?: @"";
    NSWindow *janela = self.view.window;
    if (janela) [alerta beginSheetModalForWindow:janela completionHandler:nil];
    else [alerta runModal];
}

static NSString *ZPNomeDaEstacao(NSString *artista, NSString *titulo, NSString *recurso) {
    if (artista.length && titulo.length) {
        return [NSString stringWithFormat:NSLocalizedString(@"station_name", @"Estação — %@ — %@"), artista, titulo];
    }
    return [NSString stringWithFormat:NSLocalizedString(@"station_name_short", @"Estação — %@"), titulo.length ? titulo : recurso];
}

- (IBAction)criarEstacao:(id)sender {
    if (self.estacaoAPreparar) return;
    if (self.aMostrarOMusica) { [self criarEstacaoDoMusica]; return; }
    NSString *semente = [self sementeDaEstacao];
    if (!semente) return;
    // O nome com que se guardará: o que a janela mostra agora, que é a semente.
    NSString *nome = ZPNomeDaEstacao(self.artistLabel.stringValue, [self tituloSemMarca],
                                     semente.lastPathComponent.stringByDeletingPathExtension);
    // A semente vem à cabeça da lista e fica lá se for o ficheiro que está a
    // tocar. De uma faixa de CD a semente é o FLAC: ficando, ouvia-se duas
    // vezes de seguida.
    NSURL *emCurso = self.shuffledToOriginalMap[self.currentTrackURL] ?: self.currentTrackURL;
    BOOL eAQueToca = [semente.stringByStandardizingPath isEqualToString:emCurso.path.stringByStandardizingPath];
    [self correrEstacaoCom:semente nome:nome manterSemente:eAQueToca apagar:nil];
}

// Com o Música na janela, a semente é a faixa dele. Se a fonoteca a tiver
// ligada a uma música com ficheiro, é essa (a assinatura já está feita, e a
// estação começa pela versão local). Senão — o caso das faixas do catálogo da
// Apple —, a assinatura tira-se do excerto de 30 s que a loja dá, e a semente
// não entra na lista, porque não há ficheiro dela para tocar.
- (void)criarEstacaoDoMusica {
    NSDictionary *m = ZPMusicNowPlaying();
    if (![m[@"titulo"] length]) return;
    NSString *(^nfc)(NSString *) = ^NSString *(NSString *s) { return s.precomposedStringWithCanonicalMapping ?: @""; };
    NSString *artista = m[@"artista"] ?: @"", *album = m[@"album"] ?: @"", *titulo = m[@"titulo"];
    double duracao = [m[@"duracao"] doubleValue];
    NSString *nome = ZPNomeDaEstacao([self replaceSingleQuoteAndSmartQuotes:artista], [self replaceSingleQuoteAndSmartQuotes:titulo], titulo);
    NSArray *args = @[nfc(artista), nfc(album), nfc(titulo), @(duracao), [m[@"pid"] length] ? m[@"pid"] : @""];
    NSString *pid = [m[@"pid"] uppercaseString];
    // Uma faixa da biblioteca do Música («URL track» é do catálogo, sem lá estar)
    // pode ser ela própria a semente, se o mapa já a tiver assinada.
    BOOL daBiblioteca = pid.length > 0 && ![m[@"classe"] isEqualToString:@"URL track"];
    self.pidAAssumirDoMusica = pid.length ? pid : nil;
    self.estacaoAPreparar = YES;
    dispatch_async(self.filaDaFonoteca, ^{
        NSString *uuid = nil, *daCopia = nil;
        if ([self abrirFonoteca]) {
            uuid = ZPFonotecaValor(self.fonoteca,
                "SELECT fm.musica FROM faixas_musica fm"
                " WHERE (fm.pid = ?5 OR (fm.artista = ?1 AND fm.album = ?2 AND fm.titulo = ?3 AND ABS(fm.duracao - ?4) < 1.0))"
                "   AND EXISTS (SELECT 1 FROM ficheiros f WHERE f.musica = fm.musica AND f.caminho IS NOT NULL)"
                " ORDER BY fm.pid = ?5 DESC LIMIT 1", args);
            // O Música toca do catálogo («URL track») uma canção que também tem
            // na biblioteca: a cópia da biblioteca, se o mapa a tiver assinada,
            // dá uma semente melhor do que o excerto de 30 s. A duração do
            // catálogo vem em segundos inteiros, daí os 1,5 s.
            if (![uuid isKindOfClass:[NSString class]] && !daBiblioteca) {
                daCopia = ZPFonotecaValor(self.fonoteca,
                    "SELECT fm.pid FROM faixas_musica fm"
                    " WHERE fm.pid NOT LIKE 'catalogo:%' AND fm.pid <> ?5"
                    "   AND fm.artista = ?1 AND fm.album = ?2 AND fm.titulo = ?3 AND ABS(fm.duracao - ?4) < 1.5"
                    " LIMIT 1", args);
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self.estacaoAPreparar = NO;
            if ([uuid isKindOfClass:[NSString class]]) {
                [self correrEstacaoCom:uuid nome:nome manterSemente:YES apagar:nil];
                return;
            }
            dispatch_block_t peloExcerto = ^{
                self.estacaoAPreparar = YES;
                [ZPCatalogoDaApple excertoDe:artista album:album titulo:titulo duracao:duracao concluido:^(NSURL *excerto) {
                    self.estacaoAPreparar = NO;
                    if (!excerto) {
                        self.pidAAssumirDoMusica = nil;
                        [self avisarDaEstacao:NSLocalizedString(@"station_failed", @"Não foi possível criar a estação.")
                                     pormenor:NSLocalizedString(@"station_no_preview", @"A fonoteca não tem esta faixa, e a loja da Apple não deu um excerto dela.")];
                        return;
                    }
                    // A assinatura vem do excerto, mas uma faixa da biblioteca do Música
                    // sabe-se tocar: fica à cabeça da lista, e o ⏮ volta a ela. Uma do
                    // catálogo que lá não esteja não tem como se pedir outra vez.
                    self.sementeDoMusicaACabeca = daBiblioteca
                        ? ZPURLDaLinha([NSString stringWithFormat:@"musica:%@\t%@ — %@", pid, artista, titulo]) : nil;
                    // O excerto não diz quem é: sem isto, a versão da mesma canção
                    // na biblioteca do Música vinha logo a seguir, e a estação
                    // repetia a semente.
                    self.sementeDoExcerto = @[nfc(artista), nfc(album), nfc(titulo)];
                    [self correrEstacaoCom:excerto.path nome:nome manterSemente:NO apagar:excerto];
                }];
            };
            NSString *mapa = [[self loadSongsDirectoryPath] stringByAppendingPathComponent:@".mapa-do-catalogo.sqlite"];
            if (daBiblioteca && [[NSFileManager defaultManager] fileExistsAtPath:mapa]) {
                // A semente fica à cabeça da lista, como linha «musica:».
                [self correrEstacaoCom:[@"musica:" stringByAppendingString:pid] nome:nome manterSemente:YES apagar:nil
                           seNaoHouver:peloExcerto];
            } else if ([daCopia isKindOfClass:[NSString class]] && [[NSFileManager defaultManager] fileExistsAtPath:mapa]) {
                // A cópia é a semente mas não entra na lista: a canção já está a
                // tocar, pela faixa do catálogo, e a estação segue depois dela.
                [self correrEstacaoCom:[@"musica:" stringByAppendingString:daCopia.uppercaseString] nome:nome manterSemente:NO
                                apagar:nil seNaoHouver:peloExcerto];
            } else {
                peloExcerto();
            }
        });
    });
}

// A estação nasceu do que o Música está a tocar. Sem isto ficava à espera de
// um ▶ que, com o Música na janela, é dele: a estação nunca arrancava. Assim, a
// faixa do Música passa a ser a faixa em curso da lista — a semente, se ficou
// na lista, ou «antes da primeira», se não ficou — e quando ela acabar a lista
// segue sozinha, como depois de qualquer linha «musica:». O ⏭ também já é da
// lista.
- (void)assumirOMusicaComSemente:(NSURL *)semente {
    NSString *pid = self.pidAAssumirDoMusica;
    self.pidAAssumirDoMusica = nil;
    if (!pid.length || [self isPlaybackEngaged]) return;
    NSDictionary *m = ZPMusicNowPlaying();
    if (![[m[@"pid"] uppercaseString] isEqualToString:pid] || [m[@"estado"] isEqualToString:@"stopped"]) return;
    NSUInteger onde = semente ? [[self currentPlaybackList] indexOfObject:semente] : NSNotFound;
    self.currentTrackIndex = onde == NSNotFound ? -1 : (NSInteger)onde;
    self.currentTrackURL = onde == NSNotFound ? nil : semente;
    self.pidDoMusicaDaLista = pid;
    self.musicaDaListaDoCatalogo = [m[@"classe"] isEqualToString:@"URL track"];
    self.musicaDaListaTocou = YES;
    self.musicaDaListaPosicaoVista = [m[@"posicao"] doubleValue] + 1.0;   // já estava a tocar: não é um arranque
    self.musicaDaListaPedidaEm = [NSDate date];
    dispatch_async(dispatch_get_main_queue(), ^{
        [self.songComboBox selectItemAtIndex:[self comboBoxIndexForCurrentTrack]];
        [self prefetchNextTrack];
    });
}

// Corre o vectorizar e adopta a lista que ele devolver. `semente` é um caminho
// ou o UUID de uma música da fonoteca; `apagar`, um ficheiro temporário que só
// serviu para isto.
- (void)correrEstacaoCom:(NSString *)semente nome:(NSString *)nome manterSemente:(BOOL)manter apagar:(NSURL *)apagar {
    [self correrEstacaoCom:semente nome:nome manterSemente:manter apagar:apagar seNaoHouver:nil];
}

// `seNaoHouver` corre, em vez do aviso, quando o vectorizar não tem assinatura
// para a semente (saída 3): serve para tentar por outra via.
- (void)correrEstacaoCom:(NSString *)semente nome:(NSString *)nome manterSemente:(BOOL)manter apagar:(NSURL *)apagar
             seNaoHouver:(dispatch_block_t)seNaoHouver {
    void (^limpar)(void) = ^{ if (apagar) [[NSFileManager defaultManager] removeItemAtURL:apagar error:NULL]; };
    NSURL *aCabeca = self.sementeDoMusicaACabeca;
    self.sementeDoMusicaACabeca = nil;
    NSArray<NSString *> *quemE = self.sementeDoExcerto;
    self.sementeDoExcerto = nil;
    NSURL *vectorizar = ZPVectorizar();
    NSString *base = [[self loadSongsDirectoryPath] stringByAppendingPathComponent:@".fonoteca.sqlite"];
    if (!vectorizar || ![[NSFileManager defaultManager] fileExistsAtPath:base]) {
        limpar();
        [self avisarDaEstacao:NSLocalizedString(@"station_failed", @"Não foi possível criar a estação.")
                     pormenor:vectorizar ? NSLocalizedString(@"station_no_database", @"A base da fonoteca não está acessível.")
                                         : NSLocalizedString(@"station_no_helper", @"A aplicação não traz o «vectorizar».")];
        return;
    }
    NSTask *task = [[NSTask alloc] init];
    task.executableURL = vectorizar;
    // Com o mapa do catálogo ao lado da fonoteca, a estação também vai buscar
    // faixas à biblioteca do Música.
    NSString *mapa = [[self loadSongsDirectoryPath] stringByAppendingPathComponent:@".mapa-do-catalogo.sqlite"];
    // O --info dá, à parte, o artista, o título e o álbum de cada faixa, para a
    // janela «A seguir».
    NSString *info = [NSTemporaryDirectory() stringByAppendingPathComponent:
                      [NSString stringWithFormat:@"tocaTintas-estacao-%@.tsv", NSUUID.UUID.UUIDString]];
    NSMutableArray<NSString *> *argumentos = [@[@"estacao", base, semente, @"--info", info] mutableCopy];
    [argumentos addObjectsFromArray:ZPArgumentosDasOrigens()];
    [argumentos addObjectsFromArray:ZPStationArguments()];   // Definições ▸ Estação
    if ([[NSFileManager defaultManager] fileExistsAtPath:mapa]) [argumentos addObjectsFromArray:@[@"--mapa", mapa]];
    if (quemE.count == 3 && quemE[2].length) {
        [argumentos addObjectsFromArray:@[@"--artista", quemE[0], @"--album", quemE[1], @"--titulo", quemE[2]]];
    }
    // O que se fez na janela «A seguir» das outras vezes com esta semente.
    if (!apagar) [argumentos addObjectsFromArray:ZPRegraDaEstacao(semente)];
    NSDictionary<NSString *, NSArray<NSString *> *> *lembrado = apagar ? nil : ZPGestosDasEstacoes()[semente];
    for (NSString *chave in lembrado[@"promovidas"]) [argumentos addObjectsFromArray:@[@"--rumo", chave]];
    for (NSString *chave in lembrado[@"rejeitadas"]) [argumentos addObjectsFromArray:@[@"--longe", chave]];
    task.arguments = argumentos;
    task.standardInput = [NSFileHandle fileHandleWithNullDevice];
    NSPipe *saida = [NSPipe pipe], *erros = [NSPipe pipe];
    task.standardOutput = saida;
    task.standardError = erros;
    NSError *erro = nil;
    if (![task launchAndReturnError:&erro]) {
        limpar();
        [self avisarDaEstacao:NSLocalizedString(@"station_failed", @"Não foi possível criar a estação.") pormenor:erro.localizedDescription];
        return;
    }
    self.estacaoAPreparar = YES;
    __weak typeof(self) fraco = self;
    // Lê-se fora do thread principal: a base está no disco externo, que pode
    // estar a dormir, e uma semente sem assinatura ainda tem de ser lida.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSData *dados = [saida.fileHandleForReading readDataToEndOfFile];
        NSData *queixas = [erros.fileHandleForReading readDataToEndOfFile];
        [task waitUntilExit];
        int estado = task.terminationStatus;
        NSString *texto = [[NSString alloc] initWithData:dados encoding:NSUTF8StringEncoding] ?: @"";
        NSString *queixa = [[[NSString alloc] initWithData:queixas encoding:NSUTF8StringEncoding]
                            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        NSMutableArray<NSURL *> *faixas = [NSMutableArray array];
        for (NSString *linha in [texto componentsSeparatedByString:@"\n"]) {
            if (linha.length) [faixas addObject:ZPURLDaLinha(linha)];
        }
        if (!manter && faixas.count) [faixas removeObjectAtIndex:0];
        if (!manter && aCabeca && faixas.count) {
            // Se o mapa a tiver, viria também como vizinha de si própria.
            NSString *pidDaCabeca = ZPPidDaLinha(aCabeca);
            [faixas filterUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSURL *u, NSDictionary *b) {
                return ![ZPPidDaLinha(u) isEqualToString:pidDaCabeca];
            }]];
            [faixas insertObject:aCabeca atIndex:0];
        }
        NSMutableDictionary *pormenores = ZPLerInfoDaEstacao(info);
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(fraco) forte = fraco;
            if (!forte) { limpar(); return; }
            forte.estacaoAPreparar = NO;
            if (estado == 3 && seNaoHouver) { limpar(); seNaoHouver(); return; }
            if (estado != 0 || faixas.count < 2) {
                limpar();
                forte.pidAAssumirDoMusica = nil;
                NSLog(@"[Estação] vectorizar saiu com %d: %@", estado, queixa);
                [forte avisarDaEstacao:NSLocalizedString(@"station_failed", @"Não foi possível criar a estação.") pormenor:queixa];
                return;
            }
            [forte adoptarLista:faixas];
            forte.estacaoCorrente = forte.audioFiles;
            forte.estacaoNome = nome;
            forte.estacaoFicheiro = nil;
            forte.estacaoSemente = apagar ? nil : semente;
            forte.estacaoExcerto = apagar;   // o adoptarLista largou o da estação anterior
            forte.estacaoQuemE = apagar ? quemE : nil;
            forte.estacaoFila = nil;
            forte.estacaoCurada = NO;
            forte.estacaoDesmarcadas = [NSMutableSet set];
            forte.estacaoPromovidas = [NSMutableOrderedSet orderedSetWithArray:lembrado[@"promovidas"] ?: @[]];
            forte.estacaoRejeitadas = [NSMutableOrderedSet orderedSetWithArray:lembrado[@"rejeitadas"] ?: @[]];
            forte.estacaoEsgotada = NO;
            forte.estacaoInfo = pormenores;
            forte.cicloDaFilaActual++;   // uma fila nova: a janela «A seguir» larga a ordenação
            [forte acertarOAleatorioDaEstacao];
            [forte actualizarMarcaDaEstacao];
            [forte assumirOMusicaComSemente:((manter || aCabeca) ? faixas.firstObject : nil)];
            [forte.descobertas refazerSeAVista];
            #ifdef DEBUG
            NSLog(@"[Estação] «%@»: %lu faixas.", nome, (unsigned long)faixas.count);
            #endif
        });
    });
}

#pragma mark A seguir

// Os gestos de cada semente, de umas vezes para as outras: um ficheiro à parte
// na pasta de dados da aplicação (não vai para a fonoteca).
//   { semente: { "promovidas": [chave…], "rejeitadas": [chave…] } }
static NSURL *ZPFicheiroDosGestos(void) {
    return [[[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject
            URLByAppendingPathComponent:@"tocaTintas/estacoes.json"];
}

static NSDictionary<NSString *, NSDictionary<NSString *, NSArray<NSString *> *> *> *ZPGestosDasEstacoes(void) {
    NSData *dados = [NSData dataWithContentsOfURL:ZPFicheiroDosGestos()];
    id lido = dados ? [NSJSONSerialization JSONObjectWithData:dados options:0 error:NULL] : nil;
    return [lido isKindOfClass:[NSDictionary class]] ? lido : @{};
}

// A regra que o ZP confirmou à Joana para as estações desta semente (escreve-a o
// génio, em regras-das-estacoes.json): a origem que admite, e quem fica à porta.
static NSArray<NSString *> *ZPRegraDaEstacao(NSString *semente) {
    NSData *d = [NSData dataWithContentsOfURL:[ZPPastaDoGenio() URLByAppendingPathComponent:@"regras-das-estacoes.json"]];
    NSDictionary *todas = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:NULL] : nil;
    NSDictionary *r = [todas isKindOfClass:[NSDictionary class]] && semente ? todas[semente] : nil;
    if (![r isKindOfClass:[NSDictionary class]]) return @[];
    NSMutableArray<NSString *> *a = [NSMutableArray array];
    if ([r[@"origem"] isKindOfClass:[NSString class]]) [a addObjectsFromArray:@[@"--origem", r[@"origem"]]];
    if ([r[@"semArtistas"] isKindOfClass:[NSArray class]]) for (NSString *q in r[@"semArtistas"]) [a addObjectsFromArray:@[@"--sem-artista", q]];
    return a;
}

// Limpou-se muita coisa da estação: espera-se que acabe, e a Joana vê se há uma
// razão que valha a pena perguntar. Guarda-se já o que havia, porque a estação
// pode mudar entretanto. A pergunta aparece logo, na janela das perguntas.
- (void)repararNaLimpeza {
    NSMutableArray<NSString *> *ficaram = [NSMutableArray array];
    for (NSURL *u in self.audioFiles) { NSString *k = ZPChaveDaLinha(u); if (![self.estacaoDesmarcadas containsObject:k]) [ficaram addObject:k]; }
    NSDictionary *d = @{ @"semente": self.estacaoSemente, @"ficaram": ficaram, @"sairam": self.estacaoDesmarcadas.allObjects };
    [self.esperaDaLimpeza invalidate];
    __weak typeof(self) fraco = self;
    self.esperaDaLimpeza = [NSTimer scheduledTimerWithTimeInterval:20.0 repeats:NO block:^(NSTimer *t) { [fraco perguntarPelaLimpeza:d]; }];
}

- (void)perguntarPelaLimpeza:(NSDictionary *)d {
    self.esperaDaLimpeza = nil;
    NSURL *genio = [[NSBundle mainBundle] URLForResource:@"genio" withExtension:nil];
    NSData *dados = [NSJSONSerialization dataWithJSONObject:d options:0 error:NULL];
    NSString *ficheiro = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"tocaTintas-limpeza-%@.json", NSUUID.UUID.UUIDString]];
    if (!genio || self.isRecording || ![dados writeToFile:ficheiro atomically:YES]) return;
    NSTask *task = [[NSTask alloc] init];
    task.executableURL = genio;
    task.arguments = @[@"reparar", [self loadSongsDirectoryPath], ficheiro];
    task.qualityOfService = NSQualityOfServiceUtility;
    task.standardInput = [NSFileHandle fileHandleWithNullDevice];
    task.standardOutput = [NSFileHandle fileHandleWithNullDevice];
    task.standardError = [NSFileHandle fileHandleWithNullDevice];
    __weak typeof(self) fraco = self;
    task.terminationHandler = ^(NSTask *acabou) {
        [[NSFileManager defaultManager] removeItemAtPath:ficheiro error:NULL];
        dispatch_async(dispatch_get_main_queue(), ^{ if (acabou.terminationStatus == 0) [fraco trazerPergunta]; });
    };
    NSError *erro = nil;
    if (![task launchAndReturnError:&erro]) { NSLog(@"[Génio] %@", erro.localizedDescription); [[NSFileManager defaultManager] removeItemAtPath:ficheiro error:NULL]; }
}

- (void)lembrarGestosDaEstacao {
    NSString *semente = self.estacaoSemente;
    if (!semente.length) return;   // nasceu de um excerto: não há semente a que os prender
    NSMutableDictionary *todos = [ZPGestosDasEstacoes() mutableCopy];
    if (self.estacaoPromovidas.count || self.estacaoRejeitadas.count) {
        // As últimas 60 de cada: mais do que isso já não é rumo, é ruído.
        NSArray *(^ultimas)(NSOrderedSet *) = ^NSArray *(NSOrderedSet *c) {
            NSArray *a = c.array;
            return a.count > 60 ? [a subarrayWithRange:NSMakeRange(a.count - 60, 60)] : a;
        };
        todos[semente] = @{ @"promovidas": ultimas(self.estacaoPromovidas), @"rejeitadas": ultimas(self.estacaoRejeitadas) };
    } else {
        [todos removeObjectForKey:semente];
    }
    NSData *dados = [NSJSONSerialization dataWithJSONObject:todos options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys error:NULL];
    NSURL *ficheiro = ZPFicheiroDosGestos();
    [[NSFileManager defaultManager] createDirectoryAtURL:ficheiro.URLByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:NULL];
    [dados writeToURL:ficheiro atomically:YES];
}

// A semente com que a estação se prolonga: a de sempre, ou o excerto guardado
// quando ela nasceu de uma faixa do catálogo.
- (NSString *)sementeParaProlongar {
    if (self.estacaoSemente.length) return self.estacaoSemente;
    NSString *excerto = self.estacaoExcerto.path;
    return [[NSFileManager defaultManager] fileExistsAtPath:excerto] ? excerto : nil;
}

- (void)largarOExcertoDaEstacao {
    if (!self.estacaoExcerto) return;
    [[NSFileManager defaultManager] removeItemAtURL:self.estacaoExcerto error:NULL];
    self.estacaoExcerto = nil;
    self.estacaoQuemE = nil;
}

// A estação não acaba nas primeiras 50: quando faltam poucas por tocar, pede-se
// mais ao vectorizar, com a mesma semente e o rumo que os gestos lhe deram, sem
// as que a estação já tem nem as rejeitadas. As novas entram no fim da fila; o
// que está arrumado não muda de sítio. Chamado a cada faixa nova.
- (void)prolongarAEstacaoSeFaltarPouco {
    if (![self haEstacaoCorrente] || self.isShuffleModeActive || self.estacaoAPreparar || self.estacaoEsgotada) return;
    NSString *semente = [self sementeParaProlongar];
    NSArray<NSURL *> *lista = self.audioFiles;
    if (!semente.length || (NSInteger)lista.count - 1 - self.currentTrackIndex > 5) return;
    NSURL *vectorizar = ZPVectorizar();
    NSString *pasta = [self loadSongsDirectoryPath];
    NSString *base = [pasta stringByAppendingPathComponent:@".fonoteca.sqlite"];
    NSString *mapa = [pasta stringByAppendingPathComponent:@".mapa-do-catalogo.sqlite"];
    if (!vectorizar || ![[NSFileManager defaultManager] fileExistsAtPath:base]) return;
    NSString *temporario = [NSTemporaryDirectory() stringByAppendingPathComponent:
                            [NSString stringWithFormat:@"tocaTintas-estacao-%@", NSUUID.UUID.UUIDString]];
    NSString *sem = [temporario stringByAppendingString:@".sem"], *info = [temporario stringByAppendingString:@".tsv"];
    NSMutableOrderedSet<NSString *> *jaLa = [NSMutableOrderedSet orderedSet];
    for (NSURL *u in lista) [jaLa addObject:ZPChaveDaLinha(u)];
    for (NSURL *u in self.estacaoFila) [jaLa addObject:ZPChaveDaLinha(u)];
    [[jaLa.array componentsJoinedByString:@"\n"] writeToFile:sem atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    NSMutableArray<NSString *> *argumentos = [@[@"estacao", base, semente, @"-n", @"26", @"--sem", sem, @"--info", info] mutableCopy];
    [argumentos addObjectsFromArray:ZPArgumentosDasOrigens()];
    [argumentos addObjectsFromArray:ZPStationArguments()];   // Definições ▸ Estação
    [argumentos addObjectsFromArray:ZPRegraDaEstacao(self.estacaoSemente)];
    for (NSString *chave in self.estacaoPromovidas) [argumentos addObjectsFromArray:@[@"--rumo", chave]];
    for (NSString *chave in self.estacaoRejeitadas) [argumentos addObjectsFromArray:@[@"--longe", chave]];
    if ([[NSFileManager defaultManager] fileExistsAtPath:mapa]) [argumentos addObjectsFromArray:@[@"--mapa", mapa]];
    NSArray<NSString *> *quemE = self.estacaoQuemE;
    if (quemE.count == 3 && quemE[2].length) {
        [argumentos addObjectsFromArray:@[@"--artista", quemE[0], @"--album", quemE[1], @"--titulo", quemE[2]]];
    }
    NSTask *task = [[NSTask alloc] init];
    task.executableURL = vectorizar;
    task.arguments = argumentos;
    task.standardInput = [NSFileHandle fileHandleWithNullDevice];
    task.standardError = [NSFileHandle fileHandleWithNullDevice];
    NSPipe *saida = [NSPipe pipe];
    task.standardOutput = saida;
    if (![task launchAndReturnError:NULL]) { [[NSFileManager defaultManager] removeItemAtPath:sem error:NULL]; return; }
    self.estacaoAPreparar = YES;
    __weak typeof(self) fraco = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSData *dados = [saida.fileHandleForReading readDataToEndOfFile];
        [task waitUntilExit];
        [[NSFileManager defaultManager] removeItemAtPath:sem error:NULL];
        NSString *texto = [[NSString alloc] initWithData:dados encoding:NSUTF8StringEncoding] ?: @"";
        NSMutableArray<NSURL *> *vindas = [NSMutableArray array];
        for (NSString *linha in [texto componentsSeparatedByString:@"\n"]) if (linha.length) [vindas addObject:ZPURLDaLinha(linha)];
        if (vindas.count) [vindas removeObjectAtIndex:0];   // a semente, que vem sempre à cabeça
        NSMutableDictionary *pormenores = ZPLerInfoDaEstacao(info);
        int estado = task.terminationStatus;
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(fraco) forte = fraco;
            if (!forte) return;
            forte.estacaoAPreparar = NO;
            // Entretanto a estação pode ter sido trocada por outra lista.
            if (![forte haEstacaoCorrente] || ![[forte sementeParaProlongar] isEqualToString:semente]) return;
            NSMutableArray<NSURL *> *nova = [forte.audioFiles mutableCopy];
            NSMutableSet<NSString *> *chaves = [NSMutableSet set];
            for (NSURL *u in nova) [chaves addObject:ZPChaveDaLinha(u)];
            for (NSURL *u in forte.estacaoFila) [chaves addObject:ZPChaveDaLinha(u)];
            NSUInteger antes = nova.count;
            for (NSURL *u in vindas) {
                NSString *k = ZPChaveDaLinha(u);
                if (![chaves containsObject:k]) { [chaves addObject:k]; [nova addObject:u]; }
            }
            if (estado != 0 || nova.count == antes) { forte.estacaoEsgotada = YES; return; }
            [forte.estacaoInfo addEntriesFromDictionary:pormenores];
            [forte trocarAFilaDaEstacaoPor:nova];
            if (forte.estacaoCurada) [forte curarAFila:NO];   // as novas entram na ordem dela
        });
    });
}

// A chave de uma faixa da estação, como o vectorizar a escreve: o caminho do
// ficheiro ou «musica:<persistent ID>».
static NSString *ZPChaveDaLinha(NSURL *url) {
    NSString *pid = ZPPidDaLinha(url);
    return pid ? [@"musica:" stringByAppendingString:pid] : url.path.precomposedStringWithCanonicalMapping;
}

// O ficheiro do --info: chave, artista, título, álbum, semelhança. Lê-se e apaga-se.
static NSMutableDictionary<NSString *, NSArray<NSString *> *> *ZPLerInfoDaEstacao(NSString *caminho) {
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    NSString *texto = [NSString stringWithContentsOfFile:caminho encoding:NSUTF8StringEncoding error:NULL] ?: @"";
    [[NSFileManager defaultManager] removeItemAtPath:caminho error:NULL];
    for (NSString *linha in [texto componentsSeparatedByString:@"\n"]) {
        NSArray<NSString *> *c = [linha componentsSeparatedByString:@"\t"];
        if (c.count >= 4) info[c[0].precomposedStringWithCanonicalMapping] = @[c[1], c[2], c[3]];
    }
    return info;
}

// A fila inteira: o que a estação tem para tocar depois da faixa em curso, com
// as desmarcadas nos sítios onde estavam. As marcadas são as que a lista ainda
// tem por tocar; as desmarcadas só existem aqui.
- (NSArray<NSURL *> *)filaInteiraDaEstacao {
    self.estacaoFila = [self filaInteiraDe:self.audioFiles guardada:self.estacaoFila desmarcadas:self.estacaoDesmarcadas];
    return self.estacaoFila;
}

// O mesmo para qualquer lista que toque: o que ela tem por tocar depois da faixa
// em curso, pela ordem da fila guardada, com as desmarcadas no sítio delas.
- (NSArray<NSURL *> *)filaInteiraDe:(NSArray<NSURL *> *)lista guardada:(NSArray<NSURL *> *)guardada desmarcadas:(NSSet<NSString *> *)desmarcadas {
    NSMutableArray<NSURL *> *porTocar = [NSMutableArray array];
    for (NSInteger i = MAX(self.currentTrackIndex + 1, 0); i < (NSInteger)lista.count; ++i) [porTocar addObject:lista[i]];
    NSMutableArray<NSURL *> *fila = [NSMutableArray array];
    NSMutableSet<NSURL *> *postas = [NSMutableSet set];
    NSSet<NSURL *> *aindaPorTocar = [NSSet setWithArray:porTocar];
    for (NSURL *u in guardada) {
        BOOL desmarcada = [desmarcadas containsObject:ZPChaveDaLinha(u)];
        if ((desmarcada || [aindaPorTocar containsObject:u]) && ![postas containsObject:u]) { [fila addObject:u]; [postas addObject:u]; }
    }
    for (NSURL *u in porTocar) if (![postas containsObject:u]) { [fila addObject:u]; [postas addObject:u]; }
    return fila;
}

// Para a janela «A seguir». Uma estação não tem aleatório: com ele ligado, a
// fila dela não se mostra.
- (NSArray<NSArray<NSString *> *> *)proximasDaEstacao {
    if (![self haEstacaoCorrente] || self.isShuffleModeActive) return nil;
    NSMutableArray<NSArray<NSString *> *> *proximas = [NSMutableArray array];
    for (NSURL *url in [self filaInteiraDaEstacao]) {
        NSString *chave = ZPChaveDaLinha(url);
        NSArray<NSString *> *p = self.estacaoInfo[chave];
        if (!p) {
            // Sem pormenores: o nome que a caixa das músicas mostra.
            NSString *nome = url.lastPathComponent.stringByDeletingPathExtension;
            if ([nome hasPrefix:@"♫ "]) nome = [nome substringFromIndex:2];
            p = @[@"", nome, @""];
        }
        [proximas addObject:@[chave, [self replaceSingleQuoteAndSmartQuotes:p[0]], [self replaceSingleQuoteAndSmartQuotes:p[1]],
                              [self replaceSingleQuoteAndSmartQuotes:p[2]], [self.estacaoDesmarcadas containsObject:chave] ? @"0" : @"1",
                              chave]];
    }
    return proximas;
}

// Troca a lista da estação por outra que começa pelas mesmas faixas até à que
// está a tocar: a reprodução não dá por nada, só muda o que vem depois.
- (void)trocarAFilaDaEstacaoPor:(NSArray<NSURL *> *)nova {
    NSInteger indice = self.currentTrackIndex;
    NSURL *emCurso = self.currentTrackURL;
    [self adoptarLista:nova];
    // Com o Música a tocar uma linha da lista, o -adoptarLista: não vê faixa em
    // curso e punha a lista no princípio.
    self.currentTrackIndex = indice;
    self.currentTrackURL = emCurso;
    self.estacaoCorrente = self.audioFiles;
    [self actualizarMarcaDaEstacao];
    [self.descobertas refazerSeAVista];
}

// A janela «A seguir» mexeu na fila: as chaves pela ordem nova, e as que
// ficaram desmarcadas. A lista que toca passa a ser o que já tocou, mais as
// marcadas por essa ordem; as desmarcadas ficam guardadas, para a janela as
// continuar a mostrar no sítio delas.
- (void)filaDaEstacaoPassaASer:(NSArray<NSString *> *)chaves desmarcadas:(NSSet<NSString *> *)desmarcadas
                         subiu:(NSString *)subiu desceu:(NSString *)desceu {
    if (![self haEstacaoCorrente] || self.isShuffleModeActive) { NSBeep(); return; }
    // Os gestos dão o rumo: desmarcar afasta, voltar a marcar desfaz; arrastar
    // para cima aproxima, arrastar para baixo desfaz. Pesam nas faixas com que
    // a estação se prolonga e ficam lembrados com a semente.
    if (!self.estacaoPromovidas) self.estacaoPromovidas = [NSMutableOrderedSet orderedSet];
    if (!self.estacaoRejeitadas) self.estacaoRejeitadas = [NSMutableOrderedSet orderedSet];
    for (NSString *chave in self.estacaoDesmarcadas) if (![desmarcadas containsObject:chave]) [self.estacaoRejeitadas removeObject:chave];
    for (NSString *chave in desmarcadas) { [self.estacaoRejeitadas addObject:chave]; [self.estacaoPromovidas removeObject:chave]; }
    if (subiu && ![desmarcadas containsObject:subiu]) [self.estacaoPromovidas addObject:subiu];
    if (desceu) [self.estacaoPromovidas removeObject:desceu];
    [self lembrarGestosDaEstacao];
    NSMutableDictionary<NSString *, NSURL *> *porChave = [NSMutableDictionary dictionary];
    for (NSURL *u in [self filaInteiraDaEstacao]) porChave[ZPChaveDaLinha(u)] = u;
    NSMutableArray<NSURL *> *fila = [NSMutableArray array];
    for (NSString *chave in chaves) {
        NSURL *u = porChave[chave];
        if (u) { [fila addObject:u]; [porChave removeObjectForKey:chave]; }
    }
    // O que a janela ainda não conhecia (a fila andou entretanto) fica no fim.
    for (NSURL *u in [self filaInteiraDaEstacao]) if (porChave[ZPChaveDaLinha(u)]) [fila addObject:u];
    self.estacaoFila = fila;
    const BOOL limpou = desmarcadas.count >= 8 && desmarcadas.count > self.estacaoDesmarcadas.count;
    self.estacaoDesmarcadas = [desmarcadas mutableCopy];
    NSInteger actual = self.currentTrackIndex;
    NSArray<NSURL *> *lista = self.audioFiles;
    NSMutableArray<NSURL *> *nova = actual >= 0 ? [[lista subarrayWithRange:NSMakeRange(0, MIN((NSUInteger)actual + 1, lista.count))] mutableCopy]
                                                : [NSMutableArray array];
    for (NSURL *u in fila) if (![desmarcadas containsObject:ZPChaveDaLinha(u)]) [nova addObject:u];
    [self trocarAFilaDaEstacaoPor:nova];
    if (limpou && self.estacaoSemente.length) [self repararNaLimpeza];
}

#pragma mark A seguir: listas e CD

// Uma lista M3U ou um CD a tocar (uma estação não conta: tem a sua fila).
- (BOOL)haListaCorrente {
    return self.isPlaylistModeActive && self.listaDoCiclo != nil && ![self haEstacaoCorrente];
}

// A lista que acabou de se abrir passa a ser a de cada ciclo.
- (void)comecarAListaDoCiclo {
    self.listaDoCiclo = self.audioFiles;
    self.listaInfo = [NSMutableDictionary dictionary];
    [self esquecerOsAjustesDaLista];
    [self.descobertas refazerSeAVista];
}

- (void)largarAListaDoCiclo {
    self.listaDeFicheiro = NO;
    self.listaNome = nil;
    if (!self.listaDoCiclo) return;
    self.listaDoCiclo = nil;
    self.listaCurada = NO;
    self.listaInfo = nil;
    [self esquecerOsAjustesDaLista];
}

- (void)esquecerOsAjustesDaLista {
    self.listaFila = nil;
    self.listaDesmarcadas = [NSMutableSet set];
    self.listaProximoBaralho = nil;
    self.cicloDaFilaActual++;
}

// O baralho do ciclo seguinte, tirado uma vez (o adiantamento pergunta por ele
// antes de o ciclo acabar, e tem de ser o mesmo que depois toca). Não começa
// pela faixa com que o ciclo acaba, para ela não se ouvir duas vezes seguidas.
- (NSMutableArray<NSURL *> *)baralhoDoProximoCiclo {
    if (!self.listaProximoBaralho) {
        NSMutableArray<NSURL *> *baralho = [self.listaDoCiclo mutableCopy] ?: [NSMutableArray array];
        [self shuffleArray:baralho];
        NSURL *ultima = self.shuffledTracks.lastObject;
        if (baralho.count > 1 && [baralho.firstObject isEqual:ultima]) {
            [baralho exchangeObjectAtIndex:0 withObjectAtIndex:1 + arc4random_uniform((uint32_t)baralho.count - 1)];
        }
        self.listaProximoBaralho = baralho;
    }
    return self.listaProximoBaralho;
}

// Acabou o ciclo: a lista volta a ser a que se abriu, sem desmarcadas nem
// ordem mudada, e com o aleatório ligado é baralhada de novo. Quem chama põe
// o índice.
- (void)comecarNovoCicloDaLista {
    BOOL refeita = ![self.audioFiles isEqualToArray:self.listaDoCiclo];
    self.audioFiles = self.listaDoCiclo;
    if (self.isShuffleModeActive) {
        self.shuffledTracks = [self baralhoDoProximoCiclo];
        self.shuffledToOriginalMap = [NSMutableDictionary dictionary];
        for (NSURL *u in self.shuffledTracks) self.shuffledToOriginalMap[u] = u;
    }
    [self esquecerOsAjustesDaLista];
    // Cada ciclo tem a sua semente: a primeira do baralho novo.
    [self encadearOAleatorioDaLista:YES];
    // Quem chama ainda vai pôr o índice: a curadoria parte dele.
    if (self.listaCurada) dispatch_async(dispatch_get_main_queue(), ^{ [self curarAFila:NO]; });
    if (refeita) dispatch_async(dispatch_get_main_queue(), ^{ [self createComboBox]; });
}

// O aleatório de uma lista M3U8 (pedido do ZP a 2026-12-14): a faixa de que se
// parte sorteia-se (ou é a que já está a tocar), e o resto segue-a como faria
// um locutor de rádio: em ondas de semelhança, com as versões da mesma canção,
// a mesma gravação e o mesmo artista afastados (ver o «ordenar» do vectorizar).
// Enquanto o vectorizar não responde (uns segundos, com o disco externo a
// acordar) vale o baralho; a resposta muda só o que ainda não tocou. Sem
// vectorizar, sem base ou com a semente sem assinatura, fica o baralho.
// Com `sementeNaCabeca`, a semente é a primeira da fila (um ciclo novo); sem
// ele, é a faixa da posição actual, que passa para a cabeça.
- (void)encadearOAleatorioDaLista:(BOOL)sementeNaCabeca {
    if (!self.isShuffleModeActive || !self.listaDeFicheiro || ![self haListaCorrente]) return;
    NSMutableArray<NSURL *> *fila = [self.shuffledTracks mutableCopy];
    if (fila.count < 3) return;
    // Abrir uma lista pode religar o aleatório suspenso por uma estação, que já
    // pede a ordem: um pedido por ciclo basta.
    if (self.cicloEncadeado == self.cicloDaFilaActual + 1) return;
    NSURL *vectorizar = ZPVectorizar();
    NSString *base = [[self loadSongsDirectoryPath] stringByAppendingPathComponent:@".fonoteca.sqlite"];
    if (!vectorizar || ![[NSFileManager defaultManager] fileExistsAtPath:base]) return;
    NSInteger i = self.currentTrackIndex;
    if (!sementeNaCabeca && i > 0 && i < (NSInteger)fila.count) {
        NSURL *semente = fila[i];
        [fila removeObjectAtIndex:i];
        [fila insertObject:semente atIndex:0];
        self.shuffledTracks = [fila mutableCopy];
        self.currentTrackIndex = 0;
    }
    // Uma linha por faixa, a semente na primeira: o caminho ou «musica:PID».
    NSMutableDictionary<NSString *, NSURL *> *porChave = [NSMutableDictionary dictionaryWithCapacity:fila.count];
    NSMutableString *linhas = [NSMutableString string];
    for (NSURL *u in fila) {
        NSString *chave = ZPChaveDaLinha(u);
        if (porChave[chave]) continue;
        porChave[chave] = u;
        [linhas appendFormat:@"%@\n", chave];
    }
    NSString *ficheiro = [NSTemporaryDirectory() stringByAppendingPathComponent:
                          [NSString stringWithFormat:@"tocaTintas-ordenar-%@.txt", NSUUID.UUID.UUIDString]];
    if (![linhas writeToFile:ficheiro atomically:YES encoding:NSUTF8StringEncoding error:NULL]) return;
    NSTask *task = [[NSTask alloc] init];
    task.executableURL = vectorizar;
    NSMutableArray<NSString *> *argumentos = [@[@"ordenar", base, ficheiro] mutableCopy];
    [argumentos addObjectsFromArray:ZPStationArguments()];   // as ondas das Definições ▸ Estação
    NSString *mapa = [[self loadSongsDirectoryPath] stringByAppendingPathComponent:@".mapa-do-catalogo.sqlite"];
    if ([[NSFileManager defaultManager] fileExistsAtPath:mapa]) [argumentos addObjectsFromArray:@[@"--mapa", mapa]];
    task.arguments = argumentos;
    task.standardInput = [NSFileHandle fileHandleWithNullDevice];
    NSPipe *saida = [NSPipe pipe], *erros = [NSPipe pipe];
    task.standardOutput = saida;
    task.standardError = erros;
    if (![task launchAndReturnError:NULL]) {
        [[NSFileManager defaultManager] removeItemAtPath:ficheiro error:NULL];
        return;
    }
    NSUInteger ciclo = self.cicloDaFilaActual;
    self.cicloEncadeado = ciclo + 1;
    __weak typeof(self) fraco = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSData *dados = [saida.fileHandleForReading readDataToEndOfFile];
        NSData *queixas = [erros.fileHandleForReading readDataToEndOfFile];
        [task waitUntilExit];
        int estado = task.terminationStatus;
        [[NSFileManager defaultManager] removeItemAtPath:ficheiro error:NULL];
        NSString *texto = [[NSString alloc] initWithData:dados encoding:NSUTF8StringEncoding] ?: @"";
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(fraco) forte = fraco;
            if (!forte) return;
            if (estado != 0) {
                NSLog(@"[Aleatório] vectorizar ordenar saiu com %d: %@", estado,
                      [[NSString alloc] initWithData:queixas encoding:NSUTF8StringEncoding]);
                return;
            }
            // Entretanto mudou a lista, o ciclo, o aleatório, ou a janela «A
            // seguir» mexeu na fila: a ordem que chega já não é para esta.
            if (!forte.isShuffleModeActive || !forte.listaDeFicheiro || ![forte haListaCorrente]
                || forte.cicloDaFilaActual != ciclo || forte.listaFila) return;
            NSArray<NSURL *> *actual = forte.shuffledTracks;
            NSMutableArray<NSURL *> *ordenada = [NSMutableArray arrayWithCapacity:actual.count];
            for (NSString *linha in [texto componentsSeparatedByString:@"\n"]) {
                NSURL *u = linha.length ? porChave[linha] : nil;
                if (u) [ordenada addObject:u];
            }
            if (ordenada.count != actual.count || ![[NSSet setWithArray:ordenada] isEqualToSet:[NSSet setWithArray:actual]]) return;
            // O que já tocou (ou está a tocar) fica; o resto vem pela ordem nova.
            NSInteger agora = forte.currentTrackIndex;
            NSMutableArray<NSURL *> *nova = agora >= 0 && agora < (NSInteger)actual.count
                ? [[actual subarrayWithRange:NSMakeRange(0, (NSUInteger)agora + 1)] mutableCopy] : [NSMutableArray array];
            NSSet<NSURL *> *ja = [NSSet setWithArray:nova];
            for (NSURL *u in ordenada) if (![ja containsObject:u]) [nova addObject:u];
            forte.shuffledTracks = nova;
            forte.shuffledToOriginalMap = [NSMutableDictionary dictionary];
            for (NSURL *u in nova) forte.shuffledToOriginalMap[u] = u;
            [forte prefetchNextTrack];
            [forte.descobertas refazerSeAVista];
            #ifdef DEBUG
            NSLog(@"[Aleatório] lista encadeada por semelhança a partir de %@", ordenada.firstObject.lastPathComponent);
            #endif
        });
    });
}

// Artista, título, álbum e lugar no álbum de cada faixa de uma lista: da
// fonoteca para os ficheiros, do mapa do catálogo para as linhas do Música, da
// identificação do disco para o CD. Lê-se uma vez por lista, quando a janela
// pede, só o que ainda não se sabe.
- (void)lerInfoDaLista:(NSArray<NSURL *> *)faixas {
    if (!self.listaInfo) self.listaInfo = [NSMutableDictionary dictionary];
    NSMutableArray<NSURL *> *ficheiros = [NSMutableArray array], *doMusica = [NSMutableArray array];
    for (NSURL *u in faixas) {
        NSString *chave = ZPChaveDaLinha(u);
        if (self.listaInfo[chave]) continue;
        NSDictionary *cd = self.cdFaixas[u.path];
        if (cd) {
            self.listaInfo[chave] = @[cd[@"artista"] ?: @"", cd[@"titulo"] ?: @"", cd[@"album"] ?: @"",
                                      [NSString stringWithFormat:@"%04ld", (long)[cd[@"numero"] integerValue]]];
        } else if (ZPPidDaLinha(u)) [doMusica addObject:u];
        else [ficheiros addObject:u];
    }
    NSString *pasta = [self loadSongsDirectoryPath];
    sqlite3 *db = NULL;
    if (ficheiros.count && sqlite3_open_v2([pasta stringByAppendingPathComponent:@".fonoteca.sqlite"].fileSystemRepresentation, &db, SQLITE_OPEN_READONLY, NULL) == SQLITE_OK) {
        sqlite3_busy_timeout(db, 2000);
        sqlite3_stmt *s = NULL;
        if (sqlite3_prepare_v2(db, "SELECT m.artista, m.titulo, m.album, COALESCE(m.disco, 1), COALESCE(m.faixa, 0)"
                                   " FROM ficheiros f JOIN musicas m ON m.id = f.musica WHERE f.caminho = ?", -1, &s, NULL) == SQLITE_OK) {
            for (NSURL *u in ficheiros) {
                NSString *chave = ZPChaveDaLinha(u);
                sqlite3_bind_text(s, 1, chave.UTF8String, -1, SQLITE_TRANSIENT);
                if (sqlite3_step(s) == SQLITE_ROW) {
                    const char *a = (const char *)sqlite3_column_text(s, 0), *t = (const char *)sqlite3_column_text(s, 1), *b = (const char *)sqlite3_column_text(s, 2);
                    self.listaInfo[chave] = @[a ? @(a) : @"", t ? @(t) : @"", b ? @(b) : @"",
                                              [NSString stringWithFormat:@"%03d.%04d", sqlite3_column_int(s, 3), sqlite3_column_int(s, 4)]];
                }
                sqlite3_reset(s);
                sqlite3_clear_bindings(s);
            }
        }
        sqlite3_finalize(s);
    }
    sqlite3_close(db);
    db = NULL;
    if (doMusica.count && sqlite3_open_v2([pasta stringByAppendingPathComponent:@".mapa-do-catalogo.sqlite"].fileSystemRepresentation, &db, SQLITE_OPEN_READONLY, NULL) == SQLITE_OK) {
        sqlite3_busy_timeout(db, 2000);
        sqlite3_stmt *s = NULL;
        if (sqlite3_prepare_v2(db, "SELECT artista, titulo, album FROM faixas WHERE pid = ?", -1, &s, NULL) == SQLITE_OK) {
            for (NSURL *u in doMusica) {
                sqlite3_bind_text(s, 1, ZPPidDaLinha(u).UTF8String, -1, SQLITE_TRANSIENT);
                if (sqlite3_step(s) == SQLITE_ROW) {
                    const char *a = (const char *)sqlite3_column_text(s, 0), *t = (const char *)sqlite3_column_text(s, 1), *b = (const char *)sqlite3_column_text(s, 2);
                    self.listaInfo[ZPChaveDaLinha(u)] = @[a ? @(a) : @"", t ? @(t) : @"", b ? @(b) : @"", @""];
                }
                sqlite3_reset(s);
                sqlite3_clear_bindings(s);
            }
        }
        sqlite3_finalize(s);
    }
    sqlite3_close(db);
    // O que não se encontrou fica com o nome que a caixa das músicas mostra,
    // e o caminho a desempatar (a pasta do álbum e o número da faixa).
    for (NSURL *u in faixas) {
        NSString *chave = ZPChaveDaLinha(u);
        if (self.listaInfo[chave]) continue;
        NSString *nome = u.lastPathComponent.stringByDeletingPathExtension;
        if ([nome hasPrefix:@"♫ "]) nome = [nome substringFromIndex:2];
        self.listaInfo[chave] = @[@"", nome ?: @"", @"", chave];
    }
}

- (NSArray<NSArray<NSString *> *> *)proximasDaLista {
    NSArray<NSURL *> *fila = [self filaInteiraDe:[self currentPlaybackList] guardada:self.listaFila desmarcadas:self.listaDesmarcadas];
    self.listaFila = fila;
    [self lerInfoDaLista:fila];
    NSMutableArray<NSArray<NSString *> *> *proximas = [NSMutableArray arrayWithCapacity:fila.count];
    for (NSURL *url in fila) {
        NSString *chave = ZPChaveDaLinha(url);
        NSArray<NSString *> *p = self.listaInfo[chave];
        [proximas addObject:@[chave, [self replaceSingleQuoteAndSmartQuotes:p[0]], [self replaceSingleQuoteAndSmartQuotes:p[1]],
                              [self replaceSingleQuoteAndSmartQuotes:p[2]], [self.listaDesmarcadas containsObject:chave] ? @"0" : @"1", p[3]]];
    }
    return proximas;
}

// A janela mexeu na fila de uma lista. O que já tocou neste ciclo fica; depois
// vêm as marcadas, pela ordem nova. Com o aleatório é o baralho que muda (a
// caixa das músicas continua com a lista toda); sem ele é a própria lista, e
// as desmarcadas saem da caixa até ao ciclo seguinte.
- (void)filaDaListaPassaASer:(NSArray<NSString *> *)chaves desmarcadas:(NSSet<NSString *> *)desmarcadas {
    NSArray<NSURL *> *lista = [self currentPlaybackList];
    NSArray<NSURL *> *inteira = [self filaInteiraDe:lista guardada:self.listaFila desmarcadas:self.listaDesmarcadas];
    NSMutableDictionary<NSString *, NSURL *> *porChave = [NSMutableDictionary dictionary];
    for (NSURL *u in inteira) porChave[ZPChaveDaLinha(u)] = u;
    NSMutableArray<NSURL *> *fila = [NSMutableArray array];
    for (NSString *chave in chaves) {
        NSURL *u = porChave[chave];
        if (u) { [fila addObject:u]; [porChave removeObjectForKey:chave]; }
    }
    for (NSURL *u in inteira) if (porChave[ZPChaveDaLinha(u)]) [fila addObject:u];
    self.listaFila = fila;
    self.listaDesmarcadas = [desmarcadas mutableCopy];
    self.listaProximoBaralho = nil;   // tirado contra a última faixa deste ciclo, que pode ter mudado
    NSInteger actual = self.currentTrackIndex;
    NSMutableArray<NSURL *> *nova = actual >= 0 ? [[lista subarrayWithRange:NSMakeRange(0, MIN((NSUInteger)actual + 1, lista.count))] mutableCopy]
                                                : [NSMutableArray array];
    for (NSURL *u in fila) if (![desmarcadas containsObject:ZPChaveDaLinha(u)]) [nova addObject:u];
    if (self.isShuffleModeActive) {
        self.shuffledTracks = nova;
    } else {
        self.audioFiles = nova;
        [self createComboBox];
        [self.songComboBox selectItemAtIndex:[self comboBoxIndexForCurrentTrack]];
    }
    // A que vem a seguir pode ser outra: o adiantamento refaz-se.
    [self prefetchNextTrack];
    [self.descobertas refazerSeAVista];
}

#pragma mark A seguir: o protocolo da janela

- (NSArray<NSArray<NSString *> *> *)proximasDaFila {
    if ([self haEstacaoCorrente]) return [self proximasDaEstacao];
    if ([self haListaCorrente]) return [self proximasDaLista];
    return nil;
}

- (void)filaPassaASer:(NSArray<NSString *> *)chaves desmarcadas:(NSSet<NSString *> *)desmarcadas
                subiu:(NSString *)subiu desceu:(NSString *)desceu {
    // Para o génio, os gestos contam tanto nas listas como nas estações.
    NSSet<NSString *> *antes = [self haEstacaoCorrente] ? [NSSet setWithSet:self.estacaoDesmarcadas ?: [NSSet set]]
                             : [self haListaCorrente] ? [self.listaDesmarcadas copy] : desmarcadas;
    for (NSString *chave in desmarcadas) if (![antes containsObject:chave]) ZPLembrar(@"desmarcou", chave, self.listaNome, -1);
    for (NSString *chave in antes) if (![desmarcadas containsObject:chave]) ZPLembrar(@"marcou", chave, self.listaNome, -1);
    if (subiu) ZPLembrar(@"subiu", subiu, self.listaNome, -1);
    if (desceu) ZPLembrar(@"desceu", desceu, self.listaNome, -1);
    if ([self haEstacaoCorrente]) [self filaDaEstacaoPassaASer:chaves desmarcadas:desmarcadas subiu:subiu desceu:desceu];
    else if ([self haListaCorrente]) [self filaDaListaPassaASer:chaves desmarcadas:desmarcadas];
    else NSBeep();
}

- (NSUInteger)cicloDaFila {
    return self.cicloDaFilaActual;
}

- (BOOL)filaEhUmaEstacao {
    return [self haEstacaoCorrente];
}

// Guardar e Guardar como…, como num documento: o primeiro Guardar pergunta o
// nome e o sítio (por omissão a pasta Listas da fonoteca), os seguintes
// escrevem no mesmo ficheiro sem perguntar; o Guardar como… pergunta sempre.
- (IBAction)guardarEstacao:(id)sender {
    if (![self haEstacaoCorrente]) return;
    if (self.estacaoFicheiro) [self escreverEstacaoEm:self.estacaoFicheiro];
    else [self guardarEstacaoComo:sender];
}

- (IBAction)guardarEstacaoComo:(id)sender {
    if (![self haEstacaoCorrente]) return;
    NSArray<NSURL *> *estacao = self.estacaoCorrente;
    NSSavePanel *painel = [NSSavePanel savePanel];
    painel.allowedContentTypes = @[[UTType typeWithFilenameExtension:@"m3u8"]];
    if (self.estacaoFicheiro) {
        painel.directoryURL = self.estacaoFicheiro.URLByDeletingLastPathComponent;
        painel.nameFieldStringValue = self.estacaoFicheiro.lastPathComponent;
    } else {
        NSString *nome = [[self.estacaoNome ?: @"Estação" stringByReplacingOccurrencesOfString:@"/" withString:@"-"]
                          stringByReplacingOccurrencesOfString:@":" withString:@"-"];
        painel.nameFieldStringValue = [nome stringByAppendingPathExtension:@"m3u8"];
        NSString *listas = [[self loadSongsDirectoryPath] stringByAppendingPathComponent:@"Listas"];
        BOOL pasta = NO;
        if ([[NSFileManager defaultManager] fileExistsAtPath:listas isDirectory:&pasta] && pasta) {
            painel.directoryURL = [NSURL fileURLWithPath:listas isDirectory:YES];
        }
    }
    void (^guardar)(NSModalResponse) = ^(NSModalResponse resposta) {
        // Se entretanto a lista em vigor passou a ser outra, já não é esta estação.
        if (resposta != NSModalResponseOK || !painel.URL || self.estacaoCorrente != estacao) return;
        [self escreverEstacaoEm:painel.URL];
    };
    NSWindow *janela = self.view.window;
    if (janela) [painel beginSheetModalForWindow:janela completionHandler:guardar];
    else guardar([painel runModal]);
}

- (void)escreverEstacaoEm:(NSURL *)ficheiro {
    NSMutableArray<NSString *> *caminhos = [NSMutableArray arrayWithCapacity:self.estacaoCorrente.count];
    for (NSURL *faixa in self.estacaoCorrente) [caminhos addObject:ZPLinhaDoURL(faixa)];
    if ([M3UPlaylist saveToFile:ficheiro.path withPlaylist:caminhos]) {
        self.estacaoFicheiro = ficheiro;
        [[NSDocumentController sharedDocumentController] noteNewRecentDocumentURL:ficheiro];
    } else {
        [self avisarDaEstacao:NSLocalizedString(@"station_save_failed", @"Não foi possível guardar a estação.") pormenor:ficheiro.path];
    }
}

// As assinaturas são um processo: o «actualizar» faz o esboço de cada música
// nova (três janelas), e o «refinar» vai-as passando a finas (quinze), aos
// poucos e em fundo. O vectorizar pede ele próprio a prioridade mínima de
// processador e de disco, e cede a quem toca; aqui só se escolhe quando: de
// meia em meia hora corre 25 minutos, a não ser que se esteja a gravar, que o
// Mac esteja em modo de pouca energia, ou que outro vectorizar esteja a correr.
- (void)comecarARefinarAssinaturas {
    if (self.relogioDeRefinar) return;
    __weak typeof(self) fraco = self;
    self.relogioDeRefinar = [NSTimer scheduledTimerWithTimeInterval:30 * 60 repeats:YES block:^(NSTimer *t) {
        [fraco refinarAssinaturas];
        [fraco porAJoanaAEstudar];
    }];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(120 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [fraco refinarAssinaturas];
        [fraco porAJoanaAEstudar];
    });
}

#pragma mark O génio

// O génio é um executável à parte (fonte em genio/genio.swift, feito pelo
// genio/compilar.sh): aprende o gosto com as audições, as listas e os gestos,
// põe por ordem a lista ou a estação que se lhe der (Estação curada) e conversa.
// As propostas diárias saíram a 2027-01-01, a pedido do ZP.
// Tudo o que escreve fica em genio/, na pasta de dados da aplicação.
static NSURL *ZPPastaDoGenio(void) {
    return [[[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject
            URLByAppendingPathComponent:@"tocaTintas/genio" isDirectory:YES];
}

// A memória: uma linha por gesto (tocou, saltou, desmarcou, marcou, subiu,
// desceu), sempre a acrescentar. A parte ouvida só vai nos saltos (≥ 0).
static void ZPLembrar(NSString *gesto, NSString *faixa, NSString *lista, double parte) {
    if (!faixa.length) return;
    static dispatch_queue_t fila;
    static dispatch_once_t uma;
    dispatch_once(&uma, ^{ fila = dispatch_queue_create("tocaTintas.memoria", dispatch_queue_attr_make_with_qos_class(NULL, QOS_CLASS_UTILITY, 0)); });
    NSMutableDictionary *linha = [@{ @"quando": [NSISO8601DateFormatter stringFromDate:[NSDate date] timeZone:[NSTimeZone timeZoneWithName:@"UTC"]
                                                                        formatOptions:NSISO8601DateFormatWithInternetDateTime],
                                     @"gesto": gesto, @"faixa": faixa } mutableCopy];
    if (lista.length) linha[@"lista"] = lista;
    if (parte >= 0) linha[@"parte"] = @(round(MIN(parte, 1.0) * 100.0) / 100.0);
    dispatch_async(fila, ^{
        NSMutableData *dados = [[NSJSONSerialization dataWithJSONObject:linha options:NSJSONWritingSortedKeys | NSJSONWritingWithoutEscapingSlashes error:NULL] mutableCopy];
        if (!dados) return;
        [dados appendBytes:"\n" length:1];
        [[NSFileManager defaultManager] createDirectoryAtURL:ZPPastaDoGenio() withIntermediateDirectories:YES attributes:nil error:NULL];
        NSFileHandle *f = ZPRegistoParaAcrescentar([ZPPastaDoGenio() URLByAppendingPathComponent:@"memoria.jsonl"].path);
        [f writeData:dados error:NULL];
        [f closeFile];
    });
}

// O estudo, uma vez por dia: que fados partilham a música, o que não soa ao
// género que traz escrito, e o que há a perguntar sobre isso. Fica tudo em
// genio/memoria.sqlite; as perguntas fá-las a Joana na janela delas.
- (void)porAJoanaAEstudar {
    static NSString *const kUltimoEstudo = @"ZPUltimoEstudoDaJoana";
    if (self.genioTask || self.curaTask || self.isRecording || self.conversa.window.visible || self.joana.acordada || NSProcessInfo.processInfo.lowPowerModeEnabled) return;   // um modelo de cada vez na memória
    NSDate *ultimo = [[NSUserDefaults standardUserDefaults] objectForKey:kUltimoEstudo];
    if ([ultimo isKindOfClass:[NSDate class]] && [[NSCalendar currentCalendar] isDateInToday:ultimo]) { [self perguntaDoDia]; [self porAJoanaALerAWikipedia]; return; }
    NSURL *genio = [[NSBundle mainBundle] URLForResource:@"genio" withExtension:nil];
    NSString *pasta = [self loadSongsDirectoryPath];
    NSFileManager *fm = [NSFileManager defaultManager];
    if (!genio || ![fm fileExistsAtPath:[pasta stringByAppendingPathComponent:@".fonoteca.sqlite"]]) return;
    [fm createDirectoryAtURL:ZPPastaDoGenio() withIntermediateDirectories:YES attributes:nil error:NULL];
    NSString *registo = [ZPPastaDoGenio() URLByAppendingPathComponent:@"genio.log"].path;
    [fm createFileAtPath:registo contents:nil attributes:nil];   // só o da última vez
    NSFileHandle *log = ZPRegistoParaAcrescentar(registo);
    NSTask *task = [[NSTask alloc] init];
    task.executableURL = genio;
    task.arguments = @[@"estudar", pasta];
    task.standardInput = [NSFileHandle fileHandleWithNullDevice];
    task.standardOutput = log ?: [NSFileHandle fileHandleWithNullDevice];
    task.standardError = log ?: [NSFileHandle fileHandleWithNullDevice];
    __weak typeof(self) fraco = self;
    task.terminationHandler = ^(NSTask *acabou) {
        [log closeFile];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (fraco.genioTask == acabou) fraco.genioTask = nil;
            // Interrompido por uma gravação, tenta-se outra vez na meia hora seguinte.
            if (acabou.terminationReason != NSTaskTerminationReasonExit) return;
            [[NSUserDefaults standardUserDefaults] setObject:[NSDate date] forKey:kUltimoEstudo];
            [fraco perguntaDoDia];
        });
    };
    NSError *erro = nil;
    if (![task launchAndReturnError:&erro]) { NSLog(@"[Génio] %@", erro.localizedDescription); [log closeFile]; return; }
    self.genioTask = task;
}

// Com o estudo do dia feito, vinte artistas da fonoteca por cada meia hora: lê as
// páginas deles na Wikipédia, com vagar e sem modelo nenhum. Quando não há mais
// ninguém por ver, só torna a perguntar no dia seguinte.
- (void)porAJoanaALerAWikipedia {
    [self mandarAJoanaLer:@[@"wikipedia", [self loadSongsDirectoryPath], @"--quantos", @"20"] registo:@"wikipedia.log" tudoLido:@"ZPWikipediaTudoLido"
                   depois:^(ZPPrincipal *eu) { [eu porAJoanaALerAsBibliografias]; }];
}

// A seguir aos artistas, um artigo sobre um estilo e seis das obras que eles citam, se estiverem abertas: vão para genio/livros/Estudo.
- (void)porAJoanaALerAsBibliografias {
    if (self.curaTask || self.isRecording || self.conversa.window.visible || self.joana.acordada) return;
    [self mandarAJoanaLer:@[@"bibliografias", [self loadSongsDirectoryPath], @"--artigos", @"1", @"--quantos", @"6"] registo:@"bibliografias.log" tudoLido:@"ZPBibliografiasTudoLido" depois:nil];
}

- (void)mandarAJoanaLer:(NSArray<NSString *> *)argumentos registo:(NSString *)nomeDoRegisto tudoLido:(NSString *)kTudoLido depois:(void (^)(ZPPrincipal *eu))depois {
    if (self.genioTask) return;
    NSDate *tudo = [[NSUserDefaults standardUserDefaults] objectForKey:kTudoLido];
    if ([tudo isKindOfClass:[NSDate class]] && [[NSCalendar currentCalendar] isDateInToday:tudo]) { if (depois) depois(self); return; }
    NSURL *genio = [[NSBundle mainBundle] URLForResource:@"genio" withExtension:nil];
    if (!genio) return;
    NSString *registo = [ZPPastaDoGenio() URLByAppendingPathComponent:nomeDoRegisto].path;
    [[NSFileManager defaultManager] createFileAtPath:registo contents:nil attributes:nil];   // só o da última vez
    NSFileHandle *log = ZPRegistoParaAcrescentar(registo);
    NSTask *task = [[NSTask alloc] init];
    task.executableURL = genio;
    task.arguments = argumentos;
    task.standardInput = [NSFileHandle fileHandleWithNullDevice];
    task.standardOutput = log ?: [NSFileHandle fileHandleWithNullDevice];
    task.standardError = log ?: [NSFileHandle fileHandleWithNullDevice];
    __weak typeof(self) fraco = self;
    task.terminationHandler = ^(NSTask *acabou) {
        [log closeFile];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (fraco.genioTask == acabou) fraco.genioTask = nil;
            if (acabou.terminationReason == NSTaskTerminationReasonExit && acabou.terminationStatus == 3) [[NSUserDefaults standardUserDefaults] setObject:[NSDate date] forKey:kTudoLido];
            if (acabou.terminationReason == NSTaskTerminationReasonExit && depois && fraco) depois(fraco);
        });
    };
    NSError *erro = nil;
    if (![task launchAndReturnError:&erro]) { NSLog(@"[Génio] %@", erro.localizedDescription); [log closeFile]; return; }
    self.genioTask = task;
}

#pragma mark A estação curada

- (BOOL)haFilaParaCurar {
    return [self haEstacaoCorrente] || (self.listaDeFicheiro && [self haListaCorrente]);
}

// Reprodução ▸ Génio ▸ Estação curada: a Joana põe por ordem a lista ou a estação
// que está em vigor; sem nenhuma, pergunta por uma lista.
- (void)estacaoCurada:(id)sender {
    if (self.curaTask || self.isRecording) { NSBeep(); return; }
    if ([self haFilaParaCurar]) { [self curarAFila:YES]; return; }
    NSOpenPanel *painel = [NSOpenPanel openPanel];
    NSMutableArray<UTType *> *tipos = [NSMutableArray array];
    for (NSString *e in @[@"m3u8", @"m3u"]) { UTType *t = [UTType typeWithFilenameExtension:e]; if (t) [tipos addObject:t]; }
    painel.allowedContentTypes = tipos;
    painel.message = NSLocalizedString(@"curated_choose", @"Que lista há-de a Joana pôr por ordem?");
    painel.directoryURL = [NSURL fileURLWithPath:[[self loadSongsDirectoryPath] stringByAppendingPathComponent:@"Listas"] isDirectory:YES];
    __weak typeof(self) fraco = self;
    [painel beginWithCompletionHandler:^(NSModalResponse resposta) {
        __strong typeof(fraco) forte = fraco;
        if (resposta != NSModalResponseOK || !painel.URL || !forte) return;
        [forte loadM3UPlaylist:painel.URL];
        if ([forte haFilaParaCurar]) [forte curarAFila:YES]; else NSBeep();
    }];
}

// A faixa em curso fica onde está e a reprodução não dá por nada: muda só o que
// ainda não tocou. Não entra nem sai nenhuma; as desmarcadas em «A seguir» não
// contam, e ficam no fim da janela. O ficheiro da lista não é alterado.
- (void)curarAFila:(BOOL)pedida {
    if (self.curaTask || self.isRecording || ![self haFilaParaCurar]) return;
    NSURL *genio = [[NSBundle mainBundle] URLForResource:@"genio" withExtension:nil];
    NSString *pasta = [self loadSongsDirectoryPath];
    NSMutableArray<NSString *> *marcadas = [NSMutableArray array], *fora = [NSMutableArray array];
    for (NSArray<NSString *> *f in [self proximasDaFila]) [[f[4] isEqualToString:@"1"] ? marcadas : fora addObject:f[0]];
    if (!genio || marcadas.count < 3) { if (pedida) NSBeep(); return; }
    NSArray<NSURL *> *lista = [self currentPlaybackList];
    NSString *emCurso = self.currentTrackIndex >= 0 && self.currentTrackIndex < (NSInteger)lista.count ? ZPChaveDaLinha(lista[self.currentTrackIndex]) : nil;
    NSArray<NSString *> *linhas = emCurso ? [@[emCurso] arrayByAddingObjectsFromArray:marcadas] : marcadas;
    NSString *ficheiro = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"tocaTintas-curar-%@.txt", NSUUID.UUID.UUIDString]];
    if (![[linhas componentsJoinedByString:@"\n"] writeToFile:ficheiro atomically:YES encoding:NSUTF8StringEncoding error:NULL]) { if (pedida) NSBeep(); return; }
    NSTask *task = [[NSTask alloc] init];
    task.executableURL = genio;
    task.arguments = emCurso ? @[@"curar", pasta, ficheiro, @"--fixa"] : @[@"curar", pasta, ficheiro];
    NSPipe *saida = [NSPipe pipe];
    task.standardInput = [NSFileHandle fileHandleWithNullDevice];
    task.standardOutput = saida;
    task.standardError = [NSFileHandle fileHandleWithNullDevice];
    NSError *erro = nil;
    if (![task launchAndReturnError:&erro]) {
        [[NSFileManager defaultManager] removeItemAtPath:ficheiro error:NULL];
        NSLog(@"[Génio] %@", erro.localizedDescription);
        if (pedida) NSBeep();
        return;
    }
    self.curaTask = task;
    const BOOL eraEstacao = [self haEstacaoCorrente];
    const id marca = eraEstacao ? (id)self.estacaoInfo : (id)self.listaDoCiclo;   // a mesma estação, ou a mesma lista
    const NSUInteger ciclo = self.cicloDaFilaActual;
    __weak typeof(self) fraco = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSData *dados = [saida.fileHandleForReading readDataToEndOfFile];
        [task waitUntilExit];
        [[NSFileManager defaultManager] removeItemAtPath:ficheiro error:NULL];
        NSMutableArray<NSString *> *ordem = [NSMutableArray array];
        for (NSString *l in [[[NSString alloc] initWithData:dados encoding:NSUTF8StringEncoding] componentsSeparatedByString:@"\n"]) if (l.length) [ordem addObject:l];
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(fraco) forte = fraco;
            if (!forte) return;
            if (forte.curaTask == task) forte.curaTask = nil;
            if (task.terminationReason == NSTaskTerminationReasonUncaughtSignal && forte.isRecording) return;   // parou-a uma gravação
            if (task.terminationReason != NSTaskTerminationReasonExit || task.terminationStatus != 0 || ![[NSSet setWithArray:ordem] isEqualToSet:[NSSet setWithArray:linhas]]) {
                NSLog(@"[Génio] curar saiu com %d, %lu de %lu faixas", task.terminationStatus, (unsigned long)ordem.count, (unsigned long)linhas.count);
                if (pedida) [forte avisarDaEstacao:NSLocalizedString(@"curated_failed", @"A Joana não conseguiu pôr esta lista por ordem.") pormenor:@""];
                return;
            }
            // Entretanto passou-se a outra lista, a outra estação ou a outra volta.
            if (![forte haFilaParaCurar] || [forte haEstacaoCorrente] != eraEstacao || forte.cicloDaFilaActual != ciclo
                || (eraEstacao ? (id)forte.estacaoInfo : (id)forte.listaDoCiclo) != marca) return;
            if (emCurso) [ordem removeObject:emCurso];
            [ordem addObjectsFromArray:fora];
            // As que já tocaram entretanto, estas ignoram-nas.
            if (eraEstacao) {
                [forte filaDaEstacaoPassaASer:ordem desmarcadas:[forte.estacaoDesmarcadas copy] ?: [NSSet set] subiu:nil desceu:nil];
                forte.estacaoCurada = YES;
            } else {
                [forte filaDaListaPassaASer:ordem desmarcadas:[forte.listaDesmarcadas copy] ?: [NSSet set]];
                forte.listaCurada = YES;
            }
            if (pedida) [forte mostrarDescobertas:nil];
        });
    });
}

// A linha que está a tocar, como as listas a escrevem; nil se nada toca.
- (nullable NSString *)linhaATocar {
    if (self.pidDoMusicaDaLista) return [@"musica:" stringByAppendingString:self.pidDoMusicaDaLista];
    return [self isPlaybackEngaged] && self.currentTrackURL ? ZPChaveDaLinha(self.currentTrackURL) : nil;
}

- (ZPJoana *)aJoana {
    if (!self.joana) {
        __weak typeof(self) fraco = self;
        self.joana = [[ZPJoana alloc] initComPasta:[self loadSongsDirectoryPath]];
        self.joana.aGravar = ^BOOL { return fraco.isRecording; };
        // O estudo carrega os mesmos modelos: a par da conversa, ficavam duas vezes na
        // memória. Interrompido assim, não conta como feito e recomeça noutra meia hora.
        self.joana.antesDosModelos = ^{ [fraco.genioTask terminate]; };
        self.joana.dizer = ^(NSString *texto) {
            if (texto.length) [fraco dizer:texto]; else [fraco calarAJoana];
        };
        self.joana.lerSafari = ^NSArray<NSString *> *(NSInteger *erro) { return ZPAbaDoSafari(erro); };
    }
    return self.joana;
}

- (void)falarComAJoana:(id)sender {
    if (!self.conversa) {
        __weak typeof(self) fraco = self;
        self.conversa = [[ZPConversaWindowController alloc] initComJoana:[self aJoana]];
        self.conversa.aTocar = ^NSString *{ return [fraco linhaATocar]; };
        self.conversa.tocarLista = ^(NSURL *lista) { [fraco loadM3UPlaylist:lista]; };
        self.joana.conversa = self.conversa;
    }
    [self.conversa showWindow:self];
    [self.conversa.window makeKeyAndOrderFront:self];
}

- (ZPPerguntasWindowController *)asPerguntas {
    if (!self.perguntas) {
        self.perguntas = [[ZPPerguntasWindowController alloc] initComJoana:[self aJoana]];
        self.joana.perguntas = self.perguntas;
    }
    return self.perguntas;
}

- (void)verAsPerguntas:(id)sender { [[self asPerguntas] trazerPergunta:NO]; }

// Ela reparou em qualquer coisa que ele acabou de fazer: pergunta já.
- (void)trazerPergunta { if (!self.isRecording) [[self asPerguntas] trazerPergunta:YES]; }

// Das outras, uma por dia; fechada a janela, só volta no dia seguinte.
- (void)perguntaDoDia {
    static NSString *const kUltimaPergunta = @"ZPUltimaPerguntaDaJoana";
    NSDate *ultima = [[NSUserDefaults standardUserDefaults] objectForKey:kUltimaPergunta];
    if (self.isRecording || self.perguntas.window.visible || ([ultima isKindOfClass:[NSDate class]] && [[NSCalendar currentCalendar] isDateInToday:ultima])) return;
    [[NSUserDefaults standardUserDefaults] setObject:[NSDate date] forKey:kUltimaPergunta];
    [self trazerPergunta];
}

- (void)encherOMenuDoGenio {
    [self.menuDoGenio removeAllItems];
    NSMenuItem *curada = [[NSMenuItem alloc] initWithTitle:self.curaTask ? NSLocalizedString(@"curated_working", @"A pôr por ordem…")
                                                                          : NSLocalizedString(@"curated_menu", @"Estação curada")
                                                    action:self.curaTask || self.isRecording ? NULL : @selector(estacaoCurada:) keyEquivalent:@""];
    curada.target = self;
    curada.subtitle = self.curaTask ? nil : [self haEstacaoCorrente] ? self.estacaoNome : [self haFilaParaCurar] ? self.listaNome : NSLocalizedString(@"curated_pick", @"Escolher uma lista…");
    [self.menuDoGenio addItem:curada];
    [self.menuDoGenio addItem:[NSMenuItem separatorItem]];
    NSMenuItem *falar = [[NSMenuItem alloc] initWithTitle:NSLocalizedString(@"talk_menu", @"Falar com a Joana…")
                                                   action:self.isRecording ? NULL : @selector(falarComAJoana:) keyEquivalent:@""];
    falar.target = self;
    [self.menuDoGenio addItem:falar];
    NSMenuItem *perguntas = [[NSMenuItem alloc] initWithTitle:NSLocalizedString(@"ask_menu", @"Perguntas da Joana…")
                                                       action:self.isRecording ? NULL : @selector(verAsPerguntas:) keyEquivalent:@""];
    perguntas.target = self;
    [self.menuDoGenio addItem:perguntas];
    [self.menuDoGenio addItem:[NSMenuItem separatorItem]];
    NSMenuItem *ensinar = [[NSMenuItem alloc] initWithTitle:self.licaoTask ? NSLocalizedString(@"genius_reading", @"A Joana está a ler…")
                                                                           : NSLocalizedString(@"genius_teach", @"Ensinar à Joana a página do Safari")
                                                     action:self.licaoTask || self.isRecording ? NULL : @selector(ensinarAJoana:) keyEquivalent:@""];
    ensinar.target = self;
    [self.menuDoGenio addItem:ensinar];
    NSMenuItem *livros = [[NSMenuItem alloc] initWithTitle:NSLocalizedString(@"talk_books", @"Livros da Joana no Finder")
                                                    action:@selector(verOsLivros:) keyEquivalent:@""];
    livros.target = self;
    [self.menuDoGenio addItem:livros];
    NSURL *licoes = [ZPPastaDoGenio() URLByAppendingPathComponent:@"licoes" isDirectory:YES];
    if ([[NSFileManager defaultManager] contentsOfDirectoryAtPath:licoes.path error:NULL].count) {
        NSMenuItem *ver = [[NSMenuItem alloc] initWithTitle:NSLocalizedString(@"genius_lessons", @"Ver as lições no Finder")
                                                     action:@selector(verAsLicoes:) keyEquivalent:@""];
        ver.target = self;
        [self.menuDoGenio addItem:ver];
    }
}

// Os PDF que lá estiverem, lê-os ela no estudo seguinte.
- (void)verOsLivros:(id)sender {
    NSURL *livros = [ZPPastaDoGenio() URLByAppendingPathComponent:@"livros" isDirectory:YES];
    [[NSFileManager defaultManager] createDirectoryAtURL:livros withIntermediateDirectories:YES attributes:nil error:NULL];
    [[NSWorkspace sharedWorkspace] openURL:livros];
}

- (void)verAsLicoes:(id)sender {
    [[NSWorkspace sharedWorkspace] openURL:[ZPPastaDoGenio() URLByAppendingPathComponent:@"licoes" isDirectory:YES]];
}

// A aba que o Safari tem à frente: @[endereço, título, texto]. O Safari dá o
// texto por AppleScript, sem JavaScript; da primeira vez o macOS pede licença.
// Não se abre o Safari se estiver fechado. Thread principal.
static NSArray<NSString *> *ZPAbaDoSafari(NSInteger *erroDado) {
    if (erroDado) *erroDado = 0;
    if (![NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.apple.Safari"].count) return nil;
    NSAppleScript *pergunta = [[NSAppleScript alloc] initWithSource:
        @"with timeout of 15 seconds\n"
         "tell application id \"com.apple.Safari\"\n"
         "if (count of windows) is 0 then return {}\n"
         "set aba to current tab of front window\n"
         "return {URL of aba, name of aba, text of aba}\n"
         "end tell\n"
         "end timeout"];
    NSDictionary *erro = nil;
    NSAppleEventDescriptor *r = [pergunta executeAndReturnError:&erro];
    if (!r) {
        NSLog(@"[Génio] O Safari não respondeu: %@", erro[NSAppleScriptErrorMessage] ?: erro);
        if (erroDado) *erroDado = [erro[NSAppleScriptErrorNumber] integerValue];
        return nil;
    }
    if (r.numberOfItems != 3) return nil;
    NSMutableArray<NSString *> *aba = [NSMutableArray array];
    for (NSInteger k = 1; k <= 3; ++k) [aba addObject:[r descriptorAtIndex:k].stringValue ?: @""];
    return aba;
}

// Uma lição: a página que o Safari tem à frente. O tocaTintas não vai à rede
// buscar nada: só lê o que quem ouve tem aberto, e só quando lho pedem. O
// «genio aprender» tira os discos, os termos da crítica e de onde ela fala, a
// Joana diz o que percebeu, e só se guarda (em genio/licoes) com o acordo de
// quem a ensina.
- (void)ensinarAJoana:(id)sender {
    if (self.licaoTask || self.isRecording) return;
    NSInteger recusa = 0;
    NSArray<NSString *> *aba = ZPAbaDoSafari(&recusa);
    NSString *texto = aba[2];
    if (texto.length < 200) {
        [self avisarDaEstacao:NSLocalizedString(@"genius_nothing", @"A Joana não conseguiu ler o Safari.")
                     pormenor:recusa == -1743 ? NSLocalizedString(@"genius_denied", @"Falta a licença: Definições do Sistema ▸ Privacidade e Segurança ▸ Automatização ▸ tocaTintas ▸ Safari.")
                                              : NSLocalizedString(@"genius_nothing_info", @"Abre no Safari a página que lhe queres mostrar, deixa essa aba à frente e volta a tentar.")];
        return;
    }
    NSURL *genio = [[NSBundle mainBundle] URLForResource:@"genio" withExtension:nil];
    NSString *raiz = [NSTemporaryDirectory() stringByAppendingPathComponent:[@"tocaTintas-licao-" stringByAppendingString:NSUUID.UUID.UUIDString]];
    NSString *entrada = [raiz stringByAppendingPathExtension:@"txt"], *saida = [raiz stringByAppendingPathExtension:@"json"];
    if (!genio || ![texto writeToFile:entrada atomically:YES encoding:NSUTF8StringEncoding error:NULL]) { NSBeep(); return; }
    NSTask *task = [[NSTask alloc] init];
    task.executableURL = genio;
    task.arguments = @[@"aprender", entrada, @"--saida", saida, @"--origem", aba[0], @"--titulo", aba[1]];
    task.standardInput = task.standardOutput = task.standardError = [NSFileHandle fileHandleWithNullDevice];
    __weak typeof(self) fraco = self;
    task.terminationHandler = ^(NSTask *acabou) {
        [[NSFileManager defaultManager] removeItemAtPath:entrada error:NULL];
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(fraco) forte = fraco;
            if (!forte || forte.licaoTask != acabou) return;
            forte.licaoTask = nil;
            NSData *dados = [NSData dataWithContentsOfFile:saida];
            NSDictionary *licao = dados ? [NSJSONSerialization JSONObjectWithData:dados options:0 error:NULL] : nil;
            if (acabou.terminationReason == NSTaskTerminationReasonUncaughtSignal) return;   // interrompida por uma gravação
            if (acabou.terminationStatus == 3 && !forte.isRecording) {   // sem discos, é prosa: uma vida, a história de um fado
                [forte lerOTextoDaPagina:aba];
                return;
            }
            if (acabou.terminationStatus != 0 || !licao) {
                [forte avisarDaEstacao:NSLocalizedString(@"genius_not_learnt", @"A Joana não aprendeu nada com esta página.")
                              pormenor:acabou.terminationStatus == 4 ? NSLocalizedString(@"genius_no_model", @"A Apple Intelligence não está disponível neste Mac.")
                                                                     : NSLocalizedString(@"genius_no_records", @"Não encontrou discos nesta página.")];
                return;
            }
            [forte confirmarLicao:licao ficheiro:saida pagina:aba];
        });
    };
    NSError *erro = nil;
    if (![task launchAndReturnError:&erro]) { NSLog(@"[Génio] %@", erro.localizedDescription); NSBeep(); return; }
    self.licaoTask = task;
}

// O texto da página na folha de revisão da conversa: nada fica sem passar por ela.
- (void)lerOTextoDaPagina:(NSArray<NSString *> *)aba {
    [self falarComAJoana:nil];
    [self.conversa reverPagina:aba[2] titulo:aba[1]];
}

- (void)confirmarLicao:(NSDictionary *)licao ficheiro:(NSString *)ficheiro pagina:(NSArray<NSString *> *)aba {
    NSMutableArray<NSString *> *linhas = [NSMutableArray array];
    for (NSDictionary *d in licao[@"discos"]) {
        [linhas addObject:[NSString stringWithFormat:@"%@%@ — %@%@", d[@"lugar"] ? [NSString stringWithFormat:@"%@. ", d[@"lugar"]] : @"", d[@"artista"], d[@"album"],
                           [d[@"termos"] count] ? [@": " stringByAppendingString:[d[@"termos"] componentsJoinedByString:@", "]] : @""]];
    }
    NSScrollView *rolo = [NSTextView scrollableTextView];
    rolo.frame = NSMakeRect(0, 0, 460, 240);
    NSTextView *vista = rolo.documentView;
    vista.string = [linhas componentsJoinedByString:@"\n"];
    vista.editable = NO;
    vista.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    NSAlert *alerta = [[NSAlert alloc] init];
    alerta.messageText = NSLocalizedString(@"genius_understood", @"O que a Joana percebeu");
    alerta.informativeText = licao[@"percebi"] ?: @"";
    alerta.accessoryView = rolo;
    [alerta addButtonWithTitle:NSLocalizedString(@"genius_keep", @"Guardar")];
    [alerta addButtonWithTitle:NSLocalizedString(@"genius_discard", @"Deitar fora")];
    [alerta addButtonWithTitle:NSLocalizedString(@"genius_prose", @"Ler antes o texto…")];   // uma biografia que cita um disco ou dois
    [self dizer:licao[@"percebi"]];
    __weak typeof(self) fraco = self;
    [alerta beginSheetModalForWindow:self.view.window completionHandler:^(NSModalResponse resposta) {
        [fraco calarAJoana];
        NSFileManager *fm = [NSFileManager defaultManager];
        if (resposta == NSAlertFirstButtonReturn) {
            NSURL *pasta = [ZPPastaDoGenio() URLByAppendingPathComponent:@"licoes" isDirectory:YES];
            [fm createDirectoryAtURL:pasta withIntermediateDirectories:YES attributes:nil error:NULL];
            NSString *nome = [[(licao[@"titulo"] ?: @"") stringByReplacingOccurrencesOfString:@"/" withString:@"∕"] stringByReplacingOccurrencesOfString:@":" withString:@" "];
            if (!nome.length) nome = NSUUID.UUID.UUIDString;
            NSURL *destino = [pasta URLByAppendingPathComponent:[nome stringByAppendingPathExtension:@"json"]];
            NSError *erro = nil;
            if (![[NSData dataWithContentsOfFile:ficheiro] writeToURL:destino options:NSDataWritingAtomic error:&erro]) {
                [fraco avisarDaEstacao:NSLocalizedString(@"genius_not_kept", @"Não foi possível guardar a lição.") pormenor:erro.localizedDescription];
            }
        }
        [fm removeItemAtPath:ficheiro error:NULL];
        if (resposta == NSAlertThirdButtonReturn && !fraco.isRecording) [fraco lerOTextoDaPagina:aba];
    }];
}

// Um WAV de 16 bits em memória, com as tramas já aos pares.
static NSData *ZPWavEstereo(NSData *tramas, uint32_t frequencia) {
    const uint32_t n = (uint32_t)tramas.length, tudo = n + 36, dezasseis = 16, porSegundo = frequencia * 4;
    const uint16_t pcm = 1, canais = 2, trama = 4, bits = 16;
    NSMutableData *d = [NSMutableData dataWithCapacity:n + 44];
    [d appendBytes:"RIFF" length:4]; [d appendBytes:&tudo length:4]; [d appendBytes:"WAVEfmt " length:8]; [d appendBytes:&dezasseis length:4];
    [d appendBytes:&pcm length:2]; [d appendBytes:&canais length:2]; [d appendBytes:&frequencia length:4]; [d appendBytes:&porSegundo length:4];
    [d appendBytes:&trama length:2]; [d appendBytes:&bits length:2]; [d appendBytes:"data" length:4]; [d appendBytes:&n length:4];
    [d appendData:tramas];
    return d;
}

// O génio em voz alta: a Joana, a voz portuguesa do macOS (preferência do ZP),
// a melhor das instaladas. Sai pela saída de som do sistema, que durante uma
// gravação é o que se está a gravar: aí cala-se.
- (void)dizer:(NSString *)texto {
    [self calarAJoana];
    if (self.isRecording || !texto.length) return;
    AVSpeechSynthesisVoice *joana = nil;
    for (AVSpeechSynthesisVoice *v in AVSpeechSynthesisVoice.speechVoices) {
        if ([v.language isEqualToString:@"pt-PT"] && [v.name hasPrefix:@"Joana"] && (!joana || v.quality > joana.quality)) joana = v;
    }
    AVSpeechUtterance *fala = [AVSpeechUtterance speechUtteranceWithString:texto];
    fala.voice = joana ?: [AVSpeechSynthesisVoice voiceWithLanguage:@"pt-PT"];
    AVSpeechSynthesizer *voz = [[AVSpeechSynthesizer alloc] init];
    self.vozDoGenio = voz;
    // A voz é mono, e o macOS manda o mono para o canal central do BlackHole, o
    // terceiro; a ponte e o AirPlay só lêem os dois primeiros, e ela ficava muda
    // (2027-01-01). Por isso sintetiza-se primeiro e toca-se em estéreo.
    // O fim sabe-se pelo delegado: o pedaço vazio do fim não vem.
    NSMutableData *som = [NSMutableData data];
    self.tramasDoGenio = som;
    voz.delegate = self;
    __weak typeof(self) fraco = self;
    [voz writeUtterance:fala toBufferCallback:^(AVAudioBuffer *b) {
        AVAudioPCMBuffer *pcm = [b isKindOfClass:[AVAudioPCMBuffer class]] ? (AVAudioPCMBuffer *)b : nil;
        if (!pcm.frameLength) return;
        @synchronized (som) {
            if (!som.length) fraco.frequenciaDoGenio = pcm.format.sampleRate;
            for (AVAudioFrameCount k = 0; k < pcm.frameLength; k++) {
                const NSUInteger p = k * pcm.stride;
                const float v = pcm.floatChannelData ? pcm.floatChannelData[0][p] : pcm.int16ChannelData ? pcm.int16ChannelData[0][p] / 32768.0f : 0.0f;
                const int16_t s = (int16_t)lrintf(MAX(-1.0f, MIN(1.0f, v)) * 32767.0f), par[2] = { s, s };
                [som appendBytes:par length:sizeof par];
            }
        }
    }];
}

- (void)speechSynthesizer:(AVSpeechSynthesizer *)voz didFinishSpeechUtterance:(AVSpeechUtterance *)fala {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSMutableData *som = self.tramasDoGenio;
        if (self.vozDoGenio != voz || self.isRecording || !som) return;
        NSData *wav;
        @synchronized (som) { wav = som.length ? ZPWavEstereo(som, (uint32_t)self.frequenciaDoGenio) : nil; }
        self.tramasDoGenio = nil;
        NSError *erro = nil;
        self.somDoGenio = wav ? [[AVAudioPlayer alloc] initWithData:wav error:&erro] : nil;
        if (![self.somDoGenio play]) NSLog(@"[Joana] não consegui falar: %@", erro.localizedDescription ?: @"sem som");
    });
}

- (void)calarAJoana {
    AVSpeechSynthesizer *voz = self.vozDoGenio;
    self.vozDoGenio = nil;   // o que ainda vier desta já não se toca
    [voz stopSpeakingAtBoundary:AVSpeechBoundaryImmediate];
    [self.somDoGenio stop];
    self.somDoGenio = nil;
    self.tramasDoGenio = nil;
}

// A consulta externa, a cada faixa que toca: o vectorizar pergunta à
// ListenBrainz pelos artistas vizinhos do que está a tocar, vai buscar à loja
// da Apple as canções deles que ainda não há, assina os excertos e guarda tudo
// no mapa do catálogo, com o lugar que cada uma teria entre as vizinhas da
// semente. Uma passagem de cada vez (quem chega com outra a correr fica sem
// vez), em prioridade de fundo, e nunca durante uma gravação. Para fora vão só
// o nome do artista e, na procura da loja, os nomes dos vizinhos.
- (void)associarA:(NSString *)artista titulo:(NSString *)titulo semente:(NSString *)semente {
    // Mudou a faixa: a fila da janela «A seguir» andou, e a estação pode precisar de mais faixas.
    [self.descobertas refazerSeAVista];
    [self prolongarAEstacaoSeFaltarPouco];
    if (self.associarTask || self.isRecording || NSProcessInfo.processInfo.lowPowerModeEnabled) return;
    if (artista.length == 0) return;
    NSURL *vectorizar = ZPVectorizar();
    NSString *pasta = [self loadSongsDirectoryPath];
    NSString *base = [pasta stringByAppendingPathComponent:@".fonoteca.sqlite"];
    NSString *mapa = [pasta stringByAppendingPathComponent:@".mapa-do-catalogo.sqlite"];
    if (!vectorizar || ![[NSFileManager defaultManager] fileExistsAtPath:base]) return;
    // «3. Título» → «Título»: o número da faixa é só da janela.
    NSString *limpo = [titulo ?: @"" stringByReplacingOccurrencesOfString:@"^\\d+\\.\\s+" withString:@""
                                                              options:NSRegularExpressionSearch range:NSMakeRange(0, titulo.length)];
    NSString *registo = [[[[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject
                          URLByAppendingPathComponent:@"tocaTintas/associar.log"] path];
    NSFileHandle *log = ZPRegistoParaAcrescentar(registo);
    NSString *cabecalho = [NSString stringWithFormat:@"\n=== %@ %@ — %@\n",
                           [NSISO8601DateFormatter stringFromDate:[NSDate date] timeZone:[NSTimeZone localTimeZone]
                                                    formatOptions:NSISO8601DateFormatWithInternetDateTime], artista, limpo];
    [log writeData:[cabecalho dataUsingEncoding:NSUTF8StringEncoding]];
    NSMutableArray<NSString *> *args = [@[@"associar", base, mapa, @"--artista", artista, @"--titulo", limpo] mutableCopy];
    if (semente.length) [args addObjectsFromArray:@[@"--semente", semente]];
    NSTask *task = [[NSTask alloc] init];
    task.executableURL = vectorizar;
    task.arguments = args;
    task.standardInput = [NSFileHandle fileHandleWithNullDevice];
    task.standardOutput = log ?: [NSFileHandle fileHandleWithNullDevice];
    task.standardError = log ?: [NSFileHandle fileHandleWithNullDevice];
    __weak typeof(self) fraco = self;
    task.terminationHandler = ^(NSTask *acabou) {
        [log closeFile];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (fraco.associarTask == acabou) fraco.associarTask = nil;
        });
    };
    NSError *erro = nil;
    if (![task launchAndReturnError:&erro]) {
        NSLog(@"[Estação] Não consegui correr o vectorizar associar: %@", erro.localizedDescription);
        [log closeFile];
        return;
    }
    self.associarTask = task;
}

// As regras de origem das estações, numa janela (o mesmo origens.json que o
// ZPArgumentosDasOrigens passa ao vectorizar).
- (IBAction)mostrarOrigens:(id)sender {
    NSString *base = [[self loadSongsDirectoryPath] stringByAppendingPathComponent:@".fonoteca.sqlite"];
    NSString *regras = [[[[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject
                         URLByAppendingPathComponent:@"tocaTintas/origens.json"] path];
    NSString *mapa = [[self loadSongsDirectoryPath] stringByAppendingPathComponent:@".mapa-do-catalogo.sqlite"];
    if (!self.janelaDasOrigens) self.janelaDasOrigens = [[ZPOrigens alloc] initComBase:base mapa:mapa regras:regras];
    [self.janelaDasOrigens mostrar];
}

// As audições da fonoteca (a vista audicoes_locais), numa janela que se relê
// sozinha e não deixa a base presa.
// O CD inserido, pelo riporinador, até aos FLAC em /var/tmp (ver ZPImportarCD).
// A tocar do CD, pára primeiro: duas leituras ao mesmo tempo atrasam as duas.
- (IBAction)processarCD:(id)sender {
    ZPImportarCD *importar = [ZPImportarCD partilhado];
    if (importar.ocupado) { [importar showWindow:nil]; return; }
    NSURL *volume = [ZPImportarCD volumeDoCD];
    if (!volume) return;
    if (self.cdVolumeURL && [self caminhoEhDoCD:self.currentTrackURL.path] && [self scriptPlayerState] != 'TtSs') {
        [self carregarNaTecla:ZPTeclaParar];
    }
    [importar processarCD:volume];
}

- (IBAction)mostrarContagens:(id)sender {
    NSString *base = [[self loadSongsDirectoryPath] stringByAppendingPathComponent:@".fonoteca.sqlite"];
    if (!self.janelaDasContagens) self.janelaDasContagens = [[ZPContagens alloc] initComBase:base];
    [self.janelaDasContagens mostrar];
}

- (IBAction)mostrarDescobertas:(id)sender {
    if (!self.descobertas) self.descobertas = [[ZPDescobertas alloc] initComFonte:self];
    [self.descobertas mostrar];
}

- (void)refinarAssinaturas {
    if (self.refinarTask || self.assinaturasTask || self.isRecording || NSProcessInfo.processInfo.lowPowerModeEnabled) return;
    NSURL *vectorizar = ZPVectorizar();
    NSString *base = [[self loadSongsDirectoryPath] stringByAppendingPathComponent:@".fonoteca.sqlite"];
    if (!vectorizar || ![[NSFileManager defaultManager] fileExistsAtPath:base]) return;
    NSString *registo = [[[[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject
                          URLByAppendingPathComponent:@"tocaTintas/registar.log"] path];
    NSFileHandle *log = ZPRegistoParaAcrescentar(registo);
    NSString *cabecalho = [NSString stringWithFormat:@"\n=== %@ refinar assinaturas\n",
                           [NSISO8601DateFormatter stringFromDate:[NSDate date] timeZone:[NSTimeZone localTimeZone]
                                                    formatOptions:NSISO8601DateFormatWithInternetDateTime]];
    [log writeData:[cabecalho dataUsingEncoding:NSUTF8StringEncoding]];
    NSTask *task = [[NSTask alloc] init];
    task.executableURL = vectorizar;
    task.arguments = @[@"refinar", base, @"--minutos", @"25", @"--limpar"];
    task.standardInput = [NSFileHandle fileHandleWithNullDevice];
    task.standardOutput = log ?: [NSFileHandle fileHandleWithNullDevice];
    task.standardError = log ?: [NSFileHandle fileHandleWithNullDevice];
    __weak typeof(self) fraco = self;
    task.terminationHandler = ^(NSTask *acabou) {
        [log closeFile];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (fraco.refinarTask == acabou) fraco.refinarTask = nil;
        });
    };
    NSError *erro = nil;
    if (![task launchAndReturnError:&erro]) {
        NSLog(@"[Estação] Não consegui correr o vectorizar refinar: %@", erro.localizedDescription);
        [log closeFile];
        return;
    }
    self.refinarTask = task;
}

// Depois de um registo na fonoteca: as músicas novas ganham assinatura. Corre
// em segundo plano e escreve no registar.log; sem o vectorizar não faz nada.
- (void)actualizarAssinaturas {
    if (self.assinaturasTask) return;
    NSURL *vectorizar = ZPVectorizar();
    NSString *base = [[self loadSongsDirectoryPath] stringByAppendingPathComponent:@".fonoteca.sqlite"];
    if (!vectorizar || ![[NSFileManager defaultManager] fileExistsAtPath:base]) return;
    NSString *registo = [[[[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject
                          URLByAppendingPathComponent:@"tocaTintas/registar.log"] path];
    NSFileHandle *log = ZPRegistoParaAcrescentar(registo);
    NSString *cabecalho = [NSString stringWithFormat:@"\n=== %@ assinaturas\n",
                           [NSISO8601DateFormatter stringFromDate:[NSDate date] timeZone:[NSTimeZone localTimeZone]
                                                    formatOptions:NSISO8601DateFormatWithInternetDateTime]];
    [log writeData:[cabecalho dataUsingEncoding:NSUTF8StringEncoding]];
    NSTask *task = [[NSTask alloc] init];
    task.executableURL = vectorizar;
    task.arguments = @[@"actualizar", base];
    task.standardInput = [NSFileHandle fileHandleWithNullDevice];
    task.standardOutput = log ?: [NSFileHandle fileHandleWithNullDevice];
    task.standardError = log ?: [NSFileHandle fileHandleWithNullDevice];
    __weak typeof(self) fraco = self;
    task.terminationHandler = ^(NSTask *acabou) {
        [log closeFile];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (fraco.assinaturasTask == acabou) fraco.assinaturasTask = nil;
        });
    };
    NSError *erro = nil;
    if (![task launchAndReturnError:&erro]) {
        NSLog(@"[Estação] Não consegui correr o vectorizar: %@", erro.localizedDescription);
        [log closeFile];
        return;
    }
    self.assinaturasTask = task;
}

// Depois de cada sincronização com o Música: as faixas novas da biblioteca dele
// que não têm ficheiro local entram no mapa do catálogo, assinadas pelo excerto
// da loja, e daí em diante nas estações («vectorizar mapear»). Sem nada de
// novo não sai pedido nenhum. Em segundo plano, com a saída no mapear.log;
// nunca durante uma gravação.
- (void)mapearOCatalogo {
    if (self.mapearTask || self.isRecording || NSProcessInfo.processInfo.lowPowerModeEnabled) return;
    NSURL *vectorizar = ZPVectorizar();
    NSString *pasta = [self loadSongsDirectoryPath];
    NSString *base = [pasta stringByAppendingPathComponent:@".fonoteca.sqlite"];
    NSString *mapa = [pasta stringByAppendingPathComponent:@".mapa-do-catalogo.sqlite"];
    if (!vectorizar || ![[NSFileManager defaultManager] fileExistsAtPath:base]) return;
    NSString *registo = [[[[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject
                          URLByAppendingPathComponent:@"tocaTintas/mapear.log"] path];
    NSFileHandle *log = ZPRegistoParaAcrescentar(registo);
    NSString *cabecalho = [NSString stringWithFormat:@"\n=== %@ mapear\n",
                           [NSISO8601DateFormatter stringFromDate:[NSDate date] timeZone:[NSTimeZone localTimeZone]
                                                    formatOptions:NSISO8601DateFormatWithInternetDateTime]];
    [log writeData:[cabecalho dataUsingEncoding:NSUTF8StringEncoding]];
    NSTask *task = [[NSTask alloc] init];
    task.executableURL = vectorizar;
    task.arguments = @[@"mapear", base, mapa];
    task.qualityOfService = NSQualityOfServiceUtility;
    task.standardInput = [NSFileHandle fileHandleWithNullDevice];
    task.standardOutput = log ?: [NSFileHandle fileHandleWithNullDevice];
    task.standardError = log ?: [NSFileHandle fileHandleWithNullDevice];
    __weak typeof(self) fraco = self;
    task.terminationHandler = ^(NSTask *acabou) {
        [log closeFile];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (fraco.mapearTask == acabou) fraco.mapearTask = nil;
        });
    };
    NSError *erro = nil;
    if (![task launchAndReturnError:&erro]) {
        NSLog(@"[Estação] Não consegui correr o vectorizar mapear: %@", erro.localizedDescription);
        [log closeFile];
        return;
    }
    self.mapearTask = task;
}

#pragma mark - Menu Reprodução

// As teclas do tocador no menu. Cada item carrega no botão correspondente, e
// por isso faz exactamente o que ele faz: com o Música na janela comanda o
// Música, e o aspecto dos botões acompanha.
typedef NS_ENUM(NSInteger, ZPTecla) {
    ZPTeclaTocar = 1, ZPTeclaPausa, ZPTeclaParar, ZPTeclaAnterior, ZPTeclaSeguinte,
    ZPTeclaRepetir, ZPTeclaAleatorio, ZPTeclaGravar, ZPTeclaEjectar,
};

- (NSButton *)botaoDaTecla:(NSInteger)tecla {
    switch (tecla) {
        case ZPTeclaTocar:     return self.playButton;
        case ZPTeclaPausa:     return self.pauseButton;
        case ZPTeclaParar:     return self.stopButton;
        case ZPTeclaAnterior:  return self.backwardButton;
        case ZPTeclaSeguinte:  return self.forwardButton;
        case ZPTeclaRepetir:   return self.repeatButton;
        case ZPTeclaAleatorio: return self.shuffleButton;
        case ZPTeclaGravar:    return self.recordButton;
        case ZPTeclaEjectar:   return self.ejectButton;
    }
    return nil;
}

- (IBAction)teclaDoMenu:(NSMenuItem *)item {
    [[self botaoDaTecla:item.tag] performClick:item];
}

- (BOOL)validateMenuItem:(NSMenuItem *)item {
    if (item.action == @selector(teclaDoMenu:)) {
        NSButton *botao = [self botaoDaTecla:item.tag];
        BOOL ligado = item.tag == ZPTeclaRepetir   ? self.isRepeatModeActive
                    : item.tag == ZPTeclaAleatorio ? self.isShuffleModeActive
                    : item.tag == ZPTeclaGravar    ? self.isRecording : NO;
        item.state = ligado ? NSControlStateValueOn : NSControlStateValueOff;
        // O aleatório suspenso numa estação: nem ligado nem desligado.
        if (item.tag == ZPTeclaAleatorio && self.aleatorioSuspenso) item.state = NSControlStateValueMixed;
        return botao != nil && botao.enabled;
    }
    if (item.action == @selector(criarEstacao:)) {
        return !self.estacaoAPreparar && (self.aMostrarOMusica || [self sementeDaEstacao] != nil);
    }
    if (item.action == @selector(guardarEstacao:)) {
        // Com reticências enquanto for perguntar o nome, como manda a casa.
        item.title = self.estacaoFicheiro && [self haEstacaoCorrente]
            ? NSLocalizedString(@"station_save_menu_plain", @"Guardar estação")
            : NSLocalizedString(@"station_save_menu", @"Guardar estação…");
        return [self haEstacaoCorrente];
    }
    if (item.action == @selector(guardarEstacaoComo:)) return [self haEstacaoCorrente];
    // Pelo CD que os avisos de montagem já deixaram em cdVolumeURL, sem tocar em
    // disco nenhum: o menu abre-se na thread principal, e perguntar aqui a cada
    // volume pelo .TOC.plist acordava o Puba Deux (disco USB que dorme aos 10
    // min) e trazia a bola de praia ao abrir a Reprodução.
    if (item.action == @selector(processarCD:)) return [ZPImportarCD partilhado].ocupado || self.cdVolumeURL != nil;
    return YES;
}

// A barra de espaços faz de ⏯: parado, carrega no ▶; a tocar ou em pausa,
// carrega no ⏸, que alterna. Com o Música na janela é sempre o ⏸ (playpause).
- (NSInteger)teclaDoEspaco {
    return (self.aMostrarOMusica || [self scriptPlayerState] != 'TtSs') ? ZPTeclaPausa : ZPTeclaTocar;
}

- (void)menuNeedsUpdate:(NSMenu *)menu {
    if (menu == self.menuDoGenio) { [self encherOMenuDoGenio]; return; }
    if (menu != self.menuDaReproducao) return;
    NSInteger doEspaco = [self teclaDoEspaco];
    for (NSMenuItem *item in menu.itemArray) {
        if (item.action != @selector(teclaDoMenu:) || (item.tag != ZPTeclaTocar && item.tag != ZPTeclaPausa)) continue;
        item.keyEquivalent = item.tag == doEspaco ? @" " : @"";
        item.keyEquivalentModifierMask = 0;
    }
}

- (void)carregarNaTecla:(NSInteger)tecla {
    NSButton *botao = [self botaoDaTecla:tecla];
    if (botao.enabled) [botao performClick:nil];
}
- (void)atalhoDoEspaco:(id)sender  { [self carregarNaTecla:[self teclaDoEspaco]]; }
- (void)atalhoParar:(id)sender     { [self carregarNaTecla:ZPTeclaParar]; }
- (void)atalhoAnterior:(id)sender  { [self carregarNaTecla:ZPTeclaAnterior]; }
- (void)atalhoSeguinte:(id)sender  { [self carregarNaTecla:ZPTeclaSeguinte]; }
- (void)atalhoEjectar:(id)sender   { [self carregarNaTecla:ZPTeclaEjectar]; }

// Os atalhos do menu Reprodução são reconhecidos aqui e não pelo AppKit, por
// duas razões: só valem na janela do tocador (num painel, o ⌘. cancela e a
// barra de espaços carrega em botões), e a barra de espaços e as setas não
// podem ser tiradas a quem está a escrever na caixa das músicas.
- (BOOL)menuHasKeyEquivalent:(NSMenu *)menu forEvent:(NSEvent *)event target:(id *)target action:(SEL *)action {
    if (menu != self.menuDaReproducao || event.type != NSEventTypeKeyDown) return NO;
    NSString *teclas = event.charactersIgnoringModifiers;
    if (teclas.length != 1) return NO;
    unichar tecla = [teclas characterAtIndex:0];
    NSEventModifierFlags mods = event.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagShift |
                                                       NSEventModifierFlagOption | NSEventModifierFlagControl);
    // ⇧⌘P, «Sair do modo corrente»: em qualquer janela, como quando estava no
    // Ficheiro. Este delegado tapa os atalhos dos itens do menu, e sem isto
    // o do item deixava de valer.
    if (mods == (NSEventModifierFlagCommand | NSEventModifierFlagShift) && (tecla == 'p' || tecla == 'P')) {
        *target = self;
        *action = @selector(exitPlaylistModeAction:);
        return YES;
    }
    if (event.window != self.view.window) return NO;
    BOOL aEscrever = [event.window.firstResponder isKindOfClass:[NSText class]];
    SEL accao = NULL;
    if (mods == 0) {
        if (tecla == ' ' && !aEscrever) accao = @selector(atalhoDoEspaco:);
    } else if (mods == NSEventModifierFlagCommand) {
        if (tecla == '.') accao = @selector(atalhoParar:);
        else if (tecla == 'e') accao = @selector(atalhoEjectar:);
        else if (tecla == NSLeftArrowFunctionKey && !aEscrever) accao = @selector(atalhoAnterior:);
        else if (tecla == NSRightArrowFunctionKey && !aEscrever) accao = @selector(atalhoSeguinte:);
    }
    if (!accao) return NO;
    *target = self;
    *action = accao;
    return YES;
}

// Chamado uma vez no arranque, depois do -prepararCDDeAudio (que põe os seus
// itens no menu Ficheiro, antes de «Sair do modo corrente»): os dois «Guardar
// estação» no Ficheiro, no mesmo sítio, e o menu Reprodução, a seguir ao
// Ficheiro. «Sair do modo corrente» vem no storyboard no Ficheiro e passa daqui
// para o fim da Reprodução: os modos (lista, estação, CD) são da reprodução.
- (void)prepararMenuDaReproducao {
    NSMenu *principal = NSApp.mainMenu;
    NSMenuItem *sair = nil;
    NSInteger posicaoDoFicheiro = -1;
    for (NSMenuItem *topo in principal.itemArray) {
        for (NSMenuItem *item in topo.submenu.itemArray) {
            if (item.action == @selector(exitPlaylistModeAction:)) { sair = item; posicaoDoFicheiro = [principal indexOfItem:topo]; break; }
        }
        if (sair) break;
    }
    if (!sair || [principal indexOfItemWithSubmenu:self.menuDaReproducao] >= 0) return;

    NSMenuItem *guardar = [[NSMenuItem alloc] initWithTitle:NSLocalizedString(@"station_save_menu", @"Guardar estação…")
                                                     action:@selector(guardarEstacao:) keyEquivalent:@"s"];
    NSMenuItem *guardarComo = [[NSMenuItem alloc] initWithTitle:NSLocalizedString(@"station_save_as_menu", @"Guardar estação como…")
                                                         action:@selector(guardarEstacaoComo:) keyEquivalent:@"s"];
    // Alternativa do anterior: toma o lugar dele no menu enquanto o ⇧ estiver
    // carregado. Tem de ter a mesma tecla e de vir logo a seguir.
    guardarComo.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagShift;
    guardarComo.alternate = YES;
    guardar.target = self;
    guardarComo.target = self;
    [sair.menu insertItem:[NSMenuItem separatorItem] atIndex:[sair.menu indexOfItem:sair]];
    [sair.menu insertItem:guardar atIndex:[sair.menu indexOfItem:sair]];
    [sair.menu insertItem:guardarComo atIndex:[sair.menu indexOfItem:sair]];
    [sair.menu insertItem:[NSMenuItem separatorItem] atIndex:[sair.menu indexOfItem:sair]];

    NSMenu *menu = [[NSMenu alloc] initWithTitle:NSLocalizedString(@"playback_menu", @"Reprodução")];
    NSArray<NSArray *> *teclas = @[
        @[@(ZPTeclaTocar),     NSLocalizedString(@"playback_play", @"Tocar")],
        @[@(ZPTeclaPausa),     NSLocalizedString(@"playback_pause", @"Pausa")],
        @[@(ZPTeclaParar),     NSLocalizedString(@"playback_stop", @"Parar")],
        @[@(ZPTeclaAnterior),  NSLocalizedString(@"playback_previous", @"Anterior")],
        @[@(ZPTeclaSeguinte),  NSLocalizedString(@"playback_next", @"Seguinte")],
        @[],
        @[@(ZPTeclaRepetir),   NSLocalizedString(@"playback_repeat", @"Repetir")],
        @[@(ZPTeclaAleatorio), NSLocalizedString(@"playback_shuffle", @"Baralhar")],
        @[],
        @[@(ZPTeclaGravar),    NSLocalizedString(@"playback_record", @"Gravar")],
        @[@(ZPTeclaEjectar),   NSLocalizedString(@"playback_eject", @"Ejectar o CD")],
        @[],
    ];
    for (NSArray *tecla in teclas) {
        if (tecla.count == 0) { [menu addItem:[NSMenuItem separatorItem]]; continue; }
        NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:tecla[1] action:@selector(teclaDoMenu:) keyEquivalent:@""];
        item.target = self;
        item.tag = [tecla[0] integerValue];
        // Os atalhos do Música. O da barra de espaços anda entre o Tocar e a
        // Pausa (-menuNeedsUpdate:). Aqui só se mostram: quem os reconhece é o
        // -menuHasKeyEquivalent:…, para não roubarem teclas a quem escreve.
        unichar seta = item.tag == ZPTeclaAnterior ? NSLeftArrowFunctionKey : NSRightArrowFunctionKey;
        switch (item.tag) {
            case ZPTeclaParar:    item.keyEquivalent = @"."; break;
            case ZPTeclaEjectar:  item.keyEquivalent = @"e"; break;
            case ZPTeclaAnterior:
            case ZPTeclaSeguinte: item.keyEquivalent = [NSString stringWithCharacters:&seta length:1]; break;
            default: break;
        }
        [menu addItem:item];
    }
    // Processar CD…, logo por baixo do Gravar: a outra maneira de trazer
    // música para a fonoteca.
    NSMenuItem *processarCD = [[NSMenuItem alloc] initWithTitle:NSLocalizedString(@"cd_menu", @"Processar CD…")
                                                         action:@selector(processarCD:) keyEquivalent:@""];
    processarCD.target = self;
    NSInteger depoisDoGravar = [menu indexOfItemWithTag:ZPTeclaGravar];
    if (depoisDoGravar >= 0) [menu insertItem:processarCD atIndex:depoisDoGravar + 1];
    menu.delegate = self;
    NSMenuItem *criar = [[NSMenuItem alloc] initWithTitle:NSLocalizedString(@"station_create_menu", @"Criar estação")
                                                   action:@selector(criarEstacao:) keyEquivalent:@""];
    criar.target = self;
    [menu addItem:criar];
    NSMenuItem *descobertas = [[NSMenuItem alloc] initWithTitle:NSLocalizedString(@"up_next_menu", @"A seguir…")
                                                         action:@selector(mostrarDescobertas:) keyEquivalent:@""];
    descobertas.target = self;
    [menu addItem:descobertas];
    NSMenuItem *genio = [[NSMenuItem alloc] initWithTitle:NSLocalizedString(@"genius_menu", @"Génio") action:NULL keyEquivalent:@""];
    self.menuDoGenio = [[NSMenu alloc] initWithTitle:genio.title];
    self.menuDoGenio.delegate = self;
    genio.submenu = self.menuDoGenio;
    [menu addItem:genio];
    NSMenuItem *origens = [[NSMenuItem alloc] initWithTitle:NSLocalizedString(@"origins_menu", @"Origens…")
                                                     action:@selector(mostrarOrigens:) keyEquivalent:@""];
    origens.target = self;
    [menu addItem:origens];
    NSMenuItem *contagens = [[NSMenuItem alloc] initWithTitle:NSLocalizedString(@"counts_menu", @"Contagens…")
                                                       action:@selector(mostrarContagens:) keyEquivalent:@""];
    contagens.target = self;
    [menu addItem:contagens];

    // «Sair do modo corrente», do Ficheiro para o fim daqui. O Ficheiro não
    // fica a acabar num separador.
    NSMenu *ficheiro = sair.menu;
    [ficheiro removeItem:sair];
    while (ficheiro.numberOfItems && ficheiro.itemArray.lastObject.isSeparatorItem) [ficheiro removeItemAtIndex:ficheiro.numberOfItems - 1];
    [menu addItem:[NSMenuItem separatorItem]];
    [menu addItem:sair];

    NSMenuItem *topo = [[NSMenuItem alloc] initWithTitle:menu.title action:NULL keyEquivalent:@""];
    topo.submenu = menu;
    [principal insertItem:topo atIndex:posicaoDoFicheiro + 1];
    self.menuDaReproducao = menu;
}

// Wrapper IBAction para ligação ao Interface Builder
- (IBAction)exitPlaylistModeAction:(id)sender {
    [self exitPlaylistMode];
}

- (void)exitPlaylistMode {
    // Sair da lista não interrompe o que se está a ouvir: a faixa em curso passa
    // apenas a ser contada na biblioteca. Antes punha-se o índice a 0 antes de
    // recarregar, e como em modo aleatório o índice conta posições na lista
    // baralhada, a faixa que se dava por «em curso» passava a ser a que calhara em
    // primeiro lugar no baralho da lista de reprodução. Daí que desligar o
    // aleatório a seguir saltasse para uma música qualquer em vez de continuar
    // naquela que se estava mesmo a ouvir.
    NSURL *faixaEmCurso = nil;
    if ([self isPlaybackEngaged]) {
        faixaEmCurso = self.currentTrackURL;
        if (!faixaEmCurso && self.currentTrackIndex >= 0) {
            NSArray<NSURL *> *listaActual = self.isShuffleModeActive ? self.shuffledTracks : self.audioFiles;
            if (self.currentTrackIndex < (NSInteger)listaActual.count) {
                faixaEmCurso = listaActual[self.currentTrackIndex];
            }
        }
    }

    self.isPlaylistModeActive = NO;
    [self largarAListaDoCiclo];

    // −1 marca «da biblioteca ainda não se tocou nada», tal como ao abrir uma
    // lista. Se a faixa em curso também estiver na biblioteca, o índice certo é
    // reposto mais abaixo. Sem faixa em curso também não há faixa seleccionada.
    self.currentTrackIndex = -1;
    if (!faixaEmCurso) {
        self.currentTrackURL = nil;
    }

    [self loadAudioFiles]; // Reload audio files from the directory

    // A lista baralhada tinha sido construída a partir da lista de reprodução; com
    // a biblioteca de volta tem de ser refeita, senão o ⏭️ e o fim de faixa
    // continuariam a ir buscar músicas à lista de que já se saiu.
    if (self.isShuffleModeActive) {
        [self initializeShuffledTrackList];
    }

    // Voltar a localizar a faixa em curso na lista onde o índice passa a ser
    // contado: a baralhada, com o aleatório ligado; a biblioteca, sem ele. Assim
    // desligar o aleatório mantém-se na mesma música e segue depois para a que lhe
    // sucede na biblioteca.
    if (faixaEmCurso) {
        NSArray<NSURL *> *listaDeReproducao = self.isShuffleModeActive ? self.shuffledTracks : self.audioFiles;
        NSString *caminhoEmCurso = [faixaEmCurso.path stringByStandardizingPath];
        for (NSInteger i = 0; i < (NSInteger)listaDeReproducao.count; i++) {
            NSString *caminho = [listaDeReproducao[i].path stringByStandardizingPath];
            if ([caminho compare:caminhoEmCurso options:NSCaseInsensitiveSearch] == NSOrderedSame) {
                self.currentTrackIndex = i;
                break;
            }
        }
    }

    // Se se saiu de uma estação, o aleatório que ela suspendeu volta.
    [self acertarOAleatorioDaEstacao];

    dispatch_async(dispatch_get_main_queue(), ^{
        [self createComboBox];
        [self.songComboBox selectItemAtIndex:[self comboBoxIndexForCurrentTrack]];
        // Idem: volta-se à biblioteca, a vizinha da faixa em curso é outra.
        [self prefetchNextTrack];
        [self actualizarMarcaDaEstacao];
    });
    //[self playAudio]; // Start playback from the first track
}

#pragma mark - CD de áudio: identificação e reprodução

// Índice «identificador freedb → pasta do álbum» da fonoteca, guardado no
// Application Support. Constrói-se a partir do primeiro FLAC de cada álbum
// (Artista/Álbum) e, nos álbuns de vários discos, de cada pasta de disco
// (Artista/Álbum/CD01…), que é onde o abcde deixa o CDDB=…; refaz-se quando a
// raiz da fonoteca muda, quando muda a versão do índice ou quando um disco não é
// lá encontrado.
- (NSURL *)ficheiroDoIndiceCDDB {
    NSURL *suporte = [[[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory
                                                             inDomains:NSUserDomainMask] firstObject];
    NSURL *pasta = [suporte URLByAppendingPathComponent:@"tocaTintas" isDirectory:YES];
    [[NSFileManager defaultManager] createDirectoryAtURL:pasta withIntermediateDirectories:YES attributes:nil error:NULL];
    return [pasta URLByAppendingPathComponent:@"indice_cddb.plist"];
}

// Corre fora do thread principal: são umas mil e tal leituras de cabeçalhos
// FLAC no disco externo.
- (NSDictionary<NSString *, NSString *> *)construirIndiceCDDBEm:(NSString *)raiz {
    // Duas chaves por álbum, quando as houver: «cddb:…» (o identificador freedb
    // que o abcde grava) e «mbid:…» (o MUSICBRAINZ_ALBUMID do Picard). A
    // segunda serve os discos que o MusicBrainz identifica e que não têm CDDB.
    NSMutableDictionary<NSString *, NSString *> *albuns = [NSMutableDictionary dictionary];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *raizURL = [NSURL fileURLWithPath:raiz isDirectory:YES];
    NSArray<NSURL *> *artistas = [fm contentsOfDirectoryAtURL:raizURL includingPropertiesForKeys:@[NSURLIsDirectoryKey]
                                                      options:NSDirectoryEnumerationSkipsHiddenFiles error:NULL];
    for (NSURL *artista in artistas) {
        NSNumber *ehPasta = nil;
        [artista getResourceValue:&ehPasta forKey:NSURLIsDirectoryKey error:NULL];
        if (!ehPasta.boolValue) continue;
        NSArray<NSURL *> *discos = [fm contentsOfDirectoryAtURL:artista includingPropertiesForKeys:@[NSURLIsDirectoryKey]
                                                        options:NSDirectoryEnumerationSkipsHiddenFiles error:NULL];
        for (NSURL *disco in discos) {
            [disco getResourceValue:&ehPasta forKey:NSURLIsDirectoryKey error:NULL];
            if (!ehPasta.boolValue) continue;
            // Num álbum de vários discos cada pasta CD01, CD02… tem o seu CDDB e
            // aponta para si; o MBID é o da edição, comum aos discos, e aponta
            // para a pasta do álbum — a pesquisa escolhe o disco.
            NSMutableArray<NSURL *> *pastas = [NSMutableArray arrayWithObject:disco];
            [pastas addObjectsFromArray:ZPPastasDeDiscoDoAlbum(disco)];
            for (NSURL *pasta in pastas) {
                NSURL *primeiro = ZPFaixasDaPasta(pasta).firstObject;
                if (!primeiro) continue;
                NSDictionary<NSString *, NSString *> *etiquetas = ZPEtiquetasDaFaixa(primeiro);
                NSString *cddb = etiquetas[@"CDDB"].lowercaseString;
                NSString *mbid = etiquetas[@"MUSICBRAINZ_ALBUMID"].lowercaseString;
                if (cddb.length > 0) {
                    NSString *chave = [@"cddb:" stringByAppendingString:cddb];
                    if (!albuns[chave]) albuns[chave] = pasta.path;
                }
                if (mbid.length > 0) {
                    NSString *chave = [@"mbid:" stringByAppendingString:mbid];
                    if (!albuns[chave]) albuns[chave] = disco.path;
                }
            }
        }
    }
    // Versão 4: as pastas em qualquer formato, não só as de FLAC. Um índice de
    // versão anterior refaz-se.
    NSDictionary *indice = @{ @"versao": @4, @"raiz": raiz, @"albuns": albuns };
    [indice writeToURL:[self ficheiroDoIndiceCDDB] atomically:YES];
    #ifdef DEBUG
    NSLog(@"[CD] Índice da fonoteca refeito: %lu chaves.", (unsigned long)albuns.count);
    #endif
    return albuns;
}

// A pasta do álbum com esta chave («cddb:…» ou «mbid:…») e este número de
// faixas, ou nil. O número de FLAC tem de bater com o de faixas do disco: os
// identificadores freedb podem repetir-se entre discos diferentes, e um MBID de
// edição com vários discos não diz qual deles é — para isso serve «disco», o
// número do disco na edição (0 se não se souber), que escolhe a pasta CD01, CD02…
- (nullable NSURL *)pastaDoAlbumComChave:(NSString *)chave faixas:(NSInteger)numero disco:(NSInteger)disco {
    NSString *raiz = [self loadSongsDirectoryPath];
    NSDictionary *indice = [NSDictionary dictionaryWithContentsOfURL:[self ficheiroDoIndiceCDDB]];
    BOOL serve = [indice[@"versao"] integerValue] == 4 && [indice[@"raiz"] isEqualToString:raiz];
    NSDictionary<NSString *, NSString *> *albuns = serve ? indice[@"albuns"] : nil;

    for (int tentativa = 0; tentativa < 2; tentativa++) {
        if (!albuns) albuns = [self construirIndiceCDDBEm:raiz];
        NSString *caminho = albuns[chave.lowercaseString];
        if (caminho) {
            NSURL *pasta = ZPPastaComFaixas([NSURL fileURLWithPath:caminho isDirectory:YES], numero, disco);
            if (pasta) return pasta;
        }
        if (tentativa == 0 && !serve) break;   // acabou de ser feito: refazê-lo não muda nada
        albuns = nil;
    }
    return nil;
}

#pragma mark CD de áudio: MusicBrainz

- (NSURL *)pastaDaCacheMusicBrainz {
    NSURL *pasta = [[[self ficheiroDoIndiceCDDB] URLByDeletingLastPathComponent]
                    URLByAppendingPathComponent:@"musicbrainz" isDirectory:YES];
    [[NSFileManager defaultManager] createDirectoryAtURL:pasta withIntermediateDirectories:YES attributes:nil error:NULL];
    return pasta;
}

// No máximo um pedido por segundo ao MusicBrainz, como as regras do serviço
// pedem. O Cover Art Archive é outro serviço e não conta.
static void ZPEsperarVezNoMusicBrainz(void) {
    static NSDate *ultimo = nil;
    @synchronized ([NSDate class]) {
        if (ultimo) {
            NSTimeInterval falta = 1.1 + [ultimo timeIntervalSinceNow];
            if (falta > 0) [NSThread sleepForTimeInterval:falta];
        }
        ultimo = [NSDate date];
    }
}

// Nomes e capa de um disco pelo MusicBrainz, com cache no Application Support:
// { mbid, artista, album, faixas: { "1": título, … } } e a capa à parte. Um
// disco que o MusicBrainz não conhece também fica guardado, mas só por uma hora:
// é quando se acabou de o pôr lá (e esperar pela aprovação) que mais se volta a
// meter o CD, e uma semana de «não encontrado» escondia-o. Um disco encontrado
// sem capa volta a perguntar pela capa ao fim de um dia. Fora do thread principal.
- (nullable NSDictionary *)metadadosMusicBrainzDoCD:(NSURL *)volume capa:(NSData **)capaSaida {
    NSString *discid = ZPDiscIDMusicBrainzDoCD(volume);
    if (!discid) return nil;
    NSURL *cache = [[self pastaDaCacheMusicBrainz] URLByAppendingPathComponent:[discid stringByAppendingPathExtension:@"plist"]];
    NSURL *cacheCapa = [[self pastaDaCacheMusicBrainz] URLByAppendingPathComponent:[discid stringByAppendingPathExtension:@"img"]];

    // Uma resposta guardada antes de haver «gravacoes» pede-se outra vez, uma
    // vez só, para a fonoteca ter os IDs das gravações; sem rede, serve a velha.
    NSDictionary *guardado = [NSDictionary dictionaryWithContentsOfURL:cache];
    if (guardado[@"naoEncontrado"]) {
        if ([guardado[@"quando"] timeIntervalSinceNow] > -3600) return nil;
        guardado = nil;
    } else if (guardado[@"gravacoes"]) {
        NSData *capa = [NSData dataWithContentsOfURL:cacheCapa];
        NSDate *quando = nil;
        [cache getResourceValue:&quando forKey:NSURLContentModificationDateKey error:NULL];
        if (capa || (quando && [quando timeIntervalSinceNow] > -24 * 3600)) {
            if (capaSaida) *capaSaida = capa;
            return guardado;
        }
        // Sem capa há mais de um dia: pergunta-se outra vez (a capa pode ter
        // sido posta no Cover Art Archive entretanto).
    }

    ZPEsperarVezNoMusicBrainz();
    NSString *endereco = [NSString stringWithFormat:@"https://musicbrainz.org/ws/2/discid/%@?inc=artist-credits+recordings+release-groups&fmt=json", discid];
    NSInteger estado = 0;
    NSData *corpo = ZPPedidoHTTP([NSURL URLWithString:endereco], &estado);
    if (!corpo) {
        // Sem rede ou sem resposta: não se guarda nada, tenta-se da próxima vez.
        NSLog(@"[CD] MusicBrainz sem resposta para %@ (HTTP %ld).", discid, (long)estado);
        if (guardado && capaSaida) *capaSaida = [NSData dataWithContentsOfURL:cacheCapa];
        return guardado;
    }
    NSDictionary *json = [NSJSONSerialization JSONObjectWithData:corpo options:0 error:NULL];
    NSArray *edicoes = [json isKindOfClass:[NSDictionary class]] ? json[@"releases"] : nil;

    // A edição e o disco (medium) que contêm este identificador; das que o
    // têm, primeiro as que têm capa no Cover Art Archive.
    NSDictionary *escolhida = nil, *meio = nil;
    NSMutableArray<NSString *> *comCapa = [NSMutableArray array];
    for (NSDictionary *edicao in [edicoes isKindOfClass:[NSArray class]] ? edicoes : @[]) {
        for (NSDictionary *m in edicao[@"media"]) {
            BOOL tem = NO;
            for (NSDictionary *d in m[@"discs"]) if ([d[@"id"] isEqualToString:discid]) tem = YES;
            if (!tem) continue;
            BOOL capa = [edicao[@"cover-art-archive"][@"front"] boolValue];
            if (capa && edicao[@"id"]) [comCapa addObject:edicao[@"id"]];
            if (!escolhida || (capa && ![escolhida[@"cover-art-archive"][@"front"] boolValue])) {
                escolhida = edicao;
                meio = m;
            }
        }
    }

    if (!escolhida) {
        [@{ @"naoEncontrado": @YES, @"quando": [NSDate date] } writeToURL:cache atomically:YES];
        NSLog(@"[CD] O MusicBrainz não conhece o disco %@.", discid);
        return nil;
    }

    NSMutableString *artista = [NSMutableString string];
    for (NSDictionary *credito in escolhida[@"artist-credit"]) {
        [artista appendFormat:@"%@%@", credito[@"name"] ?: @"", credito[@"joinphrase"] ?: @""];
    }
    NSMutableDictionary<NSString *, NSString *> *faixas = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSString *> *gravacoes = [NSMutableDictionary dictionary];
    for (NSDictionary *faixa in meio[@"tracks"]) {
        NSString *titulo = faixa[@"title"] ?: faixa[@"recording"][@"title"];
        if (titulo && faixa[@"position"]) faixas[[faixa[@"position"] description]] = titulo;
        NSString *gravacao = faixa[@"recording"][@"id"];
        if ([gravacao isKindOfClass:[NSString class]] && faixa[@"position"]) gravacoes[[faixa[@"position"] description]] = gravacao;
    }
    NSDictionary *resultado = @{ @"mbid": escolhida[@"id"] ?: @"",
                                 @"artista": artista,
                                 @"album": escolhida[@"title"] ?: @"",
                                 @"disco": meio[@"position"] ?: @1,   // numa caixa, qual dos discos
                                 @"faixas": faixas,
                                 @"gravacoes": gravacoes };          // MUSICBRAINZ_TRACKID, pela posição
    [resultado writeToURL:cache atomically:YES];

    // A capa: a da edição escolhida, ou a de outra edição do mesmo disco, ou,
    // se nenhuma tiver, a que o Cover Art Archive dá ao release group (a de
    // outra edição do mesmo álbum, mesmo que seja noutro formato).
    NSMutableArray<NSString *> *enderecosDaCapa = [NSMutableArray array];
    for (NSString *mbid in comCapa) {
        [enderecosDaCapa addObject:[NSString stringWithFormat:@"https://coverartarchive.org/release/%@/front-500", mbid]];
    }
    NSString *grupo = escolhida[@"release-group"][@"id"];
    if ([grupo isKindOfClass:[NSString class]] && grupo.length) {
        [enderecosDaCapa addObject:[NSString stringWithFormat:@"https://coverartarchive.org/release-group/%@/front-500", grupo]];
    }
    NSData *capa = nil;
    for (NSString *url in enderecosDaCapa) {
        NSInteger codigo = 0;
        NSData *imagem = ZPPedidoHTTP([NSURL URLWithString:url], &codigo);
        if (codigo == 200 && imagem.length > 0 && [[NSImage alloc] initWithData:imagem]) {
            capa = imagem;
            break;
        }
    }
    if (capa) [capa writeToURL:cacheCapa atomically:YES];
    if (capaSaida) *capaSaida = capa;

    #ifdef DEBUG
    NSLog(@"[CD] MusicBrainz: %@ — %@ (%@), %lu faixas, capa %@.", artista, resultado[@"album"], resultado[@"mbid"],
          (unsigned long)faixas.count, capa ? @"sim" : @"não");
    #endif
    return resultado;
}

#pragma mark CD de áudio: gnudb

// O gnudb é o sucessor do freedb, o mesmo servidor CDDB que o abcde usa. Serve
// os discos que o MusicBrainz não conhece. As regras (gnudb.org/howtognudb.php):
// o «hello» leva um email válido, que vem das preferências, e o nome e a versão
// do próprio programa; a aplicação regista-se por email em info@gnudb.org. Uma
// não registada recebe «500 Unknown application» — fica no registo e não se
// guarda nada, para se tentar outra vez quando o registo existir.
static NSString * const kGnudbEndereco = @"https://gnudb.gnudb.org/~cddb/cddb.cgi";

- (NSURL *)pastaDaCacheGnudb {
    NSURL *pasta = [[[self ficheiroDoIndiceCDDB] URLByDeletingLastPathComponent]
                    URLByAppendingPathComponent:@"gnudb" isDirectory:YES];
    [[NSFileManager defaultManager] createDirectoryAtURL:pasta withIntermediateDirectories:YES attributes:nil error:NULL];
    return pasta;
}

// Os argumentos da consulta CDDB depois do identificador: número de faixas, o
// deslocamento de cada uma em blocos (os do .TOC.plist já contam os 150 do
// pré-intervalo) e a duração do disco em segundos, até ao leadout.
static NSString *ZPArgumentosCDDBDoCD(NSURL *volume) {
    NSData *dados = [NSData dataWithContentsOfURL:[volume URLByAppendingPathComponent:@".TOC.plist"]];
    if (!dados) return nil;
    NSDictionary *toc = [NSPropertyListSerialization propertyListWithData:dados options:0 format:NULL error:NULL];
    NSDictionary *sessao = [toc[@"Sessions"] isKindOfClass:[NSArray class]] ? [toc[@"Sessions"] firstObject] : nil;
    NSArray *faixas = sessao[@"Track Array"];
    long leadout = [sessao[@"Leadout Block"] longValue];
    if (![faixas isKindOfClass:[NSArray class]] || leadout <= 0) return nil;

    NSMutableArray<NSString *> *deslocamentos = [NSMutableArray array];
    for (NSDictionary *faixa in faixas) {
        if ([faixa[@"Data"] boolValue]) continue;   // como no ZPIdentificadorFreedbDoCD
        [deslocamentos addObject:[faixa[@"Start Block"] description]];
    }
    if (deslocamentos.count == 0) return nil;
    return [NSString stringWithFormat:@"%lu+%@+%ld", (unsigned long)deslocamentos.count,
            [deslocamentos componentsJoinedByString:@"+"], leadout / 75];
}

// Um comando ao cddb.cgi. Devolve as linhas da resposta, a primeira com o código.
// O protocolo 6 responde em UTF-8; uma entrada antiga que não o seja lê-se como
// Latin-1, que é o que o freedb guardava.
// O email vai no «hello» como o abcde o põe: o utilizador e o domínio nos dois
// primeiros campos, «zp+gmail.com+tocaTintas+2.5».
static NSArray<NSString *> *ZPComandoGnudb(NSString *comando, NSString *email) {
    NSString *versao = [NSBundle mainBundle].infoDictionary[@"CFBundleShortVersionString"] ?: @"0";
    NSRange arroba = [email rangeOfString:@"@"];
    NSMutableCharacterSet *permitidos = [NSCharacterSet.URLQueryAllowedCharacterSet mutableCopy];
    [permitidos removeCharactersInString:@"+&=?#"];
    NSString *utilizador = [[email substringToIndex:arroba.location] stringByAddingPercentEncodingWithAllowedCharacters:permitidos];
    NSString *dominio = [[email substringFromIndex:NSMaxRange(arroba)] stringByAddingPercentEncodingWithAllowedCharacters:permitidos];
    NSString *endereco = [NSString stringWithFormat:@"%@?cmd=%@&hello=%@+%@+tocaTintas+%@&proto=6",
                          kGnudbEndereco, comando, utilizador, dominio, versao];
    NSInteger estado = 0;
    NSData *corpo = ZPPedidoHTTP([NSURL URLWithString:endereco], &estado);
    if (!corpo || estado != 200) return nil;
    NSString *texto = [[NSString alloc] initWithData:corpo encoding:NSUTF8StringEncoding]
                   ?: [[NSString alloc] initWithData:corpo encoding:NSISOLatin1StringEncoding];
    NSMutableArray<NSString *> *linhas = [NSMutableArray array];
    for (NSString *l in [texto componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        if ([l isEqualToString:@"."]) break;   // fim da resposta
        if (l.length) [linhas addObject:l];
    }
    return linhas.count ? linhas : nil;
}

// Os escapes do formato xmcd: \n, \t e \\.
static NSString *ZPDesescaparXmcd(NSString *s) {
    NSMutableString *r = [NSMutableString stringWithCapacity:s.length];
    for (NSUInteger i = 0; i < s.length; i++) {
        unichar c = [s characterAtIndex:i];
        if (c == '\\' && i + 1 < s.length) {
            unichar d = [s characterAtIndex:++i];
            [r appendString:d == 'n' ? @"\n" : d == 't' ? @"\t" : [NSString stringWithCharacters:&d length:1]];
        } else {
            [r appendFormat:@"%C", c];
        }
    }
    return r;
}

// Nomes de um disco pelo gnudb, no mesmo formato do MusicBrainz mas sem mbid nem
// capa — o gnudb não tem capas. Cache no Application Support, com o «não
// encontrado» guardado por uma semana, como no MusicBrainz. Fora do thread
// principal.
- (nullable NSDictionary *)metadadosGnudbDoCD:(NSURL *)volume {
    NSString *email = ZPCurrentGnudbEmail();
    if (!email) {
        NSLog(@"[CD] Sem email nas preferências: o gnudb não é consultado.");
        return nil;
    }
    NSInteger numero = 0;
    NSString *cddb = ZPIdentificadorFreedbDoCD(volume, &numero);
    NSString *argumentos = ZPArgumentosCDDBDoCD(volume);
    if (!cddb || !argumentos) return nil;
    // O identificador freedb repete-se entre discos; com o número de faixas no
    // nome, dois discos com o mesmo identificador e faixas diferentes não se
    // confundem na cache.
    NSString *nome = [NSString stringWithFormat:@"%@-%ld.plist", cddb, (long)numero];
    NSURL *cache = [[self pastaDaCacheGnudb] URLByAppendingPathComponent:nome];

    NSDictionary *guardado = [NSDictionary dictionaryWithContentsOfURL:cache];
    if (guardado[@"naoEncontrado"]) {
        if ([guardado[@"quando"] timeIntervalSinceNow] > -7 * 24 * 3600) return nil;
    } else if (guardado) {
        return guardado;
    }

    // A consulta: 200 é uma correspondência exacta; 210 várias exactas e 211
    // várias aproximadas, uma por linha («categoria id título»); 202 nenhuma.
    // A leitura usa o identificador que a consulta devolve e não o freedb, como
    // o gnudb pede: lido pelo freedb, pode vir outro disco.
    NSArray<NSString *> *resposta = ZPComandoGnudb([NSString stringWithFormat:@"cddb+query+%@+%@", cddb, argumentos], email);
    if (!resposta) {
        NSLog(@"[CD] gnudb sem resposta para %@.", cddb);
        return nil;
    }
    NSInteger codigo = resposta[0].integerValue;
    NSMutableArray<NSArray<NSString *> *> *candidatos = [NSMutableArray array];   // [categoria, id]
    if (codigo == 200) {
        NSArray<NSString *> *p = [resposta[0] componentsSeparatedByString:@" "];
        if (p.count >= 3) [candidatos addObject:@[p[1], p[2]]];
    } else if (codigo == 210 || codigo == 211) {
        for (NSUInteger i = 1; i < resposta.count; i++) {
            NSArray<NSString *> *p = [resposta[i] componentsSeparatedByString:@" "];
            if (p.count >= 2) [candidatos addObject:@[p[0], p[1]]];
        }
    } else if (codigo != 202) {
        // 500 «Unknown application» (o tocaTintas por registar) ou outro erro do
        // servidor: nada se guarda.
        NSLog(@"[CD] gnudb recusou a consulta de %@: %@", cddb, resposta[0]);
        return nil;
    }

    // A primeira entrada com tantas faixas como o disco. Numa aproximada (211) é
    // essa a única garantia de que se trata do mesmo disco.
    NSDictionary *resultado = nil;
    for (NSArray<NSString *> *c in candidatos) {
        NSArray<NSString *> *entrada = ZPComandoGnudb([NSString stringWithFormat:@"cddb+read+%@+%@", c[0], c[1]], email);
        if (entrada.count == 0 || entrada[0].integerValue != 210) continue;

        // Um campo comprido vem partido em várias linhas com a mesma chave, a
        // juntar pela ordem.
        NSMutableDictionary<NSString *, NSMutableString *> *campos = [NSMutableDictionary dictionary];
        for (NSUInteger i = 1; i < entrada.count; i++) {
            NSString *l = entrada[i];
            if ([l hasPrefix:@"#"]) continue;
            NSRange igual = [l rangeOfString:@"="];
            if (igual.location == NSNotFound) continue;
            NSString *chave = [l substringToIndex:igual.location];
            if (!campos[chave]) campos[chave] = [NSMutableString string];
            [campos[chave] appendString:[l substringFromIndex:NSMaxRange(igual)]];
        }
        NSMutableDictionary<NSString *, NSString *> *faixas = [NSMutableDictionary dictionary];
        for (NSInteger n = 0; campos[[NSString stringWithFormat:@"TTITLE%ld", (long)n]]; n++) {
            NSString *titulo = ZPDesescaparXmcd(campos[[NSString stringWithFormat:@"TTITLE%ld", (long)n]]);
            titulo = [titulo stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
            if (titulo.length) faixas[[@(n + 1) description]] = titulo;
        }
        if ((NSInteger)faixas.count != numero) continue;

        // DTITLE é «Artista / Álbum»; sem a barra, o mesmo nos dois.
        NSString *dtitle = ZPDesescaparXmcd(campos[@"DTITLE"] ?: @"");
        NSRange barra = [dtitle rangeOfString:@" / "];
        NSString *artista = barra.location == NSNotFound ? dtitle : [dtitle substringToIndex:barra.location];
        NSString *album = barra.location == NSNotFound ? dtitle : [dtitle substringFromIndex:NSMaxRange(barra)];
        NSCharacterSet *espacos = NSCharacterSet.whitespaceCharacterSet;
        resultado = @{ @"fonte": @"gnudb",
                       @"artista": [artista stringByTrimmingCharactersInSet:espacos],
                       @"album": [album stringByTrimmingCharactersInSet:espacos],
                       @"disco": @1,
                       @"faixas": faixas };
        break;
    }

    if (!resultado) {
        [@{ @"naoEncontrado": @YES, @"quando": [NSDate date] } writeToURL:cache atomically:YES];
        NSLog(@"[CD] O gnudb não conhece o disco %@ (%ld faixas).", cddb, (long)numero);
        return nil;
    }
    [resultado writeToURL:cache atomically:YES];
    #ifdef DEBUG
    NSLog(@"[CD] gnudb: %@ — %@, %lu faixas.", resultado[@"artista"], resultado[@"album"],
          (unsigned long)[resultado[@"faixas"] count]);
    #endif
    return resultado;
}

#pragma mark CD de áudio: identificação

// Lê o disco, a fonoteca e a internet (o MusicBrainz e, se ele não souber, o
// gnudb), pela ordem das preferências, e
// prepara o que se mostra de cada faixa. Fora do thread principal; o resultado
// vai para as propriedades no principal.
- (void)identificarCD:(NSURL *)volume perguntar:(BOOL)perguntar {
    NSString *ordem = ZPCurrentCDMetadataOrder();
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSArray<NSURL *> *faixas = ZPFaixasDoCD(volume);
        BOOL nenhuma = [ordem isEqualToString:@"none"];
        BOOL internetPrimeiro = [ordem isEqualToString:@"internet_local"];

        // A fonoteca pelo identificador freedb.
        NSInteger numero = 0;
        NSString *cddb = nenhuma ? nil : ZPIdentificadorFreedbDoCD(volume, &numero);
        NSURL *pasta = (cddb && numero == (NSInteger)faixas.count)
            ? [self pastaDoAlbumComChave:[@"cddb:" stringByAppendingString:cddb] faixas:numero disco:0] : nil;

        // O MusicBrainz: sempre que vem primeiro; senão, só se a fonoteca não
        // reconheceu o disco.
        NSData *capaInternet = nil;
        NSDictionary *internet = (!nenhuma && (internetPrimeiro || !pasta))
            ? [self metadadosMusicBrainzDoCD:volume capa:&capaInternet] : nil;
        // O gnudb, nas mesmas condições, para o que o MusicBrainz não conhece.
        if (!internet && !nenhuma && (internetPrimeiro || !pasta)) internet = [self metadadosGnudbDoCD:volume];

        // Segunda oportunidade na fonoteca: o álbum com o MBID que o MusicBrainz
        // deu, para os discos sem CDDB. Dá o ganho e, por omissão, nomes e capa.
        if (!pasta && [internet[@"mbid"] length] > 0) {
            pasta = [self pastaDoAlbumComChave:[@"mbid:" stringByAppendingString:internet[@"mbid"]]
                                        faixas:(NSInteger)faixas.count disco:[internet[@"disco"] integerValue]];
        }

        // Faixas do álbum na fonoteca, pelo número de faixa (ou pela ordem).
        NSMutableDictionary<NSNumber *, NSDictionary *> *locais = [NSMutableDictionary dictionary];
        NSArray<NSURL *> *ripadas = pasta ? ZPFaixasDaPasta(pasta) : @[];
        for (NSUInteger i = 0; i < ripadas.count; i++) {
            NSDictionary<NSString *, NSString *> *etiquetas = ZPEtiquetasDaFaixa(ripadas[i]);
            NSInteger n = [etiquetas[@"TRACKNUMBER"] integerValue];
            if (n <= 0) n = (NSInteger)i + 1;
            NSMutableDictionary *info = [etiquetas mutableCopy];
            info[@"FICHEIRO"] = ripadas[i];
            locais[@(n)] = info;
        }

        // Quem dá os nomes: a fonte que vem primeiro, se respondeu; senão a outra.
        BOOL nomesDaInternet = internet && (internetPrimeiro || locais.count == 0);

        NSString *nomeDoVolume = volume.lastPathComponent;
        NSMutableDictionary<NSString *, NSDictionary *> *porFaixa = [NSMutableDictionary dictionary];
        // O freedb também dá a chave de contagem dos discos que ninguém conhece.
        NSString *cddbDoDisco = cddb ?: ZPIdentificadorFreedbDoCD(volume, NULL);
        NSMutableDictionary<NSString *, NSNumber *> *contagensDaFonoteca = [NSMutableDictionary dictionary];
        NSDictionary *dadosDoDisco = cddbDoDisco ? ZPDadosDoDiscoParaFonoteca(volume) : nil;
        NSString *artista = nil, *album = nil;
        for (NSURL *faixa in faixas) {
            NSInteger n = ZPNumeroDaFaixaDoCD(faixa);
            NSDictionary *local = locais[@(n)];
            NSString *titulo, *artistaDaFaixa, *albumDaFaixa;
            if (nomesDaInternet) {
                titulo = internet[@"faixas"][[@(n) description]];
                artistaDaFaixa = internet[@"artista"];
                albumDaFaixa = internet[@"album"];
            } else {
                titulo = local[@"TITLE"];
                artistaDaFaixa = local[@"ARTIST"];
                albumDaFaixa = local[@"ALBUM"];
            }
            // A mesma normalização tipográfica das outras fontes (’ “ ” …).
            if (titulo) titulo = [self replaceSingleQuoteAndSmartQuotes:titulo];
            if (artistaDaFaixa) artistaDaFaixa = [self replaceSingleQuoteAndSmartQuotes:artistaDaFaixa];
            if (albumDaFaixa) albumDaFaixa = [self replaceSingleQuoteAndSmartQuotes:albumDaFaixa];
            NSString *tituloConhecido = titulo;   // antes do «Faixa n» de recurso
            titulo = titulo ?: [NSString stringWithFormat:NSLocalizedString(@"cd_track_title", @"Faixa %ld"), (long)n];
            artista = artistaDaFaixa.length ? artistaDaFaixa : artista;
            album = albumDaFaixa.length ? albumDaFaixa : album;
            NSMutableDictionary *info = [@{ @"numero": @(n), @"titulo": titulo,
                                            @"artista": artistaDaFaixa ?: @"",
                                            @"album": albumDaFaixa.length ? albumDaFaixa : nomeDoVolume } mutableCopy];
            // O ganho vem sempre do ficheiro ripado, quando o disco está na fonoteca.
            if (local[@"FICHEIRO"]) info[@"ficheiro"] = local[@"FICHEIRO"];

            // A contagem: primeiro o UUID da base da fonoteca, pelo disco e pela
            // faixa — o mesmo que o FLAC tem na etiqueta FONOTECA_ID; um disco que a
            // base não conhecia entra agora. Sem base, a do FLAC, se o disco está na
            // fonoteca (a mesma chave que o FLAC daria a tocar); senão os nomes do
            // MusicBrainz; senão o disco.
            NSString *uuid = [self musicaDaFaixa:n doCD:cddbDoDisco faixas:(NSInteger)faixas.count
                                      uuidDoFlac:local[@"FONOTECA_ID"] titulo:tituloConhecido
                                         artista:artistaDaFaixa album:albumDaFaixa
                                           extra:ZPExtraDaFaixaParaFonoteca(dadosDoDisco, n, internet)];
            NSString *chave = ZPChaveDaFonoteca(uuid);
            NSNumber *contagem = uuid ? [self contagemNaFonoteca:uuid] : nil;
            if (contagem) contagensDaFonoteca[chave] = contagem;
            if (!chave && local[@"FICHEIRO"]) {
                chave = ZPChaveDaMusica(local[@"ARTIST"], local[@"ALBUM"], ZPNumeroDaEtiquetaDeFaixa(local[@"DISCNUMBER"]),
                                        ZPNumeroDaEtiquetaDeFaixa(local[@"TRACKNUMBER"]), local[@"TITLE"]) ?: [local[@"FICHEIRO"] path];
            } else if (!chave && internet[@"faixas"][[@(n) description]]) {
                chave = ZPChaveDaMusica(internet[@"artista"], internet[@"album"], [internet[@"disco"] integerValue], n,
                                        internet[@"faixas"][[@(n) description]]);
            }
            chave = chave ?: ZPChaveDeContagemDoCD(cddbDoDisco, n);
            if (chave) info[@"chave"] = chave;
            porFaixa[faixa.path] = info;
        }

        // Um disco sem pasta na fonoteca pode lá estar de outra maneira (uma
        // gravação do Música, outra prensagem, uma cópia sem CDDB=…): o
        // «fonoteca.py ligar-disco» funde as músicas que acabaram de se criar
        // para ele nas versões locais certas, pelos critérios das faixas do
        // Música, e as chaves passam a ser as dessas — a contagem que se vê é
        // logo a do ficheiro. O Renascent, a 2-12-2026, contava do zero.
        if (!pasta && cddbDoDisco.length && porFaixa.count && [self ligarDiscoNaFonoteca:cddbDoDisco]) {
            for (NSURL *faixa in faixas) {
                NSMutableDictionary *info = (NSMutableDictionary *)porFaixa[faixa.path];
                NSInteger n = [info[@"numero"] integerValue];
                NSString *uuid = [self musicaDaFaixa:n doCD:cddbDoDisco faixas:(NSInteger)faixas.count
                                          uuidDoFlac:nil titulo:nil artista:nil album:nil
                                               extra:ZPExtraDaFaixaParaFonoteca(dadosDoDisco, n, internet)];
                NSString *chave = ZPChaveDaFonoteca(uuid);
                if (!info || !chave || [chave isEqualToString:info[@"chave"]]) continue;
                info[@"chave"] = chave;
                NSNumber *contagem = [self contagemNaFonoteca:uuid];
                if (contagem) contagensDaFonoteca[chave] = contagem;
            }
        }

        // A capa, pela mesma ordem: a do MusicBrainz ou a albumart_backup; a
        // imagem genérica de CD fica para quando não houver nenhuma.
        NSData *capaLocal = nil;
        for (NSString *nome in @[@"albumart_backup/cover.jpg", @"albumart_backup/cover.png", @"cover.jpg", @"folder.jpg"]) {
            if (!pasta) break;
            capaLocal = [NSData dataWithContentsOfURL:[pasta URLByAppendingPathComponent:nome]];
            if (capaLocal) break;
        }
        NSData *capa = internetPrimeiro ? (capaInternet ?: capaLocal) : (capaLocal ?: capaInternet);

        NSString *descricao = (artista && album) ? [NSString stringWithFormat:@"%@ — %@", artista, album] : nomeDoVolume;

        dispatch_async(dispatch_get_main_queue(), ^{
            // O disco pode ter saído entretanto.
            if (![self.cdVolumeURL isEqual:volume]) return;
            self.cdFaixas = porFaixa;
            [self.trackPlayCounts addEntriesFromDictionary:contagensDaFonoteca];
            self.cdCapa = capa;
            self.cdDescricao = descricao;
            [self acertarControlosDoCD];
            #ifdef DEBUG
            NSString *fonte = internet[@"fonte"] ?: @"MusicBrainz";
            NSLog(@"[CD] %@: freedb %@, %ld faixas, ordem %@; fonoteca: %@; internet: %@; nomes de %@.",
                  volume.lastPathComponent, cddb ?: @"?", (long)faixas.count, ordem,
                  pasta ? pasta.path : @"não",
                  internet ? [NSString stringWithFormat:@"%@ %@", fonte, internet[@"mbid"] ?: @""] : @"não",
                  nomesDaInternet ? fonte : (locais.count ? @"fonoteca" : @"lado nenhum"));
            #endif

            // Uma nova identificação (a biblioteca mudou) com o CD já a tocar: o
            // que está à vista passa a usar a informação nova — a lista, os
            // nomes e a capa da faixa em curso, e o ganho dela.
            NSString *prefixo = volume.path;
            if (self.isPlaylistModeActive && [self.audioFiles.firstObject.path hasPrefix:prefixo]) {
                [self createComboBox];
                [self.songComboBox selectItemAtIndex:[self comboBoxIndexForCurrentTrack]];
            }
            NSURL *emCurso = self.currentTrackURL;
            if (emCurso && self.cdFaixas[emCurso.path]) {
                [self mostrarMetadadosDaFaixaDoCD:emCurso];
                [self primeReplayGainForTrack:emCurso];
            }

            if (perguntar) [self perguntarSeTocaCD];
        });
    });
}

- (void)perguntarSeTocaCD {
    NSAlert *alerta = [[NSAlert alloc] init];
    alerta.messageText = [NSString stringWithFormat:NSLocalizedString(@"cd_play_title", @"Tocar o CD «%@»?"), self.cdDescricao ?: @""];
    alerta.informativeText = NSLocalizedString(@"cd_play_text", @"O que acontece ao tocar o CD");
    NSImage *icone = self.cdCapa ? [[NSImage alloc] initWithData:self.cdCapa] : [NSImage imageNamed:@"placeholder"];
    if (icone) alerta.icon = icone;
    [alerta addButtonWithTitle:NSLocalizedString(@"cd_play_button", @"Tocar")];
    [alerta addButtonWithTitle:NSLocalizedString(@"cd_play_later", @"Agora não")];

    __weak typeof(self) fraco = self;
    void (^resposta)(NSModalResponse) = ^(NSModalResponse r) {
        if (r == NSAlertFirstButtonReturn) [fraco tocarCD];
    };
    NSWindow *janela = self.view.window;
    if (janela) {
        [alerta beginSheetModalForWindow:janela completionHandler:resposta];
    } else {
        resposta([alerta runModal]);
    }
}

- (IBAction)tocarCDAction:(id)sender {
    [self tocarCD];
}

// As faixas do disco passam a ser a lista em vigor, como uma lista M3U: a
// biblioteca fica onde estava, e o «Sair da lista» volta a ela.
- (void)tocarCD {
    NSArray<NSURL *> *faixas = self.cdVolumeURL ? ZPFaixasDoCD(self.cdVolumeURL) : @[];
    if (faixas.count == 0) return;

    // Com o leitor ainda a aquecer, a música espera por ele: arrancar já era
    // ouvir a paragem do arranque a meio da primeira faixa.
    if (!self.cdAquecido) {
        self.cdTocarQuandoAquecido = YES;
        self.playCountLabel.stringValue = NSLocalizedString(@"cd_warming", @"A preparar o leitor de CD…");
        return;
    }
    self.cdTocarQuandoAquecido = NO;

    [self stopAudio];
    [self largarAListaDoCiclo];
    self.audioFiles = faixas;
    self.isPlaylistModeActive = YES;
    self.currentTrackIndex = -1;
    self.currentTrackURL = nil;
    if (self.isShuffleModeActive) {
        [self initializeShuffledTrackList];
    }
    [self comecarAListaDoCiclo];
    [self acertarOAleatorioDaEstacao];
    [self createComboBox];
    [self.songComboBox selectItemAtIndex:[self comboBoxIndexForCurrentTrack]];
    [self playAudio];
}

- (void)mostrarMetadadosDaFaixaDoCD:(NSURL *)url {
    NSDictionary *info = self.cdFaixas[url.path];
    if (!info) return;
    NSString *titulo = [NSString stringWithFormat:@"%@. %@", info[@"numero"], info[@"titulo"]];
    NSString *artista = info[@"artista"];
    NSString *album = info[@"album"];
    NSImage *capa = self.cdCapa ? [[NSImage alloc] initWithData:self.cdCapa] : nil;   // sem ela, o CD genérico

    dispatch_async(dispatch_get_main_queue(), ^{
        [self.titleLabel setStringValue:titulo];
        [self.artistLabel setStringValue:artista];
        [self.albumLabel setStringValue:album];
        [self mostrarCapa:capa doAlbum:album];
        [self triggerNowPlayingNotificationWithTitle:titulo artist:artista album:album];
    });
}

- (void)volumeMontado:(NSURL *)volume perguntar:(BOOL)perguntar {
    if (!ZPEhCDDeAudio(volume)) return;
    self.cdVolumeURL = volume;
    [self aquecerLeitorDoCD:volume];
    self.cdFaixas = nil;
    self.cdCapa = nil;
    self.cdDescricao = volume.lastPathComponent;
    [self acertarControlosDoCD];
    [self identificarCD:volume perguntar:perguntar];
}

// Antes de o disco sair: se está a tocar, pára já, que um ficheiro aberto no CD
// impede o sistema de o ejectar. A lista do CD dá lugar à biblioteca.
- (void)volumeVaiDesmontar:(NSURL *)volume {
    if (!self.cdVolumeURL || ![volume.path isEqualToString:self.cdVolumeURL.path]) return;
    NSString *prefixo = self.cdVolumeURL.path;

    BOOL faixaDoCD = [self.currentTrackURL.path hasPrefix:prefixo];
    if (faixaDoCD) {
        [self stopAudio];
        [self discardPrefetchedTrack];
    }
    BOOL listaDoCD = self.isPlaylistModeActive && [self.audioFiles.firstObject.path hasPrefix:prefixo];

    self.cdVolumeURL = nil;
    self.cdFaixas = nil;
    self.cdCapa = nil;
    self.cdDescricao = nil;
    // O próximo disco pode montar no mesmo sítio («Audio CD») com outras músicas.
    for (NSString *caminho in self.chavesDeContagem.allKeys) {
        if ([caminho hasPrefix:[prefixo stringByAppendingString:@"/"]]) [self.chavesDeContagem removeObjectForKey:caminho];
    }
    self.cdGeracao++;   // o aquecimento em curso, se houver, desiste
    self.cdAquecido = NO;
    if (self.cdTocarQuandoAquecido) {
        self.cdTocarQuandoAquecido = NO;
        self.playCountLabel.stringValue = @"";
    }
    [self acertarControlosDoCD];

    // O que estava à vista era do disco: nomes, capa e contagem saem com ele, e
    // não fica nenhuma faixa dada como «em curso» que já não existe.
    if (faixaDoCD) {
        self.currentTrackURL = nil;
        self.currentTrackIndex = -1;
        self.artistLabel.stringValue = @"";
        self.albumLabel.stringValue = @"";
        self.titleLabel.stringValue = @"";
        self.playCountLabel.stringValue = @"";
        [self mostrarCapa:nil doAlbum:nil];
    }

    if (listaDoCD) {
        [self exitPlaylistMode];
    }
}

// Ver ZPAquecerLeitorDeCD. No fim, se entretanto se pediu «Tocar», toca.
- (void)aquecerLeitorDoCD:(NSURL *)volume {
    NSUInteger geracao = ++self.cdGeracao;
    self.cdAquecido = NO;
    self.cdTocarQuandoAquecido = NO;
    NSURL *primeira = ZPFaixasDoCD(volume).firstObject;
    if (!primeira) {
        self.cdAquecido = YES;
        return;
    }
    CFAbsoluteTime montagem = CFAbsoluteTimeGetCurrent();
    __weak typeof(self) fraco = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *resumo = ZPAquecerLeitorDeCD(primeira, montagem, ^BOOL{
            return fraco && fraco.cdGeracao == geracao;
        });
        dispatch_async(dispatch_get_main_queue(), ^{
            typeof(self) forte = fraco;
            if (!forte || forte.cdGeracao != geracao) return;
            NSLog(@"[CD] Aquecimento do leitor — %@.", resumo);
            forte.cdAquecido = YES;
            if (forte.cdTocarQuandoAquecido) {
                forte.playCountLabel.stringValue = @"";
                [forte tocarCD];
            }
        });
    });
}

// O botão ⏏️ e o item «Tocar o CD» do menu Ficheiro seguem o disco no leitor.
- (void)acertarControlosDoCD {
    BOOL comCD = self.cdVolumeURL != nil;
    // Sem disco, o item fica a cinzento com o título simples, como manda a casa:
    // o menu activa sozinho os itens com acção, por isso sem CD não a tem.
    self.cdMenuItem.title = comCD
        ? [NSString stringWithFormat:NSLocalizedString(@"cd_menu_item", @"Tocar o CD «%@»"), self.cdDescricao ?: self.cdVolumeURL.lastPathComponent]
        : NSLocalizedString(@"cd_menu_item_plain", @"Tocar o CD");
    self.cdMenuItem.action = comCD ? @selector(tocarCDAction:) : NULL;
    self.ejectButton.enabled = comCD;
    // O glifo é um emoji, que tem cores próprias e não esbate sozinho.
    self.ejectButton.alphaValue = comCD ? 1.0 : 0.35;
    self.ejectButton.toolTip = comCD
        ? [NSString stringWithFormat:NSLocalizedString(@"cd_eject_tooltip", @"Ejectar «%@»"), self.cdDescricao ?: self.cdVolumeURL.lastPathComponent]
        : nil;
}

- (IBAction)ejectarCDAction:(id)sender {
    [self ejectarCD];
}

// Larga o disco (pára a faixa dele, volta à biblioteca, limpa a interface) e
// pede ao sistema que o ejecte. Ejectar pode levar segundos — o leitor tem de
// parar —, por isso vai para fora do thread principal. Se o sistema recusar,
// o disco volta a ser o CD em vigor e diz-se porquê.
- (void)ejectarCD {
    NSURL *volume = self.cdVolumeURL;
    if (!volume) return;
    [self volumeVaiDesmontar:volume];

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *erro = nil;
        BOOL ejectou = [[NSWorkspace sharedWorkspace] unmountAndEjectDeviceAtURL:volume error:&erro];
        if (!ejectou) {
            // O tocador pode ainda estar a fechar o ficheiro da faixa: mais uma vez.
            [NSThread sleepForTimeInterval:1.0];
            erro = nil;
            ejectou = [[NSWorkspace sharedWorkspace] unmountAndEjectDeviceAtURL:volume error:&erro];
        }
        if (ejectou) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            NSLog(@"[CD] O sistema não ejectou %@: %@", volume.path, erro);
            if ([[NSFileManager defaultManager] fileExistsAtPath:volume.path]) {
                [self volumeMontado:volume perguntar:NO];
            }
            NSAlert *alerta = [[NSAlert alloc] init];
            alerta.messageText = NSLocalizedString(@"cd_eject_failed", @"Não foi possível ejectar o CD.");
            alerta.informativeText = erro.localizedDescription ?: @"";
            NSWindow *janela = self.view.window;
            if (janela) {
                [alerta beginSheetModalForWindow:janela completionHandler:nil];
            } else {
                [alerta runModal];
            }
        });
    });
}

// Chamado uma vez no arranque: o item do menu, os observadores de montagem e um
// CD que já esteja no leitor (esse não pergunta nada — fica o item do menu).
- (void)prepararCDDeAudio {
    NSMenuItem *sair = nil;
    NSMutableArray<NSMenu *> *porVer = [NSMutableArray arrayWithObject:NSApp.mainMenu];
    while (porVer.count && !sair) {
        NSMenu *menu = porVer.lastObject;
        [porVer removeLastObject];
        for (NSMenuItem *item in menu.itemArray) {
            if (item.action == @selector(exitPlaylistModeAction:)) { sair = item; break; }
            if (item.submenu) [porVer addObject:item.submenu];
        }
    }
    self.cdMenuItem = [[NSMenuItem alloc] initWithTitle:NSLocalizedString(@"cd_menu_item_plain", @"Tocar o CD")
                                                 action:@selector(tocarCDAction:) keyEquivalent:@""];
    self.cdMenuItem.target = self;
    if (sair.menu) {
        [sair.menu insertItem:self.cdMenuItem atIndex:[sair.menu indexOfItem:sair]];
    }
    // As faixas do Música, logo a seguir: a janela das que esperam por uma
    // escolha, e o sincronizar à mão (sozinho corre de meia em meia hora).
    NSMenuItem *ligacoes = [[NSMenuItem alloc] initWithTitle:NSLocalizedString(@"music_links_menu", @"Ligar faixas do Música…")
                                                      action:@selector(abrirLigacoesDoMusica:) keyEquivalent:@""];
    NSMenuItem *sincronizar = [[NSMenuItem alloc] initWithTitle:NSLocalizedString(@"music_sync_menu", @"Sincronizar com o Música")
                                                         action:@selector(sincronizarComOMusicaAgora:) keyEquivalent:@""];
    ligacoes.target = self;
    sincronizar.target = self;
    if (sair.menu) {
        [sair.menu insertItem:ligacoes atIndex:[sair.menu indexOfItem:sair]];
        [sair.menu insertItem:sincronizar atIndex:[sair.menu indexOfItem:sair]];
    }
    [self acertarControlosDoCD];

    NSNotificationCenter *centro = [[NSWorkspace sharedWorkspace] notificationCenter];
    __weak typeof(self) fraco = self;
    [centro addObserverForName:NSWorkspaceDidMountNotification object:nil queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *nota) {
        [fraco volumeMontado:nota.userInfo[NSWorkspaceVolumeURLKey] perguntar:YES];
    }];
    [centro addObserverForName:NSWorkspaceWillUnmountNotification object:nil queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *nota) {
        [fraco volumeVaiDesmontar:nota.userInfo[NSWorkspaceVolumeURLKey]];
    }];
    // Todos os CDs de áudio montam em «Audio CD», e o ripper desmonta e volta a
    // montar o disco para o ler. Um aviso de desmontagem que chegue atrasado, com
    // o caminho já montado de novo, é de um disco que já lá não está: o que lá
    // está fica (e, se um «vai desmontar» atrasado o tiver apagado, volta).
    [centro addObserverForName:NSWorkspaceDidUnmountNotification object:nil queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *nota) {
        NSURL *volume = nota.userInfo[NSWorkspaceVolumeURLKey];
        if (ZPEhCDDeAudio(volume)) {
            if (!fraco.cdVolumeURL) [fraco volumeMontado:volume perguntar:NO];
            return;
        }
        [fraco volumeVaiDesmontar:volume];
    }];

    // Mudar a ordem das fontes nas preferências volta a identificar o disco.
    [[NSNotificationCenter defaultCenter] addObserverForName:kCDMetadataOrderChangedNotification object:nil
                                                       queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *nota) {
        NSURL *volume = fraco.cdVolumeURL;
        if (volume) [fraco identificarCD:volume perguntar:NO];
    }];

    for (NSURL *volume in [[NSFileManager defaultManager] mountedVolumeURLsIncludingResourceValuesForKeys:nil
                                                                                                 options:NSVolumeEnumerationSkipHiddenVolumes]) {
        if (ZPEhCDDeAudio(volume)) {
            [self volumeMontado:volume perguntar:NO];
            break;
        }
    }
}

// Add Ogg Opus support
// Os bytes de um Opus aberto da ranhura do adiantamento. A op_open_memory guarda
// só o ponteiro: sem quem segure o NSData, o ARC larga-o à saída do
// -handleOpusPlayback:, a ranhura (lida mapeada) é desmapeada, e a primeira
// leitura da AudioQueue vai a memória que já não existe — foi assim que o
// primeiro Opus da fonoteca mandou a app abaixo, em op_mem_read. É o mesmo
// cuidado do gWvKeptData do WavPack. Só se mexe nisto no thread principal, e
// sempre depois de o descodificador anterior estar libertado.
static NSData *gOpusKeptData = nil;

- (void)handleOpusPlayback:(NSURL *)trackURL {
    [self startBs2bIfNeeded];

    // O ganho ANTES de tocar, e não depois. O tap multiplica as amostras à
    // cabeça da cadeia, portanto tudo o que passe por lá antes de isto correr
    // sai com o ganho da faixa anterior — ver «ReplayGain adiantado». Vai à
    // frente do -takePrefetchedDataForTrack:, que esvazia a ranhura de onde este
    // ganho vem.
    [self primeReplayGainForTrack:trackURL];

    // Step 1: Clean up previous playback if necessary
    [self terminateOpusPlayback];

    // Step 2: Open the new Opus file
    NSData *dataToUse = [self takePrefetchedDataForTrack:trackURL];

    int error;
    OggOpusFile *opusFile = NULL;
    // O descodificador anterior já foi libertado pelo -terminateOpusPlayback,
    // portanto os bytes dele podem ir.
    gOpusKeptData = dataToUse;
    if (dataToUse) {
        opusFile = op_open_memory(gOpusKeptData.bytes, gOpusKeptData.length, &error);
    } else {
        const char *filePath = [trackURL.path UTF8String];
        opusFile = op_open_file(filePath, &error);
    }

    if (error != 0 || opusFile == NULL) {
        #ifdef DEBUG
        NSLog(@"Error opening Opus file: %d", error);
        #endif
        gOpusKeptData = nil;
        return;
    }

    // Step 3: Get stream info (e.g., number of channels) using op_head()
    const OpusHead *opusHead = op_head(opusFile, -1);  // Get the head of the current Opus stream
    int numChannels = opusHead ? opusHead->channel_count : 2;  // Default to stereo if unable to retrieve

    // Always set sampleRate to 48000 for Opus decoding
    int sampleRate = 48000;  // Fixed sample rate for Opus

    // Store the sample rate for progress calculations
    playbackState.sampleRate = sampleRate;

    // Step 4: Extract metadata using ZPOpusDecoder
    ZPOpusDecoder *decoder = nil;
    if (dataToUse) {
        decoder = [[ZPOpusDecoder alloc] initWithData:dataToUse];
    } else {
        decoder = [[ZPOpusDecoder alloc] initWithFilePath:trackURL.path];
    }
    if ([decoder decodeFile]) {
        // Metadata successfully decoded, now display in the UI

        // Update album art image using decoder.albumArt
        dispatch_block_t updateUIBlock = ^{
            [self mostrarCapa:decoder.albumArt doAlbum:decoder.album];   // sem ela, o CD genérico
            if (decoder.albumArt) {
                self.artistLabel.stringValue = decoder.artist ?: @"Unknown Artist";
                // Update album label
                self.albumLabel.stringValue = decoder.album ?: @"Unknown Album";
            }
        };

        // Dispatch the block asynchronously on the main queue
        dispatch_async(dispatch_get_main_queue(), updateUIBlock);


        // Update track title label with track number and song title
        NSString *trackInfo = @"";
        if (decoder.track) {
            trackInfo = [NSString stringWithFormat:@"%@. ", decoder.track];
        }
        trackInfo = [trackInfo stringByAppendingString:decoder.title ?: @"Unknown Title"];
        dispatch_block_t updateTitleLabelBlock = ^{
            self.titleLabel.stringValue = [self comMarcaDaEstacao:trackInfo];
        };

        // Dispatch the block on the main queue to update the title label
        dispatch_async(dispatch_get_main_queue(), updateTitleLabelBlock);

    } else {
        // Handle case when metadata extraction fails. A imagem genérica é a
        // placeholder.png dos recursos; a «defaultAlbumArt» que aqui estava não
        // existia no projecto e deixava a capa vazia.
        [self mostrarCapa:nil doAlbum:nil];
        self.artistLabel.stringValue = @"Unknown Artist";
        self.albumLabel.stringValue = @"Unknown Album";
        self.titleLabel.stringValue = @"Unknown Title";
    }

    // Step 5: Initialize Core Audio with the necessary format for Opus playback
    AudioStreamBasicDescription audioFormat = {0};
    audioFormat.mSampleRate = sampleRate;  // Use fixed sample rate of 48 kHz
    audioFormat.mFormatID = kAudioFormatLinearPCM;
    audioFormat.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
    audioFormat.mBytesPerPacket = numChannels * 2;  // 2 bytes per sample, adjust for mono or stereo
    audioFormat.mFramesPerPacket = 1;
    audioFormat.mBytesPerFrame = numChannels * 2;
    audioFormat.mChannelsPerFrame = numChannels;
    audioFormat.mBitsPerChannel = 16;

    // Step 6: Calculate dynamic buffer size based on bitrate, with a minimum of 1 second
    int bitrate = op_bitrate(opusFile, -1);  // Get the bitrate of the current stream
    if (bitrate <= 0) {
        #ifdef DEBUG
        NSLog(@"Error retrieving Opus bitrate, using default bitrate of 64000 bps.");
        #endif
        bitrate = 64000;  // Fallback to a default bitrate (e.g., 64 kbps)
    }

    // Correct buffer size calculation based on uncompressed audio data
    double bufferDuration = 1.0;  // Buffer duration in seconds (may adjust)
    size_t bufferSize = audioFormat.mBytesPerFrame * audioFormat.mSampleRate * bufferDuration; // For bufferDuration
    size_t maxBufferSize = 1024 * 1024; // Limit the buffer size to 1MB
    playbackState.bufferSize = (UInt32)MIN(bufferSize, maxBufferSize);

    playbackState.opusFile = opusFile;
    playbackState.isPlaying = YES;

    playbackState.client_data = self;  // Set client_data to self for callback access

    // Step 7: Calculate the total duration of the Opus file in seconds
    int64_t totalSamples = op_pcm_total(opusFile, -1);  // -1 for total across all streams
    playbackState.totalDuration = (double)totalSamples / 48000.0;  // Use 48 kHz for Opus

    // Step 8: Create the audio queue for playback
    OSStatus status = AudioQueueNewOutput(&audioFormat, MyAudioQueueOutputCallback, &playbackState, NULL, NULL, 0, &playbackState.audioQueue);

    if (status != noErr) {
        #ifdef DEBUG
        NSLog(@"Error creating audio queue: %d", (int)status);
        #endif
        op_free(opusFile);
        return;
    }

    // Step 9: Allocate audio buffers and start playback
    for (int i = 0; i < NUM_BUFFERS; i++) {
        status = AudioQueueAllocateBuffer(playbackState.audioQueue, playbackState.bufferSize, &playbackState.buffers[i]);
        if (status != noErr) {
            #ifdef DEBUG
            NSLog(@"Error allocating buffer: %d", (int)status);
            #endif
            op_free(opusFile);
            AudioQueueDispose(playbackState.audioQueue, true);
            return;
        }
        MyAudioQueueOutputCallback(&playbackState, playbackState.audioQueue, playbackState.buffers[i]);
    }

    // Step 10: Start the queue
    AudioQueueStart(playbackState.audioQueue, NULL);

    // Procura de silêncios longos nesta faixa
    [self beginSilenceAnalysisForTrack:trackURL];

    // Step 11: Start progress updates using AudioQueueGetCurrentTime for more accuracy
    if (self.progressUpdateTimer) {
        [self.progressUpdateTimer invalidate];
    }
    self.progressUpdateTimer = [NSTimer scheduledTimerWithTimeInterval:0.1
                                                                target:self
                                                              selector:@selector(updateOpusProgress)
                                                              userInfo:nil
                                                               repeats:YES];
    // Step 12: Count updates
    // O rótulo segue o estado do acompanhamento: numa faixa nova fica vazio, numa
    // retoma mantém a contagem que já estava visível.
    [self refreshPlayCountLabel];

    // A contagem é tratada pelo acompanhamento comum, armado por -playAudio e por
    // -playNextTrack. Aqui havia um dispatch_after que incrementava directamente em
    // modo de repetição: não era cancelável ao avançar de faixa e, como o caminho
    // comum também contava, a mesma reprodução era contada duas vezes.
}

// Add this method to update the progress bar based on Opus playback progress
- (void)updateOpusProgress {
    if (playbackState.audioQueue && playbackState.isPlaying) {
        AudioTimeStamp timeStamp;
        Boolean discontinuity;
        OSStatus status = AudioQueueGetCurrentTime(playbackState.audioQueue, NULL, &timeStamp, &discontinuity);

        if (status == noErr && timeStamp.mSampleTime >= 0) { // Ensure valid timestamp
            // Ensure correct sample rate from playback state
            double sampleRate = playbackState.sampleRate > 0 ? playbackState.sampleRate : 48000.0;

            // Calculate the current time in seconds. A AudioQueue só conta o que
            // reproduziu, por isso somam-se as frames saltadas nos silêncios.
            double currentTime = (timeStamp.mSampleTime + playbackState.skippedFrames) / sampleRate;

            // Ensure totalDuration is correctly initialized
            if (playbackState.totalDuration > 0) {
                currentTime = MIN(currentTime, playbackState.totalDuration);

                // Calculate progress percentage
                double progress = (currentTime / playbackState.totalDuration) * 100.0;

                // Update the progress bar on the main thread
                dispatch_async(dispatch_get_main_queue(), ^{
                    [self.progressBar setDoubleValue:progress];
                });

                // Handle playback completion if the progress is near or exceeds 100%
                if (fabs(currentTime - playbackState.totalDuration) < 0.01) {
                    [self handleOpusPlaybackCompletion];
                }
            }
        } else if (discontinuity) {
            #ifdef DEBUG
            NSLog(@"AudioQueue discontinuity detected.");
            #endif
            // Optionally handle discontinuity (e.g., reset progress, pause, etc.)
        }
    }

    // Verifica se estamos dentro de um silêncio longo e, se for o caso, salta-o
    [self checkForSilenceAndSkip];
}

- (void)terminateOpusPlayback {

    if (playbackState.isPlaying) {
        // Stop the audio queue but wait for all pending buffers to be processed
        AudioQueueStop(playbackState.audioQueue, false);
        playbackState.isPlaying = NO;
    }
    
    // A fila primeiro, o descodificador depois. O AudioQueueStop de cima não
    // espera — com «false» deixa os buffers pendentes chegar ao fim —, e o
    // callback continuava a poder correr e a ler do OggOpusFile já libertado.
    // O AudioQueueDispose com «true» pára de imediato e só volta quando já não
    // há callback nenhum por chamar.
    if (playbackState.audioQueue) {
        AudioQueueDispose(playbackState.audioQueue, true);
        playbackState.audioQueue = NULL;
    }

    if (playbackState.opusFile) {
        op_free(playbackState.opusFile);
        playbackState.opusFile = NULL;
    }

    if (self.progressUpdateTimer) {
        [self.progressUpdateTimer invalidate];
        self.progressUpdateTimer = nil;
    }
    
    // O memset de baixo apagava o ponteiro de um .ape aberto sem o fechar.
    [self closeApeDecoder];

    // Reset playback state variables
    memset(&playbackState, 0, sizeof(playbackState)); // Properly reset all variables

}

- (void)handleOpusPlaybackCompletion {
    // Clear any previous Now Playing notifications
    [[UNUserNotificationCenter currentNotificationCenter] removePendingNotificationRequestsWithIdentifiers:@[@"NowPlaying"]];

    // Ensure the current track maps to its original counterpart
    #ifdef DEBUG
    NSURL *originalTrackURL = self.shuffledToOriginalMap[self.currentTrackURL] ?: self.currentTrackURL;

    NSLog(@"Playback completed for track: %@", self.currentTrackURL);
    NSLog(@"Original Track URL: %@", originalTrackURL);
    #endif

    // Check if repeat mode is active, replay the current track if it is
    if (self.isRepeatModeActive) {
        // A faixa chegou ao fim: a repetição é uma reprodução nova e deve contar
        // outra vez, ao contrário de uma simples retoma.
        [self resetPlayCountTracking];
        [self playAudio];  // Replay the same track
    } else {
    // Otherwise, move to the next track
        [self playNextTrack];
    }
}

- (void)requestNotificationPermission {
    UNUserNotificationCenter *center = [UNUserNotificationCenter currentNotificationCenter];
    [center requestAuthorizationWithOptions:(UNAuthorizationOptionAlert + UNAuthorizationOptionSound)
                          completionHandler:^(BOOL granted, NSError * _Nullable error) {
        if (!granted) {
            #ifdef DEBUG
            NSLog(NSLocalizedString(@"notification_permission_not_granted", @"Notification permission not granted."));
            #endif
        }
    }];
}

// Empurra ganho e pico juntos para o streamer. São lidos de sítios diferentes
// das etiquetas e por ordem imprevisível, por isso manda-se sempre o par
// completo com o que já se souber — a última chamada é a que fica a valer.
- (void)pushReplayGainToStreamer {
    if (!self.airPlayStreamer) {
        #ifdef DEBUG
        NSLog(@"[ReplayGain] AirPlayStreamer é nil; ganho não actualizado.");
        #endif
        return;
    }

    // A política — nenhuma, por faixa ou por álbum — está nas preferências, e
    // é resolvida num sítio só para o leitor de Opus poder usar a mesma.
    float ganho = 0.0f, pico = 0.0f;
    ZPResolveReplayGain(self.replayGainValue, self.replayGainPeak,
                        self.replayGainAlbumValue, self.replayGainAlbumPeak,
                        &ganho, &pico);

    #ifdef DEBUG
    NSLog(@"[ReplayGain] A enviar %.2f dB (pico %.4f) — faixa %.2f/%.4f, álbum %.2f/%.4f.",
          ganho, pico, self.replayGainValue, self.replayGainPeak,
          self.replayGainAlbumValue, self.replayGainAlbumPeak);
    #endif

    [self.airPlayStreamer updateReplayGainValue:ganho trackPeak:pico];
}

- (void)extractAndDisplayFlacMetadataWithLibFLAC:(NSURL *)fileURL {
    // Aqui estavam os quatro campos a serem postos a zero. Parecia a defesa
    // certa e era meio problema: punha-os a zero mas NÃO empurrava esse zero
    // para o streamer, portanto o streamer ficava com o ganho da faixa anterior
    // até chegar um push novo — e numa faixa sem etiquetas de ReplayGain nenhuma
    // esse push não chegava nunca, e a faixa inteira tocava com o ganho da
    // outra. Quem repõe agora é o -primeReplayGainForTrack:, antes do -play, e
    // esse empurra sempre o que repõe.
    //
    // Esta leitura continua a servir a interface — etiquetas, capa, notificação
    // — e volta a empurrar o ganho que encontrar. Chega tarde, e não faz mal
    // nenhum: é o mesmo valor que já lá está.

    // Initialize the FLAC decoder
    FLAC__StreamDecoder *decoder = FLAC__stream_decoder_new();
    if (!decoder) {
        #ifdef DEBUG
        NSLog(@"Error: Could not create FLAC decoder");
        #endif
        return;
    }

    // Ensure the decoder responds to all metadata blocks
    FLAC__stream_decoder_set_metadata_respond_all(decoder);

    // Initialize the decoder with file and callbacks
    FLAC__StreamDecoderInitStatus init_status = FLAC__stream_decoder_init_file(
        decoder,
        [fileURL.path UTF8String],
        flac_write_callback,  // Stub write callback
        flac_metadata_callback, // Metadata callback for handling metadata blocks
        flac_error_callback,  // Error handling callback
        (__bridge void *)(self)
    );

    if (init_status != FLAC__STREAM_DECODER_INIT_STATUS_OK) {
        #ifdef DEBUG
        NSLog(@"Error: Could not initialize FLAC decoder for file: %@", fileURL.path);
        #endif
        FLAC__stream_decoder_delete(decoder);
        return;
    }

    // Process the file until all metadata is read
    self.flacCapasLidas = 0;
    if (!FLAC__stream_decoder_process_until_end_of_metadata(decoder)) {
        #ifdef DEBUG
        NSLog(@"Error: Failed to process FLAC metadata for file: %@", fileURL.path);
        #endif
    } else {
        BOOL semCapa = self.flacCapasLidas == 0;
        dispatch_block_t updateUI = ^{
            // Access the UI elements safely on the main thread
            NSString *artist = self.artistLabel.stringValue;
            NSString *album = self.albumLabel.stringValue;
            NSString *title = [self tituloSemMarca];
            // Sem PICTURE: o CD genérico, e não a capa da faixa anterior.
            if (semCapa) [self mostrarCapa:nil doAlbum:album];

            // Trigger the notification now that metadata is fully extracted
            [self triggerNowPlayingNotificationWithTitle:title artist:artist album:album];
        };

        // Dispatch the block to the main thread to update the UI
        dispatch_async(dispatch_get_main_queue(), updateUI);
    }

    // Clean up
    FLAC__stream_decoder_finish(decoder);
    FLAC__stream_decoder_delete(decoder);
}

// Stub for write callback (no audio data is being processed)
FLAC__StreamDecoderWriteStatus flac_write_callback(const FLAC__StreamDecoder *decoder,
                                                   const FLAC__Frame *frame,
                                                   const FLAC__int32 * const buffer[],
                                                   void *client_data) {
    return FLAC__STREAM_DECODER_WRITE_STATUS_CONTINUE;
}

// Error callback function for handling errors during decoding
void flac_error_callback(const FLAC__StreamDecoder *decoder,
                         FLAC__StreamDecoderErrorStatus status,
                         void *client_data) {
    #ifdef DEBUG
    NSLog(@"FLAC decoding error: %d", status);
    #endif
}

// Helper function to print the VORBIS comment (adapted for Objective-C)
NSString *print_vorbis_comment(const FLAC__StreamMetadata_VorbisComment_Entry *entry, ZPPrincipal *self) {
    NSString *entry_str = [[NSString alloc] initWithBytes:entry->entry
                                                   length:entry->length
                                                 encoding:NSUTF8StringEncoding];
    if (!entry_str) {
        #ifdef DEBUG
        NSLog(@"Error: Failed to decode Vorbis comment");
        #endif
        return nil;
    }

    // Variables to hold metadata
    static NSString *trackNumber = @"Unknown Track";
    static NSString *artist      = @"Unknown Artist";
    static NSString *album       = @"Unknown Album";
    static NSString *title       = @"Unknown Title";

    // Check if this line starts with ARTIST=, ALBUM=, TITLE=, TRACKNUMBER=, or REPLAYGAIN_TRACK_GAIN=
    if ([entry_str hasPrefix:@"ARTIST="]) {
        artist = [self replaceSingleQuoteAndSmartQuotes:[entry_str substringFromIndex:7]];
        #ifdef DEBUG
        NSLog(@"Artist is: %@", artist);
        #endif
    }
    else if ([entry_str hasPrefix:@"ALBUM="]) {
        album = [self replaceSingleQuoteAndSmartQuotes:[entry_str substringFromIndex:6]];
        #ifdef DEBUG
        NSLog(@"Album is: %@", album);
        #endif
    }
    else if ([entry_str hasPrefix:@"TITLE="]) {
        title = [self replaceSingleQuoteAndSmartQuotes:[entry_str substringFromIndex:6]];
        #ifdef DEBUG
        NSLog(@"Title is: %@", title);
        #endif
    }
    else if ([entry_str hasPrefix:@"TRACKNUMBER="]) {
        trackNumber = [entry_str substringFromIndex:12];
        if ([trackNumber hasPrefix:@"0"]) {
            trackNumber = [trackNumber substringFromIndex:1];
        }
        #ifdef DEBUG
        NSLog(@"Track Number is: %@", trackNumber);
        #endif
    }
    else if ([entry_str hasPrefix:@"REPLAYGAIN_TRACK_GAIN="]) {
        // Example: "REPLAYGAIN_TRACK_GAIN=-5.66 dB" or "REPLAYGAIN_TRACK_GAIN=+2.0 dB"
        NSString *gainString = [entry_str substringFromIndex:22];
        // Remove the trailing " dB" if present
        gainString = [gainString stringByReplacingOccurrencesOfString:@" dB" withString:@""];
        // Convert to float
        float gainValue = [gainString floatValue];
        
        // Store it in the property on the main thread (if UI code might be triggered)
        dispatch_async(dispatch_get_main_queue(), ^{
            // If you haven’t already set self.replayGainValue,
            // you can set it here. Or do additional logic if needed.
            self.replayGainValue = gainValue;
            #ifdef DEBUG
            NSLog(@"[ReplayGain] FLAC track gain: %f dB", self.replayGainValue);
            #endif
            [self pushReplayGainToStreamer];
        });
    }
    else if ([entry_str hasPrefix:@"REPLAYGAIN_ALBUM_GAIN="]) {
        NSString *gainString = [[entry_str substringFromIndex:22]
                                stringByReplacingOccurrencesOfString:@" dB" withString:@""];
        float gainValue = [gainString floatValue];

        dispatch_async(dispatch_get_main_queue(), ^{
            self.replayGainAlbumValue = gainValue;
            #ifdef DEBUG
            NSLog(@"[ReplayGain] FLAC album gain: %f dB", self.replayGainAlbumValue);
            #endif
            [self pushReplayGainToStreamer];
        });
    }
    else if ([entry_str hasPrefix:@"REPLAYGAIN_ALBUM_PEAK="]) {
        float peakValue = [[entry_str substringFromIndex:22] floatValue];

        dispatch_async(dispatch_get_main_queue(), ^{
            self.replayGainAlbumPeak = peakValue;
            #ifdef DEBUG
            NSLog(@"[ReplayGain] FLAC album peak: %f", self.replayGainAlbumPeak);
            #endif
            [self pushReplayGainToStreamer];
        });
    }
    else if ([entry_str hasPrefix:@"REPLAYGAIN_TRACK_PEAK="]) {
        // Exemplo: "REPLAYGAIN_TRACK_PEAK=0.988525"
        float peakValue = [[entry_str substringFromIndex:22] floatValue];

        dispatch_async(dispatch_get_main_queue(), ^{
            self.replayGainPeak = peakValue;
            #ifdef DEBUG
            NSLog(@"[ReplayGain] FLAC track peak: %f", self.replayGainPeak);
            #endif
            [self pushReplayGainToStreamer];
        });
    }

    // Format the title with the track number
    NSString *formattedTitle = [NSString stringWithFormat:@"%@. %@", trackNumber, title];

    // Update the UI elements on the main thread
    dispatch_async(dispatch_get_main_queue(), ^{
        [self.artistLabel setStringValue:artist];
        [self.albumLabel setStringValue:album];
        [self.titleLabel setStringValue:[self comMarcaDaEstacao:formattedTitle]];
        [self.trackNumberLabel setStringValue:trackNumber];
    });

    return entry_str;
}

// Metadata callback function
void flac_metadata_callback(const FLAC__StreamDecoder *decoder,
                               const FLAC__StreamMetadata *metadata,
                               void *client_data) {
    ZPPrincipal *self = (__bridge ZPPrincipal *)client_data;

    // Log the type of metadata received
    #ifdef DEBUG
    NSLog(@"Metadata block type: %d", metadata->type);
    #endif

    switch (metadata->type) {
        case FLAC__METADATA_TYPE_VORBIS_COMMENT: {
            #ifdef DEBUG
            NSLog(@"\nVORBIS Comment block detected");
            #endif

            // Iterate through all VORBIS comments and process each one
            for (unsigned i = 0; i < metadata->data.vorbis_comment.num_comments; i++) {
                NSString *comment = print_vorbis_comment(&metadata->data.vorbis_comment.comments[i], self);
                
                // If replaceSingleQuoteAndSmartQuotes interacts with UI, ensure it's on the main thread
                dispatch_block_t processComment = ^{
                    [self replaceSingleQuoteAndSmartQuotes:comment];
                };
                dispatch_async(dispatch_get_main_queue(), processComment);
            }
            break;
        }
        case FLAC__METADATA_TYPE_PICTURE: {
            #ifdef DEBUG
            NSLog(@"\nPICTURE block detected");
            #endif
            // Log image dimensions and MIME type if present
            if (metadata->data.picture.mime_type) {
                #ifdef DEBUG
                NSString *mimeType = [NSString stringWithUTF8String:metadata->data.picture.mime_type];
                NSLog(@"MIME type: %@", mimeType);
                #endif
            }
            #ifdef DEBUG
            NSLog(@"Dimensions: %ux%u pixels", metadata->data.picture.width, metadata->data.picture.height);
            #endif

            // Process and display the cover art if data exists
            NSUInteger dataLength = metadata->data.picture.data_length;
            if (dataLength > 0) {
                NSData *imageData = [NSData dataWithBytes:metadata->data.picture.data length:dataLength];
                if (imageData) {
                    NSImage *coverArt = [[NSImage alloc] initWithData:imageData];
                    if (coverArt) {
                        self.flacCapasLidas += 1;
                        // O álbum já está na etiqueta: o bloco VORBIS_COMMENT
                        // vem antes e a fila principal é por ordem.
                        dispatch_block_t updateCoverArt = ^{
                            [self mostrarCapa:coverArt doAlbum:self.albumLabel.stringValue];
                            #ifdef DEBUG
                            NSLog(@"Cover Art updated successfully.");
                            #endif
                        };
                        dispatch_async(dispatch_get_main_queue(), updateCoverArt);
                    } else {
                        #ifdef DEBUG
                        NSLog(@"Failed to create NSImage from the extracted data.");
                        #endif
                    }
                }
            } else {
                #ifdef DEBUG
                NSLog(@"Image data length is zero.");
                #endif
            }
            break;
        }
        default: {
            #ifdef DEBUG
            NSLog(@"Skipping metadata block type: %d", metadata->type);
            #endif
            break;
        }
    }

}

#pragma mark - WavPack

// Para evitar os pops no início de cada reprodução
- (void)applyFadeInToAudioBuffer:(int16_t *)buffer
                  totalSamples:(uint32_t)samples
                  numChannels:(int)numChannels
                   sampleRate:(int)sampleRate {
    uint32_t fadeSamples = sampleRate / 20; // 50 ms
    fadeSamples = MIN(fadeSamples, samples);
    
    for (uint32_t i = 0; i < fadeSamples; i++) {
        float factor = (float)i / (float)fadeSamples;
        for (int ch = 0; ch < numChannels; ch++) {
            int index = i * numChannels + ch;
            buffer[index] = (int16_t)(buffer[index] * factor);
        }
    }
}

// Add this method to update the progress bar based on WavPack playback progress
- (void)updateWavPackProgress {
    if ((playbackState.wpc || playbackState.ape) && playbackState.isPlaying) {
        [self updateProgressBarForWavPack];
    }

    // Verifica se estamos dentro de um silêncio longo e, se for o caso, salta-o
    [self checkForSilenceAndSkip];
}

// Progresso do WavPack a partir do relógio da AudioQueue (que já contabiliza os
// silêncios saltados). WavpackGetProgress fica como reserva para os ficheiros cujo
// número total de amostras não é conhecido.
- (void)updateProgressBarForWavPack {
    double currentTime = 0.0;
    double duration = 0.0;
    double progress = -1.0;

    if ([self currentPlaybackTime:&currentTime duration:&duration] && duration > 0.0) {
        progress = MIN(currentTime / duration, 1.0);
    } else if (playbackState.wpc) {
        progress = WavpackGetProgress(playbackState.wpc);
    }

    if (progress >= 0.0 && progress <= 1.0) {
        // Create a dispatch block for updating the progress bar
        dispatch_block_t updateProgressBar = ^{
            // Convert progress to a percentage and update the progress bar
            [self.progressBar setDoubleValue:progress * 100.0];
        };

        // Dispatch the block to the main thread to update the UI
        dispatch_async(dispatch_get_main_queue(), updateProgressBar);
    } else {
        #ifdef DEBUG
        NSLog(@"Unknown progress.");
        #endif
    }
}

static MemoryBuffer *gWvMemBuffer = NULL;
static NSData *gWvKeptData = nil;

// Start playback for the WavPack file and set up the timer to update progress
- (void)playWavPack:(NSURL *)trackURL {
    [self startBs2bIfNeeded];
    NSURL *originalTrackURL = self.shuffledToOriginalMap[trackURL] ?: trackURL;

    // Convert the file URL path to a UTF-8 string for WavPack
    const char *filePath = [trackURL.path UTF8String];

    // Open the WAVPack file and extract metadata
    [self extractAndDisplayMetadataForWavPack:trackURL];

    NSData *dataToUse = [self takePrefetchedDataForTrack:trackURL];

    char error[80];
    if (dataToUse) {
        if (gWvMemBuffer) { free(gWvMemBuffer); gWvMemBuffer = NULL; }
        gWvKeptData = nil;
        // Sem cópia: -takePrefetchedDataForTrack: já esvaziou a ranhura, portanto
        // estes bytes são nossos e ninguém lhes mexe. O -dataWithData: que aqui
        // estava duplicava o ficheiro todo em memória.
        gWvKeptData = dataToUse;
        gWvMemBuffer = (MemoryBuffer *)malloc(sizeof(MemoryBuffer));
        gWvMemBuffer->data = gWvKeptData.bytes;
        gWvMemBuffer->size = gWvKeptData.length;
        gWvMemBuffer->pos  = 0;
        playbackState.wpc = WavpackOpenFileInputEx(&memoryReader, gWvMemBuffer, NULL, error, 0, 0);
    } else {
        playbackState.wpc = WavpackOpenFileInput(filePath, error, 0, 0);
    }

    if (!playbackState.wpc) {
        #ifdef DEBUG
        NSLog(@"Error opening WAVPack file: %s", error);
        #endif
        if (gWvMemBuffer) { free(gWvMemBuffer); gWvMemBuffer = NULL; }
        gWvKeptData = nil;
        return;
    }

    playbackState.client_data = self;

    int numChannels   = WavpackGetNumChannels(playbackState.wpc);
    int sampleRate    = WavpackGetSampleRate(playbackState.wpc);
    playbackState.numChannels = numChannels;

    // Relógio da faixa, usado pela barra de progresso e pelo salto de silêncios
    playbackState.sampleRate = sampleRate;
    int64_t totalSamples = WavpackGetNumSamples64(playbackState.wpc);
    playbackState.totalDuration = (totalSamples > 0 && sampleRate > 0) ? (double)totalSamples / (double)sampleRate : 0.0;

    #ifdef DEBUG
    NSLog(@"WAVPack File Info: %d channels, %d Hz, %d bits/sample",
          numChannels, sampleRate, WavpackGetBitsPerSample(playbackState.wpc));
    #endif

    AudioStreamBasicDescription audioFormat = {0};
    audioFormat.mSampleRate = sampleRate;
    audioFormat.mFormatID = kAudioFormatLinearPCM;
    audioFormat.mFramesPerPacket = 1;
    audioFormat.mChannelsPerFrame = numChannels;
    audioFormat.mBitsPerChannel = 16;
    audioFormat.mBytesPerFrame  = (16 / 8) * numChannels;
    audioFormat.mBytesPerPacket = audioFormat.mBytesPerFrame;
    audioFormat.mFormatFlags    = kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked;
    audioFormat.mReserved = 0;
    if (WavpackGetMode(playbackState.wpc) & MODE_FLOAT) {
        #ifdef DEBUG
        NSLog(@"WAVPack file contains floating-point data (nota: este caminho converte para int16).");
        #endif
    }
    [self cleanupCoreAudioPlayback];
    int bytesPerFrame = 2 * numChannels;
    playbackState.bufferSize = (UInt32)(sampleRate * bytesPerFrame * 2.0);
    uint32_t maxSamplesToDecode = 10000;
    playbackState.sampleBuffer = malloc((size_t)maxSamplesToDecode * (size_t)numChannels * sizeof(int32_t));
    playbackState.didApplyFadeIn = NO;
    playbackState.isPlaying = YES;
    OSStatus status = AudioQueueNewOutput(&audioFormat, MyAudioQueueOutputCallback, &playbackState, NULL, NULL, 0, &playbackState.audioQueue);
    if (status != noErr) {
        #ifdef DEBUG
        NSLog(@"Error creating audio output queue: %d", (int)status);
        #endif
        free(playbackState.sampleBuffer);
        playbackState.sampleBuffer = NULL;
        WavpackCloseFile(playbackState.wpc);
        playbackState.wpc = NULL;
        if (gWvMemBuffer) { free(gWvMemBuffer); gWvMemBuffer = NULL; }
        gWvKeptData = nil;
        return;
    }
    for (int i = 0; i < NUM_BUFFERS; i++) {
        status = AudioQueueAllocateBuffer(playbackState.audioQueue, playbackState.bufferSize, &playbackState.buffers[i]);
        if (status == noErr) {
            MyAudioQueueOutputCallback(&playbackState, playbackState.audioQueue, playbackState.buffers[i]);
        } else {
            #ifdef DEBUG
            NSLog(@"Error allocating buffer: %d", (int)status);
            #endif
            free(playbackState.sampleBuffer);
            playbackState.sampleBuffer = NULL;
            WavpackCloseFile(playbackState.wpc);
            playbackState.wpc = NULL;
            if (gWvMemBuffer) { free(gWvMemBuffer); gWvMemBuffer = NULL; }
            gWvKeptData = nil;
            return;
        }
    }
    status = AudioQueueStart(playbackState.audioQueue, NULL);
    if (status != noErr) {
        #ifdef DEBUG
        NSLog(@"Error starting audio queue: %d", (int)status);
        #endif
        free(playbackState.sampleBuffer);
        playbackState.sampleBuffer = NULL;
        for (int i = 0; i < NUM_BUFFERS; i++) {
            AudioQueueFreeBuffer(playbackState.audioQueue, playbackState.buffers[i]);
        }
        WavpackCloseFile(playbackState.wpc);
        playbackState.wpc = NULL;
        if (gWvMemBuffer) { free(gWvMemBuffer); gWvMemBuffer = NULL; }
        gWvKeptData = nil;
        return;
    }

    // Procura de silêncios longos nesta faixa
    [self beginSilenceAnalysisForTrack:trackURL];

    // Progress bar timer
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.progressUpdateTimer) {
                [self.progressUpdateTimer invalidate];
            }
            self.progressUpdateTimer = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                                        target:self
                                                                      selector:@selector(updateWavPackProgress)
                                                                      userInfo:nil
                                                                       repeats:YES];
        });
    // Now using the common scheduler
        if (originalTrackURL) {
            [self schedulePlayCountIncrementForTrack:originalTrackURL];
        }
        [self refreshPlayCountLabel];
}

#pragma mark - Reprodução de Monkey's Audio

// Fecha um .ape que esteja aberto. Só no thread principal, e sempre depois de a
// AudioQueue estar parada: é a fila que usa o descodificador.
- (void)closeApeDecoder {
    if (playbackState.ape) {
        c_APEDecompress_Destroy(playbackState.ape);
        playbackState.ape = NULL;
    }
}

// Igual ao -handleWavPackPlayback:, para .ape.
- (void)handleApePlayback:(NSURL *)trackURL {
    [[UNUserNotificationCenter currentNotificationCenter] removePendingNotificationRequestsWithIdentifiers:@[@"NowPlaying"]];

    // O ganho antes de tocar — ver «ReplayGain adiantado».
    [self primeReplayGainForTrack:trackURL];

    if (self.progressUpdateTimer) {
        [self.progressUpdateTimer invalidate];
        self.progressUpdateTimer = nil;
    }

    if (playbackState.audioQueue) {
        AudioQueueDispose(playbackState.audioQueue, true);
        playbackState.audioQueue = NULL;
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        [self.artistLabel setStringValue:@""];
        [self.albumLabel setStringValue:@""];
        [self.titleLabel setStringValue:@""];
    });

    [self playApe:trackURL];
}

// Igual ao -playWavPack:. A libMAC lê do ficheiro e não de memória, portanto a
// ranhura do adiantamento não serve aqui; esvazia-se à mesma, para não ficar a
// ocupar memória com uma faixa que já começou.
- (void)playApe:(NSURL *)trackURL {
    [self startBs2bIfNeeded];
    NSURL *originalTrackURL = self.shuffledToOriginalMap[trackURL] ?: trackURL;

    [self extractAndDisplayMetadataForApe:trackURL];
    (void)[self takePrefetchedDataForTrack:trackURL];

    // Um descodificador de outra faixa ainda aberto — o -stopAudio não fecha o
    // WavPack — seria escolhido antes deste pelo callback, que pergunta primeiro
    // por ele. Fecha-se tudo o que possa sobrar, com a fila já parada.
    [self cleanupCoreAudioPlayback];
    [self closeApeDecoder];
    if (playbackState.wpc) {
        WavpackCloseFile(playbackState.wpc);
        playbackState.wpc = NULL;
        if (gWvMemBuffer) { free(gWvMemBuffer); gWvMemBuffer = NULL; }
        gWvKeptData = nil;
    }
    if (playbackState.opusFile) {
        op_free(playbackState.opusFile);
        playbackState.opusFile = NULL;
    }

    int erro = 0;
    void *ape = ZPAbrirApe(trackURL, &erro);
    if (!ape) {
        NSLog(@"[APE] Não consegui abrir %@ (erro %d).", trackURL.lastPathComponent, erro);
        return;
    }

    int sampleRate  = (int)c_APEDecompress_GetInfo(ape, kZPApeTaxa, 0, 0);
    int bits        = (int)c_APEDecompress_GetInfo(ape, kZPApeBits, 0, 0);
    int numChannels = (int)c_APEDecompress_GetInfo(ape, kZPApeCanais, 0, 0);
    int alinhamento = (int)c_APEDecompress_GetInfo(ape, kZPApeAlinhamento, 0, 0);
    int64_t blocos  = c_APEDecompress_GetInfo(ape, kZPApeTotalDeBlocos, 0, 0);

    if (sampleRate <= 0 || numChannels <= 0 || alinhamento < numChannels * (bits / 8)
        || !(bits == 8 || bits == 16 || bits == 24 || bits == 32)) {
        NSLog(@"[APE] Formato que este caminho não toca: %d Hz, %d bits, %d canais (%@).",
              sampleRate, bits, numChannels, trackURL.lastPathComponent);
        c_APEDecompress_Destroy(ape);
        return;
    }

    #ifdef DEBUG
    NSLog(@"[APE] %@: %d canais, %d Hz, %d bits, %lld blocos.",
          trackURL.lastPathComponent, numChannels, sampleRate, bits, blocos);
    #endif

    playbackState.client_data = self;
    playbackState.numChannels = numChannels;
    playbackState.sampleRate = sampleRate;
    playbackState.totalDuration = (blocos > 0) ? (double)blocos / (double)sampleRate : 0.0;
    playbackState.apeBits = bits;
    playbackState.apeAlinhamento = alinhamento;

    AudioStreamBasicDescription audioFormat = {0};
    audioFormat.mSampleRate       = sampleRate;
    audioFormat.mFormatID         = kAudioFormatLinearPCM;
    audioFormat.mFramesPerPacket  = 1;
    audioFormat.mChannelsPerFrame = numChannels;
    audioFormat.mBitsPerChannel   = 16;
    audioFormat.mBytesPerFrame    = 2 * numChannels;
    audioFormat.mBytesPerPacket   = audioFormat.mBytesPerFrame;
    audioFormat.mFormatFlags      = kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked;

    playbackState.bufferSize = (UInt32)(sampleRate * 2 * numChannels * 2.0);
    // Até 10 000 blocos por chamada ao descodificador, no tamanho de bloco do
    // ficheiro — o callback converte daí para os 16 bits da fila.
    playbackState.sampleBuffer = malloc((size_t)10000 * (size_t)alinhamento);
    playbackState.didApplyFadeIn = NO;
    playbackState.pendingSeekFrame = 0;
    playbackState.skippedFrames = 0;
    playbackState.isPlaying = YES;
    playbackState.ape = ape;

    OSStatus status = AudioQueueNewOutput(&audioFormat, MyAudioQueueOutputCallback, &playbackState,
                                          NULL, NULL, 0, &playbackState.audioQueue);
    if (status == noErr) {
        for (int i = 0; i < NUM_BUFFERS && status == noErr; i++) {
            status = AudioQueueAllocateBuffer(playbackState.audioQueue, playbackState.bufferSize, &playbackState.buffers[i]);
            if (status == noErr) {
                MyAudioQueueOutputCallback(&playbackState, playbackState.audioQueue, playbackState.buffers[i]);
            }
        }
    }
    if (status == noErr) {
        status = AudioQueueStart(playbackState.audioQueue, NULL);
    }
    if (status != noErr) {
        NSLog(@"[APE] A AudioQueue recusou arrancar (%d).", (int)status);
        playbackState.isPlaying = NO;
        if (playbackState.audioQueue) {
            AudioQueueDispose(playbackState.audioQueue, true);
            playbackState.audioQueue = NULL;
        }
        for (int i = 0; i < NUM_BUFFERS; i++) playbackState.buffers[i] = NULL;
        [self closeApeDecoder];
        free(playbackState.sampleBuffer);
        playbackState.sampleBuffer = NULL;
        return;
    }

    [self beginSilenceAnalysisForTrack:trackURL];

    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.progressUpdateTimer) {
            [self.progressUpdateTimer invalidate];
        }
        // O mesmo temporizador do WavPack: serve os dois.
        self.progressUpdateTimer = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                                    target:self
                                                                  selector:@selector(updateWavPackProgress)
                                                                  userInfo:nil
                                                                   repeats:YES];
    });

    if (originalTrackURL) {
        [self schedulePlayCountIncrementForTrack:originalTrackURL];
    }
    [self refreshPlayCountLabel];
}

// Metadados de um .ape: etiquetas APEv2 (como o WavPack, mas lidas à mão — a
// libMAC só as expõe pela interface C++). Os .ape do abcde não trazem capa; nesse
// caso vai-se à cover.jpg ou folder.jpg da pasta do álbum.
- (void)extractAndDisplayMetadataForApe:(NSURL *)trackURL {
    NSDictionary<NSString *, NSData *> *itens = ZPLerEtiquetasAPEv2(trackURL);

    NSString *artist = ZPTextoAPEv2(itens, @"artist") ?: @"Unknown Artist";
    NSString *album  = ZPTextoAPEv2(itens, @"album")  ?: @"Unknown Album";
    NSString *title  = ZPTextoAPEv2(itens, @"title")  ?: trackURL.lastPathComponent.stringByDeletingPathExtension;
    artist = [self replaceSingleQuoteAndSmartQuotes:artist];
    album  = [self replaceSingleQuoteAndSmartQuotes:album];
    title  = [self replaceSingleQuoteAndSmartQuotes:title];

    // «01» ou «1/9»: fica o número, sem zeros à esquerda.
    NSString *trackNumber = [(ZPTextoAPEv2(itens, @"track") ?: @"0") componentsSeparatedByString:@"/"].firstObject;
    NSInteger numero = trackNumber.integerValue;
    trackNumber = [NSString stringWithFormat:@"%ld", (long)numero];

    NSData *coverArtData = nil;
    NSData *binario = itens[@"cover art (front)"];
    if (binario.length > 0) {
        const uint8_t *b = binario.bytes;
        const uint8_t *zero = memchr(b, 0, binario.length);
        if (zero && (NSUInteger)(zero - b) + 1 < binario.length) {
            NSUInteger inicio = (NSUInteger)(zero - b) + 1;
            coverArtData = [binario subdataWithRange:NSMakeRange(inicio, binario.length - inicio)];
        }
    }
    if (!coverArtData) {
        // Primeiro a albumart_backup/cover.jpg (ou .png), onde o abcde guarda a
        // capa de cada álbum; depois os nomes do costume; por fim qualquer
        // imagem da pasta, por ordem alfabética. Ao embutir a capa nos vários
        // formatos, o abcde chega a apagar a cover.jpg do álbum e a deixar só as
        // «cover-resized-NNNN.jpg».
        NSURL *pasta = trackURL.URLByDeletingLastPathComponent;
        for (NSString *nome in @[@"albumart_backup/cover.jpg", @"albumart_backup/cover.png",
                                 @"cover.jpg", @"folder.jpg", @"front.jpg", @"cover.png", @"folder.png"]) {
            coverArtData = [NSData dataWithContentsOfURL:[pasta URLByAppendingPathComponent:nome]];
            if (coverArtData) break;
        }
        if (!coverArtData) {
            NSArray<NSURL *> *conteudo = [[NSFileManager defaultManager] contentsOfDirectoryAtURL:pasta
                                                                       includingPropertiesForKeys:nil
                                                                                          options:NSDirectoryEnumerationSkipsHiddenFiles
                                                                                            error:NULL];
            NSArray<NSURL *> *ordenado = [conteudo sortedArrayUsingComparator:^NSComparisonResult(NSURL *a, NSURL *b) {
                return [a.lastPathComponent localizedStandardCompare:b.lastPathComponent];
            }];
            for (NSURL *ficheiro in ordenado) {
                NSString *ext = ficheiro.pathExtension.lowercaseString;
                if ([ext isEqualToString:@"jpg"] || [ext isEqualToString:@"jpeg"] || [ext isEqualToString:@"png"]) {
                    coverArtData = [NSData dataWithContentsOfURL:ficheiro];
                    if (coverArtData) break;
                }
            }
        }
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        NSString *formattedTitle = [NSString stringWithFormat:@"%@. %@", trackNumber, title];
        [self.artistLabel setStringValue:artist];
        [self.albumLabel setStringValue:album];
        [self.titleLabel setStringValue:[self comMarcaDaEstacao:formattedTitle]];

        NSImage *capa = coverArtData ? [[NSImage alloc] initWithData:coverArtData] : nil;
        [self mostrarCapa:capa doAlbum:album];

        [self triggerNowPlayingNotificationWithTitle:formattedTitle artist:artist album:album];
    });
}


// Callback to handle audio buffer playback
void MyAudioQueueOutputCallback(void *inUserData, AudioQueueRef inAQ, AudioQueueBufferRef inBuffer) {
    CoreAudioPlaybackState *playbackState = (CoreAudioPlaybackState *)inUserData;

    // Handling WAVPack decoding
    if (playbackState->wpc) {
        // Salto de um silêncio longo pedido pelo temporizador de progresso: é
        // aplicado aqui porque libwavpack só pode ser usada nesta thread.
        int64_t seekFrame = playbackState->pendingSeekFrame;
        if (seekFrame > 0) {
            int64_t currentFrame = WavpackGetSampleIndex64(playbackState->wpc);
            if (seekFrame > currentFrame && WavpackSeekSample64(playbackState->wpc, seekFrame)) {
                playbackState->skippedFrames += (double)(seekFrame - currentFrame);
                playbackState->didApplyFadeIn = NO;  // fade-in curto ao retomar a música
            }
            playbackState->pendingSeekFrame = 0;
        }

        int numChannels = playbackState->numChannels;

        // AudioQueue output: 16-bit
        const int outBytesPerSample = 2;

        // Determine the maximum number of samples that can be decoded into the buffer
        uint32_t maxSamplesToDecode = (uint32_t)(inBuffer->mAudioDataBytesCapacity / (outBytesPerSample * numChannels));
        maxSamplesToDecode = MIN(maxSamplesToDecode, 10000);

        // Decode WAVPack samples into the sample buffer (int32_t samples)
        int32_t samplesDecoded = WavpackUnpackSamples(playbackState->wpc, playbackState->sampleBuffer, maxSamplesToDecode);

        if (samplesDecoded > 0) {
            // Converter int32 -> int16 no buffer da AudioQueue
            int16_t *out = (int16_t *)inBuffer->mAudioData;

            int bitsPerSample = WavpackGetBitsPerSample(playbackState->wpc);
            int shift = 0;
            if (bitsPerSample > 16) shift = bitsPerSample - 16;

            for (uint32_t i = 0; i < (uint32_t)samplesDecoded; i++) {
                for (int ch = 0; ch < numChannels; ch++) {
                    int32_t s = ((int32_t *)playbackState->sampleBuffer)[i * numChannels + ch];

                    if (shift > 0) s >>= shift;

                    if (s > 32767) s = 32767;
                    else if (s < -32768) s = -32768;

                    out[i * numChannels + ch] = (int16_t)s;
                }
            }

            /* ───── fade-in só no 1.º buffer ───── */
            ZPPrincipal *vc = (ZPPrincipal *)playbackState->client_data;
            if (!playbackState->didApplyFadeIn &&
                [vc respondsToSelector:@selector(applyFadeInToAudioBuffer:totalSamples:numChannels:sampleRate:)])
            {
                [vc applyFadeInToAudioBuffer:(int16_t *)inBuffer->mAudioData
                                totalSamples:(uint32_t)samplesDecoded
                                 numChannels:numChannels
                                  sampleRate:WavpackGetSampleRate(playbackState->wpc)];

                playbackState->didApplyFadeIn = YES;
            }
            /* ───────────────────────────────────── */

            size_t dataSize = (size_t)samplesDecoded * (size_t)outBytesPerSample * (size_t)numChannels;

            if (dataSize > inBuffer->mAudioDataBytesCapacity) {
                #ifdef DEBUG
                NSLog(@"Warning: Data size exceeds buffer capacity. Truncating data.");
                #endif
                dataSize = inBuffer->mAudioDataBytesCapacity;
            }

            inBuffer->mAudioDataByteSize = (UInt32)dataSize;

            OSStatus status = AudioQueueEnqueueBuffer(inAQ, inBuffer, 0, NULL);
            if (status != noErr) {
                #ifdef DEBUG
                NSLog(@"Error enqueuing buffer: %d", (int)status);
                #endif
            }
        } else {
            // No more samples to decode, stop playback
            AudioQueueStop(inAQ, true);
            playbackState->isPlaying = NO;
            #ifdef DEBUG
            NSLog(@"WAVPack playback finished.");
            #endif

            // Close the WavPack file when playback finishes
            if (playbackState->wpc) {
                WavpackCloseFile(playbackState->wpc);
                playbackState->wpc = NULL;
            }

            // Libertar sampleBuffer (int32)
            if (playbackState->sampleBuffer) {
                free(playbackState->sampleBuffer);
                playbackState->sampleBuffer = NULL;
            }

            // Libertar estado de memória do prefetch
            if (gWvMemBuffer) { free(gWvMemBuffer); gWvMemBuffer = NULL; }
            gWvKeptData = nil;

            // Handle repeat or transition to next song
            ZPPrincipal *viewController = playbackState->client_data;
            if (viewController.isRepeatModeActive) {
                #ifdef DEBUG
                NSLog(@"Repeat mode is active. Restarting the current WAVPack track.");
                #endif
                [viewController cleanupCoreAudioPlayback];
                [viewController playWavPack:viewController.audioFiles[viewController.currentTrackIndex]];
            } else {
                [viewController handlePlaybackCompletion];
            }
        }
    } else if (playbackState->ape) {
        // Monkey's Audio: o mesmo esquema do WavPack. O salto de silêncio é
        // aplicado aqui porque é esta a thread que usa o descodificador.
        int64_t seekFrame = playbackState->pendingSeekFrame;
        if (seekFrame > 0) {
            int64_t currentFrame = c_APEDecompress_GetInfo(playbackState->ape, kZPApeBlocoActual, 0, 0);
            if (seekFrame > currentFrame && c_APEDecompress_Seek(playbackState->ape, seekFrame) == 0) {
                playbackState->skippedFrames += (double)(seekFrame - currentFrame);
                playbackState->didApplyFadeIn = NO;  // fade-in curto ao retomar a música
            }
            playbackState->pendingSeekFrame = 0;
        }

        int numChannels = playbackState->numChannels;
        int bits = playbackState->apeBits;
        int bytesPorAmostra = bits / 8;
        int alinhamento = playbackState->apeAlinhamento;

        // A AudioQueue recebe 16 bits; o sampleBuffer recebe os blocos tal como
        // a libMAC os entrega, com o tamanho de bloco do ficheiro.
        int64_t maxBlocos = (int64_t)(inBuffer->mAudioDataBytesCapacity / (2 * (UInt32)numChannels));
        maxBlocos = MIN(maxBlocos, 10000);

        unsigned char *origem = (unsigned char *)playbackState->sampleBuffer;
        int64_t obtidos = 0;
        int estado = c_APEDecompress_GetData(playbackState->ape, origem, maxBlocos, &obtidos);

        if (estado == 0 && obtidos > 0) {
            int16_t *out = (int16_t *)inBuffer->mAudioData;
            for (int64_t i = 0; i < obtidos; i++) {
                const unsigned char *bloco = origem + i * alinhamento;
                for (int ch = 0; ch < numChannels; ch++) {
                    out[i * numChannels + ch] = ZPAmostraApeEm16(bloco + ch * bytesPorAmostra, bits);
                }
            }

            ZPPrincipal *vc = (ZPPrincipal *)playbackState->client_data;
            if (!playbackState->didApplyFadeIn &&
                [vc respondsToSelector:@selector(applyFadeInToAudioBuffer:totalSamples:numChannels:sampleRate:)])
            {
                [vc applyFadeInToAudioBuffer:out
                                totalSamples:(uint32_t)obtidos
                                 numChannels:numChannels
                                  sampleRate:(int)playbackState->sampleRate];
                playbackState->didApplyFadeIn = YES;
            }

            size_t dataSize = (size_t)obtidos * 2 * (size_t)numChannels;
            if (dataSize > inBuffer->mAudioDataBytesCapacity) {
                dataSize = inBuffer->mAudioDataBytesCapacity;
            }
            inBuffer->mAudioDataByteSize = (UInt32)dataSize;

            OSStatus status = AudioQueueEnqueueBuffer(inAQ, inBuffer, 0, NULL);
            if (status != noErr) {
                #ifdef DEBUG
                NSLog(@"[APE] Erro a pôr o buffer na fila: %d", (int)status);
                #endif
            }
        } else {
            // Fim da faixa (ou erro do descodificador, que vale o mesmo).
            AudioQueueStop(inAQ, true);
            playbackState->isPlaying = NO;
            #ifdef DEBUG
            NSLog(@"[APE] Fim da reprodução (estado %d).", estado);
            #endif

            c_APEDecompress_Destroy(playbackState->ape);
            playbackState->ape = NULL;

            if (playbackState->sampleBuffer) {
                free(playbackState->sampleBuffer);
                playbackState->sampleBuffer = NULL;
            }

            ZPPrincipal *viewController = playbackState->client_data;
            if (viewController.isRepeatModeActive) {
                [viewController cleanupCoreAudioPlayback];
                [viewController playApe:viewController.audioFiles[viewController.currentTrackIndex]];
            } else {
                [viewController handlePlaybackCompletion];
            }
        }
    } else if (playbackState->opusFile) {
        // Salto de um silêncio longo pedido pelo temporizador de progresso: é
        // aplicado aqui porque libopusfile só pode ser usada nesta thread.
        int64_t seekFrame = playbackState->pendingSeekFrame;
        if (seekFrame > 0) {
            int64_t currentFrame = op_pcm_tell(playbackState->opusFile);
            if (seekFrame > currentFrame && op_pcm_seek(playbackState->opusFile, seekFrame) == 0) {
                playbackState->skippedFrames += (double)(seekFrame - currentFrame);
            }
            playbackState->pendingSeekFrame = 0;
        }

        // Opus decoding logic (inalterado)
        int16_t pcmBuffer[4096 * 2];
        int samplesDecoded = op_read_stereo(playbackState->opusFile, pcmBuffer, sizeof(pcmBuffer) / sizeof(pcmBuffer[0]));

        if (samplesDecoded > 0) {
            size_t dataSize = (size_t)samplesDecoded * sizeof(int16_t) * 2;

            if (dataSize > inBuffer->mAudioDataBytesCapacity) {
                #ifdef DEBUG
                NSLog(@"Warning: Data size exceeds buffer capacity. Truncating data.");
                #endif
                dataSize = inBuffer->mAudioDataBytesCapacity;
            }

            memcpy(inBuffer->mAudioData, pcmBuffer, dataSize);
            inBuffer->mAudioDataByteSize = (UInt32)dataSize;

            OSStatus status = AudioQueueEnqueueBuffer(inAQ, inBuffer, 0, NULL);
            if (status != noErr) {
                #ifdef DEBUG
                NSLog(@"Error enqueuing buffer: %d", (int)status);
                #endif
            }
        } else {
            AudioQueueStop(inAQ, false);
            playbackState->isPlaying = NO;
            #ifdef DEBUG
            NSLog(@"Opus playback finished.");
            #endif

            if (playbackState->opusFile) {
                op_free(playbackState->opusFile);
                playbackState->opusFile = NULL;
            }

            ZPPrincipal *viewController = playbackState->client_data;
            if (viewController.isRepeatModeActive) {
                #ifdef DEBUG
                NSLog(@"Repeat mode is active. Restarting the current Opus track.");
                #endif
                [viewController cleanupCoreAudioPlayback];
                [viewController handleOpusPlayback:viewController.audioFiles[viewController.currentTrackIndex]];
            } else {
                [viewController handlePlaybackCompletion];
            }
        }
    } else {
        #ifdef DEBUG
        NSLog(@"Error: Unknown audio format in playback state.");
        #endif
    }
}
- (void)handlePlaybackCompletion {
    //self.replayGainValue = 0.0f;
    if (self.isShuffleModeActive) {
        #ifdef DEBUG
        NSLog(NSLocalizedString(@"shuffle_mode_activated", @"Shuffle mode activated."));
        #endif
        [self playNextTrack];  // Play next shuffled track
    } else {
        // Check if we're at the end of the track list
        if (self.currentTrackIndex + 1 < (NSInteger)self.audioFiles.count) {
            // Move to the next track in the list
            self.currentTrackIndex++;
            #ifdef DEBUG
            NSLog(NSLocalizedString(@"playing_next_track", @"Playing next track."));
            #endif
            [self playAudio];  // Play next track in order
        } else {
            #ifdef DEBUG
            NSLog(NSLocalizedString(@"reached_end_of_playlist", @"Reached the end of the playlist."));
            #endif
            // If repeat mode is active, loop back to the first track and play again
            if (self.isRepeatModeActive) {
                self.currentTrackIndex = 0;
                [self playAudio];
            } else {
                #ifdef DEBUG
                NSLog(NSLocalizedString(@"playback_completed_no_repeat", @"Playback completed with no repeat."));
                #endif
                // Optionally, you can stop playback here if you don't want to repeat the playlist automatically.
                //[self stopAudio];  // Stop the audio if playlist is completed

                // Acabou a lista: a janela fica livre para o Música, se ele
                // tocar. Sem isto só passava para ele na faixa seguinte do
                // Música. O -stopAudio de cima fica comentado: chega-se aqui
                // quando o descodificador acaba, com os últimos buffers ainda
                // na fila, e ele cortava o fim do álbum. Vem do thread da
                // AudioQueue.
                dispatch_async(dispatch_get_main_queue(), ^{
                    [self actualizarOMusicaNaJanela];
                });
            }
        }
    }
}

- (void)playNextTrack {
    //self.replayGainValue = 0.0f;
    self.isCalledFromPlayNextTrack = YES;
    [self largarOMusicaDaLista];
    // Dispose of any existing audio queue before starting a new track
    if (playbackState.audioQueue) {
        AudioQueueDispose(playbackState.audioQueue, true);  // Dispose the previous queue
        playbackState.audioQueue = NULL;
    }

    // Clear any existing progress update timer
    if (self.progressUpdateTimer) {
        [self.progressUpdateTimer invalidate];
        self.progressUpdateTimer = nil;
    }

    if (self.isShuffleModeActive) {
        #ifdef DEBUG
        NSLog(@"Shuffle mode is active. Playing next shuffled track.");
        #endif
        if (self.shuffledTracks.count > 0) {
            // No fim de um ciclo de uma lista, a seguinte é a primeira de um baralho novo.
            if ([self haListaCorrente] && self.currentTrackIndex + 1 >= (NSInteger)self.shuffledTracks.count) {
                [self comecarNovoCicloDaLista];
                self.currentTrackIndex = -1;
            }
            // Move to the next track in shuffledTracks
            self.currentTrackIndex = (self.currentTrackIndex + 1) % self.shuffledTracks.count;
            NSURL *nextTrackURL = self.shuffledTracks[self.currentTrackIndex];

            // Update the current track URL
            self.currentTrackURL = nextTrackURL;

            // Stop any current playback
            dispatch_block_t stopAudioBlock = ^{
                [self stopAudio];
            };
            dispatch_async(dispatch_get_main_queue(), stopAudioBlock);

            // Reset the progress bar
            dispatch_block_t resetProgressBarBlock = ^{
                [self.progressBar setDoubleValue:0];
            };
            dispatch_async(dispatch_get_main_queue(), resetProgressBarBlock);

            // Get the extension of the next track
            NSString *extension = nextTrackURL.pathExtension.lowercaseString;

            if ([extension isEqualToString:@"wv"]) {
                // WAVPack playback
                dispatch_block_t playWavPackBlock = ^{
                    [self handleWavPackPlayback:nextTrackURL];
                };
                dispatch_async(dispatch_get_main_queue(), playWavPackBlock);

                // Restart progress updates for WAVPack
                self.progressUpdateTimer = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                                            target:self
                                                                          selector:@selector(updateWavPackProgress)
                                                                          userInfo:nil
                                                                           repeats:YES];
            } else if ([extension isEqualToString:@"flac"]) {
                // FLAC playback
                dispatch_block_t playFlacBlock = ^{
                    [self handleFlacPlayback:nextTrackURL];
                };
                dispatch_async(dispatch_get_main_queue(), playFlacBlock);
            } else if ([extension isEqualToString:@"ape"]) {
                // Monkey's Audio; o -playApe: arma o seu próprio temporizador
                dispatch_block_t playApeBlock = ^{
                    [self handleApePlayback:nextTrackURL];
                };
                dispatch_async(dispatch_get_main_queue(), playApeBlock);
            } else if ([extension isEqualToString:@"opus"]) {
                // Opus playback
                dispatch_block_t playOpusBlock = ^{
                    [self handleOpusPlayback:nextTrackURL];
                };
                dispatch_async(dispatch_get_main_queue(), playOpusBlock);

                // Restart progress updates for Opus
                self.progressUpdateTimer = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                                            target:self
                                                                          selector:@selector(updateOpusProgress)
                                                                          userInfo:nil
                                                                           repeats:YES];
            } else {
                // Standard audio playback
                dispatch_block_t playStandardAudioBlock = ^{
                    [self handleStandardAudioPlayback:nextTrackURL];
                };
                dispatch_async(dispatch_get_main_queue(), playStandardAudioBlock);

                // Restart progress updates for standard audio formats
                self.progressUpdateTimer = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                                            target:self
                                                                          selector:@selector(updateProgressBar)
                                                                          userInfo:nil
                                                                           repeats:YES];
            }

            // Schedule play count increment.
            // Isto tem de ser feito já, e não dentro de um dispatch_after: um atraso
            // aqui deixava a faixa anterior a ser armada depois de já se ter mudado
            // de música, contando-a mesmo tendo-se avançado, e roubando o
            // temporizador à faixa nova.
            dispatch_block_t updatePlayCountBlock = ^{
                [self schedulePlayCountIncrementForTrack:nextTrackURL];
                [self refreshPlayCountLabel];
            };
            dispatch_async(dispatch_get_main_queue(), updatePlayCountBlock);

            // Force UI updates
            dispatch_block_t forceUIUpdateBlock = ^{
                [self.view setNeedsDisplay:YES];
            };
            dispatch_async(dispatch_get_main_queue(), forceUIUpdateBlock);

            // Update the combo box to reflect the current track being played
            dispatch_block_t updateComboBox = ^{
                [self.songComboBox selectItemAtIndex:[self comboBoxIndexForCurrentTrack]];
            };
            dispatch_async(dispatch_get_main_queue(), updateComboBox);

            // Adiantar a faixa a seguir a esta — mas só depois de esta ter ido
            // buscar a sua à ranhura. A reprodução, acima, foi despachada para a
            // fila principal; pedir o adiantamento já fazia a ranhura passar a
            // apontar para a faixa seguinte antes de esta a consumir, e a
            // transição no fim da música — que é o caso para que o adiantamento
            // foi feito — acabava sempre a ler do disco.
            dispatch_block_t prefetchBlock = ^{
                [self prefetchNextTrack];
            };
            dispatch_async(dispatch_get_main_queue(), prefetchBlock);

        } else {
            #ifdef DEBUG
            NSLog(@"No shuffled tracks available.");
            #endif
        }
    } else {
        if (self.currentTrackIndex + 1 < (NSInteger)self.audioFiles.count) {
            self.currentTrackIndex++;
            NSURL *nextTrackURL = self.audioFiles[self.currentTrackIndex];

            // Update the current track URL
            self.currentTrackURL = nextTrackURL;

            // Stop current playback and reset progress bar
            dispatch_block_t stopAudioBlock = ^{
                [self stopAudio];
                [self.progressBar setDoubleValue:0.0];
            };
            dispatch_async(dispatch_get_main_queue(), stopAudioBlock);

            // Get the file extension of the next track
            NSString *extension = nextTrackURL.pathExtension.lowercaseString;

            if ([extension isEqualToString:@"wv"]) {
                dispatch_block_t playWavPackBlock = ^{
                    [self handleWavPackPlayback:nextTrackURL];
                };
                dispatch_async(dispatch_get_main_queue(), playWavPackBlock);

                self.progressUpdateTimer = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                                            target:self
                                                                          selector:@selector(updateWavPackProgress)
                                                                          userInfo:nil
                                                                           repeats:YES];
            } else if ([extension isEqualToString:@"flac"]) {
                dispatch_block_t playFlacBlock = ^{
                    [self handleFlacPlayback:nextTrackURL];
                };
                dispatch_async(dispatch_get_main_queue(), playFlacBlock);
            } else if ([extension isEqualToString:@"ape"]) {
                dispatch_block_t playApeBlock = ^{
                    [self handleApePlayback:nextTrackURL];
                };
                dispatch_async(dispatch_get_main_queue(), playApeBlock);
            } else if ([extension isEqualToString:@"opus"]) {
                dispatch_block_t playOpusBlock = ^{
                    [self handleOpusPlayback:nextTrackURL];
                };
                dispatch_async(dispatch_get_main_queue(), playOpusBlock);

                self.progressUpdateTimer = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                                            target:self
                                                                          selector:@selector(updateOpusProgress)
                                                                          userInfo:nil
                                                                           repeats:YES];
            } else {
                dispatch_block_t playStandardAudioBlock = ^{
                    [self handleStandardAudioPlayback:nextTrackURL];
                };
                dispatch_async(dispatch_get_main_queue(), playStandardAudioBlock);

                self.progressUpdateTimer = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                                            target:self
                                                                          selector:@selector(updateProgressBar)
                                                                          userInfo:nil
                                                                           repeats:YES];
            }

            // Schedule play count increment
            dispatch_block_t updatePlayCountBlock = ^{
                [self schedulePlayCountIncrementForTrack:nextTrackURL];
            };
            dispatch_async(dispatch_get_main_queue(), updatePlayCountBlock);

            // Force UI updates
            dispatch_block_t forceUIUpdateBlock = ^{
                [self.view setNeedsDisplay:YES];
            };
            dispatch_async(dispatch_get_main_queue(), forceUIUpdateBlock);

            // Update the combo box to reflect the current track being played
            dispatch_block_t updateComboBox = ^{
                [self.songComboBox selectItemAtIndex:[self comboBoxIndexForCurrentTrack]];
            };
            dispatch_async(dispatch_get_main_queue(), updateComboBox);

            // Adiantar a faixa a seguir a esta — mas só depois de esta ter ido
            // buscar a sua à ranhura. A reprodução, acima, foi despachada para a
            // fila principal; pedir o adiantamento já fazia a ranhura passar a
            // apontar para a faixa seguinte antes de esta a consumir, e a
            // transição no fim da música — que é o caso para que o adiantamento
            // foi feito — acabava sempre a ler do disco.
            dispatch_block_t prefetchBlock = ^{
                [self prefetchNextTrack];
            };
            dispatch_async(dispatch_get_main_queue(), prefetchBlock);

        } else {
            #ifdef DEBUG
            NSLog(@"End of playlist reached.");
            #endif
            // Uma lista recomeça pela ordem dela, sem os ajustes do ciclo que acabou.
            if ([self haListaCorrente]) [self comecarNovoCicloDaLista];
            self.currentTrackIndex = 0;
            dispatch_block_t playAudioBlock = ^{
                [self playAudio];
            };
            dispatch_async(dispatch_get_main_queue(), playAudioBlock);
        }
    }
    self.isCalledFromPlayNextTrack = NO;
}

- (void)playAudio {
    // Arrancar uma faixa nunca deixa o tocador em pausa: a selecção verde sai,
    // venha o pedido do botão ▶️, da lista de músicas ou do fim da faixa anterior.
    [self largarOMusicaDaLista];   // o Música estava a tocar uma linha da lista: cala-se
    dispatch_block_t clearPauseSelection = ^{
        self.isPlaybackPaused = NO;
        [self updatePauseButtonAppearance:NO];
    };
    if ([NSThread isMainThread]) {
        clearPauseSelection();
    } else {
        dispatch_async(dispatch_get_main_queue(), clearPauseSelection);
    }

    [self startBs2bIfNeeded];
    //self.replayGainValue = 0.0f;

    // Clear any previous Now Playing notifications
    [[UNUserNotificationCenter currentNotificationCenter] removePendingNotificationRequestsWithIdentifiers:@[@"NowPlaying"]];

    // Dispose of any existing audio queue before starting a new track
    if (playbackState.audioQueue) {
        AudioQueueDispose(playbackState.audioQueue, true);  // Dispose the previous queue
        playbackState.audioQueue = NULL;
    }

    if (self.audioFiles.count == 0) {
        #ifdef DEBUG
        NSLog(NSLocalizedString(@"no_audio_files_to_play", @"No audio files to play."));
        #endif
        return;
    }
    
    #ifdef DEBUG
    NSLog(NSLocalizedString(@"starting_playback_for_track", @"Starting playback for track index: %ld"), (long)self.currentTrackIndex);
    #endif
    
    // Stop any current playback to avoid overlapping
    [self stopAudio];

    // Invalidate the previous progress update timer
    if (self.progressUpdateTimer) {
        [self.progressUpdateTimer invalidate];
        self.progressUpdateTimer = nil;
    }

    // Determine the track to play based on the current mode (shuffle or not)
    NSArray<NSURL *> *playbackList = self.isShuffleModeActive ? self.shuffledTracks : self.audioFiles;
    if (playbackList.count == 0) {
        #ifdef DEBUG
        NSLog(NSLocalizedString(@"no_audio_files_to_play", @"No audio files to play."));
        #endif
        return;
    }
    // Índice fora da lista (biblioteca recarregada, ficheiros removidos): em modo
    // aleatório sorteia-se uma faixa, em modo sequencial recomeça-se do princípio.
    if (self.currentTrackIndex < 0 || self.currentTrackIndex >= (NSInteger)playbackList.count) {
        self.currentTrackIndex = self.isShuffleModeActive ? [self randomShuffledStartIndex] : 0;
    }
    NSURL *trackURL = playbackList[self.currentTrackIndex];
    NSURL *originalTrackURL = self.shuffledToOriginalMap[trackURL] ?: trackURL;  // Use original if available

    NSString *extension = trackURL.pathExtension.lowercaseString;
    #ifdef DEBUG
    NSLog(@"Playing track URL: %@", trackURL.absoluteString);
    #endif

    // Suspender o temporizador anterior sem perder o tempo já decorrido. Invalidá-lo
    // à mão aqui deitava fora essa contabilidade, e -schedulePlayCountIncrementForTrack:
    // logo a seguir decide se isto é faixa nova ou retoma.
    [self suspendPlayCountTracking];

    // Update the current track URL
    self.currentTrackURL = trackURL;

    // Schedule the play count increment for the original track URL
    [self schedulePlayCountIncrementForTrack:originalTrackURL];

    // Só depois de o acompanhamento estar armado é que o rótulo é reposto: numa
    // faixa nova fica vazio, numa retoma da mesma faixa mantém a contagem.
    [self refreshPlayCountLabel];

    // Update the combo box to reflect the current track being played
    dispatch_block_t updateComboBox = ^{
        [self.songComboBox selectItemAtIndex:[self comboBoxIndexForCurrentTrack]];
    };
    dispatch_async(dispatch_get_main_queue(), updateComboBox);

    // Proceed with playback depending on the file format
    if ([extension isEqualToString:@"wv"]) {
        [self handleWavPackPlayback:trackURL];
    } else if ([extension isEqualToString:@"flac"]) {
        [self handleFlacPlayback:trackURL];
    } else if ([extension isEqualToString:@"ape"]) {
        [self handleApePlayback:trackURL];
    } else if ([extension isEqualToString:@"opus"]) {
        [self handleOpusPlayback:trackURL];  // Add Opus playback support here
    } else {
        [self handleStandardAudioPlayback:trackURL];
    }

    // Prefetch the next track after current playback starts
    [self prefetchNextTrack];

}

- (void)extractAndDisplayMetadataForWavPack:(NSURL *)trackURL {
    // 1. Parse the WavPack metadata.
    const char *filePath = [trackURL.path UTF8String];

    // Open the WAVPack file to extract metadata. Espreita-se a ranhura sem a
    // esvaziar: quem a consome é o -playWavPack: que vem logo a seguir.
    NSData *dataToUse = [self prefetchedDataForTrack:trackURL];
    char error[80];
    WavpackContext *wpc = NULL;
    if (dataToUse) {
        MemoryBuffer buffer = { .data = dataToUse.bytes, .size = dataToUse.length, .pos = 0 };
        wpc = WavpackOpenFileInputEx(&memoryReader, &buffer, NULL, error, OPEN_TAGS, 0);
    } else {
        wpc = WavpackOpenFileInput(filePath, error, OPEN_TAGS, 0);
    }
    if (!wpc) {
        #ifdef DEBUG
        NSLog(@"Error opening WAVPack file: %s", error);
        #endif
        return; // or handle differently if you must keep streaming anyway
    }

    // Variables to hold metadata values
    NSString *artist       = @"Unknown Artist";
    NSString *album        = @"Unknown Album";
    NSString *title        = @"Unknown Title";
    NSString *trackNumber  = @"0";  // default
    float gainDbValue      = 0.0f;  // We'll store raw dB here

    // Helper pointer(s)
    char *tagValue;
    int tagSize;

    // ─────────────────────────────────────────────────────────────────────────────
    // Extract "Artist"
    // ─────────────────────────────────────────────────────────────────────────────
    tagSize = WavpackGetTagItem(wpc, "Artist", NULL, 0);
    if (tagSize > 0) {
        tagValue = (char *)malloc(tagSize + 1);
        WavpackGetTagItem(wpc, "Artist", tagValue, tagSize + 1);
        artist = [self replaceSingleQuoteAndSmartQuotes:[NSString stringWithUTF8String:tagValue]];
        free(tagValue);
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // Extract "Album"
    // ─────────────────────────────────────────────────────────────────────────────
    tagSize = WavpackGetTagItem(wpc, "Album", NULL, 0);
    if (tagSize > 0) {
        tagValue = (char *)malloc(tagSize + 1);
        WavpackGetTagItem(wpc, "Album", tagValue, tagSize + 1);
        album = [self replaceSingleQuoteAndSmartQuotes:[NSString stringWithUTF8String:tagValue]];
        free(tagValue);
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // Extract "Title"
    // ─────────────────────────────────────────────────────────────────────────────
    tagSize = WavpackGetTagItem(wpc, "Title", NULL, 0);
    if (tagSize > 0) {
        tagValue = (char *)malloc(tagSize + 1);
        WavpackGetTagItem(wpc, "Title", tagValue, tagSize + 1);
        title = [self replaceSingleQuoteAndSmartQuotes:[NSString stringWithUTF8String:tagValue]];
        free(tagValue);
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // Extract "Track"
    // ─────────────────────────────────────────────────────────────────────────────
    tagSize = WavpackGetTagItem(wpc, "Track", NULL, 0);
    if (tagSize > 0) {
        tagValue = (char *)malloc(tagSize + 1);
        WavpackGetTagItem(wpc, "Track", tagValue, tagSize + 1);
        
        trackNumber = [NSString stringWithUTF8String:tagValue];
        // Remove leading zeros, but leave a single zero if the track number is actually 0
        NSRegularExpression *leadingZerosRegex = [NSRegularExpression regularExpressionWithPattern:@"^0+(?!$)"
                                                    options:0
                                                    error:nil];
        trackNumber = [leadingZerosRegex stringByReplacingMatchesInString:trackNumber
                                                    options:0
                                                    range:NSMakeRange(0, trackNumber.length)
                                                    withTemplate:@""];
        free(tagValue);
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // Extract replaygain_track_gain (dB)
    // ─────────────────────────────────────────────────────────────────────────────
    tagSize = WavpackGetTagItem(wpc, "replaygain_track_gain", NULL, 0);
    if (tagSize > 0) {
        tagValue = (char *)malloc(tagSize + 1);
        WavpackGetTagItem(wpc, "replaygain_track_gain", tagValue, tagSize + 1);

        NSString *gainString = [NSString stringWithUTF8String:tagValue];
        free(tagValue);

        // Remove trailing " dB" if present
        gainString = [gainString stringByReplacingOccurrencesOfString:@" dB" withString:@""];

        // Convert to float
        if (gainString && [gainString length] > 0) {
            gainDbValue = [gainString floatValue];
        } else {
            #ifdef DEBUG
            NSLog(@"[ReplayGain] WavPack invalid gainString extracted: %@", gainString);
            #endif
            gainDbValue = 0.0; // Default fallback value
        }

        // Store it in the property on the main thread (if UI code might be triggered)
        dispatch_async(dispatch_get_main_queue(), ^{
            self.replayGainValue = gainDbValue;

            #ifdef DEBUG
            NSLog(@"[ReplayGain] WavPack track gain: %.2f dB", self.replayGainValue);
            #endif

            [self pushReplayGainToStreamer];
        });
}

    // ─────────────────────────────────────────────────────────────────────────────
    // Extract replaygain_album_gain / _peak
    // ─────────────────────────────────────────────────────────────────────────────
    for (int alvo = 0; alvo < 2; ++alvo) {
        const char *chave = alvo == 0 ? "replaygain_album_gain" : "replaygain_album_peak";
        tagSize = WavpackGetTagItem(wpc, chave, NULL, 0);
        if (tagSize <= 0) {
            continue;
        }
        tagValue = (char *)malloc(tagSize + 1);
        WavpackGetTagItem(wpc, chave, tagValue, tagSize + 1);
        NSString *texto = [NSString stringWithUTF8String:tagValue];
        free(tagValue);

        float valor = [[texto stringByReplacingOccurrencesOfString:@" dB" withString:@""] floatValue];
        BOOL ehGanho = (alvo == 0);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (ehGanho) {
                self.replayGainAlbumValue = valor;
            } else {
                self.replayGainAlbumPeak = valor;
            }
            #ifdef DEBUG
            NSLog(@"[ReplayGain] WavPack album %@: %.4f", ehGanho ? @"gain" : @"peak", valor);
            #endif
            [self pushReplayGainToStreamer];
        });
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // Extract replaygain_track_peak (0…1)
    // ─────────────────────────────────────────────────────────────────────────────
    tagSize = WavpackGetTagItem(wpc, "replaygain_track_peak", NULL, 0);
    if (tagSize > 0) {
        tagValue = (char *)malloc(tagSize + 1);
        WavpackGetTagItem(wpc, "replaygain_track_peak", tagValue, tagSize + 1);

        NSString *peakString = [NSString stringWithUTF8String:tagValue];
        free(tagValue);

        float peakValue = [peakString floatValue];
        dispatch_async(dispatch_get_main_queue(), ^{
            self.replayGainPeak = peakValue;

            #ifdef DEBUG
            NSLog(@"[ReplayGain] WavPack track peak: %.4f", self.replayGainPeak);
            #endif

            [self pushReplayGainToStreamer];
        });
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // Extract Cover Art (if any)
    // ─────────────────────────────────────────────────────────────────────────────
    NSData *coverArtData = nil;
    tagSize = WavpackGetBinaryTagItem(wpc, "Cover Art (Front)", NULL, 0);
    if (tagSize > 0) {
        void *binaryData = malloc(tagSize);
        WavpackGetBinaryTagItem(wpc, "Cover Art (Front)", binaryData, tagSize);

        // Skip the filename portion
        unsigned char *imageData = (unsigned char *)binaryData;
        while (*imageData != '\0') { imageData++; }
        imageData++;

        NSUInteger imageDataLength = tagSize - (imageData - (unsigned char *)binaryData);
        coverArtData = [NSData dataWithBytes:imageData length:imageDataLength];
        
        free(binaryData);
    }

    // Close WavPack
    WavpackCloseFile(wpc);

    // 2. Update the UI & apply the new ReplayGain after we've parsed
    dispatch_block_t updateUIBlock = ^{
        // Update labels
        NSString *formattedTitle = [NSString stringWithFormat:@"%@. %@", trackNumber, title];
        [self.artistLabel setStringValue:artist];
        [self.albumLabel setStringValue:album];
        [self.titleLabel setStringValue:[self comMarcaDaEstacao:formattedTitle]];

        // Display cover art, if any
        if (coverArtData) {
            NSImage *coverImage = [[NSImage alloc] initWithData:coverArtData];
            if (coverImage && coverImage.size.width > 0) {
                [self mostrarCapa:coverImage doAlbum:album];
            } else {
                #ifdef DEBUG
                NSLog(@"Failed to create image from cover art data.");
                #endif
                [self mostrarCapa:nil doAlbum:album];
            }
        } else {
            [self mostrarCapa:nil doAlbum:album]; // no cover art
        }

        // Trigger notification
        [self triggerNowPlayingNotificationWithTitle:formattedTitle
                                              artist:artist
                                               album:album];
    };

    // 3. Dispatch the UI updates (and ReplayGain update) to the main queue
    dispatch_async(dispatch_get_main_queue(), updateUIBlock);
}

- (void)cleanupCoreAudioPlayback {
    if (playbackState.isPlaying) {
        // Set playbackState.isPlaying to NO to prevent further callbacks
        playbackState.isPlaying = NO;
        
        // Stop the AudioQueue
        AudioQueueStop(playbackState.audioQueue, true);
    }

    // Invalidate the progress update timer
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.progressUpdateTimer) {
            [self.progressUpdateTimer invalidate];
            self.progressUpdateTimer = nil;
        }

        // Execute the block asynchronously on the main thread
        [self.progressBar setDoubleValue:0.0];
    });

    // Free audio buffers
    for (int i = 0; i < NUM_BUFFERS; i++) {
        if (playbackState.buffers[i]) {
            AudioQueueFreeBuffer(playbackState.audioQueue, playbackState.buffers[i]);
            playbackState.buffers[i] = NULL;
        }
    }

    // Dispose of the audio queue
    if (playbackState.audioQueue) {
        AudioQueueDispose(playbackState.audioQueue, true);
        playbackState.audioQueue = NULL;
    }

    // Free the sample buffer
    if (playbackState.sampleBuffer) {
        free(playbackState.sampleBuffer);
        playbackState.sampleBuffer = NULL;
    }

    // Note: DO NOT close playbackState.wpc or reset other fields here
    // This ensures that WavPack playback can initialize correctly
}

- (void)setupUI {
    // Static dimensions for the window: 750x250
    CGFloat windowWidth = 750;


    // CD cover art position
    self.coverArtView = [[NSImageView alloc] initWithFrame:NSMakeRect(20, 120, 120, 120)];
    self.coverArtView.imageScaling = NSImageScaleProportionallyUpOrDown;
    self.coverArtView.imageAlignment = NSImageAlignCenter;
    self.coverArtView.wantsLayer = YES; // ajuda com vibrancy e repaints
    self.coverArtView.layer.masksToBounds = YES;
    [self.view addSubview:self.coverArtView];

    // Histogram position (same height as CD art, twice as wide)
    CGFloat histogramWidth = 240;   // 2x CD art width (2 * 120)
    CGFloat histogramHeight = 120;  // Same as CD art height
    CGFloat histogramXPosition = 490;

    self.histogramView = [[HistogramView alloc] initWithFrame:NSMakeRect(histogramXPosition, 120, histogramWidth, histogramHeight)];
    [self.view addSubview:self.histogramView];

    // Labels for Artist, Album, and Title
    CGFloat labelXPosition = 160;   // 20 padding + 120 cover
    CGFloat labelMaxWidth  = 320;   // (440 - 160)

    // Artist label
    self.artistLabel = [[ZPEtiquetaDeslizante alloc] initWithFrame:NSMakeRect(labelXPosition, 205, labelMaxWidth, 30)];
    self.artistLabel.font = [NSFont systemFontOfSize:22];
    self.artistLabel.alignment = NSTextAlignmentLeft;
    self.artistLabel.bezeled = NO;
    self.artistLabel.drawsBackground = NO;
    self.artistLabel.editable = NO;
    self.artistLabel.selectable = NO;
    self.artistLabel.cell.lineBreakMode = NSLineBreakByTruncatingMiddle;
    [self.view addSubview:self.artistLabel];

    // Album label
    self.albumLabel = [[ZPEtiquetaDeslizante alloc] initWithFrame:NSMakeRect(labelXPosition, 165, labelMaxWidth, 30)];
    self.albumLabel.font = [NSFont systemFontOfSize:22];
    self.albumLabel.alignment = NSTextAlignmentLeft;
    self.albumLabel.bezeled = NO;
    self.albumLabel.drawsBackground = NO;
    self.albumLabel.editable = NO;
    self.albumLabel.selectable = NO;
    self.albumLabel.cell.lineBreakMode = NSLineBreakByTruncatingMiddle;
    [self.view addSubview:self.albumLabel];

    // Title label
    self.titleLabel = [[ZPEtiquetaDeslizante alloc] initWithFrame:NSMakeRect(labelXPosition, 125, labelMaxWidth, 30)];
    self.titleLabel.font = [NSFont systemFontOfSize:22];
    self.titleLabel.alignment = NSTextAlignmentLeft;
    self.titleLabel.bezeled = NO;
    self.titleLabel.drawsBackground = NO;
    self.titleLabel.editable = NO;
    self.titleLabel.selectable = NO;
    self.titleLabel.cell.lineBreakMode = NSLineBreakByTruncatingMiddle;
    [self.view addSubview:self.titleLabel];

    // As etiquetas só deslizam se a faixa durar o suficiente para uma passagem
    // inteira; o tempo restante vem do motor que estiver a tocar.
    __weak typeof(self) fracoEtiquetas = self;
    NSTimeInterval (^restante)(void) = ^NSTimeInterval {
        double agora = 0, duracao = 0;
        return [fracoEtiquetas currentPlaybackTime:&agora duration:&duracao] ? duracao - agora : -1;
    };
    NSArray<ZPEtiquetaDeslizante *> *etiquetas = (NSArray *)@[self.artistLabel, self.albumLabel, self.titleLabel];
    for (ZPEtiquetaDeslizante *etiqueta in etiquetas) {
        etiqueta.tempoRestante = restante;
    }
    // Só uma a deslizar de cada vez, de cima para baixo.
    [ZPEtiquetaDeslizante agruparDeCimaParaBaixo:etiquetas];

    // Buttons (centered horizontally at the bottom)
    CGFloat buttonWidth = 26;
    CGFloat buttonHeight = 26;
    NSInteger numberOfButtons = 9;
    CGFloat totalButtonWidth = buttonWidth * numberOfButtons;
    CGFloat startX = (windowWidth - totalButtonWidth) / 2.0;
    CGFloat buttonYPosition = 20;

    // ⏮️
    self.backwardButton = [[NSButton alloc] initWithFrame:NSMakeRect(startX, buttonYPosition, buttonWidth, buttonHeight)];
    ZPPreparaBotaoDeTransporte(self.backwardButton, @"⏮️");
    self.backwardButton.target = self;
    self.backwardButton.action = @selector(botaoDeTransporte:);
    [self.view addSubview:self.backwardButton];

    // ▶️
    startX += buttonWidth;
    self.playButton = [[NSButton alloc] initWithFrame:NSMakeRect(startX, buttonYPosition, buttonWidth, buttonHeight)];
    ZPPreparaBotaoDeTransporte(self.playButton, @"▶️");
    self.playButton.target = self;
    self.playButton.action = @selector(botaoDeTransporte:);
    [self.view addSubview:self.playButton];

    // ⏸️
    startX += buttonWidth;
    self.pauseButton = [[NSButton alloc] initWithFrame:NSMakeRect(startX, buttonYPosition, buttonWidth, buttonHeight)];
    ZPPreparaBotaoDeTransporte(self.pauseButton, @"⏸️");
    self.pauseButton.target = self;
    self.pauseButton.action = @selector(botaoDeTransporte:);
    [self.view addSubview:self.pauseButton];

    // ⏹️
    startX += buttonWidth;
    self.stopButton = [[NSButton alloc] initWithFrame:NSMakeRect(startX, buttonYPosition, buttonWidth, buttonHeight)];
    ZPPreparaBotaoDeTransporte(self.stopButton, @"⏹️");
    self.stopButton.target = self;
    self.stopButton.action = @selector(botaoDeTransporte:);
    [self.view addSubview:self.stopButton];

    // ⏭️
    startX += buttonWidth;
    self.forwardButton = [[NSButton alloc] initWithFrame:NSMakeRect(startX, buttonYPosition, buttonWidth, buttonHeight)];
    ZPPreparaBotaoDeTransporte(self.forwardButton, @"⏭️");
    self.forwardButton.target = self;
    self.forwardButton.action = @selector(botaoDeTransporte:);
    [self.view addSubview:self.forwardButton];

    // 🔁
    startX += buttonWidth;
    self.repeatButton = [[NSButton alloc] initWithFrame:NSMakeRect(startX, buttonYPosition, buttonWidth, buttonHeight)];
    ZPPreparaBotaoDeTransporte(self.repeatButton, @"🔁");
    self.repeatButton.target = self;
    self.repeatButton.action = @selector(repeatTracks);
    [self.view addSubview:self.repeatButton];

    // 🔀
    startX += buttonWidth;
    self.shuffleButton = [[NSButton alloc] initWithFrame:NSMakeRect(startX, buttonYPosition, buttonWidth, buttonHeight)];
    ZPPreparaBotaoDeTransporte(self.shuffleButton, @"🔀");
    self.shuffleButton.target = self;
    self.shuffleButton.action = @selector(shuffleTracks);
    [self.view addSubview:self.shuffleButton];

    // ⏺️
    startX += buttonWidth;
    self.recordButton = [[NSButton alloc] initWithFrame:NSMakeRect(startX, buttonYPosition, buttonWidth, buttonHeight)];
    ZPPreparaBotaoDeTransporte(self.recordButton, @"⏺️");
    self.recordButton.target = self;
    self.recordButton.action = @selector(recordAudio);
    [self.view addSubview:self.recordButton];

    // ⏏️ Fica sempre no lugar, para a fila não mudar de sítio quando entra ou
    // sai um disco; sem CD fica esbatido e não responde.
    startX += buttonWidth;
    self.ejectButton = [[NSButton alloc] initWithFrame:NSMakeRect(startX, buttonYPosition, buttonWidth, buttonHeight)];
    ZPPreparaBotaoDeTransporte(self.ejectButton, @"⏏️");
    self.ejectButton.target = self;
    self.ejectButton.action = @selector(ejectarCDAction:);
    [self.view addSubview:self.ejectButton];
    [self acertarControlosDoCD];

    // Progress bar. Não é um NSProgressIndicator: esse anima cada mudança de
    // valor, e actualizado de segundo a segundo punha o WindowServer a compor a
    // janela sem parar — ver ZPBarraDeProgresso.h.
    self.progressBar = [[ZPBarraDeProgresso alloc] initWithFrame:NSMakeRect(160, 80, windowWidth - 320, 20)];
    self.progressBar.minValue = 0.0;
    self.progressBar.maxValue = 100.0;
    self.progressBar.doubleValue = 0.0;
    [self.view addSubview:self.progressBar];

    // Play count label (lower-right)
    CGFloat labelWidth = 200, labelHeight = 30, padding = 10;
    self.playCountLabel = [[NSTextField alloc] initWithFrame:NSMakeRect(windowWidth - labelWidth - padding, -5, labelWidth, labelHeight)];
    self.playCountLabel.font = [NSFont systemFontOfSize:11];
    self.playCountLabel.alignment = NSTextAlignmentRight;
    self.playCountLabel.bezeled = NO;
    self.playCountLabel.drawsBackground = NO;
    self.playCountLabel.editable = NO;
    self.playCountLabel.selectable = NO;
    [self.view addSubview:self.playCountLabel];

    // Combo box
    [self createComboBox];

    // **Garante que a capa fica por cima de tudo o que foi adicionado depois**
    [self.view addSubview:self.coverArtView positioned:NSWindowAbove relativeTo:nil];

    // Botão do filtro: por baixo da capa, na faixa livre entre ela e os botões
    // de transporte. Centrado no meio da capa (x = 80) e à mesma altura que a
    // barra de progresso (centro em y = 90), tirando ambas as medidas das
    // vistas em vez de as fixar à mão.
    //
    // Entra em último lugar e explicitamente por cima de tudo, e isso não é
    // capricho: nesta janela a subvista que fica no fundo da pilha (índice 0)
    // não chega a ser desenhada. Verifiquei-o com o lldb na aplicação a correr —
    // o botão estava na hierarquia, com moldura certa, visível e opaco, e mesmo
    // assim invisível; pôr o botão do AirPlay no índice 0 fá-lo desaparecer
    // exactamente da mesma maneira. Como a capa é reposicionada por cima de
    // tudo mesmo aqui acima, quem for adicionado antes dela acaba no fundo.
    CGFloat ladoBotaoFiltro = 20;
    NSRect botaoFiltro = NSMakeRect(NSMidX(self.coverArtView.frame) - ladoBotaoFiltro / 2.0,
                                    NSMidY(self.progressBar.frame)  - ladoBotaoFiltro / 2.0,
                                    ladoBotaoFiltro,
                                    ladoBotaoFiltro);
    self.bs2bToggleButton = [[NSButton alloc] initWithFrame:botaoFiltro];
    self.bs2bToggleButton.bezelStyle = NSBezelStyleRegularSquare;
    self.bs2bToggleButton.bordered = NO;
    // Fica sempre activo por uma questão de visibilidade: desactivado, é
    // desenhado tão esbatido que não se vê. A regra dos auscultadores é imposta
    // na acção (recusa e apita), não no aspecto.
    self.bs2bToggleButton.enabled = YES;
    self.bs2bToggleButton.target = self;
    self.bs2bToggleButton.action = @selector(toggleBs2bFilter:);
    [self updateBs2bToggleButtonAppearance];
    [self.view addSubview:self.bs2bToggleButton positioned:NSWindowAbove relativeTo:nil];

    #ifdef DEBUG
    NSLog(@"[bs2b] Botão do filtro: moldura %@, imagem %@, índice %lu de %lu subvistas",
          NSStringFromRect(self.bs2bToggleButton.frame),
          self.bs2bToggleButton.image,
          (unsigned long)[self.view.subviews indexOfObject:self.bs2bToggleButton],
          (unsigned long)self.view.subviews.count);
    #endif
}

#pragma mark - HTML ”Now Playing“

// O ícone da página «now_playing» dentro do próprio HTML, como data: URI, para
// que não dependa de haver images/icone.png no servidor. É o icone.png do
// livro de ajuda, tal qual (o mesmo ficheiro que está em ~/Sites/images).
// Lido uma vez; nil se faltar.
static NSString *ZPIconeDaPaginaEmDataURI(void) {
    static NSString *uri;
    static dispatch_once_t umaVez;
    dispatch_once(&umaVez, ^{
        NSString *caminho = [[NSBundle mainBundle] pathForResource:@"icone" ofType:@"png"
                                                       inDirectory:@"tocaTintas.help/Contents/Resources/pt-PT.lproj/imagens"];
        NSData *png = caminho ? [NSData dataWithContentsOfFile:caminho] : nil;
        if (png.length) uri = [@"data:image/png;base64," stringByAppendingString:[png base64EncodedStringWithOptions:0]];
    });
    return uri;
}

// A capa da página «a tocar», em PNG, com o lado maior a kZPLadoDaCapa pt
// (ampliada ou reduzida) e as proporções da original: uma capa que não seja
// quadrada não se deforma. Desenha-se sempre num contexto sRGB de 8 bits com
// alfa pré-multiplicado, o único formato que o CGBitmapContextCreate aceita
// para tudo o que pode chegar: CMYK, cinzentos, paleta, 16 bits, vírgula
// flutuante, HDR, alfa não pré-multiplicado (as do Música, 2026-12-11).
// Reduz-se por metades até perto do tamanho final, que uma só redução grande
// com interpolação alta ainda serrilha. Escreve-se para um ficheiro ao lado e
// troca-se por rename(), para o servidor nunca servir meia imagem. NO se não
// houver imagem ou se alguma coisa falhar; o ficheiro antigo fica intacto.
static const size_t kZPLadoDaCapa = 600;

// Uma escrita da página de cada vez e pela ordem dos pedidos: em filas
// concorrentes, uma escrita mais velha podia acabar depois de uma mais nova
// e deixar a capa ou o título da faixa anterior.
static dispatch_queue_t ZPFilaDaPaginaATocar(void) {
    static dispatch_queue_t fila;
    static dispatch_once_t umaVez;
    dispatch_once(&umaVez, ^{
        fila = dispatch_queue_create("eu.zpsou.tocaTintas.pagina-a-tocar",
                                     dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
    });
    return fila;
}

static CGImageRef ZPRedesenhar(CGImageRef origem, size_t largura, size_t altura, CGColorSpaceRef sRGB) {
    CGContextRef contexto = CGBitmapContextCreate(NULL, largura, altura, 8, 0, sRGB,
                                                  (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    if (!contexto) return NULL;
    CGContextSetInterpolationQuality(contexto, kCGInterpolationHigh);
    CGContextDrawImage(contexto, CGRectMake(0, 0, largura, altura), origem);
    CGImageRef imagem = CGBitmapContextCreateImage(contexto);
    CGContextRelease(contexto);
    return imagem;
}

static BOOL ZPEscreverCapaDaPagina(CGImageRef origem, NSString *destino) {
    if (!origem) return NO;
    size_t largura = CGImageGetWidth(origem), altura = CGImageGetHeight(origem);
    if (largura == 0 || altura == 0) return NO;

    double escala = (double)kZPLadoDaCapa / (double)MAX(largura, altura);
    size_t larguraFinal = MAX((size_t)1, (size_t)llround(largura * escala));
    size_t alturaFinal  = MAX((size_t)1, (size_t)llround(altura * escala));

    CGColorSpaceRef sRGB = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGImageRef actual = CGImageRetain(origem);
    // Metades enquanto a metade ainda não for menor do que o tamanho final.
    while (actual && largura / 2 >= larguraFinal && altura / 2 >= alturaFinal) {
        largura /= 2; altura /= 2;
        CGImageRef menor = ZPRedesenhar(actual, largura, altura, sRGB);
        CGImageRelease(actual);
        actual = menor;
    }
    CGImageRef final = actual ? ZPRedesenhar(actual, larguraFinal, alturaFinal, sRGB) : NULL;
    CGImageRelease(actual);
    CGColorSpaceRelease(sRGB);
    if (!final) return NO;

    NSString *provisorio = [destino stringByAppendingString:@".a-escrever"];
    CGImageDestinationRef saida = CGImageDestinationCreateWithURL(
        (__bridge CFURLRef)[NSURL fileURLWithPath:provisorio],
        (__bridge CFStringRef)UTTypePNG.identifier, 1, NULL);
    BOOL escrita = NO;
    if (saida) {
        CGImageDestinationAddImage(saida, final, NULL);
        escrita = CGImageDestinationFinalize(saida);
        CFRelease(saida);
    }
    CGImageRelease(final);
    if (escrita && rename(provisorio.fileSystemRepresentation, destino.fileSystemRepresentation) == 0) return YES;
    unlink(provisorio.fileSystemRepresentation);
    return NO;
}

// Um nome dentro de um atributo HTML (os «og:» do cabeçalho): escapado, aspas
// incluídas. Os ordinais ficam com as letras modificadoras, que aí não há <sup>.
static NSString *ZPAtributoHTML(NSString *texto) {
    NSString *t = [texto ?: @"" stringByReplacingOccurrencesOfString:@"&" withString:@"&amp;"];
    t = [t stringByReplacingOccurrencesOfString:@"<" withString:@"&lt;"];
    t = [t stringByReplacingOccurrencesOfString:@">" withString:@"&gt;"];
    return [t stringByReplacingOccurrencesOfString:@"\"" withString:@"&quot;"];
}

- (void)generateNowPlayingPage {
    // Get the data from the UI elements
    // Declare variables to hold UI data
    __block NSString *artistName = @"";
    __block NSString *albumName = @"";
    __block NSString *songTitle = @"";
    __block CGImageRef capa = NULL;   // retida; larga-se depois de escrita
    __block NSURL *trackURL = nil;
    __block NSNumber *playCount = nil;
    __block NSString *contagemDoMusica = nil;
    NSString *icone = ZPIconeDaPaginaEmDataURI();

    // Access UI elements on the main thread
    dispatch_sync(dispatch_get_main_queue(), ^{
        artistName = self.artistLabel.stringValue ?: @"";
        albumName = self.albumLabel.stringValue ?: @"";
        songTitle = [self tituloSemMarca];
        // O CGImage tira-se aqui: o NSImage é da vista e pode mudar entretanto.
        CGImageRef cg = [self.coverArtView.image CGImageForProposedRect:NULL context:nil hints:nil];
        capa = cg ? CGImageRetain(cg) : NULL;
        // Com o Música na janela, a contagem é a que ela mostra (a dele, ou a
        // da base para as faixas do catálogo), «tocou 0 vezes» incluído.
        if (self.aMostrarOMusica) {
            contagemDoMusica = self.playCountLabel.stringValue;
            return;
        }
        trackURL = self.currentTrackURL;
        // As contagens só se lêem no thread principal.
        NSURL *originalTrackURL = self.shuffledToOriginalMap[trackURL] ?: trackURL;
        NSString *chave = [self chaveDeContagemConhecidaPara:originalTrackURL.path];
        playCount = chave ? self.trackPlayCounts[chave] : nil;
    });

    // Define the paths
    NSString *homeDirectory = NSHomeDirectory();
    NSString *sitesDirectory = [homeDirectory stringByAppendingPathComponent:@"Sites"];
    NSString *htmlFilePath = [sitesDirectory stringByAppendingPathComponent:@"now_playing.html"];
    NSString *coverImagePath = [sitesDirectory stringByAppendingPathComponent:@"cover.png"];

    // Ensure the Sites directory exists
    NSFileManager *fileManager = [NSFileManager defaultManager];
    if (![fileManager fileExistsAtPath:sitesDirectory]) {
        NSError *error = nil;
        [fileManager createDirectoryAtPath:sitesDirectory withIntermediateDirectories:YES attributes:nil error:&error];
        if (error) {
            #ifdef DEBUG
            NSLog(@"[HTML] Error creating Sites directory: %@", error);
            #endif
            CGImageRelease(capa);
            return;
        }
    }

    // A capa: a que estiver à vista; se não se puder escrever, a de
    // substituição, para nunca ficar a de outra faixa.
    if (!ZPEscreverCapaDaPagina(capa, coverImagePath)) {
        NSImage *substituta = [NSImage imageNamed:@"placeholder"];
        CGImageRef cgSubstituta = [substituta CGImageForProposedRect:NULL context:nil hints:nil];
        if (!ZPEscreverCapaDaPagina(cgSubstituta, coverImagePath)) {
            NSLog(@"[HTML] A capa da página «a tocar» não se escreveu.");
        }
    }
    CGImageRelease(capa);
    NSString *versaoDaCapa = [NSString stringWithFormat:@"%.0f", [NSDate date].timeIntervalSince1970 * 1000];

    // Generate the HTML content
    NSMutableString *htmlContent = [NSMutableString stringWithString:
    @"<!DOCTYPE html>\n"
    @"<html>\n"
    @"<head>\n"
    @"    <meta charset=\"UTF-8\">\n"
    @"    <meta name=\"generator\" content=\"tocaTintas\">\n"
    @"    <meta name=\"viewport\" content=\"width=device-width, initial-scale=1.0\">\n"
    @"    <meta name=\"disabled-adaptations\" content=\"watch\">\n"
    @"    <meta http-equiv=\"refresh\" content=\"10\">\n"
    ];

    if (songTitle.length > 0 && artistName.length > 0 && albumName.length > 0) {
        [htmlContent appendFormat:
         @"    <meta property=\"og:title\" content=\"Now Playing: %@\">\n", ZPAtributoHTML(songTitle)];
        [htmlContent appendFormat:
         @"    <meta property=\"og:description\" content=\"Enjoy the latest track by %@ from the album %@.\">\n",
         ZPAtributoHTML(artistName), ZPAtributoHTML(albumName)];
    } else {
        [htmlContent appendString:
         @"    <meta property=\"og:title\" content=\"Now Playing\">\n"];
        [htmlContent appendString:
         @"    <meta property=\"og:description\" content=\"Discover the latest music.\">\n"];
    }

    [htmlContent appendString:
    @"    <meta property=\"og:image\" content=\"cover.png\">\n"
    @"    <meta property=\"og:image:type\" content=\"image/png\">\n"
    @"    <meta property=\"og:image:width\" content=\"150\">\n"
    @"    <meta property=\"og:image:height\" content=\"150\">\n"
    @"    <meta property=\"og:url\" content=\"https://zpsurfistaprateadopreto.local/~amaral/now_playing.html\">\n"
    @"    <meta property=\"og:type\" content=\"music.song\">\n"
    @"    <title>tocaTintas</title>\n"];
    [htmlContent appendFormat:@"    <link rel=\"icon\" type=\"image/png\" href=\"%@\">\n", icone ?: @"images/icone.png"];
    [htmlContent appendString:
    @"\n"
    @"    <style>\n"
    @"        body {\n"
    @"            margin: 0;\n"
    @"            padding: 0;\n"
    @"            text-align: center;\n"
    @"            font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', Roboto, Oxygen, Ubuntu, Cantarell, 'Open Sans', 'Helvetica Neue', sans-serif;\n"
    @"            background-color: black;\n"
    @"            color: white;\n"
    @"        }\n"
    @"        .cover {\n"
    @"            margin-top: 33vh; /* 33% da altura da janela visível */\n"
    @"        }\n"
    @"        .cover img {\n"
    @"            max-width: 150px;\n"
    @"            max-height: 150px;\n"
    @"            width: auto;\n"
    @"            height: auto;\n"
    @"            border-radius: 15px;\n"
    @"            cursor: pointer;\n"
    @"        }\n"
    @"        .info {\n"
    @"            padding: 5px;\n"
    @"        }\n"
    @"        .info h1, .info h2, .info h3 {\n"
    @"            margin: 5px;\n"
    @"            font-size: 14px;\n"
    @"            line-height: 1.2;\n"
    @"        }\n"
    // Os ordinais («1ˢᵗ», «XXᵉ siècle») vêm em <sup>: com os superiores da
    // fonte onde o navegador os souber usar, e senão como <sup> normal.
    @"        @supports (font-variant-position: super) {\n"
    @"            sup {\n"
    @"                font-variant-position: super;\n"
    @"                vertical-align: baseline;\n"
    @"                font-size: inherit;\n"
    @"            }\n"
    @"        }\n"
    @"        .play-count {\n"
    @"            margin: 5px;\n"
    @"            font-size: 11px;\n"
    @"            color: #888888;\n"
    @"        }\n"
    @"    </style>\n"
    @"</head>\n"
    @"<body>\n"
    @"    <!-- Add the cover art image as a link -->\n"
    @"    <div class=\"cover\">\n"
    @"        <a href=\"now_playing.html\">\n"
    @"            <img src=\"cover.png?v=VERSAO_DA_CAPA\" alt=\"Cover Art\">\n"
    @"        </a>\n"
    @"    </div>\n"
    @"\n"
    @"    <!-- Add the song information -->\n"
    @"    <div class=\"info\">\n"];

    if (artistName.length > 0) {
        [htmlContent appendFormat:@"<!-- ARTIST -->\n<h1>%@</h1>\n", ZPHTMLComSuperiores(artistName)];
    }
    if (albumName.length > 0) {
        [htmlContent appendFormat:@"<!-- ALBUM -->\n<h2>%@</h2>\n", ZPHTMLComSuperiores(albumName)];
    }
    if (songTitle.length > 0) {
        [htmlContent appendFormat:@"<!-- SONG -->\n<h3>%@</h3>\n", ZPHTMLComSuperiores(songTitle)];
    }
    if (contagemDoMusica.length > 0) {
        [htmlContent appendFormat:@"<p class=\"play-count\">%@</p>\n", contagemDoMusica];
    } else if (playCount && playCount.intValue > 0) {
        NSString *playCountLabel = playCount.intValue == 1
            ? NSLocalizedString(@"Played 1 time", @"Play count label when played at least once")
            : [NSString stringWithFormat:NSLocalizedString(@"Played %@ times", @"Play count label when played more than once"), playCount];
        [htmlContent appendFormat:@"<p class=\"play-count\">%@</p>\n", playCountLabel];
    }

    [htmlContent appendString:
    @"    </div>\n"
    @"</body>\n"
    @"</html>\n"];

    // O endereço da capa muda a cada escrita, para o navegador não mostrar a
    // que tinha guardada.
    [htmlContent replaceOccurrencesOfString:@"VERSAO_DA_CAPA" withString:versaoDaCapa
                                    options:0 range:NSMakeRange(0, htmlContent.length)];

    // Write the HTML content to now_playing.html
    NSError *writeError = nil;
    [htmlContent writeToFile:htmlFilePath atomically:YES encoding:NSUTF8StringEncoding error:&writeError];
    if (writeError) {
        #ifdef DEBUG
        NSLog(@"[HTML] Error writing HTML file: %@", writeError);
        #endif
    }

    // Save the refresh icon image to ~/Sites/refresh_icon.png
    // Ensure you have a 'refresh_icon.png' in your app bundle
    NSString *refreshIconPath = [sitesDirectory stringByAppendingPathComponent:@"refresh_icon.png"];
    NSString *bundleRefreshIconPath = [[NSBundle mainBundle] pathForResource:@"refresh_icon" ofType:@"png"];
    if (bundleRefreshIconPath) {
        [fileManager removeItemAtPath:refreshIconPath error:nil]; // Remove existing file if it exists
        [fileManager copyItemAtPath:bundleRefreshIconPath toPath:refreshIconPath error:nil];
    } else {
        #ifdef DEBUG
        NSLog(@"[HTML] Refresh icon image not found in app bundle");
        #endif
    }
}

#pragma mark - NSComboBoxDataSource Methods

// Returns the number of items in the combo box
- (NSInteger)numberOfItemsInComboBox:(NSComboBox *)comboBox {
    return self.displayNames.count;
}

// Returns the object value for the item at the specified index
- (id)comboBox:(NSComboBox *)comboBox objectValueForItemAtIndex:(NSInteger)index {
    return self.displayNames[index];
}

// Returns the index of the item matching the given string
- (NSUInteger)comboBox:(NSComboBox *)comboBox indexOfItemWithStringValue:(NSString *)string {
    NSString *lowercaseInput = [string lowercaseString];
    for (NSUInteger i = 0; i < self.displayNames.count; i++) {
        NSString *item = [self.displayNames[i] lowercaseString];
        if ([item isEqualToString:lowercaseInput]) {
            return i;
        }
    }
    return NSNotFound;
}

// Returns the completed string for the given input
- (NSString *)comboBox:(NSComboBox *)comboBox completedString:(NSString *)string {
    #ifdef DEBUG
    NSLog(@"comboBox:completedString: called with input string: %@", string);
    #endif

    NSString *lowercaseInput = string.precomposedStringWithCanonicalMapping.lowercaseString;

    // Corrected regular expression to remove leading numbers and specific special characters
    NSRegularExpression *regex = [NSRegularExpression regularExpressionWithPattern:@"^[0-9-]+\\s*"
                                                                           options:0
                                                                             error:nil];

    // Iterate through the display names
    for (NSString *displayName in self.displayNames) {
        // Convert display name to lowercase for case-insensitive matching
        NSString *lowercaseDisplayName = [displayName lowercaseString];

        // Remove leading digits and special characters from the display name
        NSString *cleanedDisplayName = [regex stringByReplacingMatchesInString:lowercaseDisplayName
                                                                       options:0
                                                                         range:NSMakeRange(0, lowercaseDisplayName.length)
                                                                  withTemplate:@""];

        #ifdef DEBUG
        NSLog(@"Checking displayName: %@, Cleaned displayName: %@", displayName, cleanedDisplayName);
        #endif

        // Check if the input string matches the prefix of the cleaned display name.
        // O nome à vista já vem sem o número da faixa, e o que sobra pode começar
        // por um número que é do título («12 Études…»): também se compara com ele.
        if ([cleanedDisplayName hasPrefix:lowercaseInput] || [lowercaseDisplayName hasPrefix:lowercaseInput]) {
            #ifdef DEBUG
            NSLog(@"Found match: %@", displayName);
            #endif
            return displayName; // Return the display name for auto-completion
        }
    }

    #ifdef DEBUG
    NSLog(@"No match found.");
    #endif
    return nil;
}

#pragma mark - NSComboBoxDelegate Methods

- (void)comboBoxWillPopUp:(NSNotification *)notification {
    if (self.isPlaylistModeActive) {
        // Check if the files in the playlist still exist
        [self validatePlaylistFiles];
    } else {
        [self loadAudioFiles];
    }
    // Update the combo box items
    [self createComboBox];

    // A janela da lista costuma já existir quando esta notificação sai, e
    // apanhá-la aqui poupa o fotograma em que ela apareceria com o aspecto
    // antigo. Quando ainda não existe, fica para o ciclo de eventos a seguir:
    // o modo de seguimento do rato é dos modos comuns, portanto o bloco pega
    // mesmo com a lista aberta e o AppKit a correr o seu ciclo lá dentro.
    if (![self vidrarListaDoComboBox]) {
        __weak typeof(self) fraco = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            [fraco vidrarListaDoComboBox];
        });
    }
}

#pragma mark - Vidro na lista do combo box

// O popover do AirPlay ficou de vidro sozinho porque um NSPopover adopta o
// material do sistema. A lista do combo box não é um popover: é uma janela que
// o AppKit desenha por sua conta, e para a qual não há API de material nenhuma.
// O que se segue vai buscá-la pela forma — uma janela sem barra de título, da
// largura do campo, com uma tabela dentro de uma scroll view — e veste-lhe o
// conteúdo de vidro. Não há aqui um único selector privado: se um macOS futuro
// mudar a estrutura interna, não se encontra nada, a lista fica com o aspecto
// de sempre e não se parte coisa nenhuma.

static NSString * const kZPIdentificadorDoVidroDaLista = @"ZPVidroDaListaDoComboBox";
static const CGFloat kZPRaioDaListaDoComboBox = 10;

// Quanto a largura da janela pode afastar-se da do campo antes de deixarmos de
// a reconhecer. A lista nasce com a largura do combo box; a folga é para o caso
// de o AppKit lhe somar uns pontos para a barra de deslocamento.
static const CGFloat kZPFolgaDeLarguraDaLista = 40;

static NSScrollView *ZPScrollViewComTabela(NSView *vista) {
    if ([vista isKindOfClass:[NSScrollView class]]
        && [((NSScrollView *)vista).documentView isKindOfClass:[NSTableView class]]) {
        return (NSScrollView *)vista;
    }
    for (NSView *filho in vista.subviews) {
        NSScrollView *achada = ZPScrollViewComTabela(filho);
        if (achada) return achada;
    }
    return nil;
}

- (NSWindow *)janelaDaListaDoComboBox {
    if (!self.songComboBox) return nil;
    CGFloat larguraDoCampo = NSWidth(self.songComboBox.frame);

    for (NSWindow *janela in [NSApp windows]) {
        if (janela == self.view.window) continue;
        if (janela.styleMask & NSWindowStyleMaskTitled) continue;
        if (fabs(NSWidth(janela.frame) - larguraDoCampo) > kZPFolgaDeLarguraDaLista) continue;
        if (!janela.contentView) continue;
        if (!ZPScrollViewComTabela(janela.contentView)) continue;
        return janela;
    }
    return nil;
}

// Devolve NÃO quando ainda não há janela para vestir, para quem chama saber que
// vale a pena voltar a tentar.
- (BOOL)vidrarListaDoComboBox {
    NSWindow *janela = [self janelaDaListaDoComboBox];
    if (!janela) return NO;

    NSView *conteudo = janela.contentView;

    // A janela é reaproveitada de abertura para abertura: se já lá está o
    // vidro, não há nada a fazer.
    if ([conteudo.identifier isEqualToString:kZPIdentificadorDoVidroDaLista]) return YES;

    // Sem isto o vidro fica atrás de um rectângulo opaco e não se vê nada.
    janela.opaque = NO;
    janela.backgroundColor = [NSColor clearColor];

    NSScrollView *scroll = ZPScrollViewComTabela(conteudo);
    scroll.drawsBackground = NO;
    scroll.backgroundColor = [NSColor clearColor];
    scroll.borderType = NSNoBorder;
    scroll.contentView.drawsBackground = NO;
    ((NSTableView *)scroll.documentView).backgroundColor = [NSColor clearColor];

    // O conteúdo antigo passa a viver dentro do vidro e o vidro passa a ser o
    // conteúdo da janela: assim não sobra nada por baixo que possa pintar por
    // cima do material. Os cantos são arredondados no conteúdo também, senão as
    // linhas da tabela passavam por fora da curva do vidro.
    NSGlassEffectView *vidro = [self vistaDeVidroComRaio:kZPRaioDaListaDoComboBox];
    vidro.identifier = kZPIdentificadorDoVidroDaLista;
    janela.contentView = vidro;

    conteudo.frame = vidro.bounds;
    conteudo.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    conteudo.wantsLayer = YES;
    conteudo.layer.cornerRadius = kZPRaioDaListaDoComboBox;
    conteudo.layer.masksToBounds = YES;
    conteudo.layer.cornerCurve = kCACornerCurveContinuous;

    vidro.contentView = conteudo;
    return YES;
}

- (NSGlassEffectView *)vistaDeVidroComRaio:(CGFloat)raio {
    NSGlassEffectView *vidro = [[NSGlassEffectView alloc] init];
    vidro.cornerRadius = raio;
    vidro.style = NSGlassEffectViewStyleRegular;

    // Vidro que serve de fundo a controlos com que se mexe responde ao toque;
    // é o que a Apple pede para os casos como este, em que o que está lá dentro
    // é uma lista para clicar. Só existe do macOS 27 para cima.
    vidro.effectIsInteractive = YES;

    return vidro;
}

- (void)comboBoxSelectionChanged:(NSComboBox *)comboBox {
    NSInteger selectedIndex = comboBox.indexOfSelectedItem;

    // Numa estação a caixa só mostra da faixa em curso para a frente.
    NSInteger naLista = selectedIndex - 1 + self.caixaDesde;
    if (selectedIndex > 0 && naLista < (NSInteger)self.audioFiles.count) {
        [self stopAudio];

        // Get the selected track URL from the original audioFiles array
        NSURL *selectedTrackURL = self.audioFiles[naLista];
        self.currentTrackURL = selectedTrackURL;

        if (self.isShuffleModeActive) {
            // Find the index of the selected track in the shuffled array
            NSUInteger shuffledIndex = [self.shuffledTracks indexOfObject:selectedTrackURL];
            // Numa lista, uma faixa desmarcada na janela «A seguir» saiu do
            // baralho mas continua na caixa: escolhê-la trá-la de volta, já.
            if (shuffledIndex == NSNotFound && [self haListaCorrente] && [self.audioFiles containsObject:selectedTrackURL]) {
                NSUInteger onde = (NSUInteger)MIN(MAX(self.currentTrackIndex + 1, 0), (NSInteger)self.shuffledTracks.count);
                [self.shuffledTracks insertObject:selectedTrackURL atIndex:onde];
                self.shuffledToOriginalMap[selectedTrackURL] = selectedTrackURL;
                [self.listaDesmarcadas removeObject:ZPChaveDaLinha(selectedTrackURL)];
                shuffledIndex = onde;
            }
            if (shuffledIndex != NSNotFound) {
                self.currentTrackIndex = shuffledIndex;
            } else {
                #ifdef DEBUG
                NSLog(@"Error: Selected track not found in shuffledAudioFiles.");
                #endif
                return;
            }
        } else {
            self.currentTrackIndex = naLista;
        }

        // Play audio for the selected track
        [self playAudio];

        // Ensure combobox reflects the correct item
        [self.songComboBox selectItemAtIndex:[self comboBoxIndexForCurrentTrack]];
    } else if (selectedIndex == 0) {
        #ifdef DEBUG
        NSLog(@"User selected the placeholder 'choose a song'. No track selected.");
        #endif
    } else {
        #ifdef DEBUG
        NSLog(@"Invalid song selection.");
        #endif
    }
}

#pragma mark - Combo Box Setup

// The combo box rows follow self.audioFiles order; in shuffle mode
// currentTrackIndex points into shuffledTracks, so the selected row
// must be derived from the current track URL, not from the index.
// Numa estação (sem o aleatório) a caixa das músicas mostra o mesmo que a
// janela «A seguir»: a faixa em curso e as que estão alinhadas para tocar. O
// que já tocou sai, o que se desmarca na janela também, e o que a estação vai
// buscar para se prolongar entra no fim. Fora de uma estação mostra a lista
// toda, como sempre.
- (NSInteger)primeiraFaixaDaCaixa {
    return ([self haEstacaoCorrente] && !self.isShuffleModeActive && self.currentTrackIndex > 0) ? self.currentTrackIndex : 0;
}

// A linha da caixa para a faixa que está nesta posição da lista (NSNotFound: o
// marcador). Se a caixa ficou para trás — a estação avançou, começou ou
// acabou —, refaz-se primeiro.
- (NSInteger)linhaDaCaixaParaAPosicao:(NSUInteger)posicao {
    if ([self primeiraFaixaDaCaixa] != self.caixaDesde && self.songComboBox) [self createComboBox];
    if (posicao == NSNotFound || (NSInteger)posicao < self.caixaDesde) return 0;
    return (NSInteger)posicao - self.caixaDesde + 1;
}

- (NSInteger)comboBoxIndexForCurrentTrack {
    NSURL *trackURL = self.currentTrackURL;
    if (!trackURL && self.currentTrackIndex >= 0) {
        if (self.isShuffleModeActive) {
            if (self.currentTrackIndex < (NSInteger)self.shuffledTracks.count) {
                trackURL = self.shuffledTracks[self.currentTrackIndex];
            }
        } else if (self.currentTrackIndex < (NSInteger)self.audioFiles.count) {
            trackURL = self.audioFiles[self.currentTrackIndex];
        }
    }
    if (!trackURL) {
        return 0; // Placeholder
    }
    return [self linhaDaCaixaParaAPosicao:[self.audioFiles indexOfObject:trackURL]];
}

- (void)createComboBox {
    if (!self.audioFiles || self.audioFiles.count == 0) {
        #ifdef DEBUG
        NSLog(@"No audio files to populate the combo box.");
        #endif
        return;
    }

    NSMutableArray<NSString *> *displayNames = [NSMutableArray array];
    [displayNames addObject:NSLocalizedString(@"choose_song_here", @"Prompt for choosing a song")]; // Placeholder

    NSMutableArray<NSString *> *fullFileNames = [NSMutableArray array];

    // Remove leading digits and special characters from the song name
    NSRegularExpression *regex = [NSRegularExpression regularExpressionWithPattern:@"^[0-9-]+\\s*"
                                                                           options:0
                                                                             error:nil];

    // Antes de mais nada: quem pergunta pela linha a meio disto já a vê certa.
    self.caixaDesde = MIN([self primeiraFaixaDaCaixa], (NSInteger)self.audioFiles.count - 1);
    NSArray<NSURL *> *aVista = [self.audioFiles subarrayWithRange:NSMakeRange((NSUInteger)self.caixaDesde,
                                                                               self.audioFiles.count - (NSUInteger)self.caixaDesde)];
    for (NSURL *fileURL in aVista) {
        NSString *fileName = fileURL.lastPathComponent;
        [fullFileNames addObject:fileName]; // Store full name for matching

        // Extract the song name and extension
        NSString *songName = [fileName stringByDeletingPathExtension];
        NSString *extension = [fileName pathExtension];
        if ([extension.lowercaseString isEqualToString:@"m4a"]) {
            NSString *caminhoNFC = fileURL.path.stringByStandardizingPath.precomposedStringWithCanonicalMapping;
            extension = self.codecsDaFonoteca[caminhoNFC] ?: extension;
        }

        // Remove leading digits and special characters from the song name
        NSString *cleanedSongName = [regex stringByReplacingMatchesInString:songName
                                                                    options:0
                                                                      range:NSMakeRange(0, songName.length)
                                                               withTemplate:@""];

        // Construct the display string in the desired format
        NSString *displayName = [NSString stringWithFormat:@"%@ (%@)", cleanedSongName, extension];
        if (ZPPidDaLinha(fileURL)) displayName = [NSString stringWithFormat:@"%@ (Música)", songName];
        NSDictionary *faixaDoCD = self.cdFaixas[fileURL.path];
        if (faixaDoCD) {
            // «Audio Track (aiff)» em todas as faixas não dizia nada.
            displayName = [NSString stringWithFormat:@"%@. %@ (CD)", faixaDoCD[@"numero"], faixaDoCD[@"titulo"]];
        }

        // Log the display name
        #ifdef DEBUG
        NSLog(@"Display Name: %@", displayName);
        #endif

        // Em NFC: o HFS+ guarda os nomes decompostos («E» + acento), e o que
        // se escreve no teclado vem composto («É») — sem isto o completar
        // falhava em tudo o que tivesse um acento antes do ponto de escrita.
        [displayNames addObject:displayName.precomposedStringWithCanonicalMapping];
    }

    // Store display names and full file names for delegate methods
    self.displayNames = [displayNames copy];
    self.fullFileNamesForMatching = [fullFileNames copy];

    if (self.songComboBox) {
        // Reload the combo box data
        [self.songComboBox reloadData];

        [self.songComboBox selectItemAtIndex:[self comboBoxIndexForCurrentTrack]];
    } else {
        self.songComboBox = [[NSComboBox alloc] initWithFrame:NSMakeRect(20, 20, 190, 26)];

        // Set up the combo box to use a data source
        [self.songComboBox setUsesDataSource:YES];
        self.songComboBox.dataSource = self;

        [self.songComboBox setNumberOfVisibleItems:40];
        [self.songComboBox selectItemAtIndex:[self comboBoxIndexForCurrentTrack]];
        [self.songComboBox setTarget:self];
        [self.songComboBox setAction:@selector(comboBoxSelectionChanged:)];
        self.songComboBox.delegate = self;

        // Enable autocomplete for the combo box
        [self.songComboBox setCompletes:YES];

        [self.view addSubview:self.songComboBox];
    }

    // Log the stored full file names
    #ifdef DEBUG
    NSLog(@"Full file names stored for matching: %@", self.fullFileNamesForMatching);
    #endif
}

// Formato do fluxo escrito pelo cava (output method = raw, data_format = binary,
// bit_format = 16bit, channels = stereo, bars = 30 no config_fifo): cada trama são
// exactamente 30 uint16 nativos — os primeiros 15 do canal esquerdo, os últimos 15
// do direito — sem qualquer delimitador entre tramas. Como o cava escreve barra a
// barra (write() de 2 bytes), o FIFO pode ser lido a meio de uma trama; é por isso
// que a leitura tem de manter o alinhamento entre chamadas, senão as barras aparecem
// rodadas (o espectro «desliza» para a esquerda ou para a direita).
enum {
    kCavaBars           = 30,
    kCavaBarsPerChannel = kCavaBars / 2,
    kCavaFrameBytes     = kCavaBars * 2,

    // Tramas guardadas na linha de atraso. Enfileiram-se ~25 por segundo, e o
    // atraso está limitado a kZPAtrasoMaximoDoHistograma, portanto isto dá
    // folga de sobra. São 68 bytes cada, ~17 KB no total.
    kCavaFilaMax        = 256
};

// Uma trama do cava com a hora a que foi lida.
typedef struct {
    NSTimeInterval instante;
    uint16_t barras[kCavaBars];
} ZPTramaCava;

// Quanto tempo o histograma se atrasa a si próprio para coincidir com o que se
// ouve. O cava lê o BlackHole, ou seja mostra o áudio no instante da captura, à
// cabeça da cadeia; o que sai do aparelho AirPlay é o mesmo áudio uns segundos
// depois. Escrito pelo thread principal na sondagem de um segundo, lido pelo
// thread do FIFO — daí ser atómico.
static _Atomic(double) gAtrasoDoHistograma = 0.0;

// Tecto do atraso. O corte de deriva do ZPAirPlayStreamer não deixa o áudio em
// trânsito passar dos seis segundos, e a latência pedida ao raop_play é um;
// acima disto é mais provável que o relógio esteja a mentir do que o áudio
// estar mesmo tanto tempo em trânsito.
static const double kZPAtrasoMaximoDoHistograma = 8.0;

// Quanto tempo sem nada para desenhar antes de se apagarem as colunas. Em regime
// chega uma trama a cada 40 ms, portanto há cinco vezes de folga: isto nunca
// dispara por acaso, só quando a linha de atraso está mesmo a encher.
static const NSTimeInterval kCavaEsperaAteApagar = 0.2;

// Read data from the FIFO file and update the histogram
- (void)readFifoDirectly {
    NSString *fifoPath = @"/var/tmp/cava_fifo";

    int fileDescriptor = open([fifoPath UTF8String], O_RDONLY | O_NONBLOCK);
    if (fileDescriptor < 0) {
        perror("[FIFO] Failed to open FIFO file");
        #ifdef DEBUG
        NSLog(@"[FIFO] Failed to open FIFO file at path: %@", fifoPath);
        #endif
        return;
    }
    #ifdef DEBUG
    NSLog(@"[FIFO] FIFO file opened successfully.");
    #endif
    dispatch_queue_t fifoQueue = dispatch_queue_create("com.example.cavahistogram.fifoqueue", DISPATCH_QUEUE_SERIAL);

    dispatch_async(fifoQueue, ^{
        uint8_t chunk[kCavaFrameBytes * 64];   // bloco de leitura
        uint8_t partial[kCavaFrameBytes];      // trama incompleta guardada entre leituras
        size_t partialCount = 0;
        uint16_t frame[kCavaBars];             // última trama completa lida
        NSTimeInterval ultimoEnfileiramento = 0;

        // Linha de atraso. As tramas entram aqui com a hora a que foram lidas e
        // só saem quando o áudio a que correspondem já se está mesmo a ouvir do
        // outro lado — ver kZPAtrasoMaximoDoHistograma.
        ZPTramaCava *fila = calloc(kCavaFilaMax, sizeof(ZPTramaCava));
        if (!fila) {
            #ifdef DEBUG
            NSLog(@"[FIFO] Sem memória para a linha de atraso do histograma.");
            #endif
            close(fileDescriptor);
            return;
        }
        size_t cauda = 0;        // a próxima a sair
        size_t ocupadas = 0;

        NSTimeInterval ultimoDesenho = 0;
        BOOL vazioDesenhado = NO;

        // Tramas de zeros, construídas uma vez: é o que se manda desenhar quando
        // não há nada para mostrar.
        NSMutableArray<NSNumber *> *vazioEsquerdo = [NSMutableArray arrayWithCapacity:kCavaBarsPerChannel];
        NSMutableArray<NSNumber *> *vazioDireito  = [NSMutableArray arrayWithCapacity:kCavaBarsPerChannel];
        for (NSUInteger i = 0; i < kCavaBarsPerChannel; i++) {
            [vazioEsquerdo addObject:@0];
            [vazioDireito addObject:@0];
        }

        while (1) { @autoreleasepool {
            BOOL leuAlgo = NO;
            BOOL esperaLonga = NO;

            ssize_t size = read(fileDescriptor, chunk, sizeof(chunk));

            if (size < 0) {
                if (errno == EINTR) {
                    continue;
                }
                if (!(errno == EAGAIN || errno == EWOULDBLOCK)) {
                    perror("[FIFO] Failed to read from FIFO");
                    #ifdef DEBUG
                    NSLog(@"[FIFO] Failed to read from FIFO");
                    #endif
                    break;
                }
                // Sem dados por agora. Não se salta o resto do ciclo: a fila
                // pode ter tramas vencidas à espera de serem desenhadas, e com
                // um `continue` aqui a imagem congelava sempre que o cava
                // ficasse calado.
                #ifdef DEBUG
                NSLog(@"[FIFO] No data available yet, continuing to read…");
                #endif
            } else if (size == 0) {
                // O cava fechou o FIFO (por exemplo, foi reiniciado). O fluxo
                // recomeça numa fronteira de trama, portanto deita-se fora o resto.
                #ifdef DEBUG
                NSLog(@"[FIFO] No data available, sleeping…");
                #endif
                partialCount = 0;
                esperaLonga = YES;
            } else {
                leuAlgo = YES;
                #ifdef DEBUG
                NSLog(@"[FIFO] Data read from FIFO: %ld bytes", size);
                #endif

                // Consumir só tramas completas e guardar o resto para a leitura
                // seguinte: é isto que mantém a correspondência barra/contentor.
                const uint8_t *cursor = chunk;
                size_t remaining = (size_t)size;
                BOOL haveFrame = NO;

                while (remaining > 0) {
                    size_t take = MIN((size_t)kCavaFrameBytes - partialCount, remaining);
                    memcpy(partial + partialCount, cursor, take);
                    partialCount += take;
                    cursor += take;
                    remaining -= take;

                    if (partialCount == kCavaFrameBytes) {
                        memcpy(frame, partial, kCavaFrameBytes);   // fica a mais recente
                        partialCount = 0;
                        haveFrame = YES;
                    }
                }

                // Limitar as tramas guardadas a ~25 por segundo. O limiar (35 ms)
                // fica entre um e dois períodos de espera (20 ms), portanto o ritmo
                // engata em «uma em cada duas» sem ficar dependente de
                // arredondamentos. O travão está no enfileiramento, e não no
                // desenho, para a fila não crescer ao ritmo a que o cava escreve.
                NSTimeInterval agora = [NSDate timeIntervalSinceReferenceDate];
                if (haveFrame && agora - ultimoEnfileiramento >= 0.035) {
                    ultimoEnfileiramento = agora;

                    if (ocupadas == kCavaFilaMax) {
                        // Cheia. Só acontece com um atraso absurdo, que o
                        // -actualizarAtrasoDoHistograma já limita; deita-se fora
                        // a mais velha, que é a que menos falta faz.
                        cauda = (cauda + 1) % kCavaFilaMax;
                        ocupadas--;
                    }

                    size_t cabeca = (cauda + ocupadas) % kCavaFilaMax;
                    fila[cabeca].instante = agora;
                    memcpy(fila[cabeca].barras, frame, kCavaFrameBytes);
                    ocupadas++;
                }
            }

            // Escoar tudo o que já é devido e desenhar só a última.
            //
            // Desenhar todas seria reproduzi-las aceleradas, e isso acontece de
            // cada vez que o corte de deriva do ZPAirPlayStreamer faz o atraso
            // cair vários segundos de uma vez: nesse instante a fila inteira
            // fica vencida. Saltar para a mais recente é o comportamento certo —
            // o mesmo que o áudio faz, que também salta.
            const double atraso = atomic_load(&gAtrasoDoHistograma);
            NSTimeInterval agora = [NSDate timeIntervalSinceReferenceDate];
            const ZPTramaCava *aDesenhar = NULL;

            while (ocupadas > 0 && (agora - fila[cauda].instante) >= atraso) {
                aDesenhar = &fila[cauda];
                cauda = (cauda + 1) % kCavaFilaMax;
                ocupadas--;
            }

            if (aDesenhar) {
                NSMutableArray<NSNumber *> *parsedLeftValues = [NSMutableArray arrayWithCapacity:kCavaBarsPerChannel];
                NSMutableArray<NSNumber *> *parsedRightValues = [NSMutableArray arrayWithCapacity:kCavaBarsPerChannel];

                for (NSUInteger i = 0; i < kCavaBarsPerChannel; i++) {
                    [parsedLeftValues addObject:@((aDesenhar->barras[i] * 1000) / 65535)];
                }
                for (NSUInteger i = kCavaBarsPerChannel; i < kCavaBars; i++) {
                    [parsedRightValues addObject:@((aDesenhar->barras[i] * 1000) / 65535)];
                }

                // As barras são CALayers: basta actualizar-lhes os tamanhos. Forçar aqui um
                // -setNeedsDisplay:/-displayIfNeeded redesenhava a view inteira 20 vezes
                // por segundo só para repintar um fundo que nunca muda.
                [(HistogramView *)self.histogramView updateHistogramWithLeftChannel:parsedLeftValues
                                                                       rightChannel:parsedRightValues];
                ultimoDesenho = agora;
                vazioDesenhado = NO;

            } else if (!vazioDesenhado && ultimoDesenho > 0 &&
                       agora - ultimoDesenho >= kCavaEsperaAteApagar) {
                // Não há nada para mostrar há mais de um quinto de segundo. Em
                // regime chega uma trama a cada 40 ms, portanto isto só acontece
                // quando o atraso acabou de crescer — ao ligar o AirPlay — e a
                // fila ainda está a encher.
                //
                // Deixar a última trama à vista durante esse tempo era mostrar o
                // passado a fingir que era o presente. Apagam-se as colunas e
                // espera-se: uma barra de altura zero não desenha nada, e o
                // ecrã vazio diz a verdade — ainda não há som que corresponda ao
                // que se está a ouvir.
                [(HistogramView *)self.histogramView updateHistogramWithLeftChannel:vazioEsquerdo
                                                                       rightChannel:vazioDireito];
                vazioDesenhado = YES;
            }

            if (esperaLonga) {
                [NSThread sleepForTimeInterval:0.1];
            } else if (!leuAlgo) {
                // Este intervalo não pode ser igual ao do debounce: com os dois a
                // 50 ms entravam em batimento, e de vez em quando a trama chegava
                // uns microssegundos cedo de mais, era descartada, e a imagem
                // ficava parada 100 ms. A 20 ms acordamos a meio do passo de
                // 40 ms, portanto nenhuma actualização se perde por arredondamento.
                [NSThread sleepForTimeInterval:0.02];
            }
        }}

        free(fila);

        close(fileDescriptor);
    });
}

#pragma mark - Show button selection with colors

// Give visual feedback for when repeat is active
- (void)updateRepeatButtonAppearance:(BOOL)isActive {
    ZPPintaBotaoDeTransporte(self.repeatButton, isActive ? [NSColor systemGreenColor] : nil);
}

// Give visual feedback for when repeat is active
- (void)updateShuffleButtonAppearance:(BOOL)isActive {
    NSColor *suspenso = [NSColor.systemGrayColor blendedColorWithFraction:0.45 ofColor:NSColor.whiteColor];
    ZPPintaBotaoDeTransporte(self.shuffleButton, isActive ? [NSColor systemGreenColor] : self.aleatorioSuspenso ? suspenso : nil);
}

// Give visual feedback for when pause is active
- (void)updatePauseButtonAppearance:(BOOL)isActive {
    ZPPintaBotaoDeTransporte(self.pauseButton, isActive ? [NSColor systemGreenColor] : nil);
    // Passa por aqui cada arranque, pausa, retoma e paragem: o «A tocar» do
    // sistema acompanha logo, sem esperar pelo relógio de um segundo.
    [self actualizarAgoraATocar];
}

// Add visual feedback for when recording is active
// A gravar, a cor diz como vai a grelha (ver -vigiarGrelha:tramas: no
// ZPAudioCapture): vermelho bit-exacta, amarelo houve amostras fora ou som
// perdido, laranja está mal agora. Mesmo que o aviso tenha passado despercebido, o botão fica.
- (void)updateRecordButtonAppearance:(BOOL)isActive {
    NSColor *cor = nil;
    if (isActive) {
        switch (self.estadoDaGrelha) {
            case ZPEstadoDaGrelhaMal:         cor = [NSColor systemOrangeColor]; break;
            case ZPEstadoDaGrelhaHouveFalhas: cor = [NSColor systemYellowColor]; break;
            default:                          cor = [NSColor systemRedColor];    break;
        }
    }
    ZPPintaBotaoDeTransporte(self.recordButton, cor);
}

// Uma faixa com entrada na biblioteca do Música («shared track», que ele dá
// como «Áudio AAC Apple Music», 256 kbit/s, mesmo sem ficheiro local) começa
// pelo AAC, e só passa à sem perdas a meio, ao fim de umas dezenas de segundos;
// as do catálogo («URL track») começam logo sem perdas. Medido a 2026-12-16
// («Ramblin’», do Ornette Coleman): 98 % das amostras fora da grelha, com o
// mesmo ganho e sem desfasamento nenhum, e uma diferença a −35 dB a subir para
// os agudos (ruído de codificador, não reamostragem). À segunda tentativa, à
// mão, saía bit-exacta.
//
// Por isso, ainda na primeira faixa, a grelha mal não avisa: espera-se que ela
// volte ao sítio (o amarelo, «esteve mal e já não está»), que é a sem perdas a
// chegar, e só então se recomeça a gravação, com o Música no princípio da
// faixa. Recomeçar logo não servia: a 2026-12-17 («Sci Flyer»), três recomeços
// de 6 em 6 s saíram todos fora, e a sem perdas só chegou 7,5 s depois do
// terceiro. Sem a grelha de volta em 60 s, ou à terceira vez, a causa é outra
// (volume, equalizador, Sound Check…) e vem o aviso de sempre.
static const NSUInteger ZPRecomecosPelaGrelha = 3;
static const NSTimeInterval ZPEsperaMaximaPelaGrelha = 60.0;

// O recomeço é o que se faz à mão: parar a gravação, parar a reprodução,
// iniciar a gravação e iniciar a reprodução. Só saltar para o princípio da
// faixa («set player position to 0») não servia: a 2026-12-17 a grelha voltava
// sempre ao fim de 7 s, e o salto trazia o AAC de volta, três vezes seguidas.
// O ficheiro fora da grelha deita-se fora antes; os ⏺ são os do botão, e a
// contagem de recomeços sobrevive ao arranque, que a põe a zero.
- (void)recomecarAGravacaoComoAMao {
    NSUInteger feitos = self.recomecosPelaGrelha;
    [self.audioCapture abandonCapturingAudio];
    self.recomecoPelaGrelhaEmCurso = YES;    // o volume e o equalizador ficam
    [self recordAudio];                      // parar a gravação
    self.recomecoPelaGrelhaEmCurso = NO;
    ZPMusicCommand(@"stop");                 // parar a reprodução
    NSUInteger geracao = self.geracaoDoRecomeco;
    __weak typeof(self) fraco = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(fraco) forte = fraco;
        // Gravação iniciada à mão entretanto: é essa que fica.
        if (!forte || forte.isRecording || geracao != forte.geracaoDoRecomeco) return;
        [forte recordAudio];                 // iniciar a gravação
        if (!forte.isRecording) return;
        forte.recomecosPelaGrelha = feitos;
        ZPMusicCommand(@"play");             // iniciar a reprodução
    });
}

- (void)estadoDaGrelhaMudou:(NSNotification *)nota {
    self.estadoDaGrelha = [nota.userInfo[@"estado"] integerValue];
    [self updateRecordButtonAppearance:self.isRecording];
    if (!self.isRecording || !self.audioCapture.adiarAvisoDaGrelha) return;

    // A grelha voltou: a sem perdas chegou.
    if (self.estadoDaGrelha == ZPEstadoDaGrelhaHouveFalhas && self.esperaPelaGrelhaDesde > 0.0) {
        NSTimeInterval espera = NSProcessInfo.processInfo.systemUptime - self.esperaPelaGrelhaDesde;
        self.esperaPelaGrelhaDesde = 0.0;
        if (!self.aindaNaPrimeiraFaixa) {
            ZPRegistarFrequencia([NSString stringWithFormat:@"gravar: a grelha voltou ao fim de %.0f s, já depois da primeira faixa; sem recomeço", espera]);
            [self.audioCapture avisarQueAGrelhaEstaMal];
            return;
        }
        self.recomecosPelaGrelha += 1;
        ZPRegistarFrequencia([NSString stringWithFormat:@"gravar: a grelha voltou ao fim de %.0f s; recomeço %lu de %lu",
                              espera, (unsigned long)self.recomecosPelaGrelha, (unsigned long)ZPRecomecosPelaGrelha]);
        [self recomecarAGravacaoComoAMao];
        return;
    }
    if (self.estadoDaGrelha != ZPEstadoDaGrelhaMal || self.esperaPelaGrelhaDesde > 0.0) return;

    if (!self.observadorDoMusica || !self.aindaNaPrimeiraFaixa
        || self.recomecosPelaGrelha >= ZPRecomecosPelaGrelha) {
        ZPRegistarFrequencia([NSString stringWithFormat:@"gravar: fora da grelha a %.0f Hz; sem recomeço (%lu já feitos%@)",
                              ZPLoopbackSampleRate(), (unsigned long)self.recomecosPelaGrelha,
                              self.aindaNaPrimeiraFaixa ? @"" : @", já depois da primeira faixa"]);
        [self.audioCapture avisarQueAGrelhaEstaMal];
        return;
    }
    ZPRegistarFrequencia(@"gravar: fora da grelha na primeira faixa; à espera de que volte");
    self.esperaPelaGrelhaDesde = NSProcessInfo.processInfo.systemUptime;
    NSUInteger geracao = self.geracaoDoRecomeco;
    __weak typeof(self) fraco = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(ZPEsperaMaximaPelaGrelha * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __strong typeof(fraco) forte = fraco;
        if (!forte || !forte.isRecording || geracao != forte.geracaoDoRecomeco
            || forte.esperaPelaGrelhaDesde <= 0.0) return;
        forte.esperaPelaGrelhaDesde = 0.0;
        ZPRegistarFrequencia([NSString stringWithFormat:@"gravar: a grelha não voltou em %.0f s; sem recomeço", ZPEsperaMaximaPelaGrelha]);
        [forte.audioCapture avisarQueAGrelhaEstaMal];
    });
}

- (void)repeatTracks {
    if (self.audioFiles.count == 0) {
        #ifdef DEBUG
        NSLog(@"No audio files to repeat.");
        #endif
        return;
    }

    // Toggle repeat mode
    self.isRepeatModeActive = !self.isRepeatModeActive;

    // Update the appearance of the repeat button
    [self updateRepeatButtonAppearance:self.isRepeatModeActive];

    if (self.isRepeatModeActive) {
        #ifdef DEBUG
        NSLog(@"Repeat mode activated.");
        #endif
    } else {
        #ifdef DEBUG
        NSLog(@"Repeat mode deactivated.");
        #endif
    }

    // Ensure the current track maps to its original counterpart
    #ifdef DEBUG
    NSURL *originalTrackURL = self.shuffledToOriginalMap[self.currentTrackURL] ?: self.currentTrackURL;

    NSLog(@"Current Track URL: %@", self.currentTrackURL);
    NSLog(@"Original Track URL: %@", originalTrackURL);
    #endif

    // Ensure the delegate is set for track completion
    self.audioPlayer.delegate = self;

    // Na última faixa da biblioteca, e só aí, o repetir muda quem vem a seguir:
    // sem ele não vem nada, com ele volta-se ao princípio. Nos outros sítios da
    // lista isto não dá trabalho nenhum — a faixa adiantada continua a ser a
    // mesma e o pedido não faz nada.
    [self prefetchNextTrack];
}

// Audio player delegate method - Handle completion of a track
- (void)audioPlayerDidFinishPlaying:(AVAudioPlayer *)player successfully:(BOOL)flag {
    if (flag) {
        // Não se apaga aqui a informação da faixa que acabou.
        //
        // Apagava-se, e era isto que punha o painel todo preto nas transições:
        // os campos ficavam vazios até a faixa seguinte os reescrever, e num
        // FLAC essa espera é longa porque a capa vem da miniatura, que é
        // assíncrona. Entre duas faixas do mesmo álbum o artista, o álbum e a
        // capa nem sequer mudam — desapareciam e voltavam iguais.
        //
        // Não fica informação velha a sobrar: quem escreve estes campos é o
        // caminho dos metadados da faixa seguinte, e esse escreve-os todos,
        // incluindo pôr a capa a nil quando a faixa não traz nenhuma. O que se
        // ganha é a informação manter-se estável à vista até haver melhor.

        // Move to the next track or repeat the current one
        if (self.isRepeatModeActive) {
            #ifdef DEBUG
            NSLog(@"Repeat mode is active. Replaying the current track.");
            #endif
            // A faixa terminou: a repetição conta como reprodução nova.
            [self resetPlayCountTracking];
            [self playAudio];

            // O rótulo volta a ser preenchido pelo acompanhamento da contagem,
            // quando esta nova reprodução contar.
            [self refreshPlayCountLabel];
        } else {
            #ifdef DEBUG
            NSLog(@"Playing next track.");
            #endif
            [self playNextTrack];  // Play the next track
        }
    } else {
        #ifdef DEBUG
        NSLog(@"Track did not finish successfully.");
        #endif
    }
}

// Há faixa em curso — a tocar ou apenas em pausa — que não deva ser interrompida?
// Serve para distinguir "ligar o aleatório a meio de uma música" de "ligar o
// aleatório com o tocador parado".
- (BOOL)isPlaybackEngaged {
    return playbackState.isPlaying || self.audioPlayer.isPlaying || self.isPlaybackPaused;
}

// Sorteia uma posição da lista baralhada. Todas as faixas têm a mesma
// probabilidade de sair, incluindo a que calhou em primeiro lugar.
- (NSInteger)randomShuffledStartIndex {
    if (self.shuffledTracks.count == 0) {
        return 0;
    }
    return (NSInteger)arc4random_uniform((uint32_t)self.shuffledTracks.count);
}

// Qual é a fila de reprodução em vigor: a baralhada com o aleatório ligado, a
// biblioteca sem ele.
- (NSArray<NSURL *> *)currentPlaybackList {
    return self.isShuffleModeActive ? self.shuffledTracks : self.audioFiles;
}

// Linha da lista de músicas correspondente à posição actual da fila. A lista
// mostra sempre a biblioteca por ordem alfabética, portanto o índice tem de ser
// traduzido pela faixa, não copiado.
//
// Parece-se com -comboBoxIndexForCurrentTrack mas parte do outro extremo, e é de
// propósito: ali manda o URL carregado, porque quem o chama acabou de reler a
// biblioteca e o índice é que pode ter ficado desactualizado; aqui manda o
// índice, porque quem chama acabou de lhe mexer e o URL é que pode ser o de uma
// reprodução anterior, já parada.
- (NSInteger)comboBoxIndexForPlaybackPosition {
    NSArray<NSURL *> *lista = [self currentPlaybackList];
    if (self.currentTrackIndex < 0 || self.currentTrackIndex >= (NSInteger)lista.count) {
        return 0; // Marcador
    }
    return [self linhaDaCaixaParaAPosicao:[self.audioFiles indexOfObject:lista[self.currentTrackIndex]]];
}

// Ligar ou desligar o aleatório só muda a ordem por que se hão-de escolher as
// faixas *seguintes*. A que está em curso não é abrangida pela mudança: fica a
// tocar, no mesmo ponto, sem se recarregar.
//
// Recarregá-la — como se fazia, com -playAudio seguido de -setCurrentTime: —
// custava caro e ouvia-se: -playAudio passa por -stopAudio, que deita fora o
// AVAudioPlayer (estalido no corte) e repõe a barra de duração a zero, e só
// depois é que o novo tocador saltava para o ponto guardado, o que redesenhava a
// barra do princípio para a posição de origem. Nos formatos que não passam pelo
// AVAudioPlayer — FLAC, WavPack, Opus — nem sequer havia ponto guardado para
// onde saltar, e a faixa recomeçava do zero. Nada disto era preciso: a lista
// baralhada é uma permutação da biblioteca, tem os mesmos objectos lá dentro, e
// portanto a faixa em curso continua a estar na fila nova — muda-lhe só a
// posição. Basta reapontar o índice para ela. É o que o botão de repetir sempre
// fez, e por isso nunca teve este defeito.
- (void)shuffleTracks {
    // Numa estação o aleatório não actua: o botão só diz se há-de voltar
    // ligado quando se sair dela (cinzento-claro) ou não.
    if ([self haOrdemPropria]) {
        self.aleatorioSuspenso = !self.aleatorioSuspenso;
        [self updateShuffleButtonAppearance:NO];
        return;
    }
    [self alternarOAleatorio];
}

// Suspende o aleatório ao entrar numa estação e repõe-no ao sair dela. Chamado
// sempre que a lista em vigor passa a ser outra.
- (void)acertarOAleatorioDaEstacao {
    BOOL estacao = [self haOrdemPropria];
    if (estacao && self.isShuffleModeActive) {
        [self alternarOAleatorio];
        self.aleatorioSuspenso = YES;
        [self updateShuffleButtonAppearance:NO];
    } else if (!estacao && self.aleatorioSuspenso) {
        self.aleatorioSuspenso = NO;
        [self alternarOAleatorio];
    }
}

- (void)alternarOAleatorio {
    if (self.audioFiles.count == 0) {
        #ifdef DEBUG
        NSLog(@"No audio files to shuffle.");
        #endif
        return;
    }

    // Há faixa carregada — a tocar ou em pausa — que a mudança de modo não deva
    // tocar? É isso que distingue «ligar o aleatório a meio de uma música» de
    // «ligar o aleatório com o tocador parado».
    BOOL comFaixaEmCurso = [self isPlaybackEngaged];

    // A faixa a que o índice aponta antes da mudança: em marcha, a que se está a
    // ouvir; parado, a que estava à espera de arrancar. Só com o tocador em
    // marcha é que o URL carregado manda, porque parado pode ter ficado para trás
    // de uma reprodução anterior.
    NSArray<NSURL *> *listaAnterior = [self currentPlaybackList];
    NSURL *faixaAnterior = comFaixaEmCurso ? self.currentTrackURL : nil;
    if (!faixaAnterior && self.currentTrackIndex >= 0 &&
        self.currentTrackIndex < (NSInteger)listaAnterior.count) {
        faixaAnterior = listaAnterior[self.currentTrackIndex];
    }

    self.isShuffleModeActive = !self.isShuffleModeActive;
    [self updateShuffleButtonAppearance:self.isShuffleModeActive];
    // Numa lista, mudar o aleatório começa um ciclo novo: os ajustes da janela
    // «A seguir» eram para a ordem que deixa de valer.
    BOOL listaRefeita = NO;
    if ([self haListaCorrente]) {
        listaRefeita = ![self.audioFiles isEqualToArray:self.listaDoCiclo];
        [self esquecerOsAjustesDaLista];
        self.audioFiles = self.listaDoCiclo;
    }

    if (self.isShuffleModeActive) {
        #ifdef DEBUG
        NSLog(@"Shuffle mode activated.");
        #endif

        // A fila baralha-se de novo de cada vez que o aleatório se liga.
        [self initializeShuffledTrackList];
    } else {
        #ifdef DEBUG
        NSLog(@"Shuffle mode deactivated.");
        #endif
    }

    // Reapontar o índice para a mesma faixa, agora contada na fila nova.
    NSArray<NSURL *> *lista = [self currentPlaybackList];
    NSUInteger posicao = faixaAnterior ? [lista indexOfObject:faixaAnterior] : NSNotFound;

    if (!comFaixaEmCurso && self.isShuffleModeActive) {
        // Ligar o aleatório com o tocador parado: não há faixa em curso a
        // respeitar e a de arranque sorteia-se. Herdar a que lá estivesse fazia
        // com que a primeira música do modo aleatório fosse sempre a primeira da
        // biblioteca — o índice 0 com que a aplicação abre —, com probabilidade
        // de 100 % quando devia ter 1/N como qualquer outra.
        self.currentTrackIndex = [self randomShuffledStartIndex];
    } else if (posicao != NSNotFound) {
        self.currentTrackIndex = (NSInteger)posicao;
    } else if (!comFaixaEmCurso) {
        self.currentTrackIndex = 0;
    }
    // Faixa em curso que não esteja na fila nova não devia acontecer — as duas
    // listas têm os mesmos ficheiros —, mas se acontecer o índice fica como
    // estava: mais vale a faixa seguinte sair trocada do que interromper esta.

    // Numa lista M3U8, o resto segue a faixa em curso (ou a sorteada) por
    // semelhança; até o vectorizar responder, vale o baralho.
    if (self.isShuffleModeActive) [self encadearOAleatorioDaLista:NO];

    // A linha seleccionada na lista de músicas não muda de faixa, só de índice de
    // origem, portanto isto costuma ser um não-evento; deixá-la no marcador, como
    // se fazia ao ligar o aleatório, é que dava pela mudança.
    if (listaRefeita) [self createComboBox];
    [self.songComboBox selectItemAtIndex:[self comboBoxIndexForPlaybackPosition]];
    [self.descobertas refazerSeAVista];

    // O que muda mesmo é a faixa seguinte: a que estava adiantada em memória já
    // não é a que vem a seguir nesta fila.
    [self prefetchNextTrack];
}

// Initialize and shuffle the track list
- (void)initializeShuffledTrackList {
    #ifdef DEBUG
    NSLog(@"Initializing and shuffling the track list.");
    #endif

    // Create a mutable copy of audioFiles
    self.shuffledTracks = [self.audioFiles mutableCopy];

    // Shuffle the array
    [self shuffleArray:self.shuffledTracks];

    // Initialize the map between shuffled tracks and original tracks
    self.shuffledToOriginalMap = [NSMutableDictionary dictionary];
    for (NSURL *trackURL in self.shuffledTracks) {
        // Since we're shuffling the same objects, the mapping can be direct
        self.shuffledToOriginalMap[trackURL] = trackURL;
    }
}

// Helper method to shuffle an array
- (void)shuffleArray:(NSMutableArray *)array {
    for (NSUInteger i = array.count; i > 1; i--) {
        NSUInteger j = arc4random_uniform((uint32_t)i);
        [array exchangeObjectAtIndex:i - 1 withObjectAtIndex:j];
    }
}

#pragma mark - Vigilância da pasta de músicas

// Extensões que a biblioteca reconhece. Partilhado entre o filtro do FSEvents e
// -loadAudioFiles, para que os dois não possam divergir.
static NSSet<NSString *> *ZPSupportedAudioExtensions(void) {
    static NSSet<NSString *> *extensions = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        extensions = [NSSet setWithObjects:@"mp3", @"m4a", @"wav", @"aac", @"flac", @"wv", @"ape", @"opus", @"aiff", nil];
    });
    return extensions;
}

static NSString *const kZPFSEventsUltimoId = @"fsEventsUltimoId";
static NSString *const kZPFSEventsPasta = @"fsEventsPasta";

// Callback do FSEvents: chamado na fila principal (ver -startWatchingSongsDirectory).
// Só as alterações que possam mexer na *lista* de faixas é que forçam uma releitura.
// Reler a árvore custa centenas de milissegundos de thread principal, portanto vale
// a pena olhar bem para os eventos antes de o fazer: um script a escrever um ficheiro
// de somas MD5 dentro da pasta, artwork, .DS_Store ou logs não mudam nada para nós.
static void ZPSongsDirectoryEventsCallback(ConstFSEventStreamRef streamRef,
                                           void *clientCallBackInfo,
                                           size_t numEvents,
                                           void *eventPaths,
                                           const FSEventStreamEventFlags eventFlags[],
                                           const FSEventStreamEventId eventIds[]) {
    ZPPrincipal *controller = (__bridge ZPPrincipal *)clientCallBackInfo;
    if (!controller || numEvents == 0) {
        return;
    }

    NSArray<NSString *> *paths = (__bridge NSArray<NSString *> *)eventPaths;
    NSSet<NSString *> *audioExtensions = ZPSupportedAudioExtensions();

    // Estas obrigam a reler sem sequer olhar para os caminhos: perdemos eventos, a
    // raiz mudou de sítio, ou o volume foi montado/desmontado.
    const FSEventStreamEventFlags mustReloadFlags = kFSEventStreamEventFlagMustScanSubDirs |
                                                    kFSEventStreamEventFlagRootChanged |
                                                    kFSEventStreamEventFlagMount |
                                                    kFSEventStreamEventFlagUnmount |
                                                    kFSEventStreamEventFlagUserDropped |
                                                    kFSEventStreamEventFlagKernelDropped |
                                                    kFSEventStreamEventFlagEventIdsWrapped;

    // O ponto até onde se viu, para o arranque seguinte retomar daqui.
    for (size_t i = 0; i < numEvents; i++) {
        if (eventFlags[i] & kFSEventStreamEventFlagHistoryDone) continue;
        if (eventIds[i] > controller.ultimoEventoVisto) controller.ultimoEventoVisto = eventIds[i];
    }

    // Só estas mexem na lista. Escrever dentro de um ficheiro que já existe, ou
    // mudar-lhe metadados, atributos estendidos ou dono, deixa a lista igual.
    const FSEventStreamEventFlags listChangingFlags = kFSEventStreamEventFlagItemCreated |
                                                      kFSEventStreamEventFlagItemRemoved |
                                                      kFSEventStreamEventFlagItemRenamed;

    // Percorrem-se todos os eventos, mesmo depois de se saber que a lista mudou:
    // os caminhos vão também para o registo na fonoteca. Aí contam ainda os
    // ficheiros de áudio só modificados (um rip ou um corte a meio de escrever,
    // etiquetas novas), que não mexem na lista mas adiam o registo até assentarem.
    BOOL affectsLibrary = NO;
    BOOL registarTudo = NO;
    NSMutableSet<NSString *> *caminhos = [NSMutableSet set];
    for (size_t i = 0; i < numEvents; i++) {
        FSEventStreamEventFlags flags = eventFlags[i];
        NSString *path = (i < paths.count) ? paths[i] : nil;

        if (flags & mustReloadFlags) {
            affectsLibrary = YES;
            registarTudo = YES;
            continue;
        }

        BOOL ehAudio = (flags & kFSEventStreamEventFlagItemIsFile) && path &&
                       [audioExtensions containsObject:path.pathExtension.lowercaseString];
        if (flags & listChangingFlags) {
            if (flags & kFSEventStreamEventFlagItemIsDir) {
                // Uma pasta de artista, álbum ou CD apareceu, desapareceu ou mudou de nome.
                affectsLibrary = YES;
                if (path) [caminhos addObject:path];
            } else if (ehAudio) {
                affectsLibrary = YES;
                [caminhos addObject:path];
            }
        } else if (ehAudio && (flags & kFSEventStreamEventFlagItemModified)) {
            [caminhos addObject:path];
        }
    }

    if (caminhos.count > 0 || registarTudo) {
        [controller agendarRegistoNaFonoteca:caminhos tudo:registarTudo];
    } else if (controller.caminhosPorRegistar.count == 0 && !controller.registoTask) {
        // Nada por registar: estes eventos já não precisam de voltar.
        [controller guardarUltimoEventoDoFSEvents];
    }

    if (!affectsLibrary) {
        #ifdef DEBUG
        NSLog(@"FSEvents: %zu alteração(ões) sem efeito na lista de faixas; ignorada(s).", numEvents);
        #endif
        return;
    }

    #ifdef DEBUG
    NSLog(@"FSEvents: %zu alteração(ões) na pasta de músicas.", numEvents);
    #endif

    controller.audioLibraryNeedsReload = YES;

    // A releitura percorre a árvore toda na thread principal, por isso convém
    // esperar que a cópia (ou a extracção de um CD) assente antes de a fazer.
    // Cada evento adia a leitura; só a última geração agendada é que lê.
    // O adiamento TEM de ser maior do que a latência do FSEventStream (2 s): com
    // 1,5 s, uma cópia demorada — que entrega um lote de eventos de 2 em 2
    // segundos — disparava uma releitura completa a cada lote, em vez de as
    // agrupar todas numa só no fim.
    controller.pendingReloadGeneration = controller.pendingReloadGeneration + 1;
    NSUInteger generation = controller.pendingReloadGeneration;

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (generation != controller.pendingReloadGeneration) {
            return;   // chegaram mais alterações entretanto
        }
        [controller loadAudioFiles];
    });
}

// Começa a vigiar a pasta de músicas actual. Se já estiver a vigiar essa mesma
// pasta, não faz nada.
- (void)startWatchingSongsDirectory {
    NSString *directoryPath = [self loadSongsDirectoryPath];
    if (directoryPath.length == 0) {
        return;
    }

    if (self.directoryEventStream && [self.watchedDirectoryPath isEqualToString:directoryPath]) {
        return;
    }

    [self stopWatchingSongsDirectory];

    // Retoma-se do último evento guardado para esta pasta: o que mudou com o
    // tocaTintas fechado (um álbum copiado, uma pasta renomeada) chega agora
    // como se acabasse de acontecer, e o registo na fonoteca trata dele. O
    // histórico é o do próprio volume (.fseventsd); se se perdeu, ou o volume
    // mudou noutro Mac, vem um MustScanSubDirs e regista-se tudo. Sem ponto
    // guardado (a primeira vez, ou outra pasta), começa-se agora e guarda-se
    // este, para o arranque seguinte. Antes era sempre «agora», e o que entrava
    // com o tocaTintas fechado ficava fora da base até se mexer na pasta.
    NSUserDefaults *preferencias = [NSUserDefaults standardUserDefaults];
    FSEventStreamEventId desde = kFSEventStreamEventIdSinceNow;
    unsigned long long guardado = [[preferencias objectForKey:kZPFSEventsUltimoId] unsignedLongLongValue];
    if (guardado > 0 && [[preferencias stringForKey:kZPFSEventsPasta] isEqualToString:directoryPath]) {
        desde = (FSEventStreamEventId)guardado;
    }
    self.ultimoEventoVisto = (desde == kFSEventStreamEventIdSinceNow) ? FSEventsGetCurrentEventId() : desde;

    FSEventStreamContext context = {0, (__bridge void *)self, NULL, NULL, NULL};
    // kFSEventStreamCreateFlagWatchRoot avisa-nos se a própria pasta for movida,
    // renomeada, ou se o volume for desmontado e voltar a montar.
    // kFSEventStreamCreateFlagFileEvents é o que faz chegar um evento por ficheiro,
    // com as flags kFSEventStreamEventFlagItem*. Sem ela os caminhos entregues são
    // de pastas e as flags de item vêm a zero — o filtro do callback não teria por
    // onde decidir e teríamos de reler a árvore a cada alteração, fosse qual fosse.
    FSEventStreamCreateFlags flags = kFSEventStreamCreateFlagUseCFTypes |
                                     kFSEventStreamCreateFlagNoDefer |
                                     kFSEventStreamCreateFlagWatchRoot |
                                     kFSEventStreamCreateFlagFileEvents;

    FSEventStreamRef stream = FSEventStreamCreate(kCFAllocatorDefault,
                                                  &ZPSongsDirectoryEventsCallback,
                                                  &context,
                                                  (__bridge CFArrayRef)@[directoryPath],
                                                  desde,
                                                  2.0,   // segundos de latência, para agrupar cópias grandes
                                                  flags);
    if (!stream) {
        #ifdef DEBUG
        NSLog(@"Não foi possível criar o FSEventStream para: %@", directoryPath);
        #endif
        return;
    }

    FSEventStreamSetDispatchQueue(stream, dispatch_get_main_queue());

    if (!FSEventStreamStart(stream)) {
        #ifdef DEBUG
        NSLog(@"Não foi possível iniciar o FSEventStream para: %@", directoryPath);
        #endif
        FSEventStreamInvalidate(stream);
        FSEventStreamRelease(stream);
        return;
    }

    self.directoryEventStream = stream;
    self.watchedDirectoryPath = directoryPath;
    if (desde == kFSEventStreamEventIdSinceNow) [self guardarUltimoEventoDoFSEvents];
    #ifdef DEBUG
    else NSLog(@"FSEvents: a retomar do evento %llu.", (unsigned long long)desde);
    #endif

    #ifdef DEBUG
    NSLog(@"A vigiar alterações em: %@", directoryPath);
    #endif
}

- (void)guardarUltimoEventoDoFSEvents {
    if (self.ultimoEventoVisto == 0 || self.watchedDirectoryPath.length == 0) return;
    if (self.caminhosQueFalharam.count > 0) return;   // ainda por registar
    NSUserDefaults *preferencias = [NSUserDefaults standardUserDefaults];
    [preferencias setObject:@((unsigned long long)self.ultimoEventoVisto) forKey:kZPFSEventsUltimoId];
    [preferencias setObject:self.watchedDirectoryPath forKey:kZPFSEventsPasta];
}

- (void)stopWatchingSongsDirectory {
    if (!self.directoryEventStream) {
        return;
    }

    FSEventStreamStop(self.directoryEventStream);
    FSEventStreamInvalidate(self.directoryEventStream);
    FSEventStreamRelease(self.directoryEventStream);
    self.directoryEventStream = NULL;
    self.watchedDirectoryPath = nil;
}

#pragma mark - Registo na fonoteca

// Um álbum novo, ou uma pasta que mudou de nome, entra na base sem esperar
// pelo verificar_md5V.sh: o FSEvents dá os caminhos e o «fonoteca.py registar»
// trata do resto (mudanças de sítio pelo MD5 e pelo FONOTECA_ID, ficheiros
// novos, os que desapareceram, as audições que ficaram sem ficheiro). Não
// verifica o áudio — isso continua a ser com o verificar. Fica um processo à
// parte para haver uma só maneira de mexer no catálogo: a mesma que o verificar
// usa e que se corre à mão.
//
// Espera-se um minuto sem eventos: um rip ou um corte escrevem durante muito
// tempo, e o registo pode gravar o FONOTECA_ID — nunca num ficheiro a meio.
// As etiquetas que o registo grava dão eventos de modificação, que agendam um
// segundo registo; esse já não encontra nada por fazer e não escreve.
static const NSTimeInterval ZPEsperaDoRegisto = 60.0;

// fonoteca.py e o python que o corre. O script vem nos Resources da app (a
// fonte está em fonoteca/ no projecto), sempre na versão que o código espera;
// o /usr/local/bin/fonoteca.py é uma ligação simbólica para ele, para o
// verificar_md5V.sh e para o correr à mão. O caminho pode mudar-se com
// «defaults write <id da app> fonotecaPy <caminho>», para ensaios.
static NSString *ZPCaminhoDoFonotecaPy(void) {
    NSString *p = [[NSUserDefaults standardUserDefaults] stringForKey:@"fonotecaPy"];
    if (p.length) return p.stringByExpandingTildeInPath;
    return [[NSBundle mainBundle] pathForResource:@"fonoteca" ofType:@"py"] ?: @"/usr/local/bin/fonoteca.py";
}
static NSString *const ZPPythonDaFonoteca = @"/usr/local/bin/python3.14";

- (void)agendarRegistoNaFonoteca:(NSSet<NSString *> *)caminhos tudo:(BOOL)tudo {
    NSString *raiz = [self loadSongsDirectoryPath];
    if (raiz.length == 0) return;
    if (!self.caminhosPorRegistar) self.caminhosPorRegistar = [NSMutableSet set];
    if (tudo) [self.caminhosPorRegistar addObject:raiz];
    [self.caminhosPorRegistar unionSet:caminhos];

    // Como na releitura da lista: cada evento adia, só a última geração corre.
    self.geracaoDoRegisto += 1;
    NSUInteger geracao = self.geracaoDoRegisto;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(ZPEsperaDoRegisto * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (geracao != weakSelf.geracaoDoRegisto) return;   // chegaram mais alterações entretanto
        [weakSelf correrRegistoNaFonoteca];
    });
}

// As pastas a passar ao registar: para cada caminho, a pasta mais próxima que
// ainda exista (um ficheiro dá a sua pasta; uma pasta apagada ou com o nome
// mudado dá a de cima, onde o registar vê a mudança). Só dentro da raiz, e sem
// pastas que já estejam dentro de outras da lista.
static NSArray<NSString *> *ZPPastasParaRegistar(NSSet<NSString *> *caminhos, NSString *raiz) {
    // Sem -stringByStandardizingPath: esse só tira o «/private» a caminhos que
    // existem, e um caminho apagado deixava de parecer estar dentro da raiz.
    NSFileManager *fm = [NSFileManager defaultManager];
    while (raiz.length > 1 && [raiz hasSuffix:@"/"]) raiz = [raiz substringToIndex:raiz.length - 1];
    NSString *dentroDaRaiz = [raiz stringByAppendingString:@"/"];
    NSMutableSet<NSString *> *pastas = [NSMutableSet set];
    for (NSString *c0 in caminhos) {
        NSString *c = c0;
        if (!([c isEqualToString:raiz] || [c hasPrefix:dentroDaRaiz])) continue;
        BOOL ehPasta = NO;
        while (c.length > raiz.length && !([fm fileExistsAtPath:c isDirectory:&ehPasta] && ehPasta)) {
            c = c.stringByDeletingLastPathComponent;
        }
        [pastas addObject:c];
    }
    NSArray<NSString *> *porTamanho = [pastas.allObjects sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        if (a.length != b.length) return a.length < b.length ? NSOrderedAscending : NSOrderedDescending;
        return [a compare:b];
    }];
    NSMutableArray<NSString *> *finais = [NSMutableArray array];
    for (NSString *p in porTamanho) {
        BOOL dentro = NO;
        for (NSString *q in finais) {
            if ([p isEqualToString:q] || [p hasPrefix:[q stringByAppendingString:@"/"]]) { dentro = YES; break; }
        }
        if (!dentro) [finais addObject:p];
    }
    return finais;
}

// Um registo aberto para acrescentar (O_APPEND), criado se não existir. Com
// «ir para o fim e escrever», dois processos ao mesmo tempo (a sincronização e
// a verificação diária arrancam juntas) escreviam no mesmo sítio, um por cima
// do outro; assim cada escrita vai para o fim do que já lá está, e o processo
// filho herda o modo. nil se não abrir.
static NSFileHandle *ZPRegistoParaAcrescentar(NSString *caminho) {
    int fd = open(caminho.fileSystemRepresentation, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0644);
    return fd < 0 ? nil : [[NSFileHandle alloc] initWithFileDescriptor:fd closeOnDealloc:YES];
}

// Uma faixa tocada antes de o registar lhe pôr o FONOTECA_ID fica com a chave
// das etiquetas, a do contagens.json, guardada até a app fechar: o «Blue Bell
// Knoll» dos Cocteau Twins, acabado de gravar, tocou às 10:28 de 2026-11-08,
// segundos antes do registo, e ficou a mostrar «tocou 1 vez» com 66 na base.
// Depois de cada registo, as dessas pastas voltam a ler-se das etiquetas.
- (void)esquecerChavesSemFonotecaEm:(NSArray<NSString *> *)pastas {
    NSMutableArray<NSString *> *prefixos = [NSMutableArray array];
    for (NSString *p in pastas) {
        NSString *q = p.precomposedStringWithCanonicalMapping;
        [prefixos addObject:[q hasSuffix:@"/"] ? q : [q stringByAppendingString:@"/"]];
    }
    for (NSString *caminho in self.chavesDeContagem.allKeys) {
        if (ZPUUIDDaChave(self.chavesDeContagem[caminho])) continue;
        NSString *c = caminho.precomposedStringWithCanonicalMapping;
        for (NSString *prefixo in prefixos) {
            if ([c hasPrefix:prefixo]) { [self.chavesDeContagem removeObjectForKey:caminho]; break; }
        }
    }
    // A faixa à vista, se era uma delas, mostra já a contagem da base.
    if (self.playCountTrackPath && !self.chavesDeContagem[self.playCountTrackPath]) [self refreshPlayCountLabel];
    [self registarAudicoesQueEsperavamEm:prefixos];
}

// As audições que esperavam pelo registo destas pastas vão para a base, com a
// hora em que contaram, se o ficheiro já tiver FONOTECA_ID; as outras continuam
// à espera (ou vão para o contagens.json quando a app fechar).
- (void)registarAudicoesQueEsperavamEm:(NSArray<NSString *> *)prefixos {
    NSMutableArray<NSDictionary *> *estas = [NSMutableArray array];
    for (NSDictionary *a in self.audicoesPorRegistar) {
        NSString *c = [a[@"caminho"] precomposedStringWithCanonicalMapping];
        for (NSString *prefixo in prefixos) if ([c hasPrefix:prefixo]) { [estas addObject:a]; break; }
    }
    if (!estas.count) return;
    [self.audicoesPorRegistar removeObjectsInArray:estas];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSMutableArray<NSDictionary *> *ficam = [NSMutableArray array];
        for (NSDictionary *a in estas) {
            NSString *uuid = ZPUUIDDaChave(ZPChaveDeContagemDoFicheiro([NSURL fileURLWithPath:a[@"caminho"]], NULL));
            if (!uuid || ![self registarAudicaoNaFonoteca:uuid doCD:NO cddb:nil caminho:a[@"caminho"] quando:a[@"quando"]]) {
                [ficam addObject:a];
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            [self.audicoesPorRegistar addObjectsFromArray:ficam];
            // A contagem destas lê-se outra vez da base, já com a audição.
            for (NSDictionary *a in estas) if (![ficam containsObject:a]) [self.chavesDeContagem removeObjectForKey:a[@"caminho"]];
            if (self.playCountTrackPath) [self refreshPlayCountLabel];
        });
    });
}

// Dentro da pasta da fonoteca (a que o registo percorre)?
- (BOOL)caminhoNaFonoteca:(NSString *)caminho {
    NSString *raiz = [self loadSongsDirectoryPath].stringByStandardizingPath.precomposedStringWithCanonicalMapping;
    if (raiz.length == 0) return NO;
    return [caminho.stringByStandardizingPath.precomposedStringWithCanonicalMapping hasPrefix:[raiz stringByAppendingString:@"/"]];
}

- (void)correrRegistoNaFonoteca {
    // Ainda a correr: os caminhos ficam guardados e voltam a ser agendados
    // quando este acabar.
    if (self.registoTask) return;

    NSString *raiz = [self loadSongsDirectoryPath];
    // As de um registo que rebentou vão à boleia deste (sem ciclo de repetições:
    // só voltam quando outra coisa pede um registo).
    if (self.caminhosPorRegistar.count > 0 && self.caminhosQueFalharam.count > 0) {
        [self.caminhosPorRegistar unionSet:self.caminhosQueFalharam];
        [self.caminhosQueFalharam removeAllObjects];
    }
    NSSet<NSString *> *caminhos = [self.caminhosPorRegistar copy];
    [self.caminhosPorRegistar removeAllObjects];
    if (caminhos.count == 0 || raiz.length == 0) return;

    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *script = ZPCaminhoDoFonotecaPy();
    if (![fm fileExistsAtPath:[raiz stringByAppendingPathComponent:@".fonoteca.sqlite"]] ||
        ![fm isExecutableFileAtPath:ZPPythonDaFonoteca] || ![fm fileExistsAtPath:script]) {
        #ifdef DEBUG
        NSLog(@"[Fonoteca] Sem base, sem python ou sem %@: não há registo.", script);
        #endif
        return;
    }
    NSArray<NSString *> *pastas = ZPPastasParaRegistar(caminhos, raiz);
    if (pastas.count == 0) return;

    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:ZPPythonDaFonoteca];
    task.arguments = [@[script, @"registar"] arrayByAddingObjectsFromArray:pastas];
    task.currentDirectoryURL = [NSURL fileURLWithPath:raiz];
    NSMutableDictionary<NSString *, NSString *> *ambiente = [[NSProcessInfo processInfo].environment mutableCopy];
    ambiente[@"FONOTECA_RAIZ"] = raiz;   // a base é a que o tocaTintas usa
    task.environment = ambiente;
    task.standardInput = [NSFileHandle fileHandleWithNullDevice];

    // A saída vai para registar.log, ao lado da cache e das contagens.
    NSString *registo = [[[fm URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject
                          URLByAppendingPathComponent:@"tocaTintas/registar.log"] path];
    NSFileHandle *log = ZPRegistoParaAcrescentar(registo);
    NSString *cabecalho = [NSString stringWithFormat:@"\n=== %@ registar %@\n",
                           [NSISO8601DateFormatter stringFromDate:[NSDate date] timeZone:[NSTimeZone localTimeZone]
                                                    formatOptions:NSISO8601DateFormatWithInternetDateTime],
                           [pastas componentsJoinedByString:@" · "]];
    [log writeData:[cabecalho dataUsingEncoding:NSUTF8StringEncoding]];
    task.standardOutput = log ?: [NSFileHandle fileHandleWithNullDevice];
    task.standardError = log ?: [NSFileHandle fileHandleWithNullDevice];

    __weak typeof(self) weakSelf = self;
    task.terminationHandler = ^(NSTask *acabou) {
        [log closeFile];
        int estado = acabou.terminationStatus;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (weakSelf.registoTask == acabou) weakSelf.registoTask = nil;
            // Rebentou (70, ou qualquer outro que não 0 ou 1): estas pastas ficam
            // por registar.
            if (estado != 0 && estado != 1) {
                if (!weakSelf.caminhosQueFalharam) weakSelf.caminhosQueFalharam = [NSMutableSet set];
                [weakSelf.caminhosQueFalharam unionSet:caminhos];
            }
            // Correu (0, ou 1 com problemas que ficam avisados) e nada ficou por
            // registar: os eventos até aqui já não precisam de voltar.
            if ((estado == 0 || estado == 1) && weakSelf.caminhosPorRegistar.count == 0 && !weakSelf.registoTask) {
                [weakSelf guardarUltimoEventoDoFSEvents];
            }
            #ifdef DEBUG
            NSLog(@"[Fonoteca] registar acabou (%d): %@", estado, pastas);
            #endif
            // 1: correu, mas houve ficheiros com problemas (ficam no registo);
            // outro valor: nem chegou a correr como devia.
            if (estado != 0) [weakSelf avisarProblemaNoRegisto:pastas estado:estado log:registo];
            [weakSelf esquecerChavesSemFonotecaEm:pastas];
            // Os .m4a novos trazem o codec (aac/alac) que a lista mostra.
            [weakSelf carregarCodecsDaFonoteca];
            // E as músicas novas ganham assinatura, para as estações.
            [weakSelf actualizarAssinaturas];
            if (weakSelf.caminhosPorRegistar.count > 0) {
                [weakSelf agendarRegistoNaFonoteca:[NSSet set] tudo:NO];
            } else if (weakSelf.sincronizarDepoisDoRegisto) {
                weakSelf.sincronizarDepoisDoRegisto = NO;
                [weakSelf sincronizarParaAsLigacoes];
            }
        });
    };

    NSError *erro = nil;
    if (![task launchAndReturnError:&erro]) {
        NSLog(@"[Fonoteca] Não consegui correr o registar: %@", erro.localizedDescription);
        [log closeFile];
        return;
    }
    self.registoTask = task;
}

// A primeira linha com «❗» da última corrida num registo (a seguir ao último
// cabeçalho «=== »), sem o ícone; nil se não houver. Lê só o fim do ficheiro.
static NSString *ZPPrimeiroProblemaNoRegisto(NSString *caminho) {
    NSFileHandle *f = [NSFileHandle fileHandleForReadingAtPath:caminho];
    if (!f) return nil;
    unsigned long long fim = [f seekToEndOfFile];
    [f seekToFileOffset:fim > 262144 ? fim - 262144 : 0];
    NSData *dados = [f readDataToEndOfFile];
    [f closeFile];
    NSString *texto = [[NSString alloc] initWithData:dados encoding:NSUTF8StringEncoding];
    if (!texto) return nil;   // cortado a meio de um carácter: fica o aviso sem pormenor
    NSRange cabecalho = [texto rangeOfString:@"\n=== " options:NSBackwardsSearch];
    if (cabecalho.location != NSNotFound) texto = [texto substringFromIndex:cabecalho.location];
    for (NSString *linha in [texto componentsSeparatedByString:@"\n"]) {
        NSRange r = [linha rangeOfString:@"❗"];
        if (r.location == NSNotFound) continue;
        return [[linha substringFromIndex:NSMaxRange(r)]
                stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    }
    return nil;
}

// Uma notificação, como no fim de uma gravação: o registo corre sozinho e,
// sem ela, um problema só se via abrindo o registar.log. Diz o primeiro
// problema (o «ffmpeg» que faltava de 30-10-2026 só se via no registo).
- (void)avisarProblemaNoRegisto:(NSArray<NSString *> *)pastas estado:(int)estado log:(NSString *)log {
    UNMutableNotificationContent *conteudo = [[UNMutableNotificationContent alloc] init];
    conteudo.sound = [UNNotificationSound defaultSound];   // se estiver ligado nos Ajustes do Sistema
    conteudo.title = NSLocalizedString(estado == 1 ? @"fonoteca_register_problems_title"
                                                   : @"fonoteca_register_failed_title",
                                       @"Registo na fonoteca: problemas / falhou");
    conteudo.body = [NSString stringWithFormat:NSLocalizedString(@"fonoteca_register_body", @"%@ — ver %@"),
                     ZPPrimeiroProblemaNoRegisto(log)
                         ?: [[pastas valueForKey:@"lastPathComponent"] componentsJoinedByString:@", "],
                     log.stringByAbbreviatingWithTildeInPath];
    UNNotificationRequest *pedido = [UNNotificationRequest requestWithIdentifier:@"RegistoNaFonoteca"
                                                                         content:conteudo
                                                                         trigger:nil];
    [[UNUserNotificationCenter currentNotificationCenter] addNotificationRequest:pedido withCompletionHandler:nil];
}

#pragma mark - Faixas do Música

// As audições do Música contam pela regra dele (só quando a faixa toca até ao
// fim), não pela dos 5 s: o «fonoteca.py sincronizar-musica» lê as contagens da
// biblioteca do Música e regista na base o que subiu, ligando cada faixa à sua
// música (a versão local, quando é certa) — ver o fonoteca.py. Corre como o
// registar, num processo à parte: ao arrancar, depois de meia em meia hora, e
// pelo menu. Só com o Música aberto: perguntar-lhe abri-lo-ia.
//
// As faixas em dúvida ficam pendentes e escolhem-se na janela das ligações; um
// aviso diz quando há novas.
static const NSTimeInterval ZPEsperaDaPrimeiraSincronizacao = 60.0;
static const NSTimeInterval ZPIntervaloDaSincronizacao = 30 * 60.0;
static NSString *const kZPPendentesAvisadosKey = @"fonotecaPendentesDoMusicaAvisados";
static NSString *const kZPAvisoDasLigacoes = @"LigacoesDoMusica";

- (void)comecarASincronizarComOMusica {
    __weak typeof(self) fraco = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(ZPEsperaDaPrimeiraSincronizacao * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [fraco sincronizarComOMusica];
        [fraco verificarConsistenciaSeForAltura];
        [fraco verificarNoAccurateRip];
    });
    self.relogioDaSincronizacao = [NSTimer scheduledTimerWithTimeInterval:ZPIntervaloDaSincronizacao repeats:YES
                                                                    block:^(NSTimer *t) {
        if (!fraco) { [t invalidate]; return; }
        [fraco sincronizarComOMusica];
        [fraco verificarConsistenciaSeForAltura];
        [fraco verificarNoAccurateRip];
    }];
}

- (IBAction)sincronizarComOMusicaAgora:(id)sender {
    [self sincronizarComOMusica];
}

- (void)sincronizarComOMusica {
    if (self.sincronizacaoTask) return;
    if ([NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.apple.Music"].count == 0) return;
    __weak typeof(self) fraco = self;
    __block __weak NSTask *task = nil;   // fraca: o fim do task guarda este bloco
    task = [self correrNaFonoteca:@[@"sincronizar-musica"] depois:^(int estado) {
        if (fraco.sincronizacaoTask == task) fraco.sincronizacaoTask = nil;
        if (estado == 0) [fraco depoisDaSincronizacao];
        // Acabe como acabar, a janela das ligações deixa de esperar (e relê).
        if (!fraco.sincronizarDepoisDoRegisto) [fraco.ligacoesDoMusica mostrarActualizacao:NO];
    }];
    self.sincronizacaoTask = task;
}

// Corre «fonoteca.py <argumentos>» na raiz das músicas, com a saída no
// sincronizar-musica.log, e chama depois (no thread principal) com o estado de
// saída. nil se não houver base, python ou script, ou se não arrancar.
- (nullable NSTask *)correrNaFonoteca:(NSArray<NSString *> *)argumentos depois:(void (^)(int estado))depois {
    NSString *raiz = [self loadSongsDirectoryPath];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *script = ZPCaminhoDoFonotecaPy();
    if (raiz.length == 0 || ![fm fileExistsAtPath:[raiz stringByAppendingPathComponent:@".fonoteca.sqlite"]] ||
        ![fm isExecutableFileAtPath:ZPPythonDaFonoteca] || ![fm fileExistsAtPath:script]) {
        return nil;
    }

    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:ZPPythonDaFonoteca];
    task.arguments = [@[script] arrayByAddingObjectsFromArray:argumentos];
    task.currentDirectoryURL = [NSURL fileURLWithPath:raiz];
    NSMutableDictionary<NSString *, NSString *> *ambiente = [[NSProcessInfo processInfo].environment mutableCopy];
    ambiente[@"FONOTECA_RAIZ"] = raiz;
    task.environment = ambiente;
    task.standardInput = [NSFileHandle fileHandleWithNullDevice];

    NSString *registo = [[[fm URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject
                          URLByAppendingPathComponent:@"tocaTintas/sincronizar-musica.log"] path];
    NSFileHandle *log = ZPRegistoParaAcrescentar(registo);
    NSString *cabecalho = [NSString stringWithFormat:@"\n=== %@ %@\n",
                           [NSISO8601DateFormatter stringFromDate:[NSDate date] timeZone:[NSTimeZone localTimeZone]
                                                    formatOptions:NSISO8601DateFormatWithInternetDateTime],
                           argumentos.firstObject];
    [log writeData:[cabecalho dataUsingEncoding:NSUTF8StringEncoding]];
    task.standardOutput = log ?: [NSFileHandle fileHandleWithNullDevice];
    task.standardError = log ?: [NSFileHandle fileHandleWithNullDevice];

    task.terminationHandler = ^(NSTask *acabou) {
        [log closeFile];
        dispatch_async(dispatch_get_main_queue(), ^{
            #ifdef DEBUG
            NSLog(@"[Fonoteca] %@ acabou (%d)", argumentos.firstObject, acabou.terminationStatus);
            #endif
            if (depois) depois(acabou.terminationStatus);
        });
    };
    NSError *erro = nil;
    if (![task launchAndReturnError:&erro]) {
        NSLog(@"[Fonoteca] Não consegui correr o %@: %@", argumentos.firstObject, erro.localizedDescription);
        [log closeFile];
        return nil;
    }
    return task;
}

// As pendentes que ficaram: a janela, se estiver aberta, relê-as; se há mais do
// que da última vez que se avisou, avisa-se outra vez. Menos não avisa: são
// escolhas feitas.
- (void)depoisDaSincronizacao {
    [self.ligacoesDoMusica recarregar];
    [self mapearOCatalogo];
    dispatch_async(self.filaDaFonoteca, ^{
        if (![self abrirFonoteca]) return;
        NSNumber *n = ZPFonotecaValor(self.fonoteca, "SELECT COUNT(*) FROM faixas_musica WHERE estado = 'pendente'", nil);
        dispatch_async(dispatch_get_main_queue(), ^{
            NSUserDefaults *pref = [NSUserDefaults standardUserDefaults];
            NSInteger pendentes = n.integerValue, avisados = [pref integerForKey:kZPPendentesAvisadosKey];
            if (pendentes > avisados) [self avisarFaixasPorLigar:pendentes];
            [pref setInteger:pendentes forKey:kZPPendentesAvisadosKey];
        });
    });
}

- (void)avisarFaixasPorLigar:(NSInteger)n {
    UNMutableNotificationContent *conteudo = [[UNMutableNotificationContent alloc] init];
    conteudo.sound = [UNNotificationSound defaultSound];   // se estiver ligado nos Ajustes do Sistema
    conteudo.title = NSLocalizedString(@"music_links_notify_title", @"Faixas do Música por ligar");
    conteudo.body = [NSString stringWithFormat:NSLocalizedString(@"music_links_notify_body", @"%ld faixas esperam por uma escolha."),
                     (long)n];
    UNNotificationRequest *pedido = [UNNotificationRequest requestWithIdentifier:kZPAvisoDasLigacoes
                                                                         content:conteudo
                                                                         trigger:nil];
    [[UNUserNotificationCenter currentNotificationCenter] addNotificationRequest:pedido withCompletionHandler:nil];
}

#pragma mark - Consistência da fonoteca

// O «fonoteca.py consistencia» procura o que ficou entre duas contas: ficheiros
// que a base não tem, faixas do Música por juntar à versão local do seu álbum.
// Só lê. Corre uma vez por dia, pendurado
// no relógio da sincronização (mas com o Música fechado também), com a saída
// no sincronizar-musica.log; avisa só quando encontra alguma coisa.
static const NSTimeInterval ZPIntervaloDaConsistencia = 20 * 3600.0;
static NSString *const kZPConsistenciaEmKey = @"fonotecaConsistenciaEm";

- (void)verificarConsistenciaSeForAltura {
    if (self.consistenciaTask) return;
    NSDate *ultima = [[NSUserDefaults standardUserDefaults] objectForKey:kZPConsistenciaEmKey];
    if ([ultima isKindOfClass:[NSDate class]] && -ultima.timeIntervalSinceNow < ZPIntervaloDaConsistencia) return;
    __weak typeof(self) fraco = self;
    __block __weak NSTask *task = nil;   // fraca: o fim do task guarda este bloco
    task = [self correrNaFonoteca:@[@"consistencia"] depois:^(int estado) {
        if (fraco.consistenciaTask == task) fraco.consistenciaTask = nil;
        [[NSUserDefaults standardUserDefaults] setObject:[NSDate date] forKey:kZPConsistenciaEmKey];
        if (estado == 1) [fraco avisarFaltaDeConsistencia];
    }];
    self.consistenciaTask = task;
}

- (void)avisarFaltaDeConsistencia {
    NSString *log = [[[[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory
                                                             inDomains:NSUserDomainMask].firstObject
                      URLByAppendingPathComponent:@"tocaTintas/sincronizar-musica.log"] path];
    UNMutableNotificationContent *conteudo = [[UNMutableNotificationContent alloc] init];
    conteudo.sound = [UNNotificationSound defaultSound];   // se estiver ligado nos Ajustes do Sistema
    conteudo.title = NSLocalizedString(@"fonoteca_consistency_title", @"Fonoteca: contas por acertar");
    conteudo.body = [NSString stringWithFormat:NSLocalizedString(@"fonoteca_register_body", @"%@ — ver %@"),
                     ZPPrimeiroProblemaNoRegisto(log) ?: @"fonoteca.py consistencia",
                     log.stringByAbbreviatingWithTildeInPath];
    UNNotificationRequest *pedido = [UNNotificationRequest requestWithIdentifier:@"ConsistenciaDaFonoteca"
                                                                         content:conteudo
                                                                         trigger:nil];
    [[UNUserNotificationCenter currentNotificationCenter] addNotificationRequest:pedido withCompletionHandler:nil];
}

#pragma mark - Verificação da fonoteca pelo AccurateRip e pelo CTDB

// Em cada volta do relógio da sincronização (com o Música aberto ou não), até
// cinco pastas da fonoteca ainda por verificar passam pelo AccurateRip e pelo
// CTDB (ZPVerificarNoAccurateRip): uns 3 s cada, só a ler os FLAC. O resultado
// fica na tabela accuraterip da base, uma linha por ficheiro, pelo MD5 do
// áudio (o mesmo de ficheiros.md5_audio): a pasta pode mudar de nome sem se
// perder. Só o tocaTintas escreve nela, e cria-a se não existir; as colunas
// do CTDB (estado_ctdb, confianca_ctdb, desde 2026-12-12) acrescenta-as se
// faltarem, e as linhas de antes, sem elas, voltam a verificar-se. Um disco
// que uma das bases ainda não tem volta a tentar-se ao fim de 60 dias, um que
// não coincide com nenhuma ao fim de 180; os outros não voltam (um ficheiro
// mudado tem outro MD5 e entra de novo). Cada volta acrescenta ao
// accuraterip.log; avisa só quando umas faixas de um disco coincidem e outras
// não coincidem com nenhuma das bases, o que aponta para uma extracção
// estragada. Uma pasta sem resposta (o MusicBrainz em baixo, por exemplo) fica
// para a volta seguinte e não conta para as cinco: passa-se às outras, que
// podem não precisar desse servidor. Até 2026-12-31 a volta acabava ali e a
// seguinte começava pela mesma pasta, e nenhuma das outras se verificava.
static const NSInteger ZPPastasPorVoltaNoAccurateRip = 5;

- (void)verificarNoAccurateRip {
    if (self.aVerificarNoAccurateRip || !self.filaDaFonoteca) return;
    self.aVerificarNoAccurateRip = YES;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSMutableArray<NSString *> *pastas = [NSMutableArray array];
        dispatch_sync(self.filaDaFonoteca, ^{
            if (![self abrirFonoteca]) return;
            sqlite3 *db = self.fonoteca;
            ZPFonotecaExecutar(db, "CREATE TABLE IF NOT EXISTS accuraterip ("
                                   " md5_audio     TEXT PRIMARY KEY,"   // o de ficheiros.md5_audio
                                   " cddb          TEXT,"
                                   " toc           TEXT,"               // os deslocamentos e o fim, como em discos.toc
                                   " faixa         INTEGER,"
                                   " estado        TEXT NOT NULL,"      // coincide, nao-coincide, silencio, sem-disco, sem-toc…
                                   " desvio        INTEGER,"            // em amostras, o do disco todo
                                   " confianca_v1  INTEGER,"
                                   " confianca_v2  INTEGER,"
                                   " verificado_em TEXT NOT NULL,"
                                   " estado_ctdb   TEXT,"               // coincide, nao-coincide, silencio, sem-disco (e os do AccurateRip sem TOC)
                                   " confianca_ctdb INTEGER)", nil);
            sqlite3_stmt *st = NULL;
            if (ZPFonotecaPreparar(db, "SELECT DISTINCT rtrim(f.caminho, replace(f.caminho, '/', '')) AS pasta FROM ficheiros f"
                                       " WHERE f.caminho IS NOT NULL AND f.formato = 'flac' AND NOT EXISTS ("
                                       "  SELECT 1 FROM accuraterip a WHERE a.md5_audio = f.md5_audio"
                                       // sem o CTDB: verificada antes de ele entrar (e as gravações do Música, «nao-cd» até 2026-12-12)
                                       "   AND NOT (a.estado_ctdb IS NULL AND a.estado IN ('coincide', 'nao-coincide', 'silencio', 'sem-disco', 'nao-cd'))"
                                       // «sem-toc» e «sem-cddb» de antes de se irem buscar os TOC às durações (2026-12-31): uma vez; os de agora trazem «sem-disco»
                                       "   AND NOT (a.estado IN ('sem-toc', 'sem-cddb') AND a.estado_ctdb IS NOT 'sem-disco')"
                                       "   AND NOT ('sem-disco' IN (a.estado, a.estado_ctdb) AND a.estado_ctdb IS NOT 'coincide' AND a.estado IS NOT 'coincide'"
                                       "            AND a.verificado_em < strftime('%Y-%m-%dT%H:%M:%SZ', 'now', '-60 days'))"
                                       "   AND NOT (a.estado IN ('nao-coincide', 'sem-disco') AND a.estado_ctdb IN ('nao-coincide', 'sem-disco')"
                                       "            AND 'nao-coincide' IN (a.estado, a.estado_ctdb)"
                                       "            AND a.verificado_em < strftime('%Y-%m-%dT%H:%M:%SZ', 'now', '-180 days')))"
                                       " ORDER BY pasta", @[], &st)) {
                while (sqlite3_step(st) == SQLITE_ROW) {
                    const char *t = (const char *)sqlite3_column_text(st, 0);
                    if (t) [pastas addObject:@(t)];
                }
            }
            sqlite3_finalize(st);
        });
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *caminhoDoLog = [[[fm URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject
                                   URLByAppendingPathComponent:@"tocaTintas/accuraterip.log"] path];
        NSMutableArray<NSString *> *log = [NSMutableArray array];
        NSMutableArray<NSString *> *parciais = [NSMutableArray array];
        NSInteger verificadas = 0;
        for (NSString *pasta in pastas) {
            if (verificadas >= ZPPastasPorVoltaNoAccurateRip) break;
            NSMutableArray<NSURL *> *flacs = [NSMutableArray array];
            for (NSURL *u in [fm contentsOfDirectoryAtURL:[NSURL fileURLWithPath:pasta isDirectory:YES]
                               includingPropertiesForKeys:nil options:NSDirectoryEnumerationSkipsHiddenFiles error:NULL]) {
                if ([u.pathExtension.lowercaseString isEqualToString:@"flac"]) [flacs addObject:u];
            }
            if (!flacs.count) continue;   // o disco está a dormir ou a pasta mudou: fica para depois
            NSArray<NSString *> *resumos = nil;
            BOOL respondeu = YES;
            NSArray<NSDictionary *> *resultado = ZPVerificarNoAccurateRip(flacs, &resumos, &respondeu);
            [log addObjectsFromArray:resumos];
            for (NSString *l in resumos) if ([l hasPrefix:@"❗"]) [parciais addObject:l];
            dispatch_sync(self.filaDaFonoteca, ^{
                if (![self abrirFonoteca]) return;
                sqlite3 *db = self.fonoteca;
                if (!ZPFonotecaExecutar(db, "BEGIN IMMEDIATE", nil)) return;
                id nulo = [NSNull null];
                for (NSDictionary *r in resultado) {
                    ZPFonotecaExecutar(db, "INSERT OR REPLACE INTO accuraterip (md5_audio, cddb, toc, faixa, estado, desvio,"
                                           " confianca_v1, confianca_v2, estado_ctdb, confianca_ctdb, verificado_em)"
                                           " VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, strftime('%Y-%m-%dT%H:%M:%SZ', 'now'))",
                                       @[r[@"md5"], r[@"cddb"] ?: nulo, r[@"toc"] ?: nulo, r[@"faixa"] ?: nulo, r[@"estado"],
                                         r[@"desvio"] ?: nulo, r[@"v1"] ?: nulo, r[@"v2"] ?: nulo,
                                         r[@"estadoCTDB"] ?: nulo, r[@"ctdb"] ?: nulo]);
                }
                // O que a base tem nesta pasta e não veio no resultado (um MD5 que
                // já não é o do ficheiro, um FLAC que não se abriu) não volta a
                // escolher a pasta em todas as voltas: fica «sem-resultado».
                if (respondeu) {
                    ZPFonotecaExecutar(db, "INSERT OR IGNORE INTO accuraterip (md5_audio, estado, verificado_em)"
                                           " SELECT md5_audio, 'sem-resultado', strftime('%Y-%m-%dT%H:%M:%SZ', 'now') FROM ficheiros"
                                           " WHERE formato = 'flac' AND substr(caminho, 1, length(?1)) = ?1"
                                           " AND instr(substr(caminho, length(?1) + 1), '/') = 0", @[pasta]);
                }
                ZPFonotecaExecutar(db, "COMMIT", nil);
            });
            if (respondeu) ++verificadas;
        }
        if (log.count) {
            NSFileHandle *f = ZPRegistoParaAcrescentar(caminhoDoLog);
            NSString *texto = [NSString stringWithFormat:@"\n=== %@\n%@\n",
                               [NSISO8601DateFormatter stringFromDate:[NSDate date] timeZone:[NSTimeZone localTimeZone]
                                                        formatOptions:NSISO8601DateFormatWithInternetDateTime],
                               [log componentsJoinedByString:@"\n"]];
            [f writeData:[texto dataUsingEncoding:NSUTF8StringEncoding]];
            [f closeFile];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self.aVerificarNoAccurateRip = NO;
            for (NSString *l in parciais) [self avisarExtraccaoPorConfirmar:l log:caminhoDoLog];
        });
    });
}

- (void)avisarExtraccaoPorConfirmar:(NSString *)linha log:(NSString *)log {
    NSString *raiz = [[self loadSongsDirectoryPath] stringByAppendingString:@"/"];
    NSString *texto = [[linha stringByReplacingOccurrencesOfString:@"❗ " withString:@""]
                       stringByReplacingOccurrencesOfString:raiz withString:@""];
    UNMutableNotificationContent *conteudo = [[UNMutableNotificationContent alloc] init];
    conteudo.sound = [UNNotificationSound defaultSound];   // se estiver ligado nos Ajustes do Sistema
    conteudo.title = NSLocalizedString(@"accuraterip_partial_title", @"AccurateRip: extracção por confirmar");
    conteudo.body = [NSString stringWithFormat:NSLocalizedString(@"fonoteca_register_body", @"%@ — ver %@"),
                     texto, log.stringByAbbreviatingWithTildeInPath];
    UNNotificationRequest *pedido = [UNNotificationRequest requestWithIdentifier:[@"AccurateRip " stringByAppendingString:texto]
                                                                         content:conteudo
                                                                         trigger:nil];
    [[UNUserNotificationCenter currentNotificationCenter] addNotificationRequest:pedido withCompletionHandler:nil];
}

- (IBAction)abrirLigacoesDoMusica:(id)sender {
    NSString *base = [[self loadSongsDirectoryPath] stringByAppendingPathComponent:@".fonoteca.sqlite"];
    if (![[NSFileManager defaultManager] fileExistsAtPath:base]) { NSBeep(); return; }
    if (!self.ligacoesDoMusica) {
        self.ligacoesDoMusica = [[ZPLigacoesDoMusicaWindowController alloc] initComBase:base];
    } else {
        [self.ligacoesDoMusica recarregar];
    }
    [self.ligacoesDoMusica showWindow:self];
    [self.ligacoesDoMusica.window makeKeyAndOrderFront:self];
    [NSApp activate];
    [self sincronizarParaAsLigacoes];
}

// Ao abrir a janela das ligações, sincroniza-se logo: as candidatas das
// pendentes são as da última sincronização, e o que entretanto se registou não
// está lá. Em 2026-11-15, o Marceneiro gravado foi aprovado e aberto a seguir
// a um sincronizar, e as 7 faixas da biblioteca que eram dele ficaram
// pendentes, sem ele entre as candidatas, até ao ciclo seguinte. Com um registo
// a correr, espera-se por ele. Sem o Música aberto não há sincronização, e a
// janela fica com o que a base tem.
- (void)sincronizarParaAsLigacoes {
    if (self.registoTask || self.caminhosPorRegistar.count > 0) {
        self.sincronizarDepoisDoRegisto = YES;
        [self.ligacoesDoMusica mostrarActualizacao:YES];
        // Um registo que não chegue a correr (sem python, sem base) deixava a
        // janela à espera para sempre: ao fim de dois minutos sem registo a
        // correr, sincroniza-se na mesma.
        __weak typeof(self) fraco = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(120 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (!fraco.sincronizarDepoisDoRegisto || fraco.registoTask) return;
            fraco.sincronizarDepoisDoRegisto = NO;
            [fraco sincronizarParaAsLigacoes];
        });
        return;
    }
    [self sincronizarComOMusica];
    [self.ligacoesDoMusica mostrarActualizacao:self.sincronizacaoTask != nil];
}

// Com o tocaTintas à frente, o macOS não mostra os avisos dele: só os põe no
// Centro de Notificações, a não ser que se peça aqui. Pede-se para todos, a faixa
// a tocar incluída.
- (void)userNotificationCenter:(UNUserNotificationCenter *)centro
       willPresentNotification:(UNNotification *)aviso
         withCompletionHandler:(void (^)(UNNotificationPresentationOptions))mostrar {
    // O som decide-se nos Ajustes do Sistema (Notificações › tocaTintas).
    mostrar(UNNotificationPresentationOptionBanner | UNNotificationPresentationOptionList |
            UNNotificationPresentationOptionSound);
}

// O aviso das ligações abre a janela delas, o da gravação processada mostra
// os FLAC no Finder, e o de um ficheiro danificado mostra-o a ele; os outros (a faixa a tocar, o fim de uma gravação) trazem
// o tocaTintas para a frente, como antes de haver delegado.
- (void)userNotificationCenter:(UNUserNotificationCenter *)centro
didReceiveNotificationResponse:(UNNotificationResponse *)resposta
         withCompletionHandler:(void (^)(void))acabar {
    if ([resposta.notification.request.identifier isEqualToString:kZPAvisoDasLigacoes]) {
        [self abrirLigacoesDoMusica:nil];
    } else if ([resposta.notification.request.identifier isEqualToString:@"GravacaoProcessada"]) {
        NSString *pasta = resposta.notification.request.content.userInfo[@"pasta"];
        if (pasta) [[NSWorkspace sharedWorkspace] selectFile:nil inFileViewerRootedAtPath:pasta];
    } else if ([resposta.notification.request.identifier hasPrefix:@"FicheiroDanificado:"]) {
        NSString *ficheiro = resposta.notification.request.content.userInfo[@"ficheiro"];
        if (ficheiro) [[NSWorkspace sharedWorkspace] selectFile:ficheiro inFileViewerRootedAtPath:@""];
    }
    acabar();
}

// Optimized method to load audio files with correct sorting
- (void)loadAudioFiles {
    // Check if we are in playlist mode
    if (self.isPlaylistModeActive) {
        // If a playlist is loaded, do not reload audio files from the directory
        return;
    }

    // Load the directory path from user defaults or use a default path
    NSString *directoryPath = [self loadSongsDirectoryPath];
    NSURL *directoryURL = [NSURL fileURLWithPath:directoryPath];
    NSFileManager *fileManager = [NSFileManager defaultManager];

    // Get the attributes of the directory to check for changes
    NSError *attributesError = nil;
    NSDictionary *attributes = [fileManager attributesOfItemAtPath:directoryPath error:&attributesError];
    if (attributesError) {
        #ifdef DEBUG
        NSLog(@"Error accessing directory attributes: %@", attributesError.localizedDescription);
        #endif
        return;
    }
    NSDate *modificationDate = attributes[NSFileModificationDate];

    // Só se pode confiar na cache quando todas estas condições se verificam:
    //   - já houve uma leitura completa nesta sessão (a cache lida do disco pode
    //     estar desactualizada em relação a alterações feitas com a app fechada);
    //   - o FSEvents está activo, ou seja, teríamos sido avisados de alterações em
    //     qualquer subpasta — o mtime da raiz sozinho não as detecta;
    //   - não há nenhuma alteração por processar;
    //   - o mtime da raiz continua igual.
    BOOL canTrustCache = self.cachedAudioFiles &&
                         self.hasCompletedInitialScan &&
                         self.directoryEventStream != NULL &&
                         !self.audioLibraryNeedsReload &&
                         [self.directoryModificationDate isEqualToDate:modificationDate];

    if (canTrustCache) {
        self.audioFiles = self.cachedAudioFiles;
        return;
    }

    // Update the cached modification date
    self.directoryModificationDate = modificationDate;
    self.audioLibraryNeedsReload = NO;

    // Define the keys to prefetch
    NSArray<NSURLResourceKey> *keys = @[NSURLIsRegularFileKey, NSURLNameKey, NSURLPathKey];

    // Enumerate through the directory to find audio files
    NSDirectoryEnumerator<NSURL *> *enumerator = [fileManager enumeratorAtURL:directoryURL
                                                   includingPropertiesForKeys:keys
                                                                      options:NSDirectoryEnumerationSkipsHiddenFiles
                                                                 errorHandler:^BOOL(NSURL *url, NSError *error) {
        #ifdef DEBUG
        NSLog(@"Error loading file: %@", error.localizedDescription);
        #endif
        return YES; // Continue enumerating
    }];

    NSMutableArray<NSURL *> *foundAudioFiles = [NSMutableArray array];
    NSSet<NSString *> *allowedExtensions = ZPSupportedAudioExtensions();

    // Filter and collect audio files
    for (NSURL *fileURL in enumerator) {
        NSDictionary *resourceValues = [fileURL resourceValuesForKeys:keys error:nil];

        // Skip if it's not a regular file
        if (![resourceValues[NSURLIsRegularFileKey] boolValue]) {
            continue;
        }

        NSString *extension = fileURL.pathExtension.lowercaseString;

        // Exclude .m4p files and include supported audio formats
        if (![extension isEqualToString:@"m4p"] && [allowedExtensions containsObject:extension]) {
            [foundAudioFiles addObject:fileURL];
        }
    }

    // Ordenar por artista, álbum, número de CD e nome da faixa. As chaves são
    // calculadas uma única vez por ficheiro: dentro do comparador custavam dois
    // -pathComponents e duas extracções de número de CD por comparação, ou seja
    // O(n log n) alocações. Com alguns milhares de faixas isso são segundos de
    // thread principal bloqueada de cada vez que o FSEvents pede uma releitura —
    // e é durante esses segundos que o histograma fica parado.
    NSInteger baseIndex = directoryURL.pathComponents.count;
    NSMutableArray<NSArray *> *decoratedFiles = [NSMutableArray arrayWithCapacity:foundAudioFiles.count];
    for (NSURL *fileURL in foundAudioFiles) {
        NSArray<NSString *> *components = fileURL.pathComponents;
        NSString *artist = (components.count > baseIndex)     ? components[baseIndex]     : @"";
        NSString *album  = (components.count > baseIndex + 1) ? components[baseIndex + 1] : @"";
        NSString *cdDir  = (components.count > baseIndex + 2) ? components[baseIndex + 2] : @"";
        [decoratedFiles addObject:@[fileURL,
                                    artist,
                                    album,
                                    [self extractCDNumberFromString:cdDir],
                                    fileURL.lastPathComponent]];
    }

    [decoratedFiles sortUsingComparator:^NSComparisonResult(NSArray *entry1, NSArray *entry2) {
        NSComparisonResult artistComparison = [entry1[1] compare:entry2[1] options:NSCaseInsensitiveSearch];
        if (artistComparison != NSOrderedSame) {
            return artistComparison;
        }

        NSComparisonResult albumComparison = [entry1[2] compare:entry2[2] options:NSCaseInsensitiveSearch];
        if (albumComparison != NSOrderedSame) {
            return albumComparison;
        }

        NSComparisonResult cdComparison = [entry1[3] compare:entry2[3] options:NSNumericSearch];
        if (cdComparison != NSOrderedSame) {
            return cdComparison;
        }

        return [entry1[4] compare:entry2[4] options:NSCaseInsensitiveSearch | NSNumericSearch];
    }];

    NSMutableArray<NSURL *> *sortedFiles = [NSMutableArray arrayWithCapacity:decoratedFiles.count];
    for (NSArray *entry in decoratedFiles) {
        [sortedFiles addObject:entry[0]];
    }
    NSArray<NSURL *> *sortedAudioFiles = sortedFiles;

    // Preserve the current track URL
    NSURL *currentTrackURL = nil;
    if (self.currentTrackIndex >= 0) {
        if (self.isShuffleModeActive && self.shuffledTracks.count > self.currentTrackIndex) {
            currentTrackURL = self.shuffledTracks[self.currentTrackIndex];
        } else if (self.audioFiles.count > self.currentTrackIndex) {
            currentTrackURL = self.audioFiles[self.currentTrackIndex];
        }
    }

    // Guardar sempre a cache, mesmo quando a lista não mudou: assim a data gravada
    // em disco acompanha a da pasta e não fica a divergir da que está em memória.
    BOOL fileListChanged = ![self.cachedAudioFiles isEqualToArray:sortedAudioFiles];
    self.cachedAudioFiles = sortedAudioFiles;
    self.audioFiles = sortedAudioFiles;
    self.hasCompletedInitialScan = YES;
    [self saveAudioFilesCache];

    // Refresh the UI only if there are changes
    if (fileListChanged) {
        // Recreate shuffled tracks if shuffle mode is active
        if (self.isShuffleModeActive) {
            [self initializeShuffledTrackList]; // Ensure this method is up to date
        }

        // Update the current track index
        BOOL currentTrackExists = NO;
        if (currentTrackURL) {
            NSString *currentTrackPath = [currentTrackURL.path stringByStandardizingPath];
            NSArray<NSURL *> *searchArray = self.isShuffleModeActive ? self.shuffledTracks : self.audioFiles;
            NSUInteger newIndex = NSNotFound;

            for (NSUInteger i = 0; i < searchArray.count; i++) {
                NSURL *trackURL = searchArray[i];
                NSString *trackPath = [trackURL.path stringByStandardizingPath];
                if ([currentTrackPath isEqualToString:trackPath]) {
                    newIndex = i;
                    break;
                }
            }

            if (newIndex != NSNotFound) {
                self.currentTrackIndex = newIndex;
                currentTrackExists = YES;
            } else {
                // Current track is no longer in the list
                self.currentTrackIndex = 0; // Start from the first song
                currentTrackExists = NO;
            }
        } else {
            // No current track, reset index to 0
            self.currentTrackIndex = 0;
        }

        #ifdef DEBUG
        NSLog(@"Loaded %lu audio files from directory: %@", (unsigned long)self.audioFiles.count, directoryPath);
        #endif

        // Refresh the combo box and update selection
        dispatch_async(dispatch_get_main_queue(), ^{
            [self createComboBox];
            [self carregarCodecsDaFonoteca];

            if (currentTrackExists) {
                [self.songComboBox selectItemAtIndex:[self comboBoxIndexForCurrentTrack]];
            } else {
                [self.songComboBox selectItemAtIndex:0]; // Select placeholder
                // Stop playback since the current track was removed
                //[self stopAudio];
            }

            // A biblioteca mudou: a faixa que estava adiantada pode já não ser a
            // vizinha da actual, ou pode nem existir. Se continuar a ser, o
            // pedido não faz nada e a leitura já feita aproveita-se.
            [self prefetchNextTrack];
        });
    }
}

// Helper method to extract CD number from directory name
- (NSString *)extractCDNumberFromString:(NSString *)cdString {
    if (cdString.length == 0) {
        // No CD directory, assign a CD number of "0" to sort these tracks first
        return @"0";
    }

    // Compilar a expressão uma única vez: este método é chamado uma vez por pasta
    // de CD durante a leitura da biblioteca, e compilar a regex de cada vez era
    // uma das partes mais caras da releitura.
    static NSRegularExpression *regex = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        regex = [NSRegularExpression regularExpressionWithPattern:@"^CD\\s*(\\d+)$" options:NSRegularExpressionCaseInsensitive error:nil];
    });
    NSTextCheckingResult *match = [regex firstMatchInString:cdString options:0 range:NSMakeRange(0, cdString.length)];

    if (match && match.numberOfRanges >= 2) {
        NSRange numberRange = [match rangeAtIndex:1];
        NSString *numberString = [cdString substringWithRange:numberRange];
        return numberString;
    }
    // If no CD number is found, assign a high number to sort such directories last
    return @"999";
}

// Existing method for WavPack playback
- (void)handleWavPackPlayback:(NSURL *)trackURL {
    // Clear any previous Now Playing notifications
    [[UNUserNotificationCenter currentNotificationCenter] removePendingNotificationRequestsWithIdentifiers:@[@"NowPlaying"]];

    // O ganho ANTES de tocar, e não depois. O tap multiplica as amostras à
    // cabeça da cadeia, portanto tudo o que passe por lá antes de isto correr
    // sai com o ganho da faixa anterior — ver «ReplayGain adiantado». Vai à
    // frente do -takePrefetchedDataForTrack:, que esvazia a ranhura de onde este
    // ganho vem.
    [self primeReplayGainForTrack:trackURL];

    #ifdef DEBUG
    NSLog(@"Playing WAVPack file using AudioQueue and libwavpack.");
    #endif
    
    // Invalidate the previous progress update timer
    if (self.progressUpdateTimer) {
        [self.progressUpdateTimer invalidate];
        self.progressUpdateTimer = nil;
    }

    // Dispose of any existing audio queue before starting a new track
    if (playbackState.audioQueue) {
        AudioQueueDispose(playbackState.audioQueue, true);  // Dispose the previous queue
        playbackState.audioQueue = NULL;
    }

    // Clear current metadata before handling WAVPack metadata
    dispatch_async(dispatch_get_main_queue(), ^{
        [self.artistLabel setStringValue:@""];
        [self.albumLabel setStringValue:@""];
        [self.titleLabel setStringValue:@""];
    });

    // Extract metadata and update UI elements
    [self extractAndDisplayMetadataForWavPack:trackURL];
    [self playWavPack:trackURL];  // Start WavPack playback

    // Extract metadata for notification
    // Create a dispatch block for getting the artist, album, and title
    dispatch_block_t retrieveTrackInfo = ^{
        NSString *artist = self.artistLabel.stringValue;
        NSString *album = self.albumLabel.stringValue;
        NSString *title = self.titleLabel.stringValue;
        
        // Process the retrieved values as needed
        #ifdef DEBUG
        NSLog(@"Artist: %@, Album: %@, Title: %@", artist, album, title);
        #endif
        
        // Trigger the Now Playing notification with the retrieved values
        [self triggerNowPlayingNotificationWithTitle:title artist:artist album:album];
    };

    // Dispatch the block to the main thread to access the UI elements and trigger the notification
    dispatch_async(dispatch_get_main_queue(), retrieveTrackInfo);
}

- (void)handleFlacPlayback:(NSURL *)trackURL {
    #ifdef DEBUG
    NSLog(@"Playing FLAC file using AVAudioPlayer.");
    #endif

    // O ganho ANTES de tocar, e não depois. O tap multiplica as amostras à
    // cabeça da cadeia, portanto tudo o que passe por lá antes de isto correr
    // sai com o ganho da faixa anterior — ver «ReplayGain adiantado». Vai à
    // frente do -takePrefetchedDataForTrack:, que esvazia a ranhura de onde este
    // ganho vem.
    [self primeReplayGainForTrack:trackURL];

    // Aqui também não se apaga nada — ver a nota em
    // -audioPlayerDidFinishPlaying:. Este era o segundo apagão da mesma
    // transição: um ao acabar a faixa, outro ao começar a seguinte.


    // Invalidate the previous progress update timer
    if (self.progressUpdateTimer) {
        [self.progressUpdateTimer invalidate];
        self.progressUpdateTimer = nil;
    }
    
    // Dispose of any existing audio queue before starting a new track
    if (playbackState.audioQueue) {
        AudioQueueDispose(playbackState.audioQueue, true);  // Dispose the previous queue
        playbackState.audioQueue = NULL;
    }
    
    // Initialize the audio player with the FLAC file, using prefetched data if available
    NSError *error = nil;
    NSData *dataToUse = [self takePrefetchedDataForTrack:trackURL];

    // Com a saída em Bluetooth (AirPods), o leitor que deixa o macOS
    // espacializar o estéreo — ver ZPLeitorEspacial.h. Escolhe-se aqui, no
    // início de cada faixa; se a saída mudar a meio dela, quem troca de
    // leitor é o -acertarMotorASaida.
    Class leitor = ZPSaidaEBluetooth() ? [ZPLeitorEspacial class] : [AVAudioPlayer class];
    if (dataToUse) {
        // Com o tipo pela extensão: sem ele, o formato adivinha-se pelos
        // primeiros bytes, e um MP3 com lixo depois da etiqueta não arrancava
        // (ver ZPTipoDoFicheiroDeAudio). Pelo endereço não é preciso: aí vale
        // a extensão.
        self.audioPlayer = [[leitor alloc] initWithData:dataToUse
                                           fileTypeHint:ZPTipoDoFicheiroDeAudio(trackURL.pathExtension)
                                                  error:&error];
    } else {
        self.audioPlayer = [[leitor alloc] initWithContentsOfURL:trackURL error:&error];
    }

    if (error) {
        #ifdef DEBUG
        NSLog(@"Error initializing audio player: %@", error.localizedDescription);
        #endif
        return;
    }

    // Set the delegate to self to handle playback completion
    self.audioPlayer.delegate = self;

    // Procura de silêncios longos nesta faixa
    [self beginSilenceAnalysisForTrack:trackURL];

    // Start playback
    [self.audioPlayer play];

    // Define a block for starting progress bar updates
    dispatch_block_t startProgressBarUpdatesBlock = ^{
        [self startProgressBarUpdates];
    };
    // Dispatch to the main queue
    dispatch_async(dispatch_get_main_queue(), startProgressBarUpdatesBlock);

    // Define a block for extracting and displaying metadata using libFLAC
    dispatch_block_t extractMetadataBlock = ^{
        [self extractAndDisplayFlacMetadataWithLibFLAC:trackURL];
    };
    // Dispatch to the main queue
    dispatch_async(dispatch_get_main_queue(), extractMetadataBlock);

}

// Standard audio formats (MP3, WAV, etc.) playback and metadata handling
- (void)handleStandardAudioPlayback:(NSURL *)trackURL {
    if (ZPPidDaLinha(trackURL)) {
        [self tocarLinhaDoMusica:trackURL];
        return;
    }
    NSError *error = nil;

    // O ganho ANTES de tocar, e não depois. O tap multiplica as amostras à
    // cabeça da cadeia, portanto tudo o que passe por lá antes de isto correr
    // sai com o ganho da faixa anterior — ver «ReplayGain adiantado». Vai à
    // frente do -takePrefetchedDataForTrack:, que esvazia a ranhura de onde este
    // ganho vem.
    [self primeReplayGainForTrack:trackURL];

    NSData *dataToUse = [self takePrefetchedDataForTrack:trackURL];

    // Com a saída em Bluetooth (AirPods), o leitor que deixa o macOS
    // espacializar o estéreo — ver ZPLeitorEspacial.h. Escolhe-se aqui, no
    // início de cada faixa; se a saída mudar a meio dela, quem troca de
    // leitor é o -acertarMotorASaida.
    Class leitor = ZPSaidaEBluetooth() ? [ZPLeitorEspacial class] : [AVAudioPlayer class];
    if (dataToUse) {
        // Com o tipo pela extensão: sem ele, o formato adivinha-se pelos
        // primeiros bytes, e um MP3 com lixo depois da etiqueta não arrancava
        // (ver ZPTipoDoFicheiroDeAudio). Pelo endereço não é preciso: aí vale
        // a extensão.
        self.audioPlayer = [[leitor alloc] initWithData:dataToUse
                                           fileTypeHint:ZPTipoDoFicheiroDeAudio(trackURL.pathExtension)
                                                  error:&error];
    } else {
        self.audioPlayer = [[leitor alloc] initWithContentsOfURL:trackURL error:&error];
    }
    [self verificarFicheiroDanificado:trackURL dados:dataToUse tocou:(error == nil)];
    if (error) {
        #ifdef DEBUG
        NSLog(@"Error initializing audio player: %@", error.localizedDescription);
        #endif
        return;
    }

    self.audioPlayer.delegate = self;  // Ensure delegate is set

    // Procura de silêncios longos nesta faixa
    [self beginSilenceAnalysisForTrack:trackURL];

    [self.audioPlayer play];
    #ifdef DEBUG
    NSLog(@"Playing track: %@", trackURL.lastPathComponent);
    #endif
    [self startProgressBarUpdates];  // Update progress bar
    [self extractAndDisplayMetadataFromURL:trackURL];  // Extract and display metadata

    // Aqui estavam quatro zeros. Punham os campos a zero DEPOIS de a extracção
    // os ter lido, deixando o streamer com o ganho certo e o ZPPrincipal com
    // zero — e o primeiro push que viesse por outra via (mudar a política de
    // normalização nas preferências, ver -setupBs2bHeadphoneMonitoring) mandava
    // 0 dB e a normalização desta faixa desaparecia sem aviso. Quem repõe os
    // valores de raiz em cada faixa é agora o -primeReplayGainForTrack:, lá em
    // cima, e esse empurra o que repõe.
}

#pragma mark - Ficheiros danificados

static NSString *const kZPFicheirosDanificadosAvisados = @"ficheirosDanificadosAvisados";

// Um MP3 ou um M4A cujo formato só se reconhece pela extensão — lixo entre a
// etiqueta ID3 e o primeiro quadro (2026-12-24, Rabbit in the Moon), contentor
// torto — toca, graças ao tipo declarado (ver ZPTipoDoFicheiroDeAudio), mas
// fica um aviso, com o roteiro que o arranja. Também avisa de uma faixa que não
// se conseguiu tocar de todo. Lê só o princípio do ficheiro (mapeado, se não
// vier adiantado), fora do thread principal; num CD não se verifica.
- (void)verificarFicheiroDanificado:(NSURL *)faixa dados:(NSData *)dados tocou:(BOOL)tocou {
    NSString *ext = faixa.pathExtension.lowercaseString;
    NSString *roteiro = [ext isEqualToString:@"mp3"] ? @"limpar_mp3.sh"
                      : [ext isEqualToString:@"m4a"] ? @"limpar_m4a.sh" : nil;
    if (!faixa.isFileURL || (tocou && !roteiro)) return;
    if (self.cdVolumeURL && [faixa.path hasPrefix:self.cdVolumeURL.path]) return;
    __weak typeof(self) fraco = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        BOOL danificado = !tocou;
        if (!danificado) {
            NSData *d = dados ?: [NSData dataWithContentsOfURL:faixa options:NSDataReadingMappedIfSafe error:NULL];
            danificado = d && !ZPFormatoReconheceSeSemTipo(d);
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            [fraco avisarFicheiroDanificado:faixa roteiro:roteiro tocou:tocou danificado:danificado];
        });
    });
}

// Um aviso por ficheiro: os caminhos avisados ficam nas preferências e saem de
// lá quando o ficheiro volta a estar bem (os roteiros mantêm a data, por isso
// conta o caminho e não a data).
- (void)avisarFicheiroDanificado:(NSURL *)faixa roteiro:(NSString *)roteiro tocou:(BOOL)tocou danificado:(BOOL)danificado {
    NSUserDefaults *pref = [NSUserDefaults standardUserDefaults];
    NSMutableArray<NSString *> *avisados = [([pref stringArrayForKey:kZPFicheirosDanificadosAvisados] ?: @[]) mutableCopy];
    NSString *caminho = faixa.path;
    if (!danificado) {
        if ([avisados containsObject:caminho]) {
            [avisados removeObject:caminho];
            [pref setObject:avisados forKey:kZPFicheirosDanificadosAvisados];
        }
        return;
    }
    if ([avisados containsObject:caminho]) return;
    [avisados addObject:caminho];
    [pref setObject:avisados forKey:kZPFicheirosDanificadosAvisados];

    NSString *pasta = caminho.stringByDeletingLastPathComponent.stringByAbbreviatingWithTildeInPath;
    UNMutableNotificationContent *conteudo = [[UNMutableNotificationContent alloc] init];
    conteudo.sound = [UNNotificationSound defaultSound];   // se estiver ligado nos Ajustes do Sistema
    conteudo.title = [NSString stringWithFormat:NSLocalizedString(tocou ? @"damaged_file_title" : @"unplayable_file_title",
                                                                  @"Ficheiro danificado / Não foi possível tocar: %@"),
                      caminho.lastPathComponent];
    conteudo.body = roteiro
        ? [NSString stringWithFormat:NSLocalizedString(@"damaged_file_body_script", @"Na pasta %@, corre %@."), pasta, roteiro]
        : [NSString stringWithFormat:NSLocalizedString(@"damaged_file_body", @"Ver o ficheiro em %@."), pasta];
    conteudo.userInfo = @{ @"ficheiro": caminho };
    // Um identificador por ficheiro: dois avisos seguidos não se substituem.
    UNNotificationRequest *pedido = [UNNotificationRequest requestWithIdentifier:[@"FicheiroDanificado:" stringByAppendingString:caminho]
                                                                         content:conteudo
                                                                         trigger:nil];
    [[UNUserNotificationCenter currentNotificationCenter] addNotificationRequest:pedido withCompletionHandler:nil];
}

// Start updating the progress bar every second
// Method to start progress bar updates
- (void)startProgressBarUpdates {
    if (self.progressUpdateTimer) {
        [self.progressUpdateTimer invalidate];
    }

    self.progressUpdateTimer = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                                target:self
                                                              selector:@selector(updateProgressBar)
                                                              userInfo:nil
                                                               repeats:YES];
}

// Update the progress bar based on the current playback time
- (void)updateProgressBar {
    // Handle AVAudioPlayer progress
    if (self.audioPlayer) {
        double currentTime = self.audioPlayer.currentTime;
        double duration = self.audioPlayer.duration;

        if (duration > 0) {
            double progress = (currentTime / duration) * 100;

            // Execute the block on the main queue to ensure UI update happens on the main thread
            dispatch_async(dispatch_get_main_queue(), ^{
                [self.progressBar setDoubleValue:progress];
            });
        }
    }

    // Handle Opus file progress
    if (playbackState.opusFile && playbackState.isPlaying) {
        // Get the current position in the file
        int64_t currentSample = op_pcm_tell(playbackState.opusFile);
        double currentTime = (double)currentSample / 48000.0;  // Convert current sample to seconds

        // Calculate the progress percentage
        double progress = (currentTime / playbackState.totalDuration) * 100.0;

        // Update the progress bar on the main thread
        dispatch_async(dispatch_get_main_queue(), ^{
            [self.progressBar setDoubleValue:progress];
        });
    }

    // Handle WAVPack file progress
    if ((playbackState.wpc || playbackState.ape) && playbackState.isPlaying) {
        [self updateProgressBarForWavPack];
    }

    // Verifica se estamos dentro de um silêncio longo e, se for o caso, salta-o
    [self checkForSilenceAndSkip];
}

#pragma mark - Salto automático de silêncios longos

// Arranca, em segundo plano, a análise da faixa à procura de silêncios com mais de
// kZPSilenceMinimumGapDuration segundos. O resultado fica em self.silenceGaps e é
// consumido por -checkForSilenceAndSkip a partir dos temporizadores de progresso.
// Pode ser chamado de qualquer thread (o modo de repetição chama-o do callback áudio).
- (void)beginSilenceAnalysisForTrack:(NSURL *)trackURL {
    // Invalida qualquer análise anterior ainda em curso
    uint64_t generation = atomic_fetch_add(&gSilenceAnalysisGeneration, 1) + 1;

    self.silenceGaps = nil;

    // O relógio de salto pertence à faixa que agora arranca
    playbackState.pendingSeekFrame = 0;
    playbackState.skippedFrames = 0.0;

    if (!trackURL.isFileURL) {
        return;
    }

    // Num CD não: ler a faixa inteira para a análise enquanto o leitor a toca
    // punha a cabeça óptica a saltar entre os dois pontos do disco.
    if (self.cdVolumeURL && [trackURL.path hasPrefix:self.cdVolumeURL.path]) {
        return;
    }

    dispatch_async(ZPSilenceAnalysisQueue(), ^{
        NSArray<NSValue *> *gaps = [self silenceGapsForTrackAtURL:trackURL generation:generation];
        if (gaps.count == 0) {
            return;
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            // A faixa pode ter mudado enquanto a análise decorria
            if (atomic_load(&gSilenceAnalysisGeneration) != generation) {
                return;
            }

            self.silenceGaps = gaps;

            #ifdef DEBUG
            NSLog(@"Silêncios longos detectados em %@: %lu", trackURL.lastPathComponent, (unsigned long)gaps.count);
            for (NSValue *value in gaps) {
                ZPSilenceGap gap;
                [value getValue:&gap size:sizeof(gap)];
                NSLog(@"  %.2f s → %.2f s (%.2f s)", gap.start, gap.end, gap.end - gap.start);
            }
            #endif
        });
    });
}

// Descarta a análise e o estado de salto (usado ao parar a reprodução)
- (void)cancelSilenceAnalysis {
    atomic_fetch_add(&gSilenceAnalysisGeneration, 1);
    self.silenceGaps = nil;
    playbackState.pendingSeekFrame = 0;
    playbackState.skippedFrames = 0.0;
}

// Método chamado pelos temporizadores de progresso: se a reprodução entrou num
// silêncio com mais de 10 segundos, avança directamente para o reinício da música.
- (void)checkForSilenceAndSkip {
    NSArray<NSValue *> *gaps = self.silenceGaps;
    if (gaps.count == 0) {
        return;
    }

    // Um salto anterior ainda não foi aplicado pelo descodificador
    if (playbackState.pendingSeekFrame > 0) {
        return;
    }

    double currentTime = 0.0;
    double duration = 0.0;
    if (![self currentPlaybackTime:&currentTime duration:&duration]) {
        return;
    }

    for (NSValue *value in gaps) {
        ZPSilenceGap gap;
        [value getValue:&gap size:sizeof(gap)];

        // A lista está ordenada: as restantes lacunas ainda estão à frente
        if (gap.start > currentTime) {
            break;
        }

        // Já passámos esta lacuna (ou estamos no seu final)
        if (currentTime >= gap.end - kZPSilenceSkipPreRoll) {
            continue;
        }

        // Se o silêncio se estende até ao fim do ficheiro, o salto leva-nos ao
        // final da faixa e a transição normal para a faixa seguinte encarrega-se
        // do resto.
        double target = MAX(gap.start, gap.end - kZPSilenceSkipPreRoll);
        #ifdef DEBUG
        NSLog(@"Silêncio de %.2f s em %.2f s: a avançar para %.2f s", gap.end - gap.start, currentTime, target);
        #endif
        [self skipSilenceToTime:target duration:duration];
        return;
    }
}

// Posição de reprodução audível e duração total da faixa, para qualquer dos motores
- (BOOL)currentPlaybackTime:(double *)outTime duration:(double *)outDuration {
    // WavPack e Opus: relógio da AudioQueue, corrigido pelas frames já saltadas
    if (playbackState.audioQueue && playbackState.isPlaying &&
        (playbackState.wpc || playbackState.ape || playbackState.opusFile)) {

        if (playbackState.totalDuration <= 0.0) {
            return NO;
        }

        AudioTimeStamp timeStamp;
        Boolean discontinuity = false;
        OSStatus status = AudioQueueGetCurrentTime(playbackState.audioQueue, NULL, &timeStamp, &discontinuity);
        if (status != noErr || timeStamp.mSampleTime < 0) {
            return NO;
        }

        double sampleRate = playbackState.sampleRate > 0 ? playbackState.sampleRate : 48000.0;
        if (outTime) {
            *outTime = (timeStamp.mSampleTime + playbackState.skippedFrames) / sampleRate;
        }
        if (outDuration) {
            *outDuration = playbackState.totalDuration;
        }
        return YES;
    }

    // FLAC e formatos padrão
    if (self.audioPlayer && self.audioPlayer.duration > 0.0) {
        if (outTime) {
            *outTime = self.audioPlayer.currentTime;
        }
        if (outDuration) {
            *outDuration = self.audioPlayer.duration;
        }
        return YES;
    }

    return NO;
}

// Avança a reprodução para targetTime, respeitando o relógio de cada motor, e
// actualiza imediatamente a barra de progresso.
- (void)skipSilenceToTime:(double)targetTime duration:(double)duration {
    if (duration <= 0.0) {
        return;
    }

    double target = MAX(0.0, MIN(targetTime, duration));

    if (playbackState.audioQueue && (playbackState.wpc || playbackState.ape || playbackState.opusFile)) {
        // O salto é aplicado no callback do descodificador, na thread onde este
        // corre; libwavpack e libopusfile não podem ser usados a partir daqui.
        double sampleRate = playbackState.sampleRate > 0 ? playbackState.sampleRate : 48000.0;
        int64_t frame = (int64_t)llround(target * sampleRate);
        if (frame <= 0) {
            return;
        }
        playbackState.pendingSeekFrame = frame;
    } else if (self.audioPlayer) {
        BOOL wasPlaying = self.audioPlayer.isPlaying;
        self.audioPlayer.currentTime = target;
        if (wasPlaying && !self.audioPlayer.isPlaying) {
            [self.audioPlayer play];
        }
    } else {
        return;
    }

    double progress = MIN(target / duration, 1.0) * 100.0;
    dispatch_async(dispatch_get_main_queue(), ^{
        [self.progressBar setDoubleValue:progress];
    });
}

#pragma mark - Análise de silêncio por formato

- (NSArray<NSValue *> *)silenceGapsForTrackAtURL:(NSURL *)url generation:(uint64_t)generation {
    NSString *extension = url.pathExtension.lowercaseString;

    if ([extension isEqualToString:@"wv"]) {
        return [self silenceGapsInWavPackFileAtURL:url generation:generation];
    }
    if ([extension isEqualToString:@"opus"]) {
        return [self silenceGapsInOpusFileAtURL:url generation:generation];
    }
    if ([extension isEqualToString:@"ape"]) {
        return [self silenceGapsInApeFileAtURL:url generation:generation];
    }
    return [self silenceGapsInDecodableFileAtURL:url generation:generation];
}

// FLAC, MP3, WAV, AIFF, AAC… — tudo o que a AVFoundation sabe descodificar
- (NSArray<NSValue *> *)silenceGapsInDecodableFileAtURL:(NSURL *)url generation:(uint64_t)generation {
    NSError *error = nil;
    AVAudioFile *file = [[AVAudioFile alloc] initForReading:url error:&error];
    if (!file) {
        #ifdef DEBUG
        NSLog(@"Análise de silêncio: não foi possível ler %@ (%@)", url.lastPathComponent, error.localizedDescription);
        #endif
        return nil;
    }

    AVAudioFormat *format = file.processingFormat;
    double sampleRate = format.sampleRate;
    AVAudioChannelCount channels = format.channelCount;
    if (sampleRate <= 0.0 || channels == 0) {
        return nil;
    }

    AVAudioFrameCount blockFrames = (AVAudioFrameCount)MAX(1.0, round(sampleRate * kZPSilenceAnalysisBlockDuration));
    AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:blockFrames * 20];
    if (!buffer) {
        return nil;
    }

    BOOL interleaved = format.isInterleaved;
    NSMutableArray<NSValue *> *gaps = [NSMutableArray array];
    int64_t silenceStartFrame = -1;
    int64_t frameIndex = 0;

    while (atomic_load(&gSilenceAnalysisGeneration) == generation) {
        if (![file readIntoBuffer:buffer error:&error]) {
            #ifdef DEBUG
            NSLog(@"Análise de silêncio interrompida em %@: %@", url.lastPathComponent, error.localizedDescription);
            #endif
            break;
        }

        AVAudioFrameCount available = buffer.frameLength;
        if (available == 0) {
            break;
        }

        float * const *channelData = buffer.floatChannelData;
        if (!channelData) {
            return nil;
        }

        for (AVAudioFrameCount offset = 0; offset < available; offset += blockFrames) {
            AVAudioFrameCount count = MIN(blockFrames, available - offset);
            double sum = 0.0;

            if (interleaved) {
                const float *samples = channelData[0] + (size_t)offset * channels;
                for (AVAudioFrameCount i = 0; i < count * channels; i++) {
                    sum += (double)samples[i] * (double)samples[i];
                }
            } else {
                for (AVAudioChannelCount channel = 0; channel < channels; channel++) {
                    const float *samples = channelData[channel] + offset;
                    for (AVAudioFrameCount i = 0; i < count; i++) {
                        sum += (double)samples[i] * (double)samples[i];
                    }
                }
            }

            double rms = sqrt(sum / (double)((size_t)count * channels));
            ZPSilenceAccumulate(rms < kZPSilenceThreshold, frameIndex + offset, sampleRate, &silenceStartFrame, gaps);
        }

        frameIndex += available;
    }

    if (atomic_load(&gSilenceAnalysisGeneration) != generation) {
        return nil;
    }

    // Fecha um eventual silêncio final
    ZPSilenceAccumulate(NO, frameIndex, sampleRate, &silenceStartFrame, gaps);
    return gaps;
}

// Monkey's Audio, com um descodificador só para isto: a análise corre noutra
// thread, e o da reprodução é da AudioQueue.
- (NSArray<NSValue *> *)silenceGapsInApeFileAtURL:(NSURL *)url generation:(uint64_t)generation {
    int erro = 0;
    void *ape = ZPAbrirApe(url, &erro);
    if (!ape) {
        #ifdef DEBUG
        NSLog(@"Análise de silêncio: não foi possível abrir %@ (erro %d)", url.lastPathComponent, erro);
        #endif
        return nil;
    }

    int numChannels = (int)c_APEDecompress_GetInfo(ape, kZPApeCanais, 0, 0);
    int bits        = (int)c_APEDecompress_GetInfo(ape, kZPApeBits, 0, 0);
    int alinhamento = (int)c_APEDecompress_GetInfo(ape, kZPApeAlinhamento, 0, 0);
    double sampleRate = (double)c_APEDecompress_GetInfo(ape, kZPApeTaxa, 0, 0);
    int bytesPorAmostra = bits / 8;

    if (numChannels <= 0 || sampleRate <= 0.0 || alinhamento < numChannels * bytesPorAmostra
        || !(bits == 8 || bits == 16 || bits == 24 || bits == 32)) {
        c_APEDecompress_Destroy(ape);
        return nil;
    }

    int64_t blockFrames = (int64_t)MAX(1.0, round(sampleRate * kZPSilenceAnalysisBlockDuration));
    unsigned char *blocos = malloc((size_t)blockFrames * (size_t)alinhamento);
    if (!blocos) {
        c_APEDecompress_Destroy(ape);
        return nil;
    }

    NSMutableArray<NSValue *> *gaps = [NSMutableArray array];
    int64_t silenceStartFrame = -1;
    int64_t frameIndex = 0;

    while (atomic_load(&gSilenceAnalysisGeneration) == generation) {
        int64_t decoded = 0;
        if (c_APEDecompress_GetData(ape, blocos, blockFrames, &decoded) != 0 || decoded <= 0) {
            break;
        }

        double sum = 0.0;
        for (int64_t f = 0; f < decoded; f++) {
            const unsigned char *bloco = blocos + f * alinhamento;
            for (int ch = 0; ch < numChannels; ch++) {
                double value = ZPAmostraApeEmReal(bloco + ch * bytesPorAmostra, bits);
                sum += value * value;
            }
        }

        double rms = sqrt(sum / (double)(decoded * numChannels));
        ZPSilenceAccumulate(rms < kZPSilenceThreshold, frameIndex, sampleRate, &silenceStartFrame, gaps);
        frameIndex += decoded;
    }

    BOOL cancelled = (atomic_load(&gSilenceAnalysisGeneration) != generation);

    free(blocos);
    c_APEDecompress_Destroy(ape);

    if (cancelled) {
        return nil;
    }

    // Fecha um eventual silêncio final
    ZPSilenceAccumulate(NO, frameIndex, sampleRate, &silenceStartFrame, gaps);
    return gaps;
}

- (NSArray<NSValue *> *)silenceGapsInWavPackFileAtURL:(NSURL *)url generation:(uint64_t)generation {
    char error[80] = {0};
    WavpackContext *context = WavpackOpenFileInput([url.path UTF8String], error, 0, 0);
    if (!context) {
        #ifdef DEBUG
        NSLog(@"Análise de silêncio: não foi possível abrir %@ (%s)", url.lastPathComponent, error);
        #endif
        return nil;
    }

    int numChannels = WavpackGetNumChannels(context);
    int bitsPerSample = WavpackGetBitsPerSample(context);
    double sampleRate = WavpackGetSampleRate(context);
    BOOL isFloat = (WavpackGetMode(context) & MODE_FLOAT) != 0;

    if (numChannels <= 0 || sampleRate <= 0.0 || bitsPerSample <= 0) {
        WavpackCloseFile(context);
        return nil;
    }

    uint32_t blockFrames = (uint32_t)MAX(1.0, round(sampleRate * kZPSilenceAnalysisBlockDuration));
    int32_t *samples = malloc((size_t)blockFrames * (size_t)numChannels * sizeof(int32_t));
    if (!samples) {
        WavpackCloseFile(context);
        return nil;
    }

    double scale = 1.0 / (double)(1LL << (bitsPerSample - 1));
    NSMutableArray<NSValue *> *gaps = [NSMutableArray array];
    int64_t silenceStartFrame = -1;
    int64_t frameIndex = 0;

    while (atomic_load(&gSilenceAnalysisGeneration) == generation) {
        uint32_t decoded = WavpackUnpackSamples(context, samples, blockFrames);
        if (decoded == 0) {
            break;
        }

        size_t total = (size_t)decoded * (size_t)numChannels;
        double sum = 0.0;
        for (size_t i = 0; i < total; i++) {
            double value;
            if (isFloat) {
                float sample;
                memcpy(&sample, &samples[i], sizeof(sample));
                value = (double)sample;
            } else {
                value = (double)samples[i] * scale;
            }
            sum += value * value;
        }

        double rms = sqrt(sum / (double)total);
        ZPSilenceAccumulate(rms < kZPSilenceThreshold, frameIndex, sampleRate, &silenceStartFrame, gaps);
        frameIndex += decoded;
    }

    BOOL cancelled = (atomic_load(&gSilenceAnalysisGeneration) != generation);

    free(samples);
    WavpackCloseFile(context);

    if (cancelled) {
        return nil;
    }

    // Fecha um eventual silêncio final
    ZPSilenceAccumulate(NO, frameIndex, sampleRate, &silenceStartFrame, gaps);
    return gaps;
}

- (NSArray<NSValue *> *)silenceGapsInOpusFileAtURL:(NSURL *)url generation:(uint64_t)generation {
    int error = 0;
    OggOpusFile *opusFile = op_open_file([url.path UTF8String], &error);
    if (error != 0 || opusFile == NULL) {
        #ifdef DEBUG
        NSLog(@"Análise de silêncio: não foi possível abrir %@ (%d)", url.lastPathComponent, error);
        #endif
        return nil;
    }

    // O Opus descodifica sempre a 48 kHz; op_read_stereo entrega dois canais.
    const double sampleRate = 48000.0;
    const int numChannels = 2;
    int blockFrames = (int)MAX(1.0, round(sampleRate * kZPSilenceAnalysisBlockDuration));
    int bufferSamples = blockFrames * numChannels;
    int16_t *samples = malloc((size_t)bufferSamples * sizeof(int16_t));
    if (!samples) {
        op_free(opusFile);
        return nil;
    }

    NSMutableArray<NSValue *> *gaps = [NSMutableArray array];
    int64_t silenceStartFrame = -1;
    int64_t frameIndex = 0;

    while (atomic_load(&gSilenceAnalysisGeneration) == generation) {
        // Devolve o número de frames por canal; pode ser menos do que o pedido,
        // o que apenas torna o bloco de análise mais curto.
        int decoded = op_read_stereo(opusFile, samples, bufferSamples);
        if (decoded <= 0) {
            break;
        }

        size_t total = (size_t)decoded * (size_t)numChannels;
        double sum = 0.0;
        for (size_t i = 0; i < total; i++) {
            double value = (double)samples[i] / 32768.0;
            sum += value * value;
        }

        double rms = sqrt(sum / (double)total);
        ZPSilenceAccumulate(rms < kZPSilenceThreshold, frameIndex, sampleRate, &silenceStartFrame, gaps);
        frameIndex += decoded;
    }

    BOOL cancelled = (atomic_load(&gSilenceAnalysisGeneration) != generation);

    free(samples);
    op_free(opusFile);

    if (cancelled) {
        return nil;
    }

    // Fecha um eventual silêncio final
    ZPSilenceAccumulate(NO, frameIndex, sampleRate, &silenceStartFrame, gaps);
    return gaps;
}

// Os botões ⏮️ e ⏭️ andam pela fila que estiver em vigor — a baralhada com o
// aleatório ligado, a biblioteca sem ele. Andarem sempre por -audioFiles, como
// faziam, dava um tocador de duas cabeças: com o aleatório ligado, o fim de uma
// música seguia a baralhada mas os botões seguiam a ordem alfabética, e recuar
// logo a seguir a avançar podia nem sequer voltar à faixa de onde se tinha
// vindo.
- (void)backwardTrack {
    NSArray<NSURL *> *lista = [self currentPlaybackList];
    if (lista.count == 0) {
        return;
    }

    // Clean up current playback before switching to a new track
    [self stopAudio];

    // Move to the previous track (loop back if at the first track)
    self.currentTrackIndex = (self.currentTrackIndex <= 0) ? (NSInteger)lista.count - 1
                                                           : self.currentTrackIndex - 1;

    // Reset the progress bar to zero
    [self.progressBar setDoubleValue:0];

    // Play the new track. Uma linha «musica:» que não se possa tocar salta-se
    // para trás, e não para a frente.
    self.aAndarParaTras = YES;
    [self playAudio];
    self.aAndarParaTras = NO;
    // A capa chega depois, pela leitura das etiquetas: fica dito para qual
    // faixa a rotação é ao contrário.
    self.capaParaTrasDe = self.currentTrackURL;
}

- (void)forwardTrack {
    NSArray<NSURL *> *lista = [self currentPlaybackList];
    if (lista.count == 0) {
        return;
    }

    // Saltar uma faixa a meio é uma decisão: o génio aponta-a, com a parte ouvida.
    if ([self isPlaybackEngaged] && self.currentTrackIndex >= 0 && self.currentTrackIndex < (NSInteger)lista.count
        && ![self caminhoEhDoCD:lista[self.currentTrackIndex].path]) {
        ZPLembrar(@"saltou", ZPChaveDaLinha(lista[self.currentTrackIndex]), self.listaNome, self.progressBar.doubleValue / 100.0);
    }

    // Clean up current playback before switching to a new track
    [self stopAudio];

    // Move to the next track (loop to the first track if at the last track).
    // Índice fora da lista conta como «antes da primeira», para o ⏭️ dar a
    // primeira faixa em vez de a segunda.
    NSInteger actual = self.currentTrackIndex;
    if (actual < 0 || actual >= (NSInteger)lista.count) {
        actual = -1;
    }
    self.currentTrackIndex = (actual + 1) % (NSInteger)lista.count;

    // Reset the progress bar to zero
    [self.progressBar setDoubleValue:0];

    // Play the new track
    [self playAudio];
}

// O botão ⏹️. Parar é o fim da audição, não uma transição: além de calar o
// tocador, deita-se fora a faixa adiantada em memória, que são dezenas de MB à
// espera de alguém que já não vem. Tem de ser um método à parte do -stopAudio
// porque este também é o primeiro passo de -playAudio, e aí a ranhura é
// justamente o que a faixa que vai arrancar está prestes a consumir.
- (void)stopButtonPressed {
    [self largarOMusicaDaLista];
    [self stopAudio];
    [self discardPrefetchedTrack];
    // Parado o tocaTintas, a janela fica livre para o Música, se ele tocar.
    [self actualizarOMusicaNaJanela];
}

// Ensure the timer is invalidated if playback is stopped or a new track is played
- (void)stopAudio {
    // Descartar a análise de silêncios da faixa que estava a tocar
    [self cancelSilenceAnalysis];

    // Invalidate the previous progress update timer
    if (self.progressUpdateTimer) {
        [self.progressUpdateTimer invalidate];
        self.progressUpdateTimer = nil;
    }

    // Stop and clean up the WAVPack playback state
    if (playbackState.audioQueue) {
        AudioQueueStop(playbackState.audioQueue, true);  // Stop AudioQueue
        playbackState.isPlaying = NO;

        for (int i = 0; i < NUM_BUFFERS; i++) {
            if (playbackState.buffers[i]) {
                AudioQueueFreeBuffer(playbackState.audioQueue, playbackState.buffers[i]);  // Free buffers
                playbackState.buffers[i] = NULL;
            }
        }
        AudioQueueDispose(playbackState.audioQueue, true);  // Dispose of the audio queue
        playbackState.audioQueue = NULL;
    }

    // Clean up Opus playback state
    if (playbackState.opusFile) {
        // Free Opus resources
        op_free(playbackState.opusFile);
        playbackState.opusFile = NULL;
    }

    // Monkey's Audio: a fila já foi desfeita acima, o descodificador pode ir.
    [self closeApeDecoder];

    // Stop the AVAudioPlayer if it's playing
    if (self.audioPlayer) {
        [self.audioPlayer stop];  // Stop the AVAudioPlayer
        self.audioPlayer = nil;   // Clear the audio player
    }

    // Reset the progress bar
    dispatch_async(dispatch_get_main_queue(), ^{
        [self.progressBar setDoubleValue:0.0];
    });

    // Suspender — e não descartar — o acompanhamento da contagem. -playAudio chama
    // -stopAudio antes de arrancar, incluindo quando se carrega em Play para
    // retomar a mesma faixa; se aqui se esquecesse a faixa acompanhada, essa retoma
    // parecia uma reprodução nova e voltava a contar.
    [self suspendPlayCountTracking];

    // O rótulo acompanha esse estado: a faixa continua carregada, por isso a
    // contagem que já estivesse visível mantém-se.
    [self refreshPlayCountLabel];

    // Parar não é pausar: a selecção verde do botão de pausa tem de sair.
    dispatch_async(dispatch_get_main_queue(), ^{
        self.isPlaybackPaused = NO;
        [self updatePauseButtonAppearance:NO];
    });
}

// Also update `pauseAudio` to manage the timer appropriately
- (void)pauseAudio {
    if (playbackState.isPlaying) {
        // Handle WAVPack AudioQueue pause
        if (playbackState.audioQueue && (playbackState.wpc || playbackState.ape)) {
            AudioQueuePause(playbackState.audioQueue); // Pause the AudioQueue
            playbackState.isPlaying = NO;

            // Invalidate the progress update timer
            if (self.progressUpdateTimer) {
                [self.progressUpdateTimer invalidate];
                self.progressUpdateTimer = nil;
            }
            #ifdef DEBUG
            NSLog(@"WAVPack audio paused.");
            #endif
        }

        // Handle Opus AudioQueue pause
        if (playbackState.opusFile && playbackState.audioQueue) {
            AudioQueuePause(playbackState.audioQueue); // Pause the Opus AudioQueue
            playbackState.isPlaying = NO;
            
            // Invalidate the progress update timer
            if (self.progressUpdateTimer) {
                [self.progressUpdateTimer invalidate];
                self.progressUpdateTimer = nil;
            }
            #ifdef DEBUG
            NSLog(@"Opus audio paused.");
            #endif
        }

        // Suspender a contagem: o prazo conta audição, não tempo de relógio.
        [self suspendPlayCountTracking];

        // Update button appearance to indicate it's paused
        self.isPlaybackPaused = YES;
        [self updatePauseButtonAppearance:YES];

    } else if (self.audioPlayer.isPlaying) {
        // Handle AVAudioPlayer pause
        [self.audioPlayer pause];

        // Suspender a contagem enquanto está em pausa
        [self suspendPlayCountTracking];

        // Invalidate the progress update timer
        if (self.progressUpdateTimer) {
            [self.progressUpdateTimer invalidate];
            self.progressUpdateTimer = nil;
        }
        #ifdef DEBUG
        NSLog(@"AudioPlayer paused.");
        #endif
        // Update button appearance to indicate it's paused
        self.isPlaybackPaused = YES;
        [self updatePauseButtonAppearance:YES];

    } else {
        // Já estava em pausa: o próprio botão ⏸️ retoma.
        [self resumePlayback];
    }
}

// O botão ▶️. Se a reprodução está apenas em pausa, retoma no ponto onde ficou —
// tal como o botão ⏸️ — em vez de recomeçar a faixa; caso contrário arranca a
// faixa seleccionada. Em qualquer dos casos a selecção verde do botão de pausa
// sai, porque em nenhum deles se fica em pausa.
- (void)playButtonPressed {
    if (self.isPlaybackPaused) {
        [self resumePlayback];
    } else {
        [self playAudio];
    }
}

// Retoma a reprodução suspensa, no formato que estiver carregado. Devolve NO se
// não houver nada para retomar (nesse caso a pausa deixa de fazer sentido e a
// selecção do botão sai à mesma).
- (BOOL)resumePlayback {
    BOOL resumed = NO;

    // Resume playback for WAVPack
    if ((playbackState.wpc || playbackState.ape) && playbackState.audioQueue) {
        AudioQueueStart(playbackState.audioQueue, NULL); // Resume the AudioQueue
        playbackState.isPlaying = YES;

        // Restart the progress update timer
        self.progressUpdateTimer = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                                    target:self
                                                                  selector:@selector(updateProgressBar)
                                                                  userInfo:nil
                                                                   repeats:YES];
        #ifdef DEBUG
        NSLog(@"WAVPack audio resumed.");
        #endif
        resumed = YES;

    } else if (playbackState.opusFile && playbackState.audioQueue) {
        // Resume playback for Opus
        AudioQueueStart(playbackState.audioQueue, NULL); // Resume the Opus AudioQueue
        playbackState.isPlaying = YES;

        // Restart the progress update timer
        self.progressUpdateTimer = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                                    target:self
                                                                  selector:@selector(updateProgressBar)
                                                                  userInfo:nil
                                                                   repeats:YES];
        #ifdef DEBUG
        NSLog(@"Opus audio resumed.");
        #endif
        resumed = YES;

    } else if (self.audioPlayer) {
        // Resume AVAudioPlayer playback
        [self.audioPlayer play];

        // Restart the progress update timer
        self.progressUpdateTimer = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                                    target:self
                                                                  selector:@selector(updateProgressBar)
                                                                  userInfo:nil
                                                                   repeats:YES];
        #ifdef DEBUG
        NSLog(@"AudioPlayer resumed.");
        #endif
        resumed = YES;
    }

    if (resumed) {
        // Retomar a contagem com o tempo que faltava, sem voltar a contar
        [self resumePlayCountTracking];

        // A contagem já feita continua visível; a que faltava retoma o prazo.
        [self refreshPlayCountLabel];
    }

    // Quer se tenha retomado, quer não houvesse nada para retomar, já não se está
    // em pausa: desligar a selecção verde do botão.
    self.isPlaybackPaused = NO;
    [self updatePauseButtonAppearance:NO];

    return resumed;
}

- (void)extractAndDisplayMetadataFromURL:(NSURL *)url {
    NSString *extension = url.pathExtension.lowercaseString;

    // Este pedido passa a ser o mais recente; qualquer um anterior que ainda
    // venha a terminar fica com a geração desactualizada e cala-se.
    const uint64_t geracao = atomic_fetch_add(&gMetadataGeneration, 1) + 1;

    // Faixa de um CD: os metadados vêm da fonoteca, já lidos ao montar o disco.
    // Depois da geração, para um pedido anterior que ainda chegue não escrever
    // por cima.
    if (self.cdFaixas[url.path]) {
        [self mostrarMetadadosDaFaixaDoCD:url];
        return;
    }

    // Define a block to extract and display metadata for FLAC files
    dispatch_block_t flacMetadataBlock = ^{
        [self extractAndDisplayFlacMetadataWithLibFLAC:url];
    };

    // Define a block to extract and display metadata for WavPack files
    dispatch_block_t wavPackMetadataBlock = ^{
        [self extractAndDisplayMetadataForWavPack:url];
    };

    // Define a block to handle other formats and metadata extraction (macOS 15+ only)
    dispatch_block_t otherFormatsMetadataBlock = ^{
        AVAsset *asset = [AVAsset assetWithURL:url];

        // Load base properties before reading asset.metadata/commonMetadata
        [asset loadValuesAsynchronouslyForKeys:@[@"metadata", @"commonMetadata"] completionHandler:^{
            dispatch_async(dispatch_get_main_queue(), ^{
                // O guarda fica aqui, à cabeça, e não só à volta da escrita das
                // etiquetas: deste bloco sai também o ReplayGain da faixa, e
                // aplicar o ganho da faixa anterior ouve-se.
                if (atomic_load(&gMetadataGeneration) != geracao) {
                    #ifdef DEBUG
                    NSLog(@"[Metadados] Chegaram tarde os de %@ (geração %llu, actual %llu); ignorados.",
                          url.lastPathComponent, geracao, atomic_load(&gMetadataGeneration));
                    #endif
                    return;
                }

                NSError *error = nil;
                AVKeyValueStatus metadataStatus = [asset statusOfValueForKey:@"metadata" error:&error];
                if (metadataStatus != AVKeyValueStatusLoaded || error) {
                    #ifdef DEBUG
                    NSLog(@"[ReplayGain] Failed to load metadata for asset. Error: %@", error.localizedDescription);
                    #endif
                    return;
                }

                #ifdef DEBUG
                NSLog(@"[ReplayGain] Full metadata dump for asset at URL: %@", url);

                NSLog(@"[ReplayGain] Common Metadata:");
                for (AVMetadataItem *metadataItem in asset.commonMetadata) {
                    NSLog(@"[ReplayGain] [CommonMetadata] Key: %@, Value: %@, KeySpace: %@, CommonKey: %@",
                          metadataItem.key,
                          metadataItem.value,
                          metadataItem.keySpace,
                          metadataItem.commonKey);
                }

                NSLog(@"[ReplayGain] Full Metadata:");
                for (AVMetadataItem *metadataItem in asset.metadata) {
                    NSLog(@"[ReplayGain] [Metadata] Identifier: %@, Key: %@, KeySpace: %@, Value: %@",
                          metadataItem.identifier,
                          metadataItem.key,
                          metadataItem.keySpace,
                          metadataItem.value);
                }
                #endif

                // Defaults
                __block NSString *artist = @"Unknown Artist";
                __block NSString *album = @"Unknown Album";
                __block NSString *title = @"Unknown Title";
                __block NSImage *coverArt = nil;
                __block NSString *trackNumberString = @"0";
                __block float replayGainValue = 0.0f;
                __block float replayGainPeak = 0.0f;
                __block BOOL foundReplayGain = NO;

                // Common metadata → artist/album/title/cover
                for (AVMetadataItem *metadataItem in asset.commonMetadata) {
                    if ([metadataItem.commonKey isEqualToString:AVMetadataCommonKeyArtist]) {
                        artist = [self replaceSingleQuoteAndSmartQuotes:[self decodeMetadataItem:metadataItem]];
                    } else if ([metadataItem.commonKey isEqualToString:AVMetadataCommonKeyAlbumName]) {
                        album = [self replaceSingleQuoteAndSmartQuotes:[self decodeMetadataItem:metadataItem]];
                    } else if ([metadataItem.commonKey isEqualToString:AVMetadataCommonKeyTitle]) {
                        title = [self replaceSingleQuoteAndSmartQuotes:[self decodeMetadataItem:metadataItem]];
                    } else if ([metadataItem.commonKey isEqualToString:AVMetadataCommonKeyArtwork]) {
                        NSData *imageData = (NSData *)metadataItem.value;
                        coverArt = [[NSImage alloc] initWithData:imageData];
                    }
                }

                // Block to close (track number + UI + notifications)
                void (^finishAndUpdateUI)(void) = ^{
                    for (AVMetadataItem *metadataItem in asset.metadata) {
                        if ([metadataItem.identifier isEqualToString:@"itsk/trkn"]) {
                            NSData *trackNumberData = (NSData *)metadataItem.value;
                            if (trackNumberData.length == 8) {
                                uint32_t trackNumber = 0;
                                [trackNumberData getBytes:&trackNumber range:NSMakeRange(0, 4)];
                                trackNumber = CFSwapInt32BigToHost(trackNumber);
                                trackNumberString = [NSString stringWithFormat:@"%u", trackNumber];
                            }
                        } else if ([metadataItem.identifier isEqualToString:@"id3/TRCK"]) {
                            NSString *trackInfo = (NSString *)metadataItem.value;
                            NSArray<NSString *> *components = [trackInfo componentsSeparatedByString:@"/"];
                            if (components.count > 0) {
                                trackNumberString = components[0];
                                if (trackNumberString.length > 1 && [trackNumberString hasPrefix:@"0"]) {
                                    trackNumberString = [trackNumberString substringFromIndex:1];
                                }
                            }
                        }
                    }

                    NSString *formattedTitle = [NSString stringWithFormat:@"%@. %@", trackNumberString, title];

                    dispatch_async(dispatch_get_main_queue(), ^{
                        [self.artistLabel setStringValue:artist];
                        [self.albumLabel setStringValue:album];
                        [self.titleLabel setStringValue:[self comMarcaDaEstacao:formattedTitle]];
                        [self mostrarCapa:coverArt doAlbum:album];
                    });

                    dispatch_async(dispatch_get_main_queue(), ^{
                        [self triggerNowPlayingNotificationWithTitle:formattedTitle artist:artist album:album];
                    });
                };

                // ---------- ReplayGain (iTunes/ID3) on macOS 15+ (new API) ----------
                NSArray *replayGainKeys = @[
                    @"com.apple.iTunes.REPLAYGAIN_TRACK_GAIN",
                    @"org.hydrogenaudio.replaygain.replaygain_track_gain",
                    @"replaygain_track_gain",
                    @"replaygain track gain",
                    @"REPLAYGAIN_TRACK_GAIN"
                ];

                NSArray *replayGainPeakKeys = @[
                    @"com.apple.iTunes.REPLAYGAIN_TRACK_PEAK",
                    @"org.hydrogenaudio.replaygain.replaygain_track_peak",
                    @"replaygain_track_peak",
                    @"replaygain track peak",
                    @"REPLAYGAIN_TRACK_PEAK"
                ];

                // A palha onde se procura o nome da etiqueta, e o texto do
                // valor. Serviam a busca do ganho em código repetido; agora que
                // também se procura o pico, ficam num sítio só.
                NSString * (^palhaDoItem)(AVMetadataItem *) = ^NSString *(AVMetadataItem *item) {
                    NSString *freeName = item.extraAttributes[AVMetadataExtraAttributeInfoKey] ?: @"";
                    NSString *keyStr = [item.key isKindOfClass:NSString.class] ? (NSString *)item.key : @"";
                    return [[@[ (item.identifier ?: @""), freeName, keyStr ]
                              componentsJoinedByString:@"|"] lowercaseString];
                };

                NSString * (^textoDoItem)(AVMetadataItem *) = ^NSString *(AVMetadataItem *item) {
                    NSString *valueString = nil;
                    if ([item.value isKindOfClass:NSString.class]) {
                        valueString = (NSString *)item.value;
                    } else if ([item.value isKindOfClass:NSData.class]) {
                        valueString = [[NSString alloc] initWithData:(NSData *)item.value encoding:NSUTF8StringEncoding];
                    }
                    return [valueString stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                };

                dispatch_group_t g = dispatch_group_create();
                __block NSArray<AVMetadataItem *> *iTunesItems = @[];
                __block NSArray<AVMetadataItem *> *id3Items = @[];

                dispatch_group_enter(g);
                [asset loadMetadataForFormat:AVMetadataFormatiTunesMetadata
                          completionHandler:^(NSArray<AVMetadataItem *> * _Nullable items, NSError * _Nullable err) {
                    iTunesItems = items ?: @[];
                    dispatch_group_leave(g);
                }];

                dispatch_group_enter(g);
                [asset loadMetadataForFormat:AVMetadataFormatID3Metadata
                          completionHandler:^(NSArray<AVMetadataItem *> * _Nullable items, NSError * _Nullable err) {
                    id3Items = items ?: @[];
                    dispatch_group_leave(g);
                }];

                dispatch_group_notify(g, dispatch_get_main_queue(), ^{
                    // ---- Pico, procurado primeiro para já estar à mão quando
                    // o ganho for encontrado e empurrado para o streamer ----
                    for (AVMetadataItem *metadataItem in [iTunesItems arrayByAddingObjectsFromArray:id3Items]) {
                        NSString *hay = palhaDoItem(metadataItem);
                        BOOL match = NO;
                        for (NSString *k in replayGainPeakKeys) {
                            if ([hay containsString:k.lowercaseString]) { match = YES; break; }
                        }
                        if (!match) continue;

                        NSString *valueString = textoDoItem(metadataItem);
                        if (!valueString.length) continue;

                        replayGainPeak = [valueString floatValue];
                        self.replayGainPeak = replayGainPeak;
                        #ifdef DEBUG
                        NSLog(@"[ReplayGain] AAC/ALAC/MP3 track peak: %f", replayGainPeak);
                        #endif
                        break;
                    }

                    // ---- Ganho e pico de álbum ----
                    NSArray *paresAlbum = @[ @[@"replaygain_album_gain", @"g"], @[@"replaygain_album_peak", @"p"] ];
                    for (NSArray *par in paresAlbum) {
                        for (AVMetadataItem *metadataItem in [iTunesItems arrayByAddingObjectsFromArray:id3Items]) {
                            if (![palhaDoItem(metadataItem) containsString:par[0]]) continue;
                            NSString *valueString = textoDoItem(metadataItem);
                            if (!valueString.length) continue;
                            NSRange dbRange = [valueString rangeOfString:@" dB" options:NSCaseInsensitiveSearch];
                            if (dbRange.location != NSNotFound) valueString = [valueString substringToIndex:dbRange.location];
                            if ([par[1] isEqualToString:@"g"]) {
                                self.replayGainAlbumValue = [valueString floatValue];
                            } else {
                                self.replayGainAlbumPeak = [valueString floatValue];
                            }
                            #ifdef DEBUG
                            NSLog(@"[ReplayGain] AAC/ALAC/MP3 %@: %@", par[0], valueString);
                            #endif
                            break;
                        }
                    }

                    // ---- iTunes (AAC/ALAC) ----
                    for (AVMetadataItem *metadataItem in iTunesItems) {
                        #ifdef DEBUG
                        NSLog(@"[ReplayGain] iTunes Key:%@ Val:%@ KS:%@ id:%@ free:%@",
                              metadataItem.key, metadataItem.value, metadataItem.keySpace,
                              metadataItem.identifier, metadataItem.extraAttributes[AVMetadataExtraAttributeInfoKey]);
                        #endif
                        // Check with itendifiers/keys “freeform”
                        NSString *freeName = metadataItem.extraAttributes[AVMetadataExtraAttributeInfoKey] ?: @"";
                        NSString *keyStr = [metadataItem.key isKindOfClass:NSString.class] ? (NSString *)metadataItem.key : @"";
                        NSString *hay = [[@[ (metadataItem.identifier ?: @""), freeName, keyStr ]
                                           componentsJoinedByString:@"|"] lowercaseString];

                        BOOL match = NO;
                        for (NSString *k in replayGainKeys) {
                            if ([hay containsString:k.lowercaseString]) { match = YES; break; }
                        }
                        if (!match) continue;

                        NSString *valueString = nil;
                        if ([metadataItem.value isKindOfClass:NSString.class]) {
                            valueString = [(NSString *)metadataItem.value stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                        } else if ([metadataItem.value isKindOfClass:NSData.class]) {
                            valueString = [[NSString alloc] initWithData:(NSData *)metadataItem.value encoding:NSUTF8StringEncoding];
                            valueString = [valueString stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                        }
                        if (!valueString.length) continue;

                        NSRange dbRange = [valueString rangeOfString:@" dB" options:NSCaseInsensitiveSearch];
                        if (dbRange.location != NSNotFound) valueString = [valueString substringToIndex:dbRange.location];

                        float rg = [valueString floatValue];
                        // The old structure of the line below caused the distortions via AirPlay
                        if ([hay containsString:@"itunnorm"]) {
                            #ifdef DEBUG
                            NSLog(@"[ReplayGain] iTunNORM detectado (converter noutro passo).");
                            #endif
                        }
                        replayGainValue = rg;
                        foundReplayGain = YES;
                        #ifdef DEBUG
                        NSLog(@"[ReplayGain] AAC/ALAC track replayGain: %f dB", replayGainValue);
                        #endif
                        self.replayGainValue = replayGainValue;
                        [self pushReplayGainToStreamer];
                        break;

                    }

                    // ---- ID3 fallback (MP3) ----
                    if (!foundReplayGain) {
                        for (AVMetadataItem *metadataItem in id3Items) {
                            #ifdef DEBUG
                            NSLog(@"[ReplayGain] ID3 Key:%@ Val:%@ KS:%@", metadataItem.key, metadataItem.value, metadataItem.keySpace);
                            #endif
                            if ([metadataItem.keySpace isEqualToString:@"org.id3"] &&
                                [metadataItem.key isKindOfClass:[NSString class]] &&
                                [(NSString *)metadataItem.key isEqualToString:@"TXXX"]) {
                                NSString *valueString = [metadataItem.value description];
                                valueString = [valueString stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                                if ([valueString hasSuffix:@" dB"]) {
                                    NSString *gainValueString = [valueString substringToIndex:(valueString.length - 3)];
                                    float rg = [gainValueString floatValue];
                                    replayGainValue = rg;
                                    foundReplayGain = YES;
                                    #ifdef DEBUG
                                    NSLog(@"[ReplayGain] MP3 (inferred track gain): %f dB", replayGainValue);
                                    #endif
                                    self.replayGainValue = replayGainValue;
                                    [self pushReplayGainToStreamer];
                                    break;
                                }
                            }
                        }
                    }

                    if (!foundReplayGain) {
                        #ifdef DEBUG
                        NSLog(@"[ReplayGain] No valid ReplayGain metadata found.");
                        #endif
                        replayGainValue = 0.0f;
                    }

                    // Closing: track number + UI + notifications
                    finishAndUpdateUI();
                });
                // ---------- end ReplayGain macOS 15+ ----------
            });
        }];
    };

    // Handle different formats based on file extension
    if ([extension isEqualToString:@"flac"]) {
        dispatch_async(dispatch_get_main_queue(), flacMetadataBlock);
    } else if ([extension isEqualToString:@"wv"]) {
        dispatch_async(dispatch_get_main_queue(), wavPackMetadataBlock);
    } else if ([extension isEqualToString:@"ape"]) {
        [self extractAndDisplayMetadataForApe:url];
    } else {
        dispatch_async(dispatch_get_main_queue(), otherFormatsMetadataBlock);
    }
}

- (void)triggerNowPlayingNotificationWithTitle:(NSString *)title artist:(NSString *)artist album:(NSString *)album {
    // Cada faixa que toca dá candidatas ao mapa do catálogo (só as de ficheiro:
    // de um CD que a fonoteca não tem não há assinatura para servir de semente).
    NSURL *emCurso = self.shuffledToOriginalMap[self.currentTrackURL] ?: self.currentTrackURL;
    if (emCurso.isFileURL && !(self.cdVolumeURL && [emCurso.path hasPrefix:self.cdVolumeURL.path])) {
        [self associarA:artist titulo:title semente:emCurso.path];
    }
    // Clear any previous Now Playing notifications
    [[UNUserNotificationCenter currentNotificationCenter] removePendingNotificationRequestsWithIdentifiers:@[@"NowPlaying"]];

    UNMutableNotificationContent *content = [[UNMutableNotificationContent alloc] init];
    content.title = [NSString stringWithFormat:NSLocalizedString(@"now_playing_title", @"Now Playing: %@"), title];
    content.subtitle = [NSString stringWithFormat:NSLocalizedString(@"now_playing_artist", @"Now Playing: %@"), artist];
    content.body = [NSString stringWithFormat:NSLocalizedString(@"now_playing_album", @"Album: %@"), album];
    content.sound = [UNNotificationSound defaultSound];

    // Attach cover art if available
    if (self.coverArtView.image) {
        // Convert NSImage to NSData
        CGImageRef cgRef = [self.coverArtView.image CGImageForProposedRect:nil context:nil hints:nil];
        NSBitmapImageRep *newRep = [[NSBitmapImageRep alloc] initWithCGImage:cgRef];
        [newRep setSize:[self.coverArtView.image size]];   // Ensure the size remains the same
        NSData *pngData = [newRep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
        
        // Save the image to a temporary file
        NSString *tempDirectory = NSTemporaryDirectory();
        NSString *tempFilePath = [tempDirectory stringByAppendingPathComponent:@"coverArt.png"];
        [pngData writeToFile:tempFilePath atomically:YES];
            #ifdef DEBUG
            NSLog(@"Temporary cover art directory: %@", NSTemporaryDirectory());
            #endif
        
        // Create a UNNotificationAttachment from the file
        NSError *attachmentError = nil;
        UNNotificationAttachment *attachment = [UNNotificationAttachment attachmentWithIdentifier:@"coverArt"
                                 URL:[NSURL fileURLWithPath:tempFilePath]
                                 options:nil
                                 error:&attachmentError];
        if (!attachmentError) {
            content.attachments = @[attachment];
        } else {
            #ifdef DEBUG
            NSLog(NSLocalizedString(@"error_attaching_cover_art", @"Error attaching cover art: %@"), attachmentError.localizedDescription);
            #endif
        }
    }
    
    UNNotificationRequest *request = [UNNotificationRequest requestWithIdentifier:@"NowPlaying"
                          content:content
                          trigger:nil];
    
    [[UNUserNotificationCenter currentNotificationCenter] addNotificationRequest:request
                          withCompletionHandler:nil];
}

- (void)stopCava {
    if (self.cavaTask && self.cavaTask.isRunning) {
        [self.cavaTask terminate];
        [self.cavaTask waitUntilExit];
        #ifdef DEBUG
        NSLog(@"cava terminated.");
        #endif
        self.cavaTask = nil;
    }
}

- (void)applicationWillTerminate:(NSNotification *)notification {
    [self largarOExcertoDaEstacao];
    // Uma gravação a decorrer fecha-se como se se tivesse carregado no botão:
    // o ficheiro fica com cabeçalho, e o BlackHole volta à frequência de antes.
    if (self.isRecording) {
        [self deixarDeVigiarOMusica];
        [self.audioCapture stopCapturingAudio];
        self.isRecording = NO;
        [self reporOSomDoMusica];
    }
    [self reporOVolumeDoBlackHoleRelancandoAPonte:NO];
    [self reporFrequenciaDoLoopbackRelancandoAPonte:NO];
    [self stopCava];
    [self stopBs2bIfRunning];
    [self teardownBs2bHeadphoneMonitoring];
    [self stopBs2bHeadphoneAutoStart];
    // As que ainda esperavam pelo registo não se perdem: vão para o
    // contagens.json, como antes.
    for (NSDictionary *a in self.audicoesPorRegistar) {
        self.trackPlayCounts[a[@"chave"]] = @(self.trackPlayCounts[a[@"chave"]].integerValue + 1);
    }
    [self.audicoesPorRegistar removeAllObjects];
    [self saveTrackPlayCounts];
    [self.airPlayManager stopDiscovery];
    [self.refinarTask terminate];
    [self.associarTask terminate];
}

#pragma mark - O Música na janela

// Com o tocaTintas parado — nem a tocar nem em pausa —, a janela mostra o que
// o Música está a tocar: capa, artista, álbum, título (com ♫ à frente, para se
// saber de onde vem) e a barra de progresso. É sobretudo para as gravações: vê-se
// aqui o que está a entrar no ficheiro. Mal o tocaTintas toque alguma coisa sua,
// a janela volta a ser dele, e quem a escreve é o caminho de sempre.
//
// O Música avisa cada faixa nova, pausa e paragem pela notificação distribuída
// com.apple.Music.playerInfo; a ficha e a posição pedem-se-lhe nessa altura, a
// capa só quando a faixa muda. Entre avisos, a barra anda por um relógio local
// de um segundo, corrigido de cinco em cinco segundos pela posição verdadeira
// (salta-se para a frente, pára-se no meio). As audições do Música não contam
// para a base da fonoteca: não são ficheiros dela.

// Os botões de transporte controlam quem está à vista: com o Música na janela
// (o título com ♫), vão para ele; de resto, para o tocaTintas, como sempre.
// Para tocar uma faixa do tocaTintas com o Música à vista, escolhe-se na lista,
// ou pára-se o Música com ⏹️, que devolve a janela. O ⏸️ alterna, como no
// tocaTintas; o ⏮️ vai sempre à faixa anterior, também como no tocaTintas, e não
// ao início da faixa, como o do Música. A janela acompanha pelo aviso que o
// Música publica a cada mudança.
//
// É acção só dos botões: os comandos AppleScript do tocaTintas chamam os
// métodos de baixo directamente e continuam a ser dele.
- (void)botaoDeTransporte:(NSButton *)botao {
    if (self.pidDoMusicaDaLista && botao != self.playButton && botao != self.pauseButton) {
        // O Música toca uma linha da lista: o ⏹️, o ⏭️ e o ⏮️ são da lista, e
        // não dele (o «seguinte» do Música ia pela biblioteca fora).
        if (botao == self.stopButton)          [self stopButtonPressed];
        else if (botao == self.forwardButton)  [self forwardTrack];
        else if (botao == self.backwardButton) [self backwardTrack];
        return;
    }
    if (self.aMostrarOMusica) {
        NSString *comando = botao == self.playButton     ? @"play"
                          : botao == self.pauseButton    ? @"playpause"
                          : botao == self.stopButton     ? @"stop"
                          : botao == self.forwardButton  ? @"next track"
                          : botao == self.backwardButton ? @"previous track"
                          : nil;
        // Se o Música não responder, não se passa ao tocaTintas: tocar de
        // repente outra coisa surpreendia mais do que um clique sem efeito.
        if (comando && !ZPMusicCommand(comando)) {
            NSLog(@"[Música na janela] O Música não aceitou «%@».", comando);
        }
        return;
    }
    if (botao == self.playButton)          [self playButtonPressed];
    else if (botao == self.pauseButton)    [self pauseAudio];
    else if (botao == self.stopButton)     [self stopButtonPressed];
    else if (botao == self.forwardButton)  [self forwardTrack];
    else if (botao == self.backwardButton) [self backwardTrack];
}

static NSString *ZPTituloDoMusica(NSDictionary *m) {
    return [m[@"faixa"] intValue] > 0
        ? [NSString stringWithFormat:@"♫ %@. %@", m[@"faixa"], m[@"titulo"]]
        : [NSString stringWithFormat:@"♫ %@", m[@"titulo"]];
}

static NSString *ZPChaveDoMusica(NSDictionary *m) {
    return [NSString stringWithFormat:@"%@|%@|%@", m[@"artista"], m[@"album"], ZPTituloDoMusica(m)];
}

// Uma faixa do catálogo tocada sem estar na biblioteca do Música («URL track»)
// fica sempre com «played count» 0: o Música não lha guarda. Conta-a então o
// tocaTintas, pela regra dele (os mesmos 5 s das suas faixas), com o
// «fonoteca.py ouvir-musica», e a contagem que se mostra é a da base. As das
// estações também são assim. As rádios
// também são «URL track», mas sem duração. Uma que tenha contagem é porque o
// Música já a conta.
static BOOL ZPEDoCatalogo(NSDictionary *m) {
    return [m[@"classe"] isEqualToString:@"URL track"] && [m[@"duracao"] doubleValue] > 0.0
        && [m[@"ouvida"] integerValue] == 0 && [m[@"pid"] length] > 0;
}

- (void)comecarAMostrarOMusica {
    if (self.observadorDoMusicaNaJanela) return;
    __weak typeof(self) fraco = self;
    self.observadorDoMusicaNaJanela = [[NSDistributedNotificationCenter defaultCenter]
        addObserverForName:@"com.apple.Music.playerInfo"
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification *nota) {
        [fraco actualizarOMusicaNaJanela];
    }];
    [self actualizarOMusicaNaJanela];
}

- (void)actualizarOMusicaNaJanela {
    if ([self isPlaybackEngaged]) {
        [self deixarDeMostrarOMusica];
        return;
    }
    NSTimeInterval antes = NSProcessInfo.processInfo.systemUptime;
    NSDictionary *m = ZPMusicNowPlaying();
    if (self.isRecording && m[@"titulo"]) {
        [self.audioCapture registarPosicaoDoMusica:m demora:NSProcessInfo.processInfo.systemUptime - antes];
        // A marca da faixa também por aqui, se o aviso «Playing» a falhou: a
        // faixa 8 do «Uncle Anesthesia» (2026-12-16) ficou no WAV, com
        // posições, mas sem marca, e o processamento saltou-a. A repetida não
        // conta (pelo pid), e o início sai da posição, não da hora da marca.
        //
        // Mas só uma faixa ainda sem marca neste ficheiro, e no princípio. Na
        // passagem de faixa o Música chega a responder com a anterior, já no
        // fim: no «Raise» (2026-12-17), logo depois da marca de «Sandblasted»,
        // veio «Feel So Real» aos 280,27 s de 280,39; como não era a última
        // marcada, marcou-se outra vez, e a pergunta seguinte remarcou
        // «Sandblasted» aos 4,9 s. O processamento cortou uma faixa vazia e
        // partiu o encadeamento.
        if (self.observadorDoMusica && [m[@"posicao"] doubleValue] < 30.0
            && !([m[@"pid"] length] && [self.faixasMarcadasNaTOC containsObject:m[@"pid"]])) {
            [self marcarFaixaNaTOC:m];
        }
    }
    if ([self acompanharALinhaDoMusica:m]) return;   // a linha da lista acabou: segue a lista
    if (m && !self.pidDoMusicaDaLista) [self ouvirOQueOMusicaToca:m];
    // Sem resposta não é parado: fica o que está à vista, a barra segue pelo
    // relógio local, e volta-se a perguntar daqui a cinco segundos. Só à
    // terceira falha seguida se desiste — até ao próximo aviso do Música.
    // Antes, uma falha só bastava para a janela largar o Música até à faixa
    // seguinte, que numa obra longa podia ser muito tempo.
    if (!m && self.aMostrarOMusica && ++self.musicaFalhas < 3) {
        self.musicaTiques = 0;
        return;
    }
    self.musicaFalhas = 0;
    if (!m || [m[@"estado"] isEqualToString:@"stopped"] || !m[@"titulo"]) {
        if (self.aMostrarOMusica) {
            [self.progressBar setDoubleValue:0.0];
            [self deixarDeMostrarOMusica];
        }
        return;
    }

    BOOL doCatalogo = ZPEDoCatalogo(m);
    [self acompanharOCatalogo:doCatalogo ? m : nil];

    NSString *chave = ZPChaveDoMusica(m);
    BOOL faixaNova = !self.aMostrarOMusica || ![chave isEqualToString:self.musicaFaixaMostrada];
    if (faixaNova) {
        self.musicaFaixaMostrada = chave;
        [self associarA:m[@"artista"] titulo:m[@"titulo"]
                semente:[m[@"pid"] length] ? [@"musica:" stringByAppendingString:[m[@"pid"] uppercaseString]] : nil];
        // A tipografia só no que se mostra, como nas faixas dos ficheiros; o m
        // fica como o Música o deu, que é o que o catálogo e as chaves esperam.
        [self.artistLabel setStringValue:[self replaceSingleQuoteAndSmartQuotes:m[@"artista"]]];
        [self.albumLabel setStringValue:[self replaceSingleQuoteAndSmartQuotes:m[@"album"]]];
        self.playCountLabel.stringValue = @"";
        self.contagemDoCatalogo = nil;
        if (doCatalogo) [self lerContagemDoCatalogo:m];
        // Das faixas do catálogo e das estações («URL track») o Música dá a capa
        // da faixa anterior, durante a faixa inteira (visto em 2026-10: um DIIV
        // com a do Pygmalion dos Slowdive, a seguir um Beach House com a do
        // Oshin dos DIIV). A delas vem só do catálogo. Das outras, a mesma capa,
        // byte a byte, num álbum que é outro também é dessas: não se mostra.
        BOOL urlTrack = [m[@"classe"] isEqualToString:@"URL track"];
        NSData *dados = urlTrack ? nil : ZPMusicCurrentArtworkData();
        if (dados && [dados isEqualToData:self.capaDoMusicaDados] &&
            ![m[@"album"] isEqualToString:self.capaDoMusicaAlbum ?: @""]) {
            dados = nil;
        } else if (dados) {
            self.capaDoMusicaDados = dados;
            self.capaDoMusicaAlbum = m[@"album"];
        }
        NSImage *capa = dados ? [[NSImage alloc] initWithData:dados] : nil;
        [self mostrarCapa:capa doAlbum:m[@"album"]];   // sem ela, o CD genérico até chegar a do catálogo
        if (capa.size.width <= 0) {
            [self procurarCapaDoMusicaNoCatalogo:m[@"artista"] album:m[@"album"]
                                        titulo:m[@"titulo"] duracao:[m[@"duracao"] doubleValue] faixa:chave];
        }
    }

    // A cada pergunta: uma gravação que comece ou acabe a meio da faixa muda-o.
    BOOL tituloMudou = [self escreverTituloDoMusica:m chave:chave];

    // Escreve-se a cada pergunta, e não só ao mudar de faixa: o Música soma a
    // audição quando a faixa acaba, e a contagem nova aparece na pergunta
    // seguinte. Uma do catálogo mostra a da base, que chega à parte.
    NSNumber *ouvida = doCatalogo ? self.contagemDoCatalogo : m[@"ouvida"];
    if (ouvida) [self escreverContagemDoMusica:ouvida.integerValue];
    if (faixaNova || tituloMudou) [self actualizarAPaginaDoMusica];

    self.aMostrarOMusica = YES;
    // Também aqui: o título acima foi escrito ainda com aMostrarOMusica a NO, e
    // a marca de uma faixa que o Música toca por conta própria ficava até à seguinte.
    [self actualizarMarcaDaEstacao];
    self.musicaATocar = [m[@"estado"] isEqualToString:@"playing"];
    // Com o Música à vista, o ⏸️ é dele, e o verde também: pinta-se pelo
    // estado que o Música dá, venha a pausa do botão, do Música ou do teclado.
    // Só o aspecto — o isPlaybackPaused é do tocaTintas, e posto a YES aqui
    // faria o -isPlaybackEngaged largar o Música.
    [self updatePauseButtonAppearance:[m[@"estado"] isEqualToString:@"paused"]];
    self.musicaPosicao = [m[@"posicao"] doubleValue];
    self.musicaDuracao = [m[@"duracao"] doubleValue];
    self.musicaQuando = [NSDate date];
    self.musicaTiques = 0;
    [self desenharProgressoDoMusica];

    if (!self.relogioDoMusica) {
        __weak typeof(self) fraco = self;
        self.relogioDoMusica = [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *t) {
            __strong typeof(fraco) forte = fraco;
            if (!forte) { [t invalidate]; return; }
            if ([forte isPlaybackEngaged]) { [forte deixarDeMostrarOMusica]; return; }
            if (++forte.musicaTiques >= 5) {
                [forte actualizarOMusicaNaJanela];   // a posição verdadeira, de cinco em cinco segundos
            } else {
                [forte desenharProgressoDoMusica];
                [forte somarAoCatalogo];
            }
        }];
    }
}

- (void)desenharProgressoDoMusica {
    if (!self.aMostrarOMusica || self.musicaDuracao <= 0.0) return;
    double agora = self.musicaPosicao;
    if (self.musicaATocar) agora += -[self.musicaQuando timeIntervalSinceNow];
    [self.progressBar setDoubleValue:MIN(agora / self.musicaDuracao, 1.0) * 100.0];
}

// Há faixas em streaming — sobretudo as da reprodução automática, que não vêm
// de um álbum aberto — de que o Música não dá capa nenhuma: «count of
// artworks» é 0, por mais que se espere (visto em 2026-10, num Trifonov). Vai-se
// então buscá-la ao catálogo da Apple (ver ZPCatalogoDaApple), na loja do país
// do Mac, a 600 px. Sem nenhuma fica a imagem genérica: uma capa de outro disco
// engana mais do que nenhuma. Chega mais tarde: só se põe se a faixa à vista
// ainda for a mesma.
// O título do Música na janela. Durante uma gravação, com a posição da faixa no
// disco: «♫ 3/13 Fridays» — vê-se quanto falta do álbum que está a
// entrar no ficheiro. O Música dá-a nas faixas da biblioteca; nas do catálogo
// dá 0, e pede-se ao catálogo da Apple (chega depois). Só se escreve se mudou:
// a etiqueta desliza, e escrevê-la de novo recomeçava-a. Diz se mudou.
- (BOOL)escreverTituloDoMusica:(NSDictionary *)m chave:(NSString *)chave {
    NSString *titulo = ZPTituloDoMusica(m);
    if (self.isRecording) {
        if (![self.posicaoDoMusicaChave isEqualToString:chave]) {
            self.posicaoDoMusicaChave = chave;
            self.posicaoDoMusica = nil;
            NSInteger faixa = [m[@"faixa"] integerValue], total = [m[@"faixas"] integerValue];
            if (faixa > 0 && total >= faixa) {
                self.posicaoDoMusica = [NSString stringWithFormat:@"%ld/%ld", (long)faixa, (long)total];
            } else if ([m[@"album"] length]) {
                __weak typeof(self) fraco = self;
                [ZPCatalogoDaApple posicaoDe:m[@"artista"] album:m[@"album"] titulo:m[@"titulo"]
                                     duracao:[m[@"duracao"] doubleValue]
                                   concluido:^(NSInteger f, NSInteger n) {
                    __strong typeof(fraco) forte = fraco;
                    if (f <= 0 || !forte.aMostrarOMusica || ![forte.posicaoDoMusicaChave isEqualToString:chave]
                        || ![forte.musicaFaixaMostrada isEqualToString:chave]) return;
                    forte.posicaoDoMusica = [NSString stringWithFormat:@"%ld/%ld", (long)f, (long)n];
                    if ([forte escreverTituloDoMusica:m chave:chave]) [forte actualizarAPaginaDoMusica];
                }];
            }
        }
        if (self.posicaoDoMusica) {
            titulo = [NSString stringWithFormat:@"♫ %@ %@", self.posicaoDoMusica, m[@"titulo"]];
        }
    }
    NSString *mostrar = [self replaceSingleQuoteAndSmartQuotes:titulo];
    if ([self.titleLabel.stringValue isEqualToString:mostrar]) return NO;
    [self.titleLabel setStringValue:mostrar];
    [self actualizarMarcaDaEstacao];   // com o Música na janela, só se a faixa for da estação
    return YES;
}

#pragma mark - Capa que roda

// Meia volta da camada c em torno do eixo vertical, de «de» a «para» (radianos).
static void ZPRodarCamada(CALayer *c, CGFloat de, CGFloat para, NSString *curva,
                          CFTimeInterval duracao, void (^fim)(void)) {
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [CATransaction setCompletionBlock:fim];
    CABasicAnimation *a = [CABasicAnimation animationWithKeyPath:@"transform.rotation.y"];
    a.fromValue = @(de);
    a.toValue = @(para);
    a.duration = duracao;
    a.timingFunction = [CAMediaTimingFunction functionWithName:curva];
    c.transform = CATransform3DMakeRotation(para, 0, 1, 0);
    [c addAnimation:a forKey:@"rodar"];
    [CATransaction commit];
}

static id ZPConteudoDaCamada(NSImage *imagem, CGFloat escala) {
    return [imagem layerContentsForContentsScale:[imagem recommendedLayerContentsScale:escala]];
}

// A capa à vista (pedido do ZP a 2026-12-14). Todas as capas passam por aqui;
// sem capa (nil ou vazia) mostra-se o CD genérico. Ao mudar de álbum a capa dá
// meia volta em torno do eixo vertical, como um cartão: a antiga roda até ficar
// de perfil, troca-se, e a nova acaba a volta (dois quartos, porque meia volta
// seguida mostrava a nova ao espelho). Dentro do mesmo álbum não roda: troca-se
// sem animação, e a falta de capa numa faixa deixa ficar a do álbum. Roda
// também do CD genérico para a capa que chegue depois (a do catálogo, no Música).
//
// Os pedidos que chegam durante a rotação só mudam o destino: antes do meio, a
// nova entra no meio; depois, entra já. O coverArtView tem sempre a capa nova,
// para quem a lê (página «a tocar», notificação, «A tocar» do sistema); durante
// a rotação está escondido, e o que se vê é uma camada própria por cima — a do
// NSImageView é do AppKit, que lhe mexe no anchorPoint e na transformação.
- (void)mostrarCapa:(NSImage *)capa doAlbum:(NSString *)album {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self mostrarCapa:capa doAlbum:album]; });
        return;
    }
    BOOL generica = capa.size.width <= 0;
    // Sem álbum, o «álbum» é a faixa: roda a cada faixa, mas não duas vezes na mesma.
    NSString *chave = album.length && ![album isEqualToString:@"Unknown Album"] ? album : self.currentTrackURL.path;
    BOOL mesmoAlbum = chave.length && [chave isEqualToString:self.albumDaCapa];
    NSImageView *vista = self.coverArtView;
    NSImage *antiga = vista.image;
    if (generica && mesmoAlbum && antiga) return;   // fica a do álbum (ou o CD que lá está)
    NSImage *nova = generica ? [NSImage imageNamed:@"placeholder"] : capa;
    BOOL eraGenerica = self.capaEhGenerica;
    self.albumDaCapa = chave;
    self.capaEhGenerica = generica;
    vista.image = nova;

    CGFloat escala = vista.window.backingScaleFactor ?: 2.0;
    if (self.capaGiratoria) {   // já a rodar: muda só o destino
        if (self.capaPassouOMeio) {
            self.capaGiratoria.layer.sublayers.firstObject.contents = ZPConteudoDaCamada(nova, escala);
        }
        return;
    }
    BOOL rodar = antiga && antiga != nova
              && (!mesmoAlbum || eraGenerica != generica)
              && !(generica && eraGenerica)                       // de CD genérico para CD genérico, nada
              && (vista.window.occlusionState & NSWindowOcclusionStateVisible)
              && !NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion;
    if (!rodar) return;

    // O palco: uma vista que hospeda camadas, com perspectiva, no lugar da capa.
    NSView *palco = [[NSView alloc] initWithFrame:vista.frame];
    CALayer *raiz = [CALayer layer];
    palco.layer = raiz;
    palco.wantsLayer = YES;
    CATransform3D perspectiva = CATransform3DIdentity;
    perspectiva.m34 = -1.0 / 400.0;
    raiz.sublayerTransform = perspectiva;
    CALayer *face = [CALayer layer];
    face.frame = (CGRect){CGPointZero, vista.bounds.size};
    face.contentsGravity = kCAGravityResizeAspect;
    face.contentsScale = escala;
    face.contents = ZPConteudoDaCamada(antiga, escala);
    [raiz addSublayer:face];
    [vista.superview addSubview:palco positioned:NSWindowAbove relativeTo:vista];
    vista.hidden = YES;
    self.capaGiratoria = palco;
    self.capaPassouOMeio = NO;

    const CFTimeInterval quarto = 0.25;   // meio segundo a volta inteira
    // Para a frente, o lado direito afasta-se; depois do ⏮️, o esquerdo.
    BOOL paraTras = self.capaParaTrasDe && [self.capaParaTrasDe isEqual:self.currentTrackURL];
    self.capaParaTrasDe = nil;
    const CGFloat sentido = paraTras ? -1.0 : 1.0;
    __weak typeof(self) fraco = self;
    ZPRodarCamada(face, 0, sentido * M_PI_2, kCAMediaTimingFunctionEaseIn, quarto, ^{
        __strong typeof(fraco) forte = fraco;
        if (!forte) return;
        forte.capaPassouOMeio = YES;
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        face.contents = ZPConteudoDaCamada(forte.coverArtView.image, escala);   // a mais recente
        [CATransaction commit];
        ZPRodarCamada(face, -sentido * M_PI_2, 0, kCAMediaTimingFunctionEaseOut, quarto, ^{
            __strong typeof(fraco) forte2 = fraco;
            forte2.coverArtView.hidden = NO;
            [palco removeFromSuperview];
            if (forte2.capaGiratoria == palco) forte2.capaGiratoria = nil;
        });
    });
}

- (void)procurarCapaDoMusicaNoCatalogo:(NSString *)artista album:(NSString *)album
                                titulo:(NSString *)titulo duracao:(double)duracao faixa:(NSString *)chave {
    if (album.length == 0) return;
    __weak typeof(self) fraco = self;
    [ZPCatalogoDaApple capaDe:artista album:album titulo:titulo duracao:duracao concluido:^(NSData *dados) {
        NSImage *capa = dados ? [[NSImage alloc] initWithData:dados] : nil;
        __strong typeof(fraco) forte = fraco;
        if (capa.size.width > 0 && forte.aMostrarOMusica && [forte.musicaFaixaMostrada isEqualToString:chave]) {
            [forte mostrarCapa:capa doAlbum:album];
            [forte actualizarAPaginaDoMusica];
        }
    }];
}

// A página «a tocar» também acompanha o Música: escreve-se a cada faixa nova,
// e outra vez quando chegam a capa do catálogo ou a contagem da base, que vêm
// depois. Sai do que está à vista, como a do tocaTintas.
- (void)actualizarAPaginaDoMusica {
    dispatch_async(ZPFilaDaPaginaATocar(), ^{
        [self generateNowPlayingPage];
    });
}

// O 0 também se mostra: é por ele que se sabe que é a primeira vez.
- (void)escreverContagemDoMusica:(NSInteger)ouvida {
    if (ouvida <= 0) {
        self.playCountLabel.stringValue = NSLocalizedString(@"Played 0 times", @"Play count label when never played");
    } else if (ouvida == 1) {
        self.playCountLabel.stringValue = NSLocalizedString(@"Played 1 time", @"Play count label when played at least once");
    } else {
        self.playCountLabel.stringValue = [NSString stringWithFormat:
            NSLocalizedString(@"Played %@ times", @"Play count label when played more than once"), @(ouvida)];
    }
}

#pragma mark - Faixas do catálogo

// Uma faixa do catálogo conta pela regra das do tocaTintas: kPlayCountThreshold
// segundos a tocar (as pausas não contam), uma vez por cada vez que se toca. O
// tempo soma-se a cada pergunta ao Música e a cada segundo do relógio da barra.
//
// A audição em curso fica também nas preferências, a cada segundo: o Música
// continua a tocar quando o tocaTintas reinicia, e sem isto a mesma audição
// contava outra vez 5 s depois (visto em 2026-10). Reiniciar é como uma pausa:
// a mesma faixa, sem ter voltado atrás, continua a audição que lá está — o que
// já tinha tocado soma, e o que já tinha contado não volta a contar.
static NSString * const kZPAudicaoDoCatalogoKey = @"ZPAudicaoDoCatalogo";

// m é a faixa do catálogo que está a tocar, ou nil se não é nenhuma. Chama-se
// antes de musicaPosicao/musicaQuando mudarem: ainda dizem onde ia a anterior.
- (void)acompanharOCatalogo:(nullable NSDictionary *)m {
    [self somarAoCatalogo];
    NSDictionary *f = self.faixaDoCatalogo;
    if (f) {
        BOOL outra = ![m[@"pid"] isEqualToString:f[@"pid"]];
        // A mesma faixa de volta ao princípio: repetida, ou ⏮.
        BOOL deVolta = !outra && [m[@"posicao"] doubleValue] + 10.0 < [self posicaoEstimadaDoMusica];
        if (outra || deVolta) self.faixaDoCatalogo = nil;
    }
    if (m && !self.faixaDoCatalogo) {
        self.faixaDoCatalogo = m;
        self.catalogoOuvido = 0.0;
        self.catalogoContado = NO;
        [self retomarAudicaoDoCatalogo:m];
    }
    self.catalogoATocar = m && [m[@"estado"] isEqualToString:@"playing"];
    self.catalogoDesde = [NSDate date];
}

- (double)posicaoEstimadaDoMusica {
    double p = self.musicaPosicao;
    if (self.musicaATocar && self.musicaQuando) p += -[self.musicaQuando timeIntervalSinceNow];
    return p;
}

// A audição guardada, se for a desta faixa e ela não tiver voltado ao
// princípio (a mesma tolerância de 10 s do «deVolta» de -acompanharOCatalogo:).
// A da faixa anterior, ou de uma repetição, não serve: começa-se do zero.
- (void)retomarAudicaoDoCatalogo:(NSDictionary *)m {
    NSDictionary *a = [[NSUserDefaults standardUserDefaults] dictionaryForKey:kZPAudicaoDoCatalogoKey];
    if (![a[@"pid"] isEqual:m[@"pid"]] || [m[@"posicao"] doubleValue] + 10.0 < [a[@"posicao"] doubleValue]) return;
    self.catalogoOuvido = [a[@"ouvido"] doubleValue];
    self.catalogoContado = [a[@"contado"] boolValue];
    #ifdef DEBUG
    NSLog(@"[Fonoteca] %@ — %@ continua a audição de antes (%.1f s, %@)", m[@"artista"], m[@"titulo"],
          self.catalogoOuvido, self.catalogoContado ? @"já contada" : @"por contar");
    #endif
}

- (void)guardarAudicaoDoCatalogo {
    NSDictionary *f = self.faixaDoCatalogo;
    if (![f[@"pid"] length]) return;
    [[NSUserDefaults standardUserDefaults] setObject:@{ @"pid": f[@"pid"],
                                                        @"posicao": @([self posicaoEstimadaDoMusica]),
                                                        @"ouvido": @(self.catalogoOuvido),
                                                        @"contado": @(self.catalogoContado) }
                                              forKey:kZPAudicaoDoCatalogoKey];
}

// Junta o que tocou desde a última vez e, ao passar o limiar, conta.
- (void)somarAoCatalogo {
    NSDictionary *f = self.faixaDoCatalogo;
    if (!f) return;
    if (self.catalogoATocar && self.catalogoDesde) self.catalogoOuvido += -[self.catalogoDesde timeIntervalSinceNow];
    self.catalogoDesde = [NSDate date];
    BOOL conta = !self.catalogoContado && self.catalogoOuvido >= kPlayCountThreshold;
    if (conta) self.catalogoContado = YES;
    [self guardarAudicaoDoCatalogo];
    if (!conta) return;
    #ifdef DEBUG
    NSLog(@"[Fonoteca] %@ — %@ conta (%.1f s a tocar)", f[@"artista"], f[@"titulo"], self.catalogoOuvido);
    #endif
    __weak typeof(self) fraco = self;
    [self correrNaFonoteca:@[@"ouvir-musica", f[@"pid"], f[@"titulo"] ?: @"", f[@"artista"] ?: @"", f[@"album"] ?: @"",
                             [f[@"disco"] description] ?: @"0", [f[@"faixa"] description] ?: @"0",
                             [NSString stringWithFormat:@"%.3f", [f[@"duracao"] doubleValue]]]
                    depois:^(int estado) {
        if (estado == 0) [fraco lerContagemDoCatalogo:f];
    }];
}

// A contagem da faixa na base (a da música, se já estiver ligada a uma; a que
// ela juntou, se estiver pendente), e escreve-a se a faixa ainda estiver à
// vista. As colunas são as que o ouvir-musica gravou, tal como o Música as dá.
//
// A música procura-se por qualquer faixa do Música ligada a ela, não só pelas
// do catálogo: antes da primeira audição pelo catálogo não há linha dessas, e
// uma música que se tem, e já se ouviu, aparecia com 0 (o «Sicilia» de Nídia &
// Valentina, com 41, em 2026-10-30). O número da faixa não entra: nas do
// catálogo o Música dá 0, nas da biblioteca o verdadeiro.
- (void)lerContagemDoCatalogo:(NSDictionary *)f {
    NSString *chave = ZPChaveDoMusica(f);
    // Em NFC, como a base: o SQLite compara byte a byte, e o Música tanto dá
    // «ö» composto como decomposto, conforme a etiqueta. Com as duas formas
    // misturadas, a Zauberflöte do Östman aparecia com 0 audições tendo 2
    // (2026-11-05).
    NSString *(^nfc)(NSString *) = ^NSString *(NSString *s) { return s.precomposedStringWithCanonicalMapping ?: @""; };
    NSArray *args = @[nfc(f[@"artista"]), nfc(f[@"album"]), nfc(f[@"titulo"]), @([f[@"faixa"] integerValue]),
                      @([f[@"duracao"] doubleValue])];
    dispatch_async(self.filaDaFonoteca, ^{
        if (![self abrirFonoteca]) return;
        NSNumber *n = ZPFonotecaValor(self.fonoteca,
            "SELECT COALESCE("
            " (SELECT c.n FROM faixas_musica fm JOIN contagens c ON c.musica = fm.musica"
            "   WHERE fm.artista = ?1 AND fm.album = ?2 AND fm.titulo = ?3 AND ABS(fm.duracao - ?5) < 1.0"
            "   ORDER BY fm.tipo = 'catalogo' DESC LIMIT 1),"
            " (SELECT fm.contagem_inicial FROM faixas_musica fm WHERE fm.tipo = 'catalogo' AND fm.artista = ?1"
            "   AND fm.album = ?2 AND fm.titulo = ?3 AND fm.faixa = ?4 AND ABS(fm.duracao - ?5) < 1.0 LIMIT 1))", args);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!self.aMostrarOMusica || ![chave isEqualToString:self.musicaFaixaMostrada]) return;
            self.contagemDoCatalogo = n ?: @0;
            [self escreverContagemDoMusica:self.contagemDoCatalogo.integerValue];
            [self actualizarAPaginaDoMusica];
        });
    });
}

// Não apaga o que está à vista: quem vier a seguir (o tocaTintas a tocar, ou o
// Música outra vez) escreve por cima. Uma faixa do catálogo que estava a tocar
// fecha-se aqui, com o que tocou até agora.
- (void)deixarDeMostrarOMusica {
    [self somarAoCatalogo];
    self.faixaDoCatalogo = nil;
    [self.relogioDoMusica invalidate];
    self.relogioDoMusica = nil;
    self.aMostrarOMusica = NO;
    self.musicaFaixaMostrada = nil;
    self.musicaFalhas = 0;
    // Numa estação mista o título da faixa de ficheiro é escrito ainda com o
    // Música na janela, e a marca da estação não entrava: põe-se agora.
    [self actualizarMarcaDaEstacao];
    // A janela volta ao tocaTintas, e o ⏸️ com ela: o verde de uma pausa do
    // Música não pode ficar.
    [self updatePauseButtonAppearance:self.isPlaybackPaused];
}

#pragma mark - Motor conforme a saída

// O leitor espacial (ZPLeitorEspacial) não segue a saída do sistema como o
// AVAudioPlayer: o renderer fica preso ao dispositivo onde começou. Tirados os
// AirPods a meio de uma faixa, o relógio continuava a andar e não saía som
// nenhum — nem para a ponte, nem para o cava (2026-11-06). Por isso, quando a
// saída muda e o leitor em curso é da classe errada para ela, troca-se: um
// leitor novo da classe certa, na mesma posição, a tocar ou em pausa como
// estava. Serve também o outro sentido: ligados os AirPods a meio de uma faixa,
// o áudio espacial fica logo disponível.
//
// Só os formatos do AVAudioPlayer; WavPack, APE e Opus vão pela AudioQueue, que
// segue a saída do sistema.
- (void)acertarMotorASaida {
    AVAudioPlayer *actual = self.audioPlayer;
    NSURL *faixa = self.currentTrackURL;
    if (!actual || !faixa) return;
    BOOL espacial = [actual isKindOfClass:[ZPLeitorEspacial class]];
    BOOL bluetooth = ZPSaidaEBluetooth();
    if (espacial == bluetooth) return;

    BOOL aTocar = actual.isPlaying;
    NSTimeInterval posicao = actual.currentTime;
    Class leitor = bluetooth ? [ZPLeitorEspacial class] : [AVAudioPlayer class];
    NSError *erro = nil;
    AVAudioPlayer *novo = [[leitor alloc] initWithContentsOfURL:faixa error:&erro];
    if (!novo) {
        NSLog(@"[Motor] Não consegui passar «%@» para %@: %@", faixa.lastPathComponent,
              NSStringFromClass(leitor), erro.localizedDescription);
        return;
    }
    NSLog(@"[Motor] Saída %@: «%@» passa para %@ aos %.1f s%@.", bluetooth ? @"Bluetooth" : @"local",
          faixa.lastPathComponent, NSStringFromClass(leitor), posicao, aTocar ? @"" : @" (em pausa)");
    actual.delegate = nil;   // o fim do antigo não pode avançar a lista
    [actual stop];
    novo.delegate = self;
    [novo prepareToPlay];
    novo.currentTime = posicao;
    self.audioPlayer = novo;
    if (aTocar) [novo play];
}

#pragma mark - Centro A tocar

// O tocaTintas apresenta-se ao sistema como leitor: o que toca aparece no «A
// tocar» do Centro de Controlo, e os comandos dos AirPods (apertar a haste,
// tirá-los dos ouvidos) e as teclas ⏯ ⏭ ⏮ do teclado chegam até ele. Sem isto
// o macOS 27 também escondia, para o tocaTintas, o «Espacializar estéreo» dos
// AirPods — a hipótese que levou a fazê-lo (2026-11-06).
//
// Os comandos vão pelos mesmos caminhos do resto: com o Música à vista na janela
// vão para ele, como os botões (-botaoDeTransporte:); senão, pelos comandos
// AppleScript do tocaTintas, que já fazem o que os botões fazem. Saltar para uma
// posição não se oferece: o tocaTintas não o sabe fazer.
//
// Parado, o tocaTintas sai do «A tocar», para o sistema dar as teclas a quem
// estiver de facto a tocar (o Música, tipicamente).

- (void)configurarAgoraATocar {
    __weak typeof(self) fraco = self;
    ZPAgoraATocarConfigurar(^BOOL(NSString *comando) {
        __strong typeof(fraco) forte = fraco;
        if (!forte) return NO;
        // Os nomes do tocaTintas e do Música são os mesmos.
        if (forte.aMostrarOMusica) return ZPMusicCommand(comando);
        [forte executarComandoAppleScript:comando];
        return YES;
    });

    // O título e a capa chegam depois do arranque (as etiquetas lêem-se fora do
    // thread principal), por isso há também um relógio. É barato: compara uma
    // assinatura e só escreve no sistema quando ela muda.
    self.relogioAgoraATocar = [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *t) {
        __strong typeof(fraco) forte = fraco;
        if (!forte) { [t invalidate]; return; }
        [forte actualizarAgoraATocar];
    }];
    [self actualizarAgoraATocar];
}

- (void)actualizarAgoraATocar {
    FourCharCode estado = [self scriptPlayerState];

    if (estado == 'TtSs') {
        if (self.assinaturaAgoraATocar) {
            ZPAgoraATocarLimpar();
            self.assinaturaAgoraATocar = nil;
            self.posicaoAgoraATocar = 0.0;
        }
        return;
    }

    BOOL aTocar = (estado == 'TtSp');
    double posicao = 0.0, duracao = 0.0;
    BOOL temRelogio = [self currentPlaybackTime:&posicao duration:&duracao];
    // A mesma faixa de volta ao princípio (repetição, ⏮): a assinatura não muda,
    // mas o sistema tem de saber, senão continua a contar para lá do fim.
    if (temRelogio && aTocar && posicao + 2.0 < self.posicaoAgoraATocar) self.assinaturaAgoraATocar = nil;
    // Em pausa, o AudioQueue não dá relógio: fica a última posição conhecida.
    if (temRelogio && (aTocar || posicao > 0.0)) self.posicaoAgoraATocar = posicao;

    NSString *titulo = [self tituloSemMarca];
    NSString *artista = self.artistLabel.stringValue ?: @"";
    NSString *album = self.albumLabel.stringValue ?: @"";
    NSImage *capa = self.coverArtView.image;
    NSString *assinatura = [NSString stringWithFormat:@"%@|%@|%@|%d|%.0f|%p",
                            titulo, artista, album, aTocar, duracao, capa];
    if ([assinatura isEqualToString:self.assinaturaAgoraATocar]) return;
    self.assinaturaAgoraATocar = assinatura;

    ZPAgoraATocarPublicar(titulo, artista, album, duracao, self.posicaoAgoraATocar, aTocar, capa);
}

#pragma mark - AppleScript

// O dicionário está no tocaTintas.sdef. Os comandos chegam pelo
// ZPComandoAppleScript (no fim deste ficheiro) e fazem exactamente o que os
// botões fazem, pelos mesmos métodos; as propriedades da aplicação lêem-se e
// escrevem-se aqui, porque o ZPPrincipal é o delegado da NSApplication.
// Tudo corre no thread principal, como os cliques.

static NSSet<NSString *> *ZPChavesAppleScript(void) {
    static NSSet<NSString *> *chaves;
    static dispatch_once_t uma;
    dispatch_once(&uma, ^{
        chaves = [NSSet setWithArray:@[ @"scriptPlayerState", @"scriptPlayerPosition", @"scriptCurrentDuration",
                                        @"scriptCurrentTitle", @"scriptCurrentArtist", @"scriptCurrentAlbum",
                                        @"scriptCurrentPath", @"scriptShuffleEnabled", @"scriptRepeatEnabled",
                                        @"scriptRecording" ]];
    });
    return chaves;
}

- (BOOL)application:(NSApplication *)sender delegateHandlesKey:(NSString *)key {
    return [ZPChavesAppleScript() containsObject:key];
}

// Os códigos são os da enumeração «player states» do dicionário.
- (FourCharCode)scriptPlayerState {
    if (playbackState.isPlaying || self.audioPlayer.isPlaying) return 'TtSp';
    if (self.isPlaybackPaused) return 'TtSa';
    return 'TtSs';
}

// Em pausa, os motores de AudioQueue não dão relógio: a posição volta a 0
// até a reprodução retomar. É o mesmo limite que a barra de progresso tem.
- (double)scriptPlayerPosition {
    double agora = 0.0, duracao = 0.0;
    return [self currentPlaybackTime:&agora duration:&duracao] ? agora : 0.0;
}

- (double)scriptCurrentDuration {
    double agora = 0.0, duracao = 0.0;
    return [self currentPlaybackTime:&agora duration:&duracao] ? duracao : 0.0;
}

- (NSString *)scriptCurrentTitle  { return [self tituloSemMarca]; }
- (NSString *)scriptCurrentArtist { return self.artistLabel.stringValue ?: @""; }
- (NSString *)scriptCurrentAlbum  { return self.albumLabel.stringValue ?: @""; }

- (NSString *)scriptCurrentPath {
    return ([self scriptPlayerState] != 'TtSs' && self.currentTrackURL.isFileURL) ? self.currentTrackURL.path : @"";
}

// Os três interruptores mudam-se pelos botões, para o aspecto deles
// acompanhar; e só quando o valor pedido é outro, porque cada botão alterna.
- (BOOL)scriptShuffleEnabled { return self.isShuffleModeActive || self.aleatorioSuspenso; }
- (void)setScriptShuffleEnabled:(BOOL)ligado {
    if (ligado != [self scriptShuffleEnabled]) [self shuffleTracks];
}

- (BOOL)scriptRepeatEnabled { return self.isRepeatModeActive; }
- (void)setScriptRepeatEnabled:(BOOL)ligado {
    if (ligado != self.isRepeatModeActive) [self repeatTracks];
}

- (BOOL)scriptRecording { return self.isRecording; }
- (void)setScriptRecording:(BOOL)ligado {
    if (ligado != self.isRecording) [self recordAudio];
}

// Os nomes são os dos comandos no dicionário.
- (void)executarComandoAppleScript:(NSString *)nome {
    FourCharCode estado = [self scriptPlayerState];
    if ([nome isEqualToString:@"play"]) {
        [self playButtonPressed];
    } else if ([nome isEqualToString:@"pause"]) {
        // O ⏸️ alterna: em pausa retomaria. O comando só pausa.
        if (estado == 'TtSp') [self pauseAudio];
    } else if ([nome isEqualToString:@"playpause"]) {
        if (estado == 'TtSp') [self pauseAudio];
        else [self playButtonPressed];
    } else if ([nome isEqualToString:@"stop"]) {
        [self stopButtonPressed];
    } else if ([nome isEqualToString:@"next track"]) {
        [self forwardTrack];
    } else if ([nome isEqualToString:@"previous track"]) {
        [self backwardTrack];
    } else if ([nome isEqualToString:@"start recording"]) {
        [self setScriptRecording:YES];
    } else if ([nome isEqualToString:@"stop recording"]) {
        [self setScriptRecording:NO];
    } else {
        NSLog(@"[AppleScript] Comando desconhecido: %@", nome);
    }
}

#pragma mark - Faixa adiantada em memória

// A ranhura do adiantamento leva uma faixa só: os bytes do ficheiro e o URL a
// que eles pertencem. Ler um ficheiro inteiro para memória enquanto a faixa
// anterior ainda toca é o que permite que a transição não espere pelo disco —
// que aqui é externo e tem a biblioteca toda —, nem para as etiquetas nem para
// o arranque.
//
// Tudo o que lhe toca passa por estes métodos, e todos eles fecham
// `@synchronized (self)`: o URL é escrito pela thread que pede o adiantamento, os
// bytes por uma fila de fundo, e os consumidores estão espalhados por quatro
// formatos. Antes disto só a escrita dos bytes é que estava trancada.
//
// O `prefetchGeneration` é o que amarra os bytes ao URL. Sem ele, uma leitura
// lançada para a faixa A que só terminasse depois de a ranhura já apontar para B
// — dois saltos seguidos no ⏭️, ou o disco a demorar — publicava os bytes de A
// por baixo do URL de B, e a seguir tocava-se A a pensar que era B. Cada leitura
// leva o número da geração em que nasceu e só publica se ele ainda for o
// corrente; quem mexe na ranhura faz o número avançar.

// Deita fora o que estiver adiantado e invalida a leitura que esteja a caminho.
#pragma mark - ReplayGain adiantado

// Porque é que isto vive ao lado do adiantamento das faixas, e não junto ao
// resto da leitura de etiquetas.
//
// O ganho é aplicado no tap do ZPAirPlayStreamer, à cabeça da cadeia: multiplica
// as amostras no instante em que são capturadas do BlackHole. Logo tem de estar
// no sítio ANTES de a primeira amostra da faixa nova lá passar — isto é, antes
// do -play. Chegar um décimo de segundo depois é ouvir o princípio da faixa com
// o ganho da anterior. Era o que acontecia: no FLAC a leitura das etiquetas só
// era pedida depois do -play, e ainda por cima reabria o ficheiro pelo caminho,
// com o -set_metadata_respond_all a arrastar a capa toda do disco atrás dela.
//
// A infra-estrutura para não pagar nada por isto já cá estava: o adiantamento lê
// a faixa seguinte enquanto a actual toca. Faltava-lhe adiantar isto também. Um
// ganho lido no -prefetchTrackAtURL:, na fila de utilidade e com uma faixa
// inteira de antecedência, custa zero na transição; a leitura síncrona aqui
// abaixo é o recurso para quem carrega numa faixa à sorte, que nunca chegou a
// ser adiantada.
//
// Só se lêem as etiquetas, e não os metadados todos: nada de capas. É a
// diferença entre uns milissegundos e um disco externo a servir megabytes.

static const ZPReplayGainLido kZPReplayGainVazio = { 0.0f, 0.0f, 0.0f, 0.0f, NO, NO };

// Um comentário Vorbis, no formato «CHAVE=VALOR». Serve o FLAC e o Opus, que
// usam as mesmas etiquetas. O valor do ganho vem como «-5.66 dB»; o -floatValue
// pára no espaço e é indiferente à localização, ao contrário do strtof, que
// segue o LC_NUMERIC e leria «-5,66» de outra maneira.
static void ZPAplicarComentarioVorbis(const char *bytes, size_t comprimento, ZPReplayGainLido *rg) {
    if (!bytes || comprimento == 0) return;

    // A entrada pode não vir terminada; copia-se com limite.
    char entrada[256];
    size_t n = MIN(comprimento, sizeof(entrada) - 1);
    memcpy(entrada, bytes, n);
    entrada[n] = '\0';

    const char *igual = strchr(entrada, '=');
    if (!igual) return;

    NSString *valor = [NSString stringWithUTF8String:igual + 1];
    if (!valor) return;

    if (strncasecmp(entrada, "REPLAYGAIN_TRACK_GAIN=", 22) == 0) {
        rg->trackGain = valor.floatValue;
        rg->lido = YES;
    } else if (strncasecmp(entrada, "REPLAYGAIN_TRACK_PEAK=", 22) == 0) {
        rg->trackPeak = valor.floatValue;
        rg->lido = YES;
    } else if (strncasecmp(entrada, "REPLAYGAIN_ALBUM_GAIN=", 22) == 0) {
        rg->albumGain = valor.floatValue;
        rg->lido = YES;
    } else if (strncasecmp(entrada, "REPLAYGAIN_ALBUM_PEAK=", 22) == 0) {
        rg->albumPeak = valor.floatValue;
        rg->lido = YES;
    }
}

// FLAC pela interface simples do libFLAC: lê os cabeçalhos dos blocos e salta
// por cima do que não interessa, portanto não toca na capa nem na tabela de
// procura. É outra coisa que o -set_metadata_respond_all do
// -extractAndDisplayFlacMetadataWithLibFLAC: — que continua a servir a interface
// — não pode ser.
static ZPReplayGainLido ZPLerReplayGainFlac(NSURL *url) {
    ZPReplayGainLido rg = kZPReplayGainVazio;

    FLAC__StreamMetadata *etiquetas = NULL;
    if (!FLAC__metadata_get_tags(url.path.fileSystemRepresentation, &etiquetas) || !etiquetas) {
        return rg;
    }

    const FLAC__StreamMetadata_VorbisComment *vc = &etiquetas->data.vorbis_comment;
    for (FLAC__uint32 i = 0; i < vc->num_comments; i++) {
        ZPAplicarComentarioVorbis((const char *)vc->comments[i].entry,
                                  (size_t)vc->comments[i].length, &rg);
    }

    FLAC__metadata_object_delete(etiquetas);
    return rg;
}

static ZPReplayGainLido ZPLerReplayGainOpus(NSURL *url, NSData *dados) {
    ZPReplayGainLido rg = kZPReplayGainVazio;

    int erro = 0;
    OggOpusFile *ficheiro = dados
        ? op_open_memory(dados.bytes, dados.length, &erro)
        : op_open_file(url.path.fileSystemRepresentation, &erro);
    if (erro != 0 || !ficheiro) return rg;

    const OpusTags *etiquetas = op_tags(ficheiro, -1);
    if (etiquetas) {
        for (int i = 0; i < etiquetas->comments; i++) {
            ZPAplicarComentarioVorbis(etiquetas->user_comments[i],
                                      (size_t)etiquetas->comment_lengths[i], &rg);
        }
    }

    op_free(ficheiro);
    return rg;
}

static ZPReplayGainLido ZPLerReplayGainWavPack(NSURL *url, NSData *dados) {
    ZPReplayGainLido rg = kZPReplayGainVazio;

    char erro[80];
    MemoryBuffer buffer = { .data = NULL, .size = 0, .pos = 0 };
    WavpackContext *wpc = NULL;

    if (dados) {
        buffer.data = dados.bytes;
        buffer.size = dados.length;
        wpc = WavpackOpenFileInputEx(&memoryReader, &buffer, NULL, erro, OPEN_TAGS, 0);
    } else {
        wpc = WavpackOpenFileInput(url.path.fileSystemRepresentation, erro, OPEN_TAGS, 0);
    }
    if (!wpc) return rg;

    struct { const char *chave; float *destino; } campos[] = {
        { "replaygain_track_gain", &rg.trackGain },
        { "replaygain_track_peak", &rg.trackPeak },
        { "replaygain_album_gain", &rg.albumGain },
        { "replaygain_album_peak", &rg.albumPeak },
    };

    for (size_t i = 0; i < sizeof(campos) / sizeof(campos[0]); i++) {
        char valor[64];
        int comprimento = WavpackGetTagItem(wpc, campos[i].chave, valor, sizeof(valor));
        if (comprimento <= 0) continue;
        NSString *texto = [NSString stringWithUTF8String:valor];
        if (!texto) continue;
        *(campos[i].destino) = texto.floatValue;
        rg.lido = YES;
    }

    WavpackCloseFile(wpc);
    return rg;
}

// Leitura de bytes por posição, ou da ranhura do adiantamento (o ficheiro já
// em memória) ou do próprio ficheiro, aos bocados. Num M4A que não foi
// adiantado o `moov` pode estar no fim; ler só os átomos de que se precisa é a
// diferença entre uns quilobytes e o ficheiro inteiro a vir do disco externo.
typedef struct {
    NSData *dados;
    NSFileHandle *ficheiro;
    unsigned long long tamanho;
} ZPLeitorDeBytes;

static NSData *ZPLerBytes(ZPLeitorDeBytes *leitor, unsigned long long posicao, NSUInteger comprimento) {
    if (posicao >= leitor->tamanho) return nil;
    if (comprimento > leitor->tamanho - posicao) comprimento = (NSUInteger)(leitor->tamanho - posicao);
    if (leitor->dados) {
        return [leitor->dados subdataWithRange:NSMakeRange((NSUInteger)posicao, comprimento)];
    }
    NSError *erro = nil;
    if (![leitor->ficheiro seekToOffset:posicao error:&erro]) return nil;
    return [leitor->ficheiro readDataUpToLength:comprimento error:&erro];
}

static uint32_t ZPBE32(const uint8_t *p) {
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | p[3];
}

// Uma etiqueta de ReplayGain pelo nome, como a leitura do AVAsset as reconhece:
// sem olhar a maiúsculas, com «_» ou espaço, e com ou sem prefixo
// («com.apple.iTunes.», «org.hydrogenaudio.replaygain.»). O valor do ganho vem
// como «-7.71 dB», e o -floatValue pára no espaço.
static void ZPAplicarEtiquetaReplayGain(NSString *nome, NSString *valor, ZPReplayGainLido *rg) {
    if (nome.length == 0 || valor.length == 0) return;
    NSString *chave = [[nome lowercaseString] stringByReplacingOccurrencesOfString:@" " withString:@"_"];
    float numero = valor.floatValue;
    if ([chave hasSuffix:@"replaygain_track_gain"])      { rg->trackGain = numero; rg->lido = YES; }
    else if ([chave hasSuffix:@"replaygain_track_peak"]) { rg->trackPeak = numero; rg->lido = YES; }
    else if ([chave hasSuffix:@"replaygain_album_gain"]) { rg->albumGain = numero; rg->lido = YES; }
    else if ([chave hasSuffix:@"replaygain_album_peak"]) { rg->albumPeak = numero; rg->lido = YES; }
}

// --- M4A: átomos moov/udta/meta/ilst/---- -----------------------------------
//
// O iTunes, o foobar2000 e o MusicBrainz Picard guardam o ReplayGain em itens
// «----» (livres) do ilst, cada um com três filhos: «mean» (o domínio, p. ex.
// com.apple.iTunes), «name» (REPLAYGAIN_TRACK_GAIN…) e «data» (o valor, em
// texto). Os limites servem para um ficheiro estragado não pôr isto a ler o
// disco inteiro: um moov com mais de 16 MB não é de música.

static const unsigned long long kZPMaxMoov = 16ull * 1024 * 1024;

// Procura, entre `inicio` e `fim`, um átomo do tipo dado. Devolve a posição do
// conteúdo (a seguir ao cabeçalho) e o fim do átomo.
static BOOL ZPProcurarAtomo(ZPLeitorDeBytes *leitor, unsigned long long inicio, unsigned long long fim,
                            const char tipo[4], unsigned long long *conteudo, unsigned long long *fimDoAtomo) {
    unsigned long long pos = inicio;
    while (pos + 8 <= fim) {
        NSData *cab = ZPLerBytes(leitor, pos, 16);
        if (cab.length < 8) return NO;
        const uint8_t *b = cab.bytes;
        unsigned long long tamanho = ZPBE32(b);
        unsigned long long cabecalho = 8;
        if (tamanho == 1) {
            if (cab.length < 16) return NO;
            tamanho = ((unsigned long long)ZPBE32(b + 8) << 32) | ZPBE32(b + 12);
            cabecalho = 16;
        } else if (tamanho == 0) {
            tamanho = fim - pos;          // até ao fim do contentor
        }
        if (tamanho < cabecalho || pos + tamanho > fim) return NO;
        if (memcmp(b + 4, tipo, 4) == 0) {
            *conteudo = pos + cabecalho;
            *fimDoAtomo = pos + tamanho;
            return YES;
        }
        pos += tamanho;
    }
    return NO;
}

static void ZPLerIlst(NSData *ilst, ZPReplayGainLido *rg) {
    const uint8_t *b = ilst.bytes;
    NSUInteger n = ilst.length, pos = 0;
    while (pos + 8 <= n) {
        uint32_t tamanho = ZPBE32(b + pos);
        if (tamanho < 8 || pos + tamanho > n) return;
        if (memcmp(b + pos + 4, "----", 4) == 0) {
            NSString *nome = nil, *valor = nil;
            NSUInteger sub = pos + 8, fim = pos + tamanho;
            while (sub + 8 <= fim) {
                uint32_t t = ZPBE32(b + sub);
                if (t < 8 || sub + t > fim) break;
                // «name» e «mean» têm 4 bytes de versão e flags; «data» tem 4
                // de tipo e 4 de localização antes do valor.
                if (memcmp(b + sub + 4, "name", 4) == 0 && t >= 12) {
                    nome = [[NSString alloc] initWithBytes:b + sub + 12 length:t - 12 encoding:NSUTF8StringEncoding];
                } else if (memcmp(b + sub + 4, "data", 4) == 0 && t >= 16) {
                    valor = [[NSString alloc] initWithBytes:b + sub + 16 length:t - 16 encoding:NSUTF8StringEncoding];
                }
                sub += t;
            }
            ZPAplicarEtiquetaReplayGain(nome, valor, rg);
        }
        pos += tamanho;
    }
}

static ZPReplayGainLido ZPLerReplayGainMP4(ZPLeitorDeBytes *leitor) {
    ZPReplayGainLido rg = kZPReplayGainVazio;
    unsigned long long moov = 0, fimMoov = 0;
    if (!ZPProcurarAtomo(leitor, 0, leitor->tamanho, "moov", &moov, &fimMoov)) return rg;
    if (fimMoov - moov > kZPMaxMoov) return rg;

    // O meta costuma estar em moov/udta/meta; há ficheiros com moov/meta.
    unsigned long long udta = 0, fimUdta = 0, meta = 0, fimMeta = 0;
    BOOL temMeta = NO;
    if (ZPProcurarAtomo(leitor, moov, fimMoov, "udta", &udta, &fimUdta)) {
        temMeta = ZPProcurarAtomo(leitor, udta, fimUdta, "meta", &meta, &fimMeta);
    }
    if (!temMeta) {
        temMeta = ZPProcurarAtomo(leitor, moov, fimMoov, "meta", &meta, &fimMeta);
    }
    if (!temMeta) return rg;

    // O meta é uma «full box»: 4 bytes de versão e flags antes dos filhos.
    unsigned long long ilst = 0, fimIlst = 0;
    if (!ZPProcurarAtomo(leitor, meta + 4, fimMeta, "ilst", &ilst, &fimIlst)) return rg;

    NSData *dados = ZPLerBytes(leitor, ilst, (NSUInteger)(fimIlst - ilst));
    if (dados.length == fimIlst - ilst) ZPLerIlst(dados, &rg);
    return rg;
}

// --- MP3: molduras TXXX do ID3v2 ---------------------------------------------
//
// Cada TXXX tem a codificação, uma descrição terminada em zero (o nome da
// etiqueta) e o valor. Só se lê a etiqueta do início do ficheiro: é onde o
// iTunes, o foobar2000 e o Picard a põem, e é a que o AVFoundation lê. A
// dessincronização (rara, e só em etiquetas antigas) faz desistir.

static NSString *ZPTextoID3(const uint8_t *p, NSUInteger n, uint8_t codificacao) {
    switch (codificacao) {
        case 0:  return [[NSString alloc] initWithBytes:p length:n encoding:NSISOLatin1StringEncoding];
        case 1:  return [[NSString alloc] initWithBytes:p length:n encoding:NSUTF16StringEncoding];   // com BOM
        case 2:  return [[NSString alloc] initWithBytes:p length:n encoding:NSUTF16BigEndianStringEncoding];
        case 3:  return [[NSString alloc] initWithBytes:p length:n encoding:NSUTF8StringEncoding];
        default: return nil;
    }
}

static void ZPLerTXXX(const uint8_t *p, NSUInteger n, ZPReplayGainLido *rg) {
    if (n < 2) return;
    uint8_t codificacao = p[0];
    const uint8_t *texto = p + 1;
    NSUInteger resto = n - 1;
    BOOL largo = (codificacao == 1 || codificacao == 2);

    // Fim da descrição: um zero (ou dois, alinhados, em UTF-16).
    NSUInteger corte = NSNotFound;
    for (NSUInteger i = 0; i + (largo ? 1 : 0) < resto; i += (largo ? 2 : 1)) {
        if (texto[i] == 0 && (!largo || texto[i + 1] == 0)) { corte = i; break; }
    }
    if (corte == NSNotFound) return;
    NSUInteger salto = corte + (largo ? 2 : 1);

    NSString *nome = ZPTextoID3(texto, corte, codificacao);
    NSString *valor = ZPTextoID3(texto + salto, resto - salto, codificacao);
    valor = [valor stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"\0 "]];
    ZPAplicarEtiquetaReplayGain(nome, valor, rg);
}

static ZPReplayGainLido ZPLerReplayGainID3(ZPLeitorDeBytes *leitor) {
    ZPReplayGainLido rg = kZPReplayGainVazio;
    NSData *cab = ZPLerBytes(leitor, 0, 10);
    if (cab.length < 10) return rg;
    const uint8_t *h = cab.bytes;
    if (memcmp(h, "ID3", 3) != 0) return rg;
    uint8_t versao = h[3], flags = h[5];
    if (versao < 3 || versao > 4) return rg;          // v2.2 (molduras de 3 letras) fica de fora
    if (flags & 0x80) return rg;                      // dessincronização
    NSUInteger tamanho = ((NSUInteger)(h[6] & 0x7F) << 21) | ((NSUInteger)(h[7] & 0x7F) << 14)
                       | ((NSUInteger)(h[8] & 0x7F) << 7)  |  (NSUInteger)(h[9] & 0x7F);
    if (tamanho == 0 || tamanho > 16 * 1024 * 1024) return rg;

    NSData *etiqueta = ZPLerBytes(leitor, 10, tamanho);
    if (etiqueta.length < tamanho) return rg;
    const uint8_t *b = etiqueta.bytes;
    NSUInteger pos = 0;

    if (flags & 0x40) {                               // cabeçalho alargado
        if (tamanho < 4) return rg;
        NSUInteger ext = (versao == 4)
            ? (((NSUInteger)(b[0] & 0x7F) << 21) | ((NSUInteger)(b[1] & 0x7F) << 14) | ((NSUInteger)(b[2] & 0x7F) << 7) | (b[3] & 0x7F))
            : (ZPBE32(b) + 4);
        pos = ext;
    }

    while (pos + 10 <= tamanho) {
        const uint8_t *f = b + pos;
        if (f[0] == 0) break;                         // enchimento
        NSUInteger t = (versao == 4)
            ? (((NSUInteger)(f[4] & 0x7F) << 21) | ((NSUInteger)(f[5] & 0x7F) << 14) | ((NSUInteger)(f[6] & 0x7F) << 7) | (f[7] & 0x7F))
            : ZPBE32(f + 4);
        if (t == 0 || pos + 10 + t > tamanho) break;
        if (memcmp(f, "TXXX", 4) == 0) ZPLerTXXX(f + 10, t, &rg);
        pos += 10 + t;
    }
    return rg;
}

static ZPReplayGainLido ZPLerReplayGainContentor(NSURL *url, NSData *dados, BOOL mp4) {
    ZPLeitorDeBytes leitor = { .dados = dados, .ficheiro = nil, .tamanho = dados.length };
    if (!dados) {
        NSError *erro = nil;
        leitor.ficheiro = [NSFileHandle fileHandleForReadingFromURL:url error:&erro];
        if (!leitor.ficheiro) return kZPReplayGainVazio;
        unsigned long long fim = 0;
        if (![leitor.ficheiro seekToEndReturningOffset:&fim error:&erro]) { [leitor.ficheiro closeFile]; return kZPReplayGainVazio; }
        leitor.tamanho = fim;
    }
    ZPReplayGainLido rg = mp4 ? ZPLerReplayGainMP4(&leitor) : ZPLerReplayGainID3(&leitor);
    [leitor.ficheiro closeFile];
    return rg;
}

// Os bytes vêm da ranhura do adiantamento quando lá estiverem: poupa a segunda
// ida ao disco. O FLAC fica de fora porque a interface simples do libFLAC só
// aceita caminhos — e é a que não lê a capa, que é o que aqui interessa.
//
// M4A e MP3 lêem-se aqui também, pelos átomos e molduras de cima. Antes ficavam
// para a leitura assíncrona do AVAsset no -extractAndDisplayMetadataFromURL:,
// e a faixa arrancava a 0 dB — 7 ou 8 dB acima do devido — até essa leitura
// chegar, junto com a capa: às vezes em 30 ms, às vezes em quatro segundos,
// conforme o disco externo e o thread principal. Ouvia-se no AirPlay como o
// ganho a entrar depois da música. A leitura do AVAsset continua lá e manda o
// mesmo valor outra vez, o que já não muda nada.
static ZPReplayGainLido ZPLerReplayGain(NSURL *url, NSData *dados) {
    NSString *extensao = url.pathExtension.lowercaseString;

    ZPReplayGainLido rg = kZPReplayGainVazio;
    if ([extensao isEqualToString:@"flac"])      rg = ZPLerReplayGainFlac(url);
    else if ([extensao isEqualToString:@"opus"]) rg = ZPLerReplayGainOpus(url, dados);
    else if ([extensao isEqualToString:@"wv"])   rg = ZPLerReplayGainWavPack(url, dados);
    else if ([extensao isEqualToString:@"m4a"] || [extensao isEqualToString:@"m4b"]
             || [extensao isEqualToString:@"mp4"])  rg = ZPLerReplayGainContentor(url, dados, YES);
    else if ([extensao isEqualToString:@"mp3"])  rg = ZPLerReplayGainContentor(url, dados, NO);
    else if ([extensao isEqualToString:@"ape"]) {
        // Etiquetas APEv2, do fim do ficheiro; os mesmos nomes que nos outros.
        NSDictionary<NSString *, NSData *> *itens = ZPLerEtiquetasAPEv2(url);
        for (NSString *chave in itens) {
            ZPAplicarEtiquetaReplayGain(chave, ZPTextoAPEv2(itens, chave), &rg);
        }
    }

    // Correu, e é isso que `pronto` quer dizer — mesmo para os formatos que aqui
    // não se lêem e mesmo para uma faixa sem etiquetas nenhumas. Quem receber
    // isto não tem de voltar ao disco à espera de melhor resposta.
    rg.pronto = YES;
    return rg;
}

- (void)discardPrefetchedTrack {
    @synchronized (self) {
        self.prefetchGeneration++;
        self.prefetchedTrackURL = nil;
        self.prefetchedData = nil;
        self.prefetchedGain = kZPReplayGainVazio;
    }
}

// Manda ler uma faixa para memória. Pedir a que já lá está não faz nada — é o
// que permite chamar isto sempre que alguma coisa mexe na fila, sem se estar a
// reler o mesmo ficheiro.
- (void)prefetchTrackAtURL:(NSURL *)trackURL {
    // Faixas de um CD não se adiantam. O AVAudioPlayer vai lendo a faixa em
    // curso do disco aos poucos; ler de uma vez os trinta e tal MB da seguinte
    // punha a cabeça óptica a servir as duas, e a que toca ficava sem dados —
    // ouviam-se os primeiros segundos e depois silêncio, com a barra a andar.
    if (!trackURL || ZPPidDaLinha(trackURL) || (self.cdVolumeURL && [trackURL.path hasPrefix:self.cdVolumeURL.path])) {
        [self discardPrefetchedTrack];
        return;
    }

    uint64_t geracao;
    @synchronized (self) {
        if ([self.prefetchedTrackURL isEqual:trackURL]) {
            return;
        }
        self.prefetchGeneration++;
        geracao = self.prefetchGeneration;
        self.prefetchedTrackURL = trackURL;
        self.prefetchedData = nil;  // os bytes que lá estavam são de outra faixa
        self.prefetchedGain = kZPReplayGainVazio;   // e o ganho também
    }

    // QOS_CLASS_UTILITY, e não a prioridade «background» que aqui estava: o
    // macOS estrangula deliberadamente a entrada e saída das threads de fundo
    // (IOPOL_THROTTLE), e isto tem prazo — a leitura tem de estar feita antes de
    // a faixa actual acabar. «Utility» continua a ser trabalho de segundo plano,
    // que não disputa a thread principal, mas sem o estrangulamento do disco.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSData *data = [NSData dataWithContentsOfURL:trackURL options:NSDataReadingMappedIfSafe error:nil];

        // E as etiquetas de ReplayGain, aqui e não no arranque da faixa. É este
        // o ponto do exercício: quando a transição chegar, o ganho já está
        // escolhido e o -primeReplayGainForTrack: não vai ao disco. Aqui há uma
        // faixa inteira de folga, e esta fila não disputa o thread principal.
        //
        // O `data` vai à frente de propósito, para o leitor de etiquetas do
        // WavPack e do Opus se servir dos bytes que acabaram de ser lidos em vez
        // de abrir o ficheiro outra vez.
        ZPReplayGainLido ganho = ZPLerReplayGain(trackURL, data);

        @synchronized (self) {
            if (self.prefetchGeneration != geracao) {
                return;  // a ranhura mudou de faixa enquanto se lia
            }
            self.prefetchedData = data;
            self.prefetchedGain = ganho;
        }
    });
}

// Os bytes desta faixa, se forem os que estão adiantados, sem esvaziar a
// ranhura. Serve a leitura de etiquetas do WavPack, que acontece mesmo antes de
// -playWavPack: os ir buscar a sério.
- (NSData *)prefetchedDataForTrack:(NSURL *)trackURL {
    @synchronized (self) {
        if (trackURL && [self.prefetchedTrackURL isEqual:trackURL]) {
            return self.prefetchedData;
        }
        return nil;
    }
}

// Como o anterior, mas esvaziando a ranhura: é assim que se arranca uma faixa.
// Devolver nil com a leitura ainda a meio é o que se quer — quem chama vai ao
// disco, e a leitura em curso deixa de interessar a alguém.
- (NSData *)takePrefetchedDataForTrack:(NSURL *)trackURL {
    @synchronized (self) {
        if (!trackURL || ![self.prefetchedTrackURL isEqual:trackURL]) {
            return nil;
        }
        NSData *data = self.prefetchedData;
        self.prefetchGeneration++;
        self.prefetchedTrackURL = nil;
        self.prefetchedData = nil;
        self.prefetchedGain = kZPReplayGainVazio;
        return data;
    }
}

// O ganho da faixa adiantada, se for esta a faixa e se a leitura já tiver
// chegado. Não esvazia a ranhura: quem a esvazia é o -takePrefetchedDataForTrack:
// que vem logo a seguir, e o -primeReplayGainForTrack: corre antes dele.
- (BOOL)prefetchedGainForTrack:(NSURL *)trackURL into:(ZPReplayGainLido *)saida {
    @synchronized (self) {
        if (!trackURL || ![self.prefetchedTrackURL isEqual:trackURL]) return NO;
        ZPReplayGainLido ganho = self.prefetchedGain;
        if (!ganho.pronto) return NO;   // a leitura ainda vem a caminho
        if (saida) *saida = ganho;
        return YES;
    }
}

// Põe o ganho desta faixa no streamer ANTES de ela começar a tocar.
//
// Tem de ser chamado à cabeça de cada -handle…Playback:, antes do
// -takePrefetchedDataForTrack: (que esvazia a ranhura) e antes de o leitor
// arrancar. Chegar depois do -play é o defeito que isto existe para corrigir.
//
// Repara que se empurra sempre, mesmo quando não se leu nada: uma faixa sem
// etiquetas de ReplayGain quer 0 dB — ganho unitário —, e não o ganho da faixa
// anterior. Era esse o outro meio do problema: os campos eram postos a zero mas
// nunca empurrados, portanto o streamer ficava com o valor antigo até chegar um
// push novo, que numa faixa sem etiquetas não chegava nunca.
- (void)primeReplayGainForTrack:(NSURL *)trackURL {
    if (!trackURL) return;

    ZPReplayGainLido ganho;
    NSDictionary *faixaDoCD = self.cdFaixas[trackURL.path];
    if (faixaDoCD) {
        // Faixa de um CD: o disco não tem etiquetas, mas se estiver na fonoteca
        // o ficheiro ripado tem — e o áudio é o mesmo, portanto o ganho
        // também. Sem ele fica a 0 dB.
        NSURL *flac = faixaDoCD[@"ficheiro"];
        ganho = flac ? ZPLerReplayGain(flac, nil) : kZPReplayGainVazio;
        ganho.pronto = YES;
        #ifdef DEBUG
        NSLog(@"[ReplayGain] %@ (CD): %@.", trackURL.lastPathComponent,
              flac ? [NSString stringWithFormat:@"ganho de %@", flac.lastPathComponent] : @"disco fora da fonoteca, 0 dB");
        #endif
    } else if ([self prefetchedGainForTrack:trackURL into:&ganho]) {
        #ifdef DEBUG
        NSLog(@"[ReplayGain] %@: ganho vindo do adiantamento, sem ir ao disco (%@).",
              trackURL.lastPathComponent, ganho.lido ? @"com etiquetas" : @"sem etiquetas");
        #endif
    } else {
        // Faixa que não foi adiantada — um clique numa qualquer da lista. Só as
        // etiquetas, que é uma leitura pequena; a capa e o resto continuam a vir
        // depois, pelo caminho do costume.
        ganho = ZPLerReplayGain(trackURL, [self prefetchedDataForTrack:trackURL]);
        #ifdef DEBUG
        NSLog(@"[ReplayGain] %@: etiquetas lidas no arranque (faixa não adiantada).",
              trackURL.lastPathComponent);
        #endif
    }

    self.replayGainValue      = ganho.trackGain;
    self.replayGainPeak       = ganho.trackPeak;
    self.replayGainAlbumValue = ganho.albumGain;
    self.replayGainAlbumPeak  = ganho.albumPeak;
    [self pushReplayGainToStreamer];
}

// Qual é a faixa que vem a seguir à actual, na fila que estiver em vigor. É a
// mesma conta que -playNextTrack faz para andar para a frente, e tem de ser: o
// adiantamento é uma aposta, e uma aposta noutra faixa não serve para nada.
- (NSURL *)upcomingTrackURL {
    NSArray<NSURL *> *lista = [self currentPlaybackList];
    if (lista.count == 0) {
        return nil;
    }

    // Sem faixa escolhida ainda, a seguinte é a primeira: assim o primeiro ▶️
    // também arranca de memória.
    NSInteger actual = self.currentTrackIndex;
    if (actual < 0 || actual >= (NSInteger)lista.count) {
        actual = -1;
    }

    if (self.isShuffleModeActive) {
        if ([self haListaCorrente] && actual + 1 >= (NSInteger)lista.count) return [self baralhoDoProximoCiclo].firstObject;
        return lista[(actual + 1) % (NSInteger)lista.count];
    }

    NSInteger seguinte = actual + 1;
    if (seguinte >= (NSInteger)lista.count) {
        // Fim da biblioteca: só há faixa seguinte se o repetir estiver ligado.
        return self.isRepeatModeActive ? lista.firstObject : nil;
    }
    return lista[seguinte];
}

// Adianta a faixa que vier a seguir à actual. Chamado de todos os sítios que
// possam mudar quem é essa faixa: ao arrancar uma música, ao saltar de uma para
// a outra, ao ligar ou desligar o aleatório e o repetir, e ao recarregar a
// biblioteca.
- (void)prefetchNextTrack {
    [self prefetchTrackAtURL:[self upcomingTrackURL]];
}

@end



#pragma mark - Comandos AppleScript

// A classe que o tocaTintas.sdef dá a todos os comandos. Não faz nada sozinha:
// entrega o nome do comando ao ZPPrincipal, que o executa como um clique.
@interface ZPComandoAppleScript : NSScriptCommand
@end

@implementation ZPComandoAppleScript

- (id)performDefaultImplementation {
    ZPPrincipal *controlador = (ZPPrincipal *)NSApp.delegate;
    if (![controlador isKindOfClass:[ZPPrincipal class]]) {
        self.scriptErrorNumber = errAEEventNotHandled;
        return nil;
    }
    [controlador executarComandoAppleScript:self.commandDescription.commandName];
    return nil;
}

@end
