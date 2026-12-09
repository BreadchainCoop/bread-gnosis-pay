// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "openzeppelin-contracts/contracts/utils/ReentrancyGuard.sol";

/// @notice BREAD burns 1:1 into native xDAI sent to `receiver`.
interface IBread {
    function burn(uint256 amount, address receiver) external;
}

interface IWXDAI {
    function deposit() external payable;
}

/// @notice Curve 3pool on Gnosis (WXDAI / USDC / USDT -> x3CRV).
interface ICurve3Pool {
    function add_liquidity(uint256[3] calldata amounts, uint256 min_mint_amount) external;
    function get_virtual_price() external view returns (uint256);
}

/// @notice Curve "EURe-3Crv" crypto pool (coin 0 = EURe, coin 1 = x3CRV).
interface ICurveCryptoPool {
    function coins(uint256 i) external view returns (address);
    function exchange(uint256 i, uint256 j, uint256 dx, uint256 min_dy) external;
    /// @dev EMA price of coin 1 (x3CRV) denominated in coin 0 (EURe), 1e18 precision.
    function price_oracle() external view returns (uint256);
}

/// @notice Curve stableswap-ng BREAD / WXDAI pool (coin 0 = BREAD, coin 1 = WXDAI).
interface ICurveStablePool {
    function get_dy(int128 i, int128 j, uint256 dx) external view returns (uint256);
    function exchange(int128 i, int128 j, uint256 dx, uint256 min_dy) external returns (uint256);
}

/// @title BreadCardTopUp
/// @notice Keeps a Rebind (Gnosis Pay infrastructure) card funded from BREAD.
///
/// A BREAD holder approves this contract and saves a config: "when my card holds less than
/// `threshold` EURe, refill it to `target` EURe". Anyone (a Gelato task, a bot, the user) may then
/// call `topUp(user)`. The contract checks every condition onchain, so the caller can only trigger
/// a top-up the user already agreed to:
///   - the card's EURe balance must be below the user's threshold,
///   - at most `maxBreadPerTopUp` BREAD is spent, and never more than the user's allowance,
///   - top-ups are spaced at least `minInterval` apart,
///   - the swap must return at least the Curve EMA-oracle price minus `maxSlippageBps`.
///
/// Route: BREAD --> WXDAI --3pool--> x3CRV --EURe pool--> EURe --> card.
/// BREAD becomes WXDAI one of two ways, whichever pays more:
///   - sold on the Curve BREAD/WXDAI pool, but only when the pool pays at least 1 WXDAI per BREAD
///     (so the BREAD stays in circulation), or
///   - burned 1:1 for native xDAI, which is then wrapped.
/// The pool sale is executed with min_dy = breadIn, so it can never pay less than burning would.
///
/// The contract has no owner, no upgrade path and holds no funds between transactions.
contract BreadCardTopUp is ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ---------------------------------------------------------------------
    // Types
    // ---------------------------------------------------------------------

    struct Config {
        address card; // Rebind card account (Safe) that receives EURe
        uint96 threshold; // top up when card EURe balance is below this (18 decimals)
        uint96 target; // refill the card up to this EURe balance (18 decimals)
        uint96 maxBreadPerTopUp; // hard cap of BREAD spent per top-up (18 decimals)
        uint32 minInterval; // minimum seconds between two top-ups
        uint16 maxSlippageBps; // max shortfall vs. oracle price, in basis points
        uint40 lastTopUp; // timestamp of the last top-up
    }

    enum Status {
        Ready,
        NotConfigured,
        AboveThreshold,
        CoolingDown,
        NoBreadAvailable
    }

    enum Route {
        Burn,
        Pool
    }

    // ---------------------------------------------------------------------
    // Constants / immutables
    // ---------------------------------------------------------------------

    /// @dev The floor is priced before pool fees (~0.1%), so a smaller tolerance could never fill.
    uint16 public constant MIN_SLIPPAGE_BPS = 30; // 0.3%
    uint16 public constant MAX_SLIPPAGE_BPS = 500; // 5%
    uint32 public constant MIN_INTERVAL = 1 hours;
    uint256 public constant MAX_BATCH = 20;
    /// @dev Smallest top-up. Tiny amounts cannot get through the 3pool and would clog keeper batches.
    uint256 public constant MIN_BREAD_PER_TOPUP = 1e18;
    /// @dev Gas forwarded to each top-up inside `topUpMany` (one top-up uses about 450k).
    uint256 public constant TOPUP_GAS = 1_000_000;

    IERC20 public immutable bread;
    IERC20 public immutable wxdai;
    IERC20 public immutable x3crv;
    IERC20 public immutable eure;
    ICurve3Pool public immutable threePool;
    ICurveCryptoPool public immutable eurePool;
    /// @dev EURe v1 address the EURe pool holds; it shares balances with `eure` (v2).
    address public immutable eurePoolCoin;
    /// @dev Optional BREAD/WXDAI pool; address(0) means always burn.
    ICurveStablePool public immutable breadPool;

    // ---------------------------------------------------------------------
    // Storage
    // ---------------------------------------------------------------------

    mapping(address user => Config) public configs;

    /// @dev Enumerable list of configured users so keepers can scan onchain.
    address[] internal _users;
    mapping(address user => uint256 indexPlusOne) internal _userIndex;

    // ---------------------------------------------------------------------
    // Events / errors
    // ---------------------------------------------------------------------

    event ConfigSet(
        address indexed user,
        address indexed card,
        uint256 threshold,
        uint256 target,
        uint256 maxBreadPerTopUp,
        uint32 minInterval,
        uint16 maxSlippageBps
    );
    event ConfigCleared(address indexed user);
    event TopUpSkipped(address indexed user, bytes reason);
    /// @dev A due top-up failed inside `topUpMany`; the user is put on cooldown so they don't
    ///      take a batch slot on every keeper run.
    event TopUpFailed(address indexed user, bytes reason);
    event ToppedUp(
        address indexed user, address indexed card, address indexed caller, uint256 breadIn, uint256 eureOut
    );
    event BreadRouted(address indexed user, Route route, uint256 breadIn, uint256 wxdaiOut);

    error InvalidConfig();
    error NotReady(Status status);
    error UnexpectedSender();
    error InsufficientGas();
    error ShortDelivery();

    // ---------------------------------------------------------------------
    // Constructor
    // ---------------------------------------------------------------------

    constructor(
        address bread_,
        address wxdai_,
        address x3crv_,
        address eure_,
        address threePool_,
        address eurePool_,
        address breadPool_
    ) {
        bread = IERC20(bread_);
        wxdai = IERC20(wxdai_);
        x3crv = IERC20(x3crv_);
        eure = IERC20(eure_);
        threePool = ICurve3Pool(threePool_);
        eurePool = ICurveCryptoPool(eurePool_);
        eurePoolCoin = ICurveCryptoPool(eurePool_).coins(0);
        breadPool = ICurveStablePool(breadPool_);

        // Pools are trusted, fixed addresses; approve once.
        IERC20(wxdai_).forceApprove(threePool_, type(uint256).max);
        IERC20(x3crv_).forceApprove(eurePool_, type(uint256).max);
        if (breadPool_ != address(0)) IERC20(bread_).forceApprove(breadPool_, type(uint256).max);
    }

    /// @dev Native xDAI arrives from BREAD during `burn`.
    receive() external payable {
        if (msg.sender != address(bread)) revert UnexpectedSender();
    }

    // ---------------------------------------------------------------------
    // User configuration
    // ---------------------------------------------------------------------

    /// @notice Create or update the caller's auto top-up rule.
    /// @dev The caller must also `approve` this contract to spend BREAD. The allowance acts as the
    ///      total budget: once it runs out, top-ups stop.
    function setConfig(
        address card,
        uint96 threshold,
        uint96 target,
        uint96 maxBreadPerTopUp,
        uint32 minInterval,
        uint16 maxSlippageBps
    ) external {
        if (
            _isForbiddenCard(card) || threshold == 0 || threshold > target || maxBreadPerTopUp < MIN_BREAD_PER_TOPUP
                || minInterval < MIN_INTERVAL || maxSlippageBps < MIN_SLIPPAGE_BPS || maxSlippageBps > MAX_SLIPPAGE_BPS
        ) revert InvalidConfig();

        Config storage c = configs[msg.sender];
        c.card = card;
        c.threshold = threshold;
        c.target = target;
        c.maxBreadPerTopUp = maxBreadPerTopUp;
        c.minInterval = minInterval;
        c.maxSlippageBps = maxSlippageBps;
        // lastTopUp is kept so editing a config cannot skip the cooldown.

        if (_userIndex[msg.sender] == 0) {
            _users.push(msg.sender);
            _userIndex[msg.sender] = _users.length;
        }

        emit ConfigSet(msg.sender, card, threshold, target, maxBreadPerTopUp, minInterval, maxSlippageBps);
    }

    /// @notice Stop auto top-ups for the caller. Revoking the BREAD allowance also works.
    function clearConfig() external {
        uint256 idx = _userIndex[msg.sender];
        if (idx == 0) revert InvalidConfig();

        uint256 last = _users.length;
        if (idx != last) {
            address moved = _users[last - 1];
            _users[idx - 1] = moved;
            _userIndex[moved] = idx;
        }
        _users.pop();
        delete _userIndex[msg.sender];
        delete configs[msg.sender];

        emit ConfigCleared(msg.sender);
    }

    // ---------------------------------------------------------------------
    // Top-up
    // ---------------------------------------------------------------------

    /// @notice Refill `user`'s card if their rule says it is due. Callable by anyone.
    /// @return eureOut EURe delivered to the card.
    function topUp(address user) public nonReentrant returns (uint256 eureOut) {
        (Status status, uint256 breadIn, uint256 minEureOut) = _plan(user);
        if (status != Status.Ready) revert NotReady(status);

        Config storage c = configs[user];
        c.lastTopUp = uint40(block.timestamp);
        address card = c.card;

        // 1. Pull BREAD and turn it into WXDAI: sell it on the BREAD pool if that pays at least
        //    1:1, otherwise burn it 1:1 for native xDAI and wrap.
        bread.safeTransferFrom(user, address(this), breadIn);
        uint256 wx;
        Route route;
        if (poolQuote(breadIn) >= breadIn) {
            route = Route.Pool;
            uint256 wxBefore = wxdai.balanceOf(address(this));
            breadPool.exchange(0, 1, breadIn, breadIn);
            wx = wxdai.balanceOf(address(this)) - wxBefore;
        } else {
            uint256 xdaiBefore = address(this).balance;
            IBread(address(bread)).burn(breadIn, address(this));
            wx = address(this).balance - xdaiBefore;
            IWXDAI(address(wxdai)).deposit{value: wx}();
        }
        emit BreadRouted(user, route, breadIn, wx);

        // 2. Deposit into the 3pool. Slippage is enforced once, on the final EURe amount.
        uint256 lpBefore = x3crv.balanceOf(address(this));
        threePool.add_liquidity([wx, 0, 0], 0);
        uint256 lp = x3crv.balanceOf(address(this)) - lpBefore;

        // 3. Swap x3CRV -> EURe with the oracle-derived floor.
        uint256 eureBefore = eure.balanceOf(address(this));
        eurePool.exchange(1, 0, lp, minEureOut);
        eureOut = eure.balanceOf(address(this)) - eureBefore;
        // The pool checks its own output in EURe v1; check what actually arrived in v2 too.
        if (eureOut < minEureOut) revert ShortDelivery();

        // 4. Deliver to the card.
        eure.safeTransfer(card, eureOut);

        emit ToppedUp(user, card, msg.sender, breadIn, eureOut);
    }

    /// @notice Top up several users, skipping any that are not due or fail.
    /// @dev Each top-up gets a fixed `TOPUP_GAS`, and the call reverts if less than that is left.
    ///      So a caller cannot starve a top-up of gas to make it fail: a failure here is a real one.
    ///      A user who was due but failed is put on cooldown, so a top-up that keeps failing (for
    ///      example a card EURe can't be sent to) doesn't take a batch slot on every keeper run.
    function topUpMany(address[] calldata list) external {
        for (uint256 i; i < list.length; ++i) {
            if (gasleft() < TOPUP_GAS + TOPUP_GAS / 32) revert InsufficientGas();
            try this.topUp{gas: TOPUP_GAS}(list[i]) {}
            catch (bytes memory reason) {
                (Status s,,) = _plan(list[i]);
                if (s == Status.Ready) {
                    configs[list[i]].lastTopUp = uint40(block.timestamp);
                    emit TopUpFailed(list[i], reason);
                } else {
                    emit TopUpSkipped(list[i], reason);
                }
            }
        }
    }

    // ---------------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------------

    /// @notice Whether `user` is due a top-up, how much BREAD it would spend and the minimum EURe
    ///         the card would receive.
    function preview(address user) external view returns (Status status, uint256 breadIn, uint256 minEureOut) {
        return _plan(user);
    }

    /// @notice EURe per 1e18 xDAI at the Curve EMA oracle price (before pool fees).
    function oracleEurePerXdai() public view returns (uint256) {
        // xDAI -> x3CRV at the 3pool virtual price, x3CRV -> EURe at the EMA oracle.
        return eurePool.price_oracle() * 1e18 / threePool.get_virtual_price();
    }

    /// @notice WXDAI the BREAD pool would pay for `breadIn` BREAD (0 if there is no pool or it fails).
    function poolQuote(uint256 breadIn) public view returns (uint256) {
        if (address(breadPool) == address(0)) return 0;
        try breadPool.get_dy(0, 1, breadIn) returns (uint256 dy) {
            return dy;
        } catch {
            return 0;
        }
    }

    function userCount() external view returns (uint256) {
        return _users.length;
    }

    function users(uint256 start, uint256 count) external view returns (address[] memory out) {
        uint256 end = start + count;
        if (end > _users.length) end = _users.length;
        if (start >= end) return out;
        out = new address[](end - start);
        for (uint256 i = start; i < end; ++i) {
            out[i - start] = _users[i];
        }
    }

    /// @notice Gelato Automate resolver: returns a `topUpMany` call for every user that is due.
    function checker() external view returns (bool canExec, bytes memory execPayload) {
        return checkerRange(0, _users.length);
    }

    /// @notice Paginated resolver for when the user list grows large.
    function checkerRange(uint256 start, uint256 count) public view returns (bool canExec, bytes memory execPayload) {
        uint256 end = start + count;
        if (end > _users.length) end = _users.length;

        address[] memory due = new address[](MAX_BATCH);
        uint256 n;
        for (uint256 i = start; i < end && n < MAX_BATCH; ++i) {
            (Status s,,) = _plan(_users[i]);
            if (s == Status.Ready) due[n++] = _users[i];
        }
        if (n == 0) return (false, bytes("no cards due"));

        assembly {
            mstore(due, n)
        }
        return (true, abi.encodeCall(this.topUpMany, (due)));
    }

    // ---------------------------------------------------------------------
    // Internal
    // ---------------------------------------------------------------------

    function _plan(address user) internal view returns (Status, uint256 breadIn, uint256 minEureOut) {
        Config memory c = configs[user];
        if (c.card == address(0)) return (Status.NotConfigured, 0, 0);

        uint256 balance = eure.balanceOf(c.card);
        if (balance >= c.threshold) return (Status.AboveThreshold, 0, 0);
        if (c.lastTopUp != 0 && block.timestamp < uint256(c.lastTopUp) + c.minInterval) {
            return (Status.CoolingDown, 0, 0);
        }

        uint256 rate = oracleEurePerXdai();
        uint256 need = c.target - balance;
        // BREAD is 1:1 with xDAI, so BREAD needed = EURe needed / EURe-per-xDAI (rounded up).
        breadIn = (need * 1e18 + rate - 1) / rate;

        uint256 available = _min(bread.balanceOf(user), bread.allowance(user, address(this)));
        // Round tiny refills up to the minimum; the card just ends slightly above target.
        if (breadIn < MIN_BREAD_PER_TOPUP) breadIn = MIN_BREAD_PER_TOPUP;
        breadIn = _min(breadIn, _min(available, c.maxBreadPerTopUp));
        if (breadIn < MIN_BREAD_PER_TOPUP) return (Status.NoBreadAvailable, 0, 0);

        minEureOut = breadIn * rate / 1e18 * (10_000 - c.maxSlippageBps) / 10_000;
        return (Status.Ready, breadIn, minEureOut);
    }

    /// @dev Addresses EURe must never be sent to as a "card": it would be stuck or lost.
    function _isForbiddenCard(address card) internal view returns (bool) {
        return card == address(0) || card == address(this) || card == address(bread) || card == address(wxdai)
            || card == address(x3crv) || card == address(eure) || card == eurePoolCoin || card == address(threePool)
            || card == address(eurePool) || card == address(breadPool);
    }

    function _min(uint256 a, uint256 b) private pure returns (uint256) {
        return a < b ? a : b;
    }
}
