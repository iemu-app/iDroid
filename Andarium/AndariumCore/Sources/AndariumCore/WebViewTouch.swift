// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// A touch a program of the guest made (`input tap`, an accessibility
/// service's gesture, an application's own `dispatchTouchEvent`). The
/// person's touches reach the page on the device; one of these has no touch
/// there, so scripts in the page's isolated world do for it what WebKit does
/// for a finger: the events, the click and the focus, the scrolling and its
/// glide. The page sees events that are not trusted (`isTrusted`), and a
/// frame of another origin gets none.
public enum WebViewTouch {
    public enum Action: String, Sendable, CaseIterable {
        case down, move, up, cancel
        /// The touch stayed where it began for as long as a long press takes.
        case press
    }

    /// The pointer of these events, which no pointer of WebKit's has.
    static let pointer = 19_990_606

    /// Runs in the page's own world before a touch: scripts capture the
    /// pointer they hear of, and WebKit throws for one it does not know. The
    /// events go to the element the touch began on either way.
    public static let captureScript = """
    (function (pointer) {
      var proto = Element.prototype;
      if (proto.setPointerCapture.length === 2) return;
      ['setPointerCapture', 'releasePointerCapture'].forEach(function (name) {
        var original = proto[name];
        proto[name] = function (id, _) { if (id !== pointer) return original.call(this, id); };
      });
    })(\(pointer));
    """

    /// The call for one report of a touch at the point (`x`, `y`) of the view, in CSS pixels of the unzoomed
    /// page, at `time` milliseconds. A press answers what the touch began on (`WebViewPage.touchScript`).
    public static func call(_ action: Action, x: Double, y: Double, time: Double) -> String {
        let call = "window.__idroidPointer && window.__idroidPointer.\(action.rawValue)(\(x), \(y), \(time))"
        switch action {
        case .down: return script + call + "; null;"
        case .press: return call + "; window.__idroidTouch || null;"
        case .move, .up, .cancel: return call + "; null;"
        }
    }

    /// Defines `__idroidPointer` once in a document.
    static let script = """
    (function (pointer) {
      if (window.__idroidPointer) return;
      var SLOP = 8;             // CSS pixels a tap may move
      var GLIDE = 325;          // the time constant of the scrolling after a touch, in milliseconds
      var touch = null, glide = 0;

      // The deepest element at a point, through open shadow trees and frames of the page's origin.
      function at(x, y) {
        var root = document, view = window, left = 0, top = 0, found = null;
        for (;;) {
          var hit = root.elementFromPoint(x - left, y - top);
          if (!hit || hit === found) break;
          found = hit;
          if (hit.shadowRoot) { root = hit.shadowRoot; continue; }
          if (hit.tagName !== 'IFRAME' && hit.tagName !== 'FRAME') break;
          var inner = null;
          try { inner = hit.contentDocument; } catch (e) {}
          if (!inner || !inner.defaultView) break;
          var box = hit.getBoundingClientRect();
          left += box.left + hit.clientLeft;
          top += box.top + hit.clientTop;
          root = inner;
          view = inner.defaultView;
        }
        return found && {element: found, view: view, left: left, top: top};
      }

      // The view's point in the page's client coordinates, where a pinch moved and enlarged it.
      function place(x, y) {
        var v = window.visualViewport;
        return v ? [v.offsetLeft + x / v.scale, v.offsetTop + y / v.scale] : [x, y];
      }

      function init(more) {
        var x = touch.x - touch.left, y = touch.y - touch.top;
        var fields = {bubbles: true, cancelable: true, composed: true, view: touch.view,
                      clientX: x, clientY: y, screenX: touch.x, screenY: touch.y};
        for (var name in more) fields[name] = more[name];
        return fields;
      }
      function fireTouch(type) {
        var x = touch.x - touch.left, y = touch.y - touch.top;
        var point = new Touch({identifier: 0, target: touch.element, clientX: x, clientY: y,
                               pageX: x + touch.view.scrollX, pageY: y + touch.view.scrollY,
                               screenX: touch.x, screenY: touch.y, radiusX: 1, radiusY: 1, force: 1});
        var down = type === 'touchend' || type === 'touchcancel' ? [] : [point];
        return touch.element.dispatchEvent(new TouchEvent(type, init(
          {touches: down, targetTouches: down, changedTouches: [point], cancelable: type !== 'touchcancel'})));
      }
      function firePointer(type, down) {
        return touch.element.dispatchEvent(new PointerEvent(type, init(
          {pointerId: pointer, pointerType: 'touch', isPrimary: true, width: 1, height: 1, pressure: down ? 0.5 : 0,
           button: type === 'pointermove' ? -1 : 0, buttons: down ? 1 : 0, cancelable: type !== 'pointercancel'})));
      }
      function fireMouse(type, down) {
        return touch.element.dispatchEvent(new MouseEvent(type, init(
          {button: 0, buttons: down ? 1 : 0, detail: type === 'mouseover' || type === 'mousemove' ? 0 : 1})));
      }

      function parent(node) {
        return node.parentNode || node.host || (node.nodeType === 9 && node.defaultView && node.defaultView.frameElement);
      }
      // The innermost element that scrolls by (dx, dy), where every element up to it lets a finger pan.
      function scroller(node, dx, dy) {
        var across = Math.abs(dx) > Math.abs(dy);
        for (; node; node = parent(node)) {
          if (node.nodeType !== 1) continue;
          var style = node.ownerDocument.defaultView.getComputedStyle(node);
          var action = style.touchAction || 'auto';
          if (action !== 'auto' && action !== 'manipulation' && action.indexOf(across ? 'pan-x' : 'pan-y') < 0) return null;
          var page = node === node.ownerDocument.scrollingElement;
          var flow = across ? style.overflowX : style.overflowY;
          if (page ? flow === 'hidden' || flow === 'clip' : flow !== 'auto' && flow !== 'scroll') continue;
          var room = across ? node.scrollWidth - node.clientWidth : node.scrollHeight - node.clientHeight;
          var gone = Math.abs(across ? node.scrollLeft : node.scrollTop);
          var on = across ? dx : dy;
          if (across && style.direction === 'rtl') on = -on;
          if (room > 1 && (on > 0 ? gone < room - 1 : gone > 0)) return node;
        }
        return null;
      }
      function scroll(node, dx, dy) { node.scrollBy({left: dx, top: dy, behavior: 'instant'}); }

      function glideOn(node, vx, vy) {
        var last = performance.now();
        function step(now) {
          var dt = Math.min(now - last, 64);
          last = now;
          scroll(node, vx * dt, vy * dt);
          var decay = Math.exp(-dt / GLIDE);
          vx *= decay;
          vy *= decay;
          glide = Math.abs(vx) + Math.abs(vy) > 0.02 ? requestAnimationFrame(step) : 0;
        }
        glide = requestAnimationFrame(step);
      }

      function focus() {
        var on = touch.element.closest('input, textarea, select, button, a[href], area[href], summary, [tabindex], '
                                       + '[contenteditable=""], [contenteditable="true"]');
        if (on) return on.focus({preventScroll: true});
        var active = touch.view.document.activeElement;
        if (active && active !== touch.view.document.body && !touch.element.closest('label')) active.blur();
      }

      function tap() {
        if (touch.mouse) {
          fireMouse('mouseover', false);
          fireMouse('mousemove', false);
          if (fireMouse('mousedown', true)) focus();
          fireMouse('mouseup', false);
        } else {
          focus();
        }
        var element = touch.element, box = element.getBoundingClientRect();
        if (!fireMouse('click', false) || !(element instanceof touch.view.HTMLMediaElement) || !element.controls) return;
        // WebKit's own controls are out of a script's reach: the middle plays and pauses, as their button there does.
        if (Math.abs(touch.x - touch.left - box.left - box.width / 2) > box.width / 6) return;
        if (element.paused) element.play().catch(function () {}); else element.pause();
      }

      window.__idroidPointer = {
        down: function (x, y, time) {
          if (glide) cancelAnimationFrame(glide);
          glide = 0;
          var p = place(x, y), hit = at(p[0], p[1]);
          touch = hit;
          if (!touch) return;
          touch.x = touch.startX = p[0];
          touch.y = touch.startY = p[1];
          touch.track = [[time, p[0], p[1]]];
          touch.mouse = firePointer('pointerdown', true);
          // A page that takes the touch itself gets neither scrolling nor a click.
          touch.taken = !fireTouch('touchstart');
        },
        move: function (x, y, time) {
          if (!touch) return;
          var p = place(x, y), dx = touch.x - p[0], dy = touch.y - p[1];
          if (!dx && !dy) return;
          touch.x = p[0];
          touch.y = p[1];
          touch.track.push([time, p[0], p[1]]);
          if (touch.track.length > 8) touch.track.shift();
          if (!touch.moved && Math.hypot(p[0] - touch.startX, p[1] - touch.startY) <= SLOP) return;
          var first = !touch.moved;
          touch.moved = true;
          if (!touch.scrolls) firePointer('pointermove', true);
          var free = fireTouch('touchmove');
          if (first && !touch.taken) {
            if (free && !touch.pressed) {
              dx = touch.startX - p[0];
              dy = touch.startY - p[1];
              touch.scrolls = scroller(touch.element, dx, dy);
              if (touch.scrolls) firePointer('pointercancel', false);
            } else {
              touch.taken = true;
            }
          }
          if (touch.scrolls) scroll(touch.scrolls, dx, dy);
        },
        press: function () {
          if (!touch || touch.moved || touch.pressed) return;
          touch.pressed = true;
          fireMouse('contextmenu', false);
        },
        up: function (x, y, time) {
          if (!touch) return;
          this.move(x, y, time);
          if (!touch.scrolls) firePointer('pointerup', false);
          var free = fireTouch('touchend');
          if (touch.scrolls) {
            var from = touch.track.find(function (s) { return time - s[0] <= 100; }) || touch.track[0];
            var span = time - from[0];
            var vx = span > 0 ? (from[1] - touch.x) / span : 0, vy = span > 0 ? (from[2] - touch.y) / span : 0;
            if (Math.hypot(vx, vy) > 0.05) glideOn(touch.scrolls, vx, vy);
          } else if (!touch.moved && !touch.taken && !touch.pressed && free) {
            tap();
          }
          touch = null;
        },
        cancel: function () {
          if (!touch) return;
          if (!touch.scrolls) firePointer('pointercancel', false);
          fireTouch('touchcancel');
          touch = null;
        }
      };
    })(\(pointer));

    """
}
