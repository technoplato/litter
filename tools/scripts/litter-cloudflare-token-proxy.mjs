#!/usr/bin/env node
import http from "node:http";
import net from "node:net";
import { randomBytes, timingSafeEqual } from "node:crypto";
import { readFileSync } from "node:fs";

const listenHost = process.env.LITTER_TUNNEL_LISTEN_HOST || "127.0.0.1";
const listenPort = Number(process.env.LITTER_TUNNEL_LISTEN_PORT || "18391");
const upstreamHost = process.env.LITTER_TUNNEL_UPSTREAM_HOST || "127.0.0.1";
const upstreamPort = Number(process.env.LITTER_TUNNEL_UPSTREAM_PORT || "8390");
const token =
  process.env.LITTER_TUNNEL_TOKEN ||
  (process.env.LITTER_TUNNEL_TOKEN_FILE
    ? readFileSync(process.env.LITTER_TUNNEL_TOKEN_FILE, "utf8").trim()
    : randomBytes(32).toString("base64url"));
const shouldPrintToken = process.env.LITTER_TUNNEL_PRINT_TOKEN === "1";

function authorized(value) {
  if (!value || typeof value !== "string") return false;
  const expected = Buffer.from(token);
  const actual = Buffer.from(value);
  return actual.length === expected.length && timingSafeEqual(actual, expected);
}

function tokenFrom(request) {
  const url = new URL(request.url || "/", `http://${request.headers.host || "localhost"}`);
  const queryToken = url.searchParams.get("token");
  if (queryToken) return queryToken;

  const authorization = request.headers.authorization || "";
  const [scheme, value] = authorization.split(/\s+/, 2);
  if (scheme?.toLowerCase() === "bearer") return value;

  return request.headers["x-litter-token"];
}

function sanitizedTargetPath(request) {
  const url = new URL(request.url || "/", `http://${request.headers.host || "localhost"}`);
  url.searchParams.delete("token");
  const query = url.searchParams.toString();
  return `${url.pathname || "/"}${query ? `?${query}` : ""}`;
}

function writeUnauthorized(socket) {
  socket.write(
    "HTTP/1.1 401 Unauthorized\r\n" +
      "Content-Type: text/plain; charset=utf-8\r\n" +
      "Connection: close\r\n" +
      "Content-Length: 13\r\n" +
      "\r\n" +
      "unauthorized\n"
  );
  socket.destroy();
}

function forwardUpgrade(request, socket, head) {
  if (!authorized(tokenFrom(request))) {
    writeUnauthorized(socket);
    return;
  }

  const upstream = net.connect({ host: upstreamHost, port: upstreamPort });
  upstream.on("connect", () => {
    const targetPath = sanitizedTargetPath(request);
    const lines = [`${request.method} ${targetPath} HTTP/${request.httpVersion}`];
    for (const [name, value] of Object.entries(request.headers)) {
      if (name === "host" || name === "authorization" || name === "x-litter-token") continue;
      if (Array.isArray(value)) {
        for (const entry of value) lines.push(`${name}: ${entry}`);
      } else if (value != null) {
        lines.push(`${name}: ${value}`);
      }
    }
    lines.push(`host: ${upstreamHost}:${upstreamPort}`);
    upstream.write(`${lines.join("\r\n")}\r\n\r\n`);
    if (head.length > 0) upstream.write(head);
    socket.pipe(upstream);
    upstream.pipe(socket);
  });

  upstream.on("error", (error) => {
    if (!socket.destroyed) {
      socket.write(
        "HTTP/1.1 502 Bad Gateway\r\n" +
          "Content-Type: text/plain; charset=utf-8\r\n" +
          "Connection: close\r\n" +
          `Content-Length: ${Buffer.byteLength(error.message)}\r\n` +
          "\r\n" +
          error.message
      );
      socket.destroy();
    }
  });
}

const server = http.createServer((request, response) => {
  if (!authorized(tokenFrom(request))) {
    response.writeHead(401, { "content-type": "text/plain; charset=utf-8" });
    response.end("unauthorized\n");
    return;
  }
  if (new URL(request.url || "/", `http://${request.headers.host || "localhost"}`).pathname === "/health") {
    response.writeHead(200, { "content-type": "text/plain; charset=utf-8" });
    response.end("ok\n");
    return;
  }
  response.writeHead(404, { "content-type": "text/plain; charset=utf-8" });
  response.end("websocket upgrades only\n");
});

server.on("upgrade", forwardUpgrade);

server.listen(listenPort, listenHost, () => {
  console.log(`litter-token-proxy listening http://${listenHost}:${listenPort}`);
  console.log(`litter-token-proxy upstream ws://${upstreamHost}:${upstreamPort}`);
  console.log(
    shouldPrintToken
      ? `litter-token-proxy token ${token}`
      : "litter-token-proxy token configured (not printed)"
  );
});
