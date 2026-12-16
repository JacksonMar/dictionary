import CryptoKit
import Foundation
import VocabCore

/// SHA-256 для PKCE (SYNC_PLAN §5). Спільний з iOS.
struct CryptoSHA256Hasher: SHA256Hashing {
    func sha256(_ data: Data) -> Data {
        Data(SHA256.hash(data: data))
    }
}
