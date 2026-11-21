using AVFoundation;
using Foundation;

namespace QqBridge;

/// <summary>静音音频后台保活：iOS 切后台后靠它维持进程存活。</summary>
public static class KeepAlive
{
  static AVAudioPlayer? _player;

  public static void Start()
  {
    try
    {
      var session = AVAudioSession.SharedInstance();
      session.SetCategory(AVAudioSessionCategory.Playback,
        AVAudioSessionCategoryOptions.MixWithOthers);
      session.SetActive(true);

      string path = Path.Combine(Path.GetTempPath(), "silence.wav");
      if (!File.Exists(path)) File.WriteAllBytes(path, BuildSilentWav(1));

      _player = AVAudioPlayer.FromUrl(NSUrl.FromFilename(path));
      _player.NumberOfLoops = -1;
      _player.Volume = 0f;
      _player.Play();
    }
    catch { /* 保活失败不影响主功能 */ }
  }

  public static void Stop()
  {
    try { _player?.Stop(); _player?.Dispose(); _player = null; } catch { }
  }

  /// <summary>生成 8kHz 单声道 16bit 静音 WAV。</summary>
  static byte[] BuildSilentWav(int seconds)
  {
    const int rate = 8000, channels = 1, bits = 16;
    int dataSize = rate * channels * (bits / 8) * seconds;
    using var ms = new MemoryStream(44 + dataSize);
    using var w = new BinaryWriter(ms);
    w.Write(new[] { 'R', 'I', 'F', 'F' });
    w.Write(36 + dataSize);
    w.Write(new[] { 'W', 'A', 'V', 'E' });
    w.Write(new[] { 'f', 'm', 't', ' ' });
    w.Write(16);
    w.Write((short)1);
    w.Write((short)channels);
    w.Write(rate);
    w.Write(rate * channels * (bits / 8));
    w.Write((short)(channels * (bits / 8)));
    w.Write((short)bits);
    w.Write(new[] { 'd', 'a', 't', 'a' });
    w.Write(dataSize);
    w.Write(new byte[dataSize]);
    w.Flush();
    return ms.ToArray();
  }
}
