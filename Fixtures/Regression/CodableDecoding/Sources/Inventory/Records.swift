/// Two records with the same hand-written decoding, of a payload such as {"stock":12,"reserved":3,"count":1}.
/// The tests check only that a `Draft` decodes, and check each value of an `Item`.
public struct Draft: Decodable {
    public let stock: Int?
    public let reserved: Int?
    public let count: Int?

    enum CodingKeys: String, CodingKey { case stock, reserved, count }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        stock = try c.decodeIfPresent(Int.self, forKey: .stock)
        reserved = try c.decodeIfPresent(Int.self, forKey: .reserved)
        count = try c.decode(Int.self, forKey: .count)
    }
}

public struct Item: Decodable {
    public let stock: Int?
    public let reserved: Int?
    public let count: Int?

    enum CodingKeys: String, CodingKey { case stock, reserved, count }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        stock = try c.decodeIfPresent(Int.self, forKey: .stock)
        reserved = try c.decodeIfPresent(Int.self, forKey: .reserved)
        count = try c.decode(Int.self, forKey: .count)
    }
}
