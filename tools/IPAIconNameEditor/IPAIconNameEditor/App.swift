import SwiftUI
import UIKit
import PhotosUI
import UniformTypeIdentifiers
import Compression

// MARK: - Errors

enum EditorError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let text): return text }
    }
}

private func fail<T>(_ text: String) throws -> T { throw EditorError.message(text) }

// MARK: - CRC32

enum CRC32 {
    private static let table: [UInt32] = (0..<256).map { i in
        var c = UInt32(i)
        for _ in 0..<8 { c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1 }
        return c
    }
    static func checksum(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
        }
        return crc ^ 0xFFFF_FFFF
    }
}

// MARK: - Little-endian helpers

extension Data {
    func u16(at offset: Int) -> UInt16 {
        UInt16(self[offset]) | (UInt16(self[offset + 1]) << 8)
    }
    func u32(at offset: Int) -> UInt32 {
        UInt32(self[offset]) | (UInt32(self[offset + 1]) << 8) |
        (UInt32(self[offset + 2]) << 16) | (UInt32(self[offset + 3]) << 24)
    }
    func u64(at offset: Int) -> UInt64 {
        UInt64(u32(at: offset)) | (UInt64(u32(at: offset + 4)) << 32)
    }
    mutating func appendU16(_ value: UInt16) {
        append(UInt8(value & 0xFF)); append(UInt8((value >> 8) & 0xFF))
    }
    mutating func appendU32(_ value: UInt32) {
        appendU16(UInt16(value & 0xFFFF)); appendU16(UInt16((value >> 16) & 0xFFFF))
    }
    mutating func appendU64(_ value: UInt64) {
        appendU32(UInt32(value & 0xFFFF_FFFF)); appendU32(UInt32((value >> 32) & 0xFFFF_FFFF))
    }
}

// MARK: - ZIP reading

struct ZipEntry {
    let name: String
    let method: UInt16
    let flags: UInt16
    let crc: UInt32
    let compressedSize: UInt64
    let uncompressedSize: UInt64
    let localHeaderOffset: UInt64
    let modTime: UInt16
    let modDate: UInt16
    let externalAttributes: UInt32
    var isDirectory: Bool { name.hasSuffix("/") }
}

final class ZipArchive {
    let url: URL
    let entries: [ZipEntry]
    private let handle: FileHandle
    private let fileSize: UInt64

    init(url: URL) throws {
        self.url = url
        self.handle = try FileHandle(forReadingFrom: url)
        let end = try handle.seekToEnd()
        self.fileSize = end
        guard end >= 22 else { throw EditorError.message("文件太小，不是有效的 IPA/ZIP。") }

        let tailCount = Int(min(end, 65_557))
        try handle.seek(toOffset: end - UInt64(tailCount))
        let tail = handle.readData(ofLength: tailCount)
        var eocdIndex: Int? = nil
        if tail.count >= 22 {
            for i in stride(from: tail.count - 22, through: 0, by: -1) {
                if tail.u32(at: i) == 0x0605_4B50 {
                    let commentLength = Int(tail.u16(at: i + 20))
                    if i + 22 + commentLength == tail.count { eocdIndex = i; break }
                }
            }
        }
        guard let eocd = eocdIndex else { throw EditorError.message("找不到 ZIP 目录，文件可能已损坏。") }

        var entryCount = UInt64(tail.u16(at: eocd + 10))
        var centralSize = UInt64(tail.u32(at: eocd + 12))
        var centralOffset = UInt64(tail.u32(at: eocd + 16))

        // ZIP64 end-of-central-directory, when present.
        let eocdAbsolute = end - UInt64(tailCount) + UInt64(eocd)
        if eocdAbsolute >= 20 {
            try handle.seek(toOffset: eocdAbsolute - 20)
            let locator = handle.readData(ofLength: 20)
            if locator.count == 20 && locator.u32(at: 0) == 0x0706_4B50 {
                let zip64Offset = locator.u64(at: 8)
                try handle.seek(toOffset: zip64Offset)
                let record = handle.readData(ofLength: 56)
                guard record.count == 56, record.u32(at: 0) == 0x0606_4B50 else {
                    throw EditorError.message("ZIP64 目录损坏。")
                }
                entryCount = record.u64(at: 32)
                centralSize = record.u64(at: 40)
                centralOffset = record.u64(at: 48)
            }
        }

        guard entryCount <= 200_000 else { throw EditorError.message("ZIP 条目过多，已停止处理。") }
        guard centralOffset <= end, centralSize <= end - centralOffset else {
            throw EditorError.message("ZIP 中央目录超出文件范围。")
        }
        try handle.seek(toOffset: centralOffset)
        var remaining = centralSize
        var central = Data()
        while remaining > 0 {
            let chunk = handle.readData(ofLength: Int(min(remaining, 1_048_576)))
            if chunk.isEmpty { throw EditorError.message("读取 ZIP 中央目录失败。") }
            central.append(chunk)
            remaining -= UInt64(chunk.count)
        }

        var parsed: [ZipEntry] = []
        var pos = 0
        for _ in 0..<entryCount {
            guard pos + 46 <= central.count, central.u32(at: pos) == 0x0201_4B50 else {
                throw EditorError.message("ZIP 中央目录条目损坏。")
            }
            let flags = central.u16(at: pos + 8)
            let method = central.u16(at: pos + 10)
            let modTime = central.u16(at: pos + 12)
            let modDate = central.u16(at: pos + 14)
            let crc = central.u32(at: pos + 16)
            var compressed = UInt64(central.u32(at: pos + 20))
            var uncompressed = UInt64(central.u32(at: pos + 24))
            let nameLength = Int(central.u16(at: pos + 28))
            let extraLength = Int(central.u16(at: pos + 30))
            let commentLength = Int(central.u16(at: pos + 32))
            let external = central.u32(at: pos + 38)
            var localOffset = UInt64(central.u32(at: pos + 42))
            let nameStart = pos + 46
            let extraStart = nameStart + nameLength
            let next = extraStart + extraLength + commentLength
            guard next <= central.count else { throw EditorError.message("ZIP 条目长度损坏。") }
            let nameData = central.subdata(in: nameStart..<extraStart)
            guard let name = String(data: nameData, encoding: .utf8) else {
                throw EditorError.message("ZIP 中有非 UTF-8 文件名，无法安全处理。")
            }
            try Self.validateName(name)

            // ZIP64 extra field (0x0001), values appear only for maxed fields.
            var extraPos = extraStart
            let extraEnd = extraStart + extraLength
            while extraPos + 4 <= extraEnd {
                let tag = central.u16(at: extraPos)
                let size = Int(central.u16(at: extraPos + 2))
                let valueStart = extraPos + 4
                guard valueStart + size <= extraEnd else { break }
                if tag == 0x0001 {
                    var p = valueStart
                    if uncompressed == 0xFFFF_FFFF {
                        guard p + 8 <= valueStart + size else { throw EditorError.message("ZIP64 条目损坏。") }
                        uncompressed = central.u64(at: p); p += 8
                    }
                    if compressed == 0xFFFF_FFFF {
                        guard p + 8 <= valueStart + size else { throw EditorError.message("ZIP64 条目损坏。") }
                        compressed = central.u64(at: p); p += 8
                    }
                    if localOffset == 0xFFFF_FFFF {
                        guard p + 8 <= valueStart + size else { throw EditorError.message("ZIP64 条目损坏。") }
                        localOffset = central.u64(at: p)
                    }
                }
                extraPos = valueStart + size
            }

            guard method == 0 || method == 8 else {
                throw EditorError.message("不支持的 ZIP 压缩方式（\(method)）：\(name)")
            }
            guard flags & 0x0001 == 0 else { throw EditorError.message("IPA 已加密，无法处理：\(name)") }
            parsed.append(ZipEntry(name: name, method: method, flags: flags, crc: crc,
                                   compressedSize: compressed, uncompressedSize: uncompressed,
                                   localHeaderOffset: localOffset, modTime: modTime, modDate: modDate,
                                   externalAttributes: external))
            pos = next
        }
        self.entries = parsed
    }

    deinit { try? handle.close() }

    static func validateName(_ name: String) throws {
        guard !name.isEmpty, !name.hasPrefix("/"), !name.contains("\\") else {
            throw EditorError.message("ZIP 中有不安全路径：\(name)")
        }
        let parts = name.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.contains("..") else { throw EditorError.message("ZIP 中有路径穿越条目：\(name)") }
    }

    func dataOffset(for entry: ZipEntry) throws -> UInt64 {
        guard entry.localHeaderOffset + 30 <= fileSize else { throw EditorError.message("ZIP 本地文件头超出范围。") }
        try handle.seek(toOffset: entry.localHeaderOffset)
        let header = handle.readData(ofLength: 30)
        guard header.count == 30, header.u32(at: 0) == 0x0403_4B50 else {
            throw EditorError.message("ZIP 本地文件头损坏：\(entry.name)")
        }
        let nameLength = UInt64(header.u16(at: 26))
        let extraLength = UInt64(header.u16(at: 28))
        let offset = entry.localHeaderOffset + 30 + nameLength + extraLength
        guard offset <= fileSize, entry.compressedSize <= fileSize - offset else {
            throw EditorError.message("ZIP 条目数据超出文件范围：\(entry.name)")
        }
        return offset
    }

    func readSmall(_ entry: ZipEntry, limit: Int = 32 * 1024 * 1024) throws -> Data {
        guard entry.uncompressedSize <= UInt64(limit) else {
            throw EditorError.message("文件过大，无法在内存中修改：\(entry.name)")
        }
        guard entry.compressedSize <= UInt64(64 * 1024 * 1024) else {
            throw EditorError.message("压缩数据过大：\(entry.name)")
        }
        let offset = try dataOffset(for: entry)
        try handle.seek(toOffset: offset)
        var compressed = Data()
        var remaining = entry.compressedSize
        while remaining > 0 {
            let chunk = handle.readData(ofLength: Int(min(remaining, 1_048_576)))
            if chunk.isEmpty { throw EditorError.message("读取失败：\(entry.name)") }
            compressed.append(chunk)
            remaining -= UInt64(chunk.count)
        }
        if entry.method == 0 { return compressed }
        if entry.uncompressedSize == 0 { return Data() }
        guard !compressed.isEmpty else { throw EditorError.message("解压失败：\(entry.name)") }
        var output = Data(count: Int(entry.uncompressedSize))
        let decoded: Int = output.withUnsafeMutableBytes { dst in
            compressed.withUnsafeBytes { src in
                compression_decode_buffer(
                    dst.baseAddress!.assumingMemoryBound(to: UInt8.self), dst.count,
                    src.baseAddress!.assumingMemoryBound(to: UInt8.self), src.count,
                    nil, COMPRESSION_ZLIB)
            }
        }
        guard decoded == Int(entry.uncompressedSize) else {
            throw EditorError.message("解压失败：\(entry.name)")
        }
        return output
    }

    func copyCompressed(_ entry: ZipEntry, to writer: ZipWriter) throws {
        try writer.beginEntry(name: entry.name, method: entry.method, crc: entry.crc,
                              compressedSize: entry.compressedSize,
                              uncompressedSize: entry.uncompressedSize,
                              modTime: entry.modTime, modDate: entry.modDate,
                              externalAttributes: entry.externalAttributes)
        let offset = try dataOffset(for: entry)
        try handle.seek(toOffset: offset)
        var remaining = entry.compressedSize
        while remaining > 0 {
            let chunk = handle.readData(ofLength: Int(min(remaining, 262_144)))
            if chunk.isEmpty { throw EditorError.message("读取失败：\(entry.name)") }
            try writer.write(chunk)
            remaining -= UInt64(chunk.count)
        }
        writer.endEntry()
    }
}

// MARK: - ZIP writing

final class ZipWriter {
    private struct Central {
        let name: String; let method: UInt16; let crc: UInt32
        let compressedSize: UInt64; let uncompressedSize: UInt64
        let localOffset: UInt64; let modTime: UInt16; let modDate: UInt16
        let externalAttributes: UInt32; let versionNeeded: UInt16
    }
    private let handle: FileHandle
    private var offset: UInt64 = 0
    private var centrals: [Central] = []

    init(url: URL) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        self.handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: 0)
    }

    private func dosDateTime() -> (UInt16, UInt16) {
        let c = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: Date())
        let year = max(1980, min(2107, c.year ?? 1980))
        let date = UInt16(((year - 1980) << 9) | ((c.month ?? 1) << 5) | (c.day ?? 1))
        let time = UInt16(((c.hour ?? 0) << 11) | ((c.minute ?? 0) << 5) | ((c.second ?? 0) / 2))
        return (time, date)
    }

    func beginEntry(name: String, method: UInt16, crc: UInt32, compressedSize: UInt64,
                    uncompressedSize: UInt64, modTime: UInt16, modDate: UInt16,
                    externalAttributes: UInt32) throws {
        try ZipArchive.validateName(name)
        let nameData = Data(name.utf8)
        let needsZip64 = compressedSize >= 0xFFFF_FFFF || uncompressedSize >= 0xFFFF_FFFF || offset >= 0xFFFF_FFFF
        let version: UInt16 = needsZip64 ? 45 : 20
        var extra = Data()
        if uncompressedSize >= 0xFFFF_FFFF || compressedSize >= 0xFFFF_FFFF {
            var values = Data()
            if uncompressedSize >= 0xFFFF_FFFF { values.appendU64(uncompressedSize) }
            if compressedSize >= 0xFFFF_FFFF { values.appendU64(compressedSize) }
            extra.appendU16(0x0001); extra.appendU16(UInt16(values.count)); extra.append(values)
        }
        var header = Data()
        header.appendU32(0x0403_4B50)
        header.appendU16(version)
        header.appendU16(0x0800) // UTF-8 names
        header.appendU16(method)
        header.appendU16(modTime); header.appendU16(modDate)
        header.appendU32(crc)
        header.appendU32(compressedSize >= 0xFFFF_FFFF ? 0xFFFF_FFFF : UInt32(compressedSize))
        header.appendU32(uncompressedSize >= 0xFFFF_FFFF ? 0xFFFF_FFFF : UInt32(uncompressedSize))
        header.appendU16(UInt16(nameData.count))
        header.appendU16(UInt16(extra.count))
        header.append(nameData); header.append(extra)
        centrals.append(Central(name: name, method: method, crc: crc,
                                compressedSize: compressedSize, uncompressedSize: uncompressedSize,
                                localOffset: offset, modTime: modTime, modDate: modDate,
                                externalAttributes: externalAttributes, versionNeeded: version))
        try write(header)
    }

    func write(_ data: Data) throws {
        try handle.write(contentsOf: data)
        offset += UInt64(data.count)
    }

    func endEntry() {}

    func writeDataEntry(name: String, data: Data, externalAttributes: UInt32 = 0o100644 << 16) throws {
        let (time, date) = dosDateTime()
        try beginEntry(name: name, method: 0, crc: CRC32.checksum(data),
                       compressedSize: UInt64(data.count), uncompressedSize: UInt64(data.count),
                       modTime: time, modDate: date, externalAttributes: externalAttributes)
        try write(data)
        endEntry()
    }

    func finish() throws {
        let centralOffset = offset
        for central in centrals {
            let nameData = Data(central.name.utf8)
            var extra = Data()
            var values = Data()
            if central.uncompressedSize >= 0xFFFF_FFFF { values.appendU64(central.uncompressedSize) }
            if central.compressedSize >= 0xFFFF_FFFF { values.appendU64(central.compressedSize) }
            if central.localOffset >= 0xFFFF_FFFF { values.appendU64(central.localOffset) }
            if !values.isEmpty {
                extra.appendU16(0x0001); extra.appendU16(UInt16(values.count)); extra.append(values)
            }
            var record = Data()
            record.appendU32(0x0201_4B50)
            record.appendU16(0x0314) // Unix creator, version 20
            record.appendU16(central.versionNeeded)
            record.appendU16(0x0800)
            record.appendU16(central.method)
            record.appendU16(central.modTime); record.appendU16(central.modDate)
            record.appendU32(central.crc)
            record.appendU32(central.compressedSize >= 0xFFFF_FFFF ? 0xFFFF_FFFF : UInt32(central.compressedSize))
            record.appendU32(central.uncompressedSize >= 0xFFFF_FFFF ? 0xFFFF_FFFF : UInt32(central.uncompressedSize))
            record.appendU16(UInt16(nameData.count))
            record.appendU16(UInt16(extra.count))
            record.appendU16(0) // comment
            record.appendU16(0) // disk start
            record.appendU16(0) // internal attributes
            record.appendU32(central.externalAttributes)
            record.appendU32(central.localOffset >= 0xFFFF_FFFF ? 0xFFFF_FFFF : UInt32(central.localOffset))
            record.append(nameData); record.append(extra)
            try write(record)
        }
        let centralSize = offset - centralOffset
        let count = UInt64(centrals.count)
        let needsZip64 = count >= 0xFFFF || centralSize >= 0xFFFF_FFFF || centralOffset >= 0xFFFF_FFFF
        if needsZip64 {
            let zip64Offset = offset
            var record = Data()
            record.appendU32(0x0606_4B50)
            record.appendU64(44)
            record.appendU16(0x032D); record.appendU16(45)
            record.appendU32(0); record.appendU32(0)
            record.appendU64(count); record.appendU64(count)
            record.appendU64(centralSize); record.appendU64(centralOffset)
            try write(record)
            var locator = Data()
            locator.appendU32(0x0706_4B50); locator.appendU32(0)
            locator.appendU64(zip64Offset); locator.appendU32(1)
            try write(locator)
        }
        var eocd = Data()
        eocd.appendU32(0x0605_4B50)
        eocd.appendU16(0); eocd.appendU16(0)
        eocd.appendU16(count >= 0xFFFF ? 0xFFFF : UInt16(count))
        eocd.appendU16(count >= 0xFFFF ? 0xFFFF : UInt16(count))
        eocd.appendU32(centralSize >= 0xFFFF_FFFF ? 0xFFFF_FFFF : UInt32(centralSize))
        eocd.appendU32(centralOffset >= 0xFFFF_FFFF ? 0xFFFF_FFFF : UInt32(centralOffset))
        eocd.appendU16(0)
        try write(eocd)
        try handle.synchronize()
        try handle.close()
    }
}

// MARK: - IPA editing

struct IPAMetadata {
    let appPath: String
    let displayName: String
    let bundleID: String
    let hasAssetsCar: Bool
    let hasAlternateIcons: Bool
    let iconData: Data?
}

struct EditReport {
    let warnings: [String]
}

enum IPAEditor {
    private static func swiftValue(_ value: Any) -> Any {
        if let dict = value as? NSDictionary {
            var result: [String: Any] = [:]
            for (key, item) in dict {
                if let key = key as? String { result[key] = swiftValue(item) }
            }
            return result
        }
        if let array = value as? NSArray { return array.map { swiftValue($0) } }
        return value
    }

    private static func parsePlist(_ data: Data) throws -> [String: Any] {
        var format = PropertyListSerialization.PropertyListFormat.xml
        let object = try PropertyListSerialization.propertyList(from: data, options: [], format: &format)
        guard let dict = swiftValue(object) as? [String: Any] else {
            throw EditorError.message("Info.plist 不是字典格式。")
        }
        return dict
    }

    private static func locateApp(in archive: ZipArchive) throws -> (appPath: String, info: ZipEntry, plist: [String: Any]) {
        let candidates = archive.entries.filter { entry in
            let parts = entry.name.split(separator: "/").map(String.init)
            return parts.count == 3 && parts[0] == "Payload" && parts[1].hasSuffix(".app") && parts[2] == "Info.plist"
        }
        guard let info = candidates.first else {
            throw EditorError.message("找不到 Payload/*.app/Info.plist，这可能不是标准 IPA。")
        }
        guard candidates.count == 1 else { throw EditorError.message("IPA 中有多个主应用，无法确定要修改哪一个。") }
        let appPath = String(info.name.dropLast("Info.plist".count))
        return (appPath, info, try parsePlist(archive.readSmall(info)))
    }

    private static func localizedEntries(in archive: ZipArchive, appPath: String) -> [ZipEntry] {
        archive.entries.filter { entry in
            guard entry.name.hasPrefix(appPath), entry.name.hasSuffix(".lproj/InfoPlist.strings") else { return false }
            let rest = String(entry.name.dropFirst(appPath.count))
            return rest.split(separator: "/").count == 2
        }
    }

    private static func stringsDictionary(_ data: Data) -> [String: Any]? {
        if let dict = try? parsePlist(data) { return dict }
        // Old-style .strings is also accepted by NSDictionary's plist parser on Apple platforms.
        if let dict = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? NSDictionary {
            return swiftValue(dict) as? [String: Any]
        }
        return nil
    }


    private static func originalIconData(in archive: ZipArchive, appPath: String,
                                         plist: [String: Any]) -> Data? {
        var bases: [String] = []
        func addBases(from value: Any?) {
            if let files = value as? [String] { bases.append(contentsOf: files) }
            if let name = value as? String { bases.append(name) }
        }
        for key in ["CFBundleIcons", "CFBundleIcons~ipad"] {
            let icons = plist[key] as? [String: Any]
            let primary = icons?["CFBundlePrimaryIcon"] as? [String: Any]
            addBases(from: primary?["CFBundleIconFiles"])
            addBases(from: primary?["CFBundleIconName"])
        }
        addBases(from: plist["CFBundleIconFiles"])
        addBases(from: plist["CFBundleIconName"])

        let candidates = archive.entries.filter { entry in
            guard entry.name.hasPrefix(appPath) else { return false }
            let filename = String(entry.name.dropFirst(appPath.count))
            guard !filename.contains("/"), filename.lowercased().hasSuffix(".png") else { return false }
            let lower = filename.lowercased()
            return bases.contains { !$0.isEmpty && lower.hasPrefix($0.lowercased()) }
                || lower.contains("appicon") || lower.contains("icon")
        }.sorted { $0.uncompressedSize > $1.uncompressedSize }

        var best: (score: CGFloat, data: Data)?
        for entry in candidates.prefix(12) {
            guard let data = try? archive.readSmall(entry, limit: 16 * 1024 * 1024),
                  let image = UIImage(data: data) else { continue }
            let score = min(image.size.width * image.scale, image.size.height * image.scale)
            if best == nil || score > best!.score {
                best = (score, data)
            }
        }
        return best?.data
    }

    static func inspect(url: URL) throws -> IPAMetadata {
        let archive = try ZipArchive(url: url)
        let located = try locateApp(in: archive)
        var name = (located.plist["CFBundleDisplayName"] as? String)
            ?? (located.plist["CFBundleName"] as? String) ?? "未命名应用"
        for entry in localizedEntries(in: archive, appPath: located.appPath).sorted(by: { $0.name < $1.name }) {
            if let data = try? archive.readSmall(entry, limit: 4 * 1024 * 1024),
               let dict = stringsDictionary(data),
               let localized = dict["CFBundleDisplayName"] as? String, !localized.isEmpty {
                name = localized
                break
            }
        }
        let icons = located.plist["CFBundleIcons"] as? [String: Any]
        return IPAMetadata(
            appPath: located.appPath,
            displayName: name,
            bundleID: located.plist["CFBundleIdentifier"] as? String ?? "未知 Bundle ID",
            hasAssetsCar: archive.entries.contains { $0.name == located.appPath + "Assets.car" },
            hasAlternateIcons: icons?["CFBundleAlternateIcons"] != nil,
            iconData: originalIconData(in: archive, appPath: located.appPath, plist: located.plist))
    }

    private static func modifiedStrings(_ data: Data, newName: String) throws -> Data? {
        if var dict = stringsDictionary(data) {
            var changed = false
            for key in ["CFBundleDisplayName", "CFBundleName"] where dict[key] != nil {
                dict[key] = newName; changed = true
            }
            guard changed else { return nil }
            return try PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0)
        }
        // Text fallback for old-style strings files.
        let encodings: [String.Encoding] = [.utf8, .utf16LittleEndian, .utf16BigEndian, .utf16]
        for encoding in encodings {
            guard let text = String(data: data, encoding: encoding),
                  text.contains("CFBundleDisplayName") || text.contains("CFBundleName") else { continue }
            let escaped = newName
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
                .replacingOccurrences(of: "\n", with: "\\n")
            var result = text
            for key in ["CFBundleDisplayName", "CFBundleName"] {
                let pattern = "(\"\(key)\"|\(key))\\s*=\\s*\"(?:\\\\.|[^\"\\\\])*\"\\s*;"
                let regex = try NSRegularExpression(pattern: pattern)
                result = regex.stringByReplacingMatches(
                    in: result, range: NSRange(result.startIndex..., in: result),
                    withTemplate: NSRegularExpression.escapedTemplate(for: "\"\(key)\" = \"\(escaped)\";"))
            }
            if result != text { return result.data(using: encoding) }
            throw EditorError.message("本地化名称文件无法可靠修改，已停止导出，避免假装成功。")
        }
        return nil
    }

    private static func pngData(from image: UIImage, pixels: Int) throws -> Data {
        let size = CGSize(width: pixels, height: pixels)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let rendered = UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            let source = image.size
            guard source.width > 0, source.height > 0 else { return }
            let scale = max(size.width / source.width, size.height / source.height)
            let drawn = CGSize(width: source.width * scale, height: source.height * scale)
            image.draw(in: CGRect(x: (size.width - drawn.width) / 2,
                                  y: (size.height - drawn.height) / 2,
                                  width: drawn.width, height: drawn.height))
        }
        guard let data = rendered.pngData() else { throw EditorError.message("生成图标 PNG 失败。") }
        return data
    }

    private static func pngDimensions(_ data: Data) -> (Int, Int)? {
        guard data.count >= 24,
              data[0] == 0x89, data[1] == 0x50, data[2] == 0x4E, data[3] == 0x47 else { return nil }
        // Apple CgBI PNGs put a CgBI chunk before IHDR; scan for IHDR.
        var ihdr: Int?
        var offset = 8
        while offset + 8 <= data.count {
            let length = Int(data.u32(at: offset).bigEndian)
            if String(data: data.subdata(in: (offset + 4)..<(offset + 8)), encoding: .ascii) == "IHDR" {
                ihdr = offset; break
            }
            offset += 12 + length
        }
        guard let ihdr, ihdr + 16 <= data.count else { return nil }
        let width = Int(data.u32(at: ihdr + 8).bigEndian)
        let height = Int(data.u32(at: ihdr + 12).bigEndian)
        guard width > 0, height > 0, width <= 4096, height <= 4096 else { return nil }
        return (width, height)
    }

    static func modify(input: URL, output: URL, newName: String, icon: UIImage?, autoDark: Bool) throws -> EditReport {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw EditorError.message("应用名称不能为空。") }
        guard trimmed.count <= 100 else { throw EditorError.message("应用名称太长。") }

        let archive = try ZipArchive(url: input)
        let located = try locateApp(in: archive)
        var plist = located.plist
        var warnings: [String] = []
        var replacements: [String: Data] = [:]
        var additions: [(String, Data)] = []
        var removals = Set<String>()

        plist["CFBundleDisplayName"] = trimmed
        // CFBundleName is an internal short name; only mirror it when it was absent,
        // while localized overrides below are synchronized so they cannot win.
        if plist["CFBundleName"] == nil { plist["CFBundleName"] = trimmed }

        for entry in localizedEntries(in: archive, appPath: located.appPath) {
            let data = try archive.readSmall(entry, limit: 4 * 1024 * 1024)
            if let changed = try modifiedStrings(data, newName: trimmed) {
                replacements[entry.name] = changed
            }
        }

        if let icon {
            let iconFiles: [(String, Int)] = [
                ("ZoeCustomIcon20x20@2x.png", 40), ("ZoeCustomIcon20x20@3x.png", 60),
                ("ZoeCustomIcon29x29@2x.png", 58), ("ZoeCustomIcon29x29@3x.png", 87),
                ("ZoeCustomIcon40x40@2x.png", 80), ("ZoeCustomIcon40x40@3x.png", 120),
                ("ZoeCustomIcon60x60@2x.png", 120), ("ZoeCustomIcon60x60@3x.png", 180),
                ("ZoeCustomIcon76x76@2x~ipad.png", 152),
                ("ZoeCustomIcon83.5x83.5@2x~ipad.png", 167),
                ("ZoeCustomIcon1024x1024@1x.png", 1024)
            ]
            let phoneBases = ["ZoeCustomIcon20x20", "ZoeCustomIcon29x29", "ZoeCustomIcon40x40", "ZoeCustomIcon60x60"]
            let padBases = ["ZoeCustomIcon76x76", "ZoeCustomIcon83.5x83.5"]
            let oldIcons = plist["CFBundleIcons"] as? [String: Any]
            let oldPrimary = oldIcons?["CFBundlePrimaryIcon"] as? [String: Any]
            let iconName = (plist["CFBundleIconName"] as? String)
                ?? (oldPrimary?["CFBundleIconName"] as? String) ?? "AppIcon"
            var patchedCatalog = false
            var transplantedCatalog = false
            if autoDark,
               let lightBGRA = AssetsCarPatcher.renderedBGRA(icon, pixels: 1024, opaqueBackground: .white) {
                // Patch pixels into an actool-generated template catalog,
                // then transplant only its AppIcon renditions into the
                // target catalog so other target resources survive.
                let darkBGRA = AssetsCarPatcher.darkAdaptedBGRA(fromLightBGRA: lightBGRA, pixels: 1024)
                if let patched = AssetsCarPatcher.patch(catalog: TemplateCatalog.data, iconName: "AppIcon",
                                                        light: icon, darkBGRA: darkBGRA) {
                    let carName = located.appPath + "Assets.car"
                    if let carEntry = archive.entries.first(where: { $0.name == carName }),
                       let targetCatalog = try? archive.readSmall(carEntry, limit: 128 * 1024 * 1024),
                       let merged = AssetsCarPatcher.transplant(target: targetCatalog, template: patched) {
                        replacements[carName] = merged
                        patchedCatalog = true
                        transplantedCatalog = true
                    } else if archive.entries.contains(where: { $0.name == carName }) {
                        replacements[carName] = patched
                        patchedCatalog = true
                    } else {
                        additions.append((carName, patched))
                        patchedCatalog = true
                    }
                }
            }
            if patchedCatalog {
                let preserveShape = oldPrimary?["CFBundleIconFiles"] != nil
                    && oldPrimary?["CFBundleIconName"] != nil
                if preserveShape {
                    var icons = oldIcons ?? [:]
                    var primary = oldPrimary ?? [:]
                    primary["CFBundleIconName"] = "AppIcon"
                    icons["CFBundlePrimaryIcon"] = primary
                    plist["CFBundleIcons"] = icons
                    var padIcons = plist["CFBundleIcons~ipad"] as? [String: Any] ?? [:]
                    var padPrimary = padIcons["CFBundlePrimaryIcon"] as? [String: Any] ?? primary
                    padPrimary["CFBundleIconName"] = "AppIcon"
                    padIcons["CFBundlePrimaryIcon"] = padPrimary
                    plist["CFBundleIcons~ipad"] = padIcons
                } else {
                    var icons = oldIcons ?? [:]
                    icons["CFBundlePrimaryIcon"] = ["CFBundleIconName": "AppIcon"]
                    plist["CFBundleIcons"] = icons
                    var padIcons = plist["CFBundleIcons~ipad"] as? [String: Any] ?? [:]
                    padIcons["CFBundlePrimaryIcon"] = ["CFBundleIconName": "AppIcon"]
                    plist["CFBundleIcons~ipad"] = padIcons
                    plist.removeValue(forKey: "CFBundleIconFiles")
                    plist["CFBundleIconName"] = "AppIcon"
                }
                plist.removeValue(forKey: "CFBundleIconUsesAutomaticDarkModeVariant")
                for entry in archive.entries where false {
                    guard entry.name.hasPrefix(located.appPath), !entry.isDirectory else { continue }
                    let rest = String(entry.name.dropFirst(located.appPath.count))
                    if !rest.contains("/"), rest.lowercased().hasSuffix(".png"),
                       rest.lowercased().contains("icon") {
                        removals.insert(entry.name)
                    }
                }
                warnings.append(transplantedCatalog
                    ? "已自动生成深色图标并移植进原包 Assets.car，原包其他资源已保留。"
                    : "移植失败，已用官方模板整体替换 Assets.car；原包目录里的其他命名资源会被替换。")
            } else {
                for (filename, pixels) in iconFiles {
                    additions.append((located.appPath + filename, try pngData(from: icon, pixels: pixels)))
                }
                if oldIcons?["CFBundleAlternateIcons"] != nil {
                    warnings.append("原包带备用图标定义，已移除备用图标定义以便新图标生效；应用内切换图标功能可能受影响。")
                }
                plist["CFBundleIcons"] = ["CFBundlePrimaryIcon": ["CFBundleIconFiles": phoneBases]]
                plist["CFBundleIcons~ipad"] = ["CFBundlePrimaryIcon": ["CFBundleIconFiles": padBases]]
                plist["CFBundleIconFiles"] = phoneBases
                plist.removeValue(forKey: "CFBundleIconName")
                if autoDark {
                    warnings.append("这个包没有可改写的浅色/深色图标资源，已只导出普通图标，不会自动切换深色。")
                } else if archive.entries.contains(where: { $0.name == located.appPath + "Assets.car" }) {
                    warnings.append("原图标在 Assets.car 中；已取消 CFBundleIconName 并改用独立 PNG 覆盖。若应用运行时主动切换备用图标，仍可能恢复旧图标。")
                }
            }

            // Also overwrite existing loose icon PNGs at the app root, preserving their pixel size.
            for entry in archive.entries {
                guard entry.name.hasPrefix(located.appPath), !entry.isDirectory else { continue }
                let rest = String(entry.name.dropFirst(located.appPath.count))
                guard !rest.contains("/"), rest.lowercased().hasSuffix(".png"),
                      rest.lowercased().contains("icon"),
                      !rest.hasPrefix("ZoeCustomIcon") else { continue }
                if let data = try? archive.readSmall(entry, limit: 16 * 1024 * 1024),
                   let (width, height) = pngDimensions(data), width == height {
                    replacements[entry.name] = try pngData(from: icon, pixels: width)
                }
            }
        }

        replacements[located.info.name] = try PropertyListSerialization.data(
            fromPropertyList: plist, format: .binary, options: 0)

        let additionNames = Set(additions.map { $0.0 })
        let writer = try ZipWriter(url: output)
        var removedSignature = false
        for entry in archive.entries {
            if additionNames.contains(entry.name) || removals.contains(entry.name) { continue }
            // The old signature/provisioning profile no longer matches the modified bundle.
            if entry.name.hasPrefix(located.appPath + "_CodeSignature/") ||
               entry.name == located.appPath + "embedded.mobileprovision" {
                removedSignature = true
                continue
            }
            if let data = replacements[entry.name] {
                try writer.writeDataEntry(name: entry.name, data: data,
                                          externalAttributes: entry.externalAttributes)
            } else {
                try archive.copyCompressed(entry, to: writer)
            }
        }
        for (name, data) in additions {
            try writer.writeDataEntry(name: name, data: data)
        }
        try writer.finish()
        if removedSignature {
            warnings.append("已移除失效的旧签名和描述文件；导出包需要重新签名后才能安装。")
        }
        return EditReport(warnings: warnings)
    }
}

// MARK: - UI

@main
struct IPAIconNameEditorApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

struct ShareItem: Identifiable {
    let id = UUID()
    let url: URL
}

struct ShareSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

struct PhotoPicker: UIViewControllerRepresentable {
    let onPick: (UIImage?) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick)
    }

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var configuration = PHPickerConfiguration(photoLibrary: .shared())
        configuration.filter = .images
        configuration.selectionLimit = 1
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: PHPickerViewController, context: Context) {}

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let onPick: (UIImage?) -> Void

        init(onPick: @escaping (UIImage?) -> Void) {
            self.onPick = onPick
        }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            picker.dismiss(animated: true)
            guard let provider = results.first?.itemProvider,
                  provider.canLoadObject(ofClass: UIImage.self) else {
                onPick(nil)
                return
            }
            provider.loadObject(ofClass: UIImage.self) { [onPick] object, _ in
                DispatchQueue.main.async {
                    onPick(object as? UIImage)
                }
            }
        }
    }
}




struct ExportDocumentPicker: UIViewControllerRepresentable {
    let url: URL
    let onFinish: (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onFinish: onFinish)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
        picker.delegate = context.coordinator
        picker.shouldShowFileExtensions = true
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onFinish: (Bool) -> Void

        init(onFinish: @escaping (Bool) -> Void) {
            self.onFinish = onFinish
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onFinish(!urls.isEmpty)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onFinish(false)
        }
    }
}

struct IconDocumentPicker: UIViewControllerRepresentable {
    let onPick: (URL?) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: [.png, .jpeg, .heic, .heif, .gif, .bmp, .tiff, .webP],
            asCopy: true)
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = false
        picker.shouldShowFileExtensions = true
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL?) -> Void

        init(onPick: @escaping (URL?) -> Void) {
            self.onPick = onPick
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onPick(urls.first)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onPick(nil)
        }
    }
}

struct CropImageItem: Identifiable {
    let id = UUID()
    let image: UIImage
}

extension UIImage {
    func normalizedOrientation() -> UIImage {
        guard imageOrientation != .up else { return self }
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { _ in
            draw(in: CGRect(origin: .zero, size: size))
        }
    }
}

struct IconCropView: View {
    let image: UIImage
    let onCancel: () -> Void
    let onConfirm: (UIImage) -> Void

    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1
    @State private var offset = CGSize.zero
    @State private var lastOffset = CGSize.zero

    init(image: UIImage, onCancel: @escaping () -> Void, onConfirm: @escaping (UIImage) -> Void) {
        self.image = image.normalizedOrientation()
        self.onCancel = onCancel
        self.onConfirm = onConfirm
    }

    private func baseScale(side: CGFloat) -> CGFloat {
        max(side / image.size.width, side / image.size.height)
    }

    private func clampedOffset(_ value: CGSize, side: CGFloat) -> CGSize {
        let displayedWidth = image.size.width * baseScale(side: side) * scale
        let displayedHeight = image.size.height * baseScale(side: side) * scale
        let maxX = max(0, (displayedWidth - side) / 2)
        let maxY = max(0, (displayedHeight - side) / 2)
        return CGSize(width: min(max(value.width, -maxX), maxX),
                      height: min(max(value.height, -maxY), maxY))
    }

    private func croppedImage(side: CGFloat) -> UIImage {
        let outputSide: CGFloat = 1024
        let factor = outputSide / side
        let totalScale = baseScale(side: side) * scale * factor
        let drawSize = CGSize(width: image.size.width * totalScale,
                              height: image.size.height * totalScale)
        let origin = CGPoint(x: (outputSide - drawSize.width) / 2 + offset.width * factor,
                             y: (outputSide - drawSize.height) / 2 + offset.height * factor)
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: outputSide, height: outputSide))
        return renderer.image { _ in
            image.draw(in: CGRect(origin: origin, size: drawSize))
        }
    }

    var body: some View {
        GeometryReader { geometry in
            let side = max(240, min(geometry.size.width - 24, geometry.size.height - 210))
            let cropRect = CGRect(x: (geometry.size.width - side) / 2,
                                  y: (geometry.size.height - side) / 2,
                                  width: side, height: side)
            let displayedWidth = image.size.width * baseScale(side: side) * scale
            let displayedHeight = image.size.height * baseScale(side: side) * scale

            ZStack {
                Color.black.ignoresSafeArea()

                Image(uiImage: image)
                    .resizable()
                    .frame(width: displayedWidth, height: displayedHeight)
                    .position(x: geometry.size.width / 2 + offset.width,
                              y: geometry.size.height / 2 + offset.height)

                Path { path in
                    path.addRect(CGRect(origin: .zero, size: geometry.size))
                    path.addRect(cropRect)
                }
                .fill(Color.black.opacity(0.58), style: FillStyle(eoFill: true))
                .allowsHitTesting(false)

                Rectangle()
                    .stroke(Color.white, lineWidth: 1)
                    .frame(width: side, height: side)
                    .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
                    .allowsHitTesting(false)

                VStack {
                    Text("调整图标")
                        .font(.headline)
                        .foregroundColor(.white)
                        .padding(.top, 18)
                    Text("双指缩放，拖动选择区域")
                        .font(.footnote)
                        .foregroundColor(.white.opacity(0.75))
                        .padding(.top, 4)
                    Spacer()
                    HStack {
                        Button("取消") { onCancel() }
                            .foregroundColor(.white)
                        Spacer()
                        Button("选取") { onConfirm(croppedImage(side: side)) }
                            .foregroundColor(.white)
                            .font(.headline)
                    }
                    .padding(.horizontal, 28)
                    .padding(.bottom, 24)
                }
            }
            .contentShape(Rectangle())
            .gesture(
                SimultaneousGesture(
                    DragGesture()
                        .onChanged { value in
                            offset = clampedOffset(
                                CGSize(width: lastOffset.width + value.translation.width,
                                       height: lastOffset.height + value.translation.height),
                                side: side)
                        }
                        .onEnded { _ in lastOffset = offset },
                    MagnificationGesture()
                        .onChanged { value in
                            scale = min(max(lastScale * value, 1), 5)
                            offset = clampedOffset(offset, side: side)
                        }
                        .onEnded { _ in
                            lastScale = scale
                            lastOffset = offset
                        }
                )
            )
        }
        .background(Color.black.ignoresSafeArea())
    }
}


// MARK: - Assets.car light/dark icon patching

enum AssetsCarPatcher {
    private static func be32(_ data: Data, _ offset: Int) -> Int {
        Int(data.u32(at: offset).bigEndian)
    }
    private static func le32(_ data: Data, _ offset: Int) -> Int {
        Int(data.u32(at: offset))
    }
    private static func le16(_ data: Data, _ offset: Int) -> Int {
        Int(data.u16(at: offset))
    }
    private static func appendBE32(_ value: Int, to data: inout Data) {
        var v = UInt32(value).bigEndian
        withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
    }
    private static func appendLE32(_ value: Int, to data: inout Data) {
        var v = UInt32(value)
        withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
    }

    private struct BOM {
        let data: Data
        let blocks: [(offset: Int, length: Int)]
        let vars: [String: Int]
        let varsData: Data
        func block(_ index: Int) -> Data? {
            guard blocks.indices.contains(index) else { return nil }
            let b = blocks[index]
            guard b.offset != 0xFFFF_FFFF, b.length != 0xFFFF_FFFF,
                  b.offset + b.length <= data.count else { return nil }
            return data.subdata(in: b.offset..<(b.offset + b.length))
        }
        func treeEntries(_ name: String) -> [(key: Data, valueBlock: Int, keyBlock: Int)] {
            guard let varIndex = vars[name], let desc = block(varIndex), desc.count >= 21 else { return [] }
            let root = be32(desc, 8)
            let inline = desc[20] != 0
            var node = root
            var guardCount = 0
            while guardCount < 10000 {
                guardCount += 1
                guard let b = block(node), b.count >= 12 else { return [] }
                let isLeaf = Int(b.u16(at: 0).bigEndian)
                if isLeaf != 0 { break }
                guard b.count >= 20 else { return [] }
                node = be32(b, 12)
            }
            var entries: [(Data, Int, Int)] = []
            var seen = Set<Int>()
            while node != 0, !seen.contains(node), guardCount < 20000 {
                seen.insert(node); guardCount += 1
                guard let b = block(node), b.count >= 12 else { break }
                let count = Int(b.u16(at: 2).bigEndian)
                let forward = be32(b, 4)
                for i in 0..<count {
                    let p = 12 + i * 8
                    guard p + 8 <= b.count else { break }
                    let valueBlock = be32(b, p)
                    let keyBlock = be32(b, p + 4)
                    let key: Data
                    if inline {
                        var v = UInt32(keyBlock).bigEndian
                        key = withUnsafeBytes(of: &v) { Data($0) }
                    } else {
                        key = block(keyBlock) ?? Data()
                    }
                    entries.append((key, valueBlock, keyBlock))
                }
                node = forward
            }
            return entries
        }
    }

    private static func parseBOM(_ data: Data) -> BOM? {
        guard data.count >= 512, String(data: data.prefix(8), encoding: .ascii) == "BOMStore" else { return nil }
        let indexOff = be32(data, 16), indexLen = be32(data, 20)
        let varsOff = be32(data, 24), varsLen = be32(data, 28)
        guard indexOff + indexLen <= data.count, varsOff + varsLen <= data.count, indexLen >= 4 else { return nil }
        let count = be32(data, indexOff)
        guard count < 100000, indexOff + 4 + count * 8 <= data.count else { return nil }
        var blocks: [(Int, Int)] = []
        for i in 0..<count {
            blocks.append((be32(data, indexOff + 4 + i * 8), be32(data, indexOff + 8 + i * 8)))
        }
        var vars: [String: Int] = [:]
        var p = varsOff
        guard p + 4 <= varsOff + varsLen else { return nil }
        let varCount = be32(data, p); p += 4
        for _ in 0..<varCount {
            guard p + 5 <= varsOff + varsLen else { return nil }
            let idx = be32(data, p); let len = Int(data[p + 4]); p += 5
            guard p + len <= varsOff + varsLen,
                  let name = String(data: data.subdata(in: p..<(p + len)), encoding: .utf8) else { return nil }
            vars[name] = idx; p += len
        }
        return BOM(data: data, blocks: blocks, vars: vars,
                   varsData: data.subdata(in: varsOff..<(varsOff + varsLen)))
    }

    static func renderedBGRA(_ image: UIImage, pixels: Int, opaqueBackground: UIColor?) -> Data? {
        let size = CGSize(width: pixels, height: pixels)
        var raw = Data(count: pixels * pixels * 4)
        let ok: Bool = raw.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: pixels, height: pixels,
                                          bitsPerComponent: 8, bytesPerRow: pixels * 4,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue |
                                                      CGBitmapInfo.byteOrder32Little.rawValue) else { return false }
            if let opaqueBackground {
                context.setFillColor(opaqueBackground.cgColor)
                context.fill(CGRect(origin: .zero, size: size))
            }
            // CGContext origin is bottom-left; flip so rows are top-to-bottom.
            context.translateBy(x: 0, y: size.height)
            context.scaleBy(x: 1, y: -1)
            UIGraphicsPushContext(context)
            let source = image.size
            let scale = max(size.width / source.width, size.height / source.height)
            let drawn = CGSize(width: source.width * scale, height: source.height * scale)
            image.draw(in: CGRect(x: (size.width - drawn.width) / 2,
                                  y: (size.height - drawn.height) / 2,
                                  width: drawn.width, height: drawn.height))
            UIGraphicsPopContext()
            return true
        }
        return ok ? raw : nil
    }

    static func darkAdaptedBGRA(fromLightBGRA light: Data, pixels: Int) -> Data {
        var out = light
        let count = pixels * pixels
        guard light.count >= count * 4 else { return out }
        // Average the four corners as the presumed background colour.
        var bg = [0.0, 0.0, 0.0]
        let corners = [0, pixels - 1, (pixels - 1) * pixels, count - 1]
        for c in corners {
            for ch in 0..<3 { bg[ch] += Double(light[c * 4 + ch]) / 4.0 }
        }
        for i in 0..<count {
            let p = i * 4
            let b = Double(light[p]), g = Double(light[p + 1]), r = Double(light[p + 2])
            let a = Double(light[p + 3])
            let dist = sqrt(pow(b - bg[0], 2) + pow(g - bg[1], 2) + pow(r - bg[2], 2))
            // Near-background pixels become a dark version of the background;
            // foreground pixels are kept, slightly brightened.
            let t = min(max((dist - 24) / 90, 0), 1)
            let darkBg = [bg[0] * 0.16 + 8, bg[1] * 0.16 + 8, bg[2] * 0.16 + 10]
            let fg = [min(b * 1.06 + 4, 255), min(g * 1.06 + 4, 255), min(r * 1.06 + 4, 255)]
            for ch in 0..<3 {
                let value = darkBg[ch] * (1 - t) + fg[ch] * t
                out[p + ch] = UInt8(min(max(value * a / 255.0, 0), 255))
            }
        }
        return out
    }

    private static func ga8(fromBGRA bgra: Data) -> Data {
        // Tinted icons are masks: background must be transparent or the
        // whole square gets tinted solid.
        var out = Data(count: bgra.count / 2)
        let count = bgra.count / 4
        let pixels = Int(sqrt(Double(count)))
        var bg = [0.0, 0.0, 0.0]
        for c in [0, pixels - 1, (pixels - 1) * pixels, count - 1] {
            for ch in 0..<3 { bg[ch] += Double(bgra[c * 4 + ch]) / 4.0 }
        }
        for i in 0..<count {
            let b = Double(bgra[i * 4]), g = Double(bgra[i * 4 + 1]), r = Double(bgra[i * 4 + 2])
            let dist = sqrt(pow(b - bg[0], 2) + pow(g - bg[1], 2) + pow(r - bg[2], 2))
            let t = min(max((dist - 24) / 90, 0), 1)
            out[i * 2] = 255
            out[i * 2 + 1] = UInt8(t * Double(bgra[i * 4 + 3]))
        }
        return out
    }

    private static func ga8Luminance(fromBGRA bgra: Data) -> Data {
        var out = Data(count: bgra.count / 2)
        for i in 0..<(bgra.count / 4) {
            let b = Double(bgra[i * 4]), g = Double(bgra[i * 4 + 1]), r = Double(bgra[i * 4 + 2])
            out[i * 2] = UInt8(min(max(0.114 * b + 0.587 * g + 0.299 * r, 0), 255))
            out[i * 2 + 1] = bgra[i * 4 + 3]
        }
        return out
    }

    private static func lzfseEncode(_ raw: Data) -> Data? {
        let capacity = raw.count + 4096
        var out = Data(count: capacity)
        let written: Int = out.withUnsafeMutableBytes { dst in
            raw.withUnsafeBytes { src in
                compression_encode_buffer(dst.baseAddress!.assumingMemoryBound(to: UInt8.self), capacity,
                                          src.baseAddress!.assumingMemoryBound(to: UInt8.self), raw.count,
                                          nil, COMPRESSION_LZFSE)
            }
        }
        guard written > 0 else { return nil }
        out.count = written
        return out
    }

    private static func mlecPayload(raw: Data, pixels: Int, bytesPerRow: Int, originalHeader: Data) -> Data? {
        var payload = Data()
        payload.append(originalHeader.prefix(16))
        let rowsPerChunk = pixels == 1024 ? 341 : (pixels + 2) / 3
        var row = 0
        while row < pixels {
            let rows = min(rowsPerChunk, pixels - row)
            let chunkRaw = raw.subdata(in: (row * bytesPerRow)..<((row + rows) * bytesPerRow))
            guard let compressed = lzfseEncode(chunkRaw) else { return nil }
            payload.append(Data("KCBC".utf8))
            appendLE32(0, to: &payload); appendLE32(0, to: &payload)
            appendLE32(rows, to: &payload); appendLE32(compressed.count, to: &payload)
            payload.append(compressed)
            row += rows
        }
        return payload
    }


    private static func makeRecord(old: Data, raw: Data, bytesPerRow: Int,
                                   pixelFormat: String, flags: UInt8) -> Data? {
        let tlvLength = le32(old, 168)
        guard old.count >= 184 + tlvLength else { return nil }
        let oldPayload = old.subdata(in: (184 + tlvLength)..<old.count)
        guard oldPayload.count >= 16,
              String(data: oldPayload.prefix(4), encoding: .ascii) == "MLEC" else { return nil }
        var header = oldPayload.prefix(16)
        header[4] = flags
        guard let payload = mlecPayload(raw: raw, pixels: 1024, bytesPerRow: bytesPerRow,
                                        originalHeader: header) else { return nil }
        var record = old.subdata(in: 0..<(184 + tlvLength))
        record.replaceSubrange(24..<28, with: Data(pixelFormat.utf8))
        var formatKind = UInt32(pixelFormat == "BGRA" ? 1 : 2)
        withUnsafeBytes(of: &formatKind) { record.replaceSubrange(28..<32, with: $0) }
        // Update bytesPerRow TLV (0x3ef) when present.
        var p = 184
        while p + 8 <= 184 + tlvLength {
            let tag = le32(record, p), length = le32(record, p + 4)
            if tag == 0x3ef, length >= 4 {
                var v = UInt32(bytesPerRow)
                withUnsafeBytes(of: &v) { record.replaceSubrange((p + 8)..<(p + 12), with: $0) }
            }
            p += 8 + length
        }
        var length = UInt32(payload.count)
        withUnsafeBytes(of: &length) { record.replaceSubrange(180..<184, with: $0) }
        record.append(payload)
        return record
    }


    private static func setBE16(_ data: inout Data, _ offset: Int, _ value: Int) {
        var v = UInt16(value).bigEndian
        withUnsafeBytes(of: &v) { data.replaceSubrange(offset..<(offset + 2), with: $0) }
    }
    private static func setBE32(_ data: inout Data, _ offset: Int, _ value: Int) {
        var v = UInt32(value).bigEndian
        withUnsafeBytes(of: &v) { data.replaceSubrange(offset..<(offset + 4), with: $0) }
    }
    private static func setLE16(_ data: inout Data, _ offset: Int, _ value: Int) {
        var v = UInt16(value)
        withUnsafeBytes(of: &v) { data.replaceSubrange(offset..<(offset + 2), with: $0) }
    }
    private static func setLE32(_ data: inout Data, _ offset: Int, _ value: Int) {
        var v = UInt32(value)
        withUnsafeBytes(of: &v) { data.replaceSubrange(offset..<(offset + 4), with: $0) }
    }

    private static func keyTokens(_ bom: BOM) -> [Int]? {
        guard let idx = bom.vars["KEYFORMAT"], let kf = bom.block(idx), kf.count >= 12 else { return nil }
        let n = le32(kf, 8)
        guard n > 0, n < 64, kf.count >= 12 + n * 4 else { return nil }
        return (0..<n).map { le32(kf, 12 + $0 * 4) }
    }

    private static func facet(_ bom: BOM, _ name: String) -> (identifier: Int, element: Int, part: Int)? {
        for entry in bom.treeEntries("FACETKEYS") {
            guard String(data: entry.key, encoding: .utf8) == name,
                  let value = bom.block(entry.valueBlock), value.count >= 6 else { continue }
            let pairs = le16(value, 4)
            var attrs: [Int: Int] = [:]
            for i in 0..<pairs {
                let p = 6 + i * 4
                guard p + 4 <= value.count else { break }
                attrs[le16(value, p)] = le16(value, p + 2)
            }
            guard let id = attrs[17], let el = attrs[1], let part = attrs[2] else { return nil }
            return (id, el, part)
        }
        return nil
    }

    private static func appearances(_ bom: BOM) -> [String: Int] {
        var out: [String: Int] = [:]
        for entry in bom.treeEntries("APPEARANCEKEYS") {
            if let name = String(data: entry.key, encoding: .utf8),
               let value = bom.block(entry.valueBlock), value.count >= 2 {
                out[name] = le16(value, 0)
            }
        }
        return out
    }

    private static func treeRoot(_ bom: BOM, _ name: String) -> (varIndex: Int, desc: Data, root: Int)? {
        guard let idx = bom.vars[name], let desc = bom.block(idx), desc.count >= 21 else { return nil }
        return (idx, desc, be32(desc, 8))
    }

    /// Transplant the template's AppIcon renditions (Any/Dark/Tinted) into
    /// the target catalog, keeping every other target facet/rendition.
    /// Mirrors light-dark-research/transplant.py (device-verified):
    /// 16-byte block alignment, (0,0) free index slots, RENDITIONS leaf
    /// inline keys (4-byte pad after the entry table, 18 bytes per key),
    /// leaf length 4096 + key bytes, APPEARANCEKEYS descriptor tail copied
    /// from the template, updated pathCounts and CARHEADER rendition count.
    static func transplant(target: Data, template: Data) -> Data? {
        guard let targetBOM = parseBOM(target), let tplBOM = parseBOM(template),
              let tokens = keyTokens(targetBOM), tokens == keyTokens(tplBOM),
              let appearancePos = tokens.firstIndex(of: 7),
              let idiomPos = tokens.firstIndex(of: 15),
              let identifierPos = tokens.firstIndex(of: 17),
              let elementPos = tokens.firstIndex(of: 1),
              let partPos = tokens.firstIndex(of: 2),
              let targetFacet = facet(targetBOM, "AppIcon"),
              let tplFacet = facet(tplBOM, "AppIcon"),
              let renditionsTree = treeRoot(targetBOM, "RENDITIONS"),
              let appearanceTree = treeRoot(tplBOM, "APPEARANCEKEYS"),
              let targetAppearanceTree = treeRoot(targetBOM, "APPEARANCEKEYS"),
              let tplAppearanceDesc = tplBOM.block(appearanceTree.varIndex),
              tplAppearanceDesc.count >= 29 else { return nil }
        let tplApps = appearances(tplBOM)
        let anyID = appearances(targetBOM)["UIAppearanceAny"] ?? 0

        // Template AppIcon bitmap renditions (layout 12, 1024x1024).
        var tplIcons: [(appearance: Int, idiom: Int, key: Data, value: Data)] = []
        for entry in tplBOM.treeEntries("RENDITIONS") {
            guard entry.key.count >= 18,
                  le16(entry.key, identifierPos * 2) == tplFacet.identifier,
                  le16(entry.key, partPos * 2) == tplFacet.part,
                  let old = tplBOM.block(entry.valueBlock), old.count >= 40,
                  String(data: old.prefix(4), encoding: .ascii) == "ISTC",
                  le32(old, 12) == 1024, le32(old, 16) == 1024, le16(old, 36) == 12 else { continue }
            tplIcons.append((le16(entry.key, appearancePos * 2), le16(entry.key, idiomPos * 2),
                             entry.key, old))
        }
        let tplAny = tplIcons.filter { $0.appearance == (tplApps["UIAppearanceAny"] ?? 0) }
        let tplDark = tplIcons.filter { $0.appearance == (tplApps["UIAppearanceDark"] ?? 1) }
        guard tplAny.count >= 2, tplDark.count >= 2, tplIcons.count >= 4 else { return nil }

        let targetEntries = targetBOM.treeEntries("RENDITIONS")
        var oldAny: [Int: (keyBlock: Int, valueBlock: Int)] = [:]
        var kept: [(key: Data, valueBlock: Int, keyBlock: Int)] = []
        for entry in targetEntries {
            guard entry.key.count >= 18 else { continue }
            if le16(entry.key, identifierPos * 2) == targetFacet.identifier,
               le16(entry.key, partPos * 2) == targetFacet.part {
                if le16(entry.key, appearancePos * 2) == anyID {
                    oldAny[le16(entry.key, idiomPos * 2)] = (entry.keyBlock, entry.valueBlock)
                }
                continue // drop all old AppIcon bitmap renditions; stubs (part 218) stay
            }
            kept.append((entry.key, entry.valueBlock, entry.keyBlock))
        }
        guard oldAny.count >= 1 else { return nil }

        // Mutable target blocks, keyed by block id.
        var blocks: [Int: Data] = [:]
        for i in targetBOM.blocks.indices {
            let info = targetBOM.blocks[i]
            if info.length == 0 || info.offset == 0xFFFF_FFFF { continue }
            guard let data = targetBOM.block(i) else { return nil }
            blocks[i] = data
        }
        var nextID = (blocks.keys.max() ?? 0) + 1
        func alloc(_ data: Data) -> Int {
            let id = nextID
            nextID += 1
            blocks[id] = data
            return id
        }

        var newRends: [(key: Data, valueBlock: Int, keyBlock: Int)] = kept
        for icon in tplIcons {
            var key = icon.key
            setLE16(&key, identifierPos * 2, targetFacet.identifier)
            setLE16(&key, elementPos * 2, targetFacet.element)
            setLE16(&key, partPos * 2, targetFacet.part)
            guard key.count == 18 else { return nil }
            let keyBlock: Int, valueBlock: Int
            if icon.appearance == (tplApps["UIAppearanceAny"] ?? 0),
               let reused = oldAny[icon.idiom] {
                keyBlock = reused.keyBlock; valueBlock = reused.valueBlock
                blocks[keyBlock] = key; blocks[valueBlock] = icon.value
            } else {
                valueBlock = alloc(icon.value)
                keyBlock = alloc(key)
            }
            newRends.append((key, valueBlock, keyBlock))
        }
        newRends.sort { $0.key.lexicographicallyPrecedes($1.key) }

        // RENDITIONS leaf: single leaf only, with inline keys.
        guard let rendNode = targetBOM.block(renditionsTree.root), rendNode.count >= 12,
              Int(rendNode.u16(at: 0).bigEndian) == 1, be32(rendNode, 4) == 0 else { return nil }
        var leaf = Data(count: 4096 + newRends.count * 18)
        setBE16(&leaf, 0, 1)
        setBE16(&leaf, 2, newRends.count)
        for (i, item) in newRends.enumerated() {
            setBE32(&leaf, 12 + i * 8, item.valueBlock)
            setBE32(&leaf, 12 + i * 8 + 4, item.keyBlock)
            let keyOffset = 12 + newRends.count * 8 + 4 + i * 18
            leaf.replaceSubrange(keyOffset..<(keyOffset + 18), with: item.key)
        }
        blocks[renditionsTree.root] = leaf
        var rendDesc = renditionsTree.desc
        setBE32(&rendDesc, 16, newRends.count)
        blocks[renditionsTree.varIndex] = rendDesc

        // APPEARANCEKEYS: add Dark/Tinted from the template when missing.
        var appEntries: [(name: Data, valueBlock: Int, keyBlock: Int)] =
            targetBOM.treeEntries("APPEARANCEKEYS").map { ($0.key, $0.valueBlock, $0.keyBlock) }
        let tplAppEntries = tplBOM.treeEntries("APPEARANCEKEYS")
        for name in ["UIAppearanceDark", "ISAppearanceTintable"] {
            guard !appEntries.contains(where: { String(data: $0.name, encoding: .utf8) == name }) else { continue }
            guard let tplEntry = tplAppEntries.first(where: { String(data: $0.key, encoding: .utf8) == name }),
                  let keyData = tplBOM.block(tplEntry.keyBlock),
                  let valueData = tplBOM.block(tplEntry.valueBlock) else { return nil }
            let valueBlock = alloc(valueData)
            let keyBlock = alloc(keyData)
            appEntries.append((tplEntry.key, valueBlock, keyBlock))
        }
        appEntries.sort { $0.name.lexicographicallyPrecedes($1.name) }
        guard let appNode = targetBOM.block(targetAppearanceTree.root), appNode.count >= 12,
              Int(appNode.u16(at: 0).bigEndian) == 1, be32(appNode, 4) == 0 else { return nil }
        var aleaf = Data(count: 4096)
        setBE16(&aleaf, 0, 1)
        setBE16(&aleaf, 2, appEntries.count)
        for (i, item) in appEntries.enumerated() {
            setBE32(&aleaf, 12 + i * 8, item.valueBlock)
            setBE32(&aleaf, 12 + i * 8 + 4, item.keyBlock)
        }
        blocks[targetAppearanceTree.root] = aleaf
        var appDesc = targetAppearanceTree.desc
        setBE32(&appDesc, 16, appEntries.count)
        appDesc.replaceSubrange(20..<29, with: tplAppearanceDesc.subdata(in: 20..<29))
        blocks[targetAppearanceTree.varIndex] = appDesc

        // CARHEADER rendition count (LE at offset 16).
        if let headerVar = targetBOM.vars["CARHEADER"],
           let header = targetBOM.block(headerVar), header.count >= 20 {
            var newHeader = header
            let total = le32(header, 16) - targetEntries.count + newRends.count
            setLE32(&newHeader, 16, total)
            blocks[headerVar] = newHeader
        }

        // Rebuild BOM: header(512) + blocks in id order, each padded to
        // 16 bytes; vars; index (count + entries + 20-byte zero trailer).
        let indexCount = targetBOM.blocks.count
        var body = Data(count: 512)
        body.replaceSubrange(0..<8, with: Data("BOMStore".utf8))
        var index: [(Int, Int)] = []
        for i in 0..<indexCount {
            guard let content = blocks[i], !content.isEmpty else { index.append((0, 0)); continue }
            index.append((body.count, content.count))
            body.append(content)
            let pad = (16 - content.count % 16) % 16
            if pad > 0 { body.append(Data(count: pad)) }
        }
        let varsOffset = body.count
        body.append(targetBOM.varsData)
        let varsPad = (16 - targetBOM.varsData.count % 16) % 16
        if varsPad > 0 { body.append(Data(count: varsPad)) }
        let indexOffset = body.count
        var indexData = Data()
        appendBE32(index.count, to: &indexData)
        for item in index { appendBE32(item.0, to: &indexData); appendBE32(item.1, to: &indexData) }
        indexData.append(Data(count: 20))
        body.append(indexData)
        let highestUsed = blocks.filter { !$0.value.isEmpty }.keys.max() ?? 0
        func putBE32(_ value: Int, at offset: Int) {
            var v = UInt32(value).bigEndian
            withUnsafeBytes(of: &v) { body.replaceSubrange(offset..<(offset + 4), with: $0) }
        }
        putBE32(1, at: 8)
        putBE32(highestUsed, at: 12)
        putBE32(indexOffset, at: 16)
        putBE32(indexData.count, at: 20)
        putBE32(varsOffset, at: 24)
        putBE32(targetBOM.varsData.count, at: 28)
        return body
    }

    /// Returns patched catalog, or nil when this catalog shape is unsupported.
    static func patch(catalog: Data, iconName: String, light: UIImage, darkBGRA: Data) -> Data? {
        guard let bom = parseBOM(catalog),
              let keyFormatIndex = bom.vars["KEYFORMAT"],
              let keyFormat = bom.block(keyFormatIndex), keyFormat.count >= 12 else { return nil }
        let tokenCount = le32(keyFormat, 8)
        guard tokenCount > 0, tokenCount < 64, keyFormat.count >= 12 + tokenCount * 4 else { return nil }
        let tokens = (0..<tokenCount).map { le32(keyFormat, 12 + $0 * 4) }
        // Attribute ids: appearance 7, idiom 15, identifier 17.
        guard let appearancePos = tokens.firstIndex(of: 7),
              let identifierPos = tokens.firstIndex(of: 17) else { return nil }

        var appearances: [String: Int] = ["UIAppearanceAny": 0, "UIAppearanceDark": 1, "ISAppearanceTintable": 10]
        var existingAppearances = Set<String>()
        for entry in bom.treeEntries("APPEARANCEKEYS") {
            if let name = String(data: entry.key, encoding: .utf8),
               let value = bom.block(entry.valueBlock), value.count >= 2 {
                appearances[name] = le16(value, 0)
                existingAppearances.insert(name)
            }
        }
        var identifier: Int?
        for entry in bom.treeEntries("FACETKEYS") {
            guard String(data: entry.key, encoding: .utf8) == iconName,
                  let value = bom.block(entry.valueBlock), value.count >= 6 else { continue }
            let pairs = le16(value, 4)
            for i in 0..<pairs {
                let p = 6 + i * 4
                guard p + 4 <= value.count else { break }
                if le16(value, p) == 17 { identifier = le16(value, p + 2) }
            }
        }
        guard let iconIdentifier = identifier else { return nil }

        guard let lightBGRA = renderedBGRA(light, pixels: 1024, opaqueBackground: .white) else { return nil }
        let tinted = ga8(fromBGRA: darkBGRA)
        // Catalogs whose only icon is GA8 rely on system auto-dark from
        // that single rendition; keep that proven shape.
        var hasDark = false, anyIsGA8 = false
        for entry in bom.treeEntries("RENDITIONS") {
            guard entry.key.count >= tokenCount * 2,
                  le16(entry.key, identifierPos * 2) == iconIdentifier,
                  let old = bom.block(entry.valueBlock), old.count >= 28,
                  le32(old, 12) == 1024, le16(old, 36) == 12 else { continue }
            let appearance = le16(entry.key, appearancePos * 2)
            if appearance == (appearances["UIAppearanceDark"] ?? 1) { hasDark = true }
            if appearance == (appearances["UIAppearanceAny"] ?? 0),
               String(data: old.subdata(in: 24..<28), encoding: .ascii) == " 8AG" { anyIsGA8 = true }
        }
        _ = anyIsGA8; _ = hasDark
        var wanted: [Int: (raw: Data, bytesPerRow: Int, pixelFormat: String, flags: UInt8)] = [
            appearances["UIAppearanceAny"] ?? 0: (lightBGRA, 4096, "BGRA", 3),
            appearances["UIAppearanceDark"] ?? 1: (darkBGRA, 4096, "BGRA", 1)
        ]
        _ = existingAppearances; _ = tinted
        // actool template: tinted is opaque luminance GA8, flags 3, and
        // must exist alongside Any/Dark for appearance switching.
        wanted[appearances["ISAppearanceTintable"] ?? 10] =
            (ga8Luminance(fromBGRA: lightBGRA), 2048, " 8AG", 3)

        var replacements: [Int: Data] = [:]
        var appendedBlocks: [Data] = []
        var patchedAppearances = Set<Int>()
        var anyRecords: [(key: Data, old: Data)] = []
        for entry in bom.treeEntries("RENDITIONS") {
            let key = entry.key
            guard key.count >= tokenCount * 2 else { continue }
            let appearance = le16(key, appearancePos * 2)
            let ident = le16(key, identifierPos * 2)
            guard ident == iconIdentifier, let spec = wanted[appearance],
                  let old = bom.block(entry.valueBlock), old.count >= 184,
                  String(data: old.prefix(4), encoding: .ascii) == "ISTC" else { continue }
            let width = le32(old, 12), height = le32(old, 16)
            let layout = le16(old, 36)
            guard width == 1024, height == 1024, layout == 12,
                  let record = makeRecord(old: old, raw: spec.raw, bytesPerRow: spec.bytesPerRow,
                                          pixelFormat: spec.pixelFormat, flags: spec.flags) else { continue }
            replacements[entry.valueBlock] = record
            patchedAppearances.insert(appearance)
            if appearance == (appearances["UIAppearanceAny"] ?? 0) {
                anyRecords.append((key, old))
            }
        }

        // Some catalogs ship only an Any icon and rely on automatic dark
        // generation. Insert Dark/Tinted renditions cloned from Any.
        let darkID = appearances["UIAppearanceDark"] ?? 1
        let tintedID = appearances["ISAppearanceTintable"] ?? 10
                if !patchedAppearances.contains(darkID), !anyRecords.isEmpty,
           let renditionsVar = bom.vars["RENDITIONS"],
           let renditionsDesc = bom.block(renditionsVar), renditionsDesc.count >= 21,
           let appearanceVar = bom.vars["APPEARANCEKEYS"],
           let appearanceDesc = bom.block(appearanceVar), appearanceDesc.count >= 21 {
            let renditionsRoot = be32(renditionsDesc, 8)
            let appearanceRoot = be32(appearanceDesc, 8)
            if let renditionsNode = bom.block(renditionsRoot), renditionsNode.count >= 12,
               let appearanceNode = bom.block(appearanceRoot), appearanceNode.count >= 12,
               Int(renditionsNode.u16(at: 0).bigEndian) == 1, be32(renditionsNode, 4) == 0,
               Int(appearanceNode.u16(at: 0).bigEndian) == 1, be32(appearanceNode, 4) == 0 {
                let baseBlockCount = bom.blocks.count
                func appendBlock(_ data: Data) -> Int {
                    appendedBlocks.append(data)
                    return baseBlockCount + appendedBlocks.count - 1
                }
                var newRenditionEntries: [(value: Int, key: Int)] = []
                for (appearanceID, spec) in [(darkID, wanted[darkID]!), (tintedID, wanted[tintedID]!)] {
                    for any in anyRecords {
                        guard let record = makeRecord(old: any.old, raw: spec.raw,
                                                      bytesPerRow: spec.bytesPerRow,
                                                      pixelFormat: spec.pixelFormat,
                                                      flags: spec.flags) else { continue }
                        var newKey = any.key
                        var v = UInt16(appearanceID)
                        withUnsafeBytes(of: &v) {
                            newKey.replaceSubrange((appearancePos * 2)..<(appearancePos * 2 + 2), with: $0)
                        }
                        let valueBlock = appendBlock(record)
                        let keyBlock = appendBlock(newKey)
                        newRenditionEntries.append((valueBlock, keyBlock))
                    }
                }
                if !newRenditionEntries.isEmpty {
                    let oldCount = Int(renditionsNode.u16(at: 2).bigEndian)
                    let newCount = oldCount + newRenditionEntries.count
                    if 12 + newCount * 8 <= renditionsNode.count {
                        var node = renditionsNode
                        var countBE = UInt16(newCount).bigEndian
                        withUnsafeBytes(of: &countBE) { node.replaceSubrange(2..<4, with: $0) }
                        for (i, item) in newRenditionEntries.enumerated() {
                            let p = 12 + (oldCount + i) * 8
                            var valueBE = UInt32(item.value).bigEndian
                            var keyBE = UInt32(item.key).bigEndian
                            withUnsafeBytes(of: &valueBE) { node.replaceSubrange(p..<(p + 4), with: $0) }
                            withUnsafeBytes(of: &keyBE) { node.replaceSubrange((p + 4)..<(p + 8), with: $0) }
                        }
                        replacements[renditionsRoot] = node
                        var desc = renditionsDesc
                        var pathBE = UInt32(newCount).bigEndian
                        withUnsafeBytes(of: &pathBE) { desc.replaceSubrange(16..<20, with: $0) }
                        replacements[renditionsVar] = desc
                        if let headerVar = bom.vars["CARHEADER"],
                           let header = bom.block(headerVar), header.count >= 20 {
                            var newHeader = header
                            let total = le32(header, 16) + newRenditionEntries.count
                            var totalLE = UInt32(total)
                            withUnsafeBytes(of: &totalLE) { newHeader.replaceSubrange(16..<20, with: $0) }
                            replacements[headerVar] = newHeader
                        }
patchedAppearances.insert(darkID)
                        patchedAppearances.insert(tintedID)

                        // Appearance keys, sorted by name.
                        var appearanceEntries: [(name: String, value: Int, key: Int)] =
                            bom.treeEntries("APPEARANCEKEYS").compactMap { entry in
                                guard let name = String(data: entry.key, encoding: .utf8) else { return nil }
                                return (name, entry.valueBlock, entry.keyBlock)
                            }
                        for (name, value) in [("UIAppearanceDark", darkID), ("ISAppearanceTintable", tintedID)]
                        where !appearanceEntries.contains(where: { $0.name == name }) {
                            var valueData = Data(count: 2)
                            var v = UInt16(value)
                            withUnsafeBytes(of: &v) { valueData.replaceSubrange(0..<2, with: $0) }
                            let valueBlock = appendBlock(valueData)
                            let keyBlock = appendBlock(Data(name.utf8))
                            appearanceEntries.append((name, valueBlock, keyBlock))
                        }
                        appearanceEntries.sort { $0.name < $1.name }
                        if 12 + appearanceEntries.count * 8 <= appearanceNode.count {
                            var node = appearanceNode
                            var countBE = UInt16(appearanceEntries.count).bigEndian
                            withUnsafeBytes(of: &countBE) { node.replaceSubrange(2..<4, with: $0) }
                            for (i, item) in appearanceEntries.enumerated() {
                                let p = 12 + i * 8
                                var valueBE = UInt32(item.value).bigEndian
                                var keyBE = UInt32(item.key).bigEndian
                                withUnsafeBytes(of: &valueBE) { node.replaceSubrange(p..<(p + 4), with: $0) }
                                withUnsafeBytes(of: &keyBE) { node.replaceSubrange((p + 4)..<(p + 8), with: $0) }
                            }
                            replacements[appearanceRoot] = node
                            var desc = appearanceDesc
                            var pathBE = UInt32(appearanceEntries.count).bigEndian
                            withUnsafeBytes(of: &pathBE) { desc.replaceSubrange(16..<20, with: $0) }
                            replacements[appearanceVar] = desc
                        }
                    }
                }
            }
        }
        // Require at least light + dark; tinted is best-effort.
        guard patchedAppearances.contains(appearances["UIAppearanceAny"] ?? 0),
              patchedAppearances.contains(appearances["UIAppearanceDark"] ?? 1) else { return nil }

        // Rebuild BOM preserving block ids, vars and untouched blocks.
        var body = Data(count: 512)
        var index: [(Int, Int)] = []
        for (i, blockInfo) in bom.blocks.enumerated() {
            if blockInfo.offset == 0xFFFF_FFFF {
                index.append((0xFFFF_FFFF, 0xFFFF_FFFF)); continue
            }
            if blockInfo.length == 0 {
                index.append((0, 0)); continue
            }
            guard let original = bom.block(i) else { return nil }
            let content = replacements[i] ?? original
            index.append((body.count, content.count))
            body.append(content)
        }
        for content in appendedBlocks {
            index.append((body.count, content.count))
            body.append(content)
        }
        let indexOffset = body.count
        var indexData = Data()
        appendBE32(index.count, to: &indexData)
        for item in index { appendBE32(item.0, to: &indexData); appendBE32(item.1, to: &indexData) }
        indexData.append(Data(count: 20))
        body.append(indexData)
        let varsOffset = body.count
        body.append(bom.varsData)
        body.replaceSubrange(0..<8, with: Data("BOMStore".utf8))
        func putBE32(_ value: Int, at offset: Int) {
            var v = UInt32(value).bigEndian
            withUnsafeBytes(of: &v) { body.replaceSubrange(offset..<(offset + 4), with: $0) }
        }
        putBE32(1, at: 8)
        putBE32(bom.blocks.count + appendedBlocks.count, at: 12)
        putBE32(indexOffset, at: 16)
        putBE32(indexData.count, at: 20)
        putBE32(varsOffset, at: 24)
        putBE32(bom.varsData.count, at: 28)
        return body
    }
}

@MainActor
final class EditorViewModel: ObservableObject {
    @Published var importedURL: URL?
    @Published var importedName = ""
    @Published var metadata: IPAMetadata?
    @Published var newName = ""
    @Published var restoreName = false
    @Published var icon: UIImage?
    @Published var originalIcon: UIImage?
    @Published var packageIcon: UIImage?
    @Published var autoDark = true
    @Published var darkIcon: UIImage?
    @Published var exportedURL: URL?
    @Published var warnings: [String] = []
    @Published var status = "先导入一个 IPA。"
    @Published var isWorking = false
    @Published var errorMessage: String?

    private func documentsDirectory() throws -> URL {
        try FileManager.default.url(for: .documentDirectory, in: .userDomainMask,
                                    appropriateFor: nil, create: true)
    }

    func importIPA(_ source: URL) {
        isWorking = true; errorMessage = nil; exportedURL = nil; warnings = []; packageIcon = nil
        status = "正在导入并读取 IPA…"
        Task {
            do {
                let result = try await Task.detached(priority: .userInitiated) { () throws -> (URL, IPAMetadata) in
                    let scoped = source.startAccessingSecurityScopedResource()
                    defer { if scoped { source.stopAccessingSecurityScopedResource() } }
                    let docs = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask,
                                                           appropriateFor: nil, create: true)
                    let folder = docs.appendingPathComponent("Imported", isDirectory: true)
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    let destination = folder.appendingPathComponent("source.ipa")
                    if FileManager.default.fileExists(atPath: destination.path) {
                        try FileManager.default.removeItem(at: destination)
                    }
                    try FileManager.default.copyItem(at: source, to: destination)
                    return (destination, try IPAEditor.inspect(url: destination))
                }.value
                importedURL = result.0
                importedName = source.lastPathComponent
                metadata = result.1
                packageIcon = result.1.iconData.flatMap { UIImage(data: $0) }
                newName = result.1.displayName
                restoreName = false
                status = "已读取：\(result.1.displayName)"
            } catch {
                errorMessage = error.localizedDescription
                status = "导入失败。"
            }
            isWorking = false
        }
    }

    func setRestoreName(_ restore: Bool) {
        restoreName = restore
        if restore, let metadata {
            newName = metadata.displayName
        }
    }

    func loadIcon(_ source: URL) -> UIImage? {
        do {
            let scoped = source.startAccessingSecurityScopedResource()
            defer { if scoped { source.stopAccessingSecurityScopedResource() } }
            let data = try Data(contentsOf: source)
            guard let image = UIImage(data: data) else {
                errorMessage = "这张图片无法读取，请换 PNG 或 JPG。"
                return nil
            }
            return image
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    func setIcon(_ image: UIImage, original: UIImage) {
        icon = image
        originalIcon = original
        refreshDarkPreview()
        exportedURL = nil
        errorMessage = nil
        status = "已选择新图标。"
    }

    func clearIcon() {
        icon = nil
        originalIcon = nil
        darkIcon = nil
        exportedURL = nil
        status = "已还原原图标。"
    }

    func refreshDarkPreview() {
        guard autoDark, let icon,
              let light = AssetsCarPatcher.renderedBGRA(icon, pixels: 256, opaqueBackground: .white) else {
            darkIcon = nil
            return
        }
        let dark = AssetsCarPatcher.darkAdaptedBGRA(fromLightBGRA: light, pixels: 256)
        guard let provider = CGDataProvider(data: dark as CFData),
              let cgImage = CGImage(width: 256, height: 256, bitsPerComponent: 8, bitsPerPixel: 32,
                                    bytesPerRow: 256 * 4, space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue |
                                                             CGBitmapInfo.byteOrder32Little.rawValue),
                                    provider: provider, decode: nil, shouldInterpolate: true,
                                    intent: .defaultIntent) else {
            darkIcon = nil
            return
        }
        darkIcon = UIImage(cgImage: cgImage)
    }

    func exportIPA(completion: @escaping (URL) -> Void) {
        guard let input = importedURL else { return }
        let name = newName
        let selectedIcon = icon
        let selectedAutoDark = autoDark
        isWorking = true; errorMessage = nil; warnings = []
        status = "正在生成修改后的 IPA…"
        Task {
            do {
                let folder = FileManager.default.temporaryDirectory
                    .appendingPathComponent("IPAIconNameEditorExports", isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let safeName = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    .components(separatedBy: CharacterSet(charactersIn: "/\\:?%*|\"<>"))
                    .joined(separator: "-")
                let output = folder.appendingPathComponent("\(safeName.isEmpty ? "Modified" : safeName)-modified.ipa")
                let report = try await Task.detached(priority: .userInitiated) {
                    try IPAEditor.modify(input: input, output: output, newName: name, icon: selectedIcon, autoDark: selectedAutoDark)
                }.value
                exportedURL = output
                warnings = report.warnings
                completion(output)
                status = "已生成，请选择保存到文件的位置。"
            } catch {
                errorMessage = error.localizedDescription
                status = "导出失败。"
            }
            isWorking = false
        }
    }

    func finishExport(saved: Bool) {
        status = saved ? "已保存到你选择的位置。" : "已取消保存，生成的文件还在，可重新导出或分享。"
    }
}


enum ActiveSheet: Identifiable {
    case photo
    case iconFile
    case crop(CropImageItem)
    case export(ShareItem)
    case share(ShareItem)

    var id: String {
        switch self {
        case .photo: return "photo"
        case .iconFile: return "iconFile"
        case .crop(let item): return "crop-\(item.id.uuidString)"
        case .export(let item): return "export-\(item.id.uuidString)"
        case .share(let item): return "share-\(item.id.uuidString)"
        }
    }
}

struct ContentView: View {
    @StateObject private var model = EditorViewModel()
    @State private var showingIPAImporter = false
    @State private var activeSheet: ActiveSheet?

    private var ipaTypes: [UTType] {
        var types: [UTType] = [.zip, .data]
        if let ipa = UTType(filenameExtension: "ipa") { types.insert(ipa, at: 0) }
        return types
    }

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("1. 导入 IPA")) {
                    Button(model.importedURL == nil ? "选择 IPA 文件" : "重新选择 IPA") {
                        showingIPAImporter = true
                    }
                    if !model.importedName.isEmpty {
                        Text(model.importedName).font(.footnote).foregroundColor(.secondary)
                    }
                    if let metadata = model.metadata {
                        LabeledRow(title: "当前名称", value: metadata.displayName)
                        LabeledRow(title: "Bundle ID", value: metadata.bundleID)
                        if metadata.hasAssetsCar {
                            Text("原图标可能在 Assets.car 中，导出时会改用独立 PNG 覆盖。")
                                .font(.footnote).foregroundColor(.secondary)
                        }
                    }
                }

                Section(header: Text("2. 修改名称和图标")) {
                    TextField("新的应用显示名称", text: $model.newName)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                        .disabled(model.restoreName)
                    Toggle("还原原名称", isOn: Binding(
                        get: { model.restoreName },
                        set: { model.setRestoreName($0) }))
                        .disabled(model.metadata == nil)
                    HStack(spacing: 12) {
                        if let icon = model.icon ?? model.packageIcon {
                            Image(uiImage: icon)
                                .resizable().scaledToFill()
                                .frame(width: 56, height: 56)
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                        } else {
                            RoundedRectangle(cornerRadius: 12)
                                .fill(Color.secondary.opacity(0.15))
                                .frame(width: 56, height: 56)
                                .overlay(Text(model.metadata == nil ? "图标" : "无预览").font(.caption).foregroundColor(.secondary))
                        }
                        Text("选图后可双指缩放、拖动裁剪。")
                            .font(.footnote).foregroundColor(.secondary)
                    }
                    HStack(spacing: 12) {
                        Button {
                            activeSheet = .photo
                        } label: {
                            Text(model.icon == nil ? "从相册选择" : "从相册更换")
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.bordered)
                        Button {
                            activeSheet = .iconFile
                        } label: {
                            Text("从文件选择")
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.bordered)
                    }
                    if model.originalIcon != nil || model.icon != nil {
                        HStack(spacing: 12) {
                            if let originalIcon = model.originalIcon {
                                Button {
                                    activeSheet = .crop(CropImageItem(image: originalIcon))
                                } label: {
                                    Text("调整裁剪")
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 8)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.bordered)
                            }
                            if model.icon != nil {
                                Button(role: .destructive) {
                                    model.clearIcon()
                                } label: {
                                    Text("还原图标")
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 8)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                    }
                    Toggle("自动适配深色图标", isOn: $model.autoDark)
                        .onChange(of: model.autoDark) { _ in model.refreshDarkPreview() }
                    if model.autoDark, let darkIcon = model.darkIcon {
                        HStack(spacing: 12) {
                            Image(uiImage: darkIcon)
                                .resizable().scaledToFill()
                                .frame(width: 56, height: 56)
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                            Text("深色模式预览（自动生成）")
                                .font(.footnote).foregroundColor(.secondary)
                        }
                    }
                }

                Section(header: Text("3. 导出")) {
                    Button("导出并选择保存位置") {
                        model.exportIPA { url in activeSheet = .export(ShareItem(url: url)) }
                    }
                        .disabled(model.importedURL == nil || model.isWorking ||
                                  model.newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if model.isWorking { ProgressView() }
                    Text(model.status).font(.footnote).foregroundColor(.secondary)
                    if let exported = model.exportedURL {
                        Text(exported.lastPathComponent).font(.footnote)
                        Button("重新选择保存位置") { activeSheet = .export(ShareItem(url: exported)) }
                        Button("分享导出文件") { activeSheet = .share(ShareItem(url: exported)) }
                    }
                    ForEach(model.warnings, id: \.self) { warning in
                        Text(warning).font(.footnote).foregroundColor(.orange)
                    }
                    Text("导出的是待重新签名的 IPA，不会改 Bundle ID。请用 Gnoix 等工具重新签名后再安装。")
                        .font(.footnote).foregroundColor(.secondary)
                }
            }
            .navigationTitle("IPA 图标名称")
            .fileImporter(isPresented: $showingIPAImporter, allowedContentTypes: ipaTypes,
                          allowsMultipleSelection: false) { result in
                switch result {
                case .success(let urls):
                    if let url = urls.first { model.importIPA(url) }
                case .failure(let error):
                    model.errorMessage = error.localizedDescription
                }
            }
            .sheet(item: $activeSheet) { sheet in
                switch sheet {
                case .photo:
                    PhotoPicker { image in
                        activeSheet = nil
                        if let image {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                                activeSheet = .crop(CropImageItem(image: image))
                            }
                        }
                    }
                case .iconFile:
                    IconDocumentPicker { url in
                        activeSheet = nil
                        if let url, let image = model.loadIcon(url) {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                                activeSheet = .crop(CropImageItem(image: image))
                            }
                        }
                    }
                case .crop(let item):
                    IconCropView(image: item.image, onCancel: {
                        activeSheet = nil
                    }, onConfirm: { cropped in
                        model.setIcon(cropped, original: item.image)
                        activeSheet = nil
                    })
                case .export(let item):
                    ExportDocumentPicker(url: item.url) { saved in
                        activeSheet = nil
                        model.finishExport(saved: saved)
                    }
                case .share(let item):
                    ShareSheet(url: item.url)
                }
            }
            .alert("出错了", isPresented: Binding(
                get: { model.errorMessage != nil },
                set: { if !$0 { model.errorMessage = nil } })) {
                Button("好", role: .cancel) { model.errorMessage = nil }
            } message: {
                Text(model.errorMessage ?? "")
            }
        }
        .navigationViewStyle(.stack)
    }
}

struct LabeledRow: View {
    let title: String
    let value: String
    var body: some View {
        HStack(alignment: .top) {
            Text(title).foregroundColor(.secondary)
            Spacer()
            Text(value).multilineTextAlignment(.trailing)
        }
        .font(.footnote)
    }
}
