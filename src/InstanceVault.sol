// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {IERC721Receiver} from "@openzeppelin/contracts/token/ERC721/IERC721Receiver.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Address} from "@openzeppelin/contracts/utils/Address.sol";

/// The vault of an instance: it holds everything that belongs to it (the quote
/// token, the assets bought and the liquidity range NFTs), separate from any
/// other instance and from the protocol.
///
/// One vault per NFT, created by the `TradeExecutor` at a deterministic address
/// (funds can be deposited before it exists). Two parties control it, each with
/// a single power:
///  - the executor moves funds, but only through its own functions, which limit
///    what whoever trades can do and send the result back here;
///  - the current NFT owner withdraws whatever they want, whenever they want,
///    to their own wallet. No guard in the executor reaches the withdrawal.
///
/// Transferring the NFT transfers the vault: the new owner is the one who
/// withdraws.
///
/// Not upgradeable, and its executor does not change. A new version of the
/// executor means new vaults, and the owner moves the funds by withdrawing from
/// here.
contract InstanceVault is IERC721Receiver {
    using SafeERC20 for IERC20;

    address public executor;
    IERC721 public nft;
    uint256 public tokenId;

    event Withdrawn(address indexed token, address indexed to, uint256 amount);
    event NativeWithdrawn(address indexed to, uint256 amount);
    event NftWithdrawn(address indexed collection, uint256 indexed id, address indexed to);

    error AlreadyInitialized();
    error NotExecutor();
    error NotInstanceOwner();

    modifier onlyExecutor() {
        if (msg.sender != executor) revert NotExecutor();
        _;
    }

    modifier onlyInstanceOwner() {
        if (msg.sender != nft.ownerOf(tokenId)) revert NotInstanceOwner();
        _;
    }

    /// Called once, by the executor, in the same transaction that creates the
    /// clone.
    function initialize(IERC721 nft_, uint256 tokenId_) external {
        if (executor != address(0)) revert AlreadyInitialized();
        executor = msg.sender;
        nft = nft_;
        tokenId = tokenId_;
    }

    // ===== NFT owner =====

    /// Withdraws `amount` of `token` to the owner. `type(uint256).max` = all.
    function withdraw(address token, uint256 amount) external onlyInstanceOwner {
        if (amount == type(uint256).max) amount = IERC20(token).balanceOf(address(this));
        IERC20(token).safeTransfer(msg.sender, amount);
        emit Withdrawn(token, msg.sender, amount);
    }

    /// Withdraws ETH. `type(uint256).max` = all.
    function withdrawNative(uint256 amount) external onlyInstanceOwner {
        if (amount == type(uint256).max) amount = address(this).balance;
        Address.sendValue(payable(msg.sender), amount);
        emit NativeWithdrawn(msg.sender, amount);
    }

    /// Withdraws an NFT (a liquidity range, for instance). After that the
    /// executor can no longer close the range; the owner takes care of it.
    function withdrawNft(address collection, uint256 id) external onlyInstanceOwner {
        // `transferFrom`, not `safeTransferFrom`: the caller is the recipient,
        // and a contract without `onERC721Received` must not be left unable to
        // withdraw.
        IERC721(collection).transferFrom(address(this), msg.sender, id);
        emit NftWithdrawn(collection, id, msg.sender);
    }

    // ===== executor =====

    function transferOut(address token, address to, uint256 amount) external onlyExecutor {
        IERC20(token).safeTransfer(to, amount);
    }

    /// A call on behalf of the vault. The executor only uses it with calldata
    /// it built itself: wrapping ETH and closing liquidity ranges, which
    /// require the owner of the range NFT as the sender.
    function execute(address target, uint256 value, bytes calldata data) external onlyExecutor returns (bytes memory) {
        return Address.functionCallWithValue(target, data, value);
    }

    // ===== receiving =====

    receive() external payable {}

    function onERC721Received(address, address, uint256, bytes calldata) external pure returns (bytes4) {
        return IERC721Receiver.onERC721Received.selector;
    }
}
