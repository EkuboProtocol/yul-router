import { describe, expect, it } from "bun:test";
import { decodeFunctionData, size } from "viem";
import { toSdkHop } from "../scripts/generate-production-quotes.mjs";
import {
  encodePoolBalanceUpdate,
  encodeQuoteCalldata,
  encodeRoute,
  encodeRoutes,
  encodeSignedSwapMeta,
  generateCalldata,
  generateQuoteCalldata,
  MAX_HOP_LENGTH,
  MAX_LIMIT_ORDER_LEVEL,
  MAX_MULTIHOP_LENGTH,
  MIN_CALCULATED_AMOUNT_THRESHOLD,
  MIN_LIMIT_ORDER_LEVEL,
  YUL_ROUTER_ABI,
  YUL_ROUTER_ADDRESS,
} from "../src/index.js";

const token0 = "0x0000000000000000000000000000000000000000";
const token1 = "0x1111111111111111111111111111111111111111";
const token2 = "0x2222222222222222222222222222222222222222";
const extension = "0x3333333333333333333333333333333333333333";
const config =
  "0x0000000000000000000000000000000000000000000000000000000000000000";
const extensionConfig =
  "0x3333333333333333333333333333333333333333000000000000000000000000";

describe("encodeSignedSwapMeta", () => {
  it("encodes uint64 bigint nonces above the safe integer range exactly", () => {
    const nonce = 9_007_199_254_740_993n;
    const meta = encodeSignedSwapMeta({ deadline: 0, nonce });
    const decodedNonce = (BigInt(meta) >> 128n) & ((1n << 64n) - 1n);

    expect(decodedNonce).toBe(nonce);
  });

  it("rejects numeric nonce inputs at runtime", () => {
    const unsafeNumericNonce = Number(9_007_199_254_740_993n);

    expect(() =>
      encodeSignedSwapMeta({
        deadline: 0,
        nonce: unsafeNumericNonce as unknown as bigint,
      }),
    ).toThrow("nonce must be a bigint");
  });

  it("rejects bigint nonces outside uint64", () => {
    expect(() =>
      encodeSignedSwapMeta({ deadline: 0, nonce: -1n }),
    ).toThrow("nonce must fit into uint64");
    expect(() =>
      encodeSignedSwapMeta({ deadline: 0, nonce: 1n << 64n }),
    ).toThrow("nonce must fit into uint64");
  });
});

describe("encodeRoute", () => {
  it("encodes a selectorless core multihop route with explicit tokens", () => {
    const data = encodeRoute({
      specifiedToken: token0,
      calculatedToken: token2,
      specifiedAmount: 1_000_000n,
      calculatedAmountThreshold: 900_000n,
      hops: [
        { type: "core", poolKey: { token0, token1, config } },
        {
          type: "core",
          poolKey: { token0: token1, token1: token2, config },
          skipAhead: 3,
        },
      ],
    });

    expect(data.slice(0, 6)).toBe("0x0000");
  });

  it("encodes forwarded and wrapper hop types", () => {
    const data = encodeRoute({
      specifiedToken: token0,
      calculatedToken: token1,
      specifiedAmount: 1n,
      calculatedAmountThreshold: 1n,
      recipient: extension,
      hops: [
        { type: "wrapper", underlying: token0, wrapped: token2 },
        {
          type: "forwarded",
          forwardee: extension,
          poolKey: { token0: token1, token1: token2, config },
        },
      ],
    });

    expect(data.slice(0, 4)).toBe("0x01");
    expect(data).toContain("02");
    expect(data).toContain("01");
  });

  it("encodes opt-in partial fills in the swap control word", () => {
    const coreData = encodeRoute({
      specifiedToken: token0,
      calculatedToken: token1,
      specifiedAmount: 1n,
      calculatedAmountThreshold: false,
      hops: [
        {
          type: "core",
          poolKey: { token0, token1, config },
          skipAhead: 3,
          allowPartial: true,
        },
      ],
    });
    const forwardedData = encodeRoute({
      specifiedToken: token0,
      calculatedToken: token1,
      specifiedAmount: 1n,
      calculatedAmountThreshold: false,
      hops: [
        {
          type: "forwarded",
          forwardee: extension,
          poolKey: { token0, token1, config },
          allowPartial: true,
        },
      ],
    });

    expect(coreData.endsWith("80000003")).toBe(true);
    expect(forwardedData.endsWith("80000000")).toBe(true);
  });

  it("defaults forwarded hops to the pool extension", () => {
    const parameters = {
      specifiedToken: token0,
      calculatedToken: token1,
      specifiedAmount: 1n,
      calculatedAmountThreshold: false,
      hops: [
        {
          type: "forwarded",
          poolKey: { token0, token1, config: extensionConfig },
        },
      ],
    } as const;
    const inferred = encodeRoute(parameters);
    const explicit = encodeRoute({
      ...parameters,
      hops: [{ ...parameters.hops[0], forwardee: extension }],
    });

    expect(inferred).toBe(explicit);
  });

  it("requires a nonzero forward target", () => {
    expect(() =>
      encodeRoute({
        specifiedToken: token0,
        calculatedToken: token1,
        specifiedAmount: 1n,
        calculatedAmountThreshold: false,
        hops: [{ type: "forwarded", poolKey: { token0, token1, config } }],
      }),
    ).toThrow("forwardee or a nonzero pool extension");

    expect(() =>
      encodeRoute({
        specifiedToken: token0,
        calculatedToken: token1,
        specifiedAmount: 1n,
        calculatedAmountThreshold: false,
        hops: [
          {
            type: "forwarded",
            forwardee: "0x0000000000000000000000000000000000000000",
            poolKey: { token0, token1, config: extensionConfig },
          },
        ],
      }),
    ).toThrow("forwardee or a nonzero pool extension");
  });

  it("restricts partial fills to single-hop paths with nonzero amounts", () => {
    expect(() =>
      encodeRoute({
        specifiedToken: token0,
        calculatedToken: token1,
        specifiedAmount: -(1n << 127n),
        calculatedAmountThreshold: false,
        hops: [
          {
            type: "core",
            poolKey: { token0, token1, config },
            allowPartial: true,
          },
        ],
      }),
    ).not.toThrow();

    expect(() =>
      encodeRoute({
        specifiedToken: token0,
        calculatedToken: token2,
        specifiedAmount: 1n,
        calculatedAmountThreshold: false,
        hops: [
          {
            type: "core",
            poolKey: { token0, token1, config },
            allowPartial: true,
          },
          {
            type: "core",
            poolKey: { token0: token1, token1: token2, config },
          },
        ],
      }),
    ).toThrow("single-hop paths with a nonzero specifiedAmount");

    expect(() =>
      encodeRoute({
        specifiedToken: token0,
        calculatedToken: token1,
        specifiedAmount: 0n,
        calculatedAmountThreshold: false,
        hops: [
          {
            type: "core",
            poolKey: { token0, token1, config },
            allowPartial: true,
          },
        ],
      }),
    ).toThrow("single-hop paths with a nonzero specifiedAmount");
  });

  it("encodes signed exclusive swap hops with signed payload fields", () => {
    const meta = encodeSignedSwapMeta({
      authorizedLocker: extension,
      deadline: 1_800_000_000,
      fee: 123,
      nonce: 456n,
    });
    const minBalanceUpdate = encodePoolBalanceUpdate(
      MIN_CALCULATED_AMOUNT_THRESHOLD,
      MIN_CALCULATED_AMOUNT_THRESHOLD,
    );
    const signature = "0x123456";

    const data = encodeRoute({
      specifiedToken: token0,
      calculatedToken: token1,
      specifiedAmount: 1n,
      calculatedAmountThreshold: 1n,
      hops: [
        {
          type: "signedExclusiveSwap",
          poolKey: { token0, token1, config: extensionConfig },
          meta,
          minBalanceUpdate,
          signature,
        },
      ],
    });

    expect(data).toContain(`04${extension.slice(2).toLowerCase()}`);
    expect(data).toContain(meta.slice(2));
    expect(data).toContain(minBalanceUpdate.slice(2));
    expect(data.endsWith("00000003123456")).toBe(true);
  });

  it("requires a calculated amount threshold for exact-in routes", () => {
    expect(() =>
      encodeRoute({
        specifiedToken: token0,
        calculatedToken: token1,
        specifiedAmount: 1n,
        hops: [{ type: "core", poolKey: { token0, token1, config } }],
      }),
    ).toThrow("calculatedAmountThreshold is required");
  });

  it("requires a calculated amount threshold for exact-out routes", () => {
    expect(() =>
      encodeRoute({
        specifiedToken: token0,
        calculatedToken: token1,
        specifiedAmount: -1n,
        hops: [{ type: "core", poolKey: { token0, token1, config } }],
      }),
    ).toThrow("calculatedAmountThreshold is required");
  });

  it("encodes an explicit maximum input for exact-out routes", () => {
    const data = encodeRoute({
      specifiedToken: token0,
      calculatedToken: token1,
      specifiedAmount: -1n,
      calculatedAmountThreshold: -2n,
      hops: [{ type: "core", poolKey: { token0, token1, config } }],
    });

    expect(data).toStartWith(
      `0x0000${token0.slice(2)}${token1.slice(2)}fffffffffffffffffffffffffffffffe`,
    );
  });

  it("allows an explicit legacy unbounded threshold for exact-in routes", () => {
    const data = encodeRoute({
      specifiedToken: token0,
      calculatedToken: token1,
      specifiedAmount: 1n,
      calculatedAmountThreshold: false,
      hops: [{ type: "core", poolKey: { token0, token1, config } }],
    });

    expect(data).toStartWith(
      `0x0000${token0.slice(2)}${token1.slice(2)}00000000000000000000000000000000`,
    );
  });

  it("allows an explicit legacy unbounded threshold for exact-out routes", () => {
    const data = encodeRoute({
      specifiedToken: token0,
      calculatedToken: token1,
      specifiedAmount: -1n,
      calculatedAmountThreshold: false,
      hops: [{ type: "core", poolKey: { token0, token1, config } }],
    });

    expect(data).toStartWith(
      `0x0000${token0.slice(2)}${token1.slice(2)}80000000000000000000000000000000`,
    );
  });

  it("rejects oversized signed exclusive swap fields", () => {
    expect(() => encodeSignedSwapMeta({ deadline: -1, nonce: 0n })).toThrow(
      "deadline",
    );
    expect(() =>
      encodePoolBalanceUpdate(MIN_CALCULATED_AMOUNT_THRESHOLD - 1n, 0n),
    ).toThrow("delta0");
    expect(() =>
      encodeRoute({
        specifiedToken: token0,
        calculatedToken: token1,
        specifiedAmount: 1n,
        calculatedAmountThreshold: 1n,
        hops: [
          {
            type: "signedExclusiveSwap",
            forwardee: extension,
            poolKey: { token0, token1, config },
            meta: 1n << 256n,
            minBalanceUpdate: "0x00",
            signature: "0x",
          },
        ],
      }),
    ).toThrow("meta");
  });

  it("rejects disconnected hops", () => {
    expect(() =>
      encodeRoute({
        specifiedToken: token0,
        calculatedToken: token2,
        specifiedAmount: 1n,
        calculatedAmountThreshold: 1n,
        hops: [
          { type: "core", poolKey: { token0: token1, token1: token2, config } },
        ],
      }),
    ).toThrow("disconnected");
  });
});

describe("encodeQuoteCalldata", () => {
  it("wraps packed routes in the quote(bytes) entrypoint", () => {
    const parameters = {
      specifiedToken: token0,
      calculatedToken: token1,
      specifiedAmount: 1_000_000n,
      calculatedAmountThreshold: false,
      hops: [
        {
          type: "core",
          poolKey: { token0, token1, config },
          allowPartial: true,
        },
      ],
    } as const;
    const route = encodeRoute(parameters);
    const calldata = generateQuoteCalldata({
      specifiedToken: parameters.specifiedToken,
      calculatedToken: parameters.calculatedToken,
      calculatedAmountThreshold: parameters.calculatedAmountThreshold,
      multiHops: [
        {
          specifiedAmount: parameters.specifiedAmount,
          hops: parameters.hops,
        },
      ],
    });
    const decoded = decodeFunctionData({
      abi: YUL_ROUTER_ABI,
      data: calldata,
    });

    expect(calldata).toBe(encodeQuoteCalldata(route));
    expect(decoded.functionName).toBe("quote");
    expect(decoded.args[0]).toBe(route);
  });
});

describe("encodeRoutes", () => {
  it("rejects an omitted threshold for exact-in multi-hop routes", () => {
    expect(() =>
      encodeRoutes({
        specifiedToken: token0,
        calculatedToken: token1,
        multiHops: [
          {
            specifiedAmount: 1n,
            hops: [{ type: "core", poolKey: { token0, token1, config } }],
          },
        ],
      }),
    ).toThrow("calculatedAmountThreshold is required");
  });

  it("supports multiple independent multi-hop paths with a shared settlement token pair", () => {
    const data = encodeRoutes({
      specifiedToken: token0,
      calculatedToken: token2,
      calculatedAmountThreshold: 1n,
      recipient: extension,
      multiHops: [
        {
          specifiedAmount: 1n,
          hops: [{ type: "core", poolKey: { token0, token1: token2, config } }],
        },
        {
          specifiedAmount: 2n,
          hops: [
            { type: "core", poolKey: { token0, token1, config } },
            {
              type: "core",
              poolKey: { token0: token1, token1: token2, config },
            },
          ],
        },
      ],
    });

    expect(data.slice(0, 6)).toBe("0x0101");
    expect(
      generateCalldata({
        specifiedToken: token0,
        calculatedToken: token2,
        calculatedAmountThreshold: 1n,
        multiHops: [
          {
            specifiedAmount: 1n,
            hops: [
              { type: "core", poolKey: { token0, token1: token2, config } },
            ],
          },
        ],
      }),
    ).toBeDefined();
  });

  it("rejects mixed exact-in and exact-out paths", () => {
    expect(() =>
      encodeRoutes({
        specifiedToken: token0,
        calculatedToken: token1,
        calculatedAmountThreshold: 1n,
        multiHops: [
          {
            specifiedAmount: 1n,
            hops: [{ type: "core", poolKey: { token0, token1, config } }],
          },
          {
            specifiedAmount: -1n,
            hops: [{ type: "core", poolKey: { token0, token1, config } }],
          },
        ],
      }),
    ).toThrow("mixed exact-out / exact-in");
  });

  it("supports the maximum number of multi-hops", () => {
    const hop = { type: "core" as const, poolKey: { token0, token1, config } };

    expect(
      encodeRoutes({
        specifiedToken: token0,
        calculatedToken: token1,
        calculatedAmountThreshold: 1n,
        multiHops: Array.from({ length: MAX_MULTIHOP_LENGTH }, () => ({
          specifiedAmount: 1n,
          hops: [hop],
        })),
      }),
    ).toBeDefined();
  });

  it("supports the maximum number of hops per multi-hop", () => {
    const hop = { type: "core" as const, poolKey: { token0, token1, config } };

    expect(
      encodeRoutes({
        specifiedToken: token0,
        calculatedToken: token0,
        calculatedAmountThreshold: 1n,
        multiHops: [
          {
            specifiedAmount: 1n,
            hops: Array.from({ length: MAX_HOP_LENGTH }, () => hop),
          },
        ],
      }),
    ).toBeDefined();
  });

  it("rejects routes above the encoded complexity limits", () => {
    const hop = { type: "core" as const, poolKey: { token0, token1, config } };

    expect(() =>
      encodeRoutes({
        specifiedToken: token0,
        calculatedToken: token1,
        calculatedAmountThreshold: 1n,
        multiHops: Array.from({ length: MAX_MULTIHOP_LENGTH + 1 }, () => ({
          specifiedAmount: 1n,
          hops: [hop],
        })),
      }),
    ).toThrow("multiHops length");

    expect(() =>
      encodeRoutes({
        specifiedToken: token0,
        calculatedToken: token1,
        calculatedAmountThreshold: 1n,
        multiHops: [
          {
            specifiedAmount: 1n,
            hops: Array.from({ length: MAX_HOP_LENGTH + 1 }, () => hop),
          },
        ],
      }),
    ).toThrow("hops");
  });
});

describe("deadline", () => {
  const base = {
    specifiedToken: token0,
    calculatedToken: token1,
    specifiedAmount: 1_000n,
    calculatedAmountThreshold: 900n,
    hops: [{ type: "core" as const, poolKey: { token0, token1, config } }],
  };
  // flags, multi-hop count, two tokens and the threshold.
  const headerLength = 2 + 20 + 20 + 16;

  it("leaves routes without a deadline unchanged", () => {
    const withoutRecipient = encodeRoute(base);
    const withRecipient = encodeRoute({ ...base, recipient: extension });

    expect(withoutRecipient.slice(0, 4)).toBe("0x00");
    expect(withRecipient.slice(0, 4)).toBe("0x01");
    expect(size(withRecipient) - size(withoutRecipient)).toBe(20);
  });

  it("appends a uint32 deadline after the optional recipient", () => {
    const plain = encodeRoute({ ...base, recipient: extension });
    const data = encodeRoute({
      ...base,
      recipient: extension,
      deadline: 0x01020304,
    });
    const at = 2 + 2 * (headerLength + 20);

    expect(data.slice(0, 4)).toBe("0x03");
    expect(data.slice(at, at + 8)).toBe("01020304");
    expect(`0x01${data.slice(4, at)}${data.slice(at + 8)}`).toBe(plain);
  });

  it("appends a deadline directly after the header without a recipient", () => {
    const plain = encodeRoute(base);
    const data = encodeRoute({ ...base, deadline: 0 });
    const at = 2 + 2 * headerLength;

    expect(data.slice(0, 4)).toBe("0x02");
    expect(data.slice(at, at + 8)).toBe("00000000");
    expect(`0x00${data.slice(4, at)}${data.slice(at + 8)}`).toBe(plain);
  });

  it("carries the deadline into quote calldata", () => {
    const route = encodeRoute({ ...base, deadline: 1_900_000_000 });
    const calldata = generateQuoteCalldata({
      specifiedToken: base.specifiedToken,
      calculatedToken: base.calculatedToken,
      calculatedAmountThreshold: base.calculatedAmountThreshold,
      deadline: 1_900_000_000,
      multiHops: [{ specifiedAmount: base.specifiedAmount, hops: base.hops }],
    });

    expect(calldata).toBe(encodeQuoteCalldata(route));
  });

  it("rejects deadlines outside uint32", () => {
    for (const deadline of [-1, 0x100000000, 1.5, Number.NaN]) {
      expect(() => encodeRoute({ ...base, deadline })).toThrow(
        "deadline must fit into uint32",
      );
    }
  });
});

describe("limit orders hop", () => {
  const book = { forwardee: extension, token0: token1, token1: token2 };
  const shared = {
    specifiedToken: token2,
    calculatedToken: token1,
    calculatedAmountThreshold: false,
  } as const;

  it("encodes the forwardee, both tokens, both levels and the flags after hop type 3", () => {
    const data = encodeRoute({
      ...shared,
      specifiedAmount: 5n,
      hops: [{ type: "limitOrders", ...book, startLevel: -2, limitLevel: 70000 }],
    });

    // header (58 bytes), specified amount (16), hop count (1), then the hop
    const hop = data.slice(2 + 75 * 2);
    expect(hop).toBe(
      [
        "03",
        extension.slice(2),
        token1.slice(2),
        token2.slice(2),
        "fffffe",
        "011170",
        "00",
      ].join(""),
    );
    expect(size(`0x${hop}`)).toBe(68);
  });

  it("encodes the extreme levels as two's complement int24", () => {
    const data = encodeRoute({
      ...shared,
      specifiedAmount: 5n,
      hops: [
        {
          type: "limitOrders",
          ...book,
          startLevel: MIN_LIMIT_ORDER_LEVEL,
          limitLevel: MAX_LIMIT_ORDER_LEVEL,
        },
      ],
    });

    expect(MIN_LIMIT_ORDER_LEVEL).toBe(-887228);
    expect(MAX_LIMIT_ORDER_LEVEL).toBe(887228);
    expect(data.endsWith("f276440d89bc00")).toBe(true);
  });

  it("sets flag bit 0 for an opt-in partial fill", () => {
    const data = encodeRoute({
      ...shared,
      specifiedAmount: 5n,
      hops: [
        {
          type: "limitOrders",
          ...book,
          startLevel: 0,
          limitLevel: 1,
          allowPartial: true,
        },
      ],
    });

    expect(data.endsWith("00000000000101")).toBe(true);
  });

  it("restricts partial fills to single-hop paths with nonzero amounts", () => {
    const partial = {
      type: "limitOrders",
      ...book,
      startLevel: 0,
      limitLevel: 1,
      allowPartial: true,
    } as const;

    expect(() =>
      encodeRoute({
        specifiedToken: token2,
        calculatedToken: token0,
        calculatedAmountThreshold: false,
        specifiedAmount: 5n,
        hops: [partial, { type: "core", poolKey: { token0, token1, config } }],
      }),
    ).toThrow("single-hop paths with a nonzero specifiedAmount");

    expect(() =>
      encodeRoute({ ...shared, specifiedAmount: 0n, hops: [partial] }),
    ).toThrow("single-hop paths with a nonzero specifiedAmount");
  });

  it("connects to the hops before and after it", () => {
    const data = encodeRoute({
      specifiedToken: token0,
      calculatedToken: token2,
      calculatedAmountThreshold: 1n,
      specifiedAmount: 5n,
      hops: [
        { type: "core", poolKey: { token0, token1, config } },
        // pays token1, the book's token0, so the take fills bids downwards
        { type: "limitOrders", ...book, startLevel: 3, limitLevel: -3 },
      ],
    });
    expect(size(data)).toBe(58 + 17 + 89 + 68);

    expect(() =>
      encodeRoute({
        specifiedToken: token0,
        calculatedToken: token2,
        calculatedAmountThreshold: 1n,
        specifiedAmount: 5n,
        hops: [{ type: "limitOrders", ...book, startLevel: 3, limitLevel: -3 }],
      }),
    ).toThrow("pool hop is disconnected");
  });

  it("rejects a level window that runs against the direction of the take", () => {
    const hops = (startLevel: number, limitLevel: number) =>
      [{ type: "limitOrders", ...book, startLevel, limitLevel }] as const;

    // exact input of the book's token1 receives its token0: asks, upwards
    expect(() =>
      encodeRoute({ ...shared, specifiedAmount: 5n, hops: hops(1, 0) }),
    ).toThrow("startLevel <= limitLevel");
    // exact output of the book's token1 receives it: bids, downwards
    expect(() =>
      encodeRoute({ ...shared, specifiedAmount: -5n, hops: hops(0, 1) }),
    ).toThrow("startLevel >= limitLevel");
    expect(() =>
      encodeRoute({ ...shared, specifiedAmount: -5n, hops: hops(1, 0) }),
    ).not.toThrow();
    // a single level is a valid window in both directions
    expect(() =>
      encodeRoute({ ...shared, specifiedAmount: 5n, hops: hops(4, 4) }),
    ).not.toThrow();
    expect(() =>
      encodeRoute({ ...shared, specifiedAmount: -5n, hops: hops(4, 4) }),
    ).not.toThrow();
  });

  it("rejects levels outside the book's range and non-integer levels", () => {
    const withLevels = (startLevel: number, limitLevel: number) => () =>
      encodeRoute({
        ...shared,
        specifiedAmount: 5n,
        hops: [{ type: "limitOrders", ...book, startLevel, limitLevel }],
      });

    expect(withLevels(MIN_LIMIT_ORDER_LEVEL - 1, 0)).toThrow("startLevel must be an integer");
    expect(withLevels(0, MAX_LIMIT_ORDER_LEVEL + 1)).toThrow("limitLevel must be an integer");
    expect(withLevels(0.5, 1)).toThrow("startLevel must be an integer");
    expect(withLevels(0, Number.NaN)).toThrow("limitLevel must be an integer");
  });

  it("rejects unsorted tokens and a zero forwardee", () => {
    expect(() =>
      encodeRoute({
        ...shared,
        specifiedAmount: 5n,
        hops: [
          {
            type: "limitOrders",
            forwardee: extension,
            token0: token2,
            token1,
            startLevel: 0,
            limitLevel: 1,
          },
        ],
      }),
    ).toThrow("poolKey tokens must be sorted");

    expect(() =>
      encodeRoute({
        ...shared,
        specifiedAmount: 5n,
        hops: [
          {
            type: "limitOrders",
            forwardee: token0,
            token0: token1,
            token1: token2,
            startLevel: 0,
            limitLevel: 1,
          },
        ],
      }),
    ).toThrow("limit orders hop needs a nonzero forwardee");
  });
});

describe("production quote route node conversion", () => {
  const limitOrdersAddress = "0x4595274Bb18Aaa81FEFCF9e4dbCB018dd0D4b05A";
  const adapterAddress = "0x4444444444444444444444444444444444444444";

  it("converts limit_orders route nodes into limitOrders SDK hops", () => {
    const hop = toSdkHop({
      limit_orders: {
        forwardee: limitOrdersAddress,
        token0: token1,
        token1: token2,
        start_level: -12,
        limit_level: 8,
        allow_partial: true,
      },
    });

    expect(hop).toEqual({
      type: "limitOrders",
      forwardee: limitOrdersAddress,
      token0: token1,
      token1: token2,
      startLevel: -12,
      limitLevel: 8,
      allowPartial: true,
    });

    expect(
      toSdkHop({
        limit_orders: {
          forwardee: limitOrdersAddress,
          token0: token1,
          token1: token2,
          start_level: 5,
          limit_level: 0,
        },
      }),
    ).toEqual({
      type: "limitOrders",
      forwardee: limitOrdersAddress,
      token0: token1,
      token1: token2,
      startLevel: 5,
      limitLevel: 0,
      allowPartial: false,
    });

    const encoded = encodeRoute({
      specifiedToken: token2,
      calculatedToken: token1,
      specifiedAmount: 100n,
      calculatedAmountThreshold: 1n,
      hops: [hop],
    });
    expect(encoded).toBe(
      encodeRoute({
        specifiedToken: token2,
        calculatedToken: token1,
        specifiedAmount: 100n,
        calculatedAmountThreshold: 1n,
        hops: [
          {
            type: "limitOrders",
            forwardee: limitOrdersAddress,
            token0: token1,
            token1: token2,
            startLevel: -12,
            limitLevel: 8,
            allowPartial: true,
          },
        ],
      }),
    );
  });

  it("passes forwardee and allowPartial on swap route nodes", () => {
    expect(
      toSdkHop({
        swap: {
          type: "core",
          pool_key: { token0, token1, config },
          sqrt_ratio_limit: "18446744073709551616",
          skip_ahead: 2,
          allow_partial: true,
        },
      }),
    ).toEqual({
      type: "core",
      poolKey: { token0, token1, config },
      sqrtRatioLimit: 18446744073709551616n,
      skipAhead: 2,
      allowPartial: true,
    });

    expect(
      toSdkHop({
        swap: {
          type: "forwarded",
          forwardee: adapterAddress,
          pool_key: { token0, token1, config: extensionConfig },
          sqrt_ratio_limit: "0",
          skip_ahead: 0,
          allow_partial: true,
        },
      }),
    ).toEqual({
      type: "forwarded",
      forwardee: adapterAddress,
      poolKey: { token0, token1, config: extensionConfig },
      sqrtRatioLimit: 0n,
      skipAhead: 0,
      allowPartial: true,
    });

    expect(
      toSdkHop({
        swap: {
          type: "forwarded",
          pool_key: { token0, token1, config: extensionConfig },
          sqrt_ratio_limit: "0",
          skip_ahead: 1,
        },
      }),
    ).toEqual({
      type: "forwarded",
      forwardee: extension,
      poolKey: { token0, token1, config: extensionConfig },
      sqrtRatioLimit: 0n,
      skipAhead: 1,
      allowPartial: false,
    });
  });

  it("converts wrapped_token nodes and rejects unknown route nodes", () => {
    expect(
      toSdkHop({
        wrapped_token: {
          underlying: token0,
          wrapped: token1,
        },
      }),
    ).toEqual({
      type: "wrapper",
      underlying: token0,
      wrapped: token1,
    });

    expect(() => toSdkHop({})).toThrow("unknown quote route node");
    expect(() =>
      toSdkHop({
        swap: {
          type: "unknown",
          pool_key: { token0, token1, config },
          sqrt_ratio_limit: "0",
          skip_ahead: 0,
        },
      }),
    ).toThrow("unsupported quote swap type: unknown");
  });
});
