import Foundation

/// One headphone correction published in AutoEq's public results index.
struct AutoEqHeadphone: Identifiable, Equatable, Hashable {
    let name: String
    let source: String
    /// Folder under results, as the index writes it (without the leading `./`).
    let path: String

    var id: String { path }
}

/// Online AutoEq catalogue: cached index, search, and downloading a headphone's GraphicEQ line.
enum AutoEqHeadphoneCatalog {

    static let resultsBase = "https://raw.githubusercontent.com/jaakkopasanen/AutoEq/master/results/"
    static let indexMaxAge: TimeInterval = 30 * 24 * 3600

    private static let queue = DispatchQueue(label: "auralis.autoeq.catalog", qos: .utility)

    // MARK: Index parsing and search

    static func parseIndex(_ markdown: String) -> [AutoEqHeadphone] {
        var found: [AutoEqHeadphone] = []
        for rawLine in markdown.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let line = String(rawLine)
            guard line.hasPrefix("- ["),
                  let link = line.range(of: "](./", options: .backwards),
                  let by = line.range(of: ") by ", options: .backwards),
                  by.lowerBound > link.upperBound else { continue }
            let nameStart = line.index(line.startIndex, offsetBy: 3)
            let name = String(line[nameStart..<link.lowerBound])
            let path = String(line[link.upperBound..<by.lowerBound])
            let source = String(line[by.upperBound...])
            if !name.isEmpty, !path.isEmpty {
                found.append(AutoEqHeadphone(name: name, source: source, path: path))
            }
        }
        return found
    }

    static func search(_ all: [AutoEqHeadphone], query: String) -> [AutoEqHeadphone] {
        let words = query.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !words.isEmpty else { return all }
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        return all.filter { headphone in
            let haystack = headphone.name + " " + headphone.source
            return words.allSatisfy { haystack.range(of: $0, options: options) != nil }
        }
    }

    // MARK: URLs

    static func graphicEQURL(for path: String) -> URL? {
        let folder = path.removingPercentEncoding ?? path
        let folderName = folder.split(separator: "/").last.map(String.init) ?? folder
        guard !folderName.isEmpty else { return nil }
        let file = folder + "/" + folderName + " GraphicEQ.txt"
        guard let encoded = file.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else {
            return nil
        }
        return URL(string: resultsBase + encoded)
    }

    // MARK: Loading

    private static var cacheDirectory: URL? {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return nil
        }
        return caches.appendingPathComponent("Auralis", isDirectory: true)
            .appendingPathComponent("AutoEq", isDirectory: true)
    }

    private static var cacheFile: URL? {
        cacheDirectory?.appendingPathComponent("INDEX.md")
    }

    private static func cachedIndexText() -> String? {
        guard let url = cacheFile else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    private static func cacheIsFresh() -> Bool {
        guard let url = cacheFile,
              let values = try? url.resourceValues(forKeys: [.contentModificationDateKey]),
              let modified = values.contentModificationDate else { return false }
        return Date().timeIntervalSince(modified) < indexMaxAge
    }

    private static func saveIndex(_ text: String) {
        guard let directory = cacheDirectory, let file = cacheFile else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? text.write(to: file, atomically: true, encoding: .utf8)
    }

    /// Loads the index (cache first unless forced) and returns the parsed headphones on the main queue.
    static func loadIndex(forceRefresh: Bool, completion: @escaping ([AutoEqHeadphone]?, String?) -> Void) {
        queue.async {
            if !forceRefresh, cacheIsFresh(), let cached = cachedIndexText() {
                let parsed = parseIndex(cached)
                if !parsed.isEmpty {
                    DispatchQueue.main.async { completion(parsed, nil) }
                    return
                }
            }
            guard let url = URL(string: resultsBase + "INDEX.md") else {
                DispatchQueue.main.async { completion(nil, "invalid URL") }
                return
            }
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
            request.httpMethod = "GET"
            URLSession.shared.dataTask(with: request) { data, response, error in
                queue.async {
                    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                    if error == nil, status == 200, let data,
                       let text = String(data: data, encoding: .utf8) {
                        let parsed = parseIndex(text)
                        if !parsed.isEmpty {
                            saveIndex(text)
                            DispatchQueue.main.async { completion(parsed, nil) }
                            return
                        }
                    }
                    if let cached = cachedIndexText() {
                        let parsed = parseIndex(cached)
                        if !parsed.isEmpty {
                            let why = error?.localizedDescription ?? "HTTP \(status)"
                            DispatchQueue.main.async { completion(parsed, why) }
                            return
                        }
                    }
                    let why = error?.localizedDescription ?? "HTTP \(status)"
                    DispatchQueue.main.async { completion(nil, why) }
                }
            }.resume()
        }
    }

    /// Downloads a headphone's GraphicEQ text and validates it with the same parser the chain uses.
    static func loadGraphicEQ(for headphone: AutoEqHeadphone, completion: @escaping (String?, String?) -> Void) {
        guard let url = graphicEQURL(for: headphone.path) else {
            completion(nil, "invalid URL")
            return
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.httpMethod = "GET"
        URLSession.shared.dataTask(with: request) { data, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            var text: String?
            if error == nil, status == 200, let data {
                text = String(data: data, encoding: .utf8)
            }
            if let text, AudioDSPGraphicEQCurve.parse(text) != nil {
                DispatchQueue.main.async { completion(text, nil) }
            } else {
                let why = error?.localizedDescription ?? "HTTP \(status)"
                DispatchQueue.main.async { completion(nil, why) }
            }
        }.resume()
    }
}
