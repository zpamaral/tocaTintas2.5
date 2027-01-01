"""pulso.py — o pulso de quem marca o compasso, e a voz contra ele.

O compasso tira-se do acompanhamento: ouvem-se três regiões (bordões, meio,
agudos) e fica a que bate com mais regularidade. No fado são quase sempre os
bordões da viola, mas pode ser um contrabaixo, uma bateria ou um piano.
"""
import numpy as np
import librosa
from scipy.signal import butter, sosfiltfilt

SR, HOP = 22050, 128
FPS = SR / HOP
REGIOES = {"bordões (55–220 Hz)": (55, 220), "meio (220–900 Hz)": (220, 900), "agudos (900–5000 Hz)": (900, 5000)}


def ataques(y, lo, hi):
    """A curva dos ataques numa região: a subida do nível, em dB."""
    x = sosfiltfilt(butter(4, (lo, hi), "bandpass", fs=SR, output="sos"), y)
    n = 1024 if lo < 200 else 512
    e = librosa.feature.rms(y=x, frame_length=n, hop_length=HOP)[0]
    db = 20 * np.log10(e + np.percentile(e, 95) * 1e-2)
    k = int(0.02 * FPS)
    s = np.maximum(np.r_[np.zeros(k), db[k:] - db[:-k]], 0)
    return s / (s.std() + 1e-9)


def periodo(o):
    """O período (em quadros) que mais se repete, e quão marcado é (0 a 1)."""
    x = o - o.mean()
    n = 1 << int(np.ceil(np.log2(2 * len(x))))
    ac = np.fft.irfft(np.abs(np.fft.rfft(x, n)) ** 2)[: int(3 * FPS)]
    ac /= ac[0]
    d = np.arange(int(0.3 * FPS), int(1.2 * FPS))
    v = (ac[d] + 0.5 * ac[2 * d]) * np.exp(-0.5 * (np.log2(d / FPS / 0.6) / 0.9) ** 2)
    m = d[np.argmax(v)]
    return m, float(ac[m])


def batidas(o, P, rigidez=60.0):
    """As batidas: o caminho que apanha os ataques sem fugir muito do período,
    que pode ir mudando aos poucos (o acompanhador também estica)."""
    o = np.convolve(o, np.hanning(7) / np.hanning(7).sum(), "same")
    C, volta = np.zeros(len(o)), np.full(len(o), -1)
    d = np.arange(int(P * 0.6), int(P * 1.6))
    custo = -rigidez * np.log(d / P) ** 2
    for t in range(len(o)):
        a = t - d
        ok = a >= 0
        C[t] = o[t]
        if ok.any():
            v = C[a[ok]] + custo[ok]
            k = np.argmax(v)
            if v[k] > 0:
                C[t] += v[k]
                volta[t] = a[ok][k]
    t = len(o) - int(P) + int(np.argmax(C[-int(P):]))
    b = []
    while t >= 0:
        b.append(t)
        t = volta[t]
    return np.array(b[::-1]) / FPS


def compasso(acomp):
    """Quem marca, as batidas (s) e o valor metronómico."""
    melhor = None
    for nome, (lo, hi) in REGIOES.items():
        o = ataques(acomp, lo, hi)
        P, forca = periodo(o)
        if melhor is None or forca > melhor[1]:
            melhor = (nome, forca, o, P)
    nome, forca, o, P = melhor
    b = batidas(o, P)
    iv = np.diff(b)
    # O metrónomo: a batida típica numa vizinhança de 16, sem os solavancos.
    metro = np.array([np.median(iv[max(0, i - 8): i + 8]) for i in range(len(iv))])
    return dict(quem=nome, forca=forca, batidas=b, bpm=60 / np.median(iv),
                anda=100 * (np.percentile(iv / metro, 84) - np.percentile(iv / metro, 16)) / 2)


def fases(t, b):
    """Onde cai cada instante dentro da batida, de 0 a 1."""
    i = np.clip(np.searchsorted(b, t, "right") - 1, 0, len(b) - 2)
    f = (t - b[i]) / (b[i + 1] - b[i])
    return f[(t >= b[0]) & (t < b[-1])]


def concentracao(f):
    """Quão juntos caem os ataques, no tempo, no meio ou nos quartos dele (0 a 1)."""
    return max(abs(np.mean(np.exp(2j * np.pi * k * f))) for k in (1, 2, 3, 4))


def voz_contra_pulso(av, acomp, ensaios=300):
    c = compasso(acomp)
    b = c["batidas"]
    f = fases(av, b)
    c["presa"] = concentracao(f)
    # O acaso: a mesma voz, empurrada no tempo por um bocado à sorte.
    rng = np.random.default_rng(1)
    dur = b[-1] - b[0]
    nada = [concentracao(fases(b[0] + (av - b[0] + s) % dur, b)) for s in rng.uniform(5, dur - 5, ensaios)]
    c["acaso"] = float(np.median(nada))
    c["p"] = float((1 + sum(x >= c["presa"] for x in nada)) / (ensaios + 1))
    # A frase: para cada uma, a que distância da batida (ou da meia) ela anda.
    c["k"] = max((1, 2, 3, 4), key=lambda k: abs(np.mean(np.exp(2j * np.pi * k * f))))
    c["n"] = len(f)
    c["fase"] = float(np.angle(np.mean(np.exp(2j * np.pi * c["k"] * f))) / (2 * np.pi * c["k"]) * 60000 / c["bpm"])
    return c
