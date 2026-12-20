import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(UIKit)
import UIKit
#endif

enum GroupAIImage {
  static func dataURL(api: TelegramAPI, token: String, fileId: String, declaredBytes: Int?) async throws -> String? {
    guard (declaredBytes ?? 0) <= 8_000_000 else { return nil }
    try Task.checkCancellation()
    let result: JSONValue = try await api.call("getFile", .object(["file_id": .string(fileId)]), token: token)
    guard let object: [String: JSONValue] = result.objectValue,
          (object["file_size"]?.intValue ?? 0) <= 8_000_000,
          let path: String = object["file_path"]?.stringValue,
          !path.isEmpty, !path.hasPrefix("/"), !path.contains("\\"), !path.contains("%"),
          !path.split(separator: "/").contains(".."), !path.contains("?"), !path.contains("#") else { return nil }
    var components: URLComponents = URLComponents()
    components.scheme = "https"
    components.host = "api.telegram.org"
    components.path = "/file/bot\(token)/\(path)"
    guard let url: URL = components.url else { return nil }
    var request: URLRequest = URLRequest(url: url)
    request.timeoutInterval = 30
    let connection: AIStreamConnection = AIStreamConnection()
    defer { connection.cancel() }
    let data: Data = try await withTaskCancellationHandler(operation: {
      var bytes: Data = Data()
      var valid: Bool = false
      for try await event: AIStreamNetworkEvent in connection.open(request) {
        try Task.checkCancellation()
        switch event {
        case .response(let code, let contentType):
          valid = code == 200 && (contentType.lowercased().hasPrefix("image/") || contentType.lowercased().hasPrefix("application/octet-stream"))
          if !valid { throw GroupAIError.invalid("图片下载响应无效") }
        case .data(let chunk):
          guard valid, bytes.count + chunk.count <= 8_000_000 else {
            throw GroupAIError.invalid("图片下载超过安全上限")
          }
          bytes.append(chunk)
        }
      }
      return bytes
    }, onCancel: { connection.cancel() })
    connection.cancel()
    try Task.checkCancellation()
    return resizedDataURL(data)
  }

  static func resizedDataURL(_ data: Data) -> String? {
    #if canImport(UIKit)
    guard data.count <= 8_000_000, let image: UIImage = UIImage(data: data),
          image.size.width > 0, image.size.height > 0,
          image.size.width * image.size.height <= 80_000_000 else { return nil }
    let scale: CGFloat = min(1, 1280 / max(image.size.width, image.size.height))
    let size: CGSize = CGSize(width: max(1, floor(image.size.width * scale)), height: max(1, floor(image.size.height * scale)))
    let format: UIGraphicsImageRendererFormat = UIGraphicsImageRendererFormat()
    format.scale = 1
    format.opaque = true
    let renderer: UIGraphicsImageRenderer = UIGraphicsImageRenderer(size: size, format: format)
    let resized: UIImage = renderer.image { (context: UIGraphicsImageRendererContext) in
      UIColor.white.setFill()
      context.cgContext.fill(CGRect(origin: .zero, size: size))
      image.draw(in: CGRect(origin: .zero, size: size))
    }
    for quality: CGFloat in [0.8, 0.6, 0.4, 0.25] {
      if let jpeg: Data = resized.jpegData(compressionQuality: quality), jpeg.count <= 1_500_000 {
        return "data:image/jpeg;base64," + jpeg.base64EncodedString()
      }
    }
    return nil
    #else
    return nil
    #endif
  }
}
