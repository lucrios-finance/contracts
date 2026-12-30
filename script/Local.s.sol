// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.28;

import {Script} from "forge-std/Script.sol";
import {BotInstanceNFT} from "../src/BotInstanceNFT.sol";
import {TradeExecutor} from "../src/TradeExecutor.sol";
import {Token, MockWETH, MockAggregator, MockPool} from "../test/Mocks.sol";
import {Deploy} from "./Deploy.s.sol";

/// A local chain ready for the engine to trade through the vault, for the
/// end-to-end tests (the backend runs against this in CI):
///
///   anvil &
///   forge script script/Local.s.sol --rpc-url http://127.0.0.1:8545 --broadcast
///
/// It uses anvil's default accounts:
///  - 0: deployer and owner of the contracts;
///  - 1: operator (the engine's key) and `minter`;
///  - 2: owner of house bot 900001, who sets its limits.
///
/// It deploys a WETH, a token (MEME) and a fake aggregator that swaps at a
/// fixed price (1 WETH = 1,000 MEME, both ways), mints NFT 900001, allows 10
/// WETH per trade and puts 5 WETH and 1 ETH in the vault. The mint costs 100
/// USDG (fake, 18 decimals), converted at the average price of a fake WETH/USDG
/// pool with ETH at ~3,000 dollars. The addresses go to
/// `deployments/local.json`.
contract Local is Deploy {
    uint256 constant DEPLOYER_KEY = 0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80;
    uint256 constant OPERATOR_KEY = 0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d;
    uint256 constant HOUSE_OWNER_KEY = 0x5de4111afa1a4b94908f83103eb1f1706367c2e68ca870fc3fb9a804cdab365a;

    uint256 public constant HOUSE_BOT = 900_001;
    uint16 public constant VOLUME_FEE_BPS = 50;

    function run() external override returns (BotInstanceNFT nft, TradeExecutor executor) {
        require(_isLocal(), "Local.s.sol only runs on a local chain (31337)");
        address deployer = vm.addr(DEPLOYER_KEY);
        address operator = vm.addr(OPERATOR_KEY);
        address houseOwner = vm.addr(HOUSE_OWNER_KEY);

        vm.startBroadcast(DEPLOYER_KEY);
        MockWETH weth = new MockWETH();
        Token meme = new Token("MEME");
        MockAggregator aggregator = new MockAggregator();
        weth.mint(address(aggregator), 1_000_000e18);
        meme.mint(address(aggregator), 1_000_000_000e18);

        address[] memory aggregators = new address[](1);
        aggregators[0] = address(aggregator);
        address[] memory quotes = new address[](1);
        quotes[0] = address(weth);
        Token usdg = new Token("USDG");
        MockPool pricePool = new MockPool(address(usdg), address(weth));
        // ~3,000 USDG per WETH, both with 18 decimals: ln(1/3000)/ln(1.0001).
        pricePool.setTwapTick(pricePool.token0() == address(usdg) ? int24(-80_067) : int24(80_067));
        BotInstanceNFT.UsdPricing memory usdPricing = BotInstanceNFT.UsdPricing({
            pool: address(pricePool),
            usd: address(usdg),
            weth: address(weth),
            window: 30 minutes,
            usdPrice: 100e18,
            minWei: 0.01 ether,
            maxWei: 0.1 ether
        });

        Config memory config = Config({
            owner: deployer,
            treasury: deployer,
            operator: operator,
            weth: address(weth),
            volumeFeeBps: VOLUME_FEE_BPS,
            maxSupply: 10_000,
            mintPrice: 0.01 ether,
            aggregators: aggregators,
            quoteTokens: quotes,
            usdPricing: usdPricing
        });
        (nft, executor) = deploy(config, deployer);

        // The house bot, with its vault funded before it exists.
        nft.mintTo(houseOwner, HOUSE_BOT);
        address vault = executor.vaultOf(HOUSE_BOT);
        weth.mint(vault, 5e18);
        (bool sent,) = vault.call{value: 1 ether}("");
        require(sent, "could not fund the vault with eth");
        vm.stopBroadcast();

        vm.startBroadcast(HOUSE_OWNER_KEY);
        executor.setLimits(HOUSE_BOT, 10e18, false, true);
        vm.stopBroadcast();

        write(nft, executor, config);
        string memory key = "local";
        vm.serializeJson(key, vm.readFile(_path(vm.toString(block.chainid))));
        vm.serializeAddress(key, "meme", address(meme));
        vm.serializeAddress(key, "aggregator", address(aggregator));
        vm.serializeAddress(key, "usdg", address(usdg));
        vm.serializeAddress(key, "vault", vault);
        vm.serializeAddress(key, "houseOwner", houseOwner);
        vm.serializeUint(key, "houseBot", HOUSE_BOT);
        string memory json = vm.serializeBytes32(key, "operatorKey", bytes32(OPERATOR_KEY));
        vm.writeJson(json, _path("local"));
    }

    function _path(string memory name) internal view returns (string memory) {
        return string.concat(vm.projectRoot(), "/deployments/", name, ".json");
    }
}
