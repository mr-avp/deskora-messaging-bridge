import Darwin
import Foundation

@main
enum AccountBundleCheck {
    static func main() throws {
        guard [2, 3].contains(CommandLine.arguments.count), let bundle = Bundle(path: CommandLine.arguments[1]) else {
            throw SpikeError.library("expected a macOS app bundle")
        }
        let library = BridgeSession.libraryURL(in: bundle)
        let expected = bundle.bundleURL.appendingPathComponent("Contents/Frameworks/libtdjson.dylib")
        guard library.resolvingSymlinksInPath() == expected.standardizedFileURL,
              let handle = dlopen(library.path, RTLD_LOCAL | RTLD_NOW) else {
            throw SpikeError.library("could not load the shipped dylib")
        }
        defer { dlclose(handle) }
        for symbol in ["create", "send", "receive", "execute", "destroy"] {
            guard dlsym(handle, "td_json_client_" + symbol) != nil else { throw SpikeError.library(symbol) }
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        guard SessionDirectory.root == support.appendingPathComponent("TelegramAccountSpike-v2", isDirectory: true),
              SessionDirectory.database == SessionDirectory.root.appendingPathComponent("tdlib", isDirectory: true)
        else { throw SpikeError.session("unexpected session namespace") }
        print("dlopen + 5 client symbols OK: Contents/Frameworks/libtdjson.dylib")
        print("session root: " + SessionDirectory.root.path)
        print("database path: " + SessionDirectory.database.path)
        print("key identifiers: " + AccountSessionV2.keychainService + " / " + AccountSessionV2.keychainAccount)
        if CommandLine.arguments.count == 3 {
            try BridgeSession.checkOfflineBundle(bundle, scratch: URL(fileURLWithPath: CommandLine.arguments[2]))
        }
    }
}
