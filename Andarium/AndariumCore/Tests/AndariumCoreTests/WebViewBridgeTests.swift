// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import JavaScriptCore
import Testing

@testable import AndariumCore

/// The objects an Android application gives a page: the script makes them,
/// a call reaches the device as a marked prompt, and the device's answer is
/// what the call returns.
struct WebViewBridgeTests {
    /// A page whose `prompt` records each call and answers with `reply`.
    private func page(_ interfaces: [String: [String]], reply: @escaping (String, String) -> String?)
        -> JSContext {
        let context = JSContext()!
        context.evaluateScript("var window = this;")
        let prompt: @convention(block) (String, String) -> Any = { text, value in
            reply(text, value) ?? NSNull()
        }
        context.setObject(prompt, forKeyedSubscript: "prompt" as NSString)
        context.evaluateScript(WebViewBridge.script(interfaces: interfaces))
        return context
    }

    @Test func aCallReachesTheDeviceAndReturnsItsAnswer() throws {
        var calls: [WebViewBridge.Call] = []
        let context = page(["Android": ["greet", "nothing"]]) { text, value in
            #expect(text == WebViewBridge.prompt)
            guard let call = WebViewBridge.call(value) else { return nil }
            calls.append(call)
            return call.method == "greet" ? WebViewBridge.answer("\"hi \\\"there\\\"\"") : WebViewBridge.answer(nil)
        }
        #expect(context.evaluateScript("Android.greet('x', 2, true, null)").toString() == "hi \"there\"")
        #expect(context.evaluateScript("typeof Android.nothing()").toString() == "undefined")
        #expect(calls == [
            .init(object: "Android", method: "greet", arguments: "[\"x\",2,true,null]"),
            .init(object: "Android", method: "nothing", arguments: "[]"),
        ])
    }

    @Test func numbersAndObjectsComeBackAsJSON() {
        let context = page(["A": ["n", "o"]]) { _, value in
            WebViewBridge.call(value)?.method == "n" ? WebViewBridge.answer("42") : WebViewBridge.answer("{\"k\":[1]}")
        }
        #expect(context.evaluateScript("A.n() + 1").toInt32() == 43)
        #expect(context.evaluateScript("A.o().k[0]").toInt32() == 1)
    }

    @Test func aRefusedCallIsUndefined() {
        let context = page(["A": ["m"]]) { _, _ in nil }
        #expect(context.evaluateScript("typeof A.m()").toString() == "undefined")
    }

    @Test func onlyTheNamedObjectsAndMethodsExist() {
        let context = page(["A": ["m"]]) { _, _ in WebViewBridge.answer(nil) }
        #expect(context.evaluateScript("typeof A.getClass").toString() == "undefined")
        #expect(context.evaluateScript("typeof B").toString() == "undefined")
    }

    @Test func aPromptThatIsNotACallIsRefused() {
        #expect(WebViewBridge.call("not json") == nil)
        #expect(WebViewBridge.call("{\"o\":1}") == nil)
    }
}
