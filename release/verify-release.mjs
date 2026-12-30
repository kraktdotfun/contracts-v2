// Run both offline builds in isolated, LF-normalized copies. Never overwrite baseline evidence.
import assert from "node:assert/strict";
import {execFileSync} from "node:child_process";
import {mkdirSync, mkdtempSync, readFileSync, writeFileSync} from "node:fs";
import {dirname, join} from "node:path";
import {tmpdir} from "node:os";
import {root, sha} from "./verify-build.mjs";

assert.equal(process.argv.length, 2, "Usage: node release/verify-release.mjs");
const sums = "release/SHA256SUMS.txt";
const read = path => readFileSync(join(root, path), "utf8").replaceAll("\r\n", "\n");
const manifest = read(sums);
const work = mkdtempSync(join(tmpdir(), "krakt-v2-"));
console.log("Release work directory", work);
for (const mode of ["source", "deployment"]) {
    const cwd = join(work, mode);
    for (const line of manifest.trim().split("\n")) {
        const [, hash, path] = /^([a-f0-9]{64})  ([\w@+./-]+)$/.exec(line) ?? [];
        assert(path && !path.startsWith("/") && !path.split("/").includes(".."), "Invalid release path");
        const data = read(path);
        assert.equal(sha(data), hash, path + " differs from the release");
        const dest = join(cwd, path);
        mkdirSync(dirname(dest), {recursive: true});
        writeFileSync(dest, data, {flag: "wx"});
    }
    writeFileSync(join(cwd, sums), manifest, {flag: "wx"});
    const args = ["release/verify-build.mjs", "--build"];
    if (mode === "deployment") args.push("--deployment");
    execFileSync(process.execPath, args, {cwd, stdio: "inherit"});
}
