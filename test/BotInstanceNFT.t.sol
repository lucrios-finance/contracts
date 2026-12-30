// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {BotInstanceNFT, ITransferGuard} from "../src/BotInstanceNFT.sol";
import {TwapPrice} from "../src/TwapPrice.sol";
import {MockPool, MockWETH} from "./Mocks.sol";

contract MockToken is ERC20 {
    constructor() ERC20("Mock Dollar", "MUSD") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// Token that burns 1% on each transfer.
contract FeeToken is ERC20 {
    constructor() ERC20("Fee Token", "FEE") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            uint256 fee = value / 100;
            super._update(from, address(0), fee);
            value -= fee;
        }
        super._update(from, to, value);
    }
}

contract MockGuard is ITransferGuard {
    mapping(uint256 => bool) public locked;

    function setLocked(uint256 tokenId, bool value) external {
        locked[tokenId] = value;
    }

    function isLocked(uint256 tokenId) external view returns (bool) {
        return locked[tokenId];
    }
}

/// Refuses to receive ETH.
contract Rejector {}

/// On receiving the mint's change, tries to mint again within the same call.
contract ReentrantMinter {
    BotInstanceNFT public immutable nft;
    bool private attacking;

    constructor(BotInstanceNFT nft_) {
        nft = nft_;
    }

    function attack() external payable {
        attacking = true;
        nft.mint{value: msg.value}(address(0));
    }

    receive() external payable {
        if (attacking) {
            attacking = false;
            nft.mint{value: 1 ether}(address(0));
        }
    }

    function onERC721Received(address, address, uint256, bytes calldata) external pure returns (bytes4) {
        return this.onERC721Received.selector;
    }
}

contract BotInstanceNFTTest is Test {
    BotInstanceNFT nft;
    MockToken usd;

    address owner = makeAddr("multisig");
    address treasury = makeAddr("treasury");
    address operator = makeAddr("operator");
    address partner = makeAddr("partner");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    address constant ETH = address(0);
    uint256 constant PRICE = 0.08 ether;
    uint256 constant CAP = 200;

    event Minted(
        uint256 indexed tokenId, address indexed owner, address indexed feeRecipient, address token, uint256 price
    );
    event ToppedUp(
        uint256 indexed tokenId, address indexed payer, address indexed feeRecipient, address token, uint256 amount
    );

    function setUp() public {
        nft = new BotInstanceNFT(owner, treasury, CAP, PRICE);
        usd = new MockToken();
        vm.deal(alice, 100 ether);
        vm.deal(bob, 100 ether);
    }

    // ===== mint =====

    function test_mintAssignsSequentialIdsAndEmitsAttribution() public {
        vm.expectEmit();
        emit Minted(1, alice, partner, ETH, PRICE);
        vm.prank(alice);
        uint256 first = nft.mint{value: PRICE}(partner);

        vm.prank(bob);
        uint256 second = nft.mint{value: PRICE}(address(0));

        assertEq(first, 1);
        assertEq(second, 2);
        assertEq(nft.ownerOf(1), alice);
        assertEq(nft.ownerOf(2), bob);
        assertEq(nft.totalMinted(), 2);
    }

    function test_mintRevenueAccruesToTreasuryUntilWithdrawn() public {
        vm.prank(alice);
        nft.mint{value: PRICE}(address(0));

        assertEq(nft.claimable(treasury, ETH), PRICE);
        assertEq(treasury.balance, 0);
        assertEq(address(nft).balance, PRICE);

        vm.prank(treasury);
        nft.withdraw(ETH);

        assertEq(treasury.balance, PRICE);
        assertEq(nft.claimable(treasury, ETH), 0);
        assertEq(address(nft).balance, 0);
    }

    function test_mintRefundsWhatExceedsThePrice() public {
        uint256 before = alice.balance;
        vm.prank(alice);
        nft.mint{value: PRICE + 1 ether}(address(0));

        assertEq(alice.balance, before - PRICE);
        assertEq(address(nft).balance, PRICE);
    }

    function test_mintRevertsWhenUnderpaid() public {
        vm.expectRevert(abi.encodeWithSelector(BotInstanceNFT.WrongPayment.selector, PRICE, PRICE - 1));
        vm.prank(alice);
        nft.mint{value: PRICE - 1}(address(0));
    }

    function test_mintStopsAtTheCapAndResumesWhenTheCapIsRaised() public {
        vm.prank(owner);
        nft.setPaymentToken(ETH, true, 0);
        for (uint256 i = 0; i < CAP; i++) {
            vm.prank(alice);
            nft.mint(address(0));
        }
        assertEq(nft.totalMinted(), CAP);

        vm.expectRevert(BotInstanceNFT.SoldOut.selector);
        vm.prank(alice);
        nft.mint(address(0));

        // New round: higher cap and new price.
        vm.startPrank(owner);
        nft.setMaxSupply(CAP + 100);
        nft.setPaymentToken(ETH, true, 0.2 ether);
        vm.stopPrank();

        vm.expectRevert(abi.encodeWithSelector(BotInstanceNFT.WrongPayment.selector, 0.2 ether, PRICE));
        vm.prank(alice);
        nft.mint{value: PRICE}(address(0));

        vm.prank(alice);
        assertEq(nft.mint{value: 0.2 ether}(address(0)), CAP + 1);
    }

    function test_maxSupplyOnlyGoesUp() public {
        vm.expectRevert(abi.encodeWithSelector(BotInstanceNFT.MaxSupplyCannotDecrease.selector, CAP, CAP - 1));
        vm.prank(owner);
        nft.setMaxSupply(CAP - 1);
    }

    function test_mintCanBePausedByUnacceptingEth() public {
        vm.prank(owner);
        nft.setPaymentToken(ETH, false, PRICE);

        vm.expectRevert(abi.encodeWithSelector(BotInstanceNFT.TokenNotAccepted.selector, ETH));
        vm.prank(alice);
        nft.mint{value: PRICE}(address(0));
    }

    function test_reentrantMintThroughTheRefundIsBlocked() public {
        ReentrantMinter attacker = new ReentrantMinter(nft);
        vm.deal(address(attacker), 10 ether);

        // The change triggers the reentrancy; the guard reverts the inner call,
        // sending the change fails and the whole transaction reverts.
        vm.expectRevert(BotInstanceNFT.EthTransferFailed.selector);
        attacker.attack{value: PRICE + 2 ether}();
        assertEq(nft.totalMinted(), 0);
    }

    // ===== payment tokens =====

    function test_mintWithAnAcceptedToken() public {
        vm.prank(owner);
        nft.setPaymentToken(address(usd), true, 200e18);
        usd.mint(alice, 200e18);

        vm.startPrank(alice);
        usd.approve(address(nft), 200e18);
        uint256 tokenId = nft.mintWithToken(address(usd), address(0));
        vm.stopPrank();

        assertEq(nft.ownerOf(tokenId), alice);
        assertEq(nft.claimable(treasury, address(usd)), 200e18);

        vm.prank(treasury);
        nft.withdraw(address(usd));
        assertEq(usd.balanceOf(treasury), 200e18);
    }

    function test_unacceptedTokenIsRefusedForMintAndTopUp() public {
        usd.mint(alice, 1000e18);
        vm.startPrank(alice);
        usd.approve(address(nft), type(uint256).max);
        nft.mint{value: PRICE}(address(0));

        vm.expectRevert(abi.encodeWithSelector(BotInstanceNFT.TokenNotAccepted.selector, address(usd)));
        nft.mintWithToken(address(usd), address(0));

        vm.expectRevert(abi.encodeWithSelector(BotInstanceNFT.TokenNotAccepted.selector, address(usd)));
        nft.topUpWithToken(1, address(usd), 10e18, address(0));

        // ETH does not come in through the token path.
        vm.expectRevert(abi.encodeWithSelector(BotInstanceNFT.TokenNotAccepted.selector, ETH));
        nft.mintWithToken(ETH, address(0));
        vm.stopPrank();
    }

    function test_feeOnTransferTokenCreditsWhatActuallyArrived() public {
        FeeToken fee = new FeeToken();
        vm.prank(owner);
        nft.setPaymentToken(address(fee), true, 0);
        fee.mint(alice, 100e18);

        vm.startPrank(alice);
        nft.mint{value: PRICE}(address(0));
        fee.approve(address(nft), 100e18);

        // Asks for 100, 99 arrive: that is what the event and the balance
        // record.
        vm.expectEmit();
        emit ToppedUp(1, alice, address(0), address(fee), 99e18);
        nft.topUpWithToken(1, address(fee), 100e18, address(0));
        vm.stopPrank();

        assertEq(nft.claimable(treasury, address(fee)), 99e18);
        assertEq(fee.balanceOf(address(nft)), 99e18);
    }

    // ===== top-up =====

    function test_topUpEmitsWhatTheBackendCreditsAndAnyoneCanPay() public {
        vm.prank(alice);
        nft.mint{value: PRICE}(address(0));

        vm.expectEmit();
        emit ToppedUp(1, bob, partner, ETH, 0.01 ether);
        vm.prank(bob);
        nft.topUp{value: 0.01 ether}(1, partner);

        assertEq(nft.claimable(treasury, ETH), PRICE + 0.01 ether);
    }

    function test_topUpRejectsZeroAndUnknownInstance() public {
        vm.prank(alice);
        nft.mint{value: PRICE}(address(0));

        vm.expectRevert(BotInstanceNFT.ZeroAmount.selector);
        vm.prank(alice);
        nft.topUp(1, address(0));

        vm.expectRevert(abi.encodeWithSelector(BotInstanceNFT.UnknownInstance.selector, 2));
        vm.prank(alice);
        nft.topUp{value: 1 ether}(2, address(0));
    }

    // ===== partner =====

    function test_partnerShareIsPaidOnlyToAllowlistedAddresses() public {
        // Without a configured share, the address passed receives nothing.
        vm.prank(alice);
        nft.mint{value: PRICE}(alice);
        assertEq(nft.claimable(alice, ETH), 0);
        assertEq(nft.claimable(treasury, ETH), PRICE);

        // Partner with 10% of the mint and 20% of the top-ups.
        vm.prank(owner);
        nft.setPartnerShares(partner, 1_000, 2_000);

        vm.prank(bob);
        nft.mint{value: PRICE}(partner);
        assertEq(nft.claimable(partner, ETH), PRICE / 10);

        vm.prank(bob);
        nft.topUp{value: 1 ether}(2, partner);
        assertEq(nft.claimable(partner, ETH), PRICE / 10 + 0.2 ether);

        uint256 before = partner.balance;
        vm.prank(partner);
        nft.withdraw(ETH);
        assertEq(partner.balance, before + PRICE / 10 + 0.2 ether);
    }

    function test_partnerShareIsCapped() public {
        vm.expectRevert(abi.encodeWithSelector(BotInstanceNFT.ShareTooHigh.selector, 5_001));
        vm.prank(owner);
        nft.setPartnerShares(partner, 5_001, 0);
    }

    function testFuzz_paymentIsSplitWithoutLosingOrCreatingWei(uint96 amount, uint16 shareBps, uint96 floatTarget)
        public
    {
        amount = uint96(bound(amount, 1, 50 ether));
        shareBps = uint16(bound(shareBps, 0, 5_000));

        vm.startPrank(owner);
        nft.setPaymentToken(ETH, true, 0);
        nft.setPartnerShares(partner, 0, shareBps);
        nft.setOperator(operator, floatTarget);
        vm.stopPrank();

        vm.startPrank(alice);
        nft.mint(address(0));
        nft.topUp{value: amount}(1, partner);
        vm.stopPrank();

        uint256 toPartner = nft.claimable(partner, ETH);
        uint256 toTreasury = nft.claimable(treasury, ETH);

        assertEq(toPartner + toTreasury + operator.balance, amount);
        assertEq(toPartner, (uint256(amount) * shareBps) / 10_000);
        assertLe(operator.balance, floatTarget);
        // The contract holds exactly what can still be withdrawn.
        assertEq(address(nft).balance, toPartner + toTreasury);
    }

    // ===== gas float =====

    function test_gasFloatIsToppedUpToTheTargetAndNoFurther() public {
        vm.prank(owner);
        nft.setOperator(operator, 0.1 ether);

        // First mint (0.08): all of it goes to the operator.
        vm.prank(alice);
        nft.mint{value: PRICE}(address(0));
        assertEq(operator.balance, PRICE);
        assertEq(nft.claimable(treasury, ETH), 0);

        // Second: fills the missing 0.02; the rest is the treasury's.
        vm.prank(alice);
        nft.mint{value: PRICE}(address(0));
        assertEq(operator.balance, 0.1 ether);
        assertEq(nft.claimable(treasury, ETH), PRICE - 0.02 ether);

        // Float full: nothing else goes to the operator.
        vm.prank(alice);
        nft.topUp{value: 1 ether}(1, address(0));
        assertEq(operator.balance, 0.1 ether);
    }

    function test_refillComesOutOfTheProtocolPartNotThePartners() public {
        vm.startPrank(owner);
        nft.setOperator(operator, 10 ether);
        nft.setPartnerShares(partner, 0, 2_000);
        vm.stopPrank();
        vm.prank(alice);
        nft.mint{value: PRICE}(address(0));

        vm.prank(alice);
        nft.topUp{value: 1 ether}(1, partner);

        assertEq(nft.claimable(partner, ETH), 0.2 ether);
        assertEq(operator.balance, PRICE + 0.8 ether);
    }

    function test_operatorThatRejectsEthDoesNotBlockMint() public {
        Rejector rejector = new Rejector();
        vm.prank(owner);
        nft.setOperator(address(rejector), 1 ether);

        vm.prank(alice);
        nft.mint{value: PRICE}(address(0));

        assertEq(nft.ownerOf(1), alice);
        assertEq(address(rejector).balance, 0);
        assertEq(nft.claimable(treasury, ETH), PRICE);
    }

    // ===== withdrawal =====

    function test_withdrawRevertsWithNothingToClaim() public {
        vm.expectRevert(BotInstanceNFT.NothingToWithdraw.selector);
        vm.prank(alice);
        nft.withdraw(ETH);
    }

    function test_oldTreasuryKeepsWhatItAlreadyEarned() public {
        vm.prank(alice);
        nft.mint{value: PRICE}(address(0));

        address newTreasury = makeAddr("newTreasury");
        vm.prank(owner);
        nft.setTreasury(newTreasury);

        vm.prank(alice);
        nft.mint{value: PRICE}(address(0));

        assertEq(nft.claimable(treasury, ETH), PRICE);
        assertEq(nft.claimable(newTreasury, ETH), PRICE);
    }

    // ===== administration =====

    function test_onlyTheOwnerAdministers() public {
        bytes memory unauthorized = abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice);
        vm.startPrank(alice);

        vm.expectRevert(unauthorized);
        nft.setPaymentToken(ETH, true, 0);
        vm.expectRevert(unauthorized);
        nft.setMaxSupply(1_000);
        vm.expectRevert(unauthorized);
        nft.setTreasury(alice);
        vm.expectRevert(unauthorized);
        nft.setOperator(alice, 100 ether);
        vm.expectRevert(unauthorized);
        nft.setPartnerShares(alice, 5_000, 5_000);
        vm.expectRevert(unauthorized);
        nft.setTransferGuard(ITransferGuard(alice));

        vm.stopPrank();
    }

    function test_ownershipTransferNeedsAcceptance() public {
        vm.prank(owner);
        nft.transferOwnership(alice);
        assertEq(nft.owner(), owner);

        vm.prank(alice);
        nft.acceptOwnership();
        assertEq(nft.owner(), alice);
    }

    // ===== transfer lock =====

    function test_lockedInstanceCannotBeTransferredButCanStillBeToppedUp() public {
        MockGuard guard = new MockGuard();
        vm.prank(owner);
        nft.setTransferGuard(guard);

        // The mint does not consult the lock.
        guard.setLocked(1, true);
        vm.prank(alice);
        nft.mint{value: PRICE}(address(0));

        vm.expectRevert(abi.encodeWithSelector(BotInstanceNFT.InstanceLocked.selector, 1));
        vm.prank(alice);
        nft.transferFrom(alice, bob, 1);

        vm.prank(bob);
        nft.topUp{value: 0.01 ether}(1, address(0));

        guard.setLocked(1, false);
        vm.prank(alice);
        nft.transferFrom(alice, bob, 1);
        assertEq(nft.ownerOf(1), bob);
    }

    // ===== mint by the minter =====

    function test_minterMintsAChosenIdForFree() public {
        address minter = makeAddr("minter");
        vm.prank(owner);
        nft.setMinter(minter);

        vm.expectEmit();
        emit Minted(900_000, alice, address(0), ETH, 0);
        vm.prank(minter);
        nft.mintTo(alice, 900_000);
        assertEq(nft.ownerOf(900_000), alice);
        // It does not count towards the sale round.
        assertEq(nft.totalMinted(), 0);

        vm.expectRevert(abi.encodeWithSelector(BotInstanceNFT.TokenIdTaken.selector, 900_000));
        vm.prank(minter);
        nft.mintTo(bob, 900_000);

        vm.expectRevert(abi.encodeWithSelector(BotInstanceNFT.UnknownInstance.selector, 0));
        vm.prank(minter);
        nft.mintTo(bob, 0);

        // The contract owner mints too.
        vm.prank(owner);
        nft.mintTo(bob, 7);
        assertEq(nft.ownerOf(7), bob);
    }

    function test_onlyTheMinterOrTheMultisigMintsForFree() public {
        vm.expectRevert(BotInstanceNFT.NotMinter.selector);
        vm.prank(alice);
        nft.mintTo(alice, 5);

        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        vm.prank(alice);
        nft.setMinter(alice);
    }

    function test_paidMintSkipsIdsTheMinterAlreadyUsed() public {
        vm.startPrank(owner);
        nft.mintTo(bob, 1);
        nft.mintTo(bob, 2);
        vm.stopPrank();

        vm.prank(alice);
        uint256 tokenId = nft.mint{value: PRICE}(address(0));
        assertEq(tokenId, 3);
        assertEq(nft.ownerOf(3), alice);
    }

    // ===== dollar pricing =====

    uint256 constant USD_PRICE = 100e6; // 100 USDG (6 decimals)
    uint32 constant WINDOW = 30 minutes;

    /// WETH/USD pool with ETH at ~3,000 dollars: the tick depends on which
    /// token ended up as token0.
    function _usdPool() internal returns (MockPool pool, MockWETH weth) {
        weth = new MockWETH();
        pool = new MockPool(address(usd), address(weth));
        // 1 unit of USD (1e-6) in wei: 1e18 / 3000 / 1e6 ≈ 3.33e8 → tick ≈
        // 196,250.
        pool.setTwapTick(pool.token0() == address(usd) ? int24(196_250) : int24(-196_250));
    }

    function _pricing(MockPool pool, MockWETH weth, uint256 minWei, uint256 maxWei)
        internal
        view
        returns (BotInstanceNFT.UsdPricing memory)
    {
        return BotInstanceNFT.UsdPricing({
            pool: address(pool),
            usd: address(usd),
            weth: address(weth),
            window: WINDOW,
            usdPrice: USD_PRICE,
            minWei: minWei,
            maxWei: maxWei
        });
    }

    function test_usdPricingChargesTheTwapValueOfTheDollarPrice() public {
        (MockPool pool, MockWETH weth) = _usdPool();
        vm.prank(owner);
        nft.setUsdPricing(_pricing(pool, weth, 0.01 ether, 0.1 ether));

        uint256 price = nft.ethMintPrice();
        assertEq(price, TwapPrice.quoteAtTick(pool.twapTick(), address(usd), address(weth), USD_PRICE));
        // 100 dollars at ~3,000 per ETH.
        assertApproxEqRel(price, uint256(1 ether) / 30, 0.01e18);

        vm.expectEmit();
        emit Minted(1, alice, address(0), ETH, price);
        uint256 before = alice.balance;
        vm.prank(alice);
        nft.mint{value: price + 0.01 ether}(address(0));
        assertEq(alice.balance, before - price);
        assertEq(nft.claimable(treasury, ETH), price);
    }

    function test_usdPricingRejectsLessThanTheTwapPrice() public {
        (MockPool pool, MockWETH weth) = _usdPool();
        vm.prank(owner);
        nft.setUsdPricing(_pricing(pool, weth, 0.01 ether, 0.1 ether));
        uint256 price = nft.ethMintPrice();

        // The old fixed price no longer applies.
        vm.expectRevert(abi.encodeWithSelector(BotInstanceNFT.WrongPayment.selector, price, price - 1));
        vm.prank(alice);
        nft.mint{value: price - 1}(address(0));
    }

    function test_usdPricingFollowsTheEthPrice() public {
        (MockPool pool, MockWETH weth) = _usdPool();
        vm.prank(owner);
        nft.setUsdPricing(_pricing(pool, weth, 0.001 ether, 1 ether));
        uint256 before = nft.ethMintPrice();

        // ETH halves (~6,931 ticks): the mint costs twice as much ETH.
        int24 tick = pool.twapTick();
        pool.setTwapTick(tick > 0 ? tick + 6_931 : tick - 6_931);
        assertApproxEqRel(nft.ethMintPrice(), before * 2, 0.001e18);
    }

    function test_usdPricingIsClampedToTheBounds() public {
        (MockPool pool, MockWETH weth) = _usdPool();
        vm.prank(owner);
        nft.setUsdPricing(_pricing(pool, weth, 0.05 ether, 0.06 ether));
        assertEq(nft.ethMintPrice(), 0.05 ether);

        vm.prank(owner);
        nft.setUsdPricing(_pricing(pool, weth, 0.001 ether, 0.02 ether));
        assertEq(nft.ethMintPrice(), 0.02 ether);
    }

    function test_turningUsdPricingOffGoesBackToTheFixedPrice() public {
        (MockPool pool, MockWETH weth) = _usdPool();
        vm.startPrank(owner);
        nft.setUsdPricing(_pricing(pool, weth, 0.01 ether, 0.1 ether));
        assertTrue(nft.ethMintPrice() != PRICE);

        BotInstanceNFT.UsdPricing memory off;
        nft.setUsdPricing(off);
        vm.stopPrank();
        assertEq(nft.ethMintPrice(), PRICE);
    }

    function test_usdPricingStillNeedsEthAccepted() public {
        (MockPool pool, MockWETH weth) = _usdPool();
        vm.startPrank(owner);
        nft.setUsdPricing(_pricing(pool, weth, 0.01 ether, 0.1 ether));
        nft.setPaymentToken(ETH, false, PRICE);
        vm.stopPrank();

        vm.expectRevert(abi.encodeWithSelector(BotInstanceNFT.TokenNotAccepted.selector, ETH));
        vm.prank(alice);
        nft.mint{value: 1 ether}(address(0));
    }

    function test_setUsdPricingRejectsBadConfigs() public {
        (MockPool pool, MockWETH weth) = _usdPool();
        MockWETH other = new MockWETH();
        BotInstanceNFT.UsdPricing memory p;

        vm.startPrank(owner);
        // Pool of another pair.
        p = _pricing(pool, other, 0.01 ether, 0.1 ether);
        vm.expectRevert(BotInstanceNFT.InvalidUsdPricing.selector);
        nft.setUsdPricing(p);

        // Window too short.
        p = _pricing(pool, weth, 0.01 ether, 0.1 ether);
        p.window = 60;
        vm.expectRevert(BotInstanceNFT.InvalidUsdPricing.selector);
        nft.setUsdPricing(p);

        // Zero price.
        p = _pricing(pool, weth, 0.01 ether, 0.1 ether);
        p.usdPrice = 0;
        vm.expectRevert(BotInstanceNFT.InvalidUsdPricing.selector);
        nft.setUsdPricing(p);

        // No floor, or a floor above the cap.
        p = _pricing(pool, weth, 0, 0.1 ether);
        vm.expectRevert(BotInstanceNFT.InvalidUsdPricing.selector);
        nft.setUsdPricing(p);
        p = _pricing(pool, weth, 0.2 ether, 0.1 ether);
        vm.expectRevert(BotInstanceNFT.InvalidUsdPricing.selector);
        nft.setUsdPricing(p);
        vm.stopPrank();
    }

    function test_onlyTheMultisigSetsUsdPricing() public {
        (MockPool pool, MockWETH weth) = _usdPool();
        BotInstanceNFT.UsdPricing memory p = _pricing(pool, weth, 0.01 ether, 0.1 ether);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        vm.prank(alice);
        nft.setUsdPricing(p);
    }
}
