import SwiftUI
import AppKit
import POTagsCore

public enum SettingsCategory: String, CaseIterable, Identifiable, Hashable {
    case general = "通用"
    case browsing = "浏览"
    case intelligence = "智能整理"
    case models = "模型"
    case colorLUT = "色彩与 LUT"
    case library = "图库与存储"
    case export = "导出"
    case privacy = "隐私与安全"
    case advanced = "高级"

    public var id: String { rawValue }

    public var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .browsing: return "photo"
        case .intelligence: return "sparkles"
        case .models: return "cpu"
        case .colorLUT: return "camera.filters"
        case .library: return "externaldrive"
        case .export: return "square.and.arrow.up"
        case .privacy: return "lock.shield"
        case .advanced: return "slider.horizontal.3"
        }
    }
}

/// 原生 macOS 26 侧栏风设置窗口（⌘, 呼出）：
/// - 8 个清晰分组（含专属「模型」管理页），侧栏切换带丝滑弹簧淡入动画；
/// - 全部页面隐藏常驻滚动条，宽度 100% 一致；零灰字备注，特色项提供 `(i)` 悬停/点击注释气泡。
public struct SettingsWindowView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var store: AppStore
    @ViewState private var selectedCategory: SettingsCategory? = .general

    public init(store: AppStore) {
        self.store = store
    }

    private var activeCategory: SettingsCategory {
        selectedCategory ?? .general
    }

    public var body: some View {
        NavigationSplitView {
            List(SettingsCategory.allCases, selection: $selectedCategory) { category in
                HStack(spacing: 10) {
                    Image(systemName: category.symbol)
                        .font(POTagsTheme.iconRegular)
                        .frame(width: 20, alignment: .center)
                    Text(category.rawValue)
                        .font(POTagsTheme.fontBody)
                }
                .foregroundStyle(.primary)
                .padding(.vertical, 3)
                .tag(category)
            }
            .listStyle(.sidebar)
            .forceOverlayScrollbars()
            .safeAreaInset(edge: .bottom, spacing: 0) {
                Text("POTags \(Self.shortVersionLabel)")
                    .font(POTagsTheme.fontMicro)
                    .monospacedDigit()
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
            }
            .navigationSplitViewColumnWidth(min: 192, ideal: 204, max: 224)
            .toolbar(removing: .sidebarToggle)
        } detail: {
            ZStack(alignment: .top) {
                POTagsTheme.canvas(for: colorScheme)
                    .ignoresSafeArea()

                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        Text(activeCategory.rawValue)
                            .font(POTagsTheme.fontTitle2)
                            .tracking(-0.4)

                        detailPane(for: activeCategory)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 26)
                    .padding(.top, 22)
                    .padding(.bottom, 28)
                }
                .id(activeCategory)
                .transition(.opacity)
                .nativeSoftTopEdgeBlur()
                .forceOverlayScrollbars()
            }
            .animation(POTagsTheme.motion(POTagsTheme.springEmerge, reduceMotion: reduceMotion), value: activeCategory)
            .ignoresSafeArea(.container, edges: .top)
            .navigationTitle("")
        }
        .navigationSplitViewStyle(.balanced)
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .background(SeamlessTitlebarConfigurator())
        .frame(width: 780, height: 560)
    }

    @ViewBuilder
    private func detailPane(for category: SettingsCategory) -> some View {
        switch category {
        case .general:
            SettingsGeneralPane(store: store)
        case .browsing:
            SettingsBrowsingPane(store: store)
        case .intelligence:
            SettingsIntelligencePane(store: store)
        case .models:
            SettingsModelsPane(store: store)
        case .colorLUT:
            SettingsLUTPane(store: store)
        case .library:
            SettingsLibraryPane(store: store)
        case .export:
            SettingsExportPane(store: store)
        case .privacy:
            SettingsPrivacyPane(store: store)
        case .advanced:
            SettingsAdvancedPane(store: store)
        }
    }

    static let fallbackAppVersion = "2.1.0"

    static var shortVersionLabel: String {
        let raw = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let ver = (raw?.isEmpty == false) ? raw! : fallbackAppVersion
        return ver.hasPrefix("v") ? ver : "v\(ver)"
    }

    static var buildVersionLabel: String? {
        let raw = (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (raw?.isEmpty == false) ? raw : nil
    }

    static var fullAppVersionDisplay: String {
        if let build = buildVersionLabel, build != shortVersionLabel.dropFirst() {
            return "\(shortVersionLabel) (\(build))"
        }
        return shortVersionLabel
    }

    static func bringMainWindowToFront() {
        if let mainWin = NSApp.windows.first(where: { $0.title == "POTags" }) {
            mainWin.makeKeyAndOrderFront(nil)
        }
    }
}

// MARK: - Shared Minimal Apple Settings Building Blocks

struct SettingsGroupCard<Content: View>: View {
    let title: String?
    @ViewBuilder let content: () -> Content

    init(_ title: String? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title {
                Text(title)
                    .font(POTagsTheme.fontCaptionSemibold)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 4)
            }
            VStack(spacing: 0) {
                content()
            }
            .quietSurfaceCard(cornerRadius: 14)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }
}

struct SettingsRowDivider: View {
    var body: some View {
        Divider()
            .padding(.leading, 16)
            .opacity(0.45)
    }
}

struct SettingsToggleRow: View {
    let title: String
    var infoHint: String? = nil
    @Binding var isOn: Bool
    var isDisabled: Bool = false

    var body: some View {
        HStack(spacing: 6) {
            Text(title)
                .font(POTagsTheme.fontBody)
                .opacity(isDisabled ? 0.45 : 1.0)
            if let infoHint {
                InfoHintButton(infoHint)
            }
            Spacer()
            Toggle("", isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .disabled(isDisabled)
                .opacity(isDisabled ? 0.45 : 1.0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
    }
}

struct SettingsPlaceholderToggleRow: View {
    let title: String
    var infoHint: String? = nil

    var body: some View {
        SettingsToggleRow(title: title, infoHint: infoHint, isOn: .constant(false), isDisabled: true)
    }
}

struct SettingsPickerRow<SelectionValue: Hashable>: View {
    let title: String
    var infoHint: String? = nil
    @Binding var selection: SelectionValue
    let options: [LiquidGlassMenuOption<SelectionValue>]
    var isDisabled: Bool = false

    var body: some View {
        HStack(spacing: 6) {
            Text(title)
                .font(POTagsTheme.fontBody)
                .opacity(isDisabled ? 0.45 : 1.0)
            if let infoHint {
                InfoHintButton(infoHint)
            }
            Spacer()
            LiquidGlassMenuPicker(
                selection: $selection,
                options: options,
                isDisabled: isDisabled
            )
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
    }
}

struct SettingsActionRow: View {
    let title: String
    var infoHint: String? = nil
    let buttonTitle: String
    var isDisabled: Bool = false
    let action: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Text(title)
                .font(POTagsTheme.fontBody)
                .opacity(isDisabled ? 0.45 : 1.0)
            if let infoHint {
                InfoHintButton(infoHint)
            }
            Spacer()
            Button(buttonTitle, action: action)
                .buttonStyle(QuietSecondaryButtonStyle())
                .disabled(isDisabled)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }
}
