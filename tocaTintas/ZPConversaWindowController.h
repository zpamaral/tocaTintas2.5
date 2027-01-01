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
//  ZPConversaWindowController.h
//  tocaTintas
//
//  A conversa com a Joana: escreve-se-lhe, ela responde, e de vez em quando é
//  ela que pergunta. Quem pensa é o «genio conversar», um processo à parte, que
//  só existe enquanto se conversa e nunca durante uma gravação.
//

#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

@interface ZPConversaWindowController : NSWindowController

- (instancetype)initComPasta:(NSString *)pasta;

@property (nonatomic, copy, nullable) BOOL (^aGravar)(void);
@property (nonatomic, copy, nullable) NSString *_Nullable (^aTocar)(void);   // a linha que toca: caminho ou «musica:…»
@property (nonatomic, copy, nullable) void (^dizer)(NSString *texto);        // em voz alta; @"" manda calar
@property (nonatomic, copy, nullable) void (^tocarLista)(NSURL *lista);

// A aba à frente no Safari: @[endereço, título, texto]; nil se não deu. erro = −1743 quando falta a licença.
@property (nonatomic, copy, nullable) NSArray<NSString *> *_Nullable (^lerSafari)(NSInteger *erro);

- (void)reverPagina:(NSString *)texto titulo:(NSString *)titulo;   // a prosa de uma página, na folha de revisão
- (void)verSeHaPergunta;   // a Joana reparou em qualquer coisa: se a janela estiver à vista, pergunta já
- (void)calar;   // vai gravar-se: o processo acaba já

@end

NS_ASSUME_NONNULL_END
