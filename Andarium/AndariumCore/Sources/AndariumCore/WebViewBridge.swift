// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// The objects an Android application gives a page's scripts
/// (`addJavascriptInterface`), in the device's web view. A script at the
/// start of each document makes, for each object, one with the same methods;
/// a call goes out as a `prompt` this marks, which blocks the script as an
/// Android Java bridge call does, and the device answers it with what the
/// application's method returned.
public enum WebViewBridge {
    /// The prompt text of a call; never one a page asks a person.
    public static let prompt = "\u{1}app.iemu.idroid.webview.bridge"

    /// The script that makes the objects.
    public static func script(interfaces: [String: [String]]) -> String {
        let definitions = (try? JSONSerialization.data(
            withJSONObject: interfaces, options: [.sortedKeys])).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        let marker = (try? JSONSerialization.data(withJSONObject: prompt, options: [.fragmentsAllowed]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "\"\""
        return """
        (function () {
          var definitions = \(definitions);
          Object.keys(definitions).forEach(function (name) {
            var target = {};
            definitions[name].forEach(function (method) {
              target[method] = function () {
                var call = {o: name, m: method, a: Array.prototype.slice.call(arguments)};
                var answer = window.prompt(\(marker), JSON.stringify(call));
                if (answer === null || answer === undefined) return undefined;
                var parsed = JSON.parse(answer);
                return Object.prototype.hasOwnProperty.call(parsed, "v") ? parsed.v : undefined;
              };
            });
            window[name] = target;
          });
        })();
        """
    }

    /// A call the page made: the object, the method and the arguments as a JSON array.
    public struct Call: Equatable, Sendable {
        public var object: String
        public var method: String
        public var arguments: String
    }

    /// The call a bridge prompt's text holds.
    public static func call(_ text: String) -> Call? {
        guard let fields = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any],
              let object = fields["o"] as? String, let method = fields["m"] as? String
        else { return nil }
        let arguments = fields["a"] as? [Any] ?? []
        guard let data = try? JSONSerialization.data(withJSONObject: arguments, options: [.fragmentsAllowed]),
              let encoded = String(data: data, encoding: .utf8)
        else { return nil }
        return Call(object: object, method: method, arguments: encoded)
    }

    /// The prompt's answer for a method's result, JSON or nil for `undefined`.
    public static func answer(_ result: String?) -> String {
        guard let result, !result.isEmpty else { return "{}" }
        return "{\"v\":\(result)}"
    }
}
