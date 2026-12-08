//
//  ZPChaveDoAlbum.h
//  tocaTintas
//
//  As regras para dizer se dois nomes de álbum são o mesmo disco (e, no fim,
//  se dois artistas são o mesmo: ZPChaveDoArtista). Há uma só
//  definição, em dois sítios que têm de dar sempre a mesma chave:
//
//    - aqui, para o tocaTintas (ZPCatalogoDaApple.m) e o vectorizar;
//    - fonoteca/fonoteca.py, chave_comparavel() e chave_do_album().
//
//  Quem mudar uma regra muda as duas e junta o caso a testes/albuns.tsv.
//  testes/testar-albuns.sh compara as duas implementações em todos os nomes
//  da fonoteca e do mapa e nos casos; o vectorizar/compilar.sh corre-o antes de
//  compilar e pára se falhar.
//
//  Regras, por esta ordem:
//
//  1. Sufixos de edição saem do fim, enquanto os houver:
//     a. um grupo entre parênteses, parênteses rectos ou chavetas no fim, com
//        os que tiver dentro («Kick ((Remastered))», «… [Disc 2]»). Os do
//        princípio e do meio ficam: «(The Nine Lives Of) Dr. Mabuse» não é o
//        «Dr. Mabuse (His Last Will…)». Um grupo que diga outra gravação ou
//        outro disco sai também, mas deixa uma marca (regra 5);
//     b. o que vem depois do último « - », « – », « — » ou «: », se for «EP»,
//        «Single» ou tiver remaster, deluxe, anniversary, aniversario,
//        expanded, edition, edicao, reissue ou bonus (depois da regra 2):
//        «Born to Die - The Paradise Edition», «Born to Die: The Paradise
//        Edition», «Weil Weil Weil - EP».
//     Se nada sobrar, fica o nome como estava.
//  2. Compatibilidade Unicode (NFKD), sem marcas diacríticas (\p{Mn}), em
//     minúsculas; œ → oe, æ → ae, ß → ss, ø → o, ł → l.
//  3. «&» e «+» separam palavras, e as palavras «and» e «e» saem: «August &
//     Everything After» = «August And Everything After», «Brian Eno + David
//     Byrne» = «Brian Eno & David Byrne».
//  4. Só ficam letras e algarismos (\p{L}, \p{N}).
//  5. As marcas dos grupos que saíram, sem repetir e por ordem, vão no fim
//     da chave, cada uma depois de «#». Um grupo dá marca se tiver uma destas
//     palavras (regras 2 e 3, palavra a palavra): acoustic, acustico,
//     unplugged → acustico; remix, remixes, remixed, mixes → remix; redux;
//     instrumental(s) → instrumental; demo(s) → demos; sessions; variations.
//     Ou se for só um numeral romano até XXIX: «(II)». Não dá marca um grupo
//     que também tenha uma palavra de edição da regra 1b («Including Bonus
//     Spydeberg Sessions», «2020 Remix & Remaster»): é a mesma obra noutra
//     edição. «Live» não é marca: a Apple junta «(Live)» a discos que já são
//     ao vivo («How the West Was Won (Live)»), e por isso «Screamadelica
//     (Live)» fica com o «Screamadelica». Um ano também não: «Fifth Album
//     (1965)» é o «Fifth Album» (e «Seal [1991]» é o «Seal [1994]»).
//
//  ZPChaveComparavel() são as regras 2 a 4, e ZPChaveDoAlbum() as cinco.
//

#import <Foundation/Foundation.h>

static inline NSString *ZPChaveComparavel(NSString *s) {
    NSMutableString *t = [[[s ?: @"" decomposedStringWithCompatibilityMapping] lowercaseString] mutableCopy];
    [t replaceOccurrencesOfString:@"\\p{Mn}" withString:@"" options:NSRegularExpressionSearch range:NSMakeRange(0, t.length)];
    NSDictionary<NSString *, NSString *> *trocas = @{ @"œ": @"oe", @"æ": @"ae", @"ß": @"ss", @"ø": @"o", @"ł": @"l", @"&": @" ", @"+": @" " };
    for (NSString *de in trocas) [t replaceOccurrencesOfString:de withString:trocas[de] options:0 range:NSMakeRange(0, t.length)];
    NSMutableString *k = [NSMutableString stringWithCapacity:t.length];
    for (NSString *palavra in [t componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]) {
        if ([palavra isEqualToString:@"and"] || [palavra isEqualToString:@"e"]) continue;
        [k appendString:palavra];
    }
    [k replaceOccurrencesOfString:@"[^\\p{L}\\p{N}]+" withString:@"" options:NSRegularExpressionSearch range:NSMakeRange(0, k.length)];
    return k;
}

// Regra 1a: o nome sem o grupo entre parênteses do fim, ou nil se não houver;
// em `dentro`, o que estava no grupo, sem os parênteses de fora.
static inline NSString *ZPSemGrupoNoFim(NSString *n, NSString **dentro) {
    NSString *t = [n stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!t.length || ![@")]}" containsString:[t substringFromIndex:t.length - 1]]) return nil;
    NSInteger fundo = 0;
    for (NSInteger i = (NSInteger)t.length - 1; i >= 0; --i) {
        unichar c = [t characterAtIndex:(NSUInteger)i];
        if (c == ')' || c == ']' || c == '}') ++fundo;
        else if (c == '(' || c == '[' || c == '{') --fundo;
        if (fundo == 0) {
            *dentro = [t substringWithRange:NSMakeRange((NSUInteger)i + 1, t.length - (NSUInteger)i - 2)];
            return [[t substringToIndex:(NSUInteger)i] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        }
    }
    return nil;   // desequilibrado
}

static inline NSArray<NSString *> *ZPPalavrasDeEdicao(void) {
    return @[@"remaster", @"deluxe", @"anniversary", @"aniversario", @"expanded", @"edition", @"edicao", @"reissue", @"bonus"];
}

// Regra 1b: o nome sem a cauda de edição, ou nil se não houver.
static inline NSString *ZPSemCaudaDeEdicao(NSString *n) {
    NSUInteger corte = NSNotFound, depois = 0;
    for (NSString *sep in @[@" - ", @" – ", @" — ", @": "]) {
        NSRange r = [n rangeOfString:sep options:NSBackwardsSearch];
        if (r.location != NSNotFound && (corte == NSNotFound || r.location > corte)) { corte = r.location; depois = NSMaxRange(r); }
    }
    if (corte == NSNotFound) return nil;
    NSString *cauda = ZPChaveComparavel([n substringFromIndex:depois]);
    BOOL edicao = [cauda isEqualToString:@"ep"] || [cauda isEqualToString:@"single"];
    for (NSString *w in ZPPalavrasDeEdicao()) {
        if (edicao) break;
        edicao = [cauda containsString:w];
    }
    return edicao ? [[n substringToIndex:corte] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] : nil;
}

// Regra 5: a marca de um grupo que saiu, ou nil.
static inline NSString *ZPMarcaDoGrupo(NSString *dentro) {
    NSMutableString *t = [[[dentro decomposedStringWithCompatibilityMapping] lowercaseString] mutableCopy];
    [t replaceOccurrencesOfString:@"\\p{Mn}" withString:@"" options:NSRegularExpressionSearch range:NSMakeRange(0, t.length)];
    [t replaceOccurrencesOfString:@"[^\\p{L}\\p{N}]+" withString:@" " options:NSRegularExpressionSearch range:NSMakeRange(0, t.length)];
    NSArray<NSString *> *palavras = [[t stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet] componentsSeparatedByString:@" "];
    static NSDictionary<NSString *, NSString *> *marcas;
    static dispatch_once_t umaVez;
    dispatch_once(&umaVez, ^{
        marcas = @{ @"acoustic": @"acustico", @"acustico": @"acustico", @"unplugged": @"acustico",
                    @"remix": @"remix", @"remixes": @"remix", @"remixed": @"remix", @"mixes": @"remix",
                    @"redux": @"redux", @"instrumental": @"instrumental", @"instrumentals": @"instrumental",
                    @"demo": @"demos", @"demos": @"demos", @"sessions": @"sessions", @"variations": @"variations" };
    });
    NSString *junto = [palavras componentsJoinedByString:@""];
    for (NSString *w in ZPPalavrasDeEdicao()) if ([junto containsString:w]) return nil;
    for (NSString *w in palavras) if (marcas[w]) return marcas[w];
    if (palavras.count == 1 && [palavras[0] rangeOfString:@"^x{0,2}(ix|iv|v?i{0,3})$" options:NSRegularExpressionSearch].location != NSNotFound
        && palavras[0].length) return palavras[0];
    return nil;
}

static inline NSString *ZPChaveDoAlbum(NSString *album) {
    NSString *n = [album ?: @"" stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSMutableSet<NSString *> *marcas = [NSMutableSet set];
    for (;;) {
        NSString *dentro = nil;
        NSString *m = ZPSemGrupoNoFim(n, &dentro);
        if (m) {
            if (!m.length) break;
            NSString *marca = ZPMarcaDoGrupo(dentro);
            if (marca) [marcas addObject:marca];
        } else {
            m = ZPSemCaudaDeEdicao(n);
            if (!m.length) break;
        }
        n = m;
    }
    NSMutableString *k = [ZPChaveComparavel(n) mutableCopy];
    for (NSString *marca in [marcas.allObjects sortedArrayUsingSelector:@selector(compare:)]) [k appendFormat:@"#%@", marca];
    return k;
}

// O artista, para dizer se duas faixas são do mesmo (os limites por artista das
// estações, as excepções das origens, os vizinhos da ListenBrainz):
//
//  A1. Nas eruditas o artista é «Compositor; Intérpretes»: conta o que vem antes
//      do primeiro «;», o compositor.
//  A2. As regras 2 a 4 (ZPChaveComparavel): «Belle & Sebastian» = «Belle and
//      Sebastian», «a‐ha» = «a-ha», «Guns N’ Roses» = «Guns N' Roses», «Gus Gus» =
//      «GusGus», «V/Z» = «V&Z».
//  A3. Uma colectânea («Vários», «Various Artists»…, ou sem artista) não diz quem
//      é: conta o álbum, «álbum:» e a chave do álbum.
//  Um nome só de símbolos, que as regras deixariam vazio, fica como está, em
//  minúsculas e sem acentos.
//
// Os casos estão em testes/artistas.tsv. As procuras na loja e as ligações ao
// Música (ZPChaveDoNome, comparavel() do fonoteca.py) são de propósito mais
// largas: só trazem candidatas, que a duração ainda tem de confirmar.
static inline NSString *ZPChaveDoArtista(NSString *artista, NSString *album) {
    NSString *a = [[artista ?: @"" componentsSeparatedByString:@";"].firstObject
                   stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSString *k = ZPChaveComparavel(a);
    if ([@[@"", @"varios", @"various", @"variousartists", @"variosartistas"] containsObject:k]) {
        if (a.length && !k.length) return [a stringByFoldingWithOptions:NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch locale:nil];
        return [@"álbum:" stringByAppendingString:ZPChaveDoAlbum(album)];
    }
    return k;
}
