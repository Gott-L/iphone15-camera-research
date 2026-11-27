import ImageIO
import SwiftUI
import UIKit

struct NativeHDRPreview: View {
    let original: Data
    @State private var image: UIImage?
    var body: some View {
        ZStack {
            Color.black
            if let image { HDRImageSurface(image:image) }
            else { ProgressView().tint(.white) }
        }.frame(height:320).clipShape(RoundedRectangle(cornerRadius:18))
            .task {
                guard image == nil else { return }
                let data = original
                image = await Task.detached(priority:.userInitiated) { Self.decode(data) }.value
            }
    }
    private static func decode(_ data:Data) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData,nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source,0,[
                kCGImageSourceCreateThumbnailFromImageAlways:true,
                kCGImageSourceCreateThumbnailWithTransform:true,
                kCGImageSourceThumbnailMaxPixelSize:1600,
                kCGImageSourceShouldAllowFloat:true,
                kCGImageSourceDecodeRequest:kCGImageSourceDecodeToHDR
              ] as CFDictionary) else { return nil }
        NativeLabLog.write(["stage":"native_hdr_preview_decode", "width":image.width,"height":image.height,
            "bitsPerComponent":image.bitsPerComponent,"floatComponents":image.bitmapInfo.contains(.floatComponents),
            "scope":"System HDR decode requested; this is not iPhone 16 tone-map equivalence"])
        return UIImage(cgImage:image)
    }
}

private struct HDRImageSurface: UIViewRepresentable {
    let image: UIImage
    func makeUIView(context:Context) -> UIImageView {
        let view = UIImageView()
        view.contentMode = .scaleAspectFit
        view.preferredImageDynamicRange = .high
        view.clipsToBounds = true
        return view
    }
    func updateUIView(_ view:UIImageView,context:Context) { view.image = image }
}
