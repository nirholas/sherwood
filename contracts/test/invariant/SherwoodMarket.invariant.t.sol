// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {StdInvariant} from "forge-std/StdInvariant.sol";
import {console2} from "forge-std/console2.sol";
import {Base} from "../Base.t.sol";
import {SherwoodMarket} from "../../src/SherwoodMarket.sol";
import {Session} from "../../src/interfaces/ISherwoodOracle.sol";
import {MarketHandler, IQuoteDesk} from "./MarketHandler.sol";

/// @notice Stateful invariants for SherwoodMarket: share and collateral bookkeeping, cash coverage of
///         depositors' claims, the halt shield, and the solvency and liquidation postconditions
///         recorded by the handler. The market charges a 10% fee so the fee-share mint is exercised.
contract SherwoodMarketInvariantTest is Base, IQuoteDesk {
    SherwoodMarket internal market;
    MarketHandler internal handler;
    address internal feeRecipient = address(0xFEE);

    function setUp() public {
        setUpBase();
        vm.warp(1_800_000_000);
        SherwoodMarket.ConstructorParams memory p = defaultParams(address(spy));
        p.fee = 0.1e18;
        p.feeRecipient = feeRecipient;
        market = SherwoodMarket(factory.createMarket(p));
        refreshQuote();

        handler = new MarketHandler(market, usdg, spy, pool, this, SPY_TICK, feeRecipient);

        bytes4[] memory selectors = new bytes4[](15);
        selectors[0] = MarketHandler.supply.selector;
        selectors[1] = MarketHandler.withdraw.selector;
        selectors[2] = MarketHandler.supplyCollateral.selector;
        selectors[3] = MarketHandler.withdrawCollateral.selector;
        selectors[4] = MarketHandler.borrow.selector;
        selectors[5] = MarketHandler.repayAssets.selector;
        selectors[6] = MarketHandler.repayShares.selector;
        selectors[7] = MarketHandler.liquidate.selector;
        selectors[8] = MarketHandler.movePrice.selector;
        selectors[9] = MarketHandler.refreshQuote.selector;
        selectors[10] = MarketHandler.setHalt.selector;
        selectors[11] = MarketHandler.passTime.selector;
        // Borrowing and liquidation carry the solvency checks, so they are drawn more often.
        selectors[12] = MarketHandler.borrow.selector;
        selectors[13] = MarketHandler.liquidate.selector;
        selectors[14] = MarketHandler.supplyCollateral.selector;
        targetSelector(StdInvariant.FuzzSelector({addr: address(handler), selectors: selectors}));
        targetContract(address(handler));
    }

    /// @notice Signs a quote at the pool's own price with both reporters, as a healthy feed would.
    function refreshQuote() public {
        postQuote(address(spy), poolSharePrice1e8(address(spy)), Session.Regular);
    }

    function _sumPositions() internal view returns (uint256 supplyShares, uint256 borrowShares, uint256 collateral) {
        uint256 n = handler.actorCount();
        for (uint256 i; i < n; ++i) {
            (uint128 s, uint128 b, uint128 c) = market.positions(handler.actors(i));
            supplyShares += s;
            borrowShares += b;
            collateral += c;
        }
        (uint128 feeShares, uint128 feeBorrow, uint128 feeColl) = market.positions(feeRecipient);
        supplyShares += feeShares;
        borrowShares += feeBorrow;
        collateral += feeColl;
    }

    /// @notice Every supply share in the total belongs to someone, including the fee recipient's
    ///         minted shares, and no one holds a share the total does not count.
    function invariant_supplySharesAddUp() public view {
        (uint256 supplyShares,,) = _sumPositions();
        assertEq(market.totalSupplyShares(), supplyShares, "supply shares");
    }

    function invariant_borrowSharesAddUp() public view {
        (, uint256 borrowShares,) = _sumPositions();
        assertEq(market.totalBorrowShares(), borrowShares, "borrow shares");
    }

    /// @notice The market holds exactly the collateral its positions record.
    function invariant_collateralIsHeld() public view {
        (,, uint256 collateral) = _sumPositions();
        assertEq(spy.balanceOf(address(market)), collateral, "collateral");
    }

    /// @notice Cash on hand plus what borrowers owe always covers what depositors are owed, and the
    ///         market never lends out more than it was supplied.
    function invariant_cashAndLoansCoverDeposits() public view {
        uint256 cash = usdg.balanceOf(address(market));
        assertGe(cash + market.totalBorrowAssets(), market.totalSupplyAssets(), "depositors under-covered");
        assertLe(market.totalBorrowAssets(), market.totalSupplyAssets(), "borrows above supply");
    }

    /// @notice Depositors' individual claims, rounded down, never exceed the supply total, and the
    ///         borrowers' individual debts, rounded up, never fall short of the borrow total by more
    ///         than rounding. When every debt share is gone, no debt remains on the books.
    function invariant_claimsMatchTotals() public view {
        uint256 n = handler.actorCount();
        uint256 claims = market.supplyAssetsOf(feeRecipient);
        uint256 debts;
        for (uint256 i; i < n; ++i) {
            claims += market.supplyAssetsOf(handler.actors(i));
            debts += market.borrowAssetsOf(handler.actors(i));
        }
        assertLe(claims, market.totalSupplyAssets(), "claims above supply");
        assertLe(market.totalBorrowAssets(), debts + n, "debt on the books nobody owes");
        if (market.totalBorrowShares() == 0) assertEq(market.totalBorrowAssets(), 0, "orphaned debt");
    }

    function invariant_noPostconditionViolations() public view {
        assertEq(handler.violations(), 0, handler.firstViolation());
    }

    function invariant_callSummary() public view {
        console2.log("calls", handler.calls(), "reverted", handler.reverted());
        console2.log("supply", handler.okSupply(), "withdraw", handler.okWithdraw());
        console2.log("collateral in", handler.okSupplyCollateral(), "out", handler.okWithdrawCollateral());
        console2.log("borrow", handler.okBorrow(), "repay", handler.okRepay());
        console2.log("liquidate", handler.okLiquidate(), "bad debt", handler.badDebtEvents());
        console2.log("halted accruals", handler.haltedAccruals());
    }
}
