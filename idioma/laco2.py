import re
s=open('sotaque.py').read();s=s[:s.index('q=cross_val')]+'''
import sqlite3
l=sqlite3.connect('laco.sqlite').execute("select m.faixa,m.titulo,a.vector from musicas m join assinaturas a on a.musica=m.id and a.modelo like '%15x%-18%' order by 1").fetchall();W=np.array([np.frombuffer(x[2],'<f2') for x in l],np.float32)
def mk():return LogisticRegression(C=20,max_iter=300,class_weight='balanced')
q=cross_val_predict(mk(),V,y,groups=a,cv=GroupKFold(5),method='decision_function',n_jobs=5);ref=np.sort(q[y]);w=mk().fit(V,y).decision_function(W)
p=100*np.searchsorted(ref,w)/len(ref);t=np.array([bool(re.search('fado|alexandrino',x[1],re.I)) for x in l])
for k in np.argsort(-p):print(f'{p[k]:3.0f}',l[k][0],l[k][1],'  ◆' if t[k] else '')
from sklearn.metrics import roc_auc_score
print('área tradicionais/resto',round(roc_auc_score(t,w),2),'medianas',np.median(p[t]),np.median(p[~t]))
'''
exec(s)
