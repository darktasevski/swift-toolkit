// Copyright 2026 Readium Foundation. All rights reserved.
// Use of this source code is governed by the BSD-style license
// available in the top-level LICENSE file of the project.

import { isScrollModeEnabled, progressionScrollTarget } from "./progression";

const LIMIT = 128;
const CHUNK = 512;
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
function firstVisible(node, verify) {
  const range = document.createRange();
  range.selectNodeContents(node);
  if (!intersectsViewport(range)) return -1;
  let lo = 0;
  let hi = node.length;
  while (hi - lo > 32) {
    const mid = Math.floor((lo + hi) / 2);
    range.setEnd(node, mid);
    if (intersectsViewport(range)) hi = mid;
    else lo = mid;
  }
  if (/[\uDC00-\uDFFF]/u.test(node.substringData(lo, 1))) lo -= 1;
  for (let i = lo; i < node.length; ) {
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

function clean(text) {
  return text
    .replace(/[\u202a-\u202e\u2066-\u2069\ufeff\u200b]/gu, "")
    .replace(/\p{White_Space}/gu, " ")
    .replace(/[\p{Cc}\p{Cs}]/gu, "");
}

// Carry the last cluster across chunks and inline elements. Normalizing each
// DOM node separately would lose compositions at a styling boundary.
function* renderedText(visible, verify, expired) {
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
      for (const scalar of normalized) {
        if (!(space && scalar === " "))
          yield { scalar, point: positions[index] };
        space = scalar === " ";
      }
      used = index + segment.length;
    }
    pending = pending.slice(used);
    positions = positions.slice(used);
  }

  const range = document.createRange();
  for (let node = walker.nextNode(); node; node = walker.nextNode()) {
    if (expired()) return;
    if (
      !node.length ||
      node.parentElement?.closest("script,style,noscript,[hidden]")
    )
      continue;
    range.selectNodeContents(node);
    if (
      !range.getClientRects().length ||
      (seeking && !intersectsViewport(range))
    )
      continue;
    if (!visible(node)) continue;
    let offset = seeking ? firstVisible(node, verify) : 0;
    if (offset < 0) continue;
    seeking = false;
    while (offset < node.length) {
      if (expired()) return;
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
    }
  }
  yield* flush(true);
}

export function capturePassage(capability, receipt, token, visible, verify) {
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
  let text = "";
  for (const { scalar } of renderedText(visible, verify, () => false)) {
    if (text.length + scalar.length > LIMIT) break;
    text += scalar;
    if (text.length === LIMIT) break;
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
// cannot prove that there isn't a nearer occurrence or a tie.
export function nearestPassage(locator, visible, expired) {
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
  const root = document.scrollingElement;
  const target =
    progression * (axis.useY ? root.scrollHeight : root.scrollWidth);
  for (const { scalar, point } of renderedText(visible, null, expired)) {
    points[offset % quote.length] = point;
    offset += scalar.length;
    windowText = (windowText + scalar).slice(-quote.length);
    if (windowText !== quote) continue;
    const start = points[offset % quote.length];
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
