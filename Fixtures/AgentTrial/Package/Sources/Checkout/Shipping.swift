public enum Shipping {
    /// Standard shipping: free from 3,000, otherwise 500. Express shipping adds 700 to the standard fee.
    public static func fee(subtotal: Int, express: Bool) -> Int {
        let standard = subtotal >= 3_000 ? 0 : 500
        if express {
            return standard + 700
        }
        return standard
    }
}
