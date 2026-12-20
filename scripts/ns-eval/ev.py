import sys, glob, os, numpy as np, soundfile as sf
from scipy.signal import butter, sosfilt, resample_poly
from pesq import pesq
sr = 48000
hpf = lambda x: sosfilt(butter(2, 80, 'hp', fs=sr, output='sos'), x)
clean = hpf(sf.read('set/clean.wav', dtype='float64')[0])
fl = 960; nfr = len(clean) // fl
lv = lambda x: 10 * np.log10(np.mean(x[: nfr * fl].reshape(nfr, fl) ** 2, 1) + 1e-12)
cl = lv(clean); sp = cl > -40; pz = cl < -62
bands = [(80, 250), (250, 500), (500, 1000), (1000, 2000), (2000, 4000), (4000, 8000), (8000, 20000)]
def bandpow(x, mask):
    fr = x[: nfr * fl].reshape(nfr, fl)[mask] * np.hanning(fl)
    P = np.mean(np.abs(np.fft.rfft(fr, axis=1)) ** 2, 0); f = np.fft.rfftfreq(fl, 1 / sr)
    return np.array([P[(f >= a) & (f < b)].sum() for a, b in bands])
def align(y):
    lags = range(-200, 4000, 1); best = max(lags, key=lambda l: np.dot(np.roll(y, -l)[sr:9 * sr], clean[sr:9 * sr]))
    return np.roll(y, -best), best
def sisdr(r, e):
    a = np.dot(e, r) / np.dot(r, r); return 10 * np.log10(np.sum((a * r) ** 2) / np.sum((e - a * r) ** 2))
cb = bandpow(clean, sp)
print('方法/条件        延迟ms  SI-SDR  PESQ  停顿噪声dBFS(输入)  说话段各频带变化dB: ' + ' '.join(f'{a}-{b}' for a, b in bands))
conds = sys.argv[2].split(',') if len(sys.argv) > 2 else ['clean', 'fan48', 'fan36', 'hum48', 'hum36', 'hiss48', 'hiss36', 'office48', 'office36']
for m in sys.argv[1].split(','):
    for c in conds:
        p = f'out/{m}/{c}.wav' if m != 'input' else f'set/{c}.wav'
        y = sf.read(p, dtype='float64')[0]; y = hpf(y) if m == 'input' else y
        y, lag = align(y) if m != 'input' else (y, 0)
        inp = hpf(sf.read(f'set/{c}.wav', dtype='float64')[0])
        pq = pesq(16000, resample_poly(clean, 1, 3), resample_poly(y, 1, 3), 'wb')
        d = 10 * np.log10(bandpow(y, sp) / cb)
        print(f'{m:12s}{c:9s}{lag/48:6.1f} {sisdr(clean, y):6.1f} {pq:5.2f}   {np.mean(lv(y)[pz]):6.1f} ({np.mean(lv(inp)[pz]):5.1f})        ' + ' '.join(f'{v:+5.1f}' for v in d))
    print()
