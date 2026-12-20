import Foundation

struct RouterWorkflowLibraryHarnessFailure: LocalizedError {
  let errorDescription: String?
}

@main
struct RouterWorkflowLibraryHarness {
  @MainActor
  static func main() throws {
    guard CommandLine.arguments.count == 6 else {
      throw RouterWorkflowLibraryHarnessFailure(errorDescription: "usage: RouterWorkflowLibraryHarness schema.json notice.json faq.json digest.json copilot.json")
    }
    let schemaData: Data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
    let noticeData: Data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2]))
    let faqData: Data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[3]))
    let digestData: Data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[4]))
    let copilotData: Data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[5]))
    let temporaryRoot: URL = FileManager.default.temporaryDirectory.appendingPathComponent("router-workflow-library-harness-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: temporaryRoot) }

    var configurationChanges: Int = 0
    let library: RouterWorkflowLibrary = try RouterWorkflowLibrary(directory: temporaryRoot, schemaData: schemaData)
    library.onConfigurationChange = { configurationChanges += 1 }
    let noticeID: String = try library.importPack(noticeData)
    try require(noticeID == "group-notice", "imported notice ID")
    try require(configurationChanges == 1, "import callback")
    let imported: RouterWorkflowInstall = try install(noticeID, in: library)
    try require(!imported.enabled && imported.chatIds.isEmpty && imported.data == noticeData, "new import is disabled and unapproved")
    try require(try !library.reserve(id: noticeID, chatId: 1001, flowId: "guide", at: Date()), "unapproved pack cannot reserve")

    try library.setApproval(id: noticeID, chatIds: [1001], enabled: true)
    try require(configurationChanges == 2, "approval callback")
    let approved: RouterWorkflowInstall = try install(noticeID, in: library)
    try require(approved.enabled && approved.chatIds == [1001], "approval stored")
    try require(try !library.reserve(id: noticeID, chatId: 1002, flowId: "guide", at: Date()), "other chat cannot reserve")

    let invalidData: Data = Data("{ invalid plugin".utf8)
    do {
      _ = try library.importPack(invalidData)
      throw RouterWorkflowLibraryHarnessFailure(errorDescription: "invalid import unexpectedly succeeded")
    } catch is RouterWorkflowLibraryHarnessFailure {
      throw RouterWorkflowLibraryHarnessFailure(errorDescription: "invalid import unexpectedly succeeded")
    } catch {}
    try require(configurationChanges == 2, "failed import does not trigger callback")
    let afterInvalid: RouterWorkflowInstall = try install(noticeID, in: library)
    try require(afterInvalid.enabled && afterInvalid.chatIds == [1001] && afterInvalid.data == noticeData, "failed import preserves in-memory approval and raw data")
    let failedWriteRoot: URL = FileManager.default.temporaryDirectory.appendingPathComponent("router-workflow-library-write-failure-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: failedWriteRoot) }
    let failedWriteLibrary: RouterWorkflowLibrary = try RouterWorkflowLibrary(directory: failedWriteRoot, schemaData: schemaData)
    let blockingDirectory: URL = failedWriteRoot.appendingPathComponent("router-workflow-library-v1.json", isDirectory: true)
    try FileManager.default.createDirectory(at: blockingDirectory, withIntermediateDirectories: true)
    do {
      _ = try failedWriteLibrary.importPack(noticeData)
      throw RouterWorkflowLibraryHarnessFailure(errorDescription: "write failure unexpectedly succeeded")
    } catch is RouterWorkflowLibraryHarnessFailure {
      throw RouterWorkflowLibraryHarnessFailure(errorDescription: "write failure unexpectedly succeeded")
    } catch {}
    try require(failedWriteLibrary.installs.isEmpty, "failed persistence does not mutate memory")
    let approvalFailureRoot: URL = FileManager.default.temporaryDirectory.appendingPathComponent("router-workflow-library-approval-failure-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: approvalFailureRoot) }
    let approvalFailureLibrary: RouterWorkflowLibrary = try RouterWorkflowLibrary(directory: approvalFailureRoot, schemaData: schemaData)
    _ = try approvalFailureLibrary.importPack(noticeData)
    let approvalFile: URL = approvalFailureRoot.appendingPathComponent("router-workflow-library-v1.json", isDirectory: false)
    let approvalBackup: URL = approvalFailureRoot.appendingPathComponent("preserved-library.json", isDirectory: false)
    try FileManager.default.moveItem(at: approvalFile, to: approvalBackup)
    try FileManager.default.createDirectory(at: approvalFile, withIntermediateDirectories: true)
    do {
      try approvalFailureLibrary.setApproval(id: noticeID, chatIds: [1001], enabled: true)
      throw RouterWorkflowLibraryHarnessFailure(errorDescription: "failed approval persistence unexpectedly succeeded")
    } catch is RouterWorkflowLibraryHarnessFailure {
      throw RouterWorkflowLibraryHarnessFailure(errorDescription: "failed approval persistence unexpectedly succeeded")
    } catch {}
    let unchangedApproval: RouterWorkflowInstall = try install(noticeID, in: approvalFailureLibrary)
    try require(!unchangedApproval.enabled && unchangedApproval.chatIds.isEmpty, "failed approval persistence does not mutate memory")

    let reopened: RouterWorkflowLibrary = try RouterWorkflowLibrary(directory: temporaryRoot, schemaData: schemaData)
    reopened.onConfigurationChange = { configurationChanges += 1 }
    let reopenedNotice: RouterWorkflowInstall = try install(noticeID, in: reopened)
    try require(reopenedNotice.enabled && reopenedNotice.chatIds == [1001] && reopenedNotice.data == noticeData, "approval and raw data survive reopen")
    try require(try reopened.exportData(id: noticeID) == noticeData, "export preserves original raw bytes")

    guard let noticeText: String = String(data: noticeData, encoding: .utf8), noticeText.contains("\"version\": \"1.0.0\"") else {
      throw RouterWorkflowLibraryHarnessFailure(errorDescription: "notice sample version fixture changed")
    }
    let updatedNoticeData: Data = Data(noticeText.replacingOccurrences(of: "\"version\": \"1.0.0\"", with: "\"version\": \"1.0.1\"").utf8)
    _ = try reopened.importPack(updatedNoticeData)
    let updatedNotice: RouterWorkflowInstall = try install(noticeID, in: reopened)
    try require(!updatedNotice.enabled && updatedNotice.chatIds.isEmpty && updatedNotice.data == updatedNoticeData, "updated package revokes approval and disables")
    try require(try !reopened.reserve(id: noticeID, chatId: 1001, flowId: "guide", at: Date()), "updated package cannot reuse approval")

    _ = try reopened.importPack(faqData)
    _ = try reopened.importPack(copilotData)
    let quotaData: Data = Data(String(decoding: digestData, as: UTF8.self).replacingOccurrences(of: "\"daily_runs\": 12", with: "\"daily_runs\": 2").utf8)
    let digestID: String = try reopened.importPack(quotaData)
    try reopened.setApproval(id: digestID, chatIds: [2001, 2003], enabled: true)
    let beforeReservations: Int = configurationChanges
    let formatter: ISO8601DateFormatter = ISO8601DateFormatter()
    guard let firstReservation: Date = formatter.date(from: "2026-12-18T18:30:00+08:00"),
          let quietReservation: Date = formatter.date(from: "2026-12-18T07:59:00+08:00"),
          let afterQuiet: Date = formatter.date(from: "2026-12-18T08:00:00+08:00") else {
      throw RouterWorkflowLibraryHarnessFailure(errorDescription: "invalid fixed reservation date")
    }
    try require(try !reopened.reserve(id: digestID, chatId: 2003, flowId: "evening", at: quietReservation, slot: "daily"), "quiet hours reject reservation")
    try require(try reopened.reserve(id: digestID, chatId: 2003, flowId: "evening", at: afterQuiet, slot: "daily"), "reservation is allowed when quiet hours end")
    try require(try reopened.reserve(id: digestID, chatId: 2001, flowId: "evening", at: firstReservation, slot: "daily"), "first daily slot reserves")
    try require(try !reopened.reserve(id: digestID, chatId: 2001, flowId: "evening", at: firstReservation.addingTimeInterval(60), slot: "daily"), "cooldown blocks early repeat")
    try require(try !reopened.reserve(id: digestID, chatId: 2001, flowId: "evening", at: firstReservation.addingTimeInterval(120), slot: "daily"), "same flow daily slot is unique")
    try require(try reopened.reserve(id: digestID, chatId: 2001, flowId: "follow", at: firstReservation.addingTimeInterval(120)), "different flow may reserve after cooldown")
    try require(try !reopened.reserve(id: digestID, chatId: 2001, flowId: "follow", at: firstReservation.addingTimeInterval(119)), "clock rollback cannot reset cooldown or budget")
    try require(try reopened.reserve(id: digestID, chatId: 2003, flowId: "evening", at: afterQuiet.addingTimeInterval(121)), "daily quota second reservation")
    try require(try !reopened.reserve(id: digestID, chatId: 2003, flowId: "evening", at: afterQuiet.addingTimeInterval(242)), "daily quota blocks excess reservations")
    try require(configurationChanges == beforeReservations, "reservation never invokes configuration callback")

    let quotaReopened: RouterWorkflowLibrary = try RouterWorkflowLibrary(directory: temporaryRoot, schemaData: schemaData)
    try require(try !quotaReopened.reserve(id: digestID, chatId: 2001, flowId: "evening", at: firstReservation.addingTimeInterval(180), slot: "daily"), "daily slot survives reopen")
    try require(try !quotaReopened.reserve(id: digestID, chatId: 2001, flowId: "follow", at: firstReservation.addingTimeInterval(180)), "cooldown survives reopen")
    let nextDay: Date = firstReservation.addingTimeInterval(24 * 60 * 60)
    try require(try quotaReopened.reserve(id: digestID, chatId: 2001, flowId: "evening", at: nextDay, slot: "daily"), "daily slot and budget roll over on local day")
    try require(try !quotaReopened.reserve(id: digestID, chatId: 2002, flowId: "evening", at: nextDay, slot: "daily"), "chat authorization remains isolated")

    let finalLibrary: RouterWorkflowLibrary = try RouterWorkflowLibrary(directory: temporaryRoot, schemaData: schemaData)
    let finalNotice: RouterWorkflowInstall = try install(noticeID, in: finalLibrary)
    let finalDigest: RouterWorkflowInstall = try install(digestID, in: finalLibrary)
    try require(!finalNotice.enabled && finalNotice.chatIds.isEmpty && finalNotice.data == updatedNoticeData, "updated package survives reopen revoked")
    try require(finalDigest.enabled && finalDigest.chatIds == [2001, 2003] && finalDigest.data == quotaData, "digest approval survives final reopen")
    let damagedRoot: URL = FileManager.default.temporaryDirectory.appendingPathComponent("router-workflow-library-corrupt-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: damagedRoot, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: damagedRoot) }
    let damagedData: Data = Data("{ corrupted library".utf8)
    let damagedFile: URL = damagedRoot.appendingPathComponent("router-workflow-library-v1.json")
    try damagedData.write(to: damagedFile)
    do {
      _ = try RouterWorkflowLibrary(directory: damagedRoot, schemaData: schemaData)
      throw RouterWorkflowLibraryHarnessFailure(errorDescription: "corrupt persisted library unexpectedly loaded")
    } catch is RouterWorkflowLibraryHarnessFailure {
      throw RouterWorkflowLibraryHarnessFailure(errorDescription: "corrupt persisted library unexpectedly loaded")
    } catch {}
    try require(try Data(contentsOf: damagedFile) == damagedData, "corrupt persisted library is never auto-overwritten")
    print("RouterWorkflowLibraryHarness PASS: import starts disabled; local approvals and raw bytes survive reopen; export is byte-identical; invalid import preserves installed data; corrupt persisted library fails closed without overwrite; update revokes approval; quiet hours, cooldown, daily quota, per-flow daily slot, local-day rollover and per-chat authorization persist; reserve never emits configuration callback")
  }

  @MainActor
  private static func install(_ id: String, in library: RouterWorkflowLibrary) throws -> RouterWorkflowInstall {
    guard let value: RouterWorkflowInstall = library.installs.first(where: { $0.id == id }) else {
      throw RouterWorkflowLibraryHarnessFailure(errorDescription: "missing install \(id)")
    }
    return value
  }

  private static func require(_ condition: @autoclosure () throws -> Bool, _ label: String) throws {
    guard try condition() else { throw RouterWorkflowLibraryHarnessFailure(errorDescription: "check failed: \(label)") }
  }
}
