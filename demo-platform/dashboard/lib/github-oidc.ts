import { createPublicKey, verify as verifySignature } from "node:crypto";

const JWKS_URL = "https://token.actions.githubusercontent.com/.well-known/jwks";
const JWKS_TTL_MS = 10 * 60 * 1000;

interface GithubJwk extends JsonWebKey {
  [key: string]: unknown;
  kid?: string;
  use?: string;
  alg?: string;
}

interface GithubJwks {
  keys: GithubJwk[];
}

export interface GithubActionsClaims {
  repository: string;
  ref: string;
  ref_type: string;
  sub: string;
  [claim: string]: unknown;
}

export interface GithubActionsTokenOptions {
  audience: string;
  now?: number;
  fetchJwks?: (force?: boolean) => Promise<GithubJwk[]>;
}

let cachedJwks: { keys: GithubJwk[]; fetchedAt: number } | null = null;

async function loadJwks(force = false): Promise<GithubJwk[]> {
  if (!force && cachedJwks && Date.now() - cachedJwks.fetchedAt < JWKS_TTL_MS) {
    return cachedJwks.keys;
  }

  const response = await fetch(JWKS_URL, { signal: AbortSignal.timeout(5000) });
  if (!response.ok) throw new Error("GitHub OIDC key service unavailable");
  const body = (await response.json()) as GithubJwks;
  if (!Array.isArray(body.keys)) throw new Error("invalid GitHub OIDC key set");
  cachedJwks = { keys: body.keys, fetchedAt: Date.now() };
  return body.keys;
}

function decodeJson(segment: string): Record<string, unknown> | null {
  if (!/^[A-Za-z0-9_-]+$/.test(segment)) return null;
  try {
    const value = JSON.parse(Buffer.from(segment, "base64url").toString("utf8"));
    return value && typeof value === "object" && !Array.isArray(value) ? value : null;
  } catch {
    return null;
  }
}

function audienceMatches(value: unknown, expected: string): boolean {
  return value === expected || (Array.isArray(value) && value.includes(expected));
}

export async function verifyGithubActionsToken(
  token: string,
  options: GithubActionsTokenOptions,
): Promise<GithubActionsClaims | null> {
  const parts = token.split(".");
  const [encodedHeader, encodedPayload, encodedSignature] = parts;
  if (!encodedHeader || !encodedPayload || !encodedSignature || parts.length !== 3 || !options.audience) {
    return null;
  }

  const header = decodeJson(encodedHeader);
  const payload = decodeJson(encodedPayload);
  if (!header || !payload || header.alg !== "RS256" || typeof header.kid !== "string" || !header.kid) {
    return null;
  }
  if (!/^[A-Za-z0-9_-]+$/.test(encodedSignature)) return null;

  const fetchJwks = options.fetchJwks ?? loadJwks;
  let keys = await fetchJwks();
  let jwk = keys.find((key) => key.kid === header.kid && key.kty === "RSA" && key.use !== "enc");
  if (!jwk) {
    keys = await fetchJwks(true);
    jwk = keys.find((key) => key.kid === header.kid && key.kty === "RSA" && key.use !== "enc");
  }
  if (!jwk) return null;

  let validSignature = false;
  try {
    const key = createPublicKey({ key: jwk, format: "jwk" });
    validSignature = verifySignature(
      "RSA-SHA256",
      Buffer.from(`${encodedHeader}.${encodedPayload}`),
      key,
      Buffer.from(encodedSignature, "base64url"),
    );
  } catch {
    return null;
  }
  if (!validSignature) return null;

  const now = options.now ?? Math.floor(Date.now() / 1000);
  if (
    payload.iss !== "https://token.actions.githubusercontent.com" ||
    !audienceMatches(payload.aud, options.audience) ||
    typeof payload.exp !== "number" ||
    payload.exp <= now ||
    (payload.nbf !== undefined && (typeof payload.nbf !== "number" || payload.nbf > now + 60)) ||
    (payload.iat !== undefined && (typeof payload.iat !== "number" || payload.iat > now + 60)) ||
    payload.ref_type !== "branch" ||
    typeof payload.repository !== "string" ||
    typeof payload.ref !== "string" ||
    payload.sub !== `repo:${payload.repository}:ref:${payload.ref}`
  ) {
    return null;
  }

  return payload as GithubActionsClaims;
}
