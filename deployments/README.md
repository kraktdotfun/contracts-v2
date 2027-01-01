# Ink mainnet deployments

[Krakt V2](../README.md) · Chain ID `57073` · [Machine-readable registry](57073.json)

The deployment covers blocks [65,115,257](https://explorer.inkonchain.com/block/65115257) through [65,115,483](https://explorer.inkonchain.com/block/65115483). This page lists the 29 contracts that Krakt uses. The [v2.0.0 record](https://github.com/kraktdotfun/contracts-v2/blob/v2.0.0/deployments/README.md) lists everything created in that deployment.

Use the `KRAKT_BURNER` and `FEE_CONVERTER` proxy addresses for calls. The corresponding implementation addresses describe the original deployment. Check the current implementation before integrating.

## Direct deployments

| Role | Contract | Address | Block |
| --- | --- | --- | --- |
| `KRAKT_HOOK` | [KraktHook](../src/market/KraktHook.sol) | [`0x6d1ae4baf0157054eca7eda1cc6cacc8a0dda0cc`](https://explorer.inkonchain.com/address/0x6d1ae4baf0157054eca7eda1cc6cacc8a0dda0cc) | [65115307](https://explorer.inkonchain.com/tx/0xa4d2831740825aa5bc29442fc2fceb082a5cdbc3a14ecf473dd5863d4d9f7361) |
| `LAUNCH_FACTORY` | [KraktFactory](../src/core/KraktFactory.sol) | [`0x5a239ce6ab6909983347139bc8f07b462129e849`](https://explorer.inkonchain.com/address/0x5a239ce6ab6909983347139bc8f07b462129e849) | [65115257](https://explorer.inkonchain.com/tx/0x6b939e1dad62ee97780124ab78aff8004dd633f0e33dd6e170a18362139542b6) |
| `MARKET_CORE` | [KraktMarket](../src/core/KraktMarket.sol) | [`0xf8dea3af2ab0582071ad980b98c9a128f19d6f01`](https://explorer.inkonchain.com/address/0xf8dea3af2ab0582071ad980b98c9a128f19d6f01) | [65115262](https://explorer.inkonchain.com/tx/0xae0d5f58d7272cca72635921a1202b5f4881e366a94ee4f25e9abb044ad8bb77) |
| `LAUNCH_REGISTRY` | [KraktRegistry](../src/core/KraktRegistry.sol) | [`0x14428c22654b9260ad29ec5187fdc6c0496a0d08`](https://explorer.inkonchain.com/address/0x14428c22654b9260ad29ec5187fdc6c0496a0d08) | [65115265](https://explorer.inkonchain.com/tx/0xf061efbb0d35a85f9bb3418e03b819a2395cb637c5acc4797a5d138d7304cdab) |
| `VALUATION` | [PoolDiscoveryValuation](../src/launch/PoolDiscoveryValuation.sol) | [`0x91431326046ae2038b2b6fbc024680d1b35965be`](https://explorer.inkonchain.com/address/0x91431326046ae2038b2b6fbc024680d1b35965be) | [65115268](https://explorer.inkonchain.com/tx/0xa55a8cf0b17f1fc8e46d6583e24ccf0b9095f879f2e40931f18a0bf8523b0d48) |
| `CURVES` | [LaunchCurve](../src/launch/LaunchCurve.sol) | [`0x489a8e22c591cfd8524c148e0cb191137aca15ce`](https://explorer.inkonchain.com/address/0x489a8e22c591cfd8524c148e0cb191137aca15ce) | [65115305](https://explorer.inkonchain.com/tx/0xa4a66ec13d32c6e6f7d1947d3440d351c666d609684b2acb8dda40635b329994) |
| `V4_ADAPTER` | [KraktLiquidity](../src/market/KraktLiquidity.sol) | [`0x2922772bf5f4e07a9b95cdefb9efe1607a816793`](https://explorer.inkonchain.com/address/0x2922772bf5f4e07a9b95cdefb9efe1607a816793) | [65115309](https://explorer.inkonchain.com/tx/0xa38536279ebb40f170adcf55a93559aed4cd81859c1a0a6e25729b395adc7529) |
| `REFERRALS` | [KraktReferrals](../src/fees/KraktReferrals.sol) | [`0xfa5b0365aed480f00f40826d0855003d7e0d6d1f`](https://explorer.inkonchain.com/address/0xfa5b0365aed480f00f40826d0855003d7e0d6d1f) | [65115311](https://explorer.inkonchain.com/tx/0x0403642d3340580e920c7d1b97c1d2b817c9cdca19b9fb604d8bc4ebed028ebf) |
| `FEE_LEDGER` | [KraktFeeVault](../src/fees/KraktFeeVault.sol) | [`0xd055d63e33e5416bf736e47af6a095d9de25242a`](https://explorer.inkonchain.com/address/0xd055d63e33e5416bf736e47af6a095d9de25242a) | [65115313](https://explorer.inkonchain.com/tx/0x5ed350f8db5ebb8e2c86e2f69fa2646324f4a31778a6928a747f540e6a6a2372) |
| `CREATOR_LOCK` | [KraktLock](../src/market/KraktLock.sol) | [`0xf0159c5c6066f188919178b0fb4db524d6109379`](https://explorer.inkonchain.com/address/0xf0159c5c6066f188919178b0fb4db524d6109379) | [65115316](https://explorer.inkonchain.com/tx/0xcfb44a20c028327ac3c2b650ca30c3a3bad16b9e4f4775f8175aff6b09a94cdd) |
| `KRAKT_ROUTER` | [KraktRouter](../src/market/KraktRouter.sol) | [`0x5fc35784cd75ecccb9dd5f0e92ddb80c1c7ec97d`](https://explorer.inkonchain.com/address/0x5fc35784cd75ecccb9dd5f0e92ddb80c1c7ec97d) | [65115319](https://explorer.inkonchain.com/tx/0x00f3db2363947f024f2eb33705a62b541c13c9413cbd164961dbd40283a9ea48) |
| `MARKET_TOKEN_DEPLOYER` | [KraktTokenDeployer](../src/tokens/TokenDeployers.sol) | [`0x320a0aae9730bd4b5fc4a65cfdde3fc40151cf22`](https://explorer.inkonchain.com/address/0x320a0aae9730bd4b5fc4a65cfdde3fc40151cf22) | [65115326](https://explorer.inkonchain.com/tx/0x50ba9aef2b1a9bdf166bdd437a97de2a3c2f9b43a933b2c4fb49895003f3c8c8) |
| `TAKEOVER` | [KraktTakeover](../src/community/KraktTakeover.sol) | [`0xb425df3606c7de79cc27cabc021814c23fb6ec92`](https://explorer.inkonchain.com/address/0xb425df3606c7de79cc27cabc021814c23fb6ec92) | [65115332](https://explorer.inkonchain.com/tx/0x91639bb4d56a2f5eb14c5208e9f72a2493183c8eb327a92f2cd08cf698259046) |
| `MARKET_MODULE` | [KraktCommunityRewards](../src/community/KraktCommunityRewards.sol) | [`0x88da65480c0cb8b327f5d3bb047b6b98018ad20d`](https://explorer.inkonchain.com/address/0x88da65480c0cb8b327f5d3bb047b6b98018ad20d) | [65115335](https://explorer.inkonchain.com/tx/0x29ed84bf71d1c7d60d2e924ac0392a8195e5fb2ad57e87e6a6fe4eb6ba5cd67e) |
| `PROJECT_BUYBACK` | [KraktBuyback](../src/project/KraktBuyback.sol) | [`0xe12fde9e69fd8224f048be308984c2d8ae1f9043`](https://explorer.inkonchain.com/address/0xe12fde9e69fd8224f048be308984c2d8ae1f9043) | [65115337](https://explorer.inkonchain.com/tx/0x08db4066de82b5990367e7c363c9fa2134b0f23d5015c07df7b674191fc70d9b) |
| `AUTO_LIQUIDITY` | [KraktAutoLiquidity](../src/project/KraktAutoLiquidity.sol) | [`0x7129f0ccf912a1c2fdfe312b39c4f9e639989674`](https://explorer.inkonchain.com/address/0x7129f0ccf912a1c2fdfe312b39c4f9e639989674) | [65115339](https://explorer.inkonchain.com/tx/0xb6ec2940039764b1105fe1d8daf2d2fcc07a36aa7e1e5ea874902c235ac79293) |
| `PROJECT_MODULE` | [KraktProjectModule](../src/project/KraktProjectModule.sol) | [`0x1ef9ee756d57f339a97924b4bcfabe7bcb2cb307`](https://explorer.inkonchain.com/address/0x1ef9ee756d57f339a97924b4bcfabe7bcb2cb307) | [65115342](https://explorer.inkonchain.com/tx/0x971cf5c2e1f027883b2c85f2065e39936d7e497618adb370f4b18b2c0db14084) |
| `KRAKT_ORDERS` | [KraktOrders](../src/market/KraktOrders.sol) | [`0xe355be19ff120de98daad887a2840ba90abc659e`](https://explorer.inkonchain.com/address/0xe355be19ff120de98daad887a2840ba90abc659e) | [65115386](https://explorer.inkonchain.com/tx/0x3a74250278861eeddfe4d5e306c752ab5e891154037a80e0c80ec0cdac2a47b0) |
| `KRAKT_BURNER_IMPLEMENTATION` | [KraktBurner](../src/fees/KraktBurner.sol) | [`0x70bca4864bc6666335fc6cc5fb3fce0bbb59f0c6`](https://explorer.inkonchain.com/address/0x70bca4864bc6666335fc6cc5fb3fce0bbb59f0c6) | [65115391](https://explorer.inkonchain.com/tx/0x983d6dfcd5734c47c1fc2056613235cb8b8dba1fd24605265e106eac48b0e7e6) |
| `KRAKT_BURNER` | [KraktFeeProxy](../src/fees/KraktFeeProxy.sol) | [`0xa9d9b5c1627ff2063f726cb8d849a98d355a8938`](https://explorer.inkonchain.com/address/0xa9d9b5c1627ff2063f726cb8d849a98d355a8938) | [65115393](https://explorer.inkonchain.com/tx/0xafec0eeaeb83016ded8e6a0646d7f044e1efd368149ae1ce125065c3272c38b9) |
| `KRAKT_SWAP` | [KraktSwap](../src/market/KraktSwap.sol) | [`0xecbca352acc4ed83ee98262eededa35fcf18da4a`](https://explorer.inkonchain.com/address/0xecbca352acc4ed83ee98262eededa35fcf18da4a) | [65115395](https://explorer.inkonchain.com/tx/0x6d6d0a237bcfa5517b7935a88c38ac0ef6436ca2ae4358368ad517ec42733049) |
| `SWAP_QUOTER` | [KraktSwapQuoter](../src/lens/KraktSwapQuoter.sol) | [`0x54dfdbb2472752fca29a31d1cf265a37a994c8f8`](https://explorer.inkonchain.com/address/0x54dfdbb2472752fca29a31d1cf265a37a994c8f8) | [65115432](https://explorer.inkonchain.com/tx/0x66b3819b326d06cf0e2743c205e176df406cff7f03d7ec47c54c9457c9846117) |
| `FEE_CONVERTER_IMPLEMENTATION` | [KraktFeeConverter](../src/fees/KraktFeeConverter.sol) | [`0xbbe855c22506c8a7edbd5cfb678a73aed3b8ea6a`](https://explorer.inkonchain.com/address/0xbbe855c22506c8a7edbd5cfb678a73aed3b8ea6a) | [65115434](https://explorer.inkonchain.com/tx/0xdca5d64ecba37777abcad81dc6eb6d85fcf64edc1fffe3ec89f94d75d5559408) |
| `FEE_CONVERTER` | [KraktFeeProxy](../src/fees/KraktFeeProxy.sol) | [`0x1bfcb6af053433dda8f1312c9d3ed8fa4d370d01`](https://explorer.inkonchain.com/address/0x1bfcb6af053433dda8f1312c9d3ed8fa4d370d01) | [65115436](https://explorer.inkonchain.com/tx/0x7cb25a73a81c98c6253b0ba1572bb0ab4830bc6bc5da3668f19f2d3744ca4981) |
| `MARKET_LENS` | [KraktLens](../src/lens/KraktLens.sol) | [`0xf11da7c220046dd0ec849aef72cb69c2a80fc94f`](https://explorer.inkonchain.com/address/0xf11da7c220046dd0ec849aef72cb69c2a80fc94f) | [65115469](https://explorer.inkonchain.com/tx/0x6ac83ba99e5ed4d437ceb9b73fbb7ccb593d23dac8de154c7452beae07c2c85f) |
| `PROFILE_LENS` | [KraktProfileLens](../src/lens/KraktProfileLens.sol) | [`0xeb99d4fbeb2fbbc76951975607311d501af103c7`](https://explorer.inkonchain.com/address/0xeb99d4fbeb2fbbc76951975607311d501af103c7) | [65115471](https://explorer.inkonchain.com/tx/0x7d5b474bd1dd6d6c1715b0aabf0e65cc23441e29c2da052904a04861a8ddd839) |
| `MARKET_QUOTER` | [KraktQuoter](../src/lens/KraktQuoter.sol) | [`0x6f1ce518b315d4491543bf277f504c1e6ec99305`](https://explorer.inkonchain.com/address/0x6f1ce518b315d4491543bf277f504c1e6ec99305) | [65115474](https://explorer.inkonchain.com/tx/0x7ea362ca98f9a77182874eac8c9ebefd98c660dfdce86d14f0029ad0ff577bad) |

## Contracts created in constructors

The transaction link identifies the parent deployment.

| Role | Contract | Address | Parent |
| --- | --- | --- | --- |
| `LOCK_BOX_IMPLEMENTATION` | [KraktLockBox](../src/market/KraktLock.sol) | [`0xbaf0efa5f38d5916508af7c7c4c4d1cf7c2b3a30`](https://explorer.inkonchain.com/address/0xbaf0efa5f38d5916508af7c7c4c4d1cf7c2b3a30) | [CREATOR_LOCK](https://explorer.inkonchain.com/tx/0xcfb44a20c028327ac3c2b650ca30c3a3bad16b9e4f4775f8175aff6b09a94cdd) |
| `TOKEN_IMPLEMENTATION` | [KraktToken](../src/tokens/KraktToken.sol) | [`0x3525422ff011d6e0433e9884c24f48c32944543d`](https://explorer.inkonchain.com/address/0x3525422ff011d6e0433e9884c24f48c32944543d) | [MARKET_TOKEN_DEPLOYER](https://explorer.inkonchain.com/tx/0x50ba9aef2b1a9bdf166bdd437a97de2a3c2f9b43a933b2c4fb49895003f3c8c8) |

## External dependencies

| Role | Address |
| --- | --- |
| `POOL_MANAGER` | [`0x360e68faccca8ca495c1b759fd9eee466db9fb32`](https://explorer.inkonchain.com/address/0x360e68faccca8ca495c1b759fd9eee466db9fb32) |
| `STATE_VIEW` | [`0x76fd297e2d437cd7f76d50f01afe6160f86e9990`](https://explorer.inkonchain.com/address/0x76fd297e2d437cd7f76d50f01afe6160f86e9990) |
| `USD_ASSET` | [`0x2d270e6886d130d724215a266106e6832161eaed`](https://explorer.inkonchain.com/address/0x2d270e6886d130d724215a266106e6832161eaed) |
| `V3_FACTORY` | [`0x640887a9ba3a9c53ed27d0f7e8246a4f933f3424`](https://explorer.inkonchain.com/address/0x640887a9ba3a9c53ed27d0f7e8246a4f933f3424) |
| `WRAPPED_NATIVE` | [`0x4200000000000000000000000000000000000006`](https://explorer.inkonchain.com/address/0x4200000000000000000000000000000000000006) |

## Verification scope

The creation bytecode of the 27 direct deployments matched the [production templates](../release/deployment-bytecode.json) after separating constructor arguments and the CREATE2 factory prefix where applicable. The two additional addresses were derived from their creators and creation nonces and checked for deployed code and runtime length. These child contracts share their parent transaction.

The registry records SHA-256 over raw deployed runtime bytes at Ink block 65,115,657. These hashes include immutable values and can differ from compiler template hashes.
