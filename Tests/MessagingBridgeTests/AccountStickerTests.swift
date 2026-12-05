import Foundation
import ImageIO
import TelegramAccountCore
import UniformTypeIdentifiers
import XCTest
@testable import MessagingBridge

final class AccountStickerTests: XCTestCase {
    // Synthetic lossless WebP, 8 × 8 pixels. The left half is red and the right half is transparent.
    static let webP = Data(base64Encoded: "UklGRh4AAABXRUJQVlA4TBEAAAAvB8ABEA8Q8x/zH4w+RPQ/AAA=")!

    // Synthetic moving shapes on a transparent 32 × 32 canvas.
    static let animatedWebP = Data(base64Encoded: "UklGRoQAAABXRUJQVlA4WAoAAAACAAAAHwAAHwAAQU5JTQYAAAD/////AABBTk1GKAAAAAIAAAQAAAsAAA0AAIIAAANWUDhMDwAAAC8LQAMABxD9j/4HIqL/AQBBTk1GKAAAAAgAAAQAAAsAAA0AAA4BAABWUDhMDwAAAC8LQAMABxDR//4HIqL/AQA=")!
    static let vectorTGS = Data(base64Encoded: "H4sIAAAAAAAC/21Q0Y6CMBD8l3nekBYQL/0V04dGMBLNQQo5z5D+++0uoKL30C6dWWZnZ8IPHHbZPitBOEU4awhtD8el41IRbnBFTjjPpa5rJcMwNOMAd/CEa7g3Ub6nB91+c7WE8Q5XEi7MTujkCspfZJJJhLjBBOkXxCrCmqOyom9zshUZHtnwKy/XVyu//HJbVlV7As+0LNQ90KIoFDUpkertZr1VIXluDxsnB0NGGG18xdk2LccnoaNa3WY2LJ7PoW/mYCQIxCOnPAfzpvpFNvcvyz9N+H9C0i1E8HRlweObQTFO1q8JfAZuk2z8B2EFRLH8AQAA")!
    static let videoWebM = Data(base64Encoded: "GkXfo59ChoEBQveBAULygQRC84EIQoKEd2VibUKHgQJChYECGFOAZwEAAAAAAANHEU2bdLpNu4tTq4QVSalmU6yBoU27i1OrhBZUrmtTrIHYTbuMU6uEElTDZ1OsggEpTbuMU6uEHFO7a1OsggMx7AEAAAAAAABZAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAVSalmsirXsYMPQkBNgI1MYXZmNjIuMTIuMTAxV0GNTGF2ZjYyLjEyLjEwMUSJiECCwAAAAAAAFlSua8yuAQAAAAAAAEPXgQFzxYhdoPdP2XGEdJyBACK1nIN1bmSIgQCGhVZfVlA5g4EBI+ODhAX14QDglLCBILqBIJqBAlPAgQFVsIRVuYEBElTDZ0CAc3OgY8CAZ8iaRaOHRU5DT0RFUkSHjUxhdmY2Mi4xMi4xMDFzc9pjwItjxYhdoPdP2XGEdGfIpUWjh0VOQ09ERVJEh5hMYXZjNjIuMjguMTAxIGxpYnZweC12cDlnyKFFo4hEVVJBVElPTkSHkzAwOjAwOjAwLjYwMDAwMDAwMAAfQ7Z1QXzngQCg96GugQAAAIJJg0IAAfAB9gA4JBwYHgAAMGAAABDf//04jX/////gTc/////+uCWAAHWhxKbC7oEBpb2CSYNCAAHwAfYAOCQcGB4AADBgAAB3f////aXMK1c4+X///7se/xcHHKrcA6OGclKf//4Izxf///ijmOyAoLKhk4EAZACGAECSnABKAAADIAAAQ0B1oZemle6BAaWQhgBAkpwASgAAAyAAAEyZKPuBnKCxoZOBAMgAhgBAkpwASGAAAyAAAENAdaGWppTugQGlj4YAQJKcAEhgAAMgAABDQPuBnKCxoZOBASwAhgBAkpwASgAAAyAAAENAdaGWppTugQGlj4YAQJKcAEoAAAMgAABDQPuBnKCxoZOBAZAAhgBAkpwARsAAAyAAAENAdaGWppTugQGlj4YAQJKcAEbAAAMgAABDQPuBnKCxoZOBAfQAhgBAkpwASgAAAyAAAENAdaGWppTugQGlj4YAQJKcAEoAAAMgAABDQPuBnBxTu2uRu4+zgQC3iveBAfGCAa/wgQM=")!
    static let externalAssetTGS = Data(base64Encoded: "H4sIAAAAAAAC/21QQW6DMBD8y5xXgIGQyl+JOFjBCVZIQJjSRMh/79pAG2gP9soz69nZmTBC4hAdoxyESw8pEoLpILm0XArCF2SWEuq5VFUVSGWtHizkaYJhBOaurhr77k9m6mHorIxj8xhVY6pIP9W9a3TMzTxgForseIUrCY166X6WXSeZB1dBGF6QOeHG7ITWXyrwN286cYR+g3mkWxARENYcAuv1RUqioIRHan6l+foy/suT26KiOBJ4pmCh9gfNsiygiXMU9A6z3qrgSm5XGyenhBLPhMZ3nG3Tckrn6T5Y3cZvF8+16vQcjA8C/Znzm4PZqX6QSMu35X9NlP+EFLbwgpeGBc87g944iXJN4G/gwvmNvwEWbDQPRwIAAA==")!

    // Same vector animation at a valid fractional frame rate.
    static let fractionalTGS = Data(base64Encoded: "H4sIAAAAAAAC/3VRyw6CMBD8FdKzIS0gPn7F9NAIRgIRUoiPkP67s0tRELmU2d1pZ2foxV0cA7ENd2EiNoG4WJTRITzsUBQNCglQE0gBHvjGEcB1BFmWeZJp27xrUZw0qsq8cstVP+EUN0IKqHsBJAAlkXpR82k8rySWlA7QLgbcbj5t5dsQ6jyLdRXWU1ha0jo5daJk0in4gSfdCNOU7NJGit6uJ6M4jv1IOswGje2o8X3RabppFsueACQT/J2fMVxugvHQjlnWu1rm334cXk2T+3g5SmHP9P/GeP8o7SER6Xl2sy31WtyDb1a5VKRy/uNjsAkN/Y1w5XcqR3G9AcREqFt7AgAA")!

    func testConvertsWebPToSinglePNGWithAlpha() throws {
        let lossy = try XCTUnwrap(Data(base64Encoded: "UklGRmgAAABXRUJQVlA4WAoAAAAQAAAABwAABwAAQUxQSAsAAAABDzD/ERGiDxH9DwBWUDggNgAAABACAJ0BKggACAABQCYlqAJ0cgCr/9wABcAA/vLrf81Qm6PZktYf/7Dr5YGmYv/50HywNLoAAA=="))
        for input in [Self.webP, lossy] {
            let bytes = try AccountSticker.png(from: input)
            let source = try XCTUnwrap(CGImageSourceCreateWithData(bytes as CFData, nil))
            XCTAssertEqual(CGImageSourceGetType(source) as String?, UTType.png.identifier)
            XCTAssertEqual(CGImageSourceGetCount(source), 1)
            let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            XCTAssertEqual(image.width, 8)
            XCTAssertEqual(image.height, 8)
            let context = try XCTUnwrap(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 32,
                                                  space: CGColorSpaceCreateDeviceRGB(),
                                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: 8, height: 8))
            let pixels = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
            XCTAssertEqual(pixels[3], 255)
            XCTAssertEqual(pixels[31], 0)
        }
    }

    func testRejectsWrongTypeTruncatedOversizeAndActualAnimatedWebP() throws {
        let oversized = try XCTUnwrap(Data(base64Encoded: "UklGRhwAAABXRUJQVlA4TA8AAAAvAAIAAAcQ/Y/+ByKi/wEA")) // 513 × 1
        let animated = try XCTUnwrap(Data(base64Encoded: "UklGRogAAABXRUJQVlA4WAoAAAASAAAABwAABwAAQU5JTQYAAAD/////AABBTk1GKgAAAAAAAAAAAAcAAAcAAGQAAABWUDhMEQAAAC8HwAEQDxDzH/MfjD5E9D8AAEFOTUYqAAAAAAAAAAAABwAABwAAZAAAAFZQOEwRAAAALwfAARAPMP8R8x+Mwkf0PwAA"))
        for (bytes, error) in [
            (Data("GIF89a".utf8), AccountStickerError.invalidImage),
            (Data(Self.webP.dropLast()), .invalidImage),
            (oversized, .dimensions),
            (Data(count: BridgeMedia.stickerByteLimit + 1), .inputLimit),
            (animated, .animatedWebP)
        ] {
            XCTAssertThrowsError(try AccountSticker.png(from: bytes)) {
                XCTAssertEqual($0 as? AccountStickerError, error)
            }
        }
    }

    func testTimeoutReturnsWithoutReleasingInUseCacheLease() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = try ManagedMediaCache(root: directory, freeSpace: { 2_000_000_000 })
        let gate = DispatchSemaphore(value: 0)
        func convert() async throws -> Data {
            let lease = try cache.acquire(bytes: 64, filename: "input.webp")
            let url = try XCTUnwrap(lease.url)
            try Self.webP.write(to: url)
            return try await AccountSticker.bounded(timeout: .milliseconds(50)) {
                defer { lease.release() }
                _ = gate.wait(timeout: .now() + .seconds(5))
                return try AccountSticker.png(from: Data(contentsOf: url))
            }
        }
        do {
            _ = try await convert()
            XCTFail("conversion should time out")
        } catch {
            XCTAssertEqual(error as? AccountStickerError, .timeout)
        }
        try cache.clearLocal()
        XCTAssertEqual(try cache.usage(), Self.webP.count)
        gate.signal()
        for _ in 0..<100 {
            if try cache.usage() == 0 { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("lease should be cleaned up once work exits")
    }
}
