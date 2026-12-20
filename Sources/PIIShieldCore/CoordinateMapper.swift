import CoreGraphics
import Foundation

/// Single source of truth for converting between macOS coordinate systems:
/// - AppKit Screen Points: origin at BOTTOM-LEFT of primary display.
/// - CG / AX Global Points: origin at TOP-LEFT of primary display.
/// - Capture Image Pixels: origin at TOP-LEFT of the captured display buffer (scaled by `pixelScale`).
/// - Vision Normalized: origin at BOTTOM-LEFT of the cropped image passed to Vision (`[0, 1] x [0, 1]`).
public struct CoordinateMapper: Sendable {
    public let displayFrame: CGRect
    public let primaryHeightPoints: CGFloat
    public let imageWidthPixels: Int
    public let imageHeightPixels: Int

    public var primaryWidthPoints: CGFloat { displayFrame.width }

    public var pixelScaleX: CGFloat {
        guard displayFrame.width > 0 else { return 2.0 }
        return CGFloat(imageWidthPixels) / displayFrame.width
    }

    public var pixelScaleY: CGFloat {
        guard displayFrame.height > 0 else { return 2.0 }
        return CGFloat(imageHeightPixels) / displayFrame.height
    }

    public init(
        primaryWidthPoints: CGFloat,
        primaryHeightPoints: CGFloat,
        imageWidthPixels: Int,
        imageHeightPixels: Int
    ) {
        self.init(
            displayFrame: CGRect(x: 0, y: 0, width: primaryWidthPoints, height: primaryHeightPoints),
            primaryHeightPoints: primaryHeightPoints,
            imageWidthPixels: imageWidthPixels,
            imageHeightPixels: imageHeightPixels
        )
    }

    public init(displayFrame: CGRect, primaryHeightPoints: CGFloat, imageWidthPixels: Int, imageHeightPixels: Int) {
        self.displayFrame = displayFrame
        self.primaryHeightPoints = primaryHeightPoints
        self.imageWidthPixels = imageWidthPixels
        self.imageHeightPixels = imageHeightPixels
    }

    /// Converts CG/AX global top-left points into AppKit bottom-left points.
    public func cgGlobalToAppKit(_ cgRect: CGRect) -> CGRect {
        CGRect(
            x: cgRect.origin.x,
            y: primaryHeightPoints - cgRect.origin.y - cgRect.size.height,
            width: cgRect.size.width,
            height: cgRect.size.height
        )
    }

    /// Converts AppKit bottom-left points into CG/AX global top-left points.
    public func appKitToCGGlobal(_ appKitRect: CGRect) -> CGRect {
        CGRect(
            x: appKitRect.origin.x,
            y: primaryHeightPoints - appKitRect.origin.y - appKitRect.size.height,
            width: appKitRect.size.width,
            height: appKitRect.size.height
        )
    }

    /// Converts AppKit bottom-left points into capture image top-left pixel coordinates.
    public func appKitToImagePixels(_ appKitRect: CGRect) -> CGRect {
        let pxX = (appKitRect.minX - displayFrame.minX) * pixelScaleX
        let pxY = (displayFrame.maxY - appKitRect.maxY) * pixelScaleY
        let pxW = appKitRect.size.width * pixelScaleX
        let pxH = appKitRect.size.height * pixelScaleY
        return CGRect(x: pxX, y: pxY, width: pxW, height: pxH)
            .intersection(CGRect(x: 0, y: 0, width: imageWidthPixels, height: imageHeightPixels))
            .integral
    }

    /// Converts capture image top-left pixels into AppKit bottom-left points.
    public func imagePixelsToAppKit(_ pixelRect: CGRect) -> CGRect {
        let ptX = displayFrame.minX + pixelRect.origin.x / pixelScaleX
        let ptW = pixelRect.size.width / pixelScaleX
        let ptH = pixelRect.size.height / pixelScaleY
        let ptY = displayFrame.maxY - pixelRect.maxY / pixelScaleY
        return CGRect(x: ptX, y: ptY, width: ptW, height: ptH)
    }

    /// Converts a Vision normalized rect (bottom-left origin inside `cropPixelRect`)
    /// into AppKit bottom-left screen points.
    public func visionNormalizedToAppKit(_ visionRect: CGRect, insideCrop cropPixelRect: CGRect) -> CGRect {
        let localTopLeftX = visionRect.origin.x * cropPixelRect.size.width
        let localTopLeftY = (1.0 - visionRect.origin.y - visionRect.size.height) * cropPixelRect.size.height
        let localW = visionRect.size.width * cropPixelRect.size.width
        let localH = visionRect.size.height * cropPixelRect.size.height

        let fullPixelRect = CGRect(
            x: cropPixelRect.origin.x + localTopLeftX,
            y: cropPixelRect.origin.y + localTopLeftY,
            width: localW,
            height: localH
        )
        return imagePixelsToAppKit(fullPixelRect)
    }
}
