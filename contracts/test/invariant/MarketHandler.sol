// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {CommonBase} from "forge-std/Base.sol";
import {StdCheats} from "forge-std/StdCheats.sol";
import {StdUtils} from "forge-std/StdUtils.sol";
import {SherwoodMarket} from "../../src/SherwoodMarket.sol";
import {PriceStatus} from "../../src/interfaces/ISherwoodOracle.sol";
import {MockStock} from "../mocks/MockStock.sol";
import {MockUSDG} from "../mocks/MockUSDG.sol";
import {MockV3Pool} from "../mocks/MockV3Pool.sol";

/// @notice Posts a reporter-signed quote at the current pool price. Implemented by the invariant test,
///         which holds the reporter keys.
interface IQuoteDesk {
    function refreshQuote() external;
}

/// @notice Drives one SherwoodMarket through every entry point with a few actors while the collateral
///         price moves, quotes go stale, and the issuer pauses and unpauses the token.
/// @dev A revert or failed assertion inside a handler call is swallowed by the fuzzer, so every
///      postcondition checked here is recorded in `violations` and asserted by an invariant instead.
contract MarketHandler is CommonBase, StdCheats, StdUtils {
    uint256 internal constant WAD = 1e18;
    uint256 internal constant BPS = 10_000;
    uint256 internal constant VIRTUAL_SHARES = 1e6;
    uint256 internal constant VIRTUAL_ASSETS = 1;

    SherwoodMarket public immutable market;
    MockUSDG public immutable usdg;
    MockStock public immutable spy;
    MockV3Pool public immutable pool;
    IQuoteDesk public immutable desk;
    int24 public immutable baseTick;
    address public immutable feeRecipient;
    address public constant LIQUIDATOR = address(0x11C0);

    address[] public actors;

    uint256 public calls;
    uint256 public violations;
    string public firstViolation;

    uint256 public okSupply;
    uint256 public okWithdraw;
    uint256 public okSupplyCollateral;
    uint256 public okWithdrawCollateral;
    uint256 public okBorrow;
    uint256 public okRepay;
    uint256 public okLiquidate;
    uint256 public badDebtEvents;
    uint256 public haltedAccruals;
    uint256 public reverted;

    constructor(
        SherwoodMarket market_,
        MockUSDG usdg_,
        MockStock spy_,
        MockV3Pool pool_,
        IQuoteDesk desk_,
        int24 baseTick_,
        address feeRecipient_
    ) {
        market = market_;
        usdg = usdg_;
        spy = spy_;
        pool = pool_;
        desk = desk_;
        baseTick = baseTick_;
        feeRecipient = feeRecipient_;
        actors.push(address(0xA0001));
        actors.push(address(0xA0002));
        actors.push(address(0xA0003));
        actors.push(address(0xA0004));
        for (uint256 i; i < actors.length; ++i) {
            vm.startPrank(actors[i]);
            usdg.approve(address(market_), type(uint256).max);
            spy.approve(address(market_), type(uint256).max);
            vm.stopPrank();
        }
        vm.prank(LIQUIDATOR);
        usdg.approve(address(market_), type(uint256).max);
    }

    function actorCount() external view returns (uint256) {
        return actors.length;
    }

    // ------------------------------------------------------------- helpers

    function _actor(uint256 seed) internal view returns (address) {
        return actors[seed % actors.length];
    }

    function _fail(string memory why) internal {
        if (violations == 0) firstViolation = why;
        ++violations;
    }

    function _live() internal view returns (bool live, uint256 rawX26) {
        PriceStatus status;
        (rawX26, status) = market.priceStatus();
        live = status == PriceStatus.OK;
    }

    /// @dev The supplier share price as a fraction, with the market's virtual offsets.
    function _sharePrice() internal view returns (uint256 assets, uint256 shares) {
        assets = uint256(market.totalSupplyAssets()) + VIRTUAL_ASSETS;
        shares = uint256(market.totalSupplyShares()) + VIRTUAL_SHARES;
    }

    /// @dev Every call starts here: interest and the shield state are brought current so that the
    ///      before-snapshots taken by the action describe exactly what the market itself will see.
    function _begin() internal returns (uint256 a0, uint256 s0) {
        ++calls;
        uint256 tbaBefore = market.totalBorrowAssets();
        uint256 tsaBefore = market.totalSupplyAssets();
        market.accrueInterest();
        // Interest is added to both sides of the book or to neither.
        if (market.totalBorrowAssets() - tbaBefore != market.totalSupplyAssets() - tsaBefore) {
            _fail("accrual moved borrow and supply totals by different amounts");
        }
        (a0, s0) = _sharePrice();
    }

    /// @dev Suppliers' share price only ever falls when a liquidation writes off bad debt.
    function _end(uint256 a0, uint256 s0, bool badDebtAllowed) internal {
        (uint256 a1, uint256 s1) = _sharePrice();
        if (a1 * s0 < a0 * s1 && !badDebtAllowed) _fail("supplier share price fell without a bad-debt write-off");
    }

    // ------------------------------------------------------------- lender side

    function supply(uint256 actorSeed, uint256 amount) external {
        (uint256 a0, uint256 s0) = _begin();
        address who = _actor(actorSeed);
        amount = bound(amount, 1e6, 250_000e6);
        usdg.mint(who, amount);
        uint256 cashBefore = usdg.balanceOf(address(market));
        vm.prank(who);
        try market.supply(amount, who) {
            ++okSupply;
            if (usdg.balanceOf(address(market)) != cashBefore + amount) _fail("supply cash mismatch");
        } catch {
            ++reverted;
        }
        _end(a0, s0, false);
    }

    function withdraw(uint256 actorSeed, uint256 shares) external {
        (uint256 a0, uint256 s0) = _begin();
        address who = _actor(actorSeed);
        (uint128 held,,) = market.positions(who);
        if (held == 0) return;
        shares = bound(shares, 1, held);
        uint256 claim = uint256(shares) * a0 / s0;
        uint256 balBefore = usdg.balanceOf(who);
        vm.prank(who);
        try market.withdraw(shares, who) returns (uint256 out) {
            ++okWithdraw;
            if (out > claim) _fail("withdraw paid more than the shares were worth");
            if (usdg.balanceOf(who) != balBefore + out) _fail("withdraw transfer mismatch");
            if (market.totalBorrowAssets() > market.totalSupplyAssets()) _fail("withdraw left borrows above supply");
        } catch {
            ++reverted;
        }
        _end(a0, s0, false);
    }

    // ------------------------------------------------------------- borrower side

    function supplyCollateral(uint256 actorSeed, uint256 amount) external {
        (uint256 a0, uint256 s0) = _begin();
        if (spy.paused()) return;
        address who = _actor(actorSeed);
        amount = bound(amount, 1e15, 200e18);
        spy.mint(who, amount);
        vm.prank(who);
        try market.supplyCollateral(amount, who) {
            ++okSupplyCollateral;
        } catch {
            ++reverted;
        }
        _end(a0, s0, false);
    }

    function withdrawCollateral(uint256 actorSeed, uint256 amount) external {
        (uint256 a0, uint256 s0) = _begin();
        address who = _actor(actorSeed);
        (,, uint128 posted) = market.positions(who);
        if (posted == 0) return;
        amount = bound(amount, 1, posted);
        (bool live,) = _live();
        vm.prank(who);
        try market.withdrawCollateral(amount, who) {
            ++okWithdrawCollateral;
            if (!live) _fail("collateral left the market without a live price");
            (,, bool solvent,) = market.healthOf(who);
            if (!solvent) _fail("withdrawCollateral left the position insolvent");
        } catch {
            ++reverted;
        }
        _end(a0, s0, false);
    }

    function borrow(uint256 actorSeed, uint256 amount) external {
        (uint256 a0, uint256 s0) = _begin();
        address who = _actor(actorSeed);
        (bool live, uint256 rawX26) = _live();
        (,, uint128 posted) = market.positions(who);
        uint256 headroom;
        if (live && posted != 0) {
            uint256 maxDebt = (uint256(posted) * rawX26 / WAD) * market.LLTV() / WAD / 1e2;
            uint256 debt = market.borrowAssetsOf(who);
            if (maxDebt > debt) headroom = maxDebt - debt;
        }
        // Usually close to the limit, so price moves make positions liquidatable, and up to 10% past
        // it so the solvency check is exercised. Every third call borrows anywhere in the range.
        uint256 floor = amount % 3 == 0 ? 1 : headroom * 9 / 10 + 1;
        amount = bound(amount, floor, headroom * 11 / 10 + 1);
        vm.prank(who);
        try market.borrow(amount, who) {
            ++okBorrow;
            if (!live) _fail("borrow succeeded without a live price");
            (,, bool solvent,) = market.healthOf(who);
            if (!solvent) _fail("borrow left the position insolvent");
            if (market.totalBorrowAssets() > market.totalSupplyAssets()) _fail("borrow left borrows above supply");
        } catch {
            ++reverted;
        }
        _end(a0, s0, false);
    }

    function repayAssets(uint256 actorSeed, uint256 amount) external {
        (uint256 a0, uint256 s0) = _begin();
        address who = _actor(actorSeed);
        uint256 debt = market.borrowAssetsOf(who);
        if (debt == 0) return;
        amount = bound(amount, 1, debt);
        usdg.mint(who, amount);
        vm.prank(who);
        try market.repay(amount, 0, who) {
            ++okRepay;
            if (market.borrowAssetsOf(who) > debt) _fail("repay increased the debt");
        } catch {
            ++reverted;
        }
        _end(a0, s0, false);
    }

    function repayShares(uint256 actorSeed, uint256 shares) external {
        (uint256 a0, uint256 s0) = _begin();
        address who = _actor(actorSeed);
        (, uint128 owed,) = market.positions(who);
        if (owed == 0) return;
        shares = bound(shares, 1, owed);
        usdg.mint(who, market.borrowAssetsOf(who) + 1);
        vm.prank(who);
        try market.repay(0, shares, who) {
            ++okRepay;
            (, uint128 left,) = market.positions(who);
            if (left != owed - shares) _fail("repay by shares retired the wrong share count");
        } catch {
            ++reverted;
        }
        _end(a0, s0, false);
    }

    function liquidate(uint256 borrowerSeed, uint256 amount) external {
        (uint256 a0, uint256 s0) = _begin();
        address borrower = _actor(borrowerSeed);
        // Half the time go after a position that is actually underwater, as a keeper would; the
        // other half picks anyone, so liquidating a healthy position is attempted too.
        if (borrowerSeed % 2 == 0) {
            for (uint256 i; i < actors.length; ++i) {
                (,, bool solvent,) = market.healthOf(actors[i]);
                if (!solvent && market.borrowAssetsOf(actors[i]) != 0) {
                    borrower = actors[i];
                    break;
                }
            }
        }
        uint256 debtBefore = market.borrowAssetsOf(borrower);
        if (debtBefore == 0) return;
        (, uint128 sharesBefore, uint128 collBefore) = market.positions(borrower);
        (bool live,) = _live();
        (,, bool solventBefore,) = market.healthOf(borrower);
        uint256 tsaBefore = market.totalSupplyAssets();
        amount = bound(amount, 1, debtBefore);
        usdg.mint(LIQUIDATOR, amount);
        uint256 cashBefore = usdg.balanceOf(LIQUIDATOR);
        uint256 spyBefore = spy.balanceOf(LIQUIDATOR);

        vm.prank(LIQUIDATOR);
        try market.liquidate(borrower, amount) returns (uint256 seized, uint256) {
            ++okLiquidate;
            if (!live) _fail("liquidation ran without a live price");
            if (solventBefore) _fail("a solvent position was liquidated");
            uint256 paid = cashBefore - usdg.balanceOf(LIQUIDATOR);
            if (paid > debtBefore * market.CLOSE_FACTOR_BPS() / BPS) _fail("liquidation repaid past the close factor");
            if (spy.balanceOf(LIQUIDATOR) != spyBefore + seized) _fail("seized collateral not delivered");
            (, uint128 sharesAfter, uint128 collAfter) = market.positions(borrower);
            if (collAfter != collBefore - seized) _fail("seizure and position collateral disagree");
            if (sharesAfter >= sharesBefore) _fail("liquidation did not reduce the borrower's debt shares");
            // Debt is never left behind with nothing to back it: either collateral remains, or the
            // remainder was written off against suppliers in the same call.
            if (collAfter == 0 && sharesAfter != 0) _fail("debt left on a position with no collateral");
            bool wroteOff = market.totalSupplyAssets() < tsaBefore;
            if (wroteOff) {
                ++badDebtEvents;
                if (collAfter != 0) _fail("bad debt written off while collateral remained");
            }
            _end(a0, s0, wroteOff);
            return;
        } catch {
            ++reverted;
        }
        _end(a0, s0, false);
    }

    // ------------------------------------------------------------- environment

    /// @notice Moves the pool and usually posts a fresh quote. Without the quote the attestation
    ///         drifts out of band and the oracle stops serving a price, which the market must treat
    ///         exactly like a halt.
    function movePrice(int256 delta, uint256 refreshSeed) external {
        (uint256 a0, uint256 s0) = _begin();
        // One move in ten is a gap down of 40% to 80%, deep enough to leave positions underwater.
        int256 step = refreshSeed % 10 == 0 ? -bound(delta, 5000, 16_000) : bound(delta, -3000, 3000);
        int256 next = int256(pool.tick()) + step;
        int256 lo = int256(baseTick) - 40_000;
        int256 hi = int256(baseTick) + 5000;
        if (next < lo) next = lo;
        if (next > hi) next = hi;
        // forge-lint: disable-next-line(unsafe-typecast) clamped to a few thousand ticks either side
        pool.setTick(int24(next));
        if (refreshSeed % 8 != 0) desk.refreshQuote();
        _end(a0, s0, false);
    }

    function refreshQuote() external {
        (uint256 a0, uint256 s0) = _begin();
        desk.refreshQuote();
        _end(a0, s0, false);
    }

    function setHalt(uint256 seed) external {
        (uint256 a0, uint256 s0) = _begin();
        if (seed % 6 == 0) spy.pause();
        else spy.unpause();
        _end(a0, s0, false);
    }

    /// @notice Lets time pass. If the price is unusable for the whole stretch (token paused, quote
    ///         stale or out of band), no interest may be charged for it.
    function passTime(uint256 secs, uint256 refreshSeed) external {
        (uint256 a0, uint256 s0) = _begin();
        secs = bound(secs, 1, 3 days);
        uint256 tba = market.totalBorrowAssets();
        uint256 tsa = market.totalSupplyAssets();
        (bool liveBefore,) = _live();
        skip(secs);
        (bool liveAfter,) = _live();
        market.accrueInterest();
        if (!liveBefore && !liveAfter) {
            ++haltedAccruals;
            if (market.totalBorrowAssets() != tba || market.totalSupplyAssets() != tsa) {
                _fail("interest accrued while the market was shielded");
            }
        }
        // Reporters post on a schedule, so a long gap is usually followed by a fresh quote.
        if (refreshSeed % 4 != 0) desk.refreshQuote();
        _end(a0, s0, false);
    }
}
