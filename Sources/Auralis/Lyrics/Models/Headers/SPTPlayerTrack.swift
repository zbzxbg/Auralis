import Foundation

@objc protocol SPTPlayerTrack {
    func setMetadata(_ metadata: [String:String])
    func metadata() -> [String:String]
    func trackTitle() -> String
    func artistName() -> String
    func URI() -> SPTURL
}
