import LunaTransportApple
import SwiftUI

struct CameraAlbumView: View {
    @State private var model: CameraAlbumModel
    let isActive: Bool
    let openConnection: () -> Void

    @AppStorage("photo.grid.columnCount") private var columnCount = 5
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var preview: CameraAlbumPreviewSession?
    @State private var returnTarget: (id: String, storageRevision: Int)?
    @State private var returnRequest = 0
    @State private var videoMuted = true
    @State private var confirmsDelete = false

    init(camera: CameraController, isActive: Bool, openConnection: @escaping () -> Void) {
        _model = State(initialValue: CameraAlbumModel(camera: camera))
        self.isActive = isActive
        self.openConnection = openConnection
    }

    private struct Context: Equatable {
        let cameraID: UUID?
        let connected: Bool
        let active: Bool
    }

    private var context: Context {
        .init(cameraID: model.camera.selectedCamera?.id, connected: model.camera.connected, active: isActive)
    }

    private var floatingSize: CGFloat { verticalSizeClass == .compact ? 44 : 52 }
    private var showsFloatingControls: Bool {
        model.isSelecting || model.deleting || model.transferring || model.notice != nil
    }
    private var gridInset: CGFloat {
        guard showsFloatingControls else { return 16 }
        return floatingSize + (verticalSizeClass == .compact ? 38 : 34)
    }

    var body: some View {
        Group {
            if isActive {
                if context.connected || model.hasSnapshot {
                    album
                } else {
                    ContentUnavailableView {
                        Label("console.state.idle", systemImage: "camera.badge.ellipsis")
                    } actions: {
                        Button("feature.connection.title", action: openConnection)
                            .buttonStyle(.borderedProminent)
                            .accessibilityIdentifier("album.connection.open")
                    }
                }
            }
        }
        .toolbar {
            if isActive && (context.connected || model.hasSnapshot) {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("feature.connection.title", systemImage: "antenna.radiowaves.left.and.right", action: openConnection)
                        .labelStyle(.iconOnly)
                        .accessibilityIdentifier("album.connection.open")
                }
            }
        }
        .onChange(of: context, initial: true) { old, new in
            model.updateContext(cameraID: new.cameraID, connected: new.connected, active: new.active)
            if old.cameraID != new.cameraID || !new.active { preview = nil }
        }
        .fullScreenCover(item: $preview) { session in
            CameraAlbumPreview(model: model, session: session, videoMuted: $videoMuted) { id in
                returnTarget = (id, model.storageRevision)
                returnRequest &+= 1
                preview = nil
            }
        }
        .alert("album.delete.confirmTitle", isPresented: $confirmsDelete) {
            Button("album.delete", role: .destructive, action: model.deleteSelected)
            Button("common.cancel", role: .cancel) {}
        } message: {
            Text("album.delete.confirmMessage \(String(model.selection.count))")
        }
    }

    private var album: some View {
        VStack(spacing: 0) {
            toolbar
            ZStack(alignment: .bottom) {
                content
                if showsFloatingControls {
                    VStack(spacing: 10) {
                        if model.deleting {
                            Text("album.deleting.media")
                                .font(.footnote.weight(.semibold))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .adaptiveGlass(in: Capsule())
                                .accessibilityIdentifier("album.deleting.media")
                        }
                        if model.transferring {
                            Text(model.transferProgressText)
                                .lineLimit(2)
                                .multilineTextAlignment(.center)
                                .font(.footnote.weight(.semibold))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .adaptiveGlass(in: Capsule())
                                .accessibilityIdentifier("album.saving.media")
                        }
                        if let notice = model.notice { feedback(notice) }
                        if model.isSelecting || model.deleting || model.transferring {
                            HStack(spacing: 16) {
                                saveButton
                                deleteButton
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 18)
                }
            }
        }
        .background(Color(uiColor: .systemBackground).ignoresSafeArea())
    }

    private var toolbar: some View {
        HStack(spacing: 12) {
            Picker("album.storage", selection: Binding(get: { model.storage }, set: model.selectStorage)) {
                ForEach(CameraAlbumStorage.allCases) { storage in
                    Text(storage.title).tag(storage)
                }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 174)
            .disabled(model.deleting || model.transferring || (model.loading && !model.hasSnapshot) || !model.opened || !model.sdAvailable)
            .accessibilityIdentifier("album.storage")

            Spacer(minLength: 0)

            VStack(alignment: .trailing, spacing: 2) {
                Text("album.count \(String(model.itemCount))")
                if model.isSelecting {
                    Text("album.selected \(String(model.selectionPreviewCount ?? model.selection.count))")
                        .accessibilityIdentifier("album.selection.count")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .monospacedDigit()
            .fixedSize()

            HStack(spacing: 12) {
                if model.isSelecting {
                    Button(model.isAllSelected ? "album.deselectAll" : "album.selectAll") {
                        model.toggleGroup(model.selectableIdentifiers)
                    }
                    .disabled(model.selectableIdentifiers.isEmpty || model.deleting || model.transferring)
                    .accessibilityIdentifier("album.selectAll")
                }

                Button(model.isSelecting ? "album.cancelSelection" : "album.select", action: model.toggleSelectionMode)
                    .disabled(model.deleting || model.transferring || (!model.isSelecting && model.selectableIdentifiers.isEmpty))
                    .accessibilityIdentifier("album.selection.mode")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.blue)
            .fixedSize()
        }
        .frame(minHeight: 52)
        .padding(.horizontal, 16)
        .overlay(alignment: .bottomLeading) {
            if !model.sdAvailable {
                Text("album.storage.noSD")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 16)
            }
        }
    }

    @ViewBuilder private var content: some View {
        if !model.sections.isEmpty {
            let cameraID = model.cameraID
            let storage = model.storage
            CameraAlbumGrid(
                sections: model.sections,
                selected: model.selection,
                selectionMode: model.isSelecting,
                isInteractionLocked: model.deleting || model.transferring || preview != nil,
                isScrollLocked: model.deleting || preview != nil,
                dataVersion: model.dataVersion,
                gridColumnCount: min(max(columnCount, 3), 8),
                bottomContentInset: gridInset,
                scrollRequest: model.storageRevision,
                scrollToAssetIdentifier: returnTarget?.storageRevision == model.storageRevision ? returnTarget?.id : nil,
                scrollToAssetRequest: returnRequest,
                onCommitSelection: model.commitSelection,
                onPreviewSelectionCount: model.previewSelectionCount,
                onColumnCountChange: { columnCount = $0 },
                onToggleDateGroup: model.toggleGroup,
                onPreview: { preview = model.previewSession(startingAt: $0) },
                thumbnailRevision: model.thumbnailRevision,
                loadThumbnail: { await model.thumbnail($0, cameraID: cameraID, storage: storage) },
                registerItemProgress: { model.onGridItemProgress = $0 },
                unregisterItemProgress: { model.onGridItemProgress = nil }
            )
            .id(model.storageRevision)
            .ignoresSafeArea(.container, edges: .bottom)
        } else if !model.hasSnapshot && (model.loading || model.notice == nil) {
            VStack(spacing: 10) {
                ProgressView()
                Text("album.loading").font(.footnote).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView {
                Label("album.empty", systemImage: "photo.on.rectangle.angled")
            } actions: {
                if model.notice?.isError == true {
                    Button("common.retry", action: model.retry)
                }
            }
            .frame(maxHeight: .infinity)
        }
    }

    private var saveButton: some View {
        Button(action: model.transferSelected) {
            Group {
                if model.transferring {
                    ProgressView()
                        .accessibilityLabel(Text(model.transferProgressText))
                } else {
                    Image(systemName: "square.and.arrow.down")
                        .font(verticalSizeClass == .compact ? .body.weight(.semibold) : .title2.weight(.semibold))
                }
            }
            .frame(width: floatingSize, height: floatingSize)
            .adaptiveGlass(in: Circle(), interactive: true)
        }
        .buttonStyle(.plain)
        .disabled(model.transferring || model.deleting || model.selection.isEmpty || !model.opened)
        .accessibilityLabel(Text("album.save"))
        .accessibilityIdentifier("album.save")
    }

    private var deleteButton: some View {
        Button {
            confirmsDelete = true
        } label: {
            Group {
                if model.deleting {
                    ProgressView().tint(.white)
                        .accessibilityLabel(Text("album.deleting.media"))
                } else {
                    Image(systemName: "trash")
                        .font(verticalSizeClass == .compact ? .body.weight(.semibold) : .title2.weight(.semibold))
                        .foregroundStyle(.white)
                }
            }
            .frame(width: floatingSize, height: floatingSize)
            .adaptiveGlass(in: Circle(), tint: .red, interactive: true)
        }
        .buttonStyle(.plain)
        .disabled(model.deleting || model.transferring || model.selection.isEmpty || !model.opened)
        .accessibilityLabel(Text("album.delete"))
        .accessibilityIdentifier("album.delete")
    }

    private func feedback(_ notice: CameraController.Notice) -> some View {
        VStack(spacing: 6) {
            Text(notice.text)
                .font(.footnote)
                .multilineTextAlignment(.center)
            if notice.isError && model.hasSnapshot {
                Button("common.retry", action: model.retry)
                    .font(.footnote)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .adaptiveGlass(in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}
