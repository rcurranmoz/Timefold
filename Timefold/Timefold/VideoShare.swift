//
//  VideoShare.swift
//  Latent
//
//  Turns a video in the library into a file the share sheet can hand on.
//  The sheet used to open first and wait for the video behind a blank white
//  card: for as long as iCloud took, or for ever when Photos answered with
//  something other than a plain file.
//

import AVFoundation
import Photos
import os

nonisolated enum VideoShare {
    enum Failure: Error { case unavailable }

    /// A shareable copy of the video, downloaded from iCloud if need be.
    /// `onProgress` reports the download, 0...1, and never fires for a video
    /// already on the phone. Cancelling the task cancels the download.
    static func file(for asset: PHAsset,
                     onProgress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let manager = PHImageManager.default()
        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .highQualityFormat
        options.progressHandler = { progress, _, _, _ in onProgress(progress) }

        let video: AVAsset = try await request { done in
            manager.requestAVAsset(forVideo: asset, options: options) { video, _, info in done(video, info) }
        }
        try Task.checkCancellation()

        let folder = try emptyFolder()
        if let source = video as? AVURLAsset {
            // Our own copy (a clone, so it costs nothing): access to the
            // library's file isn't promised once the AVAsset is gone.
            let copy = folder.appendingPathComponent(source.url.lastPathComponent)
            try FileManager.default.copyItem(at: source.url, to: copy)
            return copy
        }

        // Slow-mo arrives as a composition with no file behind it. Render it,
        // so it is shared at the speeds it plays at in Photos. The session has
        // to come from Photos: one made here from the composition fails (-16364).
        let export: AVAssetExportSession = try await request { done in
            manager.requestExportSession(forVideo: asset, options: options,
                                         exportPreset: AVAssetExportPresetHighestQuality) { session, info in done(session, info) }
        }
        let rendered = folder.appendingPathComponent("Video.mov")
        try await export.export(to: rendered, as: .mov)
        return rendered
    }

    private struct Handoff<Value>: @unchecked Sendable { let value: Value }

    /// One PhotoKit request as an async call: throws what PhotoKit reports,
    /// and cancels the request along with the task.
    private static func request<Value>(
        _ start: (@escaping (Value?, [AnyHashable: Any]?) -> Void) -> PHImageRequestID
    ) async throws -> Value {
        let requestID = OSAllocatedUnfairLock<PHImageRequestID?>(initialState: nil)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Handoff<Value>, Error>) in
                let id = start { value, info in
                    if let value {
                        continuation.resume(returning: Handoff(value: value))
                    } else if (info?[PHImageCancelledKey] as? Bool) == true {
                        continuation.resume(throwing: CancellationError())
                    } else {
                        continuation.resume(throwing: (info?[PHImageErrorKey] as? Error) ?? Failure.unavailable)
                    }
                }
                requestID.withLock { $0 = id }
                // Cancelled before there was an ID to cancel.
                if Task.isCancelled { PHImageManager.default().cancelImageRequest(id) }
            }
        } onCancel: {
            if let id = requestID.withLock({ $0 }) { PHImageManager.default().cancelImageRequest(id) }
        }.value
    }

    /// One share's worth of space: the previous video is cleared here, not when
    /// its sheet closes, because the receiving app may still be reading it.
    private static func emptyFolder() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SharedVideo", isDirectory: true)
        try? FileManager.default.removeItem(at: root)
        let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
}
