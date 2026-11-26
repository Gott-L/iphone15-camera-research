import CoreGraphics
import Foundation
import ImageIO
import StylePortCore
import UniformTypeIdentifiers
import UIKit
import XCTest
@testable import PaletteCamera

final class PaletteCameraTests: XCTestCase {
    func testEXIFOrientationIsAppliedOnce() async throws {
        let data = try fixture(orientation: 6)
        let image = try await StyleRenderer().preview(data: data, recipe: StyleRecipe(), maxDimension: 200)
        XCTAssertEqual(image.cgImage?.width, 16)
        XCTAssertEqual(image.cgImage?.height, 32)
        XCTAssertEqual(image.imageOrientation, .up)
    }

    func testZeroIntensityIgnoresPresetAndControls() async throws {
        let data = try fixture()
        let renderer = StyleRenderer()
        let natural = try await renderer.preview(data: data, recipe: StyleRecipe(intensity: 0))
        let alternate = try await renderer.preview(
            data: data,
            recipe: StyleRecipe(preset: .mono, tone: 1, warmth: -1, color: 1, intensity: 0)
        )
        XCTAssertEqual(try XCTUnwrap(natural.pngData()), try XCTUnwrap(alternate.pngData()))
    }

    func testExportCanDecodeAndRetainsUprightDimensions() async throws {
        let data = try fixture(orientation: 6)
        let exported = try await StyleRenderer().export(data: data, recipe: StyleRecipe(preset: .amber))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(exported.data as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(image.width, 16)
        XCTAssertEqual(image.height, 32)
        XCTAssertTrue(["heic", "jpg"].contains(exported.fileExtension))
    }

    func testRecipeUpdatesDoNotModifyOriginalBytes() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let store = PhotoStore(baseDirectory: base)
        let original = try fixture()
        let encoder = JSONEncoder()
        let record = try await store.create(original: original, recipe: encoder.encode(StyleRecipe()))
        try await store.updateRecipe(encoder.encode(StyleRecipe(preset: .cool)), for: record)
        let unchanged = try await store.originalData(for: record)
        XCTAssertEqual(unchanged, original)
        let records = try await store.records()
        XCTAssertEqual(records.map(\.id), [record.id])
        let recipe = try await store.recipeData(for: record)
        XCTAssertEqual(try JSONDecoder().decode(StyleRecipe.self, from: recipe).preset, .cool)
    }

    func testFrameworkIncludesProfileDirectories() throws {
        let bundle = try XCTUnwrap(Bundle.allFrameworks.first {
            $0.bundleURL.lastPathComponent == "StylePortCore.framework"
        })
        for name in ["45-15", "48-12"] {
            XCTAssertNotNil(bundle.url(forResource: "manifest", withExtension: "json",
                                       subdirectory: "Profiles/\(name)"))
            XCTAssertNotNil(bundle.url(forResource: "ftyp", withExtension: "bin",
                                       subdirectory: "Profiles/\(name)"))
        }
        XCTAssertFalse(StylePorter.version.isEmpty)
    }

    private func fixture(orientation: Int = 1) throws -> Data {
        let width = 32
        let height = 16
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                pixels[i] = UInt8(x * 7)
                pixels[i + 1] = UInt8(y * 13)
                pixels[i + 2] = UInt8((x + y) * 4)
            }
        }
        let provider = try XCTUnwrap(CGDataProvider(data: Data(pixels) as CFData))
        let image = try XCTUnwrap(CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        ))
        let output = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(output, UTType.tiff.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, [kCGImagePropertyOrientation: orientation] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return output as Data
    }
}
