import Foundation

/// The Photographic Style parts of a Live Photo video, added the way
/// `tools/live-photo/mov_style_tracks.py` adds them: tracks cloned from a native iPhone 18 Pro
/// template (`Resources/Profiles/live-photo-video/template.mov`), fitted to the target's own
/// frames. The target's boxes and payloads stay byte for byte; new samples go into a second
/// mdat after moov.
public enum LivePhotoVideo {
    public struct Parts: OptionSet, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }

        /// `video-map.smart-style-linear-thumbnail`: the video at 128x96, every frame.
        public static let linearThumbnail = Parts(rawValue: 1 << 0)
        /// `video-map.sky` / `.person` / `.skin`, every second frame.
        public static let mattes = Parts(rawValue: 1 << 1)
        /// `smartstyle-info` timed metadata and the moov `smartstyle.*` keys.
        public static let styleInfo = Parts(rawValue: 1 << 2)
        /// `texturestyle-info` timed metadata and the moov `texturestyle.*` keys, which Photos
        /// connects to when the still has Texture/Grain.
        public static let textureInfo = Parts(rawValue: 1 << 3)

        public static let style: Parts = [.linearThumbnail, .mattes, .styleInfo]
    }

    /// The linear thumbnail's samples, encoded by the caller (HEVC Main 10, 128x96, one per
    /// main-video frame in decode order, length-prefixed NAL units).
    public struct LinearThumbnail: Sendable {
        public let samples: [Data]
        /// The sample description's `hvcC` payload, without the box header.
        public let hvcC: Data
        /// Zero-based indices of sync samples.
        public let syncSamples: [Int]

        public init(samples: [Data], hvcC: Data, syncSamples: [Int]) {
            self.samples = samples
            self.hvcC = hvcC
            self.syncSamples = syncSamples
        }
    }

    static let linearThumbnailTag = "com.apple.quicktime.video-map.smart-style-linear-thumbnail"
    static let matteTags = [
        "com.apple.quicktime.video-map.sky",
        "com.apple.quicktime.video-map.person",
        "com.apple.quicktime.video-map.skin"
    ]
    static let styleInfoTag = "com.apple.quicktime.smartstyle-info"
    static let skinTag = "com.apple.quicktime.video-map.skin"

    public struct SkinMatteTrack: Sendable {
        let samples: [Data]
        let configurationBox: Data
    }
    static let textureInfoTag = "com.apple.quicktime.texturestyle-info"
    static let styleKeyPrefix = "com.apple.quicktime.smartstyle."
    static let textureKeyPrefix = "com.apple.quicktime.texturestyle."

    /// Updates only the existing V1 movie-level fields. All track data and offsets stay intact.
    public static func settingCaptureStyle(
        _ style: CapturedPhotoStyle, bypassed: Bool, in video: Data
    ) throws -> Data {
        let movie = try Movie(video.stylePortBytes)
        guard let meta = try movie.moovChild("meta"),
              let itemList = try movie.child(meta, "ilst") else {
            throw StylePortError.invalidData("The Live Photo video has no movie metadata.")
        }
        let (keys, _) = try metaItems(movie, meta)
        let fields: [String: (type: Int, value: Bytes)] = [
            "cast": (21, bigEndianBytes(style.cast, count: 8)),
            "tone": (23, bigEndianBytes(Int(Float(style.tone).bitPattern), count: 4)),
            "color": (23, bigEndianBytes(Int(Float(style.color).bitPattern), count: 4)),
            "intensity": (23, bigEndianBytes(Int(Float(style.intensity).bitPattern), count: 4)),
            "bypassed": (21, [bypassed ? 1 : 0]),
            "rendering-version": (21, bigEndianBytes(1, count: 4))
        ]
        var updated = movie.data
        var encountered: Set<String> = []
        for item in try movie.children(itemList) {
            let index = try readUInt(movie.data, item.offset + 4, 4)
            guard index >= 1, index <= keys.count,
                  let key = String(bytes: keys[index-1].dropFirst(8), encoding: .utf8),
                  key.hasPrefix(styleKeyPrefix) else { continue }
            let suffix = String(key.dropFirst(styleKeyPrefix.count))
            guard let field = fields[suffix] else { continue }
            let children = try movie.children(item)
            guard children.count == 1, let entry = children.first, entry.type == "data",
                  entry.size - entry.headerSize == 8 + field.value.count,
                  encountered.insert(suffix).inserted else {
                throw StylePortError.invalidData("Unsupported Live Photo movie metadata for \(key).")
            }
            let body = entry.offset + entry.headerSize
            let offset = body + 8
            guard try readUInt(movie.data, body, 4) == field.type else {
                throw StylePortError.invalidData("Unsupported Live Photo movie format for \(key).")
            }
            if suffix == "rendering-version" {
                guard try readUInt(movie.data, offset, 4) == 1 else {
                    throw StylePortError.invalidData("Unsupported Live Photo style version.")
                }
            } else {
                try writeBytes(field.value, into: &updated, at: offset)
            }
        }
        guard encountered.count == fields.count else {
            throw StylePortError.invalidData("The Live Photo video is missing capture style fields.")
        }
        return Data(updated)
    }

    /// The parts a video has, read from its track names.
    public static func parts(of video: Data) throws -> Parts {
        let movie = try Movie(video.stylePortBytes)
        var parts: Parts = []
        if movie.track(tagged: linearThumbnailTag) != nil { parts.insert(.linearThumbnail) }
        if matteTags.allSatisfy({ movie.track(tagged: $0) != nil }) { parts.insert(.mattes) }
        if movie.track(tagged: styleInfoTag) != nil { parts.insert(.styleInfo) }
        if movie.track(tagged: textureInfoTag) != nil { parts.insert(.textureInfo) }
        return parts
    }

    /// The main video's sample count, which the linear thumbnail has to match.
    public static func frameCount(of video: Data) throws -> Int {
        let movie = try Movie(video.stylePortBytes)
        return try movie.sampleDeltas(movie.mainVideo()).count
    }

    public static func hasSkinMatte(in video: Data) throws -> Bool {
        try Movie(video.stylePortBytes).track(tagged: skinTag) != nil
    }

    public static func containsFrameCoefficients(_ expected: [Data], in video: Data) throws -> Bool {
        let movie = try Movie(video.stylePortBytes)
        guard let track = movie.track(tagged: styleInfoTag),
              try movie.sampleDeltas(track) == movie.sampleDeltas(movie.mainVideo()) else { return false }
        let samples = try movie.samples(track)
        guard samples.count == expected.count else { return false }
        for (sample, data) in zip(samples, expected) {
            guard sample.count > 8, try readUInt(sample, 0, 4) == sample.count, try readUInt(sample, 4, 4) == 1,
                  let fields = try PropertyListSerialization.propertyList(from: Data(sample.dropFirst(8)), format:nil) as? [String:Any],
                  fields["1"] as? Data == data, fields["2"] as? Bool == false else { return false }
        }
        return true
    }

    public static func containsSkinMatte(_ expected: SkinMatteTrack, in video: Data) throws -> Bool {
        let movie = try Movie(video.stylePortBytes)
        guard let track = movie.track(tagged: skinTag) else { return false }
        let frames = try movie.sampleDeltas(movie.mainVideo())
        let paired = stride(from: 0, to: frames.count, by: 2).map { frames[$0..<min(frames.count, $0 + 2)].reduce(0, +) }
        return try movie.sampleDeltas(track) == paired
            && movie.samples(track).elementsEqual(expected.samples, by: { $0.elementsEqual($1) })
    }

    /// Check the saved auxiliary track against the encoded pre-style frames, including timing.
    public static func containsLinearThumbnail(_ expected: LinearThumbnail, in video: Data) throws -> Bool {
        let movie = try Movie(video.stylePortBytes)
        guard let track = movie.track(tagged: linearThumbnailTag) else { return false }
        return try movie.sampleDeltas(track) == movie.sampleDeltas(movie.mainVideo())
            && movie.samples(track).elementsEqual(expected.samples, by: { $0.elementsEqual($1) })
    }

    /// Expose samples outside a trim to the decoder without moving any chunk offsets.
    /// This copy is only used to generate auxiliary frames. The saved movie keeps its edits.
    static func untrimmedThumbnailInput(_ video: Data) throws -> Data? {
        let movie = try Movie(video.stylePortBytes)
        let track = try movie.mainVideo()
        guard let edits = try movie.child(track, "edts"),
              let trackHeader = try movie.child(track, "tkhd"),
              let mediaHeader = try movie.child(track, "mdia", "mdhd"),
              let movieHeader = try movie.moovChild("mvhd") else { return nil }

        func timing(_ box: ISOBox) throws -> (scale: Int, duration: Int, offset: Int, width: Int) {
            let body = box.offset + box.headerSize
            let wide = movie.data[body] == 1
            let scaleOffset = body + (wide ? 20 : 12)
            let width = wide ? 8 : 4
            let offset = scaleOffset + 4
            return (try readUInt(movie.data, scaleOffset, 4), try readUInt(movie.data, offset, width), offset, width)
        }

        let media = try timing(mediaHeader)
        let header = try timing(movieHeader)
        guard media.scale > 0, header.scale > 0, media.duration > 0 else { return nil }
        let converted = (Double(media.duration) * Double(header.scale) / Double(media.scale)).rounded(.up)
        guard let duration = Int(exactly: converted), duration > 0 else { return nil }
        let trackBody = trackHeader.offset + trackHeader.headerSize
        let wide = movie.data[trackBody] == 1
        guard (wide || duration <= Int(UInt32.max)), (header.width == 8 || duration <= Int(UInt32.max)) else { return nil }

        var input = movie.data
        try writeBytes(Array("free".utf8), into: &input, at: edits.offset + 4)
        try writeBytes(bigEndianBytes(duration, count: wide ? 8 : 4), into: &input, at: trackBody + (wide ? 28 : 20))
        if duration > header.duration {
            try writeBytes(bigEndianBytes(duration, count: header.width), into: &input, at: header.offset)
        }
        return Data(input)
    }

    /// Verify adding style tracks leaves the original encoded picture/audio samples intact.
    public static func preservesOriginalMedia(_ original:Data,in styled:Data) throws -> Bool {
        let a=try Movie(original.stylePortBytes),b=try Movie(styled.stylePortBytes)
        guard try a.samples(a.mainVideo())==b.samples(b.mainVideo()) else{return false}
        let audioA=try a.tracks().filter{try a.handler($0)=="soun"}
        let audioB=try b.tracks().filter{try b.handler($0)=="soun"}
        guard audioA.count==audioB.count else{return false}
        for (x,y) in zip(audioA,audioB) {if try a.samples(x) != b.samples(y) {return false}}
        return true
    }

    /// Compare all original non-picture tracks and timing after rendering the main picture.
    public static func preservesLivePairTracks(_ original: Data, in rendered: Data) throws -> Bool {
        let a = try Movie(original.stylePortBytes), b = try Movie(rendered.stylePortBytes)
        let aMain = try a.mainVideo(), bMain = try b.mainVideo()
        guard try a.sampleDeltas(aMain) == b.sampleDeltas(bMain) else { return false }
        var newTracks: [Int: ISOBox] = [:]
        for track in try b.tracks() { newTracks[try b.trackID(track)] = track }
        for track in try a.tracks() where track != aMain {
            guard let other = newTracks[try a.trackID(track)],
                  try a.sampleDeltas(track) == b.sampleDeltas(other),
                  try a.samples(track) == b.samples(other) else { return false }
        }
        return true
    }

    /// Adds the `wanted` parts the video lacks. `linearThumbnail` is required when that part
    /// is wanted and missing. Returns the new video and the parts added.
    public static func add(
        _ wanted: Parts,
        to video: Data,
        linearThumbnail: LinearThumbnail?,
        skinMatte: SkinMatteTrack? = nil,
        frameCoefficients: [Data]? = nil
    ) throws -> (Data, Parts) {
        let target = try Movie(video.stylePortBytes)
        let template = try Movie(LivePhotoVideoTemplate.bytes())
        let have = try parts(of: video)
        let adding = wanted.subtracting(have)
        if frameCoefficients != nil && !adding.contains(.styleInfo) {
            throw StylePortError.invalidData("Expected a new timed style metadata track.")
        }
        guard !adding.isEmpty else { return (video, []) }
        guard target.boxes.last?.type == "moov" else {
            throw StylePortError.invalidData("The Live Photo video's moov box is not last.")
        }

        let mainVideo = try target.mainVideo()
        let deltas = try target.sampleDeltas(mainVideo)
        let frames = deltas.count
        if let frameCoefficients, frameCoefficients.count != frames {
            throw StylePortError.invalidData("The measured video frames and metadata times must match.")
        }
        var nextID = try target.nextTrackID()
        var auxTracks: [PendingTrack] = []
        var metadataTracks: [PendingTrack] = []

        if adding.contains(.linearThumbnail) {
            guard let linearThumbnail else {
                throw StylePortError.invalidData("The linear thumbnail was not encoded.")
            }
            guard linearThumbnail.samples.count == frames else {
                throw StylePortError.invalidData(
                    "The linear thumbnail has \(linearThumbnail.samples.count) frames, the video \(frames)."
                )
            }
            auxTracks.append(PendingTrack(
                template: try template.requiredTrack(tagged: linearThumbnailTag),
                samples: linearThumbnail.samples.map(\.stylePortBytes),
                deltas: deltas,
                hvcC: makeBox("hvcC", payload: linearThumbnail.hvcC.stylePortBytes),
                syncSamples: linearThumbnail.syncSamples
            ))
        }
        if adding.contains(.mattes) {
            // Every second frame, each sample spanning two main frames, like native videos.
            let pairDeltas = stride(from: 0, to: frames, by: 2).map {
                deltas[$0..<min($0 + 2, frames)].reduce(0, +)
            }
            for tag in matteTags where target.track(tagged: tag) == nil {
                let track = try template.requiredTrack(tagged: tag)
                if tag == skinTag, let skinMatte {
                    guard skinMatte.samples.count == pairDeltas.count else {
                        throw StylePortError.invalidData("The skin matte does not cover the captured frames.")
                    }
                    auxTracks.append(PendingTrack(template: track, samples: skinMatte.samples.map(\.stylePortBytes),
                        deltas: pairDeltas, hvcC: skinMatte.configurationBox.stylePortBytes, syncSamples: nil))
                    continue
                }
                guard let black = try template.samples(track).first else {
                    throw StylePortError.missingResource("live-photo-video template matte sample")
                }
                // The template's matte is one all-intra picture, so every copy is a sync sample.
                auxTracks.append(PendingTrack(
                    template: track,
                    samples: Array(repeating: black, count: pairDeltas.count),
                    deltas: pairDeltas,
                    hvcC: nil,
                    syncSamples: nil
                ))
            }
        }
        for (part, tag) in [(Parts.styleInfo, styleInfoTag), (.textureInfo, textureInfoTag)]
        where adding.contains(part) {
            // The template's per-frame samples, spread over the target's frames.
            let track = try template.requiredTrack(tagged: tag)
            let native = try template.samples(track)
            guard !native.isEmpty else {
                throw StylePortError.missingResource("live-photo-video template \(tag) samples")
            }
            let samples: [Bytes] = try (0..<frames).map { frame in
                let sample = native[min(native.count - 1, frame * native.count / frames)]
                guard part == .styleInfo, let frameCoefficients else { return sample }
                let coefficients = frameCoefficients[frame]
                guard coefficients.count == 2304, sample.count > 8,
                      try readUInt(sample, 0, 4) == sample.count, try readUInt(sample, 4, 4) == 1,
                      var fields = try PropertyListSerialization.propertyList(from: Data(sample.dropFirst(8)), format: nil)
                        as? [String: Any], (fields["0"] as? NSNumber)?.intValue == 16 else {
                    throw StylePortError.invalidData("Unexpected Live style metadata layout.")
                }
                fields["1"] = coefficients
                fields["2"] = false
                let data = try PropertyListSerialization.data(fromPropertyList: fields, format: .binary, options: 0)
                return uint32(data.count + 8) + uint32(1) + data.stylePortBytes
            }
            metadataTracks.append(PendingTrack(
                template: track,
                samples: samples,
                deltas: deltas,
                hvcC: nil,
                syncSamples: nil
            ))
        }

        var prefixes: [String] = []
        if wanted.contains(.styleInfo) { prefixes.append(styleKeyPrefix) }
        if wanted.contains(.textureInfo) { prefixes.append(textureKeyPrefix) }
        let targetMeta = try target.moovChild("meta")
        var styleMeta: Bytes? = nil
        if !prefixes.isEmpty, let templateMeta = try template.moovChild("meta") {
            styleMeta = try mergedMeta(target: target, meta: targetMeta, template: template,
                                       templateMeta: templateMeta, prefixes: prefixes)
        }
        let pending = auxTracks + metadataTracks
        for index in pending.indices { pending[index].trackID = nextID; nextID += 1 }

        // Offsets don't change moov's size, so build it once to measure and once for real.
        func buildMoov(firstSampleOffset: Int) throws -> Bytes {
            var cursor = firstSampleOffset
            var built: [Bytes] = []
            for track in pending {
                built.append(try cloneTrack(track, template: template, target: target,
                                            mainVideo: mainVideo, chunkOffset: cursor))
                cursor += track.samples.reduce(0) { $0 + $1.count }
            }
            var parts: [Bytes] = []
            for child in try target.moovChildren() {
                var chunk = try byteSlice(target.data, child.offset, child.size)
                if child.type == "mvhd" {
                    try writeBytes(bigEndianBytes(nextID, count: 4), into: &chunk, at: chunk.count - 4)
                } else if child == targetMeta, let styleMeta {
                    chunk = styleMeta
                }
                parts.append(chunk)
                if child == mainVideo { parts += built.prefix(auxTracks.count) }
            }
            if targetMeta == nil, let styleMeta { parts.append(styleMeta) }
            parts += built.suffix(metadataTracks.count)
            return makeBox("moov", payload: concatenated(parts))
        }

        let moov = target.boxes.last!
        let head = Array(target.data[..<moov.offset])
        let measured = try buildMoov(firstSampleOffset: 0)
        let finalMoov = try buildMoov(firstSampleOffset: head.count + measured.count + 8)
        guard finalMoov.count == measured.count else {
            throw StylePortError.invalidData("The rebuilt moov changed size.")
        }
        let payload = concatenated(pending.flatMap(\.samples))
        let output = concatenated([head, finalMoov, makeBox("mdat", payload: payload)])
        return (Data(output), adding)
    }
}

/// A new track: a template track rebuilt around new samples and timing.
private final class PendingTrack {
    let template: ISOBox
    let samples: [Bytes]
    let deltas: [Int]
    let hvcC: Bytes?
    /// Zero-based; nil when every sample is a sync sample.
    let syncSamples: [Int]?
    var trackID = 0

    init(template: ISOBox, samples: [Bytes], deltas: [Int], hvcC: Bytes?, syncSamples: [Int]?) {
        self.template = template
        self.samples = samples
        self.deltas = deltas
        self.hvcC = hvcC
        self.syncSamples = syncSamples
    }
}

enum LivePhotoVideoTemplate {
    static func bytes() throws -> Bytes {
        let subdirectory = "Profiles/live-photo-video"
        guard let url = DonorProfileLoader.resourceBundle.url(
            forResource: "template",
            withExtension: "mov",
            subdirectory: subdirectory
        ) else {
            throw StylePortError.missingResource("\(subdirectory)/template.mov")
        }
        return try Data(contentsOf: url).stylePortBytes
    }
}

/// Just enough QuickTime reading for the style tracks.
struct Movie {
    let data: Bytes
    let boxes: [ISOBox]
    let moov: ISOBox

    init(_ data: Bytes) throws {
        self.data = data
        boxes = try siblingBoxes(data, from: 0, to: data.count)
        guard let moov = boxes.first(where: { $0.type == "moov" }) else {
            throw StylePortError.invalidData("The Live Photo video has no moov box.")
        }
        self.moov = moov
    }

    func children(_ box: ISOBox) throws -> [ISOBox] {
        try siblingBoxes(data, from: box.offset + box.headerSize, to: box.offset + box.size)
    }

    func child(_ box: ISOBox, _ path: String...) throws -> ISOBox? {
        var current = box
        for type in path {
            guard let next = try children(current).first(where: { $0.type == type }) else { return nil }
            current = next
        }
        return current
    }

    func moovChildren() throws -> [ISOBox] { try children(moov) }

    func moovChild(_ type: String) throws -> ISOBox? { try moovChildren().first { $0.type == type } }

    func tracks() throws -> [ISOBox] { try moovChildren().filter { $0.type == "trak" } }

    func handler(_ track: ISOBox) throws -> String? {
        guard let hdlr = try child(track, "mdia", "hdlr") else { return nil }
        return try fourCC(data, at: hdlr.offset + hdlr.headerSize + 8)
    }

    func mainVideo() throws -> ISOBox {
        guard let track = try tracks().first(where: { try handler($0) == "vide" }) else {
            throw StylePortError.invalidData("The Live Photo video has no video track.")
        }
        return track
    }

    /// The track whose bytes name `tag`: a trak-level `udta` name or a `mebx` key.
    func track(tagged tag: String) -> ISOBox? {
        let needle = Bytes(tag.utf8)
        return (try? tracks())?.first { track in
            let bytes = data[track.offset..<(track.offset + track.size)]
            return bytes.firstRange(of: needle) != nil
        }
    }

    func requiredTrack(tagged tag: String) throws -> ISOBox {
        guard let track = track(tagged: tag) else {
            throw StylePortError.missingResource("live-photo-video template track \(tag)")
        }
        return track
    }

    func nextTrackID() throws -> Int {
        guard let mvhd = try moovChild("mvhd") else {
            throw StylePortError.invalidData("The Live Photo video has no mvhd box.")
        }
        return try readUInt(data, mvhd.offset + mvhd.size - 4, 4)
    }

    func trackID(_ track: ISOBox) throws -> Int {
        guard let tkhd = try child(track, "tkhd") else {
            throw StylePortError.invalidData("A Live Photo video track has no tkhd box.")
        }
        let version = data[tkhd.offset + tkhd.headerSize]
        return try readUInt(data, tkhd.offset + tkhd.headerSize + 4 + (version == 1 ? 16 : 8), 4)
    }

    func sampleTables(_ track: ISOBox) throws -> [String: ISOBox] {
        guard let stbl = try child(track, "mdia", "minf", "stbl") else {
            throw StylePortError.invalidData("A Live Photo video track has no sample table.")
        }
        return Dictionary(try children(stbl).map { ($0.type, $0) }) { first, _ in first }
    }

    /// Each sample's duration, in decode order.
    func sampleDeltas(_ track: ISOBox) throws -> [Int] {
        guard let stts = try sampleTables(track)["stts"] else {
            throw StylePortError.invalidData("A Live Photo video track has no stts box.")
        }
        let body = stts.offset + stts.headerSize
        var deltas: [Int] = []
        for entry in 0..<(try readUInt(data, body + 4, 4)) {
            let count = try readUInt(data, body + 8 + 8 * entry, 4)
            let delta = try readUInt(data, body + 12 + 8 * entry, 4)
            deltas += Array(repeating: delta, count: count)
        }
        return deltas
    }

    /// Every sample's bytes, in decode order, from stsz/stsc/stco (co64).
    func samples(_ track: ISOBox) throws -> [Bytes] {
        try sampleRanges(track).map { try byteSlice(data, $0.lowerBound, $0.count) }
    }

    func sampleRanges(_ track: ISOBox) throws -> [Range<Int>] {
        let tables = try sampleTables(track)
        guard let stsz = tables["stsz"], let stsc = tables["stsc"],
              let offsets = tables["stco"] ?? tables["co64"] else {
            throw StylePortError.invalidData("A Live Photo video track has an incomplete sample table.")
        }
        var body = stsz.offset + stsz.headerSize
        let fixedSize = try readUInt(data, body + 4, 4)
        let count = try readUInt(data, body + 8, 4)
        let sizes = try fixedSize != 0
            ? Array(repeating: fixedSize, count: count)
            : (0..<count).map { try readUInt(data, body + 12 + 4 * $0, 4) }
        body = stsc.offset + stsc.headerSize
        let runs = try (0..<(try readUInt(data, body + 4, 4))).map {
            (first: try readUInt(data, body + 8 + 12 * $0, 4), perChunk: try readUInt(data, body + 12 + 12 * $0, 4))
        }
        body = offsets.offset + offsets.headerSize
        let width = offsets.type == "co64" ? 8 : 4
        let chunkOffsets = try (0..<(try readUInt(data, body + 4, 4))).map {
            try readUInt(data, body + 8 + width * $0, width)
        }
        var output: [Range<Int>] = []
        for (index, start) in chunkOffsets.enumerated() {
            let perChunk = runs.last { $0.first <= index + 1 }?.perChunk ?? 0
            var offset = start
            for _ in 0..<perChunk where output.count < count {
                let size = sizes[output.count]
                guard offset >= 0, offset <= data.count, size <= data.count - offset else {
                    throw StylePortError.invalidData("Invalid movie sample range.")
                }
                output.append(offset..<(offset + size))
                offset += size
            }
        }
        guard output.count == count else {
            throw StylePortError.invalidData("A Live Photo video track's sample table doesn't add up.")
        }
        return output
    }
}

private func fullBoxHeader() -> Bytes { [0, 0, 0, 0] }

private func uint32(_ value: Int) -> Bytes { bigEndianBytes(value, count: 4) }

private func sttsBox(_ deltas: [Int]) -> Bytes {
    var runs: [(count: Int, delta: Int)] = []
    for delta in deltas {
        if let last = runs.last, last.delta == delta {
            runs[runs.count - 1].count += 1
        } else {
            runs.append((1, delta))
        }
    }
    return makeBox("stts", payload: concatenated(
        [fullBoxHeader(), uint32(runs.count)] + runs.map { uint32($0.count) + uint32($0.delta) }
    ))
}

/// Keep an auxiliary picture aligned when the phone records in landscape, rotates or mirrors.
/// Track-header translations are in display pixels, so scale them to the auxiliary picture.
private func alignPictureHeader(_ header: inout Bytes, to main: Bytes, mainMatrix: Int, auxMatrix: Int) throws {
    func signed(_ offset: Int) throws -> Double {
        Double(Int32(bitPattern: UInt32(try readUInt(main, mainMatrix + offset, 4))))
    }
    func size(_ bytes: Bytes, at matrix: Int) throws -> (Double, Double) {
        (Double(try readUInt(bytes, matrix + 36, 4)), Double(try readUInt(bytes, matrix + 40, 4)))
    }
    let (w,h) = try size(main, at: mainMatrix)
    let (aw,ah) = try size(header, at: auxMatrix)
    let a = try abs(signed(0)), b = try abs(signed(4))
    let c = try abs(signed(12)), d = try abs(signed(16))
    let displayWidth = a*w + c*h, displayHeight = b*w + d*h
    guard displayWidth > 0, displayHeight > 0, aw > 0, ah > 0 else {
        throw StylePortError.invalidData("Invalid Live Photo picture geometry.")
    }
    try writeBytes(byteSlice(main, mainMatrix, 36), into: &header, at: auxMatrix)
    for (offset, scale) in [(24,(a*aw+c*ah)/displayWidth),(28,(b*aw+d*ah)/displayHeight)] {
        let shifted = try (signed(offset) * scale).rounded()
        guard let translation = Int32(exactly: shifted) else {
            throw StylePortError.invalidData("Live Photo track translation is out of range.")
        }
        try writeBytes(bigEndianBytes(Int(UInt32(bitPattern: translation)), count: 4), into: &header, at: auxMatrix + offset)
    }
}

/// The template track rebuilt around new samples, the target's timing and one chunk at
/// `chunkOffset`.
private func cloneTrack(
    _ track: PendingTrack,
    template: Movie,
    target: Movie,
    mainVideo: ISOBox,
    chunkOffset: Int
) throws -> Bytes {
    let mainID = try target.trackID(mainVideo)
    let source = template.data

    func rebuild(_ start: Int, _ end: Int) throws -> Bytes {
        var output: [Bytes] = []
        for box in try siblingBoxes(source, from: start, to: end) {
            let body = box.offset + box.headerSize
            switch box.type {
            case "trak", "mdia", "minf", "stbl", "tref", "dinf":
                output.append(makeBox(box.type, payload: try rebuild(body, box.offset + box.size)))
            case "edts":
                break
            case "vmap", "cdsc", "cdep":
                let references = (box.size - box.headerSize) / 4
                output.append(makeBox(box.type, payload: concatenated(
                    Array(repeating: uint32(mainID), count: references)
                )))
            case "tkhd":
                var tkhd = try byteSlice(source, box.offset, box.size)
                let version = tkhd[box.headerSize]
                let idOffset = box.headerSize + 4 + (version == 1 ? 16 : 8)
                guard let mainTkhd = try target.child(mainVideo, "tkhd") else {
                    throw StylePortError.invalidData("The Live Photo video track has no tkhd box.")
                }
                let mainVersion = target.data[mainTkhd.offset + mainTkhd.headerSize]
                let durationOffset = mainTkhd.headerSize + 4 + (mainVersion == 1 ? 16 : 8) + 8
                let duration = try readUInt(target.data, mainTkhd.offset + durationOffset,
                                            mainVersion == 1 ? 8 : 4)
                try writeBytes(uint32(track.trackID), into: &tkhd, at: idOffset)
                try writeBytes(bigEndianBytes(duration, count: version == 1 ? 8 : 4),
                               into: &tkhd, at: idOffset + 8)
                if try template.handler(track.template) == "auxv" {
                    try alignPictureHeader(&tkhd, to: target.data,
                        mainMatrix: mainTkhd.offset + mainTkhd.headerSize + (mainVersion == 1 ? 52 : 40),
                        auxMatrix: box.headerSize + (version == 1 ? 52 : 40))
                }
                output.append(tkhd)
                if let edts = try target.child(mainVideo, "edts") {
                    output.append(try byteSlice(target.data, edts.offset, edts.size))
                }
            case "mdhd":
                guard let mdhd = try target.child(mainVideo, "mdia", "mdhd") else {
                    throw StylePortError.invalidData("The Live Photo video track has no mdhd box.")
                }
                output.append(try byteSlice(target.data, mdhd.offset, mdhd.size))
            case "stsd" where track.hvcC != nil:
                // One visual sample entry: an 86-byte head, then child boxes; swap its hvcC.
                let entry = body + 8
                let entrySize = try readUInt(source, entry, 4)
                let head = try byteSlice(source, entry + 4, 82)
                let extras = try siblingBoxes(source, from: entry + 86, to: entry + entrySize).map {
                    $0.type == "hvcC" ? track.hvcC! : try byteSlice(source, $0.offset, $0.size)
                }
                let newEntry = concatenated([head] + extras)
                output.append(makeBox("stsd", payload: concatenated(
                    [fullBoxHeader(), uint32(1), uint32(4 + newEntry.count), newEntry]
                )))
            case "stts":
                output.append(sttsBox(track.deltas))
            case "stss":
                break
            case "stsc":
                output.append(makeBox("stsc", payload: concatenated(
                    [fullBoxHeader(), uint32(1), uint32(1), uint32(track.samples.count), uint32(1)]
                )))
            case "stsz":
                output.append(makeBox("stsz", payload: concatenated(
                    [fullBoxHeader(), uint32(0), uint32(track.samples.count)]
                        + track.samples.map { uint32($0.count) }
                )))
                if let sync = track.syncSamples, sync.count < track.samples.count {
                    output.append(makeBox("stss", payload: concatenated(
                        [fullBoxHeader(), uint32(sync.count)] + sync.map { uint32($0 + 1) }
                    )))
                }
            case "stco", "co64":
                output.append(makeBox("stco", payload: concatenated(
                    [fullBoxHeader(), uint32(1), uint32(chunkOffset)]
                )))
            case "sdtp", "ctts", "sgpd", "sbgp", "cslg":
                break
            default:
                output.append(try byteSlice(source, box.offset, box.size))
            }
        }
        return concatenated(output)
    }

    let box = track.template
    return makeBox("trak", payload: try rebuild(box.offset + box.headerSize, box.offset + box.size))
}

/// (key, item body) pairs of a QuickTime `mdta` meta box: keys are full `keys` entries
/// (namespace + name), items are `ilst` children keyed by 1-based key index.
private func metaItems(_ movie: Movie, _ meta: ISOBox) throws -> (keys: [Bytes], items: [(Int, Bytes)]) {
    var keys: [Bytes] = []
    var items: [(Int, Bytes)] = []
    for box in try movie.children(meta) {
        let body = box.offset + box.headerSize
        if box.type == "keys" {
            var cursor = body + 8
            for _ in 0..<(try readUInt(movie.data, body + 4, 4)) {
                let size = try readUInt(movie.data, cursor, 4)
                keys.append(try byteSlice(movie.data, cursor, size))
                cursor += size
            }
        } else if box.type == "ilst" {
            for item in try movie.children(box) {
                items.append((
                    try readUInt(movie.data, item.offset + 4, 4),
                    try byteSlice(movie.data, item.offset + item.headerSize, item.size - item.headerSize)
                ))
            }
        }
    }
    return (keys, items)
}

/// The target's moov `meta` with only the missing template keys under `prefixes`.
private func mergedMeta(
    target: Movie,
    meta: ISOBox?,
    template: Movie,
    templateMeta: ISOBox,
    prefixes: [String]
) throws -> Bytes {
    var (keys, items) = try meta.map { try metaItems(target, $0) } ?? ([], [])
    let (templateKeys, templateItems) = try metaItems(template, templateMeta)
    // A keys entry is size (4) + namespace (4) + name.
    let name = { (entry: Bytes) in Array(entry.dropFirst(8)) }
    let have = Set(keys.map(name))
    for (index, body) in templateItems where index >= 1 && index <= templateKeys.count {
        let key = templateKeys[index - 1]
        let keyName = name(key)
        guard !have.contains(keyName),
              prefixes.contains(where: { keyName.starts(with: Bytes($0.utf8)) }) else { continue }
        keys.append(key)
        items.append((keys.count, body))
    }
    var parts: [Bytes] = []
    let owner = meta == nil ? template : target
    for box in try owner.children(meta ?? templateMeta) {
        switch box.type {
        case "keys":
            parts.append(makeBox("keys", payload: concatenated(
                [fullBoxHeader(), uint32(keys.count)] + keys
            )))
        case "ilst":
            parts.append(makeBox("ilst", payload: concatenated(
                items.map { uint32(8 + $0.1.count) + uint32($0.0) + $0.1 }
            )))
        default:
            if meta != nil || box.type == "hdlr" {
                parts.append(try byteSlice(owner.data, box.offset, box.size))
            }
        }
    }
    return makeBox("meta", payload: concatenated(parts))
}
