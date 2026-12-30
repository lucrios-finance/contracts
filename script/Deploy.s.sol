// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.28;

import {Script} from "forge-std/Script.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {BotInstanceNFT} from "../src/BotInstanceNFT.sol";
import {TradeExecutor} from "../src/TradeExecutor.sol";

/// Deploys `BotInstanceNFT` and `TradeExecutor`, configures what the operator
/// needs and hands both to the final owner.
///
///   forge script script/Deploy.s.sol --rpc-url $RPC --broadcast --private-key $DEPLOYER_KEY
///
/// Variables: OWNER (the wallet that will own the contracts), TREASURY,
/// OPERATOR (the engine's key, also the NFT's `minter`), WETH, VOLUME_FEE_BPS,
/// AGGREGATORS and QUOTE_TOKENS (comma-separated addresses), MINT_PRICE_WEI
/// (the ETH mint price, in wei; required, so the NFT is never deployed free by
/// mistake) and, optionally, MAX_SUPPLY. Afterwards, the owner changes the
/// price (and accepts other tokens, like USDG) with `setPaymentToken`.
///
/// Dollar pricing (optional): with PRICE_POOL (a v3 WETH/dollar pool, Ramses'
/// WETH/USDG), the ETH mint costs MINT_PRICE_USD (in units of the dollar token:
/// 100 USDG = 100000000) at the pool's average price, and the mint in the
/// dollar token (MINT_USD_TOKEN) is turned on at the same price. TWAP_WINDOW
/// (seconds, default 1800) is the window; MINT_MIN_WEI and MINT_MAX_WEI
/// (default: half and double MINT_PRICE_WEI) hold the price against a
/// manipulated pool. MINT_PRICE_WEI becomes the fallback price, used if the
/// owner turns dollar pricing off.
///
/// The configuration is done with the deployer as the owner; at the end
/// ownership goes to OWNER in two steps (`Ownable2Step`): it has to call
/// `acceptOwnership` on both contracts. Outside a local chain, OWNER cannot be
/// the deployer itself, unless ALLOW_DEPLOYER_OWNER=true.
///
/// The addresses go to `deployments/<chainid>.json`.
contract Deploy is Script {
    struct Config {
        address owner;
        address treasury;
        address operator;
        address weth;
        uint16 volumeFeeBps;
        uint256 maxSupply;
        /// ETH mint price, in wei.
        uint256 mintPrice;
        address[] aggregators;
        address[] quoteTokens;
        /// `pool == address(0)`: only the fixed price in ETH.
        BotInstanceNFT.UsdPricing usdPricing;
    }

    /// Test chains: anvil and hardhat.
    function _isLocal() internal view returns (bool) {
        return block.chainid == 31337;
    }

    function run() external virtual returns (BotInstanceNFT nft, TradeExecutor executor) {
        Config memory config = Config({
            owner: vm.envAddress("OWNER"),
            treasury: vm.envAddress("TREASURY"),
            operator: vm.envAddress("OPERATOR"),
            weth: vm.envAddress("WETH"),
            volumeFeeBps: uint16(vm.envUint("VOLUME_FEE_BPS")),
            maxSupply: vm.envOr("MAX_SUPPLY", uint256(10_000)),
            mintPrice: vm.envUint("MINT_PRICE_WEI"),
            aggregators: vm.envAddress("AGGREGATORS", ","),
            quoteTokens: vm.envAddress("QUOTE_TOKENS", ","),
            usdPricing: _usdPricingFromEnv()
        });

        vm.startBroadcast();
        (, address deployer,) = vm.readCallers();
        require(
            _isLocal() || config.owner != deployer || vm.envOr("ALLOW_DEPLOYER_OWNER", false),
            "OWNER is the deployer: point it at another wallet (or ALLOW_DEPLOYER_OWNER=true)"
        );
        (nft, executor) = deploy(config, deployer);
        vm.stopBroadcast();

        write(nft, executor, config);
    }

    function _usdPricingFromEnv() internal view returns (BotInstanceNFT.UsdPricing memory pricing) {
        address pool = vm.envOr("PRICE_POOL", address(0));
        if (pool == address(0)) return pricing;
        uint256 reserve = vm.envUint("MINT_PRICE_WEI");
        pricing = BotInstanceNFT.UsdPricing({
            pool: pool,
            usd: vm.envAddress("MINT_USD_TOKEN"),
            weth: vm.envAddress("WETH"),
            window: uint32(vm.envOr("TWAP_WINDOW", uint256(30 minutes))),
            usdPrice: vm.envUint("MINT_PRICE_USD"),
            minWei: vm.envOr("MINT_MIN_WEI", reserve / 2),
            maxWei: vm.envOr("MINT_MAX_WEI", reserve * 2)
        });
    }

    /// Deploys and configures, with `deployer` as the owner during the
    /// configuration. It must be called inside a broadcast of the deployer.
    function deploy(Config memory config, address deployer)
        public
        returns (BotInstanceNFT nft, TradeExecutor executor)
    {
        // Mint paid in ETH; the id chosen by the engine (`mintTo`) is still
        // free for the minter.
        nft = new BotInstanceNFT(deployer, config.treasury, config.maxSupply, config.mintPrice);
        executor = new TradeExecutor(
            deployer, IERC721(address(nft)), config.weth, config.operator, config.treasury, config.volumeFeeBps
        );

        // The engine mints the NFTs with the instance id in the database.
        nft.setMinter(config.operator);
        // Dollar pricing: the ETH mint follows the pool and the dollar token is
        // accepted at the same value. `setUsdPricing` reads the pool: without
        // history for the window, the deployment stops here.
        if (config.usdPricing.pool != address(0)) {
            nft.setUsdPricing(config.usdPricing);
            nft.setPaymentToken(config.usdPricing.usd, true, config.usdPricing.usdPrice);
        }
        for (uint256 i = 0; i < config.aggregators.length; i++) {
            executor.setAggregator(config.aggregators[i], true);
        }
        for (uint256 i = 0; i < config.quoteTokens.length; i++) {
            executor.setQuoteToken(config.quoteTokens[i], true);
        }

        if (config.owner != deployer) {
            nft.transferOwnership(config.owner);
            executor.transferOwnership(config.owner);
        }
    }

    function write(BotInstanceNFT nft, TradeExecutor executor, Config memory config) public {
        string memory key = "deployment";
        vm.serializeUint(key, "chainId", block.chainid);
        vm.serializeUint(key, "block", block.number);
        vm.serializeAddress(key, "owner", config.owner);
        vm.serializeAddress(key, "treasury", config.treasury);
        vm.serializeAddress(key, "operator", config.operator);
        vm.serializeAddress(key, "weth", config.weth);
        vm.serializeUint(key, "volumeFeeBps", config.volumeFeeBps);
        vm.serializeUint(key, "mintPriceWei", config.mintPrice);
        vm.serializeAddress(key, "pricePool", config.usdPricing.pool);
        vm.serializeUint(key, "mintPriceUsd", config.usdPricing.usdPrice);
        vm.serializeAddress(key, "nft", address(nft));
        string memory json = vm.serializeAddress(key, "executor", address(executor));
        vm.writeJson(json, string.concat(vm.projectRoot(), "/deployments/", vm.toString(block.chainid), ".json"));
    }
}
