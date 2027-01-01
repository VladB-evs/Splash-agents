import Foundation
import Testing
@testable import Splash

@Suite struct WebTests {
    @Test func searchResultsLeaveOutAdvertsAndUnwrapLinks() {
        let html = """
            <a rel="nofollow" class="result__a" href="https://duckduckgo.com/y.js?ad_domain=x.com">An advert</a>
            <a class="result__snippet" href="https://duckduckgo.com/y.js?ad_domain=x.com">Buy</a>
            <a rel="nofollow" class="result__a" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fswift.org%2F&amp;rut=1">Swift &amp; more</a>
            <a class="result__snippet" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fswift.org%2F&amp;rut=1">A <b>language</b></a>
            """
        #expect(Web.results(html) == [Web.Result(title: "Swift & more", url: "https://swift.org/", snippet: "A language")])
    }

    @Test func aPageBecomesItsText() {
        let html = "<head><title>t</title></head><body><script>x()</script><h1>Title</h1><p>One &#8364;\n<b>two</b></p></body>"
        #expect(Web.text(html) == "Title\nOne € two")
    }

    @Test func onlyThePublicWebIsRead() {
        for address in ["file:///etc/passwd", "http://localhost:8000/", "http://127.0.0.1/", "http://192.168.1.1/",
                        "http://10.0.0.1/", "http://[::1]/", "http://169.254.169.254/"] {
            #expect(!Web.allowed(URL(string: address)!), "\(address)")
        }
        #expect(Web.allowed(URL(string: "https://93.184.216.34/")!))
    }
}
