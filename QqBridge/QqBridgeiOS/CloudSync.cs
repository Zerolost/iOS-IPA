using System.Net.Http;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace QqBridge;

/// <summary>云端拉取配置。持久化到 UserDefaults，App 重启后继续用。</summary>
public sealed class CloudConfig
{
  [JsonPropertyName("sourceUrl")] public string SourceUrl { get; set; } = "";
  [JsonPropertyName("targetType")] public string TargetType { get; set; } = "group";
  [JsonPropertyName("targetUin")] public long TargetUin { get; set; }
  [JsonPropertyName("intervalSec")] public int IntervalSec { get; set; } = 300;
  [JsonPropertyName("enabled")] public bool Enabled { get; set; }
}

/// <summary>云端清单条目：一个 URL + 类型 + 可选文件名/说明。</summary>
public sealed class CloudItem
{
  [JsonPropertyName("url")] public string Url { get; set; } = "";
  [JsonPropertyName("kind")] public string Kind { get; set; } = "image"; // image | file | text
  [JsonPropertyName("fileName")] public string? FileName { get; set; }
  [JsonPropertyName("text")] public string? Text { get; set; }
  [JsonPropertyName("id")] public string? Id { get; set; }
}

/// <summary>
/// 轮询云端 JSON 清单，把新增条目按序发到指定会话。
/// 清单格式：{ "items": [ {"url":"...","kind":"image"}, ... ] }
/// 用 id（缺省用 url 哈希）去重，已发送记录落在本地 sent.json。
/// </summary>
public sealed class CloudSync
{
  readonly BridgeService _bridge;
  readonly string _statePath;
  readonly HttpClient _http = new() { Timeout = TimeSpan.FromSeconds(60) };
  CancellationTokenSource? _cts;
  public event Action<string>? Log;

  public CloudSync(BridgeService bridge)
  {
    _bridge = bridge;
    _statePath = Path.Combine(
      Environment.GetFolderPath(Environment.SpecialFolder.Personal), ".qqbridge", "sent.json");
  }

  public CloudConfig Config { get; set; } = new();

  public void Start()
  {
    Stop();
    _cts = new CancellationTokenSource();
    _ = LoopAsync(_cts.Token);
  }

  public void Stop()
  {
    _cts?.Cancel();
    _cts = null;
  }

  async Task LoopAsync(CancellationToken ct)
  {
    while (!ct.IsCancellationRequested)
    {
      try
      {
        if (Config.Enabled && _bridge.IsOnline) await PollOnceAsync(ct);
      }
      catch (OperationCanceledException) { break; }
      catch (Exception e) { Log?.Invoke($"云端轮询异常：{e.Message}"); }

      int wait = Math.Clamp(Config.IntervalSec, 60, 86400);
      try { await Task.Delay(TimeSpan.FromSeconds(wait), ct); }
      catch (OperationCanceledException) { break; }
    }
  }

  public async Task<int> PollOnceAsync(CancellationToken ct)
  {
    if (string.IsNullOrWhiteSpace(Config.SourceUrl)) return 0;

    string json = await _http.GetStringAsync(Config.SourceUrl, ct);
    var doc = JsonSerializer.Deserialize<CloudDoc>(json, JsonOpts)
              ?? throw new InvalidOperationException("清单解析失败");
    var items = doc.Items ?? new List<CloudItem>();
    if (items.Count == 0) return 0;

    var sent = await LoadSentAsync(ct);
    int count = 0;

    foreach (var item in items)
    {
      ct.ThrowIfCancellationRequested();
      string key = item.Id ?? item.Url;
      if (string.IsNullOrWhiteSpace(key) || sent.Contains(key)) continue;

      if (item.Kind == "text" && !string.IsNullOrWhiteSpace(item.Text))
      {
        await _bridge.SendTextAsync(Config.TargetType, Config.TargetUin, item.Text!);
      }
      else if (!string.IsNullOrWhiteSpace(item.Url))
      {
        byte[] data = await _http.GetByteArrayAsync(item.Url, ct);
        if (item.Kind == "file")
        {
          string name = item.FileName ?? GuessName(item.Url);
          await _bridge.SendFileAsync(Config.TargetType, Config.TargetUin, data, name);
        }
        else
        {
          await _bridge.SendImageAsync(Config.TargetType, Config.TargetUin, data);
        }
      }
      else continue;

      sent.Add(key);
      await SaveSentAsync(sent, ct);
      count++;
    }

    if (count > 0) Log?.Invoke($"本轮发送 {count} 条");
    return count;
  }

  static string GuessName(string url)
  {
    try
    {
      string name = Path.GetFileName(new Uri(url).AbsolutePath);
      return string.IsNullOrWhiteSpace(name) ? $"file-{DateTime.Now:yyyyMMddHHmmss}" : name;
    }
    catch { return $"file-{DateTime.Now:yyyyMMddHHmmss}"; }
  }

  static readonly JsonSerializerOptions JsonOpts = new() { PropertyNameCaseInsensitive = true };

  async Task<HashSet<string>> LoadSentAsync(CancellationToken ct)
  {
    if (!File.Exists(_statePath)) return new HashSet<string>();
    try
    {
      string json = await File.ReadAllTextAsync(_statePath, ct);
      var list = JsonSerializer.Deserialize<List<string>>(json);
      return new HashSet<string>(list ?? new List<string>());
    }
    catch { return new HashSet<string>(); }
  }

  async Task SaveSentAsync(HashSet<string> sent, CancellationToken ct)
  {
    // 只保留最近 2000 条，避免无限增长
    var trimmed = sent.Count > 2000 ? sent.Skip(sent.Count - 2000).ToList() : sent.ToList();
    await File.WriteAllTextAsync(_statePath, JsonSerializer.Serialize(trimmed), ct);
  }

  sealed class CloudDoc
  {
    [JsonPropertyName("items")] public List<CloudItem>? Items { get; set; }
  }
}
