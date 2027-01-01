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
//  ZPJoana.m
//  tocaTintas
//

#import "ZPJoana.h"

static NSString * const kZPVozNaConversa = @"ConversaEmVozAlta";
static const NSTimeInterval kZPPaciencia = 10 * 60;   // sem conversa, o modelo sai da memória

@interface ZPJoana ()
@property (nonatomic, copy) NSString *pasta;
@property (nonatomic, strong, nullable) NSTask *task;
@property (nonatomic, strong, nullable) NSFileHandle *paraEla;
@property (nonatomic, strong) NSMutableData *porLer;       // o bocado de uma linha que ainda não acabou
@property (nonatomic, strong, nullable) NSTimer *paciencia;
@property (nonatomic, readwrite) BOOL pronta;
@property (nonatomic) BOOL comModelos;
@end

@implementation ZPJoana

- (instancetype)initComPasta:(NSString *)pasta {
    if (!(self = [super init])) return nil;
    _pasta = [pasta copy];
    _porLer = [NSMutableData data];
    [[NSUserDefaults standardUserDefaults] registerDefaults:@{ kZPVozNaConversa: @YES }];
    return self;
}

- (BOOL)acordada { return self.task != nil; }
- (BOOL)calada { return self.aGravar && self.aGravar(); }
- (BOOL)emVozAlta { return [[NSUserDefaults standardUserDefaults] boolForKey:kZPVozNaConversa]; }
- (void)setEmVozAlta:(BOOL)sim {
    [[NSUserDefaults standardUserDefaults] setBool:sim forKey:kZPVozNaConversa];
    if (!sim && self.dizer) self.dizer(@"");
}

- (void)actualizar {
    [self.conversa actualizarEstado];
    [self.perguntas actualizarEstado];
}

// Sem modelos, abre em meia dúzia de segundos e quase não ocupa memória: chega
// para ler uma pergunta e guardar um «Sim».
- (BOOL)acordar:(BOOL)comModelos {
    if (self.calada) { [self actualizar]; return NO; }
    if (comModelos && !self.comModelos) {
        if (self.antesDosModelos) self.antesDosModelos();
        self.comModelos = YES;
    }
    if (self.task) return YES;
    NSURL *genio = [[NSBundle mainBundle] URLForResource:@"genio" withExtension:nil];
    if (!genio) { NSBeep(); return NO; }
    NSTask *task = [[NSTask alloc] init];
    NSPipe *entra = [NSPipe pipe], *sai = [NSPipe pipe];
    task.executableURL = genio;
    task.arguments = @[ @"conversar", self.pasta, @"--leve" ];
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
            if (!forte || forte.task != acabou) return;   // fomos nós que a mandámos embora
            NSLog(@"[Joana] O génio saiu sozinho (%d)", acabou.terminationStatus);
            const BOOL nemAcordou = !forte.pronta;
            [forte esquecerOProcesso];
            for (ZPJanelaDaJoana *j in [forte janelas]) [j adormeceu:j.porResponder > 0 || (nemAcordou && j.window.visible)];
        });
    };
    NSError *erro = nil;
    if (![task launchAndReturnError:&erro]) { NSLog(@"[Joana] %@", erro.localizedDescription); NSBeep(); return NO; }
    self.task = task;
    self.paraEla = entra.fileHandleForWriting;
    [self terPaciencia];
    [self actualizar];
    return YES;
}

- (NSArray<ZPJanelaDaJoana *> *)janelas {
    NSMutableArray *l = [NSMutableArray array];
    if (self.conversa) [l addObject:self.conversa];
    if (self.perguntas) [l addObject:self.perguntas];
    return l;
}

- (void)esquecerOProcesso {
    self.task = nil;
    self.paraEla = nil;
    self.pronta = self.comModelos = NO;
    [self.paciencia invalidate];
    self.paciencia = nil;
}

- (void)adormecer {
    NSTask *task = self.task;
    if (!task) return;
    [self esquecerOProcesso];
    if (task.running) [task terminate];
    for (ZPJanelaDaJoana *j in [self janelas]) [j adormeceu:NO];
}

- (void)calar {
    if (!self.task) return;
    NSMutableArray<ZPJanelaDaJoana *> *aMeio = [NSMutableArray array];
    for (ZPJanelaDaJoana *j in [self janelas]) if (j.porResponder) [aMeio addObject:j];
    [self adormecer];
    for (ZPJanelaDaJoana *j in aMeio) [j escrever:NSLocalizedString(@"talk_recording", @"Estou calada: está a gravar-se") de:nil];
}

- (void)fechouSe:(ZPJanelaDaJoana *)janela {
    if (self.dizer) self.dizer(@"");
    // Fechada a janela, acaba primeiro o que ele lhe disse: senão, perdia-se o que ainda não guardou.
    for (ZPJanelaDaJoana *j in [self janelas]) if (j.porResponder || (j != janela && j.window.visible)) return;
    [self adormecer];
}

- (void)terPaciencia {
    [self.paciencia invalidate];
    self.paciencia = nil;
    if (!self.task) return;
    __weak typeof(self) fraco = self;
    self.paciencia = [NSTimer scheduledTimerWithTimeInterval:kZPPaciencia repeats:NO block:^(NSTimer *t) { [fraco adormecer]; }];
}

- (void)esperarSemPressa {
    [self.paciencia invalidate];
    self.paciencia = nil;
}

- (BOOL)mandar:(NSDictionary *)d de:(ZPJanelaDaJoana *)janela comModelos:(BOOL)comModelos {
    if (![self acordar:comModelos]) return NO;
    NSMutableDictionary *r = [d mutableCopy];
    r[@"janela"] = janela.nome;
    NSMutableData *l = [[NSJSONSerialization dataWithJSONObject:r options:NSJSONWritingWithoutEscapingSlashes error:NULL] mutableCopy];
    if (!l) return NO;
    [l appendBytes:"\n" length:1];
    NSError *erro = nil;
    if (![self.paraEla writeData:l error:&erro]) { NSLog(@"[Joana] %@", erro.localizedDescription); return NO; }
    [self terPaciencia];
    return YES;
}

- (void)chegou:(NSData *)d {
    [self.porLer appendData:d];
    while (self.porLer.length) {
        const NSRange fim = [self.porLer rangeOfData:[NSData dataWithBytes:"\n" length:1] options:0 range:NSMakeRange(0, self.porLer.length)];
        if (fim.location == NSNotFound) return;
        NSData *linha = [self.porLer subdataWithRange:NSMakeRange(0, fim.location)];
        [self.porLer replaceBytesInRange:NSMakeRange(0, fim.location + 1) withBytes:NULL length:0];
        NSDictionary *r = [NSJSONSerialization JSONObjectWithData:linha options:0 error:NULL];   // o resto são mensagens do génio
        if (![r isKindOfClass:[NSDictionary class]]) continue;
        if (r[@"pronta"]) { self.pronta = YES; [self actualizar]; continue; }
        ZPJanelaDaJoana *j = [r[@"janela"] isEqual:self.perguntas.nome] ? self.perguntas : self.conversa;
        [j perceber:r];
        if (r[@"erro"]) { [self adormecer]; return; }
        if (!r[@"fim"]) continue;
        [self terPaciencia];
        BOOL precisa = NO;
        for (ZPJanelaDaJoana *q in [self janelas]) precisa |= q.window.visible || q.window.miniaturized || q.porResponder;
        if (!precisa) { [self adormecer]; return; }
    }
}

@end

#pragma mark - O que as duas janelas têm em comum

@interface ZPJanelaDaJoana ()
@property (nonatomic, strong, readwrite) ZPJoana *joana;
@property (nonatomic, copy, readwrite) NSString *nome;
@property (nonatomic, strong, readwrite) NSTextField *estado;
@property (nonatomic, strong, readwrite) NSStackView *faixaDaResposta;
@property (nonatomic, strong, readwrite) NSButton *botaoRever;
@property (nonatomic, strong, nullable) NSDictionary *paraRever;   // { id, texto, sobre }
@property (nonatomic, strong, nullable) NSNumber *idDoTreino;
@property (nonatomic, copy, nullable) NSString *ultimaResposta;
@end

@implementation ZPJanelaDaJoana

- (instancetype)initComJoana:(ZPJoana *)joana nome:(NSString *)nome janela:(NSWindow *)janela {
    if (!(self = [super initWithWindow:janela])) return nil;
    _joana = joana;
    _nome = [nome copy];
    janela.delegate = self;
    janela.releasedWhenClosed = NO;

    _estado = [NSTextField labelWithString:@""];
    _estado.textColor = NSColor.secondaryLabelColor;
    _estado.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    _estado.lineBreakMode = NSLineBreakByTruncatingTail;
    [_estado setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];

    NSButton *boa = [NSButton buttonWithTitle:NSLocalizedString(@"talk_good", @"Boa") target:self action:@selector(acharBoa:)];
    NSButton *assim = [NSButton buttonWithTitle:NSLocalizedString(@"talk_rather", @"Dizia-o assim…") target:self action:@selector(dizerDeOutraManeira:)];
    boa.controlSize = assim.controlSize = NSControlSizeSmall;
    boa.font = assim.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    _faixaDaResposta = [NSStackView stackViewWithViews:@[ boa, assim ]];
    _faixaDaResposta.hidden = YES;

    _botaoRever = [NSButton buttonWithTitle:@"" target:self action:@selector(reverOSeguinte:)];
    _botaoRever.hidden = YES;
    return self;
}

- (void)windowWillClose:(NSNotification *)n { [self.joana fechouSe:self]; }

- (NSTextView *)textoSoDeLer:(NSScrollView **)rolo {
    NSScrollView *r = [NSTextView scrollableTextView];
    NSTextView *t = r.documentView;
    t.editable = NO;
    t.textContainerInset = NSMakeSize(10, 12);
    t.drawsBackground = NO;
    r.drawsBackground = NO;
    *rolo = r;
    return t;
}

- (void)escrever:(NSString *)fala de:(NSString *)quem { }

- (void)escrever:(NSString *)fala de:(NSString *)quem em:(NSTextView *)texto {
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
    [texto.textStorage appendAttributedString:s];
    [texto scrollRangeToVisible:NSMakeRange(texto.string.length, 0)];
}

- (void)actualizarEstado {
    self.estado.stringValue = self.joana.calada ? NSLocalizedString(@"talk_recording", @"Estou calada: está a gravar-se")
                            : self.joana.acordada && !self.joana.pronta ? NSLocalizedString(@"talk_waking", @"A acordar…")
                            : self.porResponder ? NSLocalizedString(@"genius_thinking", @"A pensar…") : @"";
}

- (BOOL)mandar:(NSDictionary *)d comModelos:(BOOL)comModelos {
    const BOOL foi = [self.joana mandar:d de:self comModelos:comModelos];
    if (!foi) NSBeep();
    return foi;
}

- (void)perceber:(NSDictionary *)r {
    if (r[@"erro"]) [self escrever:NSLocalizedString(@"genius_no_model", @"A Apple Intelligence não está disponível neste Mac.") de:nil];
    if (r[@"porRever"]) {
        self.paraRever = r[@"paraRever"];
        self.botaoRever.hidden = !self.paraRever;
        self.botaoRever.title = [NSString stringWithFormat:NSLocalizedString(@"talk_review_n", @"Rever textos à espera (%@)…"), r[@"porRever"]];
    }
    NSString *fim = r[@"fim"];
    if (fim) {
        if (!r[@"sozinha"] && self.porResponder) self.porResponder--;   // «Li tal livro» não responde a nada
        [self escrever:fim de:NSLocalizedString(@"talk_title", @"Joana")];
        self.idDoTreino = r[@"treino"];   // só as que o modelo escreveu
        self.ultimaResposta = fim;
        self.faixaDaResposta.hidden = !self.idDoTreino;
        if (self.joana.emVozAlta && self.joana.dizer && self.window.visible) self.joana.dizer(fim);
    }
    [self actualizarEstado];
}

- (void)adormeceu:(BOOL)semResposta {
    self.porResponder = 0;
    self.botaoRever.hidden = YES;
    self.paraRever = nil;
    if (semResposta) [self escrever:NSLocalizedString(@"talk_failed", @"A Joana não conseguiu responder. Tenta outra vez.") de:nil];
    [self actualizarEstado];
}

#pragma mark - O que ele acha da resposta

// As notas e as emendas juntam-se na memória dela, para um dia se treinarem os
// modelos. Não mudam factos: esses ensinam-se na conversa.
- (void)avaliar:(NSNumber *)numero preferida:(nullable NSString *)preferida {
    NSMutableDictionary *d = [@{ @"avalia": numero } mutableCopy];
    if (preferida) d[@"preferida"] = preferida;
    if (![self mandar:d comModelos:NO]) return;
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
    [self.joana esperarSemPressa];
    __weak typeof(self) fraco = self;
    [folha beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse r) {
        __strong typeof(fraco) forte = fraco;
        if (!forte) return;
        [forte.joana terPaciencia];
        NSString *fica = [vista.string stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (r == NSAlertFirstButtonReturn && fica.length) [forte avaliar:numero preferida:[fica isEqualToString:era] ? nil : fica];
    }];
}

#pragma mark - A revisão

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
    [self.joana esperarSemPressa];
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
        if (!d.count) { [forte.joana terPaciencia]; return; }
        if (![forte mandar:d comModelos:d[@"guardar"] != nil]) { [forte escrever:NSLocalizedString(@"talk_not_kept", @"Não ficou guardado: a Joana está calada. Copia o texto daqui:") de:nil]; [forte escrever:fica de:nil]; return; }
        if (d[@"guardar"]) {   // o texto fica à vista, como qualquer outra fala dele
            [forte escrever:sobre.length ? [NSString stringWithFormat:@"%@\n%@", sobre, fica] : fica de:NSLocalizedString(@"talk_you", @"Tu")];
            forte.porResponder++;
            [forte actualizarEstado];
        }
    }];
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

@end
