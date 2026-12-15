import CoreGraphics
import Foundation
import Testing
@testable import Browsing

@Suite struct PreviewLinksTests {
    private func url(_ text: String) -> URL { URL(string: text)! }

    @Test func thisMacsServersOpenInThePanel() {
        for link in ["http://localhost:3000/", "http://127.0.0.1:8080/x", "https://localhost/", "http://[::1]:5173/",
                     "http://0.0.0.0:4000", "http://app.localhost:3000/login"] {
            #expect(PreviewLinks.opensInPanel(url(link)), "\(link)")
        }
    }

    @Test func theWebOpensInTheBrowser() {
        for link in ["https://github.com/a/b", "http://example.com:3000", "mailto:a@b.c", "file:///etc/hosts", "ftp://localhost/"] {
            #expect(!PreviewLinks.opensInPanel(url(link)), "\(link)")
        }
    }

    @Test func theProjectsHostOpensAtAPortOfItsOwn() {
        let hosts = ["deploy@build.local:2222"]
        #expect(PreviewLinks.opensInPanel(url("http://build.local:3000/"), projectHosts: hosts))
        #expect(!PreviewLinks.opensInPanel(url("http://build.local/"), projectHosts: hosts))
        #expect(!PreviewLinks.opensInPanel(url("http://other.local:3000/"), projectHosts: hosts))
    }

    @Test func theSiteShownKeepsItsLinksInThePanel() {
        let shown = url("https://staging.example.com/dashboard")
        #expect(PreviewLinks.opensInPanel(url("https://staging.example.com/settings"), shown: shown))
        #expect(PreviewLinks.opensInPanel(url("https://staging.example.com:443/x"), shown: shown))
        #expect(!PreviewLinks.opensInPanel(url("http://staging.example.com/x"), shown: shown))
        #expect(!PreviewLinks.opensInPanel(url("https://example.com/x"), shown: shown))
    }

    @Test func sshDestinationsNameTheirMachine() {
        #expect(PreviewLinks.hostName("deploy@build.local:2222") == "build.local")
        #expect(PreviewLinks.hostName("Build.Local") == "build.local")
        #expect(PreviewLinks.hostName("me@[fe80::1]:22") == "fe80::1")
    }

    @Test func typedAddressesAreWebOnly() {
        #expect(PreviewLinks.address("localhost:3000")?.absoluteString == "http://localhost:3000")
        #expect(PreviewLinks.address("example.com")?.absoluteString == "https://example.com")
        #expect(PreviewLinks.address(" https://a.b/c ")?.absoluteString == "https://a.b/c")
        #expect(PreviewLinks.address("about:blank") != nil)
        #expect(PreviewLinks.address("file:///etc/passwd") == nil)
        #expect(PreviewLinks.address("javascript:alert(1)") == nil)
        #expect(PreviewLinks.address("data:text/html,hi") == nil)
        #expect(PreviewLinks.address("") == nil)
    }

    @Test func thePageGoesNowhereButTheWeb() {
        #expect(PreviewLinks.allowsNavigation(to: url("https://a.b/"), mainFrame: true))
        #expect(PreviewLinks.allowsNavigation(to: url("about:blank"), mainFrame: true))
        #expect(!PreviewLinks.allowsNavigation(to: url("file:///Users/"), mainFrame: true))
        #expect(!PreviewLinks.allowsNavigation(to: url("file:///Users/"), mainFrame: false))
        #expect(!PreviewLinks.allowsNavigation(to: url("data:text/html,x"), mainFrame: true))
        #expect(PreviewLinks.allowsNavigation(to: url("data:text/html,x"), mainFrame: false))
    }

    @Test func theTunnelsHostIsShownAsLocalhost() {
        let loaded = PreviewLinks.loaded(url("http://localhost:3000/a?b=1"), throughTunnel: true)
        #expect(loaded.absoluteString == "http://project.localhost:3000/a?b=1")
        #expect(PreviewLinks.shown(loaded).absoluteString == "http://localhost:3000/a?b=1")
        #expect(PreviewLinks.loaded(url("http://localhost:3000/"), throughTunnel: false).absoluteString == "http://localhost:3000/")
        #expect(PreviewLinks.shown(url("https://a.b/")).absoluteString == "https://a.b/")
    }
}

@Suite struct ElementPickTests {
    @Test func aPickComesFromThePickersMessage() throws {
        let message: [String: Any] = [
            "type": "pick", "selector": "form#login > button.primary", "tag": "BUTTON", "text": "  Sign\n   in ",
            "html": "<button class=\"primary\">\n  Sign in\n</button>", "rect": ["x": 40.0, "y": 200.5, "width": 120.4, "height": 32.0],
        ]
        let pick = try #require(ElementPick(message: message))
        #expect(pick.tag == "button")
        #expect(pick.text == "Sign in")
        #expect(pick.html == "<button class=\"primary\"> Sign in </button>")
        #expect(pick.rect == CGRect(x: 40, y: 200.5, width: 120.4, height: 32))
        #expect(ElementPick(message: ["selector": ""]) == nil)
        #expect(ElementPick(message: "nonsense") == nil)
    }

    @Test func itIsQuotedCompactly() {
        let pick = ElementPick(selector: "#save", tag: "button", text: "Save", html: "<button id=\"save\">Save</button>",
                               rect: CGRect(x: 0, y: 0, width: 80, height: 30))
        #expect(pick.quote(page: URL(string: "http://localhost:3000/settings")) == """
        > Element <button> 80×30 on http://localhost:3000/settings
        > Selector: `#save`
        > Text: “Save”
        > HTML: `<button id="save">Save</button>`
        """)
        let bare = ElementPick(selector: "div > span", tag: "span", text: "", html: "", rect: .zero)
        #expect(bare.quote(page: nil) == "> Element <span>\n> Selector: `div > span`")
    }

    @Test func longTextAndHTMLAreCut() {
        let pick = ElementPick(selector: "p", tag: "p", text: String(repeating: "a ", count: 500), html: String(repeating: "<i>x</i>", count: 400), rect: .zero)
        #expect(pick.text.count == ElementPick.textLimit + 1)
        #expect(pick.text.hasSuffix("…"))
        #expect(pick.html.count == ElementPick.htmlLimit + 1)
    }

    @Test func backticksDontBreakTheQuote() {
        let pick = ElementPick(selector: "a[title=\"`x`\"]", tag: "a", text: "", html: "<a title=\"`x`\"></a>", rect: .zero)
        let quote = pick.quote(page: nil)
        #expect(quote.contains("Selector: `a[title=\"\\`x\\`\"]`"))
        #expect(quote.contains("HTML: `<a title=\"'x'\"></a>`"))
    }

    @Test func itGoesUnderWhatIsTyped() {
        #expect(ElementPick.insert("> q", into: "") == "> q\n")
        #expect(ElementPick.insert("> q", into: "make this blue  \n") == "make this blue\n\n> q\n")
    }
}
