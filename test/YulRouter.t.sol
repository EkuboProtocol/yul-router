// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.30;

import {Core} from "ekubo/Core.sol";
import {LimitOrders} from "ekubo/LimitOrders.sol";
import {LimitOrdersManager} from "ekubo/LimitOrdersManager.sol";
import {Positions} from "ekubo/Positions.sol";
import {TokenWrapper} from "ekubo/TokenWrapper.sol";
import {MEVCapture, mevCaptureCallPoints} from "ekubo/extensions/MEVCapture.sol";
import {SignedExclusiveSwap} from "ekubo/extensions/SignedExclusiveSwap.sol";
import {Ve33} from "ekubo/extensions/Ve33.sol";
import {ICore} from "ekubo/interfaces/ICore.sol";
import {IFlashAccountant} from "ekubo/interfaces/IFlashAccountant.sol";
import {ILimitOrders} from "ekubo/interfaces/ILimitOrders.sol";
import {ISignedExclusiveSwap} from "ekubo/interfaces/extensions/ISignedExclusiveSwap.sol";
import {CoreLib} from "ekubo/libraries/CoreLib.sol";
import {FlashAccountantLib} from "ekubo/libraries/FlashAccountantLib.sol";
import {LimitOrdersLib} from "ekubo/libraries/LimitOrdersLib.sol";
import {SignedExclusiveSwapLib} from "ekubo/libraries/SignedExclusiveSwapLib.sol";
import {InvalidLevel, divPriceX128Down, levelToPriceX128, mulPriceX128Up} from "ekubo/math/levels.sol";
import {tickToSqrtRatio} from "ekubo/math/ticks.sol";
import {Bitmap} from "ekubo/types/bitmap.sol";
import {ControllerAddress} from "ekubo/types/controllerAddress.sol";
import {LevelHead} from "ekubo/types/levelHead.sol";
import {Locker} from "ekubo/types/locker.sol";
import {PoolBalanceUpdate} from "ekubo/types/poolBalanceUpdate.sol";
import {PoolConfig} from "ekubo/types/poolConfig.sol";
import {PoolId} from "ekubo/types/poolId.sol";
import {PoolKey} from "ekubo/types/poolKey.sol";
import {PoolState} from "ekubo/types/poolState.sol";
import {createSetParameters} from "ekubo/types/setParameters.sol";
import {SignedSwapMeta, createSignedSwapMeta} from "ekubo/types/signedSwapMeta.sol";
import {SqrtRatio} from "ekubo/types/sqrtRatio.sol";
import {SwapParameters, createSwapParameters} from "ekubo/types/swapParameters.sol";
import {TakeParameters, createTakeParameters} from "ekubo/types/takeParameters.sol";
import {Test} from "forge-std/Test.sol";
import {IERC20} from "forge-std/interfaces/IERC20.sol";
import {ERC20} from "solady/tokens/ERC20.sol";

contract TestToken is ERC20 {
    function name() public view override returns (string memory) {
        return "Test Token";
    }

    function symbol() public view override returns (string memory) {
        return "TEST";
    }
}

contract ReturnDataToken is TestToken {
    bytes private response;
    bool private fail;

    function configure(bytes memory response_, bool fail_) external {
        response = response_;
        fail = fail_;
    }

    function transferFrom(address from, address to, uint256 amount) public override returns (bool) {
        super.transferFrom(from, to, amount);
        bytes memory data = response;
        bool shouldRevert = fail;
        assembly ("memory-safe") {
            if shouldRevert { revert(add(data, 32), mload(data)) }
            return(add(data, 32), mload(data))
        }
    }
}

contract DelegateCaller {
    function delegate(address target, bytes calldata data) external returns (bytes memory result) {
        (bool success, bytes memory returndata) = target.delegatecall(data);
        if (!success) {
            assembly ("memory-safe") {
                revert(add(returndata, 0x20), mload(returndata))
            }
        }
        return returndata;
    }
}

contract SwapForwardee {
    ICore private immutable CORE;

    constructor(ICore core) {
        CORE = core;
    }

    function forwarded_2374103877(Locker) external returns (bytes32 update) {
        (bool success, bytes memory returndata) =
            address(CORE).call(bytes.concat(ICore.swap_6269342730.selector, msg.data[36:]));
        if (!success) {
            assembly ("memory-safe") {
                revert(add(returndata, 0x20), mload(returndata))
            }
        }

        return abi.decode(returndata, (bytes32));
    }
}

contract EmptyForwardee {
    function forwarded_2374103877(Locker) external {}
}

contract QuoteResultSpoofer {
    function forwarded_2374103877(Locker) external pure {
        assembly ("memory-safe") {
            mstore(0, shl(224, 0x4852c8eb))
            mstore(4, 0xaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa)
            mstore(0x24, 0xbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb)
            mstore(0x44, 123)
            mstore(0x64, 456)
            revert(0, 0x84)
        }
    }
}

contract QuoteFailureMarkerSpoofer {
    function forwarded_2374103877(Locker) external pure {
        assembly ("memory-safe") {
            mstore(0, 0xeff1c3af4643aab95042365a434f0e14df8d7fedb3d4d37c79a7b7ad890d567c)
            mstore(0x20, shl(224, 0x4852c8eb))
            mstore(0x24, 0xaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa)
            mstore(0x44, 0xbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb)
            mstore(0x64, 123)
            mstore(0x84, 456)
            revert(0, 0xa4)
        }
    }
}

contract DebtForwardee {
    ICore private immutable CORE;
    address private immutable debtToken;
    uint128 private immutable amountIn;
    uint128 private immutable amountOut;

    constructor(ICore core, address debtToken_, uint128 amountIn_, uint128 amountOut_) {
        CORE = core;
        debtToken = debtToken_;
        amountIn = amountIn_;
        amountOut = amountOut_;
    }

    function forwarded_2374103877(Locker) external returns (bytes32 update) {
        (bool success, bytes memory returndata) = address(CORE)
            .call(
                abi.encodePacked(
                    IFlashAccountant.withdraw.selector, bytes20(debtToken), bytes20(address(this)), bytes16(uint128(1))
                )
            );
        if (!success) {
            assembly ("memory-safe") {
                revert(add(returndata, 0x20), mload(returndata))
            }
        }

        return _poolBalanceUpdate(int128(amountIn), -int128(amountOut));
    }

    function _poolBalanceUpdate(int128 delta0, int128 delta1) private pure returns (bytes32) {
        return bytes32((uint256(_encodeInt128(delta0)) << 128) | _encodeInt128(delta1));
    }

    function _encodeInt128(int128 value) private pure returns (uint128 encoded) {
        assembly ("memory-safe") {
            encoded := value
        }
    }
}

contract ReenterOnRefund {
    address private immutable router;
    bytes private route;
    bool public entered;
    bytes public result;

    constructor(address router_, bytes memory route_) {
        router = router_;
        route = route_;
    }

    receive() external payable {
        require(!entered, "unexpected second refund");
        entered = true;
        (bool success, bytes memory returndata) = router.call(route);
        require(success, "reentrant swap");
        result = returndata;
    }
}

contract RejectNative {
    receive() external payable {
        revert("reject native");
    }
}

contract YulRouterTest is Test {
    receive() external payable {}
    using CoreLib for ICore;
    using FlashAccountantLib for ICore;
    using SignedExclusiveSwapLib for *;
    using LimitOrdersLib for ILimitOrders;

    error DelegateCall();
    error InvalidCaller();
    error InvalidRoute();
    error PartialSwapsDisallowed();
    error SlippageCheckFailed(int256);
    error DeadlineExpired();

    bytes4 private constant QUOTE_SELECTOR = bytes4(keccak256("quote(bytes)"));
    bytes4 private constant QUOTE_RESULT_SELECTOR = bytes4(keccak256("QuoteResult(address,address,int256,int256)"));
    bytes32 private constant QUOTE_FAILURE_MARKER = 0xeff1c3af4643aab95042365a434f0e14df8d7fedb3d4d37c79a7b7ad890d567c;
    address payable private constant CORE_ADDRESS = payable(0x00000000000014aA86C5d3c41765bb24e11bd701);
    address private constant TOKEN0 = 0x1111111111111111111111111111111111111111;
    address private constant TOKEN1 = 0x2222222222222222222222222222222222222222;
    address private constant TOKEN2 = 0x4444444444444444444444444444444444444444;
    address private constant WRAPPED_TOKEN0 = 0x3333333333333333333333333333333333333333;
    address private constant VE33 = 0xd100000000000000000000000000000000000000;
    address private constant SIGNED_EXCLUSIVE_SWAP = 0x5500000000000000000000000000000000000000;
    address private constant LIMIT_ORDERS = 0x6600000000000000000000000000000000000000;

    uint128 private constant POSITION_AMOUNT = 100_000 ether;
    uint128 private constant SWAP_AMOUNT = 1 ether;
    uint64 private constant FEE = 92_233_720_368_547;
    uint32 private constant VE33_TICK_SPACING = 1024;
    uint32 private constant SIGNED_EXCLUSIVE_SWAP_TICK_SPACING = 1024;
    uint32 private constant SIGNED_EXCLUSIVE_SWAP_FEE = uint32(uint256(1 << 32) / 200);
    PoolBalanceUpdate private constant MIN_BALANCE_UPDATE =
        PoolBalanceUpdate.wrap(bytes32(0x8000000000000000000000000000000080000000000000000000000000000000));

    ICore private constant CORE = ICore(CORE_ADDRESS);

    Positions private positions;
    MEVCapture private mevCapture;
    SignedExclusiveSwap private signedExclusiveSwap;
    LimitOrdersManager private limitOrdersManager;
    address private router;
    address private forwardTarget;
    bytes private forwardData;
    address private forwardSpecifiedToken;
    address private forwardCalculatedToken;
    int256 private forwardSpecifiedAmount;
    int256 private forwardCalculatedAmount;
    uint256 private controllerPk;
    ControllerAddress private controller;

    struct SdkCases {
        bytes core;
        bytes wrapper;
        bytes ve33;
        bytes signedExclusiveSwap;
        bytes multiMultiHop;
        bytes coreDeadline;
        bytes limitOrders;
    }

    function setUp() public {
        deployCodeTo("Core.sol:Core", CORE_ADDRESS);
        address mevCaptureAddress = address((uint160(mevCaptureCallPoints().toUint8()) << 152) | 1);
        deployCodeTo("MEVCapture.sol", abi.encode(CORE), mevCaptureAddress);
        deployCodeTo("Ve33.sol:Ve33", abi.encode(CORE_ADDRESS, TOKEN0), VE33);
        deployCodeTo(
            "SignedExclusiveSwap.sol:SignedExclusiveSwap", abi.encode(CORE, address(this)), SIGNED_EXCLUSIVE_SWAP
        );
        deployCodeTo("TokenWrapper.sol:TokenWrapper", abi.encode(CORE, TOKEN0, block.timestamp), WRAPPED_TOKEN0);
        deployCodeTo("YulRouter.t.sol:TestToken", TOKEN0);
        deployCodeTo("YulRouter.t.sol:TestToken", TOKEN1);
        deployCodeTo("YulRouter.t.sol:TestToken", TOKEN2);

        positions = new Positions(CORE, address(this), 0, 1);
        mevCapture = MEVCapture(mevCaptureAddress);
        router = _deployRouter();
        signedExclusiveSwap = SignedExclusiveSwap(SIGNED_EXCLUSIVE_SWAP);
        controllerPk = _controllerPk();
        controller = ControllerAddress.wrap(vm.addr(controllerPk));

        PoolKey memory key = _poolKey();
        _initializeAndSeed(key);

        // The limit order book of the same pair. Resting orders here rather than in each test makes their storage
        // part of the state a test starts from, so the gas snapshots price a take as a later transaction would.
        deployCodeTo("LimitOrders.sol:LimitOrders", abi.encode(CORE), LIMIT_ORDERS);
        limitOrdersManager = new LimitOrdersManager(CORE, ILimitOrders(LIMIT_ORDERS), address(this));
        // asks sell token0 at a price of 1 and one level above; bids sell token1 at a price of 1 and below
        _rest(false, 0, 10 ether);
        _rest(false, 1, 10 ether);
        _rest(true, 0, 10 ether);
        _rest(true, -1, 0.5 ether);
        _rest(true, -2, 10 ether);
    }

    function test_SwapExactInCoreHop() external {
        bytes memory data = _encodeOneHopRoute(address(this));

        deal(TOKEN0, address(this), SWAP_AMOUNT);
        IERC20(TOKEN0).approve(router, SWAP_AMOUNT);

        uint256 token0Before = IERC20(TOKEN0).balanceOf(address(this));
        uint256 token1Before = IERC20(TOKEN1).balanceOf(address(this));

        (bool success, bytes memory returndata) = router.call(data);
        vm.snapshotGasLastCall("yul_router", "hand_core_hop");
        assertTrue(success, "router call");

        (address specifiedToken, address calculatedToken, int256 specifiedAmount, int256 calculatedAmount) =
            _decodeRouteResult(returndata);
        assertEq(specifiedToken, TOKEN0, "specified token");
        assertEq(calculatedToken, TOKEN1, "calculated token");
        assertEq(specifiedAmount, int256(uint256(SWAP_AMOUNT)), "specified amount");
        assertGt(calculatedAmount, int256(0), "calculated amount");
        assertEq(token0Before - IERC20(TOKEN0).balanceOf(address(this)), SWAP_AMOUNT, "token0 spent");
        assertEq(IERC20(TOKEN1).balanceOf(address(this)) - token1Before, uint256(calculatedAmount), "token1 received");
    }

    function test_SwapExactInVe33Hop() external {
        PoolKey memory key = _ve33PoolKey();
        _initializeAndSeed(key);

        bytes memory data = _encodeVe33Route(address(this));

        deal(TOKEN0, address(this), SWAP_AMOUNT);
        IERC20(TOKEN0).approve(router, SWAP_AMOUNT);

        uint256 token0Before = IERC20(TOKEN0).balanceOf(address(this));
        uint256 token1Before = IERC20(TOKEN1).balanceOf(address(this));

        (bool success, bytes memory returndata) = router.call(data);
        vm.snapshotGasLastCall("yul_router", "hand_ve33_hop");
        assertTrue(success, "router call");

        int256 calculatedAmount = _calculatedAmountFromResult(returndata);
        assertGt(calculatedAmount, int256(0), "calculated amount");
        assertEq(token0Before - IERC20(TOKEN0).balanceOf(address(this)), SWAP_AMOUNT, "token0 spent");
        assertEq(IERC20(TOKEN1).balanceOf(address(this)) - token1Before, uint256(calculatedAmount), "token1 received");
    }

    function test_SwapExactInForwardedHop() external {
        SwapForwardee forwardee = new SwapForwardee(CORE);
        bytes memory data = _encodeSwapRoute(address(this), bytes1(uint8(1)), address(forwardee), _poolKey());

        deal(TOKEN0, address(this), SWAP_AMOUNT);
        IERC20(TOKEN0).approve(router, SWAP_AMOUNT);

        uint256 token0Before = IERC20(TOKEN0).balanceOf(address(this));
        uint256 token1Before = IERC20(TOKEN1).balanceOf(address(this));

        (bool success, bytes memory returndata) = router.call(data);
        vm.snapshotGasLastCall("yul_router", "hand_forwarded_hop");
        assertTrue(success, "router call");

        int256 calculatedAmount = _calculatedAmountFromResult(returndata);
        assertGt(calculatedAmount, int256(0), "calculated amount");
        assertEq(token0Before - IERC20(TOKEN0).balanceOf(address(this)), SWAP_AMOUNT, "token0 spent");
        assertEq(IERC20(TOKEN1).balanceOf(address(this)) - token1Before, uint256(calculatedAmount), "token1 received");
    }

    function test_SwapExactInMEVCaptureForwardedHop() external {
        PoolKey memory key = _mevCapturePoolKey();
        _initializeAndSeed(key);

        bytes memory data = _encodeSwapRoute(address(this), bytes1(uint8(1)), address(mevCapture), key);

        deal(TOKEN0, address(this), SWAP_AMOUNT);
        IERC20(TOKEN0).approve(router, SWAP_AMOUNT);

        uint256 token0Before = IERC20(TOKEN0).balanceOf(address(this));
        uint256 token1Before = IERC20(TOKEN1).balanceOf(address(this));

        (bool success, bytes memory returndata) = router.call(data);
        assertTrue(success, "router call");

        int256 calculatedAmount = _calculatedAmountFromResult(returndata);
        assertGt(calculatedAmount, int256(0), "calculated amount");
        assertEq(token0Before - IERC20(TOKEN0).balanceOf(address(this)), SWAP_AMOUNT, "token0 spent");
        assertEq(IERC20(TOKEN1).balanceOf(address(this)) - token1Before, uint256(calculatedAmount), "token1 received");
    }

    function testRevert_ForwardedHopRequiresBalanceUpdate() external {
        EmptyForwardee forwardee = new EmptyForwardee();
        bytes memory data = _encodeSwapRoute(address(this), bytes1(uint8(1)), address(forwardee), _poolKey());

        _assertRouterReverts(data, InvalidRoute.selector);
    }

    function test_SwapExactInSignedExclusiveSwapHop() external {
        PoolKey memory key = _signedExclusiveSwapPoolKey();
        signedExclusiveSwap.initializePool(key, 0, controller, 0);
        _seedInitializedPool(key);

        uint64 nonce = 123;
        SignedSwapMeta meta =
            createSignedSwapMeta(router, uint32(block.timestamp + 1 hours), SIGNED_EXCLUSIVE_SWAP_FEE, nonce);
        bytes memory signature = _signSignedExclusiveSwap(key, meta, MIN_BALANCE_UPDATE);
        bytes memory data = _encodeSignedExclusiveSwapRoute(address(this), key, meta, MIN_BALANCE_UPDATE, signature);

        deal(TOKEN0, address(this), SWAP_AMOUNT);
        IERC20(TOKEN0).approve(router, SWAP_AMOUNT);

        uint256 token0Before = IERC20(TOKEN0).balanceOf(address(this));
        uint256 token1Before = IERC20(TOKEN1).balanceOf(address(this));

        (bool success, bytes memory returndata) = router.call(data);
        vm.snapshotGasLastCall("yul_router", "hand_signed_exclusive_swap_hop");
        assertTrue(success, "router call");

        int256 calculatedAmount = _calculatedAmountFromResult(returndata);
        assertGt(calculatedAmount, int256(0), "calculated amount");
        assertEq(token0Before - IERC20(TOKEN0).balanceOf(address(this)), SWAP_AMOUNT, "token0 spent");
        assertEq(IERC20(TOKEN1).balanceOf(address(this)) - token1Before, uint256(calculatedAmount), "token1 received");
        assertTrue(signedExclusiveSwap.nonceBitmap(nonce >> 8).isSet(uint8(nonce & 0xff)), "nonce");

        (, uint128 saved1) =
            CORE.savedBalances(SIGNED_EXCLUSIVE_SWAP, key.token0, key.token1, PoolId.unwrap(key.toPoolId()));
        assertGt(saved1, 0, "saved fee");
    }

    function testFuzz_SignedSwapDirections(uint128 rawAmount, bool reverse, bool exactOutput) external {
        PoolKey memory key = _signedExclusiveSwapPoolKey();
        signedExclusiveSwap.initializePool(key, 0, controller, 0);
        _seedInitializedPool(key);
        SignedSwapMeta meta =
            createSignedSwapMeta(router, uint32(block.timestamp + 1 hours), SIGNED_EXCLUSIVE_SWAP_FEE, 123);
        bytes memory data = _encodeSignedExclusiveSwapRoute(
            address(this), key, meta, MIN_BALANCE_UPDATE, _signSignedExclusiveSwap(key, meta, MIN_BALANCE_UPDATE)
        );
        int128 amount = int128(uint128(bound(rawAmount, 1, SWAP_AMOUNT)));
        if (exactOutput) amount = -amount;
        _setSignedRouteAmounts(data, reverse, amount);
        (bool quoteSuccess, bytes memory quoteResult) = router.call(abi.encodeWithSelector(QUOTE_SELECTOR, data));
        assertTrue(quoteSuccess, "signed quote");
        assertFalse(signedExclusiveSwap.nonceBitmap(0).isSet(123), "quote preserves nonce");
        deal(TOKEN0, address(this), POSITION_AMOUNT);
        deal(TOKEN1, address(this), POSITION_AMOUNT);
        IERC20(TOKEN0).approve(router, POSITION_AMOUNT);
        IERC20(TOKEN1).approve(router, POSITION_AMOUNT);
        (bool success, bytes memory result) = router.call(data);
        assertTrue(success, "signed swap");
        assertEq(result, quoteResult, "signed quote matches swap");
        (address specified, address calculated, int256 actualSpecified, int256 actualCalculated) =
            _decodeRouteResult(result);
        assertEq(actualSpecified, amount, "specified amount");
        assertEq(
            IERC20(specified).balanceOf(address(this)),
            uint256(int256(uint256(POSITION_AMOUNT)) - amount),
            "specified balance"
        );
        assertEq(
            IERC20(calculated).balanceOf(address(this)),
            uint256(int256(uint256(POSITION_AMOUNT)) + actualCalculated),
            "calculated balance"
        );
        assertTrue(signedExclusiveSwap.nonceBitmap(0).isSet(123), "swap uses nonce");
    }

    function testFuzz_SignedUpdateValidation(int128 amount, int128 delta0, int128 delta1, bool reverse, bool exactFill)
        external
    {
        if (exactFill) {
            if (reverse) delta1 = amount;
            else delta0 = amount;
        }
        bytes memory data = _encodeSignedExclusiveSwapRoute(
            address(this), _signedExclusiveSwapPoolKey(), SignedSwapMeta.wrap(0), MIN_BALANCE_UPDATE, bytes("")
        );
        _setSignedRouteAmounts(data, reverse, amount);
        bytes32 update = bytes32((uint256(_encodeInt128(delta0)) << 128) | _encodeInt128(delta1));
        vm.mockCall(CORE_ADDRESS, abi.encodeWithSelector(IFlashAccountant.forward.selector), abi.encode(update));
        (bool success, bytes memory result) = router.call(abi.encodeWithSelector(QUOTE_SELECTOR, data));
        int256 specifiedDelta = reverse ? int256(delta1) : int256(delta0);
        int256 calculatedAmount = -(reverse ? int256(delta0) : int256(delta1));
        if (specifiedDelta != amount) {
            assertFalse(success, "mismatched specified delta");
            assertEq(result, abi.encodeWithSelector(PartialSwapsDisallowed.selector));
        } else if (amount > 0 && calculatedAmount < 0) {
            assertFalse(success, "slippage");
            assertEq(result, abi.encodeWithSelector(SlippageCheckFailed.selector, calculatedAmount));
        } else {
            assertTrue(success, "valid exact update");
            assertEq(
                result,
                abi.encode(reverse ? TOKEN1 : TOKEN0, reverse ? TOKEN0 : TOKEN1, int256(amount), calculatedAmount)
            );
        }
    }

    function _setSignedRouteAmounts(bytes memory data, bool reverse, int128 amount) private pure {
        bytes20 specified = bytes20(reverse ? TOKEN1 : TOKEN0);
        bytes20 calculated = bytes20(reverse ? TOKEN0 : TOKEN1);
        bytes16 threshold = bytes16(_encodeInt128(amount > 0 ? int128(0) : type(int128).min));
        bytes16 encodedAmount = bytes16(_encodeInt128(amount));
        for (uint256 i; i < 20; ++i) {
            data[2 + i] = specified[i];
            data[22 + i] = calculated[i];
        }
        for (uint256 i; i < 16; ++i) {
            data[42 + i] = threshold[i];
            data[78 + i] = encodedAmount[i];
        }
    }

    function testRevert_SignedExclusiveSwapHopRejectsUnauthorizedLocker() external {
        PoolKey memory key = _signedExclusiveSwapPoolKey();
        signedExclusiveSwap.initializePool(key, 0, controller, 0);
        _seedInitializedPool(key);

        SignedSwapMeta meta = createSignedSwapMeta(
            makeAddr("not router"), uint32(block.timestamp + 1 hours), SIGNED_EXCLUSIVE_SWAP_FEE, 124
        );
        bytes memory signature = _signSignedExclusiveSwap(key, meta, MIN_BALANCE_UPDATE);
        bytes memory data = _encodeSignedExclusiveSwapRoute(address(this), key, meta, MIN_BALANCE_UPDATE, signature);

        deal(TOKEN0, address(this), SWAP_AMOUNT);
        IERC20(TOKEN0).approve(router, SWAP_AMOUNT);

        _assertRouterReverts(data, ISignedExclusiveSwap.UnauthorizedLocker.selector);
    }

    function testRevert_SignedExclusiveSwapHopRequiresBalanceUpdate() external {
        EmptyForwardee forwardee = new EmptyForwardee();
        bytes memory data = _encodeSignedExclusiveSwapRouteWithForwardee(
            address(this),
            address(forwardee),
            _signedExclusiveSwapPoolKey(),
            SignedSwapMeta.wrap(0),
            PoolBalanceUpdate.wrap(bytes32(0)),
            bytes("")
        );

        _assertRouterReverts(data, InvalidRoute.selector);
    }

    function test_WrapperHop() external {
        bytes memory data = bytes.concat(
            bytes1(uint8(1)), // has recipient
            bytes1(uint8(0)), // one multi-hop
            bytes20(TOKEN0),
            bytes20(WRAPPED_TOKEN0),
            bytes16(uint128(0)),
            bytes20(address(this)),
            bytes16(SWAP_AMOUNT),
            bytes1(uint8(0)), // one hop
            bytes1(uint8(2)), // wrapper hop
            bytes20(TOKEN0),
            bytes20(WRAPPED_TOKEN0)
        );

        deal(TOKEN0, address(this), SWAP_AMOUNT);
        IERC20(TOKEN0).approve(router, SWAP_AMOUNT);

        uint256 token0Before = IERC20(TOKEN0).balanceOf(address(this));
        uint256 wrappedBefore = IERC20(WRAPPED_TOKEN0).balanceOf(address(this));

        (bool success, bytes memory returndata) = router.call(data);
        vm.snapshotGasLastCall("yul_router", "hand_wrapper_hop");
        assertTrue(success, "router call");

        int256 calculatedAmount = _calculatedAmountFromResult(returndata);
        assertEq(calculatedAmount, int256(uint256(SWAP_AMOUNT)), "calculated amount");
        assertEq(token0Before - IERC20(TOKEN0).balanceOf(address(this)), SWAP_AMOUNT, "token0 spent");
        assertEq(IERC20(WRAPPED_TOKEN0).balanceOf(address(this)) - wrappedBefore, SWAP_AMOUNT, "wrapped received");
    }

    function test_SwapExactInMultiMultiHop() external {
        PoolKey memory key01 = _poolKey(TOKEN0, TOKEN1);
        PoolKey memory key12 = _poolKey(TOKEN1, TOKEN2);
        PoolKey memory key02 = _poolKey(TOKEN0, TOKEN2);
        _initializeAndSeed(key12);
        _initializeAndSeed(key02);

        bytes memory data = bytes.concat(
            bytes1(uint8(1)), // has recipient
            bytes1(uint8(1)), // two multi-hops
            bytes20(TOKEN0),
            bytes20(TOKEN2),
            bytes16(uint128(0)),
            bytes20(address(this)),
            bytes16(SWAP_AMOUNT),
            bytes1(uint8(0)), // one hop
            _encodeSwapHop(bytes1(uint8(0)), address(0), key02),
            bytes16(SWAP_AMOUNT),
            bytes1(uint8(1)), // two hops
            _encodeSwapHop(bytes1(uint8(0)), address(0), key01),
            _encodeSwapHop(bytes1(uint8(0)), address(0), key12)
        );

        deal(TOKEN0, address(this), SWAP_AMOUNT * 2);
        IERC20(TOKEN0).approve(router, SWAP_AMOUNT * 2);

        uint256 token0Before = IERC20(TOKEN0).balanceOf(address(this));
        uint256 token2Before = IERC20(TOKEN2).balanceOf(address(this));

        (bool success, bytes memory returndata) = router.call(data);
        vm.snapshotGasLastCall("yul_router", "hand_multi_multihop");
        assertTrue(success, "router call");

        int256 calculatedAmount = _calculatedAmountFromResult(returndata);
        assertGt(calculatedAmount, int256(0), "calculated amount");
        assertEq(token0Before - IERC20(TOKEN0).balanceOf(address(this)), SWAP_AMOUNT * 2, "token0 spent");
        assertEq(IERC20(TOKEN2).balanceOf(address(this)) - token2Before, uint256(calculatedAmount), "token2 received");
    }

    function test_SdkGeneratedRoutes() external {
        SdkCases memory c = _sdkCases();

        _executeSdkSwap("sdk_core_hop", c.core, TOKEN0, TOKEN1, SWAP_AMOUNT);

        PoolKey memory key = _ve33PoolKey();
        _initializeAndSeed(key);
        _executeSdkSwap("sdk_ve33_hop", c.ve33, TOKEN0, TOKEN1, SWAP_AMOUNT);

        key = _signedExclusiveSwapPoolKey();
        signedExclusiveSwap.initializePool(key, 0, controller, 0);
        _seedInitializedPool(key);
        _executeSdkSwap("sdk_signed_exclusive_swap_hop", c.signedExclusiveSwap, TOKEN0, TOKEN1, SWAP_AMOUNT);

        _executeSdkSwap("sdk_wrapper_hop", c.wrapper, TOKEN0, WRAPPED_TOKEN0, SWAP_AMOUNT);

        _initializeAndSeed(_poolKey(TOKEN1, TOKEN2));
        _initializeAndSeed(_poolKey(TOKEN0, TOKEN2));
        _executeSdkSwap("sdk_multi_multihop", c.multiMultiHop, TOKEN0, TOKEN2, SWAP_AMOUNT * 2);
    }

    function test_SdkGeneratedDeadlineRoute() external {
        bytes memory data = _sdkCases().coreDeadline;
        _executeSdkSwap("sdk_core_hop_deadline", data, TOKEN0, TOKEN1, SWAP_AMOUNT);

        vm.warp(block.timestamp + 1);
        _assertRouterReverts(data, DeadlineExpired.selector);
    }

    function test_QuoteCoreRouteReturnsAmountsWithoutStateChanges() external {
        PoolKey memory key = _poolKey();
        address quoteCaller = makeAddr("quote caller");
        bytes memory data = _encodeOneHopRoute(quoteCaller);
        PoolState stateBefore = CORE.poolState(key.toPoolId());

        vm.prank(quoteCaller);
        (bool success, bytes memory returndata) = router.call(abi.encodeWithSelector(QUOTE_SELECTOR, data));
        vm.snapshotGasLastCall("yul_router_quotes", "core");

        assertTrue(success, "quote call");
        assertEq(returndata.length, 0x80, "quote return length");
        (address specifiedToken, address calculatedToken, int256 specifiedAmount, int256 calculatedAmount) =
            abi.decode(returndata, (address, address, int256, int256));
        assertEq(specifiedToken, TOKEN0, "specified token");
        assertEq(calculatedToken, TOKEN1, "calculated token");
        assertEq(specifiedAmount, int256(uint256(SWAP_AMOUNT)), "specified amount");
        assertGt(calculatedAmount, 0, "calculated amount");
        assertEq(PoolState.unwrap(CORE.poolState(key.toPoolId())), PoolState.unwrap(stateBefore), "pool state");
        assertEq(IERC20(TOKEN0).balanceOf(quoteCaller), 0, "caller token0 balance");
        assertEq(IERC20(TOKEN1).balanceOf(quoteCaller), 0, "caller token1 balance");
        assertEq(IERC20(TOKEN0).allowance(quoteCaller, router), 0, "caller allowance");
    }

    function test_QuoteForwardedExactOutputPartialRouteReturnsActualAmountsWithoutStateChanges() external {
        PoolKey memory key = _poolKey();
        SwapForwardee forwardee = new SwapForwardee(CORE);
        SqrtRatio targetSqrtRatio = tickToSqrtRatio(1);
        bytes memory data = _encodeSwapRouteWithParameters(
            makeAddr("ignored recipient"),
            bytes1(uint8(1)),
            address(forwardee),
            key,
            TOKEN0,
            TOKEN1,
            -int128(POSITION_AMOUNT),
            type(int128).min,
            targetSqrtRatio,
            true
        );
        PoolState stateBefore = CORE.poolState(key.toPoolId());

        (bool success, bytes memory returndata) = router.call(abi.encodeWithSelector(QUOTE_SELECTOR, data));

        assertTrue(success, "quote call");
        (address specifiedToken, address calculatedToken, int256 specifiedAmount, int256 calculatedAmount) =
            abi.decode(returndata, (address, address, int256, int256));
        assertEq(specifiedToken, TOKEN0, "specified token");
        assertEq(calculatedToken, TOKEN1, "calculated token");
        assertLt(specifiedAmount, 0, "specified amount");
        assertGt(specifiedAmount, int256(type(int128).min), "specified amount above requested minimum");
        assertLt(calculatedAmount, 0, "calculated amount");
        assertEq(PoolState.unwrap(CORE.poolState(key.toPoolId())), PoolState.unwrap(stateBefore), "pool state");
    }

    function test_DirectForwardAndQuoteReturnIdenticalData() external {
        bytes memory data = _encodeOneHopRoute(address(this));
        (bool quoteSuccess, bytes memory quoteResult) = router.call(abi.encodeWithSelector(QUOTE_SELECTOR, data));
        assertTrue(quoteSuccess, "quote call");

        uint256 state = vm.snapshotState();
        deal(TOKEN0, address(this), SWAP_AMOUNT);
        IERC20(TOKEN0).approve(router, SWAP_AMOUNT);
        (bool directSuccess, bytes memory directResult) = router.call(data);
        assertTrue(directSuccess, "direct call");
        assertEq(directResult, quoteResult, "direct and quote result");

        assertTrue(vm.revertToState(state), "restore state");
        forwardTarget = router;
        forwardData = data;
        deal(TOKEN0, address(this), SWAP_AMOUNT);
        CORE.lock();
        bytes memory forwardResult =
            abi.encode(forwardSpecifiedToken, forwardCalculatedToken, forwardSpecifiedAmount, forwardCalculatedAmount);

        assertEq(forwardResult, quoteResult, "forward and quote result");
    }

    function testFuzz_RouteModesAgree(uint128 rawAmount, uint8 flags, bool reverse, bool exactOutput, bool forwardedHop)
        external
    {
        int128 amount = int128(uint128(bound(rawAmount, 1, POSITION_AMOUNT / 1000)));
        address specified = reverse ? TOKEN1 : TOKEN0;
        address calculated = reverse ? TOKEN0 : TOKEN1;
        address forwardee = forwardedHop ? address(new SwapForwardee(CORE)) : address(0);
        bytes memory data = _encodeSwapRouteWithAmounts(
            address(this),
            bytes1(forwardedHop ? uint8(1) : uint8(0)),
            forwardee,
            _poolKey(),
            specified,
            calculated,
            exactOutput ? type(int128).min : int128(0),
            exactOutput ? -amount : amount
        );
        if (flags & 1 == 0) data = _withoutRecipient(data);
        if (flags & 2 != 0) {
            data = _withDeadline(data, uint32(block.timestamp));
        }

        deal(TOKEN0, address(this), POSITION_AMOUNT);
        deal(TOKEN1, address(this), POSITION_AMOUNT);
        IERC20(TOKEN0).approve(router, POSITION_AMOUNT);
        IERC20(TOKEN1).approve(router, POSITION_AMOUNT);
        (bool quoteSuccess, bytes memory quoteResult) = router.call(abi.encodeWithSelector(QUOTE_SELECTOR, data));
        assertTrue(quoteSuccess, "quote call");
        uint256 state = vm.snapshotState();
        (bool directSuccess, bytes memory directResult) = router.call(data);
        assertTrue(directSuccess, "direct call");
        assertEq(directResult, quoteResult, "direct and quote result");
        uint256 balance0 = IERC20(TOKEN0).balanceOf(address(this));
        uint256 balance1 = IERC20(TOKEN1).balanceOf(address(this));
        bytes32 poolState = PoolState.unwrap(CORE.poolState(_poolKey().toPoolId()));

        assertTrue(vm.revertToState(state), "restore state");
        forwardTarget = router;
        forwardData = data;
        CORE.lock();
        assertEq(
            abi.encode(forwardSpecifiedToken, forwardCalculatedToken, forwardSpecifiedAmount, forwardCalculatedAmount),
            quoteResult,
            "forward and quote result"
        );
        assertEq(IERC20(TOKEN0).balanceOf(address(this)), balance0, "token0 balance");
        assertEq(IERC20(TOKEN1).balanceOf(address(this)), balance1, "token1 balance");
        assertEq(PoolState.unwrap(CORE.poolState(_poolKey().toPoolId())), poolState, "pool state");
    }

    function test_DeadlineIsInclusive() external {
        bytes memory data = _withDeadline(_encodeOneHopRoute(address(this)), uint32(block.timestamp));
        deal(TOKEN0, address(this), SWAP_AMOUNT);
        IERC20(TOKEN0).approve(router, SWAP_AMOUNT);

        (bool success, bytes memory returndata) = router.call(data);
        vm.snapshotGasLastCall("yul_router", "hand_core_hop_deadline");
        assertTrue(success, "router call at the deadline");
        assertEq(_calculatedAmountFromResult(returndata) > 0, true, "calculated amount");

        vm.warp(block.timestamp + 1);
        deal(TOKEN0, address(this), SWAP_AMOUNT);
        IERC20(TOKEN0).approve(router, SWAP_AMOUNT);
        _assertRouterReverts(data, DeadlineExpired.selector);
    }

    function testFuzz_DeadlineEnforcedInEveryMode(uint32 deadline, uint32 timestamp, uint8 mode, bool recipient)
        external
    {
        vm.warp(timestamp);
        bytes memory data = _encodeOneHopRoute(address(this));
        if (!recipient) data = _withoutRecipient(data);
        data = _withDeadline(data, deadline);
        deal(TOKEN0, address(this), SWAP_AMOUNT);
        IERC20(TOKEN0).approve(router, SWAP_AMOUNT);

        (bool success, bytes memory returndata) = _callInMode(data, mode);

        if (timestamp > deadline) {
            assertFalse(success, "expired route");
            assertEq(returndata, abi.encodeWithSelector(DeadlineExpired.selector), "expiry error");
        } else {
            assertTrue(success, "live route");
        }
    }

    function testFuzz_ReservedHeaderFlagsRevert(uint8 flags, uint8 mode) external {
        bytes memory data = _encodeOneHopRoute(address(this));
        data[0] = bytes1(uint8(bound(flags, 4, 255)));

        (bool success, bytes memory returndata) = _callInMode(data, mode);

        assertFalse(success, "reserved flags");
        assertEq(returndata, abi.encodeWithSelector(InvalidRoute.selector), "reserved flags error");
    }

    function testFuzz_TruncatedDeadlineReverts(uint8 length, bool recipient) external {
        uint256 headerLength = recipient ? 78 : 58;
        bytes memory data = new bytes(headerLength + bound(length, 0, 3));
        data[0] = bytes1(recipient ? uint8(3) : uint8(2));

        (bool success, bytes memory returndata) = router.call(data);

        assertFalse(success, "truncated deadline");
        assertEq(returndata, abi.encodeWithSelector(InvalidRoute.selector), "truncated deadline error");
    }

    function testFuzz_QuoteRejectsValueBeforeLock(uint256 value) external {
        if (value == 0) value = 1;
        vm.deal(address(this), value);
        vm.mockCallRevert(CORE_ADDRESS, abi.encodeWithSelector(IFlashAccountant.lock.selector), hex"abcdef");
        bytes memory data = abi.encodeWithSelector(QUOTE_SELECTOR, _encodeOneHopRoute(address(this)));
        (bool success, bytes memory result) = router.call{value: value}(data);
        assertFalse(success, "nonzero quote value");
        assertEq(result, abi.encodeWithSelector(InvalidRoute.selector));
        assertEq(address(this).balance, value, "value returned");
        assertEq(router.balance, 0, "no stranded value");
    }

    function test_QuoteRejectsEveryTruncatedHeader() external {
        for (uint256 length = 4; length < 68; ++length) {
            bytes memory data = abi.encodeWithSelector(QUOTE_SELECTOR, bytes(""));
            // Exercise both zero and all-one prefixes of the truncated length word.
            for (uint256 pattern; pattern < 2; ++pattern) {
                for (uint256 i = 36; i < 68; ++i) {
                    data[i] = pattern == 0 ? bytes1(0) : bytes1(0xff);
                }
                assembly ("memory-safe") { mstore(data, length) }
                _assertRouterReverts(data, InvalidRoute.selector);
                assembly ("memory-safe") { mstore(data, 68) }
            }
        }
    }

    function testFuzz_QuoteRejectsMalformedAbiBeforeLock(uint256 word, uint8 mode) external {
        bytes memory route = _encodeOneHopRoute(address(this));
        bytes memory data = abi.encodeWithSelector(QUOTE_SELECTOR, route);
        mode %= 4;
        if (mode == 0) {
            uint256 available = data.length - 68;
            // Exclude lengths whose padded size is valid for this envelope.
            if (word <= available && word > available - 32) word = type(uint256).max;
            assembly ("memory-safe") { mstore(add(data, 68), word) }
        } else if (mode == 1) {
            if (word == 32) word = 0;
            assembly ("memory-safe") { mstore(add(data, 36), word) }
        } else if (mode == 2) {
            uint256 length = 4 + word % (data.length - 4);
            assembly ("memory-safe") { mstore(data, length) }
        } else {
            data = bytes.concat(data, new bytes(1 + word % 64));
        }
        vm.mockCallRevert(CORE_ADDRESS, abi.encodeWithSelector(IFlashAccountant.lock.selector), hex"abcdef");
        _assertRouterReverts(data, InvalidRoute.selector);
    }

    function testRevert_QuoteBubblesRouteErrors() external {
        bytes memory data = _encodeSwapRouteWithAmounts(
            address(this),
            bytes1(uint8(0)),
            address(0),
            _poolKey(),
            TOKEN0,
            TOKEN1,
            int128(POSITION_AMOUNT),
            int128(SWAP_AMOUNT)
        );

        (bool success, bytes memory returndata) = router.call(abi.encodeWithSelector(QUOTE_SELECTOR, data));

        assertFalse(success, "quote call");
        assertEq(_selector(returndata), SlippageCheckFailed.selector, "revert selector");
    }

    function testRevert_QuoteBubblesSpoofedQuoteResultInsteadOfReturningIt() external {
        QuoteResultSpoofer spoofer = new QuoteResultSpoofer();
        bytes memory data = _encodeSwapRoute(address(this), bytes1(uint8(1)), address(spoofer), _poolKey());
        bytes memory spoofedResult = abi.encodeWithSelector(
            QUOTE_RESULT_SELECTOR,
            0xaAaAaAaaAaAaAaaAaAAAAAAAAaaaAaAaAaaAaaAa,
            0xbBbBBBBbbBBBbbbBbbBbbbbBBbBbbbbBbBbbBBbB,
            int256(123),
            int256(456)
        );

        (bool success, bytes memory returndata) = router.call(abi.encodeWithSelector(QUOTE_SELECTOR, data));

        assertFalse(success, "quote call");
        assertEq(returndata, spoofedResult, "downstream revert data");
    }

    function testRevert_QuoteBubblesCalleeSuppliedFailureMarkerWithoutUnwrappingItTwice() external {
        QuoteFailureMarkerSpoofer spoofer = new QuoteFailureMarkerSpoofer();
        bytes memory data = _encodeSwapRoute(address(this), bytes1(uint8(1)), address(spoofer), _poolKey());
        bytes memory spoofedResult = abi.encodeWithSelector(
            QUOTE_RESULT_SELECTOR,
            0xaAaAaAaaAaAaAaaAaAAAAAAAAaaaAaAaAaaAaaAa,
            0xbBbBBBBbbBBBbbbBbbBbbbbBBbBbbbbBbBbbBBbB,
            int256(123),
            int256(456)
        );
        bytes memory downstreamRevert = bytes.concat(QUOTE_FAILURE_MARKER, spoofedResult);

        (bool success, bytes memory returndata) = router.call(abi.encodeWithSelector(QUOTE_SELECTOR, data));

        assertFalse(success, "quote call");
        assertEq(returndata, downstreamRevert, "downstream revert data");
    }

    function testRevert_DelegateCall() external {
        DelegateCaller caller = new DelegateCaller();

        vm.expectRevert(DelegateCall.selector);
        caller.delegate(router, _encodeOneHopRoute(address(this)));
    }

    function test_ForwardedRouteReturnsAmountsToOriginalLocker() external {
        forwardTarget = router;
        forwardData = _encodeOneHopRoute(makeAddr("ignored recipient"));

        deal(TOKEN0, address(this), SWAP_AMOUNT);
        uint256 token0Before = IERC20(TOKEN0).balanceOf(address(this));
        uint256 token1Before = IERC20(TOKEN1).balanceOf(address(this));

        CORE.lock();

        assertEq(forwardSpecifiedToken, TOKEN0, "specified token");
        assertEq(forwardCalculatedToken, TOKEN1, "calculated token");
        assertEq(forwardSpecifiedAmount, int256(uint256(SWAP_AMOUNT)), "specified amount");
        assertGt(forwardCalculatedAmount, int256(0), "calculated amount");
        assertEq(token0Before - IERC20(TOKEN0).balanceOf(address(this)), SWAP_AMOUNT, "token0 spent");
        assertEq(
            IERC20(TOKEN1).balanceOf(address(this)) - token1Before, uint256(forwardCalculatedAmount), "token1 received"
        );
        assertEq(IERC20(TOKEN0).allowance(address(this), router), 0, "router allowance");
    }

    function test_ForwardedPartialRouteMovesEmptyPoolToLimitWithoutDebt() external {
        PoolKey memory key = _poolKey(TOKEN0, TOKEN2);
        positions.maybeInitializePool(key, 0);
        SqrtRatio targetSqrtRatio = tickToSqrtRatio(-100);

        forwardTarget = router;
        forwardData = _encodeSwapRouteWithParameters(
            makeAddr("ignored recipient"),
            bytes1(uint8(0)),
            address(0),
            key,
            TOKEN0,
            TOKEN2,
            int128(0),
            int128(SWAP_AMOUNT),
            targetSqrtRatio,
            true
        );

        uint256 token0Before = IERC20(TOKEN0).balanceOf(address(this));
        uint256 token2Before = IERC20(TOKEN2).balanceOf(address(this));

        CORE.lock();

        assertEq(forwardSpecifiedToken, TOKEN0, "specified token");
        assertEq(forwardCalculatedToken, TOKEN2, "calculated token");
        assertEq(forwardSpecifiedAmount, 0, "specified amount");
        assertEq(forwardCalculatedAmount, 0, "calculated amount");
        assertEq(IERC20(TOKEN0).balanceOf(address(this)), token0Before, "token0 balance");
        assertEq(IERC20(TOKEN2).balanceOf(address(this)), token2Before, "token2 balance");

        (SqrtRatio sqrtRatio,, uint128 liquidity) = CORE.poolState(key.toPoolId()).parse();
        assertEq(SqrtRatio.unwrap(sqrtRatio), SqrtRatio.unwrap(targetSqrtRatio), "sqrt ratio");
        assertEq(liquidity, 0, "liquidity");
    }

    function test_ForwardedPartialRouteMovesEmptyVe33PoolToLimitWithoutDebt() external {
        PoolKey memory key = _ve33PoolKey();
        positions.maybeInitializePool(key, 0);
        SqrtRatio targetSqrtRatio = tickToSqrtRatio(-100);

        forwardTarget = router;
        forwardData = _encodeSwapRouteWithParameters(
            makeAddr("ignored recipient"),
            bytes1(uint8(1)),
            VE33,
            key,
            TOKEN0,
            TOKEN1,
            int128(0),
            int128(SWAP_AMOUNT),
            targetSqrtRatio,
            true
        );

        CORE.lock();

        assertEq(forwardSpecifiedAmount, 0, "specified amount");
        assertEq(forwardCalculatedAmount, 0, "calculated amount");
        (SqrtRatio sqrtRatio,, uint128 liquidity) = CORE.poolState(key.toPoolId()).parse();
        assertEq(SqrtRatio.unwrap(sqrtRatio), SqrtRatio.unwrap(targetSqrtRatio), "sqrt ratio");
        assertEq(liquidity, 0, "liquidity");
    }

    function test_ForwardedPartialRouteMovesEmptyMEVCapturePoolToLimitWithoutDebt() external {
        PoolKey memory key = _mevCapturePoolKey();
        positions.maybeInitializePool(key, 0);
        SqrtRatio targetSqrtRatio = tickToSqrtRatio(-100);

        forwardTarget = router;
        forwardData = _encodeSwapRouteWithParameters(
            makeAddr("ignored recipient"),
            bytes1(uint8(1)),
            address(mevCapture),
            key,
            TOKEN0,
            TOKEN1,
            int128(0),
            int128(SWAP_AMOUNT),
            targetSqrtRatio,
            true
        );

        CORE.lock();

        assertEq(forwardSpecifiedAmount, 0, "specified amount");
        assertEq(forwardCalculatedAmount, 0, "calculated amount");
        (SqrtRatio sqrtRatio,, uint128 liquidity) = CORE.poolState(key.toPoolId()).parse();
        assertEq(SqrtRatio.unwrap(sqrtRatio), SqrtRatio.unwrap(targetSqrtRatio), "sqrt ratio");
        assertEq(liquidity, 0, "liquidity");
    }

    function test_ForwardedPartialRouteReportsActualAmountsAtPriceLimit() external {
        PoolKey memory key = _poolKey();
        SqrtRatio targetSqrtRatio = tickToSqrtRatio(-1);

        forwardTarget = router;
        forwardData = _encodeSwapRouteWithParameters(
            makeAddr("ignored recipient"),
            bytes1(uint8(0)),
            address(0),
            key,
            TOKEN0,
            TOKEN1,
            int128(0),
            int128(SWAP_AMOUNT),
            targetSqrtRatio,
            true
        );

        deal(TOKEN0, address(this), SWAP_AMOUNT);
        uint256 token0Before = IERC20(TOKEN0).balanceOf(address(this));
        uint256 token1Before = IERC20(TOKEN1).balanceOf(address(this));

        CORE.lock();
        vm.snapshotGasLastCall("yul_router_partial", "input");

        assertGt(forwardSpecifiedAmount, 0, "specified amount");
        assertLt(forwardSpecifiedAmount, int256(uint256(SWAP_AMOUNT)), "specified amount below maximum");
        assertGt(forwardCalculatedAmount, 0, "calculated amount");
        assertEq(
            token0Before - IERC20(TOKEN0).balanceOf(address(this)), uint256(forwardSpecifiedAmount), "token0 spent"
        );
        assertEq(
            IERC20(TOKEN1).balanceOf(address(this)) - token1Before, uint256(forwardCalculatedAmount), "token1 received"
        );

        (SqrtRatio sqrtRatio,,) = CORE.poolState(key.toPoolId()).parse();
        assertEq(SqrtRatio.unwrap(sqrtRatio), SqrtRatio.unwrap(targetSqrtRatio), "sqrt ratio");
    }

    function testRevert_EmptyPoolSwapDisallowsPartialByDefault() external {
        PoolKey memory key = _poolKey(TOKEN0, TOKEN2);
        positions.maybeInitializePool(key, 0);

        bytes memory data = _encodeSwapRouteWithParameters(
            address(this),
            bytes1(uint8(0)),
            address(0),
            key,
            TOKEN0,
            TOKEN2,
            int128(0),
            int128(SWAP_AMOUNT),
            tickToSqrtRatio(-100),
            false
        );

        _assertRouterReverts(data, PartialSwapsDisallowed.selector);
    }

    function test_ForwardedExactOutputPartialRouteReportsActualAmountsAtPriceLimit() external {
        PoolKey memory key = _poolKey();
        SqrtRatio targetSqrtRatio = tickToSqrtRatio(1);

        forwardTarget = router;
        forwardData = _encodeSwapRouteWithParameters(
            makeAddr("ignored recipient"),
            bytes1(uint8(0)),
            address(0),
            key,
            TOKEN0,
            TOKEN1,
            -int128(POSITION_AMOUNT),
            type(int128).min,
            targetSqrtRatio,
            true
        );

        deal(TOKEN1, address(this), POSITION_AMOUNT);
        uint256 token0Before = IERC20(TOKEN0).balanceOf(address(this));
        uint256 token1Before = IERC20(TOKEN1).balanceOf(address(this));

        CORE.lock();
        vm.snapshotGasLastCall("yul_router_partial", "output");

        assertLt(forwardSpecifiedAmount, 0, "specified amount");
        assertGt(forwardSpecifiedAmount, int256(type(int128).min), "specified amount above requested minimum");
        assertLt(forwardCalculatedAmount, 0, "calculated amount");
        assertEq(
            IERC20(TOKEN0).balanceOf(address(this)) - token0Before, uint256(-forwardSpecifiedAmount), "token0 received"
        );
        assertEq(
            token1Before - IERC20(TOKEN1).balanceOf(address(this)), uint256(-forwardCalculatedAmount), "token1 spent"
        );

        (SqrtRatio sqrtRatio,,) = CORE.poolState(key.toPoolId()).parse();
        assertEq(SqrtRatio.unwrap(sqrtRatio), SqrtRatio.unwrap(targetSqrtRatio), "sqrt ratio");
    }

    function testRevert_PartialSwapMustBeSingleHop() external {
        PoolKey memory key12 = _poolKey(TOKEN1, TOKEN2);
        _initializeAndSeed(key12);
        bytes memory data = bytes.concat(
            bytes1(uint8(1)), // has recipient
            bytes1(uint8(0)), // one multi-hop
            bytes20(TOKEN0),
            bytes20(TOKEN2),
            bytes16(uint128(0)),
            bytes20(address(this)),
            bytes16(SWAP_AMOUNT),
            bytes1(uint8(1)), // two hops
            _encodeSwapHop(bytes1(uint8(0)), address(0), _poolKey(), SqrtRatio.wrap(0), true),
            _encodeSwapHop(bytes1(uint8(0)), address(0), key12)
        );

        _assertRouterReverts(data, InvalidRoute.selector);
    }

    function testRevert_PartialSwapCannotSpendMoreThanSpecified() external {
        DebtForwardee forwardee = new DebtForwardee(CORE, TOKEN2, SWAP_AMOUNT * 2, 1);
        bytes memory data = _encodeSwapRouteWithParameters(
            address(this),
            bytes1(uint8(1)),
            address(forwardee),
            _poolKey(),
            TOKEN0,
            TOKEN1,
            int128(0),
            int128(SWAP_AMOUNT),
            SqrtRatio.wrap(0),
            true
        );
        deal(TOKEN2, CORE_ADDRESS, 1);

        _assertRouterReverts(data, PartialSwapsDisallowed.selector);
    }

    function testRevert_PartialExactOutputCannotReceiveMoreThanSpecified() external {
        DebtForwardee forwardee = new DebtForwardee(CORE, TOKEN2, 1, SWAP_AMOUNT * 2);
        bytes memory data = _encodeSwapRouteWithParameters(
            address(this),
            bytes1(uint8(1)),
            address(forwardee),
            _poolKey(),
            TOKEN1,
            TOKEN0,
            -int128(POSITION_AMOUNT),
            -int128(SWAP_AMOUNT),
            SqrtRatio.wrap(0),
            true
        );
        deal(TOKEN2, CORE_ADDRESS, 1);

        _assertRouterReverts(data, PartialSwapsDisallowed.selector);
    }

    function test_ForwardedExactOutRouteReturnsSignedAmounts() external {
        forwardTarget = router;
        forwardData = _encodeSwapRouteWithAmounts(
            makeAddr("ignored recipient"),
            bytes1(uint8(0)),
            address(0),
            _poolKey(),
            TOKEN0,
            TOKEN1,
            -int128(POSITION_AMOUNT),
            -int128(SWAP_AMOUNT)
        );

        deal(TOKEN1, address(this), POSITION_AMOUNT);
        uint256 token0Before = IERC20(TOKEN0).balanceOf(address(this));
        uint256 token1Before = IERC20(TOKEN1).balanceOf(address(this));

        CORE.lock();

        assertEq(forwardSpecifiedToken, TOKEN0, "specified token");
        assertEq(forwardCalculatedToken, TOKEN1, "calculated token");
        assertEq(forwardSpecifiedAmount, -int256(uint256(SWAP_AMOUNT)), "specified amount");
        assertLt(forwardCalculatedAmount, int256(0), "calculated amount");
        assertEq(IERC20(TOKEN0).balanceOf(address(this)) - token0Before, SWAP_AMOUNT, "token0 received");
        assertEq(
            token1Before - IERC20(TOKEN1).balanceOf(address(this)), uint256(-forwardCalculatedAmount), "token1 spent"
        );
    }

    function test_ForwardedRouteCanUseNestedVe33Forward() external {
        PoolKey memory key = _ve33PoolKey();
        _initializeAndSeed(key);
        forwardTarget = router;
        forwardData = _encodeVe33Route(makeAddr("ignored recipient"));

        deal(TOKEN0, address(this), SWAP_AMOUNT);
        uint256 token0Before = IERC20(TOKEN0).balanceOf(address(this));
        uint256 token1Before = IERC20(TOKEN1).balanceOf(address(this));

        CORE.lock();

        assertEq(forwardSpecifiedToken, TOKEN0, "specified token");
        assertEq(forwardCalculatedToken, TOKEN1, "calculated token");
        assertEq(forwardSpecifiedAmount, int256(uint256(SWAP_AMOUNT)), "specified amount");
        assertGt(forwardCalculatedAmount, int256(0), "calculated amount");
        assertEq(token0Before - IERC20(TOKEN0).balanceOf(address(this)), SWAP_AMOUNT, "token0 spent");
        assertEq(
            IERC20(TOKEN1).balanceOf(address(this)) - token1Before, uint256(forwardCalculatedAmount), "token1 received"
        );
    }

    function testRevert_NoClaimIntegrationFeesSurface() external {
        bytes memory data = abi.encodeWithSignature("claimIntegrationFees(address[])", new address[](0));

        vm.expectRevert();
        router.call(data);
    }

    function testRevert_AdversarialCalldataCannotUseFakePayer() external {
        address victim = makeAddr("victim");
        address attacker = makeAddr("attacker");
        bytes memory data =
            bytes.concat(_encodeOneHopRoute(attacker), bytes32(uint256(uint160(victim))), bytes32(uint256(0)));

        deal(TOKEN0, victim, SWAP_AMOUNT);
        vm.prank(victim);
        IERC20(TOKEN0).approve(router, SWAP_AMOUNT);

        uint256 victimBalanceBefore = IERC20(TOKEN0).balanceOf(victim);
        uint256 victimAllowanceBefore = IERC20(TOKEN0).allowance(victim, router);

        vm.prank(attacker);
        _assertRouterReverts(data, InvalidRoute.selector);

        assertEq(IERC20(TOKEN0).balanceOf(victim), victimBalanceBefore, "victim balance");
        assertEq(IERC20(TOKEN0).allowance(victim, router), victimAllowanceBefore, "victim allowance");
    }

    function testRevert_ExactInSlippageDoesNotSpendAllowance() external {
        bytes memory data = _encodeSwapRouteWithAmounts(
            address(this),
            bytes1(uint8(0)),
            address(0),
            _poolKey(),
            TOKEN0,
            TOKEN1,
            int128(POSITION_AMOUNT),
            int128(SWAP_AMOUNT)
        );

        deal(TOKEN0, address(this), SWAP_AMOUNT);
        IERC20(TOKEN0).approve(router, SWAP_AMOUNT);

        uint256 allowanceBefore = IERC20(TOKEN0).allowance(address(this), router);

        _assertRouterReverts(data, SlippageCheckFailed.selector);

        assertEq(IERC20(TOKEN0).allowance(address(this), router), allowanceBefore, "caller allowance");
    }

    function testRevert_ExactOutSlippageDoesNotSpendAllowance() external {
        bytes memory data = _encodeSwapRouteWithAmounts(
            address(this), bytes1(uint8(0)), address(0), _poolKey(), TOKEN0, TOKEN1, -int128(1), -int128(SWAP_AMOUNT)
        );

        deal(TOKEN1, address(this), POSITION_AMOUNT);
        IERC20(TOKEN1).approve(router, POSITION_AMOUNT);

        uint256 allowanceBefore = IERC20(TOKEN1).allowance(address(this), router);

        _assertRouterReverts(data, SlippageCheckFailed.selector);

        assertEq(IERC20(TOKEN1).allowance(address(this), router), allowanceBefore, "caller allowance");
    }

    function testRevert_ArbitraryForwardeeCannotLeaveThirdTokenDebt() external {
        DebtForwardee forwardee = new DebtForwardee(CORE, TOKEN2, SWAP_AMOUNT, 1);
        bytes memory data = _encodeSwapRouteWithAmounts(
            address(this),
            bytes1(uint8(1)),
            address(forwardee),
            _poolKey(),
            TOKEN0,
            TOKEN1,
            int128(0),
            int128(SWAP_AMOUNT)
        );

        deal(TOKEN0, address(this), SWAP_AMOUNT);
        deal(TOKEN2, CORE_ADDRESS, 1);
        IERC20(TOKEN0).approve(router, SWAP_AMOUNT);

        _assertRouterReverts(data, IFlashAccountant.DebtsNotZeroed.selector);
    }

    function testFuzz_ExactInCannotSpendMoreThanSpecifiedAmount(
        address recipient,
        uint128 rawAmountIn,
        uint128 rawApprovalHeadroom
    ) external {
        address payer = makeAddr("fuzz payer");
        uint128 amountIn = uint128(bound(rawAmountIn, 1, POSITION_AMOUNT / 1000));
        uint128 approvalHeadroom = uint128(bound(rawApprovalHeadroom, 0, POSITION_AMOUNT / 1000));
        uint256 allowance = uint256(amountIn) + approvalHeadroom;
        bytes memory data = _encodeSwapRouteWithAmounts(
            recipient, bytes1(uint8(0)), address(0), _poolKey(), TOKEN0, TOKEN1, int128(0), int128(amountIn)
        );

        deal(TOKEN0, payer, allowance);
        vm.prank(payer);
        IERC20(TOKEN0).approve(router, allowance);

        uint256 balanceBefore = IERC20(TOKEN0).balanceOf(payer);
        uint256 allowanceBefore = IERC20(TOKEN0).allowance(payer, router);

        vm.prank(payer);
        (bool success,) = router.call(data);

        assertTrue(success, "router call");
        assertEq(balanceBefore - IERC20(TOKEN0).balanceOf(payer), amountIn, "payer spent");
        assertEq(allowanceBefore - IERC20(TOKEN0).allowance(payer, router), amountIn, "allowance spent");
    }

    function testFuzz_RecipientApprovalIsNeverUsedAsPayer(address recipient, uint128 rawAmountIn) external {
        address payer = makeAddr("fuzz payer");
        vm.assume(recipient != payer);
        vm.assume(recipient != CORE_ADDRESS);

        uint128 amountIn = uint128(bound(rawAmountIn, 1, POSITION_AMOUNT / 1000));
        bytes memory data = _encodeSwapRouteWithAmounts(
            recipient, bytes1(uint8(0)), address(0), _poolKey(), TOKEN0, TOKEN1, int128(0), int128(amountIn)
        );

        deal(TOKEN0, payer, amountIn);
        deal(TOKEN0, recipient, amountIn * 2);

        vm.prank(payer);
        IERC20(TOKEN0).approve(router, amountIn);

        vm.prank(recipient);
        IERC20(TOKEN0).approve(router, amountIn * 2);

        uint256 recipientBalanceBefore = IERC20(TOKEN0).balanceOf(recipient);
        uint256 recipientAllowanceBefore = IERC20(TOKEN0).allowance(recipient, router);
        uint256 payerBalanceBefore = IERC20(TOKEN0).balanceOf(payer);

        vm.prank(payer);
        (bool success,) = router.call(data);

        assertTrue(success, "router call");
        assertEq(payerBalanceBefore - IERC20(TOKEN0).balanceOf(payer), amountIn, "payer spent");
        assertEq(IERC20(TOKEN0).balanceOf(recipient), recipientBalanceBefore, "recipient balance");
        assertEq(IERC20(TOKEN0).allowance(recipient, router), recipientAllowanceBefore, "recipient allowance");
    }

    function testFuzz_ExactOutCannotSpendMoreThanInputThreshold(
        address recipient,
        uint128 rawAmountOut,
        uint128 rawMaxInput
    ) external {
        address payer = makeAddr("fuzz payer");
        uint128 amountOut = uint128(bound(rawAmountOut, 1, POSITION_AMOUNT / 1000));
        uint128 maxInput = uint128(bound(rawMaxInput, 1, POSITION_AMOUNT / 1000));
        bytes memory data = _encodeSwapRouteWithAmounts(
            recipient, bytes1(uint8(0)), address(0), _poolKey(), TOKEN0, TOKEN1, -int128(maxInput), -int128(amountOut)
        );

        deal(TOKEN1, payer, maxInput);
        vm.prank(payer);
        IERC20(TOKEN1).approve(router, maxInput);

        uint256 balanceBefore = IERC20(TOKEN1).balanceOf(payer);
        uint256 allowanceBefore = IERC20(TOKEN1).allowance(payer, router);

        vm.prank(payer);
        (bool success, bytes memory returndata) = router.call(data);

        if (success) {
            int256 calculatedAmount = _calculatedAmountFromResult(returndata);
            uint256 spent = balanceBefore - IERC20(TOKEN1).balanceOf(payer);

            assertLt(calculatedAmount, int256(0), "calculated amount");
            assertEq(spent, uint256(-calculatedAmount), "payer spent");
            assertLe(spent, maxInput, "max input");
            assertEq(allowanceBefore - IERC20(TOKEN1).allowance(payer, router), spent, "allowance spent");
        } else {
            assertEq(IERC20(TOKEN1).balanceOf(payer), balanceBefore, "payer balance");
            assertEq(IERC20(TOKEN1).allowance(payer, router), allowanceBefore, "payer allowance");
        }
    }

    function testFuzz_NativeSettlement(uint128 rawAmount, uint128 rawExcess, bool specifiedNative, bool exactOutput)
        external
    {
        _checkNativeSettlement(rawAmount, rawExcess, specifiedNative, exactOutput, "");
    }

    function test_NativeInputWithRefund() external {
        _checkNativeSettlement(SWAP_AMOUNT, SWAP_AMOUNT, true, false, "input_refund");
    }

    function test_NativeOutput() external {
        _checkNativeSettlement(SWAP_AMOUNT, 0, false, false, "output");
    }

    function _checkNativeSettlement(
        uint128 rawAmount,
        uint128 rawExcess,
        bool specifiedNative,
        bool exactOutput,
        string memory gasCase
    ) private {
        PoolKey memory key = _poolKey(address(0), TOKEN1);
        _initializeAndSeed(key);
        address payer = makeAddr("native payer");
        address recipient = makeAddr("native recipient");
        int128 amount = int128(uint128(bound(rawAmount, 1, SWAP_AMOUNT)));
        uint256 excess = bound(rawExcess, 0, SWAP_AMOUNT);
        bool nativeInput = specifiedNative != exactOutput;
        bytes memory data = _encodeSwapRouteWithAmounts(
            recipient,
            bytes1(0),
            address(0),
            key,
            specifiedNative ? address(0) : TOKEN1,
            specifiedNative ? TOKEN1 : address(0),
            exactOutput ? type(int128).min : int128(0),
            exactOutput ? -amount : amount
        );
        vm.prank(payer);
        (bool quoted, bytes memory quoteResult) = router.call(abi.encodeWithSelector(QUOTE_SELECTOR, data));
        assertTrue(quoted, "native quote");
        (,, int256 specifiedAmount, int256 calculatedAmount) = _decodeRouteResult(quoteResult);
        uint256 spent = uint256(exactOutput ? -calculatedAmount : specifiedAmount);
        uint256 received = uint256(exactOutput ? -specifiedAmount : calculatedAmount);
        uint256 value = (nativeInput ? spent : 0) + excess;
        vm.deal(payer, value);
        deal(TOKEN1, payer, POSITION_AMOUNT);
        vm.prank(payer);
        IERC20(TOKEN1).approve(router, POSITION_AMOUNT);
        uint256 coreNativeBefore = CORE_ADDRESS.balance;
        vm.prank(payer);
        (bool success, bytes memory result) = router.call{value: value}(data);
        if (bytes(gasCase).length != 0) vm.snapshotGasLastCall("yul_router_native", gasCase);
        assertTrue(success, "native swap");
        assertEq(result, quoteResult, "native quote matches swap");
        assertEq(payer.balance, excess, "refund goes to payer");
        assertEq(recipient.balance, nativeInput ? 0 : received, "native output goes to recipient");
        assertEq(IERC20(TOKEN1).balanceOf(payer), POSITION_AMOUNT - (nativeInput ? 0 : spent), "token input");
        assertEq(IERC20(TOKEN1).balanceOf(recipient), nativeInput ? received : 0, "token output");
        assertEq(
            CORE_ADDRESS.balance,
            nativeInput ? coreNativeBefore + spent : coreNativeBefore - received,
            "core native balance"
        );
        assertEq(router.balance, 0, "no stranded native");
    }

    function testRevert_InsufficientNativePayment() external {
        PoolKey memory key = _poolKey(address(0), TOKEN1);
        _initializeAndSeed(key);
        bytes memory data = _encodeSwapRouteWithAmounts(
            address(this), bytes1(0), address(0), key, address(0), TOKEN1, 0, int128(SWAP_AMOUNT)
        );
        bytes32 state = PoolState.unwrap(CORE.poolState(key.toPoolId()));
        vm.deal(address(this), SWAP_AMOUNT);
        (bool success, bytes memory result) = router.call{value: SWAP_AMOUNT - 1}(data);
        assertFalse(success, "insufficient native");
        assertEq(result, abi.encodeWithSelector(InvalidRoute.selector));
        assertEq(PoolState.unwrap(CORE.poolState(key.toPoolId())), state, "pool unchanged");
        assertEq(router.balance, 0, "no stranded native");
    }

    function testRevert_NativeRefundFailureRollsBackSwap() external {
        address payer = address(new RejectNative());
        bytes memory data = _encodeOneHopRoute(address(this));
        deal(TOKEN0, payer, SWAP_AMOUNT);
        vm.deal(payer, 1);
        vm.prank(payer);
        IERC20(TOKEN0).approve(router, SWAP_AMOUNT);
        bytes32 state = PoolState.unwrap(CORE.poolState(_poolKey().toPoolId()));
        vm.prank(payer);
        (bool success, bytes memory result) = router.call{value: 1}(data);
        assertFalse(success, "refund rejected");
        assertEq(result, abi.encodeWithSelector(bytes4(keccak256("NativeTransferFailed()"))));
        assertEq(IERC20(TOKEN0).balanceOf(payer), SWAP_AMOUNT, "payment rolled back");
        assertEq(IERC20(TOKEN0).allowance(payer, router), SWAP_AMOUNT, "allowance rolled back");
        assertEq(PoolState.unwrap(CORE.poolState(_poolKey().toPoolId())), state, "pool unchanged");
        assertEq(payer.balance, 1, "value rolled back");
    }

    function testRevert_NativeRecipientFailureRollsBackSwap() external {
        PoolKey memory key = _poolKey(address(0), TOKEN1);
        _initializeAndSeed(key);
        bytes memory data = _encodeSwapRouteWithAmounts(
            address(new RejectNative()), bytes1(0), address(0), key, TOKEN1, address(0), 0, int128(SWAP_AMOUNT)
        );
        deal(TOKEN1, address(this), SWAP_AMOUNT);
        IERC20(TOKEN1).approve(router, SWAP_AMOUNT);
        bytes32 state = PoolState.unwrap(CORE.poolState(key.toPoolId()));
        uint256 nativeBefore = CORE_ADDRESS.balance;
        (bool success, bytes memory result) = router.call(data);
        assertFalse(success, "recipient rejected native");
        assertEq(result, abi.encodeWithSelector(bytes4(keccak256("ETHTransferFailed()"))));
        assertEq(IERC20(TOKEN1).balanceOf(address(this)), SWAP_AMOUNT, "payment rolled back");
        assertEq(IERC20(TOKEN1).allowance(address(this), router), SWAP_AMOUNT, "allowance rolled back");
        assertEq(PoolState.unwrap(CORE.poolState(key.toPoolId())), state, "pool unchanged");
        assertEq(CORE_ADDRESS.balance, nativeBefore, "core native unchanged");
    }

    function test_NativeRefundCanReenterRouter() external {
        bytes memory data = _encodeOneHopRoute(address(this));
        ReenterOnRefund payer = new ReenterOnRefund(router, data);
        deal(TOKEN0, address(payer), 2 * SWAP_AMOUNT);
        vm.deal(address(payer), 1);
        vm.prank(address(payer));
        IERC20(TOKEN0).approve(router, 2 * SWAP_AMOUNT);
        uint256 balanceBefore = IERC20(TOKEN1).balanceOf(address(this));
        vm.prank(address(payer));
        (bool success, bytes memory result) = router.call{value: 1}(data);
        assertTrue(success, "outer swap");
        assertTrue(payer.entered(), "refund reentered");
        assertEq(IERC20(TOKEN0).balanceOf(address(payer)), 0, "both inputs spent");
        assertEq(IERC20(TOKEN0).allowance(address(payer), router), 0, "both allowances spent");
        assertEq(
            IERC20(TOKEN1).balanceOf(address(this)) - balanceBefore,
            uint256(_calculatedAmountFromResult(result) + _calculatedAmountFromResult(payer.result())),
            "both outputs received"
        );
        assertEq(address(payer).balance, 1, "refund retained");
        assertEq(router.balance, 0, "no stranded native");
    }

    function testFuzz_TransferFromReturnData(bytes memory data, bool fail, uint8 mode) external {
        mode %= 4;
        if (mode == 0) data = bytes("");
        else if (mode == 1) data = bytes.concat(abi.encode(uint256(1)), data);
        else if (mode == 2) data = bytes.concat(abi.encode(uint256(0)), data);
        _checkTransferFromReturnData(data, fail, "");
    }

    function test_TransferFromEmptyReturn() external {
        _checkTransferFromReturnData(bytes(""), false, "empty");
    }

    function test_TransferFromShortReturnBufferCompatibility() external {
        deployCodeTo("YulRouter.t.sol:ReturnDataToken", TOKEN0);
        // This payer leaves a 1 in the low byte of the first transferFrom calldata word.
        address payer = address(0x100000000);
        uint256 state = vm.snapshotState();
        for (uint256 length = 1; length < 32; ++length) {
            bytes memory response = new bytes(length);
            ReturnDataToken(TOKEN0).configure(response, false);
            deal(TOKEN0, payer, SWAP_AMOUNT);
            vm.prank(payer);
            IERC20(TOKEN0).approve(router, SWAP_AMOUNT);
            bytes memory overlaid =
                abi.encodeWithSelector(IERC20.transferFrom.selector, payer, CORE_ADDRESS, SWAP_AMOUNT);
            for (uint256 i; i < length; ++i) {
                overlaid[i] = response[i];
            }
            uint256 firstWord;
            assembly ("memory-safe") { firstWord := mload(add(overlaid, 32)) }
            vm.prank(payer);
            (bool success, bytes memory result) = router.call(_encodeOneHopRoute(address(this)));
            assertEq(success, firstWord == 1, "short return preserves buffer overlay");
            if (!success) assertEq(result, response, "revert bytes");
            assertEq(IERC20(TOKEN0).balanceOf(payer), success ? 0 : SWAP_AMOUNT, "payer balance");
            assertEq(IERC20(TOKEN0).allowance(payer, router), success ? 0 : SWAP_AMOUNT, "payer allowance");
            assertTrue(vm.revertToState(state));
        }
    }

    function test_TransferFromTrueReturn() external {
        _checkTransferFromReturnData(abi.encode(uint256(1)), false, "true");
    }

    function _checkTransferFromReturnData(bytes memory data, bool fail, string memory gasCase) private {
        deployCodeTo("YulRouter.t.sol:ReturnDataToken", TOKEN0);
        ReturnDataToken(TOKEN0).configure(data, fail);
        deal(TOKEN0, address(this), SWAP_AMOUNT);
        IERC20(TOKEN0).approve(router, SWAP_AMOUNT);
        uint256 token1Before = IERC20(TOKEN1).balanceOf(address(this));
        bytes32 state = PoolState.unwrap(CORE.poolState(_poolKey().toPoolId()));
        (bool success, bytes memory result) = router.call(_encodeOneHopRoute(address(this)));
        if (bytes(gasCase).length != 0) vm.snapshotGasLastCall("yul_router_token", gasCase);
        bool accepted = !fail && (data.length == 0 || (data.length >= 32 && abi.decode(data, (uint256)) == 1));
        assertEq(success, accepted, "token response handling");
        if (accepted) {
            assertEq(IERC20(TOKEN0).balanceOf(address(this)), 0, "payment spent");
            assertGt(IERC20(TOKEN1).balanceOf(address(this)), token1Before, "output received");
        } else {
            assertEq(
                result,
                data.length == 0 ? abi.encodeWithSelector(bytes4(keccak256("TransferFromFailed()"))) : data,
                "revert bytes"
            );
            assertEq(IERC20(TOKEN0).balanceOf(address(this)), SWAP_AMOUNT, "payment rolled back");
            assertEq(IERC20(TOKEN0).allowance(address(this), router), SWAP_AMOUNT, "allowance rolled back");
            assertEq(IERC20(TOKEN1).balanceOf(address(this)), token1Before, "output rolled back");
            assertEq(PoolState.unwrap(CORE.poolState(_poolKey().toPoolId())), state, "pool unchanged");
        }
    }

    function testFuzz_SwapParameterEncoding(
        int128 amount,
        uint96 limit,
        uint32 control,
        bool reverse,
        uint8 mode,
        bytes memory signature
    ) external {
        mode %= 3;
        bool allowPartial = mode != 2 && control >> 31 != 0;
        PoolKey memory key = _poolKey();
        bytes memory hop =
            abi.encodePacked(bytes20(key.token0), bytes20(key.token1), PoolConfig.unwrap(key.config), limit, control);
        if (mode == 2) {
            hop = bytes.concat(
                bytes1(uint8(4)),
                bytes20(VE33),
                hop,
                bytes32(0),
                bytes32(0),
                bytes4(uint32(signature.length)),
                signature
            );
        } else {
            hop = mode == 1 ? bytes.concat(bytes1(uint8(1)), bytes20(VE33), hop) : bytes.concat(bytes1(0), hop);
        }
        bytes memory data = abi.encodePacked(
            bytes1(0),
            bytes1(0),
            bytes20(reverse ? TOKEN1 : TOKEN0),
            bytes20(reverse ? TOKEN0 : TOKEN1),
            bytes16(_encodeInt128(amount < 0 ? type(int128).min : int128(0))),
            bytes16(_encodeInt128(amount)),
            bytes1(0),
            hop
        );
        if (allowPartial && amount == 0) {
            _assertRouterReverts(abi.encodeWithSelector(QUOTE_SELECTOR, data), InvalidRoute.selector);
            return;
        }
        SwapParameters params = createSwapParameters(SqrtRatio.wrap(limit), amount, reverse, control);
        params = params.withDefaultSqrtRatioLimit();
        bytes memory expected = mode == 1
            ? abi.encodeWithSelector(IFlashAccountant.forward.selector, VE33, key, params)
            : abi.encodeWithSelector(ICore.swap_6269342730.selector, key, params);
        if (mode == 2) {
            expected = bytes.concat(
                IFlashAccountant.forward.selector,
                abi.encode(VE33),
                abi.encode(key, params, SignedSwapMeta.wrap(0), PoolBalanceUpdate.wrap(0), signature)
            );
        }
        bytes32 update =
            reverse ? bytes32(uint256(_encodeInt128(amount))) : bytes32(uint256(_encodeInt128(amount)) << 128);
        vm.mockCall(CORE_ADDRESS, expected, abi.encode(update));
        vm.expectCall(CORE_ADDRESS, expected);
        (bool success, bytes memory result) = router.call(abi.encodeWithSelector(QUOTE_SELECTOR, data));
        assertTrue(success, "encoded swap");
        assertEq(result, abi.encode(reverse ? TOKEN1 : TOKEN0, reverse ? TOKEN0 : TOKEN1, int256(amount), int256(0)));
    }

    function testFuzz_ForwardedUpdateValidation(
        int128 amount,
        int128 delta0,
        int128 delta1,
        bool reverse,
        bool allowPartial,
        bool validFill
    ) external {
        if (validFill) {
            int256 magnitude = amount < 0 ? -int256(amount) : int256(amount);
            int256 filled = allowPartial ? int256(uint256(uint128(delta0)) % (uint256(magnitude) + 1)) : magnitude;
            if (amount < 0) filled = -filled;
            if (reverse) delta1 = int128(filled);
            else delta0 = int128(filled);
        }
        bytes memory data = _encodeSwapRouteWithParameters(
            address(this),
            bytes1(uint8(1)),
            VE33,
            _poolKey(),
            reverse ? TOKEN1 : TOKEN0,
            reverse ? TOKEN0 : TOKEN1,
            amount < 0 ? type(int128).min : int128(0),
            amount,
            SqrtRatio.wrap(0),
            allowPartial
        );
        bytes32 update = bytes32((uint256(_encodeInt128(delta0)) << 128) | _encodeInt128(delta1));
        vm.mockCall(CORE_ADDRESS, abi.encodeWithSelector(IFlashAccountant.forward.selector), abi.encode(update));
        (bool success, bytes memory result) = router.call(abi.encodeWithSelector(QUOTE_SELECTOR, data));
        int256 specified = reverse ? int256(delta1) : int256(delta0);
        int256 calculated = -(reverse ? int256(delta0) : int256(delta1));
        bool valid = allowPartial
            ? (amount < 0 ? specified >= amount && specified <= 0 : specified >= 0 && specified <= amount)
            : specified == amount;
        if (allowPartial && amount == 0) {
            assertFalse(success);
            assertEq(result, abi.encodeWithSelector(InvalidRoute.selector));
        } else if (!valid) {
            assertFalse(success);
            assertEq(result, abi.encodeWithSelector(PartialSwapsDisallowed.selector));
        } else if (amount >= 0 && calculated < 0) {
            assertFalse(success);
            assertEq(result, abi.encodeWithSelector(SlippageCheckFailed.selector, calculated));
        } else {
            assertTrue(success);
            assertEq(result, abi.encode(reverse ? TOKEN1 : TOKEN0, reverse ? TOKEN0 : TOKEN1, specified, calculated));
        }
    }

    function test_LimitOrdersHopExactIn() external {
        // fills the ask at level 0, a price of exactly 1
        bytes memory data = _encodeLimitOrdersRoute(TOKEN1, TOKEN0, int128(SWAP_AMOUNT), int128(SWAP_AMOUNT), 0, 0, 0);

        deal(TOKEN1, address(this), SWAP_AMOUNT);
        IERC20(TOKEN1).approve(router, SWAP_AMOUNT);
        uint256 token0Before = IERC20(TOKEN0).balanceOf(address(this));

        (bool success, bytes memory returndata) = router.call(data);
        vm.snapshotGasLastCall("yul_router", "hand_limit_orders_hop");
        assertTrue(success, "router call");

        assertEq(returndata, abi.encode(TOKEN1, TOKEN0, int256(uint256(SWAP_AMOUNT)), int256(uint256(SWAP_AMOUNT))));
        assertEq(IERC20(TOKEN1).balanceOf(address(this)), 0, "token1 spent");
        assertEq(IERC20(TOKEN0).balanceOf(address(this)) - token0Before, SWAP_AMOUNT, "token0 received");
        assertEq(_remaining(false, 0), 9 ether, "level remaining");
    }

    function test_LimitOrdersHopExactOut() external {
        // the window starts above the ask at level 0, so the taker pays the price of level 1, rounded up
        uint256 cost = mulPriceX128Up(SWAP_AMOUNT, levelToPriceX128(1));
        assertGt(cost, SWAP_AMOUNT, "level 1 is above a price of 1");
        bytes memory data =
            _encodeLimitOrdersRoute(TOKEN0, TOKEN1, -int128(uint128(cost)), -int128(SWAP_AMOUNT), 1, 5, 0);

        deal(TOKEN1, address(this), cost);
        IERC20(TOKEN1).approve(router, cost);
        uint256 token0Before = IERC20(TOKEN0).balanceOf(address(this));

        (bool success, bytes memory returndata) = router.call(data);
        vm.snapshotGasLastCall("yul_router", "hand_limit_orders_hop_exact_out");
        assertTrue(success, "router call");

        assertEq(returndata, abi.encode(TOKEN0, TOKEN1, -int256(uint256(SWAP_AMOUNT)), -int256(cost)));
        assertEq(IERC20(TOKEN1).balanceOf(address(this)), 0, "token1 spent");
        assertEq(IERC20(TOKEN0).balanceOf(address(this)) - token0Before, SWAP_AMOUNT, "token0 received");
        assertEq(_remaining(false, 0), 10 ether, "level before the window is untouched");
        assertEq(_remaining(false, 1), 9 ether, "level remaining");

        // one wei less than the cost fails the slippage check
        data = _encodeLimitOrdersRoute(TOKEN0, TOKEN1, -int128(uint128(cost)) + 1, -int128(SWAP_AMOUNT), 1, 5, 0);
        (success, returndata) = router.call(data);
        assertFalse(success, "slippage");
        assertEq(returndata, abi.encodeWithSelector(SlippageCheckFailed.selector, -int256(cost)));
    }

    function test_LimitOrdersHopFillsBidsDownwards() external {
        // an exact input of token0 fills the bid at level -1 in full, then spends the rest at level -2
        uint256 firstCost = mulPriceX128Up(0.5 ether, levelToPriceX128(1));
        uint256 secondFill = divPriceX128Down(SWAP_AMOUNT - firstCost, levelToPriceX128(2));
        uint256 expected = 0.5 ether + secondFill;

        bytes memory data =
            _encodeLimitOrdersRoute(TOKEN0, TOKEN1, int128(uint128(expected)), int128(SWAP_AMOUNT), -1, -2, 0);

        deal(TOKEN0, address(this), SWAP_AMOUNT);
        IERC20(TOKEN0).approve(router, SWAP_AMOUNT);
        uint256 token1Before = IERC20(TOKEN1).balanceOf(address(this));

        (bool success, bytes memory returndata) = router.call(data);
        vm.snapshotGasLastCall("yul_router", "hand_limit_orders_hop_two_levels");
        assertTrue(success, "router call");

        assertEq(returndata, abi.encode(TOKEN0, TOKEN1, int256(uint256(SWAP_AMOUNT)), int256(expected)));
        assertEq(IERC20(TOKEN0).balanceOf(address(this)), 0, "token0 spent");
        assertEq(IERC20(TOKEN1).balanceOf(address(this)) - token1Before, expected, "token1 received");
        assertEq(_remaining(true, -1), 0, "better bid filled");
        assertEq(_remaining(true, -2), 10 ether - secondFill, "worse bid partly filled");
    }

    function test_LimitOrdersHopStopsAtLimitLevel() external {
        // the window ends at level 0, which holds 10 of the 13 the taker wants
        bytes memory data = _encodeLimitOrdersRoute(TOKEN1, TOKEN0, 0, 13 ether, 0, 0, 0);
        deal(TOKEN1, address(this), 13 ether);
        IERC20(TOKEN1).approve(router, 13 ether);
        _assertRouterReverts(data, PartialSwapsDisallowed.selector);

        // with the partial flag the route reports what was taken, and settles only that
        data = _encodeLimitOrdersRoute(TOKEN1, TOKEN0, 0, 13 ether, 0, 0, 1);
        (bool success, bytes memory returndata) = router.call(data);
        vm.snapshotGasLastCall("yul_router_partial", "limit_orders_input");
        assertTrue(success, "partial exact input");
        assertEq(returndata, abi.encode(TOKEN1, TOKEN0, int256(10 ether), int256(10 ether)));
        assertEq(IERC20(TOKEN1).balanceOf(address(this)), 3 ether, "only the filled input is spent");
        assertEq(_remaining(false, 0), 0, "level at the limit is exhausted");
        assertEq(_remaining(false, 1), 10 ether, "level past the limit is untouched");

        // an exact output behaves the same: 10 of the 15 requested are left up to level 1
        uint256 cost = mulPriceX128Up(10 ether, levelToPriceX128(1));
        data = _encodeLimitOrdersRoute(TOKEN0, TOKEN1, type(int128).min, -15 ether, 0, 1, 1);
        deal(TOKEN1, address(this), cost);
        IERC20(TOKEN1).approve(router, cost);
        (success, returndata) = router.call(data);
        assertTrue(success, "partial exact output");
        assertEq(returndata, abi.encode(TOKEN0, TOKEN1, -int256(10 ether), -int256(cost)));
        assertEq(IERC20(TOKEN1).balanceOf(address(this)), 0, "cost spent");
    }

    /// @dev An exact input that leaves less than the price of one more unit: a hop that must consume its whole input
    ///      has the book keep it, and a partial hop is not charged it
    function test_LimitOrdersHopInputRemainder() external {
        uint256 price = levelToPriceX128(1);
        // a size whose next unit costs 2 more, so that 1 more of input buys nothing
        uint256 size = 1 ether;
        while (mulPriceX128Up(size + 1, price) - mulPriceX128Up(size, price) != 2) size++;
        uint256 amount = mulPriceX128Up(size, price) + 1;
        deal(TOKEN1, address(this), amount);
        IERC20(TOKEN1).approve(router, amount);
        uint256 token0Before = IERC20(TOKEN0).balanceOf(address(this));
        uint256 state = vm.snapshotState();

        (bool success, bytes memory returndata) =
            router.call(_encodeLimitOrdersRoute(TOKEN1, TOKEN0, 0, int128(uint128(amount)), 1, 1, 0));
        assertTrue(success, "whole input");
        assertEq(returndata, abi.encode(TOKEN1, TOKEN0, int256(amount), int256(size)));
        assertEq(IERC20(TOKEN1).balanceOf(address(this)), 0, "the book kept the remainder");
        assertEq(IERC20(TOKEN0).balanceOf(address(this)) - token0Before, size, "token0 received");

        vm.revertToState(state);
        (success, returndata) =
            router.call(_encodeLimitOrdersRoute(TOKEN1, TOKEN0, 0, int128(uint128(amount)), 1, 1, 1));
        assertTrue(success, "partial input");
        assertEq(returndata, abi.encode(TOKEN1, TOKEN0, int256(amount - 1), int256(size)));
        assertEq(IERC20(TOKEN1).balanceOf(address(this)), 1, "the remainder was not spent");
        assertEq(IERC20(TOKEN0).balanceOf(address(this)) - token0Before, size, "token0 received");
    }

    /// @dev "Take everything up to a price": an exact output of the smallest int128 with the target as the limit
    function test_LimitOrdersHopTakesEverythingUpToALevel() external {
        uint256 cost = 10 ether + mulPriceX128Up(10 ether, levelToPriceX128(1));
        bytes memory data = _encodeLimitOrdersRoute(TOKEN0, TOKEN1, type(int128).min, type(int128).min, 0, 1, 1);
        deal(TOKEN1, address(this), cost);
        IERC20(TOKEN1).approve(router, cost);

        (bool success, bytes memory returndata) = router.call(data);
        vm.snapshotGasLastCall("yul_router_partial", "limit_orders_output");
        assertTrue(success, "sweep");
        assertEq(returndata, abi.encode(TOKEN0, TOKEN1, -int256(20 ether), -int256(cost)));
        assertEq(IERC20(TOKEN0).balanceOf(address(this)), 20 ether, "both ask levels received");
        assertEq(IERC20(TOKEN1).balanceOf(address(this)), 0, "cost spent");
        assertEq(_remaining(false, 0), 0, "level 0 exhausted");
        assertEq(_remaining(false, 1), 0, "level 1 exhausted");
    }

    function test_LimitOrdersHopOnEmptyWindowTakesNothing() external {
        // no ask rests at levels 50 through 100
        bytes memory data = _encodeLimitOrdersRoute(TOKEN1, TOKEN0, 0, int128(SWAP_AMOUNT), 50, 100, 0);
        _assertRouterReverts(data, PartialSwapsDisallowed.selector);

        data = _encodeLimitOrdersRoute(TOKEN1, TOKEN0, 0, int128(SWAP_AMOUNT), 50, 100, 1);
        (bool success, bytes memory returndata) = router.call(data);
        assertTrue(success, "empty partial take");
        assertEq(returndata, abi.encode(TOKEN1, TOKEN0, int256(0), int256(0)));

        // a window whose start is past its limit is empty too, even though asks rest inside it
        data = _encodeLimitOrdersRoute(TOKEN1, TOKEN0, 0, int128(SWAP_AMOUNT), 1, 0, 1);
        (success, returndata) = router.call(data);
        assertTrue(success, "reversed window");
        assertEq(returndata, abi.encode(TOKEN1, TOKEN0, int256(0), int256(0)));
    }

    function testRevert_LimitOrdersPartialMustBeSingleHopWithNonzeroAmount() external {
        _initializeAndSeed(_poolKey(TOKEN0, TOKEN2));

        bytes memory data = bytes.concat(
            _encodeRouteHeader(TOKEN1, TOKEN2, 0, int128(SWAP_AMOUNT), 2),
            _encodeLimitOrdersHop(LIMIT_ORDERS, TOKEN0, TOKEN1, 0, 0, 1),
            _encodeSwapHop(bytes1(uint8(0)), address(0), _poolKey(TOKEN0, TOKEN2))
        );
        _assertRouterReverts(data, InvalidRoute.selector);

        data = _encodeLimitOrdersRoute(TOKEN1, TOKEN0, 0, 0, 0, 0, 1);
        _assertRouterReverts(data, InvalidRoute.selector);
    }

    function test_LimitOrdersHopBeforeAndAfterCoreHop() external {
        _initializeAndSeed(_poolKey(TOKEN0, TOKEN2));

        // token1 -> token0 on the book, then token0 -> token2 in a pool
        bytes memory data = bytes.concat(
            _encodeRouteHeader(TOKEN1, TOKEN2, 1, int128(SWAP_AMOUNT), 2),
            _encodeLimitOrdersHop(LIMIT_ORDERS, TOKEN0, TOKEN1, 0, 0, 0),
            _encodeSwapHop(bytes1(uint8(0)), address(0), _poolKey(TOKEN0, TOKEN2))
        );
        deal(TOKEN1, address(this), SWAP_AMOUNT);
        IERC20(TOKEN1).approve(router, SWAP_AMOUNT);
        uint256 token2Before = IERC20(TOKEN2).balanceOf(address(this));

        (bool success, bytes memory returndata) = router.call(data);
        vm.snapshotGasLastCall("yul_router", "hand_limit_orders_then_core_hop");
        assertTrue(success, "book then pool");
        (,, int256 specified, int256 calculated) = _decodeRouteResult(returndata);
        assertEq(specified, int256(uint256(SWAP_AMOUNT)), "specified amount");
        assertGt(calculated, 0, "calculated amount");
        assertEq(IERC20(TOKEN2).balanceOf(address(this)) - token2Before, uint256(calculated), "token2 received");
        assertEq(_remaining(false, 0), 9 ether, "ask filled by the first hop");

        // an exact output of token1 runs the hops from the output: token1 from the book, paid in token2 via the pool
        data = bytes.concat(
            _encodeRouteHeader(TOKEN1, TOKEN2, type(int128).min, -int128(SWAP_AMOUNT), 2),
            _encodeLimitOrdersHop(LIMIT_ORDERS, TOKEN0, TOKEN1, 0, 0, 0),
            _encodeSwapHop(bytes1(uint8(0)), address(0), _poolKey(TOKEN0, TOKEN2))
        );
        deal(TOKEN2, address(this), 2 ether);
        IERC20(TOKEN2).approve(router, 2 ether);
        uint256 token1Before = IERC20(TOKEN1).balanceOf(address(this));

        (success, returndata) = router.call(data);
        assertTrue(success, "pool then book");
        (,, specified, calculated) = _decodeRouteResult(returndata);
        assertEq(specified, -int256(uint256(SWAP_AMOUNT)), "specified output");
        assertLt(calculated, 0, "calculated input");
        assertEq(IERC20(TOKEN1).balanceOf(address(this)) - token1Before, SWAP_AMOUNT, "token1 received");
        assertEq(2 ether - IERC20(TOKEN2).balanceOf(address(this)), uint256(-calculated), "token2 spent");
        assertEq(_remaining(true, 0), 9 ether, "bid filled by the last hop");
    }

    function test_SplitBetweenPoolAndLimitOrders() external {
        // two paths of the same pair under one lock: one through the pool, one through the book
        bytes memory data = bytes.concat(
            bytes1(uint8(1)),
            bytes1(uint8(1)),
            bytes20(TOKEN1),
            bytes20(TOKEN0),
            bytes16(_encodeInt128(1)),
            bytes20(address(this)),
            bytes16(_encodeInt128(int128(SWAP_AMOUNT))),
            bytes1(uint8(0)),
            _encodeSwapHop(bytes1(uint8(0)), address(0), _poolKey()),
            bytes16(_encodeInt128(int128(SWAP_AMOUNT))),
            bytes1(uint8(0)),
            _encodeLimitOrdersHop(LIMIT_ORDERS, TOKEN0, TOKEN1, 0, 0, 0)
        );
        deal(TOKEN1, address(this), 2 * SWAP_AMOUNT);
        IERC20(TOKEN1).approve(router, 2 * SWAP_AMOUNT);
        uint256 token0Before = IERC20(TOKEN0).balanceOf(address(this));

        (bool success, bytes memory returndata) = router.call(data);
        vm.snapshotGasLastCall("yul_router", "hand_split_core_and_limit_orders");
        assertTrue(success, "split route");
        (,, int256 specified, int256 calculated) = _decodeRouteResult(returndata);
        assertEq(specified, int256(uint256(2 * SWAP_AMOUNT)), "specified amount");
        // the book pays exactly 1 for 1, the pool slightly less
        assertGt(calculated, int256(uint256(SWAP_AMOUNT)), "more than the book alone");
        assertLt(calculated, int256(uint256(2 * SWAP_AMOUNT)), "less than two fills at a price of 1");
        assertEq(IERC20(TOKEN0).balanceOf(address(this)) - token0Before, uint256(calculated), "token0 received");
        assertEq(_remaining(false, 0), 9 ether, "book path filled");
    }

    function testFuzz_LimitOrdersRouteModesAgree(uint128 rawAmount, uint8 flags, bool reverse, bool exactOutput)
        external
    {
        for (int24 i = 0; i < 3; i++) {
            _rest(false, i * 150, 10 ether);
            _rest(true, -1 - i * 150, 10 ether);
        }
        bytes32 fingerprintBefore = _bookFingerprint();

        // every amount is fillable: 30 of each token rest, at prices within 4% of 1
        int128 amount = int128(uint128(bound(rawAmount, 1, 1 ether)));
        address specified = reverse ? TOKEN1 : TOKEN0;
        address calculated = reverse ? TOKEN0 : TOKEN1;
        // asks are taken upwards by whoever receives token0, bids downwards
        bool increasing = exactOutput != reverse;
        bytes memory data = _encodeLimitOrdersRoute(
            specified,
            calculated,
            exactOutput ? type(int128).min : int128(0),
            exactOutput ? -amount : amount,
            increasing ? int24(-400) : int24(400),
            increasing ? int24(400) : int24(-400),
            0
        );
        if (flags & 1 == 0) data = _withoutRecipient(data);
        if (flags & 2 != 0) data = _withDeadline(data, uint32(block.timestamp));

        deal(TOKEN0, address(this), POSITION_AMOUNT);
        deal(TOKEN1, address(this), POSITION_AMOUNT);
        IERC20(TOKEN0).approve(router, POSITION_AMOUNT);
        IERC20(TOKEN1).approve(router, POSITION_AMOUNT);

        (bool quoteSuccess, bytes memory quoteResult) = router.call(abi.encodeWithSelector(QUOTE_SELECTOR, data));
        assertTrue(quoteSuccess, "quote call");
        (,, int256 specifiedAmount, int256 calculatedAmount) = _decodeRouteResult(quoteResult);
        assertEq(specifiedAmount, exactOutput ? -int256(amount) : int256(amount), "specified amount");
        if (exactOutput) assertLt(calculatedAmount, 0, "calculated input");
        else assertGe(calculatedAmount, 0, "calculated output");
        assertEq(_bookFingerprint(), fingerprintBefore, "a quote leaves the book unchanged");

        uint256 state = vm.snapshotState();
        (bool directSuccess, bytes memory directResult) = router.call(data);
        assertTrue(directSuccess, "direct call");
        assertEq(directResult, quoteResult, "direct and quote result");
        uint256 balance0 = IERC20(TOKEN0).balanceOf(address(this));
        uint256 balance1 = IERC20(TOKEN1).balanceOf(address(this));
        bytes32 fingerprint = _bookFingerprint();
        assertTrue(fingerprint != fingerprintBefore, "the take changed the book");

        assertTrue(vm.revertToState(state), "restore state");
        forwardTarget = router;
        forwardData = data;
        CORE.lock();
        assertEq(
            abi.encode(forwardSpecifiedToken, forwardCalculatedToken, forwardSpecifiedAmount, forwardCalculatedAmount),
            quoteResult,
            "forward and quote result"
        );
        assertEq(IERC20(TOKEN0).balanceOf(address(this)), balance0, "token0 balance");
        assertEq(IERC20(TOKEN1).balanceOf(address(this)), balance1, "token1 balance");
        assertEq(_bookFingerprint(), fingerprint, "book state");
    }

    function testFuzz_LimitOrdersHopEncoding(
        int128 amount,
        int24 startLevel,
        int24 limitLevel,
        uint8 flags,
        bool reverse,
        address forwardee
    ) external {
        bytes memory data = bytes.concat(
            bytes1(0),
            bytes1(0),
            bytes20(reverse ? TOKEN1 : TOKEN0),
            bytes20(reverse ? TOKEN0 : TOKEN1),
            bytes16(_encodeInt128(amount < 0 ? type(int128).min : int128(0))),
            bytes16(_encodeInt128(amount)),
            bytes1(0),
            _encodeLimitOrdersHop(forwardee, TOKEN0, TOKEN1, startLevel, limitLevel, flags)
        );
        // flag bits above the partial-fill bit are reserved, and a partial fill needs a nonzero amount
        if (flags > 1 || (flags == 1 && amount == 0)) {
            _assertRouterReverts(abi.encodeWithSelector(QUOTE_SELECTOR, data), InvalidRoute.selector);
            return;
        }

        // the book reads a take as exactly the two tokens and one TakeParameters word after the forwardee
        // and a hop that is not partial asks the book to consume its whole input
        TakeParameters params = createTakeParameters(amount, reverse, startLevel, limitLevel, flags == 0);
        bytes memory expected =
            bytes.concat(IFlashAccountant.forward.selector, abi.encode(forwardee, TOKEN0, TOKEN1, params));
        assertEq(expected.length, 132, "take calldata length");
        bytes32 update =
            reverse ? bytes32(uint256(_encodeInt128(amount))) : bytes32(uint256(_encodeInt128(amount)) << 128);
        vm.mockCall(CORE_ADDRESS, expected, abi.encode(update));
        vm.expectCall(CORE_ADDRESS, expected);
        (bool success, bytes memory result) = router.call(abi.encodeWithSelector(QUOTE_SELECTOR, data));
        assertTrue(success, "encoded take");
        assertEq(result, abi.encode(reverse ? TOKEN1 : TOKEN0, reverse ? TOKEN0 : TOKEN1, int256(amount), int256(0)));
    }

    function testFuzz_LimitOrdersUpdateValidation(
        int128 amount,
        int128 delta0,
        int128 delta1,
        bool reverse,
        bool allowPartial,
        bool validFill
    ) external {
        if (validFill) {
            int256 magnitude = amount < 0 ? -int256(amount) : int256(amount);
            int256 filled = allowPartial ? int256(uint256(uint128(delta0)) % (uint256(magnitude) + 1)) : magnitude;
            if (amount < 0) filled = -filled;
            if (reverse) delta1 = int128(filled);
            else delta0 = int128(filled);
        }
        bytes memory data = _encodeLimitOrdersRoute(
            reverse ? TOKEN1 : TOKEN0,
            reverse ? TOKEN0 : TOKEN1,
            amount < 0 ? type(int128).min : int128(0),
            amount,
            0,
            0,
            allowPartial ? 1 : 0
        );
        bytes32 update = bytes32((uint256(_encodeInt128(delta0)) << 128) | _encodeInt128(delta1));
        vm.mockCall(CORE_ADDRESS, abi.encodeWithSelector(IFlashAccountant.forward.selector), abi.encode(update));
        (bool success, bytes memory result) = router.call(abi.encodeWithSelector(QUOTE_SELECTOR, data));
        int256 specified = reverse ? int256(delta1) : int256(delta0);
        int256 calculated = -(reverse ? int256(delta0) : int256(delta1));
        bool valid = allowPartial
            ? (amount < 0 ? specified >= amount && specified <= 0 : specified >= 0 && specified <= amount)
            : specified == amount;
        if (allowPartial && amount == 0) {
            assertFalse(success);
            assertEq(result, abi.encodeWithSelector(InvalidRoute.selector));
        } else if (!valid) {
            assertFalse(success);
            assertEq(result, abi.encodeWithSelector(PartialSwapsDisallowed.selector));
        } else if (amount >= 0 && calculated < 0) {
            assertFalse(success);
            assertEq(result, abi.encodeWithSelector(SlippageCheckFailed.selector, calculated));
        } else {
            assertTrue(success);
            assertEq(result, abi.encode(reverse ? TOKEN1 : TOKEN0, reverse ? TOKEN0 : TOKEN1, specified, calculated));
        }
    }

    function testFuzz_LimitOrdersHopLengthIsExact(uint8 length, uint8 mode) external {
        deal(TOKEN1, address(this), SWAP_AMOUNT);
        IERC20(TOKEN1).approve(router, SWAP_AMOUNT);

        bytes memory data = _encodeLimitOrdersRoute(TOKEN1, TOKEN0, 0, int128(SWAP_AMOUNT), 0, 0, 0);
        // the route ends with the 68 bytes of the hop, hop type included
        uint256 hopStart = data.length - 68;
        // at least the hop type byte, so that the hop is read as a limit orders hop
        uint256 newLength = hopStart + bound(length, 1, 69);
        bytes memory changed = new bytes(newLength);
        for (uint256 i; i < newLength; ++i) {
            changed[i] = i < data.length ? data[i] : bytes1(0);
        }

        (bool success, bytes memory returndata) = _callInMode(changed, mode);
        if (newLength == data.length) {
            assertTrue(success, "complete hop");
        } else {
            assertFalse(success, "truncated or extended hop");
            assertEq(returndata, abi.encodeWithSelector(InvalidRoute.selector));
        }
    }

    function testRevert_LimitOrdersHopDisconnected() external {
        bytes memory data = bytes.concat(
            _encodeRouteHeader(TOKEN2, TOKEN0, 0, int128(SWAP_AMOUNT), 1),
            _encodeLimitOrdersHop(LIMIT_ORDERS, TOKEN0, TOKEN1, 0, 0, 0)
        );
        _assertRouterReverts(data, InvalidRoute.selector);
    }

    function testRevert_LimitOrdersHopBubblesBookErrors() external {
        // a level outside the book's range
        bytes memory expected = abi.encodeWithSelector(InvalidLevel.selector, int24(887229));
        bytes memory data = _encodeLimitOrdersRoute(TOKEN1, TOKEN0, 0, int128(SWAP_AMOUNT), 0, 887229, 0);
        for (uint8 mode; mode < 3; ++mode) {
            (bool success, bytes memory returndata) = _callInMode(data, mode);
            assertFalse(success, "invalid level");
            assertEq(returndata, expected, "bubbled error");
        }

        // tokens the book does not accept as a pair
        data = bytes.concat(
            _encodeRouteHeader(TOKEN1, TOKEN0, 0, int128(SWAP_AMOUNT), 1),
            _encodeLimitOrdersHop(LIMIT_ORDERS, TOKEN1, TOKEN0, 0, 0, 0)
        );
        _assertRouterReverts(data, ILimitOrders.TokensNotSorted.selector);
    }

    function test_SdkGeneratedLimitOrdersRoute() external {
        // the SDK case pays token0 for token1, so it fills the bid at level 0
        _executeSdkSwap("sdk_limit_orders_hop", _sdkCases().limitOrders, TOKEN0, TOKEN1, SWAP_AMOUNT);
        assertEq(_remaining(true, 0), 9 ether, "bid filled");
    }

    function test_MaximumPathCount() external {
        bytes memory data =
            abi.encodePacked(bytes1(0), bytes1(uint8(255)), bytes20(TOKEN0), bytes20(TOKEN1), bytes16(0));
        bytes memory path = bytes.concat(bytes16(0), bytes1(0), _encodeSwapHop(bytes1(0), address(0), _poolKey()));
        for (uint256 i; i < 256; ++i) {
            data = bytes.concat(data, path);
        }
        (bool success, bytes memory result) = router.call(data);
        assertTrue(success, "256 paths");
        assertEq(result, abi.encode(TOKEN0, TOKEN1, int256(0), int256(0)), "zero result");
    }

    function test_MaximumHopCount() external {
        bytes memory data = abi.encodePacked(
            bytes1(0), bytes1(0), bytes20(TOKEN0), bytes20(TOKEN0), bytes16(0), bytes16(0), bytes1(uint8(255))
        );
        bytes memory hop = abi.encodePacked(bytes1(uint8(2)), bytes20(TOKEN0), bytes20(WRAPPED_TOKEN0));
        for (uint256 i; i < 256; ++i) {
            data = bytes.concat(data, hop);
        }
        (bool success, bytes memory result) = router.call(data);
        assertTrue(success, "256 hops");
        assertEq(result, abi.encode(TOKEN0, TOKEN0, int256(0), int256(0)), "zero result");
    }

    function testFuzz_PathSigns(int128 first, int128 second, uint8 zeroMask) external {
        first = int128(bound(int256(first), -int256(uint256(SWAP_AMOUNT)), int256(uint256(SWAP_AMOUNT))));
        second = int128(bound(int256(second), -int256(uint256(SWAP_AMOUNT)), int256(uint256(SWAP_AMOUNT))));
        bool mixed = (first < 0 && second > 0) || (first > 0 && second < 0);
        int128 threshold = first < 0 || second < 0 ? type(int128).min : int128(0);
        bytes memory data = _encodeTwoPathsWithZeros(first, second, zeroMask & 7, threshold);
        (bool success, bytes memory result) = router.call(abi.encodeWithSelector(QUOTE_SELECTOR, data));
        if (mixed) {
            assertFalse(success, "mixed signs");
            assertEq(result, abi.encodeWithSelector(InvalidRoute.selector));
        } else {
            assertTrue(success, "compatible signs");
            (,, int256 totalSpecified,) = _decodeRouteResult(result);
            assertEq(totalSpecified, int256(first) + int256(second), "specified amount");
        }
    }

    function testRevert_MixedSignsExactOutputFirst() external {
        _checkMixedSigns(-int128(SWAP_AMOUNT), int128(2 * SWAP_AMOUNT));
    }

    function testRevert_MixedSignsExactInputFirst() external {
        _checkMixedSigns(int128(2 * SWAP_AMOUNT), -int128(SWAP_AMOUNT));
    }

    function _checkMixedSigns(int128 first, int128 second) private {
        // Cover zero paths before, between, and after the two nonzero paths.
        for (uint8 zeroMask; zeroMask < 8; ++zeroMask) {
            bytes memory data = _encodeTwoPathsWithZeros(first, second, zeroMask, 0);
            _assertRouterReverts(abi.encodeWithSelector(QUOTE_SELECTOR, data), InvalidRoute.selector);
            _assertRouterReverts(data, InvalidRoute.selector);
            forwardTarget = router;
            forwardData = data;
            vm.expectRevert(InvalidRoute.selector);
            CORE.lock();
        }
    }

    function test_SameSignExactInputPathsWithZeros() external {
        _checkSameSignPaths(int128(SWAP_AMOUNT), 0);
    }

    function test_SameSignExactOutputPathsWithZeros() external {
        _checkSameSignPaths(-int128(SWAP_AMOUNT), type(int128).min);
    }

    function _checkSameSignPaths(int128 amount, int128 threshold) private {
        bytes memory expected;
        for (uint8 zeroMask; zeroMask < 8; ++zeroMask) {
            bytes memory data = _encodeTwoPathsWithZeros(amount, amount, zeroMask, threshold);
            (bool success, bytes memory result) = router.call(abi.encodeWithSelector(QUOTE_SELECTOR, data));
            assertTrue(success, "same-sign quote");
            (,, int256 totalSpecified,) = _decodeRouteResult(result);
            assertEq(totalSpecified, int256(amount) * 2, "specified amount");
            if (zeroMask == 0) expected = result;
            else assertEq(result, expected, "zero paths preserve result");
        }
    }

    function _encodeTwoPathsWithZeros(int128 first, int128 second, uint8 zeroMask, int128 threshold)
        private
        pure
        returns (bytes memory)
    {
        bytes memory hop = _encodeSwapHop(bytes1(0), address(0), _poolKey());
        bytes memory paths;
        uint8 pathCount = 2;
        for (uint8 i; i < 3; ++i) {
            if ((zeroMask & (1 << i)) != 0) {
                paths = bytes.concat(paths, bytes16(0), bytes1(0), hop);
                ++pathCount;
            }
            if (i < 2) {
                paths = bytes.concat(paths, bytes16(_encodeInt128(i == 0 ? first : second)), bytes1(0), hop);
            }
        }
        return abi.encodePacked(
            bytes1(0), bytes1(pathCount - 1), bytes20(TOKEN0), bytes20(TOKEN1), bytes16(_encodeInt128(threshold)), paths
        );
    }

    function testFuzz_ZeroPathsPreserveExactness(bool exactOutput, uint8 zeroPaths, bool zeroFirst) external {
        zeroPaths = uint8(bound(zeroPaths, 1, 4));
        int128 amount = exactOutput ? -int128(SWAP_AMOUNT) : int128(SWAP_AMOUNT);
        bytes memory single = _encodeSwapRouteWithAmounts(
            address(this),
            bytes1(0),
            address(0),
            _poolKey(),
            TOKEN0,
            TOKEN1,
            exactOutput ? type(int128).min : int128(0),
            amount
        );
        (bool singleSuccess, bytes memory singleResult) = router.call(abi.encodeWithSelector(QUOTE_SELECTOR, single));
        assertTrue(singleSuccess, "single quote");
        bytes memory path =
            bytes.concat(bytes16(_encodeInt128(amount)), bytes1(0), _encodeSwapHop(bytes1(0), address(0), _poolKey()));
        bytes memory zeroPath = bytes.concat(bytes16(0), bytes1(0), _encodeSwapHop(bytes1(0), address(0), _poolKey()));
        bytes memory paths = path;
        for (uint256 i; i < zeroPaths; ++i) {
            paths = zeroFirst ? bytes.concat(zeroPath, paths) : bytes.concat(paths, zeroPath);
        }
        bytes memory data = bytes.concat(
            bytes1(0),
            bytes1(zeroPaths),
            bytes20(TOKEN0),
            bytes20(TOKEN1),
            bytes16(_encodeInt128(exactOutput ? type(int128).min : int128(0))),
            paths
        );
        (bool success, bytes memory result) = router.call(abi.encodeWithSelector(QUOTE_SELECTOR, data));
        assertTrue(success, "multi quote");
        assertEq(result, singleResult, "zero paths preserve result");
        // A nonzero threshold of the opposite sign must still fail after zero paths.
        data[42] = exactOutput ? bytes1(0) : bytes1(uint8(0x80));
        data[57] = exactOutput ? bytes1(uint8(1)) : bytes1(0);
        _assertRouterReverts(data, InvalidRoute.selector);
    }

    function testFuzz_WithdrawalEncoding(address token, address recipient, uint128 magnitude, uint8 pathCount)
        external
    {
        vm.assume(token != TOKEN1);
        magnitude = uint128(bound(magnitude, 1, uint256(1) << 127));
        pathCount = uint8(bound(pathCount, 1, 3));
        int128 amount = int128(-int256(uint256(magnitude)));
        bytes memory data = abi.encodePacked(
            bytes1(uint8(1)),
            bytes1(pathCount - 1),
            bytes20(token),
            bytes20(TOKEN1),
            bytes16(_encodeInt128(type(int128).min)),
            bytes20(recipient)
        );
        bytes memory path = bytes.concat(
            bytes16(_encodeInt128(amount)), bytes1(0), _encodeSwapHop(bytes1(0), address(0), _poolKey(token, TOKEN1))
        );
        for (uint256 i; i < pathCount; ++i) {
            data = bytes.concat(data, path);
        }
        vm.mockCall(
            CORE_ADDRESS,
            abi.encodeWithSelector(ICore.swap_6269342730.selector),
            abi.encode(bytes32(uint256(_encodeInt128(amount)) << 128))
        );
        uint256 total = uint256(magnitude) * pathCount;
        bytes memory expected = abi.encodePacked(
            IFlashAccountant.withdraw.selector, bytes20(token), bytes20(recipient), bytes16(uint128(total))
        );
        vm.mockCall(CORE_ADDRESS, expected, bytes(""));
        vm.expectCall(CORE_ADDRESS, expected);
        (bool success, bytes memory result) = router.call(data);
        assertTrue(success, "withdrawal encoding");
        assertEq(result, abi.encode(token, TOKEN1, -int256(total), int256(0)));
    }

    function testFuzz_ConstructorImmutables(address coreAddress) external {
        coreAddress = address(uint160(bound(uint160(coreAddress), 0x10000, type(uint160).max)));
        // Foundry intercepts its cheatcode and console addresses before ordinary mocks.
        vm.assume(coreAddress != address(this) && coreAddress != router && coreAddress != address(vm));
        vm.assume(coreAddress != 0x000000000000000000636F6e736F6c652e6c6f67);
        bytes memory initcode = vm.parseJsonBytes(vm.readFile("out/YulRouter.yul/YulRouter.json"), ".bytecode.object");
        bytes memory code = bytes.concat(initcode, abi.encode(coreAddress));
        address deployed;
        assembly ("memory-safe") { deployed := create(0, add(code, 32), mload(code)) }
        assertTrue(deployed != address(0));
        vm.assume(coreAddress != deployed);
        bytes memory expected = abi.encode(TOKEN0, TOKEN1, int256(123), int256(456));
        vm.mockCall(coreAddress, abi.encodeWithSelector(IFlashAccountant.lock.selector), expected);
        (bool success, bytes memory result) = deployed.call(hex"12");
        assertTrue(success, "constructor Core and self addresses");
        assertEq(result, expected, "configured Core response");
        vm.prank(coreAddress);
        (success, result) = deployed.call(hex"deadbeef");
        assertFalse(success, "configured Core callback dispatch");
        assertEq(result, abi.encodeWithSelector(bytes4(keccak256("InvalidCaller()"))));
    }

    function test_CodeSize() external view {
        assertTrue(router.code.length < 10_000, "code size");
    }

    function test_DeploymentGas() external {
        bytes memory initcode = vm.parseJsonBytes(vm.readFile("out/YulRouter.yul/YulRouter.json"), ".bytecode.object");
        bytes memory code = bytes.concat(initcode, abi.encode(CORE_ADDRESS));
        address deployed;
        uint256 gasBefore = gasleft();
        assembly ("memory-safe") { deployed := create(0, add(code, 32), mload(code)) }
        uint256 gasUsed = gasBefore - gasleft();
        assertTrue(deployed != address(0), "deployment");
        vm.snapshotValue("yul_router_deployment", "create", gasUsed);
        vm.snapshotValue("yul_router_deployment", "runtime_bytes", deployed.code.length);
    }

    function locked_6416899205(uint256) external {
        bytes memory result = CORE.forward(forwardTarget, forwardData);
        (forwardSpecifiedToken, forwardCalculatedToken, forwardSpecifiedAmount, forwardCalculatedAmount) =
            abi.decode(result, (address, address, int256, int256));

        _settleForwardDelta(forwardSpecifiedToken, forwardSpecifiedAmount);
        _settleForwardDelta(forwardCalculatedToken, -forwardCalculatedAmount);
    }

    function _settleForwardDelta(address token, int256 delta) private {
        if (delta > 0) {
            CORE.pay(token, uint256(delta));
        } else if (delta < 0) {
            CORE.withdraw(token, address(this), uint128(uint256(-delta)));
        }
    }

    function _deployRouter() private returns (address deployed) {
        bytes memory initcode = vm.parseJsonBytes(vm.readFile("out/YulRouter.yul/YulRouter.json"), ".bytecode.object");
        bytes memory code = bytes.concat(initcode, abi.encode(CORE_ADDRESS));

        assembly ("memory-safe") {
            deployed := create(0, add(code, 0x20), mload(code))
        }

        assertTrue(deployed != address(0), "router deploy");
    }

    function _sdkCases() private returns (SdkCases memory c) {
        string[] memory command = new string[](3);
        command[0] = "bun";
        command[1] = "sdk/scripts/generate-foundry-testdata.mjs";
        command[2] = vm.toString(block.chainid);

        c = abi.decode(vm.ffi(command), (SdkCases));
    }

    function _executeSdkSwap(
        string memory gasName,
        bytes memory data,
        address tokenIn,
        address tokenOut,
        uint256 amountIn
    ) private {
        deal(tokenIn, address(this), amountIn);
        IERC20(tokenIn).approve(router, amountIn);

        uint256 tokenInBefore = IERC20(tokenIn).balanceOf(address(this));
        uint256 tokenOutBefore = IERC20(tokenOut).balanceOf(address(this));

        (bool success, bytes memory returndata) = router.call(data);
        vm.snapshotGasLastCall("yul_router", gasName);
        assertTrue(success, gasName);

        (address specifiedToken, address calculatedToken, int256 specifiedAmount, int256 calculatedAmount) =
            _decodeRouteResult(returndata);
        assertEq(specifiedToken, tokenIn, "specified token");
        assertEq(calculatedToken, tokenOut, "calculated token");
        assertEq(specifiedAmount, int256(amountIn), "specified amount");
        assertGt(calculatedAmount, int256(0), "calculated amount");
        assertEq(tokenInBefore - IERC20(tokenIn).balanceOf(address(this)), amountIn, "tokenIn spent");
        assertEq(
            IERC20(tokenOut).balanceOf(address(this)) - tokenOutBefore, uint256(calculatedAmount), "tokenOut received"
        );
    }

    function _assertRouterReverts(bytes memory data, bytes4 selector) private {
        (bool success, bytes memory returndata) = router.call(data);

        assertFalse(success, "router call");
        assertGe(returndata.length, 4, "revert data length");
        assertEq(_selector(returndata), selector, "revert selector");
    }

    function _calculatedAmountFromResult(bytes memory returndata) private pure returns (int256 calculatedAmount) {
        (,,, calculatedAmount) = _decodeRouteResult(returndata);
    }

    function _decodeRouteResult(bytes memory returndata)
        private
        pure
        returns (address specifiedToken, address calculatedToken, int256 specifiedAmount, int256 calculatedAmount)
    {
        return abi.decode(returndata, (address, address, int256, int256));
    }

    function _selector(bytes memory returndata) private pure returns (bytes4 selector) {
        assembly ("memory-safe") {
            selector := mload(add(returndata, 0x20))
        }
    }

    function _controllerPk() private view returns (uint256 pk) {
        pk = 0xA11CE;
        while (uint160(vm.addr(pk)) >> 159 != 0) {
            unchecked {
                ++pk;
            }
        }
    }

    function _poolKey() private pure returns (PoolKey memory) {
        return _poolKey(TOKEN0, TOKEN1);
    }

    function _poolKey(address token0, address token1) private pure returns (PoolKey memory) {
        return PoolKey({token0: token0, token1: token1, config: PoolConfig.wrap(bytes32(uint256(FEE) << 32))});
    }

    function _ve33PoolKey() private pure returns (PoolKey memory) {
        return PoolKey({
            token0: TOKEN0,
            token1: TOKEN1,
            config: PoolConfig.wrap(bytes32((uint256(uint160(VE33)) << 96) | uint256(0x80000000 | VE33_TICK_SPACING)))
        });
    }

    function _mevCapturePoolKey() private view returns (PoolKey memory) {
        return PoolKey({
            token0: TOKEN0,
            token1: TOKEN1,
            config: PoolConfig.wrap(
                bytes32(
                    (uint256(uint160(address(mevCapture))) << 96) | (uint256(FEE) << 32)
                        | uint256(0x80000000 | VE33_TICK_SPACING)
                )
            )
        });
    }

    function _signedExclusiveSwapPoolKey() private pure returns (PoolKey memory) {
        return PoolKey({
            token0: TOKEN0,
            token1: TOKEN1,
            config: PoolConfig.wrap(
                bytes32(
                    (uint256(uint160(SIGNED_EXCLUSIVE_SWAP)) << 96)
                        | uint256(0x80000000 | SIGNED_EXCLUSIVE_SWAP_TICK_SPACING)
                )
            )
        });
    }

    function _initializeAndSeed(PoolKey memory key) private {
        positions.maybeInitializePool(key, 0);
        _seedInitializedPool(key);
    }

    function _seedInitializedPool(PoolKey memory key) private {
        if (key.token0 == address(0)) {
            vm.deal(address(this), POSITION_AMOUNT);
        } else {
            deal(key.token0, address(this), POSITION_AMOUNT);
            IERC20(key.token0).approve(address(positions), POSITION_AMOUNT);
        }
        deal(key.token1, address(this), POSITION_AMOUNT);
        IERC20(key.token1).approve(address(positions), POSITION_AMOUNT);

        int32 tickLower;
        int32 tickUpper;
        if (key.config.isConcentrated()) {
            int32 spacing = int32(key.config.concentratedTickSpacing());
            tickLower = -spacing;
            tickUpper = spacing;
        } else {
            (tickLower, tickUpper) = key.config.stableswapActiveLiquidityTickRange();
        }

        positions.mintAndDeposit{value: key.token0 == address(0) ? POSITION_AMOUNT : 0}(
            key, tickLower, tickUpper, POSITION_AMOUNT, POSITION_AMOUNT, 0
        );
    }

    function _encodeOneHopRoute(address recipient) private pure returns (bytes memory) {
        PoolKey memory key = _poolKey();

        return _encodeSwapRoute(recipient, bytes1(uint8(0)), address(0), key);
    }

    function _encodeVe33Route(address recipient) private pure returns (bytes memory) {
        PoolKey memory key = _ve33PoolKey();

        return _encodeSwapRoute(recipient, bytes1(uint8(1)), VE33, key);
    }

    function _encodeSwapRoute(address recipient, bytes1 hopType, address forwardee, PoolKey memory key)
        private
        pure
        returns (bytes memory)
    {
        return _encodeSwapRouteWithAmounts(
            recipient, hopType, forwardee, key, TOKEN0, TOKEN1, int128(0), int128(SWAP_AMOUNT)
        );
    }

    function _encodeSwapRouteWithAmounts(
        address recipient,
        bytes1 hopType,
        address forwardee,
        PoolKey memory key,
        address specifiedToken,
        address calculatedToken,
        int128 threshold,
        int128 specifiedAmount
    ) private pure returns (bytes memory) {
        return _encodeSwapRouteWithParameters(
            recipient,
            hopType,
            forwardee,
            key,
            specifiedToken,
            calculatedToken,
            threshold,
            specifiedAmount,
            SqrtRatio.wrap(0),
            false
        );
    }

    function _encodeSwapRouteWithParameters(
        address recipient,
        bytes1 hopType,
        address forwardee,
        PoolKey memory key,
        address specifiedToken,
        address calculatedToken,
        int128 threshold,
        int128 specifiedAmount,
        SqrtRatio sqrtRatioLimit,
        bool allowPartial
    ) private pure returns (bytes memory) {
        return bytes.concat(
            bytes1(uint8(1)), // has recipient
            bytes1(uint8(0)), // one multi-hop
            bytes20(specifiedToken),
            bytes20(calculatedToken),
            bytes16(_encodeInt128(threshold)),
            bytes20(recipient),
            bytes16(_encodeInt128(specifiedAmount)),
            bytes1(uint8(0)), // one hop
            _encodeSwapHop(hopType, forwardee, key, sqrtRatioLimit, allowPartial)
        );
    }

    function _encodeSignedExclusiveSwapRoute(
        address recipient,
        PoolKey memory key,
        SignedSwapMeta meta,
        PoolBalanceUpdate minBalanceUpdate,
        bytes memory signature
    ) private pure returns (bytes memory) {
        return _encodeSignedExclusiveSwapRouteWithForwardee(
            recipient, SIGNED_EXCLUSIVE_SWAP, key, meta, minBalanceUpdate, signature
        );
    }

    function _encodeSignedExclusiveSwapRouteWithForwardee(
        address recipient,
        address forwardee,
        PoolKey memory key,
        SignedSwapMeta meta,
        PoolBalanceUpdate minBalanceUpdate,
        bytes memory signature
    ) private pure returns (bytes memory) {
        return bytes.concat(
            bytes1(uint8(1)), // has recipient
            bytes1(uint8(0)), // one multi-hop
            bytes20(key.token0),
            bytes20(key.token1),
            bytes16(uint128(0)),
            bytes20(recipient),
            bytes16(uint128(SWAP_AMOUNT)),
            bytes1(uint8(0)), // one hop
            bytes1(uint8(4)), // signed exclusive swap hop
            bytes20(forwardee),
            bytes20(key.token0),
            bytes20(key.token1),
            bytes32(PoolConfig.unwrap(key.config)),
            bytes12(uint96(0)), // default sqrt ratio limit
            bytes4(uint32(0)),
            bytes32(SignedSwapMeta.unwrap(meta)),
            bytes32(PoolBalanceUpdate.unwrap(minBalanceUpdate)),
            bytes4(uint32(signature.length)),
            signature
        );
    }

    function _encodeSwapHop(bytes1 hopType, address forwardee, PoolKey memory key) private pure returns (bytes memory) {
        return _encodeSwapHop(hopType, forwardee, key, SqrtRatio.wrap(0), false);
    }

    function _encodeSwapHop(
        bytes1 hopType,
        address forwardee,
        PoolKey memory key,
        SqrtRatio sqrtRatioLimit,
        bool allowPartial
    ) private pure returns (bytes memory) {
        bytes memory forwardeePart = hopType == bytes1(uint8(1)) ? abi.encodePacked(bytes20(forwardee)) : bytes("");
        uint32 swapControl = allowPartial ? uint32(1 << 31) : uint32(0);

        return bytes.concat(
            hopType,
            forwardeePart,
            bytes20(key.token0),
            bytes20(key.token1),
            bytes32(PoolConfig.unwrap(key.config)),
            bytes12(SqrtRatio.unwrap(sqrtRatioLimit)),
            bytes4(swapControl)
        );
    }

    /// @dev Rests a maker order of the token0/token1 book through the manager
    function _rest(bool isToken1, int24 level, uint112 size) private {
        address token = isToken1 ? TOKEN1 : TOKEN0;
        deal(token, address(this), size);
        IERC20(token).approve(address(limitOrdersManager), size);
        limitOrdersManager.mintAndSet(TOKEN0, TOKEN1, createSetParameters(isToken1, level, size));
    }

    function _remaining(bool isToken1, int24 level) private view returns (uint112) {
        (LevelHead head,) = ILimitOrders(LIMIT_ORDERS).levelState(TOKEN0, TOKEN1, isToken1, level);
        return head.remaining();
    }

    /// @dev A hash of the levels testFuzz_LimitOrdersRouteModesAgree rests orders at and of the book's saved balances
    function _bookFingerprint() private view returns (bytes32 fingerprint) {
        for (int24 i = 0; i < 3; i++) {
            (LevelHead ask, uint112 askQueued) = ILimitOrders(LIMIT_ORDERS).levelState(TOKEN0, TOKEN1, false, i * 150);
            (LevelHead bid, uint112 bidQueued) =
                ILimitOrders(LIMIT_ORDERS).levelState(TOKEN0, TOKEN1, true, -1 - i * 150);
            fingerprint = keccak256(abi.encode(fingerprint, ask, askQueued, bid, bidQueued));
        }
        (uint128 saved0, uint128 saved1) = CORE.savedBalances(LIMIT_ORDERS, TOKEN0, TOKEN1, bytes32(0));
        fingerprint = keccak256(abi.encode(fingerprint, saved0, saved1));
    }

    /// @dev A route header with a recipient and one path of `hopCount` hops, up to and including the hop count
    function _encodeRouteHeader(
        address specifiedToken,
        address calculatedToken,
        int128 threshold,
        int128 specifiedAmount,
        uint8 hopCount
    ) private view returns (bytes memory) {
        return bytes.concat(
            bytes1(uint8(1)),
            bytes1(uint8(0)),
            bytes20(specifiedToken),
            bytes20(calculatedToken),
            bytes16(_encodeInt128(threshold)),
            bytes20(address(this)),
            bytes16(_encodeInt128(specifiedAmount)),
            bytes1(hopCount - 1)
        );
    }

    function _encodeLimitOrdersRoute(
        address specifiedToken,
        address calculatedToken,
        int128 threshold,
        int128 specifiedAmount,
        int24 startLevel,
        int24 limitLevel,
        uint8 flags
    ) private view returns (bytes memory) {
        return bytes.concat(
            _encodeRouteHeader(specifiedToken, calculatedToken, threshold, specifiedAmount, 1),
            _encodeLimitOrdersHop(LIMIT_ORDERS, TOKEN0, TOKEN1, startLevel, limitLevel, flags)
        );
    }

    /// @dev Hop type 3: forwardee, token0, token1, startLevel, limitLevel, flags
    function _encodeLimitOrdersHop(
        address forwardee,
        address token0,
        address token1,
        int24 startLevel,
        int24 limitLevel,
        uint8 flags
    ) private pure returns (bytes memory) {
        return bytes.concat(
            bytes1(uint8(3)),
            bytes20(forwardee),
            bytes20(token0),
            bytes20(token1),
            bytes3(uint24(startLevel)),
            bytes3(uint24(limitLevel)),
            bytes1(flags)
        );
    }

    /// @dev Executes directly (mode 0), through quote(bytes) (mode 1), or forwarded under this contract's lock.
    function _callInMode(bytes memory data, uint8 mode) private returns (bool success, bytes memory returndata) {
        mode %= 3;
        if (mode == 0) return router.call(data);
        if (mode == 1) return router.call(abi.encodeWithSelector(QUOTE_SELECTOR, data));
        forwardTarget = router;
        forwardData = data;
        return address(CORE).call(abi.encodeWithSignature("lock()"));
    }

    function _withoutRecipient(bytes memory data) private pure returns (bytes memory result) {
        result = new bytes(data.length - 20);
        for (uint256 i; i < result.length; ++i) {
            result[i] = data[i < 58 ? i : i + 20];
        }
        result[0] = bytes1(uint8(data[0]) & 0xfe);
    }

    /// @dev Inserts a deadline after the header and optional recipient, and sets header flag bit 1.
    function _withDeadline(bytes memory data, uint32 deadline) private pure returns (bytes memory result) {
        uint256 at = 58 + (uint8(data[0]) & 1) * 20;
        result = new bytes(data.length + 4);
        for (uint256 i; i < result.length; ++i) {
            if (i < at) result[i] = data[i];
            else if (i < at + 4) result[i] = bytes4(deadline)[i - at];
            else result[i] = data[i - 4];
        }
        result[0] = bytes1(uint8(data[0]) | 2);
    }

    function _encodeInt128(int128 value) private pure returns (uint128 encoded) {
        assembly ("memory-safe") {
            encoded := value
        }
    }

    function _signSignedExclusiveSwap(PoolKey memory key, SignedSwapMeta meta, PoolBalanceUpdate minBalanceUpdate)
        private
        view
        returns (bytes memory signature)
    {
        bytes32 digest = signedExclusiveSwap.hashSignedSwapPayload(key.toPoolId(), meta, minBalanceUpdate);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(controllerPk, digest);
        signature = abi.encodePacked(r, s, v);
    }
}
