import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#else
import Darwin
#endif

struct RouterPackRuntimeStore: Sendable {
  let directory: URL
  let file: URL

  init(directory: URL) throws {
    self.directory = directory
    self.file = directory.appendingPathComponent("runtime-v1.json", isDirectory: false)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  }

  func load() throws -> RouterPackStoredRuntime {
    guard FileManager.default.fileExists(atPath: file.path) else { return RouterPackStoredRuntime() }
    let decoder: JSONDecoder = JSONDecoder()
    decoder.dateDecodingStrategy = .millisecondsSince1970
    let state: RouterPackStoredRuntime = try decoder.decode(RouterPackStoredRuntime.self, from: Data(contentsOf: file))
    guard state.formatVersion == 1, state.activeId == nil || state.packs[state.activeId!] != nil else { throw RouterPackRuntimeError.storage("未知或不完整状态格式；未重置用户数据。") }
    return state
  }

  func save(_ state: RouterPackStoredRuntime) throws {
    let encoder: JSONEncoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    encoder.dateEncodingStrategy = .millisecondsSince1970
    let data: Data = try encoder.encode(state)
    let temporary: URL = directory.appendingPathComponent(".routerpack-\(UUID().uuidString).tmp")
    try data.write(to: temporary, options: [.withoutOverwriting])
    let handle: FileHandle = try FileHandle(forWritingTo: temporary)
    do {
      try handle.synchronize()
      try handle.close()
    } catch {
      try? handle.close()
      throw error
    }
    let result: Int32 = temporary.path.withCString { source in file.path.withCString { target in rename(source, target) } }
    guard result == 0 else { throw RouterPackRuntimeError.storage("原子替换失败 (\(errno))。") }
    let descriptor: Int32 = directory.path.withCString { open($0, O_RDONLY) }
    guard descriptor >= 0 else { throw RouterPackRuntimeError.storage("无法同步状态目录。") }
    let synchronized: Int32 = fsync(descriptor)
    _ = close(descriptor)
    guard synchronized == 0 else { throw RouterPackRuntimeError.storage("目录同步失败 (\(errno))。") }
  }
}

enum RouterPackCalendarParser {
  static func parse(_ data: Data, year: Int, provider: Int) throws -> [String: Bool] {
    guard data.count <= 2 * 1024 * 1024 else { throw RouterPackRuntimeError.invalid("日历响应过大。") }
    let root: JSONValue = try JSONDecoder().decode(JSONValue.self, from: data)
    var result: [String: Bool] = [:]
    if provider < 2 {
      guard let values: [JSONValue] = root.objectValue?["days"]?.arrayValue else { throw RouterPackRuntimeError.invalid("holiday-cn 格式无效。") }
      for value in values {
        guard let entry: [String: JSONValue] = value.objectValue, case .string(let date)? = entry["date"], case .bool(let off)? = entry["isOffDay"] else { throw RouterPackRuntimeError.invalid("holiday-cn 条目无效。") }
        try add(date, workday: !off, year: year, to: &result)
      }
    } else {
      guard let entries: [String: JSONValue] = root.objectValue else { throw RouterPackRuntimeError.invalid("jiejiariapi 格式无效。") }
      for (date, value) in entries {
        guard let entry: [String: JSONValue] = value.objectValue, case .bool(let off)? = entry["isOffDay"] else { throw RouterPackRuntimeError.invalid("jiejiariapi 条目无效。") }
        try add(date, workday: !off, year: year, to: &result)
      }
    }
    guard !result.isEmpty else { throw RouterPackRuntimeError.invalid("日历为空，使用工作日降级。") }
    return result
  }

  private static func add(_ date: String, workday: Bool, year: Int, to days: inout [String: Bool]) throws {
    let formatter: DateFormatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(secondsFromGMT: 8 * 3600)
    formatter.dateFormat = "yyyy-MM-dd"
    formatter.isLenient = false
    guard date.hasPrefix("\(year)-"), let parsed: Date = formatter.date(from: date), formatter.string(from: parsed) == date, days[date] == nil else { throw RouterPackRuntimeError.invalid("日历日期无效或重复。") }
    days[date] = workday
  }
}
