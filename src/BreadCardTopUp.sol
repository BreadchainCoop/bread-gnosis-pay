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
    function exchange(uint256 i, uint256 j, uint256 dx, uint256 min_dy) external;
    /// @dev EMA price of coin 1 (x3CRV) denominated in coin 0 (EURe), 1e18 precision.
    function price_oracle() external view returns (uint256);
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
/// Route: BREAD --burn--> xDAI --wrap--> WXDAI --3pool--> x3CRV --EURe pool--> EURe --> card.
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

    // ---------------------------------------------------------------------
    // Constants / immutables
    // ---------------------------------------------------------------------

    /// @dev The floor is priced before pool fees (~0.1%), so a smaller tolerance could never fill.
    uint16 public constant MIN_SLIPPAGE_BPS = 30; // 0.3%
    uint16 public constant MAX_SLIPPAGE_BPS = 500; // 5%
    uint32 public constant MIN_INTERVAL = 1 hours;
    uint256 public constant MAX_BATCH = 20;

    IERC20 public immutable bread;
    IERC20 public immutable wxdai;
    IERC20 public immutable x3crv;
    IERC20 public immutable eure;
    ICurve3Pool public immutable threePool;
    ICurveCryptoPool public immutable eurePool;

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
    event ToppedUp(
        address indexed user, address indexed card, address indexed caller, uint256 breadIn, uint256 eureOut
    );

    error InvalidConfig();
    error NotReady(Status status);
    error UnexpectedSender();
    error InsufficientGas();

    // ---------------------------------------------------------------------
    // Constructor
    // ---------------------------------------------------------------------

    constructor(address bread_, address wxdai_, address x3crv_, address eure_, address threePool_, address eurePool_) {
        bread = IERC20(bread_);
        wxdai = IERC20(wxdai_);
        x3crv = IERC20(x3crv_);
        eure = IERC20(eure_);
        threePool = ICurve3Pool(threePool_);
        eurePool = ICurveCryptoPool(eurePool_);

        // Pools are trusted, fixed addresses; approve once.
        IERC20(wxdai_).forceApprove(threePool_, type(uint256).max);
        IERC20(x3crv_).forceApprove(eurePool_, type(uint256).max);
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
            card == address(0) || target == 0 || threshold > target || maxBreadPerTopUp == 0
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

        // 1. Pull BREAD and redeem it 1:1 for native xDAI.
        bread.safeTransferFrom(user, address(this), breadIn);
        uint256 xdaiBefore = address(this).balance;
        IBread(address(bread)).burn(breadIn, address(this));
        uint256 xdai = address(this).balance - xdaiBefore;

        // 2. Wrap and deposit into the 3pool. Slippage is enforced once, on the final EURe amount.
        IWXDAI(address(wxdai)).deposit{value: xdai}();
        uint256 lpBefore = x3crv.balanceOf(address(this));
        threePool.add_liquidity([xdai, 0, 0], 0);
        uint256 lp = x3crv.balanceOf(address(this)) - lpBefore;

        // 3. Swap x3CRV -> EURe with the oracle-derived floor.
        uint256 eureBefore = eure.balanceOf(address(this));
        eurePool.exchange(1, 0, lp, minEureOut);
        eureOut = eure.balanceOf(address(this)) - eureBefore;

        // 4. Deliver to the card.
        eure.safeTransfer(card, eureOut);

        emit ToppedUp(user, card, msg.sender, breadIn, eureOut);
    }

    /// @notice Top up several users, skipping any that are not due or fail.
    /// @dev If a top-up fails because it ran out of gas, the whole call reverts instead of skipping.
    ///      Otherwise gas estimation would find a limit where every top-up silently fails and the
    ///      outer call still "succeeds". An out-of-gas inner call leaves at most 1/64 of the gas it
    ///      was given; any real revert leaves far more than 1/32.
    function topUpMany(address[] calldata list) external {
        for (uint256 i; i < list.length; ++i) {
            uint256 gasBefore = gasleft();
            try this.topUp(list[i]) {}
            catch (bytes memory reason) {
                if (gasleft() < gasBefore / 32) revert InsufficientGas();
                emit TopUpSkipped(list[i], reason);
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
        breadIn = _min(breadIn, _min(available, c.maxBreadPerTopUp));
        if (breadIn == 0) return (Status.NoBreadAvailable, 0, 0);

        minEureOut = breadIn * rate / 1e18 * (10_000 - c.maxSlippageBps) / 10_000;
        return (Status.Ready, breadIn, minEureOut);
    }

    function _min(uint256 a, uint256 b) private pure returns (uint256) {
        return a < b ? a : b;
    }
}
