using CoreGraphics;
using Foundation;
using UIKit;

namespace QqBridge;

public sealed class MainViewController : UIViewController
{
  readonly BridgeService _bridge = new();
  readonly GitHubSource _github;

  UIScrollView _scrollView = null!;
  UIView _contentView = null!;
  UILabel _titleLabel = null!;
  UILabel _statusLabel = null!;
  UIImageView _qrView = null!;
  UITextField _uinField = null!;
  UITextField _signField = null!;
  UITextField _repoField = null!;
  UITextField _branchField = null!;
  UITextField _pathField = null!;
  UITextField _tokenField = null!;
  UITextField _targetField = null!;
  UITextField _extField = null!;
  UITextField[] _inputFields = Array.Empty<UITextField>();
  UIView[] _inputCards = Array.Empty<UIView>();
  UIButton _loginButton = null!;
  UIButton _syncButton = null!;
  UIView _monitorPanel = null!;
  UILabel _monitorLabel = null!;
  UITextView _logView = null!;
  bool _loginInProgress;
  bool _syncInProgress;

  public MainViewController()
  {
    _github = new GitHubSource(_bridge);
  }

  public override void ViewDidLoad()
  {
    base.ViewDidLoad();
    InvokeOnMainThread(() =>
    {
      View!.BackgroundColor = UIColor.SystemBackground;
      _scrollView = new UIScrollView
      {
        BackgroundColor = UIColor.SystemBackground,
        KeyboardDismissMode = UIScrollViewKeyboardDismissMode.OnDrag
      };
      _contentView = new UIView { BackgroundColor = UIColor.SystemBackground };
      View.AddSubview(_scrollView);
      _scrollView.AddSubview(_contentView);

      _titleLabel = new UILabel
      {
        Text = "QQ Bridge",
        Font = UIFont.SystemFontOfSize(30, UIFontWeight.Bold),
        TextAlignment = UITextAlignment.Center
      };
      _statusLabel = new UILabel
      {
        Text = "未登录",
        Font = UIFont.SystemFontOfSize(15),
        TextColor = UIColor.SecondaryLabel,
        TextAlignment = UITextAlignment.Center
      };
      _qrView = new UIImageView
      {
        ContentMode = UIViewContentMode.ScaleAspectFit,
        Hidden = true
      };
      _contentView.AddSubview(_titleLabel);
      _contentView.AddSubview(_statusLabel);
      _contentView.AddSubview(_qrView);

      _uinField = MakeField("QQ 号", UIKeyboardType.NumberPad);
      _signField = MakeField("签名服务器", UIKeyboardType.Url);
      _signField.Text = "https://sign.lagrangecore.org";
      _repoField = MakeField("owner/repo");
      _branchField = MakeField("分支");
      _branchField.Text = "main";
      _pathField = MakeField("docs/upload");
      _tokenField = MakeField("私密仓库需要");
      _tokenField.SecureTextEntry = false;
      _targetField = MakeField("目标群号/好友号", UIKeyboardType.NumberPad);
      _extField = MakeField(".png,.jpg,.pdf，空=全部");
      _inputFields = new[]
      {
        _uinField, _signField, _repoField, _branchField,
        _pathField, _tokenField, _targetField, _extField
      };
      _inputCards = new UIView[_inputFields.Length];
      for (int i = 0; i < _inputFields.Length; i++)
      {
        _inputCards[i] = Card(_inputFields[i]);
        _contentView.AddSubview(_inputCards[i]);
      }

      _loginButton = MakeButton("扫码登录", UIColor.SystemBlue, UIColor.White);
      _loginButton.TouchUpInside += async (_, _) => await LoginAsync();
      _syncButton = MakeButton("立即同步", UIColor.SecondarySystemFill, UIColor.Label);
      _syncButton.TouchUpInside += async (_, _) => await SyncAsync();
      _contentView.AddSubview(_loginButton);
      _contentView.AddSubview(_syncButton);

      _monitorPanel = new UIView
      {
        BackgroundColor = UIColor.SecondarySystemBackground,
        Layer = { CornerRadius = 12 }
      };
      _monitorLabel = new UILabel
      {
        Font = UIFont.FromName("Menlo", 12) ?? UIFont.SystemFontOfSize(12),
        TextColor = UIColor.Label,
        Lines = 0
      };
      _monitorPanel.AddSubview(_monitorLabel);
      _contentView.AddSubview(_monitorPanel);
      _logView = new UITextView
      {
        Editable = false,
        ScrollEnabled = true,
        Font = UIFont.FromName("Menlo", 11) ?? UIFont.SystemFontOfSize(11),
        TextColor = UIColor.Label,
        BackgroundColor = UIColor.SecondarySystemBackground,
        Layer = { CornerRadius = 12 },
        TextContainerInset = new UIEdgeInsets(10, 10, 10, 10)
      };
      _contentView.AddSubview(_logView);

      _bridge.Log += AppendLog;
      _bridge.QrCodeReady += ShowQr;
      _bridge.OnlineChanged += online => InvokeOnMainThread(() =>
      {
        _statusLabel.Text = online ? $"在线 · {_bridge.Uin}" : "已离线";
        _statusLabel.TextColor = online ? UIColor.SystemGreen : UIColor.SecondaryLabel;
        RefreshMonitor();
      });
      _github.Log += msg =>
      {
        AppendLog(msg);
        RefreshMonitor();
      };

      RestoreConfig();
      foreach (var field in _inputFields)
        field.EditingChanged += (_, _) => SaveConfig();
      RefreshMonitor();
      AppendLog("就绪。填入 QQ 号后点「扫码登录」；GitHub 目标默认按群发送。");
    });
  }

  public override void ViewDidLayoutSubviews()
  {
    base.ViewDidLayoutSubviews();
    InvokeOnMainThread(() =>
    {
      if (_scrollView is null || View is null) return;
      nfloat width = View.Bounds.Width;
      nfloat safeTop = View.SafeAreaInsets.Top;
      nfloat height = (nfloat)Math.Max(0, (double)(View.Bounds.Height - safeTop - View.SafeAreaInsets.Bottom));
      nfloat contentWidth = (nfloat)Math.Max(0, (double)(width - 40));
      nfloat y = 20;
      const int gap = 14;

      _scrollView.Frame = new CGRect(0, safeTop, width, height);
      _titleLabel.Frame = new CGRect(20, y, contentWidth, 40);
      y += 40 + gap;
      _statusLabel.Frame = new CGRect(20, y, contentWidth, 24);
      y += 24 + gap;
      nfloat qrHeight = _qrView.Hidden ? 0 : 200;
      _qrView.Frame = new CGRect(20, y, contentWidth, qrHeight);
      if (qrHeight > 0) y += qrHeight + gap;

      for (int i = 0; i < _inputCards.Length; i++)
      {
        _inputCards[i].Frame = new CGRect(20, y, contentWidth, 50);
        _inputFields[i].Frame = new CGRect(14, 0, (nfloat)Math.Max(0, (double)(contentWidth - 28)), 50);
        y += 50 + gap;
      }
      _loginButton.Frame = new CGRect(20, y, contentWidth, 50);
      y += 50 + gap;
      _syncButton.Frame = new CGRect(20, y, contentWidth, 50);
      y += 50 + gap;
      _monitorPanel.Frame = new CGRect(20, y, contentWidth, 120);
      _monitorLabel.Frame = new CGRect(12, 10, (nfloat)Math.Max(0, (double)(contentWidth - 24)), 100);
      y += 120 + gap;
      _logView.Frame = new CGRect(20, y, contentWidth, 180);
      y += 180 + 20;
      _contentView.Frame = new CGRect(0, 0, width, y);
      _scrollView.ContentSize = new CGSize(width, y);
    });
  }

  // 这些工厂仅在 ViewDidLoad 的主线程回调内调用。
  static UITextField MakeField(string placeholder, UIKeyboardType keyboard = UIKeyboardType.Default) => new()
  {
    Placeholder = placeholder,
    BorderStyle = UITextBorderStyle.None,
    Font = UIFont.SystemFontOfSize(15),
    KeyboardType = keyboard,
    AutocapitalizationType = UITextAutocapitalizationType.None,
    AutocorrectionType = UITextAutocorrectionType.No,
    SpellCheckingType = UITextSpellCheckingType.No
  };

  static UIView Card(UITextField field)
  {
    var card = new UIView
    {
      BackgroundColor = UIColor.SecondarySystemBackground,
      Layer = { CornerRadius = 14 }
    };
    card.AddSubview(field);
    return card;
  }

  static UIButton MakeButton(string title, UIColor background, UIColor foreground)
  {
    var button = UIButton.FromType(UIButtonType.System);
    button.SetTitle(title, UIControlState.Normal);
    button.TitleLabel!.Font = UIFont.SystemFontOfSize(17, UIFontWeight.Semibold);
    button.BackgroundColor = background;
    button.SetTitleColor(foreground, UIControlState.Normal);
    button.Layer.CornerRadius = 14;
    return button;
  }

  async Task LoginAsync()
  {
    long uin = 0;
    bool ready = false;
    InvokeOnMainThread(() =>
    {
      if (_loginInProgress || _syncInProgress) return;
      if (_bridge.IsOnline)
      {
        AppendLog("QQ 已在线，无需重复登录。");
        return;
      }
      if (!long.TryParse(_uinField.Text, out uin) || uin <= 0)
      {
        AppendLog("QQ 号无效，必须为正整数。");
        return;
      }
      _bridge.SignServerUrl = (_signField.Text ?? "").Trim();
      ApplyGitHubConfig();
      _github.Stop();
      _loginInProgress = true;
      ready = true;
      _loginButton.SetTitle("登录中…", UIControlState.Normal);
      _loginButton.SetTitle("登录中…", UIControlState.Disabled);
      _loginButton.Enabled = false;
      _syncButton.Enabled = false;
      _statusLabel.Text = "登录中…";
      _statusLabel.TextColor = UIColor.SecondaryLabel;
      _qrView.Hidden = true;
      View!.EndEditing(true);
      View.SetNeedsLayout();
    });
    if (!ready) return;

    try
    {
      AppendLog($"开始登录 {uin}");
      KeepAlive.Start();
      bool ok = await _bridge.StartAsync(uin, CancellationToken.None);
      if (!ok)
      {
        AppendLog("登录失败，请查看上方具体错误码。");
        InvokeOnMainThread(() =>
        {
          _statusLabel.Text = "登录失败";
          _statusLabel.TextColor = UIColor.SecondaryLabel;
        });
        return;
      }
      InvokeOnMainThread(() =>
      {
        _statusLabel.Text = $"在线 · {_bridge.Uin}";
        _statusLabel.TextColor = UIColor.SystemGreen;
        _qrView.Hidden = true;
        View!.SetNeedsLayout();
      });
      if (_github.Config.Enabled)
      {
        _github.Start();
        AppendLog($"GitHub 轮询已启动，每 {_github.Config.IntervalSec} 秒。");
      }
    }
    catch (Exception ex)
    {
      AppendLog($"登录异常：{ex.Message}");
      InvokeOnMainThread(() =>
      {
        _statusLabel.Text = "登录异常";
        _statusLabel.TextColor = UIColor.SecondaryLabel;
      });
    }
    finally
    {
      InvokeOnMainThread(() =>
      {
        _loginInProgress = false;
        _loginButton.SetTitle("扫码登录", UIControlState.Normal);
        _loginButton.SetTitle("扫码登录", UIControlState.Disabled);
        _loginButton.Enabled = true;
        _syncButton.Enabled = true;
      });
      RefreshMonitor();
    }
  }

  async Task SyncAsync()
  {
    bool ready = false;
    InvokeOnMainThread(() =>
    {
      if (_syncInProgress || _loginInProgress) return;
      ApplyGitHubConfig();
      if (!_github.Config.Enabled)
      {
        AppendLog("请填写有效的 owner/repo 和正整数目标群号/好友号。");
        return;
      }
      _syncInProgress = true;
      ready = true;
      _syncButton.Enabled = false;
      _loginButton.Enabled = false;
      View!.EndEditing(true);
    });
    if (!ready) return;

    try
    {
      int failuresBefore;
      lock (_bridge.Stats) failuresBefore = _bridge.Stats.FailCount;
      int count = await _github.PollOnceAsync(CancellationToken.None);
      bool hadErrors;
      lock (_bridge.Stats) hadErrors = _bridge.Stats.FailCount > failuresBefore;
      AppendLog(hadErrors
        ? $"同步结束：发送 {count} 条，存在错误，请查看日志。"
        : $"同步完成：发送 {count} 条。");
    }
    catch (Exception ex)
    {
      AppendLog($"同步失败：{ex.Message}");
    }
    finally
    {
      InvokeOnMainThread(() =>
      {
        _syncInProgress = false;
        _syncButton.Enabled = true;
        _loginButton.Enabled = true;
      });
      RefreshMonitor();
    }
  }

  void ApplyGitHubConfig() => InvokeOnMainThread(() =>
  {
    string[] repository = (_repoField.Text ?? "").Trim().Split('/');
    bool validRepository = repository.Length == 2
      && !string.IsNullOrWhiteSpace(repository[0])
      && !string.IsNullOrWhiteSpace(repository[1]);
    long target = long.TryParse(_targetField.Text, out long parsed) && parsed > 0 ? parsed : 0;
    var previous = _github.Config;
    _github.Config = new GitHubConfig
    {
      Owner = validRepository ? repository[0].Trim() : "",
      Repo = validRepository ? repository[1].Trim() : "",
      Branch = string.IsNullOrWhiteSpace(_branchField.Text) ? "main" : _branchField.Text!.Trim(),
      Path = (_pathField.Text ?? "").Trim().Trim('/'),
      Token = (_tokenField.Text ?? "").Trim(),
      TargetType = previous.TargetType,
      TargetUin = target,
      Extensions = (_extField.Text ?? "").Trim().Replace('，', ','),
      IntervalSec = previous.IntervalSec,
      Recursive = previous.Recursive,
      Enabled = validRepository && target > 0
    };
    SaveConfig();
  });

  void RestoreConfig() => InvokeOnMainThread(() =>
  {
    var defaults = NSUserDefaults.StandardUserDefaults;
    _uinField.Text = defaults.StringForKey("uin") ?? "";
    _signField.Text = defaults.StringForKey("signUrl") ?? "https://sign.lagrangecore.org";
    _repoField.Text = defaults.StringForKey("repo") ?? "";
    _branchField.Text = defaults.StringForKey("branch") ?? "main";
    _pathField.Text = defaults.StringForKey("path") ?? "";
    _tokenField.Text = defaults.StringForKey("token") ?? "";
    _targetField.Text = defaults.StringForKey("target") ?? "";
    _extField.Text = defaults.StringForKey("ext") ?? "";
  });

  void SaveConfig() => InvokeOnMainThread(() =>
  {
    var defaults = NSUserDefaults.StandardUserDefaults;
    defaults.SetString(_uinField.Text ?? "", "uin");
    defaults.SetString(_signField.Text ?? "", "signUrl");
    defaults.SetString(_repoField.Text ?? "", "repo");
    defaults.SetString(_branchField.Text ?? "", "branch");
    defaults.SetString(_pathField.Text ?? "", "path");
    defaults.SetString(_tokenField.Text ?? "", "token");
    defaults.SetString(_targetField.Text ?? "", "target");
    defaults.SetString(_extField.Text ?? "", "ext");
  });

  void RefreshMonitor() => InvokeOnMainThread(() =>
  {
    _monitorLabel.Text = _bridge.Stats.Summary();
  });

  void ShowQr(byte[] png) => InvokeOnMainThread(() =>
  {
    using var data = NSData.FromArray(png);
    var image = UIImage.LoadFromData(data);
    if (image is null)
    {
      AppendLog("二维码图片解析失败。");
      return;
    }
    _qrView.Image = image;
    _qrView.Hidden = false;
    _statusLabel.Text = "请使用 QQ 扫码登录";
    _statusLabel.TextColor = UIColor.SecondaryLabel;
    View!.SetNeedsLayout();
  });

  void AppendLog(string message) => InvokeOnMainThread(() =>
  {
    _logView.Text = (_logView.Text ?? "") + $"[{DateTime.Now:HH:mm:ss}] {message}\n";
    int length = _logView.Text!.Length;
    if (length > 0)
      _logView.ScrollRangeToVisible(new NSRange(length - 1, 1));
  });
}
