import Foundation
import Security

public protocol CodeSignatureReading: Sendable {
    /// 返回 `.app` 的代码签名 Team ID；未签名、ad-hoc 签名或读取失败时返回 nil。
    func teamIdentifier(at appURL: URL) -> String?
}

public struct SecurityCodeSignatureReader: CodeSignatureReading {
    public init() {}

    public func teamIdentifier(at appURL: URL) -> String? {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(appURL as CFURL, [], &staticCode) == errSecSuccess,
              let staticCode else {
            return nil
        }

        var information: CFDictionary?
        guard SecCodeCopySigningInformation(
            staticCode,
            SecCSFlags(rawValue: kSecCSSigningInformation),
            &information
        ) == errSecSuccess,
              let dictionary = information as? [String: Any] else {
            return nil
        }

        return dictionary[kSecCodeInfoTeamIdentifier as String] as? String
    }
}
