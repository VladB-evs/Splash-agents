import Foundation

/// Web search and page reading for the agents, with no API key. The search follows the MIT licensed
/// duckduckgo-mcp-server: it sends the form of DuckDuckGo's HTML page and reads what comes back.
enum Web {
    struct Result: Equatable {
        let title: String
        let url: String
        var snippet: String
    }

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ text: String) { errorDescription = text }
    }

    /// Bytes read of a page.
    static let pageLimit = 2_000_000
    /// Characters of a page that reach the model.
    static let textLimit = 20_000
    private static let userAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"

    static func search(_ query: String) async throws -> String {
        var request = URLRequest(url: URL(string: "https://html.duckduckgo.com/html/")!, timeoutInterval: 20)
        request.httpMethod = "POST"
        var form = URLComponents()
        form.queryItems = [URLQueryItem(name: "q", value: query), URLQueryItem(name: "b", value: "")]
        // A "+" in a form means a space.
        request.httpBody = Data((form.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B").utf8)
        // Without these DuckDuckGo tends to answer with a challenge.
        let headers = ["Content-Type": "application/x-www-form-urlencoded", "Origin": "https://html.duckduckgo.com",
                       "Referer": "https://html.duckduckgo.com/", "Sec-Fetch-Dest": "document",
                       "Sec-Fetch-Mode": "navigate", "Sec-Fetch-Site": "same-origin", "Sec-Fetch-User": "?1"]
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        let (data, response) = try await load(request)
        guard response.statusCode == 200 else {
            throw Failure("DuckDuckGo blocked the search (HTTP \(response.statusCode)). Try again later.")
        }
        let found = results(String(decoding: data, as: UTF8.self))
        guard !found.isEmpty else { return "No results." }
        return found.prefix(8).enumerated()
            .map { "\($0.offset + 1). \($0.element.title)\n\($0.element.url)\n\($0.element.snippet)" }
            .joined(separator: "\n\n")
    }

    /// The results of DuckDuckGo's HTML page, without its adverts.
    static func results(_ html: String) -> [Result] {
        var found: [Result] = []
        var last: String?
        for match in html.matches(of: /(?s)<a[^>]*class="result__(a|snippet)"[^>]*href="([^"]*)"[^>]*>(.*?)<\/a>/) {
            var link = decoded(String(match.2))
            if link.hasPrefix("//") { link = "https:" + link }
            if let parts = URLComponents(string: link), parts.host == "duckduckgo.com" {
                if parts.path == "/y.js" { last = nil; continue }
                if let target = parts.queryItems?.first(where: { $0.name == "uddg" })?.value { link = target }
            }
            let body = text(String(match.3))
            if match.1 == "a" {
                found.append(Result(title: body, url: link, snippet: ""))
                last = link
            } else if last == link {
                found[found.count - 1].snippet = body
            }
        }
        return found
    }

    static func read(_ address: String) async throws -> String {
        guard let url = URL(string: address), allowed(url) else {
            throw Failure("Only public http and https pages can be read.")
        }
        let (data, response) = try await load(URLRequest(url: url, timeoutInterval: 20))
        guard response.statusCode == 200 else { throw Failure("The page answered HTTP \(response.statusCode).") }
        let type = response.mimeType ?? ""
        guard type.hasPrefix("text/") || type.hasSuffix("json") || type.hasSuffix("xml") else {
            throw Failure("This is not a text page (\(type)).")
        }
        let encoding = response.textEncodingName.map {
            String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringConvertIANACharSetNameToEncoding($0 as CFString)))
        } ?? .utf8
        let body = String(data: data, encoding: encoding) ?? String(decoding: data, as: UTF8.self)
        let readable = type.contains("html") ? text(body) : body
        guard readable.count > textLimit else { return readable }
        return readable.prefix(textLimit) + "\n[The rest of the page was cut.]"
    }

    /// The words of an HTML page, one block to a line.
    static func text(_ html: String) -> String {
        var text = html
        for pattern in [#"(?is)<!--.*?-->"#, #"(?is)<(script|style|noscript|svg|head|nav|footer)\b.*?</\1\s*>"#] {
            text = text.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        text = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        text = text.replacingOccurrences(of: #"(?i)</?(p|div|br|li|tr|h[1-6]|section|article|table|ul|ol|blockquote|pre)\b[^>]*>"#,
                                         with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: #"<[a-zA-Z/!][^>]*>"#, with: "", options: .regularExpression)
        return decoded(text).split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.joined(separator: "\n")
    }

    private static func decoded(_ text: String) -> String {
        let named = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " "]
        return text.replacing(/&(#[xX]?[0-9a-fA-F]+|[a-zA-Z]+);/) { match in
            let name = String(match.1)
            if let value = named[name] { return value }
            guard name.hasPrefix("#") else { return String(match.0) }
            let digits = name.dropFirst()
            let hex = digits.first == "x" || digits.first == "X"
            let code = UInt32(hex ? digits.dropFirst() : digits, radix: hex ? 16 : 10)
            return code.flatMap(Unicode.Scalar.init).map(String.init) ?? String(match.0)
        }
    }

    /// Only the public web: a page must not send the model to this Mac or the local network.
    static func allowed(_ url: URL) -> Bool {
        guard ["http", "https"].contains(url.scheme?.lowercased()), let host = url.host(), !host.isEmpty else { return false }
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &list) == 0 else { return false }
        defer { freeaddrinfo(list) }
        return sequence(first: list, next: { $0?.pointee.ai_next }).allSatisfy { entry in
            guard let info = entry?.pointee else { return true }
            var name = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(info.ai_addr, info.ai_addrlen, &name, socklen_t(name.count), nil, 0, NI_NUMERICHOST) == 0
            else { return false }
            return isPublic(String(decoding: name.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self))
        }
    }

    private static func isPublic(_ address: String) -> Bool {
        if address.contains(":") {
            // Only global unicast, 2000::/3: not loopback, link-local, private or mapped IPv4.
            return address.hasPrefix("2") || address.hasPrefix("3")
        }
        let parts = address.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        return switch (parts[0], parts[1]) {
        case (0, _), (10, _), (127, _), (169, 254), (192, 168), (172, 16...31), (100, 64...127), (224..., _): false
        default: true
        }
    }

    private static func load(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        var request = request
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        // No cookies or cache stay behind.
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let (bytes, response) = try await session.bytes(for: request, delegate: Redirects())
        guard let response = response as? HTTPURLResponse else { throw Failure("The server gave no answer.") }
        var data = Data()
        for try await byte in bytes {
            data.append(byte)
            if data.count >= pageLimit { break }
        }
        return (data, response)
    }

    /// Stops a redirect that leaves the public web.
    private final class Redirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? {
            request.url.map(Web.allowed) == true ? request : nil
        }
    }
}
