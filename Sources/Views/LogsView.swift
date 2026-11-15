import SwiftUI
import UIKit
import Combine

@available(iOS 26.0, *)
struct LogsView: View {
  @EnvironmentObject private var logs: LogStore
  @State private var visibleLimit: Int = 60

  var body: some View {
    ScrollView {
        // LazyVStack：只渲染可视区域，日志多也不卡
        LazyVStack(spacing: 8) {
          ForEach(Array(logs.entries.prefix(visibleLimit))) { e in
            HStack(alignment: .top, spacing: 10) {
              Text(e.date, style: .time).font(.caption2.monospacedDigit()).foregroundStyle(.tertiary)
                .frame(width: 58, alignment: .leading)
              Text(e.text).font(.caption).frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
              Text(e.level).font(.caption2.bold())
                .foregroundStyle(color(e.level))
            }
            .padding(11)
            .background {
              RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.white.opacity(0.04))
            }
            .overlay {
              RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(color(e.level).opacity(0.16), lineWidth: 0.8)
            }
          }
          if logs.entries.count > visibleLimit {
            Button("加载更多（\(logs.entries.count - visibleLimit)）") {
              Haptics.tap()
              visibleLimit += 60
            }
            .buttonStyle(.glass)
            .padding(.top, 6)
          }
          if logs.entries.isEmpty {
            GlassCard { Text("暂无日志").font(.caption).foregroundStyle(.secondary) }
          }
        }
        .padding(16)
      }
      .scrollContentBackground(.hidden)
      .softScrollEdges()
      .background(alignment: .top) { AppBackground() }
      .navigationTitle("日志")
      .toolbar {
        ToolbarItem(placement: .topBarTrailing) {
          Button("清空") { Haptics.warning(); logs.clear(); visibleLimit = 60 }
        }
    }
  }

  private func color(_ level: String) -> Color {
    switch level {
    case "ok": return .green
    case "error": return .red
    case "warn": return .orange
    default: return .blue
    }
  }
}
