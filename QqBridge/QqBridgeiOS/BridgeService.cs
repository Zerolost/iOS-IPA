using System.Text;
using System.Text.Json;
using Lagrange.Core;
using Lagrange.Core.Common;
using Lagrange.Core.Common.Interface;
using Lagrange.Core.Events.EventArgs;
using Lagrange.Core.Message;

namespace QqBridge;

/// <summary>登录、发消息、keystore 持久化的核心封装。UI 与云端轮询都只碰这一层。</summary>
public sealed class BridgeService
{
  public event Action<string>? Log;
  public event Action<byte[]>? QrCodeReady;
  public event Action<bool>? OnlineChanged;

  readonly string _dir;
  BotContext? _ctx;
  CancellationTokenSource? _cts;

  public bool IsOnline => _ctx?.IsOnline ?? false;
  public long Uin { get; private set; }

  public BridgeService()
  {
    _dir = Path.Combine(
      Environment.GetFolderPath(Environment.SpecialFolder.Personal), ".qqbridge");
    Directory.CreateDirectory(_dir);
  }

  string KeystorePath(long uin) => Path.Combine(_dir, $"{uin}.ks");

  public async Task<bool> StartAsync(long uin, CancellationToken ct)
  {
    Uin = uin;
    _cts = CancellationTokenSource.CreateLinkedTokenSource(ct);

    BotKeystore keystore = BotKeystore.CreateEmpty();
    string path = KeystorePath(uin);
    if (File.Exists(path))
    {
      try
      {
        keystore = JsonSerializer.Deserialize<BotKeystore>(await File.ReadAllTextAsync(path, _cts.Token))
                   ?? BotKeystore.CreateEmpty();
        Emit($"已载入凭证 {Path.GetFileName(path)}");
      }
      catch (Exception e)
      {
        Emit($"凭证损坏，重新登录：{e.Message}");
        keystore = BotKeystore.CreateEmpty();
      }
    }

    var config = new BotConfig
    {
      Protocol = Protocols.Linux,
      AutoReconnect = true,
      AutoReLogin = true,
      GetOptimumServer = false  // iOS 无 ping 能力，必须关
    };

    _ctx = BotFactory.Create(config, keystore);

    _ctx.EventInvoker.RegisterEvent<BotRefreshKeystoreEvent>(async (BotContext c, BotRefreshKeystoreEvent e) =>
    {
      try { await SaveAsync(e.Keystore); }
      catch (Exception ex) { Emit($"保存凭证失败：{ex.Message}"); }
    });

    _ctx.EventInvoker.RegisterEvent<BotQrCodeEvent>((BotContext c, BotQrCodeEvent e) =>
    {
      QrCodeReady?.Invoke(e.Image);
      Emit($"二维码已生成，用 QQ {uin} 扫码");
    });

    _ctx.EventInvoker.RegisterEvent<BotLoginEvent>((BotContext c, BotLoginEvent e) =>
      Emit(e.Success ? "登录成功" : $"登录失败 state={e.State}"));

    _ctx.EventInvoker.RegisterEvent<BotOnlineEvent>((BotContext c, BotOnlineEvent e) =>
    {
      Emit($"已上线（{e.Reason}）");
      OnlineChanged?.Invoke(true);
    });

    _ctx.EventInvoker.RegisterEvent<BotOfflineEvent>((BotContext c, BotOfflineEvent e) =>
    {
      Emit($"已离线（{e.Reason}）{e.Tips}");
      OnlineChanged?.Invoke(false);
    });

    _ctx.EventInvoker.RegisterEvent<BotNewDeviceVerifyEvent>((BotContext c, BotNewDeviceVerifyEvent e) =>
      Emit($"需要新设备验证：{e.Url}"));

    bool ok = await _ctx.Login(_cts.Token);
    if (ok) await SaveAsync(_ctx.Keystore);
    return ok;
  }

  async Task SaveAsync(BotKeystore ks)
  {
    string json = JsonSerializer.Serialize(ks);
    await File.WriteAllTextAsync(KeystorePath(ks.Uin == 0 ? Uin : ks.Uin), json);
  }

  public async Task StopAsync()
  {
    _cts?.Cancel();
    if (_ctx != null) await _ctx.Logout();
  }

  /// <summary>串行发送，两条之间随机 3–7 秒，降低突发特征。</summary>
  static readonly SemaphoreSlim Gate = new(1, 1);
  static DateTime _lastSent = DateTime.MinValue;

  public async Task SendTextAsync(string type, long target, string text)
  {
    await Gate.WaitAsync();
    try
    {
      await CooldownAsync();
      var ctx = _ctx ?? throw new InvalidOperationException("尚未登录");
      var chain = new MessageBuilder().Text(text).Build();
      if (type == "group") await ctx.SendGroupMessage(target, chain);
      else await ctx.SendFriendMessage(target, chain);
      Emit($"已发送文字 → {(type == "group" ? "群" : "好友")} {target}");
    }
    finally { _lastSent = DateTime.UtcNow; Gate.Release(); }
  }

  public async Task SendImageAsync(string type, long target, byte[] data, string summary = "图片")
  {
    await Gate.WaitAsync();
    try
    {
      await CooldownAsync();
      var ctx = _ctx ?? throw new InvalidOperationException("尚未登录");
      var chain = new MessageBuilder().Image(data, summary, 0).Build();
      if (type == "group") await ctx.SendGroupMessage(target, chain);
      else await ctx.SendFriendMessage(target, chain);
      Emit($"已发送图片 {data.Length / 1024}KB → {target}");
    }
    finally { _lastSent = DateTime.UtcNow; Gate.Release(); }
  }

  public async Task SendFileAsync(string type, long target, byte[] data, string fileName)
  {
    await Gate.WaitAsync();
    try
    {
      await CooldownAsync();
      var ctx = _ctx ?? throw new InvalidOperationException("尚未登录");
      using var ms = new MemoryStream(data);
      if (type == "group") await ctx.SendGroupFile(target, ms, fileName, "/");
      else await ctx.SendFriendFile(target, ms, fileName);
      Emit($"已发送文件 {fileName} → {target}");
    }
    finally { _lastSent = DateTime.UtcNow; Gate.Release(); }
  }

  static async Task CooldownAsync()
  {
    if (_lastSent == DateTime.MinValue) return;
    double wait = Random.Shared.Next(3000, 7001) - (DateTime.UtcNow - _lastSent).TotalMilliseconds;
    if (wait > 0) await Task.Delay((int)wait);
  }

  void Emit(string msg) => Log?.Invoke(msg);
}
