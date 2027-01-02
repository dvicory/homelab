// Check the exported interface and the actual offline artifact, including
// consumers that know nothing about Den or the layout of the source tree.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { Script, runInThisContext } from "node:vm";
const [dir, viewer, graphFile] = process.argv.slice(2);
const read = (path) => readFileSync(path, "utf8");
const data = JSON.parse(read(dir + "/infrastructure.json"));
const { inventory, topology, network, switches, version } = data;
const { infrastructure, compareSnapshots } = runInThisContext(
  read(graphFile) + "\n;({infrastructure,compareSnapshots})",
);
const g = infrastructure(data);

for (const key of ["inventory", "topology", "network", "dependencies", "switches", "addressing"]) {
  const slice = JSON.parse(read(dir + "/" + key + ".json"));
  assert.deepEqual(slice, { version, [key]: data[key] });
}
const html = read(viewer + "/index.html");
const embedded = html.match(/<script id="snapshot" type="application\/json">([\s\S]*?)<\/script>/);
assert.deepEqual(JSON.parse(embedded[1]), data);
assert.doesNotMatch(html, /<script[^>]+src=|@SCRIPTS@|@DATA@/);
new Script(html.match(/<script>([\s\S]*?)<\/script>/)[1]);
assert.doesNotMatch(
  JSON.stringify(data),
  /runtimeSecrets|identityPath|privateKey|\/nix\/store\/|\/Users\//,
);

assert.ok(g.cables.length && g.routes.length && g.power.length);
for (const { from, to } of g.all) {
  assert.ok(topology.nodes[from] && topology.nodes[to]);
  assert.notEqual(from, to);
}
for (const e of g.cables) {
  const id = e.id.slice("cable:".length);
  const c = inventory.cables[id];
  assert.deepEqual([e.a, e.b, e.run], [c.a, c.b, c.run]);
  for (const [port, peer] of [
    [e.a, e.b],
    [e.b, e.a],
  ]) {
    const [device, nic] = port.split(".");
    if (inventory.equipment[device].kind !== "switch") continue;
    const p = switches[device][nic];
    assert.equal(p.physicalPeer, peer);
    assert.deepEqual(
      p.tagged,
      e.tagged.map((s) => (s === "wan" ? network.wanTransit : network.segments[s].vlan)),
    );
  }
}
for (const links of [g.cables, g.virtual, g.power]) {
  const collect = (node) => [...(node.id ? [node.id] : []), ...node.children.flatMap(collect)];
  const keys = collect(g.forest(links, []));
  assert.deepEqual(keys.sort(), g.ids(links).sort());
}
const vm = "guest:" + network.primary;
// Check containment against the inventory, independent of traffic and cable direction.
for (const [id, host] of Object.entries(inventory.hosts)) {
  const machine = "device:" + id;
  assert.equal(g.owner(machine), undefined);
  for (const port of Object.keys(host.ports))
    assert.deepEqual(g.ancestors("port:" + id + "." + port), [machine]);
  for (const [name, guest] of Object.entries(host.guests)) {
    const child = "guest:" + name;
    assert.equal(g.owner(child), machine);
    assert.equal(g.owner("bridge:" + id + "." + guest.network), machine);
    for (const nic of Object.keys(guest.interfaces))
      assert.deepEqual(g.ancestors("nic:" + name + "." + nic), [machine, child]);
  }
}
const onlyOwnership = structuredClone(data);
for (const [id, e] of Object.entries(onlyOwnership.topology.edges)) {
  if (e.kind === "interface") [e.from, e.to] = [e.to, e.from];
  else if (e.kind !== "placement") delete onlyOwnership.topology.edges[id];
}
const reversed = infrastructure(onlyOwnership);
for (const id of Object.keys(topology.nodes)) assert.deepEqual(reversed.ancestors(id), g.ancestors(id));

// Move just the relationship. Names, address, bridge membership and other facts stay fixed.
const nicLink = g.virtual.find(
  (e) => e.kind === "interface" && topology.nodes[e.from].kind === "virtual NIC",
);
const changed = structuredClone(data);
const edges = changed.topology.edges;
edges[nicLink.id].to = vm;
const moved = infrastructure(changed);
assert.deepEqual(moved.ancestors(nicLink.from), [g.owner(vm), vm]);
assert.ok(moved.children(vm).includes(nicLink.from));
assert.ok(!moved.children(nicLink.to).includes(nicLink.from));
edges.conflict = topology.edges[nicLink.id];
assert.throws(() => infrastructure(changed), /Multiple owners/);
delete edges.conflict;
edges[nicLink.id].to = g.virtual.find((e) => e.kind === "member" && e.to === nicLink.from).from;
assert.throws(() => infrastructure(changed), /Invalid interface owner/);
delete edges[nicLink.id];
assert.throws(() => infrastructure(changed), /Missing owner/);
const attachment = g.virtual.find((e) => e.to === vm);
assert.equal(attachment.kind, "unresolved");
assert.ok(g.cables.some((e) => e.profile === "router" && [e.a, e.b].includes(attachment.from.slice(5))));
assert.ok(!Object.hasOwn(inventory.equipment, network.primary));
for (const route of g.routes) {
  const path = g.upstream(route.to);
  assert.deepEqual(
    path.map((e) => e.kind),
    ["interface", "forward", "member", "interface", "ingress", "route"],
  );
  assert.ok(!path.some((e) => e.to === vm));
  const nic = topology.nodes[path[0].to].facts;
  assert.ok(nic.gateway && nic.ipv4.length);
  const bridge = topology.nodes[path[1].to],
    iface = topology.nodes[path[2].to],
    guest = topology.nodes[path[3].to];
  assert.equal(bridge.label, iface.facts.network);
  assert.equal(iface.facts.ipv4, guest.facts.address);
  assert.ok(g.without([path[0].from]).has(path[3].to));
}
// Losing just one input must leave a dual-fed asset powered. Losing its
// other input or the alternate cable as well must remove it.
const alternate = g.power.filter((e) => e.cable);
assert.ok(alternate.length);
for (const alt of alternate) {
  const local = g.power.find((e) => e.to === alt.to && e.from !== alt.from);
  for (const cut of [local.from, alt.from, alt.cable]) assert.ok(!g.without([cut]).has(alt.to));
  for (const cut of [alt.from, alt.cable]) assert.ok(g.without([local.from, cut]).has(alt.to));
}
for (const [name, d] of Object.entries(inventory.equipment).filter(([, d]) => d.kind === "ap")) {
  assert.ok(g.without(["device:" + d.poweredBy]).has("device:" + name));
}
assert.deepEqual(compareSnapshots(data, data), []);
const previous = structuredClone(data);
previous.inventory.cables.handoff.a = "old.port";
assert.deepEqual(
  compareSnapshots(previous, data).map((x) => x.path),
  [["inventory", "cables", "handoff", "a"]],
);
assert.throws(() => compareSnapshots({ ...previous, version: 0 }, data));
