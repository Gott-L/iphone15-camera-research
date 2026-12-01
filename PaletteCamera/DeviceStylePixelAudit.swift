import CoreGraphics
import CryptoKit
import Foundation
import ImageIO

/// Decodes each actual capture on the phone. Only hashes/statistics leave this
/// type; no decoded scene image is included in diagnostics or USB output.
enum DeviceStylePixelAudit {
    static func pixels(_ data:Data) throws -> [UInt8] {
        guard let source=CGImageSourceCreateWithData(data as CFData,nil),
              let image=CGImageSourceCreateThumbnailAtIndex(source,0,[kCGImageSourceCreateThumbnailFromImageAlways:true,
                kCGImageSourceCreateThumbnailWithTransform:true,kCGImageSourceThumbnailMaxPixelSize:64] as CFDictionary)
        else {throw StyleRenderError.unreadableImage}
        let side=64
        var bytes=[UInt8](repeating:0,count:side*side*4)
        let success=bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context=CGContext(data:buffer.baseAddress,width:side,height:side,bitsPerComponent:8,bytesPerRow:side*4,
                space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) else{return false}
            context.interpolationQuality = .high
            context.draw(image,in:CGRect(x:0,y:0,width:side,height:side));return true
        }
        guard success else{throw StyleRenderError.renderFailed}
        return bytes
    }
    static func difference(_ first:[UInt8],_ second:[UInt8]) throws -> Double {
        guard first.count==second.count,!first.isEmpty,first.count%4==0 else {throw StyleRenderError.invalidDimensions}
        var total=0
        for index in stride(from:0,to:first.count,by:4) {
            for channel in 0..<3 {total += abs(Int(first[index+channel])-Int(second[index+channel]))}
        }
        return Double(total)/Double(first.count/4*3)
    }
    static func summary(_ frames:[Data],runID:UUID) throws -> [String:Any] {
        guard frames.count==3 else{throw StyleRenderError.invalidDimensions}
        let decoded=try frames.map(pixels)
        let changed=try difference(decoded[0],decoded[1])
        let repeatError=try difference(decoded[0],decoded[2])
        return ["stage":"device_native_style_comparison","runID":runID.uuidString,
            "engine":"device legacy AVSemanticStyle, not iPhone16 SmartStyles",
            "toneValues":[0.0,0.65,0.0],"warmthValues":[0.0,0.7,0.0],
            "meanAbsoluteRGBDifference":changed,"repeatedControlDifference":repeatError,
            "aboveRepeatedControl":changed>max(0.5,repeatError*3+0.1),
            "pixelHashes":decoded.map { SHA256.hash(data:Data($0)).map{String(format:"%02x",$0)}.joined() },
            "originalBytes":frames.map(\.count),"comparisonSize":64,
            "limitation":"Real scene can change between exposures; this comparison does not certify iPhone16 style accuracy or preview pixel changes"]
    }
}
