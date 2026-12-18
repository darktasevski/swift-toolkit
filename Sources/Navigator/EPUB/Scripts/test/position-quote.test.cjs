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

// A node is its text, or `{ text, left, top }` to place it in the viewport.
// Paginated documents are `pages` viewports of `page` points laid side by
// side. Each layout read costs `measureMs` on the clock. The text nodes are
// the body's children, or with `section` the first `section` of them (all
// when `true`) are the children of its first element, whose boxes are its
// text's and `sectionBox`.
function reader(
  entries,
  {
    paginated = false,
    page = 100,
    pages = 1,
    now = () => 0,
    direction = "ltr",
    measureMs = 0,
    section = false,
    sectionBox = null,
  } = {}
) {
  const mutations = [];
  let measurements = 0;
  const nodes = entries.map((entry, index) => {
    const {
      text,
      left = 0,
      top = 0,
    } = typeof entry === "string" ? { text: entry } : entry;
    return {
      nodeType: 3,
      index,
      left,
      top,
      length: text.length,
      substringData: (start, size) => text.slice(start, start + size),
    };
  });
  const box = ({ left = 0, top = 0 } = {}) => ({
    width: 1,
    height: 1,
    top,
    left,
    right: left + 1,
    bottom: top + 1,
  });
  const element = (childNodes, extra = []) => ({
    nodeType: 1,
    childNodes,
    firstChild: childNodes[0],
    matches: () => false,
    getClientRects() {
      measurements += 1;
      return [...childNodes.map(box), ...extra.map(box)];
    },
  });
  const wrapped = section === true ? nodes.length : section || 0;
  const document = {
    body: element(
      wrapped
        ? [
            element(nodes.slice(0, wrapped), sectionBox ? [sectionBox] : []),
            ...nodes.slice(wrapped),
          ]
        : nodes
    ),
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
      let index = -1;
      let current = document.body;
      return {
        get currentNode() {
          return current;
        },
        // Every element here starts before the first text node.
        set currentNode(node) {
          current = node;
          index = node.nodeType === 3 ? node.index : -1;
        },
        nextNode: () => (current = nodes[++index]),
      };
    },
    createRange() {
      return {
        selectNodeContents(node) {
          this.node = node;
        },
        setStart(node) {
          this.node = node;
        },
        setEnd() {},
        getClientRects() {
          measurements += 1;
          return [box(this.node)];
        },
      };
    },
  };
  const context = vm.createContext({
    exports: {},
    document,
    getComputedStyle: () => ({
      writingMode: "horizontal-tb",
      direction,
    }),
    performance: { now: () => now() + measurements * measureMs },
    scrollX: 0,
    scrollY: 0,
    innerWidth: page,
    innerHeight: 100,
    NodeFilter: {},
    Node: { ELEMENT_NODE: 1, TEXT_NODE: 3, CDATA_SECTION_NODE: 4 },
    MutationObserver: class {
      observe() {}
      takeRecords() {
        return mutations.splice(0);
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
    find: (
      highlight,
      status = visible,
      progression = 0,
      { expired = () => false, pause = async () => {} } = {}
    ) =>
      api.nearestPassage(
        { text: { highlight }, locations: { progression } },
        status,
        expired,
        pause
      ),
    mutate: () => mutations.push({}),
  };
}

test("an oversized cluster invalidates the whole capture and search", async () => {
  const book = reader(["start ", "a" + "\u0301".repeat(4096)]);
  assert.equal(book.capture(), false);
  assert.equal(await book.find("start"), null);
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

test("an exact start inside a grapheme keeps the second block's DOM point", async () => {
  const book = reader(["🇷", "🇸 rest"]);
  const passage = book.capture((range) => range.node.index === 1);
  assert.equal(passage, "🇸 rest");
  assert.equal((await book.find(passage)).range.node.index, 1);
});

test("unknown visibility cannot promote a different occurrence", async () => {
  const book = reader(["echo ", "echo"]);
  const unknown = (node) => (node.index ? "visible" : "unverifiable");
  assert.equal(await book.find("echo", unknown), null);
  assert.equal(
    book.capture(() => true, unknown),
    false
  );
  const hidden = (node) => (node.index ? "visible" : "suppressed");
  assert.equal((await book.find("echo", hidden)).range.node.index, 1);
});

test("a paginated search ranks occurrences against the page the progression lands on", async () => {
  const book = reader(
    [
      { text: "echo ", left: 200 },
      { text: "echo", left: 300 },
    ],
    { paginated: true, pages: 10 }
  );
  // 0.27 lands on the page starting at 200, nearer the next page's start.
  assert.equal((await book.find("echo", undefined, 0.27)).range.node.index, 0);
});

// Every clock read moves time one millisecond, so a long search crosses slices.
function ticking() {
  let time = 0;
  return () => (time += 1);
}

function longBook(now) {
  const filler = Array.from({ length: 200 }, (_, index) => `line ${index} `);
  return reader([...filler, { text: "echo", left: 300 }], {
    paginated: true,
    pages: 10,
    now,
  });
}

test("a long search hands the page back between slices and still finds the occurrence", async () => {
  const book = longBook(ticking());
  let pauses = 0;
  const found = await book.find("echo", undefined, 0.3, {
    pause: async () => {
      pauses += 1;
    },
  });
  assert.ok(pauses > 1);
  assert.equal(found.range.node.index, 200);
});

test("one long text node is searched in slices too", async () => {
  const book = reader(["word ".repeat(2000) + "echo"], { now: ticking() });
  let pauses = 0;
  const found = await book.find("echo", undefined, 0, {
    pause: async () => {
      pauses += 1;
    },
  });
  assert.ok(pauses > 1);
  assert.equal(found.range.node.index, 0);
});

test("a layout change while the search is paused abandons it", async () => {
  const book = longBook(ticking());
  assert.equal(
    await book.find("echo", undefined, 0.3, {
      pause: async () => book.mutate(),
    }),
    null
  );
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

// 20,000 nodes, ten to a viewport, with the reader on the 1,800th: `place`
// puts a node `pages` viewports along the reading axis from the current one.
function deepBook(place, options) {
  const entries = Array.from({ length: 20000 }, (_, index) => ({
    text: `n${index} `,
    ...place(Math.floor(index / 10) - 1800, index),
  }));
  // A measurement per node before the page would spend 180 ms.
  return reader(entries, { measureMs: 0.01, ...options });
}

function passageFrom(index) {
  let text = "";
  for (let next = index; text.length < 128; next += 1) text += `n${next} `;
  return text.slice(0, 128).trimEnd();
}

test("a paginated capture deep in a long resource starts on the page within its budget", () => {
  const book = deepBook((pages) => ({ left: pages * 100 }), {
    paginated: true,
  });
  assert.equal(book.capture(), passageFrom(18000));
});

test("a right-to-left capture deep in a long resource starts on the page within its budget", () => {
  const book = deepBook((pages) => ({ left: -pages * 100 }), {
    paginated: true,
    direction: "rtl",
  });
  assert.equal(book.capture(), passageFrom(18000));
});

test("a capture deep in a resource wrapped in one section starts on the page within its budget", () => {
  const book = deepBook((pages) => ({ left: pages * 100 }), {
    paginated: true,
    section: true,
  });
  assert.equal(book.capture(), passageFrom(18000));
});

test("text after a section whose box reaches the page but whose text ends before it leads the capture", () => {
  const book = deepBook((pages) => ({ left: pages * 100 }), {
    paginated: true,
    section: 17990,
    sectionBox: { left: 0 },
  });
  assert.equal(book.capture(), passageFrom(18000));
});

test("a scrolling capture deep in a long resource starts on the screen within its budget", () => {
  const book = deepBook((pages) => ({ top: pages * 100 }));
  assert.equal(book.capture(), passageFrom(18000));
});

test("text drawn on the page from within the previous one still leads the capture", () => {
  const book = deepBook(
    (pages, index) => ({ left: index === 17995 ? 50 : pages * 100 }),
    { paginated: true }
  );
  assert.equal(book.capture(), passageFrom(17995));
});
