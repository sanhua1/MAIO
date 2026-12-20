# 生成测试集：干净人声（用户自己的麦克风）+ 合成的稳态噪声
import numpy as np, soundfile as sf
from scipy.signal import butter, sosfilt
sr = 48000
# MAIO_DIAG_DIR：设置页「录制诊断样本」导出的文件夹（~/Downloads/MAIO-回声诊断-<时间>/），先用 AECReplayTests 生成 replay-localvqe.wav
import os
src, _ = sf.read(os.path.join(os.environ['MAIO_DIAG_DIR'], 'replay-localvqe.wav'), dtype='float64')
clean = src[: 18 * sr]
n = len(clean); rng = np.random.default_rng(7); t = np.arange(n) / sr
def shape(white, fn):
    X = np.fft.rfft(white); f = np.fft.rfftfreq(len(white), 1 / sr)
    return np.fft.irfft(X * fn(np.maximum(f, 1)), len(white))
def norm(x, db): return x / np.sqrt(np.mean(x ** 2)) * 10 ** (db / 20)
# 风扇：粉红偏低频宽带 + 叶片通过频率的弱谐波，带一点点慢速起伏
fan = shape(rng.standard_normal(n), lambda f: (1 / np.sqrt(f)) * (1 / (1 + (f / 3000) ** 2)) * (f > 60))
fan += norm(sum(np.sin(2 * np.pi * 147 * k * t + k) / k for k in range(1, 5)), 0) * np.std(fan) * 0.25
fan *= 1 + 0.03 * np.sin(2 * np.pi * 0.7 * t)
# 交流嗡嗡声（50 Hz 及谐波，"嗡/滋"）
hum = sum((1 / k ** 0.8) * np.sin(2 * np.pi * 50 * k * t + rng.uniform(0, 6.28)) for k in range(1, 41))
# 电流嘶声：白噪声（前级放大器底噪）
hiss = sosfilt(butter(2, 150, 'hp', fs=sr, output='sos'), rng.standard_normal(n))
# 电感啸叫：高频单音
whine = np.sin(2 * np.pi * 9600 * t) + 0.5 * np.sin(2 * np.pi * 14700 * t)
mixes = {
    'fan': norm(fan, 0),
    'hum': norm(hum, 0),
    'hiss': norm(hiss, 0),
    'office': norm(norm(fan, 0) + norm(hum, -6) + norm(hiss, -8) + norm(whine, -14), 0),
}
sf.write('set/clean.wav', clean, sr, subtype='FLOAT')
for name, nz in mixes.items():
    for lvl in (-48, -36):  # 安静房间里的风扇 / 吵的设备
        sf.write(f'set/{name}{-lvl}.wav', clean + norm(nz, lvl), sr, subtype='FLOAT')
        sf.write(f'set/{name}{-lvl}.noise.wav', norm(nz, lvl), sr, subtype='FLOAT')
print('ok', n / sr)
