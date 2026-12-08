#!/usr/local/bin/python3
"""As regras dos nomes de álbum e de artista têm duas implementações,
tocaTintas/ZPChaveDoAlbum.h e chave_comparavel/chave_do_album/chave_do_artista no
fonoteca.py. Este teste falha se
  1. algum caso de albuns.tsv ou artistas.tsv não der o que lá diz, numa ou noutra; ou
  2. as duas derem chaves diferentes para algum nome: os dos casos e, se o disco
     estiver montado, todos os álbuns e artistas da fonoteca e do mapa.
Uso: testar-albuns.py CAMINHO-DO-PROGRAMA-chaves-de-album"""
import sys, os, sqlite3, subprocess, importlib.util
sys.dont_write_bytecode = True   # não mexer no __pycache__ do fonoteca.py

aqui = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location('fonoteca', os.path.join(aqui, '..', 'fonoteca', 'fonoteca.py'))
argv, sys.argv = sys.argv, ['fonoteca.py']
fon = importlib.util.module_from_spec(spec); spec.loader.exec_module(fon)
sys.argv = argv

def ler_casos(ficheiro):
    casos = []
    for n, l in enumerate(open(os.path.join(aqui, ficheiro), encoding='utf-8'), 1):
        l = l.rstrip('\n')
        if not l.strip() or l.startswith('#'): continue
        p = l.split('\t')
        if len(p) < 3 or p[2] not in ('igual', 'diferente'): sys.exit(f'{ficheiro}:{n}: linha mal formada')
        casos.append((n, p[0], p[1], p[2] == 'igual'))
    return casos
casos, casos_art = ler_casos('albuns.tsv'), ler_casos('artistas.tsv')

nomes = {x for _, a, b, _ in casos + casos_art for x in (a, b)}
reais = 0
CDS = '/Volumes/amaral/Documents/CDs/'
for base, sql in (('.fonoteca.sqlite', 'SELECT album FROM musicas UNION SELECT artista FROM musicas'),
                  ('.mapa-do-catalogo.sqlite', 'SELECT album FROM faixas UNION SELECT artista FROM faixas')):
    if os.path.exists(CDS + base):
        db = sqlite3.connect(f'file:{CDS + base}?mode=ro', uri=True)
        novos = {r[0].replace('\n', ' ') for r in db.execute(sql) if r[0]}
        reais += len(novos); nomes |= novos
nomes = sorted(n for n in nomes if n.strip())

r = subprocess.run([argv[1]], input='\n'.join(nomes) + '\n', capture_output=True, text=True, check=True)
objc = dict(zip(nomes, (tuple(l.split('\t')) for l in r.stdout.split('\n') if l or False)))
if len(objc) != len(nomes): sys.exit(f'o programa deu {len(objc)} chaves para {len(nomes)} nomes')

erros = []
for n in nomes:
    py = (fon.chave_comparavel(n), fon.chave_do_album(n), fon.chave_do_artista(n))
    if py != objc[n]: erros.append(f'  «{n}»: fonoteca.py {py} ≠ ZPChaveDoAlbum.h {objc[n]}')
for n, a, b, igual in casos:
    for quem, ka, kb in (('fonoteca.py', fon.chave_do_album(a), fon.chave_do_album(b)), ('ZPChaveDoAlbum.h', objc[a][1], objc[b][1])):
        if (ka == kb) != igual:
            erros.append(f'  albuns.tsv:{n} ({quem}): «{a}» → {ka}, «{b}» → {kb}; devia ser {"igual" if igual else "diferente"}')
for n, a, b, igual in casos_art:
    for quem, ka, kb in (('fonoteca.py', fon.chave_do_artista(a), fon.chave_do_artista(b)), ('ZPChaveDoAlbum.h', objc[a][2], objc[b][2])):
        if (ka == kb) != igual:
            erros.append(f'  artistas.tsv:{n} ({quem}): «{a}» → {ka}, «{b}» → {kb}; devia ser {"igual" if igual else "diferente"}')
print(f'regras dos álbuns e artistas: {len(casos)} + {len(casos_art)} casos, {len(nomes)} nomes comparados ({reais} da fonoteca e do mapa)')
if erros:
    print('\n'.join(erros[:40]) + (f'\n  … e mais {len(erros) - 40}' if len(erros) > 40 else ''))
    sys.exit(1)
print('as duas implementações concordam')
