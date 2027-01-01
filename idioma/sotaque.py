import sqlite3,numpy as np,re
from sklearn.linear_model import LogisticRegression
from sklearn.model_selection import GroupKFold,cross_val_predict
c=sqlite3.connect('file:/Volumes/amaral/Documents/CDs/.fonoteca.sqlite?mode=ro',uri=True)
L=c.execute("select g.genero,m.artista,m.titulo,m.album,a.vector from musicas m join ficheiros f on f.musica=m.id join generos g on g.caminho=f.caminho join assinaturas a on a.musica=m.id and a.modelo like '%15x%-18%' group by m.id").fetchall()
y=np.array([l[0]=='Fado' for l in L]);a=np.array([re.split(r'[;,&]| feat| with ',l[1])[0].strip().lower() for l in L]);V=np.array([np.frombuffer(l[4],'<f2') for l in L],np.float32)
q=cross_val_predict(LogisticRegression(C=20,max_iter=300,class_weight='balanced'),V,y,groups=a,cv=GroupKFold(5),method='decision_function',n_jobs=5)
ref=np.sort(q[y]);P=lambda v:100*np.searchsorted(ref,v)/len(ref)   # lugar entre as faixas de género Fado
print(len(L),'faixas;',y.sum(),'de fado; percentil entre o fado: 0 = soa menos a fado, 100 = mais')
for n in('amália rodrigues','camané','carlos do carmo','alfredo marceneiro','fernando maurício','maria teresa de noronha','joana amendoeira','kátia guerreiro','mafalda arnauth','mísia','mariza','ana moura','carminho','dulce pontes'):
    i=[k for k in np.where(np.char.startswith(a.astype(str),n))[0] if y[k] or n in('carminho','dulce pontes')]
    if i:p=P(q[i]);print(f'{n:26s}{len(i):4d} mediana {np.median(p):3.0f}  meio entre {np.percentile(p,25):3.0f} e {np.percentile(p,75):3.0f}')
print()
for k,l in enumerate(L):
    if re.search(r'barco negro|formig',l[2],re.I) or l[1].startswith('Mariza') or (l[1].startswith('Ana Moura') and 'Público' in l[3]):print(round(P(q[k])),l[1][:22],'—',l[2][:42],'·',l[3][:38],'·',l[0])
