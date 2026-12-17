const assert = require("node:assert/strict");
const fs = require("node:fs");
const test = require("node:test");
const vm = require("node:vm");
const babel = require("@babel/core");

const { code } = babel.transformSync(
  fs.readFileSync(require.resolve("../src/position-quote"), "utf8"),
  {
    babelrc: false,
    configFile: false,
    presets: [["@babel/preset-env", { targets: { node: "current" } }]],
  }
);

function reader(strings) {
  const nodes = strings.map((text, index) => ({
    index,
    length: text.length,
    substringData: (start, size) => text.slice(start, start + size),
  }));
  const document = {
    body: {},
    scrollingElement: { scrollHeight: 100 },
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
          return [
            { width: 1, height: 1, top: 0, left: 0, right: 1, bottom: 1 },
          ];
        },
      };
    },
  };
  const api = {};
  vm.runInNewContext(code, {
    exports: api,
    require: () => ({
      isScrollModeEnabled: () => true,
      progressionScrollTarget: () => ({ useY: true, offset: 0 }),
    }),
    document,
    performance: { now: () => 0 },
    scrollX: 0,
    scrollY: 0,
    innerWidth: 100,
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
  const visible = () => "visible";
  return {
    capture: (verify = () => true, status = visible) =>
      api.capturePassage("frame", null, "receipt", status, verify),
    find: (highlight, status = visible) =>
      api.nearestPassage(
        { text: { highlight }, locations: { progression: 0 } },
        status,
        () => false
      ),
  };
}

test("an oversized cluster invalidates the whole capture and search", () => {
  const book = reader(["start ", "a" + "\u0301".repeat(4096)]);
  assert.equal(book.capture(), "");
  assert.equal(book.find("start"), null);
});

test("a covered prefix has a finite caret probe budget even on a stopped clock", () => {
  const book = reader(["a".repeat(4096)]);
  let probes = 0;
  assert.equal(
    book.capture(() => ++probes > 128),
    ""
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
    ""
  );
  const hidden = (node) => (node.index ? "visible" : "suppressed");
  assert.equal(book.find("echo", hidden).range.node.index, 1);
});
