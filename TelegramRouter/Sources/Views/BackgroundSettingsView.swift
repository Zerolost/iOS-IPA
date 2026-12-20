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
  @State private var edits: FieldEdits = FieldEdits()
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.colorScheme) private var scheme
  @Environment(\.colorSchemeContrast) private var contrast
  @Environment(\.accessibilityReduceTransparency) private var opaque

  var body: some View {
    ScrollView {
      LazyVStack(spacing: 16) {
        ListRowCard {
          SectionHeader(title: "背景", systemImage: "photo.on.rectangle.angled")
          Text("选择后即时应用到各个页面，文字和卡片随系统外观调整。")
            .font(.caption2).foregroundStyle(.secondary)

          ForEach(BackgroundMode.allCases) { mode in
            Button {
              Haptics.tap()
              edits.flush()
              bg.mode = mode
            } label: {
              HStack {
                Image(systemName: symbol(mode)).frame(width: 26).accessibilityHidden(true)
                Text(mode.label).font(.body.weight(.medium))
                Spacer()
                if bg.mode == mode {
                  Image(systemName: "checkmark.circle.fill").foregroundStyle(.tint)
                }
              }
              .padding(.vertical, 8)
              .frame(minHeight: 44)
              .padding(.horizontal, 12)
              .background {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                  .fill(bg.mode == mode ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.05))
              }
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(bg.mode == mode ? .isSelected : [])
            .routerFeedback(bg.mode == mode)
          }
        }

        if bg.mode == .solid {
          ListRowCard {
            SectionHeader(title: "纯色", systemImage: "paintpalette")
            RouterFlow {
              ForEach(["#0B1220", "#101828", "#141021", "#0E1A14", "#1A1012", "#000000",
                       "#DCF1FF", "#D9F0EA", "#EEE9FB", "#FFFFFF"], id: \.self) { hex in
                Button {
                  Haptics.tap()
                  edits.flush()
                  bg.solidHex = hex
                } label: {
                  SolidSwatch(hex: hex, selected: bg.solidHex == hex)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("颜色 " + hex)
                .accessibilityAddTraits(bg.solidHex == hex ? .isSelected : [])
                .routerFeedback(bg.solidHex == hex)
              }
            }
            LabeledField(title: "自定义十六进制", text: $bg.solidHex, placeholder: "#0B1220", edits: edits)
          }
        }

        if bg.mode == .photo {
          ListRowCard {
            SectionHeader(title: "自定义图片", systemImage: "photo")
            if let img: UIImage = bg.photo {
              Color.clear.frame(height: 180)
                .overlay { Image(uiImage: img).resizable().scaledToFill() }
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .accessibilityLabel("所选图片")
            } else {
              Text("还没有选择图片").font(.caption).foregroundStyle(.secondary)
            }
            RouterFlow {
              Button(pickerItem == nil ? "从相册选择" : "读取中…", action: choosePhoto)
              .buttonStyle(.glassProminent)
              .routerFeedback(pickerItem != nil)
              if bg.photo != nil {
                Button("移除") { Haptics.warning(); bg.clearPhoto() }.buttonStyle(.glass)
              }
            }
            .controlSize(.large)
            .disabled(pickerItem != nil)
            Text("图片按比例铺满页面，长边自动缩至 1600 像素以内。")
              .font(.caption2).foregroundStyle(.secondary)
          }
        }

        if !errorText.isEmpty {
          Text(errorText).font(.footnote).foregroundStyle(.red)
            .padding(12).routerSurface().routerFeedback(errorText)
        }

        GlassCard {
          SectionHeader(title: "预览", systemImage: "eye")
          Text(bg.mode.label).font(.title3.bold()).routerFeedback(bg.mode)
          Text("检查标题、正文与辅助文字在当前背景下是否清晰。")
            .font(.subheadline).foregroundStyle(.secondary)
          RouterFlow {
            StatusPill(title: scheme == .dark ? "深色外观" : "浅色外观", color: .blue)
            StatusPill(title: contrast == .increased ? "增强对比度" : "标准对比度", color: .teal)
            if opaque { StatusPill(title: "降低透明度", color: .indigo) }
          }
        }
      }
      .routerPageInsets()
      .animation(reduceMotion ? .easeOut(duration: 0.12) : .snappy(duration: 0.28), value: bg.mode)
    }
    .scrollDismissesKeyboard(.interactively)
    .routerBackdrop()
    .navigationTitle("背景")
    .navigationBarTitleDisplayMode(.inline)
    .navigationSubtitle(bg.mode.label)
    .toolbar {
      ToolbarItem(placement: .topBarTrailing) {
        Button("从相册选择", systemImage: "photo.badge.plus", action: choosePhoto)
          .disabled(pickerItem != nil)
          .routerFeedback(pickerItem != nil)
      }
    }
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

  private func choosePhoto() {
    edits.flush()
    Haptics.tap()
    errorText = ""
    showPicker = true
  }

  private func symbol(_ mode: BackgroundMode) -> String {
    switch mode {
    case .aurora: return "water.waves"
    case .midnight: return "moon.stars.fill"
    case .solid: return "paintpalette.fill"
    case .photo: return "photo"
    }
  }
}

@available(iOS 26.0, *)
struct SolidSwatch: View {
  let hex: String
  let selected: Bool

  var body: some View {
    let fill: Color = Color(hex: hex)
    let border: Color = selected ? .accentColor : Color.primary.opacity(0.24)
    return Circle()
      .fill(fill)
      .frame(width: 40, height: 40)
      .overlay {
        Circle().strokeBorder(border, lineWidth: selected ? 3 : 1.5)
        if selected {
          Image(systemName: "checkmark")
            .font(.system(size: 14, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: 24, height: 24)
            .background(Color.black.opacity(0.8), in: .circle)
            .accessibilityHidden(true)
        }
      }
      .frame(width: 44, height: 44)
      .contentShape(Rectangle())
  }
}
