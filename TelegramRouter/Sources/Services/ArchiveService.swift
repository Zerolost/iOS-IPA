import Foundation
import SwiftZip

// 压缩包下载 / 解压 / 重打包。zip 走 libzip（支持 AES 与密码）
@MainActor
final class ArchiveService {
  struct Entry: Sendable {
    let name: String
    let size: Int
  }

  enum ArchiveError: Error {
    case unsupported(String)
    case needPassword
    case wrongPassword
    case empty
    case tooLarge(String)
    case corrupt(String)

    var message: String {
      switch self {
      case .unsupported(let ext): return "暂不支持 .\(ext)（支持 zip / cbz / tar / gz；rar、7z 请先转 zip）"
      case .needPassword: return "压缩包已加密，需要密码"
      case .wrongPassword: return "密码不正确"
      case .empty: return "压缩包是空的"
      case .tooLarge(let s): return s
      case .corrupt(let s): return "无法解析压缩包：\(s)"
      }
    }
  }

  private let api: TelegramAPI
  private let configStore: ConfigStore
  private let workDir: URL

  init(api: TelegramAPI, configStore: ConfigStore) {
    self.api = api
    self.configStore = configStore
    let base: URL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
    workDir = base.appendingPathComponent("tgrouter-archive", isDirectory: true)
    try? FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
  }

  // MARK: - 下载

  func download(fileId: String, token: String, fileName: String) async throws -> URL {
    let info: JSONValue = try await api.getFile(token: token, fileId: fileId)
    guard let path: String = info.objectValue?["file_path"]?.stringValue,
          let url: URL = URL(string: "https://api.telegram.org/file/bot\(token)/\(path)") else {
      throw ArchiveError.corrupt("Telegram 未返回文件路径（Bot API 下载上限 20MB）")
    }
    let (tmp, response) = try await URLSession.shared.download(from: url)
    if let http: HTTPURLResponse = response as? HTTPURLResponse, http.statusCode != 200 {
      throw ArchiveError.corrupt("下载失败 HTTP \(http.statusCode)")
    }
    let safe: String = fileName.isEmpty ? "archive.bin" : fileName.replacingOccurrences(of: "/", with: "_")
    let dest: URL = workDir.appendingPathComponent("\(UUID().uuidString.prefix(8))-\(safe)")
    try? FileManager.default.removeItem(at: dest)
    try FileManager.default.moveItem(at: tmp, to: dest)
    return dest
  }

  // MARK: - 解压

  /// 依次尝试：无密码 → 用户临时密码 → 预设密码列表
  func extract(archiveURL: URL, fileName: String, extraPassword: String? = nil) throws -> (dir: URL, password: String?) {
    let ext: String = (fileName as NSString).pathExtension.lowercased()
    let outDir: URL = workDir.appendingPathComponent("x-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

    switch ext {
    case "zip", "cbz", "epub":
      var candidates: [String?] = [nil]
      if let extraPassword, !extraPassword.isEmpty { candidates.append(extraPassword) }
      for p: String in configStore.config.archive.presetPasswords where !p.isEmpty {
        if !candidates.contains(where: { $0 == p }) { candidates.append(p) }
      }
      var last: ArchiveError = .needPassword
      for pwd: String? in candidates {
        do {
          let files: [Entry] = try unzip(archiveURL, to: outDir, password: pwd)
          if files.isEmpty { throw ArchiveError.empty }
          return (outDir, pwd)
        } catch let e as ArchiveError {
          last = e
        } catch {
          last = .corrupt(error.localizedDescription)
        }
      }
      throw last
    case "tar":
      try extractTar(archiveURL, to: outDir)
      return (outDir, nil)
    case "gz", "tgz":
      try extractGzip(archiveURL, to: outDir)
      return (outDir, nil)
    default:
      throw ArchiveError.unsupported(ext.isEmpty ? "unknown" : ext)
    }
  }

  func unzip(_ url: URL, to dir: URL, password: String?) throws -> [Entry] {
    let archive: ZipArchive
    do {
      archive = try ZipArchive(url: url)
    } catch {
      throw ArchiveError.corrupt(error.localizedDescription)
    }
    if let pwd: String = password { try? archive.setDefaultPassword(pwd) }

    let count: Int = (try? archive.getEntryCount()) ?? 0
    guard count > 0 else { throw ArchiveError.empty }
    var written: [Entry] = []
    var sawEncrypted: Bool = false
    var sawBadPassword: Bool = false
    let root: String = dir.standardizedFileURL.path

    for i: Int in 0..<count {
      guard let entry: ZipEntry = try? archive.getEntry(index: i) else { continue }
      guard let name: String = try? entry.getName(), !name.hasSuffix("/") else { continue }
      let dest: URL = dir.appendingPathComponent(name)
      guard dest.standardizedFileURL.path.hasPrefix(root) else { continue }
      do {
        let reader: ZipEntryReader = try entry.open(password: password)
        let data: Data = try readAll(reader)
        try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: dest)
        written.append(Entry(name: name, size: data.count))
      } catch {
        let msg: String = String(describing: error).lowercased()
        if msg.contains("password") || msg.contains("encrypt") || msg.contains("zip_er_noent") == false {
          if password == nil { sawEncrypted = true } else { sawBadPassword = true }
        }
        continue
      }
    }

    if written.isEmpty {
      if sawBadPassword { throw ArchiveError.wrongPassword }
      if sawEncrypted { throw ArchiveError.needPassword }
      throw ArchiveError.empty
    }
    return written
  }

  private func readAll(_ reader: ZipEntryReader) throws -> Data {
    var out: Data = Data()
    let chunk: Int = 64 * 1024
    var buffer: Data = Data(count: chunk)
    while true {
      let read: Int = try buffer.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) -> Int in
        guard let base: UnsafeMutableRawPointer = raw.baseAddress else { return 0 }
        return try reader.read(buf: base, count: chunk)
      }
      if read <= 0 { break }
      out.append(buffer.prefix(read))
    }
    reader.close()
    return out
  }

  private func extractTar(_ url: URL, to dir: URL) throws {
    let data: Data = try Data(contentsOf: url, options: .mappedIfSafe)
    var offset: Int = 0
    let root: String = dir.standardizedFileURL.path
    while offset + 512 <= data.count {
      let header: Data = data.subdata(in: offset..<(offset + 512))
      if header.allSatisfy({ $0 == 0 }) { break }
      let name: String = header.slice(0, 100)
      let sizeStr: String = header.slice(124, 12).trimmingCharacters(in: CharacterSet(charactersIn: "\0 "))
      let size: Int = Int(sizeStr, radix: 8) ?? 0
      let type: UInt8 = header[156]
      offset += 512
      if (type == 0 || type == 48), !name.isEmpty {
        let dest: URL = dir.appendingPathComponent(name)
        if dest.standardizedFileURL.path.hasPrefix(root) {
          try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
          try data.subdata(in: offset..<Swift.min(offset + size, data.count)).write(to: dest)
        }
      }
      offset += ((size + 511) / 512) * 512
    }
  }

  private func extractGzip(_ url: URL, to dir: URL) throws {
    let data: Data = try Data(contentsOf: url, options: .mappedIfSafe)
    let out: Data = try (data as NSData).decompressed(using: .zlib) as Data
    try out.write(to: dir.appendingPathComponent(url.deletingPathExtension().lastPathComponent))
  }

  // MARK: - 重打包

  func repack(_ files: [URL], baseName: String) throws -> URL {
    let out: URL = workDir.appendingPathComponent("\(UUID().uuidString.prefix(8))-\(baseName).zip")
    try? FileManager.default.removeItem(at: out)
    let archive: ZipMutableArchive = try ZipMutableArchive(url: out, flags: [.create, .truncate])
    for f: URL in files {
      guard let source: ZipSource = try? ZipSource(url: f) else { continue }
      _ = try archive.addFile(name: f.lastPathComponent, source: source, flags: [.overwrite])
    }
    try? archive.close()
    return out
  }

  func cleanup() {
    let fm: FileManager = .default
    guard let items: [URL] = try? fm.contentsOfDirectory(at: workDir, includingPropertiesForKeys: nil) else { return }
    for i: URL in items { try? fm.removeItem(at: i) }
  }

  var workDirectory: URL { workDir }
}

extension Data {
  func slice(_ off: Int, _ len: Int) -> String {
    guard off < self.count else { return "" }
    let end: Int = Swift.min(off + len, self.count)
    let sub: Data = self.subdata(in: off..<end)
    return String(data: sub, encoding: .utf8) ?? ""
  }
}
