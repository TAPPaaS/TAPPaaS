// go-public.spec.ts — Day 1's "Make it public": the DNS provider form refuses a
// provider the firewall does not know (a typo such as "cloudflair") and fills
// in Cloudflare's key with how to make its token; the Go public dialog names
// the domain and the environment, checks the provider and public DNS, shows
// the preview, and runs both steps with one Apply: the setting, then the
// reconcile, which previews again before it applies. Bugs it stands for: the
// generic option form of every modify flag, a typo saved as the provider.
// Fixtures: reads/ca-manager-provider-list-json.out, public-dns.json and
// jobs/environment-manager-{modify,reconcile}.*.
import { expect, test } from "@playwright/test";
import { Journal, atCapture, stopJobs } from "./journal.ts";

test.afterEach(({ request }) => stopJobs(request));

test("go public: the provider checked, one Apply runs the setting and the reconcile", async ({ page }) => {
  await atCapture(page);
  const journal = new Journal();
  await page.goto("/setup/day1");
  await page.getByRole("button", { name: /^pass Make it public/ }).click();

  // The form: the saved provider, Cloudflare's help, a typo refused.
  await expect(page.getByText("Saved: Cloudflare for hrossen.dk, with dns_cf_token.")).toBeVisible();
  const provider = page.getByRole("combobox", { name: "DNS provider" });
  await provider.selectOption("cloudflare");
  await expect(page.getByText("Zone → Zone → Read and Zone → DNS → Edit")).toBeVisible();
  await expect(page.getByRole("link", { name: /Cloudflare's API tokens page/ })).toHaveAttribute("href", "https://dash.cloudflare.com/profile/api-tokens");
  await provider.selectOption("other");
  await page.getByPlaceholder("dns_…").first().fill("cloudflair");
  await expect(page.getByText(/cloudflair is not a DNS provider the firewall knows: did you mean cloudflare\?/)).toBeVisible();
  await expect(page.getByRole("button", { name: "Save (never shown again)" })).toBeDisabled();

  // The dialog.
  await page.getByRole("button", { name: "Go public with the wildcard…" }).click();
  const d = page.getByRole("dialog", { name: "Go public: *.hrossen.dk" });
  await expect(d.getByText(/The names of rossen under hrossen\.dk get a certificate/)).toBeVisible();
  await expect(d.getByText("DNS provider saved: Cloudflare, with dns_cf_token.")).toBeVisible();
  await expect(d.getByText(/answer in public DNS with the firewall's address, 203\.0\.113\.190/)).toBeVisible();
  await expect(d.getByText("$ environment-manager modify rossen --dns-mode wildcard")).toBeVisible();
  await expect(d.getByText("$ environment-manager reconcile rossen --apply")).toBeVisible();
  await expect(d.getByText("rossen: nothing pending")).toBeVisible();
  await expect(d.getByRole("textbox")).toHaveCount(0); // no option form
  await d.getByRole("button", { name: "Apply", exact: true }).click();

  await expect(d.getByText(/Done: every route of rossen serves/)).toBeVisible({ timeout: 15_000 });
  await journal.calls("apply", ["environment-manager", "reconcile", "rossen"]);
  expect(journal.jobs().map((c) => `${c.kind} ${c.argv.join(" ")}`)).toEqual([
    "preview environment-manager reconcile rossen",
    "apply environment-manager modify rossen --dns-mode wildcard",
    "preview environment-manager reconcile rossen",
    "apply environment-manager reconcile rossen --apply",
  ]);
});
