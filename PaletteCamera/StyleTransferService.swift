import Foundation
import StylePortCore

struct StyleTransferOutput: Sendable {
    let data: Data
    let warnings: [String]
}

enum StyleTransferError: LocalizedError, Sendable {
    case emptyPhoto
    case unsupportedPhoto
    case alreadyStyled
    case missingResources
    case invalidPhoto
    case processingFailed

    var errorDescription: String? {
        switch self {
        case .emptyPhoto:
            return "照片数据为空，无法添加摄影风格。"
        case .unsupportedPhoto:
            return "这张照片的 HEIC 结构暂不支持常规移植。部分带单图 HDR 增益图的原片也会被组件拒绝；实验性兼容模式需要手动开启。原片未被修改。"
        case .alreadyStyled:
            return "这张照片已经包含摄影风格，无需重复移植。可在系统“照片”的编辑界面查看。"
        case .missingResources:
            return "App 缺少摄影风格所需的内置资源，请重新构建并安装完整版本。"
        case .invalidPhoto:
            return "照片文件中的辅助数据暂不兼容，未改动原片。请尝试另一张原始 HEIC。"
        case .processingFailed:
            return "这张照片暂时无法添加摄影风格，原片未被修改。"
        }
    }
}

/// Serializes the memory-intensive HEIC operation without modifying the input file.
/// This adds the Photos editing metadata; it does not render or replace the original.
actor StyleTransferService {
    func addAppleStyles(to data: Data, allowSDR: Bool = false) async throws -> StyleTransferOutput {
        guard !data.isEmpty else { throw StyleTransferError.emptyPhoto }
        try Task.checkCancellation()

        switch StylePorter.eligibility(of: data, allowSDR: allowSDR) {
        case .port:
            break
        case .addTexture, .alreadyStyled:
            throw StyleTransferError.alreadyStyled
        case .unsupported:
            throw StyleTransferError.unsupportedPhoto
        }

        let options = StylePortOptions(
            analyzePhoto: true,
            texture: false,
            livePhoto: false,
            sdr: allowSDR,
            converted: false,
            detectPeople: false
        )

        do {
            let result = try StylePorter().patch(data, options: options)
            try Task.checkCancellation()
            var warnings = result.report.warnings.map(Self.chineseWarning)
            if result.report.mode == .donorGraph {
                warnings.append("这张照片使用兼容模式添加风格，请在系统“照片”中确认方向和调色效果。")
            }
            // The original bytes remain with the caller. The returned value is a new file.
            return StyleTransferOutput(data: result.data, warnings: warnings)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as StylePortError {
            switch error {
            case .unsupportedPhoto, .originalIsNotHEIC:
                throw StyleTransferError.unsupportedPhoto
            case .missingResource:
                throw StyleTransferError.missingResources
            case .alreadyHasTexture:
                throw StyleTransferError.alreadyStyled
            case .invalidData:
                throw StyleTransferError.invalidPhoto
            default:
                throw StyleTransferError.processingFailed
            }
        } catch {
            throw StyleTransferError.processingFailed
        }
    }

    private static func chineseWarning(_ message: String) -> String {
        if message.hasPrefix("SDR photo:") {
            return "本次放宽了组件的 HDR 结构检查；原片可能仍含单图 HDR 增益图。不会生成新的 HDR 数据，请在系统照片中核实效果。"
        }
        if message.hasPrefix("Palette analysis failed") {
            return "未能完成这张照片的色调分析，已使用兼容参数，调色效果可能有差异。"
        }
        if message.hasPrefix("Light-map analysis failed") {
            return "未能完成局部光照分析，已使用均匀光照参数，调色效果可能有差异。"
        }
        if message.contains("imir property") {
            return "这张照片包含特殊镜像信息，请确认风格副本的方向是否正确。"
        }
        return "摄影风格组件返回了兼容性提示，请确认副本的方向和编辑效果。"
    }
}
