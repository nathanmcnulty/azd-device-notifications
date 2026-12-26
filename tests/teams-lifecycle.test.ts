import { HttpRequest } from "@azure/functions";
import { expect, it, vi } from "vitest";
import { ManagedIdentityTeamsBot } from "../src/bot.js";
import { loadRoutingConfig } from "../src/routing.js";
import { runSyntheticDeliveryProof } from "../src/synthetic.js";
import { installationTime } from "../src/teams-installation.js";
import { conversationFixture, owner, tenant } from "./conversation-fixture.js";
import { createTestTeamsApp } from "./teams-app-fixture.js";

const appId = "33333333-3333-4333-8333-333333333333";
const routing = loadRoutingConfig(JSON.stringify({
  monitoredUserIds: [owner],
  events: {
    deviceRegistered: { user: ["teamsDm"], admin: [] },
    deviceEnrolled: { user: [], admin: [] },
    deviceNoncompliant: { user: [], admin: [] }
  }
}));

function fixture() {
  const { state, history, repository } = conversationFixture();
  const sdk = createTestTeamsApp();
  const deny = vi.fn((): never => { throw new Error("Unexpected external operation"); });
  const log = vi.fn();
  const logger = { info: log, warn: log, error: log };
  const bot = new ManagedIdentityTeamsBot(appId, tenant, repository(), logger, sdk.app);

  async function callback(id: string, action: string | undefined, timestamp: unknown, type = "installationUpdate") {
    const body = {
      type, action, timestamp, channelId: "msteams", channelData: { tenant: { id: tenant } },
      from: { id: "fixture-user", aadObjectId: owner, name: "private-name" },
      recipient: { id: "fixture-bot-" + id },
      conversation: { id, conversationType: "personal", tenantId: tenant, isGroup: false },
      serviceUrl: "fixture-transport", text: "private-content"
    };
    const response = await bot.handle(new HttpRequest({
      url: "https://example.invalid/messages", method: "POST", body: { string: JSON.stringify(body) }
    }));
    expect(response.status).toBe(200);
  }

  async function phase(id?: string) {
    const repo = repository();
    const reference = await repo.getConversation(owner);
    if (id) expect(reference).toMatchObject({ conversation: { id } });
    else expect(reference).toBeUndefined();
    const before = sdk.sent.length;
    const result = await runSyntheticDeliveryProof(
      { eventType: "deviceRegistered", testUser: { id: owner } },
      {
        bot, history: repo, logger, routing, adminEmails: [],
        graph: { pages: deny, post: deny }, fetcher: deny,
        environment: { name: "fixture", tenantId: tenant, subscriptionId: appId, resourceGroup: "fixture" }
      },
      false, new Date("2026-01-01T00:00:00Z")
    );
    expect(result.status).toBe(id ? 200 : 502);
    expect(result.jsonBody.summary).toMatchObject({ selectedRoutes: 1 });
    expect((result.jsonBody.summary as { routes: unknown[] }).routes).toEqual([
      { audience: "user", transport: "teamsDm", status: id ? "delivered" : "reviewRequired" }
    ]);
    expect(sdk.sent.length - before).toBe(id ? 1 : 0);
    const attempt = result.jsonBody.testCard as { marker: string };
    expect(attempt).toEqual({
      marker: expect.stringMatching(/^[0-9a-f]{32}$/),
      providerAcknowledgement: id ? "acknowledged" : "unconfirmed",
      recipientReceipt: "unverified"
    });
    expect(JSON.stringify([log.mock.calls, [...state.rows.values()], [...history.rows.values()]])).not.toContain(attempt.marker);
    expect(JSON.stringify(sdk.sent.slice(before)).split(attempt.marker)).toHaveLength(id ? 2 : 1);
    if (id) {
      expect(sdk.sent.at(-1)).toMatchObject({
        conversationId: id, serviceUrl: "fixture-transport",
        activity: { from: { id: "fixture-bot-" + id }, conversation: { id } }
      });
      const card = sdk.sent.at(-1)!.activity as { attachments: { content: { body: { text: string }[] } }[] };
      expect(card.attachments[0].content.body[0].text).toBe("[TEST] Device registered");
    }
    // The internal delivery log carries the existing environment contract.
    // The response and history rows do not expose environment identifiers.
    const publicData = JSON.stringify([result.jsonBody, [...history.rows.values()]]);
    expect(publicData).not.toContain(tenant);
    expect(publicData).not.toContain(appId);
    const receipt = publicData + JSON.stringify(log.mock.calls);
    for (const value of [owner, "fixture-user", "fixture-conversation", "fixture-bot", "fixture-transport", "private-"]) {
      expect(receipt).not.toContain(value);
    }
    expect(deny).not.toHaveBeenCalled();
  }

  return { state, history, callback, phase };
}

const A = "fixture-conversation-A";
const B = "fixture-conversation-B";
const t1 = "2026-01-01T00:00:01Z";
const t2 = "2026-01-01T00:00:02Z";
const t3 = "2026-01-01T00:00:03Z";
const t4 = "2026-01-01T00:00:04Z";

it("keeps stale messages out of all eight personal lifecycle and paused proof phases", async () => {
  const { state, history, callback, phase } = fixture();
  await phase();
  await callback(A, "add", t2);
  expect(state.rows.get(owner)!.value).not.toContain("private-");
  await phase(A);
  await callback(A, "remove", t3);
  expect(state.rows.get(owner)!.value).not.toContain("fixture-");
  await phase();
  await callback(A, undefined, t1, "message");
  await phase();
  await callback(A, "remove", t3);
  await callback(B, "add", t4);
  await phase(B);
  await callback(A, "remove", t3);
  await phase(B);
  await callback(A, undefined, t1, "message");
  await phase(B);
  await callback(A, "remove", t3);
  await phase(B);
  expect(state.version).toBe(3);
  expect([...history.rows.values()].map(row => row.status)).toEqual([
    "sendStarted", "delivered", "sendStarted", "sendStarted", "delivered", "delivered", "delivered", "delivered"
  ]);
});

it("blocks stale adds across removal, reinstall and reuse of the same conversation ID", async () => {
  const { state, callback, phase } = fixture();
  await callback(A, "remove", t2);
  await callback(A, "add", t1);
  await callback(A, "add", t2);
  await phase();
  await callback(A, "add", t3);
  await callback(A, "remove", t2);
  await callback(B, "add", t2);
  await callback(A, "add", t3);
  await phase(A);
  await callback(A, "remove", t3);
  await callback(A, "add", t3);
  await phase();
  await callback(A, "add", t4);
  await callback(A, "remove", t3);
  await phase(A);
  expect(state.version).toBe(4);
});

it("ignores unrelated, ambiguous and malformed callbacks even when they arrive later", async () => {
  const { state, callback, phase } = fixture();
  await callback(A, "add", t1, "message");
  await callback(A, "add", t1, "conversationUpdate");
  await callback(A, undefined, t1);
  await callback(A, "upgrade", t1);
  await callback(A, "unknown", t1);
  expect(state.version).toBe(0);
  await callback(B, "add", t2);
  for (const invalid of [undefined, null, 1, {}, "tomorrow", "2026-02-30T00:00:01Z", "2026-01-01T00:00:05"]) {
    await callback(A, "add", invalid);
    await callback(B, "remove", invalid);
  }
  await callback(A, "add", t4, "message");
  await callback(B, "remove", t4, "message");
  expect(state.version).toBe(1);
  await phase(B);
});

it("compares UTC fractional seconds without rounding and accepts an SDK Date", async () => {
  const { callback, phase } = fixture();
  expect(installationTime(new Date(t1))).toBe(installationTime(t1));
  expect(installationTime(new Date(NaN))).toBeUndefined();
  await callback(A, "add", "2026-01-01T00:00:01.0000001Z");
  await callback(B, "add", "2026-01-01T00:00:01.0000002+00:00");
  await callback(A, "add", "2026-01-01T00:00:01.0000001Z");
  await phase(B);
});

it.each([[A, B], [B, A]])("withholds %s and %s added at the same instant until a newer add", async (first, second) => {
  const { state, callback, phase } = fixture();
  await callback(first, "add", t2);
  await callback(first, "add", "2026-01-01T00:00:02.0000000+00:00");
  expect(state.version).toBe(1);
  await phase(first);

  await callback(second, "add", t2);
  expect(JSON.parse(state.rows.get(owner)!.value!)).toEqual({ tenantId: tenant, latestAt: installationTime(t2) });
  await phase();
  await callback(second, "add", t2);
  await callback(first, "add", t2);
  await callback(second, "remove", t2);
  await callback(first, "add", t1);
  await callback(first, undefined, t4, "message");
  expect(state.version).toBe(2);
  await phase();

  await callback(first, "remove", t3);
  await callback(second, "add", t3);
  await phase();
  await callback(second, "add", t4);
  await callback(first, "add", t2);
  await callback(second, "remove", t2);
  await phase(second);
  expect(state.version).toBe(4);
});

it("retains a later removal time when delayed evidence conflicts with the active add", async () => {
  const { callback, phase } = fixture();
  await callback(A, "add", t1);
  await callback("unrelated", "remove", t3);
  await callback(B, "add", t1);
  await callback(B, "add", t2);
  await phase();
  await callback(B, "add", t4);
  await phase(B);
});
