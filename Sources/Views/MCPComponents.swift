import SwiftUI
import UIKit

// 日志卡与指标拆成独立子视图：@Published 变化只重绘这两块，不再刷新整页
@available(iOS 26.0, *)
struct MCPMetrics: View {
  @ObservedObject var mcp: MCPService

  var body: some View {
    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 12) {
      GridRow {
        metric("端口", "\(mcp.port)")
        metric("工具", "\(MCPToolRegistry.shared.tools.count)")
      }
      GridRow {
        metric("请求", "\(mcp.requests)")
        metric("工具调用", "\(mcp.toolCalls)")
      }
    }
  }

  private func metric(_ title: String, _ value: String) -> some View {
    VStack(alignment: .leading, spacing: 3) {
      Text(title).font(.caption).foregroundStyle(.secondary)
      Text(value).font(.title3.bold().monospacedDigit())
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}

@available(iOS 26.0, *)
struct MCPLogCard: View {
  @ObservedObject var mcp: MCPService

  var body: some View {
    ListRowCard {
      HStack(spacing: 8) {
        SectionHeader(title: "服务日志", systemImage: "text.alignleft")
        Spacer()
        Button {
          UIPasteboard.general.string = mcp.logs.joined(separator: "\n")
          Haptics.success()
        } label: {
          Image(systemName: "doc.on.doc")
        }
        .font(.caption)
        .buttonStyle(.glass)
        Button("清空") {
          mcp.logs = []
          Haptics.warning()
        }
        .font(.caption)
        .buttonStyle(.glass)
      }
      if mcp.logs.isEmpty {
        Text("暂无日志").font(.caption).foregroundStyle(.secondary)
      } else {
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 5) {
            ForEach(Array(mcp.logs.prefix(60).enumerated()), id: \.offset) { _, line in
              Text(line)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
          }
          .padding(10)
        }
        .frame(height: 180)
        .background {
          RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(Color.white.opacity(0.035))
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        Text("长按日志可选中复制").font(.caption2).foregroundStyle(.tertiary)
      }
    }
  }
}
