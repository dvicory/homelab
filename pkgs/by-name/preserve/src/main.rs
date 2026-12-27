mod operation;
mod recovery;

use operation::invoke;
use serde::Deserialize;
use serde_json::{json, Value};
use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

type Result<T, E = &'static str> = std::result::Result<T, E>;
const USAGE: &str = "preserve --inventory FILE [--json] plan | status | points STATE | backup STATE COPY | restore STATE COPY ID NAME [--execute] | verify NAME | rehearse STATE COPY ID NAME --execute";

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Inventory {
    version: u32,
    states: Vec<State>,
    protected_paths: Vec<PathBuf>,
    protected_datasets: Vec<String>,
    scratch: Option<PathBuf>,
    receipts: Option<PathBuf>,
}

#[derive(Deserialize)]
struct State {
    state: String,
    mode: String,
    issues: Vec<String>,
    copies: Vec<CopyPlan>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct CopyPlan {
    #[serde(skip)]
    state: String,
    copy: String,
    backend: String,
    target: String,
    domain: String,
    recovery_scope: String,
    consistency: String,
    version: String,
    max_age: u64,
    rehearse_after: u64,
    timeout: u64,
    operations: BTreeMap<String, PathBuf>,
}

fn now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}

fn read_json(path: &Path) -> Result<Value> {
    use std::io::Read;
    let file = std::fs::File::open(path).map_err(|_| "cannot open document")?;
    let mut bytes = Vec::new();
    file.take(4_194_305)
        .read_to_end(&mut bytes)
        .map_err(|_| "cannot read document")?;
    if bytes.len() > 4_194_304 {
        return Err("document too large");
    }
    serde_json::from_slice(&bytes).map_err(|_| "invalid document")
}

impl Inventory {
    fn parse(value: &Value) -> Result<Self> {
        let mut inv = Self::deserialize(value).map_err(|_| "invalid inventory")?;
        if inv.version != 1 {
            return Err("unsupported inventory version");
        }
        let mut seen = BTreeSet::new();
        for state in &mut inv.states {
            if !seen.insert(&state.state) {
                return Err("duplicate state");
            }
            if state.mode != "enabled" {
                continue;
            }
            if !state.issues.is_empty() || state.copies.is_empty() {
                return Err("unresolved enabled state");
            }
            let mut names = BTreeSet::new();
            for copy in &mut state.copies {
                if !names.insert(&copy.copy)
                    || !(1..=86400).contains(&copy.timeout)
                    || copy.max_age == 0
                {
                    return Err("invalid or duplicate copy");
                }
                copy.state.clone_from(&state.state);
            }
        }
        Ok(inv)
    }
    fn state(&self, name: &str) -> Result<&State> {
        self.states
            .iter()
            .find(|s| s.state == name && s.mode == "enabled")
            .ok_or("state not enabled")
    }
    fn copy(&self, name: &str, copy: &str) -> Result<&CopyPlan> {
        self.state(name)?
            .copies
            .iter()
            .find(|c| c.copy == copy)
            .ok_or("copy not configured")
    }
}

fn public_point(point: &mut Value) {
    if let Some(fields) = point.as_object_mut() {
        fields.retain(|k, _| {
            matches!(
                k.as_str(),
                "id" | "scope"
                    | "capturedAt"
                    | "completedAt"
                    | "producerVersion"
                    | "complete"
                    | "consistency"
                    | "fidelity"
                    | "guid"
            )
        });
    }
}

impl CopyPlan {
    fn current_scope(&self, point: &Value) -> bool {
        point
            .get("recoveryScope")
            .is_none_or(|scope| scope == &self.recovery_scope)
    }
    fn compatible(&self, point: &Value) -> bool {
        let actual = point["consistency"].as_str().unwrap_or("");
        let producer_ok = self.consistency != "application"
            || (!self.version.is_empty() && point["producerVersion"] == self.version);
        producer_ok
            && point["complete"] == true
            && (actual == self.consistency
                || (self.consistency == "live" && matches!(actual, "application" | "filesystem")))
            && point["scope"].as_str().is_some_and(|s| !s.is_empty())
            && point["fidelity"].as_array().is_some_and(|xs| {
                !xs.is_empty() && xs.iter().all(|x| x.as_str().is_some_and(|s| !s.is_empty()))
            })
    }
    fn observe(&self, status: bool) -> Result<Value> {
        let op = if status && self.operations.contains_key("status") {
            "status"
        } else {
            "points"
        };
        let result = invoke(self, op, None, None, None)?;
        let points = result["points"].as_array().ok_or("missing points")?;
        let mut ids = BTreeSet::new();
        for p in points {
            let id = p["id"].as_str().ok_or("invalid point identity")?;
            if id.is_empty() || id.chars().any(char::is_control) || !ids.insert(id) {
                return Err("invalid or ambiguous point");
            }
            for key in ["capturedAt", "completedAt"] {
                if !p[key].is_null() && !p[key].is_u64() {
                    return Err("invalid point timestamp");
                }
            }
        }
        Ok(result)
    }
    fn report(&self, status: bool, history: &[Value]) -> Value {
        let mut row = json!({"state":self.state,"copy":self.copy,"target":self.target,"domain":self.domain,"backend":self.backend,"status":"unavailable","points":[]});
        let observation = self.observe(status);
        if status {
            let store = observation
                .as_ref()
                .ok()
                .and_then(|o| o["points"][0].get("store"));
            recovery::add_history(&mut row, self, history, store);
        }
        let Ok(mut observation) = observation else {
            return row;
        };
        let mut points = observation["points"].take();
        let list = points.as_array_mut().unwrap();
        let mut newest = None;
        for point in list.iter_mut() {
            let usable = self.compatible(point);
            if usable && self.current_scope(point) {
                newest = newest.max(point["capturedAt"].as_u64());
            }
            public_point(point);
            point["usable"] = json!(usable);
        }
        let age = newest.and_then(|time| now().checked_sub(time));
        row["status"] = json!(if observation["failed"] == true {
            "failed"
        } else if list.is_empty() {
            "empty"
        } else if age.is_none() {
            "unknown"
        } else if age > Some(self.max_age) {
            "stale"
        } else {
            "ok"
        });
        row["age"] = json!(age);
        row["maxAge"] = json!(self.max_age);
        row["points"] = points;
        row
    }
}

fn print(value: &Value, json_output: bool) {
    if json_output {
        println!("{value}");
        return;
    }
    if let Some(states) = value["states"].as_array() {
        for state in states {
            println!(
                "{}: {}",
                state["state"].as_str().unwrap(),
                state["mode"].as_str().unwrap()
            );
            if let Some(path) = state["source"]["path"].as_str() {
                println!("  source: {path}");
            }
            for issue in state["issues"].as_array().unwrap() {
                println!("  {}", issue.as_str().unwrap());
            }
            for copy in state["copies"].as_array().unwrap() {
                println!(
                    "  {} -> {} ({}, domain {}), source {}",
                    copy["copy"].as_str().unwrap(),
                    copy["target"].as_str().unwrap(),
                    copy["backend"],
                    copy["domain"],
                    copy["selection"].as_str().unwrap_or("unknown")
                );
            }
        }
    } else if let Some(copies) = value["copies"].as_array() {
        for row in copies {
            println!(
                "{} {}: {}",
                row["state"].as_str().unwrap(),
                row["copy"].as_str().unwrap_or(""),
                row["status"].as_str().unwrap()
            );
            if row.get("target").is_some() {
                println!(
                    "  target {} ({}, domain {}), age {}s / {}s",
                    row["target"], row["backend"], row["domain"], row["age"], row["maxAge"]
                );
            }
            if row.get("rehearsal").is_some() {
                println!("  rehearsal: {}", row["rehearsal"]);
            }
            for p in row["points"].as_array().into_iter().flatten() {
                println!("  {p}");
            }
        }
    } else {
        println!("{value}");
    }
}

fn execute(mut args: Vec<String>, json_output: bool) -> Result<()> {
    let index = args.iter().position(|a| a == "--inventory").ok_or(USAGE)?;
    args.remove(index);
    if index >= args.len() {
        return Err(USAGE);
    }
    let raw = read_json(Path::new(&args.remove(index)))?;
    let inv = Inventory::parse(&raw)?;
    let cmd: Vec<_> = args.iter().map(String::as_str).collect();
    let mut success = true;
    let result = match cmd.as_slice() {
        ["plan"] => raw,
        ["status"] | ["points", _] => {
            let status = cmd[0] == "status";
            let history = if status {
                recovery::history(&inv)
            } else {
                vec![]
            };
            let mut rows = vec![];
            let states = if status {
                inv.states.as_slice()
            } else {
                std::slice::from_ref(inv.state(cmd[1])?)
            };
            for state in states {
                if state.mode != "enabled" {
                    rows.push(
                        json!({"state":state.state,"status":state.mode,"issues":state.issues}),
                    );
                    continue;
                }
                for copy in &state.copies {
                    let row = copy.report(status, &history);
                    success &= row["status"] != "unavailable"
                        && row["status"] != "failed"
                        && (!status || (row["status"] == "ok" && row["rehearsal"]["due"] != true));
                    rows.push(row);
                }
            }
            json!({"copies":rows})
        }
        ["backup", state, copy] => {
            let selected = inv.copy(state, copy)?;
            let result = invoke(selected, "backup", None, None, None)?;
            if result["failed"] == true {
                return Err("backup failed");
            }
            json!({"state":state,"copy":copy,"requested":true})
        }
        ["verify", name] => recovery::verify(&inv, name)?,
        ["restore", state, copy, id, name] => {
            recovery::restore(&inv, inv.copy(state, copy)?, id, name, false, false)?
        }
        ["restore" | "rehearse", state, copy, id, name, "--execute"] => recovery::restore(
            &inv,
            inv.copy(state, copy)?,
            id,
            name,
            true,
            cmd[0] == "rehearse",
        )?,
        _ => return Err(USAGE),
    };
    print(&result, json_output);
    if !success {
        // A partial report is already a complete diagnostic, including for
        // callers that combine stdout and stderr.
        std::process::exit(1);
    }
    Ok(())
}

fn main() {
    operation::handle_cancellation();
    let mut args: Vec<_> = std::env::args().skip(1).collect();
    if args == ["--help"] {
        println!("{USAGE}");
        return;
    }
    let json_output = if let Some(i) = args.iter().position(|s| s == "--json") {
        args.remove(i);
        true
    } else {
        false
    };
    if let Err(error) = execute(args, json_output) {
        if json_output {
            eprintln!("{}", json!({"error":error}));
        } else {
            eprintln!("preserve: {error}");
        }
        std::process::exit(1);
    }
}
