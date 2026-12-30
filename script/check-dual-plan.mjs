// Offline review of an unsigned Foundry deployment plan. No RPC, signing or writes.
// node script/check-dual-plan.mjs <path to the dry-run run-latest.json> [--coins-only]
import assert from "node:assert/strict";
import {readFileSync} from "node:fs";
import {resolve} from "node:path";
import {pathToFileURL} from "node:url";

// Match address, adapter kind and V2 pair fee against the reviewed Ink registry.
const inkVenues = [
    "0x360e68faccca8ca495c1b759fd9eee466db9fb32,1,0",
    "0x640887a9ba3a9c53ed27d0f7e8246a4f933f3424,2,0",
    "0x7660bf2adefc687c22906112ca323d60a00358cf,3,0",
    "0x8e6a9fcd1d638cc760ffba397605fe3355de76d2,6,0",
    "0x04625b046c69577efc40e6c0bb83cdbafab5a55f,3,0",
    "0x31832f2a97fd20664d76cc421207669b55ce4bc0,5,0",
    "0x6e4723a612831afb9f5b2a5ae22723c37aab9560,1,0",
    "0x458c5d5b75ccba22651d2c5b61cb1ea1e0b0f95d,4,3000",
    "0x6c86ab200661512fdbd27da4bb87df15609a2806,4,3000",
    "0x63b54dbbd2dabf89d5c536746e534711f6094199,4,3000",
    "0x8faacd578f247650db8e8d6dea8d4cf0eeee5277,2,0",
];
const weth = "0x4200000000000000000000000000000000000006";
const dual = "0x74e03e9ad1ff837678c6a00cb4dc604cd8ac67889c0b019a0053fa8e8aa22aee";
const inkEntropy = "0xd458261e832415cfd3bae5e416fdf3230ce6f134";
const lower = (value) => String(value).toLowerCase();
const address = (value) => {
    assert.match(lower(value), /^0x[0-9a-f]{40}$/);
    assert.doesNotMatch(lower(value), /^0x0{40}$/);
    return lower(value);
};

const word = value => address(value).slice(2).padStart(64, "0");
const permit2 = "0x000000000022d473030f116ddee9f6b43ac78ba3";
const poolManager = "0x360e68faccca8ca495c1b759fd9eee466db9fb32";
const inkKrakt = "0xebadb0ec09651afc67db9038393fc7d3fcba9668";
const inkV1Market = "0xe2bcde55174c5029b88a226743b396ca7cf92f4d";
const inkV1Ledger = "0x95f8227c06157cc136b573f3827e6b340ee1dd77";
const inkV1Hook = "0xdbb6eae350374ab9c6b5fc65f00b8f3532cd60cc";
const dollars = ["0x2d270e6886d130d724215a266106e6832161eaed", "0xe343167631d89b6ffc58b88d6b7fb0228795491d",
    "0x0200c29006150606b650577bbe7b6248f58470c1"];
// Pin the reviewed asset and vault pairs independently from Deploy.s.sol.
const wrappers = [
    ["0x8ad3c73f833d3f9a523ab01476625f269aeb7cf0", "0xc3fdbe3a68ee5de461d30415a8165cf9aefe1171"],
    ["0x9d275685dc284c8eb1c79f6aba7a63dc75ec890a", "0x943bf64d566c32a2bcd41ac92fb63c111cc9de8f"],
    ["0xc845b2894dbddd03858fd2d643b4ef725fe0849d", "0xa8ddb5cd96b5222afe198316e9a57caa642850d5"],
    ["0x68fa48b1c2fe52b3d776e1953e0e782b5044ce28", "0x8e2eed8b8b5e13ea7bf38e50d7821d2c57309072"],
    ["0x90a2a4c76b5d8c0bc892a69ea28aa775a8f2dd48", "0xe7e553cd128f0011777323a0b44a7b96ea1cb540"],
    ["0xa753a7395cae905cd615da0b82a53e0560f250af", "0x4c1ae29c159838fc1b224636e28e086eb69101f7"],
];
// Pools allowed to price fee sales, pinned independently from Deploy.s.sol and in the same order.
// A pool address with its two coins, or a v4 pool as [coin, coin, fee, tick spacing, hook].
const native = "0x" + "0".repeat(40);
const [usdc, usdg, usdt0] = dollars;
const [tsla, aapl, nvda, spcx, spy, qqq] = wrappers.map(pair => pair[1]);
const bridges = [...dollars, spy];
const btc = "0x73e0c0d45e048d25fc26fa3159b0aa04bfa4db98", hype = "0xad09cd20e513e4d8cb78036f77ab9afde8555929";
const dynamicHook = "0xe449e013004db4a5681e9622ca10c5ba0ea610cc";
const hooked = (a, b) => [native, a, b, 0x800000, 1, dynamicHook];
const plain = (a, b, fee, spacing) => [native, a, b, fee, spacing, native];
const pool = (at, a, b) => [at, a, b, 0, 0, native];
export const inkFeePools = [
    [native, [hooked(usdt0, weth), pool("0x63469b9532e95c3a269d3070a31cf9f5c23204e7", usdt0, weth), hooked(usdc, weth),
        plain(native, usdc, 3000, 60), pool("0x581307abf9eb238c04b3e83de5a53c5d1b144ec7", usdc, weth)]],
    [btc, [hooked(usdt0, btc), pool("0xf3c750ea813ee9e71f801d68a668fcf9f980f5f4", usdt0, btc),
        pool("0x73e9f7eca69d7f2f93477757c4a8f34b8f088d0c", weth, btc)]],
    [hype, [plain(usdc, hype, 2500, 25)]],
    [spy, [hooked(usdg, spy), pool("0x06fb000fe9c6505eb3b2cdf52445d8c7d5690f47", usdg, spy)]],
    [qqq, [hooked(usdg, qqq)]],
    [tsla, [hooked(spy, tsla), pool("0x09444cbdff5cd4437150a1f26865a3ed85d8ed5e", usdg, tsla)]],
    [spcx, [hooked(spy, spcx), pool("0xdf1531451f6d97f847b27fac671738d113db1406", usdg, spcx)]],
    [nvda, [hooked(spy, nvda)]],
    [aapl, [pool("0x8986bb68391ad5b0afd7605e8075b273ca0189d6", usdg, aapl)]],
];
const hex = value => BigInt(value).toString(16).padStart(64, "0");
/** Raw calldata of setFeePools, with each pair of coins in pool order. */
export function feePoolsCall(asset, pools) {
    const words = pools.map(([at, a, b, ...rest]) => [at, ...(BigInt(a) < BigInt(b) ? [a, b] : [b, a]), ...rest].map(hex).join(""));
    return "0x4d1d00dd" + hex(asset) + hex(64) + hex(pools.length) + words.join("");
}
const publicAccounts = new Set([
    "0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266", "0x70997970c51812dc3a010c7d01b50e0d17dc79c8",
    "0x3c44cdddb6a900fa2b585dd299e03d12fa4293bc", "0x90f79bf6eb2c4f870365e785982e1f101e93b906",
    "0x15d34aaf54267db7d7c367839aaf71a00a2c6a65", "0x9965507d1a55bcc2695c58ba16fb37d819b0a4dc",
    "0x976ea74026e726554db657fa54763abd0c3a0aa9", "0x14dc79964da2c08b23698b3d3cc7ca32193d9955",
    "0x23618e81e3f5cdf7f54c3d65f7fbc0abff5b21e8", "0xa0ee7a142d267c1f36714e4a8f75612f20a79720"
]);

// Restrict raw calls to each fee-sensitive target, even if a plan omits or spoofs the decoded function.
const configure = "configureFees(address,address,address,address)";
const bindConverter = "setConverter(address)";
const transfer = "transferOwnership(address)";
const bridge = "setFeeBridge(address,bool)";
const feeHook = "setFeeHook(address,bool)";
const wrapper = "setFeeWrapper(address,address)";
const configureInk = "configureInk(uint256,address)";
const configureV3 = "configureV3(address,address)";
const selectors = new Map([
    [configure, "0x4b1d96ab"], [bindConverter, "0xb19337a4"], [transfer, "0xf2fde38b"],
    ["configure(address,address)", "0xe470d5cf"], ["setTrustedRouter(address,bool)", "0xc64f5351"],
    ["setVenue(address,uint8,uint24)", "0xc2f1c669"], ["setChargesPlatformFee(address,bool)", "0x6a54c752"],
    ["setSettings(bool,bool)", "0x4c01d2b1"],
    [bridge, "0x61dcd82c"], [feeHook, "0xb030854c"], [wrapper, "0x62c63e53"], [configureInk, "0x4512d03d"], [configureV3, "0x7ce6f7bb"],
]);

function checkCall(tx, target, signature) {
    assert.equal(tx.function, signature, "unexpected function");
    assert.equal(address(tx.contractAddress), target, "wrong decoded target for " + signature);
    assert.equal(address(tx.transaction.to), target, "wrong raw target for " + signature);
    const types = signature.slice(signature.indexOf("(") + 1, -1).split(",");
    assert.equal(tx.arguments.length, types.length, "wrong argument count for " + signature);
    const words = tx.arguments.map((value, i) => {
        if (types[i] === "address") return word(value);
        if (types[i] === "bool") assert(["false", "true"].includes(value), "invalid flag");
        else assert.match(String(value), /^\d+$/);
        return BigInt(value === "true" ? 1 : value === "false" ? 0 : value).toString(16).padStart(64, "0");
    });
    assert.equal(lower(tx.transaction.input), selectors.get(signature) + words.join(""), "wrong calldata for " + signature);
}

/** The vault is deployed directly. Only the burner and converter get fee proxies. */
export function checkFeeDeployment(transactions) {
    const deployments = transactions.filter(t => t.transactionType === "CREATE" || t.transactionType === "CREATE2");
    for (const [name, count] of [["KraktFeeVault", 1], ["KraktBurner", 1], ["KraktFeeConverter", 1], ["KraktFeeProxy", 2]]) {
        const matches = deployments.filter(t => t.contractName === name);
        assert.equal(matches.length, count, "unexpected deployment count for " + name);
        assert(matches.every(t => t.transactionType === "CREATE" && t.transaction.to == null), "expected direct CREATE for " + name);
    }
}

/** Confirm the stable proxy address and every initialization argument independently of decoded labels. */
export function checkFeeProxy(transactions, logic, factory, first, second) {
    const index = transactions.indexOf(logic);
    assert(index !== -1 && ["KraktBurner", "KraktFeeConverter"].includes(logic.contractName), "unexpected fee proxy implementation");
    const tx = transactions[index + 1];
    assert(tx?.transactionType === "CREATE" && tx.contractName === "KraktFeeProxy", "fee implementation must be followed by its proxy");
    const args = [address(logic.contractAddress), address(factory), lower(first), lower(second)];
    assert.deepEqual(tx.arguments.map(lower), args, "wrong fee proxy governor, implementation or initialization");
    assert(lower(tx.transaction.input).endsWith(args.map(hex).join("")), "fee proxy constructor calldata mismatch");
    assert.notEqual(address(tx.contractAddress), address(logic.contractAddress), "proxy cannot be its own logic");
    return tx;
}

export function checkBurner(create, vault) {
    assert.deepEqual(create.arguments.map(address), [vault, inkKrakt, inkV1Market], "wrong Ink burner wiring");
    assert(lower(create.transaction.input).endsWith(create.arguments.map(word).join("")), "burner constructor calldata mismatch");
    return address(create.contractAddress);
}

/** Forge leaves a call through a fee proxy unnamed. Name only the converter setup, from exact raw calldata.
 * Any other unnamed call stays unnamed, so the plan check refuses it. */
export function nameProxyCall(tx) {
    if (tx.transactionType !== "CALL" || tx.contractName !== "KraktFeeProxy" || tx.function != null) return tx;
    const match = /^0x4512d03d([0-9a-f]{64})0{24}([0-9a-f]{40})$/.exec(lower(tx.transaction.input));
    return match ? {...tx, function: configureInk, arguments: [BigInt("0x" + match[1]).toString(), "0x" + match[2]]} : tx;
}

export function checkInkLimits(setup, fallback, converter, valuation) {
    checkCall(setup, converter, configureInk);
    const [rate, source] = setup.arguments;
    assert.equal(address(source), valuation, "wrong Ink converter valuation");
    assert(BigInt(rate) > 0n && BigInt(rate) < (1n << 256n), "invalid native conversion rate");
    assert.equal(fallback.function, "setFallbackRate(address,uint256)");
    assert.equal(address(fallback.contractAddress), valuation);
    assert.equal(address(fallback.transaction.to), valuation);
    assert.deepEqual(fallback.arguments.map(lower), ["0x" + "0".repeat(40), lower(rate)], "inconsistent native conversion rate");
    assert.equal(lower(fallback.transaction.input), "0x869fbc57" + "0".repeat(64) + BigInt(rate).toString(16).padStart(64, "0"),
        "wrong fallback rate calldata");
}

/** Require the complete ordered price-source configuration, including dollar coins and pools, by raw calldata. */
export function checkFeePools(calls, valuation, setup) {
    const own = calls.filter(tx => lower(tx.transaction.to) === valuation);
    const inputs = selector => own.map(tx => lower(tx.transaction.input)).filter(input => input.startsWith(selector));
    assert.deepEqual(inputs("0x3478197e"), [usdg, usdt0].map(coin => "0x3478197e" + word(coin) + hex(1)), "wrong dollar coins for fee prices");
    assert.deepEqual(inputs("0x4d1d00dd"), inkFeePools.map(row => feePoolsCall(...row)), "wrong pools for fee prices");
    const known = ["0x3478197e", "0x4d1d00dd", "0x869fbc57", selectors.get(transfer), selectors.get(configureV3)];
    for (const tx of own) {
        const selector = lower(tx.transaction.input).slice(0, 10);
        assert(known.includes(selector), "unexpected call to the price source");
        assert(selector === selectors.get(transfer) || calls.indexOf(tx) < calls.indexOf(setup), "price settings must come before the conversion limits");
    }
}

export function checkConverter(converter, binding, vault, quoter, proxy) {
    const target = address(proxy.contractAddress);
    assert.equal(converter.arguments.length, 2, "expected converter quoter and operator");
    assert.equal(address(converter.arguments[0]), quoter, "wrong converter quoter");
    assert(lower(converter.transaction.input).endsWith(converter.arguments.map(word).join("")), "converter constructor calldata mismatch");
    checkCall(binding, vault, bindConverter);
    assert.equal(address(binding.arguments[0]), target, "wrong vault converter");
    return address(converter.arguments[1]);
}

export function checkFeeRoles(ledger, tx, {deployer, owner, socialVerifier, launchRouter, swap, hook, referrals, conversionOperator, burner}) {
    const vault = address(ledger.contractAddress);
    assert.equal(ledger.arguments.length, 4, "expected four fee vault addresses");
    const treasury = address(ledger.arguments[3]);
    assert.deepEqual(ledger.arguments.map(address), [deployer, hook, referrals, treasury], "wrong fee vault wiring");
    assert(lower(ledger.transaction.input).endsWith(ledger.arguments.map(word).join("")), "vault constructor calldata mismatch");
    checkCall(tx, vault, configure);
    const [launch, exchange, buyback, attributionSigner] = tx.arguments.map(address);
    assert.deepEqual([launch, exchange], [launchRouter, swap], "wrong fee routers");
    assert.equal(buyback, burner, "wrong burn destination");
    const roles = [treasury, attributionSigner, socialVerifier, address(conversionOperator)];
    assert.equal(new Set([...roles, deployer, owner]).size, owner === deployer ? 5 : 6, "fee roles must be distinct");
    for (const role of [...roles, deployer, owner]) assert(!publicAccounts.has(role), "public test account in deployment");
    for (const role of roles) assert(![vault, hook, launch, exchange, referrals, burner].includes(role), "fee roles must be distinct from protocol contracts");
    return {treasury, attributionSigner, conversionOperator, socialVerifier, deployer, owner};
}

export function checkPlan(plan, coinsOnly = false) {
    assert.equal(Number(plan.chain), 57073, "wrong chain");
    assert.equal(plan.receipts?.length, 0, "expected a dry run");
    const transactions = plan.transactions.map(nameProxyCall);
    checkFeeDeployment(transactions);
    const calls = (name) => transactions.filter(t => t.function?.startsWith(name + "("));
    const created = (name) => transactions.filter(t => t.transactionType === "CREATE" && t.contractName === name);
    const exactlyOne = (name) => {
        const found = created(name);
        assert.equal(found.length, 1, "expected one " + name);
        address(found[0].contractAddress);
        return found[0];
    };
    const factory = exactlyOne("KraktFactory");
    const registry = exactlyOne("KraktRegistry");
    const ledger = exactlyOne("KraktFeeVault");
    const governor = address(factory.contractAddress);
    const vault = address(ledger.contractAddress);
    const router = exactlyOne("KraktSwap");
    const swap = address(router.contractAddress);
    const launch = exactlyOne("KraktRouter");
    const launchRouter = address(launch.contractAddress);
    const referrals = address(exactlyOne("KraktReferrals").contractAddress);
    const market = address(exactlyOne("KraktMarket").contractAddress);
    const adapter = address(exactlyOne("KraktLiquidity").contractAddress);
    const quoter = exactlyOne("KraktSwapQuoter");
    const hooks = transactions.filter(t => t.transactionType === "CREATE2" && t.contractName === "KraktHook");
    assert.equal(hooks.length, 1, "expected one Krakt hook");
    const hook = address(hooks[0].contractAddress);
    const deployer = address(ledger.transaction.from);
    const transfers = calls("transferOwnership");
    const owner = transfers.length ? address(transfers[0].arguments[0]) : deployer;
    const socialVerifier = address(exactlyOne("KraktCommunityRewards").arguments[4]);
    assert.deepEqual(router.arguments.map(address), [deployer, hook, vault, weth, permit2, vault], "wrong swap fee or vault wiring");
    const lock = address(exactlyOne("KraktLock").contractAddress);
    assert.deepEqual(launch.arguments.map(address), [governor, market, poolManager, referrals, lock, adapter], "wrong launch router wiring");
    const tokenWiring = [governor, adapter, poolManager, hook, vault, launchRouter];
    assert.deepEqual(exactlyOne("KraktTokenDeployer").arguments.map(address), tokenWiring, "wrong token deployer wiring");
    if (!coinsOnly) assert.deepEqual(exactlyOne("Krakt404Deployer").arguments.map(address), [market, ...tokenWiring, lock], "wrong 404 deployer wiring");
    assert.deepEqual(exactlyOne("KraktLens").arguments.map(address), [market, vault, referrals], "wrong market lens wiring");
    assert.deepEqual(exactlyOne("KraktProfileLens").arguments.map(address), [market, vault, lock], "wrong profile lens wiring");
    assert.equal(address(quoter.arguments[0]), swap, "quoter mismatch");
    for (const module of [...created("KraktCommunityRewards"), ...created("KraktProjectModule"), ...created("KraktDualProjectModule")]) {
        assert.deepEqual(module.arguments.slice(0, 5).map(address), [market, hook, vault, adapter, socialVerifier], "wrong module wiring");
    }
    const fees = calls("configureFees");
    assert.equal(fees.length, 1, "expected one fee configuration");
    assert.equal(transactions[transactions.indexOf(router) + 1], fees[0], "fees must be configured immediately after swap deployment");
    const converter = exactlyOne("KraktFeeConverter");
    const bindings = calls("setConverter");
    assert.equal(bindings.length, 1, "expected one fee converter binding");
    assert.equal(transactions[transactions.indexOf(quoter) + 1], converter, "converter must follow quoter");
    const converterProxy = checkFeeProxy(transactions, converter, governor, converter.arguments[1], native);
    const conversion = address(converterProxy.contractAddress);
    assert.equal(transactions[transactions.indexOf(converterProxy) + 1], bindings[0], "vault must bind converter proxy on deployment");
    const conversionOperator = checkConverter(converter, bindings[0], vault, address(quoter.contractAddress), converterProxy);
    const burnerLogic = exactlyOne("KraktBurner");
    checkBurner(burnerLogic, vault);
    const burner = address(checkFeeProxy(transactions, burnerLogic, governor, native, native).contractAddress);
    const recipients = checkFeeRoles(ledger, fees[0], {
        deployer, owner, socialVerifier, launchRouter, swap, hook, referrals, conversionOperator, burner
    });
    const deployed = new Set();
    for (const tx of transactions) {
        if (["CREATE", "CREATE2"].includes(tx.transactionType)) {
            const target = address(tx.contractAddress);
            assert(!Object.values(recipients).includes(target), "protocol contract assigned a deployment role");
            assert(![inkV1Market, inkV1Hook, inkV1Ledger, inkKrakt, poolManager].includes(target), "historical contract marked as deployed");
            assert(!deployed.has(target), "duplicate deployment address");
            deployed.add(target);
        } else {
            // V1, KRAKT and all external accounts are read only during deployment.
            assert(deployed.has(address(tx.transaction.to)), "call outside the new V2 deployment");
        }
    }
    const allowed = new Map([
        [vault, [configure, bindConverter, transfer]], [referrals, [transfer]],
        // Both services follow vault ownership. Only the pinned Ink configuration is permitted.
        [conversion, [configureInk]], [burner, []],
        ...[burnerLogic, converter].map(t => [address(t.contractAddress), []]),
        [swap, ["setVenue(address,uint8,uint24)", "setChargesPlatformFee(address,bool)", bridge, feeHook, wrapper, transfer]],
        [hook, ["configure(address,address)", "setTrustedRouter(address,bool)", transfer]],
    ]);
    if (!coinsOnly) {
        const drop = exactlyOne("KraktDropFactory");
        assert.deepEqual(drop.arguments.map(address), [deployer, vault, hook, inkEntropy], "wrong drop fee vault or wiring");
        allowed.set(address(drop.contractAddress), ["setSettings(bool,bool)", transfer]);
        const nftMarket = exactlyOne("KraktNftMarket");
        assert.deepEqual(nftMarket.arguments.map(address), [deployer, vault, address("0x4200000000000000000000000000000000000006")], "wrong NFT market vault or WETH");
        allowed.set(address(nftMarket.contractAddress), [transfer]);
    }
    for (const tx of transactions) {
        assert.equal(address(tx.transaction.from), deployer, "unexpected deployment sender");
        assert.notEqual(tx.contractName, "KraktFeeSplit", "obsolete splitter deployment");
        const target = lower(tx.transaction.to);
        if (allowed.has(target)) {
            assert(allowed.get(target).includes(tx.function), "unexpected fee-sensitive call");
            checkCall(tx, target, tx.function);
        }
    }
    const hookConfig = calls("configure").filter(t => lower(t.contractAddress) === hook);
    assert.equal(hookConfig.length, 1, "expected one hook configuration");
    checkCall(hookConfig[0], hook, "configure(address,address)");
    assert.deepEqual(hookConfig[0].arguments.map(address), [vault, adapter], "wrong hook vault or adapter");
    const on = (name, target) => calls(name).map(t => {
        checkCall(t, target, t.function);
        return t.arguments.map(lower);
    });
    const trusted = [launchRouter, swap, ...created("KraktOrders").map(t => address(t.contractAddress))];
    assert.deepEqual(on("setTrustedRouter", hook).map(a => a.join(",")).sort(),
        trusted.map(a => a + ",true").sort(), "unexpected trusted router configuration");
    assert.deepEqual(on("setVenue", swap).map(a => a.join(",")).sort(), [...inkVenues].sort(), "wrong Ink venues");
    assert.deepEqual(on("setChargesPlatformFee", swap).map(a => a.join(",")).sort(), [
        hook + ",true", inkV1Hook + ",true"
    ].sort(), "missing Krakt hook protection");
    assert.deepEqual(on("setFeeBridge", swap), bridges.map(token => [token, "true"]), "wrong Ink bridges");
    assert.deepEqual(on("setFeeHook", swap), [[dynamicHook, "true"]], "wrong hooks allowed for fee sales");
    assert.deepEqual(on("setFeeWrapper", swap), wrappers, "wrong Ink stock wrappers");
    const setups = calls("configureInk"), rates = calls("setFallbackRate");
    assert.equal(setups.length, 1, "expected one Ink configuration");
    assert.equal(rates.length, 1, "expected one native valuation");
    const valuation = address(exactlyOne("PoolDiscoveryValuation").contractAddress);
    checkInkLimits(setups[0], rates[0], conversion, valuation);
    checkFeePools(transactions.filter(t => t.transaction.to), valuation, setups[0]);
    for (const call of [...calls("setFeeBridge"), ...calls("setFeeHook"), ...calls("setFeeWrapper")]) {
        assert(transactions.indexOf(call) > transactions.indexOf(bindings[0]) && transactions.indexOf(call) < transactions.indexOf(setups[0]),
            "Ink routes must precede conversion limits");
    }
    const pauses = calls("setLaunchesPaused");
    // Registration completes before public launch access opens.
    assert.equal(pauses.length, 2, "unexpected launch pause changes");
    for (const pause of pauses) assert.equal(address(pause.contractAddress), address(factory.contractAddress));
    assert.deepEqual(pauses.map(pause => pause.arguments), [["true"], ["false"]]);
    const opened = transactions.indexOf(pauses[1]);
    assert(transactions.slice(opened + 1).every(t => lower(t.function).startsWith("transferownership(")), "launches open before the deployment is complete");
    assert.deepEqual(calls("setSocialLaunchEnabled").map(t => [address(t.contractAddress), ...t.arguments]),
        [[address(factory.contractAddress), "true"]], "social launches must be open");
    const drops = calls("setSettings").filter(t => t.contractName === "KraktDropFactory");
    assert.equal(drops.length, coinsOnly ? 0 : 1, "unexpected drop settings");
    if (!coinsOnly) {
        checkCall(drops[0], address(exactlyOne("KraktDropFactory").contractAddress), "setSettings(bool,bool)");
        assert.deepEqual(drops[0].arguments, ["false", "true"], "drops and packs must be open");
    }
    const rows = calls("setTokenType");
    assert.equal(rows.length, coinsOnly ? 3 : 6);
    // Check the raw setTokenType(bytes32,(address,uint16,uint8,uint8,bool,bool,address))
    // calls as well. A stale decoded label must never hide a different key or flag.
    const typeSelector = "0x5a2420ed";
    const target = address(registry.contractAddress);
    const encoded = transactions.filter(t => lower(t.transaction?.to) === target && lower(t.transaction?.input).startsWith(typeSelector));
    assert.equal(encoded.length, rows.length, "unexpected number of registry calls");
    for (const row of rows) {
        assert.equal(address(row.contractAddress), target);
        assert(encoded.includes(row), "wrong type selector or destination");
        const [key, tuple] = row.arguments.map(lower);
        assert.match(key, /^0x[0-9a-f]{64}$/);
        const fields = tuple.slice(1, -1).split(/,\s*/);
        assert.equal(fields.length, 7);
        const words = fields.map(value => {
            assert.match(value, /^(?:true|false|0x[0-9a-f]{40}|[0-9]+)$/);
            return BigInt(value === "true" ? 1 : value === "false" ? 0 : value).toString(16).padStart(64, "0");
        });
        assert.equal(lower(row.transaction.input), typeSelector + key.slice(2) + words.join(""), "registry calldata mismatch");
    }
    const types = new Map(rows.map(t => [lower(t.arguments[0]), lower(t.arguments[1]).slice(1, -1).split(/,\s*/)]));
    assert.equal(types.size, rows.length, "duplicate type registration");
    // Require the exact base keys in both profiles. A replacement can keep the count unchanged.
    const baseTypes = [
        "0x72da6bfc1a83faef7cccde0ed449e023dc7b25f0ed855505a6a331fa6870fc67", // Unified
        "0x01eb47bb2e2d5e48a94c59a5fd9b852e087bcc320e75dd7480fdfdab9bb915d7", // Memecoin
        "0xe2ec318d382fb92c9ca630d6da0c0a6f5fe42df6f2d1a58dcf61bd462ec749e9", // Project
    ];
    for (const id of baseTypes) assert(types.has(id), "missing base launch type");
    const nftRoles = ["KraktDualNft", "KraktDualProjectModule", "KraktDropFactory", "KraktNftMarket", "Krakt404Deployer", "Krakt404Nft", "KraktCoinNft"];
    if (coinsOnly) {
        for (const role of nftRoles) assert.equal(created(role).length, 0, "unexpected " + role);
        assert(!types.has(dual), "unexpected Dual registration");
    } else {
        for (const role of nftRoles) exactlyOne(role);
        const controller = exactlyOne("KraktDualNft");
        const module = exactlyOne("KraktDualProjectModule");
        const hooks = lower(module.arguments.at(-1)).slice(1, -1).split(/,\s*/);
        assert.equal(address(controller.arguments[1]), inkEntropy, "wrong Entropy address");
        assert.equal(address(controller.arguments[0]), address(exactlyOne("KraktMarket").contractAddress));
        assert.equal(address(hooks[2]), address(controller.contractAddress));
        assert.deepEqual(types.get(dual), [
            address(module.contractAddress), "100", "14", "4", "false", "true", address(exactlyOne("KraktTokenDeployer").contractAddress)
        ], "incorrect Dual module, fees, access or deployer");
        const otherNfts = [
            "0x9312196025c58a0e76ec7ac0e5804a66a8985350032ab666368571a3a3c95660",
            "0x6880e989f848aa31a1abcff3dea04b1b11dec9ff10df9fcad196e3ca862fa6bf",
        ];
        for (const id of otherNfts) assert(types.has(id), "missing NFT launch type");
    }
    for (const fields of types.values()) assert.deepEqual(fields.slice(4, 6), ["false", "true"], "a launch type is not open to everyone");
    if (transfers.length) {
        assert.notEqual(owner, deployer, "ownership handoff to deployer");
        const expected = [address(factory.contractAddress), market, address(registry.contractAddress),
            address(exactlyOne("PoolDiscoveryValuation").contractAddress), hook, referrals, vault, swap];
        if (!coinsOnly) expected.push(address(exactlyOne("KraktDropFactory").contractAddress), address(exactlyOne("KraktNftMarket").contractAddress));
        assert.deepEqual(transfers.map(t => address(t.contractAddress)).sort(), expected.sort(), "incomplete ownership handoff");
        for (const tx of transfers) {
            checkCall(tx, address(tx.contractAddress), transfer);
            assert.equal(address(tx.arguments[0]), owner, "different pending owners");
        }
    }
    return {chainId: 57073, transactions: transactions.length, registrations: types.size, ownershipOffers: transfers.length,
        swapVenues: inkVenues.length, bridges: bridges.length, wrappers: wrappers.length, feePools: inkFeePools.reduce((n, [, pools]) => n + pools.length, 0), vault, conversion, burner, recipients, launches: "open", nfts: coinsOnly ? "absent" : "open"};
}

if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) {
    const [, , file, mode] = process.argv;
    if (!file || (mode && mode !== "--coins-only")) throw Error("Expected a dry-run JSON path and optional --coins-only");
    console.log(checkPlan(JSON.parse(readFileSync(file, "utf8")), mode === "--coins-only"));
}
