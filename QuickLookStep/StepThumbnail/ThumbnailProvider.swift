//
//  ThumbnailProvider.swift
//  StepThumbnail
//
//  Created by John Boiles on 7/14/25.
//

import QuickLookThumbnailing
import SceneKit
import Cocoa
import Metal

class ThumbnailProvider: QLThumbnailProvider {
    /// Files larger than this get no thumbnail (Finder shows the generic
    /// icon); they are still previewable with the space bar. STEP is capped
    /// lower because tessellating it is far slower per byte than reading VRML.
    private static let maxStepBytes = 2 * 1024 * 1024
    private static let maxVRMLBytes = 8 * 1024 * 1024

    /// Finder asks for many thumbnails at once and there is no way to cancel
    /// one. A single low-priority serial queue keeps the extension to about
    /// one core however many requests are pending.
    private static let workQueue = DispatchQueue(label: "StepThumbnail.render", qos: .utility)

    private static func isTooLarge(_ url: URL) -> Bool {
        guard let bytes = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize else {
            return false
        }
        let isVRML = url.pathExtension.lowercased() == "wrl"
        return bytes > (isVRML ? maxVRMLBytes : maxStepBytes)
    }

    override func provideThumbnail(for request: QLFileThumbnailRequest, _ handler: @escaping (QLThumbnailReply?, Error?) -> Void) {
        if Self.isTooLarge(request.fileURL) {
            // No reply and no error: the system falls back to the file icon.
            handler(nil, nil)
            return
        }

        Self.workQueue.async {
            do {
                // Build the scene using the shared helper.
                let scene = try SceneBuilder.scene(for: request.fileURL)

                // Set up an off-screen SceneKit renderer.
                let renderer = SCNRenderer(device: MTLCreateSystemDefaultDevice(), options: nil)
                renderer.scene = scene
                renderer.pointOfView = scene.rootNode.childNode(withName: "camera", recursively: true)

                let pointSize = request.maximumSize
                let scale = CGFloat(request.scale)
                let pixelSize = CGSize(width: pointSize.width * scale, height: pointSize.height * scale)

                let t0 = CFAbsoluteTimeGetCurrent()
                let image = renderer.snapshot(atTime: 0, with: pixelSize, antialiasingMode: .multisampling4X)
                let snapshotMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
                NSLog("renderer.snapshot finished in %.2f ms", snapshotMs)

                guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                    throw NSError(domain: "ThumbnailProvider", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to create CGImage from snapshot"])
                }

                let reply = QLThumbnailReply(contextSize: pointSize, drawing: { ctx -> Bool in
                    ctx.draw(cgImage, in: CGRect(origin: .zero, size: pixelSize))
                    return true
                })

                handler(reply, nil)
            } catch {
                handler(nil, error)
            }
        }
    }
}
