import Foundation
import TelegramAccountCore
import XCTest
@testable import MessagingBridge

final class AccountMediaMappingTests: XCTestCase {
    func testMAXFilePreservesProvidedNameAndMapsGIFBytesAudioAndVoiceFallback() {
        let gif = AccountMAXAttachment(source: RelayMedia(kind: .file, url: "https://cdn.example/content",
                                                          name: "анимация.gif", mime: nil),
                                       videoNote: false, duration: 0)
        XCTAssertEqual(gif.fileName, "анимация.gif")
        XCTAssertEqual(gif.uploadKind(mime: "application/octet-stream", prefix: Data("GIF89a".utf8)), .animation)

        let voice = AccountMAXAttachment(source: RelayMedia(kind: .file, url: "https://cdn.example/content",
                                                            name: "voice.ogg", mime: "audio/ogg"),
                                         videoNote: false, duration: 0)
        XCTAssertEqual(voice.uploadKind(mime: "audio/ogg", prefix: Data("OggS".utf8)), .document)
        let audio = AccountMAXAttachment(source: RelayMedia(kind: .file, url: "https://cdn.example/content",
                                                            name: "song.mp3", mime: nil),
                                         videoNote: false, duration: 0)
        XCTAssertEqual(audio.uploadKind(mime: "application/octet-stream", prefix: Data()), .audio)
    }

    func testExplicitMAXCircleMapsToTDLibVideoNote() {
        let circle = AccountMAXAttachment(source: RelayMedia(kind: .video, url: "https://cdn.example/content",
                                                            name: nil, mime: nil),
                                         videoNote: true, duration: 3)
        XCTAssertEqual(circle.fileName, "video_note.mp4")
        XCTAssertEqual(circle.uploadKind(mime: "video/mp4", prefix: Data()), .videoNote)
    }
}
