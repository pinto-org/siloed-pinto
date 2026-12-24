/**
 * SPDX-License-Identifier: MIT
 **/

pragma solidity ^0.8.20;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IWell, Call} from "src/interfaces/IWell.sol";
import {IWellFunction} from "src/interfaces/IWellFunction.sol";
import {IMultiFlowPump} from "src/interfaces/IMultiFlowPump.sol";
import {IPintoProtocol, To} from "src/interfaces/IPintoProtocol.sol";

/**
 * @title LibFloodSwap
 * @notice Claims, values and sells the Flood proceeds of sPinto.
 * @dev Linked library: its functions run as delegatecalls in the vault, which keeps the vault below the
 * contract size limit and lets it isolate each step. If a step reverts, only that step is undone.
 *
 * All prices are in Pinto (6 decimals) per whole token of the Well's other asset. A higher price means more
 * Pinto for the same proceeds.
 */
library LibFloodSwap {
    using Math for uint256;

    /**
     * @notice What the vault remembers about the price in a Well.
     * @param pump The Pump that `cumulativeReserves` was read from.
     * @param openedAt The timestamp at which the current window started.
     * @param cumulativeReserves The cumulative reserves of the Pump at `openedAt`.
     * @param lastPrice The average price over the window that ended at `openedAt`, 0 if not known.
     * @param previousPrice The average price over the window before that one, 0 if not known.
     */
    struct PriceHistory {
        address pump;
        uint40 openedAt;
        bytes16[2] cumulativeReserves;
        uint128 lastPrice;
        uint128 previousPrice;
    }

    IPintoProtocol internal constant PINTO_PROTOCOL =
        IPintoProtocol(0xD1A0D188E861ed9d15773a2F3574a2e94134bA8f);
    IERC20 internal constant PINTO = IERC20(0xb170000aeeFa790fa61D6e837d1035906839a3c8);

    uint256 internal constant ONE_PINTO = 1e6;
    uint256 internal constant USD_PRECISION = 1e6;
    uint256 internal constant RATIO_PRECISION = 1e18;

    /// @dev The shortest time that is averaged into one price.
    uint256 internal constant MIN_WINDOW = 1 hours;

    /// @dev An average over a longer time says little about the price now, so it is dropped.
    uint256 internal constant MAX_WINDOW = 4 hours;

    /// @dev If a tranche is too large for the Well, parts down to 1/2**MAX_HALVINGS of it are tried.
    uint256 internal constant MAX_HALVINGS = 7;

    /// @dev The part of the token reserve that is used to read a price from a set of reserves.
    uint256 internal constant PRICE_PROBE_DIVISOR = 10_000;

    /* ------------- STEPS ------------- */

    /**
     * @notice Closes the current price window if it is at least `MIN_WINDOW` old and opens the next one.
     */
    function recordPrice(PriceHistory storage history, IWell well) external {
        uint256 openedAt = history.openedAt;
        uint256 length = block.timestamp - openedAt;
        if (length < MIN_WINDOW) return;

        Call memory pump = well.pumps()[0];
        bytes memory encoded;
        if (length <= MAX_WINDOW && history.pump == pump.target) {
            uint256[] memory reserves;
            (reserves, encoded) = IMultiFlowPump(pump.target).readTwaReserves(
                address(well),
                _encode(history.cumulativeReserves),
                openedAt,
                pump.data
            );
            (, uint256 tokenIndex) = PINTO_PROTOCOL.getNonBeanTokenAndIndexFromWell(address(well));
            history.previousPrice = history.lastPrice;
            history.lastPrice = uint128(
                Math.min(_priceFromReserves(well, tokenIndex, reserves), type(uint128).max)
            );
        } else {
            encoded = IMultiFlowPump(pump.target).readCumulativeReserves(address(well), pump.data);
            history.previousPrice = 0;
            history.lastPrice = 0;
        }

        bytes16[] memory cumulativeReserves = abi.decode(encoded, (bytes16[]));
        history.cumulativeReserves = [cumulativeReserves[0], cumulativeReserves[1]];
        history.openedAt = uint40(block.timestamp);
        history.pump = pump.target;
    }

    /**
     * @notice Claims the Flood proceeds of a Well and resets the tranche size of its token.
     * Proceeds are claimed to the external balance since Wells do not swap from internal balances.
     * @return claimed Whether there was anything to claim.
     */
    function claimPlenty(
        mapping(address => uint256) storage trancheSizes,
        IWell well,
        uint256 trancheRatio
    ) external returns (bool claimed) {
        if (PINTO_PROTOCOL.balanceOfPlenty(address(this), address(well)) == 0) return false;
        PINTO_PROTOCOL.claimPlenty(address(well), To.EXTERNAL);
        (address token, ) = PINTO_PROTOCOL.getNonBeanTokenAndIndexFromWell(address(well));
        trancheSizes[token] =
            (IERC20(token).balanceOf(address(this)) * trancheRatio) /
            RATIO_PRECISION;
        return true;
    }

    /**
     * @notice Sells up to one tranche of the Flood proceeds of a Well for Pinto.
     * The swap only happens if it returns at least what `_minPrice` asks for. If the whole tranche does not,
     * because it is large compared to the Well, a smaller part is sold. Otherwise nothing is sold, and the
     * proceeds stay in the vault for the next call.
     * @param minSize The least amount of Pinto to buy. Proceeds worth less than this are left for the next Flood.
     * @return remaining Whether there are proceeds left to sell.
     * @return pintoOut The amount of Pinto received.
     */
    function swap(
        PriceHistory storage history,
        mapping(address => uint256) storage trancheSizes,
        IWell well,
        uint256 slippageRatio,
        uint256 maxTriggerPrice,
        uint256 minSize
    ) external returns (bool remaining, uint256 pintoOut) {
        (address token, uint256 tokenIndex) = PINTO_PROTOCOL.getNonBeanTokenAndIndexFromWell(
            address(well)
        );
        uint256 balance = IERC20(token).balanceOf(address(this));
        if (balance == 0) return (false, 0);

        uint256 price = _minPrice(history, well, token, tokenIndex, slippageRatio, maxTriggerPrice);
        if (price == 0) return (true, 0);

        uint256 unit = 10 ** IERC20Metadata(token).decimals();
        if (balance.mulDiv(price, unit) < minSize) return (false, 0);

        // Sell everything if the tranche, or what it would leave behind, is too small to sell on its own.
        uint256 amount = Math.min(trancheSizes[token], balance);
        if (Math.min(amount, balance - amount).mulDiv(price, unit) < minSize) amount = balance;

        amount = _sellableAmount(well, token, amount, price, unit, minSize);
        if (amount == 0) return (true, 0);

        if (IERC20(token).allowance(address(this), address(well)) < amount) {
            IERC20(token).approve(address(well), type(uint256).max);
        }
        pintoOut = well.swapFrom(
            IERC20(token),
            PINTO,
            amount,
            amount.mulDiv(price, unit, Math.Rounding.Ceil),
            address(this),
            type(uint256).max
        );
        remaining = amount < balance;
    }

    /**
     * @notice The value in Pinto of the Flood proceeds of a Well that are not sold yet.
     * @dev Uses recent average prices, but never less than {leastValueOfProceeds}.
     * @param held Whether the vault holds claimed proceeds, in addition to proceeds it did not claim yet.
     */
    function valueOfProceeds(
        PriceHistory storage history,
        IWell well,
        bool held,
        uint256 maxTriggerPrice
    ) external view returns (uint256) {
        (address token, uint256 tokenIndex, uint256 amount) = _proceeds(well, held);
        if (amount == 0) return 0;
        uint256 price = Math.max(
            _averagePrice(history, well, tokenIndex),
            _triggerPrice(token, maxTriggerPrice)
        );
        return amount.mulDiv(price, 10 ** IERC20Metadata(token).decimals());
    }

    /**
     * @notice The least amount of Pinto that the vault sells the Flood proceeds of a Well for.
     * @dev Only needs the USD price of the token, so it also works if the Pump of the Well cannot be read.
     */
    function leastValueOfProceeds(
        IWell well,
        bool held,
        uint256 maxTriggerPrice
    ) external view returns (uint256) {
        (address token, , uint256 amount) = _proceeds(well, held);
        if (amount == 0) return 0;
        return
            amount.mulDiv(
                _triggerPrice(token, maxTriggerPrice),
                10 ** IERC20Metadata(token).decimals()
            );
    }

    /**
     * @notice The Flood proceeds of a Well that are not sold yet, both claimed and unclaimed.
     */
    function _proceeds(
        IWell well,
        bool held
    ) private view returns (address token, uint256 tokenIndex, uint256 amount) {
        amount = PINTO_PROTOCOL.balanceOfPlenty(address(this), address(well));
        if (amount == 0 && !held) return (token, tokenIndex, amount);
        (token, tokenIndex) = PINTO_PROTOCOL.getNonBeanTokenAndIndexFromWell(address(well));
        if (held) amount += IERC20(token).balanceOf(address(this));
    }

    /* ------------- PRICES ------------- */

    /**
     * @notice The least amount of Pinto per token for which the vault sells, or 0 if the price is not known.
     * @dev Takes the highest of these prices, less `slippageRatio`:
     * - the capped reserves of the Pump, which are the reserves before the first trade in this block,
     * - the moving average of the Pump, which covers the last minutes,
     * - the average since the current window opened,
     * - the averages over the two windows before it, each at least `MIN_WINDOW` long.
     * A price that is better than all of them is accepted, since that only helps the vault.
     *
     * Using the vault regularly keeps the averages recent.
     *
     * `slippageRatio` covers the fee of the Well, the price impact of the swap and the movement of the price.
     * In addition, the vault never pays more than `maxTriggerPrice` USD per Pinto. If that is 0, it never sells.
     */
    function _minPrice(
        PriceHistory storage history,
        IWell well,
        address token,
        uint256 tokenIndex,
        uint256 slippageRatio,
        uint256 maxTriggerPrice
    ) internal view returns (uint256 price) {
        Call memory pump = well.pumps()[0];
        // The history is only of use if it is from this Pump and up to date.
        if (history.pump != pump.target) return 0;
        if (block.timestamp - history.openedAt >= MIN_WINDOW) return 0;

        price = _recentPrice(history, well, tokenIndex, pump);
        if (price == 0) return 0;
        price -= price.mulDiv(slippageRatio, RATIO_PRECISION);

        uint256 triggerPrice = _triggerPrice(token, maxTriggerPrice);
        if (triggerPrice == 0) return 0;
        price = Math.max(price, triggerPrice);
    }

    /**
     * @notice The amount of Pinto per token at which a Pinto costs `maxTriggerPrice` USD.
     * @return The price, or 0 if the USD price of the token is not known or `maxTriggerPrice` is 0.
     */
    function _triggerPrice(address token, uint256 maxTriggerPrice) private view returns (uint256) {
        if (maxTriggerPrice == 0) return 0;
        // The amount of tokens that is worth 1 USD, 0 if not known.
        try PINTO_PROTOCOL.getUsdTokenPrice(token) returns (uint256 tokensPerUsd) {
            if (tokensPerUsd == 0) return 0;
            uint256 usdPerToken = (10 ** IERC20Metadata(token).decimals()).mulDiv(
                ONE_PINTO * USD_PRECISION,
                tokensPerUsd
            );
            return Math.ceilDiv(usdPerToken, maxTriggerPrice);
        } catch {
            return 0;
        }
    }

    /**
     * @notice The middle one of the moving average of the Pump and the averages over the last two windows, so
     * that no single one of them decides.
     * @dev Without two recent windows of this Pump, only its moving average is left. That is the case after
     * `MAX_WINDOW` without use. Two uses an hour apart after that make both windows known again.
     */
    function _averagePrice(
        PriceHistory storage history,
        IWell well,
        uint256 tokenIndex
    ) private view returns (uint256 price) {
        Call memory pump = well.pumps()[0];
        price = _emaPrice(well, tokenIndex, pump);
        uint256 length = block.timestamp - history.openedAt;
        if (length > MAX_WINDOW || history.pump != pump.target) return price;

        (uint256 last, uint256 previous) = (history.lastPrice, history.previousPrice);
        // The next use of the vault closes the current window, so count it as closed.
        if (length >= MIN_WINDOW) {
            (last, previous) = (_windowPrice(history, well, tokenIndex, pump), last);
        }
        if (last == 0 || previous == 0) return price;
        price = Math.max(Math.min(last, previous), Math.min(Math.max(last, previous), price));
    }

    /**
     * @notice The highest of the recent prices, or 0 if one of them is not known. See {_minPrice}.
     */
    function _recentPrice(
        PriceHistory storage history,
        IWell well,
        uint256 tokenIndex,
        Call memory pump
    ) private view returns (uint256) {
        uint256 last = history.lastPrice;
        uint256 previous = history.previousPrice;
        uint256 start = _priceFromReserves(
            well,
            tokenIndex,
            IMultiFlowPump(pump.target).readCappedReserves(address(well), pump.data)
        );
        uint256 ema = _emaPrice(well, tokenIndex, pump);
        // The current window is as long as 0 seconds if it was opened by this call.
        uint256 current = history.openedAt == block.timestamp
            ? last
            : _windowPrice(history, well, tokenIndex, pump);
        if (last == 0 || previous == 0 || start == 0 || ema == 0 || current == 0) return 0;
        return
            Math.max(Math.max(Math.max(start, ema), current), Math.max(last, previous));
    }

    /**
     * @notice The average price since the current window opened.
     */
    function _windowPrice(
        PriceHistory storage history,
        IWell well,
        uint256 tokenIndex,
        Call memory pump
    ) private view returns (uint256) {
        (uint256[] memory reserves, ) = IMultiFlowPump(pump.target).readTwaReserves(
            address(well),
            _encode(history.cumulativeReserves),
            history.openedAt,
            pump.data
        );
        return _priceFromReserves(well, tokenIndex, reserves);
    }

    /**
     * @notice The largest part of `amount` that the Well buys for at least `price`, in steps of one half.
     * @return The amount, or 0 if the price in the Well is too low for any of them.
     */
    function _sellableAmount(
        IWell well,
        address token,
        uint256 amount,
        uint256 price,
        uint256 unit,
        uint256 minSize
    ) internal view returns (uint256) {
        if (_isSellable(well, token, amount, price, unit)) return amount;
        // A smaller amount has less price impact, but loses more to rounding. So each part is tried.
        for (uint256 i = 1; i <= MAX_HALVINGS; i++) {
            uint256 part = amount >> i;
            if (part.mulDiv(price, unit) < minSize) return 0;
            if (_isSellable(well, token, part, price, unit)) return part;
        }
        return 0;
    }

    function _isSellable(
        IWell well,
        address token,
        uint256 amount,
        uint256 price,
        uint256 unit
    ) private view returns (bool) {
        return
            well.getSwapOut(IERC20(token), PINTO, amount) >=
            amount.mulDiv(price, unit, Math.Rounding.Ceil);
    }

    function _emaPrice(
        IWell well,
        uint256 tokenIndex,
        Call memory pump
    ) private view returns (uint256) {
        return
            _priceFromReserves(
                well,
                tokenIndex,
                IMultiFlowPump(pump.target).readInstantaneousReserves(address(well), pump.data)
            );
    }

    /**
     * @notice The price at a set of reserves: how much Pinto a small amount of the token would buy there.
     * @return The price, or 0 if it cannot be calculated.
     */
    function _priceFromReserves(
        IWell well,
        uint256 tokenIndex,
        uint256[] memory reserves
    ) private view returns (uint256) {
        Call memory wellFunction = well.wellFunction();
        uint256 pintoIndex = tokenIndex == 0 ? 1 : 0;
        uint256 pintoReserve = reserves[pintoIndex];
        uint256 probe = reserves[tokenIndex] / PRICE_PROBE_DIVISOR;
        if (probe == 0) return 0;

        uint256 lpTokenSupply = IWellFunction(wellFunction.target).calcLpTokenSupply(
            reserves,
            wellFunction.data
        );
        reserves[tokenIndex] += probe;
        uint256 newPintoReserve = IWellFunction(wellFunction.target).calcReserve(
            reserves,
            pintoIndex,
            lpTokenSupply,
            wellFunction.data
        );
        if (newPintoReserve >= pintoReserve) return 0;

        IERC20[] memory tokens = well.tokens();
        return
            (pintoReserve - newPintoReserve).mulDiv(
                10 ** IERC20Metadata(address(tokens[tokenIndex])).decimals(),
                probe
            );
    }

    /**
     * @notice Encodes cumulative reserves the way the Pump returns and expects them.
     */
    function _encode(bytes16[2] storage cumulativeReserves) private view returns (bytes memory) {
        bytes16[] memory list = new bytes16[](2);
        (list[0], list[1]) = (cumulativeReserves[0], cumulativeReserves[1]);
        return abi.encode(list);
    }
}
