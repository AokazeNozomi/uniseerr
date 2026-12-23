// @ts-check
// Only packaged application code runs here. No community extensions.
const vm = require("node:vm");
const readline = require("node:readline");
const realm = vm.createContext(Object.create(null), {
  codeGeneration: { strings: false, wasm: false },
  microtaskMode: "afterEvaluate",
});
const lines = readline.createInterface({ input: process.stdin });
let first = true;
lines.on("line", (line) => {
  try {
    if (first) {
      first = false;
      const { source, operation, input } = JSON.parse(line);
      const args = JSON.stringify(JSON.stringify([operation, input]));
      vm.runInContext(
        source + "\n;const iterator=provider(...JSON.parse(" + args + "));",
        realm,
        { timeout: 2000 }
      );
      line = "null";
    }
    const result = vm.runInContext(
      "JSON.stringify(iterator.next(JSON.parse(" + JSON.stringify(line) + ")))",
      realm,
      { timeout: 2000 }
    );
    if (typeof result !== "string" || result.length > 32 * 1024 * 1024)
      throw Error();
    process.stdout.write(result + "\n");
  } catch {
    process.exit(1);
  }
});
