const assert = require("node:assert/strict");
const fs = require("node:fs");
const test = require("node:test");
const vm = require("node:vm");
const babel = require("@babel/core");

function compile(path) {
  return babel.transformSync(fs.readFileSync(require.resolve(path), "utf8"), {
    babelrc: false,
    configFile: false,
    presets: [["@babel/preset-env", { targets: { node: "current" } }]],
  }).code;
}

const progressionCode = compile("../src/progression");
const code = compile("../src/position-quote");

// A node is its text, or `{ text, left }` to place it on a page. Paginated
// documents are `pages` viewports of `page` points laid side by side.
function reader(
  entries,
  { paginated = false, page = 100, pages = 1, now = () => 0 } = {}
) {
  const nodes = entries.map((entry, index) => {
    const { text, left = 0 } =
      typeof entry === "string" ? { text: entry } : entry;
    return {
      index,
      left,
      length: text.length,
      substringData: (start, size) => text.slice(start, start + size),
    };
  });
  const document = {
    body: {},
    documentElement: {
      style: {
        getPropertyValue: () =>
          paginated ? "readium-paged-on" : "readium-scroll-on",
      },
    },
    scrollingElement: {
      scrollHeight: 100,
      scrollWidth: page * pages,
      clientWidth: page,
      clientHeight: 100,
    },
    addEventListener() {},
    createTreeWalker() {
      const it = nodes.values();
      return { nextNode: () => it.next().value };
    },
    createRange() {
      return {
        selectNodeContents() {},
        setStart(node) {
          this.node = node;
        },
        setEnd() {},
        getClientRects() {
          const left = this.node?.left ?? 0;
          return [
            { width: 1, height: 1, top: 0, left, right: left + 1, bottom: 1 },
          ];
        },
      };
    },
  };
  const context = vm.createContext({
    exports: {},
    document,
    getComputedStyle: () => ({
      writingMode: "horizontal-tb",
      direction: "ltr",
    }),
    performance: { now },
    scrollX: 0,
    scrollY: 0,
    innerWidth: page,
    innerHeight: 100,
    NodeFilter: {},
    MutationObserver: class {
      observe() {}
      takeRecords() {
        return [];
      }
    },
    addEventListener() {},
  });
  vm.runInContext(progressionCode, context);
  const progression = context.exports;
  context.exports = {};
  context.require = () => progression;
  vm.runInContext(code, context);
  const api = context.exports;
  const visible = () => "visible";
  return {
    capture: (verify = () => true, status = visible, receipt = null) =>
      api.capturePassage("frame", receipt, "receipt", status, verify),
    find: (highlight, status = visible, progression = 0) =>
      api.nearestPassage(
        { text: { highlight }, locations: { progression } },
        status,
        () => false
      ),
  };
}

test("an oversized cluster invalidates the whole capture and search", () => {
  const book = reader(["start ", "a" + "\u0301".repeat(4096)]);
  assert.equal(book.capture(), false);
  assert.equal(book.find("start"), null);
});

test("a covered prefix has a finite caret probe budget even on a stopped clock", () => {
  const book = reader(["a".repeat(4096)]);
  let probes = 0;
  assert.equal(
    book.capture(() => ++probes > 128),
    false
  );
  assert.equal(probes, 128);
});

test("an exact start inside a grapheme keeps the second block's DOM point", () => {
  const book = reader(["🇷", "🇸 rest"]);
  const passage = book.capture((range) => range.node.index === 1);
  assert.equal(passage, "🇸 rest");
  assert.equal(book.find(passage).range.node.index, 1);
});

test("unknown visibility cannot promote a different occurrence", () => {
  const book = reader(["echo ", "echo"]);
  const unknown = (node) => (node.index ? "visible" : "unverifiable");
  assert.equal(book.find("echo", unknown), null);
  assert.equal(
    book.capture(() => true, unknown),
    false
  );
  const hidden = (node) => (node.index ? "visible" : "suppressed");
  assert.equal(book.find("echo", hidden).range.node.index, 1);
});

test("a paginated search ranks occurrences against the page the progression lands on", () => {
  const book = reader(
    [
      { text: "echo ", left: 200 },
      { text: "echo", left: 300 },
    ],
    { paginated: true, pages: 10 }
  );
  // 0.27 lands on the page starting at 200, nearer the next page's start.
  assert.equal(book.find("echo", undefined, 0.27).range.node.index, 0);
});

test("a capture that runs out of time is incomplete and never reused", () => {
  let time = 0;
  const book = reader(["start of the page"], { now: () => time });
  const stalled = () => {
    time += 100;
    return true;
  };
  assert.equal(book.capture(stalled), false);
  // The same layout, answered with the stalled read's token: captured anew.
  assert.equal(
    book.capture(() => true, undefined, "receipt"),
    "start of the page"
  );
  assert.equal(
    book.capture(() => true, undefined, "receipt"),
    null
  );
});
