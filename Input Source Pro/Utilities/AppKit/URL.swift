import Foundation

extension URL {
    static let newtab = URL(string: "isp://newtab")!

    func bundleId() -> String {
        Bundle(url: self)?.bundleIdentifier ?? dataRepresentation.md5()
    }

}
