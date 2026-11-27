import Photos
import PhotosUI
import SwiftUI

struct LivePhotoPreview: View {
    let photoURL: URL
    let movieURL: URL
    @State private var livePhoto: PHLivePhoto?
    @State private var message = "正在读取 Live Photo…"

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 16).fill(.black)
            if let livePhoto { LivePhotoSurface(photo: livePhoto) }
            else { Text(message).font(.caption).foregroundStyle(.white).padding() }
        }
        .onAppear {
            guard livePhoto == nil else { return }
            PHLivePhoto.request(withResourceFileURLs: [photoURL, movieURL], placeholderImage: nil,
                                targetSize: CGSize(width: 1000, height: 1000), contentMode: .aspectFit) { photo, info in
                guard (info[PHLivePhotoInfoIsDegradedKey] as? NSNumber)?.boolValue != true else { return }
                DispatchQueue.main.async {
                    self.livePhoto = photo
                    self.message = photo == nil ? "Live Photo 配对未通过系统校验，原片与视频仍保存在 App 内。" : "长按播放"
                    NativeLabLog.write(["stage":"native_live_pair_preview", "systemPairAccepted":photo != nil,
                        "recordID":photoURL.deletingLastPathComponent().lastPathComponent])
                }
            }
        }
    }
}

private struct LivePhotoSurface: UIViewRepresentable {
    let photo: PHLivePhoto
    func makeUIView(context: Context) -> PHLivePhotoView {
        let view = PHLivePhotoView()
        view.contentMode = .scaleAspectFit
        return view
    }
    func updateUIView(_ view: PHLivePhotoView, context: Context) {
        if view.livePhoto !== photo {
            view.livePhoto = photo
            view.startPlayback(with: .hint)
        }
    }
}
