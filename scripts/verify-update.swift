import Foundation
import CryptoKit

func require(_ condition: Bool, _ reason: String) {
    if !condition {
        FileHandle.standardError.write(Data((reason + "\n").utf8))
        exit(1)
    }
}

let args = CommandLine.arguments
require(args.count == 6, "Usage: verify-update.swift publicKey feed archive downloadURL bundleID")
let key = try Curve25519.Signing.PublicKey(rawRepresentation: Data(base64Encoded: args[1]) ?? Data())
let feed = try Data(contentsOf: URL(fileURLWithPath: args[2]))
guard let marker = feed.range(of: Data("<!-- sparkle-signatures:".utf8), options: .backwards) else {
    require(false, "Missing feed signature")
    exit(1)
}
let signed = feed.prefix(upTo: marker.lowerBound)
let footer = String(decoding: feed[marker.lowerBound...], as: UTF8.self)
let signature = footer.components(separatedBy: "edSignature: ").last?.components(separatedBy: "\n").first ?? ""
require(key.isValidSignature(Data(base64Encoded: signature) ?? Data(), for: signed), "Invalid feed signature")
let xml = try XMLDocument(data: signed)
let identifiers = try xml.nodes(forXPath: "/rss/channel/*[local-name()='bundleIdentifier']")
require(identifiers.first?.stringValue == args[5], "Unexpected bundle ID")
let entries = try xml.nodes(forXPath: "/rss/channel/item/enclosure")
guard entries.count == 1, let entry = entries.first as? XMLElement,
      let encoded = entry.attribute(forName: "sparkle:edSignature")?.stringValue else {
    require(false, "Expected one signed update")
    exit(1)
}
require(entry.attribute(forName: "url")?.stringValue == args[4], "Unexpected download URL")
let archive = try Data(contentsOf: URL(fileURLWithPath: args[3]))
require(key.isValidSignature(Data(base64Encoded: encoded) ?? Data(), for: archive), "Invalid archive signature")
