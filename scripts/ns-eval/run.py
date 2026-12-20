import os, sys, time, glob, numpy as np, soundfile as sf
from scipy.signal import butter, sosfilt
import algos
sr = 48000
hpf = lambda x: sosfilt(butter(2, 80, 'hp', fs=sr, output='sos'), x)
methods = sys.argv[1].split(',')
files = sorted(f for f in glob.glob('set/*.wav') if '.noise' not in f)

def dfn(x, lim):
    import torch
    from df.enhance import enhance, init_df
    global _df
    if '_df' not in globals(): _df = init_df(log_level='error')
    m, s, _ = _df
    return enhance(m, s, torch.from_numpy(x[None].astype(np.float32)), atten_lim_db=lim).numpy()[0]
def dpdf(x, lim, model='dpdfnet2_48khz_hr'):
    import dpdfnet
    return np.asarray(dpdfnet.enhance(x.astype(np.float32), sample_rate=sr, model=model, attn_limit_db=lim), dtype=np.float64)
def rnn(x):
    from pyrnnoise import RNNoise
    d = RNNoise(sample_rate=sr); out = []
    pcm = (np.clip(x, -1, 1) * 32767).astype(np.int16)
    for _, fr in d.denoise_chunk(pcm[None]): out.append(fr[0] if fr.ndim > 1 else fr)
    return np.concatenate(out).astype(np.float64) / 32767

M = {
  'cur': lambda x, p: algos.current(x),
  'cur_prof': lambda x, p: algos.current(x, profile=p),
  'new18': lambda x, p: algos.new(x, 18),
  'new18_prof': lambda x, p: algos.new(x, 18, profile=p),
  'new12': lambda x, p: algos.new(x, 12),
  'new25': lambda x, p: algos.new(x, 25),
  'new18_nocep': lambda x, p: algos.new(x, 18, cepstral=False),
  'dfn3': lambda x, p: dfn(x, 100),
  'dfn3_18': lambda x, p: dfn(x, 18),
  'dpdf2': lambda x, p: dpdf(x, 100),
  'dpdf2_18': lambda x, p: dpdf(x, 18),
  'cur_spp': lambda x, p: algos.current(x, tracker='spp'),
  'cur_spp_s3': lambda x, p: algos.current(x, .3, tracker='spp'),
  'cur_spp_s8': lambda x, p: algos.current(x, .85, tracker='spp'),
  'rnnoise': lambda x, p: rnn(x),
}
def getm(m):
    if m in M: return M[m]
    kw = dict(cepstral=False)
    for part in m.split('_')[1:]:
        k, v = part.split('=')
        kw[{'a':'atten_db','q':'q','dd':'dd','xi':'xi_h1_db','cep':'cepstral'}[k]] = float(v) if k != 'cep' else bool(int(v))
    prof = m.split('_')[0] == 'newp'
    return lambda x, p: algos.new(x, profile=p if prof else None, **kw)
for m in methods:
    os.makedirs(f'out/{m}', exist_ok=True); tt = 0; dur = 0
    for f in files:
        x, _ = sf.read(f, dtype='float64'); x = hpf(x)
        nf = f.replace('.wav', '.noise.wav')
        prof = None
        if os.path.exists(nf):  # 指纹：同一噪声单独 4 秒（模拟「底噪采样」）
            prof = algos.build_profile(hpf(sf.read(nf, dtype='float64')[0])[:4 * sr])
        elif m.endswith('_prof'): prof = None
        t0 = time.time(); y = getm(m)(x, prof); tt += time.time() - t0; dur += len(x) / sr
        sf.write(f'out/{m}/{os.path.basename(f)}', y, sr, subtype='FLOAT')
    print(f'{m}: {tt:.1f}s for {dur:.0f}s audio (python, 仅供参考)', flush=True)
