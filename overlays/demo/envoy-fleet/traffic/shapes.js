// Copyright © 2026 Evtura LLC.
// SPDX-License-Identifier: Apache-2.0
//
// The demo's traffic generator. Sends traffic to each team's route on the
// Envoy fleet (TARGET), each with its own shape, mixing fast, slow and failing
// requests to the go-httpbin backends behind them. One run is one cycle of the
// shapes (PERIOD long); traffic-gen.yaml runs it in a loop, so they repeat for
// as long as the pod runs.
//
// The routes, one k6 scenario each, tagged route=<name>:
//   web         www.example.com/...           IT Web's www-backends
//   sales       www.example.com/sales/...     Sales' sales
//   sales-site  sales.example.com/...         Sales' sales-site
//   support     www.example.com/support/...   Support's support
//
// Settings, from the environment (make demo/traffic sets them). <R> is the
// route in capitals, with _ for - (WEB, SALES, SALES_SITE, SUPPORT):
//   <R>_SHAPE  steady | ramp | step | spike | burst | sine   (default steady)
//   <R>_RATE   base requests per second, per replica; 0 turns the route off
//   <R>_PEAK   peak as a multiple of the rate, for every shape but steady (default 5)
//   <R>_MIX    weighted request types, e.g. get:80,delay:10,404:5,500:5
//              (default MIX, then get:80,delay:10,404:5,500:5)
//   PERIOD     length of one cycle, for every route, e.g. 10m, 90s (default 10m)
//
// The ramping-arrival-rate executor holds the target request rate whatever
// the latency: when a backend slows down, offered load stays the same
// instead of quietly dropping, which is what real clients do.

import http from "k6/http";
import exec from "k6/execution";

// Where requests go. With {host} in it, the route's host is put there, so it
// is both the TLS server name (SNI) and the Host header: traffic-gen.yaml uses
// https://{host}, which reaches the fleet's port 443 through its hostAliases,
// and each name gets its own certificate. Without {host} (e.g.
// http://envoy-infra), the host goes in the Host header only, as plain HTTP.
const TARGET = __ENV.TARGET || "https://{host}";
const PERIOD_S = seconds(__ENV.PERIOD || "10m");
const SHAPES = ["steady", "ramp", "step", "spike", "burst", "sine"];

const ROUTES = {
  web: { host: "www.example.com", prefix: "" },
  sales: { host: "www.example.com", prefix: "/sales" },
  "sales-site": { host: "sales.example.com", prefix: "" },
  support: { host: "www.example.com", prefix: "/support" },
};

const PATHS = {
  get: "/get",
  delay: "/delay/0.3",
  bytes: "/bytes/65536",
  "404": "/status/404",
  "500": "/status/500",
};

function env(route, name) {
  return __ENV[`${route.toUpperCase().replace(/-/g, "_")}_${name}`];
}

function number(label, raw, fallback, allowZero) {
  if (raw === undefined || raw === "") return fallback;
  const n = Number(raw);
  if (!(n > 0 || (allowZero && n === 0))) throw new Error(`${label} must be a ${allowZero ? "non-negative" : "positive"} number, not '${raw}'`);
  return n;
}

function seconds(text) {
  const m = /^(\d+)(s|m|h)?$/.exec(String(text).trim());
  if (!m) throw new Error(`PERIOD must look like 90s, 10m or 1h, not '${text}'`);
  const n = Number(m[1]);
  const s = m[2] === "h" ? n * 3600 : m[2] === "m" ? n * 60 : n;
  if (s < 60) throw new Error(`PERIOD must be at least 60s, not '${text}'`);
  return s;
}

function parseMix(label, text) {
  const entries = [];
  let total = 0;
  for (const part of String(text).split(",")) {
    if (!part.trim()) continue;
    const [kind, weight] = part.split(":").map((x) => x.trim());
    if (!(kind in PATHS)) throw new Error(`${label}: unknown request type '${kind}' (use ${Object.keys(PATHS).join(", ")})`);
    const w = Number(weight);
    if (!(w > 0)) throw new Error(`${label}: weight for '${kind}' must be a positive number`);
    total += w;
    entries.push({ kind, path: PATHS[kind], upTo: total });
  }
  if (!entries.length) throw new Error(`${label} is empty`);
  return { entries, total };
}

// Stages for ramping-arrival-rate: { target: req/s, duration } each, ramping
// linearly from the previous target.
function stages(shape, rate, peakFactor) {
  const peak = Math.round(rate * peakFactor);
  const base = Math.round(rate);
  const p = PERIOD_S;
  const d = (s) => `${Math.max(1, Math.round(s))}s`;
  switch (shape) {
    case "steady":
      return { start: base, stages: [{ target: base, duration: d(p) }] };
    case "ramp":
      return { start: 0, stages: [{ target: peak, duration: d(p - 5) }, { target: 0, duration: d(5) }] };
    case "step": {
      const out = [];
      for (let i = 1; i <= 5; i++) {
        const level = Math.round(base + ((peak - base) * (i - 1)) / 4);
        out.push({ target: level, duration: "1s" }, { target: level, duration: d(p / 5 - 1) });
      }
      return { start: base, stages: out };
    }
    case "spike": {
      const before = (p - 30) / 2;
      return {
        start: base,
        stages: [
          { target: base, duration: d(before) },
          { target: peak, duration: "2s" },
          { target: peak, duration: "26s" },
          { target: base, duration: "2s" },
          { target: base, duration: d(p - before - 30) },
        ],
      };
    }
    case "burst": {
      const out = [];
      for (let t = 0; t + 60 <= p; t += 60) {
        out.push(
          { target: peak, duration: "1s" },
          { target: peak, duration: "19s" },
          { target: 0, duration: "1s" },
          { target: 0, duration: "39s" },
        );
      }
      // A period that isn't whole minutes ends in silence.
      if (p % 60) out.push({ target: 0, duration: d(p % 60) });
      return { start: 0, stages: out };
    }
    case "sine": {
      const n = 20;
      const out = [];
      for (let i = 1; i <= n; i++) {
        const level = base + ((peak - base) * (1 - Math.cos((2 * Math.PI * i) / n))) / 2;
        // Rounded cumulatively, so the stages add up to exactly one period.
        out.push({ target: Math.round(level), duration: d(Math.round((p * i) / n) - Math.round((p * (i - 1)) / n)) });
      }
      return { start: base, stages: out };
    }
  }
}

const SCENARIOS = {};
const MIXES = {};
for (const route of Object.keys(ROUTES)) {
  const R = route.toUpperCase().replace(/-/g, "_");
  const shape = (env(route, "SHAPE") || "steady").toLowerCase();
  if (!SHAPES.includes(shape)) throw new Error(`${R}_SHAPE must be one of ${SHAPES.join(", ")}, not '${shape}'`);
  const rate = number(`${R}_RATE`, env(route, "RATE"), 10, true);
  const peak = number(`${R}_PEAK`, env(route, "PEAK"), 5, false);
  MIXES[route] = parseMix(`${R}_MIX`, env(route, "MIX") || __ENV.MIX || "get:80,delay:10,404:5,500:5");
  if (rate === 0) continue;
  const s = stages(shape, rate, peak);
  const maxRate = Math.max(s.start, ...s.stages.map((x) => x.target), 1);
  SCENARIOS[route] = {
    executor: "ramping-arrival-rate",
    startRate: s.start,
    timeUnit: "1s",
    stages: s.stages,
    // Enough virtual users to hold the rate with every request taking
    // about a second.
    preAllocatedVUs: Math.min(300, Math.ceil(maxRate) + 5),
    maxVUs: Math.min(600, Math.ceil(maxRate * 2) + 10),
    gracefulStop: "5s",
    tags: { route, shape },
  };
}
if (!Object.keys(SCENARIOS).length) throw new Error("every route's rate is 0: nothing to send (make demo/traffic/stop stops the generator)");

export const options = {
  discardResponseBodies: true,
  // A failing backend is the point of the demo, not a reason to stop.
  thresholds: {},
  scenarios: SCENARIOS,
};

export default function () {
  const route = exec.scenario.name;
  const { host, prefix } = ROUTES[route];
  const mix = MIXES[route];
  const r = Math.random() * mix.total;
  const pick = mix.entries.find((e) => r < e.upTo) || mix.entries[mix.entries.length - 1];
  const byName = TARGET.includes("{host}");
  http.get(`${TARGET.replace("{host}", host)}${prefix}${pick.path}`, {
    headers: byName ? {} : { Host: host },
    timeout: "10s",
    tags: { kind: pick.kind, name: `${route} ${pick.kind}` },
  });
}
