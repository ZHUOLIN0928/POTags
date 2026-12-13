import SwiftUI
import POTagsCore

/// 检视器子卡片组件：相机摄影参数、重复分组、画质评估、物体识别与 AI 来源凭证卡
struct InspectorCameraSpecsCard: View {
    @Environment(\.colorScheme) private var colorScheme
    let exif: PhotoEXIFDetail

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let camera = exif.camera {
                Text(camera)
                    .font(POTagsTheme.fontSubheadlineSemibold)
                    .lineLimit(1)
            }
            if let lens = exif.lens, !lens.isEmpty {
                Text(lens)
                    .font(POTagsTheme.fontCaption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            let badges = [exif.focalLength, exif.aperture, exif.shutter, exif.iso].compactMap { $0 }
            if !badges.isEmpty {
                HStack(spacing: 0) {
                    ForEach(Array(badges.enumerated()), id: \.offset) { idx, val in
                        if idx > 0 {
                            Divider().frame(height: 14).opacity(0.4)
                        }
                        Text(val)
                            .font(POTagsTheme.fontFootnoteMedium)
                            .monospacedDigit()
                            .frame(maxWidth: .infinity)
                    }
                }
                .padding(.top, 4)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardBackdrop)
    }

    private var cardBackdrop: some View {
        inspectorCardBackdrop(colorScheme: colorScheme)
    }
}

struct InspectorAIProvenanceCard: View {
    @Environment(\.colorScheme) private var colorScheme
    let info: AIProvenancePresentation

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            inspectorCardHeader(symbol: "sparkles", title: "AI 来源与凭证")

            VStack(spacing: 9) {
                inspectorKVRow("类型", info.kind.displayName)
                if let gen = info.generator {
                    inspectorKVRow("生成平台", gen)
                }
                if let model = info.modelName {
                    inspectorKVRow("识别模型", model)
                }
                if let sw = info.software, sw != info.generator {
                    inspectorKVRow("软件", sw)
                }
                if let claim = info.claimGenerator {
                    inspectorKVRow("签发工具", claim)
                }
                inspectorKVRow("C2PA 凭证", c2paStatusLabel)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(inspectorCardBackdrop(colorScheme: colorScheme))
        }
    }

    private var c2paStatusLabel: String {
        if let state = info.c2paValidationState {
            switch state.lowercased() {
            case "trusted": return "已验签（可信）"
            case "valid": return "已验签（有效）"
            case "invalid": return "签名异常"
            default: return state
            }
        }
        return info.hasC2PA ? "含 C2PA 清单（待后端验签）" : "无 C2PA 签名"
    }
}

/// 重复与近似连拍分组检视卡（仅 `info.isDuplicate == true` 时显示）
struct InspectorDuplicateCard: View {
    @Environment(\.colorScheme) private var colorScheme
    let info: DuplicateGroupPresentation

    var body: some View {
        if info.isDuplicate {
            VStack(alignment: .leading, spacing: 8) {
                inspectorCardHeader(symbol: "square.on.square", title: "重复与连拍")

                VStack(alignment: .leading, spacing: 9) {
                    if info.recommendedKeep {
                        HStack(spacing: 5) {
                            Image(systemName: "checkmark.seal.fill")
                                .font(POTagsTheme.iconMicro)
                            Text("建议保留")
                                .font(POTagsTheme.fontCaptionSemibold)
                        }
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(
                            Capsule()
                                .fill(Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.08))
                        )
                    }

                    inspectorKVRow("分组类型", info.kindLabel)
                    if let sizeText = info.groupSizeDisplay {
                        inspectorKVRow("组内张数", sizeText)
                    }
                    if let simText = info.similarityDisplay {
                        inspectorKVRow("相似度", simText)
                    }
                    if let reason = info.keepReasonDisplay {
                        inspectorKVRow("保留依据", reason)
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(inspectorCardBackdrop(colorScheme: colorScheme))
            }
        }
    }
}

/// 画质评估与语义索引状态检视卡
struct InspectorQualityCard: View {
    @Environment(\.colorScheme) private var colorScheme
    let info: QualityScorePresentation

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            inspectorCardHeader(symbol: "camera.aperture", title: "画质评估")

            VStack(spacing: 9) {
                if info.hasQualitySignal {
                    inspectorKVRow("清晰度", info.clarityLabel)
                    if let sharpness = info.sharpnessDisplay {
                        inspectorKVRow("锐度", sharpness)
                    }
                    if let exposure = info.exposureDisplay {
                        inspectorKVRow("曝光", exposure)
                    }
                }
                if let aesthetic = info.aestheticDisplay {
                    inspectorKVRow("美学评分", aesthetic)
                }
                inspectorKVRow("语义索引", info.semanticIndexDisplay)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(inspectorCardBackdrop(colorScheme: colorScheme))
        }
    }
}

/// YOLOX 双语物体检测胶囊标签与语义向量状态卡（优先显示中文名，点击可直接全库检索）
struct InspectorObjectsCard: View {
    @Environment(\.colorScheme) private var colorScheme
    let tags: [ObjectDetectionTag]
    let hasSemanticIndex: Bool
    var showSemanticFooter: Bool = true
    var onTapTag: ((String) -> Void)? = nil

    var body: some View {
        if !tags.isEmpty || (hasSemanticIndex && showSemanticFooter) {
            VStack(alignment: .leading, spacing: 8) {
                inspectorCardHeader(symbol: "viewfinder", title: "物体识别")

                VStack(alignment: .leading, spacing: 10) {
                    if !tags.isEmpty {
                        FlowLayout(spacing: 6) {
                            ForEach(tags) { tag in
                                Button {
                                    onTapTag?(tag.displayLabel)
                                } label: {
                                    HStack(spacing: 4) {
                                        Text(tag.displayLabel)
                                            .font(POTagsTheme.fontFootnoteMedium)
                                        Text("\(tag.confidencePercent)%")
                                            .font(POTagsTheme.fontMicro)
                                            .monospacedDigit()
                                            .foregroundStyle(.secondary)
                                    }
                                    .foregroundStyle(.primary)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                }
                                .buttonStyle(SubtleCardButtonStyle(cornerRadius: 999))
                                .help("搜索「\(tag.displayLabel)」")
                            }
                        }
                    }

                    if hasSemanticIndex && showSemanticFooter {
                        HStack(spacing: 5) {
                            Image(systemName: "checkmark.circle")
                                .font(POTagsTheme.iconMicro)
                            Text("已建立语义向量")
                                .font(POTagsTheme.fontCaption)
                        }
                        .foregroundStyle(.secondary)
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(inspectorCardBackdrop(colorScheme: colorScheme))
            }
        }
    }
}

/// 票据/证件细分识别与私密保护操作卡（消费 `potags_privacy_guard`）
struct InspectorPrivacyGuardCard: View {
    @Environment(\.colorScheme) private var colorScheme
    let info: PrivacyGuardPresentation
    let onMoveToVault: () -> Void
    let onMarkSafe: () -> Void
    let onTapDocumentTag: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            inspectorCardHeader(
                symbol: info.suggestVault ? "lock.shield" : "doc.text.viewfinder",
                title: info.suggestVault ? "隐私保护建议" : "票据与证件"
            )

            VStack(alignment: .leading, spacing: 10) {
                if !info.documentTypes.isEmpty {
                    FlowLayout(spacing: 6) {
                        ForEach(info.documentTypes, id: \.self) { docType in
                            Button {
                                onTapDocumentTag(docType)
                            } label: {
                                Text(docType)
                                    .font(POTagsTheme.fontFootnoteMedium)
                                    .foregroundStyle(.primary)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 4)
                            }
                            .buttonStyle(SubtleCardButtonStyle(cornerRadius: 999))
                            .help("搜索「\(docType)」")
                        }
                    }
                }

                if !info.reasons.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(info.reasons, id: \.self) { reason in
                            Text(reason)
                                .font(POTagsTheme.fontFootnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if info.suggestVault || info.isSensitiveMedia {
                    HStack(spacing: 8) {
                        Button(action: onMoveToVault) {
                            HStack(spacing: 5) {
                                Image(systemName: "lock.fill")
                                    .font(POTagsTheme.iconMicro)
                                Text("移入保险箱")
                            }
                        }
                        .buttonStyle(PrimaryActionButtonStyle())

                        Button("标记安全", action: onMarkSafe)
                            .buttonStyle(QuietSecondaryButtonStyle())
                    }
                    .padding(.top, 2)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(inspectorCardBackdrop(colorScheme: colorScheme))
        }
    }
}

/// 检视器可折叠「识别详情」区（默认收纳次级技术信号，降低首屏信息密度）
struct InspectorTechnicalDisclosureSection: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let backend: BackendAnalysisPresentation
    @Binding var isExpanded: Bool
    let onTapTag: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(POTagsTheme.iconMicro)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    Text("识别详情")
                        .font(POTagsTheme.fontCaptionSemibold)
                    Spacer()
                    Text(isExpanded ? "收起" : "展开")
                        .font(POTagsTheme.fontMicro)
                        .foregroundStyle(.tertiary)
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(inspectorCardBackdrop(colorScheme: colorScheme))
            }
            .buttonStyle(SubtleCardButtonStyle(cornerRadius: 14, fillWhenIdle: false))

            if isExpanded {
                VStack(alignment: .leading, spacing: 14) {
                    if let duplicate = backend.duplicate, duplicate.isDuplicate {
                        InspectorDuplicateCard(info: duplicate)
                    }
                    if let quality = backend.quality, quality.shouldDisplayCard {
                        InspectorQualityCard(info: quality)
                    }
                    if backend.shouldDisplayObjectsCard {
                        InspectorObjectsCard(
                            tags: backend.objectTags,
                            hasSemanticIndex: backend.hasSemanticIndex,
                            showSemanticFooter: backend.quality?.shouldDisplayCard != true,
                            onTapTag: onTapTag
                        )
                    }
                }
                .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            }
        }
    }
}

@MainActor
private func inspectorCardHeader(symbol: String, title: String) -> some View {
    HStack(spacing: 6) {
        Image(systemName: symbol)
            .font(POTagsTheme.iconMicro)
            .foregroundStyle(.secondary)
        Text(title)
            .font(POTagsTheme.fontCaptionSemibold)
            .foregroundStyle(.secondary)
    }
    .padding(.leading, 2)
}

@MainActor
private func inspectorKVRow(_ key: String, _ value: String) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 12) {
        Text(key)
            .font(POTagsTheme.fontSubheadline)
            .foregroundStyle(.secondary)
            .frame(width: 72, alignment: .leading)
        Text(value)
            .font(POTagsTheme.fontSubheadlineMedium)
            .monospacedDigit()
            .lineLimit(2)
            .multilineTextAlignment(.trailing)
            .frame(maxWidth: .infinity, alignment: .trailing)
    }
}

@MainActor
func inspectorCardBackdrop(colorScheme: ColorScheme) -> some View {
    RoundedRectangle(cornerRadius: 14, style: .continuous)
        .fill(Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.06))
}
