//
//  ZPImportarCD.m
//  tocaTintas
//
//  Ver ZPImportarCD.h. O riporinador corre com as opções do ~/.abcde.conf de
//  antes (-N 12) e grava faixaNN.wav, e faixa00.wav com a zona antes da faixa
//  1, numa pasta tocaTintas-CD-<cddb>-<data> em /var/tmp. O progresso é o
//  tamanho dos WAV contra o que o TOC promete; quando já está tudo escrito e o
//  riporinador ainda corre, é a segunda fase, a reler os sectores difíceis.
//  Os WAV apagam-se quando todas as faixas saíram e a extracção acabou sem
//  sectores perdidos; senão ficam, e o relatório diz onde.
//

#import "ZPImportarCD.h"
#import "ZPPosGravacao.h"
#import "ZPBarraDeProgresso.h"
#import <CommonCrypto/CommonDigest.h>
#include <sys/mount.h>

typedef NS_ENUM(NSInteger, ZPFaseDoCD) {
    ZPFaseParado,
    ZPFaseAExtrair,
    ZPFaseAProcessar,
    ZPFaseFeito,
};

#pragma mark - O TOC

// O TOC da primeira sessão (num CD-Extra, a do áudio): as faixas de áudio, os
// seus números e Start Block (já com os 150 do pré-intervalo, como os do
// MusicBrainz), e o leadout. nil sem faixas de áudio.
static NSDictionary *ZPTOCDoVolume(NSURL *volume) {
    NSData *dados = [NSData dataWithContentsOfURL:[volume URLByAppendingPathComponent:@".TOC.plist"]];
    if (!dados) return nil;
    NSDictionary *toc = [NSPropertyListSerialization propertyListWithData:dados options:0 format:NULL error:NULL];
    if (![toc isKindOfClass:[NSDictionary class]]) return nil;
    NSDictionary *sessao = [toc[@"Sessions"] isKindOfClass:[NSArray class]] ? [toc[@"Sessions"] firstObject] : nil;
    NSArray *faixas = sessao[@"Track Array"];
    long leadout = [sessao[@"Leadout Block"] longValue];
    if (![faixas isKindOfClass:[NSArray class]] || leadout <= 0) return nil;
    NSMutableArray<NSNumber *> *offsets = [NSMutableArray array], *numeros = [NSMutableArray array];
    for (NSDictionary *f in faixas) {
        if ([f[@"Data"] boolValue]) continue;
        long n = [f[@"Point"] longValue];
        if (n < 1 || n > 99) continue;
        [numeros addObject:@(n)];
        [offsets addObject:@([f[@"Start Block"] longValue])];
    }
    if (!offsets.count) return nil;
    return @{ @"offsets": offsets, @"numeros": numeros, @"leadout": @(leadout) };
}

// O identificador freedb (o «CDDB» da fonoteca e do abcde): o mesmo cálculo
// do ZPIdentificadorFreedbDoCD do ZPPrincipal.
static NSString *ZPCDDB(NSArray<NSNumber *> *offsets, long leadout) {
    long soma = 0;
    for (NSNumber *o in offsets) for (long s = o.longValue / 75; s > 0; s /= 10) soma += s % 10;
    long duracao = leadout / 75 - offsets[0].longValue / 75;
    uint32_t id = (uint32_t)(((soma % 0xff) << 24) | (duracao << 8) | (long)offsets.count);
    return [NSString stringWithFormat:@"%08x", id];
}

// O identificador do MusicBrainz: o do ZPDiscIDMusicBrainzDoCD do ZPPrincipal.
static NSString *ZPDiscID(NSArray<NSNumber *> *offsets, NSArray<NSNumber *> *numeros, long leadout) {
    long deslocamentos[100] = {0};
    deslocamentos[0] = leadout;
    for (NSUInteger i = 0; i < offsets.count; ++i) deslocamentos[numeros[i].longValue] = offsets[i].longValue;
    NSMutableString *texto = [NSMutableString stringWithFormat:@"%02lX%02lX", numeros.firstObject.longValue, numeros.lastObject.longValue];
    for (int i = 0; i < 100; i++) [texto appendFormat:@"%08lX", deslocamentos[i]];
    NSData *bytes = [texto dataUsingEncoding:NSASCIIStringEncoding];
    unsigned char resumo[CC_SHA1_DIGEST_LENGTH];
    CC_SHA1(bytes.bytes, (CC_LONG)bytes.length, resumo);
    NSString *b64 = [[NSData dataWithBytes:resumo length:sizeof resumo] base64EncodedStringWithOptions:0];
    b64 = [b64 stringByReplacingOccurrencesOfString:@"+" withString:@"."];
    b64 = [b64 stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
    return [b64 stringByReplacingOccurrencesOfString:@"=" withString:@"-"];
}

#pragma mark - O MusicBrainz

static NSData *ZPPedirAoMusicBrainzUmaVez(NSURL *url, NSInteger *codigoDevolvido, double *esperaPedida) {
    // Um pedido por segundo, no máximo, como o MusicBrainz pede.
    static NSDate *ultimo = nil;
    @synchronized ([ZPImportarCD class]) {
        if (ultimo) {
            NSTimeInterval falta = 1.1 + ultimo.timeIntervalSinceNow;
            if (falta > 0) [NSThread sleepForTimeInterval:falta];
        }
        ultimo = [NSDate date];
    }
    NSMutableURLRequest *pedido = [NSMutableURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                      timeoutInterval:20.0];
    NSString *versao = [NSBundle mainBundle].infoDictionary[@"CFBundleShortVersionString"] ?: @"0";
    [pedido setValue:[NSString stringWithFormat:@"tocaTintas/%@ ( https://github.com/zpamaral )", versao] forHTTPHeaderField:@"User-Agent"];
    [pedido setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    __block NSData *corpo = nil;
    __block NSInteger codigo = 0;
    dispatch_semaphore_t feito = dispatch_semaphore_create(0);
    __block double pedida = 0.0;
    [[[NSURLSession sharedSession] dataTaskWithRequest:pedido completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        if ([r isKindOfClass:[NSHTTPURLResponse class]]) {
            NSHTTPURLResponse *h = (NSHTTPURLResponse *)r;
            codigo = h.statusCode;
            pedida = [[h valueForHTTPHeaderField:@"Retry-After"] doubleValue];   // em segundos; uma data dá 0
        }
        if (!e && codigo == 200) corpo = d;
        dispatch_semaphore_signal(feito);
    }] resume];
    dispatch_semaphore_wait(feito, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(30 * NSEC_PER_SEC)));
    *codigoDevolvido = codigo;
    *esperaPedida = MIN(MAX(pedida, 0.0), 60.0);
    return corpo;
}

// O MusicBrainz responde muitas vezes 503 quando está carregado: em
// 2026-12-13, metade dos pedidos, com «Retry-After: 1» e
// «x-ratelimit-who: search-shed» ou «global» (o servidor a descartar carga,
// não um limite nosso). Insiste-se durante até 4 minutos, com esperas curtas a
// crescer devagar e nunca menores do que o Retry-After, nos erros passageiros:
// sem resposta, 429, 500, 502, 503 e 504. Corre sempre em segundo plano, ao
// mesmo tempo que a extracção, que demora mais. A mesma regra do ZPPedir do
// ZPPosGravacao.m. Em `codigoDevolvido`, o último código (404: não conhece).
static NSData *ZPPedirAoMusicBrainz(NSURL *url, NSInteger *codigoDevolvido) {
    static const double esperas[] = { 1.0, 2.0, 3.0, 5.0, 8.0, 13.0, 20.0 };
    const int nEsperas = (int)(sizeof esperas / sizeof esperas[0]);
    NSDate *inicio = [NSDate date];
    NSInteger codigo = 0;
    for (int tentativa = 0; ; ++tentativa) {
        double pedida = 0.0;
        NSData *corpo = ZPPedirAoMusicBrainzUmaVez(url, &codigo, &pedida);
        BOOL passageiro = codigo == 0 || codigo == 429 || codigo == 500 || codigo == 502 || codigo == 503 || codigo == 504;
        double espera = MAX(esperas[MIN(tentativa, nEsperas - 1)], pedida);
        if (corpo || !passageiro || -inicio.timeIntervalSinceNow + espera > 240.0) {
            if (codigoDevolvido) *codigoDevolvido = codigo;
            return corpo;
        }
        [NSThread sleepForTimeInterval:espera];
    }
}

static id ZPJSON(NSData *d) {
    return d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:NULL] : nil;
}

static id ZPValor(id v) { return (v && v != [NSNull null]) ? v : nil; }

static NSString *ZPCredito(NSArray *credito) {
    NSMutableString *s = [NSMutableString string];
    for (NSDictionary *c in [credito isKindOfClass:[NSArray class]] ? credito : @[]) {
        [s appendString:ZPValor(c[@"name"]) ?: @""];
        [s appendString:ZPValor(c[@"joinphrase"]) ?: @""];
    }
    return s;
}

#pragma mark -

#pragma mark - Os nomes do Música

// Quando o MusicBrainz não conhece o disco (ou não respondeu): os nomes que o
// Música pediu ao Gracenote ao ver o CD, com a forma de uma edição do
// MusicBrainz (título, crédito, data, um suporte com as faixas) e «_doMusica».
// Só se o Música já estiver a correr (não se abre por isto) e se o CD dele
// tiver as mesmas faixas, com as durações a bater o TOC (±2 s). Os títulos vêm
// como o Gracenote os escreve, em maiúsculas de título: revêem-se à mão.
static NSDictionary *ZPEdicaoDoMusica(NSDictionary *disco) {
    if (![NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.apple.Music"].count) return nil;
    NSArray<NSNumber *> *offsets = disco[@"offsets"];
    long leadout = [disco[@"leadout"] longValue];
    if (!offsets.count) return nil;
    // Separadores de unidade (31) e de registo (30): nenhum nome os traz.
    NSString *guiao =
        @"tell application \"Music\"\n"
        @" set us to character id 31\n"
        @" set rs to character id 30\n"
        @" set s to first source whose kind is audio CD\n"
        @" set p to first playlist of s\n"
        @" set out to \"\"\n"
        @" repeat with t in tracks of p\n"
        @"  set out to out & (track number of t) & us & (name of t) & us & (artist of t) & us & (album of t) & us & (album artist of t) & us & (year of t) & us & (duration of t) & rs\n"
        @" end repeat\n"
        @" return out\n"
        @"end tell";
    NSTask *t = [[NSTask alloc] init];
    t.executableURL = [NSURL fileURLWithPath:@"/usr/bin/osascript"];
    t.arguments = @[ @"-e", guiao ];
    t.environment = @{ @"LC_ALL": @"C" };   // a duração com ponto decimal
    NSPipe *tubo = [NSPipe pipe];
    t.standardOutput = tubo;
    t.standardError = [NSFileHandle fileHandleWithNullDevice];
    if (![t launchAndReturnError:NULL]) return nil;
    NSData *d = [tubo.fileHandleForReading readDataToEndOfFile];
    [t waitUntilExit];
    if (t.terminationStatus != 0) return nil;
    NSString *s = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
    s = [s stringByTrimmingCharactersInSet:[NSCharacterSet newlineCharacterSet]];
    NSString *us = [NSString stringWithFormat:@"%C", (unichar)31], *rs = [NSString stringWithFormat:@"%C", (unichar)30];
    NSMutableArray<NSDictionary *> *faixas = [NSMutableArray array];
    NSString *album = nil, *artista = nil, *ano = nil;
    for (NSString *registo in [s componentsSeparatedByString:rs]) {
        NSArray<NSString *> *c = [registo componentsSeparatedByString:us];
        if (c.count < 7) continue;
        [faixas addObject:@{ @"position": @(c[0].integerValue), @"title": c[1], @"_artista": c[2],
                             @"_duracao": @([c[6] stringByReplacingOccurrencesOfString:@"," withString:@"."].doubleValue) }];
        if (!album.length) album = c[3];
        if (!artista.length) artista = c[4].length ? c[4] : c[2];
        if (!ano.length && c[5].integerValue > 0) ano = c[5];
    }
    if (faixas.count != offsets.count || !album.length) return nil;
    for (NSUInteger k = 0; k < offsets.count; ++k) {
        long fim = k + 1 < offsets.count ? offsets[k+1].longValue : leadout;
        double doTOC = (fim - offsets[k].longValue) / 75.0;
        if (fabs([faixas[k][@"_duracao"] doubleValue] - doTOC) > 2.0) return nil;   // outro disco
    }
    NSMutableArray *dasFaixas = [NSMutableArray array];
    for (NSDictionary *f in faixas) {
        NSMutableDictionary *mt = [@{ @"position": f[@"position"], @"title": f[@"title"] } mutableCopy];
        if ([f[@"_artista"] length] && ![f[@"_artista"] isEqualToString:artista]) mt[@"artist-credit"] = @[ @{ @"name": f[@"_artista"] } ];
        [dasFaixas addObject:mt];
    }
    NSMutableDictionary *e = [@{ @"title": album, @"artist-credit": @[ @{ @"name": artista ?: @"" } ], @"_doMusica": @YES,
                                 @"media": @[ @{ @"position": @1, @"track-count": @(faixas.count), @"tracks": dasFaixas } ] } mutableCopy];
    if (ano) e[@"date"] = ano;
    return e;
}

@interface ZPImportarCD () <NSTableViewDataSource, NSTableViewDelegate, NSWindowDelegate>
@property (nonatomic, strong) NSTextField *cabecalho, *estado;
@property (nonatomic, strong) ZPBarraDeProgresso *barra;
@property (nonatomic, strong) NSScrollView *rolo;
@property (nonatomic, strong) NSTableView *tabela;
@property (nonatomic, strong) NSImageView *imagem;
@property (nonatomic, strong) NSButton *botaoCancelar, *botaoPrincipal;

@property (nonatomic) ZPFaseDoCD fase;
@property (nonatomic) NSUInteger geracao;          // muda a cada disco e a cada cancelamento
@property (nonatomic, strong) NSTask *tarefa;
@property (nonatomic, strong) NSURL *pasta;        // a dos WAV
@property (nonatomic, strong) NSDictionary *disco; // o que vai para o ZPProcessarCD
@property (nonatomic) long long bytesEsperados;
@property (nonatomic, strong) NSTimer *relogio;
@property (nonatomic, strong) NSDate *inicio;
@property (nonatomic, copy) NSString *leitor;
@property (nonatomic) BOOL extraido, escolhido;
@property (nonatomic) int estadoDaExtraccao;
@property (nonatomic, copy) NSArray<NSDictionary *> *edicoes;   // as do discid, com «_suporte»
@property (nonatomic, strong, nullable) NSDictionary *edicaoEscolhida;
@property (nonatomic, strong) NSMutableDictionary<NSString *, id> *capas;   // mbid → NSImage ou NSNull
@property (nonatomic, copy) NSArray<NSURL *> *pastasFeitas;
@end

@implementation ZPImportarCD

+ (instancetype)partilhado {
    static ZPImportarCD *um;
    static dispatch_once_t umaVez;
    dispatch_once(&umaVez, ^{ um = [[ZPImportarCD alloc] init]; });
    return um;
}

// Só se abre o .TOC.plist dos volumes «cddafs». O getfsstat com MNT_NOWAIT dá
// o tipo de cada volume pelo que o núcleo já sabe, sem lhes tocar: um disco a
// dormir não acorda, e um volume de rede que deixou de responder não prende.
+ (NSURL *)volumeDoCD {
    int n = getfsstat(NULL, 0, MNT_NOWAIT);
    if (n <= 0) return nil;
    struct statfs *volumes = calloc((size_t)n, sizeof(struct statfs));
    if (!volumes) return nil;
    n = getfsstat(volumes, (int)((size_t)n * sizeof(struct statfs)), MNT_NOWAIT);
    NSURL *cd = nil;
    for (int i = 0; i < n && !cd; ++i) {
        if (strcmp(volumes[i].f_fstypename, "cddafs") != 0) continue;
        NSURL *v = [NSURL fileURLWithFileSystemRepresentation:volumes[i].f_mntonname isDirectory:YES relativeToURL:nil];
        if (ZPTOCDoVolume(v)) cd = v;
    }
    free(volumes);
    return cd;
}

- (instancetype)init {
    NSWindow *janela = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 600, 150)
                                                   styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable
                                                     backing:NSBackingStoreBuffered defer:YES];
    self = [super initWithWindow:janela];
    if (!self) return nil;
    janela.title = NSLocalizedString(@"cd_title", @"Processar CD");
    janela.releasedWhenClosed = NO;
    janela.delegate = self;
    _capas = [NSMutableDictionary dictionary];
    _edicoes = @[];
    [self montar];
    [self disporComTabela:NO];
    [janela center];
    // A posição fica lembrada como a das outras janelas; o tamanho não, que
    // depende da fase: volta à pequena, com o topo onde ficou.
    janela.frameAutosaveName = @"ZPProcessarCD";
    [self disporComTabela:NO];
    return self;
}

- (BOOL)ocupado {
    return self.fase == ZPFaseAExtrair || self.fase == ZPFaseAProcessar;
}

#pragma mark - A janela

static NSTextField *ZPRotulo(CGFloat tamanho, BOOL negrito) {
    NSTextField *t = [NSTextField labelWithString:@""];
    t.font = negrito ? [NSFont boldSystemFontOfSize:tamanho] : [NSFont systemFontOfSize:tamanho];
    t.lineBreakMode = NSLineBreakByTruncatingTail;
    t.selectable = YES;
    return t;
}

- (void)montar {
    NSView *v = self.window.contentView;
    self.cabecalho = ZPRotulo(14, YES);
    self.estado = ZPRotulo(12, NO);
    self.estado.textColor = [NSColor secondaryLabelColor];
    // Até duas linhas: no fim, a verificação numa e a perda ou os WAV guardados na outra.
    self.estado.maximumNumberOfLines = 2;
    self.estado.lineBreakMode = NSLineBreakByWordWrapping;
    self.estado.cell.truncatesLastVisibleLine = YES;
    self.barra = [[ZPBarraDeProgresso alloc] initWithFrame:NSZeroRect];

    NSTableView *t = [[NSTableView alloc] initWithFrame:NSZeroRect];
    NSArray<NSArray *> *colunas = @[
        @[@"titulo",   NSLocalizedString(@"cd_col_title", @"Título"), @140],
        @[@"pais",     NSLocalizedString(@"cd_col_country", @"País"), @40],
        @[@"data",     NSLocalizedString(@"cd_col_date", @"Data"), @78],
        @[@"editora",  NSLocalizedString(@"cd_col_label", @"Editora"), @100],
        @[@"catalogo", NSLocalizedString(@"cd_col_catno", @"N.º de catálogo"), @90],
        @[@"barras",   NSLocalizedString(@"cd_col_barcode", @"Código de barras"), @104],
        @[@"formato",  NSLocalizedString(@"cd_col_format", @"Formato"), @56],
    ];
    for (NSArray *c in colunas) {
        NSTableColumn *col = [[NSTableColumn alloc] initWithIdentifier:c[0]];
        col.title = c[1];
        col.width = [c[2] doubleValue];
        col.minWidth = 30;
        [t addTableColumn:col];
    }
    t.dataSource = self;
    t.delegate = self;
    t.usesAlternatingRowBackgroundColors = YES;
    t.columnAutoresizingStyle = NSTableViewLastColumnOnlyAutoresizingStyle;
    t.target = self;
    t.doubleAction = @selector(usarEdicao:);
    self.tabela = t;
    self.rolo = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    self.rolo.documentView = t;
    self.rolo.hasVerticalScroller = YES;
    self.rolo.borderType = NSBezelBorder;

    self.imagem = [[NSImageView alloc] initWithFrame:NSZeroRect];
    self.imagem.imageScaling = NSImageScaleProportionallyUpOrDown;
    self.imagem.imageFrameStyle = NSImageFrameNone;

    self.botaoCancelar = [NSButton buttonWithTitle:NSLocalizedString(@"cd_cancel", @"Cancelar") target:self action:@selector(cancelar:)];
    self.botaoCancelar.keyEquivalent = @"\e";
    self.botaoPrincipal = [NSButton buttonWithTitle:NSLocalizedString(@"cd_use", @"Usar esta edição") target:self action:@selector(usarEdicao:)];
    self.botaoPrincipal.keyEquivalent = @"\r";

    for (NSView *x in @[ self.cabecalho, self.estado, self.barra, self.rolo, self.imagem, self.botaoCancelar, self.botaoPrincipal ]) [v addSubview:x];
}

// Pequena enquanto extrai; maior, com a lista e a capa, enquanto se escolhe.
- (void)disporComTabela:(BOOL)comTabela {
    // Mais larga com a lista, para caberem as colunas (o código de barras é o
    // que distingue edições com o mesmo catálogo e a mesma data).
    const CGFloat largura = comTabela ? 820 : 600, altura = comTabela ? 436 : 166, m = 20;
    NSRect antes = self.window.frame;
    NSRect novo = [self.window frameRectForContentRect:NSMakeRect(0, 0, largura, altura)];
    novo.origin = NSMakePoint(NSMinX(antes), NSMaxY(antes) - NSHeight(novo));   // o topo fica onde estava
    [self.window setFrame:novo display:YES animate:self.window.visible];
    CGFloat y = altura - m - 20;
    self.cabecalho.frame = NSMakeRect(m, y, largura - 2 * m, 20);
    y -= 22;
    self.estado.frame = NSMakeRect(m, y - 16, largura - 2 * m, 34);
    y -= 32;
    self.barra.frame = NSMakeRect(m, y, largura - 2 * m, 8);
    const CGFloat lado = 140, baixo = 56;
    self.rolo.hidden = self.imagem.hidden = !comTabela;
    if (comTabela) {
        CGFloat topo = y - 12;
        self.rolo.frame = NSMakeRect(m, baixo, largura - 3 * m - lado, topo - baixo);
        self.imagem.frame = NSMakeRect(largura - m - lado, topo - lado, lado, lado);
    }
    [self.botaoPrincipal sizeToFit];
    [self.botaoCancelar sizeToFit];
    NSRect p = self.botaoPrincipal.frame, c = self.botaoCancelar.frame;
    p.size.width = MAX(p.size.width + 16, 110);
    c.size.width = MAX(c.size.width + 16, 100);
    p.origin = NSMakePoint(largura - m - p.size.width, 14);
    c.origin = NSMakePoint(NSMinX(p) - 8 - c.size.width, 14);
    self.botaoPrincipal.frame = p;
    self.botaoCancelar.frame = c;
}

- (void)mostrarBotaoPrincipal:(NSString *)titulo accao:(SEL)accao {
    self.botaoPrincipal.title = titulo;
    self.botaoPrincipal.action = accao;
    self.botaoPrincipal.hidden = NO;
    [self disporComTabela:!self.rolo.hidden];
}

#pragma mark - Começar

- (void)processarCD:(NSURL *)volume {
    if (self.ocupado) { [self showWindow:nil]; return; }
    NSDictionary *toc = ZPTOCDoVolume(volume);
    NSURL *riporinador = [[NSBundle mainBundle] URLForResource:@"riporinador" withExtension:nil];
    self.geracao++;
    self.edicoes = @[];
    self.edicaoEscolhida = nil;
    self.window.subtitle = @"";
    self.extraido = self.escolhido = NO;
    self.pastasFeitas = @[];
    [self.tabela reloadData];
    self.imagem.image = nil;
    self.barra.doubleValue = 0;
    self.botaoCancelar.hidden = NO;
    self.botaoCancelar.enabled = YES;
    self.botaoPrincipal.hidden = YES;
    [self disporComTabela:NO];
    [self showWindow:nil];
    if (!toc || !riporinador || ![[NSFileManager defaultManager] isExecutableFileAtPath:riporinador.path]) {
        self.fase = ZPFaseFeito;
        self.cabecalho.stringValue = NSLocalizedString(@"cd_title", @"Processar CD");
        self.estado.stringValue = !toc ? NSLocalizedString(@"cd_no_audio", @"Este disco não tem faixas de áudio.")
                                       : NSLocalizedString(@"cd_no_helper", @"A aplicação não traz o riporinador.");
        [self mostrarBotaoPrincipal:NSLocalizedString(@"cd_close", @"Fechar") accao:@selector(fechar:)];
        self.botaoCancelar.hidden = YES;
        return;
    }

    NSArray<NSNumber *> *offsets = toc[@"offsets"], *numeros = toc[@"numeros"];
    long leadout = [toc[@"leadout"] longValue];
    NSString *cddb = ZPCDDB(offsets, leadout), *discid = ZPDiscID(offsets, numeros, leadout);
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    df.dateFormat = @"yyyyMMdd-HHmmss";
    self.pasta = [NSURL fileURLWithPath:[NSString stringWithFormat:@"/var/tmp/tocaTintas-CD-%@-%@", cddb, [df stringFromDate:[NSDate date]]]
                            isDirectory:YES];
    [[NSFileManager defaultManager] createDirectoryAtURL:self.pasta withIntermediateDirectories:YES attributes:nil error:NULL];
    self.disco = @{ @"offsets": offsets, @"numeros": numeros, @"leadout": @(leadout), @"cddb": cddb, @"discid": discid };
    long long bytes = 0;
    for (NSUInteger i = 0; i < offsets.count; ++i) {
        long fim = i + 1 < offsets.count ? offsets[i+1].longValue : leadout;
        bytes += (long long)(fim - offsets[i].longValue) * 2352 + 44;
    }
    if (offsets[0].longValue > 150) bytes += (long long)(offsets[0].longValue - 150) * 2352 + 44;   // a zona antes da faixa 1
    self.bytesEsperados = bytes;
    self.fase = ZPFaseAExtrair;
    self.inicio = [NSDate date];
    self.cabecalho.stringValue = NSLocalizedString(@"cd_identifying", @"A identificar o disco…");
    self.estado.stringValue = NSLocalizedString(@"cd_starting", @"A preparar o leitor…");

    NSUInteger geracao = self.geracao;
    __weak typeof(self) fraco = self;
    NSString *bsd = nil;
    struct statfs sf;
    if (statfs(volume.fileSystemRepresentation, &sf) == 0) {
        NSString *de = @(sf.f_mntfromname);   // «/dev/disk5»
        if ([de hasPrefix:@"/dev/"]) bsd = [de substringFromIndex:5];
    }
    // O leitor: pelo -l do riporinador, o que tem este disco. Com um só leitor
    // com disco, o riporinador escolhe sozinho; com dois, sem -D extraía os
    // dois para a mesma pasta.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *indice = nil, *modelo = nil;
        NSString *lista = [self saidaDe:riporinador argumentos:@[ @"-l" ]];
        for (NSString *linha in [lista componentsSeparatedByString:@"\n"]) {
            NSRange dois = [linha rangeOfString:@": "];
            if (dois.location == NSNotFound || dois.location > 3) continue;
            NSString *numero = [linha substringToIndex:dois.location];
            if (numero.integerValue == 0 && ![numero isEqualToString:@"0"]) continue;
            NSRange marca = [linha rangeOfString:@"  ["];
            NSString *nome = marca.location != NSNotFound ? [linha substringWithRange:NSMakeRange(NSMaxRange(dois), marca.location - NSMaxRange(dois))] : nil;
            if (bsd && [linha containsString:[NSString stringWithFormat:@"/dev/%@]", bsd]]) { indice = numero; modelo = nome; break; }
            if (!modelo) modelo = nome;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (fraco.geracao != geracao) return;
            fraco.leitor = modelo ?: @"";
            [fraco lancarRiporinador:riporinador indice:indice];
        });
    });
    // Os nomes, ao mesmo tempo.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSArray *edicoes = [self edicoesDoDisco:discid];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (fraco.geracao != geracao) return;
            [fraco receberEdicoes:edicoes];
        });
    });
}

- (NSString *)saidaDe:(NSURL *)programa argumentos:(NSArray<NSString *> *)argumentos {
    NSTask *t = [[NSTask alloc] init];
    t.executableURL = programa;
    t.arguments = argumentos;
    NSPipe *tubo = [NSPipe pipe];
    t.standardOutput = tubo;
    t.standardError = [NSFileHandle fileHandleWithNullDevice];
    t.standardInput = [NSFileHandle fileHandleWithNullDevice];
    if (![t launchAndReturnError:NULL]) return @"";
    NSData *d = [tubo.fileHandleForReading readDataToEndOfFile];
    [t waitUntilExit];
    return [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] ?: @"";
}

#pragma mark - A extracção

- (void)lancarRiporinador:(NSURL *)riporinador indice:(NSString *)indice {
    NSMutableArray<NSString *> *argumentos = [NSMutableArray array];
    if (indice) [argumentos addObjectsFromArray:@[ @"-D", indice ]];
    [argumentos addObjectsFromArray:@[ @"-q", @"-N", @"12", @"-P", @"-p", @"faixa",
                                       @"-L", [self.pasta URLByAppendingPathComponent:@"riporinador.txt"].path ]];
    NSString *caminhoDaSaida = [self.pasta URLByAppendingPathComponent:@"riporinador-saida.txt"].path;
    [[NSFileManager defaultManager] createFileAtPath:caminhoDaSaida contents:nil attributes:nil];
    NSFileHandle *saida = [NSFileHandle fileHandleForWritingAtPath:caminhoDaSaida];
    NSTask *t = [[NSTask alloc] init];
    t.executableURL = riporinador;
    t.arguments = argumentos;
    t.currentDirectoryURL = self.pasta;
    t.standardInput = [NSFileHandle fileHandleWithNullDevice];
    t.standardOutput = saida ?: [NSFileHandle fileHandleWithNullDevice];
    t.standardError = saida ?: [NSFileHandle fileHandleWithNullDevice];
    NSUInteger geracao = self.geracao;
    __weak typeof(self) fraco = self;
    t.terminationHandler = ^(NSTask *acabada) {
        int estado = acabada.terminationStatus;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (fraco.geracao == geracao) [fraco extraccaoAcabou:estado];
        });
    };
    NSError *erro = nil;
    if (![t launchAndReturnError:&erro]) {
        [self falhou:[NSString stringWithFormat:NSLocalizedString(@"cd_launch_failed", @"Não consegui lançar o riporinador: %@"),
                      erro.localizedDescription]];
        return;
    }
    self.tarefa = t;
    [self.relogio invalidate];
    self.relogio = [NSTimer scheduledTimerWithTimeInterval:1.0 target:self selector:@selector(medirProgresso:) userInfo:nil repeats:YES];
    [self medirProgresso:nil];
}

- (void)medirProgresso:(NSTimer *)relogio {
    if (self.fase != ZPFaseAExtrair || self.extraido) return;
    long long feitos = 0;
    long ultima = 0;
    for (NSString *nome in [[NSFileManager defaultManager] contentsOfDirectoryAtPath:self.pasta.path error:NULL]) {
        if (![nome hasPrefix:@"faixa"] || ![nome.pathExtension isEqualToString:@"wav"]) continue;
        feitos += [[[NSFileManager defaultManager] attributesOfItemAtPath:[self.pasta.path stringByAppendingPathComponent:nome] error:NULL] fileSize];
        ultima = MAX(ultima, [[nome substringWithRange:NSMakeRange(5, nome.length - 9)] integerValue]);
    }
    double parte = self.bytesEsperados > 0 ? MIN(1.0, (double)feitos / (double)self.bytesEsperados) : 0;
    self.barra.doubleValue = parte * 100.0;
    NSArray *numeros = self.disco[@"numeros"];
    if (parte >= 0.999) {
        self.estado.stringValue = NSLocalizedString(@"cd_rereading", @"A reler os sectores difíceis…");
    } else {
        self.estado.stringValue = [NSString stringWithFormat:NSLocalizedString(@"cd_ripping", @"A extrair: %d %% (faixa %ld de %ld)"),
                                   (int)floor(parte * 100.0), MAX(ultima, 1L), [numeros.lastObject longValue]];
    }
}

- (void)extraccaoAcabou:(int)estado {
    [self.relogio invalidate];
    self.relogio = nil;
    self.tarefa = nil;
    self.extraido = YES;
    self.estadoDaExtraccao = estado;
    NSTimeInterval demora = -self.inicio.timeIntervalSinceNow;
    if (estado != 0 && estado != 2) {
        NSString *saida = [NSString stringWithContentsOfURL:[self.pasta URLByAppendingPathComponent:@"riporinador-saida.txt"]
                                                   encoding:NSUTF8StringEncoding error:NULL];
        NSString *ultimaLinha = [[[saida stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]
                                  componentsSeparatedByString:@"\n"] lastObject] ?: @"";
        [self falhou:[NSString stringWithFormat:NSLocalizedString(@"cd_rip_failed", @"A extracção falhou (estado %d): %@ Os ficheiros ficam em %@."),
                      estado, ultimaLinha, self.pasta.path]];
        return;
    }
    self.barra.doubleValue = 100.0;
    NSMutableDictionary *disco = [self.disco mutableCopy];
    disco[@"leitor"] = self.leitor ?: @"";
    // O estado 0 só diz que nenhum sector se perdeu inteiro: octetos soltos
    // sem uma única leitura limpa (um disco com defeito) também são perda, e
    // só o relatório do riporinador os conta.
    long octetos = 0;
    NSString *relatorioDoRiporinador = [NSString stringWithContentsOfURL:[self.pasta URLByAppendingPathComponent:@"riporinador.txt"]
                                                                encoding:NSUTF8StringEncoding error:NULL];
    for (NSString *l in [relatorioDoRiporinador componentsSeparatedByString:@"\n"]) {
        NSRange r = [l rangeOfString:@"octetos sem uma única leitura limpa:"];
        if (r.location != NSNotFound) { octetos = [[l substringFromIndex:NSMaxRange(r)] integerValue]; break; }
    }
    NSString *perda = estado == 2 ? @"COM SECTORES PERDIDOS"
                    : octetos > 0 ? [NSString stringWithFormat:@"%ld OCTETOS SEM LEITURA LIMPA", octetos] : nil;
    if (perda) disco[@"perda"] = perda;
    disco[@"extraccao"] = [NSString stringWithFormat:@"Extracção: riporinador -N 12%@, %d min %02d s, %@.",
                           self.leitor.length ? [NSString stringWithFormat:@" no %@", self.leitor] : @"",
                           (int)(demora / 60), (int)fmod(demora, 60),
                           perda ? [perda stringByAppendingString:@" (ver o relatório do riporinador, no fim)"] : @"sem perdas"];
    self.disco = disco;
    if (!self.escolhido) self.estado.stringValue = NSLocalizedString(@"cd_waiting_choice", @"Extraído; à espera da escolha da edição.");
    [self talvezProcessar];
}

#pragma mark - As edições

// As edições do MusicBrainz com este disco, cada uma com «_suporte», a
// posição do disco nela. Vazio se não o conhece; nil se não respondeu.
- (NSArray<NSDictionary *> *)edicoesDoDisco:(NSString *)discid {
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:
                  @"https://musicbrainz.org/ws/2/discid/%@?inc=artist-credits+labels+release-groups&cdstubs=no&fmt=json", discid]];
    NSInteger codigo = 0;
    NSData *d = ZPPedirAoMusicBrainz(url, &codigo);   // insiste sozinho se o servidor estiver ocupado
    if (codigo == 404) return @[];   // não conhece o disco
    NSDictionary *r = ZPJSON(d);
    if (!d) return nil;
    NSMutableArray<NSDictionary *> *edicoes = [NSMutableArray array];
    for (NSDictionary *e in [r[@"releases"] isKindOfClass:[NSArray class]] ? r[@"releases"] : @[]) {
        for (NSDictionary *m in e[@"media"]) {
            BOOL tem = NO;
            for (NSDictionary *dc in m[@"discs"]) if ([dc[@"id"] isEqual:discid]) tem = YES;
            if (!tem) continue;
            NSMutableDictionary *c = [e mutableCopy];
            c[@"_suporte"] = ZPValor(m[@"position"]) ?: @1;
            c[@"_formato"] = ZPValor(m[@"format"]) ?: @"";
            [edicoes addObject:c];
            break;
        }
    }
    return edicoes;
}

- (void)receberEdicoes:(NSArray<NSDictionary *> *)edicoes {
    if (!edicoes.count) {
        // Sem o MusicBrainz, os nomes do Música (Gracenote), se os tiver; a
        // pergunta é um osascript, fora da linha principal.
        self.cabecalho.stringValue = [NSString stringWithFormat:@"CD %@", self.disco[@"cddb"]];
        NSDictionary *disco = self.disco;
        NSUInteger geracao = self.geracao;
        __weak typeof(self) fraco = self;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            NSDictionary *doMusica = ZPEdicaoDoMusica(disco);
            dispatch_async(dispatch_get_main_queue(), ^{
                if (fraco.geracao != geracao) return;
                if (doMusica) {
                    fraco.edicaoEscolhida = doMusica;
                    fraco.cabecalho.stringValue = [NSString stringWithFormat:@"%@ — %@", ZPCredito(doMusica[@"artist-credit"]), doMusica[@"title"]];
                    fraco.window.subtitle = edicoes ? NSLocalizedString(@"cd_unknown_music", @"O MusicBrainz não conhece este disco: nomes do Música.")
                                                    : NSLocalizedString(@"cd_no_answer_music", @"O MusicBrainz não respondeu: nomes do Música.");
                } else {
                    fraco.window.subtitle = edicoes ? NSLocalizedString(@"cd_unknown", @"O MusicBrainz não conhece este disco: os nomes ficam por pôr.")
                                                    : NSLocalizedString(@"cd_no_answer", @"O MusicBrainz não respondeu: os nomes ficam por pôr.");
                }
                fraco.escolhido = YES;
                [fraco talvezProcessar];
            });
        });
        return;
    }
    if (edicoes.count == 1) {
        [self escolher:edicoes[0]];
        return;
    }
    self.edicoes = edicoes;
    self.cabecalho.stringValue = NSLocalizedString(@"cd_choose", @"Há várias edições deste disco. Qual é a tua?");
    [self.tabela reloadData];
    [self.tabela selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:NO];
    [self disporComTabela:YES];
    [self mostrarBotaoPrincipal:NSLocalizedString(@"cd_use", @"Usar esta edição") accao:@selector(usarEdicao:)];
    [self.window makeFirstResponder:self.tabela];
    [self mostrarCapa];
}

- (void)escolher:(NSDictionary *)edicao {
    self.edicaoEscolhida = edicao;
    self.escolhido = YES;
    self.cabecalho.stringValue = [NSString stringWithFormat:@"%@ — %@", ZPCredito(edicao[@"artist-credit"]), ZPValor(edicao[@"title"]) ?: @""];
    self.window.subtitle = [self descricaoDe:edicao];
    if (!self.rolo.hidden) {
        [self disporComTabela:NO];
        self.botaoPrincipal.hidden = YES;
    }
    [self talvezProcessar];
}

- (NSString *)descricaoDe:(NSDictionary *)e {
    NSMutableArray *partes = [NSMutableArray array];
    for (NSString *s in @[ [self valor:@"pais" de:e], [self valor:@"data" de:e], [self valor:@"editora" de:e], [self valor:@"catalogo" de:e] ]) {
        if (s.length) [partes addObject:s];
    }
    return [partes componentsJoinedByString:@" · "];
}

- (void)usarEdicao:(id)sender {
    NSInteger linha = self.tabela.selectedRow;
    if (self.escolhido || linha < 0 || linha >= (NSInteger)self.edicoes.count) return;
    [self escolher:self.edicoes[(NSUInteger)linha]];
}

- (NSString *)valor:(NSString *)coluna de:(NSDictionary *)e {
    if ([coluna isEqualToString:@"titulo"]) {
        NSString *t = ZPValor(e[@"title"]) ?: @"";
        NSString *d = ZPValor(e[@"disambiguation"]);
        return d.length ? [NSString stringWithFormat:@"%@ (%@)", t, d] : t;
    }
    if ([coluna isEqualToString:@"pais"]) return ZPValor(e[@"country"]) ?: @"";
    if ([coluna isEqualToString:@"data"]) return ZPValor(e[@"date"]) ?: @"";
    if ([coluna isEqualToString:@"formato"]) return e[@"_formato"] ?: @"";
    if ([coluna isEqualToString:@"barras"]) return ZPValor(e[@"barcode"]) ?: @"";
    // Todas as editoras e números de catálogo, sem repetir (uma edição pode ter
    // a marca do artista e a editora, como Music70 e Warp).
    NSMutableOrderedSet<NSString *> *nomes = [NSMutableOrderedSet orderedSet];
    BOOL editora = [coluna isEqualToString:@"editora"];
    if (!editora && ![coluna isEqualToString:@"catalogo"]) return @"";
    for (NSDictionary *li in ZPValor(e[@"label-info"]) ?: @[]) {
        if (![li isKindOfClass:[NSDictionary class]]) continue;
        NSString *v = editora ? ZPValor(ZPValor(li[@"label"])[@"name"]) : ZPValor(li[@"catalog-number"]);
        if ([v isKindOfClass:[NSString class]] && v.length) [nomes addObject:v];
    }
    return [nomes.array componentsJoinedByString:@", "];
}

- (NSInteger)numberOfRowsInTableView:(NSTableView *)t {
    return (NSInteger)self.edicoes.count;
}

- (NSView *)tableView:(NSTableView *)t viewForTableColumn:(NSTableColumn *)coluna row:(NSInteger)linha {
    NSTableCellView *celula = [t makeViewWithIdentifier:coluna.identifier owner:self];
    if (!celula) {
        celula = [[NSTableCellView alloc] initWithFrame:NSZeroRect];
        celula.identifier = coluna.identifier;
        NSTextField *texto = [NSTextField labelWithString:@""];
        texto.lineBreakMode = NSLineBreakByTruncatingTail;
        texto.translatesAutoresizingMaskIntoConstraints = NO;
        [celula addSubview:texto];
        celula.textField = texto;
        [NSLayoutConstraint activateConstraints:@[
            [texto.leadingAnchor constraintEqualToAnchor:celula.leadingAnchor constant:2],
            [texto.trailingAnchor constraintEqualToAnchor:celula.trailingAnchor constant:-2],
            [texto.centerYAnchor constraintEqualToAnchor:celula.centerYAnchor],
        ]];
    }
    NSString *s = [self valor:coluna.identifier de:self.edicoes[(NSUInteger)linha]];
    celula.textField.stringValue = s;
    celula.textField.toolTip = s;
    return celula;
}

- (void)tableViewSelectionDidChange:(NSNotification *)n {
    [self mostrarCapa];
}

// A capa da edição seleccionada, do Cover Art Archive, para ajudar a escolher.
- (void)mostrarCapa {
    NSInteger linha = self.tabela.selectedRow;
    if (linha < 0 || linha >= (NSInteger)self.edicoes.count) { self.imagem.image = nil; return; }
    NSDictionary *e = self.edicoes[(NSUInteger)linha];
    NSString *mbid = ZPValor(e[@"id"]);
    id guardada = mbid ? self.capas[mbid] : nil;
    self.imagem.image = [guardada isKindOfClass:[NSImage class]] ? guardada : nil;
    if (guardada || !mbid) return;
    if (![ZPValor(ZPValor(e[@"cover-art-archive"])[@"front"]) boolValue]) { self.capas[mbid] = [NSNull null]; return; }
    self.capas[mbid] = [NSNull null];   // a caminho
    __weak typeof(self) fraco = self;
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"https://coverartarchive.org/release/%@/front-250", mbid]];
    [[[NSURLSession sharedSession] dataTaskWithURL:url completionHandler:^(NSData *d, NSURLResponse *r, NSError *erro) {
        NSImage *img = d.length ? [[NSImage alloc] initWithData:d] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!img) return;
            fraco.capas[mbid] = img;
            NSInteger agora = fraco.tabela.selectedRow;
            if (agora >= 0 && agora < (NSInteger)fraco.edicoes.count && [fraco.edicoes[(NSUInteger)agora][@"id"] isEqual:mbid]) {
                fraco.imagem.image = img;
            }
        });
    }] resume];
}

#pragma mark - O processamento

- (void)talvezProcessar {
    if (!self.extraido || !self.escolhido || self.fase != ZPFaseAExtrair) return;
    self.fase = ZPFaseAProcessar;
    self.botaoCancelar.enabled = NO;   // o processamento não se interrompe a meio
    self.estado.stringValue = NSLocalizedString(@"cd_processing", @"A verificar e a codificar…");
    NSDictionary *escolhida = self.edicaoEscolhida;
    NSMutableDictionary *disco = [self.disco mutableCopy];
    disco[@"suporte"] = escolhida[@"_suporte"] ?: @1;
    NSURL *pasta = self.pasta;
    NSUInteger geracao = self.geracao;
    __weak typeof(self) fraco = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        // A edição inteira: as gravações, os ISRC, as editoras e o grupo.
        // O ZPPedirAoMusicBrainz insiste até 4 minutos se o servidor estiver
        // ocupado. Sem resposta, o relatório diz qual era a edição, para se
        // pôr os nomes à mão.
        NSDictionary *edicao = nil;
        if (escolhida[@"id"]) {
            NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:
                          @"https://musicbrainz.org/ws/2/release/%@?inc=recordings+isrcs+labels+release-groups+artist-credits+discids&fmt=json",
                          escolhida[@"id"]]];
            NSInteger codigo = 0;
            id r = ZPJSON(ZPPedirAoMusicBrainz(url, &codigo));
            if ([r isKindOfClass:[NSDictionary class]]) edicao = r;
            if (!edicao) disco[@"edicaoSemResposta"] = [NSString stringWithFormat:@"%@ (%@ — %@)", escolhida[@"id"],
                                                         ZPCredito(escolhida[@"artist-credit"]), ZPValor(escolhida[@"title"]) ?: @""];
        }
        // Sem edição do MusicBrainz: os nomes do Música (Gracenote), se os tiver.
        if (!edicao) edicao = escolhida[@"_doMusica"] ? escolhida : ZPEdicaoDoMusica(disco);
        ZPProcessarCD(pasta, disco, edicao, ^(NSArray<NSURL *> *pastas, NSString *relatorio) {
            if (fraco.geracao == geracao) [fraco processamentoAcabou:pastas relatorio:relatorio];
        });
    });
}

- (void)processamentoAcabou:(NSArray<NSURL *> *)pastas relatorio:(NSString *)relatorio {
    self.fase = ZPFaseFeito;
    self.pastasFeitas = pastas;
    NSArray<NSString *> *linhas = [relatorio componentsSeparatedByString:@"\n"];
    // No cabeçalho, o resumo sem a perda, que vai para a segunda linha do
    // estado (não cabia: ficava cortada no fim); inteiro na dica.
    NSString *resumo = linhas.firstObject ?: @"", *perda = self.disco[@"perda"];
    self.cabecalho.toolTip = resumo;
    if (perda && [resumo hasSuffix:[@", " stringByAppendingString:perda]])
        resumo = [resumo substringToIndex:resumo.length - perda.length - 2];
    self.cabecalho.stringValue = resumo;
    // A verificação: a linha das duas bases juntas (ver ZPProcessarCDAgora).
    NSString *ar = @"";
    for (NSString *l in linhas) if ([l hasPrefix:@"Verificação:"]) { ar = l; break; }
    if (perda) ar = [NSString stringWithFormat:@"%@\n%@: %@.", ar, NSLocalizedString(@"cd_loss", @"Extracção"), perda];
    // Os WAV só se apagam com todas as faixas escritas e nada perdido.
    NSUInteger falhas = 0;
    for (NSString *l in linhas) if ([l containsString:@"— FALHOU"] || [l hasPrefix:@"  -- faixa"]) ++falhas;
    BOOL apagar = pastas.count && falhas == 0 && self.estadoDaExtraccao == 0;
    if (apagar) {
        [[NSFileManager defaultManager] removeItemAtURL:self.pasta error:NULL];
        self.estado.stringValue = ar;
    } else {
        self.estado.stringValue = [NSString stringWithFormat:@"%@%@%@", ar, perda ? @" " : @"\n",
                                   [NSString stringWithFormat:NSLocalizedString(@"cd_kept", @"Os WAV ficam em %@."), self.pasta.path]];
    }
    self.barra.doubleValue = 100.0;
    self.botaoCancelar.hidden = YES;
    [self mostrarBotaoPrincipal:pastas.count ? NSLocalizedString(@"cd_show", @"Mostrar no Finder") : NSLocalizedString(@"cd_close", @"Fechar")
                          accao:pastas.count ? @selector(mostrarNoFinder:) : @selector(fechar:)];
    [self showWindow:nil];
}

- (void)falhou:(NSString *)porque {
    [self.relogio invalidate];
    self.relogio = nil;
    self.tarefa = nil;
    self.fase = ZPFaseFeito;
    self.estado.stringValue = porque;
    self.botaoCancelar.hidden = YES;
    [self disporComTabela:NO];
    [self mostrarBotaoPrincipal:NSLocalizedString(@"cd_close", @"Fechar") accao:@selector(fechar:)];
}

#pragma mark - Os botões

- (void)mostrarNoFinder:(id)sender {
    if (self.pastasFeitas.count) [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs:self.pastasFeitas];
    [self fechar:nil];
}

- (void)fechar:(id)sender {
    [self.window orderOut:nil];
}

// Cancelar a meio da extracção pára o riporinador e apaga a pasta dos WAV.
- (void)cancelar:(id)sender {
    if (self.fase == ZPFaseAProcessar) return;
    self.geracao++;
    [self.relogio invalidate];
    self.relogio = nil;
    if (self.tarefa.running) [self.tarefa terminate];
    self.tarefa = nil;
    if (self.fase == ZPFaseAExtrair && self.pasta) [[NSFileManager defaultManager] removeItemAtURL:self.pasta error:NULL];
    self.fase = ZPFaseParado;
    self.window.subtitle = @"";
    [self.window orderOut:nil];
}

// Fechar a janela não cancela: o trabalho segue, e o menu volta a mostrá-la.
- (void)windowWillClose:(NSNotification *)n {
    if (!self.ocupado) self.window.subtitle = @"";
}

@end
