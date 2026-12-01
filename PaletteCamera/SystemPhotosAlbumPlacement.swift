import Photos

/// Changes membership in user albums after a compatible asset has been saved.
enum SystemPhotosAlbumPlacement {
    struct Result: Sendable {
        let replaced: Int
        let readOnly: Int
    }

    private struct Replacement {
        let album: PHAssetCollection
        let members: PHFetchResult<PHAsset>
        let index: Int
        let copyAlreadyPresent: Bool
    }

    static func moveOriginal(_ original: PHAsset, copy: PHAsset, archive: PHAssetCollection,
                             reviewAlbumID: String?) async throws -> Result {
        guard original.localIdentifier != copy.localIdentifier,
              original.mediaType == .image, copy.mediaType == .image,
              original.mediaSubtypes.contains(.photoLive) == copy.mediaSubtypes.contains(.photoLive),
              original.isHidden == copy.isHidden,
              PHAssetResource.assetResources(for: copy).contains(where: {
                  $0.type == .photo && ($0.originalFilename.hasPrefix("PaletteStyle-v1-")
                      || $0.originalFilename.hasPrefix("PaletteLivePilot-"))
              }) else { throw PhotoStoreError.invalidRecord }

        let options = PHFetchOptions()
        options.includeHiddenAssets = true
        options.includeAllBurstAssets = true
        let archiveMembers = PHAsset.fetchAssets(in: archive, options: options)
        let addToArchive = archiveMembers.index(of: original) == NSNotFound
        let collections = PHAssetCollection.fetchAssetCollectionsContaining(original, with: .album, options: nil)
        var replacements: [Replacement] = []
        var readOnly = 0
        collections.enumerateObjects { album, _, _ in
            guard album.localIdentifier != archive.localIdentifier,
                  album.localIdentifier != reviewAlbumID else { return }
            guard album.assetCollectionSubtype == .albumRegular,
                  album.canPerform(.addContent), album.canPerform(.removeContent) else {
                readOnly += 1
                return
            }
            let members = PHAsset.fetchAssets(in: album, options: options)
            let index = members.index(of: original)
            if index != NSNotFound {
                replacements.append(Replacement(album: album, members: members, index: index,
                    copyAlreadyPresent: members.index(of: copy) != NSNotFound))
            }
        }
        let edits = replacements
        if addToArchive || !edits.isEmpty {
            try await PHPhotoLibrary.shared().performChanges {
                if addToArchive {
                    guard let archiveRequest = PHAssetCollectionChangeRequest(for: archive) else { return }
                    archiveRequest.addAssets([original] as NSArray)
                }
                for edit in edits {
                    guard let request = PHAssetCollectionChangeRequest(for: edit.album, assets: edit.members) else { continue }
                    if edit.copyAlreadyPresent {
                        request.removeAssets([original] as NSArray)
                    } else {
                        request.replaceAssets(at: IndexSet(integer: edit.index), withAssets: [copy] as NSArray)
                    }
                }
            }
        }
        guard PHAsset.fetchAssets(in: archive, options: options).index(of: original) != NSNotFound else {
            throw PhotoStoreError.photosSaveFailed
        }
        for edit in edits {
            let members = PHAsset.fetchAssets(in: edit.album, options: options)
            guard members.index(of: original) == NSNotFound, members.index(of: copy) != NSNotFound else {
                throw PhotoStoreError.photosSaveFailed
            }
        }
        return Result(replaced: edits.count, readOnly: readOnly)
    }
}
