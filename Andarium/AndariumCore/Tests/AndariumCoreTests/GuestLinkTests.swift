// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import AndariumCore

// Android's sms:, mms:, tel: and mailto: links, with their intents' extras, as
// the device's Messages, Phone and Mail take them.
struct GuestLinkTests {
    private func url(_ link: GuestLink) -> String? { link.deviceURL()?.absoluteString }

    @Test func aTextMessageNamesItsNumberAndBody() {
        #expect(url(.init(url: "smsto:+15551234", body: "Hi there")) == "sms:+15551234&body=Hi%20there")
        #expect(url(.init(url: "sms:+1 555 1234")) == "sms:+15551234")
        #expect(url(.init(url: "SMS:5551234?body=From%20the%20URI")) == "sms:5551234&body=From%20the%20URI")
        #expect(url(.init(url: "sms:5551234?body=uri", body: "extra")) == "sms:5551234&body=extra")
        #expect(url(.init(url: "mms:5551234", body: "a&b=c+d#e,f\n你好"))
            == "sms:5551234&body=a%26b%3Dc%2Bd%23e%2Cf%0A%E4%BD%A0%E5%A5%BD")
        #expect(url(.init(url: "mmsto://5551234")) == "sms:5551234")
        #expect(url(.init(url: "smsto:", body: "Only a body")) == "sms:&body=Only%20a%20body")
        #expect(url(.init(url: "sms:")) == "sms:")
    }

    @Test func aTextMessageToSeveralUsesTheAddressesForm() {
        #expect(url(.init(url: "smsto:5551234;5555678,%2B4420", body: "Hi"))
            == "sms:/open?addresses=5551234,5555678,+4420&body=Hi")
        #expect(url(.init(url: "sms:a@example.org,5551234"))
            == "sms:/open?addresses=a@example.org,5551234")
    }

    @Test func aCallKeepsItsNumber() {
        #expect(url(.init(url: "tel:+1-408-555-5555")) == "tel:+1-408-555-5555")
        #expect(url(.init(url: "tel:+1 (408) 555 5555")) == "tel:+1(408)5555555")
        #expect(url(.init(url: "tel:*123%23")) == "tel:*123%23")
        #expect(url(.init(url: "tel:*123#")) == "tel:*123%23")
        #expect(url(.init(url: "tel://5551234")) == "tel:5551234")
        #expect(url(.init(url: "tel:")) == nil)
        #expect(url(.init(url: "tel: ")) == nil)
    }

    @Test func anEmailTakesItsFieldsFromTheURIAndTheExtras() {
        #expect(url(.init(url: "mailto:a@example.org")) == "mailto:a@example.org")
        #expect(url(.init(url: "mailto:a@example.org?subject=Hello%20World&body=Line%201%0ALine%202"))
            == "mailto:a@example.org?subject=Hello%20World&body=Line%201%0ALine%202")
        #expect(url(.init(url: "mailto:", body: "Body", subject: "主旨", to: ["a@example.org", "b@example.org"],
                          cc: ["c@example.org"], bcc: ["d@example.org", "e@example.org"]))
            == "mailto:a@example.org,b@example.org?cc=c@example.org&bcc=d@example.org,e@example.org"
            + "&subject=%E4%B8%BB%E6%97%A8&body=Body")
        #expect(url(.init(url: "mailto:a@example.org?cc=c@example.org&to=b@example.org&subject=uri",
                          subject: "extra", to: ["x@example.org"], cc: ["d@example.org"]))
            == "mailto:a@example.org,b@example.org,x@example.org?cc=c@example.org,d@example.org&subject=extra")
        #expect(url(.init(url: "mailto:?subject=a+b%26c")) == "mailto:?subject=a%2Bb%26c")
        #expect(url(.init(url: "mailto:")) == "mailto:")
        #expect(url(.init(url: "MailTo:a%40example.org?in-reply-to=x")) == "mailto:a@example.org")
    }

    @Test func anotherSchemeIsNotALink() {
        #expect(url(.init(url: "https://example.org/")) == nil)
        #expect(url(.init(url: "geo:0,0")) == nil)
        #expect(url(.init(url: "no scheme")) == nil)
    }
}
