import Foundation
import Photos

/// 系统相册写入接口，隔离 Photos 框架以便测试。
@MainActor
protocol PhotoLibraryAccess {
    /// 确认照片图库允许添加媒体。
    func requestAddAccess() async -> Bool
    /// 把一个媒体文件存成独立的照片或视频。DNG 也单独成一项。
    func add(fileAt url: URL, filename: String, toAlbumNamed name: String) async throws
    /// 把静帧和配对视频存成一张实况照片。
    func addLivePhoto(
        stillAt stillURL: URL, stillFilename: String,
        videoAt videoURL: URL, videoFilename: String,
        toAlbumNamed name: String
    ) async throws
}

enum ConsolePhotoSaverError: LocalizedError {
    case invalidURI, downloadFailed, accessDenied, albumFailed

    var errorDescription: String? {
        switch self {
        case .invalidURI, .downloadFailed: String(localized: "console.error.albumDownload")
        case .accessDenied: String(localized: "console.error.albumDenied")
        case .albumFailed: String(localized: "console.error.albumSave")
        }
    }
}

/// 从相机按地址下载原片并写入系统照片 App。
/// 支持 JPEG、DNG（16-bit RAW）、实况照片与 MP4：先流式落盘，校验响应与魔数后再导入。
/// JPEG 与 DNG 各存一项；实况照片封装成系统实况。相机地址之外或损坏的文件一律拒绝。
@MainActor
final class ConsolePhotoSaver {
    static let albumName = "LunaScope"

    private let library: PhotoLibraryAccess
    private let downloader: CameraMediaDownload

    init(library: PhotoLibraryAccess? = nil,
         download: ((URL) async throws -> (URL, URLResponse))? = nil) {
        self.library = library ?? SystemPhotoLibrary()
        downloader = CameraMediaDownload(download: download)
    }

    /// 下载并保存一个相机文件。DNG 单独成一项；实况照片封装后再导入。
    /// 拒绝非相机地址、非受支持扩展名与内容不符的文件。
    func save(
        uri: String, host: String, livePhoto: Bool = false, expectedBytes: UInt64? = nil,
        progress: (@MainActor (Double) -> Void)? = nil
    ) async throws {
        let file = try await downloader.file(uri: uri, host: host, expectedBytes: expectedBytes, progress: progress)
        try Task.checkCancellation()
        guard await library.requestAddAccess() else { throw ConsolePhotoSaverError.accessDenied }
        try Task.checkCancellation()
        let filename = (uri as NSString).lastPathComponent
        // 临时文件要留到导入返回，否则 Photos 读到一半文件就被删掉。
        // 相册认的是文件路径上的名字，所以先改成相机原名再导入。
        let packaged = try await packagedLivePhoto(file, livePhoto: livePhoto)
        if let packaged {
            let stem = (filename as NSString).deletingPathExtension
            let videoFilename = stem.isEmpty ? "Live.mov" : "\(stem).mov"
            let still = try packaged.still.named(filename)
            let video = try packaged.video.named(videoFilename)
            do {
                try await library.addLivePhoto(
                    stillAt: still.url, stillFilename: still.url.lastPathComponent,
                    videoAt: video.url, videoFilename: video.url.lastPathComponent,
                    toAlbumNamed: Self.albumName)
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch ConsolePhotoSaverError.accessDenied {
                throw ConsolePhotoSaverError.accessDenied
            } catch {
                AppLog.error(error, context: "album.save.live")
            }
        }
        let named = try file.named(filename)
        do {
            try await library.add(fileAt: named.url, filename: named.url.lastPathComponent, toAlbumNamed: Self.albumName)
        } catch is CancellationError {
            throw CancellationError()
        } catch ConsolePhotoSaverError.accessDenied {
            throw ConsolePhotoSaverError.accessDenied
        } catch {
            AppLog.error(error, context: "album.save.photos")
            throw ConsolePhotoSaverError.albumFailed
        }
    }

    /// 实况封装失败时返回 nil，调用方改存静帧。取消仍然往外抛。
    private func packagedLivePhoto(_ file: CameraMediaFile, livePhoto: Bool) async throws -> CameraAlbumLivePhotoFiles? {
        guard livePhoto else { return nil }
        do {
            return try await CameraAlbumLivePhotoPackage.make(from: file)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            AppLog.error(error, context: "album.save.live")
            return nil
        }
    }
}

/// Owns a validated download for the lifetime of its decoder, player, or Photos import.
nonisolated final class CameraMediaFile: Sendable {
    let url: URL
    /// 为原名单独建的目录，文件删掉后一并清掉。
    private let removingDirectory: URL?

    init(url: URL, removingDirectory: URL? = nil) {
        self.url = url
        self.removingDirectory = removingDirectory
    }

    /// 移到以相机原名命名的临时文件。系统相册用路径里的文件名，不用随机名。
    func named(_ filename: String) throws -> CameraMediaFile {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LunaScope-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appendingPathComponent(Self.sanitizedFilename(filename))
        do {
            try FileManager.default.moveItem(at: url, to: destination)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
        return CameraMediaFile(url: destination, removingDirectory: directory)
    }

    private static func sanitizedFilename(_ filename: String) -> String {
        let base = (filename as NSString).lastPathComponent
        if base.isEmpty || base == "." || base == ".." { return "photo" }
        return base
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
        if let removingDirectory {
            try? FileManager.default.removeItem(at: removingDirectory)
        }
    }
}

@MainActor
final class CameraMediaDownload {
    private let mediaSession: URLSession
    private let progressDelegate: AlbumDownloadDelegate
    private let download: ((URL) async throws -> (URL, URLResponse))?

    init(download: ((URL) async throws -> (URL, URLResponse))? = nil) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 600
        let progressDelegate = AlbumDownloadDelegate()
        self.progressDelegate = progressDelegate
        mediaSession = URLSession(configuration: configuration, delegate: progressDelegate, delegateQueue: nil)
        self.download = download
    }

    /// `progress` 是这一份文件已收到的字节比例，约每 1% 回调一次。
    func file(
        uri: String, host: String, allowProxy: Bool = false, expectedBytes: UInt64? = nil,
        progress: (@MainActor (Double) -> Void)? = nil
    ) async throws -> CameraMediaFile {
        let originalExtension = (uri as NSString).pathExtension.lowercased()
        let ext = allowProxy && originalExtension == "lrv" ? "mp4" : originalExtension
        guard ["jpg", "jpeg", "dng", "mp4"].contains(ext),
              let url = Self.mediaURL(uri, host: host) else { throw ConsolePhotoSaverError.invalidURI }
        let knownBytes = expectedBytes.flatMap { $0 <= UInt64(Int64.max) ? Int64($0) : nil }
        let (downloaded, response) = try await fetch(url, knownBytes: knownBytes, progress: progress)
        defer { try? FileManager.default.removeItem(at: downloaded) }
        try Task.checkCancellation()
        try Self.validate(response: response, url: url, fileURL: downloaded, ext: ext)
        let staged = FileManager.default.temporaryDirectory
            .appendingPathComponent("LunaScope-\(UUID().uuidString).\(ext)")
        try FileManager.default.moveItem(at: downloaded, to: staged)
        progress?(1)
        return CameraMediaFile(url: staged)
    }

    private func fetch(
        _ url: URL, knownBytes: Int64?, progress: (@MainActor (Double) -> Void)?
    ) async throws -> (URL, URLResponse) {
        if let download { return try await download(url) }
        let callback = progress
        let report: @Sendable (Double) -> Void = { fraction in
            Task { @MainActor in callback?(fraction) }
        }
        let task = mediaSession.downloadTask(with: url)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                progressDelegate.track(
                    task, knownBytes: knownBytes, onProgress: progress == nil ? nil : report,
                    continuation: continuation)
            }
        } onCancel: {
            task.cancel()
        }
    }

    private static func validate(response: URLResponse, url: URL, fileURL: URL, ext: String) throws {
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.url?.host == url.host,
              let size = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0,
              http.expectedContentLength < 0 || http.expectedContentLength == Int64(size)
        else { throw ConsolePhotoSaverError.downloadFailed }
        guard let header = try? FileHandle(forReadingFrom: fileURL).read(upToCount: 12)
        else { throw ConsolePhotoSaverError.downloadFailed }
        let matches: Bool
        switch ext {
        case "jpg", "jpeg": matches = header.starts(with: [0xFF, 0xD8, 0xFF])
        case "dng": // TIFF 头，小端 II*\0 或大端 MM\0*
            matches = header.starts(with: [0x49, 0x49, 0x2A, 0x00]) || header.starts(with: [0x4D, 0x4D, 0x00, 0x2A])
        case "mp4": matches = header.count >= 8 && Array(header[4..<8]) == Array("ftyp".utf8)
        default: matches = false
        }
        guard matches else { throw ConsolePhotoSaverError.downloadFailed }
    }

    private static func mediaURL(_ uri: String, host: String) -> URL? {
        guard uri.hasPrefix("/"), !uri.hasPrefix("//") else { return nil }
        var components = URLComponents()
        components.scheme = "http"
        components.host = host
        components.path = uri
        return components.url
    }
}

@MainActor
struct SystemPhotoLibrary: PhotoLibraryAccess {
    func requestAddAccess() async -> Bool {
        var status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status == .notDetermined {
            status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        }
        return Self.canAddMedia(with: status)
    }

    func add(fileAt url: URL, filename: String, toAlbumNamed name: String) async throws {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard Self.canAddMedia(with: status) else {
            throw ConsolePhotoSaverError.accessDenied
        }
        try await Self.commitImport(fileAt: url, filename: filename, albumName: status == .authorized ? name : nil)
    }

    func addLivePhoto(
        stillAt stillURL: URL, stillFilename: String,
        videoAt videoURL: URL, videoFilename: String,
        toAlbumNamed name: String
    ) async throws {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard Self.canAddMedia(with: status) else {
            throw ConsolePhotoSaverError.accessDenied
        }
        try await Self.commitLivePhoto(
            stillAt: stillURL, stillFilename: stillFilename,
            videoAt: videoURL, videoFilename: videoFilename,
            albumName: status == .authorized ? name : nil)
    }

    private static func canAddMedia(with status: PHAuthorizationStatus) -> Bool {
        status == .authorized || status == .limited || PHPhotoLibrary.authorizationStatus(for: .addOnly) == .authorized
    }

    // PhotoKit 在自己的队列执行变更闭包，闭包须在无主执行器隔离的作用域内创建。
    /// JPEG、DNG、视频各自成为图库里的一项。
    private nonisolated static func commitImport(fileAt url: URL, filename: String, albumName: String?) async throws {
        let album = albumName.flatMap { existingAlbum(named: $0) }
        let resource: PHAssetResourceType = url.pathExtension.lowercased() == "mp4" ? .video : .photo
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            let options = PHAssetResourceCreationOptions()
            options.originalFilename = filename
            request.addResource(with: resource, fileURL: url, options: options)
            place(request, in: albumName, existing: album)
        }
    }

    /// 静帧加配对视频，系统相册按一张实况照片导入。
    private nonisolated static func commitLivePhoto(
        stillAt stillURL: URL, stillFilename: String,
        videoAt videoURL: URL, videoFilename: String,
        albumName: String?
    ) async throws {
        let album = albumName.flatMap { existingAlbum(named: $0) }
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            let stillOptions = PHAssetResourceCreationOptions()
            stillOptions.originalFilename = stillFilename
            request.addResource(with: .photo, fileURL: stillURL, options: stillOptions)
            let videoOptions = PHAssetResourceCreationOptions()
            videoOptions.originalFilename = videoFilename
            request.addResource(with: .pairedVideo, fileURL: videoURL, options: videoOptions)
            place(request, in: albumName, existing: album)
        }
    }

    /// 把新建的照片放进 LunaScope 相册；还没有这个相册时创建。
    private nonisolated static func place(
        _ request: PHAssetCreationRequest, in albumName: String?, existing album: PHAssetCollection?
    ) {
        guard let albumName, let placeholder = request.placeholderForCreatedAsset else { return }
        if let album {
            PHAssetCollectionChangeRequest(for: album)?.addAssets([placeholder] as NSArray)
        } else {
            PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: albumName)
                .addAssets([placeholder] as NSArray)
        }
    }

    private nonisolated static func existingAlbum(named name: String) -> PHAssetCollection? {
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "title == %@", name)
        return PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular,
                                                       options: options).firstObject
    }
}

/// 屏蔽跳转，按已下载字节回报这一份文件的进度，并在结束时交出临时文件。
private nonisolated final class AlbumDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private struct Transfer {
        let continuation: CheckedContinuation<(URL, URLResponse), Error>
        let knownBytes: Int64?
        let onProgress: (@Sendable (Double) -> Void)?
        var lastReported = -1.0
        var resumed = false
    }

    private let lock = NSLock()
    private var transfers: [Int: Transfer] = [:]

    /// 登记这一次下载并开始传输。完成或失败只会恢复一次。
    func track(
        _ task: URLSessionDownloadTask, knownBytes: Int64?, onProgress: (@Sendable (Double) -> Void)?,
        continuation: CheckedContinuation<(URL, URLResponse), Error>
    ) {
        lock.lock()
        transfers[task.taskIdentifier] = Transfer(
            continuation: continuation, knownBytes: knownBytes, onProgress: onProgress)
        lock.unlock()
        task.resume()
    }

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
    ) {
        lock.lock()
        guard var transfer = transfers[downloadTask.taskIdentifier] else {
            lock.unlock()
            return
        }
        let expected = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : (transfer.knownBytes ?? 0)
        guard expected > 0, totalBytesWritten >= 0 else {
            lock.unlock()
            return
        }
        let fraction = min(1, Double(totalBytesWritten) / Double(expected))
        guard fraction >= 1 || fraction - transfer.lastReported >= 0.01 else {
            lock.unlock()
            return
        }
        transfer.lastReported = fraction
        transfers[downloadTask.taskIdentifier] = transfer
        let report = transfer.onProgress
        lock.unlock()
        report?(fraction)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let staged = FileManager.default.temporaryDirectory
            .appendingPathComponent("LunaScope-Download-\(UUID().uuidString)")
        do {
            try FileManager.default.moveItem(at: location, to: staged)
        } catch {
            finish(downloadTask, result: .failure(error))
            return
        }
        let response = downloadTask.response ?? URLResponse()
        finish(downloadTask, result: .success((staged, response)))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            finish(task, result: .failure(error))
        }
    }

    // 原片仅从相机地址读取。
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    private func finish(_ task: URLSessionTask, result: Result<(URL, URLResponse), Error>) {
        lock.lock()
        guard var transfer = transfers[task.taskIdentifier], !transfer.resumed else {
            lock.unlock()
            return
        }
        transfer.resumed = true
        transfers[task.taskIdentifier] = nil
        lock.unlock()
        switch result {
        case .success(let value): transfer.continuation.resume(returning: value)
        case .failure(let error): transfer.continuation.resume(throwing: error)
        }
    }
}
