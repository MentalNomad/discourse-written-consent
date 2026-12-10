import { readFile, mkdir, writeFile } from "node:fs/promises";
import { DefaultRubyVM } from "@ruby/wasm-wasi/dist/node";

const { vm } = await DefaultRubyVM(await WebAssembly.compile(await readFile("node_modules/@ruby/3.4-wasm-wasi/dist/ruby+stdlib.wasm")));
for (const file of ["lib/discourse_excom_polls/business_calendar.rb", "lib/discourse_excom_polls/workflow.rb", "tests/workflow_test.rb"]) {
  vm.eval(await readFile(file, "utf8"));
}
const checks = JSON.parse(vm.eval("JSON.generate($checks)").toString());
await mkdir("test-results", { recursive: true });
await writeFile("test-results/results.json", JSON.stringify({ runtime: vm.eval("RUBY_DESCRIPTION").toString(), checks, count: checks.length, scope: "standalone domain prototype; no Discourse instance" }, null, 2));
console.log(checks.map((name) => `PASS ${name}`).join("\n"));
console.log(`${checks.length} standalone Ruby checks passed.`);
