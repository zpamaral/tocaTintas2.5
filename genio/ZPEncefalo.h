//
//  ZPEncefalo.h
//
//  O encéfalo da Joana: um modelo de linguagem aberto, corrido neste Mac pelo
//  llama.cpp (Frameworks/libllama.a e libggml*.a), sem rede. O modelo é um
//  ficheiro .gguf em ~/Library/Application Support/tocaTintas/Modelos.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface ZPEncefalo : NSObject

// A resposta seguinte não faz parte da conversa: não lhe estraga o que já leu.
@property (nonatomic) BOOL aParte;

- (nullable instancetype)initWithModelo:(NSString *)caminho contexto:(uint32_t)contexto;

// A impressão que o modelo tem de uma afirmação: P(sim) − P(não), de −1 a +1.
// Não se lhe pede que escreva: lê-se o que ele ia dizer. NAN se falhar.
- (double)impressaoDe:(NSString *)pergunta sistema:(NSString *)sistema NS_SWIFT_NAME(impressao(de:sistema:));

// O mesmo, no fim de uma conversa: se o princípio já foi lido para responder, não se lê outra vez.
- (double)impressaoA:(NSArray<NSString *> *)falas sistema:(NSString *)sistema NS_SWIFT_NAME(impressao(a:sistema:));

// Quão previsível é `texto` como resposta a `falas`: a média do logaritmo da
// probabilidade de cada peça (perto de 0, previsível; −4, inesperado). NAN se falhar.
- (double)previsaoDe:(NSString *)texto a:(NSArray<NSString *> *)falas sistema:(NSString *)sistema NS_SWIFT_NAME(previsao(de:a:sistema:));

// Uma resposta escrita. As falas alternam, e a primeira e a última são dele.
// `bocado` recebe cada pedaço; se devolver NO, pára. nil se falhar.
- (nullable NSString *)responderA:(NSArray<NSString *> *)falas
                          sistema:(NSString *)sistema
                      temperatura:(float)temperatura
                          semente:(uint32_t)semente
                           maximo:(int)maximo
                           bocado:(nullable BOOL (^)(NSString *))bocado NS_SWIFT_NAME(responder(a:sistema:temperatura:semente:maximo:bocado:));
@end

NS_ASSUME_NONNULL_END
