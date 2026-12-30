// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.28;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IUniswapV3Pool} from "@uniswap/v3-core/contracts/interfaces/IUniswapV3Pool.sol";
import {IUniswapV3SwapCallback} from "@uniswap/v3-core/contracts/interfaces/callback/IUniswapV3SwapCallback.sol";
import {TickMath} from "@uniswap/v3-core/contracts/libraries/TickMath.sol";
import {InstanceVault} from "./InstanceVault.sol";
import {IV3PositionAdapter} from "./V3PositionAdapters.sol";
import {TwapPrice} from "./TwapPrice.sol";
import {RangeMint} from "./RangeMint.sol";
import {FullMath} from "@uniswap/v3-core/contracts/libraries/FullMath.sol";

interface IWETH {
    function deposit() external payable;
}

/// Executes the trades of the instances.
///
/// Custody model: each instance (NFT) has a vault (`InstanceVault`) holding
/// what belongs to it. To open, this contract takes the quote token from the
/// vault, swaps it and puts the asset in the vault; to close, the reverse. A
/// liquidity range (limit order, LP) is minted with the vault as the owner of
/// its NFT. Between calls this contract holds only fees not yet withdrawn. The
/// NFT owner withdraws from the vault at any time, without going through here.
///
/// The trades of an instance are started by the operator wallet (the backend
/// signer) or, instead of it, by the signer the owner chose (`setSigner`).
/// Whoever signs decides; this contract limits and records. What a compromised
/// key can do is limited here, not in the backend:
///  - the result of a trade only goes to the vault of the instance;
///  - only markets the owner allowed (one by one, or all with `anyMarket`);
///  - the amount per trade is capped by the owner, who can also pause;
///  - on a direct pool, the executed price is bound to the pool's average price
///    (TWAP);
///  - through the aggregator, exact approval to targets the contract owner
///    approved and a measure of what came back, checked against the average
///    price of a reference pool when the pair has one;
///  - liquidity ranges only in pools of the factory registered for the position
///    manager, with the vault as the owner of the NFT;
///  - the operator's fee is never above `volumeFeeBps`, which is capped at
///    `MAX_VOLUME_FEE_BPS`; a signer's fee is fixed;
///  - a trade that loses more than `lossPauseBps` of its cost pauses the
///    instance.
///
/// Each trade emits an event with the `decision` passed by whoever signed it:
/// the hash of the decision record, published off-chain. It links what was
/// decided to what was executed.
///
/// Not upgradeable: a contract that moves the funds of the vaults must not be
/// able to change its code. A new version means a new contract and new vaults.
contract TradeExecutor is Ownable2Step, ReentrancyGuard, IUniswapV3SwapCallback {
    using SafeERC20 for IERC20;

    uint256 public constant BPS = 10_000;
    /// Cap of the volume fee: 1%.
    uint16 public constant MAX_VOLUME_FEE_BPS = 100;
    uint256 public constant MAX_DEVIATION_BPS = 1_000;
    /// Fee of a signer, per trade: 0.5%. Fixed in the code, so it cannot change
    /// after the owner chose them.
    uint16 private constant SIGNER_FEE_BPS = 50;

    struct Market {
        address base;
        address quote;
        bool enabled;
        /// Window of the average price, in seconds.
        uint32 twapWindow;
        /// How much worse than the average price the executed price may be. It
        /// has to cover the pool fee and the price impact of a normal order.
        uint16 maxDeviationBps;
    }

    /// Limits set by the instance owner. They start at zero: an instance does
    /// not trade until the owner says how much may go into each trade.
    struct Limits {
        uint256 maxPerTrade;
        bool paused;
        /// Allows every market: the registered pools and any pair whose quote
        /// token the contract owner accepts. Skills that hunt for new pools
        /// need it, since the pool does not exist when the owner configures the
        /// instance.
        bool anyMarket;
    }

    struct Position {
        /// Asset bought, held in the vault.
        uint256 base;
        /// Quote spent on the purchase, fee included.
        uint256 cost;
    }

    /// A pair traded through the aggregator. Its key (see `pairKey`) takes the
    /// place of the pool address in the maps of positions and allowed markets.
    struct Pair {
        address base;
        address quote;
    }

    /// The route of a swap through the aggregator: the contract to call and the
    /// calldata, built off-chain.
    struct Route {
        address target;
        bytes data;
    }

    /// A position manager (NFT) of a Uniswap V3 fork.
    struct PositionVenue {
        /// Where the pools of this manager come from.
        address factory;
        /// How to build the calls of this fork.
        IV3PositionAdapter adapter;
        /// Disabling blocks new ranges; open ones can still exit.
        bool enabled;
        /// Ranges here pay no fee (partnership with the AMM).
        bool feeExempt;
        /// Window of the average price, in seconds. 0 = no price guard, only
        /// for AMMs whose pools keep no history.
        uint32 twapWindow;
        /// How many ticks the current price may be away from the average to
        /// open or close a range (100 ticks ≈ 1%).
        uint24 maxTickDeviation;
    }

    /// An open range, whose NFT is in the vault.
    struct Range {
        address manager;
        address pool;
        address base;
        address quote;
        uint128 liquidity;
    }

    /// The parameters of a new range.
    struct RangeOpen {
        uint256 tokenId;
        address manager;
        address pool;
        /// Which of the pool's two tokens is the quote (the fee is counted in
        /// it).
        address quote;
        int24 tickLower;
        int24 tickUpper;
        uint256 amount0;
        uint256 amount1;
        uint256 amount0Min;
        uint256 amount1Min;
        uint16 feeBps;
        uint256 deadline;
        bytes32 decision;
    }

    /// A swap inside the vault, without a position: balancing the two sides of
    /// a liquidity position, converting one quote token into the other (WETH
    /// and USDG) and selling what a range brought in (stop, cancellation). The
    /// pair is that of a pool of a registered manager, whose average price
    /// limits the swap.
    struct VaultSwap {
        uint256 tokenId;
        address manager;
        address pool;
        /// One of the pool's two tokens; the output is the other one.
        address tokenIn;
        uint256 amountIn;
        /// Minimum output, before the fee.
        uint256 minOut;
        uint16 feeBps;
        uint256 deadline;
        bytes32 decision;
    }

    /// The parameters for closing a range.
    struct RangeClose {
        uint256 tokenId;
        uint256 nftId;
        uint256 amount0Min;
        uint256 amount1Min;
        uint16 feeBps;
        uint256 deadline;
        bytes32 decision;
    }

    IERC721 public immutable nft;
    address public immutable weth;
    address public immutable vaultImplementation;

    address public operator;
    address public treasury;
    /// How much worse than the pool's average price a swap in the vault may be,
    /// in basis points. It covers the pool fee (on Ramses, up to nearly 2%) and
    /// the price impact.
    uint16 public vaultSwapDeviationBps = 300;
    /// Maximum fee per trade, on the quote that goes in or comes out. The
    /// operator passes the fee of each trade (zero on partner AMMs), never
    /// above this one.
    uint16 public volumeFeeBps;
    /// Loss in a single trade, in basis points of its cost, above which the
    /// instance is paused automatically. 0 = off.
    uint16 public lossPauseBps;

    mapping(address pool => Market) public markets;
    mapping(uint256 tokenId => Limits) public limits;
    mapping(uint256 tokenId => mapping(address market => bool)) public marketAllowed;
    mapping(uint256 tokenId => mapping(address market => Position)) public positions;
    mapping(uint256 tokenId => mapping(uint256 nftId => Range)) public ranges;
    /// Instances that do not pay the operator's fee (house bots, whitelist).
    mapping(uint256 tokenId => bool) public feeExempt;

    /// A signer chosen by the instance owner, in place of the operator. The
    /// delegation keeps who made it and is only valid while they own the NFT: a
    /// buyer does not inherit the seller's signer.
    struct Delegation {
        address owner;
        address signer;
    }

    mapping(uint256 tokenId => Delegation) private _delegations;

    /// Fees accrued and not yet withdrawn, by beneficiary and token.
    mapping(address account => mapping(address token => uint256)) public claimable;

    /// Routing contracts that may receive the input of a swap.
    mapping(address target => bool) public aggregators;
    /// Tokens accepted as quote in the aggregator and in ranges.
    mapping(address token => bool) public quoteTokens;
    /// The pair of each key already used.
    mapping(address key => Pair) public pairs;
    /// Registered pool whose average price also limits the pair's swaps through
    /// the aggregator. `address(0)` = pair with no price reference.
    mapping(address key => address) public referencePool;
    mapping(address manager => PositionVenue) public positionVenues;

    /// Pool with a swap in progress; only it may call the callback.
    address private _activePool;

    event VaultCreated(uint256 indexed tokenId, address vault);
    event PositionOpened(
        uint256 indexed tokenId, address indexed market, uint256 quoteIn, uint256 fee, uint256 baseOut, bytes32 decision
    );
    event PositionClosed(
        uint256 indexed tokenId,
        address indexed market,
        uint256 baseIn,
        uint256 quoteOut,
        uint256 fee,
        int256 pnl,
        bytes32 decision
    );
    event PositionDropped(uint256 indexed tokenId, address indexed market, uint256 base, uint256 cost);
    event RangeOpened(
        uint256 indexed tokenId,
        address indexed manager,
        uint256 indexed nftId,
        address pool,
        uint128 liquidity,
        uint256 amount0,
        uint256 amount1,
        uint256 fee,
        bytes32 decision
    );
    event RangeClosed(
        uint256 indexed tokenId,
        address indexed manager,
        uint256 indexed nftId,
        uint256 baseOut,
        uint256 quoteOut,
        uint256 fee,
        bytes32 decision
    );
    event RangeDropped(uint256 indexed tokenId, address indexed manager, uint256 indexed nftId);
    event Wrapped(uint256 indexed tokenId, uint256 amount);
    event VaultSwapped(
        uint256 indexed tokenId,
        address indexed pool,
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 amountOut,
        uint256 fee,
        bytes32 decision
    );
    event VaultSwapDeviationSet(uint16 deviationBps);
    event LimitsSet(uint256 indexed tokenId, uint256 maxPerTrade, bool paused, bool anyMarket);
    event MarketAllowedSet(uint256 indexed tokenId, address indexed market, bool allowed);
    event FeeExemptSet(uint256 indexed tokenId, bool exempt);
    event SignerSet(uint256 indexed tokenId, address indexed owner, address signer);
    event Withdrawn(address indexed account, address indexed token, uint256 amount);
    event MarketSet(
        address indexed pool, address base, address quote, bool enabled, uint32 twapWindow, uint16 maxDeviationBps
    );
    event OperatorSet(address operator);
    event TreasurySet(address treasury);
    event VolumeFeeSet(uint16 volumeFeeBps);
    event AggregatorSet(address indexed target, bool allowed);
    event QuoteTokenSet(address indexed token, bool allowed);
    event PairReferenceSet(address indexed key, address indexed pool);
    event PositionVenueSet(
        address indexed manager,
        address factory,
        address adapter,
        bool enabled,
        bool feeExempt,
        uint32 twapWindow,
        uint24 maxTickDeviation
    );
    event LossPauseSet(uint16 lossPauseBps);
    event InstanceAutoPaused(uint256 indexed tokenId, address indexed market, uint256 cost, uint256 proceeds);

    error NotOperator();
    error NotSigner(uint256 tokenId);
    error NotInstanceOwner(uint256 tokenId);
    error Expired();
    error LengthMismatch();
    error EmptyBatch();
    error MarketDisabled(address pool);
    error MarketNotAllowed(uint256 tokenId, address market);
    error InstancePaused(uint256 tokenId);
    error OverTradeLimit(uint256 tokenId, uint256 amount, uint256 maxPerTrade);
    error ZeroAmount();
    error PositionExists(uint256 tokenId, address market);
    error NoPosition(uint256 tokenId, address market);
    error PositionStillHeld(uint256 tokenId, address market);
    error InsufficientOutput(uint256 out, uint256 minOut);
    error PriceDeviation(uint256 out, uint256 expectedAtTwap);
    error SwapNotFilled();
    error BadCallback();
    error InvalidMarket();
    error FeeTooHigh(uint16 feeBps, uint16 maxBps);
    error ZeroAddress();
    error NothingToWithdraw();
    error AggregatorNotAllowed(address target);
    error QuoteTokenNotAllowed(address token);
    error InvalidPair();
    error AggregatorCallFailed();
    error VenueDisabled(address manager);
    error InvalidRange();
    error NoRange(uint256 tokenId, uint256 nftId);
    error RangeStillHeld(uint256 tokenId, uint256 nftId);
    error RangeNotInVault(uint256 nftId);
    error RangePriceDeviation(int24 spot, int24 mean);
    error DeviationTooHigh(uint16 deviationBps);

    modifier onlyInstanceOwner(uint256 tokenId) {
        if (nft.ownerOf(tokenId) != msg.sender) revert NotInstanceOwner(tokenId);
        _;
    }

    constructor(
        address initialOwner,
        IERC721 nft_,
        address weth_,
        address operator_,
        address treasury_,
        uint16 volumeFeeBps_
    ) Ownable(initialOwner) {
        if (address(nft_) == address(0) || weth_ == address(0) || treasury_ == address(0)) {
            revert ZeroAddress();
        }
        if (volumeFeeBps_ > MAX_VOLUME_FEE_BPS) revert FeeTooHigh(volumeFeeBps_, MAX_VOLUME_FEE_BPS);
        nft = nft_;
        weth = weth_;
        vaultImplementation = address(new InstanceVault());
        operator = operator_;
        treasury = treasury_;
        volumeFeeBps = volumeFeeBps_;

        emit OperatorSet(operator_);
        emit TreasurySet(treasury_);
        emit VolumeFeeSet(volumeFeeBps_);
    }

    // ===== vaults =====

    /// The address of an instance's vault, whether it exists or not. Funds can
    /// be deposited there before it is created.
    function vaultOf(uint256 tokenId) public view returns (address) {
        return Clones.predictDeterministicAddress(vaultImplementation, bytes32(tokenId));
    }

    /// Creates the vault. Anyone can call it; the executor also creates it on
    /// the first trade.
    function createVault(uint256 tokenId) external returns (address) {
        return address(_vault(tokenId));
    }

    function _vault(uint256 tokenId) private returns (InstanceVault vault) {
        vault = InstanceVault(payable(vaultOf(tokenId)));
        if (address(vault).code.length == 0) {
            Clones.cloneDeterministic(vaultImplementation, bytes32(tokenId));
            vault.initialize(nft, tokenId);
            emit VaultCreated(tokenId, address(vault));
        }
    }

    /// Wraps the ETH in the vault into WETH, so the instance can trade with it.
    /// Depositing plain ETH in the vault is the simplest path for the owner.
    function wrapNative(uint256 tokenId) external nonReentrant {
        _feeFor(tokenId, 0);
        InstanceVault vault = _vault(tokenId);
        uint256 amount = address(vault).balance;
        if (amount == 0) revert ZeroAmount();
        vault.execute(weth, amount, abi.encodeCall(IWETH.deposit, ()));
        emit Wrapped(tokenId, amount);
    }

    // ===== instance owner =====

    function setLimits(uint256 tokenId, uint256 maxPerTrade, bool paused, bool anyMarket)
        external
        onlyInstanceOwner(tokenId)
    {
        limits[tokenId] = Limits({maxPerTrade: maxPerTrade, paused: paused, anyMarket: anyMarket});
        emit LimitsSet(tokenId, maxPerTrade, paused, anyMarket);
    }

    function setMarketAllowed(uint256 tokenId, address market, bool allowed) external onlyInstanceOwner(tokenId) {
        marketAllowed[tokenId][market] = allowed;
        emit MarketAllowedSet(tokenId, market, allowed);
    }

    /// Chooses who trades this instance in place of the operator: opening and
    /// closing positions and ranges and wrapping ETH, under the same guards
    /// (limits, allowed markets, aggregators, average price). The operator
    /// loses access, including to the positions it opened. The signer's fee is
    /// theirs. `address(0)` hands the instance back to the operator.
    ///
    /// The signer earns on every trade, and the cap per trade does not limit
    /// how many they make: point it at someone you trust, or at a contract that
    /// limits the total.
    function setSigner(uint256 tokenId, address signer) external onlyInstanceOwner(tokenId) {
        _delegations[tokenId] = Delegation({owner: msg.sender, signer: signer});
        emit SignerSet(tokenId, msg.sender, signer);
    }

    /// The signer in force; `address(0)` if there is none, or if the NFT
    /// changed owners after the delegation.
    function signerOf(uint256 tokenId) public view returns (address) {
        Delegation memory delegation = _delegations[tokenId];
        if (delegation.signer == address(0) || nft.ownerOf(tokenId) != delegation.owner) return address(0);
        return delegation.signer;
    }

    /// Drops the record of a position without selling: the asset stays in the
    /// vault and the owner takes care of it. No fee.
    ///
    /// The owner can always call it. The operator only when the asset is no
    /// longer in the vault (the owner withdrew it).
    function dropPosition(uint256 tokenId, address market) external {
        Position memory position = positions[tokenId][market];
        if (position.base == 0) revert NoPosition(tokenId, market);
        if (msg.sender != nft.ownerOf(tokenId)) {
            if (msg.sender != operator) revert NotInstanceOwner(tokenId);
            if (IERC20(_baseOf(market)).balanceOf(vaultOf(tokenId)) != 0) revert PositionStillHeld(tokenId, market);
        }
        delete positions[tokenId][market];
        emit PositionDropped(tokenId, market, position.base, position.cost);
    }

    /// Drops the record of a range. The owner always can (and withdraws the NFT
    /// from the vault to manage it); the operator only when the NFT is no
    /// longer in the vault.
    function dropRange(uint256 tokenId, uint256 nftId) external {
        Range memory range = ranges[tokenId][nftId];
        if (range.manager == address(0)) revert NoRange(tokenId, nftId);
        if (msg.sender != nft.ownerOf(tokenId)) {
            if (msg.sender != operator) revert NotInstanceOwner(tokenId);
            if (_holdsNft(range.manager, nftId, vaultOf(tokenId))) revert RangeStillHeld(tokenId, nftId);
        }
        delete ranges[tokenId][nftId];
        emit RangeDropped(tokenId, range.manager, nftId);
    }

    function _holdsNft(address collection, uint256 id, address holder) private view returns (bool) {
        try IERC721(collection).ownerOf(id) returns (address current) {
            return current == holder;
        } catch {
            return false;
        }
    }

    // ===== trading: open =====

    /// A batched swap: what went in and what came out, to be split among the
    /// instances in proportion to what each one put in.
    struct Batch {
        address market;
        address tokenIn;
        address tokenOut;
        uint256 amountIn;
        uint256 amountOut;
        uint16 feeBps;
        bytes32 decision;
    }

    /// What each instance put into a batch.
    struct Shares {
        InstanceVault[] vaults;
        /// Opening: quote taken from the vault, fee included. Closing: asset
        /// sold.
        uint256[] gross;
        /// Opening: the fee of each one. Closing: unused.
        uint256[] fees;
    }

    /// Opens a position for one or more instances in the same swap, directly on
    /// a registered pool. With several it is a copy trade: they all enter at
    /// the same average price, and the asset bought is split in proportion to
    /// what each one put in (net of the fee).
    function openPositions(
        uint256[] calldata tokenIds,
        address pool,
        uint256[] calldata quoteIns,
        uint256 minBaseOut,
        uint16 feeBps,
        uint256 deadline,
        bytes32 decision
    ) external nonReentrant {
        _checkBatch(tokenIds.length, quoteIns.length, deadline);
        feeBps = _feeFor(tokenIds, feeBps);
        Market memory market = markets[pool];
        if (!market.enabled) revert MarketDisabled(pool);

        Batch memory batch = Batch(pool, market.quote, market.base, 0, 0, feeBps, decision);
        Shares memory shares = _takeQuotes(tokenIds, quoteIns, batch);
        batch.amountOut = _swapChecked(pool, market, market.quote, market.base, batch.amountIn, minBaseOut);
        _recordPositions(tokenIds, shares, batch);
    }

    /// Opens a position by swapping through the aggregator. Same entry guards
    /// as the direct pool; the difference is where the price comes from.
    function openViaAggregator(
        uint256[] calldata tokenIds,
        Pair calldata pair,
        uint256[] calldata quoteIns,
        uint256 minBaseOut,
        uint16 feeBps,
        uint256 deadline,
        bytes32 decision,
        Route calldata route
    ) external nonReentrant {
        _checkBatch(tokenIds.length, quoteIns.length, deadline);
        feeBps = _feeFor(tokenIds, feeBps);
        if (!quoteTokens[pair.quote]) revert QuoteTokenNotAllowed(pair.quote);

        address key = _usePair(pair);
        Batch memory batch = Batch(key, pair.quote, pair.base, 0, 0, feeBps, decision);
        Shares memory shares = _takeQuotes(tokenIds, quoteIns, batch);
        batch.amountOut = _aggregatorSwap(key, route, pair.quote, pair.base, batch.amountIn, minBaseOut);
        _recordPositions(tokenIds, shares, batch);
    }

    /// Who may trade these instances and at what fee: see the version for a
    /// single instance.
    function _feeFor(uint256[] calldata tokenIds, uint16 feeBps) private view returns (uint16 charged) {
        for (uint256 i = 0; i < tokenIds.length; i++) {
            charged = _feeFor(tokenIds[i], feeBps);
        }
    }

    /// An instance has one party trading it at a time: the signer its owner
    /// chose or, without one, the Lucrios operator. With a signer, the operator
    /// neither opens nor closes anything.
    ///
    /// The operator passes the fee of each trade (zero on partner AMMs), up to
    /// `volumeFeeBps`. The signer's is fixed and is theirs to keep; asking for
    /// zero gives it up, which is the case of an owner trading their own
    /// instance.
    function _feeFor(uint256 tokenId, uint16 feeBps) private view returns (uint16) {
        address active = signerOf(tokenId);
        if (active == address(0)) active = operator;
        if (msg.sender != active) revert NotSigner(tokenId);
        if (msg.sender != operator) return feeBps == 0 ? 0 : SIGNER_FEE_BPS;
        if (feeBps > volumeFeeBps) revert FeeTooHigh(feeBps, volumeFeeBps);
        return feeBps;
    }

    function _checkBatch(uint256 count, uint256 otherCount, uint256 deadline) private view {
        if (block.timestamp > deadline) revert Expired();
        if (count == 0) revert EmptyBatch();
        if (otherCount != count) revert LengthMismatch();
    }

    /// Checks the limits of each instance, takes the quote from the vault and
    /// sets the fee aside. `batch.amountIn` ends up with the total to swap.
    function _takeQuotes(uint256[] calldata tokenIds, uint256[] calldata quoteIns, Batch memory batch)
        private
        returns (Shares memory shares)
    {
        uint256 count = tokenIds.length;
        shares = Shares(new InstanceVault[](count), new uint256[](count), new uint256[](count));
        for (uint256 i = 0; i < count; i++) {
            uint256 tokenId = tokenIds[i];
            _checkCanOpen(tokenId, batch.market, quoteIns[i]);
            if (positions[tokenId][batch.market].base != 0) revert PositionExists(tokenId, batch.market);

            shares.vaults[i] = _vault(tokenId);
            uint256 received = _take(shares.vaults[i], batch.tokenIn, quoteIns[i]);
            uint256 fee = _fee(tokenId, received, batch.feeBps);
            _creditFee(batch.tokenIn, fee);
            shares.gross[i] = received;
            shares.fees[i] = fee;
            batch.amountIn += received - fee;
        }
    }

    /// Splits the asset bought, puts each share in its vault and records the
    /// position.
    function _recordPositions(uint256[] calldata tokenIds, Shares memory shares, Batch memory batch) private {
        uint256 count = tokenIds.length;
        uint256 distributed;
        for (uint256 i = 0; i < count; i++) {
            // The last one takes the rounding remainder.
            uint256 share = i == count - 1
                ? batch.amountOut - distributed
                : FullMath.mulDiv(batch.amountOut, shares.gross[i] - shares.fees[i], batch.amountIn);
            distributed += share;
            // A position with zero asset is not a position: it could not be
            // closed.
            if (share == 0) revert ZeroAmount();

            uint256 tokenId = tokenIds[i];
            positions[tokenId][batch.market] = Position({base: share, cost: shares.gross[i]});
            IERC20(batch.tokenOut).safeTransfer(address(shares.vaults[i]), share);
            emit PositionOpened(tokenId, batch.market, shares.gross[i], shares.fees[i], share, batch.decision);
        }
    }

    function _checkCanOpen(uint256 tokenId, address market, uint256 quoteIn) private view {
        Limits memory limit = limits[tokenId];
        if (limit.paused) revert InstancePaused(tokenId);
        if (!limit.anyMarket && !marketAllowed[tokenId][market]) revert MarketNotAllowed(tokenId, market);
        if (quoteIn == 0) revert ZeroAmount();
        if (quoteIn > limit.maxPerTrade) revert OverTradeLimit(tokenId, quoteIn, limit.maxPerTrade);
    }

    // ===== trading: close =====

    /// Closes the position of one or more instances in the same swap, directly
    /// on the pool. The quote received is split in proportion to the asset
    /// sold; the fee comes out of each share, and the rest goes back to the
    /// vault.
    ///
    /// Closing ignores the pause and the limits: those are guards for entering,
    /// and a stop must always be able to exit. It also works on a disabled
    /// market.
    function closePositions(
        uint256[] calldata tokenIds,
        address pool,
        uint256 minQuoteOut,
        uint16 feeBps,
        uint256 deadline,
        bytes32 decision
    ) external nonReentrant {
        _checkBatch(tokenIds.length, tokenIds.length, deadline);
        feeBps = _feeFor(tokenIds, feeBps);
        Market memory market = markets[pool];
        if (market.base == address(0)) revert InvalidMarket();

        Batch memory batch = Batch(pool, market.base, market.quote, 0, 0, feeBps, decision);
        Shares memory shares = _takePositions(tokenIds, batch);
        batch.amountOut = _swapChecked(pool, market, market.base, market.quote, batch.amountIn, minQuoteOut);
        _settleAll(tokenIds, shares, batch);
    }

    /// Closes by swapping through the aggregator. It ignores the pause, the
    /// limits and the list of quote tokens: whoever holds a position must be
    /// able to exit.
    function closeViaAggregator(
        uint256[] calldata tokenIds,
        Pair calldata pair,
        uint256 minQuoteOut,
        uint16 feeBps,
        uint256 deadline,
        bytes32 decision,
        Route calldata route
    ) external nonReentrant {
        _checkBatch(tokenIds.length, tokenIds.length, deadline);
        feeBps = _feeFor(tokenIds, feeBps);
        address key = pairKey(pair.base, pair.quote);
        if (pairs[key].base == address(0)) revert InvalidPair();

        Batch memory batch = Batch(key, pair.base, pair.quote, 0, 0, feeBps, decision);
        Shares memory shares = _takePositions(tokenIds, batch);
        batch.amountOut = _aggregatorSwap(key, route, pair.base, pair.quote, batch.amountIn, minQuoteOut);
        _settleAll(tokenIds, shares, batch);
    }

    /// Takes the asset of the position from each vault. If the owner withdrew
    /// part of it, sells what is left; if they withdrew it all, the position
    /// has to be dropped (`dropPosition`) first.
    function _takePositions(uint256[] calldata tokenIds, Batch memory batch) private returns (Shares memory shares) {
        uint256 count = tokenIds.length;
        shares = Shares(new InstanceVault[](count), new uint256[](count), new uint256[](0));
        for (uint256 i = 0; i < count; i++) {
            uint256 tokenId = tokenIds[i];
            uint256 amount = positions[tokenId][batch.market].base;
            if (amount == 0) revert NoPosition(tokenId, batch.market);

            shares.vaults[i] = _vault(tokenId);
            uint256 held = IERC20(batch.tokenIn).balanceOf(address(shares.vaults[i]));
            if (held < amount) amount = held;
            if (amount == 0) revert NoPosition(tokenId, batch.market);

            shares.gross[i] = _take(shares.vaults[i], batch.tokenIn, amount);
            batch.amountIn += shares.gross[i];
        }
    }

    function _settleAll(uint256[] calldata tokenIds, Shares memory shares, Batch memory batch) private {
        uint256 count = tokenIds.length;
        uint256 distributed;
        for (uint256 i = 0; i < count; i++) {
            // The last one takes the rounding remainder.
            uint256 proceeds = i == count - 1
                ? batch.amountOut - distributed
                : FullMath.mulDiv(batch.amountOut, shares.gross[i], batch.amountIn);
            distributed += proceeds;
            _settle(tokenIds[i], shares.vaults[i], shares.gross[i], proceeds, batch);
        }
    }

    /// Settles the position of an instance: sets the fee aside and puts the
    /// rest in the vault.
    function _settle(uint256 tokenId, InstanceVault vault, uint256 sold, uint256 proceeds, Batch memory batch) private {
        Position memory position = positions[tokenId][batch.market];
        delete positions[tokenId][batch.market];
        // If the owner withdrew part of the asset, the cost of what was sold is
        // the proportional part.
        uint256 cost = sold >= position.base ? position.cost : FullMath.mulDiv(position.cost, sold, position.base);

        uint256 fee = _fee(tokenId, proceeds, batch.feeBps);
        _creditFee(batch.tokenOut, fee);
        _checkLoss(tokenId, batch.market, cost, proceeds);

        IERC20(batch.tokenOut).safeTransfer(address(vault), proceeds - fee);
        emit PositionClosed(
            tokenId, batch.market, sold, proceeds, fee, int256(proceeds - fee) - int256(cost), batch.decision
        );
    }

    /// Losing almost everything in a single trade is not the outcome of a
    /// strategy: either the market broke or someone is executing against the
    /// owner. The instance stops opening positions until the owner looks at it
    /// and turns it back on.
    function _checkLoss(uint256 tokenId, address market, uint256 cost, uint256 proceeds) private {
        if (lossPauseBps != 0 && proceeds * BPS < cost * (BPS - lossPauseBps)) {
            limits[tokenId].paused = true;
            emit InstanceAutoPaused(tokenId, market, cost, proceeds);
        }
    }

    // ===== trading: liquidity ranges (limit order, LP) =====

    /// Opens a range in a pool of a registered Uniswap V3 fork. The NFT of the
    /// range is minted to the vault. The fee applies to the quote that actually
    /// went into the range, and is taken from the vault separately.
    function openRange(RangeOpen calldata p) external nonReentrant returns (uint256 nftId) {
        if (block.timestamp > p.deadline) revert Expired();
        _feeFor(p.tokenId, p.feeBps);
        PositionVenue memory venue = positionVenues[p.manager];
        if (!venue.enabled) revert VenueDisabled(p.manager);

        (address token0, address token1) = venue.adapter.poolTokens(venue.factory, p.pool);
        _checkRangePrice(venue, p.pool);
        if (p.quote != token0 && p.quote != token1) revert InvalidRange();
        if (!quoteTokens[p.quote]) revert QuoteTokenNotAllowed(p.quote);
        if (p.amount0 == 0 && p.amount1 == 0) revert ZeroAmount();
        bool quoteIs0 = p.quote == token0;
        // The cap per trade applies to the quote going in. An asset-only range
        // (selling, through a limit order, what is already in the vault) brings
        // no new money, but still requires an active instance and an allowed
        // market, so it counts as 1.
        uint256 quoteIn = quoteIs0 ? p.amount0 : p.amount1;
        _checkCanOpen(p.tokenId, p.pool, quoteIn == 0 ? 1 : quoteIn);

        InstanceVault vault = _vault(p.tokenId);
        RangeMint.Minted memory minted = RangeMint.mint(venue.adapter, p, vault, token0, token1);
        nftId = minted.nftId;

        uint256 fee =
            venue.feeExempt ? 0 : _fee(p.tokenId, quoteIs0 ? minted.used0 : minted.used1, _feeFor(p.tokenId, p.feeBps));
        if (fee > 0) {
            _take(vault, p.quote, fee);
            _creditFee(p.quote, fee);
        }

        _recordRange(p, minted, quoteIs0 ? token1 : token0, fee);
    }

    function _recordRange(RangeOpen calldata p, RangeMint.Minted memory m, address base, uint256 fee) private {
        ranges[p.tokenId][m.nftId] =
            Range({manager: p.manager, pool: p.pool, base: base, quote: p.quote, liquidity: m.liquidity});
        emit RangeOpened(p.tokenId, p.manager, m.nftId, p.pool, m.liquidity, m.used0, m.used1, fee, p.decision);
    }

    /// Withdraws the whole range, with the fees earned in the pool, and burns
    /// the NFT. Our fee applies to the quote that came out; the rest goes back
    /// to the vault. It works with the manager disabled: whoever holds a
    /// position can always exit.
    function closeRange(RangeClose calldata p) external nonReentrant {
        if (block.timestamp > p.deadline) revert Expired();
        uint16 feeBps = _feeFor(p.tokenId, p.feeBps);
        Range memory range = ranges[p.tokenId][p.nftId];
        if (range.manager == address(0)) revert NoRange(p.tokenId, p.nftId);
        delete ranges[p.tokenId][p.nftId];

        PositionVenue memory venue = positionVenues[range.manager];
        _checkRangePrice(venue, range.pool);
        InstanceVault vault = _vault(p.tokenId);
        (uint256 baseOut, uint256 quoteOut) = _exitRange(
            vault,
            range,
            venue.adapter.exitCall(p.nftId, range.liquidity, p.amount0Min, p.amount1Min, address(this), p.deadline)
        );

        uint256 fee = venue.feeExempt ? 0 : _fee(p.tokenId, quoteOut, feeBps);
        _creditFee(range.quote, fee);
        if (baseOut > 0) IERC20(range.base).safeTransfer(address(vault), baseOut);
        if (quoteOut > fee) IERC20(range.quote).safeTransfer(address(vault), quoteOut - fee);
        emit RangeClosed(p.tokenId, range.manager, p.nftId, baseOut, quoteOut, fee, p.decision);
    }

    /// The pool's current price has to be close to the average. Together with
    /// the pool itself, which only accepts a one-sided deposit away from the
    /// current price, this puts a sell order above the average price and a buy
    /// order below it.
    ///
    /// It also applies to closing: if the price is off, whoever trades waits;
    /// the owner is not stuck, because they can withdraw the NFT from the vault
    /// and exit on their own.
    function _checkRangePrice(PositionVenue memory venue, address pool) private view {
        if (venue.twapWindow == 0) return;
        (int24 spot, int24 mean) = venue.adapter.ticks(pool, venue.twapWindow);
        int256 gap = int256(spot) - int256(mean);
        if (gap < 0) gap = -gap;
        if (uint256(gap) > venue.maxTickDeviation) revert RangePriceDeviation(spot, mean);
    }

    /// The vault (owner of the NFT) calls the manager; the amounts arrive here
    /// and are measured.
    function _exitRange(InstanceVault vault, Range memory range, bytes memory exitData)
        private
        returns (uint256 baseOut, uint256 quoteOut)
    {
        uint256 baseBefore = IERC20(range.base).balanceOf(address(this));
        uint256 quoteBefore = IERC20(range.quote).balanceOf(address(this));
        vault.execute(range.manager, 0, exitData);
        baseOut = IERC20(range.base).balanceOf(address(this)) - baseBefore;
        quoteOut = IERC20(range.quote).balanceOf(address(this)) - quoteBefore;
    }

    // ===== trading: swap in the vault (ranges) =====

    /// Swaps `amountIn` of a token in the vault for the other token of the same
    /// pool, through the aggregator, and returns the output to the vault. It
    /// records no position: what comes in stays in the vault, for a range or
    /// for the owner.
    ///
    ///  - One of the two sides is always an accepted quote token.
    ///  - Spending quote on an asset is an entry: active instance, allowed
    ///    market (the pool), cap per trade and manager enabled. Swapping one
    ///    quote for the other only checks the pause and the cap.
    ///  - Selling an asset for quote is an exit: always allowed, like closing.
    ///  - The output respects the pool's average price, within
    ///    `vaultSwapDeviationBps`. A manager without a window (pool without
    ///    history) only has the requested minimum.
    ///  - The fee is that of the range: on the quote, zero on a partner AMM.
    function swapInVault(VaultSwap calldata p, Route calldata route) external nonReentrant returns (uint256 amountOut) {
        if (block.timestamp > p.deadline) revert Expired();
        uint16 feeBps = _feeFor(p.tokenId, p.feeBps);
        PositionVenue memory venue = positionVenues[p.manager];
        address tokenOut = _swapPair(venue, p);

        bool quoteIn = quoteTokens[p.tokenIn];
        InstanceVault vault = _vault(p.tokenId);
        uint256 fee;
        uint256 swapIn = _take(vault, p.tokenIn, p.amountIn);
        if (quoteIn && !venue.feeExempt) {
            fee = _fee(p.tokenId, swapIn, feeBps);
            swapIn -= fee;
        }
        amountOut = _aggregatorSwap(address(0), route, p.tokenIn, tokenOut, swapIn, p.minOut);
        _checkSwapPrice(venue, p.pool, p.tokenIn, tokenOut, swapIn, amountOut);
        if (!quoteIn && !venue.feeExempt) {
            fee = _fee(p.tokenId, amountOut, feeBps);
            amountOut -= fee;
        }
        _creditFee(quoteIn ? p.tokenIn : tokenOut, fee);
        IERC20(tokenOut).safeTransfer(address(vault), amountOut);
        emit VaultSwapped(p.tokenId, p.pool, p.tokenIn, tokenOut, p.amountIn, amountOut, fee, p.decision);
    }

    /// Checks the pair of the swap and the entry guards. Returns the output
    /// token.
    function _swapPair(PositionVenue memory venue, VaultSwap calldata p) private view returns (address tokenOut) {
        if (address(venue.adapter) == address(0)) revert VenueDisabled(p.manager);
        (address token0, address token1) = venue.adapter.poolTokens(venue.factory, p.pool);
        if (p.tokenIn != token0 && p.tokenIn != token1) revert InvalidPair();
        tokenOut = p.tokenIn == token0 ? token1 : token0;

        bool quoteIn = quoteTokens[p.tokenIn];
        bool quoteOut = quoteTokens[tokenOut];
        if (!quoteIn && !quoteOut) revert QuoteTokenNotAllowed(tokenOut);
        if (!quoteIn) return tokenOut;

        Limits memory limit = limits[p.tokenId];
        if (quoteOut) {
            if (limit.paused) revert InstancePaused(p.tokenId);
            if (p.amountIn > limit.maxPerTrade) revert OverTradeLimit(p.tokenId, p.amountIn, limit.maxPerTrade);
            return tokenOut;
        }
        if (!venue.enabled) revert VenueDisabled(p.manager);
        _checkCanOpen(p.tokenId, p.pool, p.amountIn);
    }

    /// The output of a swap in the vault against the pool's average price.
    function _checkSwapPrice(
        PositionVenue memory venue,
        address pool,
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 amountOut
    ) private view {
        if (venue.twapWindow == 0) return;
        (, int24 mean) = venue.adapter.ticks(pool, venue.twapWindow);
        uint256 expected = TwapPrice.quoteAtTick(mean, tokenIn, tokenOut, amountIn);
        if (amountOut * BPS < expected * (BPS - vaultSwapDeviationBps)) revert PriceDeviation(amountOut, expected);
    }

    // ===== through the aggregator =====

    /// Key of a pair on the aggregator path. It plays the role of the pool
    /// address: it is what the owner passes to `setMarketAllowed` to allow the
    /// pair.
    function pairKey(address base, address quote) public pure returns (address) {
        return address(uint160(uint256(keccak256(abi.encode(base, quote)))));
    }

    /// Base token of a market, be it a registered pool or a pair.
    function _baseOf(address market) private view returns (address) {
        address base = markets[market].base;
        return base != address(0) ? base : pairs[market].base;
    }

    /// Checks the pair and records its key the first time.
    function _usePair(Pair calldata pair) private returns (address key) {
        if (pair.base == address(0) || pair.quote == address(0) || pair.base == pair.quote) revert InvalidPair();
        key = pairKey(pair.base, pair.quote);
        // The key cannot match a registered pool: both share the position maps.
        if (markets[key].base != address(0)) revert InvalidPair();
        if (pairs[key].base == address(0)) pairs[key] = Pair(pair.base, pair.quote);
    }

    /// Hands `amountIn` of `tokenIn` to the aggregator and measures what came
    /// back.
    ///
    /// The contract does not understand the route; what it guarantees is what
    /// it measures:
    ///  - the aggregator can only pull `amountIn` (exact approval, reset right
    ///    after), so the fees held here are out of reach;
    ///  - the whole input was consumed;
    ///  - the output arrived in this contract and is at least `minOut`;
    ///  - if the pair has a reference pool, the output respects its average
    ///    price, within that market's tolerance.
    function _aggregatorSwap(
        address key,
        Route calldata route,
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 minOut
    ) private returns (uint256 amountOut) {
        if (!aggregators[route.target]) revert AggregatorNotAllowed(route.target);

        uint256 inBefore = IERC20(tokenIn).balanceOf(address(this));
        uint256 outBefore = IERC20(tokenOut).balanceOf(address(this));

        IERC20(tokenIn).forceApprove(route.target, amountIn);
        (bool ok,) = route.target.call(route.data);
        if (!ok) revert AggregatorCallFailed();
        IERC20(tokenIn).forceApprove(route.target, 0);

        // The positions were sized by the full amount: any input left over or
        // missing is an error, as on the direct pool.
        if (IERC20(tokenIn).balanceOf(address(this)) + amountIn != inBefore) revert SwapNotFilled();

        amountOut = IERC20(tokenOut).balanceOf(address(this)) - outBefore;
        if (amountOut < minOut) revert InsufficientOutput(amountOut, minOut);

        address priceSource = referencePool[key];
        if (priceSource != address(0)) {
            Market memory market = markets[priceSource];
            uint256 expected = TwapPrice.quoteAtTwap(priceSource, market.twapWindow, tokenIn, tokenOut, amountIn);
            if (amountOut * BPS < expected * (BPS - market.maxDeviationBps)) {
                revert PriceDeviation(amountOut, expected);
            }
        }
    }

    // ===== fee and withdrawal =====

    /// The fee on an amount. The exemption of an instance applies to the
    /// protocol's fee, not to the signer's.
    function _fee(uint256 tokenId, uint256 amount, uint16 feeBps) private view returns (uint256) {
        if (feeBps == 0 || (feeExempt[tokenId] && msg.sender == operator)) return 0;
        return (amount * feeBps) / BPS;
    }

    /// Credits the fee to whoever traded: the operator's goes to the treasury,
    /// the signer's is entirely theirs.
    function _creditFee(address token, uint256 fee) private {
        if (fee > 0) claimable[msg.sender == operator ? treasury : msg.sender][token] += fee;
    }

    /// Withdraws the caller's accrued fees in the given token. Whoever
    /// withdraws pays the gas.
    function withdraw(address token) external nonReentrant returns (uint256 amount) {
        amount = claimable[msg.sender][token];
        if (amount == 0) revert NothingToWithdraw();
        claimable[msg.sender][token] = 0;
        IERC20(token).safeTransfer(msg.sender, amount);
        emit Withdrawn(msg.sender, token, amount);
    }

    // ===== swap and price =====

    /// Takes `amount` from the vault and returns what actually arrived (tokens
    /// with a transfer fee deliver less).
    function _take(InstanceVault vault, address token, uint256 amount) private returns (uint256 received) {
        uint256 before = IERC20(token).balanceOf(address(this));
        vault.transferOut(token, address(this), amount);
        received = IERC20(token).balanceOf(address(this)) - before;
    }

    /// Swaps `amountIn` of `tokenIn` directly on the pool, receiving here.
    /// Talking to the pool without a router takes a third-party contract out of
    /// the path of the money.
    function _swap(address pool, address tokenIn, address tokenOut, uint256 amountIn)
        private
        returns (uint256 amountOut)
    {
        bool zeroForOne = tokenIn < tokenOut;
        uint256 before = IERC20(tokenOut).balanceOf(address(this));

        _activePool = pool;
        (int256 amount0, int256 amount1) = IUniswapV3Pool(pool)
            .swap(
                address(this),
                zeroForOne,
                int256(amountIn),
                // No price limit of its own: minOut and the TWAP are the
                // limits.
                zeroForOne ? TickMath.MIN_SQRT_RATIO + 1 : TickMath.MAX_SQRT_RATIO - 1,
                abi.encode(tokenIn)
            );
        _activePool = address(0);

        // A pool without liquidity for the whole order consumes only part of
        // the input. Here that is an error: the positions were sized by the
        // full amount.
        if (uint256(zeroForOne ? amount0 : amount1) != amountIn) revert SwapNotFilled();
        amountOut = IERC20(tokenOut).balanceOf(address(this)) - before;
    }

    /// Swaps and checks the result against the minimum requested by the caller
    /// and against the pool's average price.
    function _swapChecked(
        address pool,
        Market memory market,
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 minOut
    ) private returns (uint256 amountOut) {
        amountOut = _swap(pool, tokenIn, tokenOut, amountIn);
        if (amountOut < minOut) revert InsufficientOutput(amountOut, minOut);

        uint256 expected = TwapPrice.quoteAtTwap(pool, market.twapWindow, tokenIn, tokenOut, amountIn);
        if (amountOut * BPS < expected * (BPS - market.maxDeviationBps)) revert PriceDeviation(amountOut, expected);
    }

    /// Called by the pool in the middle of the swap to receive the input token.
    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata data) external {
        if (msg.sender != _activePool) revert BadCallback();
        address tokenIn = abi.decode(data, (address));
        uint256 owed = uint256(amount0Delta > 0 ? amount0Delta : amount1Delta);
        IERC20(tokenIn).safeTransfer(msg.sender, owed);
    }

    // ===== administration =====

    /// Exempts an instance from the operator's fee (or stops exempting it). The
    /// operator can do it too: an exemption only takes revenue from the
    /// protocol, never from the user, and it is what the admin panel does for
    /// house bots and the whitelist.
    function setFeeExempt(uint256 tokenId, bool exempt) external {
        if (msg.sender != owner() && msg.sender != operator) revert NotOperator();
        feeExempt[tokenId] = exempt;
        emit FeeExemptSet(tokenId, exempt);
    }

    /// Registers or changes a market. The tokens are checked against the pool
    /// itself. Disabling blocks new entries; open positions can still be
    /// closed.
    function setMarket(
        address pool,
        address base,
        address quote,
        bool enabled,
        uint32 twapWindow,
        uint16 maxDeviationBps
    ) external onlyOwner {
        address token0 = IUniswapV3Pool(pool).token0();
        address token1 = IUniswapV3Pool(pool).token1();
        bool matches = (base == token0 && quote == token1) || (base == token1 && quote == token0);
        if (!matches || twapWindow == 0 || maxDeviationBps > MAX_DEVIATION_BPS) revert InvalidMarket();

        markets[pool] = Market({
            base: base, quote: quote, enabled: enabled, twapWindow: twapWindow, maxDeviationBps: maxDeviationBps
        });
        emit MarketSet(pool, base, quote, enabled, twapWindow, maxDeviationBps);
    }

    /// Registers a position manager of a Uniswap V3 fork: the factory of its
    /// pools and the adapter that builds the calls.
    function setPositionVenue(address manager, PositionVenue calldata venue) external onlyOwner {
        if (manager == address(0) || venue.factory == address(0) || address(venue.adapter) == address(0)) {
            revert ZeroAddress();
        }
        positionVenues[manager] = venue;
        emit PositionVenueSet(
            manager,
            venue.factory,
            address(venue.adapter),
            venue.enabled,
            venue.feeExempt,
            venue.twapWindow,
            venue.maxTickDeviation
        );
    }

    function setOperator(address newOperator) external onlyOwner {
        operator = newOperator;
        emit OperatorSet(newOperator);
    }

    function setTreasury(address newTreasury) external onlyOwner {
        if (newTreasury == address(0)) revert ZeroAddress();
        treasury = newTreasury;
        emit TreasurySet(newTreasury);
    }

    function setVolumeFee(uint16 newVolumeFeeBps) external onlyOwner {
        if (newVolumeFeeBps > MAX_VOLUME_FEE_BPS) revert FeeTooHigh(newVolumeFeeBps, MAX_VOLUME_FEE_BPS);
        volumeFeeBps = newVolumeFeeBps;
        emit VolumeFeeSet(newVolumeFeeBps);
    }

    function setAggregator(address target, bool allowed) external onlyOwner {
        if (target == address(0)) revert ZeroAddress();
        aggregators[target] = allowed;
        emit AggregatorSet(target, allowed);
    }

    function setQuoteToken(address token, bool allowed) external onlyOwner {
        if (token == address(0)) revert ZeroAddress();
        quoteTokens[token] = allowed;
        emit QuoteTokenSet(token, allowed);
    }

    /// Binds the swaps of a pair through the aggregator to the average price of
    /// a registered pool of the same pair. `pool = address(0)` removes the
    /// reference.
    function setPairReference(address base, address quote, address pool) external onlyOwner {
        if (pool != address(0)) {
            Market memory market = markets[pool];
            if (market.base != base || market.quote != quote) revert InvalidMarket();
        }
        address key = pairKey(base, quote);
        referencePool[key] = pool;
        emit PairReferenceSet(key, pool);
    }

    function setVaultSwapDeviation(uint16 newDeviationBps) external onlyOwner {
        if (newDeviationBps > MAX_DEVIATION_BPS) revert DeviationTooHigh(newDeviationBps);
        vaultSwapDeviationBps = newDeviationBps;
        emit VaultSwapDeviationSet(newDeviationBps);
    }

    function setLossPause(uint16 newLossPauseBps) external onlyOwner {
        if (newLossPauseBps > BPS) revert InvalidMarket();
        lossPauseBps = newLossPauseBps;
        emit LossPauseSet(newLossPauseBps);
    }
}
