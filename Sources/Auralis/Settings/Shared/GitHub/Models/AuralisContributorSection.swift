struct AuralisContributorSection: Decodable, Equatable {
    var title: String
    var shuffled: Bool
    var contributors: [AuralisContributor]
}
