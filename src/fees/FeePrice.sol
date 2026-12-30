// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title FeePrice
/// @custom:project Krakt
/// @notice Selects the closer ETH-denominated or USD-adjusted reference for a fee sale.
/// @dev Apply the movement bounds around the selected reference only.
library FeePrice {
    /// @notice Compares the previous and observed sale prices, accounting for changes in ETH/USD.
    /// @param prior Previous ETH quote in Q96 units per asset unit.
    /// @param observed Current quote on the same scale.
    /// @param oldRate Wei per USD at the previous observation.
    /// @param liveRate Current wei per USD.
    /// @return Closer reference, or the prior price if an adjusted comparison is unavailable.
    function sale(uint160 prior, uint160 observed, uint256 oldRate, uint256 liveRate) internal pure returns (uint160) {
        if (prior == 0 || oldRate == 0 || liveRate == 0 || oldRate == liveRate) return prior;
        if (liveRate > oldRate && Math.mulDiv(type(uint160).max, oldRate, liveRate) < prior) return prior;
        return _closer(prior, observed, Math.mulDiv(prior, liveRate, oldRate));
    }

    /// @dev Compare relative distances at 80 bits of precision. Ties preserve the unadjusted price.
    function _closer(uint160 prior, uint160 observed, uint256 adjusted) private pure returns (uint160) {
        if (adjusted == 0 || adjusted > type(uint160).max) return prior;
        uint256 rawDelta = observed > prior ? observed - prior : prior - observed;
        uint256 adjustedDelta = observed > adjusted ? observed - adjusted : adjusted - observed;
        return (adjustedDelta << 80) / adjusted < (rawDelta << 80) / prior ? uint160(adjusted) : prior;
    }
}
