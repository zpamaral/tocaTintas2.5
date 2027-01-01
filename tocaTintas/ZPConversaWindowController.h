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
//  A conversa com a Joana: ele fala, ela responde. As perguntas dela têm janela
//  própria (ZPPerguntasWindowController), e nada do que aqui se escreve se
//  prende a uma delas.
//

#import "ZPJoana.h"

NS_ASSUME_NONNULL_BEGIN

@interface ZPConversaWindowController : ZPJanelaDaJoana

- (instancetype)initComJoana:(ZPJoana *)joana;

@property (nonatomic, copy, nullable) NSString *_Nullable (^aTocar)(void);   // a linha que toca: caminho ou «musica:…»
@property (nonatomic, copy, nullable) void (^tocarLista)(NSURL *lista);

- (void)reverPagina:(NSString *)texto titulo:(NSString *)titulo;   // a prosa de uma página, na folha de revisão

@end

NS_ASSUME_NONNULL_END
