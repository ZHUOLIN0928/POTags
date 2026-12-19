import Foundation
import SwiftUI

/// 右侧检视器可自定义排序与显隐的模块枚举
public enum InspectorSectionKind: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case cameraSpecs
    case videoTimeline
    case personalTags
    case aiProvenance
    case basicInfo
    case peopleAndScene
    case ocrText
    case technicalDetails
    case files

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .cameraSpecs: return "拍摄参数"
        case .videoTimeline: return "视频时间轴与字幕"
        case .personalTags: return "个人标签与备注"
        case .aiProvenance: return "来源与内容凭证"
        case .basicInfo: return "基本属性"
        case .peopleAndScene: return "人物与场景"
        case .ocrText: return "图中文字"
        case .technicalDetails: return "分析详情"
        case .files: return "文件位置"
        }
    }

    public var systemSymbol: String {
        switch self {
        case .cameraSpecs: return "camera.aperture"
        case .videoTimeline: return "film.stack"
        case .personalTags: return "tag"
        case .aiProvenance: return "checkmark.seal"
        case .basicInfo: return "info.circle"
        case .peopleAndScene: return "person.2"
        case .ocrText: return "text.viewfinder"
        case .technicalDetails: return "waveform.path.ecg"
        case .files: return "folder"
        }
    }

    public static let defaultOrder: [InspectorSectionKind] = Self.allCases
}

/// 隔离的右侧检视器自定义布局偏好（支持排序、显隐切换与一键重置，持久化于 UserDefaults）
@MainActor
@Observable
public final class InspectorLayoutPreferences {
    private static let orderKey = "potags.inspector.sectionOrder.v1"
    private static let hiddenKey = "potags.inspector.hiddenSections.v1"

    @ObservationIgnored private let defaults: UserDefaults

    public var orderedSections: [InspectorSectionKind] {
        didSet {
            defaults.set(orderedSections.map(\.rawValue), forKey: Self.orderKey)
        }
    }

    public var hiddenSections: Set<InspectorSectionKind> {
        didSet {
            defaults.set(hiddenSections.map(\.rawValue), forKey: Self.hiddenKey)
        }
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let savedOrder = (defaults.stringArray(forKey: Self.orderKey) ?? [])
            .compactMap(InspectorSectionKind.init(rawValue:))
        var merged: [InspectorSectionKind] = []
        for kind in savedOrder where !merged.contains(kind) {
            merged.append(kind)
        }
        for kind in InspectorSectionKind.defaultOrder where !merged.contains(kind) {
            merged.append(kind)
        }
        self.orderedSections = merged

        let savedHidden = (defaults.stringArray(forKey: Self.hiddenKey) ?? [])
            .compactMap(InspectorSectionKind.init(rawValue:))
        self.hiddenSections = Set(savedHidden)
    }

    public func isVisible(_ section: InspectorSectionKind) -> Bool {
        !hiddenSections.contains(section)
    }

    public func toggleVisibility(_ section: InspectorSectionKind) {
        if hiddenSections.contains(section) {
            hiddenSections.remove(section)
        } else {
            hiddenSections.insert(section)
        }
    }

    public func moveSection(_ section: InspectorSectionKind, direction: Int) {
        guard let idx = orderedSections.firstIndex(of: section) else { return }
        let target = idx + direction
        guard target >= 0 && target < orderedSections.count else { return }
        var copy = orderedSections
        copy.swapAt(idx, target)
        orderedSections = copy
    }

    public func moveSection(_ source: InspectorSectionKind, to destination: InspectorSectionKind) {
        guard source != destination,
              let fromIdx = orderedSections.firstIndex(of: source),
              let toIdx = orderedSections.firstIndex(of: destination) else { return }
        var copy = orderedSections
        let moved = copy.remove(at: fromIdx)
        copy.insert(moved, at: toIdx)
        orderedSections = copy
    }

    public func ensureVisible(_ section: InspectorSectionKind) {
        if hiddenSections.contains(section) {
            hiddenSections.remove(section)
        }
    }

    public func resetToDefault() {
        orderedSections = InspectorSectionKind.defaultOrder
        hiddenSections = []
    }
}
