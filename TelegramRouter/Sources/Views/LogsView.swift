import SwiftUI
import UIKit
import Combine

@available(iOS 26.0, *)
struct LogsView: View {
  @EnvironmentObject private var logs: LogStore
  @State private var visibleLimit: Int = 60
  @State private var importantOnly: Bool = false
  @State private var confirming: Bool = false

  var body: some View {
    let entries: [LogEntry] = importantOnly ? logs.entries.filter { $0.level == "error" || $0.level == "warn" } : logs.entries
    ScrollView {
      VStack(spacing: 14) {
        if entries.isEmpty {
          RouterEmpty(title: importantOnly ? "暂无警告或错误" : "暂无日志", systemImage: "list.bullet.rectangle",
                      detail: importantOnly ? "关闭筛选可查看全部记录。" : "连接测试与路由事件会显示在这里。")
        } else {
          LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(entries.prefix(visibleLimit)) { entry in
              RouterLogLine(entry: entry)
                .padding(.vertical, 14)
                .overlay(alignment: .top) {
                  if entry.id != entries.first?.id { Divider().padding(.leading, 42) }
                }
            }
          }
          .padding(.horizontal, 16)
          .routerSurface()
        }
        if entries.count > visibleLimit {
          Button("加载更多（\(entries.count - visibleLimit)）") {
            Haptics.tap()
            visibleLimit += 60
          }
          .buttonStyle(.glass).controlSize(.large)
          .routerFeedback(entries.count - visibleLimit, numeric: true)
        }
      }
      .routerPageInsets()
    }
    .routerBackdrop()
    .navigationTitle("日志")
    .navigationSubtitle(importantOnly ? "警告与错误 · \(entries.count) 条" : "全部 · \(entries.count) 条")
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .topBarTrailing) {
        Toggle(isOn: $importantOnly) {
          Label("只看警告和错误", systemImage: "line.3.horizontal.decrease.circle")
        }
        .toggleStyle(.button)
        .routerFeedback(importantOnly)
      }
      ToolbarItem(placement: .topBarTrailing) {
        Button("清空全部日志", systemImage: "trash", role: .destructive) { confirming = true }
          .disabled(logs.entries.isEmpty)
          .confirmationDialog("清空全部日志？", isPresented: $confirming, titleVisibility: .visible) {
            Button("清空全部日志", role: .destructive) { Haptics.warning(); logs.clear(); visibleLimit = 60 }
            Button("取消", role: .cancel) {}
          }
      }
    }
  }
}

@available(iOS 26.0, *)
struct RouterLogLine: View {
  let entry: LogEntry
  var preview: Bool = false

  private var level: (title: String, symbol: String, tint: Color) {
    switch entry.level {
    case "ok": return ("成功", "checkmark.circle.fill", .green)
    case "error": return ("错误", "xmark.octagon.fill", .red)
    case "warn": return ("警告", "exclamationmark.triangle.fill", .orange)
    case "info": return ("信息", "info.circle.fill", .blue)
    default: return (entry.level, "text.alignleft", .secondary)
    }
  }

  var body: some View {
    let status: (title: String, symbol: String, tint: Color) = level
    HStack(alignment: .top, spacing: 12) {
      Image(systemName: status.symbol)
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(status.tint)
        .frame(minWidth: 30, minHeight: 30)
        .background(status.tint.opacity(0.12), in: .circle)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 5) {
        RouterFlow(spacing: 8) {
          Text(status.title).font(.footnote.weight(.semibold))
          Text(entry.date, format: .dateTime.month().day().hour().minute().second())
            .font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        Text(entry.text)
          .font(.subheadline)
          .lineLimit(preview ? 2 : nil)
          .fixedSize(horizontal: false, vertical: true)
          .textSelection(.enabled)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
    .accessibilityElement(children: .contain)
  }
}
