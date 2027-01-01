import os
for v in('OMP_NUM_THREADS','VECLIB_MAXIMUM_THREADS','OPENBLAS_NUM_THREADS'):os.environ[v]='1'
import glob,re,numpy as np,soundfile as sf
from scipy.signal import stft,resample_poly
FPS=50
def env(x,sr,lo,hi):
    h=sr//100;f,t,Z=stft(x,sr,nperseg=1024,noverlap=1024-h,boundary=None);M=np.log1p(200*np.abs(Z[(f>=lo)&(f<hi)]))
    d=np.maximum(M[:,2:]-M[:,:-2],0).mean(0);e=d[:len(d)//2*2].reshape(-1,2).mean(1)
    n=101;m=np.convolve(e,np.ones(n)/n,'same');s=np.sqrt(np.convolve((e-m)**2,np.ones(n)/n,'same'))
    return (e-m)/(s+.2*s.mean()+1e-9)
def le(p):
    x,sr=sf.read(p,dtype='float32');x=x.mean(1);x=resample_poly(x,1,2);return x,sr//2
W=int(6*FPS);w=np.hanning(W);F=np.fft.rfftfreq(W,1/FPS);B=(F>=.6)&(F<=6)
def spec(e,ok=None):
    I=range(0,len(e)-W,W//4);S=np.array([np.fft.rfft(e[i:i+W]*w)[B] for i in I])
    return S if ok is None else (S,np.array([ok[i:i+W].mean()>.5 for i in I]))
def coer(V,A,g):
    n=min(len(V),len(A));k=g[:n];v=V[:n][k];a=A[:n][k]
    # em cada janela, quanto as duas batem juntas com o MESMO atraso ao longo da música
    c=np.abs((v*a.conj()).sum(0))**2/((abs(v)**2).sum(0)*(abs(a)**2).sum(0)+1e-12)
    p=(abs(a)**2).sum(0);return float((c*p).sum()/p.sum())   # pesa mais onde a viola tem pulso
D={}
for p in __import__('sys').argv[1:]:
    o=p.replace('(vocals)','(other)')
    if not os.path.exists(o):o=p.replace('(vocals)','(instrumental)')
    if not os.path.exists(o):continue
    v,sr=le(p);a,_=le(o);h=sr//FPS;n=len(v)//h;r=np.sqrt((v[:n*h].reshape(-1,h)**2).mean(1));ok=r>r.max()*10**(-30/20)
    ev=env(v,sr,200,4000);ea=[env(a,sr,55,220),env(a,sr,220,900),env(a,sr,900,5000)]
    m=min(len(ev),len(ok),len(ea[0]));ev=ev[:m]*ok[:m];V,g=spec(ev,ok[:m]);
    N=p.split('(')[0].split('/')[-1].strip('_');V,g=spec(ev,ok[:m]) if False else (None,None)
    ra=np.sqrt((a[:n*h].reshape(-1,h)**2).mean(1));nv=(r<r.max()*10**(-45/20))&(ra>ra.max()*.1);res=20*np.log10(np.sqrt((r[nv]**2).mean())/np.sqrt((ra[nv]**2).mean())) if nv.sum()>50 else np.nan
    bruto=env(v,sr,200,4000)[:m];ev=bruto*ok[:m];V,g=spec(ev,ok[:m])
    # atraso da voz em relação à viola (ms) e a mesma conta depois de juntar à voz um resto de viola a -30 dB
    A=[spec(e[:m]) for e in ea];c=[coer(V,x,g) for x in A];teto=np.mean([coer(A[0],A[2],np.ones(len(g),bool)),coer(A[1],A[2],np.ones(len(g),bool))])
    k=int(np.argmax(c));L=range(-12,13);cc=[float((ev[20+l:m-20+l]*ea[k][20:m-20]).mean()) for l in L];lag=1000*L[int(np.argmax(cc))]/FPS
    # só a parte da voz com nota: 300-1200 Hz contra os bordões, bandas que não se tocam
    e2=(env(v,sr,300,1200)[:m])*ok[:m];V2,_=spec(e2,ok[:m]);c2=coer(V2,A[0],g)
    pior=env(v[:len(a)]+a[:len(v)]*10**(-30/20),sr,200,4000)[:m]*ok[:m];V3,_=spec(pior,ok[:m]);c3=coer(V3,A[k],g)
    print(f'{N:22s} presa {max(c):.3f} | tecto (viola contra viola) {teto:.2f} | relativa {max(c)/teto:.2f} | resto de viola na voz {res:5.0f} dB | com mais resto a -30 dB {c3:.3f} | bandas separadas {c2:.3f} | voz a {lag:+.0f} ms',flush=True)
