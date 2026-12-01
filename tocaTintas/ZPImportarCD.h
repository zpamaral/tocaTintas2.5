//
//  ZPImportarCD.h
//  tocaTintas
//
//  Reprodução ▸ Processar CD…: o CD inserido extraído pelo riporinador (nos
//  Resources) para uma pasta só sua em /var/tmp, e daí, pelo ZPProcessarCD
//  (ver ZPPosGravacao.h), aos FLAC em /var/tmp/<Artista>/<Álbum>, como as
//  gravações. Os nomes vêm do MusicBrainz; quando o disco tem mais de uma
//  edição, uma janela pequena mostra-as e espera pela escolha, enquanto a
//  extracção já vai correndo.
//

#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

@interface ZPImportarCD : NSWindowController

+ (instancetype)partilhado;

/// O primeiro volume montado com um .TOC.plist e alguma faixa de áudio.
+ (nullable NSURL *)volumeDoCD;

/// Uma extracção ou um processamento a decorrer.
@property (nonatomic, readonly) BOOL ocupado;

/// Começa com o disco deste volume; se já houver um a decorrer, só mostra a janela.
- (void)processarCD:(NSURL *)volume;

@end

NS_ASSUME_NONNULL_END
