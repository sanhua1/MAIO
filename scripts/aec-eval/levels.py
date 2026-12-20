import os, sys, numpy as np, soundfile as sf
from scipy.signal import resample_poly
def load16(p, stereo_mix=True):
    x, sr = sf.read(p, dtype='float32')
    if x.ndim > 1: x = x.mean(axis=1)
    if sr != 16000: x = resample_poly(x, 16000, sr)
    return x.astype(np.float64)
def db(x): return 10*np.log10(np.mean(x**2)+1e-12)
for rec, name in [('202719','music'),('202838','game')]:
    d = os.path.expanduser(f'~/Downloads/MAIO-回声诊断-20261219-{rec}')  # 诊断样本导出目录
    sig = {'mic': load16(f'{d}/mic.wav'), 'ref': load16(f'{d}/reference.wav'), 'AEC3': load16(f'{d}/aec.wav')}
    for m in ['v1.3-4.8M','v1.2-1.3M','v1.4-aec-200K','aec3+v1.4','aec3+v1.3']:
        sig[m] = load16(f'/tmp/maio-exp/out/{name}-{m}.wav')
    n = min(len(v) for v in sig.values()); win = 8000
    print(f'\n=== {name}  每 0.5 s 电平 dBFS（0~8 kHz）')
    keys = list(sig)
    print('  t  ' + ''.join(f'{k[:10]:>11}' for k in keys))
    rows = []
    for i in range(0, n-win, win):
        r = [db(sig[k][i:i+win]) for k in keys]; rows.append(r)
        print(f'{i/16000:4.1f} ' + ''.join(f'{v:11.1f}' for v in r))
