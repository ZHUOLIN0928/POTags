import SwiftUI
import POTagsCore

struct ClockAlignmentSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Bindable var store: AppStore

    @ViewState private var session: ClockSession?
    @ViewState private var anchors: [AssetSummary] = []
    @ViewState private var before = 60
    @ViewState private var after = 60
    @ViewState private var zone = TimeZone.current.secondsFromGMT() / 60
    @ViewState private var history: [ClockHistory.Batch] = []
    @ViewState private var proposal: Proposal?
    @ViewState private var showHistory = false
    @ViewState private var pendingUndo: ClockHistory.Batch?
    @ViewState private var selected: Set<String> = []
    @ViewState private var confirmedDevice = false
    @ViewState private var confirmedZone = false
    @ViewState private var errorText: String?
    @ViewState private var busy = false

    private struct Proposal {
        let request: ClockRequest
        let preview: ClockPreview
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label("多机对时", systemImage: "clock.arrow.2.circlepath")
                    .font(POTagsTheme.fontTitle3)
                Spacer()
                Picker("页面", selection: $showHistory) {
                    Text("校准").tag(false)
                    Text("撤销记录").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 178)
                .onChange(of: showHistory) { errorText = nil }
            }
            Divider()
            if showHistory {
                records
            } else if let proposal {
                review(proposal.preview)
            } else if anchors.count == 2 {
                setup
            } else {
                ContentUnavailableView(
                    "请先选中两张照片", systemImage: "photo.on.rectangle.angled",
                    description: Text("在照片墙选中两台设备拍下的同一瞬间。")
                )
            }
            if let errorText {
                Label(errorText, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.red)
                    .lineLimit(3)
            }
            footer
        }
        .disabled(busy)
        .interactiveDismissDisabled(busy)
        .padding(24)
        .frame(width: 640, height: 520)
        .background(POTagsTheme.canvas(for: colorScheme))
        .task {
            session = ClockSession(store)
            anchors = store.clockSelection
            showHistory = anchors.count != 2
            await perform { session in
                let result = try await session.client.clockHistory(libraryID: session.libraryID)
                try session.validate(store)
                history = result.batches
                if history.isEmpty && anchors.count != 2 { showHistory = false }
            }
        }
    }

    private var setup: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack(spacing: 12) {
                card("基准设备", asset: anchors[0])
                Button {
                    anchors.swapAt(0, 1)
                    errorText = nil
                } label: {
                    Image(systemName: "arrow.left.arrow.right")
                        .font(POTagsTheme.iconRegular)
                }
                .buttonStyle(ToolbarIconButtonStyle())
                .accessibilityLabel("交换基准和校准设备")
                .help("交换基准和校准设备")
                card("校准设备", asset: anchors[1])
            }
            HStack {
                Text("围绕校准照片")
                Spacer()
                interval("向前", value: $before)
                interval("向后", value: $after)
            }
            HStack {
                Text("未记录时区的照片")
                Spacer()
                Picker("拍摄时的 UTC 偏移", selection: $zone) {
                    ForEach(Array(stride(from: -720, through: 840, by: 15)), id: \.self) { value in
                        Text(Self.zoneTitle(value)).tag(value)
                    }
                }
                .labelsHidden()
                .frame(width: 140)
            }
            Spacer(minLength: 0)
        }
        .monospacedDigit()
    }

    private func interval(_ title: String, value: Binding<Int>) -> some View {
        HStack(spacing: 5) {
            Text(title)
            TextField(title, value: value, format: .number.grouping(.never))
                .multilineTextAlignment(.trailing)
                .frame(width: 60)
                .accessibilityLabel("\(title)多少分钟")
            Text("分钟")
            Stepper(title, value: value, in: 0...1440, step: 5)
                .labelsHidden()
        }
    }

    private func card(_ label: String, asset: AssetSummary) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(label).font(POTagsTheme.fontBodyStrong)
            HStack(spacing: 10) {
                Group {
                    if PrivacyGuardPresentation.requiresSensitiveBlur(for: asset) {
                        Image(systemName: "eye.slash").font(POTagsTheme.iconLarge)
                    } else {
                        AsyncThumbnailView(filePath: store.localFilePathMap[asset.id],
                                           mediaKind: asset.mediaKind, isOnline: asset.isOnline,
                                           maxPixelSize: 180)
                    }
                }
                .frame(width: 64, height: 64)
                .clipShape(RoundedRectangle(cornerRadius: 9))
                VStack(alignment: .leading, spacing: 4) {
                    Text(asset.displayCamera ?? "设备未知")
                    Text(asset.primaryFilename).foregroundStyle(.secondary)
                }
                .lineLimit(1)
                .truncationMode(.middle)
            }
            Text(POTagsFormatters.displayDate(asset.capturedAt))
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(POTagsTheme.surface(for: colorScheme), in: RoundedRectangle(cornerRadius: 14))
    }

    private func review(_ plan: ClockPreview) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("\(anchors[1].cameraModel ?? "校准设备") · \(Self.shift(plan.offsetMS))")
                    .font(POTagsTheme.fontBodyStrong)
                    .lineLimit(1)
                Spacer()
                Text("UTC · \(Self.instant(plan.startAt)) 至 \(Self.instant(plan.endAt))")
                    .monospacedDigit().foregroundStyle(.secondary)
            }
            HStack {
                Button(selected.count == plan.items.count ? "只选校准照片" : "全选") {
                    selected = selected.count == plan.items.count ? [plan.targetID] : Set(plan.items.map(\.id))
                    confirmedDevice = false
                }
                .disabled(plan.items.count == 1)
                Spacer()
                Text("UTC · 拍摄时间  →  校准后")
                    .foregroundStyle(.secondary)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(plan.items) { item in
                        HStack {
                            Toggle(item.name, isOn: Binding(
                                get: { selected.contains(item.id) },
                                set: { include in
                                    if include { selected.insert(item.id) } else { selected.remove(item.id) }
                                    confirmedDevice = false
                                }
                            ))
                            .toggleStyle(.checkbox)
                            .disabled(item.id == plan.targetID)
                            .lineLimit(1).truncationMode(.middle)
                            .help(item.name)
                            Spacer()
                            Text(Self.beforeInstant(item.correctedAt, offset: plan.offsetMS))
                            Image(systemName: "arrow.right").foregroundStyle(.secondary)
                            Text(Self.instant(item.correctedAt)).font(POTagsTheme.fontBodyMedium)
                        }
                        .monospacedDigit()
                        .help("原始记录：\(item.originalAt)")
                        .frame(minHeight: 26)
                    }
                }
            }
            if plan.confirmDevice {
                Toggle("未记录机身编号，已确认所选照片来自同目录的同一台设备", isOn: $confirmedDevice)
                    .toggleStyle(.checkbox)
            }
            if plan.confirmZone {
                Toggle("无时区的照片统一按 \(Self.zoneTitle(zone)) 换算，拍摄期间未换时区或夏令时", isOn: $confirmedZone)
                    .toggleStyle(.checkbox)
            }
        }
    }

    private var records: some View {
        Group {
            if history.isEmpty {
                ContentUnavailableView("暂无可撤销的对时", systemImage: "clock.arrow.circlepath")
            } else {
                List(history) { batch in
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(batch.model) · \(batch.count) 张").font(POTagsTheme.fontBodyStrong)
                            Text(POTagsFormatters.displayDate(batch.createdAt)).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(Self.shift(batch.offsetMS)).monospacedDigit()
                        Button("撤销…") { pendingUndo = batch }.buttonStyle(.bordered)
                    }
                    .padding(.vertical, 6)
                }
                .listStyle(.plain)
                .confirmationDialog("恢复 \(pendingUndo?.count ?? 0) 张照片原来的拍摄时间？",
                    isPresented: Binding(get: { pendingUndo != nil },
                                         set: { if !$0 { pendingUndo = nil } }),
                    titleVisibility: .visible, presenting: pendingUndo
                ) { batch in
                    Button("撤销对时") {
                        Task { await undo(batch) }
                    }
                    Button("取消", role: .cancel) {}
                }
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 12) {
            if busy { ProgressView().controlSize(.small) }
            if !showHistory {
                Label("只更新图库，不改原片", systemImage: "checkmark.shield")
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("关闭") { dismiss() }
                .buttonStyle(QuietSecondaryButtonStyle())
                .keyboardShortcut(.cancelAction)
            if !showHistory, let proposal {
                let preview = proposal.preview
                Button("返回") { self.proposal = nil; errorText = nil }
                    .buttonStyle(QuietSecondaryButtonStyle())
                Button("校准 \(selected.count) 张") { Task { await apply(proposal) } }
                    .buttonStyle(PrimaryActionButtonStyle())
                    .disabled((preview.confirmDevice && !confirmedDevice) || (preview.confirmZone && !confirmedZone))
            } else if !showHistory && anchors.count == 2 {
                Button("预览对时") { Task { await preview() } }
                    .buttonStyle(PrimaryActionButtonStyle())
                    .disabled(!(0...1440).contains(before) || !(0...1440).contains(after))
                    .help("向前、向后各最多 1440 分钟")
            }
        }
    }

    private func perform(_ operation: (ClockSession) async throws -> Void) async {
        guard !busy else { return }
        guard let session else { errorText = "当前资源库尚未连接本地服务"; return }
        busy = true
        errorText = nil
        defer { busy = false }
        do {
            try session.validate(store)
            try await operation(session)
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func preview() async {
        await perform { session in
            let request = try ClockRequest(
                libraryID: session.libraryID,
                reference: session.anchor(anchors[0], in: store),
                target: session.anchor(anchors[1], in: store),
                beforeMinutes: before, afterMinutes: after, utcOffsetMinutes: zone
            )
            let plan = try await session.client.clockPreview(request)
            try session.validate(store)
            selected = plan.confirmDevice ? [plan.targetID] : Set(plan.items.map(\.id))
            confirmedDevice = false
            confirmedZone = false
            proposal = Proposal(request: request, preview: plan)
        }
    }

    private func apply(_ plan: Proposal) async {
        await perform { session in
            let receipt = try await session.client.clockApply(
                plan.request, token: plan.preview.token, selectedIDs: selected,
                confirmDevice: confirmedDevice, confirmZone: confirmedZone
            )
            await store.finishClockEdit(session, message: "已校准 \(receipt.count) 张照片")
            dismiss()
        }
    }

    private func undo(_ batch: ClockHistory.Batch) async {
        await perform { session in
            let receipt = try await session.client.clockUndo(libraryID: session.libraryID, batchID: batch.id)
            await store.finishClockEdit(session, message: "已恢复 \(receipt.count) 张照片的拍摄时间")
            dismiss()
        }
    }

    private static func zoneTitle(_ minutes: Int) -> String {
        String(format: "UTC%@%02d:%02d", minutes < 0 ? "−" : "+", abs(minutes) / 60, abs(minutes) % 60)
    }

    private static func shift(_ milliseconds: Int) -> String {
        let seconds = milliseconds.magnitude / 1000
        let fraction = Int(milliseconds.magnitude % 1000)
        let suffix = fraction == 0 ? "" : String(format: ".%03d", fraction)
        return (milliseconds < 0 ? "提前 " : "推后 ") +
            String(format: "%02d:%02d:%02d", Int(seconds / 3600), Int(seconds / 60 % 60), Int(seconds % 60)) + suffix
    }

    private static func instant(_ iso: String) -> String {
        iso.replacingOccurrences(of: "T", with: " ")
            .replacingOccurrences(of: ".000Z", with: "").replacingOccurrences(of: "Z", with: "")
    }

    private static func beforeInstant(_ corrected: String, offset: Int) -> String {
        guard let date = CatalogTime.instant(corrected) else { return "—" }
        let before = date.addingTimeInterval(-Double(offset) / 1000)
        return instant(Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(before))
    }
}
