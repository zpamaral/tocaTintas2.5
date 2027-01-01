//
//  ZPOuvido.m
//

#define ACCELERATE_NEW_LAPACK
#import "ZPOuvido.h"
#import <Accelerate/Accelerate.h>
#import <math.h>

static const float kLonge = -1e9f, kTropeco = 0.25f;   // o preço de esticar um segundo

void ZPMelodiaPreparar(const float *x, int n, float *y) {
    float media[12] = { 0 };
    for (int t = 0; t < n; ++t) for (int k = 0; k < 12; ++k) media[k] += x[12 * t + k] / (float)n;
    for (int t = 0; t < n; ++t) {
        float q = 0;
        for (int k = 0; k < 12; ++k) { const float v = x[12 * t + k] - media[k]; y[12 * t + k] = v; q += v * v; }
        q = fmaxf(sqrtf(q), 1e-3f);
        for (int k = 0; k < 12; ++k) y[12 * t + k] /= q;
    }
}

// As semelhanças entre cada segundo de A e cada segundo de B, com B subido `tom` meios-tons.
static void ZPParecencas(const float *a, int n, const float *b, int m, int tom, float *c) {
    float *r = malloc((size_t)m * 12 * sizeof *r);
    for (int j = 0; j < m; ++j) for (int k = 0; k < 12; ++k) r[12 * j + k] = b[12 * j + (k + tom) % 12];
    cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasTrans, n, m, 12, 1, a, 12, r, 12, 0, c, m);
    free(r);
}

float ZPMelodiaInteira(const float *a, int n, const float *b, int m) {
    float melhor = -1, *c = malloc((size_t)n * (size_t)m * sizeof *c), *l = malloc(4 * (size_t)(m + 1) * sizeof *l);
    const int folga = MAX(m / 5, abs(n - m) + 8);
    for (int tom = 0; tom < 12; ++tom) {
        ZPParecencas(a, n, b, m, tom, c);
        float *p = l, *s = l + m + 1, *q = s + m + 1, *t = q + m + 1;
        for (int j = 0; j <= m; ++j) { p[j] = kLonge; s[j] = 0; }
        p[0] = 0;
        for (int i = 0; i < n; ++i) {
            for (int j = 0; j <= m; ++j) { q[j] = kLonge; t[j] = 0; }
            const int meio = (int)((long)i * m / n), fim = MIN(m, meio + folga);
            for (int j = MAX(0, meio - folga); j < fim; ++j) {
                float v = p[j], u = s[j];
                if (p[j + 1] - kTropeco > v) { v = p[j + 1] - kTropeco; u = s[j + 1]; }
                if (q[j] - kTropeco > v) { v = q[j] - kTropeco; u = t[j]; }
                q[j + 1] = v + c[(size_t)i * m + j]; t[j + 1] = u + 1;
            }
            float *x = p; p = q; q = x; x = s; s = t; t = x;
        }
        melhor = MAX(melhor, p[m] / MAX(s[m], 1));
    }
    free(c); free(l);
    return melhor;
}

float ZPMelodiaPorEstrofes(const float *a, int n, const float *b, int m, int estrofe) {
    float soma[12] = { 0 }, *c = malloc((size_t)n * (size_t)m * sizeof *c), *l = malloc(4 * (size_t)(m + 1) * sizeof *l);
    int pedacos = 0;
    for (int tom = 0; tom < 12; ++tom) {
        ZPParecencas(a, n, b, m, tom, c);
        pedacos = 0;
        for (int de = 5; de < MAX(6, n - estrofe - 5); de += estrofe / 2) {
            const int comprido = MIN(estrofe, n - de);
            if (comprido <= 0) break;
            float *p = l, *s = l + m + 1, *q = s + m + 1, *t = q + m + 1, melhor = -1;
            for (int j = 0; j <= m; ++j) p[j] = s[j] = 0;   // pode começar em qualquer sítio de B
            for (int i = 0; i < comprido; ++i) {
                q[0] = kLonge; t[0] = 0;
                const float *linha = c + (size_t)(de + i) * m;
                for (int j = 0; j < m; ++j) {
                    float v = p[j], u = s[j];
                    if (i > 0 && p[j + 1] - kTropeco > v) { v = p[j + 1] - kTropeco; u = s[j + 1]; }
                    if (q[j] - kTropeco > v) { v = q[j] - kTropeco; u = t[j]; }
                    q[j + 1] = v + linha[j]; t[j + 1] = u + 1;
                }
                float *x = p; p = q; q = x; x = s; s = t; t = x;
            }
            for (int j = 1; j <= m; ++j) if (s[j] >= 0.7f * comprido) melhor = MAX(melhor, p[j] / MAX(s[j], comprido));
            soma[tom] += melhor;
            ++pedacos;
        }
    }
    free(c); free(l);
    float melhor = -1;
    for (int tom = 0; tom < 12; ++tom) melhor = MAX(melhor, soma[tom] / MAX(pedacos, 1));
    return melhor;
}

BOOL ZPSoarA(const float *v, int n, int d, const BOOL *y, const int *parte, float *nota) {
    const int D = d + 1;
    double *X = malloc((size_t)n * D * sizeof *X), *A = malloc((size_t)D * D * sizeof *A), *b = malloc((size_t)D * sizeof *b);
    BOOL bem = X && A && b;
    for (int f = 0; f < 5 && bem; ++f) {
        int sim = 0, nao = 0, k = 0;
        for (int i = 0; i < n; ++i) if (parte[i] != f) { if (y[i]) ++sim; else ++nao; }
        if (!sim || !nao) { bem = NO; break; }
        memset(b, 0, (size_t)D * sizeof *b);
        for (int i = 0; i < n; ++i) {
            if (parte[i] == f) continue;
            const double peso = sqrt(0.5 / (y[i] ? sim : nao));   // os dois lados pesam o mesmo
            double *l = X + (size_t)k++ * D;
            for (int j = 0; j < d; ++j) l[j] = v[(size_t)i * d + j] * peso;
            l[d] = peso;
            cblas_daxpy(D, (y[i] ? 1 : -1) * peso, l, 1, b, 1);
        }
        cblas_dsyrk(CblasColMajor, CblasLower, CblasNoTrans, D, k, 1, X, D, 0, A, D);
        for (int j = 0; j < d; ++j) A[(size_t)j * D + j] += 1e-4;
        __LAPACK_int N = D, um = 1, info = 0;
        dposv_("L", &N, &um, A, &N, b, &N, &info);
        if (info) { bem = NO; break; }
        for (int i = 0; i < n; ++i) {
            if (parte[i] != f) continue;
            double s = b[d];
            for (int j = 0; j < d; ++j) s += b[j] * v[(size_t)i * d + j];
            nota[i] = (float)s;
        }
    }
    free(X); free(A); free(b);
    return bem;
}
