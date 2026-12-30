// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {InstanceVault} from "./InstanceVault.sol";
import {IV3PositionAdapter} from "./V3PositionAdapters.sol";
import {TradeExecutor} from "./TradeExecutor.sol";

/// The deposit of a new range in the position manager.
///
/// A library with a public function: it is deployed separately and the
/// `TradeExecutor` calls it by `delegatecall`, so its code does not count
/// towards the executor's 24 KB limit (EIP-170). It runs as the executor, which
/// takes the funds from the vault, approves the manager and returns the
/// leftover. It keeps no state.
library RangeMint {
    using SafeERC20 for IERC20;

    /// Same selectors as the executor's errors.
    error RangeNotInVault(uint256 nftId);
    error InvalidRange();

    /// What the manager returned from `mint`.
    struct Minted {
        uint256 nftId;
        uint128 liquidity;
        uint256 used0;
        uint256 used1;
    }

    /// Takes the amounts from the vault, deposits them in the manager with the
    /// vault as the NFT owner and returns to the vault what did not go in.
    function mint(
        IV3PositionAdapter adapter,
        TradeExecutor.RangeOpen calldata p,
        InstanceVault vault,
        address token0,
        address token1
    ) public returns (Minted memory m) {
        uint256 in0 = p.amount0 == 0 ? 0 : _take(vault, token0, p.amount0);
        uint256 in1 = p.amount1 == 0 ? 0 : _take(vault, token1, p.amount1);
        IERC20(token0).forceApprove(p.manager, in0);
        IERC20(token1).forceApprove(p.manager, in1);

        bytes memory data = adapter.mintCall(
            IV3PositionAdapter.Mint({
                pool: p.pool,
                token0: token0,
                token1: token1,
                tickLower: p.tickLower,
                tickUpper: p.tickUpper,
                amount0Desired: in0,
                amount1Desired: in1,
                amount0Min: p.amount0Min,
                amount1Min: p.amount1Min,
                recipient: address(vault),
                deadline: p.deadline
            })
        );
        (bool ok, bytes memory result) = p.manager.call(data);
        if (!ok) {
            // Bubbles up the manager's reason.
            if (result.length == 0) revert InvalidRange();
            assembly ("memory-safe") {
                revert(add(result, 32), mload(result))
            }
        }
        (m.nftId, m.liquidity, m.used0, m.used1) = abi.decode(result, (uint256, uint128, uint256, uint256));

        IERC20(token0).forceApprove(p.manager, 0);
        IERC20(token1).forceApprove(p.manager, 0);
        if (IERC721(p.manager).ownerOf(m.nftId) != address(vault)) revert RangeNotInVault(m.nftId);
        if (in0 > m.used0) IERC20(token0).safeTransfer(address(vault), in0 - m.used0);
        if (in1 > m.used1) IERC20(token1).safeTransfer(address(vault), in1 - m.used1);
    }

    /// Takes from the vault and returns what actually arrived (a token with a
    /// transfer fee delivers less).
    function _take(InstanceVault vault, address token, uint256 amount) private returns (uint256 received) {
        uint256 before = IERC20(token).balanceOf(address(this));
        vault.transferOut(token, address(this), amount);
        received = IERC20(token).balanceOf(address(this)) - before;
    }
}
