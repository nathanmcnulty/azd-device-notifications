import { HttpRequest, InvocationContext } from "@azure/functions";
import { describe, expect, it, vi } from "vitest";
import { PermanentDeliveryError, type DeliveryReservation, type NotificationHistoryRepository } from "../src/domain.js";
import { loadRoutingConfig } from "../src/routing.js";
import type { DeliverySummary, TestCardAttempt } from "../src/delivery.js";
import { runSyntheticDeliveryProof, syntheticDeliveryEndpoint, type SyntheticDeliveryResponse } from "../src/synthetic.js";

class ProofHistory implements NotificationHistoryRepository {
  private sequence = 0;
  async reserveDelivery(): Promise<DeliveryReservation> { return { status: "reserved", etag: String(++this.sequence) }; }
  async markDeliveryStarted(_key: string, etag: string) { return etag; }
  async releaseDelivery() {}
  async completeDelivery() {}
}

const logger = { info() {}, warn() {}, error() {} };
const graph = { async *pages<T>() { yield [] as T[]; }, async post() {} };
const environment = {
  name: "test", tenantId: "11111111-1111-4111-8111-111111111111",
  subscriptionId: "22222222-2222-4222-8222-222222222222", resourceGroup: "rg-device-notifications-test"
};
const emptyEvents = {
  deviceRegistered: { user: [] as never[], admin: [] as never[] },
  deviceEnrolled: { user: [] as never[], admin: [] as never[] },
  deviceNoncompliant: { user: [] as never[], admin: [] as never[] }
};

describe("synthetic delivery proof", () => {
  it("refuses proof after collection is enabled without dispatching", async () => {
    const fetcher = vi.fn();
    const response = await runSyntheticDeliveryProof({
      eventType: "deviceRegistered",
      testUser: { id: "00000000-0000-0000-0000-000000000000", upn: "", email: "", displayName: "Device notification test user" }
    }, {
      graph, bot: { async sendToEntraUser() {} }, history: new ProofHistory(), logger,
      routing: loadRoutingConfig(JSON.stringify({ events: emptyEvents })), adminEmails: [], fetcher, environment
    }, true);
    expect(response).toMatchObject({ status: 409, jsonBody: { success: false, eventType: "deviceRegistered", status: "refused" } });
    expect(fetcher).not.toHaveBeenCalled();
    expect(response.jsonBody).not.toHaveProperty("testCard");
  });

  it("proves a selected route through the actual dispatcher", async () => {
    const fetcher = vi.fn(async (_input: string | URL | Request, _init?: RequestInit) => new Response(undefined, { status: 202 }));
    const routing = loadRoutingConfig(JSON.stringify({
      events: { ...emptyEvents, deviceRegistered: { user: [], admin: ["teamsWebhook"] } }
    }));
    const response = await runSyntheticDeliveryProof({
      eventType: "deviceRegistered",
      testUser: { id: "00000000-0000-0000-0000-000000000000", upn: "", email: "", displayName: "Device notification test user" }
    }, {
      graph, bot: { async sendToEntraUser() {} }, history: new ProofHistory(), logger, routing,
      adminEmails: [], webhookUrl: "https://example.invalid/workflow", fetcher, environment
    }, false, new Date("2026-08-22T12:00:00.000Z"));
    expect(response).toMatchObject({
      status: 200,
      jsonBody: {
        success: true,
        eventType: "deviceRegistered",
        summary: { selectedRoutes: 1, deliveredRoutes: 1, unavailableRoutes: 0,
          routes: [{ audience: "admin", transport: "teamsWebhook", status: "delivered" }] }
      }
    });
    const payload = JSON.parse(String(fetcher.mock.calls[0][1]?.body));
    const card = payload.attachments[0].content;
    expect(card.body[0].text).toBe("[TEST] Device registered");
    expect(card.actions).toEqual([]);
    const observation: Observation = { card, transport: "teamsWebhook", source: "machine" };
    expect(matchesOneWitness(response, [observation])).toBe(false);
    expect(matchesOneWitness(response, [{ ...observation, source: "participant" }])).toBe(true);
  });

  it("returns non-success when a selected Teams route is unavailable", async () => {
    const routing = loadRoutingConfig(JSON.stringify({
      events: { ...emptyEvents, deviceEnrolled: { user: ["teamsDm"], admin: [] } }
    }));
    const response = await runSyntheticDeliveryProof({
      eventType: "deviceEnrolled",
      testUser: { id: "dddddddd-dddd-4ddd-8ddd-dddddddddddd", upn: "owner@example.com", displayName: "Test Owner" }
    }, {
      graph,
      bot: { async sendToEntraUser() { throw new PermanentDeliveryError("No installation"); } },
      history: new ProofHistory(), logger, routing, adminEmails: [], environment
    }, false);
    expect(response).toMatchObject({
      status: 502,
      jsonBody: { success: false, eventType: "deviceEnrolled", summary: { unavailableRoutes: 1,
        routes: [{ audience: "user", transport: "teamsDm", status: "reviewRequired" }] } }
    });
  });

  it("applies monitored scope to proof events", async () => {
    const routing = loadRoutingConfig(JSON.stringify({
      events: { ...emptyEvents, deviceRegistered: { user: ["teamsDm"], admin: [] } },
      monitoredUserIds: ["ffffffff-ffff-4fff-8fff-ffffffffffff"]
    }));
    const response = await runSyntheticDeliveryProof({
      eventType: "deviceRegistered", testUser: { id: "dddddddd-dddd-4ddd-8ddd-dddddddddddd" }
    }, {
      graph, bot: { async sendToEntraUser() {} }, history: new ProofHistory(), logger, routing, adminEmails: [], environment
    }, false);
    expect(response.jsonBody).not.toHaveProperty("testCard");
    expect(response).toMatchObject({ status: 424, jsonBody: { success: false,
      summary: { selectedRoutes: 0, suppressedReason: "subject outside monitored scope" } } });
  });
});

// Compare the independent, synthetic observer's card and route with the
// sender result. A provider response or a machine capture is never a witness.
type Observation = {
  transport: "teamsDm" | "teamsWebhook";
  source: "machine" | "participant";
  card: { body: Array<{ facts?: Array<{ title: string; value: string }> }> };
};

function matchesOneWitness(sender: SyntheticDeliveryResponse, observations: Observation[]): boolean {
  const result = sender.jsonBody;
  const attempt = result.testCard as TestCardAttempt | undefined;
  const summary = result.summary as DeliverySummary | undefined;
  if (sender.status !== 200 || result.success !== true ||
    !attempt || !/^[0-9a-f]{32}$/.test(attempt.marker) ||
    attempt.providerAcknowledgement !== "acknowledged" || attempt.recipientReceipt !== "unverified" ||
    summary?.selectedRoutes !== 1 || summary.deliveredRoutes !== 1 || summary.routes.length !== 1 ||
    observations.length !== 1) return false;
  const [route] = summary.routes;
  const [observation] = observations;
  if (route.status !== "delivered" || route.transport !== observation.transport ||
    route.audience !== (observation.transport === "teamsDm" ? "user" : "admin") ||
    observation.source !== "participant") return false;
  const markers = observation.card.body.flatMap(block => block.facts ?? []).filter(fact => fact.title === "Test marker");
  return markers.length === 1 && markers[0].value === attempt.marker;
}

function personalAttempt() {
  const history = new ProofHistory();
  const log = vi.fn();
  const send = vi.fn(async (_owner: string, _card: unknown) => {});
  const routing = loadRoutingConfig(JSON.stringify({
    events: { ...emptyEvents, deviceRegistered: { user: ["teamsDm"], admin: [] } }
  }));
  const input = {
    eventType: "deviceRegistered", testUser: { id: "dddddddd-dddd-4ddd-8ddd-dddddddddddd" },
    marker: "untrusted-marker", testCard: { recipientReceipt: "witnessed" }
  };
  const run = () => runSyntheticDeliveryProof(input, {
    graph, bot: { sendToEntraUser: send }, history,
    logger: { info: log, warn: log, error: log }, routing, adminEmails: [], environment
  }, false);
  return { run, history, send, log };
}

describe("single-route synthetic card correlation", () => {
  it("keeps each marker private to the response and one card and checks a separate exact witness", async () => {
    const { run, send, log } = personalAttempt();
    const first = await run();
    const second = await run();
    expect(send).toHaveBeenCalledTimes(2);
    const attempt = first.jsonBody.testCard as TestCardAttempt;
    expect(attempt).toEqual({
      marker: expect.stringMatching(/^[0-9a-f]{32}$/),
      providerAcknowledgement: "acknowledged", recipientReceipt: "unverified"
    });
    expect((second.jsonBody.testCard as TestCardAttempt).marker).not.toBe(attempt.marker);
    const card = send.mock.calls[0][1] as Observation["card"];
    const observed: Observation = { transport: "teamsDm", source: "participant", card };
    expect(JSON.stringify([first, card])).not.toMatch(/untrusted-marker|synthetic-|dddddddd|witnessed/);
    expect(JSON.stringify(log.mock.calls)).not.toContain(attempt.marker);
    expect(JSON.stringify(first).split(attempt.marker)).toHaveLength(2);
    expect(JSON.stringify(card).split(attempt.marker)).toHaveLength(2);
    expect(matchesOneWitness(first, [])).toBe(false);
    expect(matchesOneWitness(first, [{ ...observed, source: "machine" }])).toBe(false);
    expect(matchesOneWitness(first, [observed])).toBe(true);
    expect(matchesOneWitness(first, [observed, observed])).toBe(false);
    expect(matchesOneWitness(first, [{ ...observed, transport: "teamsWebhook" }])).toBe(false);
    expect(matchesOneWitness(second, [observed])).toBe(false);
    expect(matchesOneWitness(first, [{ ...observed, card: { body: [] } }])).toBe(false);
    expect(matchesOneWitness(first, [{ ...observed, card: { body: [...card.body, ...card.body] } }])).toBe(false);
    const duplicate = structuredClone(first);
    const summary = duplicate.jsonBody.summary as DeliverySummary;
    summary.routes.push(summary.routes[0]);
    expect(matchesOneWitness(duplicate, [observed])).toBe(false);
    expect(attempt.recipientReceipt).toBe("unverified");
  });

  it.each(["transport", "history"])("keeps an uncertain %s outcome for review without a resend", async failure => {
    const { run, history, send, log } = personalAttempt();
    const error = new Error("private-activity-id");
    if (failure === "transport") send.mockRejectedValueOnce(error);
    else vi.spyOn(history, "completeDelivery").mockRejectedValueOnce(error);
    const release = vi.spyOn(history, "releaseDelivery");
    const response = await run();
    expect(response).toMatchObject({
      status: 502,
      jsonBody: {
        success: false,
        testCard: {
          providerAcknowledgement: failure === "history" ? "acknowledged" : "unconfirmed",
          recipientReceipt: "unverified"
        },
        summary: { routes: [{ status: "reviewRequired" }] }
      }
    });
    const card = send.mock.calls[0][1] as Observation["card"];
    const marker = (response.jsonBody.testCard as TestCardAttempt).marker;
    expect(JSON.stringify(card)).toContain(marker);
    expect(JSON.stringify(log.mock.calls)).not.toContain(marker);
    expect(JSON.stringify([log.mock.calls, response])).not.toContain("private-activity-id");
    expect(matchesOneWitness(response, [{ transport: "teamsDm", source: "participant", card }])).toBe(false);
    expect(send).toHaveBeenCalledTimes(1);
    expect(release).not.toHaveBeenCalled();
  });

  it("keeps email and mixed routes outside single-card correlation", async () => {
    const post = vi.fn(async () => {});
    const send = vi.fn(async () => {});
    for (const user of [["email"], ["teamsDm", "email"]]) {
      const response = await runSyntheticDeliveryProof({
        eventType: "deviceRegistered",
        testUser: { id: "dddddddd-dddd-4ddd-8ddd-dddddddddddd", email: "fixture@example.invalid" }
      }, {
        graph: { ...graph, post }, bot: { sendToEntraUser: send }, history: new ProofHistory(), logger,
        routing: loadRoutingConfig(JSON.stringify({ events: { ...emptyEvents, deviceRegistered: { user, admin: [] } } })),
        adminEmails: [], emailSenderUpn: "sender@example.invalid", environment
      }, false);
      expect(response.status).toBe(200);
      expect(response.jsonBody).not.toHaveProperty("testCard");
    }
    expect(post).toHaveBeenCalledTimes(2);
    expect(send).toHaveBeenCalledTimes(1);
    expect(JSON.stringify([post.mock.calls, send.mock.calls])).not.toContain("Test marker");
  });
});

describe("bound Teams receipt endpoint", () => {
  const now = new Date("2026-01-01T00:00:00Z");
  const personal = { audience: "user", transport: "teamsDm" };
  const workflow = { audience: "admin", transport: "teamsWebhook" };
  const input = { eventType: "deviceRegistered", testUser: { id: environment.tenantId } };

  function fixture(quiet = false) {
    const history = new ProofHistory();
    const reserve = vi.spyOn(history, "reserveDelivery");
    const send = vi.fn(async () => {});
    const fetcher = vi.fn(async () => new Response(null, { status: 202 }));
    const post = vi.fn(async () => {});
    const routing = loadRoutingConfig(JSON.stringify({
      events: { ...emptyEvents, deviceRegistered: { user: ["teamsDm"], admin: ["teamsWebhook"] } },
      ...(quiet && { quietHours: { start: 23, end: 6, timeZone: "UTC" } })
    }));
    const dependencies = {
      graph: { ...graph, post }, bot: { sendToEntraUser: send }, history, logger,
      routing, adminEmails: [], webhookUrl: "https://example.invalid/workflow", fetcher, environment
    };
    function expectNoAttempt(response: SyntheticDeliveryResponse, status: number) {
      expect(response.status).toBe(status);
      expect(response.jsonBody.success).toBe(false);
      expect(response.jsonBody).not.toHaveProperty("testCard");
      expect(reserve).not.toHaveBeenCalled();
      expect(send).not.toHaveBeenCalled();
      expect(fetcher).not.toHaveBeenCalled();
      expect(post).not.toHaveBeenCalled();
    }
    return { dependencies, expectNoAttempt, reserve, send, fetcher };
  }

  function invoke(mode: "standard" | "receipt-v1", body: string) {
    const { dependencies, reserve, send, fetcher } = fixture();
    dependencies.routing.events.deviceRegistered = { user: ["teamsDm"], admin: [] };
    const create = vi.fn(() => dependencies);
    const endpoint = syntheticDeliveryEndpoint(mode, create, false);
    const request = new HttpRequest({
      url: "https://fixture.invalid/api/" + endpoint.route, method: "POST", body: { string: body }
    });
    return { response: endpoint.handler(request, new InvocationContext()), create, reserve, send, fetcher };
  }

  // Supply raw JSON so object construction cannot erase the ambiguous members.
  const dm = JSON.stringify(personal);
  const hook = JSON.stringify(workflow);
  const prefix = JSON.stringify(input).slice(0, -1) + ",";
  it.each([
    ["literal route last", '"expectedRoute":' + hook + ',"expectedRoute":' + dm],
    ["literal route first", '"expectedRoute":' + dm + ',"expectedRoute":' + hook],
    ["escaped route last", '"expectedRoute":' + hook + ',"expected\\u0052oute":' + dm],
    ["escaped route first", '"\\u0065xpectedRoute":' + dm + ',"expectedRoute":' + hook],
    ["same route twice", '"expectedRoute":' + dm + ',"expectedRoute":' + dm],
    ["literal audience last", '"expectedRoute":{"audience":"admin","audience":"user","transport":"teamsDm"}'],
    ["literal audience first", '"expectedRoute":{"audience":"user","audience":"admin","transport":"teamsDm"}'],
    ["escaped audience last", '"expectedRoute":{"audience":"admin","audi\\u0065nce":"user","transport":"teamsDm"}'],
    ["escaped audience first", '"expectedRoute":{"\\u0061udience":"user","audience":"admin","transport":"teamsDm"}'],
    ["literal transport last", '"expectedRoute":{"transport":"email","transport":"teamsDm","audience":"user"}'],
    ["literal transport first", '"expectedRoute":{"transport":"teamsDm","transport":"email","audience":"user"}'],
    ["escaped transport last", '"expectedRoute":{"transport":"email","tr\\u0061nsport" \r\n: "teamsDm","audience":"user"}'],
    ["escaped transport first", '"expectedRoute":{"trans\\u0070ort":"teamsDm","transport":"email","audience":"user"}'],
    ["duplicate event", '"eventType":"deviceRegistered","expectedRoute":' + dm],
    ["duplicate inside array", '"extra":[{"key":1,"k\\u0065y":2}],"expectedRoute":' + dm]
  ])("rejects %s before delivery setup", async (_name, members) => {
    const { response, create, reserve, send, fetcher } = invoke("receipt-v1", prefix + members + "}");
    expect(await response).toEqual({
      status: 400, jsonBody: { success: false, status: "invalid", message: "Request body must be a valid JSON object." }
    });
    expect(create).not.toHaveBeenCalled();
    expect(reserve).not.toHaveBeenCalled();
    expect(send).not.toHaveBeenCalled();
    expect(fetcher).not.toHaveBeenCalled();
  });

  it("accepts a single escaped route name and ignores key-like text in values", async () => {
    const extra = JSON.stringify([{ audience: '"expectedRoute":{}\\' }, { audience: "user" }]);
    const { response, reserve, send } = invoke("receipt-v1", prefix + '"extra":' + extra + ',"expected\\u0052oute":' + dm + "}");
    expect(await response).toMatchObject({ status: 200 });
    expect(reserve).toHaveBeenCalledOnce();
    expect(send).toHaveBeenCalledOnce();
  });

  it("keeps the standard endpoint's last-member behavior", async () => {
    const { response, reserve, send } = invoke("standard", '{"eventType":"invalid",' + JSON.stringify(input).slice(1));
    expect(await response).toMatchObject({ status: 200 });
    expect(reserve).toHaveBeenCalledOnce();
    expect(send).toHaveBeenCalledOnce();
  });

  it.each([
    {}, { expectedRoute: null }, { expectedRoute: [personal] }, { expectedRoute: "teamsDm" },
    { expectedRoute: { audience: "admin", transport: "teamsDm" } },
    { expectedRoute: { audience: "user", transport: "email" } },
    { expectedRoute: { ...personal, extra: true } }, { expectedRoute: { transport: "teamsWebhook" } }
  ])("rejects absent or invalid expected routes before reservation (%#)", async (fields) => {
    const { dependencies, expectNoAttempt } = fixture();
    expectNoAttempt(await runSyntheticDeliveryProof({ ...input, ...fields }, dependencies, false, now, "receipt-v1"), 400);
  });

  it("refuses a receipt binding on the standard endpoint and when collection is active", async () => {
    const { dependencies, expectNoAttempt } = fixture(true);
    const request = { ...input, expectedRoute: workflow };
    expectNoAttempt(await runSyntheticDeliveryProof(request, dependencies, false, now), 400);
    expectNoAttempt(await runSyntheticDeliveryProof(request, dependencies, true, now, "receipt-v1"), 409);
  });

  it("never filters a fan-out down to the requested destination", async () => {
    const { dependencies, expectNoAttempt } = fixture();
    expectNoAttempt(await runSyntheticDeliveryProof({ ...input, expectedRoute: personal }, dependencies, false, now, "receipt-v1"), 424);
  });

  it("compares the actual selection after quiet hours and never substitutes another route", async () => {
    const { dependencies, expectNoAttempt, reserve, send, fetcher } = fixture(true);
    expectNoAttempt(await runSyntheticDeliveryProof({ ...input, expectedRoute: personal }, dependencies, false, now, "receipt-v1"), 424);
    const result = await runSyntheticDeliveryProof({ ...input, expectedRoute: workflow }, dependencies, false, now, "receipt-v1");
    expect(result.status).toBe(200);
    expect(reserve).toHaveBeenCalledOnce();
    expect(send).not.toHaveBeenCalled();
    expect(fetcher).toHaveBeenCalledOnce();
  });
});
