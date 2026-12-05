import Darwin
import Foundation
import ImageIO
import TelegramAccountCore
import UniformTypeIdentifiers

enum AccountStickerError: Error, Equatable {
    case converterUnavailable, animatedWebP, invalidImage, inputLimit, dimensions, timeout, fileRead, unsupportedFeatures, conversionFailed
}

enum AccountSticker {
    static let maxDimension = 512
    static let outputLimit = 2 * ManagedMediaCache.mib

    // A timed-out decoder still holds its slot and download lease until it exits.
    private static let slots = DispatchSemaphore(value: 2)
    private static let workers = DispatchQueue(label: "bridge.sticker", qos: .userInitiated, attributes: .concurrent)

    private enum Format: String {
        case webp, webm, tgs

        init?(mime: String) {
            switch mime {
            case "image/webp": self = .webp
            case "video/webm": self = .webm
            case "application/x-tgsticker": self = .tgs
            default: return nil
            }
        }
    }

    private static func canonicalPath(_ url: URL) throws -> String {
        guard let path = realpath(url.path, nil) else { throw AccountStickerError.fileRead }
        defer { free(path) }
        return String(cString: path)
    }

    private static func tools(in bundle: Bundle) throws -> (helper: URL, ffmpeg: URL) {
        let directory = bundle.bundleURL.appendingPathComponent("Contents/Helpers", isDirectory: true)
        let helper = directory.appendingPathComponent("StickerConverter")
        let ffmpeg = directory.appendingPathComponent("StickerFFmpeg")
        guard [helper, ffmpeg].allSatisfy({ FileManager.default.isExecutableFile(atPath: $0.path) }) else {
            throw AccountStickerError.converterUnavailable
        }
        do {
            return (URL(fileURLWithPath: try canonicalPath(helper)), URL(fileURLWithPath: try canonicalPath(ffmpeg)))
        } catch {
            throw AccountStickerError.converterUnavailable
        }
    }

    static func validate(_ media: BridgeMedia, bundle: Bundle) throws {
        guard media.kind == .sticker else { return }
        guard let format = Format(mime: media.mime) else { throw AccountStickerError.converterUnavailable }
        if let size = media.byteCount, size > BridgeMedia.stickerByteLimit {
            throw AccountStickerError.inputLimit
        }
        if format != .webp { _ = try tools(in: bundle) }
    }

    static func convert(_ file: BridgeDownloadedFile, mime: String, bundle: Bundle) async throws -> AccountMAXOutbound {
        guard let format = Format(mime: mime) else { throw AccountStickerError.converterUnavailable }
        return try await bounded(timeout: .seconds(9)) {
            defer { withExtendedLifetime(file) {} }
            if format == .webp {
                do {
                    let handle = try FileHandle(forReadingFrom: file.url)
                    defer { try? handle.close() }
                    let data = try handle.read(upToCount: BridgeMedia.stickerByteLimit + 1) ?? Data()
                    return .init(kind: .photo, bytes: try png(from: data), name: "sticker.png", mime: "image/png")
                } catch AccountStickerError.animatedWebP {
                    // Let the bundled WebP decoder composite the animation.
                } catch let error as AccountStickerError {
                    throw error
                } catch {
                    throw AccountStickerError.fileRead
                }
            }

            let tools = try tools(in: bundle)
            let lease = try file.stage(bytes: outputLimit, filename: "sticker.gif")
            defer { lease.release() }
            guard let output = lease.url else { throw BridgeMediaError.unavailable }
            let bytes = try gif(format: format, input: file.url, output: output, tools: tools)
            return .init(kind: .photo, bytes: bytes, name: "sticker.gif", mime: "image/gif")
        }
    }

    private static let sandboxProfile = """
    (version 1)
    (allow default)
    (deny network*)
    (deny process-fork)
    (deny mach-lookup)
    (deny process-exec (require-not (require-any (literal (param "helper")) (literal (param "ffmpeg")))))
    (deny file-read-data (require-not (require-any
        (literal (param "input")) (literal (param "output")) (literal (param "helper")) (literal (param "ffmpeg"))
        (literal "/") (subpath "/System") (subpath "/usr/lib") (subpath "/usr/share") (literal "/dev/null"))))
    (deny file-write* (require-not (literal (param "output"))))
    """

    private static func gif(format: Format, input: URL, output: URL, tools: (helper: URL, ffmpeg: URL)) throws -> Data {
        let inputPath = try canonicalPath(input)
        let outputDirectory = URL(fileURLWithPath: try canonicalPath(output.deletingLastPathComponent()), isDirectory: true)
        let outputPath = outputDirectory.appendingPathComponent(output.lastPathComponent).path
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        process.arguments = ["-D", "helper=\(tools.helper.path)", "-D", "ffmpeg=\(tools.ffmpeg.path)",
                             "-D", "input=\(inputPath)", "-D", "output=\(outputPath)", "-p", sandboxProfile,
                             tools.helper.path, format.rawValue, inputPath, outputPath, tools.ffmpeg.path]
        process.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "C"]
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do { try process.run() } catch { throw AccountStickerError.converterUnavailable }
        if exited.wait(timeout: .now() + .seconds(7)) == .timedOut {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            process.waitUntilExit()
            throw AccountStickerError.timeout
        }
        if process.terminationReason == .uncaughtSignal, process.terminationStatus == SIGXCPU {
            throw AccountStickerError.timeout
        }
        if format == .tgs, process.terminationReason == .exit, process.terminationStatus == 2 {
            throw AccountStickerError.unsupportedFeatures
        }
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw AccountStickerError.conversionFailed
        }
        let handle = try FileHandle(forReadingFrom: output)
        defer { try? handle.close() }
        let bytes = try handle.read(upToCount: outputLimit + 1) ?? Data()
        guard bytes.count <= outputLimit,
              let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              CGImageSourceGetType(source) as String? == UTType.gif.identifier,
              CGImageSourceGetStatus(source) == .statusComplete,
              (1...180).contains(CGImageSourceGetCount(source)) else { throw AccountStickerError.invalidImage }
        return bytes
    }

    static func bounded<Value: Sendable>(timeout: DispatchTimeInterval = .seconds(3),
                                         _ work: @escaping @Sendable () throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        let stream = AsyncThrowingStream<Value, Error>(bufferingPolicy: .bufferingOldest(1)) { result in
            guard slots.wait(timeout: .now()) == .success else {
                result.finish(throwing: BridgeMediaError.busy)
                return
            }
            let deadline = DispatchTime.now() + timeout
            let timer = DispatchWorkItem { result.finish(throwing: AccountStickerError.timeout) }
            result.onTermination = { _ in timer.cancel() }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: deadline, execute: timer)
            workers.async {
                let converted = Result { try work() }
                slots.signal()
                if DispatchTime.now() >= deadline {
                    result.finish(throwing: AccountStickerError.timeout)
                    return
                }
                switch converted {
                case .success(let value):
                    result.yield(value)
                    result.finish()
                case .failure(let error):
                    result.finish(throwing: error)
                }
            }
        }
        var result = stream.makeAsyncIterator()
        let value = try await result.next()
        try Task.checkCancellation()
        guard let value else { throw AccountStickerError.invalidImage }
        return value
    }

    static func png(from input: Data) throws -> Data {
        guard input.count <= BridgeMedia.stickerByteLimit else { throw AccountStickerError.inputLimit }
        try checkWebPContainer(input)

        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(input as CFData, options),
              CGImageSourceGetType(source) as String? == UTType.webP.identifier else {
            throw AccountStickerError.invalidImage
        }
        let count = CGImageSourceGetCount(source)
        if count > 1 { throw AccountStickerError.animatedWebP }
        guard count == 1, CGImageSourceGetStatus(source) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else {
            throw AccountStickerError.invalidImage
        }
        try checkDimensions(width: width, height: height)
        let decode = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        guard let image = CGImageSourceCreateImageAtIndex(source, 0, decode),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              image.width == width, image.height == height else { throw AccountStickerError.invalidImage }

        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else {
            throw AccountStickerError.invalidImage
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination), output.length > 0, output.length <= outputLimit else {
            throw AccountStickerError.invalidImage
        }
        return output as Data
    }

    private static func checkDimensions(width: Int, height: Int) throws {
        guard (1...maxDimension).contains(width), (1...maxDimension).contains(height) else {
            throw AccountStickerError.dimensions
        }
    }

    /// Check the canvas and encoded frame before Image I/O allocates a raster.
    /// Decoders that expose only the first animated frame are also covered.
    private static func checkWebPContainer(_ input: Data) throws {
        let bytes = [UInt8](input)
        func uint24(at index: Int) -> Int {
            Int(bytes[index]) | (Int(bytes[index + 1]) << 8) | (Int(bytes[index + 2]) << 16)
        }
        func uint32(at index: Int) -> Int {
            uint24(at: index) | (Int(bytes[index + 3]) << 24)
        }
        guard bytes.count >= 20, bytes[0..<4].elementsEqual("RIFF".utf8),
              bytes[8..<12].elementsEqual("WEBP".utf8), uint32(at: 4) == bytes.count - 8 else {
            throw AccountStickerError.invalidImage
        }
        var offset = 12
        var sawImage = false
        while offset < bytes.count {
            guard bytes.count - offset >= 8 else { throw AccountStickerError.invalidImage }
            let type = bytes[offset..<(offset + 4)]
            let length = uint32(at: offset + 4)
            let payload = offset + 8
            guard length + length % 2 <= bytes.count - payload else { throw AccountStickerError.invalidImage }
            switch String(decoding: type, as: UTF8.self) {
            case "ANIM", "ANMF":
                throw AccountStickerError.animatedWebP
            case "VP8X":
                guard offset == 12, length == 10 else { throw AccountStickerError.invalidImage }
                if bytes[payload] & 0x02 != 0 { throw AccountStickerError.animatedWebP }
                try checkDimensions(width: uint24(at: payload + 4) + 1,
                                    height: uint24(at: payload + 7) + 1)
            case "VP8L":
                guard !sawImage, length >= 5, bytes[payload] == 0x2f else { throw AccountStickerError.invalidImage }
                let bits = uint32(at: payload + 1)
                guard bits >> 29 == 0 else { throw AccountStickerError.invalidImage }
                try checkDimensions(width: (bits & 0x3fff) + 1, height: ((bits >> 14) & 0x3fff) + 1)
                sawImage = true
            case "VP8 ":
                guard !sawImage, length >= 10, bytes[payload] & 1 == 0,
                      bytes[(payload + 3)..<(payload + 6)].elementsEqual([0x9d, 0x01, 0x2a])
                else { throw AccountStickerError.invalidImage }
                let bits = uint32(at: payload + 6)
                try checkDimensions(width: bits & 0x3fff, height: (bits >> 16) & 0x3fff)
                sawImage = true
            default:
                break
            }
            offset = payload + length + length % 2
        }
        guard sawImage else { throw AccountStickerError.invalidImage }
    }
}
