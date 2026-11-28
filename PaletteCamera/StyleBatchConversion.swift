import CryptoKit
import Foundation
import ImageIO
import StylePortCore
import UIKit

struct StyleBatchOutput:Sendable {
    let data:Data
    let rasterConverted:Bool
    let hdrPreserved:Bool
    let warnings:[String]
}

enum StyleBatchError:LocalizedError {
    case alreadyCompatible,unsupportedHDR,hdrGainMapChanged,invalidOutput,insufficientSpace,missingPhoto,animationPending
    var errorDescription:String? {
        switch self {
        case .alreadyCompatible:return "已有苹果摄影风格，已跳过。"
        case .unsupportedHDR:return "无法在此 HDR 输入的原图结构中添加风格。"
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
        return CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, kCGImageAuxiliaryDataTypeHDRGainMap) as? [CFString: Any]
    }
    static func pixelSignature(_ data:Data) throws -> String {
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
        return "\(image.width)x\(image.height):"+SHA256.hash(data:pixels).map{String(format:"%02x",$0)}.joined()
    }
    static func convert(_ original:Data,date:Date?,livePhoto:Bool=false,schema:Int64=16) throws -> StyleBatchOutput {
        try autoreleasepool {
            if !RasterImport.isHEIF(original),let source=CGImageSourceCreateWithData(original as CFData,nil),CGImageSourceGetCount(source)>1 {throw StyleBatchError.animationPending}
            let eligibility=StylePorter.eligibility(of:original,allowSDR:true)
            if eligibility == .addTexture || eligibility == .alreadyStyled {throw StyleBatchError.alreadyCompatible}
            let gainMap = hdrGainMap(original)
            let extendedGraph = gainMap != nil
            var input=original;var raster=false
            if eligibility == .unsupported {
                if extendedGraph {
                    guard StylePorter.eligibility(of: original, allowSDR: true, preservePhotoGraph: true) == .port else {
                        throw StyleBatchError.unsupportedHDR
                    }
                } else {
                    guard let converted=try RasterImport.convertedForPort(original,captureDate:date,allowSDR:true) else{throw StyleBatchError.invalidOutput}
                    input=converted;raster=true
                }
            }
            let baseline=try pixelSignature(input)
            let result=try StylePorter().patch(input,options:StylePortOptions(analyzePhoto:true,texture:false,
                livePhoto:livePhoto,sdr:true,converted:raster,detectPeople:false,livePhotoSchema:schema,
                preservePhotoGraph:extendedGraph))
            let check=StylePorter.eligibility(of:result.data,allowSDR:true)
            guard check == .addTexture || check == .alreadyStyled,
                  try pixelSignature(result.data)==baseline else{throw StyleBatchError.invalidOutput}
            if let gainMap {
                guard let after = hdrGainMap(result.data),
                      let beforePixels = gainMap[kCGImageAuxiliaryDataInfoData] as? Data,
                      beforePixels == after[kCGImageAuxiliaryDataInfoData] as? Data else {
                    throw StyleBatchError.hdrGainMapChanged
                }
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
    var receipts:[String:StyleBatchReceipt]=[:]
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

