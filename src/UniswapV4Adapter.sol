// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.28;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/// Identity of a Uniswap v4 pool, as the PoolManager defines it. In v4 all
/// pools live in a single contract; the key tells which is which.
struct PoolKey {
    /// The lower of the two addresses. `address(0)` is native ETH.
    address currency0;
    address currency1;
    uint24 fee;
    int24 tickSpacing;
    address hooks;
}

/// What this contract uses from the Uniswap v4 PoolManager.
interface IPoolManagerLike {
    struct SwapParams {
        bool zeroForOne;
        /// Negative = exact input amount.
        int256 amountSpecified;
        uint160 sqrtPriceLimitX96;
    }

    /// Opens the PoolManager for the caller and calls it back in
    /// `unlockCallback`. Everything owed and everything receivable must be
    /// zeroed when the callback ends.
    function unlock(bytes calldata data) external returns (bytes memory);

    /// Returns the balance of the swap to the caller: `amount0` in the upper
    /// 128 bits, `amount1` in the lower ones. Negative = owed to the
    /// PoolManager.
    function swap(PoolKey calldata key, SwapParams calldata params, bytes calldata hookData)
        external
        returns (int256 delta);

    function sync(address currency) external;
    function settle() external payable returns (uint256 paid);
    function take(address currency, address to, uint256 amount) external;
}

interface IWETH {
    function deposit() external payable;
    function withdraw(uint256 amount) external;
}

/// Swaps directly on a Uniswap v4 pool.
///
/// It exists for tokens the aggregator does not list. To the `TradeExecutor` it
/// is just another target on the aggregator path (`openViaAggregator` /
/// `closeViaAggregator`): it receives the input by allowance, swaps and returns
/// the output to the caller. This keeps the v4 code out of the contract that
/// moves the vaults' funds, and it can be replaced by another one: the contract
/// owner only has to approve the new address in the executor.
///
/// It keeps no balance or allowance between calls and has no privileges: anyone
/// can use it to swap their own tokens. The price guards belong to the caller
/// (in the executor: requested minimum, price reference of the pair and pause
/// on loss).
///
/// How to swap on v4: `unlock` on the PoolManager, which calls back
/// `unlockCallback`; inside it, `swap` returns how much is owed and how much is
/// receivable; the input is paid (`sync` + transfer + `settle`, or `settle`
/// with value for ETH) and the output is taken (`take`).
///
/// Hooks are third-party code that runs in the middle of the swap. A pool
/// without a hook is always allowed; a pool with a hook only if the contract
/// owner approved that hook.
contract UniswapV4Adapter is Ownable2Step, ReentrancyGuard {
    using SafeERC20 for IERC20;

    /// Uniswap price limits: the same in v3 and v4.
    uint160 private constant MIN_SQRT_PRICE = 4295128739;
    uint160 private constant MAX_SQRT_PRICE = 1461446703485210103287273052203988822378723970342;

    IPoolManagerLike public immutable poolManager;
    address public immutable weth;

    mapping(address hooks => bool) public allowedHooks;

    /// True only during a swap started by this contract.
    bool private _swapping;

    event Swapped(
        address indexed caller, address indexed tokenIn, address indexed tokenOut, uint256 amountIn, uint256 amountOut
    );
    event HookSet(address indexed hooks, bool allowed);

    error ZeroAddress();
    error ZeroAmount();
    error HookNotAllowed(address hooks);
    error PoolDoesNotMatchTokens();
    error SwapNotFilled();
    error InsufficientOutput(uint256 out, uint256 minOut);
    error BadCallback();

    constructor(address initialOwner, address poolManager_, address weth_) Ownable(initialOwner) {
        if (poolManager_ == address(0) || weth_ == address(0)) revert ZeroAddress();
        poolManager = IPoolManagerLike(poolManager_);
        weth = weth_;
    }

    /// Swaps `amountIn` of `tokenIn` for `tokenOut` on the pool and delivers
    /// the output to `receiver`. The input is pulled from the caller, by
    /// allowance.
    ///
    /// `tokenIn` and `tokenOut` are always ERC-20. When the pool uses native
    /// ETH and the token is WETH, the contract wraps and unwraps internally.
    function swap(
        PoolKey calldata pool,
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 minOut,
        address receiver
    ) external nonReentrant returns (uint256 amountOut) {
        if (amountIn == 0) revert ZeroAmount();
        if (receiver == address(0)) revert ZeroAddress();
        if (pool.hooks != address(0) && !allowedHooks[pool.hooks]) revert HookNotAllowed(pool.hooks);

        // The two currencies of the pool have to be the two tokens requested;
        // the only accepted difference is native ETH in place of WETH.
        address currencyIn = _poolCurrency(pool, tokenIn);
        address currencyOut = _poolCurrency(pool, tokenOut);
        bool matches = (pool.currency0 == currencyIn && pool.currency1 == currencyOut)
            || (pool.currency0 == currencyOut && pool.currency1 == currencyIn);
        if (!matches || pool.currency0 >= pool.currency1) revert PoolDoesNotMatchTokens();

        IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), amountIn);

        _swapping = true;
        bytes memory result = poolManager.unlock(abi.encode(pool, currencyIn, currencyOut, amountIn, receiver));
        _swapping = false;

        amountOut = abi.decode(result, (uint256));
        if (amountOut < minOut) revert InsufficientOutput(amountOut, minOut);
        emit Swapped(msg.sender, tokenIn, tokenOut, amountIn, amountOut);
    }

    /// Called by the PoolManager while it is open. It only answers to it, and
    /// only during a swap this contract started.
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager) || !_swapping) revert BadCallback();
        (PoolKey memory pool, address currencyIn, address currencyOut, uint256 amountIn, address receiver) =
            abi.decode(data, (PoolKey, address, address, uint256, address));

        bool zeroForOne = currencyIn == pool.currency0;
        int256 delta = poolManager.swap(
            pool,
            IPoolManagerLike.SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: -int256(amountIn),
                // No price limit of its own: the minimum output is the limit.
                sqrtPriceLimitX96: zeroForOne ? MIN_SQRT_PRICE + 1 : MAX_SQRT_PRICE - 1
            }),
            ""
        );
        (int256 owed, int256 gained) = zeroForOne
            ? (int256(int128(delta >> 128)), int256(int128(delta)))
            : (int256(int128(delta)), int256(int128(delta >> 128)));

        // A pool without liquidity for the whole order consumes only part of
        // the input. The caller sized everything by the full amount, so that is
        // an error.
        if (owed != -int256(amountIn) || gained <= 0) revert SwapNotFilled();
        uint256 amountOut = uint256(gained);

        if (currencyIn == address(0)) {
            IWETH(weth).withdraw(amountIn);
            poolManager.settle{value: amountIn}();
        } else {
            poolManager.sync(currencyIn);
            IERC20(currencyIn).safeTransfer(address(poolManager), amountIn);
            poolManager.settle();
        }

        if (currencyOut == address(0)) {
            poolManager.take(address(0), address(this), amountOut);
            IWETH(weth).deposit{value: amountOut}();
            IERC20(weth).safeTransfer(receiver, amountOut);
        } else {
            poolManager.take(currencyOut, receiver, amountOut);
        }

        return abi.encode(amountOut);
    }

    /// How a token appears in the pool: itself, or native ETH when the token is
    /// WETH and the pool uses ETH.
    function _poolCurrency(PoolKey calldata pool, address token) private view returns (address) {
        return token == weth && pool.currency0 == address(0) ? address(0) : token;
    }

    function setHook(address hooks, bool allowed) external onlyOwner {
        if (hooks == address(0)) revert ZeroAddress();
        allowedHooks[hooks] = allowed;
        emit HookSet(hooks, allowed);
    }

    /// ETH only passes through here: it comes from WETH when unwrapping and
    /// from the PoolManager when taking the output of a native ETH pool.
    receive() external payable {
        if (msg.sender != weth && msg.sender != address(poolManager)) revert BadCallback();
    }
}
