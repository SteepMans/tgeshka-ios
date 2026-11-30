import Foundation

// Default gateway address and its CDN entry (HTTP transport, used when the WebSocket does not open). The public
// repository keeps both empty: CI writes the real values from the TGESHKA_GATEWAY_URL and TGESHKA_CDN_URL secrets
// before building, and users can always set the gateway address in Settings or with a tgeshka://gateway link.
enum TGeshkaBuildDefaults {
    static let gatewayUrl = ""
    static let cdnUrl = ""
}
