import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Fast CoreGraphics post-action annotator that draws a high-contrast red crosshair reticle
/// with a white outer halo ONLY onto an outbound JPEG copy sent back to the vision model.
/// Never modifies the live desktop or mutates any `CapturedFrame` stored in session state.
public enum PointerMarkerAnnotator {
    /// Returns a concise structured hint describing where the red crosshair was rendered in screen coordinates.
    public static func markerHint(screenPoint: CGPoint) -> String {
        "red_crosshair_at_(\(Int(round(screenPoint.x))),\(Int(round(screenPoint.y))))"
    }

    /// Renders a crisp red crosshair reticle with a white outer contrast halo onto a copy of `cgImage`
    /// at the top-left-origin `imagePoint`, returning freshly encoded JPEG bytes.
    public static func annotate(
        cgImage: CGImage,
        imagePoint: CGPoint,
        jpegQuality: CGFloat = 0.78
    ) -> Data? {
        annotateAndEncodeSinglePass(
            cgImage: cgImage,
            imagePoint: imagePoint,
            maxWidth: nil,
            jpegQuality: jpegQuality
        )
    }

    /// Fused single-pass pipeline: optionally scales `cgImage` down to `maxWidth`, renders the red
    /// crosshair directly in the same `CGContext`, and encodes JPEG ONCE (eliminating the extra
    /// JPEG encode -> decode -> re-encode round-trip).
    public static func annotateAndEncodeSinglePass(
        cgImage: CGImage,
        imagePoint: CGPoint,
        maxWidth: Int? = nil,
        jpegQuality: CGFloat = 0.78
    ) -> Data? {
        let srcWidth = cgImage.width
        let srcHeight = cgImage.height
        guard srcWidth > 0, srcHeight > 0 else { return nil }

        let targetWidth: Int
        let targetHeight: Int
        if let maxWidth, maxWidth > 0, srcWidth > maxWidth {
            targetWidth = maxWidth
            targetHeight = max(1, Int(round(Double(srcHeight) * Double(maxWidth) / Double(srcWidth))))
        } else {
            targetWidth = srcWidth
            targetHeight = srcHeight
        }

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: targetWidth,
            height: targetHeight,
            bitsPerComponent: 8,
            bytesPerRow: targetWidth * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        if targetWidth != srcWidth || targetHeight != srcHeight {
            ctx.interpolationQuality = .high
        }
        // Draw the original screenshot upright in CoreGraphics' bottom-left coordinate space.
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))

        let scaleX = CGFloat(targetWidth) / CGFloat(srcWidth)
        let scaleY = CGFloat(targetHeight) / CGFloat(srcHeight)
        let scaledPoint = CGPoint(
            x: imagePoint.x.isFinite ? imagePoint.x * scaleX : 0,
            y: imagePoint.y.isFinite ? imagePoint.y * scaleY : 0
        )
        drawCrosshair(in: ctx, width: targetWidth, height: targetHeight, imagePoint: scaledPoint)

        guard let annotatedImage = ctx.makeImage() else { return nil }
        return encodeJPEG(annotatedImage, quality: jpegQuality)
    }

    /// Fused single-pass pipeline projecting `screenPoint` via `geometry` onto `cgImage`
    /// and encoding JPEG ONCE without mutating `cgImage`.
    public static func annotateAndEncodeSinglePass(
        cgImage: CGImage,
        geometry: DisplayGeometry,
        screenPoint: CGPoint,
        maxWidth: Int? = nil,
        jpegQuality: CGFloat = 0.78
    ) -> Data? {
        let imagePoint = geometry.toImage(
            screenX: Double(screenPoint.x),
            screenY: Double(screenPoint.y)
        )
        return annotateAndEncodeSinglePass(
            cgImage: cgImage,
            imagePoint: imagePoint,
            maxWidth: maxWidth,
            jpegQuality: jpegQuality
        )
    }

    /// Draws the white outer contrast halo and vivid red crosshair reticle directly into `ctx`
    /// at top-left-origin `imagePoint`.
    public static func drawCrosshair(
        in ctx: CGContext,
        width: Int,
        height: Int,
        imagePoint: CGPoint
    ) {
        guard width > 0, height > 0 else { return }

        // Clamp incoming top-left-origin image coordinates safely inside the image bounds,
        // then map Y to CoreGraphics' bottom-left origin.
        let clampedX = min(max(imagePoint.x.isFinite ? imagePoint.x : 0, 0), CGFloat(max(0, width - 1)))
        let clampedY = min(max(imagePoint.y.isFinite ? imagePoint.y : 0, 0), CGFloat(max(0, height - 1)))
        let cx = clampedX
        let cy = CGFloat(height) - clampedY

        let minDim = CGFloat(min(width, height))
        let ringRadius: CGFloat = minDim < 80 ? max(6.0, minDim * 0.2) : 16.0
        let tickInner: CGFloat = max(3.0, ringRadius * 0.38)
        let tickOuter: CGFloat = ringRadius + max(4.0, ringRadius * 0.62)
        let centerDotRadius: CGFloat = minDim < 80 ? 2.0 : 2.8

        ctx.setShouldAntialias(true)
        ctx.setLineCap(.round)

        // Pass 1: White outer contrast halo (visible against dark UIs)
        ctx.setStrokeColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.96)
        ctx.setFillColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.96)
        ctx.setLineWidth(6.0)
        ctx.addEllipse(in: CGRect(
            x: cx - ringRadius,
            y: cy - ringRadius,
            width: ringRadius * 2.0,
            height: ringRadius * 2.0
        ))
        ctx.strokePath()

        ctx.setLineWidth(5.4)
        strokeCrosshairTicks(in: ctx, cx: cx, cy: cy, inner: tickInner, outer: tickOuter)

        let whiteDotRadius = centerDotRadius + 1.8
        ctx.fillEllipse(in: CGRect(
            x: cx - whiteDotRadius,
            y: cy - whiteDotRadius,
            width: whiteDotRadius * 2.0,
            height: whiteDotRadius * 2.0
        ))

        // Pass 2: Vivid red reticle (visible against light UIs & inside the white halo)
        ctx.setStrokeColor(red: 1.0, green: 0.08, blue: 0.08, alpha: 1.0)
        ctx.setFillColor(red: 1.0, green: 0.08, blue: 0.08, alpha: 1.0)
        ctx.setLineWidth(2.8)
        ctx.addEllipse(in: CGRect(
            x: cx - ringRadius,
            y: cy - ringRadius,
            width: ringRadius * 2.0,
            height: ringRadius * 2.0
        ))
        ctx.strokePath()

        ctx.setLineWidth(2.6)
        strokeCrosshairTicks(in: ctx, cx: cx, cy: cy, inner: tickInner, outer: tickOuter - 0.8)

        ctx.fillEllipse(in: CGRect(
            x: cx - centerDotRadius,
            y: cy - centerDotRadius,
            width: centerDotRadius * 2.0,
            height: centerDotRadius * 2.0
        ))
    }

    /// Decodes `jpegData`, renders the red crosshair at top-left-origin `imagePoint`, and re-encodes as JPEG.
    public static func annotate(
        jpegData: Data,
        imagePoint: CGPoint,
        jpegQuality: CGFloat = 0.78
    ) -> Data? {
        guard !jpegData.isEmpty,
              let source = CGImageSourceCreateWithData(jpegData as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }
        return annotate(cgImage: cgImage, imagePoint: imagePoint, jpegQuality: jpegQuality)
    }

    /// Annotates an outbound copy of `frame` at `screenPoint` (projected via `frame.geometry.toImage`).
    /// Never mutates `frame.cgImage` or `frame.jpegData`.
    public static func annotate(
        frame: CapturedFrame,
        screenPoint: CGPoint,
        jpegQuality: CGFloat = 0.78
    ) -> Data? {
        let imagePoint = frame.geometry.toImage(
            screenX: Double(screenPoint.x),
            screenY: Double(screenPoint.y)
        )
        return annotate(cgImage: frame.cgImage, imagePoint: imagePoint, jpegQuality: jpegQuality)
    }

    private static func strokeCrosshairTicks(
        in ctx: CGContext,
        cx: CGFloat,
        cy: CGFloat,
        inner: CGFloat,
        outer: CGFloat
    ) {
        ctx.beginPath()
        // Left
        ctx.move(to: CGPoint(x: cx - outer, y: cy))
        ctx.addLine(to: CGPoint(x: cx - inner, y: cy))
        // Right
        ctx.move(to: CGPoint(x: cx + inner, y: cy))
        ctx.addLine(to: CGPoint(x: cx + outer, y: cy))
        // Bottom (CG y-)
        ctx.move(to: CGPoint(x: cx, y: cy - outer))
        ctx.addLine(to: CGPoint(x: cx, y: cy - inner))
        // Top (CG y+)
        ctx.move(to: CGPoint(x: cx, y: cy + inner))
        ctx.addLine(to: CGPoint(x: cx, y: cy + outer))
        ctx.strokePath()
    }

    public static func encodeJPEG(_ image: CGImage, quality: CGFloat = 0.78) -> Data? {
        let clampedQuality = min(max(quality, 0.1), 1.0)
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            data,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: clampedQuality
        ]
        CGImageDestinationAddImage(dest, image, options as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }
}
