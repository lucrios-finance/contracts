// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ERC721} from "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {InstanceArt} from "./InstanceArt.sol";
import {TwapPrice} from "./TwapPrice.sol";

interface IPoolTokens {
    function token0() external view returns (address);
    function token1() external view returns (address);
}

/// Consulted before each NFT transfer, if configured. The current executor does
/// not need it: the funds of an instance sit in its vault, which follows the
/// NFT. It is there for a future executor that needs to lock.
interface ITransferGuard {
    function isLocked(uint256 tokenId) external view returns (bool);
}

/// Each NFT is one bot instance. This contract sells the instances (mint, in
/// rounds) and receives the credit top-ups. It keeps no credit balance: it only
/// forwards the payment and emits the event the backend accounts for.
///
/// All revenue accrues here until withdrawn by whoever is entitled to it
/// (treasury or partner), so no payment depends on a third party accepting a
/// transfer.
contract BotInstanceNFT is ERC721, Ownable2Step, ReentrancyGuard {
    using SafeERC20 for IERC20;

    /// `address(0)` stands for ETH in the payment maps and events.
    address public constant ETH = address(0);
    uint256 public constant BPS = 10_000;
    /// Cap of a partner's share of a mint or top-up.
    uint256 public constant MAX_PARTNER_SHARE_BPS = 5_000;

    struct PaymentToken {
        bool accepted;
        /// Price of a mint in this token.
        uint256 mintPrice;
    }

    /// ETH mint price set in dollars: the amount in wei comes from the average
    /// price (TWAP) of a v3 WETH/dollar pool at each mint. `pool == 0` turns it
    /// off, and the fixed price in `paymentTokens[ETH]` applies.
    ///
    /// The average price of a window does not move with one swap, but a shallow
    /// pool can be pushed for a whole window. So the result is clamped between
    /// `minWei` and `maxWei`: whoever manipulates the pool to mint cheaply pays
    /// at least `minWei`.
    struct UsdPricing {
        address pool;
        /// The dollar token of the pool (USDG) and WETH, the other side.
        address usd;
        address weth;
        /// Window of the average price, in seconds.
        uint32 window;
        /// Mint price in units of the dollar token (100 USDG = 100e6).
        uint256 usdPrice;
        uint256 minWei;
        uint256 maxWei;
    }

    /// Minimum window of the average price: below this it is close to the block
    /// price, which one swap can move.
    uint32 public constant MIN_TWAP_WINDOW = 5 minutes;

    uint256 public totalMinted;
    /// Cap of instances in the current round. It only goes up.
    uint256 public maxSupply;
    mapping(address token => PaymentToken) public paymentTokens;

    /// Receives the protocol's share.
    address public treasury;
    /// Wallet that executes the trades. It receives ETH from mints and top-ups
    /// until its balance reaches `gasFloatTarget`.
    address public operator;
    uint256 public gasFloatTarget;

    /// Share of each partner, set by us. An address outside the maps receives
    /// nothing, which stops a user from passing their own wallet as a partner
    /// and keeping part of the revenue.
    mapping(address partner => uint256) public partnerMintShareBps;
    mapping(address partner => uint256) public partnerTopUpShareBps;

    /// Revenue accrued and not yet withdrawn, by beneficiary and token.
    mapping(address account => mapping(address token => uint256)) public claimable;

    ITransferGuard public transferGuard;

    UsdPricing public usdPricing;

    /// Mints instances for free, with a chosen id: the backend, when creating
    /// an agent, and the contract owner. The id is the same as the instance's
    /// in the backend.
    address public minter;

    event Minted(
        uint256 indexed tokenId, address indexed owner, address indexed feeRecipient, address token, uint256 price
    );
    event ToppedUp(
        uint256 indexed tokenId, address indexed payer, address indexed feeRecipient, address token, uint256 amount
    );
    event Withdrawn(address indexed account, address indexed token, uint256 amount);
    event GasFloatRefilled(address indexed operator, uint256 amount);
    event PaymentTokenSet(address indexed token, bool accepted, uint256 mintPrice);
    event MaxSupplySet(uint256 maxSupply);
    event TreasurySet(address treasury);
    event OperatorSet(address operator, uint256 gasFloatTarget);
    event PartnerSharesSet(address indexed partner, uint256 mintShareBps, uint256 topUpShareBps);
    event TransferGuardSet(address guard);
    event MinterSet(address minter);
    event UsdPricingSet(
        address indexed pool, address usd, address weth, uint32 window, uint256 usdPrice, uint256 minWei, uint256 maxWei
    );

    error SoldOut();
    error TokenNotAccepted(address token);
    error WrongPayment(uint256 expected, uint256 sent);
    error ZeroAmount();
    error ZeroAddress();
    error UnknownInstance(uint256 tokenId);
    error MaxSupplyCannotDecrease(uint256 current, uint256 requested);
    error ShareTooHigh(uint256 bps);
    error NothingToWithdraw();
    error EthTransferFailed();
    error InstanceLocked(uint256 tokenId);
    error NotMinter();
    error TokenIdTaken(uint256 tokenId);
    error InvalidUsdPricing();

    constructor(address initialOwner, address treasury_, uint256 maxSupply_, uint256 ethMintPrice)
        ERC721("Lucrios Bot", "LUCRIOS")
        Ownable(initialOwner)
    {
        if (treasury_ == address(0)) revert ZeroAddress();
        treasury = treasury_;
        maxSupply = maxSupply_;
        paymentTokens[ETH] = PaymentToken({accepted: true, mintPrice: ethMintPrice});

        emit TreasurySet(treasury_);
        emit MaxSupplySet(maxSupply_);
        emit PaymentTokenSet(ETH, true, ethMintPrice);
    }

    // ===== mint =====

    /// Mints an instance paying in ETH. Anything above the price goes back to
    /// the payer: if the price drops between building and including the
    /// transaction, the user does not lose the difference.
    ///
    /// `feeRecipient` is optional (`address(0)` = no partner). It goes in the
    /// event so the backend knows which partner brought the instance, and it
    /// receives the mint share configured for it.
    function mint(address feeRecipient) external payable nonReentrant returns (uint256 tokenId) {
        if (!paymentTokens[ETH].accepted) revert TokenNotAccepted(ETH);
        uint256 price = ethMintPrice();
        if (msg.value < price) revert WrongPayment(price, msg.value);

        tokenId = _mintInstance(msg.sender, feeRecipient, ETH, price);
        _distribute(ETH, price, feeRecipient, partnerMintShareBps[feeRecipient]);

        uint256 excess = msg.value - price;
        if (excess > 0) _sendEth(msg.sender, excess);
    }

    /// ETH mint price now, in wei. With dollar pricing on, it moves with ETH:
    /// whoever builds the transaction sends a bit more and gets the change
    /// back.
    function ethMintPrice() public view returns (uint256 price) {
        UsdPricing memory pricing = usdPricing;
        if (pricing.pool == address(0)) return paymentTokens[ETH].mintPrice;

        price = TwapPrice.quoteAtTwap(pricing.pool, pricing.window, pricing.usd, pricing.weth, pricing.usdPrice);
        if (price < pricing.minWei) price = pricing.minWei;
        else if (price > pricing.maxWei) price = pricing.maxWei;
    }

    /// Mints paying in an accepted token. Requires an `approve` of the price to
    /// this contract.
    function mintWithToken(address token, address feeRecipient) external nonReentrant returns (uint256 tokenId) {
        if (token == ETH) revert TokenNotAccepted(ETH);
        PaymentToken memory payment = paymentTokens[token];
        if (!payment.accepted) revert TokenNotAccepted(token);

        tokenId = _mintInstance(msg.sender, feeRecipient, token, payment.mintPrice);
        uint256 received = _pull(token, payment.mintPrice);
        _distribute(token, received, feeRecipient, partnerMintShareBps[feeRecipient]);
    }

    function _mintInstance(address to, address feeRecipient, address token, uint256 price)
        private
        returns (uint256 tokenId)
    {
        if (totalMinted >= maxSupply) revert SoldOut();
        // Skips the ids the minter already used.
        do {
            tokenId = ++totalMinted;
        } while (_ownerOf(tokenId) != address(0));
        _mint(to, tokenId);
        emit Minted(tokenId, to, feeRecipient, token, price);
    }

    /// Mints instance `tokenId` to `to` for free. It does not count towards the
    /// sale round (`maxSupply`).
    function mintTo(address to, uint256 tokenId) external {
        if (msg.sender != minter && msg.sender != owner()) revert NotMinter();
        if (tokenId == 0) revert UnknownInstance(tokenId);
        if (_ownerOf(tokenId) != address(0)) revert TokenIdTaken(tokenId);
        _mint(to, tokenId);
        emit Minted(tokenId, to, address(0), ETH, 0);
    }

    // ===== credit top-ups =====

    /// Tops up the credits of an instance in ETH. Any wallet can top up any
    /// instance.
    function topUp(uint256 tokenId, address feeRecipient) external payable nonReentrant {
        if (msg.value == 0) revert ZeroAmount();
        if (_ownerOf(tokenId) == address(0)) revert UnknownInstance(tokenId);

        emit ToppedUp(tokenId, msg.sender, feeRecipient, ETH, msg.value);
        _distribute(ETH, msg.value, feeRecipient, partnerTopUpShareBps[feeRecipient]);
    }

    /// Tops up in an accepted token. The event records the amount actually
    /// received, which is what the backend credits.
    function topUpWithToken(uint256 tokenId, address token, uint256 amount, address feeRecipient)
        external
        nonReentrant
    {
        if (token == ETH || !paymentTokens[token].accepted) revert TokenNotAccepted(token);
        if (amount == 0) revert ZeroAmount();
        if (_ownerOf(tokenId) == address(0)) revert UnknownInstance(tokenId);

        uint256 received = _pull(token, amount);
        emit ToppedUp(tokenId, msg.sender, feeRecipient, token, received);
        _distribute(token, received, feeRecipient, partnerTopUpShareBps[feeRecipient]);
    }

    // ===== distribution and withdrawal =====

    /// Splits a payment: the partner's share, the gas float refill (ETH only)
    /// and the rest to the treasury. Everything becomes a withdrawable balance,
    /// except the refill, which goes straight to the operator.
    function _distribute(address token, uint256 amount, address feeRecipient, uint256 shareBps) private {
        uint256 partnerPart = feeRecipient == address(0) ? 0 : (amount * shareBps) / BPS;
        if (partnerPart > 0) claimable[feeRecipient][token] += partnerPart;

        uint256 protocolPart = amount - partnerPart;
        if (token == ETH) protocolPart -= _refillGasFloat(protocolPart);
        if (protocolPart > 0) claimable[treasury][token] += protocolPart;
    }

    /// Tops the operator's balance up to the target, using at most `available`.
    /// If the transfer fails, nothing is refilled and the amount goes to the
    /// treasury: a problem with the operator must not block a mint.
    function _refillGasFloat(uint256 available) private returns (uint256 sent) {
        address operator_ = operator;
        if (operator_ == address(0)) return 0;

        uint256 balance = operator_.balance;
        if (balance >= gasFloatTarget) return 0;

        sent = gasFloatTarget - balance;
        if (sent > available) sent = available;
        if (sent == 0) return 0;

        (bool ok,) = operator_.call{value: sent}("");
        if (!ok) return 0;
        emit GasFloatRefilled(operator_, sent);
    }

    /// Withdraws the caller's accrued balance in the given token (`address(0)`
    /// = ETH). Whoever withdraws pays the gas.
    function withdraw(address token) external nonReentrant returns (uint256 amount) {
        amount = claimable[msg.sender][token];
        if (amount == 0) revert NothingToWithdraw();
        claimable[msg.sender][token] = 0;

        if (token == ETH) _sendEth(msg.sender, amount);
        else IERC20(token).safeTransfer(msg.sender, amount);

        emit Withdrawn(msg.sender, token, amount);
    }

    /// Pulls `amount` from the caller and returns what actually arrived (tokens
    /// with a transfer fee deliver less than requested).
    function _pull(address token, uint256 amount) private returns (uint256 received) {
        uint256 before = IERC20(token).balanceOf(address(this));
        IERC20(token).safeTransferFrom(msg.sender, address(this), amount);
        received = IERC20(token).balanceOf(address(this)) - before;
    }

    function _sendEth(address to, uint256 amount) private {
        (bool ok,) = to.call{value: amount}("");
        if (!ok) revert EthTransferFailed();
    }

    // ===== administration (contract owner) =====

    /// Sets whether a token is accepted and its mint price. A new mint round is
    /// a call to this function plus `setMaxSupply`.
    function setPaymentToken(address token, bool accepted, uint256 mintPrice) external onlyOwner {
        paymentTokens[token] = PaymentToken({accepted: accepted, mintPrice: mintPrice});
        emit PaymentTokenSet(token, accepted, mintPrice);
    }

    /// Turns on dollar pricing for the ETH mint; `pool == address(0)` turns it
    /// off and restores the fixed price. It reads the pool right away: a pool
    /// without history for the window (low cardinality) is refused here, not at
    /// mint time.
    function setUsdPricing(UsdPricing calldata pricing) external onlyOwner {
        if (pricing.pool != address(0)) {
            address token0 = IPoolTokens(pricing.pool).token0();
            address token1 = IPoolTokens(pricing.pool).token1();
            bool pair =
                (token0 == pricing.usd && token1 == pricing.weth) || (token0 == pricing.weth && token1 == pricing.usd);
            if (
                !pair || pricing.window < MIN_TWAP_WINDOW || pricing.usdPrice == 0 || pricing.minWei == 0
                    || pricing.minWei > pricing.maxWei
            ) revert InvalidUsdPricing();
        }
        usdPricing = pricing;
        emit UsdPricingSet(
            pricing.pool, pricing.usd, pricing.weth, pricing.window, pricing.usdPrice, pricing.minWei, pricing.maxWei
        );
        if (pricing.pool != address(0)) ethMintPrice();
    }

    function setMaxSupply(uint256 newMaxSupply) external onlyOwner {
        if (newMaxSupply < maxSupply) revert MaxSupplyCannotDecrease(maxSupply, newMaxSupply);
        maxSupply = newMaxSupply;
        emit MaxSupplySet(newMaxSupply);
    }

    /// Changes the treasury. The balance already accrued still belongs to the
    /// old treasury, which withdraws it as usual.
    function setTreasury(address newTreasury) external onlyOwner {
        if (newTreasury == address(0)) revert ZeroAddress();
        treasury = newTreasury;
        emit TreasurySet(newTreasury);
    }

    /// `address(0)` as the operator turns the refill off.
    function setOperator(address newOperator, uint256 newGasFloatTarget) external onlyOwner {
        operator = newOperator;
        gasFloatTarget = newGasFloatTarget;
        emit OperatorSet(newOperator, newGasFloatTarget);
    }

    function setPartnerShares(address partner, uint256 mintShareBps, uint256 topUpShareBps) external onlyOwner {
        if (partner == address(0)) revert ZeroAddress();
        if (mintShareBps > MAX_PARTNER_SHARE_BPS) revert ShareTooHigh(mintShareBps);
        if (topUpShareBps > MAX_PARTNER_SHARE_BPS) revert ShareTooHigh(topUpShareBps);
        partnerMintShareBps[partner] = mintShareBps;
        partnerTopUpShareBps[partner] = topUpShareBps;
        emit PartnerSharesSet(partner, mintShareBps, topUpShareBps);
    }

    function setMinter(address newMinter) external onlyOwner {
        minter = newMinter;
        emit MinterSet(newMinter);
    }

    function setTransferGuard(ITransferGuard guard) external onlyOwner {
        transferGuard = guard;
        emit TransferGuardSet(address(guard));
    }

    // ===== metadata =====

    /// Name, description and image generated on-chain (see `InstanceArt`):
    /// there is no URL to go down or for anyone to change.
    function tokenURI(uint256 tokenId) public view override returns (string memory) {
        _requireOwned(tokenId);
        return InstanceArt.tokenURI(tokenId);
    }

    // ===== transfer =====

    /// Mint and burn go straight through; a transfer between wallets consults
    /// the execution contract's lock.
    function _update(address to, uint256 tokenId, address auth) internal override returns (address from) {
        from = super._update(to, tokenId, auth);
        if (from != address(0) && to != address(0)) {
            ITransferGuard guard = transferGuard;
            if (address(guard) != address(0) && guard.isLocked(tokenId)) revert InstanceLocked(tokenId);
        }
    }
}
