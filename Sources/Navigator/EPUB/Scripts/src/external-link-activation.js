//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

// A link that leaves the publication must not start a navigation: WebKit connects to the target's
// host while it handles the link's click, before the navigation delegate can cancel the navigation,
// so the reader would reach the host before the app has asked. The click is cancelled and the URL
// handed to the navigator in an `externalLinkActivated` message instead.
//
// The script runs in its own content world (`EPUBExternalLinkActivationBridge`), so a publication
// script, which runs only where the publication is served from its own base URL, can neither
// redefine what it calls here nor post its message. Its listeners go on the
// window, in the capture phase, as it runs at document start: no publication script has run yet,
// so none of its handlers sees the click first, and one that handles an outbound link itself finds
// the click already cancelled. A link inside an SVG `<use>` instance, and before iOS 27 one inside a
// closed shadow root, is hidden from them and falls back to the navigation delegate. A frame that
// runs no listener is emptied.

const XHTML_NS = "http://www.w3.org/1999/xhtml";
const SVG_NS = "http://www.w3.org/2000/svg";
const XLINK_NS = "http://www.w3.org/1999/xlink";
const MATHML_NS = "http://www.w3.org/1998/Math/MathML";

window.addEventListener("click", onLinkActivation, true);
window.addEventListener("auxclick", onLinkActivation, true);
emptyDocumentWithoutListeners();

/**
 * In a frame sandboxed without `allow-scripts` this script runs, and its listeners never do. WebKit
 * connects for a `target="_blank"` link there as it does for any other, whether it is tapped or
 * reached by an access key, so such a document shows nothing. Run at document start, this takes out
 * the root the parser then builds in.
 */
function emptyDocumentWithoutListeners() {
  const check = "readium-listener-check";
  let listens = false;
  window.addEventListener(check, () => (listens = true), { once: true });
  window.dispatchEvent(new Event(check));
  if (!listens) {
    document.documentElement?.remove();
  }
}

function onLinkActivation(event) {
  // WebKit activates a link on any click but a right-button one.
  if (event instanceof MouseEvent && event.button === 2) {
    return;
  }
  const href = hrefLeavingPublication(event);
  if (href == null) {
    return;
  }
  // Posted before the click is cancelled: if the message cannot be posted, the click keeps its
  // default handling and the navigation delegate still asks, rather than doing nothing.
  try {
    webkit.messageHandlers.externalLinkActivated.postMessage({ href: href });
  } catch {
    return;
  }
  event.preventDefault();
}

/**
 * The absolute URL of the innermost link the event is in that points away from the server the
 * document came from. Links can be nested, and WebKit passes over one that is not live (in editable
 * content, say) to the next, so a link inside the publication does not settle it for those around it.
 */
function hrefLeavingPublication(event) {
  // The composed path, not `event.target`: at the window, a link inside an open shadow root has
  // been retargeted to its host.
  for (const node of event.composedPath()) {
    const raw = linkHref(node);
    const href = raw == null ? null : leavingURL(raw);
    if (href != null) {
      return href;
    }
  }
  return null;
}

/**
 * The absolute URL `raw` names, when it leaves the publication. A `javascript:` link runs script
 * rather than leaving, so it is not one.
 */
function leavingURL(raw) {
  let url;
  try {
    url = new URL(raw, document.baseURI);
  } catch {
    return null;
  }
  const origin = documentLocation();
  if (
    url.protocol === "javascript:" ||
    (url.protocol === origin.protocol && url.host === origin.host)
  ) {
    return null;
  }
  return url.href;
}

/**
 * The URL `node` links to, when WebKit treats it as a link: an HTML `a` or `area` with an `href`,
 * an SVG `a` with an `href` or `xlink:href`, or a MathML element with an `href`. An `a` in any other
 * namespace is a plain element.
 */
function linkHref(node) {
  if (!(node instanceof Element)) {
    return null;
  }
  switch (node.namespaceURI) {
    case SVG_NS:
      return node.localName === "a"
        ? node.getAttribute("href") ?? node.getAttributeNS(XLINK_NS, "href")
        : null;
    case MATHML_NS:
      return node.getAttribute("href");
    case XHTML_NS:
      return node.localName === "a" || node.localName === "area"
        ? node.getAttribute("href")
        : null;
    default:
      return null;
  }
}

/**
 * Where the document came from: its `location`, not `document.baseURI`, which a `<base href>`
 * moves. An `about:srcdoc` or `about:blank` frame came from no server, so its embedder's.
 */
function documentLocation() {
  let view = window;
  while (view.location.protocol === "about:" && view.frameElement != null) {
    view = view.frameElement.ownerDocument.defaultView;
  }
  return view.location;
}
