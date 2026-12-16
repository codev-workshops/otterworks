import { generateKeyPairSync, sign } from "node:crypto";
import { describe, expect, it, vi } from "vitest";
import { verifyGithubActionsToken } from "@/lib/github-oidc";

const now = 1_700_000_000;
const { privateKey, publicKey } = generateKeyPairSync("rsa", { modulusLength: 2048 });
const jwk = {
  ...publicKey.export({ format: "jwk" }),
  kid: "test-key",
  use: "sig",
  alg: "RS256",
};

function encode(value: unknown): string {
  return Buffer.from(JSON.stringify(value)).toString("base64url");
}

function token(
  claims: Record<string, unknown> = {},
  header: Record<string, unknown> = { alg: "RS256", kid: "test-key" },
): string {
  const payload = {
    iss: "https://token.actions.githubusercontent.com",
    aud: "otterworks-demo-ops",
    exp: now + 600,
    iat: now - 30,
    nbf: now - 30,
    repository: "owner/repo",
    ref: "refs/heads/workshop-alice",
    ref_type: "branch",
    sub: "repo:owner/repo:ref:refs/heads/workshop-alice",
    ...claims,
  };
  const signingInput = `${encode(header)}.${encode(payload)}`;
  const signature = sign("RSA-SHA256", Buffer.from(signingInput), privateKey).toString("base64url");
  return `${signingInput}.${signature}`;
}

const fetchJwks = vi.fn(async () => [jwk]);

describe("verifyGithubActionsToken", () => {
  it("accepts a valid signed GitHub Actions token", async () => {
    const claims = await verifyGithubActionsToken(token(), {
      audience: "otterworks-demo-ops",
      now,
      fetchJwks,
    });

    expect(claims?.repository).toBe("owner/repo");
    expect(claims?.ref).toBe("refs/heads/workshop-alice");
  });

  it.each([
    ["wrong audience", { aud: "other-audience" }],
    ["wrong issuer", { iss: "https://example.com" }],
    ["expired", { exp: now }],
    ["mismatched subject", { sub: "repo:other/repo:ref:refs/heads/workshop-alice" }],
    ["tag ref type", { ref: "refs/tags/v1", ref_type: "tag", sub: "repo:owner/repo:ref:refs/tags/v1" }],
  ])("rejects %s", async (_name, claims) => {
    await expect(
      verifyGithubActionsToken(token(claims), {
        audience: "otterworks-demo-ops",
        now,
        fetchJwks,
      }),
    ).resolves.toBeNull();
  });

  it.each(["none", "HS256"])("rejects %s algorithm", async (alg) => {
    await expect(
      verifyGithubActionsToken(token({}, { alg, kid: "test-key" }), {
        audience: "otterworks-demo-ops",
        now,
        fetchJwks,
      }),
    ).resolves.toBeNull();
  });

  it("rejects a token with an unknown key after one forced refresh", async () => {
    const unknownKey = vi.fn(async () => [{ ...jwk, kid: "different-key" }]);

    await expect(
      verifyGithubActionsToken(token(), {
        audience: "otterworks-demo-ops",
        now,
        fetchJwks: unknownKey,
      }),
    ).resolves.toBeNull();
    expect(unknownKey).toHaveBeenCalledTimes(2);
    expect(unknownKey).toHaveBeenNthCalledWith(1);
    expect(unknownKey).toHaveBeenNthCalledWith(2, true);
  });
});
