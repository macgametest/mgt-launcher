import CryptoKit
import Foundation

/// The file of game profiles from the internet (made by app/scripts/profiles.py publish): one line with a signature, then the
/// pack (ProfileStore). It is used only when one of the keys below signed exactly this content: whoever can change the file
/// on the server, or on the way, can't make a profile. A pack may hold settings only (ProfileRules), signed or not.
enum ProfilePack {
    /// The public halves. The first one signs; the second one is for the day the first is lost.
    private static let appKeys = ["NsbyIFhf6RK7lP5MopI/Mgql84VJCEZMScSPpLIlsBg=", "PiFyZxbtPkIUOQvqUZy5kC5ItNs6F7WYzKD6hOpQDCc="]
    private static let head = "MGT-GAME-PROFILES 1"
    /// Forty times today's file.
    static let mostBytes = 2_000_000

    enum Problem: Error, Equatable {
        case offline, noneOnline, server(Int), tooLarge, notSigned, damaged, needsNewerApp

        var text: String {
            switch self {
            case .offline: return "No internet, or the server does not answer. Your game profiles stay as they are."
            case .noneOnline: return "There are no newer game profiles online yet."
            case .server(let code): return "The server answered \(code). Try again later."
            case .tooLarge, .notSigned, .damaged: return "The downloaded game profiles are damaged or not from MGT Launcher, so they are not used. Your game profiles stay as they are."
            case .needsNewerApp: return "The newest game profiles need a newer MGT Launcher."
            }
        }
    }

    struct Content {
        var number: Int
        /// The day it was made ("2027-01-02").
        var made: String?
        var profiles: [[String: Any]]
        /// The pack without the signature line, as ProfileStore reads it.
        var data: Data
    }

    /// The signed content of a file; throws when it is not signed by MGT Launcher, or can't be read.
    static func open(_ file: Data, keys: [String] = keys) throws -> Content {
        guard file.count <= mostBytes else { throw Problem.tooLarge }
        guard let end = file.prefix(400).firstIndex(of: 10), let line = String(data: file[file.startIndex..<end], encoding: .utf8),
              line.hasPrefix(head + " "), let signature = Data(base64Encoded: String(line.dropFirst(head.count + 1))) else { throw Problem.notSigned }
        let pack = Data(file[file.index(after: end)...])
        let signed = Data((head + "\n").utf8) + pack
        guard keys.contains(where: { text in
            Data(base64Encoded: text).flatMap { try? Curve25519.Signing.PublicKey(rawRepresentation: $0) }?.isValidSignature(signature, for: signed) == true
        }) else { throw Problem.notSigned }
        guard let object = try? JSONSerialization.jsonObject(with: pack) as? [String: Any], let format = object["format"] as? Int,
              let number = object["number"] as? Int, let list = object["profiles"] as? [[String: Any]] else { throw Problem.damaged }
        guard format <= ProfileStore.format else { throw Problem.needsNewerApp }
        return Content(number: number, made: object["made"] as? String, profiles: list, data: pack)
    }

    static func read(_ url: URL) throws -> Content {
        guard let data = try? Data(contentsOf: url) else { throw Problem.damaged }
        return try open(data)
    }

    /// Debug builds also take a pack signed with a test's own key, and look at a test's own address.
    static var keys: [String] {
        #if DEBUG
        return appKeys + [setting("MGT_PROFILES_KEY")].compactMap { $0 }
        #else
        return appKeys
        #endif
    }

    /// The website, then the same file on GitHub.
    static var addresses: [URL] {
        #if DEBUG
        if let own = setting("MGT_PROFILES_URL") { return own.split(separator: " ").compactMap { URL(string: String($0)) } }
        #endif
        return ["https://macgametest.com/profiles.json", "https://raw.githubusercontent.com/macgametest/mgt-launcher/profiles/profiles.json"]
            .compactMap(URL.init(string:))
    }

    #if DEBUG
    /// From the environment, or kept: defaults write com.mgt.launcher MGT_PROFILES_URL <address>.
    private static func setting(_ name: String) -> String? {
        (ProcessInfo.processInfo.environment[name] ?? UserDefaults.standard.string(forKey: name)).flatMap { $0.isEmpty ? nil : $0 }
    }
    #endif

    /// The newest file. Only the file is asked for: no account, no game, nothing about this Mac. The second address is asked
    /// when the first one has no good file.
    static func download() async throws -> (file: Data, content: Content) {
        let settings = URLSessionConfiguration.ephemeral
        settings.timeoutIntervalForRequest = 20
        settings.timeoutIntervalForResource = 60
        settings.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        settings.httpAdditionalHeaders = ["User-Agent": "MGT Launcher", "Accept-Language": "en"]
        let session = URLSession(configuration: settings)
        defer { session.finishTasksAndInvalidate() }
        var first: Problem?
        for address in addresses {
            do {
                let file = try await fetch(address, session)
                return (file, try open(file))
            } catch let problem as Problem { first = first ?? problem } catch { first = first ?? .offline }
        }
        throw first ?? Problem.noneOnline
    }

    private static func fetch(_ address: URL, _ session: URLSession) async throws -> Data {
        let (bytes, response) = try await session.bytes(from: address)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { bytes.task.cancel(); throw code == 404 ? Problem.noneOnline : Problem.server(code) }
        guard response.expectedContentLength <= Int64(mostBytes) else { bytes.task.cancel(); throw Problem.tooLarge }
        var file = Data()
        for try await byte in bytes {
            file.append(byte)
            if file.count > mostBytes { bytes.task.cancel(); throw Problem.tooLarge }
        }
        return file
    }
}
