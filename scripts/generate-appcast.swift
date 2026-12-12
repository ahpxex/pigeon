// generate-appcast.swift
// Signs an update zip with Ed25519 (Sparkle's sparkle:edSignature) and
// emits an appcast.xml. Run from CI:
//   SPARKLE_ED_PRIVATE_KEY=<base64> \
//     swift generate-appcast.swift <zip-path> <version> <build> <download-url> <app-path>
// The private key is the SPARKLE_ED_PRIVATE_KEY GitHub secret (32-byte
// seed, or Sparkle's 64-byte seed || public). It comes from the
// environment, not argv, where any process could read it from `ps`.
// <app-path> is the Pigeon.app inside the zip: the key must match the
// SUPublicEDKey that app pins, or every installed copy would reject the
// update — so a mismatch fails here instead of after publishing.

import CryptoKit
import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("generate-appcast: \(message)\n".utf8))
    exit(1)
}

let args = CommandLine.arguments
guard args.count == 6 else {
    fail("usage: SPARKLE_ED_PRIVATE_KEY=<b64> generate-appcast <zip> <version> <build> <url> <app>")
}
let (zipPath, version, build, downloadURL, appPath) = (args[1], args[2], args[3], args[4], args[5])

guard let keyBase64 = ProcessInfo.processInfo.environment["SPARKLE_ED_PRIVATE_KEY"],
      let keyData = Data(base64Encoded: keyBase64.trimmingCharacters(in: .whitespacesAndNewlines)),
      keyData.count == 32 || keyData.count == 64
else { fail("SPARKLE_ED_PRIVATE_KEY must be a base64 32- or 64-byte Ed25519 key") }
guard let zipData = try? Data(contentsOf: URL(fileURLWithPath: zipPath)) else {
    fail("can't read \(zipPath)")
}

// Both formats start with the 32-byte seed; CryptoKit derives the public half.
let privateKey = try Curve25519.Signing.PrivateKey(rawRepresentation: keyData.prefix(32))
let publicKey = privateKey.publicKey.rawRepresentation
if keyData.count == 64, keyData.suffix(32) != publicKey {
    fail("the 64-byte key's public half doesn't belong to its seed")
}

let infoURL = URL(fileURLWithPath: appPath).appendingPathComponent("Contents/Info.plist")
guard let info = NSDictionary(contentsOf: infoURL),
      let pinned = info["SUPublicEDKey"] as? String,
      let pinnedKey = Data(base64Encoded: pinned)
else { fail("no SUPublicEDKey in \(infoURL.path)") }
guard pinnedKey == publicKey else {
    fail("signing key doesn't match the app's SUPublicEDKey (\(pinned)); "
        + "installed copies would reject this update")
}
if let shipped = info["CFBundleShortVersionString"] as? String, shipped != version {
    fail("app version \(shipped) != appcast version \(version)")
}
if let shipped = info["CFBundleVersion"] as? String, shipped != build {
    fail("app build \(shipped) != appcast build \(build)")
}

let signature = try privateKey.signature(for: zipData)
guard privateKey.publicKey.isValidSignature(signature, for: zipData) else {
    fail("signature doesn't verify")
}

func xml(_ text: String) -> String {
    text.replacingOccurrences(of: "&", with: "&amp;")
        .replacingOccurrences(of: "<", with: "&lt;")
        .replacingOccurrences(of: ">", with: "&gt;")
        .replacingOccurrences(of: "\"", with: "&quot;")
        .replacingOccurrences(of: "'", with: "&apos;")
}

let title = xml("Pigeon \(version)")
let notes = xml("Pigeon \(version) — see https://github.com/ahpxex/pigeon/releases/tag/v\(version)")

let appcast = """
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" xmlns:dc="http://purl.org/dc/elements/1.1/">
  <channel>
    <title>Pigeon</title>
    <link>https://github.com/ahpxex/pigeon</link>
    <description>Most recent changes</description>
    <language>en</language>
    <item>
      <title>\(title)</title>
      <sparkle:version>\(xml(build))</sparkle:version>
      <sparkle:shortVersionString>\(xml(version))</sparkle:shortVersionString>
      <description>\(notes)</description>
      <enclosure
        url="\(xml(downloadURL))"
        sparkle:edSignature="\(signature.base64EncodedString())"
        length="\(zipData.count)"
        type="application/octet-stream" />
    </item>
  </channel>
</rss>
"""

// The result must be well-formed XML, or Sparkle ignores the feed.
do {
    _ = try XMLDocument(xmlString: appcast)
} catch {
    fail("generated appcast isn't well-formed XML: \(error)")
}
try appcast.write(toFile: "appcast.xml", atomically: true, encoding: .utf8)
print("appcast.xml written: version \(version), \(zipData.count) bytes, key matches SUPublicEDKey")
