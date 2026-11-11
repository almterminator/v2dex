// Compare untouched profiles to the original builder so
// an opt-in DNS repair cannot silently change their transports or routing.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const {execFileSync} = require('node:child_process');
const ts = require('typescript');

function load(source) {
  const code = ts.transpileModule(source, {compilerOptions: {
    module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2022,
  }}).outputText;
  const context = {exports: {}};
  vm.runInNewContext(code, context);
  return context.exports.buildXrayConfig;
}
const baseline = '0d4189c2332019567dd94f122ceba0f3ba60e755';
const original = load(execFileSync('git', ['show', `${baseline}:src/services/xrayBuilder.ts`], {encoding: 'utf8'}));
const current = load(fs.readFileSync('src/services/xrayBuilder.ts', 'utf8'));
const normal = value => JSON.parse(JSON.stringify(value));
const base = {id: 'test', name: 'Test', server: '203.0.113.10', port: 443, username: 'test', password: 'test', uuid: '11111111-1111-4111-8111-111111111111'};
let untouched = 0;
for (const protocol of ['vless', 'vmess', 'trojan', 'socks5', 'http', 'https']) {
  for (const transport of ['tcp', 'ws', 'grpc']) {
    for (const security of ['none', 'tls', 'reality']) {
      const node = {...base, protocol, transport, security, path: '/test', sni: 'example.com', wsHost: 'example.com'};
      assert.deepEqual(normal(current({node})), normal(original({node})));
      untouched++;
    }
  }
}
for (const rawUri of [
  'socks://test:test@203.0.113.10:1080#normal',
  'socks://test:test@203.0.113.10:1080?dns=off#normal',
  'socks://test:test@203.0.113.10:1080#name?dns=doh',
]) {
  const node = {...base, protocol: 'socks5', rawUri};
  assert.deepEqual(normal(current({node})), normal(original({node})));
  untouched++;
}
const opted = {...base, protocol: 'socks5', rawUri: 'socks://test:test@203.0.113.10:1080?dns=doh#tcp-only'};
const config = normal(current({node: opted}));
assert.equal(config.routing.rules[0].port, '53');
assert.equal(config.routing.rules[0].outboundTag, 'dns-out');
assert.deepEqual(config.dns.servers, [{address: 'https://1.1.1.1/dns-query', timeoutMs: 15000}]);
assert.equal(config.routing.domainStrategy, 'AsIs');
assert.equal(config.routing.rules.at(-1).outboundTag, 'proxy');
assert.deepEqual(config.outbounds[0], normal(original({node: opted})).outbounds[0]);
assert.throws(() => current({node: {...opted, server: 'proxy.example.com'}}), /numeric SOCKS/);
const vlessWithOption = {...base, protocol: 'vless', rawUri: 'vless://test@example.com?dns=doh'};
assert.deepEqual(normal(current({node: vlessWithOption})), normal(original({node: vlessWithOption})));
console.log(`${untouched + 1} existing profile variants are unchanged; opt-in DNS routing and proxy preservation passed.`);
