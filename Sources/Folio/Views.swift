import AppKit
import SwiftUI

struct LibraryView: View {
    @ObservedObject var controller: LibraryController

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center) {
                Text("书架").font(.system(size: 33, weight: .medium, design: .serif))
                Spacer()
                if controller.importing { ProgressView().controlSize(.small) }
                Button("导入书籍", systemImage: "plus", action: controller.selectFiles)
                    .buttonStyle(.borderedProminent)
                    .disabled(controller.importing)
            }
            .padding(24)
            Divider()
            if controller.books.isEmpty {
                ContentUnavailableView("书架还是空的", systemImage: "book.closed",
                                       description: Text("将 TXT 或 EPUB 拖到这里，或点击导入书籍。"))
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(controller.books, id: \.digest) { book in
                            Button { controller.open(book) } label: {
                                HStack(spacing: 14) {
                                    Image(systemName: "book.closed")
                                        .font(.title3)
                                        .foregroundStyle(Color.accentColor)
                                        .frame(width: 44, height: 52)
                                        .background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
                                    VStack(alignment: .leading, spacing: 5) {
                                        Text(book.publication.title).font(.headline).lineLimit(1)
                                        Text(chapterLabel(book)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                                }
                                .padding(.vertical, 10)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            Divider()
                        }
                    }
                    .padding(.horizontal, 24)
                }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .dropDestination(for: URL.self) { urls, _ in
            guard !controller.importing, urls.contains(where: \.isFileURL) else { return false }
            controller.importFiles(urls.filter(\.isFileURL))
            return true
        }
    }

    private func chapterLabel(_ book: Book) -> String {
        let chapters = book.publication.chapters
        let label = chapters.indices.contains(book.chapter) ? chapters[book.chapter].title : ""
        return "\(book.format.uppercased()) · \(label)"
    }
}

struct ReaderView: View {
    @ObservedObject var controller: LibraryController
    let engine: ReadingEngine

    var body: some View {
        VStack(spacing: 0) {
            WebSurface(web: engine.web)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(hex: controller.appearance.paper).opacity(controller.appearance.backgroundOpacity))
            if !controller.appearance.clean {
                HStack {
                    Button("书架", action: controller.showLibrary)
                    Button("目录", action: controller.showContents)
                    Spacer()
                    Button("向前", action: controller.previousPage)
                    Button("向后", action: controller.nextPage)
                    Spacer()
                    Button("设置", action: controller.showSettings)
                }
                .buttonStyle(.borderless)
                .padding(10)
                .background(.regularMaterial)
            }
        }
        .ignoresSafeArea(.container, edges: controller.appearance.clean ? .top : [])
    }
}

struct ContentsView: View {
    @ObservedObject var controller: LibraryController

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    let entries = controller.selected?.publication.contents ?? []
                    ForEach(entries.indices, id: \.self) { index in
                        let item = entries[index]
                        let current = controller.contentsFocus.row == index
                        Button { controller.selectContents(item) } label: {
                            HStack {
                                Text(item.title.isEmpty ? "第 \(index + 1) 节" : item.title)
                                    .multilineTextAlignment(.leading)
                                Spacer(minLength: 8)
                                if current {
                                    Image(systemName: "bookmark.fill")
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                            .padding(9)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(current ? Color.accentColor.opacity(0.12) : Color.clear,
                                        in: RoundedRectangle(cornerRadius: 6))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(current ? .isSelected : [])
                        .id(index)
                        Divider()
                    }
                }
                .padding(12)
            }
            .task(id: controller.contentsFocus) {
                await Task.yield()
                guard !Task.isCancelled, let row = controller.contentsFocus.row else { return }
                proxy.scrollTo(row, anchor: .center)
            }
        }
    }
}

struct PreferencesView: View {
    @ObservedObject var controller: LibraryController
    var body: some View {
        Form {
            Section("排版") {
                Picker("字体", selection: $controller.appearance.font) {
                    Text("系统默认").tag("system")
                    Text("宋体").tag("serif")
                    Text("等宽").tag("mono")
                }
                slider("字号", $controller.appearance.size, 12...42, unit: " pt")
                SpacingControl(title: "行间距", value: controller.appearance.lineHeight,
                               range: 0.7...4, suffix: "×") { controller.appearance.lineSpacing = $0 }
                SpacingControl(title: "段落间距", value: controller.appearance.paragraphGap,
                               range: 0...4, suffix: "em") { controller.appearance.paragraphSpacing = $0 }
                ColorPicker("文字颜色", selection: color(\.ink), supportsOpacity: false)
                ColorPicker("背景颜色", selection: color(\.paper), supportsOpacity: false)
                slider("背景不透明度", $controller.appearance.backgroundOpacity, 0...1)
                Toggle("只显示正文", isOn: Binding(get: { controller.appearance.clean },
                                                  set: { controller.appearance.cleanWindow = $0 }))
            }
            Section("窗口") {
                Picker("启动时阅读窗", selection: Binding(
                    get: { controller.appearance.launchVisibility ?? .remember },
                    set: { controller.appearance.launchVisibility = $0 }
                )) {
                    ForEach(ReaderLaunchVisibility.allCases) { Text($0.title).tag($0) }
                }
            }
            Section("翻页") {
                Toggle("整本书连续滚动", isOn: Binding(get: { controller.appearance.continuous },
                                                     set: { controller.appearance.continuousScroll = $0 }))
                if !controller.appearance.continuous {
                    Toggle("滚轮逐页翻动", isOn: $controller.appearance.wheelPaging)
                }
                Toggle("定时翻页", isOn: $controller.appearance.automatic)
                slider("翻页间隔", $controller.appearance.interval, 3...120, unit: " 秒")
                    .disabled(!controller.appearance.automatic)
                Picker("无操作自动隐藏", selection: Binding(
                    get: { controller.appearance.idleHideSeconds ?? 0 },
                    set: { controller.appearance.idleHideSeconds = $0 == 0 ? nil : $0 }
                )) {
                    Text("关闭").tag(0)
                    Text("15 秒").tag(15)
                    Text("30 秒").tag(30)
                    Text("1 分钟").tag(60)
                    Text("2 分钟").tag(120)
                    Text("5 分钟").tag(300)
                    Text("10 分钟").tag(600)
                }
            }
            Section("全局快捷键") {
                ForEach(ReaderAction.allCases) { action in
                    LabeledContent(action.title) {
                        ShortcutRecorder(shortcut: controller.appearance.shortcut(for: action),
                                         action: action, controller: controller)
                            .frame(minWidth: 115, minHeight: 22)
                    }
                }
                if !controller.hotKeyError.isEmpty {
                    Text(controller.hotKeyError).foregroundStyle(.red)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 440, height: 575)
    }

    private func color(_ keyPath: WritableKeyPath<ReaderAppearance, String>) -> Binding<Color> {
        Binding(get: { Color(hex: controller.appearance[keyPath: keyPath]) },
                set: { color in
                    guard let rgb = NSColor(color).usingColorSpace(.sRGB) else { return }
                    controller.appearance[keyPath: keyPath] = String(format: "#%02X%02X%02X",
                        Int((rgb.redComponent * 255).rounded()), Int((rgb.greenComponent * 255).rounded()),
                        Int((rgb.blueComponent * 255).rounded()))
                })
    }

    private func slider(_ title: String, _ value: Binding<Double>,
                        _ range: ClosedRange<Double>, unit: String = "") -> some View {
        LabeledContent(title) {
            Slider(value: value, in: range, step: unit.isEmpty ? 0.01 : 1)
                .accessibilityLabel(title)
            Text(unit.isEmpty ? "\(Int((value.wrappedValue * 100).rounded()))%" :
                    "\(Int(value.wrappedValue))\(unit)")
                .monospacedDigit().frame(width: 55, alignment: .trailing)
        }
    }
}

private struct SpacingControl: View {
    let title: String
    let value: Double
    let range: ClosedRange<Double>
    let suffix: String
    let update: (Double) -> Void
    @State private var dragValue: Double?

    var body: some View {
        let sliderValue = Binding(get: { dragValue ?? value }, set: { newValue in
            if dragValue != nil { dragValue = newValue }
            else { commit(newValue) }
        })
        let fieldValue = Binding(get: { dragValue ?? value }, set: commit)
        LabeledContent(title) {
            Slider(value: sliderValue, in: range, step: 0.05, onEditingChanged: { editing in
                if editing {
                    dragValue = value
                } else if let dragValue {
                    self.dragValue = nil
                    commit(dragValue)
                }
            })
            .accessibilityLabel(title)
            TextField(title, value: fieldValue, format: .number.precision(.fractionLength(0...2)))
                .labelsHidden()
                .multilineTextAlignment(.trailing)
                .frame(width: 48)
            Text(suffix).frame(width: 20, alignment: .leading)
        }
    }

    private func commit(_ newValue: Double) {
        update(min(max(newValue, range.lowerBound), range.upperBound))
    }
}

extension Color {
    init(hex: String) {
        let value = UInt32(hex.dropFirst(), radix: 16) ?? 0
        self.init(red: Double((value >> 16) & 255) / 255,
                  green: Double((value >> 8) & 255) / 255, blue: Double(value & 255) / 255)
    }
}
