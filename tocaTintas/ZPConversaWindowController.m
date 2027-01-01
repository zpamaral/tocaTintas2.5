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

static const NSUInteger kZPComprido = 400;   // daí para cima é um texto, e não uma fala: revê-se antes

@interface ZPConversaWindowController ()
@property (nonatomic, strong) NSTextView *texto;
@property (nonatomic, strong) NSTextField *entrada;
@property (nonatomic, strong) NSButton *botaoTocar, *emVozAlta;
@property (nonatomic, strong) NSMutableArray<NSString *> *fila;   // o que ele disse enquanto ela pensava
@property (nonatomic, strong, nullable) NSURL *lista;
@end

@implementation ZPConversaWindowController

- (instancetype)initComJoana:(ZPJoana *)joana {
    NSWindow *janela = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 560, 600)
                                                   styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
                                                             | NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable
                                                     backing:NSBackingStoreBuffered defer:YES];
    if (!(self = [super initComJoana:joana nome:@"conversa" janela:janela])) return nil;
    _fila = [NSMutableArray array];
    janela.title = NSLocalizedString(@"talk_title", @"Joana");
    janela.minSize = NSMakeSize(420, 360);
    [janela center];
    janela.frameAutosaveName = @"ConversaComAJoana";
    [self montarJanela];
    return self;
}

- (void)showWindow:(id)sender {
    [super showWindow:sender];
    [self.window makeFirstResponder:self.entrada];
    self.emVozAlta.state = self.joana.emVozAlta ? NSControlStateValueOn : NSControlStateValueOff;
    [self mandar:@{ @"acorda": @YES } comModelos:YES];
}

- (void)montarJanela {
    NSScrollView *rolo = nil;
    self.texto = [self textoSoDeLer:&rolo];

    self.botaoTocar = [NSButton buttonWithTitle:NSLocalizedString(@"talk_play", @"Tocar esta lista") target:self action:@selector(tocarALista:)];
    self.botaoTocar.hidden = YES;

    self.entrada = [[NSTextField alloc] init];
    self.entrada.placeholderString = NSLocalizedString(@"talk_placeholder", @"Fala com a Joana");
    self.entrada.target = self;
    self.entrada.action = @selector(enviar:);
    self.entrada.cell.sendsActionOnEndEditing = NO;

    self.emVozAlta = [NSButton checkboxWithTitle:NSLocalizedString(@"talk_aloud", @"Em voz alta") target:self action:@selector(mudarAVoz:)];
    NSStackView *fundo = [NSStackView stackViewWithViews:@[ self.estado, self.emVozAlta ]];
    fundo.distribution = NSStackViewDistributionEqualSpacing;

    NSStackView *tudo = [NSStackView stackViewWithViews:@[ rolo, self.faixaDaResposta, self.botaoTocar, self.botaoRever, self.entrada, fundo ]];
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
        [fundo.widthAnchor constraintEqualToAnchor:tudo.widthAnchor constant:-32],
        [rolo.heightAnchor constraintGreaterThanOrEqualToConstant:140],
    ]];
}

- (void)escrever:(NSString *)fala de:(NSString *)quem { [self escrever:fala de:quem em:self.texto]; }

- (void)mudarAVoz:(id)sender { self.joana.emVozAlta = self.emVozAlta.state == NSControlStateValueOn; }

- (void)actualizarEstado {
    [super actualizarEstado];
    if (self.fila.count && self.estado.stringValue.length)
        self.estado.stringValue = [NSString stringWithFormat:NSLocalizedString(@"talk_queue", @"%@ (%lu à espera)"), self.estado.stringValue, (unsigned long)self.fila.count];
}

- (void)perceber:(NSDictionary *)r {
    if (r[@"encefalo"] && ![r[@"encefalo"] boolValue]) [self escrever:NSLocalizedString(@"talk_small", @"Sem o modelo grande, a Joana está menos conversadora.") de:nil];
    [super perceber:r];
    if (r[@"fim"] && r[@"lista"]) {
        [self escrever:[r[@"faixas"] componentsJoinedByString:@"\n"] de:nil];
        self.lista = [NSURL fileURLWithPath:r[@"lista"]];
        self.botaoTocar.hidden = NO;
    }
    if (r[@"fim"] && !self.porResponder && self.fila.count) [self mandarAFila];
}

// O que ficou por dizer volta à caixa, para não se perder.
- (void)adormeceu:(BOOL)semResposta {
    if (self.fila.count) {
        NSString *resto = [self.fila componentsJoinedByString:@" "];
        [self.fila removeAllObjects];
        self.entrada.stringValue = self.entrada.stringValue.length ? [NSString stringWithFormat:@"%@ %@", resto, self.entrada.stringValue] : resto;
    }
    [super adormeceu:semResposta];
}

#pragma mark - O que se lhe diz

// Enquanto ela pensa, o que se escreve fica à espera; depois vai tudo junto, e ela
// guarda as declarações de uma vez e responde às perguntas uma a uma.
- (void)enviar:(id)sender {
    NSString *fala = [self.entrada.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!fala.length) return;
    if (self.joana.calada) { NSBeep(); [self actualizarEstado]; return; }
    self.entrada.stringValue = @"";
    if (fala.length > kZPComprido) {   // um texto colado não é palavra de quem o cola: revê-se antes de ela o aprender
        if (self.window.attachedSheet) { self.entrada.stringValue = fala; NSBeep(); return; }
        [self rever:fala sobre:@"" numero:nil];
        return;
    }
    if (self.joana.dizer) self.joana.dizer(@"");
    [self escrever:fala de:NSLocalizedString(@"talk_you", @"Tu")];
    [self.fila addObject:fala];
    if (!self.porResponder) [self mandarAFila];
    [self actualizarEstado];
}

- (void)mandarAFila {
    self.botaoTocar.hidden = YES;   // a lista que se vê é sempre a da última resposta
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    if (self.fila.count == 1) d[@"fala"] = self.fila.firstObject; else d[@"falas"] = [self.fila copy];
    NSString *toca = self.aTocar ? self.aTocar() : nil;
    if (toca) d[@"aTocar"] = toca;
    if (![self mandar:d comModelos:YES]) { [self adormeceu:NO]; return; }
    [self.fila removeAllObjects];
    self.porResponder++;
    [self actualizarEstado];
}

- (void)reverPagina:(NSString *)texto titulo:(NSString *)titulo {
    if (self.window.attachedSheet) { NSBeep(); return; }   // há outra revisão aberta
    [self rever:[ZPJanelaDaJoana prosaDaPagina:texto] sobre:[titulo componentsSeparatedByString:@" | "].firstObject ?: @"" numero:nil];
}

- (void)tocarALista:(id)sender {
    if (self.lista && self.tocarLista && !self.joana.calada) self.tocarLista(self.lista); else NSBeep();
}

@end
