// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title IQuoteValuation
/// @custom:project Krakt
/// @notice Converts 18-decimal USD amounts to quote base units using the available pricing routes.
/// @dev A zero amount indicates no usable price. An invalid explicit route can also revert.
interface IQuoteValuation {
    /// @notice The quote amount worth `usdValue`, from the default routes.
    /// @param quote The quote token, or zero for native ETH.
    /// @param usdValue The USD amount, with 18 decimals.
    /// @return quoteAmount The quote amount, or 0 when unpriced.
    function amountForUsd(address quote, uint256 usdValue) external view returns (uint256 quoteAmount);

    /// @notice The quote amount worth `usdValue` along an explicit route.
    /// @param quote The quote token, or zero for native ETH.
    /// @param usdValue The USD amount, with 18 decimals.
    /// @param route The ABI-encoded route, or empty for the default routes.
    /// @return quoteAmount The quote amount, or 0 when the route is unusable.
    function amountForUsdVia(address quote, uint256 usdValue, bytes calldata route) external view returns (uint256 quoteAmount);

    /// @notice Returns the default valuation, its source and whether the route meets the liquidity and depth floors.
    /// @param quote The quote token, or zero for native ETH.
    /// @param usdValue The USD amount, with 18 decimals.
    /// @return quoteAmount The quote amount, or 0 when unpriced.
    /// @return source Where the price came from, as `PoolDiscoveryValuation.Source`.
    /// @return depthUsd The route's depth at 1% price impact, in USD with 18 decimals.
    /// @return qualified Whether every leg of the route meets the floors without a fallback rate.
    function priceInfoDetailed(address quote, uint256 usdValue)
        external
        view
        returns (uint256 quoteAmount, uint8 source, uint256 depthUsd, bool qualified);

    /// @notice Converts USD using the configured reference rate without consulting pool prices.
    /// @param quote The quote token, or zero for native ETH.
    /// @param usdValue The USD amount, with 18 decimals.
    /// @return The quote amount, or 0 for a quote with no fallback rate.
    function referenceAmount(address quote, uint256 usdValue) external view returns (uint256);
}

/// @title IValuationOwner
/// @custom:project Krakt
/// @notice The owner of the valuation contract, who also sets the launch range.
interface IValuationOwner {
    /// @notice The owner.
    /// @return The owner's address.
    function owner() external view returns (address);
}

/// @title LaunchCurve
/// @custom:project Krakt
/// @notice Validates the declared USD market cap and resolves the quote amount used to price a launch.
/// @dev USD uses 18 decimals. A 32-byte route supplies a direct cap in raw quote units, checked independently of
/// the USD declaration. Other routes use the valuation contract. The opening tick rounds the price to a usable
/// boundary.
contract LaunchCurve {
    /// @notice Lowest declared launch cap, in USD with 18 decimals. Starts at $2,000. See `setStartingMarketCapRange`.
    uint256 public minStartingMarketCapUsd = 2_000 ether;
    /// @notice Highest declared launch cap, in USD with 18 decimals. Starts at $50,000.
    uint256 public maxStartingMarketCapUsd = 50_000 ether;
    /// @notice Lowest direct start cap a creator may supply, in the quote token's base units.
    uint256 public constant MIN_DIRECT_START_CAP = 1_000;
    /// @notice Highest direct start cap a creator may supply, in the quote token's base units.
    uint256 public constant MAX_DIRECT_START_CAP = type(uint112).max;
    /// @notice Divides the reference quote to set a floor for payout calculations. The default divisor of ten
    /// makes the floor one tenth of the reference value in quote units.
    uint256 public constant REFERENCE_FLOOR_DIVISOR = 10;
    /// @notice The contract that prices USD amounts in quote tokens.
    IQuoteValuation public immutable valuation;

    /// @notice Invalid valuation address, out-of-range USD cap or missing or out-of-bounds quote cap.
    error InvalidStartingMarketCap();

    /// @notice The caller is not the owner of the valuation contract.
    error Unauthorized();
    /// @notice Emitted when the valuation owner sets the inclusive USD range for future launches.
    /// @param minUsd Minimum declared launch cap in 18-decimal USD.
    /// @param maxUsd Maximum declared launch cap in 18-decimal USD.
    event StartingMarketCapRangeSet(uint256 minUsd, uint256 maxUsd);

    /// @notice Binds the valuation contract used for routed pricing and payout references.
    /// @param valuation_ The valuation contract. Must have code.
    constructor(address valuation_) {
        if (valuation_.code.length == 0) revert InvalidStartingMarketCap();
        valuation = IQuoteValuation(valuation_);
    }

    /// @notice Sets the inclusive USD cap range for future launches.
    /// @dev Only the valuation owner may update the range. Both direct and routed launches enforce it.
    /// @param minUsd The lowest, in USD with 18 decimals, at least $1.
    /// @param maxUsd The highest, in USD with 18 decimals, at most $1 billion.
    function setStartingMarketCapRange(uint256 minUsd, uint256 maxUsd) external {
        if (msg.sender != IValuationOwner(address(valuation)).owner()) revert Unauthorized();
        if (minUsd < 1 ether || maxUsd < minUsd || maxUsd > 1_000_000_000 ether) revert InvalidStartingMarketCap();
        (minStartingMarketCapUsd, maxStartingMarketCapUsd) = (minUsd, maxUsd);
        emit StartingMarketCapRangeSet(minUsd, maxUsd);
    }

    /// @notice Checks whether a declared USD cap falls within the current launch range.
    /// @param startingMarketCapUsd Declared launch cap in 18-decimal USD. The quote cap determines the opening
    /// price.
    /// @return True when the cap lies between the configured limits, inclusive.
    function isAllowed(uint256 startingMarketCapUsd) public view returns (bool) {
        return startingMarketCapUsd >= minStartingMarketCapUsd && startingMarketCapUsd <= maxStartingMarketCapUsd;
    }

    /// @notice The start cap of a launch priced through the default routes.
    /// @dev Reverts `InvalidStartingMarketCap` when the starting market cap is outside the allowed range or the
    /// quote cannot be priced.
    /// @param startingMarketCapUsd Declared launch cap in 18-decimal USD. The quote cap determines the opening
    /// price.
    /// @param quote The quote token, or zero for native ETH.
    /// @return startCap The starting market cap, in the quote token's base units.
    /// @return usd Declared USD cap with 18 decimals, returned unchanged.
    function startCapForLaunch(uint256 startingMarketCapUsd, address quote) external view returns (uint256 startCap, uint256 usd) {
        if (!isAllowed(startingMarketCapUsd)) revert InvalidStartingMarketCap();
        return _startCap(startingMarketCapUsd, quote, "");
    }

    /// @notice Resolves a direct quote cap or prices the declared USD cap using the available routes.
    /// @dev Direct caps are bounded independently of the USD amount. Otherwise a qualified, nonzero default
    /// quote takes precedence. For an unqualified default, the larger of the default and requested route wins.
    /// Errors on the requested route propagate when it is evaluated.
    /// @param startingMarketCapUsd Declared launch cap in 18-decimal USD. The quote cap determines the opening
    /// price.
    /// @param quote The quote token, or zero for native ETH.
    /// @param route Empty for the default routes, a 32-byte direct start cap in quote base units, or an ABI-encoded
    /// valuation route.
    /// @return startCap The starting market cap, in the quote token's base units.
    /// @return usd Declared USD cap with 18 decimals, returned unchanged.
    function startCapForLaunchVia(uint256 startingMarketCapUsd, address quote, bytes calldata route)
        external
        view
        returns (uint256 startCap, uint256 usd)
    {
        if (!isAllowed(startingMarketCapUsd)) revert InvalidStartingMarketCap();
        return _startCap(startingMarketCapUsd, quote, route);
    }

    /// @notice Computes the quote basis for automatic payout minimums.
    /// @dev Uses the larger of the launch cap and one tenth of the reference amount. If the reference call
    /// fails, the launch cap applies. This floor does not alter the opening price.
    /// @param startingMarketCapUsd Declared launch cap in 18-decimal USD. The quote cap determines the opening
    /// price.
    /// @param quote The quote token, or zero for native ETH.
    /// @param startCap The launch's start cap, in the quote token's base units.
    /// @return basis The quote amount worth `usd` when converting USD minimums, in the quote token's base units.
    /// @return usd Declared USD cap with 18 decimals, returned unchanged.
    function minimumsBasis(uint256 startingMarketCapUsd, address quote, uint256 startCap)
        external
        view
        returns (uint256 basis, uint256 usd)
    {
        usd = startingMarketCapUsd;
        basis = startCap;
        try valuation.referenceAmount(quote, usd) returns (uint256 referenceQuote) {
            uint256 floor = referenceQuote / REFERENCE_FLOOR_DIVISOR;
            if (floor > basis) basis = floor;
        } catch {}
    }

    /// @dev Assumes the caller has checked the USD range. Only direct caps have a 1,000-unit minimum.
    /// Both direct and routed caps must fit in 112 bits and be positive.
    /// @param startingMarketCapUsd Declared launch cap in 18-decimal USD. The quote cap determines the opening
    /// price.
    /// @param quote The quote token, or zero for native ETH.
    /// @param route Empty, a 32-byte direct start cap, or an ABI-encoded valuation route.
    /// @return startCap The starting market cap, in the quote token's base units.
    /// @return usd Declared USD cap with 18 decimals, returned unchanged.
    function _startCap(uint256 startingMarketCapUsd, address quote, bytes memory route)
        private
        view
        returns (uint256 startCap, uint256 usd)
    {
        usd = startingMarketCapUsd;

        if (route.length == 32) {
            startCap = abi.decode(route, (uint256));
            if (startCap < MIN_DIRECT_START_CAP || startCap > MAX_DIRECT_START_CAP) revert InvalidStartingMarketCap();
            return (startCap, usd);
        }

        uint256 defaultQuote;
        bool defaultQualified;
        try valuation.priceInfoDetailed(quote, usd) returns (uint256 amt, uint8, uint256, bool qual) {
            defaultQuote = amt;
            defaultQualified = qual;
        } catch {
            try valuation.amountForUsd(quote, usd) returns (uint256 amt) {
                defaultQuote = amt;
            } catch {}
        }

        if (route.length == 0 || (defaultQualified && defaultQuote != 0)) {
            startCap = defaultQuote;
        } else {
            startCap = valuation.amountForUsdVia(quote, usd, route);
            if (defaultQuote > startCap) startCap = defaultQuote;
        }

        if (startCap == 0 || startCap > MAX_DIRECT_START_CAP) revert InvalidStartingMarketCap();
    }
}
