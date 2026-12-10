const net = require("node:net");
const tls = require("node:tls");
const http = require("node:http");
const https = require("node:https");
const dns = require("node:dns");
const blocked = () => { throw new Error("NETWORK_ACCESS_BLOCKED_BY_TEST_HARNESS"); };
net.Socket.prototype.connect = blocked;
tls.connect = blocked;
http.request = blocked;
http.get = blocked;
https.request = blocked;
https.get = blocked;
dns.lookup = blocked;
dns.resolve = blocked;
dns.resolve4 = blocked;
dns.resolve6 = blocked;
globalThis.fetch = blocked;
const originalEnv = process.env;
globalThis.__deedlightEnvReads = [];
Object.defineProperty(process, "env", {
  configurable: false,
  get() {
    return new Proxy(originalEnv, {
      get(target, key, receiver) {
        globalThis.__deedlightEnvReads.push(String(key));
        return Reflect.get(target, key, receiver);
      },
    });
  },
});
