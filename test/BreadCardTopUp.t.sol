// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {BreadCardTopUp} from "../src/BreadCardTopUp.sol";
import {GnosisAddresses as G} from "../script/GnosisAddresses.sol";

interface IBreadMint {
    function mint(address receiver) external payable;
}

interface ICryptoPoolSwap {
    function exchange(uint256 i, uint256 j, uint256 dx, uint256 min_dy) external;
}

interface I3PoolAdd {
    function add_liquidity(uint256[3] calldata amounts, uint256 min_mint_amount) external;
}

interface IStablePoolSwap {
    function exchange(int128 i, int128 j, uint256 dx, uint256 min_dy) external returns (uint256);
}

interface IWXDAIDeposit {
    function deposit() external payable;
}

/// @dev Fork tests against live Gnosis Chain state. Run with:
///      GNOSIS_RPC_URL=https://rpc.gnosischain.com forge test
contract BreadCardTopUpTest is Test {
    BreadCardTopUp internal topUp;

    IERC20 internal bread = IERC20(G.BREAD);
    IERC20 internal eure = IERC20(G.EURE);

    address internal user = makeAddr("user");
    address internal card = makeAddr("rebindCard");
    address internal keeper = makeAddr("keeper");

    uint96 internal constant THRESHOLD = 50e18;
    uint96 internal constant TARGET = 200e18;
    uint96 internal constant MAX_BREAD = 1_000e18;
    uint32 internal constant INTERVAL = 1 hours;
    uint16 internal constant SLIPPAGE = 100; // 1%

    function setUp() public {
        vm.createSelectFork(vm.envOr("GNOSIS_RPC_URL", string("https://rpc.gnosischain.com")));
        topUp = new BreadCardTopUp(G.BREAD, G.WXDAI, G.X3CRV, G.EURE, G.CURVE_3POOL, G.CURVE_EURE_POOL, G.CURVE_BREAD_POOL);

        // Give the user 2,000 BREAD.
        vm.deal(user, 2_000 ether);
        vm.prank(user);
        IBreadMint(G.BREAD).mint{value: 2_000 ether}(user);
    }

    function _configure() internal {
        vm.startPrank(user);
        bread.approve(address(topUp), type(uint256).max);
        topUp.setConfig(card, THRESHOLD, TARGET, MAX_BREAD, INTERVAL, SLIPPAGE);
        vm.stopPrank();
    }

    /// @dev Simulates card spending. Amount is computed by the caller so it does not eat the prank.
    function _spend(uint256 amount) internal {
        vm.prank(card);
        eure.transfer(address(0xdead), amount);
    }

    // ------------------------------------------------------------------
    // Happy path
    // ------------------------------------------------------------------

    function test_topUpRefillsCardToTarget() public {
        _configure();
        assertEq(eure.balanceOf(card), 0);

        (BreadCardTopUp.Status status, uint256 breadIn, uint256 minOut) = topUp.preview(user);
        assertEq(uint8(status), uint8(BreadCardTopUp.Status.Ready));

        uint256 breadBefore = bread.balanceOf(user);
        vm.prank(keeper);
        uint256 out = topUp.topUp(user);

        assertEq(eure.balanceOf(card), out, "card received EURe");
        assertGe(out, minOut, "respects floor");
        assertApproxEqRel(out, TARGET, 0.01e18, "within 1% of target");
        assertEq(breadBefore - bread.balanceOf(user), breadIn, "spent the previewed BREAD");

        // Contract keeps nothing.
        assertEq(bread.balanceOf(address(topUp)), 0);
        assertEq(eure.balanceOf(address(topUp)), 0);
        assertEq(IERC20(G.X3CRV).balanceOf(address(topUp)), 0);
        assertEq(IERC20(G.WXDAI).balanceOf(address(topUp)), 0);
        assertEq(address(topUp).balance, 0);
    }

    function test_tightestAllowedSlippageStillFills() public {
        vm.startPrank(user);
        bread.approve(address(topUp), type(uint256).max);
        topUp.setConfig(card, THRESHOLD, TARGET, MAX_BREAD, INTERVAL, topUp.MIN_SLIPPAGE_BPS());
        vm.stopPrank();
        topUp.topUp(user);
        assertApproxEqRel(eure.balanceOf(card), TARGET, 0.01e18);
    }

    function test_onlyRefillsTheShortfall() public {
        _configure();
        vm.prank(keeper);
        topUp.topUp(user);

        // Card spends down to 30 EURe.
        _spend(eure.balanceOf(card) - 30e18);
        vm.warp(block.timestamp + INTERVAL);

        (, uint256 breadIn,) = topUp.preview(user);
        vm.prank(keeper);
        topUp.topUp(user);

        assertApproxEqRel(eure.balanceOf(card), TARGET, 0.01e18);
        // ~170 EURe needed, so well under 200 BREAD at any sane EUR/USD.
        assertLt(breadIn, 200e18);
    }

    // ------------------------------------------------------------------
    // Guards
    // ------------------------------------------------------------------

    function test_revertsWhenAboveThreshold() public {
        _configure();
        vm.prank(keeper);
        topUp.topUp(user);

        vm.expectRevert(abi.encodeWithSelector(BreadCardTopUp.NotReady.selector, BreadCardTopUp.Status.AboveThreshold));
        topUp.topUp(user);
    }

    function test_cooldown() public {
        _configure();
        vm.prank(keeper);
        topUp.topUp(user);

        _spend(eure.balanceOf(card));

        vm.expectRevert(abi.encodeWithSelector(BreadCardTopUp.NotReady.selector, BreadCardTopUp.Status.CoolingDown));
        topUp.topUp(user);

        vm.warp(block.timestamp + INTERVAL);
        topUp.topUp(user);
        assertGt(eure.balanceOf(card), THRESHOLD);
    }

    function test_editingConfigDoesNotResetCooldown() public {
        _configure();
        topUp.topUp(user);
        _spend(eure.balanceOf(card));

        vm.prank(user);
        topUp.setConfig(card, THRESHOLD, TARGET, MAX_BREAD, INTERVAL, SLIPPAGE);

        vm.expectRevert(abi.encodeWithSelector(BreadCardTopUp.NotReady.selector, BreadCardTopUp.Status.CoolingDown));
        topUp.topUp(user);
    }

    function test_respectsMaxBreadPerTopUp() public {
        vm.startPrank(user);
        bread.approve(address(topUp), type(uint256).max);
        topUp.setConfig(card, THRESHOLD, TARGET, 25e18, INTERVAL, SLIPPAGE);
        vm.stopPrank();

        uint256 before = bread.balanceOf(user);
        topUp.topUp(user);
        assertEq(before - bread.balanceOf(user), 25e18);
    }

    function test_allowanceIsTheBudget() public {
        _configure();
        vm.prank(user);
        bread.approve(address(topUp), 10e18);

        topUp.topUp(user);
        assertEq(bread.allowance(user, address(topUp)), 0);

        _spend(eure.balanceOf(card));
        vm.warp(block.timestamp + INTERVAL);

        vm.expectRevert(
            abi.encodeWithSelector(BreadCardTopUp.NotReady.selector, BreadCardTopUp.Status.NoBreadAvailable)
        );
        topUp.topUp(user);
    }

    function test_revertsWhenPoolPriceIsManipulated() public {
        _configure();
        (,, uint256 minOut) = topUp.preview(user);

        // Attacker dumps x3CRV into the EURe pool right before the top-up, so x3CRV buys far less EURe.
        address attacker = makeAddr("attacker");
        vm.deal(attacker, 150_000 ether);
        vm.startPrank(attacker);
        IWXDAIDeposit(G.WXDAI).deposit{value: 150_000 ether}();
        IERC20(G.WXDAI).approve(G.CURVE_3POOL, type(uint256).max);
        I3PoolAdd(G.CURVE_3POOL).add_liquidity([uint256(150_000 ether), 0, 0], 0);
        uint256 lp = IERC20(G.X3CRV).balanceOf(attacker);
        IERC20(G.X3CRV).approve(G.CURVE_EURE_POOL, lp);
        ICryptoPoolSwap(G.CURVE_EURE_POOL).exchange(1, 0, lp, 0);
        vm.stopPrank();

        // The EMA oracle has not moved within the same block, so the floor still holds.
        (,, uint256 minOutAfter) = topUp.preview(user);
        assertEq(minOutAfter, minOut);

        vm.expectRevert();
        topUp.topUp(user);
        assertEq(eure.balanceOf(card), 0);
    }

    function test_setConfigValidation() public {
        vm.startPrank(user);
        vm.expectRevert(BreadCardTopUp.InvalidConfig.selector);
        topUp.setConfig(address(0), THRESHOLD, TARGET, MAX_BREAD, INTERVAL, SLIPPAGE);
        vm.expectRevert(BreadCardTopUp.InvalidConfig.selector);
        topUp.setConfig(card, TARGET + 1, TARGET, MAX_BREAD, INTERVAL, SLIPPAGE);
        vm.expectRevert(BreadCardTopUp.InvalidConfig.selector);
        topUp.setConfig(card, THRESHOLD, 0, MAX_BREAD, INTERVAL, SLIPPAGE);
        vm.expectRevert(BreadCardTopUp.InvalidConfig.selector);
        topUp.setConfig(card, THRESHOLD, TARGET, 0, INTERVAL, SLIPPAGE);
        vm.expectRevert(BreadCardTopUp.InvalidConfig.selector);
        topUp.setConfig(card, THRESHOLD, TARGET, MAX_BREAD, 59 minutes, SLIPPAGE);
        vm.expectRevert(BreadCardTopUp.InvalidConfig.selector);
        topUp.setConfig(card, THRESHOLD, TARGET, MAX_BREAD, INTERVAL, 501);
        vm.expectRevert(BreadCardTopUp.InvalidConfig.selector);
        topUp.setConfig(card, THRESHOLD, TARGET, MAX_BREAD, INTERVAL, 29);
        vm.expectRevert(BreadCardTopUp.InvalidConfig.selector);
        topUp.setConfig(card, 0, TARGET, MAX_BREAD, INTERVAL, SLIPPAGE);
        vm.expectRevert(BreadCardTopUp.InvalidConfig.selector);
        topUp.setConfig(card, THRESHOLD, TARGET, 0.5e18, INTERVAL, SLIPPAGE);
        vm.stopPrank();
    }

    function test_rejectsCardsThatWouldStrandEure() public {
        address[10] memory bad = [
            address(0),
            address(topUp),
            G.BREAD,
            G.WXDAI,
            G.X3CRV,
            G.EURE,
            topUp.eurePoolCoin(),
            G.CURVE_3POOL,
            G.CURVE_EURE_POOL,
            G.CURVE_BREAD_POOL
        ];
        vm.startPrank(user);
        for (uint256 i; i < bad.length; ++i) {
            vm.expectRevert(BreadCardTopUp.InvalidConfig.selector);
            topUp.setConfig(bad[i], THRESHOLD, TARGET, MAX_BREAD, INTERVAL, SLIPPAGE);
        }
        vm.stopPrank();
    }

    // ------------------------------------------------------------------
    // BREAD route: pool when it pays >= 1:1, burn otherwise
    // ------------------------------------------------------------------

    /// @dev Buys BREAD out of the BREAD/WXDAI pool so BREAD trades at a premium there.
    function _makeBreadPoolPayPremium() internal {
        address buyer = makeAddr("buyer");
        vm.deal(buyer, 5_000 ether);
        vm.startPrank(buyer);
        IWXDAIDeposit(G.WXDAI).deposit{value: 5_000 ether}();
        IERC20(G.WXDAI).approve(G.CURVE_BREAD_POOL, type(uint256).max);
        IStablePoolSwap(G.CURVE_BREAD_POOL).exchange(1, 0, 3_000 ether, 0);
        vm.stopPrank();
    }

    function test_burnsWhenPoolPaysLessThanOneToOne() public {
        _configure();
        (, uint256 breadIn,) = topUp.preview(user);
        assertLt(topUp.poolQuote(breadIn), breadIn, "pool below 1:1 at this block");

        uint256 supplyBefore = bread.totalSupply();
        vm.expectEmit(true, false, false, false, address(topUp));
        emit BreadCardTopUp.BreadRouted(user, BreadCardTopUp.Route.Burn, 0, 0);
        topUp.topUp(user);

        assertEq(supplyBefore - bread.totalSupply(), breadIn, "BREAD was burned");
        assertApproxEqRel(eure.balanceOf(card), TARGET, 0.01e18);
    }

    function test_sellsToPoolWhenItPaysAtLeastOneToOne() public {
        _configure();
        _makeBreadPoolPayPremium();
        (, uint256 breadIn, uint256 minOut) = topUp.preview(user);
        uint256 quote = topUp.poolQuote(breadIn);
        assertGe(quote, breadIn, "pool pays a premium now");

        uint256 supplyBefore = bread.totalSupply();
        uint256 poolBreadBefore = bread.balanceOf(G.CURVE_BREAD_POOL);

        vm.expectEmit(true, false, false, true, address(topUp));
        emit BreadCardTopUp.BreadRouted(user, BreadCardTopUp.Route.Pool, breadIn, quote);
        uint256 out = topUp.topUp(user);

        assertEq(bread.totalSupply(), supplyBefore, "no BREAD burned");
        assertEq(bread.balanceOf(G.CURVE_BREAD_POOL) - poolBreadBefore, breadIn, "BREAD went to the pool");
        assertGe(out, minOut);
        assertGe(eure.balanceOf(card), TARGET * 99 / 100);
        assertEq(bread.balanceOf(address(topUp)), 0);
        assertEq(IERC20(G.WXDAI).balanceOf(address(topUp)), 0);
    }

    function test_poolRouteFitsInBatchGas() public {
        _configure();
        _makeBreadPoolPayPremium();
        address[] memory list = new address[](1);
        list[0] = user;
        topUp.topUpMany(list);
        assertGe(eure.balanceOf(card), TARGET * 99 / 100);
    }

    // ------------------------------------------------------------------
    // Minimum size, failures, delivery check
    // ------------------------------------------------------------------

    function test_tinyShortfallIsRoundedUpToMinimum() public {
        _configure();
        topUp.topUp(user);
        // target == threshold == current balance, then spend 0.1 EURe: a 0.1 EURe shortfall.
        uint96 bal = uint96(eure.balanceOf(card));
        vm.prank(user);
        topUp.setConfig(card, bal, bal, MAX_BREAD, INTERVAL, SLIPPAGE);
        _spend(0.1e18);
        vm.warp(block.timestamp + INTERVAL);

        (BreadCardTopUp.Status st, uint256 breadIn,) = topUp.preview(user);
        assertEq(uint8(st), uint8(BreadCardTopUp.Status.Ready));
        assertEq(breadIn, topUp.MIN_BREAD_PER_TOPUP());
        topUp.topUp(user);
    }

    function test_dustBalanceIsNotReady() public {
        address dusty = makeAddr("dusty");
        vm.deal(dusty, 1 ether);
        vm.startPrank(dusty);
        IBreadMint(G.BREAD).mint{value: 0.5 ether}(dusty);
        bread.approve(address(topUp), type(uint256).max);
        topUp.setConfig(makeAddr("dustyCard"), THRESHOLD, TARGET, MAX_BREAD, INTERVAL, SLIPPAGE);
        vm.stopPrank();

        (BreadCardTopUp.Status st,,) = topUp.preview(dusty);
        assertEq(uint8(st), uint8(BreadCardTopUp.Status.NoBreadAvailable));
        (bool canExec,) = topUp.checker();
        assertFalse(canExec);
    }

    function test_failedDueTopUpGoesOnCooldown() public {
        _configure();
        vm.mockCallRevert(G.CURVE_EURE_POOL, abi.encodeWithSelector(ICryptoPoolSwap.exchange.selector), "boom");

        address[] memory list = new address[](1);
        list[0] = user;
        vm.expectEmit(true, false, false, false, address(topUp));
        emit BreadCardTopUp.TopUpFailed(user, "");
        topUp.topUpMany(list);

        (BreadCardTopUp.Status st,,) = topUp.preview(user);
        assertEq(uint8(st), uint8(BreadCardTopUp.Status.CoolingDown));
        assertEq(bread.balanceOf(user), 2_000e18, "no BREAD spent");

        vm.clearMockedCalls();
        vm.warp(block.timestamp + INTERVAL);
        topUp.topUpMany(list);
        assertApproxEqRel(eure.balanceOf(card), TARGET, 0.01e18);
    }

    function test_notDueUserIsNotPutOnCooldown() public {
        _configure();
        topUp.topUp(user);
        (,,,,,, uint40 last) = topUp.configs(user);

        vm.warp(block.timestamp + 2 * INTERVAL);
        address[] memory list = new address[](1);
        list[0] = user; // above threshold: skipped, cooldown untouched
        topUp.topUpMany(list);
        (,,,,,, uint40 lastAfter) = topUp.configs(user);
        assertEq(lastAfter, last);

        _spend(eure.balanceOf(card));
        (BreadCardTopUp.Status st,,) = topUp.preview(user);
        assertEq(uint8(st), uint8(BreadCardTopUp.Status.Ready));
    }

    function test_revertsIfEureDoesNotArrive() public {
        _configure();
        // The pool "succeeds" but no EURe reaches the contract (e.g. EURe v1/v2 split apart).
        vm.mockCall(G.CURVE_EURE_POOL, abi.encodeWithSelector(ICryptoPoolSwap.exchange.selector), "");
        vm.expectRevert(BreadCardTopUp.ShortDelivery.selector);
        topUp.topUp(user);
        assertEq(bread.balanceOf(user), 2_000e18);
    }

    function test_unconfiguredUserCannotBeToppedUp() public {
        vm.prank(user);
        bread.approve(address(topUp), type(uint256).max);
        vm.expectRevert(abi.encodeWithSelector(BreadCardTopUp.NotReady.selector, BreadCardTopUp.Status.NotConfigured));
        topUp.topUp(user);
    }

    function test_rejectsStrayXdai() public {
        vm.deal(address(this), 1 ether);
        (bool ok,) = address(topUp).call{value: 1 ether}("");
        assertFalse(ok);
    }

    // ------------------------------------------------------------------
    // Keeper integration
    // ------------------------------------------------------------------

    function test_checkerAndTopUpMany() public {
        _configure();

        // A second user who is configured but has no allowance: skipped by the checker.
        address other = makeAddr("other");
        vm.prank(other);
        topUp.setConfig(makeAddr("otherCard"), THRESHOLD, TARGET, MAX_BREAD, INTERVAL, SLIPPAGE);
        assertEq(topUp.userCount(), 2);

        (bool canExec, bytes memory payload) = topUp.checker();
        assertTrue(canExec);
        address[] memory expected = new address[](1);
        expected[0] = user;
        assertEq(payload, abi.encodeCall(BreadCardTopUp.topUpMany, (expected)));

        vm.prank(keeper);
        (bool ok,) = address(topUp).call(payload);
        assertTrue(ok);
        assertApproxEqRel(eure.balanceOf(card), TARGET, 0.01e18);

        (canExec,) = topUp.checker();
        assertFalse(canExec);
    }

    function test_topUpManySkipsFailures() public {
        _configure();
        address[] memory list = new address[](2);
        list[0] = makeAddr("nobody");
        list[1] = user;
        topUp.topUpMany(list);
        assertGt(eure.balanceOf(card), THRESHOLD);
    }

    function test_topUpManyRevertsInsteadOfSilentlySkippingWhenGasIsShort() public {
        _configure();
        address[] memory list = new address[](1);
        list[0] = user;

        // Enough gas to enter the loop but not to finish the swap.
        (bool ok, bytes memory ret) =
            address(topUp).call{gas: 120_000}(abi.encodeCall(BreadCardTopUp.topUpMany, (list)));
        assertFalse(ok);
        assertEq(bytes4(ret), BreadCardTopUp.InsufficientGas.selector);
        assertEq(eure.balanceOf(card), 0);

        // With a normal limit it goes through.
        topUp.topUpMany{gas: 2_000_000}(list);
        assertGt(eure.balanceOf(card), THRESHOLD);
    }

    function test_clearConfigRemovesUser() public {
        _configure();
        address other = makeAddr("other");
        vm.prank(other);
        topUp.setConfig(makeAddr("otherCard"), THRESHOLD, TARGET, MAX_BREAD, INTERVAL, SLIPPAGE);

        vm.prank(user);
        topUp.clearConfig();

        assertEq(topUp.userCount(), 1);
        assertEq(topUp.users(0, 10)[0], other);
        (address c,,,,,,) = topUp.configs(user);
        assertEq(c, address(0));

        vm.expectRevert(abi.encodeWithSelector(BreadCardTopUp.NotReady.selector, BreadCardTopUp.Status.NotConfigured));
        topUp.topUp(user);
    }
}
