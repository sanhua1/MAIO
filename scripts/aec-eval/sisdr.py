import os, sys, numpy as np, soundfile as sf
from scipy.signal import resample_poly, correlate
def load16(p):
    x, sr = sf.read(p, dtype='float32')
    if x.ndim > 1: x = x.mean(axis=1)
    if sr != 16000: x = resample_poly(x, 16000, sr)
    return x.astype(np.float64)
def sisdr(ref, est):
    # 先对齐（模型可能有算法延迟），再算尺度不变 SDR
    seg = slice(16000, 8*16000)
    r = ref[seg]; best = (-1e9, 0)
    for lag in range(0, 1200, 4):
        e = est[16000+lag: 8*16000+lag]
        a = np.dot(e, r)/np.dot(r, r); t = a*r; n = e - t
        v = 10*np.log10(np.sum(t**2)/np.sum(n**2)+1e-12)
        if v > best[0]: best = (v, lag)
    return best
d = sys.argv[1]  # 诊断样本导出目录（~/Downloads/MAIO-回声诊断-<时间>/）
mic = load16(f'{d}/mic.wav')
for name, p in [('AEC3', f'{d}/aec.wav')] + [(m, f'/tmp/maio-exp/out/music-{m}.wav') for m in ['v1.3-4.8M','v1.2-1.3M','v1.4-aec-200K','aec3+v1.4','aec3+v1.3']]:
    v, lag = sisdr(mic, load16(p))
    print(f'{name:14s} 单独说话段 SI-SDR {v:5.1f} dB（相对原始麦克风，延迟 {lag/16:.1f} ms）')
