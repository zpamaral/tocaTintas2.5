//
//  ZPPosGravacao.h
//  tocaTintas
//
//  O processamento automático de uma gravação, depois de fechada.
//

#import <Foundation/Foundation.h>

/// Do «Recording_….wav» e do rascunho da TOC ao lado dele («….toc.json») aos
/// FLAC de cada faixa, em <raiz>/<Artista do álbum>/<Álbum>/NN Título.flac (com
/// mais de um disco, em <Álbum>/CD01/, CD02/…, cada uma com um albumart_backup
/// que aponta para o do álbum), à espera de aprovação:
///
///   1. as rampas do Música junto aos silêncios digitais desfeitas, só quando
///      o ganho medido no próprio ficheiro põe todas as amostras de novo na
///      grelha (erro < 0,01 LSB);
///   2. as faixas cortadas pelas durações do catálogo da Apple (ao
///      milissegundo), em cadeia: a cadeia posta no sítio pelas posições do
///      Música guardadas na TOC e acertada à amostra pelo silêncio digital que
///      encoste a uma das fronteiras; uma pausa ou um encravamento a meio de
///      uma faixa deixa-a de fora e começa outra cadeia;
///   3. num álbum de 16 bits, as fronteiras acertadas à amostra pelo
///      AccurateRip, com o TOC dos CDs do mesmo grupo no MusicBrainz, quando
///      alguma faixa coincide com o CD;
///   4. FLAC de 16 ou 24 bits, conforme a grelha em que o álbum cai — bit-
///      exacto quando a gravação o é; as faixas de silêncio com ruído abaixo
///      de meio LSB não contam e arredondam-se;
///   5. etiquetas do catálogo da Apple e, quando a edição bate sem ambiguidade,
///      do MusicBrainz; a capa; o ReplayGain (BS.1770, referência −18 LUFS),
///      sem o de álbum quando a pasta já tinha faixas dele.
///
/// Faixas incompletas (a gravação começou depois do início ou parou antes do
/// fim) não saem, mas ficam no relatório, que vai para cada pasta de álbum
/// como «Processamento.txt», ou «Processamento (2).txt» se já lá houver um.
///
/// Síncrona e demorada (segundos por faixa): nunca no thread principal.
/// Devolve o relatório; em `pastas`, as pastas de álbum escritas.
NSString *ZPProcessarGravacaoAgora(NSURL *wav, NSURL *raiz, NSArray<NSURL *> **pastas);

/// O mesmo numa fila própria, em série, com a raiz /var/tmp. `concluido` é
/// chamado no thread principal.
void ZPProcessarGravacao(NSURL *wav, void (^concluido)(NSArray<NSURL *> *pastas, NSString *relatorio));

/// Um CD extraído pelo riporinador (faixaNN.wav em `pastaDosWAV`, e faixa00.wav
/// com a zona antes da faixa 1) aos FLAC de 16 bits em
/// <raiz>/<Artista do álbum>/<Álbum>/NN Título.flac (CD01, CD02… numa edição de
/// vários discos):
///
///   1. o desvio de leitura do leitor medido pelo AccurateRip, pelo TOC do
///      próprio disco, e as faixas corrigidas por ele; sem o disco na base, o
///      último medido neste leitor;
///   2. a verificação v1 e v2 de cada faixa;
///   3. etiquetas da edição do MusicBrainz escolhida (`edicao`, a resposta de
///      /ws/2/release/<id> com recordings, isrcs, labels, release-groups e
///      artist-credits), o género e a capa do catálogo da Apple (ou a capa do
///      Cover Art Archive), o CDDB e o ReplayGain;
///   4. a zona antes da faixa 1 como «00», se tiver som.
///
/// `disco`: «offsets» (os Start Block das faixas de áudio, com os 150),
/// «numeros», «leadout», «cddb», «discid», «suporte» (o disco na edição),
/// «leitor» (o modelo, para lembrar o desvio), «extraccao» (uma linha para o
/// relatório) e, se a extracção perdeu alguma coisa, «perda» (vai para o
/// resumo). Sem `edicao`, os nomes ficam por pôr; «edicaoSemResposta» diz qual
/// se escolheu, quando o MusicBrainz não a deu. O relatório vai para a pasta
/// do disco como «Processamento.txt». Síncrona: nunca no thread principal.
NSString *ZPProcessarCDAgora(NSURL *pastaDosWAV, NSDictionary *disco, NSDictionary *edicao, NSURL *raiz,
                             NSArray<NSURL *> **pastas);

/// O mesmo na fila das gravações, com a raiz /var/tmp. `concluido` é chamado no
/// thread principal.
void ZPProcessarCD(NSURL *pastaDosWAV, NSDictionary *disco, NSDictionary *edicao,
                   void (^concluido)(NSArray<NSURL *> *pastas, NSString *relatorio));

/// A verificação pelo AccurateRip e pelo CTDB de FLAC já feitos (a fonoteca):
/// os ficheiros agrupam-se pelo CDDB da etiqueta, um disco por grupo; o TOC
/// refaz-se pelas durações (ou pelo MusicBrainz), e cada faixa desliza até
/// ±2939 amostras, pela v1 e, sem ela, pela v2, e pelo CRC do CTDB, como no
/// ZPProcessarCD; o desvio é o que verificar mais faixas por uma ou pela outra.
/// As gravações do Música (APPLE_MUSICA) verificam-se pelos TOC dos CD do
/// grupo de edições do MusicBrainz, cada ficheiro como a faixa da sua posição,
/// sem desvio (o processamento já as cortou na fronteira do CD), e sem «❗».
/// Uma entrada por ficheiro: «md5» (o do áudio, como na base), «estado» (o do
/// AccurateRip: coincide, nao-coincide, silencio, sem-disco, sem-toc, sem-cddb,
/// nao-cd, fora-do-toc, ilegivel) e, se houver, «estadoCTDB» (coincide,
/// nao-coincide, silencio, sem-disco, e nao-cd ou sem-toc como o outro), «cddb», «toc», «faixa», «desvio», «v1»,
/// «v2», «ctdb». Em `resumos`, uma linha por disco (com «❗» à frente quando
/// umas faixas coincidem, por uma das bases, e outras com nenhuma). Com
/// `respondeu` a NO, o MusicBrainz, o AccurateRip ou o CTDB não responderam, e
/// esses discos não vêm no resultado. Síncrona e demorada: nunca no thread
/// principal.
NSArray<NSDictionary *> *ZPVerificarNoAccurateRip(NSArray<NSURL *> *flacs, NSArray<NSString *> **resumos, BOOL *respondeu);
