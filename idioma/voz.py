#!/usr/local/bin/python3 -P
"""voz.py — o que a voz faz, medido na pista da voz separada (Mel-RoFormer).

É a segunda camada do idioma dos estilos: a primeira (vectorizar medir) mede a
mistura; esta precisa da voz e do acompanhamento em ficheiros à parte.

    voz.py VOZ.flac ACOMPANHAMENTO.flac [mais pares…]   mede e mostra lado a lado
    voz.py --prova                                      prova-se com vozes sintéticas de medidas conhecidas

As alturas são relativas à nota central de cada voz, para se poderem comparar
homens com mulheres. O que cada medida quer dizer está em MEDIDAS.
"""
import json, os, sys
import numpy as np
import librosa
from scipy.ndimage import median_filter
from scipy.signal import savgol_filter

SR, HOP = 22050, 256
FPS = SR / HOP

MEDIDAS = [
    ("tessitura", "meios-tons entre a nota grave e a aguda (5 % a 95 %)"),
    ("cantado", "% do tempo com voz"),
    ("a_sos", "% da voz em que o acompanhamento quase se cala"),
    ("vibrato", "% das notas longas com vibrato"),
    ("vibrato_hz", "oscilações por segundo"),
    ("vibrato_cent", "largura do vibrato, em cêntimos para cada lado"),
    ("voltinhas", "mudanças de nota por segundo de voz, dentro da mesma frase"),
    ("portamento", "% da voz a deslizar entre notas"),
    ("nota_longa", "a duração da nota longa (90 % das notas são mais curtas), em segundos"),
    ("dinamica", "dB entre o piano e o forte da voz"),
    ("atraso", "ms do ataque da voz em relação ao ataque mais próximo do acompanhamento (+ é atrás)"),
    # Por validar: a 2026-12-31, a voz de uma «Gaivota» contra a viola de outra deu
    # 128 ms, e contra a sua própria 116. O ataque mais próximo não chega para dizer
    # o rubato; é preciso o pulso da viola.
    ("solta", "ms: quanto esse atraso varia (POR VALIDAR: não se distingue do acaso)"),
]


def altura(y):
    f0, vozeado, prob = librosa.pyin(y, fmin=75, fmax=1000, sr=SR, hop_length=HOP, frame_length=1024, resolution=0.1)
    c = 1200 * np.log2(np.where(vozeado & (prob > 0.3), f0, np.nan) / 440.0)
    return c


def nivel(y, n):
    r = librosa.feature.rms(y=y, frame_length=1024, hop_length=HOP)[0]
    r = np.pad(r, (0, max(0, n - len(r))))[:n]
    return 20 * np.log10(r + 1e-7)


def troços(m, minimo):
    d = np.diff(np.r_[0, m.astype(int), 0])
    return [(a, b) for a, b in zip(np.where(d == 1)[0], np.where(d == -1)[0]) if b - a >= minimo]


def medir(voz, acomp):
    n = min(len(voz), len(acomp))
    voz, acomp = voz[:n], acomp[:n]
    c = altura(voz)
    db, dba = nivel(voz, len(c)), nivel(acomp, len(c))
    forte = np.percentile(db, 98)
    # Numa mudança de nota ligada, o detector perde a altura por uns instantes.
    # Se o som não baixa, a voz não parou: une-se. Uma consoante baixa-o, e separa.
    for a, b in troços(np.isnan(c), 1):
        if a > 2 and b + 2 < len(c) and b - a <= 0.12 * FPS and db[a:b].min() > min(db[a - 1], db[b]) - 6:
            c[a:b] = np.where(np.arange(b - a) < (b - a) / 2, c[a - 1], c[b])
    canta = np.isfinite(c) & (db > forte - 40)
    r = {}
    if canta.sum() < 5 * FPS:
        return None
    centro = np.median(c[canta])
    r["tessitura"] = (np.percentile(c[canta], 95) - np.percentile(c[canta], 5)) / 100
    r["cantado"] = 100 * canta.mean()
    r["a_sos"] = 100 * np.mean(dba[canta] < np.percentile(dba, 95) - 25)
    r["dinamica"] = np.percentile(db[canta], 95) - np.percentile(db[canta], 10)

    notas = longas = comvib = desliza = mudancas = 0
    hz, largura, duracoes = [], [], []
    for a, b in troços(canta, int(0.12 * FPS)):
        x = c[a:b].copy()
        # A linha da melodia sem o vibrato: média de um quinto de segundo.
        k = max(5, int(0.2 * FPS) | 1)
        liso = savgol_filter(median_filter(x, 5), min(k, (len(x) - 1) | 1), 1) if len(x) > k else median_filter(x, 5)
        vel = np.abs(np.gradient(liso)) * FPS          # cêntimos por segundo
        parado = vel < 500
        desliza += np.sum(~parado)
        ultima = None
        for p, q in troços(parado, int(0.07 * FPS)):
            alt = np.median(liso[p:q])
            if ultima is not None and abs(alt - ultima) >= 70:
                mudancas += 1
            if ultima is None or abs(alt - ultima) >= 70:
                ultima = alt
            duracoes.append((q - p) / FPS)
            if q - p < 0.4 * FPS:
                continue
            longas += 1
            y = x[p:q] - liso[p:q]
            y = (y - y.mean()) * np.hanning(len(y))
            e = np.abs(np.fft.rfft(y, 1024)) ** 2
            f = np.fft.rfftfreq(1024, 1 / FPS)
            banda = (f >= 3.5) & (f <= 9)
            pico = f[banda][np.argmax(e[banda])]
            perto = np.abs(f - pico) < 1.5
            amp = np.sqrt(2) * np.std(x[p:q] - liso[p:q])
            # Vibrato: um pico só entre 3,5 e 9 Hz, com mais de 15 cêntimos.
            if e[perto].sum() > 0.5 * e[f > 1.5].sum() and amp > 15:
                comvib += 1
                hz.append(pico)
                largura.append(amp / ganho_do_alisamento(pico))
    voz_s = canta.sum() / FPS
    r["vibrato"] = 100 * comvib / max(longas, 1)
    r["vibrato_hz"] = float(np.median(hz)) if hz else np.nan
    r["vibrato_cent"] = float(np.median(largura)) if largura else np.nan
    r["voltinhas"] = mudancas / voz_s
    r["portamento"] = 100 * desliza / canta.sum()
    r["nota_longa"] = float(np.percentile(duracoes, 90)) if duracoes else np.nan

    # O rubato: os ataques da voz contra os do acompanhamento.
    av = librosa.onset.onset_detect(y=voz, sr=SR, hop_length=HOP, units="time")
    aa = librosa.onset.onset_detect(y=acomp, sr=SR, hop_length=HOP, units="time")
    def sobe(t):   # um ataque faz o som subir; o detector também dispara no fim das notas
        q = int(t * FPS)
        antes, depois = db[max(q - int(0.08 * FPS), 0):q], db[q:q + int(0.1 * FPS)]
        return len(antes) > 0 and len(depois) > 0 and depois.max() > antes.min() + 6 and depois.mean() > antes.mean() and canta[q:q + int(0.15 * FPS)].any()
    av = np.array([t for t in av if sobe(t)])
    if len(av) > 20 and len(aa) > 20:
        d = np.array([(t - aa)[np.argmin(np.abs(t - aa))] for t in av]) * 1000
        d = d[np.abs(d) < 250]
        r["atraso"], r["solta"] = float(np.median(d)), float(np.percentile(d, 75) - np.percentile(d, 25))
    else:
        r["atraso"] = r["solta"] = np.nan
    r["centro_hz"] = 440 * 2 ** (centro / 1200)
    r["ataques_da_voz"] = len(av)
    return {k: float(v) for k, v in r.items()}


def ganho_do_alisamento(f):
    """O alisamento come parte do vibrato; diz quanto sobra a uma frequência."""
    k = max(5, int(0.2 * FPS) | 1)
    t = np.arange(k * 9) / FPS
    y = np.sin(2 * np.pi * f * t)
    s = y - savgol_filter(y, k, 1)
    return max(np.std(s[k:-k]) / np.std(y[k:-k]), 0.2)


def sintetica(vib_hz=0.0, vib_cent=0.0, notas_s=2.0, atraso=0.0, segundos=40, ligadas=False):
    t = np.arange(int(SR * segundos)) / SR
    passo = 1 / notas_s
    escala = np.array([0, 200, 400, 500, 700, 500, 400, 200])
    i = np.floor((t - atraso) / passo).astype(int)
    c = escala[i % 8].astype(float) + vib_cent * np.sin(2 * np.pi * vib_hz * t)
    f = 261.6 * 2 ** (c / 1200)
    fase = 2 * np.pi * np.cumsum(f) / SR
    dentro = ((t - atraso) % passo) / passo
    env = np.minimum(dentro * passo / 0.01, 1) * np.exp(-0.6 * dentro)
    env *= np.clip((passo - 0.07 - dentro * passo) / 0.05, 0, 1)   # a consoante antes de cada nota, sem estalido
    if ligadas:   # uma sílaba só por várias notas
        env = np.ones_like(t)
    env[(t % 8) > 7.5] = 0
    voz = 0.2 * env * sum(np.sin(k * fase) / k for k in range(1, 6))
    w = (t % passo)
    ac = 0.2 * np.exp(-w * 8) * sum(np.sin(2 * np.pi * 130.8 * k * t) / k for k in range(1, 6))
    return voz.astype(np.float32), ac.astype(np.float32)


def prova():
    ok = True
    for nome, kw, espera in [
        ("sem vibrato", {}, {"vibrato": (0, 10)}),
        ("vibrato de 6 Hz, 50 cêntimos", dict(vib_hz=6, vib_cent=50, notas_s=1.0), {"vibrato": (80, 100), "vibrato_hz": (5.6, 6.4), "vibrato_cent": (40, 60)}),
        ("duas notas ligadas por segundo", dict(notas_s=2.0, ligadas=True), {"voltinhas": (1.5, 2.2), "tessitura": (5, 7.5)}),
        ("duas notas por segundo, cada uma com a sua sílaba", dict(notas_s=2.0), {"voltinhas": (0, 0.3)}),
        ("80 ms atrás", dict(atraso=0.08), {"atraso": (55, 105)}),
    ]:
        r = medir(*sintetica(**kw))
        for m, (a, b) in espera.items():
            bem = a <= r[m] <= b
            ok &= bem
            print(f"{'✓' if bem else '✗'} {nome}: {m} = {r[m]:.1f} (entre {a} e {b})")
    return 0 if ok else 1


def main(a):
    if a == ["--prova"]:
        return prova()
    if len(a) < 2 or len(a) % 2:
        print(__doc__, file=sys.stderr)
        return 2
    rs = []
    for v, c in zip(a[::2], a[1::2]):
        rs.append(medir(*(librosa.load(x, sr=SR, mono=True)[0] for x in (v, c))))
    print(json.dumps([{"ficheiro": os.path.basename(v), **(r or {})} for v, r in zip(a[::2], rs)], ensure_ascii=False), file=sys.stderr)
    for m, que in MEDIDAS:
        print(f"{m:13s}" + "".join(f"{r[m]:9.1f}" if r else "        —" for r in rs) + f"   {que}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
