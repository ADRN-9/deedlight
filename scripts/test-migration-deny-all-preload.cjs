const net = require("node:net");
const tls = require("node:tls");
const http = require("node:http");
const https = require("node:https");
const dns = require("node:dns");

globalThis.__deedlightEffects = {
  envReads: [],
  envWrites: 0,
  networkAttempts: 0,
  filesystemAttempts: 0,
};
const state = globalThis.__deedlightEffects;
const blockedNetwork = () => { state.networkAttempts += 1; throw new Error("NETWORK_ACCESS_BLOCKED_BY_TEST_HARNESS"); };

net.Socket.prototype.connect = blockedNetwork;
tls.connect = blockedNetwork;
http.request = blockedNetwork;
http.get = blockedNetwork;
https.request = blockedNetwork;
https.get = blockedNetwork;
dns.lookup = blockedNetwork;
dns.resolve = blockedNetwork;
dns.resolve4 = blockedNetwork;
dns.resolve6 = blockedNetwork;
globalThis.fetch = blockedNetwork;
if (globalThis.WebSocket) globalThis.WebSocket = class { constructor() { blockedNetwork(); } };

const originalEnv = process.env;
Object.defineProperty(process, "env", {
  configurable: false,
  get() {
    return new Proxy(originalEnv, {
      get(target, key, receiver) {
        state.envReads.push(String(key));
        return Reflect.get(target, key, receiver);
      },
      set(target, key, value, receiver) {
        state.envWrites += 1;
        return Reflect.set(target, key, value, receiver);
      },
    });
  },
});
