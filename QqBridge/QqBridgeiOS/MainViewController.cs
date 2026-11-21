using CoreGraphics;
using Foundation;
using UIKit;

namespace QqBridge;

public sealed class MainViewController : UIViewController
{
  readonly BridgeService _bridge = new();
  readonly CloudSync _cloud;

  UITextField _uinField = null!;
  UITextField _sourceField = null!;
  UITextField _targetField = null!;
  UILabel _statusLabel = null!;
  UIImageView _qrView = null!;
  UITextView _logView = null!;
  UIButton _startButton = null!;

  public MainViewController()
  {
    _cloud = new CloudSync(_bridge);
  }

  public override void ViewDidLoad()
  {
    base.ViewDidLoad();
    View!.BackgroundColor = UIColor.SystemBackground;

    var scroll = new UIScrollView { TranslatesAutoresizingMaskIntoConstraints = false };
    View.AddSubview(scroll);
    var stack = new UIStackView
    {
      Axis = UILayoutConstraintAxis.Vertical,
      Spacing = 14,
      TranslatesAutoresizingMaskIntoConstraints = false
    };
    scroll.AddSubview(stack);

    var title = new UILabel
    {
      Text = "QQ Bridge",
      Font = UIFont.SystemFontOfSize(30, UIFontWeight.Bold),
      TextAlignment = UITextAlignment.Center
    };
    stack.AddArrangedSubview(title);

    _statusLabel = new UILabel
    {
      Text = "未登录",
      Font = UIFont.SystemFontOfSize(15),
      TextColor = UIColor.SecondaryLabel,
      TextAlignment = UITextAlignment.Center
    };
    stack.AddArrangedSubview(_statusLabel);

    _qrView = new UIImageView
    {
      ContentMode = UIViewContentMode.ScaleAspectFit,
      Hidden = true
    };
    _qrView.HeightAnchor.ConstraintEqualTo(200).Active = true;
    stack.AddArrangedSubview(_qrView);

    _uinField = MakeField("QQ 号");
    _sourceField = MakeField("云端清单 URL（JSON）");
    _targetField = MakeField("目标群号 / 好友号");

    stack.AddArrangedSubview(Card(_uinField));
    stack.AddArrangedSubview(Card(_sourceField));
    stack.AddArrangedSubview(Card(_targetField));

    _startButton = UIButton.FromType(UIButtonType.System);
    _startButton.SetTitle("扫码登录", UIControlState.Normal);
    _startButton.TitleLabel!.Font = UIFont.SystemFontOfSize(17, UIFontWeight.Semibold);
    _startButton.BackgroundColor = UIColor.SystemBlue;
    _startButton.SetTitleColor(UIColor.White, UIControlState.Normal);
    _startButton.Layer.CornerRadius = 14;
    _startButton.HeightAnchor.ConstraintEqualTo(50).Active = true;
    _startButton.TouchUpInside += async (_, _) => await StartAsync();
    stack.AddArrangedSubview(_startButton);

    var sendButton = UIButton.FromType(UIButtonType.System);
    sendButton.SetTitle("立即同步云端", UIControlState.Normal);
    sendButton.TitleLabel!.Font = UIFont.SystemFontOfSize(17, UIFontWeight.Semibold);
    sendButton.BackgroundColor = UIColor.SecondarySystemFill;
    sendButton.SetTitleColor(UIColor.Label, UIControlState.Normal);
    sendButton.Layer.CornerRadius = 14;
    sendButton.HeightAnchor.ConstraintEqualTo(50).Active = true;
    sendButton.TouchUpInside += async (_, _) => await SyncNowAsync();
    stack.AddArrangedSubview(sendButton);

    _logView = new UITextView
    {
      Editable = false,
      Font = UIFont.MonospacedSystemFontOfSize(11, UIFontWeight.Regular),
      BackgroundColor = UIColor.SecondarySystemBackground,
      Layer = { CornerRadius = 12 },
      TextContainerInset = new UIEdgeInsets(10, 10, 10, 10)
    };
    _logView.HeightAnchor.ConstraintEqualTo(180).Active = true;
    stack.AddArrangedSubview(_logView);

    scroll.Constraints.AddRange(new[]
    {
      scroll.TopAnchor.ConstraintEqualTo(View.SafeAreaLayoutGuide.TopAnchor),
      scroll.BottomAnchor.ConstraintEqualTo(View.BottomAnchor),
      scroll.LeadingAnchor.ConstraintEqualTo(View.LeadingAnchor),
      scroll.TrailingAnchor.ConstraintEqualTo(View.TrailingAnchor)
    });
    stack.Constraints.AddRange(new[]
    {
      stack.TopAnchor.ConstraintEqualTo(scroll.TopAnchor, 20),
      stack.BottomAnchor.ConstraintEqualTo(scroll.BottomAnchor, -24),
      stack.LeadingAnchor.ConstraintEqualTo(scroll.LeadingAnchor, 20),
      stack.TrailingAnchor.ConstraintEqualTo(scroll.TrailingAnchor, -20),
      stack.WidthAnchor.ConstraintEqualTo(scroll.WidthAnchor, 1, -40)
    });

    _bridge.Log += AppendLog;
    _bridge.QrCodeReady += ShowQr;
    _bridge.OnlineChanged += online =>
    {
      _statusLabel.Text = online ? $"在线 · {_bridge.Uin}" : "已离线";
      _statusLabel.TextColor = online ? UIColor.SystemGreen : UIColor.SecondaryLabel;
    };
    _cloud.Log += AppendLog;

    AppendLog("就绪。填入 QQ 号后点「扫码登录」。");
  }

  static UITextField MakeField(string placeholder) => new()
  {
    Placeholder = placeholder,
    BorderStyle = UITextBorderStyle.None,
    Font = UIFont.SystemFontOfSize(15),
    KeyboardType = UIKeyboardType.NumberPad,
    HeightAnchor = { }
  };

  static UIView Card(UIView inner)
  {
    var card = new UIView
    {
      BackgroundColor = UIColor.SecondarySystemBackground,
      Layer = { CornerRadius = 14 }
    };
    inner.TranslatesAutoresizingMaskIntoConstraints = false;
    card.AddSubview(inner);
    card.HeightAnchor.ConstraintEqualTo(50).Active = true;
    inner.Constraints.AddRange(new[]
    {
      inner.LeadingAnchor.ConstraintEqualTo(card.LeadingAnchor, 14),
      inner.TrailingAnchor.ConstraintEqualTo(card.TrailingAnchor, -14),
      inner.CenterYAnchor.ConstraintEqualTo(card.CenterYAnchor)
    });
    return card;
  }

  async Task StartAsync()
  {
    if (!long.TryParse(_uinField.Text, out long uin) || uin <= 0)
    {
      AppendLog("QQ 号无效");
      return;
    }
    _startButton.Enabled = false;
    _startButton.SetTitle("登录中…", UIControlState.Disabled);
    AppendLog($"开始登录 {uin}");

    KeepAlive.Start();

    _cloud.Config.SourceUrl = _sourceField.Text ?? "";
    _cloud.Config.TargetUin = long.TryParse(_targetField.Text, out long t) ? t : 0;
    _cloud.Config.Enabled = !string.IsNullOrWhiteSpace(_cloud.Config.SourceUrl) && _cloud.Config.TargetUin > 0;
    _cloud.Config.IntervalSec = 300;

    try
    {
      bool ok = await _bridge.StartAsync(uin, CancellationToken.None);
      if (!ok) { AppendLog("登录失败"); return; }
      _statusLabel.Text = $"在线 · {uin}";
      _statusLabel.TextColor = UIColor.SystemGreen;
      _qrView.Hidden = true;
      _startButton.SetTitle("已登录", UIControlState.Normal);
      if (_cloud.Config.Enabled)
      {
        _cloud.Start();
        AppendLog($"云端轮询已启动，每 {_cloud.Config.IntervalSec} 秒");
      }
    }
    catch (Exception e)
    {
      AppendLog($"异常：{e.Message}");
    }
    finally
    {
      _startButton.Enabled = true;
    }
  }

  async Task SyncNowAsync()
  {
    _cloud.Config.SourceUrl = _sourceField.Text ?? "";
    _cloud.Config.TargetUin = long.TryParse(_targetField.Text, out long t) ? t : 0;
    if (string.IsNullOrWhiteSpace(_cloud.Config.SourceUrl) || _cloud.Config.TargetUin <= 0)
    {
      AppendLog("请先填云端 URL 和目标号");
      return;
    }
    try
    {
      int n = await _cloud.PollOnceAsync(CancellationToken.None);
      AppendLog(n == 0 ? "没有新条目" : $"已发送 {n} 条");
    }
    catch (Exception e) { AppendLog($"同步失败：{e.Message}"); }
  }

  void ShowQr(byte[] png)
  {
    InvokeOnMainThread(() =>
    {
      _qrView.Image = UIImage.LoadFromData(NSData.FromArray(png));
      _qrView.Hidden = false;
      _statusLabel.Text = "请扫码";
    });
  }

  void AppendLog(string msg) => InvokeOnMainThread(() =>
  {
    _logView.Text += $"[{DateTime.Now:HH:mm:ss}] {msg}\n";
    var len = _logView.Text!.Length;
    if (len > 0) _logView.ScrollRangeToVisible(new NSRange(len - 1, 1));
  });
}
