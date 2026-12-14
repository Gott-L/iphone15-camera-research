import AVFoundation
import Photos
import CoreGraphics
import CoreImage
import CryptoKit
import Foundation
import ImageIO
import StylePortCore
import UniformTypeIdentifiers
import UIKit
import XCTest
@testable import PaletteCamera

final class PaletteCameraTests: XCTestCase {
    func testSystemLowLightUsesHardwareBounds() {
        let normal = CMTime(value:1,timescale:30)
        let hardware = CMTime(value:1,timescale:4)
        let half = CMTime(value:1,timescale:2)
        XCTAssertEqual(LowLightExposure.limit(current:normal,minTime:normal,maxTime:hardware),hardware)
        XCTAssertEqual(LowLightExposure.limit(current:normal,minTime:normal,maxTime:CMTime(value:2,timescale:1)),half)
        XCTAssertNil(LowLightExposure.limit(current:half,minTime:normal,maxTime:half))
        XCTAssertNil(LowLightExposure.limit(current:.invalid,minTime:normal,maxTime:hardware))
        XCTAssertNil(LowLightExposure.limit(current:normal,minTime:half,maxTime:normal))
    }

    func testSweepRepairRejectsNonPhoto() {
        XCTAssertThrowsError(try StylePorter.repairingPanoramaField(Data("not a photo".utf8)))
    }

    func testStillCandidatesDoNotEquateDifferentAssetsOrDates() {
        var ledger = StyleBatchLedger()
        for (key,source,output,bytes) in [("1","a","b",10),("2","a","b",10),("3","a","c",20),
                                           ("4","a","d",10),("5","x","y",10),("6","a","a",10)] {
            ledger.receipts[key] = StyleBatchReceipt(sourceIdentifier:source,sourceKey:key,status:"converted",
                                                      outputIdentifier:output,detail:"",bytes:bytes)
        }
        XCTAssertEqual(ledger.stillCandidates(source:"a",excluding:"4",bytes:10),["b"])
        XCTAssertTrue(ledger.stillCandidates(source:"x",excluding:"5",bytes:10).isEmpty)
    }

    func testAppleReturnNeedsDepartureAndRecentSource() {
        let now = Date()
        var trip = AppleCameraVisit(started:now)
        let end = now.addingTimeInterval(9)
        XCTAssertFalse(trip.valid(at:end))
        trip.departed = true
        XCTAssertTrue(trip.contains(now.addingTimeInterval(4),until:end))
        XCTAssertFalse(trip.contains(now.addingTimeInterval(-1),until:end))
        XCTAssertFalse(trip.contains(now.addingTimeInterval(10),until:end))
        XCTAssertFalse(trip.contains(nil,until:end))
        XCTAssertFalse(trip.valid(at:now.addingTimeInterval(601)))
        XCTAssertFalse(trip.valid(at:now.addingTimeInterval(-1)))
    }

    func testAppleReturnExcludesUnsupportedMedia() {
        XCTAssertTrue(AppleCameraVisit.eligible([.photoHDR]))
        XCTAssertFalse(AppleCameraVisit.eligible([.photoLive,.photoHDR]))
        XCTAssertFalse(AppleCameraVisit.eligible(.photoScreenshot))
        XCTAssertFalse(AppleCameraVisit.eligible(.photoPanorama))
    }

    func testPanoramaNeutralTransformUsesValidatedStillProfile() throws {
        let field = try StylePorter.neutralStillField()
        XCTAssertEqual(field.count,51840)
        let values = field.withUnsafeBytes { raw in
            (0..<25920).map { raw.loadUnaligned(fromByteOffset:$0*2,as:UInt16.self) }
        }
        XCTAssertEqual(Set(values),Set<UInt16>([0,0x3c00]))
        XCTAssertEqual(values.filter {$0 == 0x3c00}.count,2592)
    }

    func testNightNeedsActualCameraSupport() {
        XCTAssertFalse(SystemStillMode.supportsNight(["captureMode":0]))
        XCTAssertFalse(SystemStillMode.supportsNight(["isNightModeSupported":true,"isBackNightModeSupported":false]))
        XCTAssertTrue(SystemStillMode.supportsNight(["isNightModeSupported":true,"isBackNightModeSupported":true]))
    }

    func testSystemCaptureModeRejectsUnconfirmedSwitch() {
        XCTAssertFalse(SystemStillMode.panorama.isReady([:]))
        XCTAssertFalse(SystemStillMode.panorama.isReady(["captureMode":0]))
        XCTAssertTrue(SystemStillMode.panorama.isReady(["captureMode":3]))
        XCTAssertTrue(SystemStillMode.night.isReady(["captureMode":0]))
        XCTAssertFalse(SystemStillMode.night.isReady(["captureMode":3]))
    }

    func testSystemCaptureRejectsNonImagesAndRemoteURLs() {
        XCTAssertNil(SystemStillReceiver.resource(URL(string:"https://example.org/test.heic")!))
        XCTAssertNil(SystemStillReceiver.resource(Data(repeating:0,count:4096)))
        XCTAssertThrowsError(try SystemStillRenderer.dimensions(Data()))
    }

    func testSpatialWriterDrainsVideoWhenPCMIsBlocked() {
        var cursor = SpatialWriterCursor(count: 90, sound: true)
        for i in 0..<90 {
            let ready = cursor.ready(video: true, audio: i < 30)
            XCTAssertTrue(ready.video)
            XCTAssertEqual(cursor.advanceVideo(), i == 89)
            if ready.audio { XCTAssertFalse(cursor.advanceAudio()) }
        }
        XCTAssertFalse(cursor.finished)
        XCTAssertEqual(cursor.audio, 30)
        for i in 30..<90 {
            let ready = cursor.ready(video: true, audio: true)
            XCTAssertFalse(ready.video)
            XCTAssertTrue(ready.audio)
            XCTAssertEqual(cursor.advanceAudio(), i == 89)
        }
        XCTAssertTrue(cursor.finished)
    }

    func testSpatialWriterHandlesAudioLeadAndSilentMovie() {
        var cursor = SpatialWriterCursor(count: 30, sound: true)
        let idle = cursor.ready(video: false, audio: false)
        XCTAssertFalse(idle.video || idle.audio)
        for _ in 0..<30 { _ = cursor.advanceAudio() }
        XCTAssertFalse(cursor.ready(video: true, audio: true).audio)
        XCTAssertFalse(cursor.finished)
        var silent = SpatialWriterCursor(count: 30, sound: false)
        for _ in 0..<30 {
            XCTAssertFalse(silent.ready(video: true, audio: true).audio)
            _ = silent.advanceVideo()
        }
        XCTAssertTrue(silent.finished)
    }

    func testFailedStereoFitDistinguishesObstructionFromBlankWall() {
        XCTAssertEqual(StereoRectification.trainingFailure([3, 4, 2, 1, 1, 2]), .insufficientLight)
        XCTAssertEqual(StereoRectification.trainingFailure([181, 183, 180]), .insufficientTexture)
        XCTAssertEqual(StereoRectification.trainingFailure([]), .insufficientTexture)
    }

    func testFullResolutionWideImportKeepsEdgeTiles() throws {
        // 13 columns, four rows. Old 48-tile budget would truncate this panorama.
        let width = 6146, height = 1538
        let ctx = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        ctx.setFillColor(UIColor.red.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let data = try RasterImport.heic(from: XCTUnwrap(ctx.makeImage()), captureDate: nil, fullResolution: true)
        let src = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any])
        XCTAssertEqual(props[kCGImagePropertyPixelWidth] as? Int, width)
        XCTAssertEqual(props[kCGImagePropertyPixelHeight] as? Int, height)
    }

    func testStyledHDRKeepsNativeDifferencesBeyondWhite() throws {
        let space = try XCTUnwrap(CGColorSpace(name:CGColorSpace.extendedLinearSRGB))
        let size = CGSize(width:2,height:1)
        let bounds = CGRect(origin:.zero,size:size)
        func image(_ rgba: [Float]) -> CIImage {
            let data = rgba.withUnsafeBytes { Data($0) }
            return CIImage(bitmapData:data, bytesPerRow:32, size:size, format:.RGBAf, colorSpace:space)
        }
        let base = image([1,1,1,1, 1,1,1,1])
        let nativeHDR = image([3.8,3.8,3.8,1, 4.2,4.2,4.2,1])
        let styled = image([0.8,0.72,0.64,1, 0.8,0.72,0.64,1])
        let result = try XCTUnwrap(CameraStyleRendering.inheritCaptureGain(styled, cameraBase:base, cameraHDR:nativeHDR))
        let context = CIContext(options:[.workingColorSpace:space])
        var values = Array(repeating:Float.zero,count:8)
        values.withUnsafeMutableBytes { storage in
            context.render(result,toBitmap:storage.baseAddress!,rowBytes:32,bounds:bounds,format:.RGBAf,colorSpace:space)
        }
        XCTAssertEqual(values[0],3.04,accuracy:0.012)
        XCTAssertEqual(values[4],3.36,accuracy:0.012)
        XCTAssertEqual(values[6],2.688,accuracy:0.012)
        XCTAssertEqual(values[7],1,accuracy:0.001)
        let renderer = CameraStyleRendering()
        let same = try XCTUnwrap(renderer.captureGainReadbackError(result, expected: result))
        XCTAssertLessThanOrEqual(same, 1)
        let clipped = image([1,1,1,1, 3.36,3.02,2.69,1])
        let clippedError = try XCTUnwrap(renderer.captureGainReadbackError(clipped, expected: result))
        XCTAssertGreaterThan(clippedError, 1)
    }

    func testCaptureStyleChangesOnlyCastAndControls() throws {
        let source: [String: Any] = ["0": 1, "1": 0, "2": 0, "3": 1, "4": 1, "5": 1, "6": 4, "7": 0,
                                     "extra": Data([10, 20])]
        let data = try PropertyListSerialization.data(fromPropertyList: source, format: .binary, options: 0)
        for (name, tag) in [("Colorful", 8), ("Neutral", 2), ("DreamyHues", 12)] {
            let look = try XCTUnwrap(CapturedPhotoStyle(name: name, tone: -0.3, color: 0.33, intensity: 0.8))
            let record = try look.applying(to: data)
            let fields = try XCTUnwrap(PropertyListSerialization.propertyList(from: record, format: nil) as? [String: Any])
            XCTAssertEqual(fields["4"] as? Int, tag)
            for (key, value) in [("1", -0.3), ("2", 0.33), ("3", 0.8)] {
                XCTAssertEqual(try XCTUnwrap(fields[key] as? NSNumber).doubleValue, value, accuracy: 0.00001)
            }
            for key in ["0", "5", "6", "7"] { XCTAssertEqual(fields[key] as? Int, source[key] as? Int) }
            XCTAssertEqual(fields["extra"] as? Data, Data([10, 20]))
        }
        XCTAssertNil(CapturedPhotoStyle(name: "Dreamy", tone: 0, color: 0, intensity: 1))
    }
    func testLiveFaceRoundTripRejectsDriftAndDisjointRegions() {
        let face = CGRect(x: 0.2, y: 0.3, width: 0.3, height: 0.3)
        XCTAssertEqual(LiveFaceReference.overlap(face, face), 1, accuracy: 0.0001)
        XCTAssertEqual(LiveFaceReference.overlap(face, face.offsetBy(dx: 0.1, dy: 0)), 0.5, accuracy: 0.0001)
        XCTAssertEqual(LiveFaceReference.overlap(face, face.offsetBy(dx: 0.5, dy: 0)), 0)
    }
    func testMovieTrackRotationMapsCoreImagePixelsToDisplayedCoordinates() {
        let size = CGSize(width: 400, height: 300)
        let track = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 300, ty: 0)
        let transform = CameraStyleRendering.coreImageDisplayTransform(size: size, track: track)
        // Stored top-left becomes the displayed top-right when rotated clockwise.
        XCTAssertEqual(CGPoint(x: 0, y: 300).applying(transform), CGPoint(x: 300, y: 400))
        XCTAssertEqual(CGPoint(x: 400, y: 0).applying(transform), .zero)
        XCTAssertEqual(CameraStyleRendering.coreImageDisplayTransform(size: size, track: .identity), .identity)
    }

    func testLiveStyleCoefficientsFollowTheTargetFrames() throws {
        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource:"landscape-motion",
            withExtension:"mov", subdirectory:"Fixtures"))
        let original = try Data(contentsOf:fixture)
        let coefficients = (1...4).map { Data(repeating:UInt8($0), count:2304) }
        let patched = try LivePhotoVideo.add(.styleInfo, to:original, linearThumbnail:nil, frameCoefficients:coefficients).0
        XCTAssertTrue(try LivePhotoVideo.preservesOriginalMedia(original,in:patched))
        XCTAssertTrue(try LivePhotoVideo.containsFrameCoefficients(coefficients,in:patched))
        XCTAssertFalse(try LivePhotoVideo.containsFrameCoefficients(Array(coefficients.reversed()),in:patched))
        XCTAssertThrowsError(try LivePhotoVideo.add(.styleInfo,to:original,linearThumbnail:nil,
                                                      frameCoefficients:Array(coefficients.dropLast())))
    }

    func testLiveSkinTrackKeepsMovingMasksAndOriginalMedia() throws {
        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "landscape-motion",
            withExtension: "mov", subdirectory: "Fixtures"))
        let original = try Data(contentsOf: fixture)
        XCTAssertEqual(try LivePhotoVideo.frameCount(of: original), 4)
        func halfMask(right: Bool) throws -> CGImage {
            let canvas = try XCTUnwrap(CGContext(data: nil, width: 256, height: 192, bitsPerComponent: 8,
                bytesPerRow: 256, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
            canvas.setFillColor(gray: 0, alpha: 1)
            canvas.fill(CGRect(x: 0, y: 0, width: 256, height: 192))
            canvas.setFillColor(gray: 1, alpha: 1)
            canvas.fill(CGRect(x: right ? 128 : 0, y: 0, width: 128, height: 192))
            return try XCTUnwrap(canvas.makeImage())
        }
        XCTAssertNil(try PortraitSkinMask.encodeLiveTrack([nil, nil]))
        let skin = try XCTUnwrap(PortraitSkinMask.encodeLiveTrack([halfMask(right: false), halfMask(right: true)]))
        let (saved, _) = try LivePhotoVideo.add(.mattes, to: original, linearThumbnail: nil, skinMatte: skin)
        XCTAssertTrue(try LivePhotoVideo.containsSkinMatte(skin, in: saved))
        XCTAssertTrue(try LivePhotoVideo.preservesOriginalMedia(original, in: saved))
        let shorter = try XCTUnwrap(PortraitSkinMask.encodeLiveTrack([halfMask(right: true)]))
        XCTAssertThrowsError(try LivePhotoVideo.add(.mattes, to: original, linearThumbnail: nil, skinMatte: shorter))
        XCTAssertEqual(try LivePhotoVideo.add(.mattes, to: saved, linearThumbnail: nil, skinMatte: shorter).0, saved)
        let attachment = XCTAttachment(data: saved, uniformTypeIdentifier: UTType.quickTimeMovie.identifier)
        attachment.name = "moving-skin-matte.mov"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testLandscapeLivePhotoKeepsAuxiliaryPicturesInStoredOrientation() async throws {
        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "landscape-motion",
            withExtension: "mov", subdirectory: "Fixtures"))
        let input = try Data(contentsOf: fixture)
        let thumb = try await LinearThumbnailEncoder.encode(videoURL: fixture)
        let result = try LivePhotoVideo.add(.style, to: input, linearThumbnail: thumb).0
        XCTAssertTrue(try LivePhotoVideo.containsLinearThumbnail(thumb, in: result))
        XCTAssertTrue(try LivePhotoVideo.preservesOriginalMedia(input, in: result))
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: temp) }
        try result.write(to: temp)
        let tracks = try await AVURLAsset(url: temp).loadTracks(withMediaType: AVMediaType(rawValue: "auxv"))
        XCTAssertEqual(tracks.count, 4)
        for track in tracks {
            let orientation = try await track.load(.preferredTransform)
            XCTAssertEqual(orientation, .identity)
        }
    }

    func testMovieStyleUpdateKeepsMetadataWidthAndCanBeReversed() throws {
        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "landscape-motion",
            withExtension: "mov", subdirectory: "Fixtures"))
        let input = try Data(contentsOf: fixture)
        let bundle = try XCTUnwrap(Bundle(identifier: "local.palettecamera.StylePortCore"))
        let template = try XCTUnwrap(bundle.url(forResource: "template", withExtension: "mov",
                                                subdirectory: "Profiles/live-photo-video"))
        let styled = try Data(contentsOf: template)
        let colorful = try XCTUnwrap(CapturedPhotoStyle(name: "Colorful", tone: -0.3, color: 0.33, intensity: 1))
        let standard = try XCTUnwrap(CapturedPhotoStyle(name: "Standard", tone: 0, color: 0, intensity: 1))
        XCTAssertThrowsError(try LivePhotoVideo.settingCaptureStyle(colorful, bypassed: true, in: input))
        let updated = try LivePhotoVideo.settingCaptureStyle(colorful, bypassed: true, in: styled)
        let unbypassed = try LivePhotoVideo.settingCaptureStyle(colorful, bypassed: false, in: styled)
        XCTAssertNotEqual(updated, styled)
        XCTAssertEqual(updated.count, styled.count)
        XCTAssertEqual(zip(updated, unbypassed).filter { $0.0 != $0.1 }.count, 1)
        XCTAssertEqual(try LivePhotoVideo.parts(of: styled), try LivePhotoVideo.parts(of: updated))
        XCTAssertEqual(try LivePhotoVideo.settingCaptureStyle(standard, bypassed: true, in: updated), styled)
    }

    func testUnstyledLiveMotionRetainsZeroIntensityCaptureRecipe() async throws {
        let source = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "landscape-motion",
            withExtension: "mov", subdirectory: "Fixtures"))
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let output = directory.appending(path: "styled.mov", directoryHint: .notDirectory)
        let style = try XCTUnwrap(CapturedPhotoStyle(name: "Colorful", tone: -0.3, color: 0.33, intensity: 0))
        let defaultStyle = try XCTUnwrap(CapturedPhotoStyle(name: "Standard", tone: 0, color: 0, intensity: 1))
        try await SystemPhotos.prepareStyledLiveMovie(source: source, target: output,
                                                      captureStyle: style, bypassed: true)
        let movie = try Data(contentsOf: output)
        XCTAssertEqual(movie, try LivePhotoVideo.settingCaptureStyle(style, bypassed: true, in: movie))
        XCTAssertNotEqual(movie, try LivePhotoVideo.settingCaptureStyle(defaultStyle, bypassed: true, in: movie))
        XCTAssertTrue(try LivePhotoVideo.preservesOriginalMedia(Data(contentsOf: source), in: movie))
    }

    func testSpatialDistortionTableAllowsLargeUltraWideEdgeGain() {
        XCTAssertTrue(StereoRectification.validDistortionTable([0, -0.01, 0.44, 1.18, 9.44, 0]))
        XCTAssertFalse(StereoRectification.validDistortionTable([0, -1, 0]))
        XCTAssertFalse(StereoRectification.validDistortionTable([0, .infinity, 0]))
    }

    func testSpatialAlignmentRejectsVerticalDisparityAndReversedEyes() {
        let width = 320, height = 240
        var state: UInt32 = 1
        let texture = (0..<(width * height)).map { _ in
            state = state &* 1_664_525 &+ 1_013_904_223
            return UInt8(truncatingIfNeeded: state >> 24)
        }
        func shiftedDown(_ vertical: Int) -> [UInt8] {
            (0..<(width * height)).map { i in
                let x = min(i % width + 14, width - 1)
                let y = max(i / width - vertical, 0)
                return texture[y * width + x]
            }
        }
        let aligned = shiftedDown(0)
        let registered = StereoAlignment.measure(texture, aligned, width: width, height: height)
        XCTAssertTrue(registered.accepted)
        let reversed = StereoAlignment.measure(aligned, texture, width: width, height: height)
        XCTAssertGreaterThanOrEqual(reversed.matches, 30)
        XCTAssertLessThan(reversed.correctlyOrderedFraction, 0.1)
        XCTAssertFalse(reversed.accepted)
        let shifted = StereoAlignment.measure(texture, shiftedDown(4), width: width, height: height)
        XCTAssertEqual(shifted.medianVertical, 4)
        XCTAssertFalse(shifted.accepted)
    }

    func testSpatialHEICRoundTripsTwoEyesAndGroup() throws {
        guard #available(iOS 18, *) else { throw XCTSkip("Spatial HEIC encoding needs iOS 18") }
        let size = CGRect(x: 0, y: 0, width: 256, height: 192)
        let context = CIContext()
        func eye(_ offset: Int) throws -> CGImage {
            let stripe = CIImage(color: .white).cropped(to: CGRect(x: offset, y: 0, width: 36, height: 192))
            let field = stripe.composited(over: CIImage(color: .black)).cropped(to: size)
            return try XCTUnwrap(context.createCGImage(field, from: size))
        }
        let left = try eye(108), right = try eye(96)
        let matrix: [Double] = [210,0,128,0,210,96,0,0,1]
        XCTAssertThrowsError(try SpatialPhotoEncoder.encode(left: left, right: right, baselineMM: 0, intrinsics: matrix))
        let data = try SpatialPhotoEncoder.encode(left: left, right: right, baselineMM: 12, intrinsics: matrix)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        XCTAssertEqual(CGImageSourceGetCount(source), 2)
        var centers: [Double] = []
        for i in 0..<2 {
            let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, i, nil))
            XCTAssertEqual(image.width, 256)
            var rgb = [UInt8](repeating: 0, count: 256 * 4)
            rgb.withUnsafeMutableBytes {
                context.render(CIImage(cgImage: image), toBitmap: $0.baseAddress!, rowBytes: 256 * 4,
                               bounds: CGRect(x: 0, y: 92, width: 256, height: 1), format: .RGBA8,
                               colorSpace: CGColorSpaceCreateDeviceRGB())
            }
            let bright = (0..<256).filter { rgb[$0 * 4] > 200 }
            XCTAssertGreaterThan(bright.count, 25)
            centers.append(Double(bright.reduce(0,+)) / Double(max(1, bright.count)))
        }
        XCTAssertEqual(centers[0] - centers[1], 12, accuracy: 1.0)
    }

    func testNativeStyledCaptureIsEditableAndKeepsItsRenderedPixels() throws {
        let original = try fixture(orientation: 6)
        let rendered = try CameraStyleRendering().still(original, selection: .init(tone: 0.45),
                                                       nativeCapture: true, mainCamera: true)
        let photo = try StyleBatchConversion.convert(rendered, date: nil, preservePhotoGraph: true)
        XCTAssertEqual(StylePorter.eligibility(of: photo.data, allowSDR: true), .addTexture)
        XCTAssertEqual(try StyleBatchConversion.pixelSignature(photo.data),
                       try StyleBatchConversion.pixelSignature(rendered))
    }

    func testPortraitDisparityRotatesWithEditableStill() throws {
        let context = CIContext()
        let space = CGColorSpaceCreateDeviceRGB()
        let bounds = CGRect(x: 0, y: 0, width: 320, height: 192)
        let background = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5)).cropped(to: bounds)
        let values: [Float] = (0..<(160 * 96)).map { index in
            let left = index % 160 < 80, top = index / 160 < 48
            return (left ? 0.2 : 0.6) + (top ? 0 : 0.15)
        }
        let xmp = """
        <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
        <rdf:Description rdf:about="" xmlns:d="http://ns.apple.com/depthData/1.0/"
        d:DepthDataVersion="65541" d:Quality="high" d:Accuracy="relative" d:Filtered="True"/>
        </rdf:RDF></x:xmpmeta>
        """
        let description: [CFString: Any] = [kCGImagePropertyWidth: 160, kCGImagePropertyHeight: 96,
            kCGImagePropertyBytesPerRow: 160 * MemoryLayout<Float>.size,
            kCGImagePropertyPixelFormat: kCVPixelFormatType_DisparityFloat32]
        let map: [CFString: Any] = [kCGImageAuxiliaryDataInfoData: values.withUnsafeBytes { Data($0) },
            kCGImageAuxiliaryDataInfoDataDescription: description,
            kCGImageAuxiliaryDataInfoMetadata: try XCTUnwrap(CGImageMetadataCreateFromXMPData(Data(xmp.utf8) as CFData))]
        func info(_ data: Data, type: CFString = kCGImageAuxiliaryDataTypeDisparity) throws -> CFDictionary {
            let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
            return try XCTUnwrap(CGImageSourceCopyAuxiliaryDataInfoAtIndex(source,
                CGImageSourceGetPrimaryImageIndex(source), type))
        }
        let original = NSMutableData()
        let writer = try XCTUnwrap(CGImageDestinationCreateWithData(original, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(writer, try XCTUnwrap(context.createCGImage(background, from: bounds)),
                                   [kCGImagePropertyOrientation: 6] as CFDictionary)
        CGImageDestinationAddAuxiliaryDataInfo(writer, kCGImageAuxiliaryDataTypeDisparity, map as CFDictionary)
        let matteTypes = [(kCGImageAuxiliaryDataTypePortraitEffectsMatte, "portraitEffectsMatte", "PortraitEffectsMatteVersion", 65537),
                          (kCGImageAuxiliaryDataTypeSemanticSegmentationSkinMatte, "semanticSegmentationMatte", "SemanticSegmentationMatteVersion", 65536)]
        for (index, spec) in matteTypes.enumerated() {
            let (type, namespace, tag, version) = spec
            let xml = """
            <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
            <rdf:Description rdf:about="" xmlns:m="http://ns.apple.com/\(namespace)/1.0/" m:\(tag)="\(version)"/>
            </rdf:RDF></x:xmpmeta>
            """
            let description: [CFString: Any] = [kCGImagePropertyWidth: 160, kCGImagePropertyHeight: 96,
                kCGImagePropertyBytesPerRow: 160, kCGImagePropertyPixelFormat: kCVPixelFormatType_OneComponent8]
            let mask: [CFString: Any] = [kCGImageAuxiliaryDataInfoData: Data(values.map { UInt8((index == 0 ? $0 : 1 - $0) * 255) }),
                kCGImageAuxiliaryDataInfoDataDescription: description,
                kCGImageAuxiliaryDataInfoMetadata: try XCTUnwrap(CGImageMetadataCreateFromXMPData(Data(xml.utf8) as CFData))]
            CGImageDestinationAddAuxiliaryDataInfo(writer, type, mask as CFDictionary)
        }
        XCTAssertTrue(CGImageDestinationFinalize(writer))

        func depth(_ data: Data) throws -> AVDepthData {
            let dictionary = try info(data) as NSDictionary
            return try AVDepthData(fromDictionaryRepresentation: XCTUnwrap(dictionary as? [AnyHashable: Any]))
        }
        func probes(_ depth: AVDepthData) throws -> [Float] {
            let buffer = depth.converting(toDepthDataType: kCVPixelFormatType_DisparityFloat32).depthDataMap
            let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
            XCTAssertEqual(width, 96)
            XCTAssertEqual(height, 160)
            XCTAssertEqual(CVPixelBufferLockBaseAddress(buffer, .readOnly), kCVReturnSuccess)
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: Float.self)
            let stride = CVPixelBufferGetBytesPerRow(buffer) / MemoryLayout<Float>.size
            return [height / 4, 3 * height / 4].flatMap { y in
                [width / 4, 3 * width / 4].map { x in base[y * stride + x] }
            }
        }
        let expected = try probes(depth(original as Data).applyingExifOrientation(.right))
        XCTAssertGreaterThan(try XCTUnwrap(expected.max()) - XCTUnwrap(expected.min()), 0.1)
        let rendered = try CameraStyleRendering().still(original as Data, selection: .init(tone: 0.35), nativeCapture: true)
        let editable = try StyleBatchConversion.convert(rendered, date: nil, preservePhotoGraph: true)
        XCTAssertEqual(StylePorter.eligibility(of: editable.data, allowSDR: true), .addTexture)
        for (before, after) in zip(expected, try probes(depth(editable.data))) {
            XCTAssertEqual(after, before, accuracy: 0.03)
        }
        let neutral = try CameraStyleRendering().still(rendered, selection: .init(), nativeCapture: true)
        XCTAssertEqual(neutral, rendered, "A centered standard portrait must keep its entire capture graph")
        func maskProbes(_ data: Data, type: CFString, orientation: CGImagePropertyOrientation) throws -> [Int] {
            let dictionary = try XCTUnwrap((try info(data, type: type) as NSDictionary) as? [AnyHashable: Any])
            let buffer: CVPixelBuffer
            if type == kCGImageAuxiliaryDataTypePortraitEffectsMatte {
                buffer = try AVPortraitEffectsMatte(fromDictionaryRepresentation: dictionary).applyingExifOrientation(orientation).mattingImage
            } else {
                buffer = try AVSemanticSegmentationMatte(fromImageSourceAuxiliaryDataType: type, dictionaryRepresentation: dictionary)
                    .applyingExifOrientation(orientation).mattingImage
            }
            let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
            XCTAssertEqual(width, 96)
            XCTAssertEqual(height, 160)
            XCTAssertEqual(CVPixelBufferGetPixelFormatType(buffer), kCVPixelFormatType_OneComponent8)
            XCTAssertEqual(CVPixelBufferLockBaseAddress(buffer, .readOnly), kCVReturnSuccess)
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
            return [height / 4, 3 * height / 4].flatMap { y in
                [width / 4, 3 * width / 4].map { x in Int(base[y * CVPixelBufferGetBytesPerRow(buffer) + x]) }
            }
        }
        for (type, _, _, _) in matteTypes {
            let expectedMask = try maskProbes(original as Data, type: type, orientation: .right)
            XCTAssertGreaterThan(try XCTUnwrap(expectedMask.max()) - XCTUnwrap(expectedMask.min()), 80)
            let finalMask = try maskProbes(editable.data, type: type, orientation: .up)
            for (a, b) in zip(expectedMask, finalMask) { XCTAssertLessThanOrEqual(abs(a - b), 4) }
        }
    }

    func testSkinProtectionIsLimitedToTheMatte() throws {
        let extent = CGRect(x: 0, y: 0, width: 8, height: 4)
        let styled = CIImage(color: CIColor(red: 0.7, green: 0.2, blue: 0.1)).cropped(to: extent)
        let baseline = CIImage(color: CIColor(red: 0.45, green: 0.31, blue: 0.24)).cropped(to: extent)
        let mask = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 4, height: 4))
            .composited(over: CIImage(color: .black).cropped(to: extent))
        let result = CameraStyleRendering.protectSkin(styled, baseline: baseline, mask: mask)
        let context = CIContext()
        let colorSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        func rgb(_ image: CIImage, at x: CGFloat) -> [UInt8] {
            var values = [UInt8](repeating: 0, count: 4)
            values.withUnsafeMutableBytes { bytes in
                context.render(image, toBitmap: bytes.baseAddress!, rowBytes: 4,
                               bounds: CGRect(x: x, y: 1, width: 1, height: 1), format: .RGBA8, colorSpace: colorSpace)
            }
            return Array(values.prefix(3))
        }
        XCTAssertEqual(rgb(result, at: 6), rgb(styled, at: 6))
        XCTAssertLessThan(rgb(result, at: 1)[0], rgb(styled, at: 1)[0])
        XCTAssertGreaterThan(rgb(result, at: 1)[0], rgb(baseline, at: 1)[0])
    }

    func testNativeDenoisingChangesFineNoiseWithoutCropping() throws {
        let filter = CIFilter.checkerboardGenerator()
        filter.color0 = CIColor(red: 0.46, green: 0.46, blue: 0.46)
        filter.color1 = CIColor(red: 0.50, green: 0.50, blue: 0.50)
        filter.width = 1
        filter.sharpness = 1
        let extent = CGRect(x: 0, y: 0, width: 32, height: 32)
        let image = try XCTUnwrap(filter.outputImage).cropped(to: extent)
        let cleaned = CameraStyleRendering.denoise(image, level: 0.035)
        let context = CIContext()
        func sample(_ image: CIImage) -> [UInt8] {
            var bytes = [UInt8](repeating: 0, count: 32 * 32 * 4)
            bytes.withUnsafeMutableBytes {
                context.render(image, toBitmap: $0.baseAddress!, rowBytes: 32 * 4,
                               bounds: extent, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
            }
            return bytes
        }
        XCTAssertEqual(cleaned.extent, image.extent)
        XCTAssertNotEqual(sample(cleaned), sample(image))
    }

    func testStandardPaletteChangesMidtonesAndChromaIndependently() throws {
        let renderer = CameraStyleRendering()
        let context = CIContext()
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        func rgb(_ color: CIColor, _ look: CameraStyleSelection) throws -> [Int] {
            let result = try renderer.styled(CIImage(color: color), with: look)
            var rgba = [UInt8](repeating: 0, count: 4)
            rgba.withUnsafeMutableBytes { ptr in
                context.render(result, toBitmap: ptr.baseAddress!, rowBytes: 4,
                               bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBA8, colorSpace: space)
            }
            return rgba.prefix(3).map(Int.init)
        }
        let gray = CIColor(red: 0.5, green: 0.5, blue: 0.5)
        let mid = try rgb(gray, .init())[0]
        XCTAssertGreaterThan(try rgb(gray, .init(tone: 0.72))[0], mid + 12)
        XCTAssertLessThan(try rgb(gray, .init(tone: -0.72))[0], mid - 12)
        let sample = CIColor(red: 0.68, green: 0.48, blue: 0.33)
        let neutral = try rgb(sample, .init())
        let vivid = try rgb(sample, .init(color: 0.65))
        let mono = try rgb(sample, .init(color: -1))
        XCTAssertGreaterThan(vivid[0] - vivid[2], neutral[0] - neutral[2] + 8)
        XCTAssertLessThanOrEqual((mono.max() ?? 0) - (mono.min() ?? 0), 1)
        XCTAssertEqual(try rgb(sample, .init(tone: 1, color: 1, intensity: 0)), neutral)
    }
    @MainActor
    func testStyledPreviewLayerCoversCameraAndClearsOnReset() throws {
        let view = CameraPreview.PreviewView(frame: CGRect(x: 0, y: 0, width: 240, height: 320))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(fixture() as CFData, nil))
        let frame = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        view.layoutSubviews()
        let siblings = try XCTUnwrap(view.layer.sublayers)
        XCTAssertTrue(siblings.first === view.previewLayer)
        let styleLayer = try XCTUnwrap(siblings.last)
        XCTAssertFalse(styleLayer === view.previewLayer)
        XCTAssertEqual(styleLayer.frame, view.previewLayer.frame)
        XCTAssertTrue(styleLayer.isHidden)

        view.showSoftwareStyle = true
        view.showStyledFrame(frame)
        XCTAssertFalse(styleLayer.isHidden)
        XCTAssertNotNil(styleLayer.contents)
        view.showFocus(at: CGPoint(x: 100, y: 100), locked: true)
        XCTAssertFalse(view.layer.sublayers?.last === styleLayer)
        view.showStyledFrame(nil)
        XCTAssertTrue(styleLayer.isHidden)
        XCTAssertNil(styleLayer.contents)
    }

    func testMonochromePresetsRemoveChromaAtFullStrength() throws {
        let source = CIImage(color: CIColor(red: 0.9, green: 0.35, blue: 0.1))
        let bounds = CGRect(x: 0, y: 0, width: 1, height: 1)
        let colorSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = CIContext()
        func channelSpread(cast: String, intensity: Double) throws -> Int {
            let output = try CameraStyleRendering.finishColor(source, with: .init(cast: cast, intensity: intensity))
            var bytes = [UInt8](repeating: 0, count: 4)
            bytes.withUnsafeMutableBytes { buffer in
                guard let base = buffer.baseAddress else { return }
                context.render(output, toBitmap: base, rowBytes: 4, bounds: bounds, format: .RGBA8, colorSpace: colorSpace)
            }
            return Int(bytes.prefix(3).max() ?? 0) - Int(bytes.prefix(3).min() ?? 0)
        }
        let original = try channelSpread(cast: "Standard", intensity: 1)
        XCTAssertGreaterThan(original, 100)
        for cast in ["StarkBW", "LongGray"] {
            XCTAssertEqual(try channelSpread(cast: cast, intensity: 0), original)
            let partial = try channelSpread(cast: cast, intensity: 0.5)
            XCTAssertGreaterThan(partial, 1)
            XCTAssertLessThan(partial, original)
            XCTAssertLessThanOrEqual(try channelSpread(cast: cast, intensity: 1), 1)
        }
    }

    func testAppleHDRJPEGCanBecomeAnEditableHEICWithGainMap() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "apple_gainmap_v2", withExtension: "jpg", subdirectory: "Fixtures"))
        let original = try Data(contentsOf: url)
        XCTAssertNotNil(StyleBatchConversion.hdrGainMap(original), "Expected a real Apple JPEG gain map fixture")
        let result = try StyleBatchConversion.convert(original, date: nil)
        XCTAssertTrue(result.hdrPreserved)
        XCTAssertTrue(result.rasterConverted)
        XCTAssertNotNil(StyleBatchConversion.hdrGainMap(result.data))
        XCTAssertEqual(StylePorter.eligibility(of: result.data, allowSDR: true), .addTexture)
    }

    func testAdjustedLiveCoverKeepsCaptureGainMap() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "apple_gainmap_v2", withExtension: "jpg", subdirectory: "Fixtures"))
        let original = try Data(contentsOf: url)
        let look = CameraStyleSelection(tone: -0.3, color: 0.33)
        let region = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 16, height: 16))
        let protection = LiveSkinProtection(mask: region, face: nil, strength: 0.7)
        let cover = try CameraStyleRendering().still(original, selection: look, nativeCapture: true,
                                                      matchLiveMotion: true, liveSkin: protection)
        let styled = try StyleBatchConversion.convert(cover, date: nil, livePhoto: true, preservePhotoGraph: true)
        XCTAssertTrue(styled.hdrPreserved)
        XCTAssertNotNil(StyleBatchConversion.hdrGainMap(styled.data))
        if #available(iOS 18, *) {
            let hdr = try XCTUnwrap(CIImage(data: styled.data, options: [.expandToHDR: true]))
            XCTAssertGreaterThan(hdr.contentHeadroom, 1.01)
        }
    }

    func testNativeStillKeepsWideGamutEncoding() throws {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        let canvas = try XCTUnwrap(CGContext(data: nil, width: 512, height: 512, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: space,
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        canvas.setFillColor(try XCTUnwrap(CGColor(colorSpace: space, components: [1, 0.16, 0.1, 1])))
        canvas.fill(CGRect(x: 0, y: 0, width: 512, height: 512))
        let source = NSMutableData()
        let writer = try XCTUnwrap(CGImageDestinationCreateWithData(source, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(writer, try XCTUnwrap(canvas.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(writer))
        let result = try CameraStyleRendering().still(source as Data, selection: .init(tone: 0.05))
        let decoded = try XCTUnwrap(CIImage(data: result))
        XCTAssertEqual(decoded.colorSpace?.isWideGamutRGB, true)
        XCTAssertEqual(decoded.extent.size, CGSize(width: 512, height: 512))
    }

    func testHDRBracketRecoversClippedHighlightsAndUsesLongExposureForShadows() throws {
        let width = 96, height = 64
        let extent = CGRect(x: 0, y: 0, width: width, height: height)
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
        func frame(exposure: Float, noisyMiddle: Bool = false) -> CIImage {
            var samples: [Float] = []
            for y in 0..<height {
                for x in 0..<width {
                    let scene: Float = x < 24 ? 0.08 : x < 72 ? 0.25 + Float(y) * 0.003 : 1.6
                    let noise: Float = x < 24 && noisyMiddle ? 0.025 : 0
                    let value = min(1, scene * exposure + noise)
                    samples.append(contentsOf: [value, value, value, 1])
                }
            }
            return CIImage(bitmapData: samples.withUnsafeBytes { Data($0) }, bytesPerRow: width * 16,
                           size: extent.size, format: .RGBAf, colorSpace: space)
        }
        let result = try NativeHDRFusion.merge(short: frame(exposure: 0.5), middle: frame(exposure: 1, noisyMiddle: true),
                                              long: frame(exposure: 2), shortScale: 2, longScale: 0.5)
        let context = CIContext(options: [.workingColorSpace: space])
        func sample(_ image: CIImage, x: Int) -> Float {
            var pixels = [Float](repeating: 0, count: 4)
            pixels.withUnsafeMutableBytes {
                context.render(image, toBitmap: $0.baseAddress!, rowBytes: 16,
                               bounds: CGRect(x: x, y: height / 2, width: 1, height: 1), format: .RGBAf, colorSpace: space)
            }
            return pixels[0]
        }
        XCTAssertGreaterThan(result.headroom, 1.4)
        XCTAssertGreaterThan(sample(result.hdr, x: 84), 1.4)
        XCTAssertLessThan(sample(result.sdr, x: 84), 1)
        XCTAssertLessThan(sample(result.hdr, x: 12), 0.104)
        XCTAssertGreaterThan(sample(result.hdr, x: 12), 0.075)
    }

    func testHDRBracketKeepsThreeExposuresWhenProcessedFramesCompressHighlights() throws {
        let width = 96, height = 64
        let size = CGSize(width: width, height: height)
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
        func frame(exposure: Float, middle: Bool = false) -> CIImage {
            var samples: [Float] = []
            for y in 0..<height {
                for x in 0..<width {
                    let scene: Float = x < 24 ? 0.07 : x < 72 ? 0.24 + Float(y) * 0.002 : 0.76
                    let centerCorrection: Float = middle ? (x < 24 ? 0.025 : (x >= 72 ? -0.05 : 0)) : 0
                    let value = min(1, (scene + centerCorrection) * exposure)
                    samples.append(contentsOf: [value, value, value, 1])
                }
            }
            return CIImage(bitmapData: samples.withUnsafeBytes { Data($0) }, bytesPerRow: width * 16,
                           size: size, format: .RGBAf, colorSpace: space)
        }
        let result = try NativeHDRFusion.merge(short: frame(exposure: 0.5), middle: frame(exposure: 1, middle: true),
                                              long: frame(exposure: 2), shortScale: 2, longScale: 0.5)
        XCTAssertLessThan(result.mergedHighlight, 1)
        XCTAssertGreaterThan(result.headroom, 1.1)
        XCTAssertGreaterThan(result.shortContribution, 0.15)
        XCTAssertGreaterThan(result.longContribution, 0.15)
        XCTAssertEqual(result.highlightRendition, "adaptive-highlight-shoulder")
    }

    func testHDRBracketRejectsEqualLuminanceMotionAndKeepsStaticShadowDetail() throws {
        let width = 96, height = 64
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
        func frame(exposure: Float, kind: Int) -> CIImage {
            var samples: [Float] = []
            for y in 0..<height {
                for x in 0..<width {
                    let movingPatch = x < 20 && (26..<37).contains(y)
                    if movingPatch {
                        let green: Float = 0.28 * 0.2126 / 0.7152
                        samples.append(contentsOf: kind == 2 ? [0, green * exposure, 0, 1] : [0.28 * exposure, 0, 0, 1])
                    } else {
                        let scene: Float = x < 24 ? 0.079 : x < 72 ? 0.25 + Float(y) * 0.003 : 1.42
                        let noise: Float = x < 24 && kind == 1 ? (x.isMultiple(of: 2) ? 0.02 : -0.02) : 0
                        let value = min(1, scene * exposure + noise)
                        samples.append(contentsOf: [value, value, value, 1])
                    }
                }
            }
            return CIImage(bitmapData: samples.withUnsafeBytes { Data($0) }, bytesPerRow: width * 16,
                           size: CGSize(width: width, height: height), format: .RGBAf, colorSpace: space)
        }
        let result = try NativeHDRFusion.merge(short: frame(exposure: 0.5, kind: 0),
                                              middle: frame(exposure: 1, kind: 1), long: frame(exposure: 2, kind: 2),
                                              shortScale: 2, longScale: 0.5)
        let context = CIContext(options: [.workingColorSpace: space])
        func sample(x: Int, y: Int) -> [Float] {
            var pixels = [Float](repeating: 0, count: 4)
            pixels.withUnsafeMutableBytes {
                context.render(result.hdr, toBitmap: $0.baseAddress!, rowBytes: 16,
                               bounds: CGRect(x: x, y: y, width: 1, height: 1), format: .RGBAf, colorSpace: space)
            }
            return pixels
        }
        let moving = sample(x: 10, y: 31)
        XCTAssertEqual(moving[0], 0.28, accuracy: 0.005)
        XCTAssertLessThan(moving[1], 0.005)
        let staticNoise = abs(sample(x: 10, y: 15)[0] - sample(x: 11, y: 15)[0])
        XCTAssertLessThan(staticNoise, 0.025)
        XCTAssertGreaterThan(result.rejectedLongChromaFraction, 0.01)
        XCTAssertGreaterThan(result.longContribution, 0.1)
    }

    func testHDRHighlightMeterKeepsSmallLampAndIgnoresIsolatedHotPixel() {
        let width = 100, height = 100
        var peaks = [Float](repeating: 0.2, count: width * height)
        let lamp = 40 * width + 35
        for i in [lamp, lamp + 1, lamp + width, lamp + width + 1] { peaks[i] = 1.7 }
        peaks[10 * width + 10] = 3.8
        let meter = NativeHDRFusion.meteredHighlight(peaks, width: width, height: height)
        XCTAssertEqual(meter.high, 1.7, accuracy: 0.001)
        XCTAssertEqual(meter.median, 0.2, accuracy: 0.001)
    }

    func testHDRShadowCleanupAndSDRLampRolloffKeepEdgesAndHighlightDetail() throws {
        let width = 32, height = 16
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
        func image(reference: Bool) -> CIImage {
            var values: [Float] = []
            for y in 0..<height {
                for x in 0..<width {
                    let noise: Float = (x + y).isMultiple(of: 2) ? 0.005 : -0.005
                    let gray: Float
                    switch x {
                    case 0..<8: gray = 0.035 + noise
                    case 8..<16: gray = 0.105
                    case 16..<24: gray = reference ? 0.78 : 2.1
                    default: gray = reference ? 0.93 : 2.7
                    }
                    values.append(contentsOf: [gray, gray, gray, 1])
                }
            }
            return CIImage(bitmapData: values.withUnsafeBytes { Data($0) }, bytesPerRow: width * 16,
                           size: CGSize(width: width, height: height), format: .RGBAf, colorSpace: space)
        }
        let original = image(reference: false)
        let cleaned = try XCTUnwrap(NativeHDRFusion.cleanShadows(original))
        let sdr = try XCTUnwrap(NativeHDRFusion.renderSDR(cleaned, reference: image(reference: true)))
        let context = CIContext(options: [.workingColorSpace: space])
        func sample(_ image: CIImage, x: Int) -> Float {
            var pixels = [Float](repeating: 0, count: 4)
            pixels.withUnsafeMutableBytes {
                context.render(image, toBitmap: $0.baseAddress!, rowBytes: 16,
                               bounds: CGRect(x: x, y: 7, width: 1, height: 1), format: .RGBAf, colorSpace: space)
            }
            return pixels[0]
        }
        XCTAssertLessThan(abs(sample(cleaned, x: 3) - sample(cleaned, x: 4)), 0.004)
        XCTAssertGreaterThan(sample(cleaned, x: 8) - sample(cleaned, x: 7), 0.06)
        XCTAssertEqual(sample(cleaned, x: 20), 2.1, accuracy: 0.002)
        XCTAssertEqual(sample(cleaned, x: 25), 2.7, accuracy: 0.002)
        XCTAssertLessThan(sample(sdr, x: 25), 0.95)
        XCTAssertGreaterThan(sample(sdr, x: 25) - sample(sdr, x: 20), 0.01)
    }

    func testShadowDenoiseKeepsLowContrastEdgesInBothDirections() throws {
        let size = 32
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
        let context = CIContext(options: [.workingColorSpace: space])
        for horizontal in [false, true] {
            var values = [Float]()
            for y in 0..<size {
                for x in 0..<size {
                    let base: Float = (horizontal ? y : x) < size / 2 ? 0.055 : 0.075
                    let sample = base + ((x + y).isMultiple(of: 2) ? 0.002 : -0.002)
                    values.append(contentsOf: [sample, sample, sample, 1])
                }
            }
            let image = CIImage(bitmapData: values.withUnsafeBytes { Data($0) }, bytesPerRow: size * 16,
                                size: CGSize(width: size, height: size), format: .RGBAf, colorSpace: space)
            let filtered = try XCTUnwrap(NativeHDRFusion.cleanShadows(image))
            var pixels = [Float](repeating: 0, count: values.count)
            pixels.withUnsafeMutableBytes {
                context.render(filtered, toBitmap: $0.baseAddress!, rowBytes: size * 16,
                               bounds: filtered.extent, format: .RGBAf, colorSpace: space)
            }
            func mean(_ axis: Int) -> Float {
                (8..<24).reduce(Float(0)) { sum, along in
                    let i = horizontal ? axis * size + along : along * size + axis
                    return sum + pixels[4 * i] / 16
                }
            }
            XCTAssertGreaterThan(abs(mean(16) - mean(15)), 0.008)
        }
    }

    func testHDRHeadroomAcrossFiltersAndAppleGainEncoding() throws {
        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "apple_gainmap_v2", withExtension: "jpg", subdirectory: "Fixtures"))
        let source = try Data(contentsOf: fixture)
        let logDirectory = URL.documentsDirectory.appending(path: "NativeCameraLab", directoryHint: .isDirectory)
        let prior = Set((try? FileManager.default.contentsOfDirectory(atPath: logDirectory.path)) ?? [])
        // The stock axes use public Core Image filters and exercise the same adaptive-HDR writer
        // on the simulator. The device's Colorful LUT is measured by the physical capture audit.
        let rendered = try CameraStyleRendering().still(source, selection: .init(tone: -0.3, color: 0.33),
                                                        nativeCapture: true, mainCamera: true)
        let additions = Set(try FileManager.default.contentsOfDirectory(atPath: logDirectory.path)).subtracting(prior)
        let event = try XCTUnwrap(additions.lazy.compactMap { name -> [String: Any]? in
            guard let data = try? Data(contentsOf: logDirectory.appending(path: name)),
                  let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  value["stage"] as? String == "native_hdr_gain_encoding", value["cast"] as? String == "Standard" else { return nil }
            return value
        }.first)
        XCTAssertGreaterThan(event["inputHeadroom"] as? Double ?? 0, 1)
        XCTAssertGreaterThan(event["headroomAtEncoder"] as? Double ?? 0, 1)
        XCTAssertNotNil(StyleBatchConversion.hdrGainMap(rendered))
        let json = try JSONSerialization.data(withJSONObject: event, options: [.sortedKeys])
        print("PALETTE_HDR_A_B \(String(decoding: json, as: UTF8.self))")
    }

    func testLiveSkinHoldsBriefMissAndFadesBeforeReacquisition() throws {
        let extent = CGRect(x: 0, y: 0, width: 32, height: 32)
        let region = CIImage(color: .white).cropped(to: extent)
        let mask = try XCTUnwrap(CIContext().createCGImage(region, from: extent))
        let face = CGRect(x: 0.30, y: 0.35, width: 0.22, height: 0.25)
        let observation = PortraitSkinMask.VideoObservation(mask: mask, face: face)
        let tracker = LiveSkinTracker()
        XCTAssertEqual(try XCTUnwrap(tracker.update(observation, at: 0)).strength, 1)
        XCTAssertEqual(try XCTUnwrap(tracker.update(nil, at: 0.1)).strength, 1)
        XCTAssertEqual(try XCTUnwrap(tracker.update(nil, at: 0.265)).strength, 0.5, accuracy: 0.0001)
        XCTAssertNil(tracker.update(nil, at: 0.4))
        let movedFace = face.offsetBy(dx: 0.07, dy: 0.03)
        let moved = PortraitSkinMask.VideoObservation(mask: mask, face: movedFace)
        let reacquired = try XCTUnwrap(tracker.update(moved, at: 0.45))
        XCTAssertEqual(reacquired.face, movedFace)
        XCTAssertEqual(reacquired.strength, 0.05 / 0.22, accuracy: 0.0001)
    }

    func testPreserveGraphAddsStyleToNonCameraDimensionsWithoutReencoding() throws {
        let source = try fixture(orientation: 6)
        let heic = try XCTUnwrap(RasterImport.convertedForPort(source, captureDate: nil, allowSDR: true))
        XCTAssertEqual(StylePorter.eligibility(of: heic, allowSDR: true), .unsupported)
        XCTAssertEqual(StylePorter.eligibility(of: heic, allowSDR: true, preservePhotoGraph: true), .port)
        let result = try StylePorter().patch(heic, options: .init(texture: false, sdr: true, preservePhotoGraph: true))
        XCTAssertEqual(result.report.mode, .photoGraph)
        XCTAssertEqual(StylePorter.eligibility(of: result.data, allowSDR: true), .addTexture)
        XCTAssertEqual(try StyleBatchConversion.pixelSignature(result.data), try StyleBatchConversion.pixelSignature(heic))
    }

    func testBatchRasterConversionPreservesOrientationAndRejectsDuplicate() throws {
        let input=try fixture(orientation:6)
        let copy=input
        let output=try StyleBatchConversion.convert(input,date:nil)
        XCTAssertTrue(output.rasterConverted)
        XCTAssertEqual(StylePorter.eligibility(of:output.data,allowSDR:true),.addTexture)
        XCTAssertTrue(try StyleBatchConversion.pixelSignature(output.data).hasPrefix("16x32:"))
        XCTAssertEqual(input,copy)
        XCTAssertThrowsError(try StyleBatchConversion.convert(output.data,date:nil)) { error in
            guard case StyleBatchError.alreadyCompatible=error else{return XCTFail("Wrong duplicate result: \(error)")}
        }
    }

    func testBatchLedgerResumeUsesModificationVersionAndRejectsCorruption() throws {
        let url=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("state.json")
        defer {try? FileManager.default.removeItem(at:url.deletingLastPathComponent())}
        let first=StyleBatchLedger.key(identifier:"test-source",modified:Date(timeIntervalSince1970:1))
        let changed=StyleBatchLedger.key(identifier:"test-source",modified:Date(timeIntervalSince1970:2))
        XCTAssertNotEqual(first,changed)
        XCTAssertFalse(StyleBatchLedger.filename(first).contains("test-source"))
        var ledger=StyleBatchLedger();ledger.queue=["test-source","remaining"]
        ledger.record(StyleBatchReceipt(sourceIdentifier:"test-source",sourceKey:first,status:"converted",outputIdentifier:"copy",detail:"verified",bytes:120))
        try ledger.save(to:url)
        let resumed=try StyleBatchLedger.load(from:url)
        XCTAssertEqual(resumed.queue[resumed.cursor],"remaining")
        XCTAssertEqual(resumed.receipts[first]?.outputIdentifier,"copy")
        ledger.cursor=3;try ledger.save(to:url)
        XCTAssertThrowsError(try StyleBatchLedger.load(from:url))
    }

    func testMovieFingerprintCoversMultipleChunksAndTrailingBytes() throws {
        let url=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:url)}
        var data=Data(repeating:0x61,count:2*1024*1024)
        data.append(contentsOf:[0x00,0x62,0xFF])
        try data.write(to:url)
        let result=try SystemPhotos.fingerprint(url)
        XCTAssertEqual(result["movieBytes"] as? Int,data.count)
        XCTAssertEqual(result["movieSHA256"] as? String,SHA256.hash(data:data).map{String(format:"%02x",$0)}.joined())
    }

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

    func testSystemPhotosLinkSurvivesStoreRecreationWithoutChangingOriginal() async throws {
        let base=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:base)}
        let store=PhotoStore(baseDirectory:base)
        let original=try fixture()
        let record=try await store.create(original:original,recipe:JSONEncoder().encode(StyleRecipe()))
        let absent=try await store.systemAssetIdentifier(for:record);XCTAssertNil(absent)
        try await store.linkSystemAsset("test-asset/L0/001",to:record)
        let reopened=PhotoStore(baseDirectory:base)
        let identifier=try await reopened.systemAssetIdentifier(for:record)
        XCTAssertEqual(identifier,"test-asset/L0/001")
        let bytes=try await reopened.originalData(for:record);XCTAssertEqual(bytes,original)
        let records=try await reopened.records();XCTAssertEqual(records.count,1)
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

    func testStyleExperimentArchiveKeepsExactBytesAndOriginal() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let store = PhotoStore(baseDirectory: base)
        let original = try fixture()
        let record = try await store.create(original: original, recipe: JSONEncoder().encode(StyleRecipe()))
        // An archive must preserve even a failed experimental container, without silently re-encoding it.
        let output = Data([0x00, 0x01, 0x02, 0xff])
        for _ in 0..<2 {
            try await store.saveStyleExperiment(data: output, original: original, record: record,
                allowSDR: false, seconds: 0.125, warnings: [])
        }
        let root = base.appendingPathComponent(record.id.uuidString).appendingPathComponent("Experiments")
        let runs = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        XCTAssertEqual(runs.count, 2, "Repeated experiments must append independent runs")
        for run in runs {
            XCTAssertEqual(try Data(contentsOf: run.appendingPathComponent("apple-styles.heic")), output)
            let report = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: run.appendingPathComponent("report.json"))) as? [String: Any])
            XCTAssertEqual(report["allowSDR"] as? Bool, false)
            XCTAssertEqual(report["conversionSeconds"] as? Double, 0.125)
        }
        let unchanged = try await store.originalData(for: record)
        XCTAssertEqual(unchanged, original)
    }

    func testPairedMovieSidecarPreservesStillAndMovieAcrossReopen() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let store = PhotoStore(baseDirectory: base)
        let original = try fixture()
        let record = try await store.create(original: original, recipe: JSONEncoder().encode(StyleRecipe()))
        let before = try await store.pairedVideoURL(for: record)
        XCTAssertNil(before, "Existing still-only records must remain readable")
        // Storage-only sentinel: this is not claimed to be a playable Live Photo.
        let bytes = Data([0, 0, 0, 16, 102, 116, 121, 112])
        let source = base.appendingPathComponent("test.mov")
        try bytes.write(to: source)
        try await store.attachPairedVideo(source, to: record)
        let reopened = PhotoStore(baseDirectory: base)
        let pairURL = try await reopened.pairedVideoURL(for: record)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(pairURL)), bytes)
        let originalAgain = try await reopened.originalData(for: record)
        XCTAssertEqual(originalAgain, original)
        XCTAssertEqual(try Data(contentsOf: source), bytes, "Attaching must never consume its source")
    }

    func testPairedMovieRejectsMissingAndCannotReplaceExistingPair() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let store = PhotoStore(baseDirectory: base)
        let record = try await store.create(original: fixture(), recipe: JSONEncoder().encode(StyleRecipe()))
        let source = base.appendingPathComponent("test.mov")
        do { try await store.attachPairedVideo(source, to: record); XCTFail("Missing movie accepted") } catch { }
        try Data([1,2,3]).write(to: source)
        try await store.attachPairedVideo(source, to: record)
        try Data([4,5,6]).write(to: source)
        do { try await store.attachPairedVideo(source, to: record); XCTFail("Original pair replaced") } catch { }
        let saved = try await store.pairedVideoURL(for: record)
        XCTAssertEqual(try Data(contentsOf:XCTUnwrap(saved)), Data([1,2,3]))
    }

    func testTimeLapseSamplesIntervalsAndWritesDecodableMovie() async throws {
        let recorder = TimeLapseRecorder()
        let queue = DispatchQueue(label:"test.time-lapse")
        let url: URL = try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    try recorder.start(interval:0.5, rotationDegrees:90, mirrored:false)
                    for time in [0.0, 0.1, 0.5, 0.6, 1.0, 1.5] {
                        recorder.append(try self.movieFrame(seconds:time))
                        Thread.sleep(forTimeInterval:0.1)
                    }
                    recorder.finish(on:queue) { continuation.resume(with:$0) }
                } catch { continuation.resume(throwing:error) }
            }
        }
        defer { try? FileManager.default.removeItem(at:url); try? FileManager.default.removeItem(at:url.appendingPathExtension("json")) }
        let asset = AVURLAsset(url:url)
        let seconds = try await asset.load(.duration).seconds
        XCTAssertEqual(seconds, 4.0 / 30, accuracy:0.002)
        let audio = try await asset.loadTracks(withMediaType:.audio)
        XCTAssertTrue(audio.isEmpty)
        let videoTracks = try await asset.loadTracks(withMediaType:.video)
        let video = try XCTUnwrap(videoTracks.first)
        let transform = try await video.load(.preferredTransform)
        XCTAssertEqual(transform.b, 1, accuracy:0.001)
        let reader = try AVAssetReader(asset:asset)
        let output = AVAssetReaderTrackOutput(track:video, outputSettings:[kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32BGRA])
        reader.add(output); XCTAssertTrue(reader.startReading())
        var decoded = 0
        while output.copyNextSampleBuffer() != nil { decoded += 1 }
        XCTAssertEqual(reader.status,.completed)
        XCTAssertEqual(decoded,4, "Only sampled source frames should be encoded")
        // A 30 fps time lapse must not be passed off as a 120 fps slow-motion source.
        do { _ = try await SlowMotionExport.makeCopy(from:url, sourceFPS:120); XCTFail("False high-frame-rate source accepted") } catch { }
    }

    @MainActor
    func testNativeStylePickerUsesChromeActionOutsideViewHierarchy() throws {
        let chrome = PickerChromeStub()
        let host = PickerHostStub(viewfinder:PickerViewfinderStub(chrome:chrome))
        host.loadViewIfNeeded()
        let result = PaletteNativeBridge.requestStylePicker(controller:host)
        XCTAssertEqual(chrome.requests,1)
        XCTAssertEqual(result["path"] as? String,"chromeConfigurator.showSmartStyleExpanded")
        XCTAssertEqual(result["result"] as? String,"native style expansion requested")
        XCTAssertNotNil(result["limitation"],"Returning from a UI method must not assert rendered success")
    }

    @MainActor
    func testNativeStylePickerRejectsWrongReturnABI() throws {
        let chrome = PickerWrongABIStub()
        let host = PickerHostStub(viewfinder:PickerViewfinderStub(chrome:chrome))
        host.loadViewIfNeeded()
        let result = PaletteNativeBridge.requestStylePicker(controller:host)
        XCTAssertEqual(chrome.requests,0,"A BOOL getter must not be called through a void action ABI")
        XCTAssertEqual(result["result"] as? String,"verified view/selector combination not found")
    }

    @MainActor
    func testNativeNaturalStyleRetainsBothAxesAndWaitsForConfiguration() throws {
        let viewfinder = PickerViewfinderStub(chrome: PickerChromeStub())
        let host = PickerHostStub(viewfinder: viewfinder)
        viewfinder._currentSmartStyle = NaturalStyleStub()
        let selection = try XCTUnwrap(PaletteStyleDiagnostics.selectedLook(in: host))
        XCTAssertEqual(selection["name"] as? String, "Neutral")
        XCTAssertEqual(selection["toneBias"] as? Double, -0.7)
        XCTAssertEqual(selection["colorBias"] as? Double, -0.15)
        XCTAssertFalse(PaletteStyleDiagnostics.stylePickerReady(for: host))
        viewfinder._completedInitialConfiguration = true
        XCTAssertTrue(PaletteStyleDiagnostics.stylePickerReady(for: host))
        viewfinder._hasInFlightConfiguration = true
        XCTAssertFalse(PaletteStyleDiagnostics.stylePickerReady(for: host))
    }

    func testNativeStyleRejectsNonFiniteAndOutOfRangeParameters() {
        for value:Float in [.nan,.infinity,1.01,-1.01] {
            let result=PaletteDeviceStyleBridge.inspectFactory(tone:value,warmth:0)
            XCTAssertEqual(result["accepted"] as? Bool,false)
            XCTAssertEqual(result["reason"] as? String,"invalid parameters")
        }
    }

    func testNativeStyleFactoryPreservesFloatArgumentsWhenAvailable() throws {
        _ = AVCapturePhotoOutput()
        let result=PaletteDeviceStyleBridge.inspectFactory(tone:0.625,warmth:-0.375)
        guard result["accepted"] as? Bool == true else {throw XCTSkip("Native style factory unavailable on this simulator")}
        let style=try XCTUnwrap(result["style"] as? [String:Any])
        XCTAssertEqual(try XCTUnwrap(style["tone"] as? Float),0.625,accuracy:0.00001)
        XCTAssertEqual(try XCTUnwrap(style["warmth"] as? Float),-0.375,accuracy:0.00001)
        XCTAssertEqual(result["factoryABIValidated"] as? Bool,true)
    }

    func testActualAttachedMediaDictionaryDoesNotRequireExportedKeySymbols() throws {
        let sample=try movieFrame(seconds:0)
        let pixel=try XCTUnwrap(CMSampleBufferGetImageBuffer(sample))
        let attachment=["LTMThumbnail":pixel,"HumanSkinsMask":Data([1,2,3])] as [String:Any]
        CMSetAttachment(sample,key:"AttachedMedia" as CFString,value:attachment as CFDictionary,attachmentMode:kCMAttachmentMode_ShouldNotPropagate)
        let report=PaletteStyleDiagnostics.inspect(sample:sample)
        XCTAssertEqual(report["attachedMediaDictionaryPresent"] as? Bool,true)
        let media=try XCTUnwrap(report["media"] as? [String:[String:Any]])
        XCTAssertEqual(media["LTMThumbnail"]?["present"] as? Bool,true)
        XCTAssertEqual(media["LTMThumbnail"]?["width"] as? Int,64)
        XCTAssertEqual(media["LTMThumbnail"]?["height"] as? Int,48)
        XCTAssertEqual(media["HumanSkinsMask"]?["bytes"] as? Int,3)
        XCTAssertEqual(media["SkyMask"]?["present"] as? Bool,false)
        XCTAssertEqual(Set(report["observedKeys"] as? [String] ?? []),Set(["LTMThumbnail","HumanSkinsMask"]))
    }

    private func movieFrame(seconds:Double) throws -> CMSampleBuffer {
        var pixel: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault,64,48,kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey as String:[:]] as CFDictionary,&pixel),kCVReturnSuccess)
        let image = try XCTUnwrap(pixel)
        CVPixelBufferLockBaseAddress(image,[])
        memset(CVPixelBufferGetBaseAddress(image),128,CVPixelBufferGetBytesPerRow(image)*48)
        CVPixelBufferUnlockBaseAddress(image,[])
        var format: CMVideoFormatDescription?
        XCTAssertEqual(CMVideoFormatDescriptionCreateForImageBuffer(allocator:kCFAllocatorDefault,imageBuffer:image,formatDescriptionOut:&format),noErr)
        var timing = CMSampleTimingInfo(duration:CMTime(value:1,timescale:30),presentationTimeStamp:CMTime(seconds:seconds,preferredTimescale:600),decodeTimeStamp:.invalid)
        var sample: CMSampleBuffer?
        XCTAssertEqual(CMSampleBufferCreateReadyWithImageBuffer(allocator:kCFAllocatorDefault,imageBuffer:image,formatDescription:try XCTUnwrap(format),sampleTiming:&timing,sampleBufferOut:&sample),noErr)
        return try XCTUnwrap(sample)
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

private final class PickerChromeStub: NSObject {
    private(set) var requests = 0
    @objc func showSmartStyleExpanded() { requests += 1 }
}
private final class PickerWrongABIStub: NSObject {
    private(set) var requests = 0
    @objc func showSmartStyleExpanded() -> Bool { requests += 1; return true }
}
private final class PickerViewfinderStub: NSObject {
    @objc let chromeConfigurator:NSObject
    @objc var _currentSmartStyle: NSObject?
    @objc var _completedInitialConfiguration = false
    @objc var _isReconfiguring = false
    @objc var _hasInFlightConfiguration = false
    init(chrome:NSObject) { chromeConfigurator=chrome; super.init() }
}
private final class NaturalStyleStub: NSObject {
    @objc let castType = 6
    @objc let presetType = 7
    @objc let toneBias = -0.7
    @objc let colorBias = -0.15
}
private final class PickerHostStub: UIViewController {
    @objc let viewfinderViewController:NSObject
    init(viewfinder:NSObject) { viewfinderViewController=viewfinder; super.init(nibName:nil,bundle:nil) }
    required init?(coder:NSCoder) { fatalError("Not used") }
}
