public struct VisualTrial: Equatable, Codable, Sendable {
    public var steadySampling: Bool
    public var keepUnreadAddressLocally: Bool
    public var saveEveryWindow: Bool

    public init(
        steadySampling: Bool = false,
        keepUnreadAddressLocally: Bool = false,
        saveEveryWindow: Bool = false
    ) {
        self.steadySampling = steadySampling
        self.keepUnreadAddressLocally = keepUnreadAddressLocally
        self.saveEveryWindow = saveEveryWindow
    }

    public static let off = VisualTrial()

    package var keepsEvidenceOfUnmarkedPictures: Bool {
        steadySampling || keepUnreadAddressLocally
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        steadySampling = Self.isOn(container, .steadySampling)
        keepUnreadAddressLocally = Self.isOn(container, .keepUnreadAddressLocally)
        saveEveryWindow = Self.isOn(container, .saveEveryWindow)
    }

    private static func isOn(_ container: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys)
        -> Bool
    {
        (try? container.decodeIfPresent(Bool.self, forKey: key)) == true
    }

    private enum CodingKeys: String, CodingKey {
        case steadySampling, keepUnreadAddressLocally, saveEveryWindow
    }
}
