import Foundation
import Photos
import ImageIO

/// Adds local photo files to the Apple Photos library with PhotoKit.
/// Works in the background — the Photos app doesn't need to be open.
enum ApplePhotos {
    static let batchSize = 20

    static var status: PHAuthorizationStatus { PHPhotoLibrary.authorizationStatus(for: .readWrite) }
    static var authorized: Bool { status == .authorized }

    static var statusText: String {
        switch status {
        case .authorized: return "Access allowed"
        case .notDetermined: return "Not asked yet"
        case .denied: return "Access denied"
        case .restricted: return "Access restricted"
        case .limited: return "Limited access"
        @unknown default: return "Unknown"
        }
    }

    // MARK: albums

    private static func topLevelFolder(named name: String) -> PHCollectionList? {
        var found: PHCollectionList?
        PHCollectionList.fetchTopLevelUserCollections(with: nil).enumerateObjects { obj, _, stop in
            if let list = obj as? PHCollectionList, list.localizedTitle == name {
                found = list
                stop.pointee = true
            }
        }
        return found
    }

    private static func album(named title: String, in parent: PHCollectionList?) -> PHAssetCollection? {
        let fetch: PHFetchResult<PHCollection> = parent.map { PHCollection.fetchCollections(in: $0, options: nil) }
            ?? PHCollection.fetchTopLevelUserCollections(with: nil)
        var found: PHAssetCollection?
        fetch.enumerateObjects { obj, _, stop in
            if let a = obj as? PHAssetCollection, a.localizedTitle == title {
                found = a
                stop.pointee = true
            }
        }
        return found
    }

    /// Finds or creates the album, inside the given top-level folder ("" = no folder).
    static func findOrCreateAlbum(_ title: String, folder folderName: String,
                                  log: @escaping @Sendable (String) -> Void) -> PHAssetCollection? {
        let lib = PHPhotoLibrary.shared()
        let folderName = folderName.trimmingCharacters(in: .whitespaces)

        var parent: PHCollectionList?
        if !folderName.isEmpty {
            parent = topLevelFolder(named: folderName)
            if parent == nil {
                var newID: String?
                do {
                    try lib.performChangesAndWait {
                        let req = PHCollectionListChangeRequest.creationRequestForCollectionList(withTitle: folderName)
                        newID = req.placeholderForCreatedCollectionList.localIdentifier
                    }
                } catch {
                    log("✖ [Apple] Could not create folder “\(folderName)”: \(error.localizedDescription)")
                    return nil
                }
                if let id = newID {
                    parent = PHCollectionList.fetchCollectionLists(withLocalIdentifiers: [id], options: nil).firstObject
                }
                log("[Apple] Created folder “\(folderName)”")
            }
        }

        if let existing = album(named: title, in: parent) { return existing }

        var newID: String?
        do {
            try lib.performChangesAndWait {
                let req = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: title)
                let placeholder = req.placeholderForCreatedAssetCollection
                newID = placeholder.localIdentifier
                if let parent, let listReq = PHCollectionListChangeRequest(for: parent) {
                    listReq.addChildCollections([placeholder] as NSArray)
                }
            }
        } catch {
            log("✖ [Apple] Could not create album “\(title)”: \(error.localizedDescription)")
            return nil
        }
        log("[Apple] Created album “\(title)”")
        return newID.flatMap {
            PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [$0], options: nil).firstObject
        }
    }

    // MARK: dates

    /// If the photo has no capture date in EXIF (typical for film scans), use the file's modification date,
    /// so it doesn't land on today's date in Photos. Returns nil when EXIF already has a date.
    static func fallbackDate(for url: URL) -> Date? {
        if let src = CGImageSourceCreateWithURL(url as CFURL, nil),
           let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
           let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any],
           exif[kCGImagePropertyExifDateTimeOriginal] != nil {
            return nil
        }
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return attrs?[.modificationDate] as? Date
    }

    // MARK: import

    /// Adds the files to the library (and album). Returns which items succeeded, in order.
    static func importFiles(_ items: [Candidate], album: PHAssetCollection?,
                            log: @escaping @Sendable (String) -> Void) -> [Bool] {
        let urls = items.map { $0.dir.appendingPathComponent($0.name) }
        let dates = urls.map(fallbackDate(for:))

        func perform(_ idx: [Int]) throws {
            try PHPhotoLibrary.shared().performChangesAndWait {
                var placeholders: [PHObjectPlaceholder] = []
                for i in idx {
                    let req = PHAssetCreationRequest.forAsset()
                    let opt = PHAssetResourceCreationOptions()
                    opt.originalFilename = items[i].name
                    opt.shouldMoveFile = false      // copy into the library, never touch the original
                    req.addResource(with: .photo, fileURL: urls[i], options: opt)
                    if let d = dates[i] { req.creationDate = d }
                    if let p = req.placeholderForCreatedAsset { placeholders.append(p) }
                }
                if let album, let albumReq = PHAssetCollectionChangeRequest(for: album) {
                    albumReq.addAssets(placeholders as NSArray)
                }
            }
        }

        // Whole batch at once; if it fails, retry one by one to find the bad file.
        do {
            try perform(Array(items.indices))
            return Array(repeating: true, count: items.count)
        } catch {
            var ok: [Bool] = []
            for i in items.indices {
                do {
                    try perform([i])
                    ok.append(true)
                } catch {
                    log("  ✖ [Apple] \(items[i].rel): \(error.localizedDescription)")
                    ok.append(false)
                }
            }
            return ok
        }
    }
}
