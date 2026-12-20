import {
  Address,
  concatHex,
  encodeFunctionData,
  getAddress,
  Hex,
  hexToBigInt,
  maxInt128,
  minInt128,
  numberToHex,
  padHex,
  size,
} from "viem";

export const MIN_SQRT_RATIO = 4611797791050542631n;
export const MAX_SQRT_RATIO = 79227682466138141934206691491n;
export const MIN_CALCULATED_AMOUNT_THRESHOLD = minInt128;
export const MAX_CALCULATED_AMOUNT_THRESHOLD = maxInt128;
export const MAX_MULTIHOP_LENGTH = 256;
export const MAX_HOP_LENGTH = 256;
export const MIN_LIMIT_ORDER_LEVEL = -887228;
export const MAX_LIMIT_ORDER_LEVEL = 887228;
export const YUL_ROUTER_ADDRESS: Address =
  "0x03c8B90854b90AA22448b11e885F692972DA441C";

export const YUL_ROUTER_ABI = [
  {
    type: "function",
    name: "quote",
    stateMutability: "nonpayable",
    inputs: [{ name: "route", type: "bytes" }],
    outputs: [
      { name: "specifiedToken", type: "address" },
      { name: "calculatedToken", type: "address" },
      { name: "specifiedAmount", type: "int256" },
      { name: "calculatedAmount", type: "int256" },
    ],
  },
] as const;

export interface PoolKey {
  token0: Address;
  token1: Address;
  config: Hex;
}

export interface CoreHop {
  type: "core";
  poolKey: PoolKey;
  sqrtRatioLimit?: bigint;
  skipAhead?: number;
  /**
   * Accept a partial fill and account for the amount actually swapped.
   * Only valid for single-hop paths with a nonzero specified amount.
   */
  allowPartial?: boolean;
}

export interface ForwardedHop {
  type: "forwarded";
  /**
   * Core forward target. Defaults to the extension encoded in poolKey.config.
   * Set this when routing through an adapter instead of the pool extension.
   */
  forwardee?: Address;
  poolKey: PoolKey;
  sqrtRatioLimit?: bigint;
  skipAhead?: number;
  /**
   * Accept a partial fill and account for the amount actually swapped.
   * Only valid for single-hop paths with a nonzero specified amount.
   */
  allowPartial?: boolean;
}

export interface SignedExclusiveSwapHop {
  type: "signedExclusiveSwap";
  /**
   * Core forward target. Defaults to the extension encoded in poolKey.config.
   */
  forwardee?: Address;
  poolKey: PoolKey;
  meta: bigint | Hex;
  minBalanceUpdate: Hex;
  signature: Hex;
  sqrtRatioLimit?: bigint;
  skipAhead?: number;
}

export interface WrapperHop {
  type: "wrapper";
  underlying: Address;
  wrapped: Address;
}

export interface LimitOrdersHop {
  type: "limitOrders";
  /**
   * The LimitOrders contract that holds the book. It is the Core forward target.
   */
  forwardee: Address;
  token0: Address;
  token1: Address;
  /**
   * First price level the take may fill. A level is 100 ticks, so level `n` is
   * the price `1.000001 ** (100 * n)` of token0 in token1: one basis point per
   * level. A take that receives token0 fills asks from `startLevel` up to
   * `limitLevel`; a take that receives token1 fills bids from `startLevel` down
   * to `limitLevel`.
   */
  startLevel: number;
  /**
   * Last price level the take may fill, inclusive. It is the worst price the
   * hop accepts.
   */
  limitLevel: number;
  /**
   * Accept a partial fill and account for the amount actually taken.
   * Only valid for single-hop paths with a nonzero specified amount.
   *
   * An exact input ends once what is left of it cannot buy one more unit of
   * output inside the window. A partial hop is not charged that remainder.
   * Any other hop consumes exactly its input: the book keeps the remainder.
   */
  allowPartial?: boolean;
}

export type Hop =
  | CoreHop
  | ForwardedHop
  | SignedExclusiveSwapHop
  | WrapperHop
  | LimitOrdersHop;

export interface MultiHop {
  specifiedAmount: bigint;
  hops: readonly Hop[];
}

export interface EncodeRoutesParameters {
  specifiedToken: Address;
  calculatedToken: Address;
  /**
   * Minimum output for exact-in routes or maximum input for exact-out routes.
   * Pass false to explicitly use the legacy unbounded threshold.
   */
  calculatedAmountThreshold: bigint | false;
  recipient?: Address;
  /**
   * Last unix timestamp, in seconds, at which the route may execute (inclusive).
   * Omitting it encodes a route that never expires.
   */
  deadline?: number;
  multiHops: readonly MultiHop[];
}

export interface EncodeRouteParameters {
  specifiedToken: Address;
  calculatedToken: Address;
  specifiedAmount: bigint;
  /**
   * Minimum output for exact-in routes or maximum input for exact-out routes.
   * Pass false to explicitly use the legacy unbounded threshold.
   */
  calculatedAmountThreshold: bigint | false;
  recipient?: Address;
  /**
   * Last unix timestamp, in seconds, at which the route may execute (inclusive).
   * Omitting it encodes a route that never expires.
   */
  deadline?: number;
  hops: readonly Hop[];
}

export type Parameters = EncodeRoutesParameters;

export function encodeRoute(params: EncodeRouteParameters): Hex {
  const { specifiedAmount, hops, ...shared } = params;
  return encodeRoutes({
    ...shared,
    multiHops: [{ specifiedAmount, hops }],
  });
}

export function generateCalldata(params: EncodeRoutesParameters): Hex {
  return encodeRoutes(params);
}

export function encodeQuoteCalldata(route: Hex): Hex {
  return encodeFunctionData({
    abi: YUL_ROUTER_ABI,
    functionName: "quote",
    args: [route],
  });
}

export function generateQuoteCalldata(params: EncodeRoutesParameters): Hex {
  return encodeQuoteCalldata(encodeRoutes(params));
}

export function encodeRoutes(params: EncodeRoutesParameters): Hex {
  const { specifiedToken, calculatedToken, multiHops } = params;

  if (multiHops.length < 1 || multiHops.length > MAX_MULTIHOP_LENGTH) {
    throw new Error(
      `multiHops length must be between 1 and ${MAX_MULTIHOP_LENGTH}`,
    );
  }

  const specified = getAddress(specifiedToken);
  const calculated = getAddress(calculatedToken);
  let isExactOut: boolean | undefined;
  const encodedMultiHops: Hex[] = [];

  for (const multiHop of multiHops) {
    const { specifiedAmount } = multiHop;
    assertInt128(specifiedAmount, "specifiedAmount");

    if (specifiedAmount !== 0n) {
      const multiHopExactOut = specifiedAmount < 0n;
      if (isExactOut !== undefined && isExactOut !== multiHopExactOut) {
        throw new Error("mixed exact-out / exact-in multi-hops");
      }
      isExactOut = multiHopExactOut;
    }

    encodedMultiHops.push(encodeMultiHop(multiHop, specified, calculated));
  }

  const header = encodeRouteHeader(params, specified, calculated, isExactOut);
  return concatHex([header, ...encodedMultiHops]);
}

function encodeMultiHop(
  { specifiedAmount, hops }: MultiHop,
  specified: Address,
  calculated: Address,
): Hex {
  if (hops.length < 1 || hops.length > MAX_HOP_LENGTH) {
    throw new Error(`each multi-hop needs between 1 and ${MAX_HOP_LENGTH} hops`);
  }

  const partialHop = hops.find((hop) => "allowPartial" in hop && hop.allowPartial);
  if (partialHop && (hops.length !== 1 || specifiedAmount === 0n)) {
    throw new Error(
      "allowPartial is only valid for single-hop paths with a nonzero specifiedAmount",
    );
  }

  let currentToken = specified;
  const encodedHops: Hex[] = [];

  for (const hop of hops) {
    const { encoded, nextToken } = encodeHop(hop, currentToken, specifiedAmount);
    encodedHops.push(encoded);
    currentToken = nextToken;
  }

  if (currentToken !== calculated) {
    throw new Error("calculatedToken does not match multi-hop output");
  }

  return concatHex([
    encodeInt128(specifiedAmount),
    numberToHex(hops.length - 1, { size: 1 }),
    ...encodedHops,
  ]);
}

function encodeHop(
  hop: Hop,
  currentToken: Address,
  specifiedAmount: bigint,
): { encoded: Hex; nextToken: Address } {
  switch (hop.type) {
    case "core": {
      const { nextToken } = resolvePoolHop(currentToken, hop.poolKey);
      return {
        encoded: encodeSwapHop(
          "00",
          hop.poolKey,
          hop.sqrtRatioLimit,
          hop.skipAhead,
          hop.allowPartial,
        ),
        nextToken,
      };
    }
    case "forwarded": {
      const { poolKey } = hop;
      const forwardee = resolveForwardee(poolKey, hop.forwardee);
      const { nextToken } = resolvePoolHop(currentToken, poolKey);
      return {
        encoded: concatHex([
          "0x01",
          encodeAddress(forwardee),
          encodePoolKey(poolKey),
          encodeSqrtRatioLimit(hop.sqrtRatioLimit),
          encodeSwapControl(hop.skipAhead, hop.allowPartial),
        ]),
        nextToken,
      };
    }
    case "signedExclusiveSwap": {
      const { poolKey } = hop;
      const forwardee = resolveForwardee(poolKey, hop.forwardee);
      const { nextToken } = resolvePoolHop(currentToken, poolKey);
      return {
        encoded: concatHex([
          "0x04",
          encodeAddress(forwardee),
          encodePoolKey(poolKey),
          encodeSqrtRatioLimit(hop.sqrtRatioLimit),
          encodeSwapControl(hop.skipAhead),
          encodeUint256(hop.meta, "meta"),
          encodeBytes32(hop.minBalanceUpdate, "minBalanceUpdate"),
          encodeSignature(hop.signature),
        ]),
        nextToken,
      };
    }
    case "wrapper":
      return encodeWrapperHop(hop, currentToken);
    case "limitOrders":
      return encodeLimitOrdersHop(hop, currentToken, specifiedAmount);
  }
}

function encodeLimitOrdersHop(
  hop: LimitOrdersHop,
  currentToken: Address,
  specifiedAmount: bigint,
): { encoded: Hex; nextToken: Address } {
  const forwardee = getAddress(hop.forwardee);
  if (hexToBigInt(forwardee) === 0n) {
    throw new Error("limit orders hop needs a nonzero forwardee");
  }
  const token0 = getAddress(hop.token0);
  const token1 = getAddress(hop.token1);
  const { nextToken } = resolvePoolHop(currentToken, { token0, token1 });
  const { startLevel, limitLevel } = hop;

  // An exact-out amount is denominated in the token the take receives, so the
  // take fills asks, in increasing level order, when that token is token0.
  const isExactOut = specifiedAmount < 0n;
  const increasing = isExactOut !== (currentToken === token1);
  const emptyWindow = increasing
    ? startLevel > limitLevel
    : startLevel < limitLevel;
  if (specifiedAmount !== 0n && emptyWindow) {
    throw new Error(
      `limit orders hop must have startLevel ${increasing ? "<=" : ">="} limitLevel`,
    );
  }

  return {
    encoded: concatHex([
      "0x03",
      encodeAddress(forwardee),
      encodeAddress(token0),
      encodeAddress(token1),
      encodeLevel(startLevel, "startLevel"),
      encodeLevel(limitLevel, "limitLevel"),
      // Flag bit 0 accepts a partial fill; the other bits are reserved.
      hop.allowPartial ? "0x01" : "0x00",
    ]),
    nextToken,
  };
}

function encodeLevel(level: number, name: string): Hex {
  if (
    !Number.isInteger(level) ||
    level < MIN_LIMIT_ORDER_LEVEL ||
    level > MAX_LIMIT_ORDER_LEVEL
  ) {
    throw new Error(
      `${name} must be an integer between ${MIN_LIMIT_ORDER_LEVEL} and ${MAX_LIMIT_ORDER_LEVEL}`,
    );
  }
  return numberToHex(BigInt.asUintN(24, BigInt(level)), { size: 3 });
}

function encodeWrapperHop(
  hop: WrapperHop,
  currentToken: Address,
): { encoded: Hex; nextToken: Address } {
  const underlying = getAddress(hop.underlying);
  const wrapped = getAddress(hop.wrapped);
  if (hexToBigInt(underlying) === hexToBigInt(wrapped)) {
    throw new Error("underlying and wrapped token must differ");
  }
  let nextToken: Address;
  if (currentToken === underlying) {
    nextToken = wrapped;
  } else if (currentToken === wrapped) {
    nextToken = underlying;
  } else {
    throw new Error("wrapper hop is disconnected");
  }
  return {
    encoded: concatHex([
      "0x02",
      encodeAddress(underlying),
      encodeAddress(wrapped),
    ]),
    nextToken,
  };
}

function encodeRouteHeader(
  params: EncodeRoutesParameters,
  specified: Address,
  calculated: Address,
  isExactOut: boolean | undefined,
): Hex {
  const { recipient, deadline, multiHops } = params;
  const threshold = resolveThreshold(
    params.calculatedAmountThreshold,
    isExactOut,
  );

  // Flag bit 0 appends the recipient; bit 1 appends the deadline after it.
  const flags = (recipient ? 1 : 0) | (deadline === undefined ? 0 : 2);
  return concatHex([
    numberToHex(flags, { size: 1 }),
    numberToHex(multiHops.length - 1, { size: 1 }),
    encodeAddress(specified),
    encodeAddress(calculated),
    encodeInt128(threshold),
    ...(recipient ? [encodeAddress(recipient)] : []),
    ...(deadline === undefined ? [] : [encodeDeadline(deadline)]),
  ]);
}

function resolveThreshold(
  calculatedAmountThreshold: bigint | false,
  isExactOut: boolean | undefined,
): bigint {
  if (calculatedAmountThreshold === undefined) {
    throw new Error("calculatedAmountThreshold is required");
  }

  const threshold =
    calculatedAmountThreshold === false
      ? isExactOut === true
        ? MIN_CALCULATED_AMOUNT_THRESHOLD
        : 0n
      : calculatedAmountThreshold;
  assertInt128(threshold, "calculatedAmountThreshold");

  if (
    threshold !== 0n &&
    isExactOut !== undefined &&
    threshold < 0n !== isExactOut
  ) {
    throw new Error(
      "calculatedAmountThreshold sign and specified amount signs have to match",
    );
  }
  return threshold;
}

function encodeDeadline(deadline: number): Hex {
  if (!Number.isInteger(deadline) || deadline < 0 || deadline > 0xffffffff) {
    throw new Error("deadline must fit into uint32");
  }
  return numberToHex(deadline, { size: 4 });
}

function resolvePoolHop(
  currentToken: Address,
  poolKey: Pick<PoolKey, "token0" | "token1">,
) {
  const token0 = getAddress(poolKey.token0);
  const token1 = getAddress(poolKey.token1);
  if (hexToBigInt(token0) >= hexToBigInt(token1)) {
    throw new Error("poolKey tokens must be sorted");
  }

  if (currentToken === token0) {
    return { nextToken: token1 };
  }
  if (currentToken === token1) {
    return { nextToken: token0 };
  }

  throw new Error("pool hop is disconnected");
}

function resolveForwardee(
  poolKey: PoolKey,
  forwardee: Address | undefined,
): Address {
  const resolved =
    forwardee === undefined
      ? getAddress(`0x${padHex(poolKey.config, { size: 32 }).slice(2, 42)}`)
      : getAddress(forwardee);
  if (hexToBigInt(resolved) === 0n) {
    throw new Error(
      "forwarded hop needs a forwardee or a nonzero pool extension",
    );
  }
  return resolved;
}

function encodeSwapHop(
  kind: "00",
  poolKey: PoolKey,
  sqrtRatioLimit?: bigint,
  skipAhead?: number,
  allowPartial?: boolean,
): Hex {
  return concatHex([
    `0x${kind}`,
    encodePoolKey(poolKey),
    encodeSqrtRatioLimit(sqrtRatioLimit),
    encodeSwapControl(skipAhead, allowPartial),
  ]);
}

function encodePoolKey(poolKey: PoolKey): Hex {
  const token0 = getAddress(poolKey.token0);
  const token1 = getAddress(poolKey.token1);
  if (hexToBigInt(token0) >= hexToBigInt(token1)) {
    throw new Error("poolKey tokens must be sorted");
  }
  const config = padHex(poolKey.config, { size: 32 });
  return concatHex([encodeAddress(token0), encodeAddress(token1), config]);
}

function encodeAddress(address: Address): Hex {
  return getAddress(address);
}

function encodeUint256(value: bigint | Hex, name: string): Hex {
  if (typeof value === "bigint") {
    if (value < 0n || value > (1n << 256n) - 1n) {
      throw new Error(`${name} must fit into uint256`);
    }
    return numberToHex(value, { size: 32 });
  }
  return encodeBytes32(value, name);
}

function encodeBytes32(value: Hex, name: string): Hex {
  if (size(value) > 32) {
    throw new Error(`${name} must fit into bytes32`);
  }
  return padHex(value, { size: 32 });
}

function encodeSignature(signature: Hex): Hex {
  const signatureLength = size(signature);
  if (signatureLength > 0xffffffff) {
    throw new Error("signature length must fit into uint32");
  }
  return concatHex([numberToHex(signatureLength, { size: 4 }), signature]);
}

function encodeSqrtRatioLimit(value: bigint | undefined): Hex {
  if (value === undefined || value === 0n) {
    return "0x000000000000000000000000";
  }
  if (value < MIN_SQRT_RATIO || value > MAX_SQRT_RATIO) {
    throw new Error("invalid sqrtRatioLimit");
  }
  return numberToHex(value, { size: 12 });
}

function encodeSwapControl(skipAhead = 0, allowPartial = false): Hex {
  if (!Number.isInteger(skipAhead) || skipAhead < 0 || skipAhead > 0x7fffffff) {
    throw new Error("skipAhead must fit into uint31");
  }
  const encoded =
    BigInt(skipAhead) | (allowPartial ? 0x80000000n : 0n);
  return numberToHex(encoded, { size: 4 });
}

function assertInt128(value: bigint, name: string) {
  if (value < minInt128 || value > maxInt128) {
    throw new Error(`${name} must fit into int128`);
  }
}

function encodeInt128(value: bigint): Hex {
  assertInt128(value, "value");
  return numberToHex(BigInt.asUintN(128, value), { size: 16 });
}

export function encodePoolBalanceUpdate(delta0: bigint, delta1: bigint): Hex {
  assertInt128(delta0, "delta0");
  assertInt128(delta1, "delta1");
  return numberToHex(
    (BigInt.asUintN(128, delta0) << 128n) | BigInt.asUintN(128, delta1),
    {
      size: 32,
    },
  );
}

export interface EncodeSignedSwapMetaParameters {
  authorizedLocker?: Address;
  deadline: number;
  fee?: number;
  nonce: bigint;
}

export function encodeSignedSwapMeta(
  params: EncodeSignedSwapMetaParameters,
): Hex {
  const {
    authorizedLocker = "0x0000000000000000000000000000000000000000",
    deadline,
    fee = 0,
    nonce,
  } = params;

  if (!Number.isInteger(deadline) || deadline < 0 || deadline > 0xffffffff) {
    throw new Error("deadline must fit into uint32");
  }
  if (!Number.isInteger(fee) || fee < 0 || fee > 0xffffffff) {
    throw new Error("fee must fit into uint32");
  }

  if (typeof nonce !== "bigint") {
    throw new Error("nonce must be a bigint");
  }
  if (nonce < 0n || nonce > (1n << 64n) - 1n) {
    throw new Error("nonce must fit into uint64");
  }

  const lockerLow128 =
    hexToBigInt(getAddress(authorizedLocker)) & ((1n << 128n) - 1n);
  const meta =
    (BigInt(deadline) << 224n) |
    (BigInt(fee) << 192n) |
    (nonce << 128n) |
    lockerLow128;

  return numberToHex(meta, { size: 32 });
}

export function calldataSize(data: Hex): number {
  return size(data);
}
