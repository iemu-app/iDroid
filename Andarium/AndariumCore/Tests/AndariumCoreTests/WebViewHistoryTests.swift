// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import AndariumCore

// A web view's back-forward list, as the guest's copyBackForwardList gives it.
struct WebViewHistoryTests {
    private func page(_ number: Int) -> WebHistoryEntry {
        WebHistoryEntry(url: "https://example.org/\(number)", title: "Page \(number)")
    }

    @Test func theListKeepsThePagesNearestTheCurrentOne() {
        let limit = WebHistoryEntry.limit
        let back = (0..<(limit + 5)).map(page)
        let forward = (100..<(100 + limit + 5)).map(page)
        let list = WebHistoryEntry.list(back: back, current: page(99), forward: forward)
        #expect(list.entries.count == 2 * limit + 1)
        #expect(list.index == limit)
        #expect(list.entries[list.index] == page(99))
        #expect(list.entries.first == page(5))
        #expect(list.entries.last == page(100 + limit - 1))
        // No page yet: no list.
        #expect(WebHistoryEntry.list(back: [], current: nil, forward: []).index == -1)
        let one = WebHistoryEntry.list(back: [], current: page(1), forward: [])
        #expect(one.entries == [page(1)])
        #expect(one.index == 0)
    }

    @Test func theStateCarriesTheListBothWays() throws {
        let state = WebViewState(id: 65536, url: "https://example.org/1", title: "Page 1", progress: 100,
                                 canGoBack: true, canGoForward: false, loading: false,
                                 history: [page(0), page(1)], index: 1)
        let (header, body) = WebViewMessage.state(state).encoded()
        #expect(header["index"] as? Int == 1)
        let json = try JSONSerialization.data(withJSONObject: header)
        #expect(try HostServicesMessage.decode(header: json, body: body) == .webView(.state(state)))
        // An index outside the list names no page.
        var wrong = header
        wrong["index"] = 2
        let decoded = try HostServicesMessage.decode(header: JSONSerialization.data(withJSONObject: wrong), body: body)
        guard case let .webView(.state(read)) = decoded else { Issue.record("not a state"); return }
        #expect(read.index == -1)
        #expect(read.history == state.history)
    }
}
