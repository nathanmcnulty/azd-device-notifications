// Pester pipes one synthetic request here. Run the actual Function registration,
// request parser and dispatch code without loading any provider or SDK.
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { readFileSync } from "node:fs";

const { scenario, path, body } = JSON.parse(readFileSync(0, "utf8"));
const endpoints = new Map();
const cards = [];
let reservations = 0;
let emails = 0;
const traces = [];
const log = (...args) => traces.push(args);

globalThis.fakes = {
  app: {
    setup() {}, timer() {}, storageQueue() {},
    http(name, endpoint) {
      if (scenario === "old" && name === "testNotificationDeliveryReceiptV1") return;
      endpoints.set("/api/" + endpoint.route, endpoint);
    }
  },
  GraphClient: class { async post() { emails++; } },
  ManagedIdentityTeamsBot: class { async sendToEntraUser(_id, card) { cards.push(card); } },
  AzureStateRepository: class {
    async reserveDelivery() { reservations++; return { status: "reserved", etag: "reserved" }; }
    async markDeliveryStarted() { return "started"; }
    async completeDelivery() { if (scenario === "uncertain") throw Error("fixture history failure"); }
  }
};
globalThis.fetch = async (_url, init) => {
  cards.push(JSON.parse(init.body).attachments[0].content);
  return new Response(null, { status: 202 });
};

const src = new URL("../src/", import.meta.url).href;
const stubs = new Map([
  ["@azure/functions", "export const { app } = globalThis.fakes"],
  ["./bot.js", "export const { ManagedIdentityTeamsBot } = globalThis.fakes"],
  ["./graph.js", "export const { GraphClient } = globalThis.fakes"],
  ["./repositories.js", "export const { AzureStateRepository } = globalThis.fakes"],
  ["./pollers.js", "export function pollDirectoryAudits(){} export function pollManagedDevices(){}"]
]);
registerHooks({ resolve(specifier, context, next) {
  if (!context.parentURL?.startsWith(src) || specifier === "node:crypto") return next(specifier, context);
  if (stubs.has(specifier)) return { shortCircuit: true, url: "data:text/javascript," + encodeURIComponent(stubs.get(specifier)) };
  assert.match(specifier, /^\.\/[a-z-]+\.js$/);
  return { shortCircuit: true, url: new URL(specifier.replace(/\.js$/, ".ts"), src).href };
} });

const user = scenario === "email" ? ["email"] : ["workflow", "swapToWebhook", "none"].includes(scenario) ? [] : ["teamsDm"];
const admin = ["workflow", "swapToWebhook", "fanout", "standard"].includes(scenario) ? ["teamsWebhook"] : [];
const id = "11111111-1111-4111-8111-111111111111";
Object.assign(process.env, {
  AZURE_TENANT_ID: id, AZURE_SUBSCRIPTION_ID: id, AZURE_ENV_NAME: "fixture", AZURE_RESOURCE_GROUP: "fixture",
  TEAMS_BOT_APP_ID: id, STORAGE_ACCOUNT_NAME: "fixture", TEAMS_ADMIN_WEBHOOK_URL: "https://workflow.invalid",
  EMAIL_SENDER_UPN: "fixture@example.invalid", ADMIN_EMAIL_RECIPIENTS: "admin@example.invalid",
  DEVICE_NOTIFICATION_COLLECTION_ENABLED: "false",
  ROUTING_CONFIG_JSON: JSON.stringify({ events: { deviceRegistered: { user, admin } } })
});
await import(new URL("index.ts", src));
const endpoint = endpoints.get(path);
if (endpoint) {
  assert.equal(endpoint.authLevel, "function");
  assert.deepEqual(endpoint.methods, ["POST"]);
}
const response = endpoint
  ? await endpoint.handler(new Request("https://fixture.invalid" + path, { method: "POST", body }), { log, warn: log, error: log })
  : { status: 404, jsonBody: {} };
const marker = response.jsonBody.testCard?.marker;
if (marker) {
  assert.ok(cards.length === 1 && JSON.stringify(cards[0]).includes(marker));
  assert.ok(!JSON.stringify(traces).includes(marker));
}
// Only a redirected private pipe to the test wrapper may carry the response.
assert.ok(!process.stdout.isTTY);
process.stdout.write(JSON.stringify({ response, reservations, sends: cards.length + emails }));
