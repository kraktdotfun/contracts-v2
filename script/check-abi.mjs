#!/usr/bin/env node
// Compare saved ABIs with Foundry artifacts. CI and --strict require a local build.
import {existsSync, readFileSync} from "node:fs";
import {join} from "node:path";
import {fileURLToPath} from "node:url";
import {KRAKT_ABI_SOURCES} from "./abi-names.mjs";

const root = fileURLToPath(new URL("..", import.meta.url));
if (!existsSync(join(root, "out"))) {
    if (process.env.CI || process.argv.includes("--strict")) {
        console.error("check-abi: no build output (out/). Run forge build first.");
        process.exit(1);
    }
    console.log("check-abi: no build output (out/), skipped. Run forge build src to check the ABIs.");
    process.exit(0);
}
const problems = [];
for (const [name, source] of Object.entries(KRAKT_ABI_SOURCES)) {
    const built = join(root, "out", `${source}.sol`, `${name}.json`);
    const saved = join(root, "abi", `${name}.json`);
    if (!existsSync(built)) { problems.push(`${name}: no build output, run forge build`); continue; }
    if (!existsSync(saved)) { problems.push(`${name}: abi/${name}.json is missing, run node script/export-abi.mjs`); continue; }
    const a = JSON.stringify(JSON.parse(readFileSync(built, "utf8")).abi);
    const b = JSON.stringify(JSON.parse(readFileSync(saved, "utf8")));
    if (a !== b) problems.push(`${name}: abi/${name}.json differs from the build, run node script/export-abi.mjs`);
}
if (problems.length) {
    console.error(problems.join("\n"));
    process.exit(1);
}
console.log(`check-abi: ${Object.keys(KRAKT_ABI_SOURCES).length} ABIs match the build`);
