import CoreImage
import CoreGraphics
import Foundation
import ImageIO
import UIKit

/// App-defined looks. These are not Apple's Photographic Styles or a copy of its pipeline.
enum StylePreset: String, CaseIterable, Codable, Identifiable, Sendable {
    case natural, amber, rose, contrast, cool, mono

    var id: String { rawValue }

    var title: String {
        switch self {
        case .natural: return "自然"
        case .amber: return "暖金"
        case .rose: return "柔玫"
        case .contrast: return "浓郁"
        case .cool: return "清冷"
        case .mono: return "黑白"
        }
    }
}

/// A small recipe, stored separately from the unmodified captured file.
struct StyleRecipe: Codable, Equatable, Sendable {
    var preset: StylePreset = .natural
    var tone: Double = 0
    var warmth: Double = 0
    var color: Double = 0
    var intensity: Double = 1

    var normalized: StyleRecipe {
        var result = self
        result.tone = Self.clamp(tone, fallback: 0, to: -1...1)
        result.warmth = Self.clamp(warmth, fallback: 0, to: -1...1)
        result.color = Self.clamp(color, fallback: 0, to: -1...1)
        result.intensity = Self.clamp(intensity, fallback: 1, to: 0...1)
        return result
    }

    private static func clamp(_ value: Double, fallback: Double, to range: ClosedRange<Double>) -> Double {
        guard value.isFinite else { return fallback }
        return min(max(value, range.lowerBound), range.upperBound)
    }
}

struct RenderedPhoto: Sendable {
    let data: Data
    let fileExtension: String
}

enum StyleRenderError: LocalizedError {
    case unreadableImage
    case invalidDimensions
    case renderFailed
    case exportFailed

    var errorDescription: String? {
        switch self {
        case .unreadableImage: return "无法读取这张照片。请尝试原始照片文件。"
        case .invalidDimensions: return "照片尺寸无效，无法调色。"
        case .renderFailed: return "照片预览未能生成，请稍后重试。"
        case .exportFailed: return "调色副本未能导出，原片仍然保留。"
        }
    }
}

/// A serial renderer: each preview/export starts at the original file, never a previous JPEG.
/// Export deliberately produces an SDR copy. It does not preserve the original HEIC's HDR
/// gain map, depth, or complete metadata; the capture store retains those in the original.
actor StyleRenderer {
    private let outputSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private let context = CIContext(options: [
        .cacheIntermediates: false,
        .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
    ])

    func preview(data: Data, recipe: StyleRecipe, maxDimension: Int = 1600) throws -> UIImage {
        let original = try decodedImage(data)
        let longestSide = max(original.extent.width, original.extent.height)
        let limit = CGFloat(max(1, min(maxDimension, 4096)))
        let scale = min(1, limit / longestSide)
        let small = original.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let image = sdrImage(styledImage(small, recipe: recipe.normalized))
        guard let cgImage = context.createCGImage(
            image, from: image.extent.integral, format: .RGBA8, colorSpace: outputSpace
        ) else { throw StyleRenderError.renderFailed }
        return UIImage(cgImage: cgImage, scale: 1, orientation: .up)
    }

    func export(data: Data, recipe: StyleRecipe) throws -> RenderedPhoto {
        let original = try decodedImage(data)
        let image = sdrImage(styledImage(original, recipe: recipe.normalized))
        let quality = CIImageRepresentationOption(
            rawValue: kCGImageDestinationLossyCompressionQuality as String
        )
        let options: [CIImageRepresentationOption: Any] = [quality: 0.95]
        if let heic = context.heifRepresentation(
            of: image, format: .RGBA8, colorSpace: outputSpace, options: options
        ) {
            return RenderedPhoto(data: heic, fileExtension: "heic")
        }
        if let jpeg = context.jpegRepresentation(of: image, colorSpace: outputSpace, options: options) {
            return RenderedPhoto(data: jpeg, fileExtension: "jpg")
        }
        throw StyleRenderError.exportFailed
    }

    private func decodedImage(_ data: Data) throws -> CIImage {
        // Apply EXIF orientation once, including mirrored front-camera images.
        guard let image = CIImage(data: data, options: [.applyOrientationProperty: true]) else {
            throw StyleRenderError.unreadableImage
        }
        let extent = image.extent
        guard !extent.isEmpty, !extent.isInfinite, !extent.isNull,
              extent.origin.x.isFinite, extent.origin.y.isFinite,
              extent.width.isFinite, extent.height.isFinite,
              extent.width <= 100_000, extent.height <= 100_000 else {
            throw StyleRenderError.invalidDimensions
        }
        return image.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
    }

    private func styledImage(_ original: CIImage, recipe: StyleRecipe) -> CIImage {
        // Zero intensity bypasses the look graph. The preview/export representation is still SDR.
        guard recipe.intensity > 0 else { return original }
        var image = original
        var contrast = 1.0
        var saturation = 1.0
        var brightness = 0.0
        var warmth = recipe.warmth
        var rose = 0.0

        switch recipe.preset {
        case .natural:
            break
        case .amber:
            contrast = 1.045; saturation = 0.96; warmth += 0.32
        case .rose:
            contrast = 0.98; saturation = 0.96; brightness = 0.008
            warmth += 0.08; rose = 0.022
        case .contrast:
            contrast = 1.18; saturation = 0.92; brightness = -0.015
        case .cool:
            contrast = 1.055; saturation = 0.91; warmth -= 0.35
        case .mono:
            image = image.applyingFilter("CIPhotoEffectNoir")
            saturation = 0
        }

        contrast = max(0.6, contrast - recipe.tone * 0.11)
        brightness += recipe.tone * 0.035
        saturation *= 1 + recipe.color * 0.5
        image = image.applyingFilter("CIColorControls", parameters: [
            kCIInputContrastKey: contrast,
            kCIInputBrightnessKey: brightness,
            kCIInputSaturationKey: saturation
        ])

        // Explicit channel weights make the control's direction predictable: right is warmer.
        // This is a creative colour adjustment, not a claim to recover a measured white balance.
        warmth = min(1, max(-1, warmth))
        if warmth != 0 || rose != 0 {
            image = image.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: CGFloat(1 + warmth * 0.085), y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: CGFloat(1 - abs(warmth) * 0.01 - rose), z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: CGFloat(1 - warmth * 0.09), w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputBiasVector": CIVector(x: CGFloat(warmth * 0.008 + rose * 0.15), y: 0,
                                              z: CGFloat(-warmth * 0.006 + rose * 0.08), w: 0)
            ])
        }

        let bounded = image.cropped(to: original.extent)
        guard recipe.intensity < 1 else { return bounded }
        return original.applyingFilter("CIDissolveTransition", parameters: [
            kCIInputTargetImageKey: bounded,
            kCIInputTimeKey: recipe.intensity
        ]).cropped(to: original.extent)
    }

    private func sdrImage(_ image: CIImage) -> CIImage {
        image.applyingFilter("CIColorClamp", parameters: [
            "inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputMaxComponents": CIVector(x: 1, y: 1, z: 1, w: 1)
        ]).cropped(to: image.extent)
    }
}
