import UIKit

@MainActor
enum Haptics {
  private static let selection: UISelectionFeedbackGenerator = UISelectionFeedbackGenerator()
  private static let notify: UINotificationFeedbackGenerator = UINotificationFeedbackGenerator()
  private static let rigidGen: UIImpactFeedbackGenerator = UIImpactFeedbackGenerator(style: .rigid)

  static func tap() {
    selection.selectionChanged()
  }

  static func success() { notify.notificationOccurred(.success) }
  static func warning() { notify.notificationOccurred(.warning) }
  static func error() { notify.notificationOccurred(.error) }
  static func rigid() { rigidGen.impactOccurred() }
}
