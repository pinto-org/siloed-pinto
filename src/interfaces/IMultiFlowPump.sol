// SPDX-License-Identifier: MIT

pragma solidity ^0.8.20;

interface IMultiFlowPump {
    /**
     * @dev Reads the capped reserves from the Pump updated to the current block using the current reserves of `well`.
     */
    function readCappedReserves(
        address well,
        bytes memory data
    ) external view returns (uint256[] memory cappedReserves);

    /**
     * @notice Reads instantaneous reserves from the Pump
     * @param well The address of the Well
     * @return reserves The instantaneous balanecs tracked by the Pump
     */
    function readInstantaneousReserves(
        address well,
        bytes memory data
    ) external view returns (uint256[] memory reserves);

    /**
     * @notice Reads the cumulative reserves of a Well, updated to the current block.
     * @param well The address of the Well
     * @return cumulativeReserves The ABI encoded cumulative reserves, one bytes16 for each reserve
     */
    function readCumulativeReserves(
        address well,
        bytes memory data
    ) external view returns (bytes memory cumulativeReserves);

    /**
     * @notice Reads the time weighted geometric average of the reserves of a Well since `startTimestamp`.
     * @param well The address of the Well
     * @param startCumulativeReserves The cumulative reserves at `startTimestamp`
     * @param startTimestamp The start of the period
     * @return twaReserves The average reserves
     * @return cumulativeReserves The cumulative reserves at the end of the period
     */
    function readTwaReserves(
        address well,
        bytes calldata startCumulativeReserves,
        uint256 startTimestamp,
        bytes memory data
    ) external view returns (uint256[] memory twaReserves, bytes memory cumulativeReserves);
}
