import SwiftUI
import UIKit

@available(iOS 26.0, *)
private struct MCPKeepAlive: View {
  @EnvironmentObject private var engine: RouterEngine

  var body: some View {
    KeepAliveStatus(service: engine.keepAlive, detailed: true)
  }
}

@available(iOS 26.0, *)
struct MCPView: View {
  @EnvironmentObject private var mcp: MCPService
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var checking: Bool = false
  @State private var sandboxRows: [[String: Any]] = []
  @State private var probing: Bool = false
  @State private var runningTool: MCPToolInfo?
  @State private var portText: String = ""
  @StateObject private var storage: StorageRegistry = StorageRegistry.shared
  @State private var showAddRepo: Bool = false
  @State private var docsStore: RepoStore?
  @State private var editingRepo: RepoStore?
  @State private var repoStatus: [String: String] = [:]
  @State private var toolsExpanded: Bool = false
  @State private var endpoints: [String] = []

  var body: some View {
    NavigationStack {
      ScrollView {
        LazyVStack(spacing: 16) {
          serverCard
          endpointCard
          sandboxCard
          storageCard
          MCPLogCard(mcp: mcp)
          toolsCard
        }
        .routerPageInsets()
      }
      .scrollDismissesKeyboard(.interactively)
      .routerBackdrop()
      .navigationTitle("本地 MCP")
      .toolbar {
        ToolbarItem(placement: .topBarTrailing) {
          Button("添加仓库", systemImage: "plus") { showAddRepo = true }
        }
      }
      .sheet(item: $runningTool) { tool in
        ToolRunnerSheet(tool: tool)
          .environmentObject(mcp)
          .presentationBackground(.thinMaterial)
      }
      .sheet(item: $docsStore) { store in
        NavigationStack {
          RepoDocDetailView(store: store, presented: true)
            .environmentObject(storage)
        }
        .presentationBackground(.thinMaterial)
      }
      .sheet(isPresented: $showAddRepo) {
        AddRepoSheet()
          .environmentObject(storage)
          .presentationBackground(.thinMaterial)
      }
      .sheet(item: $editingRepo) { item in
        EditRepoSheet(store: item)
          .environmentObject(storage)
          .presentationBackground(.thinMaterial)
      }
      .onAppear {
        if portText.isEmpty { portText = String(mcp.port) }
        endpoints = mcp.endpoints()
        if sandboxRows.isEmpty { probe() }
      }
    }
  }

  private var serverCard: some View {
    ListRowCard(spacing: 14) {
      RouterFlow {
        SectionHeader(title: "MCP 服务", systemImage: "server.rack")
        StatusPill(title: mcp.isRunning ? "运行中" : (mcp.isStarting ? "启动中" : "已停止"), color: mcp.isRunning ? .green : (mcp.isStarting ? .blue : .orange))
      }
      Text("Streamable HTTP · 本机常驻 · 锁屏可用").font(.subheadline).foregroundStyle(.secondary)
      Divider()
      RouterFlow {
        Button(mcp.isRunning || mcp.isStarting ? "停止服务" : "启动服务") {
          let start: Bool = !mcp.isRunning && !mcp.isStarting
          if start { Haptics.tap() } else { Haptics.warning() }
          setServiceEnabled(start)
        }
        .buttonStyle(.glassProminent)
        .routerFeedback(mcp.isRunning || mcp.isStarting)
        Button("重置令牌") {
          Haptics.warning()
          mcp.regenerateToken()
        }
        .buttonStyle(.glass)
      }
      .controlSize(.large)
      if !mcp.lastError.isEmpty {
        Text(mcp.lastError).font(.footnote).foregroundStyle(.red).routerFeedback(mcp.lastError)
      }
      RouterFlow {
        Button(checking ? "自检中…" : "服务自检") {
          guard mcp.isRunning, !checking else { return }
          checking = true
          let startedAt: Date? = mcp.startedAt
          mcp.lastCheck = ""
          Haptics.rigid()
          Task {
            defer { checking = false }
            let result = await mcp.selfCheck()
            guard mcp.isRunning, startedAt == mcp.startedAt else { return }
            mcp.lastCheck = result
            if result.hasPrefix("HTTP 200") { Haptics.success() } else { Haptics.error() }
          }
        }
        .buttonStyle(.glass)
        .disabled(checking || !mcp.isRunning)
        .routerFeedback(checking)
        Toggle("Bonjour 广播", isOn: Binding(
          get: { mcp.bonjour },
          set: { mcp.setBonjour($0) }
        ))
        .font(.caption)
      }
      if !mcp.lastCheck.isEmpty {
        Text(mcp.lastCheck).font(.caption.monospaced()).foregroundStyle(.secondary).routerFeedback(mcp.lastCheck)
      }
      MCPMetrics(mcp: mcp)
      RouterFlow(spacing: 10) {
        TextField("端口", text: $portText)
          .keyboardType(.numberPad)
          .textFieldStyle(.plain)
          .padding(10)
          .frame(minWidth: 96, idealWidth: 120, maxWidth: 150, minHeight: 44)
          .routerInput()
          .accessibilityLabel("MCP 服务端口")
          .onSubmit { commitPort() }
        Button("应用端口") { commitPort() }
          .buttonStyle(.glass)
          .controlSize(.large)
      }
      Toggle("随 App 启动", isOn: Binding(
        get: { mcp.enabled },
        set: setServiceEnabled
      ))
      MCPKeepAlive()
    }
  }

  private func setServiceEnabled(_ enabled: Bool) {
    mcp.enabled = enabled
    UserDefaults.standard.set(enabled, forKey: "mcp.enabled")
    if enabled {
      if !mcp.isRunning && !mcp.isStarting { mcp.start() }
    } else {
      mcp.stop()
    }
    mcp.lastCheck = ""
    endpoints = mcp.endpoints()
  }

  private var endpointCard: some View {
    ListRowCard {
      SectionHeader(title: "连接方式", systemImage: "link")
      ForEach(endpoints.isEmpty ? ["http://127.0.0.1:\(mcp.port)/mcp"] : endpoints, id: \.self) { url in
        HStack(spacing: 10) {
          Text(url).font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
          Spacer()
          Button {
            UIPasteboard.general.string = url
            Haptics.tap()
          } label: {
            Image(systemName: "doc.on.doc")
          }
          .buttonStyle(.borderless)
        }
        .padding(.vertical, 4)
      }
      Divider()
      HStack(spacing: 10) {
        VStack(alignment: .leading, spacing: 3) {
          Text("访问令牌").font(.caption).foregroundStyle(.secondary)
          Text("••••••\(String(mcp.token.suffix(6)))").font(.system(.footnote, design: .monospaced))
        }
        Spacer()
        Button {
          UIPasteboard.general.string = mcp.token
          Haptics.success()
        } label: {
          Image(systemName: "key.horizontal")
        }
        .buttonStyle(.borderless)
      }
      Text("请求头：Authorization: Bearer <token>；也支持 ?token= 。仅在局域网/Tailscale 内共享，公网暴露请自行加隧道鉴权。")
        .font(.caption2).foregroundStyle(.secondary)
      Button {
        UIPasteboard.general.string = clientSnippet()
        Haptics.tap()
      } label: {
        Label("复制 mcpServers 配置", systemImage: "square.on.square.dashed")
          .font(.footnote)
      }
      .buttonStyle(.glass)
    }
  }

  private var sandboxCard: some View {
    ListRowCard {
      SectionHeader(title: "沙盒逃逸", systemImage: "lock.open.trianglebadge.exclamationmark")
      HStack(spacing: 8) {
        StatusPill(title: AppGroupRegistry.activeGroup ?? "无 App Group", color: AppGroupRegistry.activeGroup == nil ? .red : .green)
        StatusPill(title: "句柄 \(SandboxFS.shared.handleCount)", color: .blue)
      }
      if let path = AppGroupRegistry.containerURL?.path {
        Text(path).font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary).textSelection(.enabled)
      }
      ForEach(Array(sandboxRows.enumerated()), id: \.offset) { _, row in
        HStack(spacing: 8) {
          Image(systemName: (row["granted"] as? Bool) == true ? "checkmark.seal.fill" : "xmark.seal")
            .foregroundStyle((row["granted"] as? Bool) == true ? .green : .orange)
          Text(shortRoot(row["root"] as? String ?? ""))
            .font(.system(size: 11, design: .monospaced))
            .lineLimit(1)
          Spacer()
          if let err = row["error"] as? String, !err.isEmpty {
            Text(err).font(.system(size: 9)).foregroundStyle(.orange).lineLimit(1)
          }
        }
      }
      HStack(spacing: 10) {
        Button(probing ? "探测中…" : "重新探测") { probe() }
          .buttonStyle(.glass)
          .disabled(probing)
        Button("释放句柄") {
          SandboxFS.shared.releaseAll()
          sandboxRows = []
          Haptics.warning()
        }
        .buttonStyle(.glass)
      }
      Text("worse_query：container_query class 7 / part 3 + symlink → sandbox_extension_consume。需证书签名带 App Groups。")
        .font(.caption2).foregroundStyle(.secondary)
    }
  }

  private var storageCard: some View {
    ListRowCard {
      SectionHeader(title: "存储仓库", systemImage: "shippingbox")
      if storage.stores.isEmpty {
        Text("还没有仓库。添加后可随时切换默认目标，或一次写入多个仓库。")
          .font(.caption).foregroundStyle(.secondary)
      }
      ForEach(storage.stores) { item in
        VStack(alignment: .leading, spacing: 6) {
          RouterFlow {
            Text(item.name).font(.headline).accessibilityAddTraits(.isHeader)
            if item.name == storage.defaultName {
              StatusPill(title: "默认", color: .green)
            } else {
              Button("设为默认") {
                withAnimation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.86)) {
                  try? storage.setDefault(name: item.name)
                }
                Haptics.tap()
              }
              .font(.footnote).controlSize(.large)
              .buttonStyle(.glass)
            }
          }
          RouterFlow {
            Button {
              Haptics.tap()
              docsStore = item
            } label: {
              Image(systemName: "book")
                .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("仓库文档 " + item.name)
            .buttonStyle(.borderless)
            Button {
              Haptics.tap()
              editingRepo = item
            } label: {
              Image(systemName: "slider.horizontal.3")
                .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("编辑仓库 " + item.name)
            .buttonStyle(.borderless)
            Button {
              Task { await testRepo(item) }
            } label: {
              Image(systemName: "checkmark.shield")
                .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("测试仓库 " + item.name)
            .buttonStyle(.borderless)
            Button {
              withAnimation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.88)) {
                storage.remove(name: item.name)
                repoStatus.removeValue(forKey: item.name)
              }
              Haptics.warning()
            } label: {
              Image(systemName: "trash")
                .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("删除仓库 " + item.name)
            .buttonStyle(.borderless)
            .foregroundStyle(.red)
          }
          Text("\(item.slug) · \(item.branch)" + (item.basePath.isEmpty ? "" : " · \(item.basePath)"))
            .font(.caption.monospaced())
            .foregroundStyle(.secondary)
          if let status = repoStatus[item.name] {
            Text(status)
              .routerFeedback(status)
              .font(.caption)
              .foregroundStyle(.secondary)
              .transition(.asymmetric(
                insertion: .opacity.combined(with: .move(edge: .top)),
                removal: .opacity.combined(with: .scale(scale: 0.96, anchor: .top))
              ))
          }
        }
        .padding(.vertical, 4)
      }
      Button("添加仓库", systemImage: "plus") { showAddRepo = true }
        .buttonStyle(.glassProminent).controlSize(.large)
      Text("写入时带 mirror 参数即可同时提交到多个仓库；token 存 Keychain。")
        .font(.caption2).foregroundStyle(.secondary)
    }
    .animation(reduceMotion ? nil : .spring(response: 0.38, dampingFraction: 0.9), value: storage.stores.count)
  }

  // 状态几秒后自动收起；用 text 比对避免旧任务清掉新结果
  private func setStatus(_ text: String, for name: String, sticky: Bool = false) {
    withAnimation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.88)) {
      repoStatus[name] = text
    }
    guard !sticky else { return }
    let seconds: Double = text.hasPrefix("❌") ? 7 : 4
    Task {
      try? await Task.sleep(for: .seconds(seconds))
      guard repoStatus[name] == text else { return }
      withAnimation(reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.9)) {
        _ = repoStatus.removeValue(forKey: name)
      }
    }
  }

  private func testRepo(_ item: RepoStore) async {
    Haptics.rigid()
    let token = storage.token(for: item)
    do {
      let info = try await GitHubStorage.shared.test(item, token: token)
      let push = (info["can_push"] as? Bool) == true ? "可写" : "只读"
      setStatus("✅ \(push) · 默认分支 \(info["default_branch"] as? String ?? "")", for: item.name)
      Haptics.success()
    } catch {
      setStatus("❌ \(error.localizedDescription)", for: item.name)
      Haptics.error()
    }
  }

  private var toolsCard: some View {
    ListRowCard {
      Button {
        Haptics.rigid()
        withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.86)) {
          toolsExpanded.toggle()
        }
      } label: {
        HStack(spacing: 8) {
          SectionHeader(title: "工具", systemImage: "wrench.and.screwdriver")
          Spacer()
          Text("\(MCPToolRegistry.shared.tools.count)")
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
          Image(systemName: "chevron.down")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .rotationEffect(.degrees(toolsExpanded ? 180 : 0))
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      if toolsExpanded {
        LazyVStack(alignment: .leading, spacing: 0) {
        ForEach(MCPToolRegistry.shared.tools, id: \.info.name) { tool in
          Button {
            Haptics.tap()
            runningTool = tool.info
          } label: {
            HStack(spacing: 10) {
              VStack(alignment: .leading, spacing: 3) {
                Text(tool.info.name).font(.system(.subheadline, design: .monospaced))
                Text(tool.info.summary).font(.caption2).foregroundStyle(.secondary)
              }
              Spacer()
              Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
            }
            .padding(.vertical, 5)
          }
          .buttonStyle(.plain)
        }
        }
      } else {
        Text("点开查看全部工具").font(.caption2).foregroundStyle(.tertiary)
      }
    }
  }

  private func shortRoot(_ path: String) -> String {
    path.replacingOccurrences(of: "/var/mobile/Containers/", with: "")
      .replacingOccurrences(of: "/var/containers/", with: "")
  }

  private func commitPort() {
    guard let value = Int(portText), value > 1023, value < 65536 else {
      portText = String(mcp.port)
      return
    }
    mcp.setPort(value)
    endpoints = mcp.endpoints()
    Haptics.success()
  }

  private func probe() {
    Haptics.rigid()
    probing = true
    DispatchQueue.global(qos: .userInitiated).async {
      let rows = SandboxFS.shared.status()
      DispatchQueue.main.async {
        sandboxRows = rows
        probing = false
      }
    }
  }

  private func clientSnippet() -> String {
    let url = endpoints.first ?? "http://127.0.0.1:\(mcp.port)/mcp"
    return """
    {
      "mcpServers": {
        "telegram-router": {
          "type": "http",
          "url": "\(url)",
          "headers": { "Authorization": "Bearer \(mcp.token)" }
        }
      }
    }
    """
  }
}

@available(iOS 26.0, *)
struct ToolRunnerSheet: View {
  let tool: MCPToolInfo
  @EnvironmentObject private var mcp: MCPService
  @Environment(\.dismiss) private var dismiss
  @State private var args: String = "{}"
  @State private var result: String = ""
  @State private var busy: Bool = false

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(alignment: .leading, spacing: 14) {
          GlassCard {
            Text(tool.name).font(.system(.headline, design: .monospaced))
            Text(tool.summary).font(.caption).foregroundStyle(.secondary)
          }
          ListRowCard {
            SectionHeader(title: "参数 JSON", systemImage: "curlybraces")
            TextEditor(text: $args)
              .font(.footnote.monospaced())
              .accessibilityLabel("参数 JSON")
              .frame(minHeight: 120)
              .scrollContentBackground(.hidden)
              .padding(8)
              .routerInput()
          }
          Button(busy ? "执行中…" : "执行") { run() }
            .buttonStyle(.glassProminent)
            .controlSize(.large)
            .disabled(busy)
            .routerFeedback(busy)
          if !result.isEmpty {
            ListRowCard {
              SectionHeader(title: "返回", systemImage: "terminal")
              Text(result)
                .font(.caption.monospaced())
                .textSelection(.enabled)
            }
          }
        }
        .padding(16)
      }
      .routerBackdrop()
      .scrollDismissesKeyboard(.interactively)
      .navigationTitle(tool.title)
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("关闭") { Haptics.tap(); dismiss() }
        }
      }
    }
  }

  private func run() {
    guard let data = args.data(using: .utf8),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      result = "参数不是合法 JSON 对象"
      Haptics.error()
      return
    }
    busy = true
    Task {
      do {
        let value = try await MCPToolRegistry.shared.call(tool.name, args: obj, service: mcp)
        let text = MCPToolRegistry.pretty(value)
        await MainActor.run {
          result = text
          busy = false
          Haptics.success()
        }
      } catch {
        await MainActor.run {
          result = "错误: \(error.localizedDescription)"
          busy = false
          Haptics.error()
        }
      }
    }
  }
}


@available(iOS 26.0, *)
struct AddRepoSheet: View {
  @EnvironmentObject private var storage: StorageRegistry
  @Environment(\.dismiss) private var dismiss
  @State private var name: String = ""
  @State private var owner: String = ""
  @State private var repo: String = ""
  @State private var branch: String = "main"
  @State private var base: String = ""
  @State private var token: String = ""
  @State private var error: String = ""
  @State private var saving: Bool = false

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(alignment: .leading, spacing: 14) {
          GlassCard {
            LabeledField(title: "别名", text: $name, placeholder: "notes")
            LabeledField(title: "Owner", text: $owner, placeholder: "your-name")
            LabeledField(title: "Repo", text: $repo, placeholder: "your-repo")
            LabeledField(title: "分支", text: $branch, placeholder: "main")
            LabeledField(title: "子目录前缀（可空）", text: $base, placeholder: "data/notes")
            LabeledField(title: "PAT（contents 读写）", text: $token, placeholder: "github_pat_…", secure: true)
            if !error.isEmpty {
              Text(error).font(.footnote).foregroundStyle(.red).routerFeedback(error)
            }
          }
          .disabled(saving)
          Text("Owner 只填用户名；Repo 只填仓库名；不要把 https://github.com/… 或 owner/repo 整段贴进去。")
            .font(.caption2).foregroundStyle(.secondary)
        }
        .padding(16)
      }
      .routerBackdrop()
      .navigationTitle("添加仓库")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        RouterEditorActions(confirmation: saving ? "校验中…" : "校验并保存", available: !saving, save: save)
      }
      .scrollDismissesKeyboard(.interactively)
    }
  }

  private func save() {
    error = ""
    let cleanOwner: String = RepoInput.owner(owner)
    let cleanRepo: String = RepoInput.repo(repo)
    let cleanName: String = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !cleanName.isEmpty, !cleanOwner.isEmpty, !cleanRepo.isEmpty else {
      error = "别名 / Owner / Repo 都要填"
      Haptics.error()
      return
    }
    guard !token.isEmpty else {
      error = "PAT 不能为空"
      Haptics.error()
      return
    }
    saving = true
    let probe: RepoStore = RepoStore(name: cleanName, owner: cleanOwner, repo: cleanRepo,
                                     branch: branch.isEmpty ? "main" : branch, basePath: base)
    Task {
      do {
        _ = try await GitHubStorage.shared.test(probe, token: token)
        _ = try storage.add(name: cleanName, owner: cleanOwner, repo: cleanRepo,
                            branch: probe.branch, basePath: base, token: token)
        saving = false
        Haptics.success()
        dismiss()
      } catch {
        saving = false
        self.error = error.localizedDescription
        Haptics.error()
      }
    }
  }
}


@available(iOS 26.0, *)
struct EditRepoSheet: View {
  let store: RepoStore
  @State private var prepared: Bool = false
  @EnvironmentObject private var storage: StorageRegistry
  @Environment(\.dismiss) private var dismiss
  @State private var name: String = ""
  @State private var owner: String = ""
  @State private var repo: String = ""
  @State private var branch: String = ""
  @State private var base: String = ""
  @State private var token: String = ""
  @State private var error: String = ""

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(alignment: .leading, spacing: 14) {
          GlassCard {
            LabeledField(title: "别名", text: $name, placeholder: "notes")
            LabeledField(title: "Owner", text: $owner, placeholder: "your-name")
            LabeledField(title: "Repo", text: $repo, placeholder: "your-repo")
            LabeledField(title: "分支", text: $branch, placeholder: "main")
            LabeledField(title: "子目录前缀（留空 = 仓库根）", text: $base, placeholder: "")
            LabeledField(title: "新 PAT（留空则不修改）", text: $token, placeholder: "github_pat_…", secure: true)
            if !error.isEmpty {
              Text(error).font(.footnote).foregroundStyle(.red).routerFeedback(error)
            }
          }
          Text("改名不会换 token；换 owner/repo 后请点「测试」确认权限。")
            .font(.caption2).foregroundStyle(.secondary)
        }
        .padding(16)
      }
      .routerBackdrop()
      .navigationTitle(store.name)
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        RouterEditorActions(save: save)
      }
      .scrollDismissesKeyboard(.interactively)
      .onAppear {
        guard !prepared else { return }
        prepared = true
        name = store.name
        owner = store.owner
        repo = store.repo
        branch = store.branch
        base = store.basePath
      }
    }
  }

  private func save() {
    do {
      try storage.update(name: store.name,
                         newName: name,
                         owner: owner,
                         repo: repo,
                         branch: branch,
                         basePath: base,
                         token: token.isEmpty ? nil : token)
      Haptics.success()
      dismiss()
    } catch {
      self.error = error.localizedDescription
      Haptics.error()
    }
  }
}
