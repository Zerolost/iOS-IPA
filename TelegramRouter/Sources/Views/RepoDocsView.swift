import SwiftUI
import MarkdownUI

@available(iOS 26.0, *)
struct RepoDocsView: View {
  @EnvironmentObject private var storage: StorageRegistry
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    NavigationStack {
      List(storage.stores) { store in
        NavigationLink {
          RepoDocDetailView(store: store)
            .environmentObject(storage)
        } label: {
          VStack(alignment: .leading, spacing: 4) {
            Text(store.name)
            Text("\(store.slug) · \(store.branch)")
              .font(.footnote.monospaced())
              .foregroundStyle(.secondary)
          }
        }
      }
      .overlay {
        if storage.stores.isEmpty {
          RouterEmpty(title: "暂无仓库", systemImage: "books.vertical", detail: "请先在本地 MCP 中添加仓库。")
            .padding(16)
        }
      }
      .routerBackdrop()
      .navigationTitle("仓库文档")
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("关闭") { dismiss() }
        }
      }
    }
    .presentationBackground(.regularMaterial)
  }
}

// MARK: - 阅读器

@available(iOS 26.0, *)
struct RepoDocDetailView: View {
  let store: RepoStore
  var presented: Bool = false
  @EnvironmentObject private var storage: StorageRegistry
  @Environment(\.dismiss) private var dismiss

  @State private var text: String = ""
  @State private var path: String = "README.md"
  @State private var entries: [[String: Any]] = []
  @State private var isMarkdown: Bool = true
  @State private var loading: Bool = false
  @State private var error: String = ""
  @State private var showBrowser: Bool = false

  private var crumbs: [String] {
    [store.name] + path.split(separator: "/").map(String.init)
  }

  var body: some View {
    ScrollViewReader { proxy in
      ScrollView {
        VStack(alignment: .leading, spacing: 0) {
          Color.clear.frame(height: 1).id("top")
          content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .routerSurface()
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 24)
      }
      .routerBackdrop()
      .refreshable { await load(path) }
      .onChange(of: path) { _, _ in proxy.scrollTo("top", anchor: .top) }
    }
    .safeAreaInset(edge: .bottom) {
      breadcrumbBar
    }
    .navigationTitle(store.name)
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      if presented {
        ToolbarItem(placement: .cancellationAction) {
          Button("关闭") { dismiss() }
        }
      }
      ToolbarItem(placement: .topBarTrailing) {
        Button("浏览文件", systemImage: "folder") { showBrowser = true }
      }
    }
    .sheet(isPresented: $showBrowser) {
      RepoBrowserView(store: store, token: storage.token(for: store)) { picked in
        Task { await load(picked) }
      }
    }
    .task {
      if text.isEmpty && entries.isEmpty && error.isEmpty { await loadInitial() }
    }
  }

  // 原生 safeAreaInset：与滚动内容同一层材质，不悬浮、不画底色
  private var breadcrumbBar: some View {
    VStack(spacing: 0) {
      Divider().opacity(0.18)
      HStack(spacing: 8) {
        Button {
          Task { await goUp() }
        } label: {
          Image(systemName: "chevron.up").frame(minWidth: 44, minHeight: 44)
        }
        .accessibilityLabel("上级目录")
        .disabled(!path.contains("/"))

        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 4) {
            ForEach(Array(crumbs.enumerated()), id: \.offset) { index, part in
              if index > 0 {
                Image(systemName: "chevron.right")
                  .font(.caption2)
                  .foregroundStyle(.tertiary)
              }
              Button {
                Task { await openCrumb(index: index) }
              } label: {
                Text(part).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
              }
              .font(.footnote.monospaced())
              .buttonStyle(.plain)
              .foregroundStyle(index == crumbs.count - 1 ? .primary : .secondary)
            }
          }
        }

        Button("浏览") { showBrowser = true }
          .font(.footnote).buttonStyle(.glass).controlSize(.large)
      }
      .padding(.horizontal, 18)
      .padding(.vertical, 4)
    }
    .background(.bar)
  }

  @ViewBuilder
  private var content: some View {
    if loading {
      ProgressView("加载中…")
        .frame(maxWidth: .infinity)
        .padding(.top, 60)
    } else if !entries.isEmpty {
      ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
        let name: String = (entry["name"] as? String) ?? ""
        let isDir: Bool = (entry["type"] as? String) == "dir"
        Button {
          let next: String = path.isEmpty ? name : "\(path)/\(name)"
          Task { await load(next) }
        } label: {
          Label {
            Text(name).multilineTextAlignment(.leading).frame(minHeight: 44)
          } icon: {
            Image(systemName: isDir ? "folder" : "doc.text")
          }
          Spacer()
          if let size = entry["size"] as? Int, !isDir {
            Text(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
              .font(.caption2)
              .foregroundStyle(.secondary)
          }
        }
        .buttonStyle(.plain)
        .padding(.vertical, 3)
        Divider()
      }
    } else if !error.isEmpty {
      VStack(spacing: 12) {
        Text(error).font(.footnote).foregroundStyle(.secondary)
        Button("浏览文件") { showBrowser = true }
      }
      .frame(maxWidth: .infinity)
      .padding(.top, 50)
    } else if text.isEmpty {
      Text("这个文件是空的")
        .font(.footnote)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity)
        .padding(.top, 50)
    } else if isMarkdown {
      Markdown(text)
        .markdownTheme(.gitHub)
        .markdownBlockStyle(\.table) { configuration in
          ScrollView(.horizontal, showsIndicators: true) {
            configuration.label
              .fixedSize(horizontal: true, vertical: false)
          }
          .padding(10)
          .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .markdownBlockStyle(\.codeBlock) { configuration in
          ScrollView(.horizontal, showsIndicators: true) {
            configuration.label
              .fixedSize(horizontal: true, vertical: false)
          }
          .padding(10)
          .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .textSelection(.enabled)
    } else {
      Text(text)
        .font(.system(.footnote, design: .monospaced))
        .textSelection(.enabled)
    }
  }

  private func loadInitial() async {
    loading = true
    error = ""
    do {
      let doc = try await GitHubStorage.shared.readme(store, token: storage.token(for: store))
      path = doc.path
      text = doc.text
      isMarkdown = true
    } catch {
      self.error = error.localizedDescription
    }
    loading = false
  }

  private func load(_ target: String) async {
    let trimmed: String = target.trimmingCharacters(in: .whitespacesAndNewlines)
    let final: String = trimmed.isEmpty ? "README.md" : trimmed
    loading = true
    error = ""
    entries = []
    let token: String = storage.token(for: store)
    do {
      let doc = try await GitHubStorage.shared.read(store, path: final, token: token)
      text = (doc["content"] as? String) ?? ""
      path = (doc["path"] as? String) ?? final
      isMarkdown = path.lowercased().hasSuffix(".md")
    } catch {
      if let listing = try? await GitHubStorage.shared.list(store, path: final, token: token),
         let items = listing["entries"] as? [[String: Any]] {
        entries = items
        path = final
        text = ""
      } else {
        self.error = error.localizedDescription
      }
    }
    loading = false
  }

  private func goUp() async {
    let parts: [String] = path.split(separator: "/").map(String.init)
    guard parts.count > 1 else { return }
    await load(parts.dropLast().joined(separator: "/"))
  }

  private func openCrumb(index: Int) async {
    guard index > 0 else { await load("README.md"); return }
    let parts: [String] = path.split(separator: "/").map(String.init)
    await load(Array(parts.prefix(index)).joined(separator: "/"))
  }
}

// MARK: - 文件树（全原生：NavigationStack + searchable + OutlineGroup）

@available(iOS 26.0, *)
struct FileNode: Identifiable {
  let id: String
  let name: String
  let path: String
  let isDir: Bool
  var children: [FileNode]?
}

@available(iOS 26.0, *)
struct RepoBrowserView: View {
  let store: RepoStore
  let token: String
  let onPick: (String) -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var files: [String] = []
  @State private var tree: [FileNode] = []
  @State private var query: String = ""
  @State private var loading: Bool = true
  @State private var error: String = ""

  private var filtered: [String] {
    let needle: String = query.trimmingCharacters(in: .whitespaces).lowercased()
    guard !needle.isEmpty else { return [] }
    return files.filter { $0.lowercased().contains(needle) }
  }

  var body: some View {
    NavigationStack {
      Group {
        if loading {
          ProgressView("读取文件树…").padding(16).routerSurface()
        } else if !error.isEmpty {
          ContentUnavailableView {
            Label("加载失败", systemImage: "exclamationmark.triangle")
          } description: {
            Text(error)
          } actions: {
            Button("重试") { Task { await load() } }.buttonStyle(.glassProminent)
          }
          .routerSurface().padding(16)
        } else if !query.isEmpty {
          let matches: [String] = filtered
          List(matches, id: \.self) { p in
            Button {
              onPick(p)
              dismiss()
            } label: {
              Label(p, systemImage: icon(for: p))
            }
            .foregroundStyle(.primary)
          }
          .overlay {
            if matches.isEmpty { ContentUnavailableView.search(text: query).routerSurface() }
          }
        } else if tree.isEmpty {
          RouterEmpty(title: "没有文件", systemImage: "folder", detail: "仓库内没有可选择的文件。")
            .padding(16)
        } else {
          List(tree, children: \.children) { node in
            if node.isDir {
              Label(node.name, systemImage: "folder")
            } else {
              Button {
                onPick(node.path)
                dismiss()
              } label: {
                Label(node.name, systemImage: icon(for: node.name))
              }
              .foregroundStyle(.primary)
            }
          }
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .routerBackdrop()
      .searchable(text: $query, prompt: "按路径筛选")
      .navigationTitle("选择文件")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("取消") { dismiss() }
        }
      }
    }
    .presentationBackground(.regularMaterial)
    .task { await load() }
  }

  private func icon(for name: String) -> String {
    name.lowercased().hasSuffix(".md") ? "doc.richtext" : "doc.text"
  }

  private func load() async {
    loading = true
    error = ""
    do {
      let result = try await GitHubStorage.shared.search(store, query: "", limit: 2000, token: token)
      let rows: [[String: Any]] = (result["files"] as? [[String: Any]]) ?? []
      files = rows.compactMap { $0["path"] as? String }.sorted()
      tree = Self.buildTree(files)
    } catch {
      self.error = error.localizedDescription
    }
    loading = false
  }

  private static func buildTree(_ paths: [String]) -> [FileNode] {
    let root = Box()
    for full in paths {
      let parts = full.split(separator: "/").map(String.init)
      var cur = root
      for (depth, part) in parts.enumerated() {
        let child = cur.children[part] ?? Box()
        cur.children[part] = child
        if depth == parts.count - 1 { child.isFile = true }
        cur = child
      }
    }
    func convert(_ box: Box, prefix: String) -> [FileNode] {
      box.children.map { name, child in
        let path = prefix.isEmpty ? name : "\(prefix)/\(name)"
        let kids: [FileNode]? = child.children.isEmpty ? nil : convert(child, prefix: path)
        return FileNode(id: path, name: name, path: path,
                        isDir: !child.isFile || kids != nil, children: kids)
      }
      .sorted { a, b in
        if a.isDir != b.isDir { return a.isDir }
        return a.name.localizedStandardCompare(b.name) == .orderedAscending
      }
    }
    return convert(root, prefix: "")
  }
}

private final class Box {
  var children: [String: Box] = [:]
  var isFile = false
}
