using System.Net;
using System.Net.Http.Headers;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace QqBridge;

public sealed class GitHubConfig
{
  [JsonPropertyName("owner")] public string Owner { get; set; } = "";
  [JsonPropertyName("repo")] public string Repo { get; set; } = "";
  [JsonPropertyName("branch")] public string Branch { get; set; } = "main";
  [JsonPropertyName("path")] public string Path { get; set; } = "";
  [JsonPropertyName("token")] public string Token { get; set; } = "";
  [JsonPropertyName("extensions")] public string Extensions { get; set; } = "";
  [JsonPropertyName("targetType")] public string TargetType { get; set; } = "group";
  [JsonPropertyName("targetUin")] public long TargetUin { get; set; }
  [JsonPropertyName("intervalSec")] public int IntervalSec { get; set; } = 300;
  [JsonPropertyName("enabled")] public bool Enabled { get; set; }
  [JsonPropertyName("recursive")] public bool Recursive { get; set; }
}

/// <summary>从 GitHub Contents API 读取目录与鉴权下载，成功发送后按 SHA 持久化去重。</summary>
public sealed class GitHubSource : IDisposable
{
  const long MaxFileBytes = 32L * 1024 * 1024;
  const int MaxDepth = 3;
  const int MaxSentEntries = 3000;
  static readonly HashSet<string> ImageExtensions = new(StringComparer.OrdinalIgnoreCase)
    { ".png", ".jpg", ".jpeg", ".gif", ".webp", ".bmp" };
  readonly BridgeService _bridge;
  readonly HttpClient _http;
  readonly bool _ownsHttp;
  readonly string _statePath;
  readonly SemaphoreSlim _pollGate = new(1, 1);
  readonly object _lifecycle = new();
  readonly HashSet<string> _sent = new(StringComparer.Ordinal);
  readonly Queue<string> _sentOrder = new();
  bool _sentLoaded, _disposed;
  int _lastRateRemaining;
  GitHubConfig _config = new();
  CancellationTokenSource? _loopCts;

  public GitHubSource(BridgeService bridge, HttpClient? httpClient = null, string? statePath = null)
  {
    _bridge = bridge ?? throw new ArgumentNullException(nameof(bridge));
    _ownsHttp = httpClient is null;
    _http = httpClient ?? new HttpClient { Timeout = TimeSpan.FromSeconds(60) };
    _statePath = statePath ?? System.IO.Path.Combine(
      Environment.GetFolderPath(Environment.SpecialFolder.Personal), ".qqbridge", "github-sent.json");
  }

  public event Action<string>? Log;
  public GitHubConfig Config
  {
    get => Volatile.Read(ref _config);
    set => Volatile.Write(ref _config, value ?? throw new ArgumentNullException(nameof(value)));
  }
  public int LastRateRemaining => Volatile.Read(ref _lastRateRemaining);

  public void Start()
  {
    lock (_lifecycle)
    {
      ObjectDisposedException.ThrowIf(_disposed, this);
      if (_loopCts is not null) return;
      var cts = new CancellationTokenSource();
      _loopCts = cts;
      _ = Task.Run(() => LoopAsync(cts));
    }
  }

  public void Stop()
  {
    lock (_lifecycle)
    {
      _loopCts?.Cancel();
      _loopCts = null;
    }
  }

  async Task LoopAsync(CancellationTokenSource cts)
  {
    CancellationToken ct = cts.Token;
    try
    {
      while (!ct.IsCancellationRequested)
      {
        try
        {
          if (Config.Enabled && _bridge.IsOnline)
            await PollOnceAsync(ct).ConfigureAwait(false);
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { break; }
        catch (Exception ex) { Fail($"GitHub 轮询异常：{ex.Message}"); }
        try
        {
          int interval = Config.IntervalSec > 0 ? Config.IntervalSec : 300;
          await Task.Delay(TimeSpan.FromSeconds(Math.Clamp(interval, 1, 86400)), ct).ConfigureAwait(false);
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { break; }
      }
    }
    finally
    {
      lock (_lifecycle)
      {
        if (ReferenceEquals(_loopCts, cts)) _loopCts = null;
        cts.Dispose();
      }
    }
  }

  public async Task<int> PollOnceAsync(CancellationToken ct)
  {
    ObjectDisposedException.ThrowIf(_disposed, this);
    await _pollGate.WaitAsync(ct).ConfigureAwait(false);
    int count = 0;
    try
    {
      lock (_bridge.Stats)
      {
        _bridge.Stats.PollCount++;
        _bridge.Stats.LastPollAt = DateTime.UtcNow;
        _bridge.Stats.Online = _bridge.IsOnline;
      }
      GitHubConfig config = Snapshot(Config);
      Validate(config);
      if (!_bridge.IsOnline) throw new InvalidOperationException("QQ 尚未上线，无法发送");
      await LoadSentAsync(ct).ConfigureAwait(false);
      var extensions = new HashSet<string>(
        config.Extensions.Split(',', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries)
          .Select(ext => ext.StartsWith('.') ? ext : "." + ext), StringComparer.OrdinalIgnoreCase);
      var roundSeen = new HashSet<string>(StringComparer.Ordinal);
      await foreach (GitHubFile file in ListFilesAsync(config, config.Path, 0, ct))
      {
        ct.ThrowIfCancellationRequested();
        if (extensions.Count > 0 && !extensions.Contains(System.IO.Path.GetExtension(file.Name)))
        { Skip(); continue; }
        if (string.IsNullOrWhiteSpace(file.Sha))
        { Skip($"跳过无 SHA 文件：{file.Path}"); continue; }
        if (!roundSeen.Add(file.Sha) || _sent.Contains(file.Sha))
        { Skip(); continue; }
        if (file.Size > MaxFileBytes)
        { Skip($"跳过超过 32MB 的文件：{file.Path}"); continue; }
        try
        {
          byte[]? bytes = await DownloadAsync(config, file, ct).ConfigureAwait(false);
          if (bytes is null) continue;
          ct.ThrowIfCancellationRequested();
          if (ImageExtensions.Contains(System.IO.Path.GetExtension(file.Name)))
            await _bridge.SendImageAsync(config.TargetType, config.TargetUin, bytes).ConfigureAwait(false);
          else
            await _bridge.SendFileAsync(config.TargetType, config.TargetUin, bytes, file.Name).ConfigureAwait(false);
          count++;
          lock (_bridge.Stats) _bridge.Stats.SentCount++;
          Remember(file.Sha);
          // 发送已完成；即使本轮刚被取消，也先落盘，避免下一轮重复发送。
          await SaveSentAsync().ConfigureAwait(false);
          Emit($"GitHub 已发送：{file.Path}");
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { throw; }
        catch (Exception ex) { Fail($"文件处理失败（{file.Path}）：{ex.Message}"); }
      }
    }
    catch (OperationCanceledException) when (ct.IsCancellationRequested) { throw; }
    catch (Exception ex) { Fail(ex.Message); }
    finally
    {
      // 放锁前通知，保证 UI 在空目录、无新增、失败或取消时也能刷新监控。
      Emit($"GitHub 本轮结束：发送 {count} 条");
      _pollGate.Release();
    }
    return count;
  }

  async IAsyncEnumerable<GitHubFile> ListFilesAsync(GitHubConfig config, string folder, int depth,
    [System.Runtime.CompilerServices.EnumeratorCancellation] CancellationToken ct)
  {
    using var request = CreateRequest(config, folder, raw: false);
    using var response = await _http.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, ct).ConfigureAwait(false);
    CheckResponse(response);
    await using var stream = await response.Content.ReadAsStreamAsync(ct).ConfigureAwait(false);
    using var doc = await JsonDocument.ParseAsync(stream, cancellationToken: ct).ConfigureAwait(false);
    if (doc.RootElement.ValueKind != JsonValueKind.Array)
      throw new InvalidOperationException("GitHub 路径不是文件夹");
    foreach (var entry in doc.RootElement.EnumerateArray())
    {
      ct.ThrowIfCancellationRequested();
      string type = StringValue(entry, "type");
      string path = StringValue(entry, "path");
      if (type == "file")
      {
        long size = entry.TryGetProperty("size", out var sizeJson) && sizeJson.TryGetInt64(out long number) ? number : 0;
        yield return new GitHubFile(StringValue(entry, "name"), path, StringValue(entry, "sha"), size);
      }
      else if (type == "dir" && config.Recursive)
      {
        if (depth >= MaxDepth) { Skip($"跳过深度超过 {MaxDepth} 的目录：{path}"); continue; }
        // 子目录失败保留具体原因；当前轮停止，外层循环仍会按周期继续重试。
        await foreach (var child in ListFilesAsync(config, path, depth + 1, ct)) yield return child;
      }
    }
  }

  async Task<byte[]?> DownloadAsync(GitHubConfig config, GitHubFile file, CancellationToken ct)
  {
    using var request = CreateRequest(config, file.Path, raw: true);
    using var response = await _http.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, ct).ConfigureAwait(false);
    CheckResponse(response);
    if (response.Content.Headers.ContentLength > MaxFileBytes)
    { Skip($"跳过下载大小超过 32MB 的文件：{file.Path}"); return null; }
    await using var source = await response.Content.ReadAsStreamAsync(ct).ConfigureAwait(false);
    using var destination = new MemoryStream();
    byte[] buffer = new byte[81920];
    int read;
    while ((read = await source.ReadAsync(buffer.AsMemory(), ct).ConfigureAwait(false)) != 0)
    {
      if (destination.Length + read > MaxFileBytes)
      { Skip($"跳过实际内容超过 32MB 的文件：{file.Path}"); return null; }
      await destination.WriteAsync(buffer.AsMemory(0, read), ct).ConfigureAwait(false);
    }
    return destination.ToArray();
  }

  static HttpRequestMessage CreateRequest(GitHubConfig config, string path, bool raw)
  {
    string encodedPath = string.Join("/", path.Split('/', StringSplitOptions.RemoveEmptyEntries)
      .Select(Uri.EscapeDataString));
    string url = $"https://api.github.com/repos/{Uri.EscapeDataString(config.Owner)}/{Uri.EscapeDataString(config.Repo)}/contents/{encodedPath}"
      + $"?ref={Uri.EscapeDataString(config.Branch)}";
    var request = new HttpRequestMessage(HttpMethod.Get, url);
    request.Headers.UserAgent.ParseAdd("QqBridge");
    request.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue(raw
      ? "application/vnd.github.raw" : "application/vnd.github+json"));
    if (!string.IsNullOrWhiteSpace(config.Token))
      request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", config.Token);
    return request;
  }

  void CheckResponse(HttpResponseMessage response)
  {
    if (response.Headers.TryGetValues("X-RateLimit-Remaining", out var remaining)
      && int.TryParse(remaining.FirstOrDefault(), out int value))
    {
      Volatile.Write(ref _lastRateRemaining, value);
      lock (_bridge.Stats) _bridge.Stats.RateRemaining = value;
    }
    if (response.IsSuccessStatusCode) return;
    string message = response.StatusCode switch
    {
      HttpStatusCode.Unauthorized => "Token 无效",
      HttpStatusCode.Forbidden => "权限不足或触发限流",
      HttpStatusCode.NotFound => "仓库/路径不存在或无权限",
      HttpStatusCode.TooManyRequests => "权限不足或触发限流",
      _ => $"GitHub 请求失败（HTTP {(int)response.StatusCode}）"
    };
    throw new HttpRequestException(message, null, response.StatusCode);
  }

  async Task LoadSentAsync(CancellationToken ct)
  {
    if (_sentLoaded) return;
    if (File.Exists(_statePath))
    {
      // 损坏状态不静默当空集合处理，否则会把整个目录重复发一遍。
      string json = await File.ReadAllTextAsync(_statePath, ct).ConfigureAwait(false);
      var values = JsonSerializer.Deserialize<List<string>>(json)
        ?? throw new InvalidDataException("GitHub 去重记录格式错误");
      foreach (string sha in values.Where(s => !string.IsNullOrWhiteSpace(s)).Distinct(StringComparer.Ordinal).TakeLast(MaxSentEntries))
        Remember(sha);
    }
    _sentLoaded = true;
  }

  void Remember(string sha)
  {
    if (!_sent.Add(sha)) return;
    _sentOrder.Enqueue(sha);
    while (_sentOrder.Count > MaxSentEntries) _sent.Remove(_sentOrder.Dequeue());
  }

  async Task SaveSentAsync()
  {
    string? directory = System.IO.Path.GetDirectoryName(_statePath);
    if (!string.IsNullOrEmpty(directory)) Directory.CreateDirectory(directory);
    string temporary = _statePath + ".tmp";
    try
    {
      await File.WriteAllTextAsync(temporary, JsonSerializer.Serialize(_sentOrder.ToList()), CancellationToken.None).ConfigureAwait(false);
      File.Move(temporary, _statePath, overwrite: true);
    }
    finally
    {
      if (File.Exists(temporary)) File.Delete(temporary);
    }
  }

  static GitHubConfig Snapshot(GitHubConfig source) => new()
  {
    Owner = (source.Owner ?? "").Trim(), Repo = (source.Repo ?? "").Trim(),
    Branch = string.IsNullOrWhiteSpace(source.Branch) ? "main" : source.Branch.Trim(),
    Path = (source.Path ?? "").Trim().Trim('/'), Token = (source.Token ?? "").Trim(),
    Extensions = source.Extensions ?? "", TargetType = (source.TargetType ?? "").Trim().ToLowerInvariant(),
    TargetUin = source.TargetUin, IntervalSec = source.IntervalSec,
    Enabled = source.Enabled, Recursive = source.Recursive
  };

  static void Validate(GitHubConfig config)
  {
    if (string.IsNullOrWhiteSpace(config.Owner) || string.IsNullOrWhiteSpace(config.Repo)
      || config.Owner.Contains('/') || config.Repo.Contains('/'))
      throw new InvalidOperationException("GitHub 仓库必须为 owner/repo");
    if (config.TargetType is not ("group" or "friend"))
      throw new InvalidOperationException("目标类型必须为 group 或 friend");
    if (config.TargetUin <= 0) throw new InvalidOperationException("目标群号/好友号必须为正整数");
    if (config.Path.Split('/').Any(segment => segment is "." or ".."))
      throw new InvalidOperationException("GitHub 文件夹路径不能包含 . 或 ..");
  }

  static string StringValue(JsonElement entry, string key) =>
    entry.TryGetProperty(key, out var value) && value.ValueKind == JsonValueKind.String ? value.GetString() ?? "" : "";

  void Skip(string? message = null)
  {
    lock (_bridge.Stats) _bridge.Stats.SkipCount++;
    if (message is not null) Emit(message);
  }

  void Fail(string message)
  {
    string safe = Redact(message);
    lock (_bridge.Stats)
    {
      _bridge.Stats.FailCount++;
      _bridge.Stats.LastError = safe.Replace('\r', ' ').Replace('\n', ' ');
    }
    Emit($"GitHub 错误：{safe}");
  }

  string Redact(string message)
  {
    string? token = Config.Token;
    return string.IsNullOrWhiteSpace(token) ? message : message.Replace(token, "[已隐藏]", StringComparison.Ordinal);
  }

  void Emit(string message)
  {
    var handlers = Log;
    if (handlers is null) return;
    string safe = Redact(message);
    foreach (Action<string> handler in handlers.GetInvocationList())
    {
      try { handler(safe); }
      catch { /* UI/日志订阅者异常不得终止后台轮询。 */ }
    }
  }

  public void Dispose()
  {
    lock (_lifecycle)
    {
      if (_disposed) return;
      _disposed = true;
      Stop();
      if (_ownsHttp) _http.Dispose();
    }
  }

  sealed record GitHubFile(string Name, string Path, string Sha, long Size);
}
