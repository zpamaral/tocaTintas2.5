# «redondinha»: brilho da voz, dureza dos ataques, tamanho dos saltos — só voz separada
import sys,numpy as np,librosa,warnings;warnings.filterwarnings('ignore')
for p in sys.argv[1:]:
    y,sr=librosa.load(p,sr=22050);h=256;r=librosa.feature.rms(y=y,frame_length=1024,hop_length=h)[0];ok=r>r.max()*10**(-25/20)
    S=np.abs(librosa.stft(y,n_fft=1024,hop_length=h))**2;f=librosa.fft_frequencies(sr=sr,n_fft=1024);n=min(S.shape[1],len(ok));S=S[:,:n];ok=ok[:n]
    est=10*np.log10(S[(f>=2000)&(f<5000)][:,ok].sum()/S[(f>=200)&(f<1000)][:,ok].sum())
    db=librosa.amplitude_to_db(r[:n],ref=r.max());k=5;sub=(db[k:]-db[:-k]);at=np.percentile(sub[ok[k:]&(sub>0)],90)/(k*h/sr*1000)*50
    f0,v,_=librosa.pyin(y,fmin=110,fmax=900,sr=sr,hop_length=512,frame_length=2048);m=12*np.log2(f0/440);ok2=v&~np.isnan(m)
    from scipy.ndimage import median_filter
    mm=np.round(median_filter(np.where(ok2,m,-99),9));N=[];c=None;t=0
    for x,o in zip(mm,ok2):
        if o and x==c:t+=1
        else:
            if c is not None and t>=6:N.append(c)
            c=x if o else None;t=1
    s=np.abs(np.diff(N));s=s[(s>0)&(s<=12)]
    q=m[ok2];print(f"{p.split('/')[-1][:3]} extensão 5–95 %: {np.percentile(q,95)-np.percentile(q,5):.1f} mt | 10–90 %: {np.percentile(q,90)-np.percentile(q,10):.1f} | salto médio {s.mean():.2f} mt, de 4 ou mais: {100*(s>=4).mean():.0f} % | estridência {est:.1f} dB | subida dos ataques {at:.1f} dB/50 ms",flush=True)
