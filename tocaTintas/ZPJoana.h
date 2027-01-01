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
//  ZPJoana.h
//  tocaTintas
//
//  A Joana: o «genio conversar», um processo à parte, um só para as duas janelas
//  (os modelos não cabem duas vezes na memória), e nunca durante uma gravação.
//  Numa janela fala-se com ela; na outra, responde-se ao que ela pergunta. É a
//  janela que lhe diz qual das duas coisas é: com uma só, tomava uma conversa
//  sobre a mãe da Severa por resposta a uma pergunta sobre uma canção (2027-01-01).
//

#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

@class ZPJanelaDaJoana;

@interface ZPJoana : NSObject

- (instancetype)initComPasta:(NSString *)pasta;

@property (nonatomic, copy, nullable) BOOL (^aGravar)(void);
@property (nonatomic, copy, nullable) void (^antesDosModelos)(void);          // o estudo tem os mesmos abertos
@property (nonatomic, copy, nullable) void (^dizer)(NSString *texto);         // em voz alta; @"" manda calar
// A aba à frente no Safari: @[endereço, título, texto]; nil se não deu. erro = −1743 quando falta a licença.
@property (nonatomic, copy, nullable) NSArray<NSString *> *_Nullable (^lerSafari)(NSInteger *erro);

@property (nonatomic, weak, nullable) ZPJanelaDaJoana *conversa, *perguntas;
@property (nonatomic, readonly) BOOL acordada, pronta, calada;   // calada: está a gravar-se
@property (nonatomic) BOOL emVozAlta;

- (BOOL)acordar:(BOOL)comModelos;
- (BOOL)mandar:(NSDictionary *)d de:(ZPJanelaDaJoana *)janela comModelos:(BOOL)comModelos;
- (void)terPaciencia;      // sem conversa, sai da memória
- (void)esperarSemPressa;  // há uma folha aberta: rever leva o tempo que levar
- (void)fechouSe:(ZPJanelaDaJoana *)janela;
- (void)adormecer;
- (void)calar;             // vai gravar-se: o processo acaba já

@end

// O que as duas janelas têm em comum: o estado, a revisão dos textos e a opinião
// do ZP sobre as respostas.
@interface ZPJanelaDaJoana : NSWindowController <NSWindowDelegate>

- (instancetype)initComJoana:(ZPJoana *)joana nome:(NSString *)nome janela:(NSWindow *)janela;

@property (nonatomic, strong, readonly) ZPJoana *joana;
@property (nonatomic, copy, readonly) NSString *nome;
@property (nonatomic, strong, readonly) NSTextField *estado;
@property (nonatomic, strong, readonly) NSStackView *faixaDaResposta;   // «Boa» e «Dizia-o assim…»
@property (nonatomic, strong, readonly) NSButton *botaoRever;
@property (nonatomic) NSUInteger porResponder;

- (NSTextView *)textoSoDeLer:(NSScrollView *_Nonnull *_Nonnull)rolo;
- (void)escrever:(NSString *)fala de:(nullable NSString *)quem;
- (void)escrever:(NSString *)fala de:(nullable NSString *)quem em:(NSTextView *)texto;
- (BOOL)mandar:(NSDictionary *)d comModelos:(BOOL)comModelos;
- (void)perceber:(NSDictionary *)r;
- (void)adormeceu:(BOOL)semResposta;
- (void)actualizarEstado;
- (void)rever:(NSString *)texto sobre:(NSString *)sobre numero:(nullable NSNumber *)numero;

+ (NSString *)respostaDaPagina:(NSString *)pagina pergunta:(NSString *)pergunta;
+ (NSString *)prosaDaPagina:(NSString *)pagina;

@end

NS_ASSUME_NONNULL_END
