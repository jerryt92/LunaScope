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
    private typealias ReadyBuffer = CMReadySampleBuffer<CMSampleBuffer.DynamicContent>
    private typealias SampleProvider = AVAssetReaderOutput.Provider<ReadyBuffer>
    private typealias SampleReceiver = AVAssetWriterInput.SampleBufferReceiver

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

        let staged = FileManager.default.temporaryDirectory
            .appendingPathComponent("LunaScope-Still-\(UUID().uuidString).jpg")
        guard let destination = CGImageDestinationCreateWithURL(
            staged as CFURL, UTType.jpeg.identifier as CFString, 1, nil
        ) else { throw ConsolePhotoSaverError.albumFailed }
        CGImageDestinationAddImageFromSource(destination, source, 0, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            try? FileManager.default.removeItem(at: staged)
            throw ConsolePhotoSaverError.albumFailed
        }
        return CameraMediaFile(url: staged)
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

        let staged = FileManager.default.temporaryDirectory
            .appendingPathComponent("LunaScope-Live-\(UUID().uuidString).mov")
        let reader = try AVAssetReader(asset: asset)
        let writer = try AVAssetWriter(url: staged, fileType: .mov)
        let content = AVMutableMetadataItem()
        content.identifier = .quickTimeMetadataContentIdentifier
        content.value = identifier as NSString
        content.dataType = "com.apple.metadata.datatype.UTF-8"
        writer.metadata = [content]

        let videoOutput = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: nil)
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: nil)
        videoInput.transform = transform
        guard reader.canAdd(videoOutput), writer.canAdd(videoInput) else {
            throw ConsolePhotoSaverError.albumFailed
        }
        // 接收器由各自的任务持有；SDK 类型尚未标注 Sendable。
        nonisolated(unsafe) let videoSamples = reader.outputProvider(for: videoOutput)
        nonisolated(unsafe) let videoReceiver = writer.inputReceiver(for: videoInput)

        nonisolated(unsafe) let audioSamples: SampleProvider?
        nonisolated(unsafe) let audioReceiver: SampleReceiver?
        if let audioTrack {
            let output = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: nil)
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil)
            if reader.canAdd(output), writer.canAdd(input) {
                audioSamples = reader.outputProvider(for: output)
                audioReceiver = writer.inputReceiver(for: input)
            } else {
                audioSamples = nil
                audioReceiver = nil
            }
        } else {
            audioSamples = nil
            audioReceiver = nil
        }

        guard let metadataInput = stillImageMetadataTrack() else { throw ConsolePhotoSaverError.albumFailed }
        guard writer.canAdd(metadataInput) else { throw ConsolePhotoSaverError.albumFailed }
        nonisolated(unsafe) let metadataReceiver = writer.inputMetadataReceiver(for: metadataInput)

        var succeeded = false
        defer { if !succeeded { try? FileManager.default.removeItem(at: staged) } }
        do {
            try reader.start()
            try writer.start()
            writer.startSession(atSourceTime: .zero)
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    try await copyTrack(from: videoSamples, to: videoReceiver)
                }
                if let audioSamples, let audioReceiver {
                    group.addTask {
                        try await copyTrack(from: audioSamples, to: audioReceiver)
                    }
                }
                group.addTask {
                    try await appendStillImageTime(metadataReceiver, at: stillTime)
                }
                try await group.waitForAll()
            }
            await writer.finishWriting()
            guard writer.status == .completed else {
                throw writer.error ?? ConsolePhotoSaverError.albumFailed
            }
        } catch {
            reader.cancelReading()
            writer.cancelWriting()
            throw error
        }
        succeeded = true
        return CameraMediaFile(url: staged)
    }

    /// 静帧时间轨道。Photos 靠它把视频认成实况的动态部分。
    private static func stillImageMetadataTrack() -> AVAssetWriterInput? {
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
        return AVAssetWriterInput(mediaType: .metadata, outputSettings: nil, sourceFormatHint: description)
    }

    /// 把一条轨道的样本原样写入，直到读完。
    private static func copyTrack(from provider: SampleProvider, to receiver: SampleReceiver) async throws {
        while let sample = try await provider.next() {
            try await receiver.append(sample)
        }
        receiver.finish()
    }

    /// 在动态视频中点标记这张静帧对应的时刻。
    private static func appendStillImageTime(_ receiver: AVAssetWriterInput.MetadataReceiver, at time: CMTime) async throws {
        let item = AVMutableMetadataItem()
        item.key = "com.apple.quicktime.still-image-time" as NSString
        item.keySpace = .quickTimeMetadata
        item.value = 0 as NSNumber
        item.dataType = "com.apple.metadata.datatype.int8"
        let range = CMTimeRange(start: time, duration: CMTime(value: 1, timescale: 600))
        try await receiver.append(AVTimedMetadataGroup(items: [item], timeRange: range))
        receiver.finish()
    }
}
