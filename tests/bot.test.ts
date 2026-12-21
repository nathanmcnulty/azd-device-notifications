import { HttpRequest } from "@azure/functions";
import { describe, expect, it, vi } from "vitest";
import { ConfidentialClientApplication, ManagedIdentityApplication } from "../src/node_modules/@azure/msal-node";
import { App } from "../src/node_modules/@microsoft/teams.apps";
import { ManagedIdentityTeamsBot } from "../src/bot.js";
import { MAX_HTTP_BODY_BYTES } from "../src/http-body.js";
import { createTestTeamsApp } from "./teams-app-fixture.js";

const tenant = "11111111-1111-4111-8111-111111111111";
const owner = "22222222-2222-4222-8222-222222222222";
const appId = "33333333-3333-4333-8333-333333333333";
const message = {
  type: "installationUpdate",
  channelId: "msteams",
  channelData: { tenant: { id: tenant } },
  from: { id: "fixture-user", aadObjectId: owner },
  recipient: { id: "fixture-bot" },
  conversation: {
    id: "fixture-conversation",
    conversationType: "personal",
    isGroup: false,
  },
  serviceUrl: "https://example.invalid",
};

function input(body: string) {
  return new HttpRequest({
    url: "https://example.invalid/messages",
    method: "POST",
    body: { string: body },
  });
}

function repository() {
  return {
    getConversation: async () => undefined,
    putConversation: async () => {},
    deleteConversation: async () => {},
  };
}

const logger = { info() {}, warn() {}, error() {} };

describe("Teams proactive delivery request", () => {
  it("serializes the stored sender and conversation through the locked SDK client", async () => {
    const serviceUrl = "https://example.invalid/fixture";
    const conversation = { ...message.conversation, tenantId: tenant };
    const sender = { id: message.recipient.id, role: "bot" };
    const card = { type: "AdaptiveCard", version: "1.5", body: [] };
    const wire: unknown[] = [];
    const app = new App({
      clientId: appId,
      tenantId: tenant,
      managedIdentityClientId: appId,
      clientSecret: "",
      client: {
        interceptors: [{
          request({ config }) {
            config.adapter = async (request) => {
              wire.push({
                url: request.url,
                method: request.method,
                authorization: request.headers.get("Authorization"),
                body: JSON.parse(request.data as string),
              });
              return {
                config: request, data: { id: "synthetic-activity" },
                status: 200, statusText: "OK", headers: {},
              };
            };
            return config;
          },
        }],
      },
    });
    const token = vi.spyOn(app.tokenProvider, "getAppToken").mockResolvedValue({
      appId, tenantId: tenant, serviceUrl, from: "bot", fromId: appId,
      isExpired: () => false, toString: () => "fixture-token",
    });
    try {
      const bot = new ManagedIdentityTeamsBot(appId, tenant, {
        ...repository(),
        async getConversation(id) {
          expect(id).toBe(owner);
          return {
            channelId: "msteams", serviceUrl, conversation,
            bot: { id: message.recipient.id }, user: message.from,
          };
        },
      }, logger, app);
      await bot.sendToEntraUser(owner.toUpperCase(), card);
      expect(token).toHaveBeenCalledTimes(1);
      expect(wire).toEqual([{
        url: `${serviceUrl}/v3/conversations/${conversation.id}/activities`,
        method: "post",
        authorization: "Bearer fixture-token",
        body: {
          type: "message", from: sender, conversation,
          attachments: [{ contentType: "application/vnd.microsoft.card.adaptive", content: card }],
        },
      }]);
    } finally {
      token.mockRestore();
    }
  });
});

describe("Teams endpoint before SDK authentication", () => {
  it("uses the configured managed identity and propagates failure without falling back", async () => {
    const unavailable = new Error("inert managed identity failure");
    const managed = vi.spyOn(ManagedIdentityApplication.prototype, "acquireToken").mockRejectedValue(unavailable);
    const fallback = vi.spyOn(ConfidentialClientApplication.prototype, "acquireTokenByClientCredential").mockRejectedValue(new Error("unexpected credential fallback"));
    try {
      vi.stubEnv("CLIENT_ID", owner);
      vi.stubEnv("TENANT_ID", owner);
      vi.stubEnv("MANAGED_IDENTITY_CLIENT_ID", "system");
      vi.stubEnv("CLIENT_SECRET", "synthetic-secret");
      const bot = new ManagedIdentityTeamsBot(appId, tenant, repository(), logger);
      expect(bot["app"].credentials).toEqual({ clientId: appId, tenantId: tenant });
      await expect(bot["app"].tokenProvider.getAppToken("https://example.invalid/.default")).rejects.toBe(unavailable);
      expect(managed).toHaveBeenCalledExactlyOnceWith({ resource: "https://example.invalid" });
      expect(fallback).not.toHaveBeenCalled();
    } finally {
      managed.mockRestore();
      fallback.mockRestore();
      vi.unstubAllEnvs();
    }
  });

  it.each([
    [413, `{"text":"${"x".repeat(MAX_HTTP_BODY_BYTES)}"}`],
    [400, "{"],
    [400, "null"],
  ])(
    "rejects invalid input with %s without invoking the Teams SDK",
    async (status, body) => {
      const sdk = createTestTeamsApp();
      const bot = new ManagedIdentityTeamsBot(
        appId,
        tenant,
        repository(),
        logger,
        sdk.app,
      );
      const result = await bot.handle(input(body as string));
      expect(result.status).toBe(status);
      expect(sdk.initializationCalls).toBe(0);
      expect(sdk.requestCalls).toBe(0);
    },
  );

  it("passes a valid activity to the injected Teams SDK callback", async () => {
    const sdk = createTestTeamsApp();
    const writes: unknown[] = [];
    const bot = new ManagedIdentityTeamsBot(
      appId,
      tenant,
      {
        ...repository(),
        async putConversation(id, reference) {
          writes.push({ id, reference });
        },
      },
      logger,
      sdk.app,
    );
    const result = await bot.handle(input(JSON.stringify(message)));
    expect(result.status).toBe(200);
    expect(sdk.initializationCalls).toBe(1);
    expect(sdk.requestCalls).toBe(1);
    expect(writes).toHaveLength(1);
    expect(writes[0]).toMatchObject({
      id: owner,
      reference: {
        channelId: "msteams",
        conversation: { id: "fixture-conversation", tenantId: tenant },
        user: { aadObjectId: owner },
      },
    });
  });

  it("rejects an unsigned request with the real SDK before conversation storage", async () => {
    const calls: string[] = [];
    const bot = new ManagedIdentityTeamsBot(
      appId,
      tenant,
      {
        async getConversation() {
          calls.push("get");
          return undefined;
        },
        async putConversation() {
          calls.push("put");
        },
        async deleteConversation() {
          calls.push("delete");
        },
      },
      logger,
    );
    const result = await bot.handle(input(JSON.stringify(message)));
    expect(result.status).toBe(401);
    expect(calls).toEqual([]);
  });
});
