//
//  ZPEncefalo.m
//

#import "ZPEncefalo.h"
#import <math.h>
#import "llama/llama.h"

enum { kSequencias = 4 };
typedef NS_ENUM(NSInteger, ZPMolde) { ZPMoldeChatML, ZPMoldeGemma, ZPMoldeMistral };

static void ZPSoErros(enum ggml_log_level nivel, const char *texto, void *ctx) {
    if (nivel == GGML_LOG_LEVEL_ERROR) fputs(texto, stderr);
}

@implementation ZPEncefalo {
    struct llama_model *_modelo;
    struct llama_context *_ctx;
    const struct llama_vocab *_voc;
    struct llama_batch_ext *_lote;
    // As peças que já estão em cada sequência: a 0 é a conversa, as outras os trabalhos à
    // parte. São várias para não reler um dossiê inteiro por causa de uma pergunta curta
    // feita pelo meio: lêem-se umas 500 letras por segundo (2027-01-01).
    NSMutableData *_tem[kSequencias];
    NSUInteger _uso[kSequencias], _agora;
    ZPMolde _molde;
    NSSet<NSNumber *> *_sim, *_nao;   // as primeiras peças de «Sim» e de «Não»
}

- (nullable instancetype)initWithModelo:(NSString *)caminho contexto:(uint32_t)contexto {
    if (!(self = [super init])) return nil;
    static dispatch_once_t uma;
    dispatch_once(&uma, ^{
        // O llama.cpp prende os modelos na memória enquanto se usam e mais três
        // minutos. Com os dois, chegava-se ao limite de memória presa do sistema, o
        // coreaudiod já não conseguia prender os tampões do som («mlock failed») e a
        // Joana calava-se a si própria (2027-01-01).
        setenv("GGML_METAL_NO_RESIDENCY", "1", 1);
        llama_log_set(ZPSoErros, NULL); llama_backend_init();
    });

    struct llama_model_params mp = llama_model_default_params();
    mp.n_gpu_layers = 999;
    if (!(_modelo = llama_model_load_from_file(caminho.fileSystemRepresentation, mp))) return nil;
    _voc = llama_model_get_vocab(_modelo);

    struct llama_context_params cp = llama_context_default_params();
    cp.n_ctx = contexto; cp.n_batch = 512; cp.n_ubatch = 512; cp.n_threads = 4; cp.n_threads_batch = 4;
    cp.n_seq_max = kSequencias; cp.kv_unified = true;   // perguntar-lhe uma impressão não lhe faz esquecer a conversa
    if (!(_ctx = llama_init_from_model(_modelo, cp))) return nil;
    _lote = llama_batch_ext_init(_ctx);
    for (int s = 0; s < kSequencias; ++s) _tem[s] = [NSMutableData data];

    const char *m = llama_model_chat_template(_modelo, NULL);
    _molde = m && strstr(m, "<|turn>") ? ZPMoldeGemma : m && strstr(m, "[INST]") ? ZPMoldeMistral : ZPMoldeChatML;

    NSMutableSet *sim = [self primeirasDe:@[ @"Sim", @"sim", @" Sim", @"SIM" ]];
    NSMutableSet *nao = [self primeirasDe:@[ @"Não", @"não", @" Não", @"NÃO", @"Nao" ]];
    NSSet *antes = [sim copy];
    [sim minusSet:nao];      // uma peça que sirva para os dois não diz nada
    [nao minusSet:antes];
    _sim = sim; _nao = nao;
    return self;
}

- (void)dealloc {
    if (_lote) llama_batch_ext_free(_lote);
    if (_ctx) llama_free(_ctx);
    if (_modelo) llama_model_free(_modelo);
}

#pragma mark Peças

- (NSMutableData *)pecasDe:(NSString *)texto inicio:(BOOL)inicio {
    const char *t = texto.UTF8String;
    const int32_t tamanho = (int32_t)strlen(t), n = -llama_tokenize(_voc, t, tamanho, NULL, 0, inicio, true);
    NSMutableData *d = [NSMutableData dataWithLength:MAX(n, 0) * sizeof(llama_token)];
    if (n > 0) llama_tokenize(_voc, t, tamanho, d.mutableBytes, n, inicio, true);
    return d;
}

- (NSMutableSet<NSNumber *> *)primeirasDe:(NSArray<NSString *> *)formas {
    NSMutableSet *s = [NSMutableSet set];
    for (NSString *f in formas) {
        NSData *d = [self pecasDe:f inicio:NO];
        if (d.length) [s addObject:@(((const llama_token *)d.bytes)[0])];
    }
    return s;
}

// Os moldes de cada modelo, à mão: a biblioteca não lê os que vêm no ficheiro, em Jinja.
- (NSString *)moldar:(NSArray<NSString *> *)falas sistema:(NSString *)sistema {
    NSMutableString *s = [NSMutableString string];
    switch (_molde) {
        case ZPMoldeChatML: {
            [s appendFormat:@"<|im_start|>system\n%@<|im_end|>\n", sistema];
            [falas enumerateObjectsUsingBlock:^(NSString *f, NSUInteger i, BOOL *_) {
                [s appendFormat:@"<|im_start|>%@\n%@<|im_end|>\n", i % 2 ? @"assistant" : @"user", f];
            }];
            [s appendString:@"<|im_start|>assistant\n"];
            break;
        }
        case ZPMoldeGemma: {   // sem pensar em voz alta: o canal do pensamento vai já fechado
            [s appendFormat:@"<|turn>system\n%@<turn|>\n", sistema];
            [falas enumerateObjectsUsingBlock:^(NSString *f, NSUInteger i, BOOL *_) {
                [s appendFormat:@"<|turn>%@\n%@<turn|>\n", i % 2 ? @"model" : @"user", f];
            }];
            [s appendString:@"<|turn>model\n<|channel>thought\n<channel|>"];
            break;
        }
        case ZPMoldeMistral: {
            [s appendFormat:@"[SYSTEM_PROMPT]%@[/SYSTEM_PROMPT]", sistema];
            [falas enumerateObjectsUsingBlock:^(NSString *f, NSUInteger i, BOOL *_) {
                [s appendFormat:i % 2 ? @"%@</s>" : @"[INST]%@[/INST]", f];
            }];
            break;
        }
    }
    return s;
}

#pragma mark Ler

- (void)esquecer {
    llama_memory_clear(llama_get_memory(_ctx), true);
    for (int s = 0; s < kSequencias; ++s) _tem[s].length = 0;
}

- (NSUInteger)ocupadas {
    NSUInteger n = 0;
    for (int s = 0; s < kSequencias; ++s) n += _tem[s].length / sizeof(llama_token);
    return n;
}

static NSUInteger ZPIguais(NSData *a, NSData *b) {
    const llama_token *x = a.bytes, *y = b.bytes;
    const NSUInteger n = MIN(a.length, b.length) / sizeof *x;
    NSUInteger k = 0;
    while (k < n && x[k] == y[k]) ++k;
    return k;
}

// Para um trabalho à parte: a sequência que já leu o mesmo princípio, ou a que não se usa há mais tempo.
- (llama_seq_id)lugarPara:(NSData *)pecas {
    llama_seq_id velha = 1, melhor = 0;
    NSUInteger mais = 0;
    for (llama_seq_id s = 1; s < kSequencias; ++s) {
        const NSUInteger k = ZPIguais(pecas, _tem[s]);
        if (k >= 32 && 2 * k * sizeof(llama_token) >= _tem[s].length && k > mais) { mais = k; melhor = s; }
        if (_uso[s] < _uso[velha]) velha = s;
    }
    return melhor ?: velha;
}

- (BOOL)entrar:(NSData *)pecas desde:(NSUInteger)de em:(llama_seq_id)seq {
    const llama_token *t = pecas.bytes;
    const NSUInteger total = pecas.length / sizeof *t, cabe = llama_n_batch(_ctx);
    for (NSUInteger i = de; i < total; i += cabe) {
        const NSUInteger n = MIN(cabe, total - i);
        llama_batch_ext_clear(_lote);
        for (NSUInteger k = 0; k < n; ++k) {
            const int32_t x = llama_batch_ext_add_token(_lote, seq, t[i + k]);
            if (x < 0) return NO;
            const llama_pos p = (llama_pos)(i + k);
            llama_batch_ext_set_pos(_lote, x, &p);
        }
        llama_batch_ext_set_output_logits(_lote, (int32_t)n - 1, true);
        if (llama_process(_ctx, LLAMA_PROCESS_TYPE_DECODE, _lote) != 0) {
            [self esquecer];
            return NO;
        }
    }
    return YES;
}

// Lê o pedido, aproveitando o princípio que já lá estiver (as instruções).
- (BOOL)ler:(NSMutableData *)pecas em:(llama_seq_id)seq {
    const NSUInteger n = pecas.length / sizeof(llama_token), cabe = llama_n_ctx(_ctx);
    if (!n || n + 8 > cabe) return NO;
    _uso[seq] = ++_agora;
    NSUInteger igual = MIN(ZPIguais(pecas, _tem[seq]), n - 1);
    llama_memory_t memoria = llama_get_memory(_ctx);
    // O que a conversa já leu serve também a um trabalho à parte: conferir uma resposta relia a
    // página inteira, e eram vinte segundos (2027-01-02).
    NSUInteger daConversa = seq ? MIN(ZPIguais(pecas, _tem[0]), n - 1) : 0;
    if (daConversa < igual + 64) daConversa = 0; else _uso[0] = _agora;
    // Se não couber, esquece-se primeiro o que não se usa há mais tempo.
    while (n - daConversa + 512 + self.ocupadas - _tem[seq].length / sizeof(llama_token) > cabe) {
        llama_seq_id fora = -1;
        for (llama_seq_id s = 0; s < kSequencias; ++s) if (s != seq && _tem[s].length && (fora < 0 || _uso[s] < _uso[fora])) fora = s;
        if (fora < 0) break;
        llama_memory_seq_rm(memoria, fora, -1, -1); _tem[fora].length = 0;
    }
    if (daConversa && _tem[0].length) {
        llama_memory_seq_rm(memoria, seq, -1, -1);
        llama_memory_seq_cp(memoria, 0, seq, 0, (llama_pos)daConversa);
        igual = daConversa;
    } else if (!igual || !llama_memory_seq_rm(memoria, seq, (llama_pos)igual, -1)) { llama_memory_seq_rm(memoria, seq, -1, -1); igual = 0; }
    if (![self entrar:pecas desde:igual em:seq]) return NO;
    _tem[seq] = pecas;
    return YES;
}

#pragma mark Impressões e fala

- (double)impressaoDe:(NSString *)pergunta sistema:(NSString *)sistema {
    return [self impressaoA:@[ pergunta ] sistema:sistema];
}

- (double)impressaoA:(NSArray<NSString *> *)falas sistema:(NSString *)sistema {
    if (!_sim.count || !_nao.count) return NAN;
    NSMutableData *pedido = [self pecasDe:[self moldar:falas sistema:sistema] inicio:YES];
    if (![self ler:pedido em:[self lugarPara:pedido]]) return NAN;
    const float *l = llama_get_logits_ith(_ctx, -1);
    if (!l) return NAN;
    double maior = -DBL_MAX, s = 0, n = 0;
    for (NSNumber *x in _sim) maior = MAX(maior, l[x.intValue]);
    for (NSNumber *x in _nao) maior = MAX(maior, l[x.intValue]);
    for (NSNumber *x in _sim) s += exp(l[x.intValue] - maior);
    for (NSNumber *x in _nao) n += exp(l[x.intValue] - maior);
    return (s - n) / (s + n);
}

- (double)previsaoDe:(NSString *)texto a:(NSArray<NSString *> *)falas sistema:(NSString *)sistema {
    NSData *t = [self pecasDe:texto inicio:NO];
    const llama_token *p = t.bytes;
    const int n = (int)MIN(t.length / sizeof *p, llama_n_batch(_ctx));
    NSMutableData *pedido = [self pecasDe:[self moldar:falas sistema:sistema] inicio:YES];
    const llama_seq_id seq = [self lugarPara:pedido];
    if (n < 2 || ![self ler:pedido em:seq]) return NAN;
    const llama_pos de = (llama_pos)(_tem[seq].length / sizeof *p);
    const int voc = llama_vocab_n_tokens(_voc);
    double soma = 0;
    double (^log_p)(const float *, llama_token) = ^double(const float *l, llama_token x) {
        float maior = -FLT_MAX; for (int i = 0; i < voc; ++i) maior = MAX(maior, l[i]);
        double z = 0; for (int i = 0; i < voc; ++i) z += exp((double)l[i] - maior);
        return (double)l[x] - maior - log(z);
    };
    const float *l = llama_get_logits_ith(_ctx, -1);
    if (!l) return NAN;
    soma += log_p(l, p[0]);
    llama_batch_ext_clear(_lote);
    for (int k = 0; k + 1 < n; ++k) {
        const int32_t x = llama_batch_ext_add_token(_lote, seq, p[k]);
        if (x < 0) return NAN;
        const llama_pos onde = de + k;
        llama_batch_ext_set_pos(_lote, x, &onde);
        llama_batch_ext_set_output_logits(_lote, x, true);
    }
    const BOOL leu = llama_process(_ctx, LLAMA_PROCESS_TYPE_DECODE, _lote) == 0;
    if (!leu) { [self esquecer]; return NAN; }
    for (int k = 0; k + 1 < n; ++k) { if (!(l = llama_get_logits_ith(_ctx, k))) { soma = NAN; break; } soma += log_p(l, p[k + 1]); }
    llama_memory_seq_rm(llama_get_memory(_ctx), seq, de, -1);   // fica só o pedido, para a frase seguinte
    return soma / n;
}

- (nullable NSString *)responderA:(NSArray<NSString *> *)falas sistema:(NSString *)sistema temperatura:(float)temperatura
                          semente:(uint32_t)semente maximo:(int)maximo bocado:(nullable BOOL (^)(NSString *))bocado {
    NSMutableData *pedido = [self pecasDe:[self moldar:falas sistema:sistema] inicio:YES];
    const llama_seq_id seq = self.aParte ? [self lugarPara:pedido] : 0;
    if (![self ler:pedido em:seq]) return nil;
    struct llama_sampler *escolha = llama_sampler_chain_init(llama_sampler_chain_default_params());
    if (temperatura > 0) {
        llama_sampler_chain_add(escolha, llama_sampler_init_min_p(0.08f, 1));
        llama_sampler_chain_add(escolha, llama_sampler_init_temp(temperatura));
        llama_sampler_chain_add(escolha, llama_sampler_init_dist(semente));
    } else {
        llama_sampler_chain_add(escolha, llama_sampler_init_greedy());
    }
    NSMutableString *resposta = [NSMutableString string];
    NSMutableData *meio = [NSMutableData data];   // um carácter UTF-8 que ainda não acabou
    for (int i = 0; i < maximo && self.ocupadas + 1 < llama_n_ctx(_ctx); ++i) {
        const llama_token t = llama_sampler_sample(escolha, _ctx, -1);
        if (llama_vocab_is_eog(_voc, t)) break;
        char b[256];
        const int32_t n = llama_token_to_piece(_voc, t, b, sizeof b, 0, false);
        if (n > 0) {
            [meio appendBytes:b length:(NSUInteger)n];
            NSString *pronto = [[NSString alloc] initWithData:meio encoding:NSUTF8StringEncoding];
            if (pronto.length) {
                meio.length = 0;
                [resposta appendString:pronto];
                if (bocado && !bocado(pronto)) break;
            }
        }
        const NSUInteger antes = _tem[seq].length / sizeof t;
        [_tem[seq] appendBytes:&t length:sizeof t];
        if (![self entrar:_tem[seq] desde:antes em:seq]) break;
    }
    llama_sampler_free(escolha);
    return resposta;
}

@end
