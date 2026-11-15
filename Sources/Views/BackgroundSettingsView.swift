import SwiftUI
import PhotosUI
import Combine
import UIKit

@available(iOS 26.0, *)
struct BackgroundSettingsView: View {
  @EnvironmentObject private var bg: BackgroundStore
  @State private var pickerItem: PhotosPickerItem?
  @State private var showPicker: Bool = false
  @State private var errorText: String = ""

  var body: some View {
    ScrollView {
      LazyVStack(spacing: 16) {
        GlassCard {
          SectionHeader(title: "背景", systemImage: "photo.on.rectangle.angled")
          Text("背景是静态位图，不参与滚动重绘。换背景不会影响性能。")
            .font(.caption2).foregroundStyle(.secondary)

          ForEach(BackgroundMode.allCases) { mode in
            Button {
              Haptics.tap()
              bg.mode = mode
            } label: {
              HStack {
                Text(mode.label).font(.subheadline)
                Spacer()
                if bg.mode == mode {
                  Image(systemName: "checkmark.circle.fill").foregroundStyle(.tint)
                }
              }
              .padding(.vertical, 10)
              .padding(.horizontal, 12)
              .background {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                  .fill(bg.mode == mode ? Color.accentColor.opacity(0.18) : Color.white.opacity(0.04))
              }
            }
            .buttonStyle(.plain)
          }
        }

        if bg.mode == .solid {
          ListRowCard {
            SectionHeader(title: "纯色", systemImage: "paintpalette")
            HStack(spacing: 10) {
              ForEach(["#0B1220", "#101828", "#141021", "#0E1A14", "#1A1012", "#000000"], id: \.self) { hex in
                Button {
                  Haptics.tap()
                  bg.solidHex = hex
                } label: {
                  SolidSwatch(hex: hex, selected: bg.solidHex == hex)
                }
                .buttonStyle(.plain)
              }
            }
            LabeledField(title: "自定义十六进制", text: $bg.solidHex, placeholder: "#0B1220")
          }
        }

        if bg.mode == .photo {
          ListRowCard {
            SectionHeader(title: "自定义图片", systemImage: "photo")
            if let img: UIImage = bg.photo {
              Image(uiImage: img)
                .resizable()
                .scaledToFill()
                .frame(height: 180)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            } else {
              Text("还没有选择图片").font(.caption).foregroundStyle(.secondary)
            }
            HStack(spacing: 10) {
              Button("从相册选择") { Haptics.tap(); showPicker = true }.buttonStyle(.glassProminent)
              if bg.photo != nil {
                Button("移除") { Haptics.warning(); bg.clearPhoto() }.buttonStyle(.glass)
              }
            }
            Text("建议选深色、低对比的图，白字才清楚。会自动缩放到 1600px 长边。")
              .font(.caption2).foregroundStyle(.secondary)
          }
        }

        if !errorText.isEmpty {
          Text(errorText).font(.caption).foregroundStyle(.red)
        }

        ListRowCard {
          SectionHeader(title: "预览", systemImage: "eye")
          ZStack {
            Color.clear
            VStack(spacing: 8) {
              Text("主人你好呀喵").font(.headline)
              Text("这里是正文示例，检查白字是否清楚").font(.caption).foregroundStyle(.secondary)
            }
          }
          .frame(height: 200)
          .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
      }
      .padding(16)
    }
    .scrollContentBackground(.hidden)
      .softScrollEdges()
    .background(alignment: .top) { AppBackground() }
    .navigationTitle("背景")
    .photosPicker(isPresented: $showPicker, selection: $pickerItem, matching: .images)
    .onChange(of: pickerItem) { _, item in
      guard let item else { return }
      Task {
        do {
          if let data: Data = try await item.loadTransferable(type: Data.self) {
            bg.setPhoto(data)
            Haptics.success()
          } else {
            errorText = "读取图片失败"
          }
        } catch {
          errorText = error.localizedDescription
        }
        pickerItem = nil
      }
    }
  }
}

@available(iOS 26.0, *)
struct SolidSwatch: View {
  let hex: String
  let selected: Bool

  var body: some View {
    let fill: Color = Color(hex: hex)
    let border: Color = Color.white.opacity(selected ? 0.9 : 0.15)
    return Circle()
      .fill(fill)
      .frame(width: 40, height: 40)
      .overlay {
        Circle().strokeBorder(border, lineWidth: 1.5)
      }
  }
}
