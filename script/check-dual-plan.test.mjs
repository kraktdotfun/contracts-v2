import assert from "node:assert/strict";
import test from "node:test";
import {checkFeeDeployment, checkFeeProxy, checkBurner, checkConverter, checkFeePools, checkFeeRoles, checkInkLimits, feePoolsCall, inkFeePools, nameProxyCall} from "./check-dual-plan.mjs";

const address = i => "0x" + i.toString(16).padStart(40, "0");
const encode = args => args.map(a => a.slice(2).padStart(64, "0")).join("");
function fixture() {
    const [deployer, owner, treasury, burner, attributionSigner, socialVerifier, vault, launchRouter, swap, hook, referrals] =
        Array.from({length: 11}, (_, i) => address(i + 1));
    const context = {deployer, owner, socialVerifier, burner, launchRouter, swap, hook, referrals, conversionOperator: address(12)};
    const args = [deployer, hook, referrals, treasury];
    const ledger = {contractAddress: vault, arguments: args, transaction: {from: deployer, input: "0x6000" + encode(args)}};
    const tx = {contractAddress: vault, function: "configureFees(address,address,address,address)",
        arguments: [launchRouter, swap, burner, attributionSigner], transaction: {from: deployer, to: vault}};
    const update = () => { tx.transaction.input = "0x4b1d96ab" + encode(tx.arguments); };
    update();
    return {ledger, tx, context, update, check: () => checkFeeRoles(ledger, tx, context)};
}

test("the vault is a direct deployment and only the burner and converter use proxies", () => {
    const create = contractName => ({contractName, transactionType: "CREATE", transaction: {}});
    const transactions = ["KraktFeeVault", "KraktBurner", "KraktFeeProxy", "KraktFeeConverter", "KraktFeeProxy"].map(create);
    checkFeeDeployment(transactions);
    assert.throws(() => checkFeeDeployment([...transactions, create("KraktFeeProxy")]), /deployment count for KraktFeeProxy/);
    assert.throws(() => checkFeeDeployment(transactions.slice(0, -1)), /deployment count for KraktFeeProxy/);
    assert.throws(() => checkFeeDeployment([...transactions, {...create("KraktFeeProxy"), transactionType: "CREATE2"}]), /deployment count/);
    assert.throws(() => checkFeeProxy(transactions, transactions[0], address(1), address(2), address(3)), /unexpected fee proxy implementation/);
    transactions[0].transactionType = "CREATE2";
    assert.throws(() => checkFeeDeployment(transactions), /direct CREATE for KraktFeeVault/);
});

test("a fee proxy must follow the exact implementation and initialize under the intended governor", () => {
    const logic = {contractName: "KraktFeeConverter", contractAddress: address(15)};
    const args = [logic.contractAddress, address(16), address(17), address(0)];
    const proxy = {transactionType: "CREATE", contractName: "KraktFeeProxy", contractAddress: address(18),
        arguments: [...args], transaction: {input: "0x6000" + encode(args)}};
    const check = () => checkFeeProxy([logic, proxy], logic, args[1], args[2], args[3]);
    assert.equal(check(), proxy);
    for (let i = 0; i < args.length; ++i) {
        proxy.arguments[i] = address(99);
        assert.throws(check, /wrong fee proxy/);
        proxy.arguments[i] = args[i];
    }
    proxy.transaction.input += "00";
    assert.throws(check, /calldata mismatch/);
});

test("fee vault roles match the signed attribution setup with or without ownership offers", () => {
    const {context, check} = fixture();
    assert.deepEqual(check(), {deployer: address(1), owner: address(2), treasury: address(3),
        attributionSigner: address(5), socialVerifier: address(6), conversionOperator: address(12)});
    context.owner = context.deployer;
    assert.equal(check().owner, context.deployer);
});

test("the attribution signer must be independent from fee recipients, the owner and other privileged roles", () => {
    const {tx, update, check} = fixture();
    for (const i of [1, 2, 3, 4, 6, 12]) {
        tx.arguments[3] = address(i);
        update();
        assert.throws(check, /distinct/);
    }
    tx.arguments[3] = "0x90f79bf6eb2c4f870365e785982e1f101e93b906";
    update();
    assert.throws(check, /public test account/);
});

test("reject mismatched constructor data, wrong vault, malformed calldata or reversed routers", () => {
    const {ledger, tx, update, check} = fixture();
    const before = ledger.transaction.input;
    ledger.transaction.input = before.slice(0, -1) + "0";
    assert.throws(check, /constructor calldata mismatch/);
    ledger.transaction.input = before;
    const otherVault = address(15);
    tx.contractAddress = tx.transaction.to = otherVault;
    assert.throws(check, /wrong decoded target/);
    tx.contractAddress = ledger.contractAddress;
    tx.transaction.to = address(12);
    assert.throws(check, /wrong raw target/);
    tx.transaction.to = ledger.contractAddress;
    tx.transaction.input += "00";
    assert.throws(check, /wrong calldata/);
    [tx.arguments[0], tx.arguments[1]] = [tx.arguments[1], tx.arguments[0]];
    update();
    assert.throws(check, /wrong fee routers/);
});

test("vault binds the reviewed converter proxy to the correct quoter and isolated operator", () => {
    const [vault, converter, quoter, operator, proxy] = [7, 13, 14, 12, 16].map(address);
    const create = {contractAddress: converter, arguments: [quoter, operator], transaction: {input: "0x6000" + encode([quoter, operator])}};
    const tx = {contractAddress: vault, function: "setConverter(address)", arguments: [proxy],
        transaction: {to: vault, input: "0xb19337a4" + encode([proxy])}};
    const check = () => checkConverter(create, tx, vault, quoter, {contractAddress: proxy});
    assert.equal(check(), operator);
    create.arguments[0] = operator;
    assert.throws(check, /wrong converter quoter/);
    create.arguments[0] = quoter;
    create.arguments[1] = address(15);
    assert.throws(check, /constructor calldata mismatch/);
    create.arguments[1] = operator;
    tx.transaction.input = "0xb19337a4" + encode([converter]);
    assert.throws(check, /wrong calldata/);
    tx.arguments[0] = converter;
    assert.throws(check, /wrong vault converter/);
});

test("the vault must route to its own burner pinned to the original KRAKT market", () => {
    const {tx, update, check, ledger, context} = fixture();
    const args = [ledger.contractAddress, "0xebadb0ec09651afc67db9038393fc7d3fcba9668", "0xe2bcde55174c5029b88a226743b396ca7cf92f4d"];
    const create = {contractAddress: context.burner, arguments: args, transaction: {input: "0x6000" + encode(args)}};
    const review = () => checkBurner(create, ledger.contractAddress);
    assert.equal(review(), context.burner);
    create.transaction.input += "00";
    assert.throws(review, /constructor calldata mismatch/);
    create.arguments[2] = address(20);
    assert.throws(review, /wrong Ink burner/);
    tx.arguments[2] = address(21);
    update();
    assert.throws(check, /wrong burn destination/);
});

test("automatic Ink conversion limits must use the same rate and valuation source", () => {
    const converter = address(13), valuation = address(14), rate = "500000000000000";
    const encoded = BigInt(rate).toString(16).padStart(64, "0");
    const setup = {contractAddress: converter, function: "configureInk(uint256,address)", arguments: [rate, valuation],
        transaction: {to: converter, input: "0x4512d03d" + encoded + encode([valuation])}};
    const fallback = {contractAddress: valuation, function: "setFallbackRate(address,uint256)", arguments: [address(0), rate],
        transaction: {to: valuation, input: "0x869fbc57" + encode([address(0)]) + encoded}};
    const review = () => checkInkLimits(setup, fallback, converter, valuation);
    review();
    fallback.transaction.input += "00";
    assert.throws(review, /wrong fallback rate calldata/);
    fallback.arguments[1] = "1";
    assert.throws(review, /inconsistent native conversion rate/);
    setup.transaction.input += "00";
    assert.throws(review, /wrong calldata/);
});

test("an unnamed proxy call is named only when its raw calldata is exactly the converter setup", () => {
    const to = "0x" + "11".repeat(20), source = "0x" + "22".repeat(20);
    const input = "0x4512d03d" + (1234n).toString(16).padStart(64, "0") + "0".repeat(24) + source.slice(2);
    const tx = {transactionType: "CALL", contractName: "KraktFeeProxy", contractAddress: to, function: null, arguments: null, transaction: {to, input}};
    const named = nameProxyCall(tx);
    assert.equal(named.function, "configureInk(uint256,address)");
    assert.deepEqual(named.arguments, ["1234", source]);
    const same = change => { const other = {...tx, ...change}; assert.equal(nameProxyCall(other), other); };
    // An upgrade, extra bytes, a dirty address word, another contract or a wrong label are never renamed.
    same({transaction: {to, input: "0xdeadbeef" + input.slice(10)}});
    same({transaction: {to, input: input + "00"}});
    same({transaction: {to, input: input.slice(0, 74) + "1" + input.slice(75)}});
    same({contractName: "KraktSwap"});
    same({function: "upgradeFeeImplementation(address,bytes32)"});
});

test("fee prices use exactly the reviewed dollar coins and pools, set before the conversion limits", () => {
    const valuation = address(14), setup = {transaction: {to: address(13), input: "0x4512d03d"}};
    const call = input => ({transaction: {to: valuation, input}});
    const dollars = ["0xe343167631d89b6ffc58b88d6b7fb0228795491d", "0x0200c29006150606b650577bbe7b6248f58470c1"]
        .map(coin => call("0x3478197e" + encode([coin, address(1)])));
    const pools = inkFeePools.map(row => call(feePoolsCall(...row)));
    const review = calls => checkFeePools(calls, valuation, setup);
    review([...dollars, ...pools, setup, call("0xf2fde38b" + encode([address(2)]))]);
    assert.throws(() => review([dollars[0], ...pools, setup]), /wrong dollar coins/);
    assert.throws(() => review([...dollars, ...pools.slice(1), setup]), /wrong pools/);
    assert.throws(() => review([...dollars, ...pools, pools[0], setup]), /wrong pools/);
    assert.throws(() => review([...dollars, ...pools.slice(0, -1), setup, pools.at(-1)]), /before the conversion limits/);
    assert.throws(() => review([...dollars, ...pools, call("0x12345678"), setup]), /unexpected call/);
    // One pool swapped for another at the same place.
    const [asset, [first, ...rest]] = inkFeePools[0];
    const swapped = call(feePoolsCall(asset, [[address(99), ...first.slice(1)], ...rest]));
    assert.throws(() => review([...dollars, swapped, ...pools.slice(1), setup]), /wrong pools/);
});
