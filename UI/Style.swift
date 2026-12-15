import SwiftUI
import UIKit

enum Design {
  static let bg = Color(hex: 0xF5F6FA), text = Color(hex: 0x14162B), sub = Color(hex: 0x6B6F84),
    muted = Color(hex: 0xA8ACBE), primary = Color(hex: 0x5661F0), deep = Color(hex: 0x3F49D8),
    border = Color(hex: 0xECEEF6), fill = Color(hex: 0xEEF0F7), green = Color(hex: 0x21C36B),
    orange = Color(hex: 0xFF8A3D), red = Color(hex: 0xFF4D4F)
}
extension Color {
  init(hex: UInt) {
    self.init(
      red: Double((hex >> 16) & 255) / 255, green: Double((hex >> 8) & 255) / 255,
      blue: Double(hex & 255) / 255)
  }
}
struct Card<Content: View>: View {
  let content: Content
  var flush: Bool
  init(flush: Bool = false, @ViewBuilder content: () -> Content) { self.flush = flush; self.content = content() }
  var body: some View {
    content.padding(.horizontal, 16).padding(.vertical, flush ? 0 : 16).frame(maxWidth: .infinity, alignment: .leading).background(Color.white)
      .cornerRadius(16).shadow(color: .black.opacity(0.045), radius: 8, y: 1)
  }
}
struct Row<Content: View>: View {
  let title: String
  var subtitle: String? = nil
  var icon: String? = nil
  let trailing: Content
  init(title: String, subtitle: String? = nil, icon: String? = nil, @ViewBuilder trailing: () -> Content) {
    self.title = title
    self.subtitle = subtitle
    self.icon = icon
    self.trailing = trailing()
  }
  var body: some View {
    HStack(spacing: 12) {
      if let icon = icon { OriginalIcon(name: icon) }
      VStack(alignment: .leading, spacing: 4) {
        Text(title).font(.system(size: 14.5, weight: .medium)).foregroundColor(Design.text)
        if let subtitle = subtitle {
          Text(subtitle).font(.system(size: 11.5)).foregroundColor(Design.sub)
        }
      }
      Spacer(minLength: 4)
      trailing
    }.padding(.vertical, 15).frame(minHeight: 52).contentShape(Rectangle())
  }
}
struct PrimaryButton: ButtonStyle {
  @Environment(\.isEnabled) private var enabled
  func makeBody(configuration: Configuration) -> some View {
    configuration.label.font(.system(size: 15, weight: .semibold)).foregroundColor(.white).frame(
      maxWidth: .infinity, minHeight: 46
    ).background(
      LinearGradient(
        colors: [Design.primary, Design.deep], startPoint: .topLeading, endPoint: .bottomTrailing)
    ).clipShape(Capsule()).opacity(!enabled ? 0.4 : configuration.isPressed ? 0.8 : 1)
  }
}
struct OutlineButton: ButtonStyle {
  @Environment(\.isEnabled) private var enabled
  func makeBody(configuration: Configuration) -> some View {
    configuration.label.font(.system(size: 14, weight: .semibold)).foregroundColor(Design.primary)
      .frame(maxWidth: .infinity, minHeight: 42).overlay(
        Capsule().stroke(Design.primary, lineWidth: 1)
      ).opacity(!enabled ? 0.4 : configuration.isPressed ? 0.7 : 1)
  }
}
struct OriginalIcon: View {
  let name: String
  var size: CGFloat = 22
  var body: some View { Image("original-" + name).resizable().scaledToFit().frame(width: size, height: size).accessibilityHidden(true) }
}
struct OptionRow: View {
  let title: String
  var subtitle: String? = nil
  let options: [String]
  @Binding var selection: Int
  var enabled = true
  @State private var picking = false
  var body: some View {
    Button { picking = true } label: {
      Row(title: title, subtitle: subtitle) {
        Text(options.indices.contains(selection) ? options[selection] : "未知").font(.system(size: 13.5)).foregroundColor(Design.sub)
        OriginalIcon(name: "chevron", size: 14)
      }
    }.buttonStyle(.plain).disabled(!enabled)
      .sheet(isPresented: $picking) {
        VStack(spacing: 0) {
          HStack {
            Text(title).font(.system(size: 17, weight: .semibold))
            Spacer()
            Button("关闭") { picking = false }.font(.system(size: 13)).foregroundColor(Design.primary)
          }.padding(20)
          ScrollView {
            VStack(spacing: 0) {
              ForEach(options.indices, id: \.self) { i in
                Button { selection = i; picking = false } label: {
                  HStack {
                    Text(options[i]).foregroundColor(Design.text)
                    Spacer()
                    Image(systemName: selection == i ? "checkmark.circle.fill" : "circle").foregroundColor(selection == i ? Design.primary : Design.muted)
                  }.font(.system(size: 15)).padding(.vertical, 16).padding(.horizontal, 20)
                    .background(selection == i ? Design.primary.opacity(0.06) : .clear)
                    .contentShape(Rectangle())
                }.buttonStyle(.plain)
              }
            }
          }
        }.presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
      }
  }
}
struct Screen<Content: View>: View {
  let content: Content
  init(@ViewBuilder content: () -> Content) { self.content = content() }
  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 12) { content }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16).padding(.bottom, 30)
    }.frame(maxWidth: .infinity, maxHeight: .infinity)
      .background(Design.bg.ignoresSafeArea())
  }
}
struct Header: View {
  let title: String
  var subtitle: String? = nil
  var body: some View {
    VStack(alignment: .leading, spacing: 3) {
      Text(title).font(.system(size: 26, weight: .bold)).foregroundColor(Design.text)
      if let subtitle = subtitle {
        Text(subtitle).font(.system(size: 12.5)).foregroundColor(Design.sub)
      }
    }.padding(.vertical, 10)
  }
}
struct SectionLabel: View {
  let text: String
  var body: some View {
    Text(text).font(.system(size: 14, weight: .semibold)).foregroundColor(Design.sub).padding(
      .top, 8)
  }
}
struct Dot: View {
  var online: Bool
  var body: some View {
    Circle().fill(online ? Design.green : Design.muted).frame(width: 8, height: 8)
  }
}
struct ResourceImage: View {
  let device: SavedDevice
  let part: String
  var body: some View {
    let name = device.image(part)
    if UIImage(named: name) != nil {
      Image(name).resizable().scaledToFit()
    } else {
      Image(systemName: part == "case" ? "headphones" : "earbuds").resizable().scaledToFit()
        .foregroundColor(Design.muted)
    }
  }
}
struct ErrorBanner: View {
  let text: String
  var body: some View {
    if !text.isEmpty {
      Text(text).font(.system(size: 13)).foregroundColor(Design.red).frame(
        maxWidth: .infinity, alignment: .leading
      ).padding(12).background(Design.red.opacity(0.08)).cornerRadius(12)
    }
  }
}
struct ShareSheet: UIViewControllerRepresentable {
  let items: [Any]
  func makeUIViewController(context: Context) -> UIActivityViewController {
    UIActivityViewController(activityItems: items, applicationActivities: nil)
  }
  func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
struct ExportFileSheet: UIViewControllerRepresentable {
  let url: URL
  func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
    UIDocumentPickerViewController(forExporting: [url], asCopy: true)
  }
  func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}
}
