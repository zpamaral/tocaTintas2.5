#!/usr/local/bin/python3.14
"""Fonoteca: um UUID por música, o mesmo quer toque de um ficheiro quer de um CD.

    fonoteca.py construir              cria CDs/.fonoteca.sqlite a partir da biblioteca
    fonoteca.py etiquetar [PASTA…]     grava FONOTECA_ID nos ficheiros (todos, ou só os das pastas)
    fonoteca.py importar               importa as contagens do tocaTintas
    fonoteca.py reconciliar PASTA TSV  alimenta a base com uma corrida do verificar_md5IV.sh
    fonoteca.py registar [PASTA…]      põe na base o que for novo ou tiver mudado de sítio, sem verificar
    fonoteca.py migrar                 prepara uma base antiga para as faixas do Música (cópia antes)
    fonoteca.py sincronizar-musica     liga as faixas do Música às músicas e regista o que ele contou
    fonoteca.py ouvir-musica PID TÍTULO ARTISTA ÁLBUM DISCO FAIXA DURAÇÃO
                                       conta uma faixa do catálogo que se ouviu (o tocaTintas, aos 5 s)
    fonoteca.py ligar-disco CDDB       funde as músicas que só o CD conhece nas versões locais (o tocaTintas)
    fonoteca.py consistencia           procura o que ficou entre duas contas (o tocaTintas, uma vez por dia)
    fonoteca.py historico-apple PASTA [--ja-aplicado BASE_ANTES] [--ensaio]
                                       guarda o histórico de audições de um pedido de dados à Apple

Só toca em ficheiros dentro de RAIZ. Os caminhos nunca são identificadores:
a base guarda-os apenas como «onde está agora».
"""
import sys, os, re, json, sqlite3, uuid, unicodedata, collections, hashlib, subprocess, time, difflib, calendar
import mutagen
from mutagen.flac import FLAC
from mutagen.mp4 import MP4, MP4FreeForm
from mutagen.id3 import TXXX

# FONOTECA_RAIZ: outra raiz. O tocaTintas passa-a ao registar (a sua pasta de
# músicas, onde está a base que ele usa); de resto, para ensaios.
RAIZ = os.environ.get('FONOTECA_RAIZ', '/Volumes/amaral/Documents/CDs')
BASE = os.path.join(RAIZ, '.fonoteca.sqlite')
MD5S = os.path.join(RAIZ, '.md5sum.txt')
CONTAGENS = os.path.expanduser('~/Library/Application Support/tocaTintas/contagens.json')
# Os programas externos pelo caminho inteiro: o tocaTintas corre isto com o PATH
# mínimo das aplicações, sem /usr/local/bin.
FFMPEG, FFPROBE = '/usr/local/bin/ffmpeg', '/usr/local/bin/ffprobe'
WVUNPACK, WV_HASHER2 = '/usr/local/bin/wvunpack', '/usr/local/bin/wv_hasher2'
# O script vive em /usr/local/bin (root:wheel) e não escreve ao lado de si: o
# que cresce (as cópias das etiquetas antes de cada gravação) fica com o estado
# do tocaTintas; os relatórios de uma vez vão para /var/tmp.
ESTADO = os.path.expanduser('~/Library/Application Support/tocaTintas')
COPIAS = os.path.join(ESTADO, 'etiquetas')
RASCUNHOS = '/var/tmp'
CHAVE_MP4 = '----:com.apple.iTunes:FONOTECA_ID'
CHAVE_ID3 = 'TXXX:FONOTECA_ID'
APEV2 = ('wv', 'ape')   # WavPack e Monkey's Audio: etiquetas APEv2 no fim do ficheiro

def nfc(s): return unicodedata.normalize('NFC', s)

# Os nomes entram na base sempre em NFC. O SQLite compara byte a byte, e o texto
# chega nas duas formas: o NSTask passa os argumentos decompostos, e o Música e
# as etiquetas trazem o que lá estiver. Misturadas, o tocaTintas não encontrava
# a contagem de uma faixa com acentos (a Zauberflöte do Östman, 2026-11-05).
def nfc_textos(d):
    for k in ('artista', 'album', 'titulo'):
        if isinstance(d.get(k), str): d[k] = nfc(d[k])
    return d
def agora(): return time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime())

def dentro_da_raiz(p):
    return os.path.realpath(p).startswith(os.path.realpath(RAIZ) + os.sep)

def numero(v):
    try: return int(str(v).strip().split('/')[0])
    except Exception: return 0

def formato(p): return p.rsplit('.', 1)[-1].lower()

# O formato que fica na base: a extensão, menos no MP4, onde a extensão (.m4a)
# não diz se é AAC ou ALAC; aí vai o codec.
def formato_audio(p, f=None):
    ext = formato(p)
    if ext != 'm4a': return ext
    try: codec = (f or mutagen.File(p)).info.codec
    except Exception: return ext
    return 'alac' if codec == 'alac' else 'aac' if codec.startswith('mp4a') else ext

# --- Etiquetas -------------------------------------------------------------

def ler_id(t, ext):
    if t is None: return None
    if ext == 'flac': return (t.get('FONOTECA_ID') or [None])[0]
    if ext == 'm4a': return bytes(t[CHAVE_MP4][0]).decode() if CHAVE_MP4 in t else None
    if ext in APEV2: return texto_apev2(t, 'FONOTECA_ID')
    return str(t[CHAVE_ID3].text[0]) if CHAVE_ID3 in t else None

# Um valor de texto APEv2 (as chaves não distinguem maiúsculas); com vários
# valores, separados por \0, fica o primeiro.
def texto_apev2(t, k):
    v = t.get(k)
    return str(v).split('\0')[0] if v is not None and getattr(v, 'kind', 0) == 0 else None

def etiquetas(p):
    f = mutagen.File(p)
    ext = formato(p)
    r = dict(artista=None, album=None, titulo=None, disco=0, faixa=0, cddb=None, toc=None,
             mb_grav=None, mb_lanc=None, duracao=getattr(f.info, 'length', None), id=None, apple_musica=None)
    t = f.tags
    if t is None: return r
    r['id'] = ler_id(t, ext)
    if ext == 'flac':
        g = lambda k: (t.get(k) or [None])[0]
        r.update(artista=g('ARTIST'), album=g('ALBUM'), titulo=g('TITLE'),
                 disco=numero(g('DISCNUMBER')), faixa=numero(g('TRACKNUMBER')),
                 cddb=g('CDDB'), mb_grav=g('MUSICBRAINZ_TRACKID'), mb_lanc=g('MUSICBRAINZ_ALBUMID'),
                 apple_musica=g('APPLE_MUSICA'))
    elif ext == 'm4a':
        g = lambda k: (t.get(k) or [None])[0]
        ff = lambda k: (bytes(t[k][0]).decode('utf-8', 'replace') if k in t else None)
        r.update(artista=g('\xa9ART'), album=g('\xa9alb'), titulo=g('\xa9nam'),
                 disco=(t.get('disk') or [(0, 0)])[0][0], faixa=(t.get('trkn') or [(0, 0)])[0][0],
                 mb_grav=ff('----:com.apple.iTunes:MusicBrainz Track Id'),
                 mb_lanc=ff('----:com.apple.iTunes:MusicBrainz Album Id'))
        c1 = ff('----:com.apple.iTunes:iTunes_CDDB_1')
        if c1:  # «discid+leadout+n+off1+…+offn»
            ps = c1.split('+')
            r['cddb'] = ps[0]
            if len(ps) >= 3 and ps[2].isdigit() and len(ps) >= 3 + int(ps[2]):
                n = int(ps[2]); r['toc'] = ' '.join(ps[3:3 + n] + [ps[1]])
    elif ext in APEV2:
        g = lambda k: texto_apev2(t, k)
        r.update(artista=g('Artist'), album=g('Album'), titulo=g('Title'),
                 disco=numero(g('Disc')), faixa=numero(g('Track')),
                 cddb=g('CDDB'), mb_grav=g('MUSICBRAINZ_TRACKID'), mb_lanc=g('MUSICBRAINZ_ALBUMID'))
    else:  # mp3, aiff: ID3
        g = lambda k: (str(t[k].text[0]) if k in t else None)
        r.update(artista=g('TPE1'), album=g('TALB'), titulo=g('TIT2'),
                 disco=numero(g('TPOS')), faixa=numero(g('TRCK')),
                 mb_lanc=g('TXXX:MusicBrainz Album Id'))
        if 'UFID:http://musicbrainz.org' in t: r['mb_grav'] = t['UFID:http://musicbrainz.org'].data.decode()
    if r['cddb']: r['cddb'] = r['cddb'].strip().lower()
    return nfc_textos(r)

def copia_das_etiquetas(f):
    """As etiquetas em texto, sem imagens, para a cópia de segurança."""
    out = {}
    for k, v in (f.tags or {}).items():
        k = str(k)
        if k.startswith(('APIC', 'covr', 'METADATA_BLOCK_PICTURE')): continue
        if getattr(v, 'kind', 0) != 0: continue   # APEv2 binário (capa) ou ligação
        if hasattr(v, 'kind'): v = str(v).split('\0')
        vals = v if isinstance(v, list) else getattr(v, 'text', [v])
        out[k] = [x.decode('utf-8', 'replace') if isinstance(x, (bytes, bytearray)) else str(x) for x in vals]
    return out

# --- Verificação do áudio ----------------------------------------------------

def md5_frames_flac(p):
    """md5 dos bytes depois dos blocos de metadados: as frames, tal como estão."""
    h = hashlib.md5()
    with open(p, 'rb') as f:
        if f.read(4) != b'fLaC': raise ValueError('não é FLAC')
        while True:
            cab = f.read(4)
            ultimo, tam = cab[0] & 0x80, int.from_bytes(cab[1:4], 'big')
            f.seek(tam, 1)
            if ultimo: break
        while b := f.read(1 << 20): h.update(b)
    return h.hexdigest()

def md5_ffmpeg(p):
    # O mesmo que o verificar_md5IV.sh: os pacotes de áudio, sem descodificar.
    # No APE não serve: o último pacote vai até ao fim do ficheiro e leva as
    # etiquetas APEv2; aí conta o PCM descodificado.
    if formato(p) == 'ape': return md5_pcm(p)
    r = subprocess.run([FFMPEG, '-v', 'error', '-i', p, '-map', '0:a:0', '-c', 'copy', '-f', 'md5', '-'],
                       capture_output=True, text=True, stdin=subprocess.DEVNULL)
    return r.stdout.strip().removeprefix('MD5=') or None

def md5_pcm(p):
    """md5 do PCM descodificado, inteiro e little-endian na resolução do original:
    o mesmo número que o FLAC e o WavPack guardam. Sem o -c:a, o ffmpeg passava
    tudo a 16 bits."""
    r = subprocess.run([FFPROBE, '-v', 'error', '-select_streams', 'a:0', '-show_entries',
                        'stream=bits_per_raw_sample', '-of', 'csv=p=0', p], capture_output=True, text=True)
    bits = r.stdout.strip().split(',')[0]
    codec = {'8': 'pcm_u8', '24': 'pcm_s24le', '32': 'pcm_s32le'}.get(bits, 'pcm_s16le')
    r = subprocess.run([FFMPEG, '-v', 'error', '-i', p, '-map', '0:a:0', '-c:a', codec, '-f', 'md5', '-'],
                       capture_output=True, text=True, stdin=subprocess.DEVNULL)
    return r.stdout.strip().removeprefix('MD5=') or None

# --- Normalização das chaves do tocaTintas ------------------------------------

TROCAS = {'’': "'", '‘': "'", '“': '"', '”': '"', '«': '"', '»': '"', '…': '...', '–': '-', '—': '-'}
def normalizar(s):
    """Réplica de ZPNormalizarParaChave. NFD e não NFKD: o NSWidthInsensitiveSearch
    só dobra larguras (ＡＢ → AB), não troca «º» por «o»."""
    if not s: return ''
    s = unicodedata.normalize('NFD', s)
    s = ''.join(chr(ord(c) - 0xFEE0) if 0xFF01 <= ord(c) <= 0xFF5E else c
                for c in s if not unicodedata.combining(c)).casefold()
    s = unicodedata.normalize('NFC', s)
    for a, b in TROCAS.items(): s = s.replace(a, b)
    return ' '.join(s.split())

# Para comparar (as ligações), não para as chaves: fora do normalizar, que tem
# de continuar igual ao ZPNormalizarParaChave (as chaves do contagens.json).
# Só o que não muda o sentido de um título (ensaiado em 2026-11-01: 186
# ligações novas, todas certas):
# - hífens tipográficos («A‐Punk», «Sci‐fi Lullabies», U+2010) e o simples;
# - o acento agudo, a plica e o modificador como apóstrofo («Gray Isn´t
#   Black»), as aspas baixas alemãs, o ponto médio («The Man·Machine»);
# - œ e æ por extenso; [ ] e { } como ( ); «N°», «Nº», «No.» como «no»;
# - «&» como «and» («Pride & Joy»);
# - sem apóstrofos, aspas, vírgulas nem pontuação final («How Soon Is Now?»,
#   «Ain’t Misbehavin’», «Lover, Come Back to Me»), nem espaços à volta da
#   barra («Weird Fishes/Arpeggi»).
TROCAS_DE_COMPARAR = str.maketrans({'\u2010': '-', '\u2011': '-', '\u2012': '-', '\u2212': '-',
                                    '´': "'", '′': "'", 'ʼ': "'", '`': "'", '„': '"', '‚': "'",
                                    '·': ' ', '・': ' ', 'œ': 'oe', 'æ': 'ae',
                                    '[': '(', ']': ')', '{': '(', '}': ')'})
def comparavel(s):
    s = normalizar(s).translate(TROCAS_DE_COMPARAR)
    s = re.sub(r'\bn\s*[°º]\s*|\bno\.\s*', 'no ', s)
    s = re.sub(r'\s*&\s*', ' and ', s)
    s = re.sub(r"['\",!?.]", '', s)
    s = re.sub(r'\s*/\s*', '/', s)
    return ' '.join(s.split())

def chave_musica(e):
    a, b, t = normalizar(e['artista']), normalizar(e['album']), normalizar(e['titulo'])
    if not t or (not a and not b): return None
    d, f = e['disco'], e['faixa']
    n = '' if f <= 0 else (f'{d}.{f}' if d > 1 else f'{f}')
    return f'musica:{a}|{b}|{n}|{t}'

def ligar_disco(db, e, mid):
    """Regista o disco (CDDB, TOC) e a ponte faixa → música, se ainda não houver."""
    # Num SQLite, NULL não colide no UNIQUE: procura-se antes de inserir.
    r = db.execute('SELECT id, toc FROM discos WHERE cddb=?', (e['cddb'],)).fetchone()
    if r is None:
        did = db.execute('INSERT INTO discos (cddb,toc,faixas) VALUES (?,?,?)',
                         (e['cddb'], e['toc'], int(e['cddb'][-2:], 16))).lastrowid
    else:
        did = r[0]
        if e['toc'] and not r[1]: db.execute('UPDATE discos SET toc=? WHERE id=?', (e['toc'], did))
    db.execute('INSERT OR IGNORE INTO faixas_cd VALUES (?,?,?)', (did, e['faixa'], mid))

def musica_do_disco(db, e):
    if not (e['cddb'] and e['faixa']): return None
    r = db.execute('SELECT musica FROM faixas_cd JOIN discos ON discos.id=disco WHERE cddb=? AND faixa=?',
                   (e['cddb'], e['faixa'])).fetchone()
    return r[0] if r else None

def nova_musica(db, mid, e):
    db.execute('INSERT OR IGNORE INTO musicas (id,titulo,artista,album,disco,faixa,duracao,mb_gravacao,mb_lancamento)'
               ' VALUES (?,?,?,?,?,?,?,?,?)',
               (mid, e['titulo'], e['artista'], e['album'], e['disco'] or 1, e['faixa'],
                e['duracao'], e['mb_grav'], e['mb_lanc']))
    # Uma música que até aqui só se conhecia do CD (sem nenhum ficheiro ainda)
    # fica com o que o primeiro ficheiro diz: as etiquetas foram revistas à mão
    # contra a capa, os nomes do CD vieram do MusicBrainz ou do gnudb tal como
    # lá estão. O que o ficheiro não tiver fica como estava. Com ficheiros, só
    # se preenche o que falta.
    if db.execute('SELECT 1 FROM ficheiros WHERE musica=?', (mid,)).fetchone():
        db.execute('UPDATE musicas SET titulo=COALESCE(titulo,?), artista=COALESCE(artista,?), album=COALESCE(album,?),'
                   ' faixa=COALESCE(faixa,?), duracao=COALESCE(duracao,?), mb_gravacao=COALESCE(mb_gravacao,?),'
                   ' mb_lancamento=COALESCE(mb_lancamento,?) WHERE id=?',
                   (e['titulo'], e['artista'], e['album'], e['faixa'], e['duracao'], e['mb_grav'], e['mb_lanc'], mid))
    else:
        db.execute('UPDATE musicas SET titulo=COALESCE(?,titulo), artista=COALESCE(?,artista), album=COALESCE(?,album),'
                   ' disco=COALESCE(?,disco), faixa=COALESCE(?,faixa), duracao=COALESCE(?,duracao),'
                   ' mb_gravacao=COALESCE(?,mb_gravacao), mb_lancamento=COALESCE(?,mb_lancamento) WHERE id=?',
                   (e['titulo'] or None, e['artista'] or None, e['album'] or None, e['disco'] or None, e['faixa'] or None,
                    e['duracao'], e['mb_grav'] or None, e['mb_lanc'] or None, mid))

# --- construir ---------------------------------------------------------------

# O esquema da base (era o esquema.sql do projecto).
ESQUEMA = '''-- Fonoteca: a identidade de cada música é um UUID. Os caminhos nunca são
-- chave nem referência: só dizem onde um ficheiro está agora.

PRAGMA foreign_keys = ON;
PRAGMA journal_mode = WAL;

-- Uma linha por música (por gravação de uma faixa de um disco).
-- O id é o mesmo que vai na etiqueta FONOTECA_ID dos ficheiros.
CREATE TABLE musicas (
    id              TEXT PRIMARY KEY,           -- UUID v4, minúsculas
    titulo          TEXT,
    artista         TEXT,
    album           TEXT,
    disco           INTEGER,                    -- DISCNUMBER (1 se não houver)
    faixa           INTEGER,                    -- TRACKNUMBER
    duracao         REAL,                       -- segundos
    mb_gravacao     TEXT,                       -- MUSICBRAINZ_TRACKID (referência)
    mb_lancamento   TEXT,                       -- MUSICBRAINZ_ALBUMID (referência)
    criada_em       TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ','now'))
);

-- Os ficheiros que tocam uma música: o FLAC, o m4a convertido dele, a cópia
-- no E300E. O md5 é do áudio (metaflac --show-md5sum / ffmpeg -f md5) e é o
-- que permite reencontrar um ficheiro que mudou de sítio.
CREATE TABLE ficheiros (
    id              INTEGER PRIMARY KEY,
    musica          TEXT NOT NULL REFERENCES musicas(id) ON DELETE CASCADE,
    md5_audio       TEXT NOT NULL,
    formato         TEXT NOT NULL,              -- flac, aac, alac, mp3, aiff… (no MP4, o codec)
    caminho         TEXT UNIQUE,                -- onde está agora (NFC); NULL se desaparecido
    visto_em        TEXT                        -- última vez que o caminho foi confirmado
);
CREATE INDEX ficheiros_md5 ON ficheiros(md5_audio);
CREATE INDEX ficheiros_musica ON ficheiros(musica);

-- Os discos físicos. O CDDB vem da etiqueta CDDB (ou iTunes_CDDB_1) e é o
-- que o tocaTintas calcula ao montar um CD. O TOC (offsets em frames,
-- separados por espaços, com o lead‑out no fim) desempata colisões de CDDB
-- e permite calcular o disc ID do MusicBrainz.
CREATE TABLE discos (
    id              INTEGER PRIMARY KEY,
    cddb            TEXT NOT NULL,              -- 8 dígitos hex, minúsculas
    toc             TEXT,                       -- quando se souber
    mb_discid       TEXT,                       -- quando se souber
    faixas          INTEGER NOT NULL,           -- nº de faixas áudio
    UNIQUE (cddb, toc)
);
CREATE INDEX discos_cddb ON discos(cddb);

-- A ponte CD → música: a faixa n do disco d é a música m.
CREATE TABLE faixas_cd (
    disco           INTEGER NOT NULL REFERENCES discos(id) ON DELETE CASCADE,
    faixa           INTEGER NOT NULL,
    musica          TEXT NOT NULL REFERENCES musicas(id) ON DELETE CASCADE,
    PRIMARY KEY (disco, faixa)
);
CREATE INDEX faixas_cd_musica ON faixas_cd(musica);

{MUSICA}
{AUDICOES}
-- As contagens do contagens.json não têm datas: ficam à parte, somadas na vista.
CREATE TABLE contagens_importadas (
    musica          TEXT PRIMARY KEY REFERENCES musicas(id) ON DELETE CASCADE,
    n               INTEGER NOT NULL
);

-- As vistas.
{VISTAS}'''

# As partes que o migrar também cria numa base antiga.
MUSICA = '''
-- As faixas da biblioteca do Música (os ficheiros do antigo iTunes e as do
-- catálogo, em streaming), pelo persistent ID, que não muda. É a ponte Música →
-- música, como a faixas_cd o é para os CDs. Uma faixa do Música conta pela regra
-- do próprio Música (só quando toca até ao fim): a contagem_inicial é a que ele
-- tinha quando a faixa entrou aqui, e cada aumento depois disso é uma linha em
-- audicoes. Pendente é uma faixa com candidatas mas nenhuma certa: espera que se
-- escolha no tocaTintas, e entretanto não conta nem avança a contagem_vista.
CREATE TABLE faixas_musica (
    pid             TEXT PRIMARY KEY,           -- persistent ID do Música (16 hex)
    musica          TEXT REFERENCES musicas(id) ON DELETE SET NULL,   -- NULL só se pendente
    estado          TEXT NOT NULL CHECK (estado IN ('automatica', 'escolhida', 'propria', 'pendente')),
    criterio        TEXT,                       -- como se ligou (ou porque ficou pendente)
    tipo            TEXT NOT NULL,              -- ficheiro (do iTunes), streaming ou catalogo
    artista         TEXT,                       -- o que o Música mostra
    album           TEXT,
    disco           INTEGER,
    faixa           INTEGER,
    titulo          TEXT,
    duracao         REAL,
    contagem_inicial INTEGER NOT NULL DEFAULT 0,
    ultima_inicial  TEXT,                       -- a «played date» de então, ISO 8601 UTC
    contagem_vista  INTEGER NOT NULL DEFAULT 0, -- a última que o Música mostrou e já está contada
    vista_em        TEXT
);
CREATE INDEX faixas_musica_musica ON faixas_musica(musica);
CREATE INDEX faixas_musica_estado ON faixas_musica(estado);

-- As músicas por onde uma faixa pendente pode ir, pela ordem de preferência.
CREATE TABLE candidatas_musica (
    pid             TEXT NOT NULL REFERENCES faixas_musica(pid) ON DELETE CASCADE,
    musica          TEXT NOT NULL REFERENCES musicas(id) ON DELETE CASCADE,
    ordem           INTEGER NOT NULL,
    criterio        TEXT NOT NULL,
    dif_duracao     REAL,                       -- segundos, local − Música
    PRIMARY KEY (pid, musica)
);
'''

AUDICOES = '''
-- Cada audição, com data e origem. As do Música dizem de que faixa vieram.
CREATE TABLE audicoes (
    id              INTEGER PRIMARY KEY,
    musica          TEXT NOT NULL REFERENCES musicas(id) ON DELETE CASCADE,
    quando          TEXT NOT NULL,              -- ISO 8601 UTC
    origem          TEXT NOT NULL CHECK (origem IN ('ficheiro', 'cd', 'musica')),
    ficheiro        INTEGER REFERENCES ficheiros(id) ON DELETE SET NULL,
    disco           INTEGER REFERENCES discos(id) ON DELETE SET NULL,
    faixa_musica    TEXT REFERENCES faixas_musica(pid) ON DELETE SET NULL
);
CREATE INDEX audicoes_musica ON audicoes(musica);
-- Os ficheiros com a contagem: n_musica é a da música (a que o tocaTintas
-- mostra, somando todas as cópias e as contagens importadas); n_ficheiro só as
-- audições registadas desta cópia.
CREATE INDEX audicoes_ficheiro ON audicoes(ficheiro);
'''

VISTAS = '''
-- A contagem de cada música: as importadas, as que o Música tinha quando as
-- suas faixas entraram, e as audições.
CREATE VIEW contagens AS
SELECT m.id AS musica,
       COALESCE(ci.n, 0)
       + COALESCE((SELECT SUM(fm.contagem_inicial) FROM faixas_musica fm WHERE fm.musica = m.id), 0)
       + (SELECT COUNT(*) FROM audicoes a WHERE a.musica = m.id) AS n,
       NULLIF(MAX(COALESCE((SELECT MAX(quando) FROM audicoes a WHERE a.musica = m.id), ''),
                  COALESCE((SELECT MAX(ultima_inicial) FROM faixas_musica fm WHERE fm.musica = m.id), '')), '') AS ultima
FROM musicas m LEFT JOIN contagens_importadas ci ON ci.musica = m.id;

CREATE VIEW ficheiros_contagens AS
SELECT f.id, f.caminho, f.formato, f.musica,
       c.n                        AS n_musica,
       (SELECT COUNT(*) FROM audicoes a
         WHERE a.ficheiro = f.id) AS n_ficheiro,
       c.ultima
FROM ficheiros f
JOIN contagens c ON c.musica = f.musica;

-- A fonoteca de relance: uma linha por música, sem repetições. Os ficheiros e
-- os CDs ficam agregados: quantas cópias, em que formatos, um caminho (o FLAC
-- primeiro) e os CDs onde está, como cddb:faixa.
CREATE VIEW fonoteca AS
SELECT m.id,
       m.artista, m.album, m.disco, m.faixa, m.titulo,
       m.duracao,
       c.n            AS audicoes,
       c.ultima,
       (SELECT COUNT(*) FROM ficheiros f WHERE f.musica = m.id AND f.caminho IS NOT NULL) AS n_ficheiros,
       (SELECT group_concat(formato, '+') FROM (SELECT DISTINCT f.formato FROM ficheiros f
         WHERE f.musica = m.id AND f.caminho IS NOT NULL ORDER BY f.formato)) AS formatos,
       (SELECT f.caminho FROM ficheiros f WHERE f.musica = m.id AND f.caminho IS NOT NULL
         ORDER BY f.formato <> 'flac', f.caminho LIMIT 1) AS caminho,
       (SELECT group_concat(d.cddb || ':' || fc.faixa, ' ') FROM faixas_cd fc JOIN discos d ON d.id = fc.disco
         WHERE fc.musica = m.id) AS cds,
       m.mb_gravacao, m.mb_lancamento
FROM musicas m JOIN contagens c ON c.musica = m.id;

-- As audições à hora local, só para consulta: a tabela guarda UTC, esta vista
-- converte na leitura para a hora a que a música de facto tocou (WET/WEST).
-- Ao lado, o que tocou, quantas vezes a música já tocou ao todo (a mesma
-- contagem que o tocaTintas mostra) e o formato do que tocou: o do ficheiro,
-- «cd» ou «música». A mais recente primeiro.
-- «vezes»: quantas a música tinha depois desta audição (o total de agora menos
-- as audições que vieram depois), não o total de agora em todas as linhas.
CREATE VIEW audicoes_locais AS
SELECT datetime(a.quando, 'localtime') AS quando,
       m.artista, m.album, m.titulo,
       c.n - COALESCE(COUNT(*) OVER (PARTITION BY a.musica ORDER BY a.quando DESC, a.id DESC
                                     ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING), 0) AS vezes,
       CASE a.origem WHEN 'cd' THEN 'cd' WHEN 'musica' THEN 'música' ELSE COALESCE(f.formato, '?') END AS formato
FROM audicoes a
JOIN musicas m ON m.id = a.musica
JOIN contagens c ON c.musica = a.musica
LEFT JOIN ficheiros f ON f.id = a.ficheiro
ORDER BY a.quando DESC;
'''

# O histórico de audições do pedido de dados à Apple («Apple Music - Play
# History Daily Tracks.csv»), guardado tal como vem, uma linha por faixa, dia,
# motivo do fim e origem. Não conta por si: as audições de uma faixa passam para
# a música dela (em contagens_importadas) quando ela se liga a uma, pela regra
# do máximo (ver aplicar_historico). Assim as faixas que ainda não estão na
# fonoteca esperam por ela, e o ZIP da Apple deixa de ser preciso. Os CREATE
# têm IF NOT EXISTS: o «historico-apple» cria-as numa base que não as tenha.
HISTORICO = '''
CREATE TABLE IF NOT EXISTS historico_apple (
    exportacao      TEXT NOT NULL,              -- o último dia do pedido (AAAA-MM-DD); só conta o mais recente
    faixa           TEXT NOT NULL,              -- Track Identifier da Apple
    referencia      TEXT,                       -- Track Reference
    pais            TEXT,
    tipo            TEXT,                       -- Media type: AUDIO, VIDEO, N/A
    dia             TEXT NOT NULL,              -- AAAA-MM-DD
    horas           TEXT,
    ms              INTEGER,                    -- Play Duration Milliseconds
    fim             TEXT NOT NULL,              -- End Reason Type: só NATURAL_END_OF_TRACK conta, como no Música
    fonte           TEXT,                       -- Source Type
    n               INTEGER NOT NULL,           -- Play Count
    saltos          INTEGER,
    descricao       TEXT                        -- «Artista - Título»
);
CREATE INDEX IF NOT EXISTS historico_apple_faixa ON historico_apple(faixa);

-- Cada faixa do histórico e a música a que se ligou: pelo identificador da loja
-- (o mapa do catálogo), pela biblioteca do Música (os nomes que o pedido dá aos
-- identificadores dela) ou pelo nome, se houver uma só música com ele.
CREATE TABLE IF NOT EXISTS historico_apple_faixas (
    faixa           TEXT PRIMARY KEY,
    descricao       TEXT,
    artista         TEXT, titulo TEXT, album TEXT,   -- da biblioteca, se a faixa lá estava
    musica          TEXT REFERENCES musicas(id) ON DELETE SET NULL,
    via             TEXT,                       -- loja, biblioteca, nome
    ligada_em       TEXT
);
CREATE INDEX IF NOT EXISTS historico_apple_faixas_musica ON historico_apple_faixas(musica);

-- Quanto do histórico já está em contagens_importadas, por música: o que
-- impede de contar duas vezes.
CREATE TABLE IF NOT EXISTS historico_apple_aplicado (
    musica          TEXT PRIMARY KEY REFERENCES musicas(id) ON DELETE CASCADE,
    n               INTEGER NOT NULL
);
'''
ESQUEMA = ESQUEMA.replace('{MUSICA}', MUSICA).replace('{AUDICOES}', AUDICOES).replace('{VISTAS}', VISTAS) + HISTORICO


def construir():
    if os.path.exists(BASE): sys.exit(f'{BASE} já existe; não a substituo.')
    db = sqlite3.connect(BASE)
    db.executescript(ESQUEMA)
    linhas = [l.rstrip('\n').split(' ', 1) for l in open(MD5S) if ' ' in l]
    por_md5, por_cd = {}, {}
    est = collections.Counter()
    for md5, p in linhas:
        if not dentro_da_raiz(p): est['fora da raiz (ignorados)'] += 1; continue
        try: e = etiquetas(p)
        except Exception as x:
            print(f'erro a ler {p}: {x}', file=sys.stderr); est['erros de leitura'] += 1; continue
        disco_cd = (e['cddb'], e['faixa']) if e['cddb'] and e['faixa'] else None
        mid = e['id'] or por_md5.get(md5) or (por_cd.get(disco_cd) if disco_cd else None)
        if db.execute('SELECT 1 FROM musicas WHERE id=?', (mid,)).fetchone():
            est['ficheiros juntados a música existente'] += 1
        else:
            mid = mid or str(uuid.uuid4())
            nova_musica(db, mid, e)
        por_md5.setdefault(md5, mid)
        db.execute('INSERT INTO ficheiros (musica,md5_audio,formato,caminho,visto_em) VALUES (?,?,?,?,?)',
                   (mid, md5, formato_audio(p), nfc(p), agora()))
        if disco_cd:
            por_cd.setdefault(disco_cd, mid)
            ligar_disco(db, e, mid)
    db.commit()
    for q, rot in [('SELECT COUNT(*) FROM musicas', 'músicas'), ('SELECT COUNT(*) FROM ficheiros', 'ficheiros'),
                   ('SELECT COUNT(*) FROM discos', 'discos'), ('SELECT COUNT(*) FROM faixas_cd', 'faixas de CD')]:
        print(f'{rot}: {db.execute(q).fetchone()[0]}')
    for k, v in est.items(): print(f'{k}: {v}')

# --- etiquetar ---------------------------------------------------------------

def gravar_id(p, mid):
    ext = formato(p)
    if ext == 'flac':
        f = FLAC(p); f['FONOTECA_ID'] = mid; f.save()
    elif ext == 'm4a':
        f = MP4(p); f[CHAVE_MP4] = [MP4FreeForm(mid.encode())]; f.save()
    elif ext in APEV2:
        f = mutagen.File(p)
        if f.tags is None: f.add_tags()
        f.tags['FONOTECA_ID'] = mid; f.save()
    else:  # mp3, aiff: mantém a versão de ID3 que o ficheiro já tem
        f = mutagen.File(p)
        if f.tags is None: f.add_tags()
        versao = f.tags.version[1] if f.tags.version[1] in (3, 4) else 4
        f.tags.add(TXXX(encoding=3 if versao == 4 else 1, desc='FONOTECA_ID', text=mid))
        f.save(v2_version=versao)

def abrir_copia():
    os.makedirs(COPIAS, exist_ok=True)
    return open(os.path.join(COPIAS, f'etiquetas-{time.strftime("%Y%m%d-%H%M%S")}.jsonl'), 'a')

def gravar_verificado(p, mid, f, copia):
    """Grava o id depois de copiar as etiquetas; confirma que o áudio ficou
    igual e o id lá está. Devolve None, ou a descrição do problema. A data de
    modificação fica a que era: diz quando o ficheiro foi feito, e mudar
    etiquetas não a deve mexer (a de criação o mutagen não toca: escreve no
    mesmo ficheiro)."""
    ext = formato(p)
    copia.write(json.dumps({'caminho': p, 'etiquetas': copia_das_etiquetas(f)}, ensure_ascii=False) + '\n')
    copia.flush()
    antes = md5_frames_flac(p) if ext == 'flac' else md5_ffmpeg(p)
    st = os.stat(p)
    try:
        gravar_id(p, mid)
    except Exception as x:
        return f'erro a gravar: {x}'
    finally:
        os.utime(p, ns=(st.st_atime_ns, st.st_mtime_ns))
    depois = md5_frames_flac(p) if ext == 'flac' else md5_ffmpeg(p)
    if depois != antes: return f'ÁUDIO DIFERENTE ({antes} → {depois})'
    if ler_id(mutagen.File(p).tags, ext) != mid: return 'id não ficou gravado'
    return None

def etiquetar(pastas):
    db = sqlite3.connect(BASE)
    pastas = [nfc(os.path.realpath(x)) + os.sep for x in pastas]
    linhas = db.execute('SELECT f.id, f.caminho, f.md5_audio, f.musica FROM ficheiros f WHERE caminho IS NOT NULL ORDER BY caminho').fetchall()
    if pastas: linhas = [l for l in linhas if any(nfc(l[1]).startswith(x) for x in pastas)]
    copia = abrir_copia()
    est = collections.Counter(); problemas = []
    for i, (fid, p, md5, mid) in enumerate(linhas, 1):
        if not dentro_da_raiz(p): est['fora da raiz'] += 1; continue
        if not os.path.exists(p): problemas.append(('não existe', p)); continue
        ext = formato(p)
        f = mutagen.File(p)
        atual = ler_id(f.tags, ext)
        if atual == mid: est['já tinha o id'] += 1; continue
        if atual: problemas.append((f'tem outro id {atual}', p)); continue
        erro = gravar_verificado(p, mid, f, copia)
        if erro: problemas.append((erro, p)); continue
        db.execute('UPDATE ficheiros SET visto_em=? WHERE id=?', (agora(), fid))
        est['gravados'] += 1
        if i % 200 == 0:
            db.commit(); copia.flush()
            print(f'{i}/{len(linhas)} …', file=sys.stderr, flush=True)
    db.commit(); copia.close()
    print(f'ficheiros considerados: {len(linhas)}')
    for k, v in est.items(): print(f'{k}: {v}')
    print(f'problemas: {len(problemas)}')
    for m, p in problemas: print(f'  {m}: {p}')

# --- Ficheiros que a base ainda não conhece pelo caminho ------------------------
#
# Comum ao reconciliar (no fim de cada verificar) e ao registar (sozinho, logo
# a seguir a juntar um álbum): a base não precisa de esperar pelo verificar
# para saber onde estão os ficheiros.

class Corrida:
    """O que uma passagem vai juntando: contagens, problemas, a cópia das etiquetas."""
    def __init__(self, db):
        self.db = db; self.est = collections.Counter(); self.problemas = []; self.copia = None
    def fechar(self):
        if self.copia: self.copia.close()
        print()
        print('🗄️  Base da fonoteca:')
        if not self.est and not self.problemas: print('    sem alterações')
        for k, v in self.est.items(): print(f'    {k}: {v}')
        for m, p in self.problemas: print(f'    ❗ {m}: {p}')
        return 1 if self.problemas else 0

def acolher(c, md5, p, vistos):
    """Um ficheiro com um caminho que a base não tem: mudou de sítio, ou é novo."""
    db = c.db
    try:
        f = mutagen.File(p); e = etiquetas(p)
    except Exception as x:
        c.problemas.append((f'não consegui ler as etiquetas: {x}', p)); return
    # 1. Mudou de sítio: o mesmo áudio, numa linha cujo caminho já não existe.
    cand = [r for r in db.execute('SELECT id, musica, caminho FROM ficheiros WHERE md5_audio=?', (md5,))
            if r[2] is None or (r[2] not in vistos and not os.path.exists(r[2]))]
    cand.sort(key=lambda r: r[1] != e['id'])
    if cand:
        fid, mid, antigo = cand[0]
        db.execute('UPDATE ficheiros SET caminho=?, visto_em=? WHERE id=?', (p, agora(), fid))
        print(f'🚚 Movido: \'{antigo}\' → \'{p}\'' if antigo else f'🔁 Reencontrado: \'{p}\'')
        c.est['movidos'] += 1
    else:
        # 2. Novo ficheiro. A música é a da etiqueta, ou a da faixa do disco
        #    (um CD tocado antes de ser ripado, ou outro formato da mesma
        #    faixa), ou uma nova.
        mid = e['id'] or musica_do_disco(db, e)
        origem = 'etiqueta' if e['id'] else 'disco' if mid else 'nova'
        mid = mid or str(uuid.uuid4())
        nova_musica(db, mid, e)
        if e['cddb'] and e['faixa']: ligar_disco(db, e, mid)
        db.execute('INSERT INTO ficheiros (musica,md5_audio,formato,caminho,visto_em) VALUES (?,?,?,?,?)',
                   (mid, md5, formato_audio(p, f), p, agora()))
        print({'etiqueta': f'🆔 Novo, com FONOTECA_ID já gravado: \'{p}\'',
               'disco': f'💿 Novo, ligado a uma faixa de CD já conhecida: \'{p}\'',
               'nova': f'🆔 Música nova: \'{p}\''}[origem])
        c.est[f'novos ({origem})'] += 1
    # O ficheiro fica com o id da sua música.
    mid = db.execute('SELECT musica FROM ficheiros WHERE caminho=?', (p,)).fetchone()[0]
    if e['id'] != mid:
        if e['id']:
            c.problemas.append((f'a etiqueta diz {e["id"]} mas a base diz {mid}', p))
        else:
            c.copia = c.copia or abrir_copia()
            erro = gravar_verificado(p, mid, f, c.copia)
            if erro: c.problemas.append((erro, p))
            else: c.est['FONOTECA_ID gravados'] += 1
    if e['apple_musica']: ligar_gravacao(c, mid, e['apple_musica'], p)

# Uma faixa gravada do Música pelo tocaTintas leva na etiqueta APPLE_MUSICA como o
# Música a mostrava (artista, álbum, disco, faixa, título e duração, em JSON). Os
# nomes que o ficheiro recebe vêm do MusicBrainz ou do catálogo da Apple e podem
# ser outros: o «ОМ» do Grünberg (2026-11-08) ficou com os títulos em inglês da
# loja americana, e as audições pelo catálogo, em cirílico, não se juntaram à
# gravação. Pela etiqueta, a faixa do Música liga-se à música do ficheiro sem
# comparar nomes. A chave é a do ouvir-musica (o persistent ID das faixas do
# catálogo muda de cada vez que tocam).
def descricao_da_gravacao(texto):
    """A faixa do Música de uma etiqueta APPLE_MUSICA, normalizada como o
    ouvir-musica a normaliza, ou None."""
    try: d = json.loads(texto)
    except Exception: return None
    if not isinstance(d, dict) or not d.get('titulo'): return None
    try: duracao = float(d.get('duracao') or 0)
    except Exception: duracao = 0.0
    return nfc_textos(dict(titulo=str(d['titulo']), artista=str(d.get('artista') or ''), album=str(d.get('album') or ''),
                           disco=numero(d.get('disco')) or 1, faixa=numero(d.get('faixa')) or 0, duracao=duracao))

def ligar_gravacao(c, mid, texto, p):
    """Liga à música `mid` a faixa do Música de onde o ficheiro foi gravado: cria
    a linha, se ainda não se ouviu pelo catálogo; funde nela a música própria
    que as audições pelo catálogo criaram; ou liga-a, se estava pendente."""
    f = descricao_da_gravacao(texto)
    if not f:
        c.problemas.append(('a etiqueta APPLE_MUSICA não se lê', p)); return
    db, chave = c.db, chave_do_catalogo(f)
    r = db.execute('SELECT musica, estado, criterio FROM faixas_musica WHERE pid=?', (chave,)).fetchone()
    if r and r[0] == mid and r[2] == 'gravação': return
    if r and r[0] and r[0] != mid:
        if db.execute('SELECT 1 FROM ficheiros WHERE musica=? AND caminho IS NOT NULL', (r[0],)).fetchone():
            c.problemas.append((f'a faixa do Música já está ligada a outra música com ficheiro ({r[0]})', p)); return
        fundir_propria(db, r[0], mid)
        c.est['audições do catálogo passadas para a gravação'] += 1
    if r:
        db.execute('DELETE FROM candidatas_musica WHERE pid=?', (chave,))
        db.execute("UPDATE faixas_musica SET musica=?, estado='automatica', criterio='gravação' WHERE pid=?", (mid, chave))
    else:
        db.execute('INSERT INTO faixas_musica (pid,musica,estado,criterio,tipo,artista,album,disco,faixa,titulo,duracao,'
                   "contagem_inicial,contagem_vista,vista_em) VALUES (?,?,'automatica','gravação','catalogo',?,?,?,?,?,?,0,0,?)",
                   (chave, mid, f['artista'], f['album'], f['disco'], f['faixa'], f['titulo'], f['duracao'], agora()))
    c.est['faixas do Música ligadas pela gravação'] += 1

def da_gravacao(db, f):
    """A música de um ficheiro gravado desta faixa do Música (pela linha que o
    ligar_gravacao deixou), ou None. Na biblioteca o Música dá o número da
    faixa, no catálogo 0: tentam-se os dois."""
    for faixa in dict.fromkeys((numero(f.get('faixa')), 0)):
        g = nfc_textos(dict(f, disco=numero(f.get('disco')) or 1, faixa=faixa, duracao=float(f.get('duracao') or 0)))
        r = db.execute("SELECT musica FROM faixas_musica WHERE pid=? AND criterio='gravação' AND musica IS NOT NULL",
                       (chave_do_catalogo(g),)).fetchone()
        if r: return r[0]
    return None
    db.commit()

def marcar_em_falta(c, pastas, vistos):
    """Estavam nestas pastas e não apareceram. A música e as contagens ficam;
    só o caminho deixa de valer."""
    prefixos = tuple(nfc(os.path.realpath(x)).rstrip(os.sep) + os.sep for x in pastas)
    nas_pastas = [(fid, p) for fid, p in c.db.execute('SELECT id, caminho FROM ficheiros WHERE caminho IS NOT NULL')
                  if p.startswith(prefixos)]
    em_falta = [(fid, p) for fid, p in nas_pastas if p not in vistos]
    # Travão: um volume que não se deixou ler (a 28-10-2026 a base perdeu assim
    # os 19462 caminhos) parece-se com tudo apagado. Sem nenhum ficheiro visto,
    # ou com mais de 100 e mais de 10 % em falta, não se marca nada; para um
    # apagamento grande a sério, FONOTECA_ACEITAR_FALTAS=1.
    visto_algum = any(p.startswith(prefixos) for p in vistos)
    if em_falta and (not visto_algum or len(em_falta) > max(100, len(nas_pastas) // 10)) \
            and os.environ.get('FONOTECA_ACEITAR_FALTAS') != '1':
        print(f'⛔ {len(em_falta)} de {len(nas_pastas)} ficheiros da base não apareceram em {", ".join(pastas)}.'
              ' Parece um volume que não se deixou ler, não ficheiros apagados: nenhum caminho foi marcado em falta.')
        print('   Se foram mesmo apagados, repete com FONOTECA_ACEITAR_FALTAS=1.')
        c.problemas.append((f'{len(em_falta)} em falta, por confirmar', ', '.join(pastas)))
        return
    for fid, p in em_falta:
        c.db.execute('UPDATE ficheiros SET caminho=NULL WHERE id=?', (fid,))
        print(f'🗑️ Em falta: \'{p}\' (a música continua na base)')
        c.est['em falta'] += 1
    c.db.commit()

def ligar_audicoes(c):
    """As audições que o tocaTintas registou sem ficheiro (tocadas antes de o
    ficheiro estar na base, ou com o caminho que a base tinha por outro): uma
    música com um só ficheiro, são dele."""
    n = c.db.execute("UPDATE audicoes SET ficheiro=(SELECT f.id FROM ficheiros f WHERE f.musica=audicoes.musica"
                     " AND f.caminho IS NOT NULL) WHERE origem='ficheiro' AND ficheiro IS NULL"
                     " AND (SELECT COUNT(*) FROM ficheiros f WHERE f.musica=audicoes.musica AND f.caminho IS NOT NULL)=1"
                     ).rowcount
    c.db.commit()
    if n: c.est['audições ligadas ao ficheiro'] += n

# --- reconciliar (chamado pelo verificar_md5IV.sh) -----------------------------

def reconciliar(pasta, tsv):
    """Alimenta a base com o resultado de uma corrida do verificar_md5IV.sh.
    Cada linha do tsv: estado<TAB>md5<TAB>caminho, com estado em ok, alterado,
    novo, corrompido, falha. Só os ficheiros dentro de RAIZ contam."""
    db = sqlite3.connect(BASE)
    db.execute('PRAGMA foreign_keys = ON')
    c = Corrida(db)
    vistos = set()
    linhas = []
    for l in open(tsv, encoding='utf-8'):
        estado, md5, p = l.rstrip('\n').split('\t', 2)
        p = nfc(os.path.abspath(p))   # na base, só caminhos absolutos
        if dentro_da_raiz(p): vistos.add(p); linhas.append((estado, md5, p))
    for estado, md5, p in linhas:
        r = db.execute('SELECT id, musica, md5_audio FROM ficheiros WHERE caminho=?', (p,)).fetchone()
        if r:
            if estado in ('ok', 'alterado'):
                db.execute('UPDATE ficheiros SET md5_audio=?, visto_em=? WHERE id=?', (md5, agora(), r[0]))
                if estado == 'alterado': c.est['alterados (md5 actualizado)'] += 1
            continue
        if estado in ('corrompido', 'falha'):
            c.problemas.append((f'{estado}, fica fora da base', p)); continue
        acolher(c, md5, p, vistos)
    db.commit()
    marcar_em_falta(c, [pasta], vistos)
    ligar_audicoes(c)
    return c.fechar()

# --- registar ------------------------------------------------------------------

EXTENSOES = ('.flac', '.mp3', '.opus', '.ogg', '.wv', '.m4a', '.alac', '.ape', '.aiff', '.wav')   # as do verificar

# ⚠️ CÓPIA DAS REGRAS DO verificar_md5IV.sh (o ciclo «while … read … FICHEIRO»,
# ramos FLAC, WavPack, APE e genérico), tal como as extensões acima. Mudar uma
# regra lá obriga a mudá-la aqui, e vice-versa: se divergirem, o verificar dá
# «alterado» em ficheiros que o registar acabou de pôr na base, intactos.
def md5_registo(p):
    """O MD5 que o verificar_md5IV.sh guardaria, mas sem lhe testar a integridade
    (isso é com o verificar). None se só o verificar o souber fazer."""
    ext = formato(p)
    if ext == 'flac':
        m = FLAC(p).info.md5_signature
        return f'{m:032x}' if m else None   # sem MD5 embutido: o verificar recodifica-o
    if ext == 'wv':
        r = subprocess.run([WVUNPACK, '-qf', p], capture_output=True, text=True, stdin=subprocess.DEVNULL)
        m = (r.stdout.split(';') + [''] * 7)[6].strip()
        if not m:
            r = subprocess.run([WV_HASHER2, p, '4'], capture_output=True, text=True, stdin=subprocess.DEVNULL)
            m = r.stdout.strip()
        return m if len(m) == 32 else None
    m = md5_ffmpeg(p)   # o APE vai pelo PCM, os outros pelos pacotes
    if ext != 'ape' and not (m and len(m) == 32):
        with open(p, 'rb') as f: m = hashlib.file_digest(f, 'md5').hexdigest()   # como o openssl do verificar
    return m

# Um ficheiro que a base conhece pelo caminho pode ter sido substituído por
# outro, com o mesmo nome e sem FONOTECA_ID: no Go Plastic, a 2026-11-21, a
# pasta registada foi trocada por FLAC refeitos fora da fonoteca, e as audições
# seguintes foram para o contagens.json até se correr o etiquetar à mão. O
# ctime (mudança do inode) passa à frente do visto_em em qualquer cópia por
# cima, mesmo a do Finder, que guarda a data de modificação; é só um stat, por
# isso não pesa numa pasta grande.
def mudou_desde(p, visto):
    if not visto: return True
    try: return os.stat(p).st_ctime > calendar.timegm(time.strptime(visto, '%Y-%m-%dT%H:%M:%SZ'))
    except (OSError, ValueError): return True

def reetiquetar(c, p, fid, mid):
    """Um ficheiro conhecido que mudou: volta a ter o id da sua música, se o
    perdeu. O áudio novo (o MD5) fica para o verificar_md5IV.sh, que o dá
    como «alterado» e actualiza a base."""
    try:
        f = mutagen.File(p); atual = ler_id(f.tags, formato(p))
    except Exception as x:
        c.problemas.append((f'não consegui ler as etiquetas: {x}', p)); return
    if atual and atual != mid:
        c.problemas.append((f'a etiqueta diz {atual} mas a base diz {mid}', p)); return
    if not atual:
        c.copia = c.copia or abrir_copia()
        erro = gravar_verificado(p, mid, f, c.copia)
        if erro: c.problemas.append((erro, p)); return
        print(f'🆔 Substituído sem FONOTECA_ID, regravado: \'{p}\'')
        c.est['FONOTECA_ID regravados'] += 1
    c.db.execute('UPDATE ficheiros SET visto_em=? WHERE id=?', (agora(), fid))

def registar(pastas):
    """Põe na base os ficheiros das pastas que ela ainda não conhece pelo caminho
    (novos, ou que mudaram de sítio), marca os que desapareceram e liga as
    audições que ficaram sem ficheiro. Aos que conhece e foram substituídos
    devolve o FONOTECA_ID, se o perderam (ver reetiquetar). Não verifica o
    áudio: isso fica para o verificar_md5IV.sh."""
    pastas = [nfc(os.path.abspath(x)) for x in pastas] or [RAIZ]
    for x in pastas:
        if not os.path.isdir(x): sys.exit(f'Não encontro a pasta {x}.')
        if not (os.path.realpath(x) == os.path.realpath(RAIZ) or dentro_da_raiz(x)):
            sys.exit(f'{x} não está dentro de {RAIZ}.')
    db = sqlite3.connect(BASE, timeout=60)
    db.execute('PRAGMA foreign_keys = ON')
    c = Corrida(db)
    conhecidos = {p: (fid, mid, visto) for (fid, mid, p, visto)
                  in db.execute('SELECT id, musica, caminho, visto_em FROM ficheiros WHERE caminho IS NOT NULL')}
    vistos, novos, substituidos = set(), [], []
    for x in pastas:
        for d, subs, fs in os.walk(x):   # como o find: não segue ligações simbólicas
            subs.sort()
            for n in sorted(fs):
                if n.startswith('._') or not n.lower().endswith(EXTENSOES): continue
                p = nfc(os.path.join(d, n))
                vistos.add(p)
                if p not in conhecidos: novos.append(p)
                elif mudou_desde(p, conhecidos[p][2]): substituidos.append(p)
    for p in substituidos: reetiquetar(c, p, *conhecidos[p][:2])
    for p in novos:
        try: md5 = md5_registo(p)
        except Exception as x: c.problemas.append((f'não consegui ler o áudio: {x}', p)); continue
        if not md5:
            c.problemas.append(('sem MD5 que se leia sem descodificar; fica para o verificar_md5IV.sh', p)); continue
        acolher(c, md5, p, vistos)
    marcar_em_falta(c, pastas, vistos)
    ligar_audicoes(c)
    print(f'\n{len(vistos)} ficheiros nas pastas, {len(novos)} que a base não conhecia pelo caminho.')
    return c.fechar()

# --- migrar ------------------------------------------------------------------

def migrada(db):
    return db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='faixas_musica'").fetchone() is not None

def executar_varios(db, sql):
    # Um a um, e não com executescript, que faria COMMIT a meio da transacção.
    # Separados pelo próprio SQLite: há «;» dentro de comentários.
    s = ''
    for linha in sql.splitlines(keepends=True):
        s += linha
        if sqlite3.complete_statement(s):
            db.execute(s); s = ''
    if s.strip(' \n'): raise ValueError(f'SQL incompleto: {s[:60]}…')

def migrar():
    """Uma base de antes das faixas do Música: as tabelas novas, a origem
    «musica» nas audições (o SQLite não muda um CHECK: a tabela refaz-se, com os
    mesmos ids) e as vistas novas. Antes, uma cópia inteira da base."""
    db = sqlite3.connect(BASE, timeout=60, isolation_level=None)
    if migrada(db): sys.exit('A base já está migrada.')
    os.makedirs(ESTADO, exist_ok=True)
    copia = os.path.join(ESTADO, f'fonoteca-antes-de-migrar-{time.strftime("%Y%m%d-%H%M%S")}.sqlite')
    with sqlite3.connect(copia) as destino: db.backup(destino)
    print(f'cópia: {copia}')
    antes = db.execute('SELECT COUNT(*), COALESCE(SUM(id), 0) FROM audicoes').fetchone()
    db.execute('PRAGMA foreign_keys = OFF')
    db.execute('BEGIN IMMEDIATE')
    try:
        for (v,) in db.execute("SELECT name FROM sqlite_master WHERE type='view'").fetchall():
            db.execute(f'DROP VIEW "{v}"')
        executar_varios(db, MUSICA)
        db.execute('ALTER TABLE audicoes RENAME TO audicoes_antigas')
        db.execute('DROP INDEX IF EXISTS audicoes_musica')
        db.execute('DROP INDEX IF EXISTS audicoes_ficheiro')
        executar_varios(db, AUDICOES)
        db.execute('INSERT INTO audicoes (id, musica, quando, origem, ficheiro, disco)'
                   ' SELECT id, musica, quando, origem, ficheiro, disco FROM audicoes_antigas')
        db.execute('DROP TABLE audicoes_antigas')
        executar_varios(db, VISTAS)
        depois = db.execute('SELECT COUNT(*), COALESCE(SUM(id), 0) FROM audicoes').fetchone()
        if depois != antes: raise RuntimeError(f'as audições não ficaram iguais ({antes} → {depois})')
        falhas = db.execute('PRAGMA foreign_key_check').fetchall()
        if falhas: raise RuntimeError(f'referências partidas: {falhas[:5]}')
        db.execute('COMMIT')
    except Exception as x:
        db.execute('ROLLBACK'); sys.exit(f'Migração desfeita, nada mudou: {x}')
    print(f'migrada: {depois[0]} audições mantidas; faixas_musica e candidatas_musica criadas.')

# --- sincronizar-musica ----------------------------------------------------------

# A biblioteca do Música de uma vez, por propriedades em bloco (37 mil faixas
# num segundo). Só leituras.
LER_MUSICA = r'''
function run() {
  var m = Application('Music');
  if (!m.running()) return 'null';   // perguntar-lhe abri-lo-ia
  var t = m.libraryPlaylists[0].tracks;
  var r = { pid: t.persistentID(), titulo: t.name(), artista: t.artist(), album: t.album(),
            disco: t.discNumber(), faixa: t.trackNumber(), duracao: t.duration(),
            n: t.playedCount(), classe: t.class() };
  r.ultima = t.playedDate().map(function (d) { return d ? d.toISOString().replace(/\.\d+Z$/, 'Z') : null; });
  return JSON.stringify(r);
}
'''

def ler_musica():
    r = subprocess.run(['/usr/bin/osascript', '-l', 'JavaScript', '-'], input=LER_MUSICA, capture_output=True, text=True)
    if r.returncode != 0: sys.exit(f'O Música não respondeu: {r.stderr.strip()}')
    d = json.loads(r.stdout)
    return None if d is None else [nfc_textos(dict(zip(d, v))) for v in zip(*d.values())]

# Só a remasterização sai do título sem mais: «(2015 Remaster)», «- Remastered
# 2009». «Version», «Mix», «Edit», «Live», «Stereo» podem ser outra gravação
# (o «Creep (Acoustic Version)» não é o «Creep (radio edit)»): ficam para escolher.
_REMASTER = r'(?:\d{4}\s+)?(?:digital(?:ly)?\s+)?remaster(?:ed)?(?:\s+\d{4})?(?:\s+version)?'
# Os convidados também: «See (feat. Sophia Al-Maria & Ben Vince)» do Música é o
# «See» do MusicBrainz, que os põe no artista.
_CONVIDADOS = r'(?:feat\.?|featuring|ft\.?)\s[^\(\)\[\]]*'
SUFIXO_SEGURO = re.compile(r'\s*(?:[\(\[]\s*(?:' + _REMASTER + '|' + _CONVIDADOS + r')\s*[\)\]]|-\s*' + _REMASTER + r')\s*$', re.I)
SUFIXO_LARGO = re.compile(r'\s*(?:[\(\[][^\(\)\[\]]*\b(?:remaster(?:ed)?|live|version|mono|stereo|mix|edit|deluxe|bonus)\b'
                          r'[^\(\)\[\]]*[\)\]]|\s-\s.*\b(?:remaster(?:ed)?|live|version|mono|stereo|mix|edit)\b.*)$', re.I)

def sem_sufixos(t, rx):
    t = t or ''
    for _ in range(3):
        t2 = rx.sub('', t)
        if t2 == t: break
        t = t2
    return t

# --- Nomes de álbum: as regras de tocaTintas/ZPChaveDoAlbum.h -----------------
# Uma só definição, descrita lá, em dois sítios que têm de dar sempre a mesma
# chave: aqui e no cabeçalho (o tocaTintas e o vectorizar). Quem mudar uma regra
# muda as duas e junta o caso a testes/albuns.tsv; testes/testar-albuns.sh
# compara as duas em todos os nomes da fonoteca e do mapa.

TROCAS_DA_CHAVE = (('œ', 'oe'), ('æ', 'ae'), ('ß', 'ss'), ('ø', 'o'), ('ł', 'l'), ('&', ' '), ('+', ' '))
PALAVRAS_DE_EDICAO = ('remaster', 'deluxe', 'anniversary', 'aniversario', 'expanded', 'edition', 'edicao', 'reissue', 'bonus')

def chave_comparavel(s):
    """Regras 2 a 4: NFKD sem marcas, minúsculas, «&»/«+» e as palavras «and»/«e»
    fora, só letras e algarismos."""
    t = unicodedata.normalize('NFKD', s or '').lower()
    t = ''.join(c for c in t if unicodedata.category(c) != 'Mn')
    for de, para in TROCAS_DA_CHAVE: t = t.replace(de, para)
    t = ''.join(w for w in t.split() if w not in ('and', 'e'))
    return ''.join(c for c in t if unicodedata.category(c)[0] in 'LN')

def _sem_grupo_no_fim(n):
    """Regra 1a: (o nome sem o grupo do fim, o que estava dentro), ou None."""
    t = n.strip()
    if not t or t[-1] not in ')]}': return None
    fundo = 0
    for i in range(len(t) - 1, -1, -1):
        if t[i] in ')]}': fundo += 1
        elif t[i] in '([{': fundo -= 1
        if fundo == 0: return t[:i].strip(), t[i + 1:-1]
    return None   # desequilibrado

MARCAS_DE_GRUPO = {'acoustic': 'acustico', 'acustico': 'acustico', 'unplugged': 'acustico',
                   'remix': 'remix', 'remixes': 'remix', 'remixed': 'remix', 'mixes': 'remix',
                   'redux': 'redux', 'instrumental': 'instrumental', 'instrumentals': 'instrumental',
                   'demo': 'demos', 'demos': 'demos', 'sessions': 'sessions', 'variations': 'variations'}
NUMERAL_ROMANO = re.compile(r'x{0,2}(ix|iv|v?i{0,3})')

def _marca_do_grupo(dentro):
    """Regra 5: a marca de um grupo que saiu, ou None."""
    t = unicodedata.normalize('NFKD', dentro).lower()
    t = ''.join(c for c in t if unicodedata.category(c) != 'Mn')
    t = ''.join(c if unicodedata.category(c)[0] in 'LN' else ' ' for c in t)
    palavras = re.sub(' +', ' ', t).strip(' ').split(' ')
    junto = ''.join(palavras)
    if any(w in junto for w in PALAVRAS_DE_EDICAO): return None
    for w in palavras:
        if w in MARCAS_DE_GRUPO: return MARCAS_DE_GRUPO[w]
    if len(palavras) == 1 and palavras[0] and NUMERAL_ROMANO.fullmatch(palavras[0]): return palavras[0]
    return None

def _sem_cauda_de_edicao(n):
    corte = -1
    for sep in (' - ', ' – ', ' — ', ': '):
        r = n.rfind(sep)
        if r > corte: corte, depois = r, r + len(sep)
    if corte < 0: return None
    cauda = chave_comparavel(n[depois:])
    if cauda in ('ep', 'single') or any(w in cauda for w in PALAVRAS_DE_EDICAO):
        return n[:corte].strip()
    return None

def chave_do_album(b):
    """As cinco regras de ZPChaveDoAlbum.h."""
    n = (b or '').strip()
    marcas = set()
    while True:
        g = _sem_grupo_no_fim(n)
        if g is not None:
            m, dentro = g
            if not m: break
            marca = _marca_do_grupo(dentro)
            if marca: marcas.add(marca)
        else:
            m = _sem_cauda_de_edicao(n)
            if not m: break
        n = m
    return chave_comparavel(n) + ''.join('#' + x for x in sorted(marcas))

def album_simples(b):
    return chave_do_album(b) or None

def chave_do_artista(a, album=''):
    """As regras A1 a A3 de ZPChaveDoArtista (ZPChaveDoAlbum.h): o que vem antes do
    primeiro «;», pelas regras 2 a 4; uma colectânea conta pelo álbum."""
    a = (a or '').split(';')[0].strip()
    k = chave_comparavel(a)
    if k in ('', 'varios', 'various', 'variousartists', 'variosartistas'):
        if a and not k:   # só símbolos: fica como está, sem maiúsculas nem acentos
            return ''.join(c for c in unicodedata.normalize('NFD', a) if not unicodedata.combining(c)).lower()
        return 'álbum:' + chave_do_album(album)
    return k

def artista_principal(a):
    a = re.sub(r'^the ', '', comparavel(a))
    a = re.sub(r'\s*[\(\[]\s*(?:feat\.?|featuring|ft\.?)\s.*$', '', a)
    return re.split(r'\s*(?:,|&|;| feat\.? | featuring | ft\.? | e | and | x )\s*', a)[0]

def chave_campos(artista, album, disco, faixa, titulo):
    return chave_musica(dict(artista=artista, album=album, titulo=titulo, disco=disco or 0, faixa=faixa or 0))

TOLERANCIA = 2.0   # segundos
# Os critérios, do mais estreito ao mais largo. Os três primeiros, com uma só
# candidata à distância certa, ligam sozinhos; os outros só propõem. O
# «álbum+faixa» é o da música clássica, onde o iTunes e o MusicBrainz escrevem o
# artista de maneiras que nunca coincidem.
CRITERIOS = ('estrito', 'artista+título', 'sem remasterização',
             'sem sufixos', 'álbum+faixa', 'título, outra duração')
AUTOMATICOS = CRITERIOS[:3]
# Com o mesmo artista, título e álbum, a duração pode afastar-se mais: é o
# mesmo disco noutra masterização, ou com outras pausas no princípio e no fim
# (o «Sea, Swallow Me» do CD tem 191,4 s, o do Música 189,0 s). O título só
# perde a remasterização: «(Mono Mix)», «(EP Version)», «(Alternate Mix)» no
# mesmo álbum são outras misturas.
MESMO_ALBUM = 'mesmo álbum, outra duração'
TOLERANCIA_MESMO_ALBUM = 5.0   # segundos

class Indice:
    """As músicas da base por cada critério."""
    def __init__(self, db):
        self.por = {c: collections.defaultdict(list) for c in CRITERIOS}
        self.album, self.titulo, self.nome = {}, {}, {}
        # Versão local é a que tem ficheiro. Uma música que só um CD conhece (o
        # tocaTintas cria-a quando o disco entra e a pasta dele não se encontra
        # pelo CDDB) não o é: funde-se na do ficheiro, como as próprias do Música
        # (ver fundir_discos). Contá-la como local deixava-a ficar para sempre ao
        # lado da do ficheiro — o Renascent de 2-12-2026, com as audições do CD
        # numa e as do FLAC noutra.
        self.locais = {m for (m,) in db.execute('SELECT musica FROM ficheiros WHERE caminho IS NOT NULL')}
        for r in db.execute('SELECT id, artista, album, disco, faixa, titulo, duracao FROM musicas'):
            self.juntar(*r)
    def chaves(self, artista, album, disco, faixa, titulo):
        a = artista_principal(artista) if artista else None
        t = sem_sufixos(titulo, SUFIXO_LARGO) if titulo else None
        b = album_simples(album)
        return {'estrito': chave_campos(artista, album, disco, faixa, titulo),
                'artista+título': (a, comparavel(titulo)) if a and titulo else None,
                'sem remasterização': (a, comparavel(sem_sufixos(titulo, SUFIXO_SEGURO))) if a and titulo else None,
                'sem sufixos': (a, comparavel(t)) if a and t else None,
                'álbum+faixa': (b, disco or 1, faixa) if b and faixa else None,
                'título, outra duração': (a, comparavel(t)) if a and t else None}
    def juntar(self, mid, artista, album, disco, faixa, titulo, duracao):
        self.album[mid] = album_simples(album)
        self.nome[mid] = titulo
        self.titulo[mid] = comparavel(sem_sufixos(titulo, SUFIXO_SEGURO))
        for c, k in self.chaves(artista, album, disco, faixa, titulo).items():
            if k: self.por[c][k].append((mid, duracao))
    def procurar(self, f, so_locais=False, sem=None):
        """(critério, candidatas) para a faixa f do Música. Com o primeiro
        critério automático que dê uma só candidata, esse critério e ela; senão
        None e as candidatas de todos os critérios, da mais provável para a
        menos (cada uma como música, critério, diferença de duração)."""
        ks = self.chaves(f['artista'], f['album'], f['disco'], f['faixa'], f['titulo'])
        d = f['duracao'] or 0
        vistas, todas, certa = set(), [], None
        for c in CRITERIOS:
            if not ks[c]: continue
            longe = c == 'título, outra duração'
            cands = [(m, du) for m, du in self.por[c].get(ks[c], [])
                     if du is not None and (abs(du - d) > TOLERANCIA) == longe
                     and m != sem and (not so_locais or m in self.locais)]
            if c in AUTOMATICOS and len(cands) == 1 and not todas:
                certa = (cands[0][0], c, cands[0][1] - d)
            for m, du in sorted(cands, key=lambda x: abs(x[1] - d)):
                if m not in vistas:
                    vistas.add(m); todas.append((m, c, du - d))
        # Sem certa, uma só do mesmo álbum (e do mesmo artista e título) a menos
        # de TOLERANCIA_MESMO_ALBUM serve.
        if not certa:
            b, t = album_simples(f['album']), comparavel(sem_sufixos(f['titulo'], SUFIXO_SEGURO))
            mesmo = [(m, c, dd) for m, c, dd in todas
                     if c == 'título, outra duração' and b and self.album.get(m) == b and self.titulo.get(m) == t
                     and abs(dd) <= TOLERANCIA_MESMO_ALBUM]
            if len(mesmo) == 1:
                certa = (mesmo[0][0], MESMO_ALBUM, mesmo[0][2])
        # Uma certa que só o Música conhece (a própria de outra faixa dele, a
        # mesma música em streaming e no antigo iTunes) não passa à frente de uma
        # versão local possível: aí fica para escolher.
        if certa and (certa[0] in self.locais or not any(m in self.locais for m, _, _ in todas)):
            return certa[1], [certa]
        return None, todas[:12]

def titulos_parecidos(a, b):
    """Para o mesmo álbum e número de faixa: um título dentro do outro («Porgy &
    Bess: Summertime»), ou parecidos («Putting Out The Fire»). O número sozinho
    não basta: o «Sound and Vision» do Low do Música caía no «What in the
    World» de um Low local com outra numeração e a mesma duração."""
    a, b = comparavel(sem_sufixos(a, SUFIXO_LARGO)), comparavel(sem_sufixos(b, SUFIXO_LARGO))
    if not a or not b: return False
    if a in b or b in a or difflib.SequenceMatcher(None, a, b).ratio() >= 0.6: return True
    # A ópera: «Puccini: La Bohème - Act 1: Si Può?... Chi È Là?» e «La Bohème:
    # Act I. "Si può? ... Chi è là?" (Benoit, …)» — a maior parte das palavras
    # do mais curto está no outro.
    pa, pb = set(re.findall(r'\w+', a)), set(re.findall(r'\w+', b))
    curto = min(pa, pb, key=len)
    return len(curto) >= 2 and len(pa & pb) / len(curto) >= 0.6

def versao_local(idx, f, mid):
    """A versão local certa de uma música própria, como (critério, música), ou
    None. Além dos critérios automáticos, o mesmo álbum e o mesmo número de
    faixa a menos de TOLERANCIA, com títulos parecidos: o título pode diferir
    numa palavra («Putting Out The Fire» no Música, «Putting Out Fire» no m4a)."""
    crit, cands = idx.procurar(f, so_locais=True, sem=mid)
    if crit: return crit, cands[0][0]
    perto = [(m, c) for m, c, dd in cands if c == 'álbum+faixa' and dd is not None and abs(dd) <= TOLERANCIA
             and titulos_parecidos(f['titulo'], idx.nome.get(m))]
    if len({m for m, _ in perto}) == 1: return 'álbum+faixa', perto[0][0]
    return None

def do_mesmo_album(idx, f):
    """A versão local da faixa f no seu próprio álbum, ou None: o mesmo título
    (sem remasterização), ou o mesmo número de faixa com títulos parecidos, a
    menos de TOLERANCIA, e uma só candidata."""
    b, d = album_simples(f['album']), f['duracao'] or 0
    if not b: return None
    ks = idx.chaves(f['artista'], f['album'], f['disco'], f['faixa'], f['titulo'])
    for c in ('sem remasterização', 'álbum+faixa'):
        if not ks[c]: continue
        ms = {m for m, du in idx.por[c].get(ks[c], [])
              if m in idx.locais and idx.album.get(m) == b and du is not None and abs(du - d) <= TOLERANCIA
              and (c != 'álbum+faixa' or titulos_parecidos(f['titulo'], idx.nome.get(m)))}
        if len(ms) == 1: return next(iter(ms))
    return None

def rever_ligacoes(db, idx, est):
    """O que mudou desde que cada faixa do Música foi ligada, pelo que se
    guardou dela (com o Música aberto ou fechado):
    - uma própria (sem candidatas, escolhida assim na janela das ligações, ou do
      lote de 30-10-2026) que passou a ter versão local certa funde-se nela —
      um álbum ouvido no Música antes de estar na fonoteca;
    - uma ligada a uma música sem ficheiro (sozinha, ou escolhida assim quando
      ainda não havia versão local), ou sem escolha à versão de outro álbum,
      passa para a versão local do seu, quando esta aparece: o «London Calling» do Atomic Blonde ficara no do London
      Calling, a única versão local de então. As audições que o Música lhe
      contou vão com ela; as do tocaTintas ficam com o ficheiro que tocou."""
    for pid, estado, crit, artista, album, disco, faixa, titulo, duracao in db.execute(
            "SELECT pid, estado, criterio, artista, album, disco, faixa, titulo, duracao FROM faixas_musica"
            " WHERE musica IS NOT NULL AND estado IN ('propria', 'automatica', 'escolhida')").fetchall():
        f = dict(artista=artista, album=album, disco=disco, faixa=faixa, titulo=titulo, duracao=duracao)
        mid = db.execute('SELECT musica FROM faixas_musica WHERE pid=?', (pid,)).fetchone()[0]   # pode ter mudado
        if estado == 'propria':
            if mid in idx.locais: continue
            v = versao_local(idx, f, mid)
            if not v:
                m2 = do_mesmo_album(idx, f)
                if not m2: continue
                v = ('mesmo álbum', m2)
            fundir_propria(db, mid, v[1])
            db.execute("UPDATE faixas_musica SET estado='automatica', criterio=? WHERE pid=?", (v[0], pid))
            est['próprias fundidas numa versão local'] += 1
        else:
            # Uma escolha feita na janela das ligações só se revê se apontou
            # para uma música sem ficheiro (não havia ainda versão local).
            if estado == 'escolhida' and crit not in ('álbum', 'faixa') and mid in idx.locais: continue
            # Ligada pela etiqueta da gravação: é essa, com quaisquer nomes.
            if crit == 'gravação' and mid in idx.locais: continue
            # Já na versão local do seu álbum, fica. Numa sem ficheiro (outra
            # entrada do Música, ligada quando ainda não havia versão local),
            # ou na de outro álbum, procura-se a do seu.
            b = album_simples(album)
            if not b or (mid in idx.locais and idx.album.get(mid) == b): continue
            m2 = do_mesmo_album(idx, f)
            if not m2 or m2 == mid: continue
            db.execute('UPDATE audicoes SET musica=? WHERE faixa_musica=?', (m2, pid))
            db.execute('UPDATE faixas_musica SET musica=? WHERE pid=?', (m2, pid))
            est['ligações passadas para a versão do mesmo álbum'] += 1

def fundir_propria(db, propria, local):
    """Uma música que só o Música conhecia passou a ter versão local: as
    audições e as faixas vão para a local, e a própria desaparece se nada mais a
    usar."""
    db.execute('UPDATE audicoes SET musica=? WHERE musica=?', (local, propria))
    db.execute('UPDATE faixas_musica SET musica=? WHERE musica=?', (local, propria))
    mudar_historico(db, propria, local)
    usada = db.execute('SELECT 1 FROM ficheiros WHERE musica=?1 UNION ALL SELECT 1 FROM faixas_cd WHERE musica=?1'
                       ' UNION ALL SELECT 1 FROM contagens_importadas WHERE musica=?1', (propria,)).fetchone()
    if not usada: db.execute('DELETE FROM musicas WHERE id=?', (propria,))

def fundir_discos(db, idx, est, cddb=None):
    """As músicas que só um CD conhece (em faixas_cd, sem ficheiro) e que têm
    versão local certa no mesmo álbum fundem-se nela: a faixa do disco, as
    audições, as faixas do Música, o histórico e as contagens importadas passam
    para a do ficheiro. Acontece quando o disco toca antes de estar na fonoteca,
    ou quando o que lá está não veio dele (uma gravação do Música, outra
    prensagem, uma cópia sem CDDB=…). Os critérios são os das faixas do Música,
    mas só dentro do mesmo álbum: a mesma gravação noutro álbum fica separada.
    Com cddb, só esse disco (o «ligar-disco» do tocaTintas, quando o disco
    entra)."""
    sql = ('SELECT DISTINCT m.id, m.artista, m.album, m.disco, m.faixa, m.titulo, m.duracao'
           ' FROM faixas_cd fc JOIN discos d ON d.id = fc.disco JOIN musicas m ON m.id = fc.musica'
           ' WHERE m.titulo IS NOT NULL AND m.album IS NOT NULL AND m.duracao IS NOT NULL')
    for mid, artista, album, disco, faixa, titulo, duracao in db.execute(
            sql + (' AND d.cddb = ?' if cddb else ''), (cddb,) if cddb else ()).fetchall():
        if mid in idx.locais: continue
        f = dict(artista=artista, album=album, disco=disco, faixa=faixa, titulo=titulo, duracao=duracao)
        b = album_simples(album)
        v = versao_local(idx, f, mid)
        local = v[1] if v and b and idx.album.get(v[1]) == b else do_mesmo_album(idx, f)
        if not local or local == mid: continue
        # Duas faixas do mesmo disco na mesma música seria um erro de critério.
        if db.execute('SELECT 1 FROM faixas_cd WHERE musica = ? AND disco IN'
                      ' (SELECT disco FROM faixas_cd WHERE musica = ?)', (local, mid)).fetchone():
            est['músicas de CD com versão local já usada pelo disco (ficam)'] += 1
            continue
        db.execute('UPDATE faixas_cd SET musica=? WHERE musica=?', (local, mid))
        fundir_propria(db, mid, local)
        # As contagens importadas de «cd:…» (o contagens.json) vão também; a
        # parte do histórico da Apple já foi com o fundir_propria.
        r = db.execute('SELECT n FROM contagens_importadas WHERE musica=?', (mid,)).fetchone()
        if r:
            db.execute('INSERT INTO contagens_importadas (musica, n) VALUES (?, ?)'
                       ' ON CONFLICT(musica) DO UPDATE SET n = n + excluded.n', (local, r[0]))
            db.execute('DELETE FROM contagens_importadas WHERE musica=?', (mid,))
            if not db.execute('SELECT 1 FROM ficheiros WHERE musica=?1 UNION ALL SELECT 1 FROM faixas_cd'
                              ' WHERE musica=?1 UNION ALL SELECT 1 FROM faixas_musica WHERE musica=?1', (mid,)).fetchone():
                db.execute('DELETE FROM musicas WHERE id=?', (mid,))
        est['músicas de CD fundidas numa versão local'] += 1

# Não confundir com o ligar_disco(db, e, mid) do registo, que liga um ficheiro
# à sua faixa de CD: em 2026-12-02 esta chamava-se igual, tapou-a, e o registo
# de qualquer ficheiro com CDDB rebentava (visto no Segredo, a 2026-12-03).
def fundir_disco(cddb):
    """O tocaTintas, quando um disco entra sem pasta na fonoteca: funde as
    músicas que acabou de criar para ele nas versões locais certas."""
    if not re.fullmatch(r'[0-9a-f]{8}', cddb or ''): sys.exit(f'CDDB inválido: {cddb!r}')
    db = sqlite3.connect(BASE, timeout=60)
    db.execute('PRAGMA foreign_keys = ON')
    est = collections.Counter()
    fundir_discos(db, Indice(db), est, cddb)
    db.commit()
    print(f'disco {cddb}:', ', '.join(f'{k}: {v}' for k, v in sorted(est.items())) or 'nada a fundir')
    return 0

def candidatas(db, pid, cands):
    db.execute('DELETE FROM candidatas_musica WHERE pid=?', (pid,))
    db.executemany('INSERT INTO candidatas_musica VALUES (?,?,?,?,?)',
                   [(pid, m, i, c, dd) for i, (m, c, dd) in enumerate(cands)])

def nova_faixa(db, idx, pid, f, tipo, n, ultima, hoje):
    """Põe na base uma faixa do Música que ainda lá não está: ligada à música
    certa, pendente com as candidatas, ou com uma música própria nova. Devolve
    (música, estado); a música é None se pendente."""
    meta = (f['artista'], f['album'], f['disco'], f['faixa'], f['titulo'], f['duracao'])
    gravada = da_gravacao(db, f)
    crit, cands = ('gravação', [(gravada, 'gravação', 0.0)]) if gravada else idx.procurar(f)
    if crit:
        mid, estado = cands[0][0], 'automatica'
    elif cands:
        mid, estado, crit = None, 'pendente', 'dúvida'
    else:
        mid, estado, crit = str(uuid.uuid4()), 'propria', 'sem candidatas'
        db.execute('INSERT INTO musicas (id,titulo,artista,album,disco,faixa,duracao) VALUES (?,?,?,?,?,?,?)',
                   (mid, f['titulo'], f['artista'], f['album'], f['disco'] or 1, f['faixa'] or None, f['duracao']))
        idx.juntar(mid, *meta)
    db.execute('INSERT INTO faixas_musica (pid,musica,estado,criterio,tipo,artista,album,disco,faixa,titulo,duracao,'
               'contagem_inicial,ultima_inicial,contagem_vista,vista_em) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)',
               (pid, mid, estado, crit, tipo, *meta, n, ultima, n, hoje))
    if estado == 'pendente': candidatas(db, pid, cands)
    return mid, estado

def refazer_catalogo(db, idx, est):
    """O que se faz pelo que está guardado, com o Música aberto ou fechado: as
    pendentes do catálogo, que não vêm na biblioteca, e a revisão das
    ligações de todas."""
    # As pendentes: o que juntaram na contagem_inicial conta quando se ligam.
    for pid, artista, album, disco, faixa, titulo, duracao in db.execute(
            "SELECT pid, artista, album, disco, faixa, titulo, duracao FROM faixas_musica"
            " WHERE tipo='catalogo' AND estado='pendente'").fetchall():
        f = dict(artista=artista, album=album, disco=disco, faixa=faixa, titulo=titulo, duracao=duracao)
        crit, cands = idx.procurar(f)
        if not crit:
            candidatas(db, pid, cands); continue
        candidatas(db, pid, [])
        db.execute("UPDATE faixas_musica SET musica=?, estado='automatica', criterio=? WHERE pid=?", (cands[0][0], crit, pid))
        est['pendentes do catálogo que ficaram certas'] += 1
    rever_ligacoes(db, idx, est)
    aplicar_historico(db, est)
    fundir_discos(db, idx, est)

def sincronizar_musica():
    """Lê a biblioteca do Música e:
    - às faixas novas, liga-as a uma música da base (se for certa), deixa-as
      pendentes com as candidatas (se houver dúvida) ou cria-lhes uma música
      própria (se não houver nenhuma parecida). A contagem que o Música já tem
      fica como contagem_inicial; a de uma pendente só passa a contar quando ela
      for ligada, porque até lá não tem música;
    - às já ligadas, regista como audições o que o Música contou desde a última
      vez (a regra dele: só conta o que tocou até ao fim). As pendentes esperam
      pela escolha, que se faz no tocaTintas, e o que contarem entretanto entra
      depois dela;
    - às próprias que este sincronizar criou, se entretanto apareceu uma versão
      local certa (um álbum gravado do Música, por exemplo), funde-as nela; às
      pendentes, refaz as candidatas."""
    db = sqlite3.connect(BASE, timeout=60)
    db.execute('PRAGMA foreign_keys = ON')
    if not migrada(db): sys.exit('A base ainda não tem as faixas do Música: corra antes «fonoteca.py migrar».')
    faixas = ler_musica()
    idx = Indice(db)
    if faixas is None:
        est = collections.Counter(); refazer_catalogo(db, idx, est); db.commit()
        print('O Música está fechado: só as faixas do catálogo.')
        for k, v in sorted(est.items()): print(f'    {k}: {v}')
        return 0
    conhecidas = {r[0]: r for r in db.execute('SELECT pid, musica, estado, criterio, contagem_vista FROM faixas_musica')}
    est = collections.Counter(); hoje = agora()
    for f in faixas:
        pid, n = f['pid'], f['n'] or 0
        meta = (f['artista'], f['album'], f['disco'], f['faixa'], f['titulo'], f['duracao'])
        r = conhecidas.get(pid)
        if r is None:
            _, estado = nova_faixa(db, idx, pid, f, 'ficheiro' if f['classe'] == 'fileTrack' else 'streaming',
                                   n, f['ultima'], hoje)
            est[f'novas, {estado}'] += 1
            continue
        _, mid, estado, crit, vista = r
        db.execute('UPDATE faixas_musica SET artista=?, album=?, disco=?, faixa=?, titulo=?, duracao=?, vista_em=? WHERE pid=?',
                   (*meta, hoje, pid))
        if estado == 'pendente':
            crit2, cands = idx.procurar(f)
            if not crit2:
                candidatas(db, pid, cands); continue
            candidatas(db, pid, [])
            mid, estado = cands[0][0], 'automatica'
            db.execute("UPDATE faixas_musica SET musica=?, estado=?, criterio=? WHERE pid=?", (mid, estado, crit2, pid))
            est['pendentes que ficaram certas'] += 1
        if mid is None: continue
        if n > vista:
            db.executemany("INSERT INTO audicoes (musica, quando, origem, faixa_musica) VALUES (?,?,'musica',?)",
                           [(mid, f['ultima'] or hoje, pid)] * (n - vista))
            db.execute('UPDATE faixas_musica SET contagem_vista=? WHERE pid=?', (n, pid))
            est['audições novas do Música'] += n - vista
        elif n < vista:
            # O Música esqueceu audições (faixa apagada e reposta, biblioteca
            # refeita): o que já está contado fica.
            db.execute('UPDATE faixas_musica SET contagem_vista=? WHERE pid=?', (n, pid))
            est['contagens que desceram no Música (nada apagado)'] += 1
    refazer_catalogo(db, idx, est)
    db.commit()
    pend = db.execute("SELECT COUNT(*) FROM faixas_musica WHERE estado='pendente'").fetchone()[0]
    print(f'{len(faixas)} faixas no Música.')
    for k, v in sorted(est.items()): print(f'    {k}: {v}')
    print(f'pendentes: {pend}')
    return 0

# --- ouvir-musica ----------------------------------------------------------------

# As faixas do catálogo que se tocam sem estarem na biblioteca do Música («URL
# track», também as das estações): o Música não lhes guarda contagem, e o
# persistent ID que lhes dá muda de cada vez que tocam. Conta-as o tocaTintas,
# pela regra das faixas dele (5 s a tocar), e ficam aqui com uma chave tirada da
# própria faixa. Uma pendente vai somando na contagem_inicial, que conta quando
# for ligada; uma ligada tem uma audição por cada vez.
NA_BIBLIOTECA = r'''
function run(argv) {
  return Application('Music').libraryPlaylists[0].tracks.whose({ persistentID: argv[0] }).length > 0 ? 'sim' : 'não';
}
'''

def chave_do_catalogo(f):
    k = json.dumps([normalizar(f['artista']), normalizar(f['album']), f['disco'], f['faixa'],
                    normalizar(f['titulo']), round(f['duracao'] or 0)], ensure_ascii=False)
    return 'catalogo:' + hashlib.sha1(k.encode()).hexdigest()[:16]

def ouvir_musica(pid, titulo, artista, album, disco, faixa, duracao):
    db = sqlite3.connect(BASE, timeout=60)
    db.execute('PRAGMA foreign_keys = ON')
    if not migrada(db): sys.exit('A base ainda não tem as faixas do Música: corra antes «fonoteca.py migrar».')
    # Se entretanto foi para a biblioteca, conta-a o Música, e o sincronizar traz.
    r = subprocess.run(['/usr/bin/osascript', '-l', 'JavaScript', '-', pid], input=NA_BIBLIOTECA, capture_output=True, text=True)
    if r.stdout.strip() == 'sim':
        print(f'{pid} está na biblioteca: conta-a o Música.'); return 0
    f = nfc_textos(dict(titulo=titulo, artista=artista, album=album, disco=numero(disco) or 1, faixa=numero(faixa) or 0,
                        duracao=float(duracao or 0)))
    chave, hoje = chave_do_catalogo(f), agora()
    db.execute('BEGIN IMMEDIATE')
    r = db.execute('SELECT musica, estado FROM faixas_musica WHERE pid=?', (chave,)).fetchone()
    if r is None:
        r = nova_faixa(db, Indice(db), chave, f, 'catalogo', 0, None, hoje)
    else:
        db.execute('UPDATE faixas_musica SET vista_em=? WHERE pid=?', (hoje, chave))
    mid, estado = r
    if mid:
        db.execute("INSERT INTO audicoes (musica, quando, origem, faixa_musica) VALUES (?,?,'musica',?)", (mid, hoje, chave))
    else:
        db.execute('UPDATE faixas_musica SET contagem_inicial=contagem_inicial+1, ultima_inicial=? WHERE pid=?', (hoje, chave))
    db.commit()
    print(f'{artista} — {titulo}: contada ({estado}).')
    return 0

# --- consistencia --------------------------------------------------------------

def consistencia():
    """O que ficou entre duas contas e ninguém vê sem procurar. Uma linha «❗»
    por categoria (a primeira vai para o aviso do tocaTintas) e alguns
    exemplos; sai com 1 se houver alguma coisa. Só lê. O contagens.json fica de
    fora: o que lá está não tem data nem se sabe se foi ouvido (as 32 audições
    de ópera e jazz trazidas a 30-10-2026 não o tinham sido).
    - ficheiros nas pastas que a base não tem (um registo que falhou);
    - faixas do Música sem versão local ligada, quando há uma no mesmo álbum,
      com o mesmo número e a mesma duração (uma fusão que não se deu)."""
    db = sqlite3.connect(f'file:{BASE}?mode=ro', uri=True, timeout=60)
    achados = []   # (linha ❗, exemplos)
    def mostrar(n, sing, plur, exemplos):
        if n: achados.append((f'❗ {n} {sing if n == 1 else plur}', exemplos[:5]))

    # 1. ficheiros fora da base
    conhecidos = {p for (p,) in db.execute('SELECT caminho FROM ficheiros WHERE caminho IS NOT NULL')}
    fora = []
    for d, subs, fs in os.walk(RAIZ):
        subs[:] = sorted(x for x in subs if not x.startswith('.'))
        for n in sorted(fs):
            if n.startswith(('.', '._')) or not n.lower().endswith(EXTENSOES): continue
            p = nfc(os.path.join(d, n))
            if p not in conhecidos: fora.append(p)
    mostrar(len(fora), 'ficheiro nas pastas que a base não tem', 'ficheiros nas pastas que a base não tem', fora)

    # 2. fusões que não se deram
    idx = Indice(db)
    falhadas = []
    for pid, mid, a, b, d, fx, t, du in db.execute(
            "SELECT pid, musica, artista, album, disco, faixa, titulo, duracao FROM faixas_musica"
            " WHERE musica IS NOT NULL").fetchall():
        if mid in idx.locais or not fx or du is None: continue
        ab = album_simples(b)
        ms = {m for m, x in idx.por['álbum+faixa'].get((ab, d or 1, fx), [])
              if m in idx.locais and x is not None and abs(x - du) <= TOLERANCIA
              and titulos_parecidos(t, idx.nome.get(m))}
        if ms: falhadas.append(f'«{t}» ({a} — {b}) ↔ «{idx.nome.get(next(iter(ms)))}»')
    mostrar(len(falhadas), 'faixa do Música com versão local no mesmo álbum por juntar',
            'faixas do Música com versão local no mesmo álbum por juntar', falhadas)

    pend = db.execute("SELECT COUNT(*) FROM faixas_musica WHERE estado='pendente'").fetchone()[0]
    for linha, exemplos in achados:
        print(linha)
        for e in exemplos: print(f'    {e}')
    if pend: print(f'(e {pend} faixa{"" if pend == 1 else "s"} do Música por ligar, na janela das ligações)')
    if not achados: print('✅ Sem nada entre contas.')
    return 1 if achados else 0

# --- histórico da Apple ----------------------------------------------------------

MAPA = os.path.join(RAIZ, '.mapa-do-catalogo.sqlite')
FIM_NATURAL = 'NATURAL_END_OF_TRACK'

def tem_historico(db):
    return db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='historico_apple_aplicado'").fetchone() is not None

def chave_historico(s):
    """Para comparar os nomes do pedido com os da base: sem maiúsculas, sem o
    que vem entre parênteses, sem pontuação (a mesma de 19-11-2026)."""
    s = nfc(s or '').casefold()
    s = re.sub(r'\s*[\(\[].*?[\)\]]', '', s)
    return re.sub(r'[^\w]+', ' ', s).strip()

def ligar_historico(db, est):
    """Liga a uma música as faixas do histórico que ainda não a têm: pelo
    identificador da loja no mapa do catálogo, pelos nomes da biblioteca do
    Música (contra as faixas_musica: o mesmo artista e título, e o mesmo álbum
    se houver várias), ou pelo nome, se houver uma só música com ele (ou uma só
    com ficheiro). Na dúvida, fica por ligar."""
    por_ligar = db.execute('SELECT faixa, descricao, artista, titulo, album FROM historico_apple_faixas'
                           ' WHERE musica IS NULL').fetchall()
    if not por_ligar: return
    existe = {m for (m,) in db.execute('SELECT id FROM musicas')}
    pelo_pid = dict(db.execute('SELECT pid, musica FROM faixas_musica WHERE musica IS NOT NULL'))
    pela_loja = {}
    if os.path.exists(MAPA):
        mapa = sqlite3.connect(f'file:{MAPA}?mode=ro', uri=True, timeout=30)
        try:
            for loja, m, pid in mapa.execute('SELECT loja, musica, pid FROM faixas WHERE loja IS NOT NULL'):
                if m not in existe: m = pelo_pid.get(pid)   # o mapa ainda aponta para uma própria já fundida
                if m: pela_loja[str(loja)] = m
        finally:
            mapa.close()
    fm = collections.defaultdict(list)
    for a, b, t, m in db.execute('SELECT artista, album, titulo, musica FROM faixas_musica WHERE musica IS NOT NULL'):
        fm[(chave_historico(a), chave_historico(t))].append((chave_historico(b), m))
    por_nome = collections.defaultdict(set)
    for m, a, t in db.execute('SELECT id, artista, titulo FROM musicas'):
        por_nome[(chave_historico(a), chave_historico(t))].add(m)
    com_ficheiro = {m for (m,) in db.execute('SELECT DISTINCT musica FROM ficheiros WHERE caminho IS NOT NULL')}
    def unica(ms):
        if len(ms) == 1: return next(iter(ms))
        cf = ms & com_ficheiro
        return next(iter(cf)) if len(cf) == 1 else None
    def pelo_nome(descricao, artista, titulo):
        if artista and titulo:
            ms = por_nome.get((chave_historico(artista), chave_historico(titulo)))
            if ms: return unica(ms)
        partes = (descricao or '').split(' - ')
        for k in range(1, len(partes)):
            ms = por_nome.get((chave_historico(' - '.join(partes[:k])), chave_historico(' - '.join(partes[k:]))))
            if ms: return unica(ms)
        return None
    hoje = agora()
    for faixa, descricao, artista, titulo, album in por_ligar:
        m, via = pela_loja.get(faixa), 'loja'
        if not m and artista and titulo:
            ms = fm.get((chave_historico(artista), chave_historico(titulo)), [])
            b = chave_historico(album)
            m = next((x for a, x in ms if a == b), None) or (ms[0][1] if ms and len({x for _, x in ms}) == 1 else None)
            via = 'biblioteca'
        if not m:
            m, via = pelo_nome(descricao, artista, titulo), 'nome'
        if m:
            db.execute('UPDATE historico_apple_faixas SET musica=?, via=?, ligada_em=? WHERE faixa=?', (m, via, hoje, faixa))
            est[f'faixas do histórico da Apple ligadas ({via})'] += 1

def aplicar_historico(db, est, mostrar=None):
    """Passa para contagens_importadas o que o histórico da Apple tem a mais do
    que a fonoteca, música a música (a regra de 19-11-2026): a parte do Música
    (contagem_inicial e audições de origem «musica» até ao fim do pedido) sobe
    até ao número da Apple, nunca soma. O que já se passou fica em
    historico_apple_aplicado, e só se acrescenta a diferença: correr de novo não
    muda nada. Conta só o pedido mais recente (um pedido novo traz o histórico
    todo outra vez) e só as audições até ao fim. Corre em cada sincronização,
    com o Música aberto ou fechado. `mostrar`, se dado, recebe (música, +n)."""
    if not tem_historico(db): return
    ligar_historico(db, est)
    r = db.execute('SELECT MAX(exportacao) FROM historico_apple').fetchone()
    if not r or not r[0]: return
    exportacao = r[0]
    limite = exportacao + 'T23:59:59Z'
    apple = dict(db.execute(
        "SELECT f.musica, SUM(h.n) FROM historico_apple h JOIN historico_apple_faixas f ON f.faixa = h.faixa"
        " WHERE f.musica IS NOT NULL AND h.exportacao = ? AND h.fim = ? AND h.tipo != 'VIDEO' GROUP BY f.musica",
        (exportacao, FIM_NATURAL)))
    if not apple: return
    parte = collections.Counter()
    for m, n in db.execute('SELECT musica, SUM(contagem_inicial) FROM faixas_musica WHERE musica IS NOT NULL GROUP BY musica'):
        parte[m] += n or 0
    for m, n in db.execute("SELECT musica, COUNT(*) FROM audicoes WHERE origem = 'musica' AND quando <= ? GROUP BY musica", (limite,)):
        parte[m] += n
    aplicado = dict(db.execute('SELECT musica, n FROM historico_apple_aplicado'))
    for m, n in apple.items():
        falta = max(0, n - parte[m]) - aplicado.get(m, 0)
        if falta <= 0: continue
        db.execute('INSERT INTO contagens_importadas (musica, n) VALUES (?, ?)'
                   ' ON CONFLICT(musica) DO UPDATE SET n = n + excluded.n', (m, falta))
        db.execute('INSERT INTO historico_apple_aplicado (musica, n) VALUES (?, ?)'
                   ' ON CONFLICT(musica) DO UPDATE SET n = n + excluded.n', (m, falta))
        est['audições do histórico da Apple acrescentadas'] += falta
        est['músicas com audições do histórico da Apple acrescentadas'] += 1
        if mostrar: mostrar(m, falta)

def mudar_historico(db, propria, local):
    """Numa fusão, o histórico da Apple vai com a música: as faixas dele passam
    para a local, e o que já tinha passado para as contagens importadas da
    própria também (só essa parte: o resto das importadas fica onde está)."""
    if not tem_historico(db): return
    db.execute('UPDATE historico_apple_faixas SET musica=? WHERE musica=?', (local, propria))
    r = db.execute('SELECT n FROM historico_apple_aplicado WHERE musica=?', (propria,)).fetchone()
    if not r or not r[0]: return
    a = r[0]
    db.execute('DELETE FROM historico_apple_aplicado WHERE musica=?', (propria,))
    db.execute('UPDATE contagens_importadas SET n = n - ? WHERE musica=?', (a, propria))
    db.execute('DELETE FROM contagens_importadas WHERE musica=? AND n <= 0', (propria,))
    db.execute('INSERT INTO contagens_importadas (musica, n) VALUES (?, ?)'
               ' ON CONFLICT(musica) DO UPDATE SET n = n + excluded.n', (local, a))
    db.execute('INSERT INTO historico_apple_aplicado (musica, n) VALUES (?, ?)'
               ' ON CONFLICT(musica) DO UPDATE SET n = n + excluded.n', (local, a))

def historico_apple(args):
    """fonoteca.py historico-apple PASTA [--ja-aplicado BASE_ANTES] [--ensaio]

    Guarda na base o histórico de um pedido de dados à Apple. PASTA é a
    «Apple Music Activity» do pedido, com o «Apple Music - Play History Daily
    Tracks.csv» e o «Apple Music Library Tracks.json» (ou o .json.zip). Um pedido
    entra uma vez. --ja-aplicado: uma cópia da base de antes de as audições
    deste pedido terem sido passadas à mão para as contagens_importadas; a
    diferença fica como já aplicada. --ensaio: mostra o que faria e não grava."""
    ensaio = '--ensaio' in args
    antes = None
    if '--ja-aplicado' in args:
        i = args.index('--ja-aplicado'); antes = args[i + 1]; del args[i:i + 2]
    args = [a for a in args if a != '--ensaio']
    if len(args) != 1: sys.exit(historico_apple.__doc__)
    pasta = args[0]
    csv_ = os.path.join(pasta, 'Apple Music - Play History Daily Tracks.csv')
    if not os.path.exists(csv_): sys.exit(f'Não encontro {csv_}.')
    import csv, zipfile
    linhas = list(csv.DictReader(open(csv_, encoding='utf-8-sig')))
    dias = [x['Date Played'] for x in linhas if x['Date Played']]
    if not dias: sys.exit('O histórico está vazio.')
    dia = lambda d: f'{d[:4]}-{d[4:6]}-{d[6:8]}'
    exportacao = dia(max(dias))
    bib = os.path.join(pasta, 'Apple Music Library Tracks.json')
    if os.path.exists(bib):
        biblioteca = json.load(open(bib, encoding='utf-8'))
    elif os.path.exists(bib + '.zip'):
        with zipfile.ZipFile(bib + '.zip') as z: biblioteca = json.loads(z.read(os.path.basename(bib)))
    else:
        biblioteca = []
        print('(sem a biblioteca: liga-se só pela loja e pelo nome)')
    nomes = {}
    for t in biblioteca:
        for k in ('Apple Music Track Identifier', 'Purchased Track Identifier', 'Audio Matched Track Identifier',
                  'Tag Matched Track Identifier'):
            if t.get(k): nomes.setdefault(str(t[k]), (nfc(t.get('Artist') or ''), nfc(t.get('Title') or ''), nfc(t.get('Album') or '')))

    db = sqlite3.connect(BASE, timeout=60)
    db.execute('PRAGMA foreign_keys = ON')
    executar_varios(db, HISTORICO)
    if db.execute('SELECT 1 FROM historico_apple WHERE exportacao=? LIMIT 1', (exportacao,)).fetchone():
        sys.exit(f'O pedido que acaba a {exportacao} já está na base.')
    if not ensaio:
        os.makedirs(ESTADO, exist_ok=True)
        copia = os.path.join(ESTADO, f'fonoteca-antes-historico-apple-{time.strftime("%Y%m%d-%H%M%S")}.sqlite')
        with sqlite3.connect(copia) as destino: db.backup(destino)
        print(f'cópia: {copia}')
    inteiro = lambda v: int(v) if (v or '').strip().lstrip('-').isdigit() else None
    db.executemany('INSERT INTO historico_apple VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)',
                   [(exportacao, x['Track Identifier'], x['Track Reference'] or None, x['Country'] or None,
                     x['Media type'] or None, dia(x['Date Played']), x['Hours'] or None, inteiro(x['Play Duration Milliseconds']),
                     x['End Reason Type'], x['Source Type'] or None, inteiro(x['Play Count']) or 0,
                     inteiro(x['Skip Count']), nfc(x['Track Description'] or '') or None)
                    for x in linhas if x['Track Identifier'] and x['Date Played']])
    for x in linhas:
        i = x['Track Identifier']
        if not i: continue
        a, t, b = nomes.get(i, (None, None, None))
        db.execute('INSERT INTO historico_apple_faixas (faixa, descricao, artista, titulo, album) VALUES (?,?,?,?,?)'
                   ' ON CONFLICT(faixa) DO UPDATE SET descricao=excluded.descricao,'
                   ' artista=COALESCE(excluded.artista, artista), titulo=COALESCE(excluded.titulo, titulo),'
                   ' album=COALESCE(excluded.album, album)',
                   (i, nfc(x['Track Description'] or '') or None, a or None, t or None, b or None))
    if antes:
        ja = dict(sqlite3.connect(f'file:{antes}?mode=ro', uri=True).execute('SELECT musica, n FROM contagens_importadas'))
        agora_ = dict(db.execute('SELECT musica, n FROM contagens_importadas'))
        dif = {m: n - ja.get(m, 0) for m, n in agora_.items() if n > ja.get(m, 0)}
        db.executemany('INSERT INTO historico_apple_aplicado (musica, n) VALUES (?, ?)'
                       ' ON CONFLICT(musica) DO UPDATE SET n = excluded.n', dif.items())
        print(f'já aplicado à mão: {sum(dif.values())} audições em {len(dif)} músicas')
    est = collections.Counter(); novas = []
    aplicar_historico(db, est, lambda m, n: novas.append((n, m)))
    fins = sum(inteiro(x['Play Count']) or 0 for x in linhas if x['End Reason Type'] == FIM_NATURAL and x['Media type'] != 'VIDEO')
    ligadas = db.execute("SELECT COUNT(DISTINCT f.faixa), COALESCE(SUM(h.n), 0) FROM historico_apple h"
                         " JOIN historico_apple_faixas f ON f.faixa = h.faixa WHERE f.musica IS NOT NULL AND h.exportacao=?"
                         " AND h.fim=? AND h.tipo != 'VIDEO'", (exportacao, FIM_NATURAL)).fetchone()
    faixas = db.execute('SELECT COUNT(*) FROM historico_apple_faixas').fetchone()[0]
    print(f'pedido até {exportacao}: {len(linhas)} linhas, {faixas} faixas, {fins} audições até ao fim')
    print(f'ligadas a músicas da fonoteca: {ligadas[0]} faixas, {ligadas[1]} audições; à espera: {fins - ligadas[1]}')
    for k, v in sorted(est.items()): print(f'    {k}: {v}')
    info = {m: (a, t, b) for m, a, t, b in db.execute('SELECT id, artista, titulo, album FROM musicas')}
    for n, m in sorted(novas, reverse=True)[:int(os.environ.get('N', 30))]:
        a, t, b = info.get(m, ('?', '?', '?'))
        print(f'  +{n:<4} {a} — {t}  [{b}]')
    if ensaio:
        db.rollback(); print('ensaio: nada gravado.')
    else:
        db.commit()
    return 0

# --- importar ----------------------------------------------------------------

def importar():
    db = sqlite3.connect(BASE)
    if db.execute('SELECT COUNT(*) FROM contagens_importadas').fetchone()[0]:
        sys.exit('As contagens já foram importadas.')
    chaves = collections.defaultdict(set)
    for mid, p in db.execute('SELECT musica, caminho FROM ficheiros WHERE caminho IS NOT NULL'):
        try: k = chave_musica(etiquetas(p))
        except Exception: continue
        if k: chaves[k].add(mid)
    cont = json.load(open(CONTAGENS))['contagens']
    soma = collections.Counter(); falhas = []
    for k, n in cont.items():
        if k.startswith('cd:'):
            _, c, f = k.split(':')
            r = db.execute('SELECT musica FROM faixas_cd JOIN discos ON discos.id=disco WHERE cddb=? AND faixa=?',
                           (c, int(f))).fetchone()
            alvo = {r[0]} if r else set()
        elif k.startswith('musica:'):
            alvo = chaves.get(k, set())
        else:  # um caminho: só como pista para chegar ao UUID
            r = db.execute('SELECT musica FROM ficheiros WHERE caminho=?', (nfc(k),)).fetchone()
            alvo = {r[0]} if r else set()
        if len(alvo) == 1: soma[next(iter(alvo))] += n
        else: falhas.append((n, len(alvo), k))
    db.executemany('INSERT INTO contagens_importadas VALUES (?,?)', soma.items())
    db.commit()
    print(f'importadas: {sum(soma.values())} reproduções em {len(soma)} músicas')
    print(f'por importar: {sum(n for n, _, _ in falhas)} reproduções em {len(falhas)} chaves')
    with open(os.path.join(RASCUNHOS, 'contagens_por_importar.tsv'), 'w') as o:
        for n, a, k in sorted(falhas, reverse=True): o.write(f'{n}\t{a}\t{k}\n')

# Uma excepção por apanhar sai com 70 (EX_SOFTWARE), não com o 1 do Python:
# para o tocaTintas, 1 é «correu, com problemas avisados» e conta como feito;
# 70 é «rebentou», e o que estava por registar volta a ser tentado. Em
# 2026-12-03 um TypeError no registo do Segredo saiu com 1 e o FSEvents deu as
# mudanças por vistas.
def _rebentou(tipo, valor, rasto):
    sys.__excepthook__(tipo, valor, rasto)
    if issubclass(tipo, KeyboardInterrupt): return
    sys.stdout.flush(); sys.stderr.flush()
    os._exit(70)

if __name__ == '__main__':
    sys.excepthook = _rebentou
    cmd = sys.argv[1] if len(sys.argv) > 1 else ''
    if cmd == 'construir': construir()
    elif cmd == 'etiquetar': etiquetar(sys.argv[2:])
    elif cmd == 'importar': importar()
    elif cmd == 'reconciliar' and len(sys.argv) == 4: sys.exit(reconciliar(sys.argv[2], sys.argv[3]))
    elif cmd == 'registar': sys.exit(registar(sys.argv[2:]))
    elif cmd == 'migrar': migrar()
    elif cmd == 'sincronizar-musica': sys.exit(sincronizar_musica())
    elif cmd == 'ouvir-musica' and len(sys.argv) == 9: sys.exit(ouvir_musica(*sys.argv[2:]))
    elif cmd == 'ligar-disco' and len(sys.argv) == 3: sys.exit(fundir_disco(sys.argv[2].lower()))
    elif cmd == 'consistencia': sys.exit(consistencia())
    elif cmd == 'historico-apple': sys.exit(historico_apple(sys.argv[2:]))
    else: sys.exit(__doc__)
