// Reproductions for bug-hunt findings in planning/bug-hunt/01-findings.md (BH-API-4, BH-API-5),
// fixed and now part of the normal adapter suite.
import assert from "node:assert/strict";
import { createServer, type Server } from "node:http";
import test from "node:test";

import { HueworksApiClient, HueworksApiError } from "../src/api_client.js";

test("BH-API-4: a base URL with a path prefix keeps that prefix on every request", async (t) => {
  const urls: string[] = [];
  const server = await startServer((url) => {
    urls.push(url);
    return { status: 200, contentType: "application/json", body: JSON.stringify({ api_version: "v1" }) };
  });
  t.after(() => close(server));

  // Control: without a prefix, a trailing slash on the base URL is harmless.
  await new HueworksApiClient({ baseUrl: `${serverUrl(server)}/`, token: "test-api-token" }).status();
  assert.equal(urls.at(-1), "/api/v1/status");

  await new HueworksApiClient({ baseUrl: `${serverUrl(server)}/hueworks`, token: "test-api-token" }).status();
  assert.equal(urls.at(-1), "/hueworks/api/v1/status");

  await new HueworksApiClient({ baseUrl: `${serverUrl(server)}/hueworks/`, token: "test-api-token" }).controlEntity(
    "light",
    42,
    { power: "on" },
  );
  assert.equal(urls.at(-1), "/hueworks/api/v1/lights/42/control");
});

test("BH-API-5: a successful status with a body that is not JSON is an error, not a result", async (t) => {
  let status = 502;
  const server = await startServer(() => ({
    status,
    contentType: "text/html",
    body: "<html><body>Sign in</body></html>",
  }));
  t.after(() => close(server));

  const client = new HueworksApiClient({ baseUrl: serverUrl(server), token: "test-api-token" });

  // Control: the same body with an error status is already reported as an error.
  await assert.rejects(
    () => client.controlEntity("light", 42, { power: "on" }),
    (error: unknown) => error instanceof HueworksApiError && error.code === "invalid_response",
  );

  status = 200;

  await assert.rejects(
    () => client.controlEntity("light", 42, { power: "on" }),
    (error: unknown) => error instanceof HueworksApiError && error.code === "invalid_response",
  );
});

type FixtureResponse = { status: number; contentType: string; body: string };

async function startServer(respond: (url: string) => FixtureResponse): Promise<Server> {
  const server = createServer((request, response) => {
    request.resume();
    request.on("end", () => {
      const fixture = respond(request.url ?? "");
      response.writeHead(fixture.status, { "content-type": fixture.contentType });
      response.end(fixture.body);
    });
  });

  await new Promise<void>((resolve, reject) => {
    server.once("error", reject);
    server.listen(0, "127.0.0.1", resolve);
  });

  return server;
}

function serverUrl(server: Server): string {
  const address = server.address();
  assert.ok(address && typeof address !== "string");
  return `http://127.0.0.1:${address.port}`;
}

function close(server: Server): Promise<void> {
  return new Promise((resolve, reject) => {
    server.close((error) => (error ? reject(error) : resolve()));
  });
}
