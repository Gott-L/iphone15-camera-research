import AVFoundation
import Foundation
import ImageIO
import Photos
import PhotosUI
import StylePortCore
import SwiftUI

@MainActor
final class SystemPhotosStyleBatch:ObservableObject {
    static let shared=SystemPhotosStyleBatch()
    @Published private(set) var running=false
    @Published private(set) var status="先检查图库，再试转少量照片。"
    @Published private(set) var processed=0
    @Published private(set) var total=0
    @Published private(set) var converted=0
    @Published private(set) var already=0
    @Published private(set) var pending=0
    @Published private(set) var archivedOriginals = 0
    @Published private(set) var recentIssues:[String]=[]
    private var ledger=StyleBatchLedger()
    private var loadError:Error?
    private var work:Task<Void,Never>?
    private var background:UIBackgroundTaskIdentifier = .invalid
    private var lastPilotSchema:Int64?
    private var lastPilotValid=false
    private var lastPilotKey:String?
    private let stateURL=URL.documentsDirectory.appendingPathComponent("StyleBatch/state.json")
    private let albumName="Palette · 可调摄影风格"
    private init() {
        do {ledger=try StyleBatchLedger.load(from:stateURL);updateCounts()}
        catch {loadError=error;status="进度文件无法读取，已停止写入。"}
    }
    var report:[String:Any] {
        ["stage":"system_style_batch_status","running":running,"processed":processed,"total":total,
         "converted":converted,"alreadyCompatible":already,"pending":pending,"status":status,
         "archivedOriginals": archivedOriginals,
         "replacedAlbumMemberships": ledger.albumPlacements?.values.reduce(0) { $0 + $1.replacedMemberships } ?? 0,
         "readOnlyAlbumMemberships": ledger.albumPlacements?.values.reduce(0) { $0 + $1.readOnlyMemberships } ?? 0,
         "liveSchemaVerified":ledger.verifiedLiveSchema.map{Int($0)} ?? 0]
    }
    func savedIdentifier(token:String) -> String? {
        for r in ledger.receipts.values {
            if let id = r.outputIdentifier, SystemPhotos.token(id) == token { return id }
        }
        return nil
    }
    func audit() {
        guard !running else{return}
        let auth=PHPhotoLibrary.authorizationStatus(for:.readWrite)
        guard auth == .authorized || auth == .limited else{status="需要系统照片读取权限。";return}
        let copies = visibleRecordedCopies()
        let assets = PHAsset.fetchAssets(with: fetchOptions())
        var photos = 0, live = 0, hidden = 0, originalReady = 0, copyReady = 0, livePairs = 0, unavailable = 0
        assets.enumerateObjects { asset, _, _ in
            guard !self.isOutput(asset) else { return }
            photos += 1
            let isLive = asset.mediaSubtypes.contains(.photoLive)
            if isLive { live += 1 }
            if asset.isHidden { hidden += 1 }
            let key = StyleBatchLedger.key(identifier: asset.localIdentifier, modified: asset.modificationDate)
            guard let record = self.ledger.receipts[key] else { return }
            if record.status == "already" { originalReady += 1; return }
            guard record.status == "converted", let id = record.outputIdentifier else { return }
            guard let copy = copies[id] else { unavailable += 1; return }
            guard self.hasRequiredMedia(copy, for: asset) else { unavailable += 1; return }
            if isLive { livePairs += 1 }
            copyReady += 1
        }
        let remaining = photos - originalReady - copyReady
        status = "可访问 \(photos) 张照片，其中 \(live) 张 Live Photo。已核对 \(copyReady) 个兼容副本，\(originalReady) 张原片已有风格。"
        NativeLabLog.write(["stage":"system_style_batch_inventory","photoCount":photos,"liveCount":live,
                            "hiddenCount":hidden,"authorization":auth.rawValue,"currentOriginalsAlreadyStyled":originalReady,
                            "currentVisibleCopies":copyReady,"currentVisibleLivePairs":livePairs,
                            "unavailableRecordedCopies":unavailable,"currentUnconfirmed":remaining])
    }

    private func identicalStill(_ source: PHAsset, output: Converted, excluding key: String) async throws -> String? {
        guard !source.mediaSubtypes.contains(.photoLive), output.pair == nil else { return nil }
        let ids = ledger.stillCandidates(source:source.localIdentifier,excluding:key,bytes:output.photo.count)
        guard !ids.isEmpty else { return nil }
        let candidates = PHAsset.fetchAssets(withLocalIdentifiers:ids,options:fetchOptions())
        if candidates.count == 0, PHPhotoLibrary.authorizationStatus(for:.readWrite) == .limited {
            throw PhotoStoreError.photosAccessDenied
        }
        for i in 0..<candidates.count {
            try Task.checkCancellation()
            let copy = candidates.object(at:i)
            guard !copy.mediaSubtypes.contains(.photoLive),
                  copy.pixelWidth == source.pixelWidth, copy.pixelHeight == source.pixelHeight,
                  let original = PHAssetResource.assetResources(for:copy).first(where:{$0.type == .photo})
            else { continue }
            let url = output.root.appendingPathComponent("check-\(UUID()).heic")
            defer {try? FileManager.default.removeItem(at:url)}
            try await SystemPhotos.writeResource(original,to:url)
            let bytes = try Data(contentsOf:url,options:.mappedIfSafe)
            if bytes == output.photo {
                NativeLabLog.write(["stage":"system_still_exact_reuse","sourceToken":SystemPhotos.token(source.localIdentifier),
                                    "assetToken":SystemPhotos.token(copy.localIdentifier),"bytes":bytes.count])
                return copy.localIdentifier
            }
        }
        return nil
    }

    func prepareSystemStill(_ source: PHAsset, saveCopy: Bool) async throws -> [String: Any] {
        guard !running, loadError == nil, source.mediaType == .image,
              !source.mediaSubtypes.contains(.photoLive) else { throw PhotoStoreError.invalidRecord }
        running = true
        defer { running = false }
        let panorama = source.mediaSubtypes.contains(.photoPanorama)
        let key = StyleBatchLedger.key(identifier: source.localIdentifier, modified: source.modificationDate)
        var result: [String: Any] = ["width": source.pixelWidth, "height": source.pixelHeight, "panorama": panorama,
                                     "sourceToken": SystemPhotos.token(source.localIdentifier)]
        let converted: Converted
        do { converted = try await convert(source, live: false, schema: 16, fullResolution: true) }
        catch StyleBatchError.alreadyCompatible {
            result["alreadyCompatible"] = true
            return result
        }
        defer { try? FileManager.default.removeItem(at: converted.root) }
        guard let image = CGImageSourceCreateWithData(converted.photo as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              [width, height].sorted() == [source.pixelWidth, source.pixelHeight].sorted()
        else { throw StyleBatchError.sizeMismatch }
        result["outputWidth"] = width
        result["outputHeight"] = height
        result["widthPreserved"] = true
        result["hdrGainMapPreserved"] = converted.hdr
        result["rasterConverted"] = converted.raster
        result["bytes"] = converted.photo.count
        if !saveCopy, ProcessInfo.processInfo.arguments.contains("--native-camera-lab") {
            // Exercise the modified-date path without changing the ledger or saving any file.
            let exact = try await identicalStill(source,output:converted,excluding:key)
            result["earlierIdenticalCopy"] = exact != nil
        }
        if saveCopy {
            let album = try await ensureAlbum()
            let recorded = ledger.receipts[key]?.outputIdentifier
            let identifier: String
            if let recorded, PHAsset.fetchAssets(withLocalIdentifiers: [recorded], options: fetchOptions()).firstObject != nil {
                identifier = recorded
                result["reused"] = true
            } else if let existing = existingOutputs(in: album)[key] {
                identifier = existing
                result["reused"] = true
            } else if let exact = try await identicalStill(source,output:converted,excluding:key) {
                identifier = exact
                result["reused"] = true
                result["sameContentAcrossDates"] = true
            } else {
                result["reused"] = false
                identifier = try await save(converted.photo, pair: nil, source: source, album: album,
                                            filename: StyleBatchLedger.filename(key))
            }
            var next = ledger
            next.receipts[key] = StyleBatchReceipt(sourceIdentifier: source.localIdentifier, sourceKey: key,
                status: "converted", outputIdentifier: identifier, detail: "单张系统照片风格", bytes: converted.photo.count)
            try next.save(to: stateURL)
            ledger = next
            updateCounts()
            result["assetToken"] = SystemPhotos.token(identifier)
            guard let copy = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: fetchOptions()).firstObject,
                  let photo = PHAssetResource.assetResources(for: copy).first(where: { $0.type == .photo }) else {
                throw StyleBatchError.missingPhoto
            }
            result["photosPanorama"] = copy.mediaSubtypes.contains(.photoPanorama)
            result["photosWidth"] = copy.pixelWidth
            result["photosHeight"] = copy.pixelHeight
            let savedFile = converted.root.appendingPathComponent("readback.heic")
            try await SystemPhotos.writeResource(photo, to: savedFile)
            let saved = try Data(contentsOf: savedFile, options: .mappedIfSafe)
            let kind = StylePorter.eligibility(of: saved, allowSDR: true)
            guard kind == .addTexture || kind == .alreadyStyled,
                  copy.pixelWidth == source.pixelWidth, copy.pixelHeight == source.pixelHeight,
                  try StyleBatchConversion.pixelSignature(saved) == StyleBatchConversion.pixelSignature(converted.photo),
                  !converted.hdr || StyleBatchConversion.hdrGainMap(saved) != nil else {
                throw StyleBatchError.readbackMismatch
            }
            result["photosStyleVerified"] = true
            result["photosOriginalSHA256"] = SystemPhotos.hash(saved)
            result["sameEncodedBytes"] = saved == converted.photo
        }
        return result
    }

    func verifyNativeStill(panorama: Bool, since: Date? = nil, filename: String? = nil, saveCopy: Bool = false) async throws -> [String: Any] {
        let authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard authorization == .authorized || authorization == .limited else { throw PhotoStoreError.photosAccessDenied }
        guard !saveCopy || since != nil else { throw PhotoStoreError.invalidRecord }
        let options = fetchOptions()
        options.includeHiddenAssets = false
        let candidates: PHFetchResult<PHAsset>
        if panorama {
            guard let album = PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: .smartAlbumPanoramas,
                options: nil).firstObject else { return ["available": false] }
            candidates = PHAsset.fetchAssets(in: album, options: options)
        } else {
            candidates = PHAsset.fetchAssets(with: options)
        }
        for index in 0..<candidates.count {
            let source = candidates.object(at: index)
            if let since, (source.creationDate ?? .distantPast) < since { break }
            guard !source.mediaSubtypes.contains(.photoLive), !source.mediaSubtypes.contains(.photoScreenshot),
                  source.mediaSubtypes.contains(.photoPanorama) == panorama, !isOutput(source) else { continue }
            if let filename {
                let original = PHAssetResource.assetResources(for: source).first { $0.type == .photo }
                guard original?.originalFilename == filename else { continue }
            }
            var result = try await prepareSystemStill(source, saveCopy: saveCopy)
            result["available"] = true
            if let date = source.creationDate {
                result["sourceCaptureTime"] = ISO8601DateFormatter().string(from: date)
            }
            return result
        }
        return ["available": false]
    }
    func start(limit:Int?=nil,livePilotSchema:Int64?=nil) {
        guard !running else{return}
        guard loadError == nil else{status="进度文件无法读取，保留现有进度；没有继续写入。";return}
        let auth=PHPhotoLibrary.authorizationStatus(for:.readWrite)
        guard auth == .authorized || auth == .limited else{status="需要系统照片读取权限。";return}
        if let s=livePilotSchema,!([14,16].contains(s)) {return}
        if livePilotSchema != nil || ledger.cursor>=ledger.queue.count || ledger.queue.isEmpty {
            let assets=PHAsset.fetchAssets(with:fetchOptions());var ids:[String]=[]
            assets.enumerateObjects {asset,_,stop in
                if self.isOutput(asset) {return}
                if livePilotSchema != nil {
                    guard asset.mediaSubtypes.contains(.photoLive),!asset.isHidden else{return}
                    ids.append(asset.localIdentifier);stop.pointee=true
                } else {ids.append(asset.localIdentifier)}
            }
            ledger.queue=ids;ledger.cursor=0
        }
        do {try ledger.save(to:stateURL)} catch {status="无法保存进度："+error.localizedDescription;return}
        running=true;status=livePilotSchema == nil ? "正在准备批处理…" : "正在验证完整 Live Photo…"
        UIApplication.shared.isIdleTimerDisabled=true
        background=UIApplication.shared.beginBackgroundTask(withName:"PaletteStylesBatch") { [weak self] in
            Task { @MainActor in self?.stop();self?.endBackground() }
        }
        work=Task {await run(limit:limit,pilotSchema:livePilotSchema)}
    }
    func stop() {work?.cancel();if running {status="当前步骤结束后停止，进度保留。"}}

    func auditAudio(copyKey: String) {
        let stage = "system_style_batch_audio_audit"
        guard !running, copyKey.count == 64, copyKey.allSatisfy({ $0.isHexDigit }),
              let receipt = ledger.receipts[copyKey], receipt.status == "converted",
              let identifier = receipt.outputIdentifier,
              let source = PHAsset.fetchAssets(withLocalIdentifiers: [receipt.sourceIdentifier], options: fetchOptions()).firstObject,
              let copy = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: fetchOptions()).firstObject,
              source.mediaSubtypes.contains(.photoLive), copy.mediaSubtypes.contains(.photoLive) else {
            NativeLabLog.write(["stage": stage, "result": "matching Live Photo receipt unavailable"])
            return
        }
        Task {
            let root = URL.temporaryDirectory.appending(path: "PaletteAudioCheck-\(UUID())", directoryHint: .isDirectory)
            defer { try? FileManager.default.removeItem(at: root) }
            do {
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                let originals = PHAssetResource.assetResources(for: source)
                let originalType: PHAssetResourceType = originals.contains { $0.type == .fullSizePhoto } ? .fullSizePairedVideo : .pairedVideo
                guard let originalResource = originals.first(where: { $0.type == originalType }),
                      let copyResource = PHAssetResource.assetResources(for: copy).first(where: { $0.type == .pairedVideo }) else {
                    throw StyleBatchError.missingPhoto
                }
                let original = root.appending(path: "original.mov")
                let converted = root.appending(path: "copy.mov")
                try await SystemPhotos.writeResource(originalResource, to: original)
                try await SystemPhotos.writeResource(copyResource, to: converted)
                let originalTracks = try await AVURLAsset(url: original).loadTracks(withMediaType: .audio).count
                let outputTracks = try await AVURLAsset(url: converted).loadTracks(withMediaType: .audio).count
                let mediaMatches = try LivePhotoVideo.preservesOriginalMedia(
                    Data(contentsOf: original, options: .mappedIfSafe), in: Data(contentsOf: converted, options: .mappedIfSafe))
                NativeLabLog.write(["stage": stage, "copyKey": copyKey, "originalAudioTracks": originalTracks,
                    "copiedAudioTracks": outputTracks, "pictureAndAudioSamplesUnchanged": mediaMatches])
            } catch { NativeLabLog.write(["stage": stage, "error": error.localizedDescription]) }
        }
    }
    func organize(limit: Int? = nil) {
        guard !running, loadError == nil else { return }
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else {
            status = "整理原相簿需要完整的照片访问权限。"
            return
        }
        running = true
        status = "正在整理已转换照片…"
        UIApplication.shared.isIdleTimerDisabled = true
        background = UIApplication.shared.beginBackgroundTask(withName: "PaletteStylesAlbums") { [weak self] in
            Task { @MainActor in self?.stop(); self?.endBackground() }
        }
        work = Task { await organizeConverted(limit: limit) }
    }

    private func organizeConverted(limit: Int?) async {
        defer {
            running = false
            work = nil
            UIApplication.shared.isIdleTimerDisabled = false
            endBackground()
            NativeLabLog.write(report)
        }
        do {
            let archive = try await ensureOriginalArchive()
            let candidates = ledger.receipts.values.filter { $0.status == "converted" && $0.outputIdentifier != nil }
            let sourceIDs = Array(Set(candidates.map(\.sourceIdentifier)))
            let assets = PHAsset.fetchAssets(withLocalIdentifiers: sourceIDs, options: fetchOptions())
            var organized = 0, failed = 0
            for index in 0..<assets.count {
                try Task.checkCancellation()
                let source = assets.object(at: index)
                let key = StyleBatchLedger.key(identifier: source.localIdentifier, modified: source.modificationDate)
                guard let receipt = ledger.receipts[key], receipt.status == "converted",
                      let copyID = receipt.outputIdentifier, ledger.albumPlacements?[copyID] == nil,
                      let copy = PHAsset.fetchAssets(withLocalIdentifiers: [copyID], options: fetchOptions()).firstObject else {
                    continue
                }
                do {
                    let result = try await SystemPhotosAlbumPlacement.moveOriginal(
                        source, copy: copy, archive: archive, reviewAlbumID: ledger.albumIdentifier)
                    var next = ledger
                    var entries = next.albumPlacements ?? [:]
                    entries[copyID] = StyleBatchPlacement(sourceIdentifier: source.localIdentifier,
                        replacedMemberships: result.replaced, readOnlyMemberships: result.readOnly)
                    next.albumPlacements = entries
                    let updated = PHAsset.fetchAssets(withLocalIdentifiers: [source.localIdentifier], options: fetchOptions()).firstObject
                    let currentKey = StyleBatchLedger.key(identifier: source.localIdentifier, modified: updated?.modificationDate ?? source.modificationDate)
                    if currentKey != key {
                        next.receipts[currentKey] = StyleBatchReceipt(sourceIdentifier: receipt.sourceIdentifier,
                            sourceKey: currentKey, status: receipt.status, outputIdentifier: copyID, detail: receipt.detail, bytes: receipt.bytes)
                    }
                    try next.save(to: stateURL)
                    ledger = next
                    updateCounts()
                    organized += 1
                    status = "已归档 \(archivedOriginals) 张原片。"
                    if let limit, organized >= limit { break }
                } catch {
                    failed += 1
                    recentIssues = Array((recentIssues + [error.localizedDescription]).suffix(12))
                }
            }
            status = "本轮整理 \(organized) 张，未完成 \(failed) 张。累计归档原片 \(archivedOriginals) 张。"
        } catch is CancellationError {
            status = "相簿整理已停止，可从已保存的进度继续。"
        } catch {
            status = "无法整理相簿：" + error.localizedDescription
        }
    }

    private func ensureOriginalArchive() async throws -> PHAssetCollection {
        if let id = ledger.originalArchiveIdentifier,
           let archive = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject {
            return archive
        }
        var created: String?
        try await PHPhotoLibrary.shared().performChanges {
            created = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: "Palette · 转换前原片")
                .placeholderForCreatedAssetCollection.localIdentifier
        }
        guard let created,
              let archive = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [created], options: nil).firstObject else {
            throw PhotoStoreError.photosSaveFailed
        }
        var next = ledger
        next.originalArchiveIdentifier = created
        try next.save(to: stateURL)
        ledger = next
        return archive
    }

    func saveStyledCameraCapture(original: Data, copy: Data) async throws -> String {
        guard loadError == nil else { throw PhotoStoreError.invalidRecord }
        try await SystemPhotos.authorizeAdding()
        let archive = try await ensureOriginalArchive()
        let format = try PhotoStore.imageFormat(original)
        let date = Date()
        var identifier: String?
        try await PHPhotoLibrary.shared().performChanges {
            guard let archiveRequest = PHAssetCollectionChangeRequest(for: archive) else { return }
            let originalRequest = PHAssetCreationRequest.forAsset()
            let originalOptions = PHAssetResourceCreationOptions()
            originalOptions.uniformTypeIdentifier = format.identifier
            originalRequest.addResource(with: .photo, data: original, options: originalOptions)
            originalRequest.creationDate = date
            guard let originalPlaceholder = originalRequest.placeholderForCreatedAsset else { return }
            let styledRequest = PHAssetCreationRequest.forAsset()
            let styledOptions = PHAssetResourceCreationOptions()
            styledOptions.uniformTypeIdentifier = "public.heic"
            styledOptions.originalFilename = "PaletteCameraStyle-\(UUID().uuidString).heic"
            styledRequest.addResource(with: .photo, data: copy, options: styledOptions)
            styledRequest.creationDate = date
            archiveRequest.addAssets([originalPlaceholder] as NSArray)
            identifier = originalPlaceholder.localIdentifier
        }
        guard let identifier else { throw PhotoStoreError.photosSaveFailed }
        NativeLabLog.write(["stage": "camera_software_style_saved", "styledBytes": copy.count,
                            "originalBytes": original.count, "originalArchived": true])
        return identifier
    }
    func confirmLivePilot(schema:Int64) {
        guard !running,lastPilotValid,lastPilotSchema==schema else{status="完整动态配对尚未验证，不能启用整库动态转换。";return}
        var next=ledger
        next.verifiedLiveSchema=schema
        if let key=lastPilotKey,let receipt=next.receipts[key],
           let asset=PHAsset.fetchAssets(withLocalIdentifiers:[receipt.sourceIdentifier],options:nil).firstObject {
            let base=StyleBatchLedger.key(identifier:asset.localIdentifier,modified:asset.modificationDate)
            next.receipts[base]=StyleBatchReceipt(sourceIdentifier:receipt.sourceIdentifier,sourceKey:base,status:"converted",outputIdentifier:receipt.outputIdentifier,detail:"完整动态系统编辑验证通过",bytes:receipt.bytes)
        }
        do {try next.save(to:stateURL);ledger=next;updateCounts();status="动态配对已验证，已记录系统相册编辑测试通过的格式。"}
        catch {status=error.localizedDescription}
    }
    private func endBackground() {
        if background != .invalid {UIApplication.shared.endBackgroundTask(background);background = .invalid}
    }
    private func run(limit:Int?,pilotSchema:Int64?) async {
        defer {running=false;work=nil;UIApplication.shared.isIdleTimerDisabled=false;endBackground();NativeLabLog.write(report)}
        do {
            let album=try await ensureAlbum();let known=existingOutputs(in:album)
            let visibleCopies = visibleRecordedCopies()
            let canVerifyMissing = PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized
            var made=0
            while ledger.cursor<ledger.queue.count {
                try Task.checkCancellation()
                if ledger.cursor.isMultiple(of: 32) { await Task.yield() }
                let identifier=ledger.queue[ledger.cursor]
                guard let asset=PHAsset.fetchAssets(withLocalIdentifiers:[identifier],options:fetchOptions()).firstObject else{
                    try advance();continue
                }
                let base=StyleBatchLedger.key(identifier:identifier,modified:asset.modificationDate)
                let key=pilotSchema.map{SystemPhotos.hash(Data((base+"-pilot-\($0)").utf8))} ?? base
                if pilotSchema == nil, let receipt = ledger.receipts[key] {
                    let copy = receipt.outputIdentifier.flatMap { visibleCopies[$0] }
                    let usable = copy.map { hasRequiredMedia($0, for: asset) } ?? !canVerifyMissing
                    if receipt.status == "already" || (receipt.status == "converted" && usable) {
                        try advance(); continue
                    }
                }
                let live=asset.mediaSubtypes.contains(.photoLive)
                let schema=pilotSchema ?? ledger.verifiedLiveSchema
                if live,schema == nil {
                    try record(asset,key:key,status:"pending",output:nil,detail:"Live Photo等待完整配对与系统编辑验证",bytes:0);continue
                }
                if let recovered = known[key],
                   let candidate = PHAsset.fetchAssets(withLocalIdentifiers: [recovered], options: fetchOptions()).firstObject,
                   hasRequiredMedia(candidate, for: asset) {
                    if let schema=pilotSchema {
                        let checked=try await convert(asset,live:true,schema:schema)
                        defer {try? FileManager.default.removeItem(at:checked.root)}
                        lastPilotSchema=schema;lastPilotValid=checked.pairAccepted;lastPilotKey=key
                        NativeLabLog.write(["stage":"live_style_pilot_result","schema":schema,"pairAccepted":checked.pairAccepted,"mainMediaPreserved":checked.mainMediaPreserved,"assetToken":SystemPhotos.token(recovered),"sourceToken":SystemPhotos.token(identifier),"recovered":true])
                    }
                    try record(asset,key:key,status:"converted",output:recovered,detail:"已恢复上次保存的副本",bytes:0);continue
                }
                status="正在处理 \(ledger.cursor+1) / \(ledger.queue.count)"+(live ? " · Live Photo" : "")
                do {
                    let values=try FileManager.default.temporaryDirectory.resourceValues(forKeys:[.volumeAvailableCapacityForImportantUsageKey])
                    if let free=values.volumeAvailableCapacityForImportantUsage,free<512*1024*1024 {throw StyleBatchError.insufficientSpace}
                    let output=try await convert(asset,live:live,schema:schema ?? 16)
                    defer {try? FileManager.default.removeItem(at:output.root)}
                    try Task.checkCancellation()
                    let filename=pilotSchema.map{"PaletteLivePilot-s\($0)-\(key).heic"} ?? StyleBatchLedger.filename(key)
                    if !live, pilotSchema == nil,
                       let exact = try await identicalStill(asset,output:output,excluding:key) {
                        try record(asset,key:key,status:"converted",output:exact,detail:"沿用已核对的可调色照片",bytes:output.photo.count)
                        continue
                    }
                    let saved=try await save(output.photo,pair:output.pair,source:asset,album:album,filename:filename)
                    let detail = live ? "照片及原始动态/音频保留，已添加风格轨"
                        : output.raster ? (output.hdr ? "保留 HDR 增益图的 HEIC 副本" : "SDR 转码副本")
                        : "保留原图像的兼容副本"
                    try record(asset,key:key,status:"converted",output:saved,detail:detail,bytes:output.photo.count)
                    if let s=pilotSchema {lastPilotSchema=s;lastPilotValid=output.pairAccepted;lastPilotKey=key
                        NativeLabLog.write(["stage":"live_style_pilot_result","schema":s,"pairAccepted":output.pairAccepted,"mainMediaPreserved":output.mainMediaPreserved,"assetToken":SystemPhotos.token(saved),"sourceToken":SystemPhotos.token(identifier)])}
                    made+=1
                    if let limit,made>=limit {status="试转完成，已保存 \(made) 个兼容副本。";return}
                } catch is CancellationError {throw CancellationError()}
                catch StyleBatchError.alreadyCompatible {try record(asset,key:key,status:"already",output:nil,detail:"已有摄影风格",bytes:0)}
                catch StyleBatchError.insufficientSpace {throw StyleBatchError.insufficientSpace}
                catch {
                    let message=error.localizedDescription
                    try record(asset,key:key,status:"pending",output:nil,detail:message,bytes:0)
                    recentIssues=Array((recentIssues+[message]).suffix(12))
                }
            }
            status="本轮完成：兼容副本 \(converted)，已有风格 \(already)，待处理 \(pending)。"
        } catch is CancellationError {status="已停止，进度保留，可继续处理。"}
        catch {status="已停止："+error.localizedDescription+" 进度保留。"}
    }
    private struct Converted {
        let root:URL;let photo:Data;let pair:URL?;let raster:Bool;let hdr:Bool;let pairAccepted:Bool;let mainMediaPreserved:Bool
    }
    private func convert(_ asset:PHAsset,live:Bool,schema:Int64,fullResolution:Bool=false) async throws -> Converted {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent("StyleBatch",isDirectory:true).appendingPathComponent(UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        do {
            let resources=PHAssetResource.assetResources(for:asset)
            guard let original=resources.first(where:{$0.type == .photo}) else{throw StyleBatchError.missingPhoto}
            let full=resources.first(where:{$0.type == .fullSizePhoto})
            let sourceURL=root.appendingPathComponent("source.bin")
            try await SystemPhotos.writeResource(full ?? original,to:sourceURL)
            let data=try Data(contentsOf:sourceURL,options:.mappedIfSafe)
            let eligibility=StylePorter.eligibility(of:data,allowSDR:true)
            let hasStyle = eligibility == .addTexture || eligibility == .alreadyStyled
            var movie: URL?
            if live {
                let pairType: PHAssetResourceType = full == nil ? .pairedVideo : .fullSizePairedVideo
                guard let resource = resources.first(where: { $0.type == pairType }) else {
                    throw NSError(domain: "PaletteStyles", code: 1,
                                  userInfo: [NSLocalizedDescriptionKey: "Live Photo 缺少与封面匹配的动态资源。"])
                }
                let url = root.appendingPathComponent("source.mov")
                try await SystemPhotos.writeResource(resource, to: url)
                if hasStyle, try LivePhotoVideo.parts(of: Data(contentsOf: url, options: .mappedIfSafe)).isSuperset(of: .style) {
                    throw StyleBatchError.alreadyCompatible
                }
                movie = url
            } else if hasStyle {
                throw StyleBatchError.alreadyCompatible
            }

            let output: StyleBatchOutput
            if hasStyle {
                output = StyleBatchOutput(data: data, rasterConverted: false,
                                          hdrPreserved: StyleBatchConversion.hdrGainMap(data) != nil, warnings: [])
            } else {
                let date = asset.creationDate
                output = try await Task.detached(priority: .utility) {
                    try StyleBatchConversion.convert(data, date: date, livePhoto: live, schema: schema, fullResolution: fullResolution)
                }.value
            }
            try Task.checkCancellation()
            var pair:URL?;var accepted=false
            if let source = movie {
                let target=root.appendingPathComponent("styled.mov")
                try await Task.detached(priority:.utility) {
                    try await SystemPhotos.prepareStyledLiveMovie(source:source,target:target)
                }.value
                let still=root.appendingPathComponent("styled.heic");try output.data.write(to:still,options:.atomic)
                accepted=await SystemPhotos.acceptsLivePair(still:still,movie:target)
                guard accepted else{throw NSError(domain:"PaletteStyles",code:2,userInfo:[NSLocalizedDescriptionKey:"系统未接受动态照片配对，原片保留。"])}
                pair=target
            }
            return Converted(root:root,photo:output.data,pair:pair,raster:output.rasterConverted,hdr:output.hdrPreserved,pairAccepted:accepted,mainMediaPreserved:true)
        } catch {try? FileManager.default.removeItem(at:root);throw error}
    }
    private func save(_ data:Data,pair:URL?,source:PHAsset,album:PHAssetCollection,filename:String) async throws -> String {
        var identifier:String?
        try await PHPhotoLibrary.shared().performChanges {
            let request=PHAssetCreationRequest.forAsset();let options=PHAssetResourceCreationOptions()
            options.originalFilename=filename;options.uniformTypeIdentifier="public.heic"
            request.addResource(with:.photo,data:data,options:options)
            if let pair {request.addResource(with:.pairedVideo,fileURL:pair,options:nil)}
            request.creationDate=source.creationDate;request.location=source.location
            request.isFavorite=source.isFavorite;request.isHidden=source.isHidden
            if let placeholder=request.placeholderForCreatedAsset {
                identifier=placeholder.localIdentifier
                PHAssetCollectionChangeRequest(for:album)?.addAssets([placeholder] as NSArray)
            }
        }
        guard let identifier else{throw PhotoStoreError.photosSaveFailed}
        NativeLabLog.write(["stage":"system_style_batch_write","assetToken":SystemPhotos.token(identifier),"sourceToken":SystemPhotos.token(source.localIdentifier),"bytes":data.count,"live":pair != nil,"hiddenPreserved":source.isHidden])
        return identifier
    }
    private func ensureAlbum() async throws -> PHAssetCollection {
        if let id=ledger.albumIdentifier,let album=PHAssetCollection.fetchAssetCollections(withLocalIdentifiers:[id],options:nil).firstObject {return album}
        var id:String?
        try await PHPhotoLibrary.shared().performChanges {id=PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle:self.albumName).placeholderForCreatedAssetCollection.localIdentifier}
        guard let id,let album=PHAssetCollection.fetchAssetCollections(withLocalIdentifiers:[id],options:nil).firstObject else{throw PhotoStoreError.photosSaveFailed}
        ledger.albumIdentifier=id;try ledger.save(to:stateURL);return album
    }
    private func hasRequiredMedia(_ copy: PHAsset, for source: PHAsset) -> Bool {
        guard source.mediaSubtypes.contains(.photoLive) else { return copy.mediaType == .image }
        return copy.mediaSubtypes.contains(.photoLive) &&
            PHAssetResource.assetResources(for: copy).contains { $0.type == .pairedVideo }
    }
    private func visibleRecordedCopies() -> [String: PHAsset] {
        let ids = Set(ledger.receipts.values.compactMap(\.outputIdentifier))
        guard !ids.isEmpty else { return [:] }
        var found: [String: PHAsset] = [:]
        PHAsset.fetchAssets(withLocalIdentifiers: Array(ids), options: fetchOptions()).enumerateObjects { asset, _, _ in
            found[asset.localIdentifier] = asset
        }
        return found
    }
    private func existingOutputs(in album:PHAssetCollection)->[String:String] {
        var output:[String:String]=[:]
        PHAsset.fetchAssets(in:album,options:fetchOptions()).enumerateObjects {asset,_,_ in
            for r in PHAssetResource.assetResources(for:asset) where r.type == .photo {
                let name=r.originalFilename
                if (name.hasPrefix("PaletteStyle-v1-") || name.hasPrefix("PaletteLivePilot-")),name.hasSuffix(".heic") {
                    let key=String(name.dropLast(5).suffix(64))
                    if key.count==64 {output[key]=asset.localIdentifier}
                }
            }
        }
        return output
    }
    private func isOutput(_ asset:PHAsset)->Bool {
        PHAssetResource.assetResources(for:asset).contains {r in
            r.originalFilename.hasPrefix("PaletteStyle-v1-") || r.originalFilename.hasPrefix("PaletteLivePilot-")
                || r.originalFilename.hasPrefix("PaletteCameraStyle-")
        }
    }
    private func fetchOptions()->PHFetchOptions {
        let o=PHFetchOptions();o.predicate=NSPredicate(format:"mediaType == %d",PHAssetMediaType.image.rawValue)
        o.sortDescriptors=[NSSortDescriptor(key:"creationDate",ascending:false)];o.includeHiddenAssets=true;o.includeAllBurstAssets=true
        return o
    }
    private func record(_ asset:PHAsset,key:String,status:String,output:String?,detail:String,bytes:Int) throws {
        var next=ledger
        next.record(StyleBatchReceipt(sourceIdentifier:asset.localIdentifier,sourceKey:key,status:status,outputIdentifier:output,detail:detail,bytes:bytes))
        try next.save(to:stateURL);ledger=next;updateCounts()
    }
    private func advance() throws {
        var next = ledger
        next.cursor += 1
        // Rechecking read-only skips after an interruption is safe. Every write still checkpoints immediately.
        if next.cursor.isMultiple(of: 64) || next.cursor == next.queue.count { try next.save(to: stateURL) }
        ledger = next
        processed = next.cursor
    }
    private func updateCounts() {
        processed=ledger.cursor;total=ledger.queue.count
        converted=Set(ledger.receipts.values.filter{$0.status=="converted"}.compactMap(\.outputIdentifier)).count
        already=ledger.receipts.values.filter{$0.status=="already"}.count
        let completeSources = Set(ledger.receipts.values.filter { $0.status == "converted" || $0.status == "already" }.map(\.sourceIdentifier))
        let pendingSources = Set(ledger.receipts.values.filter { $0.status == "pending" }.map(\.sourceIdentifier))
        pending = pendingSources.intersection(ledger.queue).subtracting(completeSources).count
        archivedOriginals = Set(ledger.albumPlacements?.values.map(\.sourceIdentifier) ?? []).count
    }
}

struct SystemPhotosStyleBatchView:View {
    @ObservedObject var model:SystemPhotosStyleBatch
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    var body:some View {
        NavigationStack {
            Form {
                Section("系统相册摄影风格兼容") {
                    Text("保留原片，把兼容副本集中放进“Palette · 可调摄影风格”相册。已有风格的照片跳过，进度支持续接。")
                    Text("JPEG 和截图会转为 HEIC。HDR 照片通过增益图检查后才保存。隐藏照片的副本保持隐藏。")
                    Text("Live Photo先单独验证照片、动态配对和系统编辑；验证通过后再加入整库处理。")
                }
                Section("处理进度") {
                    Text(model.status)
                    if model.total>0 {ProgressView(value:Double(model.processed),total:Double(model.total));Text("\(model.processed) / \(model.total)")}
                    Text("兼容副本 \(model.converted) · 已有风格 \(model.already) · 待处理 \(model.pending)")
                    Button("检查全部可访问照片") {model.audit()}.disabled(model.running)
                    Button("试转三张照片") {model.start(limit:3)}.disabled(model.running)
                    Button("继续处理全部照片") {model.start()}.disabled(model.running)
                    Button("停止并保留进度") {model.stop()}.disabled(!model.running)
                }
                Section("动态照片验证") {
                    Button("验证最新Live Photo完整转换") {model.start(limit:1,livePilotSchema:16)}.disabled(model.running)
                    Text("验证副本保留原始视频与声音，添加来自同一段视频的缩略图及风格轨。系统编辑验证通过后才处理其余动态照片。")
                }
                Section("整理原片和可调副本") {
                    Text("原片归入“Palette · 转换前原片”，副本接替原片在普通相簿中的位置。图库会显示原片和副本。")
                    Button("归档原片并将副本放回原相簿") { model.organize() }
                        .disabled(model.running || model.converted == 0)
                    if model.archivedOriginals > 0 { Text("已归档 \(model.archivedOriginals) 张原片") }
                }
                if !model.recentIssues.isEmpty {Section("最近待处理原因") {ForEach(Array(model.recentIssues.enumerated()),id:\.offset) {_,text in Text(text).font(.caption)}}}
            }.navigationTitle("批量兼容摄影风格")
                .toolbar {Button("完成") {dismiss()}.disabled(model.running)}
                .interactiveDismissDisabled(model.running)
                .onChange(of:scenePhase) {_,phase in if phase != .active {model.stop()}}
        }
    }
}
