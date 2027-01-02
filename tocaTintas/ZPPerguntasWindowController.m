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
//  ZPPerguntasWindowController.m
//  tocaTintas
//

#import "ZPPerguntasWindowController.h"

@interface ZPPerguntasWindowController ()
@property (nonatomic, strong) NSTextField *especie, *pergunta;
@property (nonatomic, strong) NSTextView *comentario, *texto;
@property (nonatomic, strong) NSStackView *respostas, *faixaDoGoogle;
@property (nonatomic, strong) NSButton *botaoTrazer, *botaoOutra;
@property (nonatomic, strong, nullable) NSNumber *idDaPergunta;      // nil depois de respondida
@property (nonatomic, copy, nullable) NSString *perguntaAoGoogle;
@property (nonatomic, strong) NSMutableArray<NSNumber *> *saltadas;
@property (nonatomic) BOOL dela, aEsperaDePergunta;
@end

@implementation ZPPerguntasWindowController

- (instancetype)initComJoana:(ZPJoana *)joana {
    NSWindow *janela = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 500, 480)
                                                   styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
                                                             | NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable
                                                     backing:NSBackingStoreBuffered defer:YES];
    if (!(self = [super initComJoana:joana nome:@"perguntas" janela:janela])) return nil;
    _saltadas = [NSMutableArray array];
    janela.title = NSLocalizedString(@"ask_title", @"Perguntas da Joana");
    janela.minSize = NSMakeSize(420, 400);
    [janela center];
    janela.frameAutosaveName = @"PerguntasDaJoana";
    [self montarJanela];
    return self;
}

- (NSButton *)resposta:(NSString *)titulo marca:(NSInteger)marca {
    NSButton *b = [NSButton buttonWithTitle:titulo target:self action:@selector(responder:)];
    b.tag = marca;
    return b;
}

- (void)montarJanela {
    self.especie = [NSTextField labelWithString:@""];
    self.especie.font = [NSFont boldSystemFontOfSize:NSFont.smallSystemFontSize];
    self.especie.textColor = NSColor.secondaryLabelColor;
    self.pergunta = [NSTextField wrappingLabelWithString:@""];
    self.pergunta.font = [NSFont systemFontOfSize:NSFont.systemFontSize + 2];

    NSTextField *rotulo = [NSTextField labelWithString:NSLocalizedString(@"ask_comment", @"Comentário, se quiseres (escreve-o antes de responder):")];
    rotulo.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    rotulo.textColor = NSColor.secondaryLabelColor;
    NSScrollView *caixa = [NSTextView scrollableTextView];
    caixa.borderType = NSBezelBorder;
    self.comentario = caixa.documentView;
    self.comentario.richText = NO;
    self.comentario.allowsUndo = YES;
    self.comentario.font = [NSFont systemFontOfSize:NSFont.systemFontSize];
    self.comentario.textContainerInset = NSMakeSize(4, 6);

    self.respostas = [NSStackView stackViewWithViews:@[ [self resposta:NSLocalizedString(@"talk_yes", @"Sim") marca:1],
                                                        [self resposta:NSLocalizedString(@"talk_no", @"Não") marca:2],
                                                        [self resposta:NSLocalizedString(@"talk_dont_know", @"Não sei") marca:3] ]];
    self.botaoTrazer = [NSButton buttonWithTitle:NSLocalizedString(@"talk_fetch", @"Trazer a resposta…") target:self action:@selector(trazerDoGoogle:)];
    self.botaoTrazer.hidden = YES;
    self.faixaDoGoogle = [NSStackView stackViewWithViews:@[ [NSButton buttonWithTitle:NSLocalizedString(@"talk_google", @"Perguntar ao Google") target:self action:@selector(perguntarAoGoogle:)],
                                                            self.botaoTrazer ]];

    NSScrollView *rolo = nil;
    self.texto = [self textoSoDeLer:&rolo];
    self.botaoOutra = [NSButton buttonWithTitle:NSLocalizedString(@"ask_another", @"Outra pergunta") target:self action:@selector(outra:)];
    NSStackView *fundo = [NSStackView stackViewWithViews:@[ self.estado, self.botaoOutra ]];
    fundo.distribution = NSStackViewDistributionEqualSpacing;

    NSStackView *tudo = [NSStackView stackViewWithViews:@[ self.especie, self.pergunta, self.faixaDoGoogle, rotulo, caixa, self.respostas, rolo, self.faixaDaResposta, self.botaoRever, fundo ]];
    tudo.orientation = NSUserInterfaceLayoutOrientationVertical;
    tudo.alignment = NSLayoutAttributeLeading;
    tudo.spacing = 10;
    tudo.edgeInsets = NSEdgeInsetsMake(14, 16, 12, 16);
    tudo.translatesAutoresizingMaskIntoConstraints = NO;
    NSView *v = self.window.contentView;
    [v addSubview:tudo];
    [rolo setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationVertical];
    [NSLayoutConstraint activateConstraints:@[
        [tudo.topAnchor constraintEqualToAnchor:v.topAnchor], [tudo.bottomAnchor constraintEqualToAnchor:v.bottomAnchor],
        [tudo.leadingAnchor constraintEqualToAnchor:v.leadingAnchor], [tudo.trailingAnchor constraintEqualToAnchor:v.trailingAnchor],
        [self.pergunta.widthAnchor constraintLessThanOrEqualToAnchor:tudo.widthAnchor constant:-32],
        [caixa.widthAnchor constraintEqualToAnchor:tudo.widthAnchor constant:-32],
        [caixa.heightAnchor constraintEqualToConstant:84],
        [rolo.widthAnchor constraintEqualToAnchor:tudo.widthAnchor constant:-32],
        [rolo.heightAnchor constraintGreaterThanOrEqualToConstant:80],
        [fundo.widthAnchor constraintEqualToAnchor:tudo.widthAnchor constant:-32],
    ]];
    [self mostrar:nil];
}

- (void)escrever:(NSString *)fala de:(NSString *)quem { [self escrever:fala de:quem em:self.texto]; }

- (void)limpar {
    [self.texto.textStorage setAttributedString:[[NSAttributedString alloc] initWithString:@""]];
    self.faixaDaResposta.hidden = YES;
}

- (void)ligarRespostas:(BOOL)sim { for (NSButton *b in self.respostas.views) b.enabled = sim; }

#pragma mark - A pergunta

- (void)trazerPergunta:(BOOL)porIniciativaDela {
    // A meio de uma resposta não se troca a pergunta.
    const BOOL ocupada = self.window.visible && (self.porResponder || self.comentario.string.length || self.window.attachedSheet || (self.idDaPergunta && !porIniciativaDela));
    if (!porIniciativaDela) { [self showWindow:self]; [self.window makeKeyAndOrderFront:self]; }
    if (ocupada) return;
    [self pedir:porIniciativaDela];
}

- (void)pedir:(BOOL)porIniciativaDela {
    if (self.aEsperaDePergunta) return;
    if (porIniciativaDela && self.joana.calada) return;
    if (![self mandar:@{ @"proxima": @YES, @"saltar": [self.saltadas copy] } comModelos:NO]) return;
    self.dela = porIniciativaDela;
    self.aEsperaDePergunta = YES;
}

- (void)outra:(id)sender {
    if (self.porResponder) { NSBeep(); return; }
    if (self.idDaPergunta) [self.saltadas addObject:self.idDaPergunta];   // fica para outro dia
    [self pedir:NO];
}

- (void)mostrar:(nullable NSDictionary *)p {
    static NSDictionary<NSString *, NSString *> *nomes;
    if (!nomes) nomes = @{ @"melodia": NSLocalizedString(@"ask_melody", @"Melodia"), @"estilo": NSLocalizedString(@"ask_genre", @"Género"),
                           @"estacao": NSLocalizedString(@"ask_station", @"Estação"), @"adjectivo": NSLocalizedString(@"ask_adjective", @"Adjectivo") };
    self.idDaPergunta = p[@"id"];
    self.especie.stringValue = nomes[p[@"especie"] ?: @""] ?: @"";
    self.pergunta.stringValue = p[@"texto"] ?: NSLocalizedString(@"ask_none", @"Não tenho mais nada para te perguntar.");
    self.perguntaAoGoogle = p[@"google"];
    self.faixaDoGoogle.hidden = !self.perguntaAoGoogle.length;   // o que só ele sabe não se pergunta ao Google
    self.botaoTrazer.hidden = YES;
    self.comentario.string = @"";
    self.comentario.editable = self.idDaPergunta != nil;
    [self ligarRespostas:self.idDaPergunta != nil];
    self.botaoOutra.hidden = [p[@"quantas"] integerValue] < 2;
    [self limpar];
}

- (void)perceber:(NSDictionary *)r {
    NSDictionary *p = r[@"pergunta"];
    if (p) {
        self.aEsperaDePergunta = NO;
        const BOOL ha = p[@"id"] != nil;
        // Entretanto pode ele ter começado a escrever.
        if (!self.porResponder && !self.comentario.string.length && !self.window.attachedSheet) [self mostrar:ha ? p : nil];
        if (self.dela && !self.window.visible) {
            if (ha && !self.joana.calada) {
                [self.window setFrameOrigin:(self.window.screen ?: NSScreen.mainScreen).visibleFrame.origin];   // canto inferior esquerdo, longe do tocador
                [self.window orderFrontRegardless];
            } else [self.joana fechouSe:self];
        }
    }
    [super perceber:r];
}

- (void)adormeceu:(BOOL)semResposta {   // a pergunta fica à vista: responder-lhe acorda-a
    self.aEsperaDePergunta = NO;
    [super adormeceu:semResposta];
}

- (void)windowWillClose:(NSNotification *)n {
    [self.saltadas removeAllObjects];
    self.comentario.string = @"";
    self.idDaPergunta = nil;
    [super windowWillClose:n];
}

- (void)responder:(NSButton *)b {
    if (!self.idDaPergunta) return;
    NSString *comentario = [self.comentario.string stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSDictionary *d = @{ @"responde": self.idDaPergunta, @"valor": b.tag == 1 ? @"sim" : b.tag == 2 ? @"não" : @"não sei", @"comentario": comentario };
    if (![self mandar:d comModelos:comentario.length > 40]) { [self actualizarEstado]; return; }
    self.porResponder++;
    self.idDaPergunta = nil;   // respondida: o comentário fica à vista, mas já não se muda
    self.comentario.string = @"";
    self.comentario.editable = NO;
    [self ligarRespostas:NO];
    self.faixaDoGoogle.hidden = YES;
    [self escrever:comentario.length ? [NSString stringWithFormat:@"%@. %@", b.title, comentario] : [b.title stringByAppendingString:@"."] de:NSLocalizedString(@"talk_you", @"Tu")];
    [self actualizarEstado];
}

#pragma mark - O Google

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
    [self.joana terPaciencia];
}

// A resposta do Google revê-se, e fica presa à canção da pergunta. A pergunta
// continua à vista: o «Sim» ou o «Não» é dele.
- (void)trazerDoGoogle:(id)sender {
    NSInteger erro = 0;
    NSArray<NSString *> *aba = self.joana.lerSafari ? self.joana.lerSafari(&erro) : nil;
    NSString *casa = [NSURL URLWithString:aba.firstObject ?: @""].host ?: @"";
    if (![casa hasPrefix:@"www.google."] || aba[2].length < 200) {
        [self escrever:erro == -1743 ? NSLocalizedString(@"genius_denied", @"Falta a licença: Definições do Sistema ▸ Privacidade e Segurança ▸ Automatização ▸ tocaTintas ▸ Safari.")
                                     : NSLocalizedString(@"talk_no_answer", @"A resposta do Google não está à frente no Safari. Deixa lá essa aba e espera que ele acabe de escrever.") de:nil];
        return;
    }
    [self rever:[ZPJanelaDaJoana respostaDaPagina:aba[2] pergunta:self.perguntaAoGoogle ?: @""] sobre:[self cancaoDaPergunta] numero:nil];
}

@end
