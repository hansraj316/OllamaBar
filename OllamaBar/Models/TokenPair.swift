struct TokenPair: Equatable {
    let prompt: Int
    let eval: Int
    var total: Int { prompt + eval }
}

extension TokenPair {
    static let zero = TokenPair(prompt: 0, eval: 0)

    static func + (lhs: TokenPair, rhs: TokenPair) -> TokenPair {
        TokenPair(prompt: lhs.prompt + rhs.prompt, eval: lhs.eval + rhs.eval)
    }
}
