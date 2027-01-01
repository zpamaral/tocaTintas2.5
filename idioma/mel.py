import sqlite3,numpy as np,numba as nb,time
c=sqlite3.connect('file:/Volumes/amaral/Documents/CDs/.fonoteca.sqlite?mode=ro',uri=True)
R=c.execute("""select m.id,m.artista,m.titulo,m.album,d.cromas,d.pulso,d.rubato from musicas m join ficheiros f on f.musica=m.id join generos g on g.caminho=f.caminho join medidas d on d.musica=m.id where (g.genero='Fado' or m.artista like '%Amendoeira%') and length(d.cromas)>=240 group by m.id""").fetchall()
def N(b):
    x=np.frombuffer(b,np.uint8).reshape(-1,12).astype(np.float32);x=x-x.mean(0);return x/np.maximum(np.linalg.norm(x,axis=1,keepdims=True),1e-3)
X=[N(r[4]) for r in R]
@nb.njit(fastmath=True)
def mel(A,B):
    n,m=len(A),len(B);best=-1.;bt=0
    for tom in range(12):
        C=np.zeros((n,m),np.float32)
        for k in range(12):
            kk=(k+tom)%12
            for i in range(n):
                a=A[i,k]
                for j in range(m):C[i,j]+=a*B[j,kk]
        p=np.full(m+1,-1e9);s=np.zeros(m+1);p[0]=0
        for i in range(n):
            q=np.full(m+1,-1e9);t=np.zeros(m+1);ce=i*m//n;f=max(m//5,abs(n-m)+8)
            for j in range(max(0,ce-f),min(m,ce+f)):
                v=p[j];u=s[j]
                if p[j+1]-.25>v:v=p[j+1]-.25;u=s[j+1]
                if q[j]-.25>v:v=q[j]-.25;u=t[j]
                q[j+1]=v+C[i,j];t[j+1]=u+1
            p=q;s=t
        v=p[m]/max(s[m],1)
        if v>best:best=v;bt=tom
    return best,bt
@nb.njit(parallel=True)
def todos(A,L):
    r=np.zeros(len(L));t=np.zeros(len(L),np.int64)
    for i in nb.prange(len(L)):r[i],t[i]=mel(A,L[i])
    return r,t
L=nb.typed.List(X);t0=time.time()
J=[i for i,r in enumerate(R) if 'Amendoeira' in r[1]];tudo=[]
for i in J:
    r,t=todos(X[i],L)
    o=[k for k in np.argsort(-r) if k!=i and 'Amendoeira' not in R[k][1]]
    tudo+=[r[k] for k in o]
    print(f"{R[i][2][:32]:33s}",' · '.join(f"{r[k]:.2f} {R[k][1][:18]} — {R[k][2][:26]}" for k in o[:3]),flush=True)
    if time.time()-t0>130:print('parei a tempo');break
print('todos os pares: 50/97/99,5 %',np.round(np.percentile(tudo,[50,97,99.5]),3),len(tudo),round(time.time()-t0),'s')
