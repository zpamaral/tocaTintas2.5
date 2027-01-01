import os,re,numpy as np
B=os.environ['CLAUDE_JOB_DIR']+'/tmp/';s=open(B+'mel.py').read();s=s[:s.index("J=[i for")]+'''
nb.set_num_threads(5)
@nb.njit(fastmath=True)
def pedaco(A,D):   # um pedaço de A onde quer que caiba em D, por tom
    n,m=len(A),len(D);out=np.zeros(12)-1
    for tom in range(12):
        p=np.zeros(m+1);t=np.zeros(m+1)
        for i in range(n):
            q=np.full(m+1,-1e9);u=np.zeros(m+1)
            for j in range(m):
                c=0.
                for k in range(12):c+=A[i,k]*D[j,(k+tom)%12]
                v=p[j];w=t[j]
                if p[j+1]-.25>v and i>0:v=p[j+1]-.25;w=t[j+1]
                if q[j]-.25>v:v=q[j]-.25;w=u[j]
                q[j+1]=v+c;u[j+1]=w+1
            p=q;t=u
        b=-1.
        for j in range(1,m+1):
            if t[j]>=.7*n and p[j]/max(t[j],n)>b:b=p[j]/max(t[j],n)
        out[tom]=b
    return out
@nb.njit(parallel=True)
def estrofes(A,L,T):   # média, no mesmo tom, dos pedaços de A em cada música
    r=np.zeros(len(L));P=list(range(5,max(6,len(A)-T-5),T//2))
    for i in nb.prange(len(L)):
        s=np.zeros(12)
        for a in P:s+=pedaco(A[a:a+T],L[i])
        r[i]=s.max()/len(P)
    return r
Q={'Janela Fechada':N(open(B+'med/q.cromas','rb').read()),'Nunca Jurei':N(open(B+'med/nj.cromas','rb').read())}
def i_(a,t):return next(i for i,x in enumerate(R) if a in x[1] and t in x[2].lower())

def esc(A,f):   # o mesmo, f vezes mais depressa
    n=int(len(A)/f);x=np.arange(n)*f;a=np.floor(x).astype(int);b=np.minimum(a+1,len(A)-1);w=(x-a)[:,None]
    y=((1-w)*A[a]+w*A[b]).astype(np.float32);return y/np.maximum(np.linalg.norm(y,axis=1,keepdims=True),1e-3)
AR=[i for i,x in enumerate(R) if x[2].lower()=='a minha rua'];print('as duas do Camané entre si:',round(mel(X[AR[0]],X[AR[1]])[0],2))
def prova(n,q,alvo,fora=None):
    M=[]
    for f in(.5,.63,.8,1,1.25,1.6,2):
        y=esc(q,f);r=estrofes(y,L,max(12,int(30/f)))
        M.append((r-np.median(r))/np.std(r))   # cada escala tem o seu acaso
    M=np.array(M);z=M.max(0)
    if fora is not None:z[fora]=-9
    o=list(np.argsort(-z));print(n,'| alvos',[(o.index(k)+1,round(z[k],1),'x%.2f'%(.5,.63,.8,1,1.25,1.6,2)[M[:,k].argmax()],R[k][1][:9]) for k in range(len(R)) if any(a in R[k][2].lower() for a in alvo) and k!=fora][:4]);print('    1.ºs',[(round(z[k],1),R[k][1][:14]+' — '+R[k][2][:22]) for k in o[:5]],flush=True)
prova('Janela Fechada',Q['Janela Fechada'],['a minha rua']);prova('A minha rua contra todos',X[AR[1]],['a minha rua'],AR[1])
q=Q['Janela Fechada'];print('A minha rua → Janela:',round(max(estrofes(esc(X[AR[1]],f),nb.typed.List([q]),20)[0] for f in(.5,.63,.8,1,1.25,1.6,2)),2),'; acaso, 100 outros fados → Janela:',np.round(np.quantile([max(estrofes(esc(X[k],f),nb.typed.List([q]),20)[0] for f in(.5,.63,.8,1,1.25,1.6,2)) for k in range(0,700,7)],[.5,.9,.99]),2))
prova('Nunca Jurei',Q['Nunca Jurei'],['antigamente','acordo agora'])
'''
exec(s)
