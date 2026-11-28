import AVFoundation
import Foundation

enum PluginMediaMuxer {
    static func mux(
        videoUrl: URL,
        audioUrl: URL?,
        headers: [String: String]?,
        outputFilename: String
    ) async -> (ok: Bool, filePath: String?, error: String?) {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("prism-mux-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        let dlDir = docs.appendingPathComponent("Downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: dlDir, withIntermediateDirectories: true)
        let cleanName = outputFilename.isEmpty ? "muxed-\(Int(Date().timeIntervalSince1970)).mp4" : URL(fileURLWithPath: outputFilename).lastPathComponent
        let destUrl = dlDir.appendingPathComponent(cleanName)

        do {
            var vReq = URLRequest(url: videoUrl)
            headers?.forEach { vReq.setValue($0.value, forHTTPHeaderField: $0.key) }
            let (vTmp, _) = try await URLSession.shared.download(for: vReq)
            let vLocal = tmpDir.appendingPathComponent("video.mp4")
            try FileManager.default.moveItem(at: vTmp, to: vLocal)

            guard let audioUrl else {
                try? FileManager.default.removeItem(at: destUrl)
                try FileManager.default.moveItem(at: vLocal, to: destUrl)
                return (true, destUrl.path, nil)
            }

            var aReq = URLRequest(url: audioUrl)
            headers?.forEach { aReq.setValue($0.value, forHTTPHeaderField: $0.key) }
            let (aTmp, _) = try await URLSession.shared.download(for: aReq)
            let aLocal = tmpDir.appendingPathComponent("audio.m4a")
            try FileManager.default.moveItem(at: aTmp, to: aLocal)

            let composition = AVMutableComposition()
            let vAsset = AVURLAsset(url: vLocal)
            let aAsset = AVURLAsset(url: aLocal)

            if let vTrack = try await vAsset.loadTracks(withMediaType: .video).first,
               let compV = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) {
                let dur = try await vAsset.load(.duration)
                try compV.insertTimeRange(CMTimeRange(start: .zero, duration: dur), of: vTrack, at: .zero)
            }
            if let aTrack = try await aAsset.loadTracks(withMediaType: .audio).first,
               let compA = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
                let dur = try await aAsset.load(.duration)
                try compA.insertTimeRange(CMTimeRange(start: .zero, duration: dur), of: aTrack, at: .zero)
            }

            try? FileManager.default.removeItem(at: destUrl)
            guard let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
                return (false, nil, "AVAssetExportSession unavailable")
            }
            exporter.outputURL = destUrl
            exporter.outputFileType = .mp4
            exporter.shouldOptimizeForNetworkUse = true
            await exporter.export()
            if exporter.status == .completed {
                return (true, destUrl.path, nil)
            }
            return (false, nil, exporter.error?.localizedDescription ?? "Mux export failed")
        } catch {
            return (false, nil, error.localizedDescription)
        }
    }
}
