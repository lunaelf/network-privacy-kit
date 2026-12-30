// Clash Verge Rev Global Extend Script (全局扩展脚本)
// Reference: network-privacy-kit (Shadowrocket DNS & WebRTC Protection + Tailscale coexistence)
// Routing Rules: https://github.com/MetaCubeX/meta-rules-dat (meta branch, binary .mrs rule-sets)
//
// Minimal-override design: keeps Clash Verge Rev's default core/TUN/sniffer/geodata settings
// untouched, only applying a single `PROXY` group, anti-leak Split DoH DNS, and `meta-rules-dat` rules.
//
// Required Clash Verge Rev GUI settings (macOS):
//   1. Settings -> Clash Setting -> IPv6: OFF
//   2. Settings -> Clash Setting -> DNS Overwrite: OFF
//   3. Settings -> System Setting -> Tun Mode: ON, DNS Mode: Native (registers 198.18.0.2 as
//      macOS primary resolver so mDNSResponder never leaks plaintext DNS / AAAA via en*)
//   4. Optional: add TUN_BYPASS_IPS CIDRs to Tun Mode -> Route Exclude Address (NEVER 100.64.0.0/10)

// Optional: server IPv4 addresses or CIDRs to bypass proxy (e.g. ["203.0.113.10/32"])
// Rendered automatically from `.env` TUN_BYPASS_IPS via `./scripts/render-modules.sh`.
const TUN_BYPASS_IPS = [];

// Rule-set base URL from https://github.com/MetaCubeX/meta-rules-dat (branch: meta)
// Switch to jsDelivr mirror if needed: "https://cdn.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@meta/geo"
const RULE_BASE_URL = "https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/meta/geo";
const RULE_PROVIDER_PROXY = "PROXY";
const RULE_UPDATE_INTERVAL = 86400;

// 4-IP dual-provider domestic encrypted DoH (Alibaba + Tencent, IP-based, no bootstrap domain)
const DOMESTIC_DOH = [
  "https://223.5.5.5/dns-query#DIRECT",
  "https://1.12.12.12/dns-query#DIRECT",
  "https://223.6.6.6/dns-query#DIRECT",
  "https://120.53.53.53/dns-query#DIRECT",
];

// Dual Cloudflare + dual Google IP-based encrypted DoH forced through PROXY (anti-DNS-leak)
const PROXY_DOH = [
  "https://1.1.1.1/dns-query#PROXY",
  "https://1.0.0.1/dns-query#PROXY",
  "https://8.8.8.8/dns-query#PROXY",
  "https://8.8.4.4/dns-query#PROXY",
];

const INFO_NODE_PATTERN = /剩余流量|套餐到期|过期时间|有效日期|到期时间|重置剩余|距离下次|官网|网址|更新订阅|通知|Traffic|Expire|Reset/i;

function dedupe(list) {
  const seen = {};
  const out = [];
  for (let i = 0; i < list.length; i++) {
    const item = list[i];
    if (item && !seen[item]) {
      seen[item] = true;
      out.push(item);
    }
  }
  return out;
}

function normalizeCidr(entry) {
  const trimmed = String(entry || "").trim();
  if (!trimmed) return "";
  if (trimmed.indexOf("/") !== -1) return trimmed;
  return trimmed + "/32";
}

function makeRuleProvider(name, subPath, behavior) {
  return {
    type: "http",
    behavior: behavior,
    format: "mrs",
    interval: RULE_UPDATE_INTERVAL,
    proxy: RULE_PROVIDER_PROXY,
    url: RULE_BASE_URL + "/" + subPath,
    path: "./ruleset/meta-rules-dat/" + name + ".mrs",
  };
}

function buildRuleProviders() {
  const domainSets = [
    ["geosite-private", "geosite/private.mrs"],
    ["geosite-ads", "geosite/category-ads-all.mrs"],
    ["geosite-anthropic", "geosite/anthropic.mrs"],
    ["geosite-ai", "geosite/category-ai-!cn.mrs"],
    ["geosite-apple-intelligence", "geosite/apple-intelligence.mrs"],
    ["geosite-microsoft-cn", "geosite/microsoft@cn.mrs"],
    ["geosite-apple-cn", "geosite/apple-cn.mrs"],
    ["geosite-icloud", "geosite/icloud.mrs"],
    ["geosite-apple", "geosite/apple.mrs"],
    ["geosite-games-cn", "geosite/category-games@cn.mrs"],
    ["geosite-steam-cn", "geosite/steam@cn.mrs"],
    ["geosite-geolocation-!cn", "geosite/geolocation-!cn.mrs"],
    ["geosite-cn", "geosite/cn.mrs"],
  ];

  const ipSets = [
    ["geoip-private", "geoip/private.mrs"],
    ["geoip-telegram", "geoip/telegram.mrs"],
    ["geoip-cn", "geoip/cn.mrs"],
  ];

  const providers = {};
  for (let i = 0; i < domainSets.length; i++) {
    const pair = domainSets[i];
    providers[pair[0]] = makeRuleProvider(pair[0], pair[1], "domain");
  }
  for (let i = 0; i < ipSets.length; i++) {
    const pair = ipSets[i];
    providers[pair[0]] = makeRuleProvider(pair[0], pair[1], "ipcidr");
  }
  return providers;
}

function buildSingleProxyGroup(config) {
  const rawProxies = Array.isArray(config.proxies) ? config.proxies : [];
  const allNames = [];
  for (let i = 0; i < rawProxies.length; i++) {
    if (rawProxies[i] && rawProxies[i].name) {
      allNames.push(rawProxies[i].name);
    }
  }

  const filteredNames = allNames.filter(function (name) {
    return !INFO_NODE_PATTERN.test(name);
  });
  const proxyNames = filteredNames.length > 0 ? filteredNames : allNames;

  const providerNames =
    config["proxy-providers"] && typeof config["proxy-providers"] === "object"
      ? Object.keys(config["proxy-providers"])
      : [];

  const proxyGroup = {
    name: "PROXY",
    type: "select",
    proxies: dedupe(proxyNames.concat(["DIRECT"])),
  };
  if (providerNames.length > 0) {
    proxyGroup.use = providerNames.slice();
  }
  return [proxyGroup];
}

function buildRules(bypassCidrs) {
  const rules = [];

  // 1. TUN Bypass server IPs (defense-in-depth DIRECT rule)
  for (let i = 0; i < bypassCidrs.length; i++) {
    rules.push("IP-CIDR," + bypassCidrs[i] + ",DIRECT,no-resolve");
  }

  // 2. Tailscale overlay (never proxy Tailnet)
  rules.push(
    "DOMAIN-SUFFIX,ts.net,DIRECT",
    "IP-CIDR,100.64.0.0/10,DIRECT,no-resolve",
    "IP-CIDR6,fd7a:115c:a1e0::/48,DIRECT,no-resolve"
  );

  // 3. WebRTC STUN/TURN -> PROXY (prevents real IP WebRTC leak)
  rules.push(
    "AND,((NETWORK,UDP),(DST-PORT,3478)),PROXY",
    "AND,((NETWORK,UDP),(DST-PORT,19302)),PROXY",
    "AND,((NETWORK,UDP),(DST-PORT,5349)),PROXY",
    "AND,((NETWORK,TCP),(DST-PORT,5349)),PROXY",
    "DOMAIN-KEYWORD,stun,PROXY",
    "DOMAIN-KEYWORD,turn,PROXY"
  );

  // 4. Private / LAN
  rules.push(
    "RULE-SET,geosite-private,DIRECT",
    "RULE-SET,geoip-private,DIRECT,no-resolve"
  );

  // 5. AdBlock
  rules.push("RULE-SET,geosite-ads,REJECT");

  // 6. AI (Anthropic/Claude, OpenAI, Gemini, Apple Intelligence) — strictly proxied before Apple/CN
  rules.push(
    "RULE-SET,geosite-anthropic,PROXY",
    "RULE-SET,geosite-ai,PROXY",
    "RULE-SET,geosite-apple-intelligence,PROXY",
    // Anthropic PBC official allocations (AS399358)
    "IP-CIDR,160.79.104.0/21,PROXY,no-resolve",
    "IP-CIDR,153.61.208.0/20,PROXY,no-resolve",
    "IP-CIDR,38.46.212.0/24,PROXY,no-resolve",
    "IP-CIDR,38.84.152.0/24,PROXY,no-resolve",
    "IP-CIDR,209.249.57.0/24,PROXY,no-resolve",
    "IP-CIDR6,2607:6bc0::/32,PROXY,no-resolve"
  );

  // 7. Domestic Microsoft / Apple / Games
  rules.push(
    "RULE-SET,geosite-microsoft-cn,DIRECT",
    "RULE-SET,geosite-apple-cn,DIRECT",
    "RULE-SET,geosite-icloud,DIRECT",
    "RULE-SET,geosite-apple,DIRECT",
    "RULE-SET,geosite-games-cn,DIRECT",
    "RULE-SET,geosite-steam-cn,DIRECT"
  );

  // 8. Overseas vs Domestic Domains
  rules.push(
    "RULE-SET,geosite-geolocation-!cn,PROXY",
    "RULE-SET,geosite-cn,DIRECT"
  );

  // 9. IP Rules (geoip-cn resolves unlisted domains via proxied DoH -> zero CN DNS leak)
  rules.push(
    "RULE-SET,geoip-telegram,PROXY,no-resolve",
    "RULE-SET,geoip-cn,DIRECT"
  );

  // 10. Final Fallback
  rules.push("MATCH,PROXY");

  return rules;
}

function main(config, profileName) {
  if (!config || typeof config !== "object") {
    return config;
  }

  const hasProxies = Array.isArray(config.proxies) && config.proxies.length > 0;
  const hasProviders =
    config["proxy-providers"] &&
    typeof config["proxy-providers"] === "object" &&
    Object.keys(config["proxy-providers"]).length > 0;
  if (!hasProxies && !hasProviders) {
    return config;
  }

  const bypassCidrs = dedupe(
    TUN_BYPASS_IPS.map(normalizeCidr).filter(function (cidr) {
      return cidr && cidr !== "100.64.0.0/10";
    })
  );

  // Minimal global override: keep Clash Verge defaults for everything else
  config.ipv6 = false;

  // Split encrypted DoH DNS (zero plaintext DNS, zero domestic DNS leak for overseas domains)
  config.dns = {
    enable: true,
    ipv6: false,
    "prefer-h3": false,
    "respect-rules": true,
    "use-hosts": false,
    "use-system-hosts": false,
    "enhanced-mode": "fake-ip",
    "fake-ip-range": "198.18.0.1/16",
    "fake-ip-filter-mode": "blacklist",
    "fake-ip-filter": [
      "+.ts.net",
      "rule-set:geosite-private",
      "+.lan",
      "+.local",
      "+.arpa",
      "+.home.arpa",
      "captive.apple.com",
      "+.msftconnecttest.com",
      "+.msftncsi.com",
      "time.*.com",
      "ntp.*.com",
      "+.ntp.org.cn",
      "+.pool.ntp.org",
      "localhost.ptlogin2.qq.com",
      "localhost.sec.qq.com",
    ],
    "default-nameserver": [
      "https://223.5.5.5/dns-query",
      "https://1.12.12.12/dns-query",
    ],
    "proxy-server-nameserver": DOMESTIC_DOH.slice(),
    "direct-nameserver": DOMESTIC_DOH.slice(),
    "direct-nameserver-follow-policy": false,
    nameserver: PROXY_DOH.slice(),
    "nameserver-policy": {
      "rule-set:geosite-apple-intelligence": PROXY_DOH.slice(),
      "rule-set:geosite-private": DOMESTIC_DOH.slice(),
      "rule-set:geosite-apple-cn": DOMESTIC_DOH.slice(),
      "rule-set:geosite-cn": DOMESTIC_DOH.slice(),
      "+.icloud.com,+.cdn-apple.com,+.aaplimg.com,+.mzstatic.com": DOMESTIC_DOH.slice(),
    },
  };

  // Single PROXY group + MetaCubeX/meta-rules-dat rule-providers + rules
  config["proxy-groups"] = buildSingleProxyGroup(config);
  config["rule-providers"] = buildRuleProviders();
  config.rules = buildRules(bypassCidrs);

  return config;
}
