/**
 * lib/ml-client.ts#mlLevelView — the ML call behind the privacy-level view.
 */
type Client = typeof import("@/lib/ml-client");

function load(): Client {
  process.env.NEXT_PUBLIC_ML_SERVICE_URL = "https://ml.test";
  process.env.ML_SERVICE_TOKEN = "tok";
  let mod: Client | undefined;
  jest.isolateModules(() => {
    // eslint-disable-next-line @typescript-eslint/no-require-imports
    mod = require("@/lib/ml-client") as Client;
  });
  return mod!;
}

const EVIDENCE = "22222222-2222-4333-8444-555555555555";

describe("mlLevelView", () => {
  const realFetch = global.fetch;
  beforeEach(() => {
    global.fetch = jest.fn().mockResolvedValue(new Response(new Uint8Array([1]), { status: 200 })) as unknown as typeof fetch;
  });
  afterAll(() => {
    global.fetch = realFetch;
  });

  const sent = () => (global.fetch as jest.Mock).mock.calls[0] as [string, RequestInit];

  it("asks the evidence level-view endpoint with the level, the viewer and the service token", async () => {
    const { mlLevelView } = load();
    const res = await mlLevelView(EVIDENCE, 2, "viewer@example.test");
    expect(res.status).toBe(200);
    const [url, init] = sent();
    const parsed = new URL(url);
    expect(parsed.origin + parsed.pathname).toBe(`https://ml.test/evidence/${EVIDENCE}/level-view`);
    expect(parsed.searchParams.get("level")).toBe("2");
    expect(parsed.searchParams.get("viewer")).toBe("viewer@example.test");
    const headers = new Headers(init.headers);
    expect(headers.get("authorization")).toBe("Bearer tok");
    expect(headers.get("range")).toBeNull();
    expect(init.cache).toBe("no-store");
  });

  it("forwards a byte range", async () => {
    const { mlLevelView } = load();
    await mlLevelView(EVIDENCE, 0, "v@x", { range: "bytes=0-1", ifRange: "etag" });
    const headers = new Headers(sent()[1].headers);
    expect(headers.get("range")).toBe("bytes=0-1");
    expect(headers.get("if-range")).toBe("etag");
  });

  it("refuses a level outside 0..3 without calling the service", async () => {
    const { mlLevelView, MLError } = load();
    for (const level of [-1, 4, 1.5, Number.NaN]) {
      await expect(mlLevelView(EVIDENCE, level, "v@x")).rejects.toBeInstanceOf(MLError);
    }
    expect(global.fetch).not.toHaveBeenCalled();
  });

  it("returns a 416 as is and throws MLError with the status otherwise", async () => {
    const { mlLevelView, MLError } = load();
    (global.fetch as jest.Mock).mockResolvedValueOnce(new Response(null, { status: 416 }));
    expect((await mlLevelView(EVIDENCE, 1, "v@x")).status).toBe(416);

    (global.fetch as jest.Mock).mockResolvedValueOnce(new Response("boom", { status: 503 }));
    const err = await mlLevelView(EVIDENCE, 1, "v@x").catch((e: unknown) => e);
    expect(err).toBeInstanceOf(MLError);
    expect((err as { status?: number }).status).toBe(503);

    (global.fetch as jest.Mock).mockRejectedValueOnce(new TypeError("fetch failed"));
    await expect(mlLevelView(EVIDENCE, 1, "v@x")).rejects.toBeInstanceOf(MLError);
  });
});
