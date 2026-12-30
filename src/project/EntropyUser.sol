// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title IEntropy
/// @custom:project Krakt
/// @notice Pyth Entropy v2 requests and fee quotes for the default provider.
interface IEntropy {
    /// @notice Asks the default provider for a random number. It arrives in a later transaction.
    /// @param gasLimit Gas for the call that delivers the number.
    /// @return sequence The request's number.
    function requestV2(uint32 gasLimit) external payable returns (uint64 sequence);

    /// @notice Price of a request, in wei.
    /// @param gasLimit Gas for the call that delivers the number.
    /// @return fee The price.
    function getFeeV2(uint32 gasLimit) external view returns (uint128 fee);

    /// @notice The provider that answers requests by default.
    /// @return provider The provider.
    function getDefaultProvider() external view returns (address provider);
}

/// @title EntropyUser
/// @custom:project Krakt
/// @notice Matches Pyth Entropy callbacks to requests by provider address and sequence number.
/// @dev `_askRandomness` requires the caller to fund the fee and any native purchase amount exactly.
abstract contract EntropyUser {
    /// @notice Pyth Entropy v2 contract. Zero disables requests.
    IEntropy public immutable entropy;

    /// @notice The ETH sent is not exactly the price of the random number plus the price of the purchase.
    /// @param expected The ETH to send, in wei.
    error WrongValue(uint256 expected);
    /// @notice A random number is delivered by an account other than the Entropy contract.
    error NotEntropy();
    /// @notice Random numbers are not available on this chain.
    error NoEntropy();

    /// @notice Sets the Entropy contract for the lifetime of this implementation.
    /// @param entropy_ Entropy address or zero to disable requests.
    constructor(IEntropy entropy_) {
        entropy = entropy_;
    }

    /// @notice Receives a random number. The Entropy contract only.
    /// @dev The name and arguments are fixed by Pyth.
    /// @param sequence The request's number.
    /// @param provider The provider that answered.
    /// @param randomNumber The random number.
    function _entropyCallback(uint64 sequence, address provider, bytes32 randomNumber) external {
        if (msg.sender != address(entropy)) revert NotEntropy();
        _useRandomness(_requestKey(provider, sequence), uint256(randomNumber));
    }

    /// @dev Price of a random number whose delivery may use `gasLimit`, in wei.
    function _randomnessPrice(uint32 gasLimit) internal view returns (uint256) {
        return address(entropy) == address(0) ? 0 : entropy.getFeeV2(gasLimit);
    }

    /// @dev Pays the current default provider fee and retains the native purchase amount.
    /// @param gasLimit Callback gas budget.
    /// @param purchase ETH payment excluding the fee, in wei.
    /// @return key Request identifier passed to `_useRandomness` on delivery.
    function _askRandomness(uint32 gasLimit, uint256 purchase) internal returns (bytes32 key) {
        if (address(entropy) == address(0)) revert NoEntropy();
        uint256 price = entropy.getFeeV2(gasLimit);
        if (msg.value != price + purchase) revert WrongValue(price + purchase);
        address provider = entropy.getDefaultProvider();
        key = _requestKey(provider, entropy.requestV2{value: price}(gasLimit));
    }

    /// @dev Uses the random number of a request. An unknown or already used `key` must do nothing.
    function _useRandomness(bytes32 key, uint256 random) internal virtual;

    /// @dev Requests are numbered per provider.
    function _requestKey(address provider, uint64 sequence) private pure returns (bytes32) {
        return keccak256(abi.encode(provider, sequence));
    }
}
