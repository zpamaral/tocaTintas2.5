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
//  ZPConversaWindowController.m
//  tocaTintas
//

#import "ZPConversaWindowController.h"

static NSString * const kZPVozNaConversa = @"ConversaEmVozAlta";
static const NSUInteger kZPComprido = 400;   // daí para cima é um texto, e não uma fala: revê-se antes
static const NSTimeInterval kZPPaciencia = 10 * 60;   // sem conversa, o modelo sai da memória

@interface ZPConversaWindowController () <NSWindowDelegate, NSTextFieldDelegate>
@property (nonatomic, copy) NSString *pasta;
@property (nonatomic, strong) NSTextView *texto;
@property (nonatomic, strong) NSTextField *entrada;
@property (nonatomic, strong) NSTextField *estado;
@property (nonatomic, strong) NSTextField *pergunta;
@property (nonatomic, strong) NSStackView *faixaDaPergunta, *faixaDoGoogle;
@property (nonatomic, strong) NSButton *botaoTocar;
@property (nonatomic, strong) NSButton *botaoTrazer, *botaoRever;
@property (nonatomic, copy, nullable) NSString *perguntaAoGoogle;
@property (nonatomic, strong, nullable) NSDictionary *paraRever;   // { id, texto, sobre }
@property (nonatomic, strong) NSButton *emVozAlta;
@property (nonatomic, strong) NSStackView *faixaDaResposta;        // «Boa» e «Dizia-o assim…»
@property (nonatomic, strong, nullable) NSNumber *idDoTreino;
@property (nonatomic, copy, nullable) NSString *ultimaResposta;

@property (nonatomic, strong, nullable) NSTask *task;
@property (nonatomic, strong, nullable) NSFileHandle *paraEla;
@property (nonatomic, strong) NSMutableData *porLer;       // o bocado de uma linha que ainda não acabou
@property (nonatomic, strong, nullable) NSNumber *idDaPergunta;
@property (nonatomic, strong, nullable) NSURL *lista;
@property (nonatomic, strong, nullable) NSTimer *paciencia;
@property (nonatomic) BOOL pronta, aPensar, falou;
@end

@implementation ZPConversaWindowController

- (instancetype)initComPasta:(NSString *)pasta {
    NSWindow *janela = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 560, 600)
                                                   styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
                                                             | NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable
                                                     backing:NSBackingStoreBuffered defer:YES];
    if (!(self = [super initWithWindow:janela])) return nil;
    _pasta = [pasta copy];
    _porLer = [NSMutableData data];
    janela.title = NSLocalizedString(@"talk_title", @"Joana");
    janela.minSize = NSMakeSize(420, 360);
    janela.delegate = self;
    janela.releasedWhenClosed = NO;
    [janela center];
    janela.frameAutosaveName = @"ConversaComAJoana";
    [self montarJanela];
    return self;
}

- (void)showWindow:(id)sender {
    [super showWindow:sender];
    [self.window makeFirstResponder:self.entrada];
    [self acordar];
}

#pragma mark - A janela

- (NSButton *)resposta:(NSString *)titulo marca:(NSInteger)marca {
    NSButton *b = [NSButton buttonWithTitle:titulo target:self action:@selector(responderAPergunta:)];
    b.tag = marca;
    return b;
}

- (void)montarJanela {
    NSScrollView *rolo = [NSTextView scrollableTextView];
    self.texto = rolo.documentView;
    self.texto.editable = NO;
    self.texto.textContainerInset = NSMakeSize(10, 12);
    self.texto.drawsBackground = NO;
    rolo.drawsBackground = NO;

    self.pergunta = [NSTextField wrappingLabelWithString:@""];
    NSStackView *botoes = [NSStackView stackViewWithViews:@[ [self resposta:NSLocalizedString(@"talk_yes", @"Sim") marca:1],
                                                             [self resposta:NSLocalizedString(@"talk_no", @"Não") marca:2],
                                                             [self resposta:NSLocalizedString(@"talk_dont_know", @"Não sei") marca:3] ]];
    self.botaoTrazer = [NSButton buttonWithTitle:NSLocalizedString(@"talk_fetch", @"Trazer a resposta…") target:self action:@selector(trazerDoGoogle:)];
    self.botaoTrazer.hidden = YES;
    NSStackView *google = [NSStackView stackViewWithViews:@[ [NSButton buttonWithTitle:NSLocalizedString(@"talk_google", @"Perguntar ao Google") target:self action:@selector(perguntarAoGoogle:)],
                                                             self.botaoTrazer ]];
    self.faixaDoGoogle = google;
    self.faixaDaPergunta = [NSStackView stackViewWithViews:@[ self.pergunta, botoes, google ]];
    self.faixaDaPergunta.orientation = NSUserInterfaceLayoutOrientationVertical;
    self.faixaDaPergunta.alignment = NSLayoutAttributeLeading;
    self.faixaDaPergunta.hidden = YES;

    self.botaoTocar = [NSButton buttonWithTitle:NSLocalizedString(@"talk_play", @"Tocar esta lista") target:self action:@selector(tocarALista:)];
    self.botaoTocar.hidden = YES;

    NSButton *boa = [NSButton buttonWithTitle:NSLocalizedString(@"talk_good", @"Boa") target:self action:@selector(acharBoa:)];
    NSButton *assim = [NSButton buttonWithTitle:NSLocalizedString(@"talk_rather", @"Dizia-o assim…") target:self action:@selector(dizerDeOutraManeira:)];
    boa.controlSize = assim.controlSize = NSControlSizeSmall;
    boa.font = assim.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    self.faixaDaResposta = [NSStackView stackViewWithViews:@[ boa, assim ]];
    self.faixaDaResposta.hidden = YES;

    self.botaoRever = [NSButton buttonWithTitle:@"" target:self action:@selector(reverOSeguinte:)];
    self.botaoRever.hidden = YES;

    self.entrada = [[NSTextField alloc] init];
    self.entrada.placeholderString = NSLocalizedString(@"talk_placeholder", @"Fala com a Joana");
    self.entrada.target = self;
    self.entrada.action = @selector(enviar:);
    self.entrada.delegate = self;
    self.entrada.cell.sendsActionOnEndEditing = NO;

    self.estado = [NSTextField labelWithString:@""];
    self.estado.textColor = NSColor.secondaryLabelColor;
    self.estado.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    self.estado.lineBreakMode = NSLineBreakByTruncatingTail;
    [self.estado setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    [[NSUserDefaults standardUserDefaults] registerDefaults:@{ kZPVozNaConversa: @YES }];
    self.emVozAlta = [NSButton checkboxWithTitle:NSLocalizedString(@"talk_aloud", @"Em voz alta") target:self action:@selector(mudarAVoz:)];
    self.emVozAlta.state = [[NSUserDefaults standardUserDefaults] boolForKey:kZPVozNaConversa] ? NSControlStateValueOn : NSControlStateValueOff;
    NSStackView *fundo = [NSStackView stackViewWithViews:@[ self.estado, self.emVozAlta ]];
    fundo.distribution = NSStackViewDistributionEqualSpacing;

    NSStackView *tudo = [NSStackView stackViewWithViews:@[ rolo, self.faixaDaResposta, self.botaoTocar, self.faixaDaPergunta, self.botaoRever, self.entrada, fundo ]];
    tudo.orientation = NSUserInterfaceLayoutOrientationVertical;
    tudo.alignment = NSLayoutAttributeLeading;
    tudo.spacing = 10;
    tudo.edgeInsets = NSEdgeInsetsMake(0, 16, 12, 16);
    tudo.translatesAutoresizingMaskIntoConstraints = NO;
    NSView *v = self.window.contentView;
    [v addSubview:tudo];
    [rolo setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationVertical];
    [NSLayoutConstraint activateConstraints:@[
        [tudo.topAnchor constraintEqualToAnchor:v.topAnchor], [tudo.bottomAnchor constraintEqualToAnchor:v.bottomAnchor],
        [tudo.leadingAnchor constraintEqualToAnchor:v.leadingAnchor], [tudo.trailingAnchor constraintEqualToAnchor:v.trailingAnchor],
        [rolo.widthAnchor constraintEqualToAnchor:tudo.widthAnchor constant:-32],
        [self.entrada.widthAnchor constraintEqualToAnchor:tudo.widthAnchor constant:-32],
        [self.faixaDaPergunta.widthAnchor constraintLessThanOrEqualToAnchor:tudo.widthAnchor constant:-32],
        [fundo.widthAnchor constraintEqualToAnchor:tudo.widthAnchor constant:-32],
        [rolo.heightAnchor constraintGreaterThanOrEqualToConstant:140],
    ]];
}

- (void)escrever:(NSString *)fala de:(nullable NSString *)quem {
    NSMutableParagraphStyle *p = [[NSMutableParagraphStyle alloc] init];
    p.paragraphSpacing = 10;
    p.lineSpacing = 2;
    const CGFloat corpo = NSFont.systemFontSize + 1;
    NSMutableAttributedString *s = [[NSMutableAttributedString alloc] init];
    if (quem) {
        [s appendAttributedString:[[NSAttributedString alloc] initWithString:[quem stringByAppendingString:@"  "]
            attributes:@{ NSFontAttributeName: [NSFont boldSystemFontOfSize:corpo], NSForegroundColorAttributeName: NSColor.labelColor, NSParagraphStyleAttributeName: p }]];
    }
    [s appendAttributedString:[[NSAttributedString alloc] initWithString:[fala stringByAppendingString:@"\n"]
        attributes:@{ NSFontAttributeName: [NSFont systemFontOfSize:quem ? corpo : NSFont.smallSystemFontSize],
                      NSForegroundColorAttributeName: quem ? NSColor.labelColor : NSColor.secondaryLabelColor, NSParagraphStyleAttributeName: p }]];
    [self.texto.textStorage appendAttributedString:s];
    [self.texto scrollRangeToVisible:NSMakeRange(self.texto.string.length, 0)];
}

- (void)actualizarEstado {
    self.estado.stringValue = self.aGravar && self.aGravar() ? NSLocalizedString(@"talk_recording", @"Estou calada: está a gravar-se")
                            : self.task && !self.pronta ? NSLocalizedString(@"talk_waking", @"A acordar…")
                            : self.aPensar ? NSLocalizedString(@"genius_thinking", @"A pensar…") : @"";
}

- (void)mudarAVoz:(id)sender {
    const BOOL sim = self.emVozAlta.state == NSControlStateValueOn;
    [[NSUserDefaults standardUserDefaults] setBool:sim forKey:kZPVozNaConversa];
    if (!sim && self.dizer) self.dizer(@"");
}

- (void)windowWillClose:(NSNotification *)n {
    if (self.dizer) self.dizer(@"");
    [self adormecer];
}

#pragma mark - O processo

- (void)acordar {
    if (self.task) return;
    if (self.aGravar && self.aGravar()) { [self actualizarEstado]; return; }
    NSURL *genio = [[NSBundle mainBundle] URLForResource:@"genio" withExtension:nil];
    if (!genio) { NSBeep(); return; }
    NSTask *task = [[NSTask alloc] init];
    NSPipe *entra = [NSPipe pipe], *sai = [NSPipe pipe];
    task.executableURL = genio;
    task.arguments = @[ @"conversar", self.pasta ];
    task.standardInput = entra;
    task.standardOutput = sai;
    task.standardError = [NSFileHandle fileHandleWithNullDevice];
    task.qualityOfService = NSQualityOfServiceUserInitiated;
    self.porLer = [NSMutableData data];
    __weak typeof(self) fraco = self;
    __weak NSTask *esta = task;
    sai.fileHandleForReading.readabilityHandler = ^(NSFileHandle *h) {
        NSData *d = h.availableData;
        if (!d.length) { h.readabilityHandler = nil; return; }
        dispatch_async(dispatch_get_main_queue(), ^{ if (esta && fraco.task == esta) [fraco chegou:d]; });
    };
    task.terminationHandler = ^(NSTask *acabou) {
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(fraco) forte = fraco;
            if (!forte || forte.task != acabou) return;   // fomos nós que o mandámos embora
            NSLog(@"[Conversa] O génio saiu sozinho (%d)", acabou.terminationStatus);
            const BOOL semResposta = forte.aPensar || !forte.pronta;
            [forte esquecerOProcesso];
            if (semResposta) [forte escrever:NSLocalizedString(@"talk_failed", @"A Joana não conseguiu responder. Tenta outra vez.") de:nil];
        });
    };
    NSError *erro = nil;
    if (![task launchAndReturnError:&erro]) { NSLog(@"[Conversa] %@", erro.localizedDescription); NSBeep(); return; }
    self.task = task;
    self.paraEla = entra.fileHandleForWriting;
    [self terPaciencia];
    [self actualizarEstado];
}

- (void)esquecerOProcesso {
    self.task = nil;
    self.paraEla = nil;
    self.pronta = self.aPensar = NO;
    [self.paciencia invalidate];
    self.paciencia = nil;
    self.faixaDaPergunta.hidden = YES;
    self.idDaPergunta = nil;
    self.botaoRever.hidden = YES;
    self.paraRever = nil;
    [self actualizarEstado];
}

- (void)adormecer {
    NSTask *task = self.task;
    [self esquecerOProcesso];
    if (task.running) [task terminate];
}

// A meio de uma resposta não se troca a pergunta: ficava ligada à errada. Essa vem a seguir.
- (void)verSeHaPergunta {
    if (self.task && self.pronta && !self.aPensar && !self.entrada.stringValue.length && !self.window.attachedSheet) [self mandar:@{ @"proxima": @YES }];
}

- (void)calar {
    if (!self.task) return;
    const BOOL aMeio = self.aPensar;
    [self adormecer];
    if (aMeio) [self escrever:NSLocalizedString(@"talk_recording", @"Estou calada: está a gravar-se") de:nil];
}

- (void)terPaciencia {
    [self.paciencia invalidate];
    __weak typeof(self) fraco = self;
    self.paciencia = [NSTimer scheduledTimerWithTimeInterval:kZPPaciencia repeats:NO block:^(NSTimer *t) { [fraco adormecer]; }];
}

- (void)mandar:(NSDictionary *)d {
    NSMutableData *l = [[NSJSONSerialization dataWithJSONObject:d options:NSJSONWritingWithoutEscapingSlashes error:NULL] mutableCopy];
    [l appendBytes:"\n" length:1];
    NSError *erro = nil;
    if (![self.paraEla writeData:l error:&erro]) NSLog(@"[Conversa] %@", erro.localizedDescription);
    [self terPaciencia];
}

- (void)chegou:(NSData *)d {
    [self.porLer appendData:d];
    while (self.porLer.length) {
        const NSRange fim = [self.porLer rangeOfData:[NSData dataWithBytes:"\n" length:1] options:0 range:NSMakeRange(0, self.porLer.length)];
        if (fim.location == NSNotFound) return;
        NSData *linha = [self.porLer subdataWithRange:NSMakeRange(0, fim.location)];
        [self.porLer replaceBytesInRange:NSMakeRange(0, fim.location + 1) withBytes:NULL length:0];
        NSDictionary *r = [NSJSONSerialization JSONObjectWithData:linha options:0 error:NULL];   // o resto são mensagens do génio
        if ([r isKindOfClass:[NSDictionary class]]) [self perceber:r];
    }
}

- (void)perceber:(NSDictionary *)r {
    if (r[@"erro"]) { [self escrever:NSLocalizedString(@"genius_no_model", @"A Apple Intelligence não está disponível neste Mac.") de:nil]; [self adormecer]; return; }
    if (r[@"pronta"]) {
        self.pronta = YES;
        if (![r[@"encefalo"] boolValue] && !self.falou) [self escrever:NSLocalizedString(@"talk_small", @"Sem o modelo grande, a Joana está menos conversadora.") de:nil];
    }
    NSDictionary *p = r[@"pergunta"];
    if (p) {
        self.idDaPergunta = p[@"id"];
        self.pergunta.stringValue = p[@"texto"] ?: @"";
        self.faixaDaPergunta.hidden = NO;
        self.perguntaAoGoogle = p[@"google"];
        self.faixaDoGoogle.hidden = !self.perguntaAoGoogle.length;   // o que só ele sabe não se pergunta ao Google
        self.botaoTrazer.hidden = YES;
    }
    if (r[@"porRever"]) {
        self.paraRever = r[@"paraRever"];
        self.botaoRever.hidden = !self.paraRever;
        self.botaoRever.title = [NSString stringWithFormat:NSLocalizedString(@"talk_review_n", @"Rever textos à espera (%@)…"), r[@"porRever"]];
    }
    NSString *fim = r[@"fim"];
    if (fim) {
        self.aPensar = NO;
        [self escrever:fim de:NSLocalizedString(@"talk_title", @"Joana")];
        self.idDoTreino = r[@"treino"];   // só as que o modelo escreveu
        self.ultimaResposta = fim;
        self.faixaDaResposta.hidden = !self.idDoTreino;
        if (r[@"lista"]) {
            [self escrever:[r[@"faixas"] componentsJoinedByString:@"\n"] de:nil];
            self.lista = [NSURL fileURLWithPath:r[@"lista"]];
            self.botaoTocar.hidden = NO;
        }
        if (self.emVozAlta.state == NSControlStateValueOn && self.dizer && self.window.visible) self.dizer(fim);
        [self terPaciencia];
    }
    [self actualizarEstado];
}

#pragma mark - O que se lhe diz

- (void)enviar:(id)sender {
    NSString *fala = [self.entrada.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!fala.length || self.aPensar) return;   // uma de cada vez; o que se escreveu fica lá
    if (self.aGravar && self.aGravar()) { NSBeep(); [self actualizarEstado]; return; }
    if (fala.length > kZPComprido) {   // um texto colado não é palavra de quem o cola: revê-se antes de ela o aprender
        self.entrada.stringValue = @"";
        [self rever:fala sobre:self.idDaPergunta ? [self cancaoDaPergunta] : @"" numero:nil];
        return;
    }
    [self acordar];
    if (!self.task) return;
    self.entrada.stringValue = @"";
    if (self.dizer) self.dizer(@"");
    [self escrever:fala de:NSLocalizedString(@"talk_you", @"Tu")];
    self.aPensar = self.falou = YES;
    self.botaoTocar.hidden = YES;   // a lista que se vê é sempre a da última resposta
    NSMutableDictionary *d = [@{ @"fala": fala } mutableCopy];
    NSString *toca = self.aTocar ? self.aTocar() : nil;
    if (toca) d[@"aTocar"] = toca;
    if (self.idDaPergunta) d[@"pergunta"] = self.idDaPergunta;   // quem responde a escrever não repete o título que tem à vista
    [self mandar:d];
    [self actualizarEstado];
}

- (void)responderAPergunta:(NSButton *)b {
    if (!self.idDaPergunta || !self.task) return;
    NSDictionary *d = @{ @"responde": self.idDaPergunta, @"valor": b.tag == 1 ? @"sim" : b.tag == 2 ? @"não" : @"não sei" };
    [self escrever:[NSString stringWithFormat:@"%@ %@.", self.pergunta.stringValue, b.title] de:nil];
    self.idDaPergunta = nil;
    self.faixaDaPergunta.hidden = YES;
    [self mandar:d];
}

#pragma mark - O que ele acha da resposta

// As notas e as emendas juntam-se na memória dela, para um dia se treinarem os
// modelos. Não mudam factos: esses ensinam-se na conversa.
- (void)avaliar:(NSNumber *)numero preferida:(nullable NSString *)preferida {
    if (!(self.aGravar && self.aGravar())) [self acordar];
    if (!self.task) { NSBeep(); [self actualizarEstado]; return; }
    NSMutableDictionary *d = [@{ @"avalia": numero } mutableCopy];
    if (preferida) d[@"preferida"] = preferida;
    [self mandar:d];
    if (preferida) [self escrever:[NSString stringWithFormat:NSLocalizedString(@"talk_rather_shown", @"Dirias assim: %@"), preferida] de:nil];
    if ([numero isEqual:self.idDoTreino]) { self.idDoTreino = nil; self.faixaDaResposta.hidden = YES; }
}

- (void)acharBoa:(id)sender {
    if (self.idDoTreino) [self avaliar:self.idDoTreino preferida:nil];
}

- (void)dizerDeOutraManeira:(id)sender {
    NSNumber *numero = self.idDoTreino;
    NSString *era = self.ultimaResposta;
    if (!numero || !era || self.window.attachedSheet) return;
    NSScrollView *rolo = [NSTextView scrollableTextView];
    rolo.frame = NSMakeRect(0, 0, 460, 160);
    rolo.borderType = NSBezelBorder;
    NSTextView *vista = rolo.documentView;
    vista.string = era;
    vista.richText = NO;
    vista.allowsUndo = YES;
    vista.font = [NSFont systemFontOfSize:NSFont.systemFontSize];
    vista.textContainerInset = NSMakeSize(6, 8);
    NSAlert *folha = [[NSAlert alloc] init];
    folha.messageText = NSLocalizedString(@"talk_rather_title", @"Como é que o dirias?");
    folha.informativeText = NSLocalizedString(@"talk_rather_info", @"Ensina-lhe a maneira de falar, e não os factos: esses diz-lhos na conversa.");
    folha.accessoryView = rolo;
    [folha addButtonWithTitle:NSLocalizedString(@"genius_keep", @"Guardar")];
    [folha addButtonWithTitle:NSLocalizedString(@"talk_cancel", @"Cancelar")];
    folha.buttons.firstObject.keyEquivalent = @"";   // o Enter é para escrever no texto
    folha.buttons.lastObject.keyEquivalent = @"\033";
    folha.window.initialFirstResponder = vista;
    [self.paciencia invalidate];
    __weak typeof(self) fraco = self;
    [folha beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse r) {
        __strong typeof(fraco) forte = fraco;
        if (!forte) return;
        if (forte.task) [forte terPaciencia];
        NSString *fica = [vista.string stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (r == NSAlertFirstButtonReturn && fica.length) [forte avaliar:numero preferida:[fica isEqualToString:era] ? nil : fica];
    }];
}

#pragma mark - O Google, e a revisão

// O que está antes de «, soa-me», «, diz ser» ou «, não tem»: a canção ou o disco de que se fala.
- (NSString *)cancaoDaPergunta {
    NSString *p = self.pergunta.stringValue;
    const NSRange r = [p rangeOfString:@", (soa-me|diz ser|não tem)" options:NSRegularExpressionSearch];
    return r.location == NSNotFound ? @"" : [p substringToIndex:r.location];
}

// Abre a pergunta no Modo IA do Google, no Safari, à vista de quem pergunta. Só
// sai a pergunta: nem conversas, nem opiniões, nem audições.
- (void)perguntarAoGoogle:(id)sender {
    if (!self.perguntaAoGoogle.length) return;
    NSURLComponents *c = [NSURLComponents componentsWithString:@"https://www.google.com/search"];
    c.queryItems = @[ [NSURLQueryItem queryItemWithName:@"udm" value:@"50"], [NSURLQueryItem queryItemWithName:@"hl" value:@"pt-PT"],
                      [NSURLQueryItem queryItemWithName:@"q" value:self.perguntaAoGoogle] ];
    NSURL *safari = [[NSWorkspace sharedWorkspace] URLForApplicationWithBundleIdentifier:@"com.apple.Safari"];
    if (!c.URL || !safari) { NSBeep(); return; }
    [[NSWorkspace sharedWorkspace] openURLs:@[ c.URL ] withApplicationAtURL:safari configuration:[NSWorkspaceOpenConfiguration configuration] completionHandler:nil];
    self.botaoTrazer.hidden = NO;
    [self terPaciencia];
}

// Da página, só a resposta: o que vem depois da pergunta e antes dos avisos do fundo.
+ (NSString *)respostaDaPagina:(NSString *)pagina pergunta:(NSString *)pergunta {
    NSString *t = pagina;
    const NSRange p = [t rangeOfString:pergunta options:NSBackwardsSearch];
    if (p.location != NSNotFound && t.length - NSMaxRange(p) > 200) t = [t substringFromIndex:NSMaxRange(p)];
    for (NSString *fundo in @[ @"As respostas de IA podem", @"As respostas da IA podem", @"A IA pode cometer erros", @"O Modo IA pode", @"AI responses may", @"AI can make mistakes" ]) {
        const NSRange f = [t rangeOfString:fundo];
        if (f.location != NSNotFound && f.location > 100) t = [t substringToIndex:f.location];
    }
    t = [t stringByReplacingOccurrencesOfString:@"[ \\t\u00a0]+" withString:@" " options:NSRegularExpressionSearch range:NSMakeRange(0, t.length)];
    t = [t stringByReplacingOccurrencesOfString:@" ?\\n(\\s*\\n)+" withString:@"\n\n" options:NSRegularExpressionSearch range:NSMakeRange(0, t.length)];
    return [t stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

// Da página, só a prosa: as linhas compridas, e as curtas que lhes servem de
// título (coladas por cima de uma comprida). Os menus são linhas curtas umas a
// seguir às outras. Se não sobrar nada, vai tudo: quem revê corta.
+ (NSString *)prosaDaPagina:(NSString *)pagina {
    NSMutableArray<NSString *> *linhas = [NSMutableArray array];
    for (NSString *l in [pagina componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        NSString *x = [[l stringByReplacingOccurrencesOfString:@"[\\s\u00a0]+" withString:@" " options:NSRegularExpressionSearch range:NSMakeRange(0, l.length)]
                       stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if (x.length) [linhas addObject:x];
    }
    BOOL (^prosa)(NSString *) = ^BOOL(NSString *l) {
        return l.length >= 120 || (l.length >= 50 && [l rangeOfString:@"[.!?…:;”»\")]$" options:NSRegularExpressionSearch].location != NSNotFound);
    };
    NSMutableArray<NSString *> *ficam = [NSMutableArray array];
    for (NSUInteger i = 0; i < linhas.count; i++) {
        if (prosa(linhas[i]) || (i + 1 < linhas.count && prosa(linhas[i + 1]))) [ficam addObject:linhas[i]];
    }
    NSString *t = [ficam componentsJoinedByString:@"\n\n"];
    return t.length >= 200 ? t : [linhas componentsJoinedByString:@"\n"];
}

- (void)reverPagina:(NSString *)texto titulo:(NSString *)titulo {
    if (self.window.attachedSheet) { NSBeep(); return; }   // há outra revisão aberta
    [self rever:[ZPConversaWindowController prosaDaPagina:texto] sobre:[titulo componentsSeparatedByString:@" | "].firstObject ?: @"" numero:nil];
}

- (void)trazerDoGoogle:(id)sender {
    NSInteger erro = 0;
    NSArray<NSString *> *aba = self.lerSafari ? self.lerSafari(&erro) : nil;
    NSString *casa = [NSURL URLWithString:aba.firstObject ?: @""].host ?: @"";
    if (![casa hasPrefix:@"www.google."] || aba[2].length < 200) {
        [self escrever:erro == -1743 ? NSLocalizedString(@"genius_denied", @"Falta a licença: Definições do Sistema ▸ Privacidade e Segurança ▸ Automatização ▸ tocaTintas ▸ Safari.")
                                     : NSLocalizedString(@"talk_no_answer", @"A resposta do Google não está à frente no Safari. Deixa lá essa aba e espera que ele acabe de escrever.") de:nil];
        return;
    }
    [self rever:[ZPConversaWindowController respostaDaPagina:aba[2] pergunta:self.perguntaAoGoogle ?: @""] sobre:[self cancaoDaPergunta] numero:nil];
}

- (void)reverOSeguinte:(id)sender {
    if (self.paraRever) [self rever:self.paraRever[@"texto"] sobre:self.paraRever[@"sobre"] ?: @"" numero:self.paraRever[@"id"]];
}

// Nada entra na memória da Joana sem passar por aqui: o texto edita-se à
// vontade, e só fica o que se aprovar. «Mais tarde» deixa-o à espera.
- (void)rever:(NSString *)texto sobre:(NSString *)sobre numero:(nullable NSNumber *)numero {
    if (self.window.attachedSheet) return;
    NSScrollView *rolo = [NSTextView scrollableTextView];
    rolo.frame = NSMakeRect(0, 0, 560, 340);
    rolo.borderType = NSBezelBorder;
    NSTextView *vista = rolo.documentView;
    vista.string = texto;
    vista.richText = NO;
    vista.allowsUndo = YES;
    vista.font = [NSFont systemFontOfSize:NSFont.systemFontSize];
    vista.textContainerInset = NSMakeSize(6, 8);
    NSAlert *folha = [[NSAlert alloc] init];
    folha.messageText = NSLocalizedString(@"talk_review", @"Revê antes de a Joana aprender");
    folha.informativeText = [(sobre.length ? [sobre stringByAppendingString:@"\n"] : @"")
                             stringByAppendingString:NSLocalizedString(@"talk_review_info", @"Corta e corrige à vontade: só fica na memória dela o que aqui estiver quando guardares.")];
    folha.accessoryView = rolo;
    [folha addButtonWithTitle:NSLocalizedString(@"genius_keep", @"Guardar")];
    [folha addButtonWithTitle:NSLocalizedString(@"talk_later", @"Mais tarde")];
    [folha addButtonWithTitle:NSLocalizedString(@"genius_discard", @"Deitar fora")];
    folha.buttons.firstObject.keyEquivalent = @"";   // o Enter é para escrever no texto
    folha.window.initialFirstResponder = vista;
    [self.paciencia invalidate];   // rever leva o tempo que levar
    __weak typeof(self) fraco = self;
    [folha beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse r) {
        __strong typeof(fraco) forte = fraco;
        if (!forte) return;
        NSString *fica = [vista.string stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        NSMutableDictionary *d = [NSMutableDictionary dictionary];
        if (r == NSAlertFirstButtonReturn && fica.length) {
            d[@"guardar"] = fica; d[@"sobre"] = sobre; if (numero) d[@"id"] = numero;
        } else if (r == NSAlertSecondButtonReturn) {
            d[@"adiar"] = fica; d[@"sobre"] = sobre; if (numero) d[@"id"] = numero;   // com as emendas já feitas
        } else if (numero) {
            d[@"deitar"] = numero;
        }
        if (!d.count) { [forte terPaciencia]; return; }
        if (!(forte.aGravar && forte.aGravar())) [forte acordar];
        if (!forte.task) { [forte escrever:NSLocalizedString(@"talk_not_kept", @"Não ficou guardado: a Joana está calada. Copia o texto daqui:") de:nil]; [forte escrever:fica de:nil]; return; }
        if (d[@"guardar"]) {   // o texto fica à vista, como qualquer outra fala dele
            [forte escrever:sobre.length ? [NSString stringWithFormat:@"%@\n%@", sobre, fica] : fica de:NSLocalizedString(@"talk_you", @"Tu")];
            forte.aPensar = forte.falou = YES;
            [forte actualizarEstado];
        }
        [forte mandar:d];
    }];
}

- (void)tocarALista:(id)sender {
    if (self.lista && self.tocarLista && !(self.aGravar && self.aGravar())) self.tocarLista(self.lista); else NSBeep();
}

@end
