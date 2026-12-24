//
//  ZPLeitorEspacial.h
//  tocaTintas
//
//  Um AVAudioPlayer que toca pelo AVSampleBufferAudioRenderer, com a
//  espacialização do estéreo permitida. É o que faz o «Espacializar estéreo»
//  dos AirPods ficar disponível para o tocaTintas: só o AVPlayerItem e o
//  AVSampleBufferAudioRenderer têm allowedAudioSpatializationFormats, e o valor
//  por omissão para áudio só espacializa o multicanal. O AVAudioPlayer e a
//  AudioQueue não o têm (confirmado com um protótipo a 2026-11-06).
//
//  É subclasse do AVAudioPlayer de propósito: o ZPPrincipal continua a
//  falar com «um AVAudioPlayer» e só a criação muda. Substitui o que o
//  tocaTintas usa — play, pause, stop, isPlaying, currentTime (ler e escrever,
//  para o salto de silêncios) — e avisa o delegate no fim. A duração e o resto
//  vêm do próprio AVAudioPlayer, que lê o ficheiro mas nunca toca.
//
//  Usa-se só com a saída do sistema em Bluetooth (ZPSaidaEBluetooth), escolhido
//  no início de cada faixa. Nas outras saídas fica tudo como estava: a ponte
//  do CamillaDSP e o bit-perfect para o BlackHole não passam por aqui.
//

#import <AVFoundation/AVFoundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface ZPLeitorEspacial : AVAudioPlayer
@end

// A saída do sistema é Bluetooth (AirPods e afins)?
BOOL ZPSaidaEBluetooth(void);

// O tipo de ficheiro de uma extensão («mp3», «m4a»…), para o -initWithData:
// fileTypeHint:error: dos dois leitores; nil se não estiver na tabela. Sem ele,
// o AVAudioPlayer adivinha o formato pelos primeiros bytes, e um MP3 com lixo
// entre a etiqueta ID3 e o primeiro quadro não se reconhece (2026-12-24,
// Rabbit in the Moon: a passagem de faixa encravava).
AVFileType _Nullable ZPTipoDoFicheiroDeAudio(NSString *extensao);

// O AudioFile reconhece o formato destes bytes sem que se lhe diga o tipo? Um
// NÃO é um ficheiro que só toca graças ao tipo declarado (lixo depois da
// etiqueta, contentor torto): o tocaTintas avisa, com o roteiro que o arranja.
BOOL ZPFormatoReconheceSeSemTipo(NSData *dados);

NS_ASSUME_NONNULL_END
