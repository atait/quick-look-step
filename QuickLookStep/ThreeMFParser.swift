import Foundation
import Compression
import simd

// A small, dependency-free 3MF reader: a zip container of XML model files that
// already hold triangle meshes. Covers the core spec (objects, components,
// build items, transforms) plus the production extension's `p:path`, which
// Bambu Studio and PrusaSlicer use to keep each object in its own model file.
// Colours, materials and textures are ignored. The output is flattened into
// world-space triangle soups with generated normals, one per build item, and
// grouped into the build plates that Bambu Studio / OrcaSlicer projects define.

struct ThreeMFMesh {
    /// World-space xyz triples, three vertices per triangle (not indexed).
    var positions: [Float] = []
    /// Unit normals, one per position.
    var normals: [Float] = []
    var boundsMin = SIMD3<Float>(repeating: .infinity)
    var boundsMax = SIMD3<Float>(repeating: -.infinity)

    var triangleCount: Int { positions.count / 9 }
}

/// The printer's build surface under a plate, in world coordinates (z = 0).
struct ThreeMFBed {
    var origin: SIMD2<Float>
    var size: SIMD2<Float>
}

struct ThreeMFPlate {
    /// Display name, e.g. "Plate 2"; empty when the file has no plates.
    var name: String
    /// Indices into `ThreeMFScene.meshes`.
    var meshes: [Int]
    /// `nil` for the group of objects that sit on no plate.
    var bed: ThreeMFBed?
}

struct ThreeMFScene {
    /// One mesh per build item.
    var meshes: [ThreeMFMesh] = []
    /// Always at least one. Files without plate information (or with a single
    /// plate) get one unnamed plate holding every mesh.
    var plates: [ThreeMFPlate] = []
    /// Bambu modifier / negative / support-blocker volumes that were left out.
    var skippedParts = 0

    var triangleCount: Int { meshes.reduce(0) { $0 + $1.triangleCount } }
}

enum ThreeMFError: LocalizedError {
    case notZip(String)
    case unsupportedZip(String)
    case decompressionFailed(String)
    case missingModel
    case malformedXML(file: String, reason: String)
    case missingObject(id: String, file: String)
    case indexOutOfRange(index: Int, count: Int, file: String)
    case tooComplex(String)
    case noGeometry

    var errorDescription: String? {
        switch self {
        case .notZip(let reason):
            return "Not a 3MF file (\(reason))"
        case .unsupportedZip(let reason):
            return "Unsupported 3MF container: \(reason)"
        case .decompressionFailed(let name):
            return "Could not decompress \"\(name)\" inside the 3MF file"
        case .missingModel:
            return "3MF file contains no 3D model part"
        case .malformedXML(let file, let reason):
            return "Malformed 3MF model \"\(file)\": \(reason)"
        case .missingObject(let id, let file):
            return "3MF file references object \(id), which is missing from \"\(file)\""
        case .indexOutOfRange(let index, let count, let file):
            return "Triangle vertex index \(index) is out of range (\(count) vertices) in \"\(file)\""
        case .tooComplex(let reason):
            return "3MF file is too complex: \(reason)"
        case .noGeometry:
            return "3MF file contains no displayable geometry"
        }
    }
}

enum ThreeMFParser {
    static func parse(url: URL) throws -> ThreeMFScene {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        return try parse(data: data)
    }

    static func parse(data: Data) throws -> ThreeMFScene {
        var flattener = Flattener(zip: try ZipArchive(data: data))
        return try flattener.run()
    }
}

// MARK: - Zip container

private struct ZipArchive {
    struct Entry {
        var name: String
        var flags: Int
        var method: Int
        var compressedSize: Int
        var uncompressedSize: Int
        var localHeaderOffset: Int
    }

    private static let maxEntrySize = 1 << 30

    private let data: Data
    private var entries: [String: Entry] = [:]

    /// Part names are case-insensitive and written with or without a leading slash.
    static func key(_ name: String) -> String {
        (name.hasPrefix("/") ? String(name.dropFirst()) : name).lowercased()
    }

    var names: [String] { entries.values.map(\.name) }

    init(data: Data) throws {
        self.data = data
        entries = try data.withUnsafeBytes { raw -> [String: Entry] in
            let b = raw.bindMemory(to: UInt8.self)
            let n = b.count
            func u16(_ o: Int) -> Int { Int(b[o]) | Int(b[o + 1]) << 8 }
            func u32(_ o: Int) -> Int { u16(o) | u16(o + 2) << 16 }

            // End-of-central-directory record: 22 bytes plus a comment of up to 64 KB.
            guard n >= 22 else { throw ThreeMFError.notZip("file is too small") }
            var eocd = -1
            var i = n - 22
            let stop = max(0, n - 22 - 0xFFFF)
            while i >= stop {
                if u32(i) == 0x0605_4b50 { eocd = i; break }
                i -= 1
            }
            guard eocd >= 0 else { throw ThreeMFError.notZip("no zip directory found") }

            let count = u16(eocd + 10)
            var p = u32(eocd + 16)
            guard count != 0xFFFF, p != 0xFFFF_FFFF else {
                throw ThreeMFError.unsupportedZip("Zip64 archives are not supported")
            }

            var result: [String: Entry] = [:]
            for _ in 0..<count {
                guard p + 46 <= n, u32(p) == 0x0201_4b50 else {
                    throw ThreeMFError.notZip("zip directory is corrupt")
                }
                let nameLen = u16(p + 28)
                guard p + 46 + nameLen <= n else { throw ThreeMFError.notZip("zip directory is truncated") }
                let name = String(decoding: UnsafeBufferPointer(rebasing: b[(p + 46)..<(p + 46 + nameLen)]), as: UTF8.self)
                let entry = Entry(
                    name: name,
                    flags: u16(p + 8),
                    method: u16(p + 10),
                    compressedSize: u32(p + 20),
                    uncompressedSize: u32(p + 24),
                    localHeaderOffset: u32(p + 42)
                )
                guard entry.compressedSize != 0xFFFF_FFFF, entry.uncompressedSize != 0xFFFF_FFFF,
                      entry.localHeaderOffset != 0xFFFF_FFFF else {
                    throw ThreeMFError.unsupportedZip("Zip64 archives are not supported")
                }
                result[ZipArchive.key(name)] = entry
                p += 46 + nameLen + u16(p + 30) + u16(p + 32)
            }
            return result
        }
    }

    func contains(_ name: String) -> Bool { entries[ZipArchive.key(name)] != nil }

    /// Returns the decompressed contents of `name`, or `nil` if there is no such entry.
    func read(_ name: String) throws -> Data? {
        guard let entry = entries[ZipArchive.key(name)] else { return nil }
        guard entry.flags & 1 == 0 else {
            throw ThreeMFError.unsupportedZip("\"\(entry.name)\" is encrypted")
        }
        guard entry.uncompressedSize <= ZipArchive.maxEntrySize else {
            throw ThreeMFError.tooComplex("\"\(entry.name)\" is larger than 1 GB")
        }
        return try data.withUnsafeBytes { raw -> Data in
            let b = raw.bindMemory(to: UInt8.self)
            let n = b.count
            let h = entry.localHeaderOffset
            func u16(_ o: Int) -> Int { Int(b[o]) | Int(b[o + 1]) << 8 }
            guard h + 30 <= n, u16(h) == 0x4b50, u16(h + 2) == 0x0403 else {
                throw ThreeMFError.notZip("entry \"\(entry.name)\" is corrupt")
            }
            // Sizes come from the central directory; the local header may defer
            // them to a trailing data descriptor.
            let start = h + 30 + u16(h + 26) + u16(h + 28)
            guard start + entry.compressedSize <= n else {
                throw ThreeMFError.notZip("entry \"\(entry.name)\" is truncated")
            }
            let src = b.baseAddress! + start

            switch entry.method {
            case 0: // stored
                return Data(bytes: src, count: entry.compressedSize)
            case 8: // deflate (the Compression framework's ZLIB is raw deflate)
                let size = entry.uncompressedSize
                guard size > 0 else { return Data() }
                var out = Data(count: size)
                let written = out.withUnsafeMutableBytes { dst in
                    compression_decode_buffer(
                        dst.bindMemory(to: UInt8.self).baseAddress!, size,
                        src, entry.compressedSize, nil, COMPRESSION_ZLIB
                    )
                }
                guard written == size else { throw ThreeMFError.decompressionFailed(entry.name) }
                return out
            default:
                throw ThreeMFError.unsupportedZip("\"\(entry.name)\" uses compression method \(entry.method)")
            }
        }
    }
}

// MARK: - XML

/// Feeds every start/end tag of an XML document to closures. Element names are
/// reported without their namespace prefix; attribute names keep theirs.
private final class XMLElements: NSObject, XMLParserDelegate {
    private let onStart: (_ name: String, _ namespace: String?, _ attributes: [String: String]) throws -> Void
    private let onEnd: (_ name: String) -> Void
    private var failure: Error?

    private init(
        onStart: @escaping (String, String?, [String: String]) throws -> Void,
        onEnd: @escaping (String) -> Void
    ) {
        self.onStart = onStart
        self.onEnd = onEnd
    }

    static func scan(
        _ data: Data,
        file: String,
        onEnd: @escaping (String) -> Void = { _ in },
        onStart: @escaping (String, String?, [String: String]) throws -> Void
    ) throws {
        let delegate = XMLElements(onStart: onStart, onEnd: onEnd)
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.delegate = delegate
        if !parser.parse() {
            if let failure = delegate.failure { throw failure }
            throw ThreeMFError.malformedXML(
                file: file,
                reason: parser.parserError?.localizedDescription ?? "XML could not be parsed"
            )
        }
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        do {
            try onStart(elementName, namespaceURI, attributeDict)
        } catch {
            failure = error
            parser.abortParsing()
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?) {
        onEnd(elementName)
    }
}

// MARK: - Model files

/// A reference to an object, from a build item or a component.
private struct ObjectRef {
    /// Model file holding the object (production extension); `nil` = same file.
    var path: String?
    var objectID: String
    var transform: simd_float4x4
}

private final class ModelObject {
    /// Local-space xyz triples.
    var vertices: [Float] = []
    var indices: [UInt32] = []
    var components: [ObjectRef] = []
}

private struct ModelFile {
    var objects: [String: ModelObject] = [:]
    /// Object ids in document order.
    var order: [String] = []
    var items: [ObjectRef] = []

    private static let coreNamespace = "http://schemas.microsoft.com/3dmanufacturing/core/2015/02"

    init(data: Data, file: String) throws {
        var objects: [String: ModelObject] = [:]
        var order: [String] = []
        var items: [ObjectRef] = []
        var current: ModelObject?

        func malformed(_ reason: String) -> ThreeMFError { .malformedXML(file: file, reason: reason) }
        func float(_ a: [String: String], _ key: String) throws -> Float {
            guard let s = a[key], let v = Float(s), v.isFinite else { throw malformed("bad vertex coordinate") }
            return v
        }
        func index(_ a: [String: String], _ key: String) throws -> UInt32 {
            guard let s = a[key], let v = UInt32(s) else { throw malformed("bad triangle index") }
            return v
        }
        func ref(_ a: [String: String]) throws -> ObjectRef {
            guard let id = a["objectid"] else { throw malformed("reference without objectid") }
            // The production extension's attribute is conventionally `p:path`,
            // but the prefix is up to the writer.
            let path = a.first { $0.key == "path" || $0.key.hasSuffix(":path") }?.value
            return ObjectRef(path: path, objectID: id, transform: try ModelFile.transform(a["transform"], file: file))
        }

        try XMLElements.scan(data, file: file, onEnd: { name in
            if name == "object" { current = nil }
        }, onStart: { name, namespace, a in
            // Extensions reuse names like "triangle"; only read the core spec's.
            if let namespace, !namespace.isEmpty, namespace != ModelFile.coreNamespace { return }
            switch name {
            case "vertex":
                guard let object = current else { return }
                object.vertices.append(try float(a, "x"))
                object.vertices.append(try float(a, "y"))
                object.vertices.append(try float(a, "z"))
            case "triangle":
                guard let object = current else { return }
                object.indices.append(try index(a, "v1"))
                object.indices.append(try index(a, "v2"))
                object.indices.append(try index(a, "v3"))
            case "object":
                guard let id = a["id"] else { throw malformed("object without id") }
                let object = ModelObject()
                objects[id] = object
                order.append(id)
                current = object
            case "component":
                current?.components.append(try ref(a))
            case "item":
                items.append(try ref(a))
            default:
                break
            }
        })

        self.objects = objects
        self.order = order
        self.items = items
    }

    /// 3MF writes a 4×3 matrix row by row for row vectors (v′ = v × M), so each
    /// row is the image of a basis vector, i.e. a column in simd's convention.
    private static func transform(_ text: String?, file: String) throws -> simd_float4x4 {
        guard let text else { return matrix_identity_float4x4 }
        let v = text.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" }).compactMap { Float($0) }
        guard v.count == 12, v.allSatisfy(\.isFinite) else {
            throw ThreeMFError.malformedXML(file: file, reason: "bad transform \"\(text)\"")
        }
        return simd_float4x4(columns: (
            SIMD4(v[0], v[1], v[2], 0),
            SIMD4(v[3], v[4], v[5], 0),
            SIMD4(v[6], v[7], v[8], 0),
            SIMD4(v[9], v[10], v[11], 1)
        ))
    }
}

// MARK: - Flattening

private struct Flattener {
    private static let maxDepth = 16
    private static let maxTriangles = 20_000_000
    /// Neighbouring faces within this angle of each other are shaded smoothly.
    private static let creaseCosine: Float = 0.866 // cos 30°
    /// Vertices shared by more faces than this (fan centres) get face normals,
    /// which keeps normal generation linear.
    private static let maxSmoothValence = 64

    /// A plate as listed in Bambu's settings file.
    private struct BambuPlate {
        var id = ""
        var name = ""
        /// Build items on the plate: the `instance`-th item using `objectID`.
        var instances: [(objectID: String, instance: Int)] = []
    }

    let zip: ZipArchive
    var scene = ThreeMFScene()
    private var models: [String: ModelFile] = [:]
    /// "object id/part id" of Bambu volumes that are not printed solids.
    private var nonSolidParts: Set<String> = []
    private var bambuPlates: [BambuPlate] = []
    /// Build surface size in mm; Bambu projects record their printer's.
    private var bedSize = SIMD2<Float>(256, 256)
    private var rootPath = ""
    /// The build item being flattened.
    private var mesh = ThreeMFMesh()
    private var triangleTotal = 0

    init(zip: ZipArchive) {
        self.zip = zip
    }

    mutating func run() throws -> ThreeMFScene {
        rootPath = try findRootModel()
        try readBambuSettings()
        readBambuBedSize()
        let root = try model(at: rootPath)

        var items = root.items
        if items.isEmpty {
            // No build section: show every object that has a mesh of its own.
            items = root.order
                .filter { !(root.objects[$0]?.indices.isEmpty ?? true) }
                .map { ObjectRef(path: nil, objectID: $0, transform: matrix_identity_float4x4) }
        }
        for item in items {
            mesh = ThreeMFMesh()
            try emit(path: item.path ?? rootPath, id: item.objectID, item.transform, depth: 0)
            scene.meshes.append(mesh)
        }
        mesh = ThreeMFMesh()

        if scene.skippedParts > 0 {
            NSLog("ThreeMFParser: skipped %d modifier/negative/support volume(s)", scene.skippedParts)
        }
        guard triangleTotal > 0 else { throw ThreeMFError.noGeometry }
        scene.plates = plates(for: items)
        return scene
    }

    /// Groups the build items into Bambu's plates. Items on no plate (parked
    /// outside the bed) go in a trailing "Other" group so nothing is hidden.
    private func plates(for items: [ObjectRef]) -> [ThreeMFPlate] {
        var itemsByObject: [String: [Int]] = [:]
        for (index, item) in items.enumerated() {
            itemsByObject[item.objectID, default: []].append(index)
        }

        // Bambu lays its plates out in a grid, left to right then towards −Y,
        // a fifth of a bed apart.
        let columns = max(1, Int(Double(bambuPlates.count).squareRoot().rounded(.up)))
        let stride = bedSize * 1.2

        var placed = Set<Int>()
        var plates: [ThreeMFPlate] = []
        for (position, plate) in bambuPlates.enumerated() {
            var meshes: [Int] = []
            for instance in plate.instances {
                guard let candidates = itemsByObject[instance.objectID],
                      candidates.indices.contains(instance.instance) else { continue }
                let index = candidates[instance.instance]
                if scene.meshes[index].triangleCount > 0, placed.insert(index).inserted {
                    meshes.append(index)
                }
            }
            guard !meshes.isEmpty else { continue }
            let slot = (Int(plate.id).map { $0 - 1 } ?? position)
            let origin = SIMD2<Float>(Float(slot % columns) * stride.x, -Float(slot / columns) * stride.y)
            let number = plate.id.isEmpty ? "\(position + 1)" : plate.id
            let name = plate.name.isEmpty ? "Plate \(number)" : "Plate \(number): \(plate.name)"
            plates.append(ThreeMFPlate(name: name, meshes: meshes, bed: bed(under: meshes, expectedOrigin: origin)))
        }

        let unplaced = scene.meshes.indices.filter { !placed.contains($0) && scene.meshes[$0].triangleCount > 0 }
        if !plates.isEmpty, !unplaced.isEmpty {
            plates.append(ThreeMFPlate(name: "Other", meshes: unplaced, bed: nil))
        }
        guard plates.count > 1 else {
            let all = Array(scene.meshes.indices)
            return [ThreeMFPlate(name: "", meshes: all, bed: plates.first?.bed ?? bed(under: all, expectedOrigin: .zero))]
        }
        return plates
    }

    /// The bed at `expectedOrigin`, or, when the parts are not actually over
    /// it (an unknown layout or slicer), a bed centred under the parts.
    private func bed(under meshes: [Int], expectedOrigin: SIMD2<Float>) -> ThreeMFBed {
        var lo = SIMD3<Float>(repeating: .infinity)
        var hi = SIMD3<Float>(repeating: -.infinity)
        for index in meshes where scene.meshes[index].triangleCount > 0 {
            lo = simd_min(lo, scene.meshes[index].boundsMin)
            hi = simd_max(hi, scene.meshes[index].boundsMax)
        }
        guard lo.x.isFinite else { return ThreeMFBed(origin: expectedOrigin, size: bedSize) }
        let centre = SIMD2<Float>((lo.x + hi.x) / 2, (lo.y + hi.y) / 2)
        let local = centre - expectedOrigin
        if local.x >= 0, local.y >= 0, local.x <= bedSize.x, local.y <= bedSize.y {
            return ThreeMFBed(origin: expectedOrigin, size: bedSize)
        }
        return ThreeMFBed(origin: centre - bedSize / 2, size: bedSize)
    }

    /// Bambu's project settings give the printable area as corner points,
    /// e.g. ["0x0", "256x0", "256x256", "0x256"].
    private mutating func readBambuBedSize() {
        guard let data = try? zip.read("Metadata/project_settings.config"),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let corners = json["printable_area"] as? [String] else { return }
        var size = SIMD2<Float>(0, 0)
        for corner in corners {
            let xy = corner.split(separator: "x").compactMap { Float($0) }
            guard xy.count == 2 else { return }
            size = simd_max(size, SIMD2(xy[0], xy[1]))
        }
        if size.x >= 10, size.y >= 10, size.x <= 5000, size.y <= 5000 { bedSize = size }
    }

    /// The package's root relationships name the main model part.
    private func findRootModel() throws -> String {
        if let rels = try zip.read("_rels/.rels") {
            var target: String?
            try XMLElements.scan(rels, file: "_rels/.rels") { name, _, a in
                if name == "Relationship", target == nil, a["Type"]?.hasSuffix("/3dmodel") == true {
                    target = a["Target"]
                }
            }
            if let target, zip.contains(target) { return target }
        }
        if zip.contains("3D/3dmodel.model") { return "3D/3dmodel.model" }
        // Last resort: the shallowest .model file in the archive.
        let candidates = zip.names.filter { $0.lowercased().hasSuffix(".model") }
        guard let first = candidates.min(by: { ($0.split(separator: "/").count, $0) < ($1.split(separator: "/").count, $1) }) else {
            throw ThreeMFError.missingModel
        }
        return first
    }

    /// Reads Bambu Studio / OrcaSlicer's side file, which holds two things the
    /// 3MF model itself does not: which volumes are modifiers, negative volumes
    /// or support painters (stored as ordinary meshes), and which build items
    /// sit on which plate.
    private mutating func readBambuSettings() throws {
        let file = "Metadata/model_settings.config"
        guard let config = try zip.read(file) else { return }
        var nonSolid: Set<String> = []
        var plates: [BambuPlate] = []
        var objectID: String?
        var plate: BambuPlate?
        var instance: (objectID: String?, instance: Int)?

        // A broken settings file should not stop the geometry from showing.
        try? XMLElements.scan(config, file: file, onEnd: { name in
            switch name {
            case "model_instance":
                if let objectID = instance?.objectID {
                    plate?.instances.append((objectID, instance?.instance ?? 0))
                }
                instance = nil
            case "plate":
                if let finished = plate { plates.append(finished) }
                plate = nil
            default:
                break
            }
        }, onStart: { name, _, a in
            switch name {
            case "object":
                objectID = a["id"]
            case "part":
                if let objectID, let id = a["id"], let subtype = a["subtype"], subtype != "normal_part" {
                    nonSolid.insert("\(objectID)/\(id)")
                }
            case "plate":
                plate = BambuPlate()
            case "model_instance":
                instance = (nil, 0)
            case "metadata":
                guard plate != nil, let key = a["key"], let value = a["value"] else { return }
                if instance != nil {
                    if key == "object_id" { instance?.objectID = value }
                    if key == "instance_id" { instance?.instance = Int(value) ?? 0 }
                } else {
                    if key == "plater_id" { plate?.id = value }
                    if key == "plater_name" { plate?.name = value }
                }
            default:
                break
            }
        })
        nonSolidParts = nonSolid
        bambuPlates = plates
    }

    private mutating func model(at path: String) throws -> ModelFile {
        let key = ZipArchive.key(path)
        if let cached = models[key] { return cached }
        guard let data = try zip.read(path) else { throw ThreeMFError.missingModel }
        let model = try ModelFile(data: data, file: path)
        models[key] = model
        return model
    }

    private mutating func emit(path: String, id: String, _ m: simd_float4x4, depth: Int) throws {
        guard depth <= Flattener.maxDepth else {
            throw ThreeMFError.tooComplex("components are nested more than \(Flattener.maxDepth) levels deep")
        }
        guard let object = try model(at: path).objects[id] else {
            throw ThreeMFError.missingObject(id: id, file: path)
        }
        if !object.indices.isEmpty {
            try append(object, m, file: path)
        }
        let isRoot = ZipArchive.key(path) == ZipArchive.key(rootPath)
        for component in object.components {
            if isRoot, nonSolidParts.contains("\(id)/\(component.objectID)") {
                scene.skippedParts += 1
                continue
            }
            try emit(path: component.path ?? path, id: component.objectID, m * component.transform, depth: depth + 1)
        }
    }

    /// Appends `object`'s mesh in world space. 3MF has no normals, so they are
    /// generated: each corner averages the adjacent faces that lie within the
    /// crease angle of its own face, giving smooth curves and sharp edges.
    private mutating func append(_ object: ModelObject, _ m: simd_float4x4, file: String) throws {
        let vertexCount = object.vertices.count / 3
        let triangleCount = object.indices.count / 3
        guard triangleTotal + triangleCount <= Flattener.maxTriangles else {
            throw ThreeMFError.tooComplex("more than \(Flattener.maxTriangles) triangles")
        }
        triangleTotal += triangleCount
        if let bad = object.indices.first(where: { Int($0) >= vertexCount }) {
            throw ThreeMFError.indexOutOfRange(index: Int(bad), count: vertexCount, file: file)
        }

        var points = [SIMD3<Float>](repeating: .zero, count: vertexCount)
        for i in 0..<vertexCount {
            let v = m * SIMD4(object.vertices[3 * i], object.vertices[3 * i + 1], object.vertices[3 * i + 2], 1)
            points[i] = SIMD3(v.x, v.y, v.z)
            mesh.boundsMin = simd_min(mesh.boundsMin, points[i])
            mesh.boundsMax = simd_max(mesh.boundsMax, points[i])
        }

        // Face normals (area-weighted and unit), and how many faces use each vertex.
        var weighted = [SIMD3<Float>](repeating: .zero, count: triangleCount)
        var unit = [SIMD3<Float>](repeating: .zero, count: triangleCount)
        var offsets = [Int](repeating: 0, count: vertexCount + 1)
        let indices = object.indices
        for t in 0..<triangleCount {
            let a = Int(indices[3 * t]), b = Int(indices[3 * t + 1]), c = Int(indices[3 * t + 2])
            let n = simd_cross(points[b] - points[a], points[c] - points[a])
            let length = simd_length(n)
            weighted[t] = n
            unit[t] = length > 0 && length.isFinite ? n / length : .zero
            offsets[a + 1] += 1
            offsets[b + 1] += 1
            offsets[c + 1] += 1
        }

        // Vertex → faces adjacency in compressed-row form.
        for i in 0..<vertexCount { offsets[i + 1] += offsets[i] }
        var cursor = offsets
        var faces = [Int32](repeating: 0, count: triangleCount * 3)
        for t in 0..<triangleCount {
            for k in 0..<3 {
                let v = Int(indices[3 * t + k])
                faces[cursor[v]] = Int32(t)
                cursor[v] += 1
            }
        }

        mesh.positions.reserveCapacity(mesh.positions.count + triangleCount * 9)
        mesh.normals.reserveCapacity(mesh.normals.count + triangleCount * 9)
        for t in 0..<triangleCount {
            let own = unit[t]
            for k in 0..<3 {
                let v = Int(indices[3 * t + k])
                var n = weighted[t]
                let range = offsets[v]..<offsets[v + 1]
                if range.count <= Flattener.maxSmoothValence {
                    n = .zero
                    for j in range {
                        let f = Int(faces[j])
                        if f == t || simd_dot(unit[f], own) > Flattener.creaseCosine { n += weighted[f] }
                    }
                }
                let length = simd_length(n)
                if length > 0 && length.isFinite {
                    n /= length
                } else {
                    n = own == .zero ? SIMD3(0, 0, 1) : own
                }
                let p = points[v]
                mesh.positions.append(p.x); mesh.positions.append(p.y); mesh.positions.append(p.z)
                mesh.normals.append(n.x); mesh.normals.append(n.y); mesh.normals.append(n.z)
            }
        }
    }
}
