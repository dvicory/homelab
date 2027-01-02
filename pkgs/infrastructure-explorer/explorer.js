const snapshot = JSON.parse(document.getElementById("snapshot").textContent);
const graph = infrastructure(snapshot);
const { nodes, cables, routes, virtual, power, ids } = graph;
const { segments, wanTransit } = snapshot.network;
const select = d3.select;
const entries = Object.entries;
const views = ["Inside hosts", "Fleet", "Physical", "Wiring", "Power", "Segments"];
const roomIds = Object.keys(nodes).filter((id) => nodes[id].kind === "power");
const isMgmt = (e) => e.native === "oob";
const ports = (id) => cables.filter((e) => [e.a, e.b].includes(id.slice(5)));
const title = (id) => nodes[id].label;
const hosts = Object.keys(nodes).filter((id) => nodes[id].kind === "host");
const short = (id) => (nodes[id].kind === "virtual NIC" ? nodes[id].facts.name : title(id));
const ownerPath = (id) => [...graph.ancestors(id), id].map(short).join(" › ");
const pretty = (s) =>
  ({
    ipv4: "IPv4",
    gbps: "Gb/s",
    unit: "Rack unit",
    height: "Height (U)",
    initrd: "Boot network",
    pci: "PCI model",
    ups: "UPS",
    auth: "Authentication",
  })[s] || s.replace(/([A-Z])/g, " $1").replace(/^./, (c) => c.toUpperCase());
const name = (e) => e.run || e.label;
const tone = (e) =>
  e.kind === "unresolved" || e.alternate ? "gold" : e.kind === "power" || isMgmt(e) ? "blue" : "green";
const state = {
  view: views[0],
  group: "Site",
  selected: null,
  wiring: "Data",
  segment: "home",
  route: "",
  removed: new Set(),
};
let links, dark, roots;
const button = (p, text, fn) => p.append("button").text(text).on("click", fn);
const option = (p, value, text) => p.append("option").attr("value", value).text(text);
const empty = (s) => select(s).html("");
const active = (p, yes) => p.attr("aria-pressed", String(yes));

function jump(id, view) {
  if (view) state.view = view;
  state.selected = id;
  render();
}
function pick(id) {
  const kind = nodes[id].kind;
  if (kind === "power") return jump(id, "Power");
  if (kind === "route") {
    state.route = id;
    return jump(id, "Inside hosts");
  }
  if (kind !== "host" && ids(cables).includes(id)) return goWiring(id);
  state.route = "";
  jump(id, "Inside hosts");
}
function goWiring(id) {
  state.wiring = ids(cables.filter((e) => !isMgmt(e))).includes(id) ? "Data" : "Management";
  jump(id, "Wiring");
}
function cable(id) {
  const link = graph.edges[id];
  state.wiring = isMgmt(link) ? "Management" : "Data";
  jump(id, "Wiring");
}
function details(id) {
  const box = empty("aside");
  const left = box.append("div"),
    right = box.append("div");
  const obj = nodes[id];
  const e = graph.edges[id];
  const fields = obj
    ? obj.facts
    : {
        from: e.a || title(e.from),
        to: e.b || title(e.to),
        ...(e.kind === "cable"
          ? {
              run: e.run,
              cableLabel: e.cableLabel,
              color: e.color,
              length: e.lengthCm && e.lengthCm + " cm",
              path: e.path.length > 2 ? e.path.join(" → ") : null,
              patches: e.cords.map((id) => {
                const c = snapshot.inventory.patches[id];
                return [id, c.label, c.color, c.lengthCm && c.lengthCm + " cm"].filter(Boolean).join(" · ");
              }),
              profile: e.profile,
              untagged: e.native,
              tagged: e.tagged.map((v) => v + " · " + (v === "wan" ? wanTransit : segments[v].vlan)),
            }
          : { relation: e.kind }),
      };
  if (graph.owner(id)) {
    const trail = left.append("div").attr("class", "trail");
    for (const key of graph.ancestors(id)) {
      button(trail, title(key), () => jump(key, "Inside hosts"));
      trail.append("span").text("›");
    }
  }
  left
    .append("div")
    .attr("class", "kicker")
    .text(obj ? obj.kind : e.kind);
  left.append("h2").text(obj ? obj.label : e.label);
  if (dark.has(id)) left.append("p").attr("class", "alert").text("Unavailable in this simulation");
  const dl = left.append("dl");
  for (const [k, v] of entries(fields)) {
    if ((k === "host" && graph.owner(id)) || v == null || (Array.isArray(v) && !v.length)) continue;
    dl.append("dt").text(pretty(k));
    dl.append("dd").text(Array.isArray(v) ? v.join(", ") : typeof v === "boolean" ? (v ? "Yes" : "No") : v);
  }
  const related = (label, hint, fn) =>
    button(right, label, fn).attr("class", "related").append("small").text(hint);
  const connected = (
    state.view === "Inside hosts" ? [...virtual, ...routes.filter((r) => r.to === state.route)] : links
  ).filter(
    (l) => (l.from === id || l.to === id) && !(state.view === "Inside hosts" && l.kind === "interface"),
  );
  if (
    !obj ||
    connected.length ||
    ids(power).includes(id) ||
    (obj.kind === "nic" && ports(id).length) ||
    obj.kind === "gateway"
  )
    right.append("h3").text(obj ? "Connections" : "Endpoints");
  if (obj) {
    for (const item of connected) {
      const peer = item.from === id ? item.to : item.from;
      related(title(peer), name(item), () => jump(item.id));
    }
    if (obj.kind === "nic")
      for (const wire of ports(id))
        related(wire.a === id.slice(5) ? wire.b : wire.a, wire.label, () => cable(wire.id));
    if (obj.kind === "gateway" && !state.route)
      for (const route of routes) related(title(route.to), "Trace →", () => pick(route.to));
    if (ids(virtual).includes(id) && state.view !== "Inside hosts")
      related("Inside host", "Interfaces →", () => {
        state.route = "";
        jump(id, "Inside hosts");
      });
    if (ids(cables).includes(id) && state.view !== "Wiring")
      related("Physical wiring", "Ports →", () => goWiring(id));
    if (ids(power).includes(id) && state.view !== "Power")
      related("Power supply", "Dependencies →", () => jump(id, "Power"));
  } else for (const key of [e.from, e.to]) related(title(key), nodes[key].kind, () => jump(key));
  if (e?.kind === "cable") {
    for (const end of [e.a, e.b])
      if (nodes["port:" + end]) related("Inside host", end, () => pick("port:" + end));
  }
  if (state.view === "Power" && obj)
    active(
      button(right, state.removed.has(id) ? "Restore in simulation" : "Simulate loss", () => toggle(id)),
      state.removed.has(id),
    );
  const sources = obj
    ? [obj.source]
    : e.kind === "cable"
      ? ["modules/den/infrastructure/cabling.nix", "modules/den/network/links.nix"]
      : [nodes[e.from].source, nodes[e.to].source];
  if (obj?.kind === "nic" && fields.ipv4) sources.push(obj.source.replace("facter.json", "default.nix"));
  if (e?.kind === "forward") sources.push("modules/den/aspects/virtualization/compute.nix");
  if (obj && id.startsWith("device:")) sources.push("modules/den/infrastructure/catalog.nix");
  if (obj && graph.children(id).some((key) => nodes[key].facts.attachment))
    left.append("p").text("Required connection only. No VM or port assignment has been activated.");
  if (e?.kind === "cable" && e.profile === "router" && [e.a, e.b].some((end) => nodes["port:" + end])) {
    left.append("p").text("The cable ends at the server. Inspect the NIC for the unresolved VM handoff.");
  }
  right.append("h3").text("Declared in");
  for (const file of new Set(sources)) right.append("code").attr("class", "source").text(file);
}

// Keep the machine intact during a trace. Only the route markers change.
function drawHosts() {
  const panel = select("#machines");
  const path = state.route ? ids(links).filter((id) => nodes[id].kind !== "host") : [];
  if (path.length) {
    const ribbon = panel.append("div").attr("class", "route-trail");
    path.forEach((key, index) => {
      if (index) ribbon.append("span").text("→");
      button(ribbon, short(key), () => jump(key));
    });
  }
  function component(parent, id, style, label = short(id)) {
    const item = active(
      button(parent, "", () => jump(id)),
      state.selected === id,
    )
      .attr("class", "component " + style)
      .attr("data-id", id)
      .attr("aria-label", ownerPath(id));
    item.classed("on-path", path.includes(id));
    item.append("b").text(label);
    return item;
  }
  function group(parent, label, style) {
    parent.append("h3").text(label);
    return parent.append("div").attr("class", style);
  }
  for (const id of hosts) {
    const hardware = graph.children(id);
    const host = panel.append("section").attr("class", "machine").attr("data-owner", id);
    const heading = component(host, id, "machine-name");
    heading.append("small").text("Physical host · " + nodes[id].facts.location);
    const grid = group(host, "Physical interfaces", "port-grid");
    for (const nic of hardware.filter((key) => nodes[key].kind === "nic")) {
      const { gbps, driver } = nodes[nic].facts;
      const card = component(grid, nic, "socket");
      card.append("small").text([gbps && gbps + " Gb/s", driver].filter(Boolean).join(" · "));
      const wire = ports(nic)[0];
      card
        .append("span")
        .attr("class", "peer")
        .text(wire ? (wire.a === nic.slice(5) ? wire.b : wire.a) : "No cable declared");
    }
    const bridges = hardware.filter((key) => nodes[key].kind === "bridge");
    if (bridges.length) {
      const fabrics = group(host, "Virtual networking", "stack");
      for (const bridge of bridges) {
        const line = component(fabrics, bridge, "bridge");
        const via = virtual.find((e) => e.kind === "forward" && e.to === bridge);
        line.append("small").text(via ? title(via.from) + " → " + via.label : "Host bridge");
      }
    }
    const guests = hardware.filter((key) => !["nic", "bridge"].includes(nodes[key].kind));
    if (!guests.length) continue;
    const gridGuests = group(host, "Guests", "guest-grid");
    for (const guest of guests) {
      const card = gridGuests.append("section").attr("data-owner", guest).attr("class", "guest");
      const label = component(card, guest, "guest-name");
      label.append("small").text(pretty(nodes[guest].kind));
      for (const iface of graph.children(guest)) {
        const { network, ipv4 } = nodes[iface].facts;
        const gap = virtual.find((e) => e.kind === "unresolved" && e.to === iface);
        if (gap) {
          component(card, iface, "gap", title(gap.from) + " → " + short(iface))
            .append("small")
            .text("Unresolved");
        } else {
          component(card, iface, "vnic").append("small").text([network, ipv4].filter(Boolean).join(" · "));
        }
      }
    }
  }
  const gateways = ids(virtual).filter((key) => nodes[key].kind === "gateway");
  if (gateways.length) {
    const apps = group(panel, "Application ingress", "stack");
    for (const gateway of gateways) {
      const ingress = virtual.find((e) => e.kind === "ingress" && e.to === gateway);
      const line = component(apps, gateway, "gateway");
      line.append("small").text(title(ingress.from) + " · " + ingress.label);
      if (state.route && routes.some((e) => e.from === gateway && e.to === state.route)) {
        component(apps, state.route, "service").append("small").text(nodes[state.route].facts.exposure);
      }
    }
  }
}

function draw() {
  const svg = empty("svg");
  // Put the busiest leaves on the inside of each fan of cables so
  // additional cross-links can reach the adjacent branch.
  const tree = d3.hierarchy(graph.forest(links, roots));
  if (state.view === "Wiring") {
    const degree = (n) => links.filter((e) => e.from === n.data.id || e.to === n.data.id).length;
    tree.eachBefore((parent) => {
      if (!parent.children || parent.children.length < 2 || parent.children.some((c) => c.children)) return;
      const siblings = parent.parent?.children || [];
      const direction = siblings.indexOf(parent) < siblings.length / 2 ? 1 : -1;
      parent.children.sort((a, b) => direction * (degree(a) - degree(b)));
    });
  }
  const vertical = tree.height > 4;
  d3
    .tree()
    .nodeSize(vertical ? [158, 93] : [84, 193])
    .separation(() => 1)(tree);
  const points = new Map(
    tree
      .descendants()
      .slice(1)
      .map((n) => [n.data.id, vertical ? { x: n.x, y: n.y } : { x: n.y, y: n.x }]),
  );
  const values = [...points.values()];
  const [x0, x1] = d3.extent(values, (p) => p.x),
    [y0, y1] = d3.extent(values, (p) => p.y);
  const w = x1 - x0 + 176,
    h = y1 - y0 + 112;
  svg
    .attr("viewBox", [x0 - 88, y0 - 56, w, h].join(" "))
    .style("min-width", Math.round(w * 0.85) + "px")
    .style("max-width", w * 1.3 + "px");
  const focus = state.selected;
  const line = vertical ? d3.linkVertical() : d3.linkHorizontal();
  const action = (g, id, label) =>
    g
      .attr("tabindex", 0)
      .attr("role", "button")
      .attr("aria-label", label)
      .on("click", () => jump(id))
      .on("keydown", (event) => {
        if (event.key === "Enter" || event.key === " ") {
          event.preventDefault();
          jump(id);
        }
      });
  for (const e of links) {
    const a = points.get(e.from),
      b = points.get(e.to);
    const selected = focus === e.id;
    const lost =
      dark.has(e.from) || dark.has(e.to) || (state.view === "Power" && state.removed.has(e.cable));
    const color = lost ? "red" : tone(e);
    let d = line({ source: [a.x, a.y], target: [b.x, b.y] });
    if (a.x === b.x && !vertical)
      d = "M" + (a.x + 61) + "," + a.y + " q62," + (b.y - a.y) / 2 + " 0," + (b.y - a.y);
    const g = action(
      svg.append("g").attr("class", "connection"),
      e.id,
      title(e.from) + " to " + title(e.to),
    );
    g.append("title").text([e.a || title(e.from), e.label, e.b || title(e.to)].join(" · "));
    g.append("path").attr("class", "hit").attr("d", d);
    g.append("path")
      .attr("class", "wire")
      .attr("d", d)
      .attr("stroke", "var(--" + color + ")")
      .attr("opacity", selected || e.from === focus || e.to === focus ? 1 : 0.56)
      .attr("stroke-dasharray", lost || e.kind === "unresolved" || e.alternate ? "5 5" : null)
      .style("stroke-width", selected ? 4 : null);
  }
  for (const [id, p] of points) {
    const n = nodes[id];
    const chosen = id === focus;
    const hue = dark.has(id) ? "red" : n.facts.attachment ? "gold" : n.kind === "power" ? "blue" : "green";
    const g = action(
      svg
        .append("g")
        .attr("class", "vertex")
        .attr("transform", "translate(" + p.x + "," + p.y + ")"),
      id,
      n.label,
    );
    g.append("rect")
      .attr("x", -69)
      .attr("y", -28)
      .attr("width", 138)
      .attr("height", 56)
      .attr("rx", 9)
      .attr("fill", "var(--panel)")
      .attr("stroke", chosen || hue !== "green" ? "var(--" + hue + ")" : "var(--line)")
      .attr("stroke-width", chosen ? 2.6 : 1.3);
    g.append("circle")
      .attr("cx", -55)
      .attr("cy", -8)
      .attr("r", 3.5)
      .attr("fill", "var(--" + hue + ")");
    g.append("text").attr("x", -46).attr("y", -4).attr("font-weight", 650).text(n.label);
    const info = dark.has(id)
      ? "Unavailable"
      : n.facts.attachment || n.facts.location || (n.facts.gbps ? n.facts.gbps + " Gb · NIC" : n.kind);
    g.append("text").attr("x", -56).attr("y", 15).attr("class", "detail").text(info);
  }
}
function toggle(id) {
  if (state.removed.has(id)) state.removed.delete(id);
  else state.removed.add(id);
  render();
}
function drawPhysical(panel, filters) {
  const { equipment, locations, racks, panels, catalog } = snapshot.inventory;
  const at = (items, key) => entries(items).filter(([, item]) => item.location === key);
  const count = (items) => Object.keys(items).length;
  filters.append("span").text(count(locations) + " locations · " + count(racks) + " racks");
  const rooms = panel.append("div").attr("class", "rooms");
  const placement = (d) => [d.rack && "Rack " + d.rack, d.unit && "U" + d.unit].filter(Boolean).join(" · ");
  const roomKeys = Object.keys(locations).sort(
    (a, b) =>
      at(racks, b).length - at(racks, a).length || at(equipment, b).length - at(equipment, a).length,
  );
  for (const key of roomKeys) {
    const room = rooms.append("section").attr("class", "machine").attr("data-location", key);
    const place = locations[key];
    room.append("div").attr("class", "kicker").text(snapshot.fleet.sites[place.site].label);
    room.append("h2").text(place.label);
    for (const [id, rack] of at(racks, key)) {
      room.append("small").text("Rack " + id + " · " + (rack.units ? rack.units + "U" : "height unknown"));
    }
    const list = room.append("div").attr("class", "stack");
    for (const [id, d] of at(equipment, key)) {
      const line = button(list, "", () => pick("device:" + id)).attr("class", "component");
      line.append("b").text(id);
      line.append("small").text(placement(d) || (d.kind === "ap" ? d.label : d.model));
      if (d.poe) {
        const trace = snapshot.inventory.cables[d.poe];
        const origin = locations[equipment[d.poweredBy].location].label;
        const link = button(list, "", () => cable("cable:" + d.poe)).attr("class", "drop");
        link.append("span").text("PoE from " + origin + " ↗");
        link.append("code").text(trace.path.join(" → "));
      }
    }
    for (const [id, d] of at(panels, key))
      list.append("small").text([id, placement(d), d.ports.length + " ports"].filter(Boolean).join(" · "));
  }
  const box = panel.append("section").attr("class", "machine faceplate");
  const controls = box.append("div").attr("class", "row");
  controls.append("strong").text("Port planner");
  const switches = controls.append("select").attr("aria-label", "Switch");
  controls.append("small").text("Candidate model");
  const models = controls.append("select").attr("aria-label", "Candidate model");
  const body = box.append("div");
  const ids = Object.keys(snapshot.portPlans).sort(
    (a, b) =>
      Number(!!catalog[equipment[a].model].variants.length) -
      Number(!!catalog[equipment[b].model].variants.length),
  );
  for (const id of ids) option(switches, id, id + " · " + locations[equipment[id].location].label);
  function change() {
    models.html("");
    const plan = snapshot.portPlans[switches.property("value")];
    for (const key of Object.keys(plan.candidates)) option(models, key, catalog[key].label);
    show();
  }
  function show() {
    const id = switches.property("value"),
      key = models.property("value");
    const plan = snapshot.portPlans[id],
      model = catalog[key],
      result = plan.candidates[key];
    const ports = snapshot.switches[id];
    body.html("");
    const status = [result.socketsFit ? "Enough compatible sockets" : "Cannot fit all links"];
    if (plan.watts !== 0)
      status.push((plan.watts ?? "?") + " W load / " + (model.poeBudgetW ?? "?") + " W budget");
    if (result.powerFits === false) status.push("Over budget");
    body
      .append("p")
      .text(status.join(" · "))
      .style("color", result.socketsFit && result.powerFits !== false ? "var(--green)" : "var(--red)");
    body.append("small").text(model.note);
    const strip = body.append("div");
    const groups = new Map();
    const readout = body.append("div").attr("class", "port-info").attr("aria-live", "polite");
    const rows = body.append("div").attr("class", "drops");
    const poe = { at: "PoE+", bt: "PoE++" };
    const selectPorts = (numbers, alias) => {
      strip.selectAll("button").each(function () {
        active(select(this), numbers.includes(this.value));
      });
      rows.selectAll("button").each(function () {
        active(select(this), this.value === alias);
      });
    };
    for (const [number, spec] of entries(model.ports).sort(([a], [b]) =>
      a.localeCompare(b, "en", { numeric: true }),
    )) {
      const assigned = entries(ports).find(([, p]) => p.socket === number)?.[0];
      const description = [
        spec.medium.toUpperCase(),
        spec.mbps / 1000 + " Gb/s",
        poe[spec.poe],
        spec.poeIn && "PoE input",
        spec.management && "Management only",
        assigned || "No recorded assignment",
      ]
        .filter(Boolean)
        .join(" · ");
      const group = spec.management ? "Management" : spec.medium.toUpperCase();
      if (!groups.has(group)) {
        strip.append("small").text(group);
        groups.set(group, strip.append("div").attr("class", "sockets"));
      }
      const socket = button(groups.get(group), number, () => {
        selectPorts([number], assigned);
        const options = entries(result.eligible)
          .filter(([, ns]) => ns.includes(number))
          .map(([a]) => a);
        readout.text(
          number +
            " · " +
            description +
            " · " +
            (options.length ? "Fits " + options.join(", ") : "No matching link"),
        );
      })
        .property("value", number)
        .attr("class", spec.poe || "")
        .classed("long", number.length > 6)
        .attr("title", description)
        .attr("aria-label", number + " · " + description);
      active(socket, false);
    }
    for (const [alias, p] of entries(ports)) {
      const need = plan.needs[alias],
        choices = result.eligible[alias];
      const row = button(rows, "", () => {
        selectPorts(choices, alias);
        readout.text(
          [
            need.medium.toUpperCase(),
            need.minMbps / 1000 + " Gb/s",
            poe[need.poe],
            need.watts && need.watts + " W",
            need.note,
            choices.length ? choices.length + " compatible" : "No compatible port",
          ]
            .filter(Boolean)
            .join(" · "),
        );
        button(readout, "Trace cable →", () => cable("cable:" + need.cable));
      }).property("value", alias);
      active(row, false);
      const peer = equipment[p.physicalPeer.split(".")[0]];
      row.append("b").text(alias + " → " + p.physicalPeer + " · " + locations[peer.location].label);
      const vlan = p.native ? "Native " + (p.pvid ?? p.native) : "Tagged only";
      row
        .append("small")
        .text(
          [
            p.peer !== p.physicalPeer && p.peer,
            vlan,
            p.tagged.length && (p.native ? "Tagged " : "") + p.tagged.join(" / "),
          ]
            .filter(Boolean)
            .join(" · "),
        );
      row
        .append("span")
        .text(!choices.length ? "No fit" : p.socket ? "Socket " + p.socket : choices.length + " possible");
    }
    readout.text("Select a link to highlight possible sockets, or a socket to see which links fit.");
  }
  switches.on("change", change);
  models.on("change", show);
  if (ids.length) change();
}
// Placement, environment and VPN participation are independent.
function drawFleet(panel, filters, fleet) {
  const { sites, machines, overlays } = fleet;
  filters.append("small").text("Group by");
  for (const group of ["Site", "Environment", "VPN"])
    active(
      button(filters, group, () => {
        state.group = group;
        jump(null);
      }),
      state.group === group,
    );
  const groups = new Map();
  function add(group, name) {
    if (!groups.has(group)) groups.set(group, []);
    if (name) groups.get(group).push(name);
  }
  if (state.group === "Site") for (const id of Object.keys(sites)) add(id);
  if (state.group === "VPN") for (const id of Object.keys(overlays)) add(id);
  for (const [name, machine] of entries(machines)) {
    if (state.group === "VPN") {
      for (const [id, overlay] of entries(overlays)) if (overlay.members[name]) add(id, name);
    } else add(state.group === "Site" ? machine.site : machine.environment, name);
  }
  for (const [id, names] of groups) {
    const site = state.group === "Site" && sites[id];
    const vpn = state.group === "VPN" && overlays[id];
    const group = panel.append("section").attr("class", "machine");
    group
      .append("div")
      .attr("class", "kicker")
      .text(vpn ? vpn.provider : state.group);
    group.append("h2").text(site ? site.label : id || "No environment declared");
    const list = group.append("div").attr("class", "stack");
    const parent = (name) => (names.includes(machines[name].host) ? machines[name].host : name);
    names.sort(
      (a, b) =>
        parent(a).localeCompare(parent(b)) || Number(!!machines[a].host) - Number(!!machines[b].host),
    );
    for (const name of names) {
      const m = machines[name];
      const node = (m.host ? "guest:" : "device:") + name;
      const row = nodes[node] ? button(list, "", () => pick(node)) : list.append("div");
      row.attr("class", "component fleet-row").classed("fleet-child", parent(name) !== name);
      row.append("b").text(name);
      const context = [
        m.host ? m.kind + " on " + m.host : nodes[node]?.facts.location || m.kind,
        !site && sites[m.site].label,
        state.group !== "Environment" && m.environment,
      ];
      row.append("small").text(context.filter(Boolean).join(" · "));
      if (vpn && vpn.members[name].offerExit) row.append("mark").text("Offers exit");
    }
    if (site)
      for (const [service, gateway] of entries(site.gateways)) {
        group.append("h3").text(service + " gateway · preference order");
        group.append("strong").text(gateway.members.join(" → "));
        const nets = group.append("div").attr("class", "row");
        for (const net of gateway.networks) {
          if (id === "home" && segments[net])
            button(nets, net, () => {
              state.segment = net;
              jump(null, "Segments");
            });
          else nets.append("small").text(net);
        }
      }
  }
  panel.append("p").text(
    {
      Site: "Placement determines the site. Gateway preference does not identify the active owner.",
      Environment: "Den supplies each machine’s environment independently of its physical location.",
      VPN: "Declared participants only. Exit offers, route approval and access permissions are separate.",
    }[state.group],
  );
}

function drawRequirements(network) {
  const area = select("#requirements");
  const required = snapshot.fleet.sites.home.requirements[network];
  const labels = {
    gateway: "Gateway",
    sync: "Peer sync",
    upstream: "Upstream",
    ssid: "SSID",
    attachment: "Local attachment",
  };
  const paths = snapshot.network.paths[network];
  area.append("h3").text("Required endpoints");
  const grid = area.append("div").attr("class", "guest-grid");
  for (const [name, reasons] of entries(required)) {
    const node = (snapshot.fleet.machines[name]?.host ? "guest:" : "device:") + name;
    const card = button(grid, "", () => pick(node)).attr("class", "component");
    card.append("b").text(name);
    card
      .append("small")
      .text(
        reasons.map(({ kind, source }) => [labels[kind], source].filter(Boolean).join(" · ")).join(", "),
      );
  }
  const counts = d3.rollup(
    paths,
    (ps) => ps.length,
    (path) => path.status,
  );
  area.append("h3").text("Endpoint pairs · " + [...counts].map(([k, n]) => n + " " + k).join(" · "));
  for (const { src, dst, status } of paths.filter((p) => p.status !== "wired"))
    area
      .append("div")
      .attr("class", status === "missing" ? "alert" : "conditional")
      .text(src + " ↔ " + dst + " · " + status);
}
function render() {
  const nav = empty("nav"),
    filters = empty("#filters"),
    impact = empty("#impact");
  const legend = empty(".legend");
  const key = (color, label) =>
    legend
      .append("span")
      .style("--color", "var(--" + color + ")")
      .text(label);
  const note = (text) => select("#explain").text(text);
  for (const view of views)
    active(
      button(nav, view, () => jump(null, view)),
      state.view === view,
    );
  const fleetView = ["Fleet", "Physical"].includes(state.view);
  const panel = empty("#fleet").property("hidden", !fleetView);
  select(".layout").property("hidden", fleetView);
  empty("#requirements");
  if (fleetView) {
    select("#find").property("value", "");
    if (state.view === "Physical") return drawPhysical(panel, filters);
    return drawFleet(panel, filters, snapshot.fleet);
  }
  roots = [];
  dark = new Set();
  if (state.view === "Wiring" || state.view === "Segments") {
    if (state.view === "Wiring") {
      for (const mode of ["Data", "Management"])
        active(
          button(filters, mode, () => {
            state.wiring = mode;
            jump(null);
          }),
          mode === state.wiring,
        );
      links = cables.filter((e) => isMgmt(e) === (state.wiring === "Management"));
      note(
        "Select a device or cable to inspect the actual port declarations. Logical switch names still need matching to socket labels. Physical connections say nothing about current link state.",
      );
    } else {
      const choices = filters.append("select").attr("aria-label", "Choose network");
      for (const [id, s] of entries(segments).sort((a, b) => a[1].vlan - b[1].vlan))
        option(choices, id, id + " · VLAN " + s.vlan);
      option(choices, "wan", "WAN · transit " + wanTransit);
      option(choices, "oob", "Out of band");
      drawRequirements(state.segment);
      choices.property("value", state.segment).on("change", (event) => {
        state.segment = event.target.value;
        jump(null);
      });
      const s = segments[state.segment];
      links = cables.filter(
        (e) => e.site === "home" && (e.native === state.segment || e.tagged.includes(state.segment)),
      );
      filters
        .append("span")
        .text(
          s
            ? [s.ipv4, s.ssid && "SSID " + s.ssid, s.internet ? "Internet allowed" : "No Internet"]
                .filter(Boolean)
                .join("  ·  ")
            : state.segment === "wan"
              ? "Untagged at the ONT"
              : "Management only",
        );
      note(
        "Wired pairs have a declared cable path. Conditional pairs need an unresolved VM attachment. Neither result measures live access or firewall permissions.",
      );
    }
    key(
      state.wiring === "Management" && state.view === "Wiring" ? "blue" : "green",
      links.length + " cables",
    );
    legend.append("small").text("Select a line for both ports and VLANs");
    const sources = links.filter((e) => !links.some((other) => other.to === e.from));
    roots = [(sources[0] || links[0]).from];
  } else if (state.view === "Inside hosts") {
    const menu = filters.append("select").attr("aria-label", "Trace a route");
    option(menu, "", "Host overview");
    for (const e of routes) option(menu, e.to, "Trace " + title(e.to));
    menu.property("value", state.route).on("change", (event) => {
      state.route = event.target.value;
      jump(state.route || null);
    });
    links = state.route ? graph.upstream(state.route) : virtual;
    roots = hosts;
    if (state.route) key("green", "Selected ingress path");
    else key("gold", "Unresolved attachment");
    legend.append("small").text("Select a component to inspect its connections");
    note(
      state.route
        ? "Highlights follow declared LAN ingress. DNS, reachability and service health are not measured."
        : "Select a guest interface to see its bridge. The router VM still needs a connection to the physical port.",
    );
  } else {
    links = power;
    roots = roomIds;
    filters.append("span").text("Simulate loss");
    for (const id of roomIds)
      active(
        button(filters, title(id), () => toggle(id)),
        state.removed.has(id),
      );
    for (const e of links.filter((e) => e.cable))
      active(
        button(filters, e.alternate ? "Alternate feed" : nodes[e.to].facts.location + " drop", () =>
          toggle(e.cable),
        ),
        state.removed.has(e.cable),
      );
    button(filters, "Reset", () => {
      state.removed.clear();
      render();
    });
    dark = graph.without(state.removed);
    const affected = ids(links).filter((id) => dark.has(id) && !roomIds.includes(id));
    for (const id of affected) button(impact, title(id), () => jump(id)).attr("class", "alert");
    key("blue", "Power");
    key("green", "Hosted on");
    key("red", affected.length + " unavailable");
    note(
      "A room outage assumes its UPS is exhausted. The dashed alternate PoE feed is an assumption. Toggle it off to compare. This view follows power and placement only. A powered router still needs a working path and authority to take over.",
    );
  }
  const inside = state.view === "Inside hosts";
  const visible = inside
    ? [
        ...hosts,
        ...Object.keys(nodes).filter(graph.owner),
        ...ids(virtual),
        ...virtual.map((e) => e.id),
        state.route,
      ]
    : ids(links);
  if (!visible.includes(state.selected) && !links.some((e) => e.id === state.selected)) {
    state.selected =
      links.find((e) => e.run && [e.a, e.b].some((end) => nodes["port:" + end]))?.id ||
      links.find((e) => e.run)?.id ||
      roots[0] ||
      links[0].from;
  }
  select(".scroll").property("hidden", inside);
  empty("#machines").property("hidden", !inside);
  if (inside) drawHosts();
  else draw();
  details(state.selected);
  select("#find").property("value", nodes[state.selected] ? state.selected : "");
  const table = empty("#connections");
  for (const e of links) {
    const row = table.append("tr");
    button(row.append("td"), name(e), () => jump(e.id));
    for (const text of [e.a || title(e.from), e.b || title(e.to), e.profile || e.kind])
      row.append("td").text(text);
  }
}
select("#summary").text(
  Object.keys(snapshot.inventory.equipment).length +
    " devices · " +
    cables.length +
    " cables · " +
    routes.length +
    " routes",
);
const find = select("#find");
option(find, "", "Jump to an object…");
// Qualify ports by owner. Two machines can have the same interface name.
const groups = d3.group(Object.keys(nodes), (id) => {
  const host = graph.ancestors(id)[0];
  if (host) return "Inside " + title(host);
  if (nodes[id].kind === "route") return "Application routes";
  if (nodes[id].kind === "power") return "Power";
  return "Equipment and gateways";
});
for (const [label, keys] of groups) {
  const group = find.append("optgroup").attr("label", label);
  for (const id of keys.sort((a, b) => ownerPath(a).localeCompare(ownerPath(b))))
    option(group, id, ownerPath(id));
}
find.on("change", (event) => {
  if (event.target.value) pick(event.target.value);
});
select("#dismiss").on("click", () => select("#changes").attr("hidden", ""));
select("#compare").on("click", () => document.getElementById("file").click());
select("#file").on("change", async (event) => {
  const file = event.target.files[0];
  if (!file) return;
  event.target.value = "";
  const table = empty("#diff");
  select("#changes").attr("hidden", null);
  try {
    const changes = compareSnapshots(JSON.parse(await file.text()), snapshot);
    select("#changeTitle").text(changes.length + " field changes from " + file.name);
    for (const change of changes) {
      const tr = table.append("tr");
      tr.append("td").text(change.path.join(" / "));
      for (const v of [change.before, change.after])
        tr.append("td").text(v === undefined ? "—" : JSON.stringify(v));
    }
  } catch {
    select("#changeTitle").text("Choose a complete infrastructure.json export with the same version.");
  }
});
select("#save").on("click", () => {
  const url = URL.createObjectURL(
    new Blob([JSON.stringify(snapshot, null, 2)], { type: "application/json" }),
  );
  const a = document.createElement("a");
  a.href = url;
  a.download = "infrastructure.json";
  a.click();
  URL.revokeObjectURL(url);
});
render();
