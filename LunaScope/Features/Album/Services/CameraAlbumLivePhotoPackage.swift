import AVFoundation
import CoreMedia
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// 可导入系统相册的实况照片：静帧与带同一内容标识的配对视频。
nonisolated struct CameraAlbumLivePhotoFiles: Sendable {
    let still: CameraMediaFile
    let video: CameraMediaFile
}

/// 把相机实况 JPEG 拆成静帧和配对视频。拆不出动态视频时返回 nil。
nonisolated enum CameraAlbumLivePhotoPackage {
    /// 从实况 JPEG 拆出静帧和配对视频。没有内嵌动态视频时返回 nil。
    static func make(from jpeg: CameraMediaFile) async throws -> CameraAlbumLivePhotoFiles? {
        guard let motionURL = try CameraAlbumMotionPhoto.extractMotionVideo(from: jpeg.url) else { return nil }
        let motion = CameraMediaFile(url: motionURL)
        let identifier = UUID().uuidString
        let still = try writeStill(from: jpeg.url, identifier: identifier)
        let video = try await writePairedVideo(from: motion.url, identifier: identifier)
        return CameraAlbumLivePhotoFiles(still: still, video: video)
    }

    /// 重写静帧并写入与视频一致的内容标识，尾部的运动视频不会带进这张 JPEG。
    private static func writeStill(from jpegURL: URL, identifier: String) throws -> CameraMediaFile {
        guard let source = CGImageSourceCreateWithURL(jpegURL as CFURL, nil) else {
            throw ConsolePhotoSaverError.albumFailed
        }
        var properties = (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any]) ?? [:]
        var maker = properties[kCGImagePropertyMakerAppleDictionary as String] as? [String: Any] ?? [:]
        maker["17"] = identifier
        properties[kCGImagePropertyMakerAppleDictionary as String] = maker
        properties[kCGImageDestinationLossyCompressionQuality as String] = 1.0

        let staged = try CameraMediaWorkspace.newURL(extension: "jpg")
        let file = CameraMediaFile(url: staged)
        guard let destination = CGImageDestinationCreateWithURL(
            staged as CFURL, UTType.jpeg.identifier as CFString, 1, nil
        ) else { throw ConsolePhotoSaverError.albumFailed }
        CGImageDestinationAddImageFromSource(destination, source, 0, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw ConsolePhotoSaverError.albumFailed
        }
        return file
    }

    /// 把运动视频封装成带内容标识和静帧时间的 MOV，Photos 才能把它认成实况。
    private static func writePairedVideo(from url: URL, identifier: String) async throws -> CameraMediaFile {
        let asset = AVURLAsset(url: url)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard let videoTrack = videoTracks.first else { throw ConsolePhotoSaverError.albumFailed }
        let duration = try await asset.load(.duration)
        let transform = try await videoTrack.load(.preferredTransform)
        let audioTrack = try await asset.loadTracks(withMediaType: .audio).first
        let stillTime = duration.isValid && duration.seconds > 0
            ? CMTimeMultiplyByFloat64(duration, multiplier: 0.5) : .zero

        let staged = try CameraMediaWorkspace.newURL(extension: "mov")
        let file = CameraMediaFile(url: staged)
        let reader = try AVAssetReader(asset: asset)
        let writer = try AVAssetWriter(url: staged, fileType: .mov)
        let content = AVMutableMetadataItem()
        content.identifier = .quickTimeMetadataContentIdentifier
        content.value = identifier as NSString
        content.dataType = "com.apple.metadata.datatype.UTF-8"
        writer.metadata = [content]

        let videoOutput = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: nil)
        videoOutput.alwaysCopiesSampleData = false
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: nil)
        videoInput.expectsMediaDataInRealTime = false
        videoInput.transform = transform
        guard reader.canAdd(videoOutput), writer.canAdd(videoInput) else {
            throw ConsolePhotoSaverError.albumFailed
        }
        reader.add(videoOutput)
        writer.add(videoInput)

        var audioPair: (AVAssetReaderTrackOutput, AVAssetWriterInput)?
        if let audioTrack {
            let output = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: nil)
            output.alwaysCopiesSampleData = false
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil)
            input.expectsMediaDataInRealTime = false
            if reader.canAdd(output), writer.canAdd(input) {
                reader.add(output)
                writer.add(input)
                audioPair = (output, input)
            }
        }

        guard let metadata = stillImageMetadataTrack() else { throw ConsolePhotoSaverError.albumFailed }
        guard writer.canAdd(metadata.input) else { throw ConsolePhotoSaverError.albumFailed }
        writer.add(metadata.input)

        try await finish(
            reader: reader,
            writer: writer,
            videoOutput: videoOutput,
            videoInput: videoInput,
            audio: audioPair,
            metadata: metadata,
            stillTime: stillTime
        )
        return file
    }

    /// 静帧时间轨道。Photos 靠它把视频认成实况的动态部分。
    private static func stillImageMetadataTrack() -> (input: AVAssetWriterInput, adaptor: AVAssetWriterInputMetadataAdaptor)? {
        let specification: [String: Any] = [
            kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier as String:
                "mdta/com.apple.quicktime.still-image-time",
            kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType as String:
                "com.apple.metadata.datatype.int8",
        ]
        var description: CMFormatDescription?
        guard CMMetadataFormatDescriptionCreateWithMetadataSpecifications(
            allocator: kCFAllocatorDefault,
            metadataType: kCMMetadataFormatType_Boxed,
            metadataSpecifications: [specification] as CFArray,
            formatDescriptionOut: &description
        ) == 0, let description else { return nil }
        let input = AVAssetWriterInput(mediaType: .metadata, outputSettings: nil, sourceFormatHint: description)
        input.expectsMediaDataInRealTime = false
        return (input, AVAssetWriterInputMetadataAdaptor(assetWriterInput: input))
    }

    /// 等视频、音频和静帧时间都写完再结束文件。
    private static func finish(
        reader: AVAssetReader,
        writer: AVAssetWriter,
        videoOutput: AVAssetReaderTrackOutput,
        videoInput: AVAssetWriterInput,
        audio: (AVAssetReaderTrackOutput, AVAssetWriterInput)?,
        metadata: (input: AVAssetWriterInput, adaptor: AVAssetWriterInputMetadataAdaptor),
        stillTime: CMTime
    ) async throws {
        // AVAssetReader/Writer 仅在同一串行队列上访问；SDK 类型尚未标注 Sendable。
        nonisolated(unsafe) let reader = reader
        nonisolated(unsafe) let writer = writer
        nonisolated(unsafe) let videoOutput = videoOutput
        nonisolated(unsafe) let videoInput = videoInput
        nonisolated(unsafe) let audio = audio
        nonisolated(unsafe) let metadata = metadata
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let queue = DispatchQueue(label: "lunascope.livephoto")
            let gate = LivePhotoWriteGate(continuation: continuation)
            guard writer.startWriting() else {
                gate.resume(writer.error ?? ConsolePhotoSaverError.albumFailed)
                return
            }
            guard reader.startReading() else {
                writer.cancelWriting()
                gate.resume(reader.error ?? ConsolePhotoSaverError.albumFailed)
                return
            }
            writer.startSession(atSourceTime: .zero)
            let group = DispatchGroup()
            pump(metadata.input, reader: reader, writer: writer, group: group, queue: queue, gate: gate) {
                appendStillImageTime(metadata.adaptor, at: stillTime)
            }
            pump(videoOutput, into: videoInput, reader: reader, writer: writer, group: group, queue: queue, gate: gate)
            if let audio {
                pump(audio.0, into: audio.1, reader: reader, writer: writer, group: group, queue: queue, gate: gate)
            }
            group.notify(queue: queue) {
                guard !gate.isFailed else { return }
                writer.finishWriting {
                    if writer.status == .completed {
                        gate.resume(nil)
                    } else {
                        gate.resume(writer.error ?? ConsolePhotoSaverError.albumFailed)
                    }
                }
            }
        }
    }

    /// 元数据轨只写一次静帧时间。失败先作废写入，再让等待方返回。
    private static func pump(
        _ input: AVAssetWriterInput,
        reader: AVAssetReader,
        writer: AVAssetWriter,
        group: DispatchGroup,
        queue: DispatchQueue,
        gate: LivePhotoWriteGate,
        write: @escaping @Sendable () -> Bool
    ) {
        nonisolated(unsafe) let input = input
        nonisolated(unsafe) let reader = reader
        nonisolated(unsafe) let writer = writer
        group.enter()
        var finished = false
        input.requestMediaDataWhenReady(on: queue) {
            guard !finished, input.isReadyForMoreMediaData else { return }
            finished = true
            if !write() {
                reader.cancelReading()
                writer.cancelWriting()
                input.markAsFinished()
                gate.fail(ConsolePhotoSaverError.albumFailed)
                group.leave()
                return
            }
            input.markAsFinished()
            group.leave()
        }
    }

    /// 把一条轨道的样本原样写入，直到读完。
    private static func pump(
        _ output: AVAssetReaderTrackOutput,
        into input: AVAssetWriterInput,
        reader: AVAssetReader,
        writer: AVAssetWriter,
        group: DispatchGroup,
        queue: DispatchQueue,
        gate: LivePhotoWriteGate
    ) {
        nonisolated(unsafe) let output = output
        nonisolated(unsafe) let input = input
        nonisolated(unsafe) let reader = reader
        nonisolated(unsafe) let writer = writer
        group.enter()
        var finished = false
        input.requestMediaDataWhenReady(on: queue) {
            guard !finished else { return }
            while input.isReadyForMoreMediaData {
                if gate.isFailed || reader.status != .reading {
                    finished = true
                    input.markAsFinished()
                    group.leave()
                    return
                }
                guard let sample = output.copyNextSampleBuffer() else {
                    finished = true
                    input.markAsFinished()
                    group.leave()
                    return
                }
                if !input.append(sample) {
                    finished = true
                    reader.cancelReading()
                    writer.cancelWriting()
                    input.markAsFinished()
                    gate.fail(writer.error ?? reader.error ?? ConsolePhotoSaverError.albumFailed)
                    group.leave()
                    return
                }
            }
        }
    }

    /// 在动态视频中点标记这张静帧对应的时刻。
    private static func appendStillImageTime(_ adaptor: AVAssetWriterInputMetadataAdaptor, at time: CMTime) -> Bool {
        let item = AVMutableMetadataItem()
        item.key = "com.apple.quicktime.still-image-time" as NSString
        item.keySpace = .quickTimeMetadata
        item.value = 0 as NSNumber
        item.dataType = "com.apple.metadata.datatype.int8"
        let range = CMTimeRange(start: time, duration: CMTime(value: 1, timescale: 600))
        return adaptor.append(AVTimedMetadataGroup(items: [item], timeRange: range))
    }
}

/// 保证写入完成回调只恢复一次。
private nonisolated final class LivePhotoWriteGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var failed = false

    init(continuation: CheckedContinuation<Void, Error>) {
        self.continuation = continuation
    }

    var isFailed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return failed
    }

    /// 成功或失败都只恢复一次。失败会挡住随后的完成回调。
    func resume(_ error: Error?) {
        lock.lock()
        let pending = continuation
        continuation = nil
        if error != nil { failed = true }
        lock.unlock()
        if let error {
            pending?.resume(throwing: error)
        } else {
            pending?.resume()
        }
    }

    /// 写入失败时恢复等待方，并阻止随后的完成回调再报成功。
    func fail(_ error: Error) {
        resume(error)
    }
}
