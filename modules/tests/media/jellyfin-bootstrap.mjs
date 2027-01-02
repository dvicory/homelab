import assert from "node:assert/strict";
import fs from "node:fs";
import vm from "node:vm";

const bootstrap = fs.readFileSync(process.argv[2], "utf8").replace(
  'import fs from "node:fs";',
  "const fs = testFs;"
);

async function exercise({ existing = false, keyFailure = false, logoutFailure = false, starting = false } = {}) {
  const apiKey = "jellarr-key";
  let keys = existing ? [{ AppName: "Jellarr", AccessToken: apiKey }] : [];
  let created = 0;
  let loggedOut = 0;
  let output;
  const keyFailureError = new Error("fixture key acquisition failure");
  let healthChecks = 0;
  let healthy = false;
  const reply = (status, body = null) => ({
    ok: status >= 200 && status < 300,
    status,
    text: async () => body === null ? "" : JSON.stringify(body),
  });
  const fetch = async (url, options = {}) => {
    const path = new URL(url).pathname;
    if (path === "/health") {
      const body = starting && healthChecks++ === 0 ? "Degraded" : "Healthy";
      healthy = body === "Healthy";
      return { ...reply(200), text: async () => body };
    }
    if (path === "/Users/AuthenticateByName") {
      assert.equal(healthy, true, "authentication waits for native Healthy, not Degraded HTTP 200");
      return reply(200, { AccessToken: "admin-session" });
    }
    if (path === "/Sessions/Logout") {
      loggedOut += 1;
      return reply(logoutFailure ? 500 : 204);
    }
    if (path === "/Auth/Keys") {
      if (keyFailure) throw keyFailureError;
      if (options.method === "POST") {
        created += 1;
        keys = [{ AppName: new URL(url).searchParams.get("app"), AccessToken: apiKey }];
        return reply(204);
      }
      return reply(200, { Items: keys });
    }
    return reply(404);
  };
  const testFs = {
    readFileSync: () => "password\n",
    writeFileSync: (_path, contents, options) => {
      assert.equal(options.mode, 0o400);
      output = contents;
    },
  };
  const run = vm.runInNewContext(`(async () => { ${bootstrap} })()`, {
    testFs, fetch, URL, process: { env: { JELLYFIN_URL: "http://jellyfin.local" } },
    setTimeout,
  });
  if (keyFailure) await assert.rejects(run, error => error === keyFailureError);
  else await run;
  assert.equal(created, existing || keyFailure ? 0 : 1);
  assert.equal(output, keyFailure ? undefined : apiKey + "\n");
  assert.equal(loggedOut, 1, "temporary administrator session is logged out on success and failure");
  if (starting) assert.equal(healthChecks, 2, "the native degraded response is not mistaken for application readiness");
}

await exercise();
await exercise({ existing: true, logoutFailure: true });
await exercise({ keyFailure: true, logoutFailure: true });
await exercise({ starting: true });

const reconcile = fs.readFileSync(process.argv[3], "utf8")
  .replace('import { execFileSync } from "node:child_process";', "")
  .replace('import fs from "node:fs";', "");
const config = fs.readFileSync(process.argv[4], "utf8");
const env = JSON.parse(fs.readFileSync(process.argv[5], "utf8"));
const folders = [
  ["Movies", "movies", "/media/movies"],
  ["Shows", "tvshows", "/media/tv"],
  ["Shows 4K", "tvshows", "/media/tv-4k"],
  ["Other", "movies", "/media/other"],
].map(([Name, CollectionType, path]) => ({
  Name, CollectionType, ItemId: Name, Locations: [path],
  LibraryOptions: { PathInfos: [{ Path: path }], PreferredMetadataLanguage: "fr", EnableRealtimeMonitor: false },
}));
let scans = 0;
let writes = 0;
let lastResult = { Status: "Completed", EndTimeUtc: "old" };
async function monitor(state = "Idle", outcome = "Completed") {
  let accepted = false;
  let polls = 0;
  let created = false;
  const process = { env };
  const fetch = async (url, options) => {
    assert.ok(created, "Jellarr runs before monitoring reconciliation");
    assert.match(options.headers.Authorization, /Token="jellarr-key"/);
    const path = new URL(url).pathname;
    if (path === "/Library/VirtualFolders") return { ok: true, json: () => structuredClone(folders) };
    if (path === "/ScheduledTasks" || path === "/ScheduledTasks/scan") {
      // A queued task can briefly look idle with the previous successful result.
      if (accepted && ++polls === 2) state = "Running";
      if (accepted && polls === 3) {
        state = "Idle";
        lastResult = { Status: outcome, EndTimeUtc: String(scans) };
      }
      const task = { Key: "RefreshLibrary", Id: "scan", State: state, LastExecutionResult: lastResult };
      return { ok: true, json: () => path === "/ScheduledTasks" ? [task] : task };
    }
    assert.equal(options.method, "POST");
    if (path === "/Library/VirtualFolders/LibraryOptions") {
      assert.equal(state, "Idle", "must not race an in-flight scan");
      const { Id, LibraryOptions } = JSON.parse(options.body);
      const folder = folders.find(item => item.ItemId === Id);
      assert.deepEqual(LibraryOptions, { ...folder.LibraryOptions, EnableRealtimeMonitor: true });
      folder.LibraryOptions = LibraryOptions;
      writes++;
    } else {
      assert.equal(path, "/ScheduledTasks/Running/scan");
      if (outcome === "Rejected") return { ok: false, status: 503 };
      accepted = true;
      scans++;
    }
    return { ok: true, status: 204 };
  };
  await vm.runInNewContext(`(async () => { ${reconcile} })()`, {
    execFileSync: () => { created = true; }, process, fetch,
    setTimeout: resolve => {
      folders[0].LibraryOptions.PreferredMetadataLanguage = "de";
      state = "Idle";
      resolve();
    },
    fs: { readFileSync: path => ({ "/config/config.yml": config, "/run/jellarr/api-key": "jellarr-key\n" })[path] },
  });
  if (accepted) assert.equal(polls, 3, "wait for a fresh result, not just HTTP 204 or the previous result");
  return process.exitCode ?? 0;
}
assert.equal(await monitor(), 0);
assert.equal(await monitor(), 0);
assert.deepEqual(folders.map(folder => folder.LibraryOptions.EnableRealtimeMonitor), [true, true, true, false]);
assert.deepEqual([writes, scans], [3, 2], "unchanged libraries need fresh activation evidence but no writes");
folders[0].LibraryOptions.EnableRealtimeMonitor = false;
assert.equal(await monitor("Running"), 0);
assert.deepEqual([writes, scans], [4, 3], "start one post-repair scan after the active scan ends");
folders[0].LibraryOptions.EnableRealtimeMonitor = false;
await assert.rejects(monitor("Cancelling"), /not available/);
assert.equal(await monitor("Idle", "Rejected"), 42, "a saved option without a scan must fail the Job");
assert.equal(await monitor(), 0);
assert.deepEqual([writes, scans], [5, 4], "retry a rejected start without rewriting the saved option");
for (const outcome of ["Failed", "Cancelled"]) {
  folders[0].LibraryOptions.EnableRealtimeMonitor = false;
  assert.equal(await monitor("Idle", outcome), 42, "an unsuccessful asynchronous scan must fail the Job");
  const previous = scans;
  assert.equal(await monitor(), 0);
  assert.equal(scans, previous + 1, "an unsuccessful scan must not turn into a no-op success");
}
folders[0].LibraryOptions.EnableRealtimeMonitor = false;
folders[0].Locations.push("/media/other");
const beforeMismatch = writes;
await assert.rejects(monitor(), /Movies/);
assert.equal(writes, beforeMismatch, "an undeclared second root must prevent option writes");
folders[0].Locations = ["/media/other"];
await assert.rejects(monitor(), /Movies/);
