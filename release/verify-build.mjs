// Offline release verification. Run in a fresh project extraction with pinned lib/ dependencies.
import assert from "node:assert/strict";
import {execFileSync} from "node:child_process";
import {createHash} from "node:crypto";
import {existsSync, readFileSync, readdirSync} from "node:fs";
import {join, resolve} from "node:path";
import {homedir} from "node:os";
import {fileURLToPath, pathToFileURL} from "node:url";

export const root = fileURLToPath(new URL("../", import.meta.url));
export const sha = bytes => createHash("sha256").update(bytes).digest("hex");
export const evidence = deployment => deployment ? "deployment-bytecode.json" : "bytecode.json";

export function verifyFiles() {
    const lines = readFileSync(join(root, "release/SHA256SUMS.txt"), "utf8").trim().split(/\r?\n/);
    const files = new Set();
    for (const line of lines) {
        const [, hash, path] = /^([a-f0-9]{64})  ([\w@+./-]+)$/.exec(line) ?? [];
        assert(path && !path.startsWith("/") && !path.split("/").includes("..") && !files.has(path), "Invalid checksum entry");
        assert.equal(sha(readFileSync(join(root, path))), hash, path + " changed. Use the LF release extraction.");
        files.add(path);
    }
    for (const path of ["foundry.toml", "remappings.txt", "script/Deploy.s.sol", "script/install-deps.sh",
        "script/check-dual-plan.mjs", "release/verify-build.mjs", "release/verify-plans.mjs",
        "release/bytecode.json", "release/deployment-bytecode.json", "release/fee-storage.json"]) assert(files.has(path), "Missing checksum for " + path);
    return files;
}

// Ignore compiler-local AST IDs, preserve packing, mapping keys, arrays and nested struct members.
export function feeLayouts(project) {
    const artifact = name => JSON.parse(readFileSync(join(project, "out", name + ".sol", name + ".json"), "utf8"));
    const proxy = artifact("KraktFeeProxy");
    assert.deepEqual(proxy.storageLayout?.storage, [], "Fee proxy must have no ordinary storage. Compile with --extra-output storageLayout.");
    const reserved = new Set(Object.values(proxy.methodIdentifiers));
    const vault = artifact("KraktFeeVault");
    assert(!vault.abi.some(entry => entry.type === "fallback"), "A fixed fee vault must not forward unknown calls");
    for (const [signature, selector] of Object.entries(vault.methodIdentifiers)) {
        assert(!reserved.has(selector) && !/^(initializeFeeProxy|feeBinding|upgradeTo|upgradeToAndCall)\(/.test(signature),
            "Unexpected fee vault upgrade interface: " + signature);
    }
    const layouts = {};
    for (const name of ["KraktFeeConverter", "KraktBurner"]) {
        const {storageLayout, methodIdentifiers} = artifact(name);
        for (const [signature, selector] of Object.entries(methodIdentifiers)) {
            assert(!reserved.has(selector), name + "." + signature + " collides with the fee proxy");
        }
        const {storage, types} = storageLayout;
        const field = ({label, slot, offset, type}) => ({label, slot, offset, type: describe(type)});
        function describe(id) {
            const {label, encoding, numberOfBytes, key, value, base, members} = types[id];
            const shape = {label, encoding, numberOfBytes};
            if (key) shape.key = describe(key);
            if (value) shape.value = describe(value);
            if (base) shape.base = describe(base);
            if (members) shape.members = members.map(field);
            return shape;
        }
        layouts[name] = storage.map(field);
    }
    return layouts;
}

export function fingerprints(project, deployment) {
    const out = join(project, "out");
    assert.equal(existsSync(join(out, "Deploy.s.sol/Deploy.json")), deployment, "Wrong build target or mixed build outputs");
    const templates = {};
    for (const dir of readdirSync(out).sort()) {
        if (!dir.endsWith(".sol")) continue;
        for (const file of readdirSync(join(out, dir)).sort()) {
            if (!file.endsWith(".json")) continue;
            const artifact = JSON.parse(readFileSync(join(out, dir, file), "utf8"));
            const {compiler, settings} = artifact.metadata;
            const [[source, name]] = Object.entries(settings.compilationTarget);
            if (!source.startsWith("src/") || artifact.deployedBytecode.object === "0x") continue;
            const target = source + ":" + name;
            assert(!Object.hasOwn(templates, target), "Duplicate target " + target);
            assert.equal(compiler.version, "0.8.26+commit.8a97fa7a");
            assert.equal(settings.evmVersion, "cancun");
            assert.equal(settings.viaIR, true);
            assert.equal(settings.optimizer.runs, 200);
            assert.equal(settings.optimizer.enabled, true);
            assert.equal(settings.metadata.bytecodeHash, "ipfs");
            const bytes = field => {
                assert.match(field.object, /^0x(?:[a-fA-F0-9]{2})+$/, target);
                return Buffer.from(field.object.slice(2), "hex");
            };
            const runtime = bytes(artifact.deployedBytecode);
            const creation = bytes(artifact.bytecode);
            assert(runtime.length <= 24576 && creation.length <= 49152, target + " size limit");
            templates[target] = {initBytesBeforeArguments: creation.length, runtimeBytes: runtime.length,
                creationTemplateSHA256: sha(creation), runtimeTemplateSHA256: sha(runtime)};
        }
    }
    for (const target of ["market/KraktHook", "market/KraktRouter", "market/KraktSwap", "fees/KraktFeeProxy", "fees/KraktFeeVault", "fees/KraktFeeConverter", "fees/KraktBurner"]) {
        assert(templates["src/" + target + ".sol:" + target.split("/")[1]], "Missing " + target);
    }
    assert(!Object.keys(templates).some(k => /^src\/fees\/KraktFee(Split|Checks)\.sol:/.test(k)), "Obsolete fee contract");
    return templates;
}

export function verifyBuild(deployment) {
    const baseline = JSON.parse(readFileSync(join(root, "release/fee-storage.json"), "utf8"));
    const layouts = feeLayouts(root);
    assert.deepEqual(Object.keys(baseline).sort(), Object.keys(layouts).sort(), "Unexpected fee proxy roles");
    for (const [name, fields] of Object.entries(layouts)) {
        assert(baseline[name]?.length, "Missing storage baseline for " + name);
        assert.deepEqual(fields.slice(0, baseline[name].length), baseline[name], name + " storage prefix changed");
    }
    const file = evidence(deployment);
    const expected = JSON.parse(readFileSync(join(root, "release", file), "utf8"));
    assert.deepEqual(fingerprints(root, deployment), expected, file + " differs from the compiled templates");
    console.log(file, Object.keys(expected).length, "creation and runtime template pairs match");
}

function build(deployment) {
    const env = {...process.env, FOUNDRY_PROFILE: "default", FOUNDRY_DYNAMIC_TEST_LINKING: String(!deployment)};
    const local = join(homedir(), ".foundry/bin", process.platform === "win32" ? "forge.exe" : "forge");
    const forge = (...args) => execFileSync(existsSync(local) ? local : "forge", args, {cwd: root, env, encoding: "utf8"});
    assert(forge("--version").includes("4072e48705af9d93e3c0f6e29e93b5e9a40caed8"), "Expected Forge 1.7.1 (4072e48)");
    const config = JSON.parse(forge("config", "--json"));
    for (const [key, value] of Object.entries({solc: "0.8.26", dynamic_test_linking: !deployment, via_ir: true,
        evm_version: "cancun", optimizer: true, optimizer_runs: 200, bytecode_hash: "ipfs", cbor_metadata: true,
        out: "out", cache_path: "cache"})) assert.equal(config[key], value, "Unexpected Forge setting " + key);
    assert(!existsSync(join(root, "out")) && !existsSync(join(root, "cache")), "Build requires a fresh extraction");
    forge("build", "src", ...(deployment ? ["script"] : []), "--offline", "--no-auto-detect", "--quiet", "--extra-output", "storageLayout");
    execFileSync(process.execPath, ["script/check-abi.mjs", "--strict"], {cwd: root, stdio: "inherit"});
}

if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) {
    const args = process.argv.slice(2);
    assert(args.every(a => ["--deployment", "--build"].includes(a)) && new Set(args).size === args.length,
        "Usage: node release/verify-build.mjs [--build] [--deployment]");
    verifyFiles();
    const deployment = args.includes("--deployment");
    if (args.includes("--build")) build(deployment);
    verifyBuild(deployment);
}
