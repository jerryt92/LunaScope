import LunaTransportProtocol
import SwiftUI
import UIKit

/// 规格类配置的单项；由参数栏按需排入同一行。
enum ConsoleFormatControl: Hashable {
    case photoSize, photoRAW, videoSize, frameRate

    /// 当前模式可写入的规格项，所有模式统一以「画面尺寸」收纳比例与分辨率/画质。
    static func available(for camera: CameraController) -> [Self] {
        guard let mode = camera.shootingMode, let profile = camera.cameraProfile else { return [] }
        switch mode {
        case .photo:
            var items: [Self] = [.photoSize]
            if profile.rawPhoto { items.append(.photoRAW) }
            return items
        case .pano:
            return []
        default:
            let all = profile.video(for: mode)
            guard !all.isEmpty else { return [] }
            let current = camera.parameters?.format.flatMap { profile.videoFormat($0) }
            let ratios = unique(all.map(\.aspectLabel))
            let sameRatio = all.filter { $0.aspectLabel == (current?.aspectLabel ?? ratios.first) }
            let sizes = unique(sameRatio.map(VideoSize.init))
            let currentSize = current.map(VideoSize.init)
            let sameSize = sameRatio.filter { VideoSize($0) == (currentSize ?? sizes.first) }
            var items: [Self] = [.videoSize]
            if !sameSize.isEmpty { items.append(.frameRate) }
            return items
        }
    }

    private static func unique<Value: Hashable>(_ values: [Value]) -> [Value] {
        var seen: Set<Value> = []
        return values.filter { seen.insert($0).inserted }
    }

    private nonisolated struct VideoSize: Hashable {
        let width: Int
        let height: Int
        init(_ format: LunaVideoResolution) {
            width = format.width
            height = format.height
        }
    }
}

/// 呈现当前模式下相机能写入的完整比例、尺寸和帧率组合中的一项。
struct ConsoleFormatControls: View {
    let camera: CameraController
    let control: ConsoleFormatControl
    @State private var photoSizeSelection: PhotoSizeDraft?
    @State private var videoSizeSelection: VideoSizeDraft?

    var body: some View {
        switch control {
        case .photoSize: photoSizeControl
        case .photoRAW: photoRAWMenu
        case .videoSize: videoSizeControl
        case .frameRate: frameRateMenu
        }
    }

    /// 照片模式下的「画面尺寸」：原生双栏滚轮，滚动即实时预览，快速滑动不被外部刷新打断，完成或收起时以 UI 当前行为准写入。
    private var photoSizeControl: some View {
        let photos = camera.cameraProfile?.photoFormats ?? []
        let current = photos.first { $0.id == camera.parameters?.format }
        return Button {
            photoSizeSelection = PhotoSizeDraft(formats: photos, current: current)
        } label: {
            ConsoleMenuLabel(title: "console.format.frameSize",
                             value: current.map { "\(qualityLabel($0.quality)) · \($0.ratio)" })
        }
        .buttonStyle(.plain)
        .disabled(!camera.canEditShootingSettings || photos.isEmpty)
        .accessibilityIdentifier("console.format.frameSize")
        .sheet(item: $photoSizeSelection) { draft in
            PhotoSizeSheet(draft: draft, commit: camera.setFormat) { photoSizeSelection = nil }
                .equatable()
        }
        .onChange(of: camera.shootingMode) { photoSizeSelection = nil }
        .onChange(of: camera.connected) { if !camera.connected { photoSizeSelection = nil } }
    }

    /// 视频类模式下的「画面尺寸」：原生双栏滚轮（左分辨率、右比例），滚动即实时预览，快速滑动不被外部刷新打断；外面仅展示括号内的清晰度档位与比例。
    private var videoSizeControl: some View {
        let formats = videoFormats
        let current = currentVideo
        return Button {
            videoSizeSelection = VideoSizeDraft(formats: formats, current: current)
        } label: {
            ConsoleMenuLabel(title: "console.format.frameSize",
                             value: current.map { "\(Self.resolutionTierTag(width: $0.width, height: $0.height)) · \($0.aspectLabel)" })
        }
        .buttonStyle(.plain)
        .disabled(!camera.canEditShootingSettings || formats.isEmpty)
        .accessibilityIdentifier("console.format.frameSize")
        .sheet(item: $videoSizeSelection) { draft in
            VideoSizeSheet(draft: draft, commit: camera.setFormat) { videoSizeSelection = nil }
                .equatable()
        }
        .onChange(of: camera.shootingMode) { videoSizeSelection = nil }
        .onChange(of: camera.connected) { if !camera.connected { videoSizeSelection = nil } }
    }

    private var photoRAWMenu: some View {
        let raw = camera.parameters?.rawCapture
        let value = raw.map { $0 ? "JPG + RAW" : "JPG" }
        let unavailable = camera.readingPhotoFormat ? String(localized: "console.capture.working")
            : String(localized: "permissions.status.unknown")
        return ConsoleChoiceMenu(
            title: "console.format.photoFormat",
            value: value ?? unavailable,
            identifier: "console.format.raw",
            enabled: raw == nil ? camera.connected && !camera.readingPhotoFormat : camera.canEditShootingSettings,
            camera: camera,
            options: [
                .init(value: false, title: "JPG", selected: raw == false, enabled: raw != nil),
                .init(value: true, title: "JPG + RAW", selected: raw == true, enabled: raw != nil),
            ],
            extraAction: raw == nil ? .init(title: String(localized: "common.retry"), perform: camera.retryPhotoFormat) : nil,
            select: camera.setPhotoRAW
        )
        .equatable()
    }

    private var frameRateMenu: some View {
        let current = currentVideo
        let formats = currentAspectFormats
        let size = (current ?? formats.first).map(VideoSize.init)
        let options: [ConsoleChoiceMenu<UInt64>.Option] = formats.filter { VideoSize($0) == size }.map { choice in
            .init(value: choice.rawValue, title: frameRate(choice.framesPerSecond), selected: current?.rawValue == choice.rawValue)
        }
        return videoMenu(
            "console.format.frameRate", value: current.map { frameRate($0.framesPerSecond) },
            identifier: "console.format.frameRate", options: options
        )
    }

    private var currentAspectFormats: [LunaVideoResolution] {
        let all = videoFormats
        let ratio = (currentVideo ?? all.first)?.aspectLabel
        return all.filter { $0.aspectLabel == ratio }
    }

    private func videoMenu(
        _ title: LocalizedStringKey, value: String?, identifier: String, options: [ConsoleChoiceMenu<UInt64>.Option]
    ) -> some View {
        ConsoleChoiceMenu(title: title, value: value, identifier: identifier,
                          enabled: camera.canEditShootingSettings && !options.isEmpty,
                          camera: camera, options: options, select: camera.setFormat)
            .equatable()
    }

    private var videoFormats: [LunaVideoResolution] {
        guard let mode = camera.shootingMode, let profile = camera.cameraProfile else { return [] }
        return profile.video(for: mode)
    }

    private var currentVideo: LunaVideoResolution? {
        camera.parameters?.format.flatMap { camera.cameraProfile?.videoFormat($0) }
    }

    fileprivate nonisolated static func resolutionTierTag(width: Int, height: Int) -> String {
        let longEdge = max(width, height)
        let shortEdge = min(width, height)
        switch longEdge {
        case 7680...: return "8K"
        case 6000...: return "6K"
        case 5000...: return "5K"
        case 3840...: return "4K"
        case 3000...: return "3K"
        case 2688...: return "2.7K"
        case 2560...: return "1440P"
        case 1920...: return "1080P"
        case 1280...: return "720P"
        default: return "\(shortEdge)P"
        }
    }

    fileprivate nonisolated static func resolutionLabel(width: Int, height: Int) -> String {
        "\(width)×\(height) (\(resolutionTierTag(width: width, height: height)))"
    }

    private func frameRate(_ rate: Double) -> String {
        let value = rate.formatted(.number.precision(.fractionLength(0...2)))
        return String(localized: "console.format.fps \(value)")
    }

    private func qualityLabel(_ quality: ConsoleCaptureFormats.Photo.Quality) -> String {
        Self.qualityLabel(quality)
    }

    fileprivate nonisolated static func qualityLabel(_ quality: ConsoleCaptureFormats.Photo.Quality) -> String {
        switch quality {
        case .standard: String(localized: "console.format.standardPhoto")
        case .ultra: String(localized: "console.format.ultraPhoto")
        }
    }

    fileprivate nonisolated struct VideoSize: Hashable {
        let width: Int
        let height: Int

        init(width: Int, height: Int) {
            self.width = width
            self.height = height
        }

        init(_ format: LunaVideoResolution) {
            width = format.width
            height = format.height
        }
    }
}

/// 打开视频画面尺寸面板时冻结可选规格，避免相机回读触发重绘打断滚轮。
/// 左栏为当前比例下的具体像素分辨率并括号标注 K/P（如 3840×2160 (4K)、1920×1080 (1080P)），右栏为画面比例。
private struct VideoSizeDraft: Identifiable {
    let id = UUID()
    let formats: [LunaVideoResolution]
    let current: LunaVideoResolution?
    let ratios: [String]
    let sizesByRatio: [[ConsoleFormatControls.VideoSize]]
    let sizeLabelsByRatio: [[String]]
    let initialSizeRow: Int
    let initialRatioRow: Int

    init(formats: [LunaVideoResolution], current: LunaVideoResolution?) {
        self.formats = formats
        self.current = current
        var seenRatios: Set<String> = []
        let ratioList = formats.compactMap { format in
            seenRatios.insert(format.aspectLabel).inserted ? format.aspectLabel : nil
        }
        self.ratios = ratioList
        let groupedSizes: [[ConsoleFormatControls.VideoSize]] = ratioList.map { ratio in
            var seenSizes: Set<ConsoleFormatControls.VideoSize> = []
            return formats
                .filter { $0.aspectLabel == ratio }
                .map(ConsoleFormatControls.VideoSize.init)
                .filter { seenSizes.insert($0).inserted }
                .sorted { lhs, rhs in
                    let lhsLong = max(lhs.width, lhs.height)
                    let rhsLong = max(rhs.width, rhs.height)
                    if lhsLong != rhsLong { return lhsLong > rhsLong }
                    return lhs.width * lhs.height > rhs.width * rhs.height
                }
        }
        self.sizesByRatio = groupedSizes
        self.sizeLabelsByRatio = groupedSizes.map { list in
            list.map { ConsoleFormatControls.resolutionLabel(width: $0.width, height: $0.height) }
        }
        let initial = current ?? formats.first
        let rIndex = initial.flatMap { ratioList.firstIndex(of: $0.aspectLabel) } ?? 0
        self.initialRatioRow = rIndex
        if let initial, groupedSizes.indices.contains(rIndex),
           let sIndex = groupedSizes[rIndex].firstIndex(of: ConsoleFormatControls.VideoSize(initial)) {
            self.initialSizeRow = sIndex
        } else {
            self.initialSizeRow = 0
        }
    }

    func resolve(sizeRow: Int, ratioRow: Int) -> LunaVideoResolution? {
        guard ratios.indices.contains(ratioRow) else { return nil }
        let ratio = ratios[ratioRow]
        let sameRatio = formats.filter { $0.aspectLabel == ratio }
        let sizes = sizesByRatio[ratioRow]
        let candidates: [LunaVideoResolution]
        if sizes.indices.contains(sizeRow) {
            let size = sizes[sizeRow]
            let exact = sameRatio.filter { ConsoleFormatControls.VideoSize($0) == size }
            candidates = exact.isEmpty ? sameRatio : exact
        } else {
            candidates = sameRatio
        }
        return ConsoleCaptureFormats.closestVideo(candidates, to: current)
    }

    func preferredSizeRow(fromRatioRow oldRatio: Int, oldSizeRow: Int, toRatioRow newRatio: Int) -> Int {
        guard sizesByRatio.indices.contains(newRatio) else { return 0 }
        let newSizes = sizesByRatio[newRatio]
        guard !newSizes.isEmpty else { return 0 }
        let oldSizes = sizesByRatio.indices.contains(oldRatio) ? sizesByRatio[oldRatio] : []
        guard oldSizes.indices.contains(oldSizeRow) else { return 0 }
        let kept = oldSizes[oldSizeRow]
        let keptLong = max(kept.width, kept.height)
        let keptArea = kept.width * kept.height
        return newSizes.indices.min { lhsIndex, rhsIndex in
            let lhs = newSizes[lhsIndex]
            let rhs = newSizes[rhsIndex]
            let lhsLongDiff = abs(max(lhs.width, lhs.height) - keptLong)
            let rhsLongDiff = abs(max(rhs.width, rhs.height) - keptLong)
            if lhsLongDiff != rhsLongDiff { return lhsLongDiff < rhsLongDiff }
            return abs(lhs.width * lhs.height - keptArea) < abs(rhs.width * rhs.height - keptArea)
        } ?? 0
    }
}

/// 记录尺寸面板的实时预览与收起提交状态，不触发 SwiftUI 重绘，避免打断滚轮。
private final class SizeSheetSession {
    var didApplyLive = false
    var cancelled = false
    var didCommitFinal = false
}

/// 视频画面尺寸双栏：左栏分辨率（像素 + 括号 K/P），右栏画面比例。
/// 滚轮完全由原生 UIPickerView 持有，绝不被 SwiftUI 状态回写或打断；滚动停稳即实时下发预览，完成或下滑收起时以 UI 当前停留行为准写入。
private struct VideoSizeSheet: View, Equatable {
    private static let leftWidthFraction: CGFloat = 0.68

    let draft: VideoSizeDraft
    let commit: (UInt64) -> Void
    let dismiss: () -> Void
    @State private var picker = DualWheelPicker.Controller()
    @State private var session = SizeSheetSession()

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.draft.id == rhs.draft.id
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 4) {
                GeometryReader { proxy in
                    let leftWidth = proxy.size.width * Self.leftWidthFraction
                    HStack(spacing: 0) {
                        Text("console.format.resolution")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: leftWidth)
                        Text("console.format.ratio")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: proxy.size.width - leftWidth)
                    }
                }
                .frame(height: 18)
                .padding(.top, 4)

                DualWheelPicker(
                    controller: picker,
                    mode: .rightDrivesLeft(
                        rightItems: draft.ratios,
                        leftItems: { ratioRow in
                            draft.sizeLabelsByRatio.indices.contains(ratioRow) ? draft.sizeLabelsByRatio[ratioRow] : []
                        },
                        preferredLeftRow: { oldRight, oldLeft, newRight in
                            draft.preferredSizeRow(fromRatioRow: oldRight, oldSizeRow: oldLeft, toRatioRow: newRight)
                        }
                    ),
                    initialLeftRow: draft.initialSizeRow,
                    initialRightRow: draft.initialRatioRow,
                    leftWidthFraction: Self.leftWidthFraction,
                    onSelect: applyLive(sizeRow:ratioRow:)
                )
                .frame(maxWidth: .infinity)
                .frame(height: 216)
            }
            .padding(.horizontal, 8)
            .navigationTitle("console.format.frameSize")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("common.cancel") {
                        session.cancelled = true
                        if session.didApplyLive, let original = draft.current?.rawValue {
                            commit(original)
                        }
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("common.done") {
                        commitFinalIfNeeded()
                        dismiss()
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
        .presentationDetents([.height(310)])
        .presentationDragIndicator(.visible)
        .presentationContentInteraction(.scrolls)
        .tint(Palette.accent)
        .onDisappear {
            if !session.cancelled { commitFinalIfNeeded() }
        }
    }

    private func applyLive(sizeRow: Int, ratioRow: Int) {
        guard !session.cancelled,
              let choice = draft.resolve(sizeRow: sizeRow, ratioRow: ratioRow) else { return }
        session.didApplyLive = true
        commit(choice.rawValue)
    }

    private func commitFinalIfNeeded() {
        guard !session.didCommitFinal else { return }
        session.didCommitFinal = true
        let (sizeRow, ratioRow) = picker.currentSelection() ?? (draft.initialSizeRow, draft.initialRatioRow)
        guard let choice = draft.resolve(sizeRow: sizeRow, ratioRow: ratioRow) else { return }
        guard session.didApplyLive || choice.rawValue != draft.current?.rawValue else { return }
        commit(choice.rawValue)
    }
}

/// 打开照片画面尺寸面板时冻结可选规格，避免相机回读触发重绘打断滚轮。
private struct PhotoSizeDraft: Identifiable {
    let id = UUID()
    let formats: [ConsoleCaptureFormats.Photo]
    let current: ConsoleCaptureFormats.Photo?
    let qualities: [ConsoleCaptureFormats.Photo.Quality]
    let ratiosByQuality: [[String]]
    let initialQualityRow: Int
    let initialRatioRow: Int

    init(formats: [ConsoleCaptureFormats.Photo], current: ConsoleCaptureFormats.Photo?) {
        self.formats = formats
        self.current = current
        let qualityList = ConsoleCaptureFormats.Photo.Quality.allCases.filter { quality in
            formats.contains { $0.quality == quality }
        }
        self.qualities = qualityList
        let grouped: [[String]] = qualityList.map { quality in
            var seen: Set<String> = []
            return formats.filter { $0.quality == quality }.compactMap { format in
                seen.insert(format.ratio).inserted ? format.ratio : nil
            }
        }
        self.ratiosByQuality = grouped
        let initial = current ?? formats.first
        let qIndex = initial.flatMap { format in qualityList.firstIndex(of: format.quality) } ?? 0
        self.initialQualityRow = qIndex
        if let initial, grouped.indices.contains(qIndex),
           let rIndex = grouped[qIndex].firstIndex(of: initial.ratio) {
            self.initialRatioRow = rIndex
        } else {
            self.initialRatioRow = 0
        }
    }

    func resolve(qualityRow: Int, ratioRow: Int) -> ConsoleCaptureFormats.Photo? {
        guard qualities.indices.contains(qualityRow) else { return nil }
        let quality = qualities[qualityRow]
        let ratios = ratiosByQuality[qualityRow]
        if ratios.indices.contains(ratioRow) {
            let ratio = ratios[ratioRow]
            if let exact = formats.first(where: { $0.quality == quality && $0.ratio == ratio }) {
                return exact
            }
        }
        return formats.first { $0.quality == quality }
    }

    func preferredRatioRow(fromQualityRow oldQuality: Int, oldRatioRow: Int, toQualityRow newQuality: Int) -> Int {
        guard ratiosByQuality.indices.contains(newQuality) else { return 0 }
        let oldRatios = ratiosByQuality.indices.contains(oldQuality) ? ratiosByQuality[oldQuality] : []
        let kept = oldRatios.indices.contains(oldRatioRow) ? oldRatios[oldRatioRow] : nil
        if let kept, let index = ratiosByQuality[newQuality].firstIndex(of: kept) {
            return index
        }
        return 0
    }
}

/// 照片画面尺寸双栏：左栏标准/超清，右栏比例。
/// 滚轮完全由原生 UIPickerView 持有，绝不被 SwiftUI 状态回写或打断；滚动停稳即实时下发预览，完成或下滑收起时以 UI 当前停留行为准写入。
private struct PhotoSizeSheet: View, Equatable {
    let draft: PhotoSizeDraft
    let commit: (UInt64) -> Void
    let dismiss: () -> Void
    @State private var picker = DualWheelPicker.Controller()
    @State private var session = SizeSheetSession()

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.draft.id == rhs.draft.id
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 4) {
                HStack(spacing: 0) {
                    Text("console.format.quality")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                    Text("console.format.ratio")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                }
                .padding(.top, 4)

                DualWheelPicker(
                    controller: picker,
                    mode: .leftDrivesRight(
                        leftItems: draft.qualities.map(ConsoleFormatControls.qualityLabel),
                        rightItems: { row in
                            draft.ratiosByQuality.indices.contains(row) ? draft.ratiosByQuality[row] : []
                        },
                        preferredRightRow: { oldLeft, oldRight, newLeft in
                            draft.preferredRatioRow(fromQualityRow: oldLeft, oldRatioRow: oldRight, toQualityRow: newLeft)
                        }
                    ),
                    initialLeftRow: draft.initialQualityRow,
                    initialRightRow: draft.initialRatioRow,
                    onSelect: applyLive(qualityRow:ratioRow:)
                )
                .frame(maxWidth: .infinity)
                .frame(height: 216)
            }
            .padding(.horizontal, 8)
            .navigationTitle("console.format.frameSize")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("common.cancel") {
                        session.cancelled = true
                        if session.didApplyLive, let original = draft.current?.id {
                            commit(original)
                        }
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("common.done") {
                        commitFinalIfNeeded()
                        dismiss()
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
        .presentationDetents([.height(310)])
        .presentationDragIndicator(.visible)
        .presentationContentInteraction(.scrolls)
        .tint(Palette.accent)
        .onDisappear {
            if !session.cancelled { commitFinalIfNeeded() }
        }
    }

    private func applyLive(qualityRow: Int, ratioRow: Int) {
        guard !session.cancelled,
              let choice = draft.resolve(qualityRow: qualityRow, ratioRow: ratioRow) else { return }
        session.didApplyLive = true
        commit(choice.id)
    }

    private func commitFinalIfNeeded() {
        guard !session.didCommitFinal else { return }
        session.didCommitFinal = true
        let (qualityRow, ratioRow) = picker.currentSelection() ?? (draft.initialQualityRow, draft.initialRatioRow)
        guard let choice = draft.resolve(qualityRow: qualityRow, ratioRow: ratioRow) else { return }
        guard session.didApplyLive || choice.id != draft.current?.id else { return }
        commit(choice.id)
    }
}

/// 原生双栏 UIPickerView：初始化后不再接受 SwiftUI 状态回写，彻底避免外部刷新或手势惯性被撤回。
private struct DualWheelPicker: UIViewRepresentable {
    enum DependencyMode {
        case leftDrivesRight(
            leftItems: [String],
            rightItems: (Int) -> [String],
            preferredRightRow: (_ oldLeft: Int, _ oldRight: Int, _ newLeft: Int) -> Int
        )
        case rightDrivesLeft(
            rightItems: [String],
            leftItems: (Int) -> [String],
            preferredLeftRow: (_ oldRight: Int, _ oldLeft: Int, _ newRight: Int) -> Int
        )
    }

    final class Controller {
        fileprivate var readSelection: (() -> (Int, Int))?
        fileprivate var lastKnownSelection: (Int, Int)?

        func currentSelection() -> (Int, Int)? {
            if let live = readSelection?() {
                lastKnownSelection = live
                return live
            }
            return lastKnownSelection
        }
    }

    let controller: Controller
    let mode: DependencyMode
    let initialLeftRow: Int
    let initialRightRow: Int
    var leftWidthFraction: CGFloat = 0.5
    let onSelect: (_ leftRow: Int, _ rightRow: Int) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            controller: controller,
            mode: mode,
            initialLeftRow: initialLeftRow,
            initialRightRow: initialRightRow,
            leftWidthFraction: leftWidthFraction,
            onSelect: onSelect
        )
    }

    func makeUIView(context: Context) -> UIPickerView {
        let picker = UIPickerView()
        picker.dataSource = context.coordinator
        picker.delegate = context.coordinator
        picker.overrideUserInterfaceStyle = .dark
        let left = context.coordinator.leftRow
        let right = context.coordinator.rightRow
        picker.selectRow(left, inComponent: 0, animated: false)
        picker.selectRow(right, inComponent: 1, animated: false)
        controller.lastKnownSelection = (left, right)
        controller.readSelection = { [weak picker, weak coordinator = context.coordinator] in
            guard let picker, let coordinator else {
                return controller.lastKnownSelection ?? (left, right)
            }
            return coordinator.snapshotSelection(from: picker)
        }
        return picker
    }

    func updateUIView(_ uiView: UIPickerView, context: Context) {
        // 一切以 UIPickerView 当前停留行为准，禁止外部重绘回写选中行。
    }

    static func dismantleUIView(_ uiView: UIPickerView, coordinator: Coordinator) {
        coordinator.controller.lastKnownSelection = coordinator.snapshotSelection(from: uiView)
        coordinator.controller.readSelection = nil
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIPickerView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? uiView.intrinsicContentSize.width,
               height: proposal.height ?? 216)
    }

    final class Coordinator: NSObject, UIPickerViewDataSource, UIPickerViewDelegate {
        let controller: Controller
        let mode: DependencyMode
        let leftWidthFraction: CGFloat
        let onSelect: (_ leftRow: Int, _ rightRow: Int) -> Void
        var leftRow: Int
        var rightRow: Int
        var currentLeftItems: [String]
        var currentRightItems: [String]

        init(
            controller: Controller,
            mode: DependencyMode,
            initialLeftRow: Int,
            initialRightRow: Int,
            leftWidthFraction: CGFloat,
            onSelect: @escaping (_ leftRow: Int, _ rightRow: Int) -> Void
        ) {
            self.controller = controller
            self.mode = mode
            self.leftWidthFraction = leftWidthFraction
            self.onSelect = onSelect
            switch mode {
            case let .leftDrivesRight(leftItems, rightItems, _):
                let clampedL = leftItems.isEmpty ? 0 : min(max(0, initialLeftRow), leftItems.count - 1)
                let rightList = rightItems(clampedL)
                let clampedR = rightList.isEmpty ? 0 : min(max(0, initialRightRow), rightList.count - 1)
                self.currentLeftItems = leftItems
                self.currentRightItems = rightList
                self.leftRow = clampedL
                self.rightRow = clampedR
            case let .rightDrivesLeft(rightItems, leftItems, _):
                let clampedR = rightItems.isEmpty ? 0 : min(max(0, initialRightRow), rightItems.count - 1)
                let leftList = leftItems(clampedR)
                let clampedL = leftList.isEmpty ? 0 : min(max(0, initialLeftRow), leftList.count - 1)
                self.currentLeftItems = leftList
                self.currentRightItems = rightItems
                self.leftRow = clampedL
                self.rightRow = clampedR
            }
        }

        func snapshotSelection(from picker: UIPickerView) -> (Int, Int) {
            switch mode {
            case .leftDrivesRight:
                let currentLeft = clampedLeft(picker.selectedRow(inComponent: 0))
                if currentLeft != leftRow {
                    let syncedRight = syncRightColumn(on: picker, forLeft: currentLeft, animated: false)
                    controller.lastKnownSelection = (currentLeft, syncedRight)
                    return (currentLeft, syncedRight)
                }
                let currentRight = clampedRight(picker.selectedRow(inComponent: 1))
                rightRow = currentRight
                controller.lastKnownSelection = (currentLeft, currentRight)
                return (currentLeft, currentRight)
            case .rightDrivesLeft:
                let currentRight = clampedRight(picker.selectedRow(inComponent: 1))
                if currentRight != rightRow {
                    let syncedLeft = syncLeftColumn(on: picker, forRight: currentRight, animated: false)
                    controller.lastKnownSelection = (syncedLeft, currentRight)
                    return (syncedLeft, currentRight)
                }
                let currentLeft = clampedLeft(picker.selectedRow(inComponent: 0))
                leftRow = currentLeft
                controller.lastKnownSelection = (currentLeft, currentRight)
                return (currentLeft, currentRight)
            }
        }

        func clampedLeft(_ row: Int) -> Int {
            guard !currentLeftItems.isEmpty else { return 0 }
            return min(max(0, row), currentLeftItems.count - 1)
        }

        func clampedRight(_ row: Int) -> Int {
            guard !currentRightItems.isEmpty else { return 0 }
            return min(max(0, row), currentRightItems.count - 1)
        }

        @discardableResult
        func syncRightColumn(on picker: UIPickerView, forLeft nextLeft: Int, animated: Bool) -> Int {
            guard case let .leftDrivesRight(_, rightItemsProvider, preferredRightRow) = mode else { return rightRow }
            let oldLeft = leftRow
            let oldRight = clampedRight(picker.selectedRow(inComponent: 1))
            leftRow = nextLeft
            currentRightItems = rightItemsProvider(nextLeft)
            let nextRight = clampedRight(preferredRightRow(oldLeft, oldRight, nextLeft))
            rightRow = nextRight
            picker.reloadComponent(1)
            picker.selectRow(nextRight, inComponent: 1, animated: animated)
            return nextRight
        }

        @discardableResult
        func syncLeftColumn(on picker: UIPickerView, forRight nextRight: Int, animated: Bool) -> Int {
            guard case let .rightDrivesLeft(_, leftItemsProvider, preferredLeftRow) = mode else { return leftRow }
            let oldRight = rightRow
            let oldLeft = clampedLeft(picker.selectedRow(inComponent: 0))
            rightRow = nextRight
            currentLeftItems = leftItemsProvider(nextRight)
            let nextLeft = clampedLeft(preferredLeftRow(oldRight, oldLeft, nextRight))
            leftRow = nextLeft
            picker.reloadComponent(0)
            picker.selectRow(nextLeft, inComponent: 0, animated: animated)
            return nextLeft
        }

        func numberOfComponents(in pickerView: UIPickerView) -> Int { 2 }

        func pickerView(_ pickerView: UIPickerView, numberOfRowsInComponent component: Int) -> Int {
            component == 0 ? currentLeftItems.count : currentRightItems.count
        }

        func pickerView(_ pickerView: UIPickerView, widthForComponent component: Int) -> CGFloat {
            let available = max(pickerView.bounds.width - 28, 220)
            let left = floor(available * leftWidthFraction)
            return component == 0 ? left : max(available - left, 72)
        }

        func pickerView(_ pickerView: UIPickerView, viewForRow row: Int, forComponent component: Int,
                        reusing view: UIView?) -> UIView {
            let label = (view as? UILabel) ?? UILabel()
            label.textAlignment = .center
            label.font = .monospacedDigitSystemFont(ofSize: 18, weight: .regular)
            label.textColor = .white
            label.adjustsFontSizeToFitWidth = true
            label.minimumScaleFactor = 0.75
            if component == 0, currentLeftItems.indices.contains(row) {
                label.text = currentLeftItems[row]
            } else if component == 1, currentRightItems.indices.contains(row) {
                label.text = currentRightItems[row]
            } else {
                label.text = nil
            }
            return label
        }

        func pickerView(_ pickerView: UIPickerView, rowHeightForComponent component: Int) -> CGFloat { 36 }

        func pickerView(_ pickerView: UIPickerView, didSelectRow row: Int, inComponent component: Int) {
            switch mode {
            case .leftDrivesRight:
                if component == 0 {
                    let nextLeft = clampedLeft(row)
                    if nextLeft != leftRow {
                        syncRightColumn(on: pickerView, forLeft: nextLeft, animated: true)
                    }
                } else {
                    rightRow = clampedRight(row)
                }
            case .rightDrivesLeft:
                if component == 1 {
                    let nextRight = clampedRight(row)
                    if nextRight != rightRow {
                        syncLeftColumn(on: pickerView, forRight: nextRight, animated: true)
                    }
                } else {
                    leftRow = clampedLeft(row)
                }
            }
            controller.lastKnownSelection = (leftRow, rightRow)
            onSelect(leftRow, rightRow)
        }
    }
}
