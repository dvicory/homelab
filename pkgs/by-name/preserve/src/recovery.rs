use crate::{invoke, now, read_json, CopyPlan, Inventory, Result};
use serde_json::{json, Value};
use std::fs::{self, File, OpenOptions};
use std::io::{ErrorKind, Write};
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::path::{Component, Path, PathBuf};

fn overlap(a: &Path, b: &Path) -> bool {
    a.starts_with(b) || b.starts_with(a)
}

// A lost pool need not be mounted for receiver recovery. Resolve the surviving
// ancestors, but don't silently treat unreadable or dangling links as absent.
fn resolve(path: &Path) -> Result<PathBuf> {
    if !path.is_absolute() || path.components().any(|part| part == Component::ParentDir) {
        return Err("invalid safety boundary");
    }
    for parent in path.ancestors() {
        match fs::symlink_metadata(parent) {
            Ok(_) => {
                return Ok(fs::canonicalize(parent)
                    .map_err(|_| "unresolvable safety boundary")?
                    .join(path.strip_prefix(parent).unwrap()))
            }
            Err(e) if e.kind() == ErrorKind::NotFound => continue,
            Err(_) => break,
        }
    }
    Err("unavailable safety boundary")
}

fn root(path: &Path) -> Result<PathBuf> {
    let resolved = resolve(path)?;
    let meta = fs::metadata(&resolved).map_err(|_| "missing scratch or receipt directory")?;
    if !meta.is_dir()
        || meta.mode() & 0o077 != 0
        || meta.uid() != unsafe { libc::geteuid() }
        || resolved.parent().is_none()
    {
        return Err("unsafe scratch or receipt directory");
    }
    Ok(resolved)
}

// Compare paths in their backing filesystem, including a bind of a child
// beneath a protected directory. A sandbox's work directory may itself be a bind.
#[cfg(target_os = "linux")]
fn backing(path: &Path, mounts: &str) -> Result<PathBuf> {
    let mut best = None;
    for row in mounts.lines() {
        let mut fields = row.split_ascii_whitespace().skip(2);
        let device = fields.next().ok_or("invalid mount table")?;
        let decode = |field: Option<&str>| {
            field
                .map(|s| {
                    s.replace("\\040", " ")
                        .replace("\\011", "\t")
                        .replace("\\012", "\n")
                        .replace("\\134", "\\")
                })
                .ok_or("invalid mount table")
        };
        let source = decode(fields.next())?;
        let mount = decode(fields.next())?;
        if let Ok(relative) = path.strip_prefix(&mount) {
            let depth = mount.len();
            if best.as_ref().is_none_or(|(n, _)| depth >= *n) {
                best = Some((
                    depth,
                    PathBuf::from(device)
                        .join(source.trim_start_matches('/'))
                        .join(relative),
                ));
            }
        }
    }
    best.map(|(_, path)| path)
        .ok_or("unknown backing filesystem")
}

fn aliases(root: &Path, protected: &Path) -> bool {
    if overlap(root, protected) {
        return true;
    }
    let same = |a: &Path, b: &Path| {
        if let (Ok(x), Ok(y)) = (fs::metadata(a), fs::metadata(b)) {
            x.dev() == y.dev() && x.ino() == y.ino()
        } else {
            false
        }
    };
    root.ancestors().any(|p| same(p, protected)) || protected.ancestors().any(|p| same(p, root))
}

fn locations(inv: &Inventory, name: &str) -> Result<(PathBuf, PathBuf)> {
    if name.is_empty()
        || name.len() > 128
        || name.starts_with('.')
        || !name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
    {
        return Err("invalid scratch name");
    }
    let output = root(inv.scratch.as_deref().ok_or("scratch not configured")?)?;
    let receipts = root(inv.receipts.as_deref().ok_or("receipts not configured")?)?;
    #[cfg(target_os = "linux")]
    let mounts = fs::read_to_string("/proc/self/mountinfo").map_err(|_| "cannot inspect mounts")?;
    #[cfg(target_os = "linux")]
    let backing_alias = |a: &Path, b: &Path| -> Result<bool> {
        Ok(overlap(&backing(a, &mounts)?, &backing(b, &mounts)?))
    };
    #[cfg(not(target_os = "linux"))]
    let backing_alias = |_: &Path, _: &Path| -> Result<bool> { Ok(false) };
    if inv.protected_paths.is_empty()
        || aliases(&output, &receipts)
        || backing_alias(&output, &receipts)?
        || inv.protected_datasets.iter().any(|s| s.is_empty())
    {
        return Err("unsafe recovery boundaries");
    }
    for protected in &inv.protected_paths {
        let path = resolve(protected)?;
        if aliases(&output, &path)
            || aliases(&receipts, &path)
            || backing_alias(&output, &path)?
            || backing_alias(&receipts, &path)?
        {
            return Err("overlap with live or retained data");
        }
    }
    Ok((output.join(name), receipts.join(format!("{name}.json"))))
}

fn absent(path: &Path) -> bool {
    matches!(fs::symlink_metadata(path),Err(e) if e.kind()==ErrorKind::NotFound)
}

fn save(mut file: File, record: &Value) -> Result<()> {
    let data = serde_json::to_vec(record).map_err(|_| "cannot encode receipt")?;
    file.write_all(&data)
        .and_then(|_| file.sync_all())
        .map_err(|_| "receipt write failed; inspect scratch")
}

fn check(copy: &CopyPlan, point: &Value, dest: &Path, receipt: &Value, action: &str) -> Result<()> {
    if !fs::symlink_metadata(dest).is_ok_and(|m| m.is_dir()) || resolve(dest)? != dest {
        return Err("invalid recovered directory");
    }
    let answer = invoke(copy, action, Some(point), Some(dest), Some(receipt))?;
    if answer["verified"] != true {
        return Err("verification failed");
    }
    Ok(())
}

pub fn restore(
    inv: &Inventory,
    copy: &CopyPlan,
    id: &str,
    name: &str,
    execute: bool,
    rehearse: bool,
) -> Result<Value> {
    if !copy.operations.contains_key("restore")
        || !copy.operations.contains_key("verify")
        || (rehearse
            && copy.consistency == "application"
            && !copy.operations.contains_key("rehearse"))
    {
        return Err("unsupported recovery operation");
    }
    let (dest, path) = locations(inv, name)?;
    if !absent(&dest) || !absent(&path) {
        return Err("scratch or receipt already exists");
    }
    let catalog = copy.observe(false)?;
    let point = catalog["points"]
        .as_array()
        .unwrap()
        .iter()
        .find(|p| p["id"] == id)
        .ok_or("point not found on selected copy")?;
    if !copy.compatible(point) {
        return Err("incompatible or incomplete point");
    }
    let mut record = json!({"version":1,"state":copy.state,"copy":copy.copy,"target":copy.target,"backend":copy.backend,"producerVersion":copy.version,"point":point,"destination":dest,"rehearsal":rehearse});
    record["recoveryScope"] = json!(copy.recovery_scope);
    if !execute {
        crate::public_point(&mut record["point"]);
        record["preflight"] = json!("operator checks only; native checks required at execution");
        return Ok(record);
    }
    let file = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&path)
        .map_err(|_| "cannot reserve new receipt")?;
    // Publish ownership before mutation. If interrupted, only this copy's
    // rehearsal is unproven; the other copies keep their evidence.
    let started = crate::timestamp();
    record["startedAt"] = json!(started.as_secs());
    record["startedNanos"] = json!(started.subsec_nanos());
    save(file, &record)?;
    let result = (|| {
        let (current, current_path) = locations(inv, name)?;
        if current != dest || current_path != path || !absent(&dest) {
            return Err("destination changed");
        }
        let restored = invoke(copy, "restore", Some(point), Some(&dest), None)?;
        if !restored["receipt"].is_object() {
            return Err("missing native receipt");
        }
        record["receipt"] = restored["receipt"].clone();
        if rehearse {
            let data = check(copy, point, &dest, &record["receipt"], "verify");
            record["dataVerified"] = json!(data.is_ok());
            data?;
            if copy.operations.contains_key("rehearse") {
                let application = check(copy, point, &dest, &record["receipt"], "rehearse");
                record["applicationVerified"] = json!(application.is_ok());
                application?;
            }
            record["verified"] = json!(true);
        }
        Ok(())
    })();
    let finished = crate::timestamp();
    record["finishedAt"] = json!(finished.as_secs());
    record["finishedNanos"] = json!(finished.subsec_nanos());
    record["success"] = json!(result.is_ok());
    let temp = path.with_extension("finishing");
    let file = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&temp)
        .map_err(|_| "cannot finish receipt")?;
    save(file, &record)?;
    fs::rename(temp, &path).map_err(|_| "cannot publish receipt")?;
    result?;
    Ok(json!({"destination":dest,"receipt":path,"verified":rehearse,"point":id}))
}

pub fn verify(inv: &Inventory, name: &str) -> Result<Value> {
    let (dest, path) = locations(inv, name)?;
    if !fs::symlink_metadata(&path).is_ok_and(|m| m.is_file()) {
        return Err("invalid receipt path");
    }
    let record = read_json(&path)?;
    let copy = inv.copy(
        record["state"].as_str().ok_or("missing state")?,
        record["copy"].as_str().ok_or("missing copy")?,
    )?;
    if record["version"] != 1
        || (record["success"] != true && record["dataVerified"] != true)
        || record["recoveryScope"] != copy.recovery_scope
        || record["destination"] != json!(dest)
        || record["target"] != copy.target
        || record["backend"] != copy.backend
        || !record["receipt"].is_object()
        || !copy.compatible(&record["point"])
    {
        return Err("receipt incompatible with current plan");
    }
    check(copy, &record["point"], &dest, &record["receipt"], "verify")?;
    Ok(json!({"verified":true,"scope":"data","destination":dest}))
}

pub fn history(inv: &Inventory) -> Vec<Value> {
    let Some(entries) = inv
        .receipts
        .as_deref()
        .and_then(|dir| root(dir).ok())
        .and_then(|dir| fs::read_dir(dir).ok())
    else {
        return vec![];
    };
    let scratch = inv.scratch.as_deref().and_then(|path| root(path).ok());
    entries
        .flatten()
        .filter(|entry| {
            entry.file_type().is_ok_and(|kind| kind.is_file())
                && entry.path().extension().is_some_and(|ext| ext == "json")
        })
        .filter_map(|entry| {
            let path = entry.path();
            let record = read_json(&path).ok()?;
            let name = path.file_stem().and_then(|s| s.to_str());
            let expected = name.and_then(|n| scratch.as_ref().map(|base| base.join(n)));
            (record["version"] == 1
                && record["rehearsal"] == true
                && record["destination"] == json!(expected)
                && expected.is_some())
            .then_some(record)
        })
        .collect()
}

pub fn add_history(row: &mut Value, copy: &CopyPlan, history: &[Value], store: Option<&Value>) {
    let mut last_success = None;
    let mut last_failure = None;
    for record in history {
        if record["state"] != copy.state
            || record["copy"] != copy.copy
            || record["target"] != copy.target
            || record["recoveryScope"] != copy.recovery_scope
            || !copy.current_scope(&record["point"])
            || store.is_some_and(|id| id != &record["point"]["store"])
            || record["backend"] != copy.backend
            || record["producerVersion"] != copy.version
        {
            continue;
        }
        let time = record["finishedAt"]
            .as_u64()
            .map(|t| (t, record["finishedNanos"].as_u64().unwrap_or(0)));
        if time.is_some()
            && record["success"] == true
            && record["verified"] == true
            && record["receipt"].is_object()
            && copy.compatible(&record["point"])
        {
            last_success = last_success.max(time);
        } else {
            last_failure = last_failure.max(time.or_else(|| {
                record["startedAt"]
                    .as_u64()
                    .map(|t| (t, record["startedNanos"].as_u64().unwrap_or(0)))
            }));
        }
    }
    // Compare precise events before projecting back to operator-facing seconds.
    let failure_outstanding = last_failure.is_some() && last_failure >= last_success;
    let last_failure = last_failure.map(|t| t.0);
    let last_success = last_success.map(|t| t.0);
    let due = failure_outstanding
        || (copy.rehearse_after > 0
            && last_success
                .and_then(|t| now().checked_sub(t))
                .is_none_or(|age| age > copy.rehearse_after));
    row["rehearsal"] = json!({"lastSuccess":last_success,"lastFailure":last_failure,"due":due});
}
