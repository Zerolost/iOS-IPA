using Foundation;
using UIKit;

namespace QqBridge;

public static class Program
{
  static void Main(string[] args) => UIApplication.Main(args, null, typeof(AppDelegate));
}

[Register("AppDelegate")]
public class AppDelegate : UIApplicationDelegate
{
  public override bool FinishedLaunching(UIApplication application, NSDictionary launchOptions) => true;
}

[Register("SceneDelegate")]
public class SceneDelegate : UIResponder, IUIWindowSceneDelegate
{
  [Export("window")]
  public UIWindow? Window { get; set; }

  [Export("scene:willConnectToSession:options:")]
  public void WillConnect(UIScene scene, UISceneSession session, UISceneConnectionOptions connectionOptions)
  {
    if (scene is not UIWindowScene windowScene) return;
    Window = new UIWindow(windowScene);
    Window.RootViewController = new MainViewController();
    Window.MakeKeyAndVisible();
  }
}
