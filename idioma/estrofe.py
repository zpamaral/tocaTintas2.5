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
casos=[('Janela Fechada',Q['Janela Fechada'],None,['minha rua']),('Nunca Jurei',Q['Nunca Jurei'],None,['antigamente','acordo agora'])]
for a,t,alvo in(('Amendoeira','na mesma rua',['fado alfacinha']),('Fernanda Maria','fado vit',['fado vict','povo que lavas','santo est']),('Amendoeira','balada',['tamanquinhas']),('Teresa de Noronha','fado corrido',['fado corrido']),('Amendoeira','rosa sem',['vou dar de beber'])):
    k=i_(a,t);casos.append((R[k][2],X[k],k,alvo))
def diz(m,r,k,alvo):
    if k is not None:r[k]=-1
    o=list(np.argsort(-r));print('  ',m,'| alvos:',[(n+1,round(r[j],2),R[j][1][:12]+' — '+R[j][2][:20]) for n,j in enumerate(o) if any(x in R[j][2].lower() for x in alvo) and j!=k][:5],'| 1.ºs:',[(round(r[j],2),R[j][1][:12]+' — '+R[j][2][:20]) for j in o[:4]],flush=True)
print([(x[1],x[2],x[3],len(X[i])) for i,x in enumerate(R) if 'minha rua' in x[2].lower()])
for n,q,k,alvo in casos:
    print(n);diz('inteira',todos(q,L)[0],k,alvo)
    for T in(24,40):diz(f'estrofe {T}s',estrofes(q,L,T),k,alvo)
'''
exec(s)
