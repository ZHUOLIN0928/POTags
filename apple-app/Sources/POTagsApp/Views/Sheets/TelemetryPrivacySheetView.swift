import AppKit
import POTagsCore
import SwiftUI

public typealias TelemetryPreviewSheetView = TelemetryPrivacySheetView

public struct TelemetryPrivacySheetView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @Bindable var store: AppStore
    @ViewState private var showRawJSON: Bool = false
    @ViewState private var copiedFeedback: Bool = false

    public init(store: AppStore) {
        self.store = store
    }

    private var isBeta: Bool {
        store.preferences.updateChannel == .beta
    }

    private var effectiveConsent: TelemetryConsentOptions {
        store.preferences.effectiveTelemetryConsent
    }

    private var payload: TelemetryReportPayload? {
        store.cloudState.telemetryPreviewPayload
    }

    private var crashBinding: Binding<Bool> {
        isBeta
            ? .constant(true)
            : Binding(
                get: { store.preferences.telemetryCrashAndErrors },
                set: {
                    store.preferences.telemetryCrashAndErrors = $0
                    store.refreshTelemetryPreviewJSON()
                }
            )
    }

    private var performanceBinding: Binding<Bool> {
        isBeta
            ? .constant(true)
            : Binding(
                get: { store.preferences.telemetryPerformanceAndAI },
                set: {
                    store.preferences.telemetryPerformanceAndAI = $0
                    store.refreshTelemetryPreviewJSON()
                }
            )
    }

    private var featureBinding: Binding<Bool> {
        Binding(
            get: { store.preferences.telemetryFeatureUsage },
            set: {
                store.preferences.telemetryFeatureUsage = $0
                store.refreshTelemetryPreviewJSON()
            }
        )
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            headerSection

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if isBeta {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "info.circle.fill")
                                .font(POTagsTheme.iconSmall)
                                .foregroundStyle(.secondary)
                                .padding(.top, 2)
                            Text("测试版需保留崩溃与性能诊断以定位问题，切回正式版即可自由关闭")
                                .font(POTagsTheme.fontCaption)
                                .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .quietSurfaceCard(cornerRadius: 12)
                    }

                    consentSection
                    previewSection
                    rawJSONSection
                }
                .padding(.vertical, 2)
            }
            .frame(maxHeight: 460)

            footerSection
        }
        .padding(24)
        .frame(width: 560)
        .background(POTagsTheme.canvas(for: colorScheme))
        .onAppear {
            store.refreshTelemetryPreviewJSON()
        }
    }

    private var headerSection: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "lock.shield.fill")
                .font(POTagsTheme.iconActionLarge)
                .foregroundStyle(POTagsTheme.primaryText(for: colorScheme))
                .frame(width: 42, height: 42)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(POTagsTheme.elevatedSurface(for: colorScheme))
                )

            VStack(alignment: .leading, spacing: 3) {
                Text("诊断与使用数据设置")
                    .font(POTagsTheme.fontTitle3)
                Text("你可自由控制共享哪些匿名信息，绝不包含照片、文件名、路径或个人文字。")
                    .font(POTagsTheme.fontCaption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
        }
    }

    private var consentSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("共享选项")
                .font(POTagsTheme.fontCaptionSemibold)
                .foregroundStyle(.secondary)
                .padding(.leading, 4)

            VStack(spacing: 0) {
                TelemetryConsentToggleRow(
                    title: "错误与崩溃自动报告",
                    subtitle: "匿名错误类型计数与引擎异常回退，不含路径与文件内容",
                    isOn: crashBinding,
                    isRequiredInBeta: isBeta
                )
                SettingsRowDivider()
                TelemetryConsentToggleRow(
                    title: "AI 识别与性能统计",
                    subtitle: "图库规模档位与各识别引擎完成/失败统计",
                    isOn: performanceBinding,
                    isRequiredInBeta: isBeta
                )
                SettingsRowDivider()
                TelemetryConsentToggleRow(
                    title: "功能使用情况统计",
                    subtitle: "常用功能入口的匿名调用次数，不含搜索词与照片信息",
                    isOn: featureBinding,
                    isRequiredInBeta: false
                )
            }
            .quietSurfaceCard(cornerRadius: 14)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }

    private var previewSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("实际共享内容说明")
                    .font(POTagsTheme.fontCaptionSemibold)
                    .foregroundStyle(.secondary)
                Spacer()
                if !effectiveConsent.isAnyEnabled {
                    Text("全部已停用 · 不上传任何数据")
                        .font(POTagsTheme.fontMicro)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 4)

            VStack(spacing: 0) {
                TelemetrySummaryRow(
                    title: "设备与系统",
                    detail: deviceSummary,
                    isDisabled: !effectiveConsent.isAnyEnabled
                )
                SettingsRowDivider()
                TelemetrySummaryRow(
                    title: "匿名随机标识",
                    detail: truncatedInstallIdSummary,
                    isDisabled: !effectiveConsent.isAnyEnabled
                )
                SettingsRowDivider()
                TelemetrySummaryRow(
                    title: "图库与识别概况",
                    detail: performanceSummary,
                    isDisabled: !effectiveConsent.performanceAndAI
                )
                SettingsRowDivider()
                TelemetrySummaryRow(
                    title: "错误与崩溃诊断",
                    detail: errorSummary,
                    isDisabled: !effectiveConsent.crashAndErrors
                )
                SettingsRowDivider()
                TelemetrySummaryRow(
                    title: "功能使用情况",
                    detail: featureSummary,
                    isDisabled: !effectiveConsent.featureUsage
                )
            }
            .quietSurfaceCard(cornerRadius: 14)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }

    private var rawJSONSection: some View {
        DisclosureGroup("查看技术原始报文", isExpanded: $showRawJSON) {
            VStack(alignment: .leading, spacing: 10) {
                if copiedFeedback {
                    InlineFeedbackBanner(message: "已复制技术报文") {
                        copiedFeedback = false
                    }
                }

                ScrollView {
                    Text(store.cloudState.telemetryPreviewJSON.isEmpty ? "{}" : store.cloudState.telemetryPreviewJSON)
                        .font(POTagsTheme.fontMono)
                        .foregroundStyle(POTagsTheme.primaryText(for: colorScheme))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                }
                .frame(maxWidth: .infinity, minHeight: 120, maxHeight: 200)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(POTagsTheme.elevatedSurface(for: colorScheme))
                )

                HStack {
                    Button("复制报文") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(store.cloudState.telemetryPreviewJSON, forType: .string)
                        copiedFeedback = true
                    }
                    .buttonStyle(QuietSecondaryButtonStyle())
                    Spacer()
                }
            }
            .padding(.top, 10)
        }
        .font(POTagsTheme.fontCaptionSemibold)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 4)
    }

    private var footerSection: some View {
        HStack(spacing: 10) {
            Button("重置匿名标识") {
                store.resetAnonymousTelemetryId()
            }
            .buttonStyle(QuietSecondaryButtonStyle())

            Spacer()

            Button("完成") {
                store.preferences.didAcknowledgeTelemetryNotice = true
                store.cloudState.showTelemetryPreviewSheet = false
                dismiss()
            }
            .buttonStyle(PrimaryActionButtonStyle())
        }
    }

    private var deviceSummary: String {
        guard effectiveConsent.isAnyEnabled else { return "已停用 · 不会上传" }
        guard let payload else { return "正在读取本机概览…" }
        let channelLabel = payload.channel == UpdateChannel.beta.rawValue ? "测试版" : "正式版"
        return "\(payload.chipTier) · \(payload.ramGb) GB · macOS \(payload.osVersion) · \(channelLabel) \(payload.appVersion)"
    }

    private var truncatedInstallIdSummary: String {
        guard effectiveConsent.isAnyEnabled else { return "已停用 · 不会上传" }
        let id = payload?.installId ?? store.cloudState.anonymousInstallId
        let shortId: String
        if id.count > 10 {
            shortId = "\(id.prefix(6))…\(id.suffix(3))"
        } else {
            shortId = id
        }
        return "\(shortId)（仅用于去重计数，不关联个人身份）"
    }

    private var performanceSummary: String {
        guard effectiveConsent.performanceAndAI else { return "已停用 · 不会上传" }
        guard let payload else { return "暂无识别概况" }
        let bucketText = friendlyBucket(payload.libraryBucket)
        let p = payload.pipelines
        var parts = ["图库规模 \(bucketText)"]
        if p.ocrDone > 0 || p.ocrFailed > 0 { parts.append("文字识别 \(p.ocrDone) 项（失败 \(p.ocrFailed)）") }
        if p.siglipDone > 0 || p.siglipFailed > 0 { parts.append("语义向量 \(p.siglipDone) 项（失败 \(p.siglipFailed)）") }
        if p.faceDone > 0 || p.faceFailed > 0 { parts.append("人脸聚类 \(p.faceDone) 项（失败 \(p.faceFailed)）") }
        if p.videoDone > 0 || p.videoFailed > 0 { parts.append("视频分析 \(p.videoDone) 项（失败 \(p.videoFailed)）") }
        if parts.count == 1 {
            parts.append("识别任务暂无已完成计数")
        }
        return parts.joined(separator: "；")
    }

    private var errorSummary: String {
        guard effectiveConsent.crashAndErrors else { return "已停用 · 不会上传" }
        guard let payload else { return "当前无异常错误记录" }
        if payload.errorCodes.isEmpty {
            return "当前无异常错误记录 · 引擎回退 \(payload.coremlCircuitTrips) 次"
        }
        let totalErrors = payload.errorCodes.values.reduce(0, +)
        return "已记录 \(totalErrors) 次匿名错误类型 · 引擎回退 \(payload.coremlCircuitTrips) 次"
    }

    private var featureSummary: String {
        guard effectiveConsent.featureUsage else { return "已停用 · 不会上传" }
        guard let counts = payload?.featureCounts, !counts.isEmpty else {
            return "暂无记录"
        }
        let items = TelemetryFeatureKey.allCases
            .compactMap { key -> (String, Int)? in
                guard let value = counts[key.rawValue], value > 0 else { return nil }
                return (key.displayName, value)
            }
            .sorted { $0.1 > $1.1 }
            .prefix(4)
            .map { "\($0.0) \($0.1) 次" }
        return items.isEmpty ? "暂无记录" : items.joined(separator: " · ")
    }

    private func friendlyBucket(_ bucket: String) -> String {
        switch bucket {
        case "0": return "0 张"
        case "1-1k": return "1–1,000 张"
        case "1k-10k": return "1,001–10,000 张"
        case "10k-50k": return "10,001–50,000 张"
        case "50k+": return "50,000 张以上"
        default: return "已隐藏"
        }
    }
}

private struct TelemetrySummaryRow: View {
    @Environment(\.colorScheme) private var colorScheme
    let title: String
    let detail: String
    let isDisabled: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(POTagsTheme.fontSubheadlineMedium)
                .foregroundStyle(isDisabled ? POTagsTheme.secondaryText(for: colorScheme) : POTagsTheme.primaryText(for: colorScheme))
            Text(detail)
                .font(POTagsTheme.fontCaption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }
}
