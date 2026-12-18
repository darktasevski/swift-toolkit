// Copyright 2026 Readium Foundation. All rights reserved.
// Use of this source code is governed by the BSD-style license
// available in the top-level LICENSE file of the project.

import {
  isScrollModeEnabled,
  progressionScrollTarget,
  readScrollGeometry,
} from "./progression";

const LIMIT = 128;
const CHUNK = 512;
const CAPTURE_MS = 50;
// A whole-resource search hands the page back this often.
const SEARCH_SLICE_MS = 8;
const INCOMPLETE = Symbol("incomplete passage");
const PAUSE = Symbol("pause");
const UNRENDERED = "script,style,noscript,[hidden]";
let previous;
let observer;
let revision = 0;

function invalidate() {
  previous = null;
  revision += 1;
}

function layoutRevision() {
  if (!observer) {
    observer = new MutationObserver(invalidate);
    observer.observe(document.documentElement, {
      attributes: true,
      childList: true,
      characterData: true,
      subtree: true,
    });
    document.fonts?.addEventListener("loadingdone", invalidate);
    globalThis.addEventListener("resize", invalidate);
    document.addEventListener("load", invalidate, true);
  }
  if (observer.takeRecords().length) invalidate();
  return revision;
}

function intersectsViewport(range) {
  for (const r of range.getClientRects()) {
    if (
      r.width > 0 &&
      r.height > 0 &&
      r.right > 0 &&
      r.bottom > 0 &&
      r.left < innerWidth &&
      r.top < innerHeight
    )
      return true;
  }
  return false;
}

function glyph(node, offset, width) {
  const range = document.createRange();
  range.setStart(node, offset);
  range.setEnd(node, offset + width);
  return range;
}

// Skip invisible prefixes of a long text node without measuring each scalar.
function firstVisible(node, verify, expired) {
  const range = document.createRange();
  range.selectNodeContents(node);
  let lo = 0;
  let hi = node.length;
  while (hi - lo > 32) {
    if (expired()) throw INCOMPLETE;
    const mid = Math.floor((lo + hi) / 2);
    range.setEnd(node, mid);
    if (intersectsViewport(range)) hi = mid;
    else lo = mid;
  }
  if (/[\uDC00-\uDFFF]/u.test(node.substringData(lo, 1))) lo -= 1;
  for (let i = lo; i < node.length; ) {
    if (expired()) throw INCOMPLETE;
    const scalar = String.fromCodePoint(
      node.substringData(i, 2).codePointAt(0)
    );
    if (clean(scalar).trim()) {
      const caret = glyph(node, i, scalar.length);
      if (intersectsViewport(caret) && verify(caret)) return i;
    }
    i += scalar.length;
  }
  return -1;
}

function isText(node) {
  return (
    node.nodeType === Node.TEXT_NODE ||
    node.nodeType === Node.CDATA_SECTION_NODE
  );
}

// In-flow content runs along the progression axis in document order, so what
// ends before the viewport is a prefix of the document. Bisect each level of
// the tree for it instead of measuring every text node before the page. The
// prefix stops a viewport short, so text drawn a little out of order, such as
// an overflowing word or a float, still meets the exact walk.
function leadingNode(expired) {
  const { useY, isRTL } = readScrollGeometry();
  const range = document.createRange();
  // Whether every box of `node` ends a viewport before this one, or null when
  // it has none to tell by.
  const endsEarlier = (node) => {
    let rects;
    if (node.nodeType === Node.ELEMENT_NODE) {
      if (node.matches(UNRENDERED)) return null;
      rects = node.getClientRects();
    } else if (isText(node) && node.length) {
      range.selectNodeContents(node);
      rects = range.getClientRects();
    } else return null;
    let measured = false;
    for (const r of rects) {
      if (!(r.width > 0 && r.height > 0)) continue;
      measured = true;
      if (
        !(useY
          ? r.bottom <= -innerHeight
          : isRTL
          ? r.left >= 2 * innerWidth
          : r.right <= -innerWidth)
      )
        return false;
    }
    return measured || null;
  };
  let node = document.body;
  while (node.firstChild) {
    const children = node.childNodes;
    let lo = 0;
    let hi = children.length;
    while (lo < hi) {
      if (expired()) throw INCOMPLETE;
      const mid = (lo + hi) >>> 1;
      let probe = mid;
      let earlier = null;
      while (probe < hi && (earlier = endsEarlier(children[probe])) === null) {
        if (expired()) throw INCOMPLETE;
        probe += 1;
      }
      if (earlier) lo = probe + 1;
      else hi = mid;
    }
    // Past every child: start in the last, which the exact walk passes over.
    node = children[Math.min(lo, children.length - 1)];
  }
  return node;
}

function clean(text) {
  return text
    .replace(/[\u202a-\u202e\u2066-\u2069\ufeff\u200b]/gu, "")
    .replace(/\p{White_Space}/gu, " ")
    .replace(/[\p{Cc}\p{Cs}]/gu, "");
}

// Carry the last cluster across chunks and inline elements. Normalizing each
// DOM node separately would lose compositions at a styling boundary.
function* renderedText(suppression, verify, expired, due = () => false) {
  if (!document.body) return;
  const walker = document.createTreeWalker(
    document.body,
    NodeFilter.SHOW_TEXT | NodeFilter.SHOW_CDATA_SECTION
  );
  let seeking = !!verify;
  let pending = "";
  let positions = [];
  let space = true;
  const segmenter = new Intl.Segmenter("und", { granularity: "grapheme" });
  function* flush(final) {
    let used = 0;
    for (const { segment, index } of segmenter.segment(pending)) {
      if (!final && index + segment.length === pending.length) break;
      const normalized = segment.normalize("NFC");
      let source = index;
      for (const scalar of normalized) {
        // Only an unchanged cluster has known interior DOM boundaries.
        const point =
          source === index || segment === normalized ? positions[source] : null;
        if (!(space && scalar === " ")) yield { scalar, point };
        space = scalar === " ";
        source += scalar.length;
      }
      used = index + segment.length;
    }
    pending = pending.slice(used);
    positions = positions.slice(used);
  }

  const range = document.createRange();
  let node;
  if (seeking) {
    walker.currentNode = leadingNode(expired);
    node = isText(walker.currentNode) ? walker.currentNode : walker.nextNode();
  } else {
    node = walker.nextNode();
  }
  for (; node; node = walker.nextNode()) {
    if (expired()) throw INCOMPLETE;
    if (due()) yield PAUSE;
    if (!node.length || node.parentElement?.closest(UNRENDERED)) continue;
    range.selectNodeContents(node);
    if (seeking ? !intersectsViewport(range) : !range.getClientRects().length)
      continue;
    const status = suppression(node);
    if (status === "suppressed") continue;
    if (status !== "visible") throw INCOMPLETE;
    let offset = seeking ? firstVisible(node, verify, expired) : 0;
    if (offset < 0) continue;
    seeking = false;
    while (offset < node.length) {
      if (expired()) throw INCOMPLETE;
      if (due()) yield PAUSE;
      let chunk = node.substringData(offset, CHUNK);
      if (
        /[\uD800-\uDBFF]$/u.test(chunk) &&
        offset + chunk.length < node.length
      )
        chunk += node.substringData(offset + chunk.length, 1);
      for (const scalar of chunk) {
        const value = clean(scalar);
        if (value) {
          const point = { node, offset, width: scalar.length };
          positions.push(point);
          if (value.length === 2) positions.push(point);
          pending += value;
        }
        offset += scalar.length;
      }
      yield* flush(false);
      // An unbroken combining sequence would otherwise be segmented again
      // on every chunk and grow without limit.
      if (pending.length > CHUNK) throw INCOMPLETE;
    }
  }
  yield* flush(true);
}

export function capturePassage(
  capability,
  receipt,
  token,
  suppression,
  verify
) {
  const root = document.scrollingElement;
  const key = [
    capability,
    layoutRevision(),
    scrollX,
    scrollY,
    innerWidth,
    innerHeight,
    root.scrollWidth,
    root.scrollHeight,
  ].join("/");
  if (previous?.key === key && previous.token === receipt) {
    previous.token = token;
    return null;
  }
  const deadline = performance.now() + CAPTURE_MS;
  const expired = () => performance.now() >= deadline;
  let remaining = LIMIT;
  const checkCaret = (caret) => {
    if (remaining-- === 0) throw INCOMPLETE;
    return verify(caret);
  };
  let text = "";
  try {
    for (const { scalar } of renderedText(suppression, checkCaret, expired)) {
      if (text.length + scalar.length > LIMIT) break;
      text += scalar;
      if (text.length === LIMIT) break;
    }
    if (expired()) throw INCOMPLETE;
  } catch (error) {
    if (error !== INCOMPLETE) throw error;
    // Not "no text": the native side retries, and no later read may reuse it.
    return false;
  }
  previous = { key, token };
  return text.trimEnd();
}

function layoutOffset(range, axis) {
  const root = document.scrollingElement;
  const rect = Array.from(range.getClientRects()).find(
    (r) => r.width > 0 && r.height > 0
  );
  if (!rect) return null;
  const distance = axis.useY
    ? rect.top
    : axis.isRTL
    ? root.clientWidth - rect.right
    : rect.left;
  let offset = axis.offset + distance;
  if (!isScrollModeEnabled()) {
    offset = Math.floor(offset / root.clientWidth) * root.clientWidth;
  }
  return Number.isFinite(offset) ? offset : null;
}

// Keep just the candidate window and the nearest range. A partial traversal
// cannot prove that there isn't a nearer occurrence or a tie. `pause` returns
// the page to its event loop, so a cancellation can reach `expired`.
export async function nearestPassage(locator, suppression, expired, pause) {
  try {
    return await findNearest(locator, suppression, expired, pause);
  } catch (error) {
    if (error !== INCOMPLETE) throw error;
    return null;
  }
}

async function findNearest(locator, suppression, expired, pause) {
  const quote = locator.text?.highlight;
  const progression = locator.locations?.progression;
  if (!quote || quote.length > LIMIT || !Number.isFinite(progression))
    return null;
  const axis = progressionScrollTarget(progression);
  if (!axis) return null;
  const version = layoutRevision();
  const points = new Array(quote.length);
  let offset = 0;
  let windowText = "";
  let best = null;
  let distance = Infinity;
  // Rank on the same page grid as the candidates: where the progression lands.
  const { target } = axis;
  let sliceEnd = performance.now() + SEARCH_SLICE_MS;
  const due = () => performance.now() >= sliceEnd;
  for (const item of renderedText(suppression, null, expired, due)) {
    if (item === PAUSE) {
      await pause();
      // Candidates measured under two layouts cannot be ranked together.
      if (layoutRevision() !== version) return null;
      sliceEnd = performance.now() + SEARCH_SLICE_MS;
      continue;
    }
    const { scalar, point } = item;
    points[offset % quote.length] = point;
    offset += scalar.length;
    windowText = (windowText + scalar).slice(-quote.length);
    if (windowText !== quote) continue;
    const start = points[offset % quote.length];
    if (!start) return null;
    const range = glyph(start.node, start.offset, start.width);
    const position = layoutOffset(range, axis);
    if (position === null) return null;
    const delta = Math.abs(position - target);
    if (Math.abs(delta - distance) < 0.000001) {
      best = null;
    } else if (delta < distance) {
      distance = delta;
      best = range;
    }
  }
  if (!best || expired()) return null;
  return { range: best, current: () => version === layoutRevision() };
}
