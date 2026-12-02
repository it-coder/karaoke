"""YIN 基频估计（矢量化，无 librosa 依赖）。

参数对齐端侧评分基准：`core/src/score.rs` 按 20ms 一个用户采样点估算期望采样数，
因此这里也固定 20ms 帧移，保证参考音高与用户采样的时间栅格一致。
"""

from __future__ import annotations

from dataclasses import dataclass

import numpy as np

# 默认参数：64ms 分析窗（覆盖 fmin=65Hz 的两个周期）、20ms 帧移、65–1000Hz。
FRAME_MS = 64.0
HOP_MS = 20.0
FMIN_HZ = 65.0
FMAX_HZ = 1000.0
# YIN 论文的累积均值归一化差值阈值，低于此值认为找到基频。
THRESHOLD = 0.15
# 帧能量低于此值视为静音（float32 满幅为 1.0）。
SILENCE_RMS = 1e-4


@dataclass
class F0Track:
    """逐帧基频估计结果。f0 为 0 表示该帧无声或未通过置信度阈值。

    `rms` 是分析窗内的线性均方根（满幅 1.0），随轨道一起返回是为了让
    `score.json` 能给出每帧参考响度：端侧判断「原唱这一帧到底有没有唱」
    需要它，重新解码一遍人声 stem 只为算能量是浪费。
    """

    times_ms: np.ndarray
    f0_hz: np.ndarray
    confidence: np.ndarray
    rms: np.ndarray

    def __len__(self) -> int:
        return len(self.times_ms)


def _frames(samples: np.ndarray, win: int, hop: int) -> np.ndarray:
    if len(samples) < win:
        padded = np.zeros(win, dtype=np.float32)
        padded[: len(samples)] = samples
        return padded[None, :]
    count = 1 + (len(samples) - win) // hop
    index = np.arange(win)[None, :] + hop * np.arange(count)[:, None]
    return samples[index]


def _estimate_chunk(
    frames: np.ndarray,
    sample_rate: float,
    tau_min: int,
    tau_max: int,
    threshold: float,
) -> tuple[np.ndarray, np.ndarray]:
    """返回 (tau 最优值, 置信度)，长度同 frames 行数。"""
    count, win = frames.shape
    nfft = 1 << int(np.ceil(np.log2(win + tau_max + 1)))

    spectrum = np.fft.rfft(frames, nfft, axis=1)
    autocorr = np.fft.irfft(spectrum * np.conj(spectrum), nfft, axis=1)[:, : tau_max + 2]

    squared = frames * frames
    prefix = np.concatenate(
        [np.zeros((count, 1), dtype=np.float64), np.cumsum(squared, axis=1, dtype=np.float64)],
        axis=1,
    )
    total = prefix[:, -1:]

    taus = np.arange(tau_min, tau_max + 1)
    head = prefix[:, win - taus]
    tail = total - prefix[:, taus]
    diff = np.maximum(head + tail - 2.0 * autocorr[:, taus], 0.0)

    cumulative = np.cumsum(diff, axis=1) / np.arange(1, len(taus) + 1)
    with np.errstate(divide="ignore", invalid="ignore"):
        cmnd = np.where(cumulative > 0, diff / cumulative, 1.0)

    padded = np.pad(cmnd, ((0, 0), (1, 1)), mode="edge")
    left = padded[:, :-2]
    center = padded[:, 1:-1]
    right = padded[:, 2:]
    is_local_min = (center <= left) & (center <= right)
    candidate = is_local_min & (cmnd < threshold)

    has_candidate = candidate.any(axis=1)
    first_candidate = candidate.argmax(axis=1)
    best = np.where(has_candidate, first_candidate, cmnd.argmin(axis=1))

    rows = np.arange(count)
    best_value = cmnd[rows, best]

    # 抛物线插值，拿到亚采样精度的 tau。
    left_value = np.where(best > 0, cmnd[rows, np.maximum(best - 1, 0)], best_value)
    right_value = np.where(
        best < cmnd.shape[1] - 1, cmnd[rows, np.minimum(best + 1, cmnd.shape[1] - 1)], best_value
    )
    denominator = left_value - 2.0 * best_value + right_value
    with np.errstate(divide="ignore", invalid="ignore"):
        offset = np.where(np.abs(denominator) > 1e-12, 0.5 * (left_value - right_value) / denominator, 0.0)
    offset = np.clip(offset, -0.5, 0.5)

    tau = taus[best] + offset
    confidence = np.clip(1.0 - best_value, 0.0, 1.0)
    return tau, confidence


def estimate_f0(
    samples: np.ndarray,
    sample_rate: int,
    *,
    frame_ms: float = FRAME_MS,
    hop_ms: float = HOP_MS,
    fmin: float = FMIN_HZ,
    fmax: float = FMAX_HZ,
    threshold: float = THRESHOLD,
) -> F0Track:
    """逐帧估计基频。返回的时间戳为帧中心，单位毫秒。"""
    if samples.size == 0:
        empty = np.zeros(0, dtype=np.float64)
        return F0Track(empty, empty, empty, empty)

    win = int(round(sample_rate * frame_ms / 1000.0))
    hop = int(round(sample_rate * hop_ms / 1000.0))
    tau_min = max(2, int(sample_rate / fmax))
    tau_max = min(win // 2, int(sample_rate / fmin))
    if tau_max <= tau_min:
        raise ValueError(
            f"窗长 {win} 不足以覆盖 {fmin}–{fmax}Hz，请增大 frame_ms 或收窄频率范围"
        )

    frames = _frames(samples, win, hop)
    count = frames.shape[0]

    tau = np.zeros(count, dtype=np.float64)
    confidence = np.zeros(count, dtype=np.float64)

    chunk = 256
    for start in range(0, count, chunk):
        stop = min(start + chunk, count)
        tau[start:stop], confidence[start:stop] = _estimate_chunk(
            frames[start:stop], sample_rate, tau_min, tau_max, threshold
        )

    rms = np.sqrt(np.mean(frames.astype(np.float64) ** 2, axis=1))
    silent = rms < SILENCE_RMS
    confidence[silent] = 0.0

    with np.errstate(divide="ignore", invalid="ignore"):
        f0 = np.where(tau > 0, sample_rate / tau, 0.0)
    f0[silent] = 0.0
    f0[(f0 < fmin) | (f0 > fmax)] = 0.0

    times_ms = (np.arange(count) * hop + win / 2.0) * 1000.0 / sample_rate
    return F0Track(times_ms, f0, confidence, rms)
