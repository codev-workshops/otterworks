import { describe, expect, it } from "vitest";
import { branchTenantId } from "@/lib/util";

describe("branchTenantId", () => {
  it.each([
    ["workshop-Alice", "", "alice"],
    ["demo-jane.doe", "", "jane-doe"],
    ["workshop/Example Name", "gtm", "gtm-example-name"],
    ["demo-Long", "prefix", "prefix-long"],
  ])("maps %s with prefix %s to %s", (branch, prefix, expected) => {
    expect(branchTenantId(branch, prefix)).toBe(expected);
  });
});
