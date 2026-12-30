#!/usr/bin/env node
// Regenerate the integration ABIs from local Foundry artifacts in out/.
import {existsSync, mkdirSync, readFileSync, writeFileSync} from "node:fs";
import {join} from "node:path";
import {fileURLToPath} from "node:url";
import {KRAKT_ABI_SOURCES} from "./abi-names.mjs";

const root = fileURLToPath(new URL("..", import.meta.url));
mkdirSync(join(root, "abi"), {recursive: true});
for (const [name, source] of Object.entries(KRAKT_ABI_SOURCES)) {
    const file = join(root, "out", `${source}.sol`, `${name}.json`);
    if (!existsSync(file)) throw new Error(`No build output for ${name}: run forge build first (${file})`);
    const abi = JSON.parse(readFileSync(file, "utf8")).abi;
    if (!Array.isArray(abi)) throw new Error(`No ABI in ${file}`);
    writeFileSync(join(root, "abi", `${name}.json`), `${JSON.stringify(abi, null, 2)}\n`);
}
console.log(`Exported ${Object.keys(KRAKT_ABI_SOURCES).length} Krakt ABIs to abi/`);
