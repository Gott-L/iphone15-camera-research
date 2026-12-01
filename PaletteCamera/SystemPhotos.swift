import AVFoundation
import AVKit
import CryptoKit
import Photos
import StylePortCore
import SwiftUI

/// Photos is the shared media library. Local files are editing/recovery copies.
enum SystemPhotos {
    enum CaptureLink: String {
        case libraryOneUp, cameraRollAsset, assetOneUp

        func url(for identifier: String) -> URL? {
            guard let first = identifier.components(separatedBy: "/").first,
                  let uuid = UUID(uuidString: first) else { return nil }
            var route = URLComponents()
            route.scheme = "photos-navigation"
            switch self {
            case .libraryOneUp:
                route.host = "contentmode"
                route.queryItems = [.init(name: "id", value: "photos"),
                                    .init(name: "assetuuid", value: uuid.uuidString),
                                    .init(name: "oneUp", value: "1")]
            case .cameraRollAsset:
                route.host = "asset"
                route.queryItems = [.init(name: "identifier", value: identifier),
                                    .init(name: "albumname", value: "camera-roll")]
            case .assetOneUp:
                route.host = "asset"
                route.queryItems = [.init(name: "uuid", value: uuid.uuidString),
                                    .init(name: "oneUp", value: "1")]
            }
            return route.url
        }
    }
    static func token(_ identifier:String)->String { SHA256.hash(data:Data(identifier.utf8)).map{String(format:"%02x",$0)}.joined() }
    static func hash(_ data:Data)->String { SHA256.hash(data:data).map{String(format:"%02x",$0)}.joined() }
    static func fingerprint(_ url:URL) throws -> [String:Any] {
        let file=try FileHandle(forReadingFrom:url);defer {try? file.close()}
        var digest=SHA256();var count=0
        while let chunk=try file.read(upToCount:1024*1024),!chunk.isEmpty {digest.update(data:chunk);count+=chunk.count}
        return ["movieSHA256":digest.finalize().map{String(format:"%02x",$0)}.joined(),"movieBytes":count]
    }
    static func authorizeAdding() async throws {
        let read=PHPhotoLibrary.authorizationStatus(for:.readWrite)
        if read == .authorized || read == .limited {return}
        var status=PHPhotoLibrary.authorizationStatus(for:.addOnly)
        if status == .notDetermined {status=await PHPhotoLibrary.requestAuthorization(for:.addOnly)}
        guard status == .authorized || status == .limited else{throw PhotoStoreError.photosAccessDenied}
    }
    static func savePhoto(_ data:Data,filename:String?=nil,pairedVideo:URL?=nil) async throws -> String {
        let format=try PhotoStore.imageFormat(data)
        try await authorizeAdding()
        var identifier:String?
        try await PHPhotoLibrary.shared().performChanges {
            let request=PHAssetCreationRequest.forAsset()
            let options=PHAssetResourceCreationOptions()
            options.uniformTypeIdentifier=format.identifier
            if let filename {options.originalFilename=URL(fileURLWithPath:filename).deletingPathExtension().lastPathComponent+"."+format.fileExtension}
            request.addResource(with:.photo,data:data,options:options)
            if let pairedVideo {
                let movie=PHAssetResourceCreationOptions();movie.shouldMoveFile=false
                request.addResource(with:.pairedVideo,fileURL:pairedVideo,options:movie)
            }
            identifier=request.placeholderForCreatedAsset?.localIdentifier
        }
        guard let identifier else{throw PhotoStoreError.photosSaveFailed}
        NativeLabLog.write(["stage":"system_photos_write","assetToken":token(identifier),"photoSHA256":hash(data),"photoBytes":data.count,"pairedVideo":pairedVideo != nil,"destination":"PHPhotoLibrary"])
        return identifier
    }
    static func prepareStyledLiveMovie(source:URL,target:URL, ungradedSource:URL? = nil, skinMasks: [CGImage?] = []) async throws {
        let original=try Data(contentsOf:source,options:.mappedIfSafe)
        let existing = try LivePhotoVideo.parts(of: original)
        var thumbnail: LivePhotoVideo.LinearThumbnail?
        if !existing.contains(.linearThumbnail) {
            thumbnail = try await LinearThumbnailEncoder.encode(videoURL: ungradedSource ?? source,
                                                                 matchingRenderedAperture: ungradedSource != nil)
        }
        var skin: LivePhotoVideo.SkinMatteTrack?
        if !skinMasks.isEmpty, try !LivePhotoVideo.hasSkinMatte(in: original) {
            skin = try PortraitSkinMask.encodeLiveTrack(skinMasks)
        }
        let patched=try LivePhotoVideo.add(.style,to:original,linearThumbnail:thumbnail,skinMatte:skin).0
        if let skin {
            guard try LivePhotoVideo.containsSkinMatte(skin, in: patched) else { throw StyleBatchError.invalidOutput }
            NativeLabLog.write(["stage":"native_live_edit_skin_matte","sampleCount":skinMasks.count,
                                "observedOrTrackedSamples":skinMasks.compactMap { $0 }.count])
        }
        guard try LivePhotoVideo.preservesOriginalMedia(original,in:patched),
              try LivePhotoVideo.parts(of:patched).isSuperset(of:.style) else { throw StyleBatchError.invalidOutput }
        if ungradedSource != nil, let thumbnail {
            guard try LivePhotoVideo.containsLinearThumbnail(thumbnail, in: patched) else {
                throw StyleBatchError.invalidOutput
            }
            NativeLabLog.write(["stage":"native_live_ungraded_reference","sampleCount":thumbnail.samples.count,
                                "matchedEncodedSamples":true,"sameMainTrackTiming":true])
        }
        try patched.write(to:target,options:.atomic)
    }

    static func acceptsLivePair(still:URL,movie:URL) async -> Bool {
        await withCheckedContinuation {continuation in
            PHLivePhoto.request(withResourceFileURLs:[still,movie],placeholderImage:nil,targetSize:CGSize(width:320,height:320),contentMode:.aspectFit) {value,info in
                if info[PHLivePhotoInfoIsDegradedKey] as? Bool == true {return}
                continuation.resume(returning:value != nil)
            }
        }
    }

    static func livePhoto(_ asset: PHAsset) async -> PHLivePhoto? {
        await withCheckedContinuation { continuation in
            let options = PHLivePhotoRequestOptions()
            options.isNetworkAccessAllowed = true
            options.deliveryMode = .highQualityFormat
            PHImageManager.default().requestLivePhoto(for: asset, targetSize: CGSize(width: 1300, height: 1300),
                                                      contentMode: .aspectFit, options: options) { photo, info in
                if info?[PHImageResultIsDegradedKey] as? Bool == true { return }
                continuation.resume(returning: photo)
            }
        }
    }
    static func saveMovie(_ url:URL) async throws -> String {
        try await authorizeAdding()
        let fingerprint=try await Task.detached(priority:.utility) {try Self.fingerprint(url)}.value
        var identifier:String?
        try await PHPhotoLibrary.shared().performChanges {
            let request=PHAssetCreationRequest.forAsset();request.addResource(with:.video,fileURL:url,options:nil)
            identifier=request.placeholderForCreatedAsset?.localIdentifier
        }
        guard let identifier else{throw PhotoStoreError.photosSaveFailed}
        NativeLabLog.write(fingerprint.merging(["stage":"system_photos_movie_write","assetToken":token(identifier),"destination":"PHPhotoLibrary"]){_,new in new})
        return identifier
    }
    static func thumbnail(_ asset:PHAsset,size:CGSize, fullPreview:Bool=false) async -> UIImage? {
        await Task.detached(priority:.utility) {
            let options=PHImageRequestOptions();options.isSynchronous=true
            options.deliveryMode = fullPreview ? .highQualityFormat : .fastFormat
            options.resizeMode = .fast;options.isNetworkAccessAllowed=fullPreview
            var image:UIImage?
            PHImageManager.default().requestImage(for:asset,targetSize:size,contentMode:fullPreview ? .aspectFit : .aspectFill,options:options) { value,_ in image=value }
            return image
        }.value
    }
    static func writeResource(_ resource:PHAssetResource,to url:URL) async throws {
        let options=PHAssetResourceRequestOptions();options.isNetworkAccessAllowed=true
        try await withCheckedThrowingContinuation { (continuation:CheckedContinuation<Void,Error>) in
            PHAssetResourceManager.default().writeData(for:resource,toFile:url,options:options) { error in
                if let error {continuation.resume(throwing:error)} else{continuation.resume()}
            }
        }
    }
    struct Original {
        let data:Data
        let fileURL:URL
        let pairedVideo:URL?
        let identifier:String
    }
    static func original(_ asset:PHAsset) async throws -> Original {
        let resources=PHAssetResource.assetResources(for:asset)
        guard let photo=resources.first(where:{$0.type == .photo}) else{throw PhotoStoreError.invalidImage}
        let root=FileManager.default.temporaryDirectory.appendingPathComponent("PhotosOriginals",isDirectory:true).appendingPathComponent(UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        do {
        let url=root.appendingPathComponent(URL(fileURLWithPath:photo.originalFilename).lastPathComponent)
        try await writeResource(photo,to:url)
        var pair:URL?
        if asset.mediaSubtypes.contains(.photoLive) {
            guard let resource=resources.first(where:{$0.type == .pairedVideo}) else{throw PhotoStoreError.invalidRecord}
            let movie=root.appendingPathComponent("paired.mov")
            try await writeResource(resource,to:movie);pair=movie
        }
        let data=try Data(contentsOf:url,options:.mappedIfSafe)
        NativeLabLog.write(["stage":"system_photos_original_read","assetToken":token(asset.localIdentifier),"photoSHA256":hash(data),"photoBytes":data.count,"pairedVideo":pair != nil,"resourceTypes":resources.map{$0.type.rawValue},"source":"PHAssetResourceManager original resources"])
        return Original(data:data,fileURL:url,pairedVideo:pair,identifier:asset.localIdentifier)
        } catch {
            try? FileManager.default.removeItem(at:root)
            throw error
        }
    }
    static func video(_ asset:PHAsset) async -> AVAsset? {
        let options=PHVideoRequestOptions();options.version = .original;options.isNetworkAccessAllowed=true
        let result:AVAsset?=await withCheckedContinuation { continuation in
            PHImageManager.default().requestAVAsset(forVideo:asset,options:options) { value,_,_ in continuation.resume(returning:value) }
        }
        var report:[String:Any]=["stage":"system_photos_video_read","assetToken":token(asset.localIdentifier),"originalRequested":true,"assetReturned":result != nil]
        if let result {
            if let duration=try? await result.load(.duration),duration.seconds.isFinite {report["seconds"]=duration.seconds}
            if let tracks=try? await result.loadTracks(withMediaType:.video),let track=tracks.first {
                if let size=try? await track.load(.naturalSize) {report["width"]=size.width;report["height"]=size.height}
            }
            if let url=(result as? AVURLAsset)?.url,url.isFileURL {
                if let fingerprint=try? await Task.detached(priority:.utility,operation:{try Self.fingerprint(url)}).value {report.merge(fingerprint){_,new in new}}
            }
        }
        NativeLabLog.write(report)
        return result
    }
}

@MainActor
final class SystemPhotosModel:NSObject,ObservableObject,PHPhotoLibraryChangeObserver {
    @Published private(set) var assets:[PHAsset]=[]
    @Published private(set) var status=PHPhotoLibrary.authorizationStatus(for:.readWrite)
    @Published private(set) var thumbnail:UIImage?
    private(set) var thumbnailIdentifier: String?
    private var observing=false
    private var batchRefreshSuspended=false
    func setBatchRefreshSuspended(_ value:Bool) {
        batchRefreshSuspended=value
        if !value {Task {await refresh(requestAccess:false)}}
    }
    override init() {super.init()}
    deinit {if observing {PHPhotoLibrary.shared().unregisterChangeObserver(self)}}
    nonisolated func photoLibraryDidChange(_ changeInstance:PHChange) {Task { @MainActor [weak self] in await self?.refresh(requestAccess:false)}}
    func refresh(requestAccess:Bool) async {
        guard !batchRefreshSuspended else{return}
        var value=PHPhotoLibrary.authorizationStatus(for:.readWrite)
        if requestAccess,value == .notDetermined {value=await PHPhotoLibrary.requestAuthorization(for:.readWrite)}
        status=value
        guard value == .authorized || value == .limited else{
            if observing {PHPhotoLibrary.shared().unregisterChangeObserver(self);observing=false}
            assets=[];thumbnailIdentifier=nil;thumbnail=nil;return
        }
        if !observing {PHPhotoLibrary.shared().register(self);observing=true}
        let options=PHFetchOptions();options.sortDescriptors=[NSSortDescriptor(key:"creationDate",ascending:false)];options.fetchLimit=200
        let fetched=PHAsset.fetchAssets(with:options)
        var next:[PHAsset]=[];fetched.enumerateObjects {asset,_,_ in next.append(asset)};assets=next
        if let first = next.first {
            let image = await SystemPhotos.thumbnail(first,size:CGSize(width:160,height:160))
            guard assets.first?.localIdentifier == first.localIdentifier else {return}
            thumbnailIdentifier = image == nil ? nil : first.localIdentifier
            thumbnail = image
        } else {
            thumbnailIdentifier = nil
            thumbnail = nil
        }
        NativeLabLog.write(["stage":"system_photos_fetch","authorization":value.rawValue,"visibleRecentCount":next.count,"source":"PHAsset.fetchAssets","limit":200])
    }
    func manageLimitedSelection() {
        let scenes=UIApplication.shared.connectedScenes.compactMap{$0 as? UIWindowScene}
        guard var controller=scenes.flatMap(\.windows).first(where:{$0.isKeyWindow})?.rootViewController else{return}
        while let presented=controller.presentedViewController {controller=presented}
        PHPhotoLibrary.shared().presentLimitedLibraryPicker(from:controller)
    }
}

struct SystemPhotosBrowser:View {
    @ObservedObject var library:SystemPhotosModel
    let select:(PHAsset)->Void
    var body:some View {
        Group {
            if library.status == .authorized || library.status == .limited {
                ScrollView {
                    if library.status == .limited {
                        Button("管理可访问的照片") {library.manageLimitedSelection()}.padding(.vertical,8)
                    }
                    if library.assets.isEmpty {Text("图库中还没有可显示的项目。拍摄后会自动保存到这里。").foregroundStyle(.secondary).padding()}
                    LazyVGrid(columns:[GridItem(.adaptive(minimum:100),spacing:3)],spacing:3) {
                        ForEach(library.assets,id:\.localIdentifier) {asset in
                            if asset.mediaType == .video {NavigationLink {SystemVideoDetail(asset:asset)} label:{SystemAssetThumbnail(asset:asset)}}
                            else {Button {select(asset)} label:{SystemAssetThumbnail(asset:asset)}}
                        }
                    }
                }
            } else {
                ContentUnavailableView {
                    Label("访问系统照片",systemImage:"photo.on.rectangle")
                } description: {
                    Text("拍摄结果保存在系统照片图库。允许访问后，可在这里查看和打开原片。")
                } actions: {
                    Button("允许访问照片") {Task {
                        if library.status == .notDetermined {await library.refresh(requestAccess:true)}
                        else if let url=URL(string:UIApplication.openSettingsURLString) {await UIApplication.shared.open(url)}
                    }}
                }
            }
        }.task {await library.refresh(requestAccess:true)}
    }
}
private struct SystemAssetThumbnail:View {
    let asset:PHAsset
    @State private var image:UIImage?
    var body:some View {
        ZStack(alignment:.bottomLeading) {
            Rectangle().fill(.secondary.opacity(0.15)).aspectRatio(1,contentMode:.fit)
            if let image {Image(uiImage:image).resizable().scaledToFill().frame(height:110).clipped()}
            if asset.mediaType == .video {Label(duration,systemImage:"video.fill").font(.caption2).padding(4).background(.black.opacity(0.55)).foregroundStyle(.white)}
            else if asset.mediaSubtypes.contains(.photoLive) {Label("LIVE",systemImage:"livephoto").font(.caption2).padding(4).background(.black.opacity(0.55)).foregroundStyle(.white)}
        }.frame(height:110).clipped()
         .accessibilityElement(children:.ignore)
         .accessibilityLabel((asset.mediaType == .video ? "视频 " : (asset.mediaSubtypes.contains(.photoLive) ? "Live Photo " : "照片 "))+(asset.creationDate?.formatted(date:.abbreviated,time:.shortened) ?? ""))
         .task(id:asset.localIdentifier) {image=await SystemPhotos.thumbnail(asset,size:CGSize(width:320,height:320))}
    }
    private var duration:String {let seconds=Int(asset.duration);return String(format:"%d:%02d",seconds/60,seconds%60)}
}
struct SystemVideoDetail:View {
    let asset:PHAsset
    @State private var player:AVPlayer?
    @State private var failed=false
    @State private var playing=false
    @State private var itemObserver:NSKeyValueObservation?
    @State private var playbackObserver:NSKeyValueObservation?
    var body:some View {
        Group {
            if let player {
                VStack {
                    VideoPlayer(player:player)
                    Button {
                        if playing {player.pause()} else{player.play()}
                        playing.toggle()
                    } label: {Label(playing ? "暂停" : "播放",systemImage:playing ? "pause.fill" : "play.fill")}
                        .buttonStyle(.bordered).accessibilityLabel(playing ? "暂停系统视频" : "播放系统视频")
                }
            }
            else if failed {ContentUnavailableView("无法读取视频",systemImage:"exclamationmark.triangle",description:Text("请检查照片访问权限及网络连接。"))}
            else {ProgressView("正在读取系统照片中的视频…")}
        }.navigationTitle("视频").task {
            if let value=await SystemPhotos.video(asset) {
                guard !Task.isCancelled else{return}
                let item=AVPlayerItem(asset:value);let token=SystemPhotos.token(asset.localIdentifier)
                itemObserver=item.observe(\.status,options:[.initial,.new]) {item,_ in
                    NativeLabLog.write(["stage":"system_photos_video_ready","assetToken":token,"status":item.status.rawValue,"error":item.error?.localizedDescription ?? "none"])
                }
                let next=AVPlayer(playerItem:item)
                playbackObserver=next.observe(\.timeControlStatus,options:[.new]) {value,_ in
                    NativeLabLog.write(["stage":"system_photos_video_playback","assetToken":token,"timeControlStatus":value.timeControlStatus.rawValue,"seconds":value.currentTime().seconds.isFinite ? value.currentTime().seconds : 0])
                }
                player=next
            } else{failed=true}
        }.onReceive(NotificationCenter.default.publisher(for:.AVPlayerItemDidPlayToEndTime)) {event in
            if let item=event.object as? AVPlayerItem,item === player?.currentItem {playing=false;player?.seek(to:.zero)}
        }.onDisappear {player?.pause();playing=false;itemObserver=nil;playbackObserver=nil}
    }
}
