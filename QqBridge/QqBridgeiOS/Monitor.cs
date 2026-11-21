namespace QqBridge;

/// <summary>仅保存运行数据并格式化；不依赖 UIKit。更新多项数据时可锁定本实例。</summary>
public sealed class Monitor
{
  public DateTime StartedAt { get; } = DateTime.UtcNow;
  public int PollCount, SentCount, FailCount, SkipCount;
  public DateTime? LastPollAt;
  public string? LastError;
  public int RateRemaining;
  public bool Online;
  public TimeSpan Uptime => DateTime.UtcNow - StartedAt;

  public string Summary()
  {
    lock (this)
    {
      TimeSpan uptime = Uptime;
      string duration = uptime.TotalHours >= 1
        ? $"{(long)uptime.TotalHours}h{uptime.Minutes}m"
        : $"{Math.Max(0, (int)uptime.TotalMinutes)}m";
      string lastPoll = LastPollAt?.ToLocalTime().ToString("HH:mm:ss") ?? "尚未轮询";
      string summary = $"运行 {duration} · {(Online ? "在线" : "离线")}\n"
        + $"轮询 {PollCount} 次 · 发送 {SentCount} · 失败 {FailCount} · 跳过 {SkipCount}\n"
        + $"上次轮询 {lastPoll}\n限流剩余 {RateRemaining}";
      if (!string.IsNullOrWhiteSpace(LastError))
        summary += $"\n最后错误：{LastError.Replace('\r', ' ').Replace('\n', ' ')}";
      return summary;
    }
  }
}
