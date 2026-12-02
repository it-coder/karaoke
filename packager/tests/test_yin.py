import numpy as np

from karaoke_packager.yin import estimate_f0

SR = 16000


def _sine(freq: float, seconds: float, amplitude: float = 0.5) -> np.ndarray:
    t = np.arange(int(SR * seconds)) / SR
    return (amplitude * np.sin(2 * np.pi * freq * t)).astype(np.float32)


def _midi(values: np.ndarray) -> np.ndarray:
    with np.errstate(divide="ignore", invalid="ignore"):
        return 69 + 12 * np.log2(np.where(values > 0, values, np.nan) / 440.0)


def test_detects_concert_a_within_a_quarter_tone():
    track = estimate_f0(_sine(440.0, 1.0), SR)
    confident = track.confidence >= 0.5
    assert confident.sum() > len(track) * 0.8
    midi = _midi(track.f0_hz[confident])
    assert np.all(np.abs(midi - 69) < 0.25)


def test_detects_low_voice_band():
    track = estimate_f0(_sine(110.0, 1.0), SR)
    confident = track.confidence >= 0.5
    midi = _midi(track.f0_hz[confident])
    assert np.all(np.abs(midi - 45) < 0.3)


def test_silence_yields_zero_confidence():
    track = estimate_f0(np.zeros(SR, dtype=np.float32), SR)
    assert np.all(track.confidence == 0.0)
    assert np.all(track.f0_hz == 0.0)


def test_timestamps_use_twenty_ms_grid():
    track = estimate_f0(_sine(220.0, 0.5), SR)
    deltas = np.diff(track.times_ms)
    assert np.allclose(deltas, 20.0)


def test_noise_is_not_reported_as_pitch():
    rng = np.random.default_rng(0)
    noise = (rng.standard_normal(SR) * 0.2).astype(np.float32)
    track = estimate_f0(noise, SR)
    # 白噪声的 YIN 置信度应显著低于纯音，允许少量帧通过，但不能过半。
    assert (track.confidence >= 0.35).mean() < 0.5


def test_short_signal_shorter_than_window_is_handled():
    track = estimate_f0(_sine(440.0, 0.01), SR)
    assert len(track) == 1
