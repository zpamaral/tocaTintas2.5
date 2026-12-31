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
//  ZPAudioCapture.m
//  tocaTintas
//
//  Created by J. Pedro Sousa do Amaral on 14/11/2026.
//
#import "ZPAudioCapture.h"
#import "PreferencesWindowController.h"
#import "ZPPosGravacao.h"
#import "ZPTampaoAtrasado.h"
#import <AppKit/AppKit.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreAudio/CoreAudio.h>
#import <CoreAudio/AudioHardwareTapping.h>
#import <CoreAudio/CATapDescription.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreMotion/CoreMotion.h>
#import <mach/mach_time.h>
#import <libproc.h>

NSString * const kZPAudioCaptureWarningNotification = @"ZPAudioCaptureWarning";
NSString * const kZPAudioCaptureProcessedNotification = @"ZPAudioCaptureProcessed";

// Vigia do seguimento da cabeça: janelas de meio segundo, as últimas 40
// (20 s). Ver -vigiarJanelaComEsquerda:direita:.
enum { kZPJanelasVigia = 40 };

// RIFF (12) + fmt  (24) + fact (12) + cabeçalho de data (8). O troço «fact» é
// exigido pela norma para formatos que não sejam PCM inteiro; sem ele há
// leitores esquisitos que recusam WAV de vírgula flutuante.
enum { kZPWavHeaderSize = 56 };   // constante de compilação: serve de dimensão do vector

// Substring do nome do dispositivo de loopback. É o mesmo BlackHole para onde a
// saída do sistema aponta; o nome exacto («BlackHole 16ch») pode mudar com a
// versão ou com o número de canais, daí procurar-se por pedaço.
static NSString * const kZPLoopbackNameSubstring = @"BlackHole";

// Procura o dispositivo de loopback entre os que têm pelo menos dois canais de entrada.
AudioDeviceID ZPLoopbackAudioDevice(void) {
    AudioObjectPropertyAddress devicesAddr = (AudioObjectPropertyAddress) {
        .mSelector = kAudioHardwarePropertyDevices,
        .mScope    = kAudioObjectPropertyScopeGlobal,
        .mElement  = kAudioObjectPropertyElementMain
    };

    UInt32 dataSize = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &devicesAddr, 0, NULL, &dataSize) != noErr
        || dataSize == 0) {
        return kAudioObjectUnknown;
    }

    AudioDeviceID *ids = (AudioDeviceID *)malloc(dataSize);
    if (!ids) {
        return kAudioObjectUnknown;
    }
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &devicesAddr, 0, NULL, &dataSize, ids) != noErr) {
        free(ids);
        return kAudioObjectUnknown;
    }

    AudioDeviceID encontrado = kAudioObjectUnknown;
    UInt32 total = dataSize / sizeof(AudioDeviceID);

    for (UInt32 i = 0; i < total && encontrado == kAudioObjectUnknown; ++i) {
        // Tem canais de ENTRADA? O BlackHole tem os dois lados; só nos serve a entrada.
        UInt32 streamsSize = 0;
        AudioObjectPropertyAddress streamAddr = (AudioObjectPropertyAddress) {
            .mSelector = kAudioDevicePropertyStreamConfiguration,
            .mScope    = kAudioDevicePropertyScopeInput,
            .mElement  = kAudioObjectPropertyElementMain
        };
        if (AudioObjectGetPropertyDataSize(ids[i], &streamAddr, 0, NULL, &streamsSize) != noErr || streamsSize == 0) {
            continue;
        }
        AudioBufferList *lista = (AudioBufferList *)malloc(streamsSize);
        if (!lista) {
            continue;
        }
        if (AudioObjectGetPropertyData(ids[i], &streamAddr, 0, NULL, &streamsSize, lista) != noErr) {
            free(lista);
            continue;
        }
        UInt32 canais = 0;
        for (UInt32 b = 0; b < lista->mNumberBuffers; ++b) {
            canais += lista->mBuffers[b].mNumberChannels;
        }
        free(lista);
        if (canais < 2) {
            continue;
        }

        CFStringRef nameRef = NULL;
        UInt32 nameSize = sizeof(nameRef);
        AudioObjectPropertyAddress nameAddr = (AudioObjectPropertyAddress) {
            .mSelector = kAudioDevicePropertyDeviceNameCFString,
            .mScope    = kAudioObjectPropertyScopeGlobal,
            .mElement  = kAudioObjectPropertyElementMain
        };
        if (AudioObjectGetPropertyData(ids[i], &nameAddr, 0, NULL, &nameSize, &nameRef) != noErr || !nameRef) {
            continue;
        }
        NSString *nome = CFBridgingRelease(nameRef);
        if ([nome rangeOfString:kZPLoopbackNameSubstring options:NSCaseInsensitiveSearch].location != NSNotFound) {
            encontrado = ids[i];
        }
    }

    free(ids);
    return encontrado;
}

static AudioObjectPropertyAddress ZPEnderecoDaFrequencia(void) {
    return (AudioObjectPropertyAddress) {
        .mSelector = kAudioDevicePropertyNominalSampleRate,
        .mScope    = kAudioObjectPropertyScopeGlobal,
        .mElement  = kAudioObjectPropertyElementMain
    };
}

// O volume e o «mute» do BlackHole estão no elemento principal; se um dia
// estiverem só por canal, vale o canal 1.
static BOOL ZPEnderecoDoVolumeDoLoopback(AudioDeviceID dispositivo, AudioObjectPropertySelector seletor,
                                         AudioObjectPropertyAddress *endereco) {
    *endereco = (AudioObjectPropertyAddress){ seletor, kAudioDevicePropertyScopeOutput, kAudioObjectPropertyElementMain };
    if (AudioObjectHasProperty(dispositivo, endereco)) return YES;
    endereco->mElement = 1;
    return AudioObjectHasProperty(dispositivo, endereco);
}

BOOL ZPLoopbackVolumeDB(Float32 *dB) {
    AudioDeviceID dispositivo = ZPLoopbackAudioDevice();
    AudioObjectPropertyAddress endereco;
    if (dispositivo == kAudioObjectUnknown
        || !ZPEnderecoDoVolumeDoLoopback(dispositivo, kAudioDevicePropertyVolumeDecibels, &endereco)) return NO;
    UInt32 tamanho = sizeof(*dB);
    return AudioObjectGetPropertyData(dispositivo, &endereco, 0, NULL, &tamanho, dB) == noErr;
}

BOOL ZPSetLoopbackVolumeDB(Float32 dB) {
    AudioDeviceID dispositivo = ZPLoopbackAudioDevice();
    AudioObjectPropertyAddress endereco;
    if (dispositivo == kAudioObjectUnknown
        || !ZPEnderecoDoVolumeDoLoopback(dispositivo, kAudioDevicePropertyVolumeDecibels, &endereco)) return NO;
    if (endereco.mElement != kAudioObjectPropertyElementMain) {
        // Por canal: todos os do BlackHole, um a um, até deixar de haver.
        BOOL algum = NO;
        for (UInt32 canal = 1; canal <= 64; canal++) {
            endereco.mElement = canal;
            if (!AudioObjectHasProperty(dispositivo, &endereco)) break;
            algum |= AudioObjectSetPropertyData(dispositivo, &endereco, 0, NULL, sizeof(dB), &dB) == noErr;
        }
        return algum;
    }
    return AudioObjectSetPropertyData(dispositivo, &endereco, 0, NULL, sizeof(dB), &dB) == noErr;
}

BOOL ZPLoopbackMuted(void) {
    AudioDeviceID dispositivo = ZPLoopbackAudioDevice();
    AudioObjectPropertyAddress endereco;
    if (dispositivo == kAudioObjectUnknown
        || !ZPEnderecoDoVolumeDoLoopback(dispositivo, kAudioDevicePropertyMute, &endereco)) return NO;
    UInt32 mudo = 0, tamanho = sizeof(mudo);
    return AudioObjectGetPropertyData(dispositivo, &endereco, 0, NULL, &tamanho, &mudo) == noErr && mudo != 0;
}

double ZPLoopbackSampleRate(void) {
    AudioDeviceID dispositivo = ZPLoopbackAudioDevice();
    if (dispositivo == kAudioObjectUnknown) {
        return 0.0;
    }
    Float64 frequencia = 0.0;
    UInt32 tamanho = sizeof(frequencia);
    AudioObjectPropertyAddress endereco = ZPEnderecoDaFrequencia();
    if (AudioObjectGetPropertyData(dispositivo, &endereco, 0, NULL, &tamanho, &frequencia) != noErr) {
        return 0.0;
    }
    return frequencia;
}

BOOL ZPSetLoopbackSampleRate(double frequencia) {
    AudioDeviceID dispositivo = ZPLoopbackAudioDevice();
    if (dispositivo == kAudioObjectUnknown || frequencia <= 0.0) {
        return NO;
    }

    // Só as frequências que o dispositivo anuncia: pedir outra devolve erro em
    // alguns controladores e noutros é aceite e ignorada sem aviso.
    AudioObjectPropertyAddress disponiveis = {
        .mSelector = kAudioDevicePropertyAvailableNominalSampleRates,
        .mScope    = kAudioObjectPropertyScopeGlobal,
        .mElement  = kAudioObjectPropertyElementMain
    };
    UInt32 tamanho = 0;
    BOOL aceita = NO;
    if (AudioObjectGetPropertyDataSize(dispositivo, &disponiveis, 0, NULL, &tamanho) == noErr && tamanho > 0) {
        UInt32 n = tamanho / sizeof(AudioValueRange);
        AudioValueRange gamas[n];
        if (AudioObjectGetPropertyData(dispositivo, &disponiveis, 0, NULL, &tamanho, gamas) == noErr) {
            for (UInt32 i = 0; i < n && !aceita; ++i) {
                aceita = frequencia >= gamas[i].mMinimum && frequencia <= gamas[i].mMaximum;
            }
        }
    }
    if (!aceita) {
        NSLog(@"[Audio Capture] O BlackHole não anuncia %.0f Hz.", frequencia);
        return NO;
    }

    Float64 pedida = frequencia;
    AudioObjectPropertyAddress endereco = ZPEnderecoDaFrequencia();
    OSStatus estado = AudioObjectSetPropertyData(dispositivo, &endereco, 0, NULL, sizeof(pedida), &pedida);
    if (estado != noErr) {
        NSLog(@"[Audio Capture] Não consegui pôr o BlackHole a %.0f Hz (estado %d).", frequencia, (int)estado);
        return NO;
    }

    // A mudança é assíncrona: o controlador reconfigura-se e só depois a
    // propriedade passa a dizer o valor novo. Espera-se a dormir, como na
    // paragem da ponte, para não deixar entrar o run loop pelo meio.
    for (int i = 0; i < 100; ++i) {
        if (ZPLoopbackSampleRate() == frequencia) {
            return YES;
        }
        usleep(10 * 1000);
    }
    NSLog(@"[Audio Capture] O BlackHole não passou a %.0f Hz em um segundo.", frequencia);
    return NO;
}

// Um comando ao Música, por AppleScript. Na primeira vez o macOS pede
// autorização para o tocaTintas controlar o Música (NSAppleEventsUsageDescription
// e a autorização de automação); se for recusada, a resposta é um erro e
// grava-se como dantes, sem mudanças de frequência.
//
// Com prazo (em segundos, 0 para o de omissão, de uns dois minutos), um Música
// encravado não segura o thread principal mais do que isso.
static NSAppleEventDescriptor *ZPDizerAoMusica(NSString *comando, int prazo) {
    // «tell application» abriria o Música se estivesse fechado: só se fala com
    // um Música que já esteja a correr.
    if ([NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.apple.Music"].count == 0) {
        return nil;
    }
    NSString *fonte = [NSString stringWithFormat:@"tell application id \"com.apple.Music\" to %@", comando];
    if (prazo > 0) {
        fonte = [NSString stringWithFormat:@"with timeout of %d seconds\n  %@\nend timeout", prazo, fonte];
    }
    NSDictionary *erro = nil;
    NSAppleEventDescriptor *resposta = [[[NSAppleScript alloc] initWithSource:fonte] executeAndReturnError:&erro];
    if (!resposta) {
        NSLog(@"[Audio Capture] O Música não respondeu a «%@»: %@", comando,
              erro[NSAppleScriptErrorMessage] ?: erro);
    }
    return resposta;
}

double ZPMusicCurrentTrackSampleRate(void) {
    NSAppleEventDescriptor *resposta = ZPDizerAoMusica(@"get sample rate of current track", 0);
    // Uma resposta sem erro mas sem número (missing value, por exemplo) dava 0
    // sem deixar rasto: diz-se o que veio.
    if (resposta && resposta.int32Value <= 0) {
        FourCharCode t = resposta.descriptorType;
        NSLog(@"[Audio Capture] O Música respondeu à frequência sem número: tipo '%c%c%c%c', «%@».",
              (char)(t >> 24), (char)(t >> 16), (char)(t >> 8), (char)t, resposta.stringValue);
    }
    return (double)resposta.int32Value;
}

BOOL ZPMusicCommand(NSString *comando) {
    return ZPDizerAoMusica(comando, 2) != nil;
}

NSDictionary<NSString *, NSNumber *> *ZPMusicSaidaDoSom(void) {
    NSAppleEventDescriptor *r = ZPDizerAoMusica(@"get {sound volume, mute, EQ enabled}", 2);
    if (r.numberOfItems != 3) return nil;
    return @{ @"volume":      @([r descriptorAtIndex:1].int32Value),
              @"mudo":        @([r descriptorAtIndex:2].booleanValue),
              @"equalizador": @([r descriptorAtIndex:3].booleanValue) };
}

// «with once»: no fim da faixa o Música pára, em vez de seguir pela biblioteca.
// O prazo é maior do que o dos outros comandos porque o «whose» percorre a
// biblioteca. O pid vai para dentro de um script: só passa se for hexadecimal.
BOOL ZPMusicPlayOnce(NSString *pid) {
    NSCharacterSet *fora = [NSCharacterSet characterSetWithCharactersInString:@"0123456789ABCDEFabcdef"].invertedSet;
    if (pid.length == 0 || pid.length > 32 || [pid rangeOfCharacterFromSet:fora].location != NSNotFound) return NO;
    NSString *comando = [NSString stringWithFormat:
        @"play (first track of library playlist 1 whose persistent ID is \"%@\") with once", pid.uppercaseString];
    return ZPDizerAoMusica(comando, 6) != nil;
}

// O «played date» da faixa da biblioteca com este persistent ID. O Música só o
// escreve quando o áudio chega mesmo ao fim, e não quando se troca a meio.
// Vem ao segundo. nil se nunca se ouviu, se a faixa não estiver na biblioteca
// ou se o Música não responder.
NSDate *ZPMusicPlayedDate(NSString *pid) {
    NSCharacterSet *fora = [NSCharacterSet characterSetWithCharactersInString:@"0123456789ABCDEFabcdef"].invertedSet;
    if (pid.length == 0 || pid.length > 32 || [pid rangeOfCharacterFromSet:fora].location != NSNotFound) return nil;
    NSString *comando = [NSString stringWithFormat:
        @"get played date of (first track of library playlist 1 whose persistent ID is \"%@\")", pid.uppercaseString];
    NSAppleEventDescriptor *resposta = ZPDizerAoMusica(comando, 3);
    return resposta.descriptorType == typeLongDateTime ? resposta.dateValue : nil;
}

// Pedido a cada faixa nova e de cinco em cinco segundos: compila-se uma vez e
// guarda-se. Tudo no thread principal (o NSAppleScript não é para mais nenhum).
//
// Fechado e sem resposta são coisas diferentes: fechado é «stopped», e a janela
// deixa de o mostrar; sem resposta é nil, e a janela tenta outra vez. O prazo de
// dois segundos é porque o pedido bloqueia o thread principal, e o de omissão
// dos Apple Events é de uns dois minutos: um Música encravado congelava o
// tocaTintas.
//
// A lista de aplicações do macOS chega a vir vazia por um instante, com o
// Música aberto e a tocar (2026-12-29, no segundo em que o actualizador do Zoom
// se fechou). Tomada por «fechado», a lista largava o Música a 11 s do fim da
// faixa e a estação encravava. Por isso guarda-se o último processo visto: se
// ainda for o Música, a lista vazia é falta de resposta (nil), e não «stopped».
static BOOL ZPProcessoEOMusica(pid_t pid) {
    char caminho[PROC_PIDPATHINFO_MAXSIZE];
    if (pid <= 0 || proc_pidpath(pid, caminho, sizeof(caminho)) <= 0) return NO;
    return [@(caminho) hasSuffix:@"/Music.app/Contents/MacOS/Music"];
}

NSDictionary *ZPMusicNowPlaying(void) {
    static pid_t ultimoProcesso;
    NSRunningApplication *musica =
        [NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.apple.Music"].firstObject;
    if (!musica) {
        if (ZPProcessoEOMusica(ultimoProcesso)) {
            NSLog(@"[Música na janela] O macOS não listou o Música, mas o processo %d continua vivo.", ultimoProcesso);
            return nil;
        }
        ultimoProcesso = 0;
        return @{ @"estado": @"stopped" };
    }
    ultimoProcesso = musica.processIdentifier;
    static NSAppleScript *pergunta;
    if (!pergunta) {
        pergunta = [[NSAppleScript alloc] initWithSource:
            @"with timeout of 2 seconds\n"
             "  tell application id \"com.apple.Music\"\n"
             "    set e to player state as string\n"
             "    if e is \"stopped\" then return {e}\n"
             "    set t to current track\n"
             "    return {e, player position, name of t, artist of t, album of t, duration of t, track number of t, played count of t, persistent ID of t, class of t as string, disc number of t, track count of t}\n"
             "  end tell\n"
             "end timeout"];
    }
    NSDictionary *erro = nil;
    uint64_t antes = mach_absolute_time();
    NSAppleEventDescriptor *r = [pergunta executeAndReturnError:&erro];
    uint64_t depois = mach_absolute_time();
    if (!r || r.numberOfItems < 1) {
        NSLog(@"[Música na janela] O Música não respondeu: %@", erro[NSAppleScriptErrorMessage] ?: erro);
        return nil;
    }
    NSString *estado = [r descriptorAtIndex:1].stringValue ?: @"stopped";
    if (r.numberOfItems < 7) return @{ @"estado": estado };
    return @{ @"estado":  estado,
              @"posicao": @([r descriptorAtIndex:2].doubleValue),
              @"titulo":  [r descriptorAtIndex:3].stringValue ?: @"",
              @"artista": [r descriptorAtIndex:4].stringValue ?: @"",
              @"album":   [r descriptorAtIndex:5].stringValue ?: @"",
              @"duracao": @([r descriptorAtIndex:6].doubleValue),
              @"faixa":   @([r descriptorAtIndex:7].int32Value),
              // A contagem do próprio Música, que só soma quando a faixa chega
              // ao fim: não é a regra dos 5 s das faixas do tocaTintas.
              @"ouvida":  @(r.numberOfItems >= 8 ? [r descriptorAtIndex:8].int32Value : 0),
              @"pid":     (r.numberOfItems >= 9 ? [r descriptorAtIndex:9].stringValue : nil) ?: @"",
              // «URL track» é uma faixa do catálogo tocada sem estar na
              // biblioteca: o Música não lhe guarda contagem.
              @"classe":  (r.numberOfItems >= 10 ? [r descriptorAtIndex:10].stringValue : nil) ?: @"",
              @"disco":   @(r.numberOfItems >= 11 ? [r descriptorAtIndex:11].int32Value : 0),
              // As faixas do disco: 0 nas do catálogo, como o número da faixa.
              @"faixas":  @(r.numberOfItems >= 12 ? [r descriptorAtIndex:12].int32Value : 0),
              // O relógio do anfitrião antes e depois da pergunta, para a TOC
              // (ver -[ZPAudioCapture tramaDoHost:]).
              @"hostAntes":  @(antes),
              @"hostDepois": @(depois) };
}

NSData *ZPMusicCurrentArtworkData(void) {
    // Com faixas em streaming também há capa: o Música vai buscá-la ao catálogo.
    return [ZPDizerAoMusica(@"get raw data of artwork 1 of current track", 0) data];
}

BOOL ZPBindEngineInputToLoopback(AVAudioEngine *engine) {
    if (!engine) {
        return NO;
    }

    AudioDeviceID dispositivo = ZPLoopbackAudioDevice();
    if (dispositivo == kAudioObjectUnknown) {
        NSLog(@"[Audio Capture] Não encontrei nenhum dispositivo de entrada com \"%@\" no nome; "
               "a entrada fica no dispositivo por omissão do sistema.", kZPLoopbackNameSubstring);
        return NO;
    }

    AudioUnit unidade = engine.inputNode.audioUnit;
    if (!unidade) {
        return NO;
    }

    OSStatus estado = AudioUnitSetProperty(unidade,
                                           kAudioOutputUnitProperty_CurrentDevice,
                                           kAudioUnitScope_Global,
                                           0,
                                           &dispositivo,
                                           sizeof(dispositivo));
    if (estado != noErr) {
        NSLog(@"[Audio Capture] Não consegui prender a entrada ao loopback (estado %d).", (int)estado);
        return NO;
    }

    #ifdef DEBUG
    NSLog(@"[Audio Capture] Entrada presa ao dispositivo de loopback (id %u).", (unsigned)dispositivo);
    #endif
    return YES;
}

@interface ZPAudioCapture ()

// Audio Engine
@property (strong, nonatomic) AVAudioEngine *audioEngine;

// Recording properties
// A gravação escreve WAV de vírgula flutuante de 32 bits, não Int16: ver a nota
// em -installAudioTap. Precisa de um NSFileHandle (e não de um NSOutputStream)
// porque o cabeçalho só se pode fechar no fim, voltando ao início do ficheiro.
@property (strong, nonatomic) NSFileHandle *recordFileHandle;
@property (strong, nonatomic) NSURL *recordFileURL;
@property (assign, nonatomic) unsigned long long recordDataBytes;
@property (assign, nonatomic) double recordSampleRate;
@property (assign, nonatomic) NSUInteger recordChannels;
@property (assign, nonatomic) BOOL isRecording;
@property (atomic, readwrite) BOOL gravouSom;
// A gravação vai ser deitada fora (-abandonCapturingAudio): o fecho não
// escreve a TOC nem a processa.
@property (atomic, assign) BOOL aAbandonar;

// Reutilizados entre callbacks (criados uma vez por tap)
@property (strong, nonatomic) AVAudioConverter *recordConverter;
@property (strong, nonatomic) AVAudioPCMBuffer *recordBuffer;

// Fila serial para I/O fora do thread de áudio
@property (strong, nonatomic) dispatch_queue_t ioQueue;

// Observer da reconfiguração do engine
@property (strong, nonatomic) id engineConfigObserver;

// Captura do app Música: um tap de processo, lido por um dispositivo agregado
// privado. Ver -iniciarCapturaDoMusica.
@property (assign, nonatomic) BOOL aGravarDoMusica;
@property (assign, nonatomic) AudioObjectID tapMusica;
@property (assign, nonatomic) AudioObjectID agregadoMusica;
@property (assign, nonatomic) AudioDeviceIOProcID ioProcMusica;

// Movimento da cabeça, dos AirPods. Só durante a captura do Música.
@property (strong, nonatomic) CMHeadphoneMotionManager *movimentoCabeca;

@end

// Estado do vigia do seguimento da cabeça. Mexido só na ioQueue: lá chegam as
// amostras (com o ficheiro) e a orientação da cabeça (do CoreMotion).
typedef struct {
    double somaEsq, somaDir;          // energia da janela em curso
    unsigned long long tramas;        // tramas da janela em curso
    double guinada;                   // graus, desenrolada (sem saltos de 360°)
    double guinadaBruta;              // a última lida, em radianos, para desenrolar
    BOOL   haCabeca;                  // já chegou alguma orientação
    double guinadas[kZPJanelasVigia]; // por janela: guinada…
    double equilibrios[kZPJanelasVigia]; // …e equilíbrio esquerdo−direito, em dB
    int    n, proxima;                // anel
    BOOL   activo;                    // há CoreMotion a alimentar o vigia
    BOOL   avisado;
} ZPVigiaCabeca;

// Estado do vigia da grelha (ver -vigiarGrelha:tramas:). Só na ioQueue.
typedef struct {
    unsigned long long tramas;    // tramas com som na janela em curso
    unsigned long long fora16;    // dessas, as que têm amostras fora dos degraus de 16 bits
    unsigned long long fora24;    // …e de 24 bits, sem contar as rampas (ver abaixo)
    unsigned long long desdeSilencio;   // tramas com som desde o último silêncio digital
    unsigned long long sequenciaFora;   // tramas seguidas fora da grelha de 24 bits
    ZPEstadoDaGrelha estado;
    BOOL registado;               // a primeira janela boa já foi para o registo
    BOOL avisado;
} ZPVigiaGrelha;

// As rampas que o Música aplica ao arrancar e ao saltar de faixa duram uns
// 25 ms (1200 tramas a 48 kHz), e encostam sempre a silêncio digital: a de
// entrada depois dele, a de saída antes. Até 50 ms de um lado ou do outro do
// silêncio não contam.
static const unsigned long long kZPTramasDeRampa = 2400;

NSString * const kZPAudioCaptureGridStateNotification = @"ZPAudioCaptureGridState";

static void ZPPublicarEstadoDaGrelha(ZPEstadoDaGrelha estado);   // com o vigia da grelha, mais abaixo

@implementation ZPAudioCapture {
    ZPVigiaCabeca _vigia;    // só na ioQueue
    ZPVigiaGrelha _grelha;   // só na ioQueue
    // O rascunho da TOC (ver -marcarFaixa:). Tudo só na ioQueue.
    NSMutableArray<NSDictionary *> *_marcasDeFaixa;
    NSMutableArray<NSDictionary *> *_posicoes;           // ver -registarPosicaoDoMusica:demora:
    NSMutableDictionary<NSString *, NSData *> *_capas;   // a do Música, por álbum
    NSMutableArray<NSArray<NSNumber *> *> *_silencios;   // [início, fim) em tramas
    unsigned long long _inicioDoSilencio;
    BOOL _emSilencio;
    // O som perdido (ver -registarTempo:host:tramas:). Também só na ioQueue.
    NSMutableArray<NSDictionary *> *_perdas;
    long long _tramasPerdidas;
    ZPTampaoAtrasado *_tampao;  // ver -registarRepetidas:tramas:
    NSMutableArray<NSDictionary *> *_repetidas;
    BOOL _haTempo;              // já chegou um bloco com tempo
    double _proximoTempo;       // o tempo em amostras esperado no bloco seguinte, ou < 0
    uint64_t _proximoHost;      // o tempo do anfitrião esperado, ou 0
    // O último bloco com tempo do anfitrião: a trama do ficheiro em que começou
    // e a hora a que entrou (ver -tramaDoHost:).
    uint64_t _hostDoBloco;
    unsigned long long _tramaDoBloco;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        // Initialize audio engine
        _audioEngine = [[AVAudioEngine alloc] init];
        _isRecording = NO;
        _ioQueue = dispatch_queue_create("com.tocaTintas.audioCapture.io", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

#pragma mark - Original Method Names (Aliases)

// Start capturing audio (alias for startRecording)
- (BOOL)startCapturingAudio {
    return [self startRecording];
}

// Stop capturing audio (alias for stopRecording)
- (void)stopCapturingAudio {
    [self stopRecording];
}

#pragma mark - Recording Methods

- (BOOL)startRecording {
    if (self.isRecording) {
        #ifdef DEBUG
        NSLog(@"[Audio Capture] Already recording.");
        #endif
        return YES;
    }

    // A fonte lê-se aqui e fica até ao fim: mudar a preferência a meio não
    // muda a gravação em curso.
    BOOL doMusica = [ZPCurrentRecordSource() isEqualToString:@"music"];

    self.isRecording = YES;

    // Em /var/tmp, com a TOC ao lado, até o álbum ser aprovado: são ficheiros
    // de passagem, e ao contrário do /tmp a pasta sobrevive a um reinício.
    NSURL *appDirectory = [NSURL fileURLWithPath:@"/var/tmp" isDirectory:YES];

    // Create a unique file name
    NSString *fileName = [NSString stringWithFormat:doMusica ? @"Recording_Music_%@.wav" : @"Recording_%@.wav",
                          [[NSUUID UUID] UUIDString]];
    NSURL *outputFileURL = [appDirectory URLByAppendingPathComponent:fileName];

    // Ficheiro novo com o cabeçalho reservado a zeros: as dimensões e a
    // frequência de amostragem só se sabem no fim, e são lá escritas por cima.
    self.recordFileURL = outputFileURL;
    self.recordDataBytes = 0;
    self.recordSampleRate = 0.0;
    self.recordChannels = 2;
    self.gravouSom = NO;
    self.aAbandonar = NO;
    dispatch_sync(self.ioQueue, ^{
        memset(&self->_grelha, 0, sizeof(self->_grelha));
        self->_marcasDeFaixa = [NSMutableArray array];
        self->_posicoes = [NSMutableArray array];
        self->_silencios = [NSMutableArray array];
        self->_inicioDoSilencio = 0;
        self->_emSilencio = YES;   // o ficheiro começa sem som
        self->_perdas = [NSMutableArray array];
        self->_repetidas = [NSMutableArray array];
        free(self->_tampao);
        self->_tampao = calloc(1, sizeof(ZPTampaoAtrasado));
        self->_capas = [NSMutableDictionary dictionary];
        self->_tramasPerdidas = 0;
        self->_haTempo = NO;
        self->_hostDoBloco = 0;
    });

    NSMutableData *reserva = [NSMutableData dataWithLength:kZPWavHeaderSize];
    if (![reserva writeToURL:outputFileURL atomically:NO]) {
        #ifdef DEBUG
        NSLog(@"[Audio Capture] Não consegui criar %@", [outputFileURL path]);
        #endif
        self.isRecording = NO;
        return NO;
    }

    NSError *handleError = nil;
    self.recordFileHandle = [NSFileHandle fileHandleForWritingToURL:outputFileURL error:&handleError];
    if (!self.recordFileHandle) {
        #ifdef DEBUG
        NSLog(@"[Audio Capture] Não consegui abrir %@: %@", [outputFileURL path], handleError.localizedDescription);
        #endif
        self.isRecording = NO;
        return NO;
    }
    [self.recordFileHandle seekToEndOfFile];

    #ifdef DEBUG
    NSLog(@"[Audio Capture] Recording started. Saving to %@", [outputFileURL path]);
    #endif

    if (doMusica) {
        if (![self iniciarCapturaDoMusica]) {
            // Nada foi gravado: o ficheiro vazio sai, para não ficar um WAV
            // de 56 bytes a confundir quem for à pasta.
            [self.recordFileHandle closeFile];
            self.recordFileHandle = nil;
            [[NSFileManager defaultManager] removeItemAtURL:outputFileURL error:NULL];
            self.isRecording = NO;
            return NO;
        }
        self.aGravarDoMusica = YES;
        return YES;
    }

    [self avisarSeASaidaNaoForOLoopback];

    // Start or update audio capture
    [self startAudioCapture];
    return YES;
}

- (void)stopRecording {
    if (!self.isRecording) {
        #ifdef DEBUG
        NSLog(@"[Audio Capture] Recording is not running.");
        #endif
        return;
    }

    self.isRecording = NO;

    // Parar a captura primeiro: as duas paragens são síncronas, e depois delas
    // já não entra nenhum bloco novo na fila de I/O.
    if (self.aGravarDoMusica) {
        [self pararCapturaDoMusica];
        self.aGravarDoMusica = NO;
    } else {
        [self stopAudioCapture];
    }

    // O fecho vai para a fila de I/O, atrás de tudo o que já lá esteja: é uma
    // fila em série, portanto as últimas amostras entram no ficheiro antes de
    // o cabeçalho ser escrito e o descritor fechado.
    if (self.recordFileHandle) {
        dispatch_async(self.ioQueue, ^{
            [self finalizeRecordingFile];
        });
    }
}

- (void)abandonCapturingAudio {
    if (!self.isRecording) {
        return;
    }
    NSURL *ficheiro = self.recordFileURL;
    self.aAbandonar = YES;
    [self stopRecording];
    // Na mesma fila, atrás do fecho: quando isto corre o ficheiro já está
    // fechado e não entra mais nada nele.
    dispatch_sync(self.ioQueue, ^{
        [[NSFileManager defaultManager] removeItemAtURL:ficheiro error:NULL];
        [[NSFileManager defaultManager] removeItemAtURL:ZPFicheiroDaTOC(ficheiro) error:NULL];
    });
    #ifdef DEBUG
    NSLog(@"[Audio Capture] Gravação abandonada antes de haver som: %@", ficheiro.lastPathComponent);
    #endif
}

#pragma mark - Ficheiro WAV

// Cabeçalho canónico de WAV em vírgula flutuante de 32 bits.
static void ZPPutU32(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)(v & 0xFF);
    p[1] = (uint8_t)((v >> 8) & 0xFF);
    p[2] = (uint8_t)((v >> 16) & 0xFF);
    p[3] = (uint8_t)((v >> 24) & 0xFF);
}

static void ZPPutU16(uint8_t *p, uint16_t v) {
    p[0] = (uint8_t)(v & 0xFF);
    p[1] = (uint8_t)((v >> 8) & 0xFF);
}

static NSData *ZPWavHeader(double sampleRate, NSUInteger channels, unsigned long long dataBytes) {
    const uint16_t bitsPerSample = 32;
    const uint16_t blockAlign    = (uint16_t)(channels * bitsPerSample / 8);
    const uint32_t byteRate      = (uint32_t)llround(sampleRate) * blockAlign;
    const uint32_t frames        = blockAlign ? (uint32_t)(dataBytes / blockAlign) : 0;
    // O RIFF conta tudo menos os primeiros 8 bytes.
    const uint32_t riffSize      = (uint32_t)(kZPWavHeaderSize - 8 + dataBytes);

    uint8_t h[kZPWavHeaderSize];
    memset(h, 0, sizeof(h));
    memcpy(h + 0,  "RIFF", 4);   ZPPutU32(h + 4,  riffSize);
    memcpy(h + 8,  "WAVE", 4);
    memcpy(h + 12, "fmt ", 4);   ZPPutU32(h + 16, 16);
    ZPPutU16(h + 20, 3);                        // WAVE_FORMAT_IEEE_FLOAT
    ZPPutU16(h + 22, (uint16_t)channels);
    ZPPutU32(h + 24, (uint32_t)llround(sampleRate));
    ZPPutU32(h + 28, byteRate);
    ZPPutU16(h + 32, blockAlign);
    ZPPutU16(h + 34, bitsPerSample);
    memcpy(h + 36, "fact", 4);   ZPPutU32(h + 40, 4);
    ZPPutU32(h + 44, frames);
    memcpy(h + 48, "data", 4);   ZPPutU32(h + 52, (uint32_t)dataBytes);
    return [NSData dataWithBytes:h length:sizeof(h)];
}

// Corre sempre na ioQueue, depois da última escrita de amostras.
- (void)finalizeRecordingFile {
    NSFileHandle *handle = self.recordFileHandle;
    if (!handle) {
        return;
    }
    self.recordFileHandle = nil;

    double taxa = self.recordSampleRate > 0.0 ? self.recordSampleRate : 44100.0;

    // O WAV guarda as dimensões em 32 bits sem sinal: acima de 4 GiB (cerca de
    // 3 h 20 m em estéreo float a 44,1 kHz) o cabeçalho deixa de as poder
    // descrever. As amostras estão todas no ficheiro; é a contagem que trunca.
    if (self.recordDataBytes > UINT32_MAX) {
        NSLog(@"[Audio Capture] Gravação com %llu bytes excede os 4 GiB que o cabeçalho WAV descreve; %@ vai indicar menos do que tem.",
              self.recordDataBytes, [self.recordFileURL lastPathComponent]);
    }

    NSData *cabecalho = ZPWavHeader(taxa, self.recordChannels, self.recordDataBytes);

    NSError *erro = nil;
    if (![handle seekToOffset:0 error:&erro] || ![handle writeData:cabecalho error:&erro]) {
        #ifdef DEBUG
        NSLog(@"[Audio Capture] Erro a fechar o cabeçalho WAV: %@", erro.localizedDescription);
        #endif
    }
    [handle closeFile];
    if (self.aAbandonar) return;   // quem abandona apaga o ficheiro

    // Sem uma amostra de som, o ficheiro não serve a ninguém: só confundia
    // quem fosse à pasta (um WAV de 56 bytes, ou um de silêncio).
    if (!self.gravouSom) {
        [[NSFileManager defaultManager] removeItemAtURL:self.recordFileURL error:NULL];
        #ifdef DEBUG
        NSLog(@"[Audio Capture] Gravação sem som, apagada: %@", [self.recordFileURL lastPathComponent]);
        #endif
        return;
    }
    [self escreverRascunhoDaTOC];

    // E o processamento automático: os FLAC das faixas, à espera de aprovação
    // (ver ZPPosGravacao.h). Sem faixas marcadas (a captura do Música) não há
    // nada a cortar, e o WAV fica como está.
    if (_marcasDeFaixa.count) {
        ZPProcessarGravacao(self.recordFileURL, ^(NSArray<NSURL *> *pastas, NSString *relatorio) {
            [[NSNotificationCenter defaultCenter] postNotificationName:kZPAudioCaptureProcessedNotification
                                                                object:nil
                                                              userInfo:@{ @"pastas": pastas ?: @[], @"relatorio": relatorio ?: @"" }];
        });
    }

    #ifdef DEBUG
    NSLog(@"[Audio Capture] Gravação fechada: %llu bytes de amostras, %.0f Hz, %lu canais, float de 32 bits (%@).",
          self.recordDataBytes, taxa, (unsigned long)self.recordChannels, [self.recordFileURL lastPathComponent]);
    #endif
}

#pragma mark - Rascunho da TOC

// Para cortar as faixas depois, e analisar as rampas do Música, sem um registo
// feito por fora. Num álbum sem pausas (o Double Negative dos Low, 2026-10) os
// silêncios não chegam: o único silêncio digital era o do princípio. O que o
// Música diz de cada faixa, mais a trama do ficheiro em que o disse, dá onde
// ela começou (com a latência do Apple Event, uns milissegundos); as durações
// dele, ao milissegundo, afinam o resto. Os silêncios digitais servem para as
// rampas, que encostam sempre a eles (ver kZPTramasDeRampa).
//
// Fica num JSON ao lado do WAV, «Recording_….toc.json», escrito ao fechar.

// Silêncios digitais mais curtos do que isto são zeros a meio da música (há
// tramas soltas a zero nos dois canais, mesmo em som forte) e não interessam.
static const unsigned long long kZPTramasDeSilencioMinimo = 64;

static NSURL *ZPFicheiroDaTOC(NSURL *wav) {
    return [[wav URLByDeletingPathExtension] URLByAppendingPathExtension:@"toc.json"];
}

// Chamada antes de o bloco somar a recordDataBytes: a trama da primeira
// amostra do bloco é a contagem que lá está.
- (void)registarSilencios:(const float *)par tramas:(UInt32)tramas {
    unsigned long long base = self.recordDataBytes / (2 * sizeof(float));
    for (UInt32 i = 0; i < tramas; ++i) {
        BOOL zero = par[2*i] == 0.0f && par[2*i+1] == 0.0f;
        if (zero && !_emSilencio) {
            _emSilencio = YES;
            _inicioDoSilencio = base + i;
        } else if (!zero && _emSilencio) {
            _emSilencio = NO;
            [self fecharSilencioEm:base + i];
        }
    }
}

- (void)fecharSilencioEm:(unsigned long long)fim {
    if (fim - _inicioDoSilencio < kZPTramasDeSilencioMinimo) return;
    [_silencios addObject:@[ @(_inicioDoSilencio), @(fim) ]];
}

// Som perdido: cada bloco traz o instante da primeira amostra, no relógio do
// dispositivo; o bloco seguinte devia começar exactamente onde este acaba. Um
// salto é som que o BlackHole (ou o Música) entregou e não chegou cá: o processo
// suspenso pelo lldb (2026-10, no Respighi: duas emendas, 7 s, só vistas depois
// e por acaso), o thread de áudio atrasado, uma reconfiguração da engine. O
// ficheiro não tem buraco nenhum — as amostras de um lado e do outro ficam
// encostadas —, por isso só por aqui se sabe.
//
// Quando o tempo em amostras recomeça (a engine reinstalada depois de uma
// mudança de dispositivo), a falta estima-se pelo relógio do anfitrião, e
// abaixo de 1 ms não se conta: esse relógio não é exacto à amostra.
//
// Chamada antes de o bloco somar a recordDataBytes, como -registarSilencios:.
- (void)registarTempo:(double)tempo host:(uint64_t)host tramas:(UInt32)tramas frequencia:(double)frequencia {
    if (frequencia <= 0.0 || tramas == 0) return;
    if (_haTempo) {
        long long falta = 0;
        NSString *pelo = nil;
        if (tempo >= 0.0 && _proximoTempo >= 0.0 && tempo >= _proximoTempo) {
            falta = llround(tempo - _proximoTempo);
            pelo = @"amostras";
        } else if (host && _proximoHost) {
            double segundos = [AVAudioTime secondsForHostTime:host] - [AVAudioTime secondsForHostTime:_proximoHost];
            falta = llround(segundos * frequencia);
            if (llabs(falta) < (long long)(frequencia / 1000.0)) falta = 0;
            pelo = @"relógio";
        }
        if (falta != 0) {
            unsigned long long trama = self.recordDataBytes / (2 * sizeof(float));
            [_perdas addObject:@{ @"trama": @(trama), @"perdidas": @(falta),
                                  @"segundos": @(falta / frequencia), @"pelo": pelo }];
            if (falta > 0) {
                _tramasPerdidas += falta;
                // O laranja fica: diz mais do que o amarelo, e passa a amarelo
                // sozinho quando a grelha voltar.
                if (_grelha.estado == ZPEstadoDaGrelhaBitExacta) {
                    _grelha.estado = ZPEstadoDaGrelhaHouveFalhas;
                    ZPPublicarEstadoDaGrelha(ZPEstadoDaGrelhaHouveFalhas);
                }
            }
            NSLog(@"[Audio Capture] Perderam-se %lld tramas (%.3f s) aos %.3f s do ficheiro (pelo %@).",
                  falta, falta / frequencia, trama / frequencia, pelo);
        }
    }
    _haTempo = YES;
    if (host) {
        _hostDoBloco = host;
        _tramaDoBloco = self.recordDataBytes / (2 * sizeof(float));
    }
    _proximoTempo = tempo >= 0.0 ? tempo + tramas : -1.0;
    _proximoHost = host ? host + [AVAudioTime hostTimeForSeconds:tramas / frequencia] : 0;
}

// Som atrasado no BlackHole (ver ZPTampaoAtrasado.h): um pedaço do som de há
// 16384 tramas no lugar do que devia lá estar. Dá amarelo, como o som perdido.
// Chamada antes de o bloco somar a recordDataBytes, como -registarSilencios:.
- (void)registarRepetidas:(const float *)par tramas:(UInt32)tramas {
    if (!_tampao) return;
    const unsigned long long base = self.recordDataBytes / (2 * sizeof(float));
    for (UInt32 i = 0; i < tramas; ++i) {
        const uint64_t n = ZPVerRepetida(_tampao, par + 2*i);
        if (_tampao->seguidas == kZPRepetidasMinimo && _grelha.estado == ZPEstadoDaGrelhaBitExacta) {
            // O laranja fica, como em -registarTempo:.
            _grelha.estado = ZPEstadoDaGrelhaHouveFalhas;
            ZPPublicarEstadoDaGrelha(ZPEstadoDaGrelhaHouveFalhas);
        }
        if (!n) continue;
        const unsigned long long trama = base + i - n;
        [_repetidas addObject:@{ @"trama": @(trama), @"tramas": @(n) }];
        NSLog(@"[Audio Capture] Som atrasado no BlackHole: %llu tramas repetidas aos %.3f s do ficheiro.",
              (unsigned long long)n, trama / self.recordSampleRate);
    }
}

- (void)guardarCapa:(NSData *)capa doAlbum:(NSString *)album {
    if (!self.isRecording || !capa.length || !album) return;
    dispatch_async(self.ioQueue, ^{
        if (self.recordFileHandle && !self->_capas[album]) self->_capas[album] = capa;
    });
}

// As capas ao lado do WAV, «Recording_….capa-1.jpg»…; para a TOC, a lista de
// @{ album, ficheiro }. Na ioQueue.
- (NSArray<NSDictionary *> *)escreverCapas {
    NSMutableArray *lista = [NSMutableArray array];
    NSString *base = [self.recordFileURL URLByDeletingPathExtension].lastPathComponent;
    NSUInteger k = 0;
    for (NSString *album in _capas) {
        NSData *capa = _capas[album];
        const uint8_t *b = capa.bytes;
        NSString *nome = [NSString stringWithFormat:@"%@.capa-%lu.%@", base, (unsigned long)++k,
                          capa.length > 4 && b[0] == 0x89 && b[1] == 'P' ? @"png" : @"jpg"];
        NSURL *destino = [[self.recordFileURL URLByDeletingLastPathComponent] URLByAppendingPathComponent:nome];
        if ([capa writeToURL:destino atomically:YES]) [lista addObject:@{ @"album": album, @"ficheiro": nome }];
    }
    return lista;
}

// A trama do ficheiro que entrou à hora `host` do anfitrião, contada a partir
// do último bloco, ou -1 sem tempo. Antes, a TOC levava a trama já escrita
// quando chegava a resposta do Música: andava aos saltos de um bloco (100 ms
// pelo tap) e com a demora da pergunta dentro (os degraus de 100 ms do
// «Interpol», 2026-11-01). Na ioQueue.
- (long long)tramaDoHost:(NSNumber *)host {
    if (!host || !_hostDoBloco || self.recordSampleRate <= 0.0) return -1;
    double segundos = [AVAudioTime secondsForHostTime:host.unsignedLongLongValue]
                      - [AVAudioTime secondsForHostTime:_hostDoBloco];
    return (long long)_tramaDoBloco + llround(segundos * self.recordSampleRate);
}

// A trama de uma ficha do Música: a do relógio antes da pergunta, ou, sem
// relógio, a já escrita. Na ioQueue. Quase sempre a posição é a do princípio da
// pergunta, mas uma resposta mais lenta do que as vizinhas pode trazê-la
// adiantada no que demorou a mais (o Geogaddi de 2026-11-20); quem acerta isso
// é o ZPCortarPelaTOC, pela «demora» de cada ficha.
- (long long)tramaDaFicha:(NSDictionary *)faixa escrita:(unsigned long long)escrita {
    long long t = [self tramaDoHost:faixa[@"hostAntes"]];
    return t >= 0 ? t : (long long)escrita;
}

- (void)marcarFaixa:(NSDictionary *)faixa {
    if (!self.isRecording || !faixa) return;
    NSDate *quando = [NSDate date];
    dispatch_async(self.ioQueue, ^{
        if (!self.recordFileHandle) return;
        NSMutableDictionary *marca = [faixa mutableCopy];
        [marca removeObjectsForKeys:@[ @"hostAntes", @"hostDepois" ]];
        unsigned long long escrita = self.recordDataBytes / (2 * sizeof(float));
        long long trama = [self tramaDaFicha:faixa escrita:escrita];
        marca[@"trama"] = @(trama);
        marca[@"tramaEscrita"] = @(escrita);
        marca[@"quando"] = @(quando.timeIntervalSince1970);
        double posicao = [faixa[@"posicao"] doubleValue];
        if (self.recordSampleRate > 0.0) {
            long long inicio = trama - llround(posicao * self.recordSampleRate);
            marca[@"inicioEstimado"] = @(inicio);
        }
        [self->_marcasDeFaixa addObject:marca];
    });
}

- (void)registarPosicaoDoMusica:(NSDictionary *)faixa demora:(NSTimeInterval)demora {
    if (!self.isRecording || ![faixa[@"pid"] length]) return;
    dispatch_async(self.ioQueue, ^{
        if (!self.recordFileHandle) return;
        unsigned long long escrita = self.recordDataBytes / (2 * sizeof(float));
        NSMutableDictionary *p = [@{ @"trama": @([self tramaDaFicha:faixa escrita:escrita]),
                                     @"tramaEscrita": @(escrita),
                                     @"posicao": faixa[@"posicao"] ?: @0, @"pid": faixa[@"pid"],
                                     @"estado": faixa[@"estado"] ?: @"", @"demora": @(demora) } mutableCopy];
        // Com relógio: a do fim da pergunta, para se ver qual das duas bate.
        long long depois = [self tramaDoHost:faixa[@"hostDepois"]];
        if (depois >= 0) p[@"tramaDepois"] = @(depois);
        [self->_posicoes addObject:p];
    });
}

// Corre na ioQueue, depois do fecho do WAV.
- (void)escreverRascunhoDaTOC {
    if (!self.gravouSom) return;
    unsigned long long tramas = self.recordDataBytes / (2 * sizeof(float));
    if (_emSilencio) {
        [self fecharSilencioEm:tramas];
        _emSilencio = NO;
    }
    NSDictionary *toc = @{
        @"ficheiro":   self.recordFileURL.lastPathComponent ?: @"",
        @"frequencia": @(self.recordSampleRate),
        @"canais":     @(self.recordChannels),
        @"tramas":     @(tramas),
        @"silencios":  _silencios ?: @[],
        @"faixas":     _marcasDeFaixa ?: @[],
        @"posicoes":   _posicoes ?: @[],
        @"perdas":     _perdas ?: @[],
        @"tramasPerdidas": @(_tramasPerdidas),
        @"repetidas":  _repetidas ?: @[],
        @"capas":      [self escreverCapas],
    };
    NSError *erro = nil;
    NSData *json = [NSJSONSerialization dataWithJSONObject:toc
                                                   options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys
                                                     error:&erro];
    if (!json || ![json writeToURL:ZPFicheiroDaTOC(self.recordFileURL) options:NSDataWritingAtomic error:&erro]) {
        NSLog(@"[Audio Capture] Não consegui escrever o rascunho da TOC: %@", erro.localizedDescription);
    }
}

#pragma mark - Captura do app Música

// Porque um tap de processo, e não o BlackHole: o Música só faz o binaural do
// Dolby Atmos quando toca para auscultadores com áudio espacial (os AirPods), e
// fá-lo dentro do próprio processo — o que entrega ao sistema já são os dois
// canais binaurais. Para o BlackHole entrega uma mistura estéreo comum, mesmo
// com o selo Dolby aceso: medido em 2026-10, com a mesma faixa e o mesmo
// instante, a coerência entre as duas cai de 0,99 nos graves para menos de 0,3
// acima de 10 kHz. O tap apanha o que o Música entrega, antes da compressão do
// Bluetooth e do equalizador dos AirPods.
//
// O seguimento da cabeça também é feito dentro do Música, e por isso fica
// gravado. Os AirPods têm de estar em «Fixo» (menu do som da barra de menus,
// com o Música a tocar para eles); o vigia, mais abaixo, avisa se não estiverem.

static void ZPAvisar(NSString *titulo, NSString *texto) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:kZPAudioCaptureWarningNotification
                                                            object:nil
                                                          userInfo:@{ @"titulo": titulo ?: @"",
                                                                      @"texto":  texto  ?: @"" }];
    });
}

static NSString *ZPNomeDoDispositivo(AudioObjectID dispositivo) {
    CFStringRef nome = NULL;
    UInt32 tamanho = sizeof(nome);
    AudioObjectPropertyAddress endereco = { kAudioObjectPropertyName,
                                            kAudioObjectPropertyScopeGlobal,
                                            kAudioObjectPropertyElementMain };
    if (AudioObjectGetPropertyData(dispositivo, &endereco, 0, NULL, &tamanho, &nome) != noErr || !nome) {
        return @"?";
    }
    return (__bridge_transfer NSString *)nome;
}

// Para onde o Música está a tocar: os dispositivos de saída do processo, e se
// algum deles é Bluetooth (os AirPods). Vazio se o Música ainda não abriu a
// saída — em pausa desde que arrancou, por exemplo.
static NSArray<NSString *> *ZPSaidasDoProcesso(AudioObjectID processo, BOOL *haBluetooth) {
    *haBluetooth = NO;
    AudioObjectPropertyAddress endereco = { kAudioProcessPropertyDevices,
                                            kAudioObjectPropertyScopeOutput,
                                            kAudioObjectPropertyElementMain };
    UInt32 tamanho = 0;
    if (AudioObjectGetPropertyDataSize(processo, &endereco, 0, NULL, &tamanho) != noErr || tamanho == 0) {
        return @[];
    }
    UInt32 n = tamanho / sizeof(AudioObjectID);
    AudioObjectID dispositivos[n];
    if (AudioObjectGetPropertyData(processo, &endereco, 0, NULL, &tamanho, dispositivos) != noErr) {
        return @[];
    }
    NSMutableArray<NSString *> *nomes = [NSMutableArray array];
    for (UInt32 i = 0; i < n; ++i) {
        UInt32 transporte = 0, t = sizeof(transporte);
        AudioObjectPropertyAddress ta = { kAudioDevicePropertyTransportType,
                                          kAudioObjectPropertyScopeGlobal,
                                          kAudioObjectPropertyElementMain };
        AudioObjectGetPropertyData(dispositivos[i], &ta, 0, NULL, &t, &transporte);
        if (transporte == kAudioDeviceTransportTypeBluetooth || transporte == kAudioDeviceTransportTypeBluetoothLE) {
            *haBluetooth = YES;
        }
        [nomes addObject:ZPNomeDoDispositivo(dispositivos[i])];
    }
    return nomes;
}

// Corre no thread de tempo real do agregado. Copia o par estéreo intercalado e
// passa-o à ioQueue, como o tap do AVAudioEngine faz no outro caminho.
static OSStatus ZPIOProcMusica(AudioObjectID dispositivo, const AudioTimeStamp *agora,
                               const AudioBufferList *entrada, const AudioTimeStamp *instanteEntrada,
                               AudioBufferList *saida, const AudioTimeStamp *instanteSaida,
                               void *cliente) {
    if (!entrada || entrada->mNumberBuffers == 0) return noErr;
    ZPAudioCapture *eu = (__bridge ZPAudioCapture *)cliente;

    // O tap é uma mistura estéreo, normalmente num só tampão intercalado. Os
    // outros arranjos ficam cobertos: dois tampões separados, ou mono.
    const AudioBuffer *b0 = &entrada->mBuffers[0];
    UInt32 canais0 = b0->mNumberChannels ?: 1;
    UInt32 tramas = b0->mDataByteSize / (UInt32)(sizeof(float) * canais0);
    if (tramas == 0 || !b0->mData) return noErr;

    double tempo = (instanteEntrada && (instanteEntrada->mFlags & kAudioTimeStampSampleTimeValid))
                   ? instanteEntrada->mSampleTime : -1.0;
    uint64_t host = (instanteEntrada && (instanteEntrada->mFlags & kAudioTimeStampHostTimeValid))
                    ? instanteEntrada->mHostTime : 0;

    NSMutableData *par = [NSMutableData dataWithLength:tramas * 2 * sizeof(float)];
    float *d = par.mutableBytes;
    const float *x0 = b0->mData;
    if (canais0 >= 2) {
        for (UInt32 i = 0; i < tramas; ++i) { d[2*i] = x0[i*canais0]; d[2*i+1] = x0[i*canais0 + 1]; }
    } else if (entrada->mNumberBuffers >= 2 && entrada->mBuffers[1].mData) {
        const float *x1 = entrada->mBuffers[1].mData;
        for (UInt32 i = 0; i < tramas; ++i) { d[2*i] = x0[i]; d[2*i+1] = x1[i]; }
    } else {
        for (UInt32 i = 0; i < tramas; ++i) { d[2*i] = d[2*i+1] = x0[i]; }
    }

    dispatch_async(eu.ioQueue, ^{
        NSFileHandle *handle = eu.recordFileHandle;
        if (!handle) return;
        NSError *erro = nil;
        if (![handle writeData:par error:&erro]) {
            #ifdef DEBUG
            NSLog(@"[Audio Capture] Erro a escrever no ficheiro: %@", erro.localizedDescription);
            #endif
            return;
        }
        [eu registarTempo:tempo host:host tramas:tramas frequencia:eu.recordSampleRate];
        [eu registarSilencios:par.bytes tramas:tramas];
        eu.recordDataBytes += par.length;
        // Pelo BlackHole é o vigia da grelha que dá por isto; aqui não há.
        if (!eu.gravouSom) {
            const float *a = par.bytes;
            for (UInt32 i = 0; i < 2 * tramas; ++i) {
                if (a[i] != 0.0f) { eu.gravouSom = YES; break; }
            }
        }
        [eu vigiarAmostras:par.bytes tramas:tramas];
    });
    return noErr;
}

// A gravação pelo BlackHole só apanha o que o sistema lá põe. Com a saída do
// sistema noutro sítio — os AirPods, típico de quem quer gravar o Música —, o
// ficheiro sai em silêncio sem ninguém dar por isso até o abrir. Grava-se na
// mesma (pode haver uma app a tocar para o BlackHole por escolha própria), mas
// diz-se logo.
- (void)avisarSeASaidaNaoForOLoopback {
    AudioDeviceID loopback = ZPLoopbackAudioDevice();
    AudioDeviceID saida = kAudioObjectUnknown;
    UInt32 tamanho = sizeof(saida);
    AudioObjectPropertyAddress endereco = { kAudioHardwarePropertyDefaultOutputDevice,
                                            kAudioObjectPropertyScopeGlobal,
                                            kAudioObjectPropertyElementMain };
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &endereco, 0, NULL, &tamanho, &saida) != noErr
        || saida == kAudioObjectUnknown || saida == loopback) {
        return;
    }
    ZPAvisar(NSLocalizedString(@"rec_loopback_silent_title", @"A gravação vai sair em silêncio"),
             [NSString stringWithFormat:NSLocalizedString(@"rec_loopback_silent_text", @"A saída do sistema é «%@»"),
              ZPNomeDoDispositivo(saida)]);
}

- (BOOL)iniciarCapturaDoMusica {
    // A autorização para gravar o áudio de outras apps pede-se com esta chave;
    // sem ela o tap não traz nada, ou nem se cria.
    if (![[NSBundle mainBundle] objectForInfoDictionaryKey:@"NSAudioCaptureUsageDescription"]) {
        NSLog(@"[Audio Capture] Falta NSAudioCaptureUsageDescription no Info.plist.");
        ZPAvisar(NSLocalizedString(@"rec_music_failed_title", @"Não foi possível gravar o Música"),
                 NSLocalizedString(@"rec_music_failed_text", @"Ver a permissão de gravação de áudio"));
        return NO;
    }

    NSRunningApplication *musica =
        [NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.apple.Music"].firstObject;

    AudioObjectID processo = kAudioObjectUnknown;
    if (musica) {
        pid_t pid = musica.processIdentifier;
        UInt32 tamanho = sizeof(processo);
        AudioObjectPropertyAddress endereco = { kAudioHardwarePropertyTranslatePIDToProcessObject,
                                                kAudioObjectPropertyScopeGlobal,
                                                kAudioObjectPropertyElementMain };
        AudioObjectGetPropertyData(kAudioObjectSystemObject, &endereco, sizeof(pid), &pid, &tamanho, &processo);
    }
    // O Música só aparece ao CoreAudio depois de ter tocado alguma coisa.
    if (processo == kAudioObjectUnknown) {
        ZPAvisar(NSLocalizedString(@"rec_music_absent_title", @"O Música não está a tocar"),
                 NSLocalizedString(@"rec_music_absent_text", @"Abrir o Música e pôr a tocar"));
        return NO;
    }

    // Mistura estéreo do processo, e não o tap preso a um dispositivo: assim a
    // gravação continua se o Música mudar de saída a meio.
    CATapDescription *descricao = [[CATapDescription alloc] initStereoMixdownOfProcesses:@[@(processo)]];
    descricao.name = @"tocaTintas";
    descricao.privateTap = YES;

    AudioObjectID tap = kAudioObjectUnknown;
    OSStatus estado = AudioHardwareCreateProcessTap(descricao, &tap);
    if (estado != noErr) {
        NSLog(@"[Audio Capture] AudioHardwareCreateProcessTap falhou (%d).", (int)estado);
        ZPAvisar(NSLocalizedString(@"rec_music_failed_title", @"Não foi possível gravar o Música"),
                 NSLocalizedString(@"rec_music_failed_text", @"Ver a permissão de gravação de áudio"));
        return NO;
    }

    AudioStreamBasicDescription formato = {0};
    UInt32 tamanho = sizeof(formato);
    AudioObjectPropertyAddress fa = { kAudioTapPropertyFormat,
                                      kAudioObjectPropertyScopeGlobal,
                                      kAudioObjectPropertyElementMain };
    AudioObjectGetPropertyData(tap, &fa, 0, NULL, &tamanho, &formato);

    // Um tap não se lê sozinho: entra como sub-tap de um agregado privado, que
    // só existe enquanto se grava e não aparece a mais ninguém.
    NSDictionary *agregado = @{
        @kAudioAggregateDeviceNameKey:         @"tocaTintas — Música",
        @kAudioAggregateDeviceUIDKey:          [NSUUID UUID].UUIDString,
        @kAudioAggregateDeviceIsPrivateKey:    @YES,
        @kAudioAggregateDeviceTapAutoStartKey: @YES,
        @kAudioAggregateDeviceTapListKey:      @[ @{ @kAudioSubTapUIDKey: descricao.UUID.UUIDString } ],
    };
    AudioObjectID dispositivo = kAudioObjectUnknown;
    estado = AudioHardwareCreateAggregateDevice((__bridge CFDictionaryRef)agregado, &dispositivo);
    AudioDeviceIOProcID ioProc = NULL;
    if (estado == noErr) {
        estado = AudioDeviceCreateIOProcID(dispositivo, ZPIOProcMusica, (__bridge void *)self, &ioProc);
    }
    if (estado == noErr) {
        // Os campos lêem-se na ioQueue (o cabeçalho, o vigia); escrevem-se lá
        // também, antes de chegar a primeira amostra.
        double taxa = formato.mSampleRate > 0 ? formato.mSampleRate : 48000.0;
        dispatch_sync(self.ioQueue, ^{
            self.recordSampleRate = taxa;
            self.recordChannels = 2;
            memset(&self->_vigia, 0, sizeof(self->_vigia));
        });
        estado = AudioDeviceStart(dispositivo, ioProc);
    }
    if (estado != noErr) {
        NSLog(@"[Audio Capture] Agregado do tap do Música falhou (%d).", (int)estado);
        if (ioProc) AudioDeviceDestroyIOProcID(dispositivo, ioProc);
        if (dispositivo != kAudioObjectUnknown) AudioHardwareDestroyAggregateDevice(dispositivo);
        AudioHardwareDestroyProcessTap(tap);
        ZPAvisar(NSLocalizedString(@"rec_music_failed_title", @"Não foi possível gravar o Música"),
                 NSLocalizedString(@"rec_music_failed_text", @"Ver a permissão de gravação de áudio"));
        return NO;
    }

    self.tapMusica = tap;
    self.agregadoMusica = dispositivo;
    self.ioProcMusica = ioProc;

    NSLog(@"[Audio Capture] A gravar do Música: %.0f Hz, %u canais no tap.",
          formato.mSampleRate, (unsigned)formato.mChannelsPerFrame);

    // Fora dos AirPods não há binaural: grava-se, mas diz-se o que se está a
    // gravar. Sem saída aberta (o Música em pausa) não se sabe, e cala-se.
    BOOL haBluetooth = NO;
    NSArray<NSString *> *saidas = ZPSaidasDoProcesso(processo, &haBluetooth);
    if (saidas.count > 0 && !haBluetooth) {
        ZPAvisar(NSLocalizedString(@"rec_music_not_headphones_title", @"Isto não é o binaural do Atmos"),
                 [NSString stringWithFormat:NSLocalizedString(@"rec_music_not_headphones_text", @"O Música toca para «%@»"),
                  [saidas componentsJoinedByString:@", "]]);
    }

    [self comecarAVigiarACabeca];
    return YES;
}

- (void)pararCapturaDoMusica {
    [self.movimentoCabeca stopDeviceMotionUpdates];
    self.movimentoCabeca = nil;

    // AudioDeviceStop só volta quando o IOProc já não corre: depois disto não
    // entra mais nada na ioQueue.
    if (self.agregadoMusica != kAudioObjectUnknown) {
        AudioDeviceStop(self.agregadoMusica, self.ioProcMusica);
        AudioDeviceDestroyIOProcID(self.agregadoMusica, self.ioProcMusica);
        AudioHardwareDestroyAggregateDevice(self.agregadoMusica);
    }
    if (self.tapMusica != kAudioObjectUnknown) {
        AudioHardwareDestroyProcessTap(self.tapMusica);
    }
    self.agregadoMusica = kAudioObjectUnknown;
    self.tapMusica = kAudioObjectUnknown;
    self.ioProcMusica = NULL;
}

#pragma mark - Vigia do seguimento da cabeça

// Não há maneira de ler se os AirPods estão em «Fixo»: a escolha é guardada
// pelo sistema, fora do alcance das apps. Infere-se do efeito. Com o
// seguimento ligado, rodar a cabeça desloca o som para o lado contrário — à
// esquerda, o direito sobe — e a gravação apanha-o: medido, uns 2,5 dB de
// diferença entre os canais por cada 90°. Em «Fixo», o equilíbrio fica onde a
// música o põe, rode a cabeça o que rodar.
//
// Por isso: guinada da cabeça (CoreMotion) e equilíbrio esquerdo−direito, em
// janelas de meio segundo. Com a cabeça a ter rodado pelo menos 45° nos
// últimos 20 s, se o equilíbrio a acompanhar de perto (correlação de 0,7 ou
// mais) e se mexer pelo menos 1,5 dB, há seguimento — avisa-se uma vez por
// gravação. Sem a cabeça a mexer não há nada para medir, mas também não há
// estrago: é precisamente o movimento que fica gravado.

- (void)comecarAVigiarACabeca {
    // Sem esta chave no Info.plist, o CoreMotion termina a app ao pedir a
    // autorização. Sem ela grava-se na mesma; só não há vigia.
    if (![[NSBundle mainBundle] objectForInfoDictionaryKey:@"NSMotionUsageDescription"]) {
        NSLog(@"[Audio Capture] Falta NSMotionUsageDescription no Info.plist: sem vigia do seguimento da cabeça.");
        return;
    }
    CMHeadphoneMotionManager *movimento = [[CMHeadphoneMotionManager alloc] init];
    if (!movimento.isDeviceMotionAvailable
        || CMHeadphoneMotionManager.authorizationStatus == CMAuthorizationStatusDenied
        || CMHeadphoneMotionManager.authorizationStatus == CMAuthorizationStatusRestricted) {
        return;
    }
    self.movimentoCabeca = movimento;

    NSOperationQueue *fila = [[NSOperationQueue alloc] init];
    fila.maxConcurrentOperationCount = 1;
    __weak typeof(self) fraco = self;
    [movimento startDeviceMotionUpdatesToQueue:fila withHandler:^(CMDeviceMotion *dados, NSError *erro) {
        if (!dados) return;
        double bruta = dados.attitude.yaw;
        __strong typeof(fraco) forte = fraco;
        if (!forte) return;
        dispatch_async(forte.ioQueue, ^{
            ZPVigiaCabeca *v = &forte->_vigia;
            if (!v->haCabeca) {
                v->guinada = bruta * 180.0 / M_PI;
                v->haCabeca = YES;
            } else {
                // Desenrolar: a guinada salta de +π para −π ao passar para trás.
                double passo = bruta - v->guinadaBruta;
                if (passo >  M_PI) passo -= 2 * M_PI;
                if (passo < -M_PI) passo += 2 * M_PI;
                v->guinada += passo * 180.0 / M_PI;
            }
            v->guinadaBruta = bruta;
            v->activo = YES;
        });
    }];
}

// Na ioQueue, com cada bloco que entrou no ficheiro.
- (void)vigiarAmostras:(const float *)par tramas:(UInt32)tramas {
    ZPVigiaCabeca *v = &_vigia;
    if (!v->activo || v->avisado) return;

    for (UInt32 i = 0; i < tramas; ++i) {
        v->somaEsq += (double)par[2*i]   * par[2*i];
        v->somaDir += (double)par[2*i+1] * par[2*i+1];
    }
    v->tramas += tramas;
    if (v->tramas < (unsigned long long)(self.recordSampleRate * 0.5)) return;

    // Fecha-se a janela. As silenciosas (abaixo de −60 dBFS) não contam: o
    // equilíbrio de quase nada é ruído.
    double mediaEsq = v->somaEsq / v->tramas, mediaDir = v->somaDir / v->tramas;
    v->somaEsq = v->somaDir = 0;
    v->tramas = 0;
    if (!v->haCabeca || (mediaEsq + mediaDir) / 2 < 1e-6) return;

    v->guinadas[v->proxima] = v->guinada;
    v->equilibrios[v->proxima] = 10.0 * log10((mediaEsq + 1e-12) / (mediaDir + 1e-12));
    v->proxima = (v->proxima + 1) % kZPJanelasVigia;
    if (v->n < kZPJanelasVigia) v->n++;
    if (v->n < 8) return;

    double mg = 0, me = 0, gMin = 1e9, gMax = -1e9;
    for (int i = 0; i < v->n; ++i) {
        mg += v->guinadas[i];
        me += v->equilibrios[i];
        gMin = fmin(gMin, v->guinadas[i]);
        gMax = fmax(gMax, v->guinadas[i]);
    }
    mg /= v->n;
    me /= v->n;
    if (gMax - gMin < 45.0) return;

    double sgg = 0, see = 0, sge = 0;
    for (int i = 0; i < v->n; ++i) {
        double g = v->guinadas[i] - mg, e = v->equilibrios[i] - me;
        sgg += g * g;
        see += e * e;
        sge += g * e;
    }
    if (sgg <= 0 || see <= 0) return;
    double r = sge / sqrt(sgg * see);
    double variacao = fabs(sge / sgg) * (gMax - gMin);   // dB que a cabeça explica
    if (fabs(r) < 0.7 || variacao < 1.5) return;

    v->avisado = YES;
    NSLog(@"[Audio Capture] Seguimento da cabeça na gravação: r = %.2f, %.1f dB em %.0f°.",
          r, variacao, gMax - gMin);
    ZPAvisar(NSLocalizedString(@"rec_head_tracking_title", @"O seguimento da cabeça está a ficar gravado"),
             NSLocalizedString(@"rec_head_tracking_text", @"Pôr o áudio espacial em Fixo"));
}

#pragma mark - Vigia da grelha

// O que o Música entrega ao BlackHole sem mexer no som são as amostras do
// master, e essas caem todas nos degraus de 16 ou de 24 bits: em float,
// multiplicar por 2^15 ou por 2^23 dá um inteiro exacto. Basta uma
// reamostragem (a frequência do BlackHole diferente da do master), o volume
// abaixo do máximo, o equalizador, o Sound Check ou o crossfade para as tirar
// de lá — e o resultado ouve-se bem, só não é o master. Medido em 2026-10: a
// 48 kHz com um master de 44,1, 92 % das amostras fora; com a frequência certa,
// nenhuma.
//
// Por isso janelas de um segundo de som (os silêncios digitais não contam: zero
// está em todas as grelhas; nem o ruído abaixo de meio degrau de 16 bits, que o
// Música põe nas faixas mudas), e o estado da gravação a cada uma, que o botão ⏺
// mostra pela cor:
//
//   bit-exacta              nada fora da grelha até agora           vermelho
//   houve falhas            algumas tramas fora, ou esteve mal       amarelo
//                           e já não está, ou perdeu-se som,
//                           ou veio repetido (ZPTampaoAtrasado.h)
//   mal                     mais de metade da janela fora            laranja
//
// O amarelo não volta a vermelho: quer dizer que há um pedaço do ficheiro que
// não é o master, e isso não se desfaz. Som perdido também é isso — falta um
// pedaço, e as amostras dos dois lados ficam encostadas — e por isso também dá
// amarelo (ver -registarTempo:host:tramas:frequencia:). A primeira vez que fica laranja há
// também um aviso, que diz porquê. As rampas do Música junto ao silêncio
// (kZPTramasDeRampa) não contam: davam amarelo em todas as gravações.

static void ZPPublicarEstadoDaGrelha(ZPEstadoDaGrelha estado) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:kZPAudioCaptureGridStateNotification
                                                            object:nil
                                                          userInfo:@{ @"estado": @(estado) }];
    });
}

- (void)avisarQueAGrelhaEstaMal {
    ZPAvisar(NSLocalizedString(@"rec_off_grid_title", @"A gravação não é bit-exacta"),
             [NSString stringWithFormat:NSLocalizedString(@"rec_off_grid_text", @"O som está a ser recalculado (%.1f kHz)"),
              self.recordSampleRate / 1000.0]);
}

- (void)vigiarGrelha:(const float *)par tramas:(UInt32)tramas {
    ZPVigiaGrelha *g = &_grelha;
    BOOL haSom = NO;

    for (UInt32 i = 0; i < tramas; ++i) {
        float e = par[2*i], d = par[2*i+1];
        // Multiplicar por potências de 2 é exacto em float.
        float e16 = e * 32768.0f, d16 = d * 32768.0f;
        // Abaixo de meio degrau de 16 bits é silêncio, mesmo sem ser zero: o
        // Música, quando arranca do zero uma faixa muda (a «Magic Window» do
        // Geogaddi, 2026-11-21), põe-lhe ruído abaixo de 1 LSB, fora de todas as
        // grelhas, e o ⏺ dava a gravação por estragada. Num master de 16 bits
        // não há amostras destas; num de 24, um volume ou um efeito mexem
        // também nas amostras com som, e essas continuam a contar. Os silêncios
        // da TOC (-registarSilencios:) continuam a ser só os zeros exactos.
        if (fabsf(e16) < 0.5f && fabsf(d16) < 0.5f) {
            // Uma sequência curta fora da grelha mesmo antes do silêncio é a
            // rampa de saída: descontam-se as tramas que já tinham contado.
            if (g->sequenciaFora > 0 && g->sequenciaFora <= kZPTramasDeRampa) {
                g->fora24 -= MIN(g->fora24, g->sequenciaFora);
            }
            g->sequenciaFora = 0;
            g->desdeSilencio = 0;
            continue;
        }
        haSom = YES;
        g->tramas++;
        g->desdeSilencio++;
        float e24 = e * 8388608.0f, d24 = d * 8388608.0f;
        if (e16 != rintf(e16) || d16 != rintf(d16)) g->fora16++;
        if (e24 != rintf(e24) || d24 != rintf(d24)) {
            g->sequenciaFora++;
            // A rampa de entrada, logo a seguir ao silêncio, não conta.
            if (g->desdeSilencio > kZPTramasDeRampa) g->fora24++;
        } else {
            g->sequenciaFora = 0;
        }
    }
    if (haSom && !self.gravouSom) self.gravouSom = YES;
    if (g->tramas < (unsigned long long)self.recordSampleRate) return;

    double fracao24 = (double)g->fora24 / g->tramas;
    ZPEstadoDaGrelha novo = g->estado;
    if (fracao24 > 0.5) {
        novo = ZPEstadoDaGrelhaMal;
    } else if (g->fora24 > 0 || g->estado == ZPEstadoDaGrelhaMal) {
        novo = ZPEstadoDaGrelhaHouveFalhas;
    }

    if (novo == ZPEstadoDaGrelhaMal && !g->avisado) {
        g->avisado = YES;
        NSLog(@"[Audio Capture] Gravação fora da grelha: %.0f %% das tramas fora dos degraus de 24 bits, a %.0f Hz.",
              100.0 * fracao24, self.recordSampleRate);
        if (!self.adiarAvisoDaGrelha) [self avisarQueAGrelhaEstaMal];
    } else if (novo == ZPEstadoDaGrelhaBitExacta && !g->registado) {
        g->registado = YES;
        int bits = g->fora16 * 100 < g->tramas ? 16 : 24;
        NSLog(@"[Audio Capture] Gravação bit-exacta: %d bits, %.0f Hz.", bits, self.recordSampleRate);
    }
    if (novo != g->estado) {
        g->estado = novo;
        ZPPublicarEstadoDaGrelha(novo);
    }
    g->tramas = g->fora16 = g->fora24 = 0;
}

#pragma mark - Audio Capture Management

- (void)startAudioCapture {
    // If the audio engine is already running, no need to reinstall the tap
    if (self.audioEngine.isRunning) {
        #ifdef DEBUG
        NSLog(@"[Audio Capture] Audio engine is already running.");
        #endif
        return;
    }

    [self installAudioTap];

    NSError *engineError = nil;
    if (![self.audioEngine startAndReturnError:&engineError]) {
        #ifdef DEBUG
        NSLog(@"[Audio Capture] Error starting audio engine: %@", engineError.localizedDescription);
        #endif
    } else {
        #ifdef DEBUG
        NSLog(@"[Audio Capture] Audio capturing started.");
        #endif
    }
}

- (void)stopAudioCapture {
    if (self.engineConfigObserver) {
        [[NSNotificationCenter defaultCenter] removeObserver:self.engineConfigObserver];
        self.engineConfigObserver = nil;
    }
    if (self.audioEngine.isRunning) {
        [self.audioEngine.inputNode removeTapOnBus:0];
        [self.audioEngine stop];
        #ifdef DEBUG
        NSLog(@"[Audio Capture] Audio engine stopped.");
        #endif
    }
}

- (void)installAudioTap {
    AVAudioInputNode *inputNode = self.audioEngine.inputNode;

    // Antes de ler o formato: a entrada é o BlackHole, não o que o sistema
    // tiver como dispositivo por omissão. Repete-se aqui e não só no arranque
    // porque este método volta a correr a cada reconfiguração de áudio.
    ZPBindEngineInputToLoopback(self.audioEngine);

    // Remover um tap anterior antes de instalar: instalar por cima de um tap
    // existente lança excepção, e este método volta a correr sempre que o
    // dispositivo de áudio muda (ver o observador mais abaixo) — trocar de
    // saída a meio de uma gravação passava por aqui.
    [inputNode removeTapOnBus:0];

    AVAudioFormat *inputFormat = [inputNode inputFormatForBus:0];

    if (!inputFormat || inputFormat.channelCount == 0 || inputFormat.sampleRate == 0) {
        #ifdef DEBUG
        NSLog(@"[Audio Capture] Formato de entrada inválido: %.0f Hz, %u canais.",
              inputFormat.sampleRate, inputFormat.channelCount);
        #endif
        return;
    }

    // Grava-se em vírgula flutuante de 32 bits, à frequência do próprio
    // dispositivo.
    //
    // Porquê: com o volume de saída a 25 %, o sinal chega ao tap a −12 dB e
    // ocupa só um quarto da escala. Passá-lo a Int16 aí atirava fora dois bits
    // de resolução, que nenhuma normalização posterior no Audacity recupera —
    // amplificar depois é amplificar também o ruído de quantização já gravado.
    // Em float de 32 bits a atenuação não custa resolução nenhuma (são 24 bits
    // de mantissa a acompanhar o expoente), e a normalização passa a ser
    // exacta. Manter a frequência do dispositivo evita ainda a reamostragem.
    AVAudioFormat *recordFormat = [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatFloat32
                                                                   sampleRate:inputFormat.sampleRate
                                                                     channels:2
                                                                  interleaved:YES];

    self.recordConverter = [[AVAudioConverter alloc] initFromFormat:inputFormat toFormat:recordFormat];
    // Com o BlackHole de 16 canais, disposição discreta: sem mapa o conversor
    // não acha «esquerdo» nem «direito» e grava silêncio. Ver a mesma nota no
    // ZPAirPlayStreamer.
    if (inputFormat.channelCount > 2) {
        self.recordConverter.channelMap = @[@0, @1];
    }
    self.recordBuffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:recordFormat frameCapacity:8192];

    __weak typeof(self) weakSelf = self;

    if (self.engineConfigObserver) {
        [[NSNotificationCenter defaultCenter] removeObserver:self.engineConfigObserver];
    }
    self.engineConfigObserver = [[NSNotificationCenter defaultCenter]
        addObserverForName:AVAudioEngineConfigurationChangeNotification
                    object:self.audioEngine
                     queue:nil
                usingBlock:^(NSNotification *note) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        if (!strongSelf.isRecording) return;
        #ifdef DEBUG
        NSLog(@"[Audio Capture] Reconfiguração do engine detectada — a reinstalar tap.");
        #endif
        [strongSelf installAudioTap];
        NSError *engineError = nil;
        if (![strongSelf.audioEngine startAndReturnError:&engineError]) {
            #ifdef DEBUG
            NSLog(@"[Audio Capture] Erro ao reiniciar engine após reconfiguração: %@", engineError.localizedDescription);
            #endif
        }
    }];

    // A versão sem «error:» ficou obsoleta no macOS 27, e a nova é melhor do que
    // uma simples troca de nome: a antiga falhava com excepção, esta diz o que
    // correu mal e deixa-nos registá-lo.
    NSError *erroDoTap = nil;
    BOOL tapInstalado = [inputNode installTapOnBus:0
                                        bufferSize:4096
                                            format:inputFormat
                                             error:&erroDoTap
                                             block:^(AVAudioPCMBuffer *buffer, AVAudioTime *when) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.isRecording || buffer.frameLength == 0) {
            return;
        }

        NSError *recError = nil;
        [strongSelf.recordConverter convertToBuffer:strongSelf.recordBuffer fromBuffer:buffer error:&recError];
        if (recError) {
            #ifdef DEBUG
            NSLog(@"[Audio Capture] Erro a converter para float: %@", recError.localizedDescription);
            #endif
            return;
        }

        // A frequência e o número de canais do ficheiro são os do primeiro
        // bloco que entrar; é com eles que o cabeçalho é escrito no fim.
        if (strongSelf.recordSampleRate <= 0.0) {
            strongSelf.recordSampleRate = strongSelf.recordConverter.outputFormat.sampleRate;
            strongSelf.recordChannels   = strongSelf.recordConverter.outputFormat.channelCount;
        }

        NSUInteger recLength = strongSelf.recordBuffer.frameLength
                               * strongSelf.recordConverter.outputFormat.streamDescription->mBytesPerFrame;
        // Copiar os bytes antes de sair do thread de áudio
        NSData *floatData = [NSData dataWithBytes:strongSelf.recordBuffer.floatChannelData[0]
                                           length:recLength];
        double tempo = when.isSampleTimeValid ? (double)when.sampleTime : -1.0;
        uint64_t host = when.isHostTimeValid ? when.hostTime : 0;
        AVAudioFrameCount tramasDeEntrada = buffer.frameLength;
        double frequenciaDeEntrada = buffer.format.sampleRate;

        dispatch_async(strongSelf.ioQueue, ^{
            // O descritor é posto a nil no -finalizeRecordingFile, nesta mesma
            // fila em série: o que chegue depois disso vem tarde.
            NSFileHandle *handle = strongSelf.recordFileHandle;
            if (!handle) return;

            NSError *writeError = nil;
            if (![handle writeData:floatData error:&writeError]) {
                #ifdef DEBUG
                NSLog(@"[Audio Capture] Erro a escrever no ficheiro: %@", writeError.localizedDescription);
                #endif
                return;
            }
            UInt32 tramas = (UInt32)(floatData.length / (2 * sizeof(float)));
            [strongSelf registarTempo:tempo host:host tramas:tramasDeEntrada frequencia:frequenciaDeEntrada];
            [strongSelf registarSilencios:floatData.bytes tramas:tramas];
            [strongSelf registarRepetidas:floatData.bytes tramas:tramas];
            strongSelf.recordDataBytes += floatData.length;
            [strongSelf vigiarGrelha:floatData.bytes tramas:tramas];
        });
    }];

    if (!tapInstalado) {
        #ifdef DEBUG
        NSLog(@"[Audio Capture] Não foi possível instalar o tap: %@", erroDoTap.localizedDescription);
        #endif
    }
}

- (void)dealloc {
    if (_engineConfigObserver) {
        [[NSNotificationCenter defaultCenter] removeObserver:_engineConfigObserver];
    }
    free(_tampao);
}

@end
