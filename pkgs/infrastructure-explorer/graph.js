// The graph has typed relationships. A cable alone never implies IP reachability.
function infrastructure(data) {
  if (data.version !== 1) throw Error("Unsupported inventory version");
  const { nodes, edges } = data.topology;
  const all = Object.entries(edges).map(([id, e]) => ({ id, ...e }));
  const byKind = (...kinds) => all.filter((e) => kinds.includes(e.kind));
  const cables = byKind("cable");
  const power = byKind("power", "placement");
  const virtual = byKind("forward", "interface", "member", "ingress", "unresolved");
  const routes = byKind("route");
  const ids = (links) => [...new Set(links.flatMap((e) => [e.from, e.to]))];

  // Direction follows traffic, not ownership. The interface endpoint
  // belongs to the machine at the other end, even on a virtual NIC.
  const owners = new Map();
  const isGuest = (id) => ["container", "virtual-machine", "virtual machine"].includes(nodes[id].kind);
  const isPort = (id) => ["nic", "virtual NIC"].includes(nodes[id].kind);
  for (const e of byKind("placement", "interface")) {
    let { from: machine, to: part } = e;
    if (e.kind === "interface") {
      if (isPort(machine) === isPort(part)) throw Error("Invalid interface relationship " + e.id);
      if (isPort(machine)) [machine, part] = [part, machine];
      const valid = nodes[part].kind === "nic" ? nodes[machine].kind === "host" : isGuest(machine);
      if (!valid) throw Error("Invalid interface owner for " + part);
    } else if (nodes[machine].kind !== "host" || !(isGuest(part) || nodes[part].kind === "bridge")) {
      throw Error("Invalid placement " + e.id);
    }
    if (owners.has(part) && owners.get(part) !== machine) throw Error("Multiple owners of " + part);
    owners.set(part, machine);
  }
  const owner = (id) => owners.get(id);
  const children = (id) => [...owners.keys()].filter((key) => owner(key) === id);
  function ancestors(id) {
    const path = [];
    for (let key = owner(id); key; key = owner(key)) {
      path.unshift(key);
    }
    return path;
  }
  for (const id of Object.keys(nodes)) {
    if ((isPort(id) || isGuest(id) || nodes[id].kind === "bridge") && !owner(id))
      throw Error("Missing owner for " + id);
  }

  // Multiple feeds are alternatives. Loss of a path is not a power failure.
  function without(removed) {
    const down = new Set(removed);
    let changed;
    do {
      changed = false;
      for (const id of ids(power)) {
        const supplies = power.filter((e) => e.to === id);
        if (
          !down.has(id) &&
          supplies.length &&
          supplies.every((e) => down.has(e.from) || down.has(e.cable))
        ) {
          down.add(id);
          changed = true;
        }
      }
    } while (changed);
    return down;
  }

  // Build a spanning forest for layout only. Render every edge, including
  // cross-links, from the original graph once the positions are known.
  function forest(links, roots) {
    const seen = new Set();
    const queue = [];
    function add(id) {
      const entry = { id, children: [] };
      queue.push(entry);
      seen.add(id);
      return entry;
    }
    const children = roots.filter((id) => nodes[id]).map(add);
    for (const next of [...ids(links), null]) {
      while (queue.length) {
        const entry = queue.shift();
        for (const e of links) {
          const other = e.from === entry.id ? e.to : e.to === entry.id ? e.from : null;
          if (other && !seen.has(other)) entry.children.push(add(other));
        }
      }
      if (next && !seen.has(next)) children.push(add(next));
    }
    return { children };
  }
  function upstream(id) {
    const path = [];
    const seen = new Set();
    while (id && !seen.has(id)) {
      seen.add(id);
      const via = [...routes, ...virtual].find((e) => e.kind !== "unresolved" && e.to === id);
      if (!via) break;
      path.unshift(via);
      id = via.from;
    }
    return path;
  }
  return {
    nodes,
    edges,
    all,
    cables,
    power,
    virtual,
    routes,
    ids,
    forest,
    without,
    upstream,
    owner,
    children,
    ancestors,
  };
}

// Compare declarations only. Arrays preserve order and IDs stay visible in paths.
function compareSnapshots(before, after) {
  if (
    before?.version !== after.version ||
    !before.inventory?.equipment ||
    !before.topology?.nodes ||
    !before.network?.segments
  )
    throw Error("Choose a complete infrastructure.json export with the same version.");
  const changes = [];
  const record = (v) => v && typeof v === "object" && !Array.isArray(v);
  function diff(a, b, path) {
    if (record(a) && record(b)) {
      const keys = new Set([...Object.keys(a), ...Object.keys(b)]);
      for (const k of [...keys].sort())
        diff(Object.hasOwn(a, k) ? a[k] : undefined, Object.hasOwn(b, k) ? b[k] : undefined, [...path, k]);
    } else if (JSON.stringify(a) !== JSON.stringify(b)) {
      changes.push({ path, before: a, after: b });
    }
  }
  diff(before, after, []);
  return changes;
}
