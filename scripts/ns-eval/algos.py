import numpy as np
from scipy.special import exp1
N, H = 1024, 512
win = np.sqrt(0.5 * (1 - np.cos(2 * np.pi * np.arange(N) / N)))

def stft_run(x, frame_fn):
    """sqrt-Hann 50% 重叠，与 RealFFT 相同；frame_fn(X复数谱) -> 增益后的谱"""
    L = len(x); x = np.concatenate([x, np.zeros(N)])
    y = np.zeros(len(x) + N); buf = np.zeros(N)
    for i in range(0, L + H, H):
        buf = np.concatenate([buf[H:], x[i:i + H]])  # 覆盖原信号 [i-H, i+H)
        y[i: i + N] += np.fft.irfft(frame_fn(np.fft.rfft(buf * win)), N) * win  # y 下标 = 原位置 + H
    return y[H: H + L]  # 去掉算法延迟，便于对齐比较

# ---------- 现有 SpectralDenoiser 的移植（自适应 / 指纹模式） ----------
def preset(s):
    lerp = lambda a, b, t: a + (b - a) * t
    if s <= .55: t = s / .55; return lerp(.9, 2, t), lerp(.26, .08, t), lerp(.45, .65, t)
    t = (s - .55) / .45; return lerp(2, 3.4, t), lerp(.08, .025, t), lerp(.65, .8, t)

def current(x, strength=.55, profile=None, tracker='mcra', xi_h1_db=15.):
    alpha, floor, smooth = preset(strength)
    st = dict(init=False, cnt=0)
    K = N // 2 + 1
    prevG = np.ones(K); prevClean = np.zeros(K)
    def fn(X):
        P = np.abs(X) ** 2
        S = P.copy(); S[1:-1] = .2 * P[:-2] + .6 * P[1:-1] + .2 * P[2:]
        if tracker == 'spp':
            Yp = np.maximum(S, 1e-12)
            if not st['init']:
                st.update(init=True, psd=Yp.copy(), pbar=np.zeros(K), n=0)
            st['n'] += 1
            lam = st['psd']; xh = 10 ** (xi_h1_db / 10)
            p = 1 / (1 + (1 + xh) * np.exp(-np.minimum(Yp / lam * xh / (1 + xh), 50)))
            st['pbar'] = .9 * st['pbar'] + .1 * p
            p = np.where(st['pbar'] > .99, np.minimum(p, .99), p)
            st['psd'] = .86 * lam + .14 * ((1 - p) * Yp + p * lam)
            if st['n'] < 12: st['psd'] = np.minimum(st['psd'], Yp)
        elif not st['init']:
            p = np.maximum(S, 1e-12)
            st.update(init=True, cnt=1, sm=p.copy(), mn=p.copy(), mt=p.copy(), psd=p.copy())
        else:
            reset = st['cnt'] % 80 == 0; st['cnt'] += 1
            p = np.maximum(S, 1e-12); s = .8 * st['sm'] + .2 * p; st['sm'] = s
            if reset: st['mn'] = np.minimum(st['mt'], s); st['mt'] = s.copy()
            else: st['mn'] = np.minimum(st['mn'], s); st['mt'] = np.minimum(st['mt'], s)
            sp = np.where(s / np.maximum(st['mn'], 1e-12) > 2.5, .96, .15)
            a = sp + (1 - sp) * .85
            st['psd'] = a * st['psd'] + (1 - a) * p
        noise = np.maximum(profile if profile is not None else st['psd'], 1e-12)
        postP = np.maximum(S, 1e-12)
        post = np.maximum(postP / noise - 1, 0)
        prior = .78 * prevClean / noise + .22 * post
        wg = prior / (prior + alpha * .55)
        sg = np.sqrt(np.maximum(1 - alpha * noise / postP, 0))
        g = np.maximum(np.minimum(wg, sg), floor)
        dn = g < prevG
        g[dn] = smooth * prevG[dn] + (1 - smooth) * g[dn]
        prevG[:] = g; prevClean[:] = g * g * postP
        return X * g
    return stft_run(x, fn)

def build_profile(noise_only):
    """NoiseProfileBuilder：去掉能量最高 25% 帧后的平均功率谱"""
    frames = [np.abs(np.fft.rfft(noise_only[i:i + N] * win)) ** 2 for i in range(0, len(noise_only) - N, H)]
    e = np.array([f.sum() for f in frames]); keep = np.argsort(e)[: max(1, int(len(e) * .75))]
    return np.mean([frames[i] for i in keep], axis=0)

# ---------- 新方案：SPP-MMSE 噪声估计 + OM-LSA 增益 + 衰减上限 ----------
def new(x, atten_db=18., profile=None, track_tc=None, dd=.97, q=.5, xi_h1_db=15., cepstral=True):
    K = N // 2 + 1
    xi_h1 = 10 ** (xi_h1_db / 10); gmin = 10 ** (-atten_db / 20)
    a_n = .86  # 噪声平滑（Gerkmann: 0.8 @16 ms hop → 10.7 ms hop）
    st = dict(n=0)
    lam = None; pbar = np.zeros(K); prevA2 = np.zeros(K); cep_prev = None
    def fn(X):
        nonlocal lam, pbar, prevA2, cep_prev
        Y = np.abs(X) ** 2 + 1e-12
        st['n'] += 1
        if lam is None:
            lam = profile.copy() if profile is not None else Y.copy()
        if profile is None or True:
            # 后验 SPP（固定先验，Gerkmann & Hendriks 2012）
            p = 1 / (1 + (1 + xi_h1) * np.exp(-np.minimum(Y / lam * xi_h1 / (1 + xi_h1), 50)))
            pbar = .9 * pbar + .1 * p
            p = np.where(pbar > .99, np.minimum(p, .99), p)
            En = (1 - p) * Y + p * lam
            new_lam = a_n * lam + (1 - a_n) * En
            lam = np.maximum(new_lam, profile * .5) if profile is not None else new_lam
            if st['n'] < 12: lam = np.minimum(lam, Y) if profile is None else lam
        gamma = np.minimum(Y / lam, 1e4)
        xi = dd * prevA2 / lam + (1 - dd) * np.maximum(gamma - 1, 0)
        xi = np.maximum(xi, 10 ** (-25 / 10))
        v = xi / (1 + xi) * gamma
        gH1 = xi / (1 + xi) * np.exp(.5 * exp1(np.maximum(v, 1e-8)))
        gH1 = np.minimum(gH1, 1.0)
        # 语音存在概率（OM-LSA，固定先验缺席概率 q）
        ps = 1 / (1 + q / (1 - q) * (1 + xi) * np.exp(-np.minimum(v, 50)))
        g = gH1 ** ps * gmin ** (1 - ps)
        if cepstral:
            g = cep_smooth(g)
        g = np.clip(g, gmin, 1)
        prevA2 = (gH1 ** 2) * Y
        return X * g
    # 时间倒谱平滑（Breithaupt, Gerkmann & Martin 2008）：只平滑非基音的高倒谱分量
    def cep_smooth(g):
        nonlocal cep_prev
        c = np.fft.irfft(np.log(np.maximum(g, 1e-6)), N)[: K]
        if cep_prev is None: cep_prev = c.copy()
        beta = np.full(K, .97)  # 高倒谱：重平滑（压音乐噪声）
        beta[:6] = .2            # 包络
        # 基音倒谱 48000/400..48000/70 → 120..686，取峰值附近保留
        lo, hi = 120, min(686, K - 1)
        pk = lo + np.argmax(c[lo:hi])
        if c[pk] > .2: beta[max(pk - 2, 0): pk + 3] = .2
        c = beta * cep_prev + (1 - beta) * c
        cep_prev = c.copy()
        full = np.concatenate([c, c[-2:0:-1]])
        return np.exp(np.fft.rfft(full).real)
    return stft_run(x, fn)
