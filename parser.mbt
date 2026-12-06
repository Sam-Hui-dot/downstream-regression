///|
/// Strip ANSI CSI escape sequences (such as color codes) from captured tool logs.
pub fn strip_ansi(text : String) -> String {
  let out = StringBuilder()
  let chars = text.to_array()
  let len = chars.length()
  let mut i = 0
  while i < len {
    if chars[i] == '\u{1b}' && i + 1 < len && chars[i + 1] == '[' {
      i += 2
      while i < len {
        let code = chars[i].to_int()
        i += 1
        if code >= 0x40 && code <= 0x7E {
          break
        }
      }
    } else {
      out.write_char(chars[i])
      i += 1
    }
  }
  out.to_string()
}

///|
/// Extract failed tests keyed by package, source location, and name or ordinal.
pub fn parse_failure_records(log : String) -> Map[String, String] {
  let records : Map[String, String] = Map([])
  let occurrences : Map[String, Int32] = Map([])
  for raw in strip_ansi(log).split("\n") {
    let line = raw.trim()
    guard line.has_prefix("[") &&
      line.split_once("] test ") is Some((pkg, body)) else {
      continue
    }
    let parsed = if body.split_once(" (\"") is Some((file, named)) &&
      named.split_once("\") failed:") is Some((name, message)) {
      Some(
        (
          file,
          if name.is_empty() {
            "(anonymous)"
          } else {
            name.to_owned()
          },
          message,
        ),
      )
    } else if body.split_once(" (#") is Some((file, anonymous)) &&
      anonymous.split_once(") failed:") is Some((ord, message)) &&
      !ord.is_empty() &&
      ord.iter().all(ch => ch >= '0' && ch <= '9') {
      Some((file, "#\{ord}", message))
    } else if body.split_once(" failed:") is Some((file, message)) {
      Some((file, "(anonymous)", message))
    } else {
      None
    }
    guard parsed is Some((file, name, message)) && !file.is_empty() else {
      continue
    }
    let key = "\{pkg[1:]} / \{file} / \{name}"
    let occurrence = occurrences.get(key).unwrap_or(0) + 1
    occurrences[key] = occurrence
    if occurrence == 1 && !records.contains(key) {
      records[key] = message.trim().to_owned()
    } else {
      // Older log formats may lack a line number or test ordinal.
      let mut suffix = occurrence
      while records.contains("\{key} / occurrence \{suffix}") {
        suffix += 1
      }
      records["\{key} / occurrence \{suffix}"] = message.trim().to_owned()
    }
  }
  records
}

///|
/// Parse the final `Total tests:` summary line from a `moon test` log.
pub fn parse_test_counts(log : String) -> TestCounts? {
  let clean = strip_ansi(log)
  let mut summary = None
  for line in clean.split("\n") {
    let trimmed = line.trim()
    if trimmed.has_prefix("Total tests:") {
      summary = parse_counts_line(trimmed) catch { _ => None }
    }
  }
  summary
}

///|
fn parse_counts_line(line : StringView) -> TestCounts? raise {
  let counts : Map[String, Int32] = Map([])
  for field in line.split(",") {
    guard field.split_once(":") is Some((key, value)) else { return None }
    let name = key.trim().to_owned()
    guard !counts.contains(name) else { return None }
    let digits = value.trim().trim_end(chars=".")
    guard !digits.is_empty() && digits.iter().all(ch => ch >= '0' && ch <= '9') else {
      return None
    }
    let parsed = @string.parse_int(digits)
    let canonical = digits.trim_start(chars="0")
    guard (if canonical.is_empty() {
      parsed == 0
    } else {
      canonical == parsed.to_string()[:]
    }) else {
      return None
    }
    counts[name] = parsed
  }
  guard counts.get("Total tests") is Some(total) else { return None }
  guard counts.get("passed") is Some(passed) else { return None }
  guard counts.get("failed") is Some(failed) else { return None }
  let skipped = counts.get("skipped").unwrap_or(0)
  guard total > 0 && passed >= 0 && failed >= 0 && skipped >= 0 else {
    return None
  }
  guard passed.to_int64() + failed.to_int64() + skipped.to_int64() ==
    total.to_int64() else {
    return None
  }
  Some({ total, passed, failed, skipped, })
}

///|
fn is_compiler_error_header(line : StringView) -> Bool {
  guard line.has_prefix("Error: [") &&
    line[8:].split_once("]") is Some((code, _)) else {
    return false
  }
  code.length() == 4 && code.iter().all(ch => ch >= '0' && ch <= '9')
}

///|
/// Extract MoonBit compiler diagnostic headers such as `Error: [4021]`.
pub fn parse_compiler_errors(log : String) -> Array[String] {
  let errors : Array[String] = []
  for raw in strip_ansi(log).split("\n") {
    let line = raw.trim()
    if is_compiler_error_header(line) {
      errors.push(line.to_owned())
    }
  }
  errors
}

///|
/// Identify the root module coordinate (`name@version`) from `moon tree` output.
pub fn parse_tree_root(tree : String) -> String {
  let clean = strip_ansi(tree)
  for raw in clean.split("\n") {
    let line = raw.trim_end()
    if line.split_once(" (local ") is Some((coordinate, _)) {
      let root = coordinate.trim()
      if !root.has_prefix("├") &&
        !root.has_prefix("└") &&
        !root.has_prefix("│") {
        return root.to_owned()
      }
    }
  }
  ""
}

///|
/// List direct top-level resolved edges for a given dependency in `moon tree` output.
pub fn parse_direct_versions(
  tree : String,
  dependency : String,
) -> Array[String] {
  let clean = strip_ansi(tree)
  let prefix = "\{dependency} -> "
  let versions : Array[String] = []
  for raw in clean.split("\n") {
    let line = raw.trim_end()
    // A direct edge starts at column one. Nested edges start with spaces or │.
    if line.has_prefix("├─ ") || line.has_prefix("└─ ") {
      let edge = line[3:]
      if edge.has_prefix(prefix) {
        versions.push(edge[prefix.length():].to_owned())
      }
    }
  }
  versions
}

///|
/// Collect all resolved dependency edges from `moon tree`, normalizing local paths.
pub fn parse_dependency_inventory(tree : String) -> Map[String, Array[String]] {
  let clean = strip_ansi(tree)
  let all : Map[String, Array[String]] = Map([])
  for raw in clean.split("\n") {
    let line = raw.trim_end()
    let edge_start = match line.find("├─ ") {
      Some(index) => index
      None =>
        match line.find("└─ ") {
          Some(index) => index
          None => continue
        }
    }
    guard line[:edge_start].iter().all(ch => ch == ' ' || ch == '│') else {
      continue
    }
    let edge = line[edge_start + 3:]
    guard edge.split_once(" -> ") is Some((requested, destination)) else {
      continue
    }
    let name = requested.trim().to_owned()
    let destination = destination.trim()
    let destination = destination.strip_suffix(" (*)").unwrap_or(destination)
    let resolved = match destination.split_once(" (local ") {
      Some((coordinate, _)) => "\{coordinate} (local)"
      None => destination.to_owned()
    }
    let versions = match all.get(name) {
      Some(values) => values
      None => {
        let values : Array[String] = []
        all[name] = values
        values
      }
    }
    if !versions.contains(resolved) {
      versions.push(resolved)
    }
  }
  for _, versions in all {
    versions.sort()
  }
  all
}

///|
/// Compute non-target dependency resolution differences between two trials.
pub fn diff_resolutions(
  baseline : Map[String, Array[String]],
  candidate : Map[String, Array[String]],
  selected_dependency : String,
) -> Array[ResolutionChange] {
  let names : Array[String] = []
  for requested, _ in baseline {
    names.push(requested)
  }
  for requested, _ in candidate {
    if !baseline.contains(requested) {
      names.push(requested)
    }
  }
  names.sort()
  let changes : Array[ResolutionChange] = []
  for name in names {
    if name == selected_dependency {
      continue
    }
    let before = baseline.get(name).unwrap_or([])
    let after = candidate.get(name).unwrap_or([])
    if before != after {
      changes.push({ requested: name, baseline: before, candidate: after, })
    }
  }
  changes
}
