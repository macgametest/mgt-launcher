// Signs the file of game profiles that the app takes from the internet (ProfilePack.swift). Used by profiles.py.
//   xcrun swift app/scripts/profile_sign.swift make-key <new key file>         makes a key (mode 600), prints its public half
//   xcrun swift app/scripts/profile_sign.swift public <key file>               prints the public half
//   xcrun swift app/scripts/profile_sign.swift sign <key file> <pack> <file>   the signed file: one line with the signature, then the pack
//   xcrun swift app/scripts/profile_sign.swift verify <file> <public key>...   says which key signed it
// A key is never printed. The keys in use are in the project's private folder.
import CryptoKit
import Foundation

let head = "MGT-GAME-PROFILES 1"
func stop(_ text: String) -> Never { FileHandle.standardError.write(Data((text + "\n").utf8)); exit(1) }
func read(_ path: String) -> Data { FileManager.default.contents(atPath: path) ?? { stop("can't be read: \((path as NSString).lastPathComponent)") }() }
func key(_ path: String) -> Curve25519.Signing.PrivateKey {
    guard let text = String(data: read(path), encoding: .utf8), let data = Data(base64Encoded: text.trimmingCharacters(in: .whitespacesAndNewlines)),
          let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: data) else { stop("not a key") }
    return key
}
func message(_ pack: Data) -> Data { Data((head + "\n").utf8) + pack }

let words = Array(CommandLine.arguments.dropFirst())
switch (words.first, words.count) {
case ("make-key", 2):
    guard !FileManager.default.fileExists(atPath: words[1]) else { stop("there is a key already; it is never replaced") }
    let key = Curve25519.Signing.PrivateKey()
    guard FileManager.default.createFile(atPath: words[1], contents: Data((key.rawRepresentation.base64EncodedString() + "\n").utf8),
                                         attributes: [.posixPermissions: 0o600]) else { stop("the key could not be written") }
    print(key.publicKey.rawRepresentation.base64EncodedString())
case ("public", 2):
    print(key(words[1]).publicKey.rawRepresentation.base64EncodedString())
case ("sign", 4):
    let pack = read(words[2])
    guard let signature = try? key(words[1]).signature(for: message(pack)) else { stop("could not sign") }
    do { try (Data("\(head) \(signature.base64EncodedString())\n".utf8) + pack).write(to: URL(fileURLWithPath: words[3]), options: .atomic) } catch { stop("could not write the file") }
case ("verify", 3...):
    let file = read(words[1])
    guard let end = file.firstIndex(of: 10), let line = String(data: file[..<end], encoding: .utf8), line.hasPrefix(head + " "),
          let signature = Data(base64Encoded: String(line.dropFirst(head.count + 1))) else { stop("not a signed file") }
    let pack = Data(file[file.index(after: end)...])
    for (index, text) in words.dropFirst(2).enumerated() {
        if let data = Data(base64Encoded: text), let key = try? Curve25519.Signing.PublicKey(rawRepresentation: data),
           key.isValidSignature(signature, for: message(pack)) { print("signed with key \(index + 1)"); exit(0) }
    }
    stop("signed with none of the keys")
default: stop("see the first lines of this script")
}
