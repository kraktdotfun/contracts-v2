// Run only against unsigned local plan files. No key, RPC or transaction submission.
import assert from "node:assert/strict";
import {createHash} from "node:crypto";
import {readFileSync} from "node:fs";
import {checkPlan} from "../script/check-dual-plan.mjs";

import {verifyFiles} from "./verify-build.mjs";

verifyFiles();
// Compare the creation code before constructor arguments, excluding the CREATE2 salt.
// Decoded constructor arguments and call metadata still require their own review.
const templates = new Map(Object.entries(JSON.parse(readFileSync(new URL("./deployment-bytecode.json", import.meta.url), "utf8")))
    .map(([target, info]) => [target.split(":")[1], info]));
// Constructors where each argument occupies one ABI address word.
const addressArguments = new Map([
    ["KraktFeeVault", 4], ["KraktFeeProxy", 4], ["KraktReferrals", 1], ["KraktSwap", 6], ["KraktSwapQuoter", 1],
    ["KraktRouter", 6], ["KraktDropFactory", 4], ["KraktNftMarket", 3], ["KraktFeeConverter", 2], ["KraktBurner", 3],
    ["KraktTokenDeployer", 6], ["Krakt404Deployer", 8], ["KraktLens", 3], ["KraktProfileLens", 3],
]);
function checkCreation(plan) {
    let count = 0;
    for (const tx of plan.transactions) {
        if (!["CREATE", "CREATE2"].includes(tx.transactionType)) continue;
        const info = templates.get(tx.contractName);
        assert(info, "unexpected contract " + tx.contractName);
        const start = tx.transactionType === "CREATE2" ? 66 : 2;
        const input = tx.transaction.input;
        assert.match(input, /^0x(?:[0-9a-fA-F]{2})+$/);
        const code = Buffer.from(input.slice(start, start + 2 * info.initBytesBeforeArguments), "hex");
        assert.equal(code.length, info.initBytesBeforeArguments);
        assert.equal(createHash("sha256").update(code).digest("hex"), info.creationTemplateSHA256,
            tx.contractName + " creation code does not match reviewed template");
        if (addressArguments.has(tx.contractName)) {
            assert.equal(tx.arguments.length, addressArguments.get(tx.contractName), "wrong argument count for " + tx.contractName);
            if (["KraktFeeVault", "KraktReferrals", "KraktSwap", "KraktDropFactory", "KraktNftMarket"].includes(tx.contractName)) {
                assert.equal(tx.arguments[0].toLowerCase(), tx.transaction.from.toLowerCase(), "wrong initial owner for " + tx.contractName);
            }
            const words = tx.arguments.map(a => {
                assert.match(a, /^0x[0-9a-fA-F]{40}$/);
                return a.slice(2).toLowerCase().padStart(64, "0");
            });
            assert.equal(input.slice(start + 2 * info.initBytesBeforeArguments).toLowerCase(), words.join(""),
                tx.contractName + " raw constructor arguments disagree with the plan");
        }
        if (["KraktCommunityRewards", "KraktProjectModule", "KraktDualProjectModule"].includes(tx.contractName)) {
            // The first five words bind the market, hook, vault, adapter and social verifier. Fixed-size tool arrays occupy three words.
            const args = input.slice(start + 2 * info.initBytesBeforeArguments).toLowerCase();
            assert.equal(args.length, 64 * (tx.contractName === "KraktCommunityRewards" ? 8 : 10));
            const expected = tx.arguments.slice(0, 5).map(x => x.slice(2).toLowerCase().padStart(64, "0")).join("");
            assert.equal(args.slice(0, 5 * 64), expected, tx.contractName + " fee or social verifier wiring mismatch");
        }
        count++;
    }
    return count;
}

const paths = process.argv.slice(2);
assert(paths.length === 2 && paths[0] !== paths[1], "Supply NFT-inclusive and coin-only unsigned plans, in that order");
let recipients;
for (const [index, file] of paths.entries()) {
    const plan = JSON.parse(readFileSync(file, "utf8"));
    const result = checkPlan(plan, index === 1);
    if (recipients) assert.deepEqual(result.recipients, recipients, "fee or ownership roles differ between profiles");
    recipients = result.recipients;
    console.log(result, checkCreation(plan), "creation templates matched");
}
