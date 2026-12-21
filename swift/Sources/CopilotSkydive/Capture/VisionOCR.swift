import CoreGraphics
import Foundation
import Vision

public struct OCRBlock: Sendable {
    public let text: String
    /// Top-left-origin image pixel bounding box inside the captured frame.
    public let imageRect: CGRect
    public let confidence: Float

    public var center: CGPoint {
        CGPoint(x: imageRect.midX, y: imageRect.midY)
    }
}

/// Hardware-accelerated Apple Vision OCR (Neural Engine / GPU) with zh-Hans + en-US support.
public enum VisionOCR {
    public static func recognize(in image: CGImage, fast: Bool = false) async -> [OCRBlock] {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let req = VNRecognizeTextRequest()
                req.recognitionLevel = fast ? .fast : .accurate
                req.recognitionLanguages = ["zh-Hans", "en-US"]
                req.usesLanguageCorrection = !fast

                let handler = VNImageRequestHandler(cgImage: image, options: [:])
                do {
                    try handler.perform([req])
                } catch {
                    cont.resume(returning: [])
                    return
                }
                let imgW = CGFloat(image.width)
                let imgH = CGFloat(image.height)
                let observations = req.results ?? []
                var blocks: [OCRBlock] = []
                blocks.reserveCapacity(observations.count)
                for obs in observations {
                    guard let best = obs.topCandidates(1).first else { continue }
                    let bb = obs.boundingBox // normalized, bottom-left origin
                    let rect = CGRect(
                        x: bb.origin.x * imgW,
                        y: (1.0 - bb.origin.y - bb.size.height) * imgH,
                        width: bb.size.width * imgW,
                        height: bb.size.height * imgH
                    )
                    blocks.append(OCRBlock(text: best.string, imageRect: rect, confidence: best.confidence))
                }
                // Sort reading order: top-to-bottom, left-to-right
                blocks.sort { a, b in
                    if abs(a.imageRect.minY - b.imageRect.minY) > 14 {
                        return a.imageRect.minY < b.imageRect.minY
                    }
                    return a.imageRect.minX < b.imageRect.minX
                }
                cont.resume(returning: blocks)
            }
        }
    }

    public static func formatViewportText(_ blocks: [OCRBlock], region: CGRect? = nil, maxLines: Int = 250) -> String {
        let filtered: [OCRBlock]
        if let region {
            filtered = blocks.filter { $0.imageRect.intersects(region) }
        } else {
            filtered = blocks
        }
        return filtered.prefix(maxLines).map(\.text).joined(separator: "\n")
    }
}
