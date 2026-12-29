import CryptoKit
import Foundation
import HeyDiveCore

private func manifest(_ json: String, key: Curve25519.Signing.PrivateKey) -> Data {
    let payload = Data(json.utf8)
    return try! JSONSerialization.data(withJSONObject: [
        "payload": payload.base64EncodedString(),
        "signature": try! key.signature(for: payload).base64EncodedString()
    ])
}

func runUpdaterTests(_ expect: (Bool, String) -> Void) {
    let key = Curve25519.Signing.PrivateKey()
    let publicKey = key.publicKey.rawRepresentation.base64EncodedString()
    func json(version: String = "1.2.10", name: String = "HeyDive.zip") -> String {
        let file = #"{"name":"\#(name)","sha256":"ab","size":3}"#
        return #"{"version":"\#(version)","files":{"macos-arm64":\#(file),"macos-x86_64":\#(file)}}"#
    }

    let good = AppUpdater.verifyManifest(manifest(json(), key: key), publicKey: publicKey)
    expect(good?.version == "1.2.10" && good?.size == 3, "a correctly signed manifest must be accepted")
    expect(AppUpdater.verifyManifest(manifest(json(), key: .init()), publicKey: publicKey) == nil, "another key must be rejected")
    expect(AppUpdater.verifyManifest(manifest(json(), key: key), publicKey: "") == nil, "no key must mean no updates")
    expect(AppUpdater.verifyManifest(manifest(json(version: "1.2"), key: key), publicKey: publicKey) == nil, "a malformed version must be rejected")
    expect(AppUpdater.verifyManifest(manifest(json(name: "../x.zip"), key: key), publicKey: publicKey) == nil, "a package name must not contain a path")
    var tampered = try! JSONSerialization.jsonObject(with: manifest(json(), key: key)) as! [String: String]
    tampered["payload"] = Data(json(version: "9.9.9").utf8).base64EncodedString()
    expect(AppUpdater.verifyManifest(try! JSONSerialization.data(withJSONObject: tampered), publicKey: publicKey) == nil, "a changed payload must be rejected")

    expect(AppUpdater.isNewer("0.10.0", than: "0.9.9"), "versions must compare as numbers")
    expect(!AppUpdater.isNewer("0.4.2", than: "0.4.2") && !AppUpdater.isNewer("0.4.1", than: "0.4.2"), "the same or an older version is not an update")
    expect(!AppUpdater.canReplace(URL(fileURLWithPath: "/private/var/folders/x/AppTranslocation/y/d/HeyDive.app")), "a translocated copy cannot be replaced")
}
