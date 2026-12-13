import CryptoKit
import CoreImage
import CoreVideo
import Foundation
import ImageIO
import StylePortCore
import UniformTypeIdentifiers
import UIKit

struct StyleBatchOutput:Sendable {
    let data:Data
    let rasterConverted:Bool
    let hdrPreserved:Bool
    let warnings:[String]
}

enum StyleBatchError:LocalizedError {
    case readbackMismatch, fullSizeBase, sizeMismatch, alreadyCompatible,unsupportedHDR,hdrTranscodeChangedBase,hdrTranscodeChangedMap,hdrGainMapChanged,invalidOutput,insufficientSpace,missingPhoto,animationPending
    var errorDescription:String? {
        switch self {
        case .readbackMismatch:return "相册里的副本未通过尺寸或风格复核，原片已保留。"
        case .fullSizeBase:return "全尺寸转码的方向、尺寸或基础颜色不一致，未保存。"
        case .sizeMismatch:return "副本与原片的像素尺寸不同，未保存。"
        case .alreadyCompatible:return "已有苹果摄影风格，已跳过。"
        case .unsupportedHDR:return "无法在此 HDR 输入的原图结构中添加风格。"
        case .hdrTranscodeChangedBase:return "HDR JPEG 转码后基础图像的尺寸、方向或色彩偏差超出范围。"
        case .hdrTranscodeChangedMap:return "HDR JPEG 转码后增益图缺失或偏差超出范围。"
        case .hdrGainMapChanged:return "添加风格后 HDR 增益图校验不一致。"
        case .invalidOutput:return "副本的风格结构、方向或基础画面校验未通过。"
        case .insufficientSpace:return "可用空间不足，进度已保留。"
        case .missingPhoto:return "照片原始资源不可读取。"
        case .animationPending:return "多帧动态图待单独适配，原件保留。"
        }
    }
}

enum StyleBatchConversion {
    static func hdrGainMap(_ data: Data) -> [CFString: Any]? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        if let apple = CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, kCGImageAuxiliaryDataTypeHDRGainMap) as? [CFString: Any] {
            return apple
        }
        if #available(iOS 18, *) {
            return CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, kCGImageAuxiliaryDataTypeISOGainMap) as? [CFString: Any]
        }
        return nil
    }
    static func pixelSignature(_ data:Data) throws -> String {
        let image = try comparisonPixels(data)
        return "\(image.width)x\(image.height):"+SHA256.hash(data:image.pixels).map{String(format:"%02x",$0)}.joined()
    }
    private static func comparisonPixels(_ data: Data) throws -> (width: Int, height: Int, pixels: Data) {
        guard let source=CGImageSourceCreateWithData(data as CFData,nil),
              let image=CGImageSourceCreateThumbnailAtIndex(source,0,[
                kCGImageSourceCreateThumbnailFromImageAlways:true,kCGImageSourceCreateThumbnailWithTransform:true,
                kCGImageSourceThumbnailMaxPixelSize:64] as CFDictionary),
              let space=CGColorSpace(name:CGColorSpace.sRGB) else{throw StyleBatchError.invalidOutput}
        var pixels=Data(count:image.width*image.height*4)
        let made=pixels.withUnsafeMutableBytes {bytes->Bool in
            guard let context=CGContext(data:bytes.baseAddress,width:image.width,height:image.height,bitsPerComponent:8,
                bytesPerRow:image.width*4,space:space,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) else{return false}
            context.draw(image,in:CGRect(x:0,y:0,width:image.width,height:image.height));return true
        }
        guard made else{throw StyleBatchError.invalidOutput}
        return (image.width, image.height, pixels)
    }
    private static func comparableBase(_ original: Data, _ converted: Data) throws -> Bool {
        // Compare the oriented SDR bases with the same decoder, scaling and color space.
        // ImageIO's fast thumbnails may use codec-specific subsampling and different rounding.
        guard let before = CIImage(data: original, options: [.applyOrientationProperty: true]),
              let after = CIImage(data: converted, options: [.applyOrientationProperty: true]),
              before.extent.size == after.extent.size,
              before.extent.width > 0, before.extent.height > 0,
              let color = CGColorSpace(name: CGColorSpace.sRGB) else { return false }
        let scale = min(1.0, 64.0 / max(before.extent.width, before.extent.height))
        let width = max(1, Int((before.extent.width * scale).rounded()))
        let height = max(1, Int((before.extent.height * scale).rounded()))
        let context = CIContext(options: [.cacheIntermediates: false])
        func pixels(_ image: CIImage) -> [UInt8] {
            let relative = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
            let sample = relative.transformed(by: CGAffineTransform(scaleX: CGFloat(width) / image.extent.width,
                                                                    y: CGFloat(height) / image.extent.height))
            var bytes = [UInt8](repeating: 0, count: width * height * 4)
            bytes.withUnsafeMutableBytes { bytes in
                guard let base = bytes.baseAddress else { return }
                context.render(sample, toBitmap: base, rowBytes: width * 4,
                               bounds: CGRect(x: 0, y: 0, width: width, height: height),
                               format: .RGBA8, colorSpace: color)
            }
            return bytes
        }
        let a = pixels(before), b = pixels(after)
        let difference = zip(a, b).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
        let average = Double(difference) / Double(width * height * 3)
#if DEBUG
        print("HDR JPEG base mean absolute RGB difference: \(average)")
#endif
        return average <= 3
    }
    private static func equivalentGainMap(_ a: [CFString: Any], _ b: [CFString: Any], tolerance: Int) -> Bool {
        guard let source = a[kCGImageAuxiliaryDataInfoData] as? Data,
              let output = b[kCGImageAuxiliaryDataInfoData] as? Data,
              let inputDescription = a[kCGImageAuxiliaryDataInfoDataDescription] as? [CFString: Any],
              let outputDescription = b[kCGImageAuxiliaryDataInfoDataDescription] as? [CFString: Any] else { return false }
        let keys = [kCGImagePropertyWidth, kCGImagePropertyHeight, kCGImagePropertyPixelFormat]
        guard keys.allSatisfy({ (inputDescription[$0] as? NSNumber) == (outputDescription[$0] as? NSNumber) }) else { return false }
        if source == output { return true }
        guard let width = inputDescription[kCGImagePropertyWidth] as? Int,
              let height = inputDescription[kCGImagePropertyHeight] as? Int,
              let inputStride = inputDescription[kCGImagePropertyBytesPerRow] as? Int,
              let outputStride = outputDescription[kCGImagePropertyBytesPerRow] as? Int,
              inputDescription[kCGImagePropertyPixelFormat] as? UInt32 == kCVPixelFormatType_OneComponent8,
              width > 0, height > 0, inputStride >= width, outputStride >= width,
              height <= source.count / inputStride, height <= output.count / outputStride else { return false }
        return source.withUnsafeBytes { (originalBytes: UnsafeRawBufferPointer) in
            output.withUnsafeBytes { (outputBytes: UnsafeRawBufferPointer) in
                var total = 0
                for y in 0..<height {
                    for x in 0..<width {
                        let difference = abs(Int(originalBytes[y * inputStride + x]) - Int(outputBytes[y * outputStride + x]))
                        if difference > tolerance * 8 { return false }
                        total += difference
                    }
                }
                return total <= width * height * tolerance
            }
        }
    }
    static func convert(_ original:Data,date:Date?,livePhoto:Bool=false,schema:Int64=16,
                        preservePhotoGraph:Bool=false, captureStyle:CapturedPhotoStyle?=nil,
                        unstyledCapture:Data?=nil, calibrateCaptureLightMap:Bool=false,
                        increaseLightMapHighlights:Bool=false, sample:String="", fullResolution:Bool=false) throws -> StyleBatchOutput {
        try autoreleasepool {
            let imageSource = CGImageSourceCreateWithData(original as CFData, nil)
            let jpeg = imageSource.flatMap { CGImageSourceGetType($0) as String? } == UTType.jpeg.identifier
            if !jpeg, !RasterImport.isHEIF(original), let imageSource, CGImageSourceGetCount(imageSource)>1 {throw StyleBatchError.animationPending}
            let eligibility=StylePorter.eligibility(of:original,allowSDR:true)
            if eligibility == .addTexture || eligibility == .alreadyStyled {throw StyleBatchError.alreadyCompatible}
            var gainMap = hdrGainMap(original)
            let extendedGraph = gainMap != nil || (preservePhotoGraph &&
                StylePorter.eligibility(of: original, allowSDR: true, preservePhotoGraph: true) == .port)
            var input=original;var raster=false
            if eligibility == .unsupported {
                if extendedGraph {
                    if jpeg, let originalGain = gainMap {
                        input = try RasterImport.hdrJPEGForPort(original, captureDate: date)
                        if try !comparableBase(original, input) {
                            input = try RasterImport.hdrJPEGForPort(original, captureDate: date, decodeBase: true)
                            guard try comparableBase(original, input) else { throw StyleBatchError.hdrTranscodeChangedBase }
                        }
                        guard let convertedGain = hdrGainMap(input),
                              equivalentGainMap(originalGain, convertedGain, tolerance: 2) else {
                            throw StyleBatchError.hdrTranscodeChangedMap
                        }
                        gainMap = convertedGain
                        raster = true
                    } else if StylePorter.eligibility(of: original, allowSDR: true, preservePhotoGraph: true) != .port {
                        guard RasterImport.isHEIF(original), let originalGain = gainMap,
                              let repaired = try? RasterImport.attachCameraExif(to: original, from: original, captureDate: date),
                              StylePorter.eligibility(of: repaired, allowSDR: true, preservePhotoGraph: true) == .port else {
                            throw StyleBatchError.unsupportedHDR
                        }
                        guard let repairedGain = hdrGainMap(repaired), equivalentGainMap(originalGain, repairedGain, tolerance: 0),
                              try pixelSignature(repaired) == pixelSignature(original) else {
                            throw StyleBatchError.invalidOutput
                        }
                        input = repaired
                    }
                } else {
                    guard let converted=try RasterImport.convertedForPort(original,captureDate:date,allowSDR:true,
                                                                            fullResolution:fullResolution) else{throw StyleBatchError.invalidOutput}
                    if fullResolution, try !comparableBase(original, converted) {
                        throw StyleBatchError.fullSizeBase
                    }
                    input=converted;raster=true
                }
            }
            let baseline=try pixelSignature(input)
            var options=StylePortOptions(analyzePhoto:true,texture:false,
                livePhoto:livePhoto,sdr:true,converted:raster,detectPeople:false,livePhotoSchema:schema,
                preservePhotoGraph:extendedGraph)
            options.captureStyle=captureStyle
            var reversalEvent: [String: Any] = ["stage":"a16_capture_reversal", "sample":sample]
            if let unstyledCapture {
                let started = Date()
                if let src = CGImageSourceCreateWithData(input as CFData, nil),
                   let properties = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
                   let width = properties[kCGImagePropertyPixelWidth] as? Int,
                   let height = properties[kCGImagePropertyPixelHeight] as? Int, width > 0, height > 0 {
                    let size = StylePorter.captureDeltaSize(width: width, height: height)
                    // Use the editor's neutral transform and encode the actual color difference in the
                    // residual. A learned, spatially varying field produced a green lattice on wide sweeps.
                    let neutral = sample == "system-panorama" ? try StylePorter.neutralStillField() : nil
                    reversalEvent["neutralPanoramaField"] = neutral != nil
                    let generated = PaletteNativeInputProbe.captureReversal(original: unstyledCapture, styled: input,
                        mapSize: CGSize(width: size.0, height: size.1), orientation: properties[kCGImagePropertyOrientation] as? Int ?? 1,
                        includeLightMapPreview: calibrateCaptureLightMap, neutralField: neutral)
                    reversalEvent["sourceErrorRGB8"] = generated["sourceErrorRGB8"]
                    reversalEvent["reversalErrorRGB8"] = generated["reversalErrorRGB8"]
                    if let coeff = generated["exportCoefficients"] as? Data, let delta = generated["deltaHEIF"] as? Data {
                        options.captureReversal = (coeff, delta)
                        if calibrateCaptureLightMap {
                            options.nativeCaptureLightMapSource = (unstyledCapture, generated["lightMapPreview"] as? Data,
                                                                  increaseLightMapHighlights)
                        }
                        reversalEvent["coefficientSHA256"] = SystemPhotos.hash(coeff)
                        reversalEvent["deltaHEIFBytes"] = delta.count
                        reversalEvent["mapSize"] = [size.0, size.1]
                    } else {
                        reversalEvent["reason"] = generated["reason"] ?? "Capture reversal produced no encoded map"
                    }
                } else { reversalEvent["reason"] = "Missing stored image dimensions" }
                reversalEvent["generationSeconds"] = Date().timeIntervalSince(started)
            }
            let portStarted = ProcessInfo.processInfo.systemUptime
            let result: StylePortResult
            do {
                result = try StylePorter().patch(input, options: options)
            } catch where options.captureReversal != nil {
                reversalEvent["reason"] = String(describing: error)
                options.captureReversal = nil
                options.nativeCaptureLightMapSource = nil
                result = try StylePorter().patch(input, options: options)
            }
            let check=StylePorter.eligibility(of:result.data,allowSDR:true)
            guard check == .addTexture || check == .alreadyStyled,
                  try pixelSignature(result.data)==baseline else{throw StyleBatchError.invalidOutput}
            if let gainMap {
                guard let after = hdrGainMap(result.data), equivalentGainMap(gainMap, after, tolerance: 0) else {
                    throw StyleBatchError.hdrGainMapChanged
                }
            }
            if unstyledCapture != nil {
                reversalEvent["written"] = options.captureReversal != nil
                reversalEvent["calibratedLightMapRequested"] = calibrateCaptureLightMap
                reversalEvent["calibratedLightMapWritten"] = result.report.calibratedCaptureLightMap
                reversalEvent["calibratedLightMapInput"] = result.report.captureLightMapInput
                reversalEvent["calibratedLightMapHighlightsIncreased"] = result.report.calibratedCaptureLightMap && increaseLightMapHighlights
                reversalEvent["stylePortSeconds"] = ProcessInfo.processInfo.systemUptime - portStarted
                reversalEvent["outputSHA256"] = SystemPhotos.hash(result.data)
                NativeLabLog.write(reversalEvent)
            }
            return StyleBatchOutput(data:result.data,rasterConverted:raster,hdrPreserved:gainMap != nil,
                warnings:result.report.warnings)
        }
    }
}

struct StyleBatchReceipt:Codable,Sendable {
    let sourceIdentifier:String
    let sourceKey:String
    let status:String
    let outputIdentifier:String?
    let detail:String
    let bytes:Int
}

struct StyleBatchLedger:Codable,Sendable {
    var queue:[String]=[]
    var cursor=0
    var albumIdentifier:String?
    var verifiedLiveSchema:Int64?
    var originalArchiveIdentifier: String?
    var albumPlacements: [String: StyleBatchPlacement]?
    var receipts:[String:StyleBatchReceipt]=[:]
    // Modification dates drift after Photos finishes indexing. Only compare
    // previous conversions of the same original. Never match by size alone.
    func stillCandidates(source:String, excluding key:String, bytes:Int) -> [String] {
        var identifiers = Set<String>()
        for r in receipts.values where r.sourceKey != key && r.status == "converted"
                && r.sourceIdentifier == source && (r.bytes == bytes || r.bytes == 0) {
            if let id = r.outputIdentifier, id != source { identifiers.insert(id) }
        }
        return identifiers.sorted()
    }
    static func key(identifier:String,modified:Date?)->String {
        let value=identifier+"|"+(modified.map{String($0.timeIntervalSince1970)} ?? "unknown")+"|styles-v1"
        return SHA256.hash(data:Data(value.utf8)).map{String(format:"%02x",$0)}.joined()
    }
    static func filename(_ key:String)->String {"PaletteStyle-v1-"+key+".heic"}
    mutating func record(_ receipt:StyleBatchReceipt) {
        receipts[receipt.sourceKey]=receipt;cursor+=1
    }
    func save(to url:URL) throws {
        try FileManager.default.createDirectory(at:url.deletingLastPathComponent(),withIntermediateDirectories:true)
        try JSONEncoder().encode(self).write(to:url,options:.atomic)
    }
    static func load(from url:URL) throws -> Self {
        guard FileManager.default.fileExists(atPath:url.path) else{return Self()}
        let value=try JSONDecoder().decode(Self.self,from:Data(contentsOf:url))
        guard value.cursor>=0,value.cursor<=value.queue.count else{throw PhotoStoreError.invalidRecord}
        return value
    }
}

struct StyleBatchPlacement: Codable, Sendable {
    let sourceIdentifier: String
    let replacedMemberships: Int
    let readOnlyMemberships: Int
}
