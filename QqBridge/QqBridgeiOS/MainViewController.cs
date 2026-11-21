using CoreGraphics;
using Foundation;
using UIKit;

namespace QqBridge;

public sealed class MainViewController : UIViewController
{
  readonly BridgeService _bridge = new();
  readonly CloudSync _cloud;

  UIScrollView _scrollView = null!;
  UIView _contentView = null!;
  UILabel _titleLabel = null!;
  UITextField _uinField = null!;
  UITextField _sourceField = null!;
  UITextField _targetField = null!;
  UIView _uinCard = null!;
  UIView _sourceCard = null!;
  UIView _targetCard = null!;
  UILabel _statusLabel = null!;
  UIImageView _qrView = null!;
  UITextView _logView = null!;
  UIButton _startButton = null!;
  UIButton _sendButton = null!;

  public MainViewController()
  {
    _cloud = new CloudSync(_bridge);
  }

  public override void ViewDidLoad()
  {
    base.ViewDidLoad();
    View!.BackgroundColor = UIColor.SystemBackground;

    _scrollView = new UIScrollView { BackgroundColor = UIColor.SystemBackground };
    View.AddSubview(_scrollView);
    _contentView = new UIView { BackgroundColor = UIColor.SystemBackground };
    _scrollView.AddSubview(_contentView);

    _titleLabel = new UILabel
    {
      Text = "QQ Bridge",
      Font = UIFont.SystemFontOfSize(30, UIFontWeight.Bold),
      TextAlignment = UITextAlignment.Center
    };
    _contentView.AddSubview(_titleLabel);

    _statusLabel = new UILabel
    {
      Text = "未登录",
      Font = UIFont.SystemFontOfSize(15),
      TextColor = UIColor.SecondaryLabel,
      TextAlignment = UITextAlignment.Center
    };
    _contentView.AddSubview(_statusLabel);

    _qrView = new UIImageView { ContentMode = UIViewContentMode.ScaleAspectFit, Hidden = true };
    _contentView.AddSubview(_qrView);

    _uinField = MakeField("QQ 号");
    _sourceField = MakeField("云端清单 URL（JSON）");
    _targetField = MakeField("目标群号 / 好友号");
    _uinCard = Card(_uinField);
    _sourceCard = Card(_sourceField);
    _targetCard = Card(_targetField);
    _contentView.AddSubview(_uinCard);
    _contentView.AddSubview(_sourceCard);
    _contentView.AddSubview(_targetCard);

    _startButton = UIButton.FromType(UIButtonType.System);
    _startButton.SetTitle("扫码登录", UIControlState.Normal);
    _startButton.TitleLabel!.Font = UIFont.SystemFontOfSize(17, UIFontWeight.Semibold);
    _startButton.BackgroundColor = UIColor.SystemBlue;
    _startButton.SetTitleColor(UIColor.White, UIControlState.Normal);
    _startButton.Layer.CornerRadius = 14;
    _startButton.TouchUpInside += async (_, _) => await StartAsync();
    _contentView.AddSubview(_startButton);

    _sendButton = UIButton.FromType(UIButtonType.System);
    _sendButton.SetTitle("立即同步云端", UIControlState.Normal);
    _sendButton.TitleLabel!.Font = UIFont.SystemFontOfSize(17, UIFontWeight.Semibold);
    _sendButton.BackgroundColor = UIColor.SecondarySystemFill;
    _sendButton.SetTitleColor(UIColor.Label, UIControlState.Normal);
    _sendButton.Layer.CornerRadius = 14;
    _sendButton.TouchUpInside += async (_, _) => await SyncNowAsync();
    _contentView.AddSubview(_sendButton);

    _logView = new UITextView
    {
      Editable = false,
      ScrollEnabled = true,
      Font = UIFont.FromName("Menlo", 11) ?? UIFont.SystemFontOfSize(11),
      BackgroundColor = UIColor.SecondarySystemBackground,
      Layer = { CornerRadius = 12 },
      TextContainerInset = new UIEdgeInsets(10, 10, 10, 10)
    };
    _contentView.AddSubview(_logView);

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

  // 每次完整重算 frame，确保多次布局调用结果一致。
  public override void ViewDidLayoutSubviews()
  {
    base.ViewDidLayoutSubviews();
    nfloat width = View.Bounds.Width;
    nfloat safeTop = View.SafeAreaInsets.Top;
    nfloat contentWidth = width - 40;
    nfloat y = 20;

    _scrollView.Frame = new CGRect(0, safeTop, width, View.Bounds.Height - safeTop - View.SafeAreaInsets.Bottom);
    _titleLabel.Frame = new CGRect(20, y, contentWidth, 40);
    y += 40 + 14;
    _statusLabel.Frame = new CGRect(20, y, contentWidth, 24);
    y += 24 + 14;
    _qrView.Frame = new CGRect(20, y, contentWidth, 200);
    _qrView.Hidden = _qrView.Image == null;
    y += (_qrView.Hidden ? 0 : 200) + 14;

    _uinCard.Frame = new CGRect(20, y, contentWidth, 50);
    _uinField.Frame = new CGRect(14, 0, contentWidth - 28, 50);
    y += 50 + 14;
    _sourceCard.Frame = new CGRect(20, y, contentWidth, 50);
    _sourceField.Frame = new CGRect(14, 0, contentWidth - 28, 50);
    y += 50 + 14;
    _targetCard.Frame = new CGRect(20, y, contentWidth, 50);
    _targetField.Frame = new CGRect(14, 0, contentWidth - 28, 50);
    y += 50 + 14;
    _startButton.Frame = new CGRect(20, y, contentWidth, 50);
    y += 50 + 14;
    _sendButton.Frame = new CGRect(20, y, contentWidth, 50);
    y += 50 + 14;
    _logView.Frame = new CGRect(20, y, contentWidth, 180);
    y += 180 + 24;

    _contentView.Frame = new CGRect(0, 0, width, y);
    _scrollView.ContentSize = new CGSize(width, y);
  }

  static UITextField MakeField(string placeholder) => new()
  {
    Placeholder = placeholder,
    BorderStyle = UITextBorderStyle.None,
    Font = UIFont.SystemFontOfSize(15),
    KeyboardType = UIKeyboardType.NumberPad
  };

  static UIView Card(UIView inner)
  {
    var card = new UIView
    {
      BackgroundColor = UIColor.SecondarySystemBackground,
      Layer = { CornerRadius = 14 }
    };
    card.AddSubview(inner);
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
      View.SetNeedsLayout();
    });
  }

  void AppendLog(string msg) => InvokeOnMainThread(() =>
  {
    _logView.Text += $"[{DateTime.Now:HH:mm:ss}] {msg}\n";
    var len = _logView.Text!.Length;
    if (len > 0) _logView.ScrollRangeToVisible(new NSRange(len - 1, 1));
  });
}
